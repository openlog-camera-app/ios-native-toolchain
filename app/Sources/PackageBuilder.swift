import Foundation
import Darwin

/// Stage 2 of package-dependency support: compile each fetched package's Swift targets into modules, in
/// dependency order, so the app can be compiled against them and linked with them.
///
/// Deliberate limits, each reported by name rather than hit as a compiler error: test targets, plugin targets and
/// binary targets are not built; resource rules are copied but asset catalogs and storyboards are not compiled;
/// conditional dependencies are treated as unconditional.
enum PackageBuilder {
    struct Built {
        var modulesDir: URL
        var objects: [URL] = []
        var modules: [String] = []
        /// Prebuilt binaries from the packages' binaryTargets, ready for the link line and, when dynamic, for
        /// the app bundle.
        var frameworks: [BinaryTargets.Framework] = []
        /// True when any compiled package object is C++, so the link has to bring libc++ with it.
        var hasCXX = false
        /// Resource bundles produced for targets that declare `resources:`, named `<package>_<target>.bundle`
        /// the way SwiftPM names them. The app copies each one into the .app root so `Bundle.module` finds it.
        var bundles: [URL] = []
    }

    private enum Language { case swift, c, unknown }

    private struct Unit {
        var package: String
        var packageDir: URL
        var target: PackageManifest.TargetInfo
        var sources: [URL]
        var language: Language
        var includeDir: URL?
        /// The package's C++ standard, as clang wants it (-std=c++17). Nil when the manifest declares none.
        var cxxStandard: String?
        /// -D flags from the target's cSettings.
        var cDefines: [String] = []
    }

    /// A C target that has been built: Swift targets that depend on it import it through this module map.
    private struct BuiltC {
        var mapPath: URL
        var includeDir: URL
        var objects: [URL]
    }

    /// Compiles every buildable target of every fetched package. Throws on the first target that fails, naming
    /// the package, the target and the first line of the compiler's own error.
    /// A compile that died from a signal rather than returning an error. In-process that is the whole app going
    /// down with no message, so it is caught here and turned into a named, visible failure instead.
    struct CompilerDied: Error {
        let package: String
        let target: String
        let phase: String
        let signal: Int32
    }

    /// rc >= 128 means the process was killed by signal (rc - 128), which is what a frontend segfault looks like
    /// from the caller. Anything below that is an ordinary compile error with diagnostics.
    static func diedFromSignal(_ rc: Int32) -> Bool { rc >= 128 }

    static func build(pins: [DependencyResolver.Pin], work: URL, tools t: ToolRunner, cache: URL, projectImports: [String] = [], log: @escaping (String) -> Void) throws -> Built {
        let fm = FileManager.default
        let modulesDir = work.appendingPathComponent("dep-modules", isDirectory: true)
        let objsDir = work.appendingPathComponent("dep-objs", isDirectory: true)
        let bundlesDir = work.appendingPathComponent("dep-bundles", isDirectory: true)
        try? fm.createDirectory(at: bundlesDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: modulesDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: objsDir, withIntermediateDirectories: true)
        guard let sw = t.sw else {
            throw ZipError("the Swift compiler is not available, so package sources cannot be built")
        }
        if fm.fileExists(atPath: compileBusy.path) {
            log("dep-build: the previous run did not come back from a package compile (marker left behind); its log ends inside that call")
            try? fm.removeItem(at: compileBusy)
        }

        // `import Swift` is implicit, so the per-import preflight never mentions it and the module it comes
        // from is the one that decides whether every package compile is cheap or type-checks the stdlib.
        log("sdk module Swift: " + (SwiftStdlibModule.resolution(ofModule: "Swift") ?? "not in this SDK"))

        // Gather targets per package. Products map a product name to the targets that make it, so a dependency
        // on another package's product can be turned into the module names it provides.
        var perPackage: [(pin: DependencyResolver.Pin, dir: URL, scan: PackageManifest.TargetScan)] = []
        var productOwners: [String: [String]] = [:]
        for pin in pins {
            let dir = DependencyResolver.directory(for: pin)
            guard let text = PackageManifest.manifestText(projectRoot: dir) else {
                log("dep-build: \(pin.identity) has no Package.swift; skipped")
                continue
            }
            let scan = PackageManifest.scanTargets(text: text)
            perPackage.append((pin, dir, scan))
            for (product, targets) in scan.products {
                productOwners[product] = (productOwners[product] ?? []) + targets
            }
            for u in scan.targets where u.kind != "target" && u.kind != "executableTarget" && u.kind != "binaryTarget" {
                log("dep-build: \(pin.identity)/\(u.name) is a \(u.kind); not built")
            }
        }

        // Prebuilt binaries first: a Swift target in the same package may import one, so the framework search
        // path has to exist before anything is compiled. Only binaries something in the build can reach are
        // prepared: a package that is resolved but contributes no compiled target, and whose binary nothing
        // imports, must not make an otherwise valid iOS build download something with no iOS slice.
        var binaries: [BinaryTargets.Framework] = []
        let referenced = Set(perPackage.flatMap { $0.scan.targets.filter { $0.kind == "target" || $0.kind == "executableTarget" }.flatMap { $0.deps } })
        let packagesWithSources = Set(perPackage.filter { entry in
            entry.scan.targets.contains { $0.kind == "target" || $0.kind == "executableTarget" }
        }.map { $0.pin.identity })
        var skipped: [String] = []
        let binarySpecs = perPackage.flatMap { entry -> [BinaryTargets.Spec] in
            entry.scan.targets.filter { $0.kind == "binaryTarget" }.compactMap { t in
                let reachable = referenced.contains(t.name) || packagesWithSources.contains(entry.pin.identity)
                if !t.urlIsLiteral && t.path == nil {
                    log("dep-binary: \(entry.pin.identity)/\(t.name): the manifest builds this url from a constant, an interpolation or a concatenation, and this builder reads manifests as text without evaluating Swift; the binary cannot be fetched")
                }
                guard reachable else {
                    skipped.append("\(entry.pin.identity)/\(t.name)")
                    return nil
                }
                return BinaryTargets.Spec(package: entry.pin.identity, name: t.name, url: t.url, checksum: t.checksum,
                                          path: t.path, packageDir: entry.dir)
            }
        }
        if !skipped.isEmpty {
            log("dep-binary: not preparing \(skipped.joined(separator: ", ")): no compiled target in this build imports it")
        }
        if !binarySpecs.isEmpty {
            binaries = try BinaryTargets.prepare(specs: binarySpecs, cache: cache.appendingPathComponent("binaries", isDirectory: true), log: log).frameworks
        }

        var units: [Unit] = []
        // Reverse order of resolution: the resolver discovers a package before its own dependencies, so
        // reversing builds the dependencies first.
        for entry in perPackage.reversed() {
            let buildable = entry.scan.targets.filter { $0.kind == "target" || $0.kind == "executableTarget" }
            let ordered = topological(buildable, package: entry.pin.identity)
            for target in ordered {
                let base = entry.dir.appendingPathComponent(target.path ?? "Sources/\(target.name)", isDirectory: true)
                var files: [URL] = []
                if target.sources.isEmpty {
                    files = sourceFiles(under: base)
                } else {
                    for s in target.sources {
                        let u = base.appendingPathComponent(s)
                        if fm.fileExists(atPath: u.path) { files.append(u) }
                    }
                }
                if files.isEmpty {
                    log("dep-build: \(entry.pin.identity)/\(target.name): no sources under \(base.lastPathComponent); skipped")
                    continue
                }
                if !target.excludes.isEmpty {
                    let before = files.count
                    files = files.filter { f in
                        let rel = f.path.replacingOccurrences(of: base.path + "/", with: "")
                        return !target.excludes.contains { rel == $0 || rel.hasPrefix($0 + "/") }
                    }
                    if files.count != before {
                        log("dep-build: \(entry.pin.identity)/\(target.name): \(before - files.count) file(s) excluded by the manifest")
                    }
                }
                let swiftCount = files.filter { $0.pathExtension == "swift" }.count
                let cCount = files.filter { ["c", "m", "mm", "cpp", "cc", "cxx", "s", "S"].contains($0.pathExtension) }.count
                let language: Language = swiftCount > 0 && cCount > 0 ? .unknown : (swiftCount > 0 ? .swift : (cCount > 0 ? .c : .unknown))
                if language == .unknown {
                    // A target mixing Swift and C is not something SwiftPM allows either; say so rather than guess.
                    log("dep-build: \(entry.pin.identity)/\(target.name): \(swiftCount) Swift and \(cCount) C source(s) in one target; not supported")
                    continue
                }
                let inc = target.path.map { entry.dir.appendingPathComponent($0, isDirectory: true).appendingPathComponent("include", isDirectory: true) }
                    ?? entry.dir.appendingPathComponent("Sources/\(target.name)/include", isDirectory: true)
                units.append(Unit(package: entry.pin.identity, packageDir: entry.dir, target: target, sources: files.sorted { $0.path < $1.path },
                                  language: language, includeDir: FileManager.default.fileExists(atPath: inc.path) ? inc : nil,
                                  cxxStandard: entry.scan.cxxStandard, cDefines: target.cDefines))
            }
        }
        if units.isEmpty {
            log("dep-build: nothing to build from \(pins.count) package(s)")
            var empty = Built(modulesDir: modulesDir)
            empty.frameworks = binaries
            return empty
        }

        // One compile whose only job is the imports this build actually needs. The cost of it is the clang
        // importer building the SDK's C/ObjC modules (Darwin, ObjectiveC, CoreFoundation, ...) into the module
        // cache that every later compile reuses, and until now that cost was hidden inside the first package
        // target with nothing printed. As a step of its own it is visible, timed, and it warms the cache for what
        // follows. It used to warm `import Foundation` unconditionally, whether or not anything imported it: that
        // spent the whole Foundation graph on a project that never touches it, and it told the user nothing about
        // which modules they were paying for.
        let providedByThisBuild = Set(units.map { $0.target.name }).union(binaries.map { $0.name })
        var warmModules = projectImports
        for u in units {
            for m in importedModules(in: u.sources) where !warmModules.contains(m) { warmModules.append(m) }
        }
        // Modules this build produces itself are not on the search path yet; `Swift` is always present and is
        // loaded as a binary module, so neither belongs in the warm-up.
        // Imports are read from the sources as written, and a package that supports several platforms writes
        // `#if canImport(Android)` / `canImport(Glibc)` / `canImport(WinSDK)` blocks. Taking those literally put
        // Android at the head of an iOS build's warm-up and spent 88 seconds on it on a phone. A module is only
        // warmed if this build does not provide it, it is not the stdlib, it is not one of the names that can
        // never exist on iOS, and the SDK subset we ship actually has it.
        var dropped: [String] = []
        warmModules = warmModules.filter { m in
            if providedByThisBuild.contains(m) || m == "Swift" { return false }
            if PackageBuilder.neverOnIOS.contains(m) { dropped.append(m); return false }
            if SwiftStdlibModule.resolution(ofModule: m) == nil { dropped.append(m); return false }
            return true
        }.sorted()
        if !dropped.isEmpty {
            log("sdk warmup: not warming \(dropped.count) module(s) this SDK cannot provide for iOS: \(dropped.sorted().joined(separator: ", "))")
        }
        // An interrupted build leaves Swift-*.swiftmodule.lock (and lock-<hash>) in the cache, and the next
        // compile can wait on one instead of proceeding - which looks exactly like the stall this step exists to
        // remove. Only one build runs at a time, so anything present before the warm-up starts is stale.
        let cleared = clearStaleLocks(cache, log: log)
        log("sdk warmup: preparing the SDK's libraries for \(warmModules.count) module(s) this build imports: \(warmModules.isEmpty ? "none" : warmModules.joined(separator: ", "))")
        log("sdk warmup: later builds reuse this preparation and skip it; closing the app now keeps the work already done")
        log("sdk warmup: module cache before: " + cacheSnapshot(cache) + (cleared == 0 ? "" : " (after clearing \(cleared) stale lock(s))"))
        if warmModules.isEmpty {
            log("sdk warmup: nothing to warm; this build imports no SDK modules that need the clang importer")
        } else {
            let warmCPU = cpuSeconds()
            let warmStart = Date()
            var failed: [String] = []
            // One module per invocation, in order. A single call carrying every import is one opaque blob: when it
            // stops returning, the log cannot say which module it was inside. One call per module puts the name in
            // the log before the call and the cache snapshot after it, so a hang names its own module.
            for (idx, mod) in warmModules.enumerated() {
                log("sdk warmup: preparing \(mod) (\(idx + 1) of \(warmModules.count))")
                let src = work.appendingPathComponent("sdk-warmup-\(mod).swift")
                try? ("import " + mod + "\n").write(to: src, atomically: true, encoding: .utf8)
                let args = ["swift-frontend", "-emit-module", "-parse-as-library"]
                    + commonArgs(moduleName: "OdWarmup", modulesDir: modulesDir, cache: cache, t: t, binaries: binaries)
                    + ["-emit-module-path", work.appendingPathComponent("OdWarmup-\(mod).swiftmodule").path, src.path]
                // The exact argument list, once per warm-up: a context hash that does not match the cache we
                // shipped can only be closed by diffing two real command lines, not by comparing notes about them.
                if idx == 0 { log("sdk warmup: argv: " + args.joined(separator: " ")) }
                let before = clearStaleLocks(cache, log: log)
                if before > 0 { log("sdk warmup: \(mod): cleared \(before) stale lock(s) before starting") }
                // A cache that stops changing while locks accumulate is the shape of the stall seen on device, so
                // say it out loud rather than leaving the user to compare numbers by eye.
                var lastPCM = -1
                var staleTicks = 0
                let hb = CompileHeartbeat(label: "sdk warmup: still preparing \(mod)", every: 10, detail: {
                    let snap = cacheSnapshot(cache)
                    let n = Int(snap.split(separator: " ").first ?? "") ?? -1
                    if n == lastPCM { staleTicks += 1 } else { staleTicks = 0; lastPCM = n }
                    let warn = staleTicks >= 18 ? "  <-- the cache has not changed for \(staleTicks * 10)s" : ""
                    return "cpu +\(String(format: "%.0f", cpuSeconds() - warmCPU))s, building \(buildingModules(cache)); \(snap)\(warn)"
                }, log: log)
                CrashMarker.setBreadcrumb(package: "sdk warmup", file: "import \(mod)", subset: "sdk \(SDKManager.sdkVersion)")
                let (rc, out) = frontend(sw, args)
                hb.stop()
                log("sdk warmup: \(mod) rc=\(rc); module cache: " + cacheSnapshot(cache))
                if rc != 0 {
                    failed.append(mod)
                    logCompilerFailure("sdk warmup \(mod)", args: args, rc: rc, output: out, log: log)
                }
            }
            // Remember the Swift module name this device's importer asked for, so the next install can seed it
            // under that name instead of building it again.
            SDKManager.learnSwiftHash(log: log)
            log("sdk warmup: finished \(warmModules.count - failed.count) of \(warmModules.count) module(s) in \(seconds(since: warmStart)), cpu +\(String(format: "%.1f", cpuSeconds() - warmCPU))s"
                + (failed.isEmpty ? "" : "; did not finish: " + failed.joined(separator: ", ")))
        }

        var built = Built(modulesDir: modulesDir)
        built.frameworks = binaries
        built.hasCXX = units.contains { u in u.sources.contains { PackageBuilder.cxxExtensions.contains($0.pathExtension) } }
        var cModules: [String: BuiltC] = [:]
        // A package whose compile dies from a signal is left out of the build and named, rather than taking the
        // whole app down with no message. The app compile then fails with "no such module" and this line above
        // it says which package and which signal, so the failure is diagnosable instead of silent.
        var unsupportedPackages: [String: String] = [:]
        for u in units {
            if let why = unsupportedPackages[u.package] {
                log("dep-build: skipping \(u.package)/\(u.target.name): \(why)")
                continue
            }
            let modulePath = modulesDir.appendingPathComponent("\(u.target.name).swiftmodule")
            var common = commonArgs(moduleName: u.target.name, packageName: packageFlagName(u.package),
                                    modulesDir: modulesDir, cache: cache, t: t, binaries: binaries)
            // Products this target depends on from other packages: their module names are already on -I.
            for d in u.target.deps where d.hasPrefix("product:") {
                let product = String(d.dropFirst("product:".count))
                if let names = productOwners[product] {
                    for n in names where !built.modules.contains(n) && n != u.target.name {
                        log("dep-build: note \(u.target.name) wants \(product) from another package, whose module \(n) is not built yet")
                    }
                }
            }
            log("dep-build: \(u.package)/\(u.target.name): \(u.sources.count) source(s), \(u.language == .c ? "C" : "Swift")")
            var resourceBundle: URL?
            do {

            if u.language == .c {
                let builtC = try buildC(u, modulesDir: modulesDir, objsDir: objsDir, tools: t, cModules: cModules, binaries: binaries, log: log)
                cModules[u.target.name] = builtC
                for o in builtC.objects { built.objects.append(o) }
                built.modules.append(u.target.name)
                continue
            }
            var sources = u.sources.map { $0.path }
            if !u.target.resources.isEmpty {
                // SwiftPM generates this accessor for a target with resources; without it a package that uses
                // Bundle.module does not compile at all, so the bundle and the accessor are made together.
                let bname = ResourceBundles.bundleName(package: u.package, target: u.target.name)
                let acc = work.appendingPathComponent("accessor-\(u.package)-\(u.target.name).swift")
                try ResourceBundles.accessorSource(bundleName: bname).write(to: acc, atomically: true, encoding: .utf8)
                sources.append(acc.path)
                let base = u.target.path.map { u.packageDir.appendingPathComponent($0, isDirectory: true) }
                    ?? u.packageDir.appendingPathComponent("Sources/\(u.target.name)", isDirectory: true)
                resourceBundle = try ResourceBundles.makeBundle(name: bname, package: u.package, target: u.target.name,
                                                                base: base,
                                                                rules: u.target.resources.map { ResourceBundles.Rule(rule: $0.rule, path: $0.path) },
                                                                dir: bundlesDir, log: log).bundle
            }
            // A Swift target that depends on a C target in the same package imports it through the generated
            // module map, so that map and its include directory go on the clang importer's search path.
            for d in u.target.deps where !d.hasPrefix("product:") {
                if let cm = cModules[d] {
                    common += ["-Xcc", "-fmodule-map-file=\(cm.mapPath.path)", "-Xcc", "-I", "-Xcc", cm.includeDir.path]
                }
            }
            var moduleArgs = ["swift-frontend", "-emit-module", "-parse-as-library"] + common + ["-emit-module-path", modulePath.path] + sources
            // A package that imports Foundation makes the frontend build Foundation's module from its interface
            // inside this one compile, with nothing printed while it runs, so the log looks stalled. Say, per
            // import, whether this SDK subset ships a binary module for it or only an interface.
            var interfaceBuilds = 0
            for name in importedModules(in: sources.map { URL(fileURLWithPath: $0) }) where !built.modules.contains(name) && name != u.target.name {
                if let how = SwiftStdlibModule.resolution(ofModule: name) {
                    log("sdk module \(name): \(how)")
                    if how.hasPrefix("interface only") { interfaceBuilds += 1 }
                }
            }
            if interfaceBuilds > 0 {
                log("sdk modules: \(interfaceBuilds) interface build(s) run inside this compile and print nothing while they do")
            }
            let visibleModules = ((try? FileManager.default.contentsOfDirectory(atPath: modulesDir.path)) ?? []).sorted()
            // This lists the modules earlier targets of this build wrote into modulesDir; it is not the SDK's
            // module set and it is empty for the first target. Saying "modules visible to this compile" made it
            // read as "the compiler can see no modules at all", which is not what it checks.
            log("dep-build: \(u.package)/\(u.target.name): package modules built so far: " + (visibleModules.isEmpty ? "(none - this is the first target)" : visibleModules.joined(separator: ", ")))
            log("dep-build: \(u.package)/\(u.target.name): module compile starting, footprint \(footprint())")
            try? Data().write(to: compileBusy)
            let moduleHeartbeat = CompileHeartbeat(label: "dep-build: \(u.package)/\(u.target.name) module: still compiling", log: log)
            let moduleStart = Date()
            // What the crash marker will print if this call traps: package, target, every file in it, and the subset.
            CrashMarker.setBreadcrumb(package: "\(u.package)/\(u.target.name)",
                                      file: sources.map { URL(fileURLWithPath: $0).lastPathComponent }.joined(separator: ","),
                                      subset: "sdk \(SDKManager.sdkVersion)")
            var (rc, out) = frontend(sw, moduleArgs)
            moduleHeartbeat.stop()
            try? fm.removeItem(at: compileBusy)
            log("dep-build: \(u.package)/\(u.target.name): module compile rc=\(rc) in \(seconds(since: moduleStart)); module cache: \(cacheSnapshot(cache))")
            if rc != 0 {
                logCompilerFailure("\(u.package)/\(u.target.name) module", args: moduleArgs, rc: rc, output: out, log: log)
                if diedFromSignal(rc) { throw CompilerDied(package: u.package, target: u.target.name, phase: "module", signal: rc - 128) }
                throw ZipError(failure(package: u.package, target: u.target.name, phase: "module", output: out))
            }
            let obj = objsDir.appendingPathComponent("\(u.target.name).o")
            var objArgs = ["swift-frontend", "-c", "-parse-as-library"] + common + ["-o", obj.path] + sources
            log("dep-build: \(u.package)/\(u.target.name): object compile starting (\(sources.count) file(s)), footprint \(footprint())")
            try? Data().write(to: compileBusy)
            let objectHeartbeat = CompileHeartbeat(label: "dep-build: \(u.package)/\(u.target.name) object: still compiling", log: log)
            let objectStart = Date()
            CrashMarker.setBreadcrumb(package: "\(u.package)/\(u.target.name)",
                                      file: sources.map { URL(fileURLWithPath: $0).lastPathComponent }.joined(separator: ","),
                                      subset: "sdk \(SDKManager.sdkVersion)")
            (rc, out) = frontend(sw, objArgs)
            objectHeartbeat.stop()
            try? fm.removeItem(at: compileBusy)
            log("dep-build: \(u.package)/\(u.target.name): object compile rc=\(rc) in \(seconds(since: objectStart)), footprint \(footprint())")
            if rc != 0 {
                logCompilerFailure("\(u.package)/\(u.target.name) object", args: objArgs, rc: rc, output: out, log: log)
                if diedFromSignal(rc) { throw CompilerDied(package: u.package, target: u.target.name, phase: "object", signal: rc - 128) }
                throw ZipError(failure(package: u.package, target: u.target.name, phase: "object", output: out))
            }
            built.objects.append(obj)
            built.modules.append(u.target.name)
            } catch let died as CompilerDied {
                // The frontend died from a signal inside this package. Name it, drop it from the build, and keep
                // going: a package the toolchain cannot compile should cost that package, not the whole app.
                let why = "the Swift compiler died with signal \(died.signal) while building \(died.target) (\(died.phase)); this package is not supported by the bundled toolchain"
                unsupportedPackages[died.package] = why
                log("dep-build: \(died.package) is unsupported in this build: \(why)")
                log("dep-build: \(died.package) is left out; the app will fail to import it and say so, instead of crashing")
            }
            if let b = resourceBundle { built.bundles.append(b) }
            log("dep-build: \(u.package)/\(u.target.name): module and object built")
        }
        log("dep-build: \(built.modules.count) module(s) from \(pins.count) package(s): \(built.modules.joined(separator: ", "))")
        return built
    }

    /// Builds a package's C target: one object per source, plus a module map so Swift targets that depend on it
    /// can `import` it. This is the same shape SwiftPM uses: the target's public headers as an umbrella
    /// directory.
    private static func buildC(_ u: Unit, modulesDir: URL, objsDir: URL, tools t: ToolRunner, cModules: [String: BuiltC], binaries: [BinaryTargets.Framework], log: (String) -> Void) throws -> BuiltC {
        let fm = FileManager.default
        let mapDir = modulesDir.appendingPathComponent("\(u.target.name).mapdir", isDirectory: true)
        try? fm.createDirectory(at: mapDir, withIntermediateDirectories: true)
        let includeDir = u.includeDir ?? u.sources[0].deletingLastPathComponent()
        let map = mapDir.appendingPathComponent("module.modulemap")
        let text = "module \(u.target.name) {\n    umbrella \"\(includeDir.path)\"\n    export *\n}\n"
        do { try text.write(to: map, atomically: true, encoding: .utf8) }
        catch { throw ZipError("package \(u.package) target \(u.target.name): could not write a module map") }
        var objects: [URL] = []
        for src in u.sources {
            let obj = objsDir.appendingPathComponent("\(u.target.name)-\(src.deletingPathExtension().lastPathComponent).o")
            var args = ["-target", "arm64-apple-ios15.0", "-isysroot", t.sdk, "-resource-dir", t.resourceDir,
                        "-O1", "-Wno-everything", "-fmodules-disable-diagnostic-validation",
                        "-I", includeDir.path]
            // A C++ source is not C: it needs the standard the manifest declares and the C++ standard library.
            if PackageBuilder.cxxExtensions.contains(src.pathExtension) {
                args += ["-std=\(u.cxxStandard ?? "c++17")", "-stdlib=libc++"]
            }
            for d in u.cDefines { args += ["-D\(d)"] }
            // C targets may depend on other C targets; their headers are what the include path is for.
            for d in u.target.deps where !d.hasPrefix("product:") {
                if let cm = cModules[d] { args += ["-I", cm.includeDir.path] }
            }
            // And a binary target's headers reach a C target the same way.
            for f in binaries { if let h = f.headersDir { args += ["-I", h.path] } }
            args += ["-c", src.path, "-o", obj.path]
            let (rc, out) = t.cc(args)
            if rc != 0 {
                throw ZipError(failure(package: u.package, target: u.target.name, phase: "C object (\(src.lastPathComponent))", output: out))
            }
            objects.append(obj)
        }
        let cxxCount = u.sources.filter { PackageBuilder.cxxExtensions.contains($0.pathExtension) }.count
        let asmCount = u.sources.filter { ["s", "S"].contains($0.pathExtension) }.count
        log("dep-build: \(u.package)/\(u.target.name): C module built, \(objects.count) object(s) (\(cxxCount) C++, \(asmCount) assembly"
            + (cxxCount > 0 ? ", -std=\(u.cxxStandard ?? "c++17")" : "") + "), module map written")
        return BuiltC(mapPath: map, includeDir: includeDir, objects: objects)
    }

    /// A heartbeat for the compiler calls. The frontend runs in-process and hands its output back only when it
    /// returns, so a call that hangs and a call that was killed look identical in the log: nothing after the
    /// "starting" line. This writes one line every ten seconds while a call is in flight, with the app's
    /// footprint, so a hang shows as a run of lines with a flat footprint and a kill shows as the log simply
    /// stopping at the last one.
    final class CompileHeartbeat {
        private let label: String
        private let log: (String) -> Void
        private let start = Date()
        private let cpuAtStart = PackageBuilder.cpuSeconds()
        private var running = true
        private let lock = NSLock()
        /// `detail` lets a caller heartbeat something other than the footprint: the SDK warm-up reports the
        /// module cache, because "the PCMs are appearing" is the only progress there is to show.
        init(label: String, every: TimeInterval = 10, detail: (() -> String)? = nil, log: @escaping (String) -> Void) {
            self.label = label
            self.log = log
            let t = Thread { [weak self] in
                guard let self else { return }
                while self.alive {
                    Thread.sleep(forTimeInterval: every)
                    if !self.alive { break }
                    let secs = Int(Date().timeIntervalSince(self.start))
                    let body = detail?() ?? {
                        let cpu = PackageBuilder.cpuSeconds() - self.cpuAtStart
                        return "cpu +\(String(format: "%.0f", cpu))s, footprint \(PackageBuilder.footprint())"
                    }()
                    self.log("\(self.label): \(secs)s elapsed, \(body)")
                }
            }
            t.name = "compile-heartbeat"
            t.start()
        }
        private var alive: Bool {
            lock.lock(); defer { lock.unlock() }
            return running
        }
        func stop() {
            lock.lock(); running = false; lock.unlock()
        }
    }

    /// Written before a compiler call and removed after it returns, so the next launch can say whether the
    /// previous run ever came back from that call.
    private static var compileBusy: URL { SDKManager.root.appendingPathComponent("depcompile.busy") }

    /// Names the modules the compiler is working on right now. Both clang and the Swift frontend leave a lock file
    /// named `<Module>-<hash>.lock` (or `<Module>-<hash>.swiftmodule.lock`) beside the cache while they build that
    /// module, so the lock names are the only progress signal that moves between finished PCMs - and a count that
    /// sits still for fifteen minutes while the locks churn is otherwise indistinguishable from a stall.
    private static func buildingModules(_ dir: URL) -> String {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        var modules: [String] = []
        for name in names where name.contains(".lock") {
            var s = name
            if let r = s.range(of: ".swiftmodule.lock") { s = String(s[s.startIndex..<r.lowerBound]) }
            if let r = s.range(of: ".lock") { s = String(s[s.startIndex..<r.lowerBound]) }
            if let r = s.range(of: "-", options: .backwards) { s = String(s[s.startIndex..<r.lowerBound]) }
            if !s.isEmpty && !modules.contains(s) { modules.append(s) }
        }
        return modules.isEmpty ? "nothing locked" : modules.sorted().joined(separator: ", ")
    }

    /// Removes the module-cache lock files an interrupted build leaves behind, and returns how many it removed.
    /// Swift writes `Swift-<hash>.swiftmodule.lock` and `...lock-<hash>` beside the modules it is building; a lock
    /// whose writer is gone can make the next compile wait on a file nobody will ever release.
    private static func clearStaleLocks(_ dir: URL, log: (String) -> Void) -> Int {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        var cleared: [String] = []
        for name in names where name.contains(".lock") {
            if (try? fm.removeItem(at: dir.appendingPathComponent(name))) != nil { cleared.append(name) }
        }
        if !cleared.isEmpty {
            log("sdk warmup: cleared \(cleared.count) stale module-cache lock(s): \(cleared.sorted().joined(separator: ", "))")
        }
        return cleared.count
    }

    /// A failing frontend call used to leave nothing behind: its output was collected, only the first line that
    /// contained "error:" went into the thrown message, and the build log showed rc=1 with no reason at all.
    /// Print the exact argv and the whole output, before the failure propagates.
    private static func logCompilerFailure(_ label: String, args: [String], rc: Int32, output: String, log: (String) -> Void) {
        log("dep-build: \(label): rc=\(rc) - argv and output follow")
        log("  argv: " + args.joined(separator: " "))
        let lines = output.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.isEmpty { log("  (the frontend printed nothing)") }
        for line in lines.prefix(600) { log("  " + line) }
        if lines.count > 600 { log("  ... \(lines.count - 600) more line(s) not shown") }
    }

    /// The one place the package compile's arguments are built. Every frontend call that compiles package code
    /// uses it, so a flag added for one path cannot be missing from another. That drift is what made the warm-up
    /// build clang PCMs under a different fingerprint than the real compile, so the cache was never warmed while
    /// the log said it was.
    /// Paths the frontend sees must be the same *strings* the cache was built with, or the clang module context
    /// hash differs and every seeded PCM is invisible. The shipped cache is built with the SDK addressed relative
    /// to the toolchain directory; the app used absolute container paths, which carry the install's UUID. So every
    /// frontend call runs with the toolchain directory as its working directory and gets relative paths.
    static var frontendCWD: URL { SDKManager.root }

    private static func relative(_ path: String) -> String {
        let base = SDKManager.root.path + "/"
        return path.hasPrefix(base) ? String(path.dropFirst(base.count)) : path
    }

    /// Runs one in-process frontend call from the toolchain directory, restoring the previous one afterwards.
    private static func frontend(_ sw: @escaping ([String]) -> (Int32, String), _ args: [String]) -> (Int32, String) {
        let fm = FileManager.default
        let before = fm.currentDirectoryPath
        guard fm.changeCurrentDirectoryPath(SDKManager.root.path) else { return sw(args) }
        defer { _ = fm.changeCurrentDirectoryPath(before) }
        return sw(args)
    }


    /// `-package-name` must be stable within one build and identical for every target of the same package, or the
    /// `package` access level does not line up between them. The package identity is exactly that.
    private static func packageFlagName(_ identity: String) -> String {
        let cleaned = identity.map { $0.isLetter || $0.isNumber ? $0 : "_" }
        return cleaned.isEmpty ? "odpkg" : String(cleaned)
    }

    private static func commonArgs(moduleName: String, packageName: String = "odpkg", modulesDir: URL, cache: URL,
                                   t: ToolRunner, binaries: [BinaryTargets.Framework]) -> [String] {
        var a = ["-target", "arm64-apple-ios15.0", "-sdk", relative(t.sdk), "-resource-dir", relative(t.swiftResourceDir),
                 "-module-name", moduleName, "-swift-version", "5", "-enable-objc-interop",
                 // Same runtime assumption as the app: without this the object autolinks swiftCompatibility56
                 // and swiftCompatibilityPacks, which only Xcode's driver supplies. The two -disable-autolinking
                 // flags match the app compile so package objects link the same way it does.
                 "-runtime-compatibility-version", "none",
                 "-disable-autolinking-runtime-compatibility-dynamic-replacements",
                 "-disable-autolinking-runtime-compatibility-concurrency",
                 // Prefer the binary module over the interface that sits beside it. With the interface first the
                 // compiler type-checks Apple's stdlib interface in-process, which is minutes on a phone and
                 // segfaulted outright on the 26.2 subset (measured: rc=139, 156 MB peak, no message).
                 "-module-load-mode", "prefer-serialized",
                 // swift-log and others use the `package` access level, which needs a package name or the compile
                 // fails with "the package access level ... requires a package name".
                 "-package-name", packageName,
                 "-module-cache-path", relative(cache.path), "-I", relative(modulesDir.path),
                 // Ahead of the SDK: a binaries-only tree, so the compiler loads the module instead of
                 // rebuilding the interface that sits beside it in the subset.
                 "-I", relative(SDKManager.sdkPath + "/binmods"),
                 // Clang's PCM cache and its builtin headers, on every path: without the resource dir clang looks
                 // for stddef.h where our clang was built, and without the cache path it writes PCMs somewhere
                 // nobody reads, which is a cold importer on every single invocation.
                 "-Xcc", "-fmodules-cache-path=" + relative(cache.path), "-Xcc", "-isysroot", "-Xcc", relative(t.sdk),
                 "-Xcc", "-resource-dir", "-Xcc", relative(t.resourceDir)]
        for f in binaries where f.frameworkDir != nil { a += ["-F", relative(f.searchDir.path)] }
        for f in binaries { if let h = f.headersDir { a += ["-I", relative(h.path)] } }
        return a
    }

    /// A one-line fingerprint of the clang module cache: how many .pcm files it holds, their total size, the
    /// newest mtime, and the hash-named subdirectory clang builds them in. A duration cannot tell "read from
    /// disk" from "rebuilt"; this can. Unchanged count, mtime and subdirectory across a compile means the modules
    /// were read. A *different* subdirectory means clang treated the inputs as new and rebuilt every PCM from
    /// scratch, which is the difference between a one-time cost and a cost paid on every build.
    private static func cacheSnapshot(_ dir: URL) -> String {
        let fm = FileManager.default
        guard let en = fm.enumerator(atPath: dir.path) else { return "unreadable" }
        var n = 0, bytes = 0
        var newest = Date.distantPast
        for case let rel as String in en where rel.hasSuffix(".pcm") {
            guard let a = try? fm.attributesOfItem(atPath: dir.appendingPathComponent(rel).path) else { continue }
            n += 1
            bytes += (a[.size] as? NSNumber)?.intValue ?? 0
            if let m = a[.modificationDate] as? Date, m > newest { newest = m }
        }
        // Only directories: the cache also holds lock files and a timestamp, and listing those as if they were
        // hash directories made the line harder to read than the thing it exists to show.
        let subs = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey])) ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .map { $0.lastPathComponent }.sorted()
        let locks = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.contains(".lock") }.count
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        let where_ = subs.isEmpty ? "no subdir" : subs.joined(separator: "+")
        return "\(n) pcm in \(where_), \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)), newest \(n > 0 ? f.string(from: newest) : "none"), \(locks) lock(s)"
    }

    /// User+system CPU seconds for the whole process. Paired with the wall clock in the heartbeat it separates
    /// "the compiler is computing" (cpu ≈ wall) from "the compiler is blocked" (cpu much less than wall), which
    /// the footprint alone cannot do: a flat-ish footprint looks the same either way.
    private static func cpuSeconds() -> Double {
        var ru = rusage()
        guard getrusage(RUSAGE_SELF, &ru) == 0 else { return -1 }
        return Double(ru.ru_utime.tv_sec) + Double(ru.ru_utime.tv_usec) / 1e6
            + Double(ru.ru_stime.tv_sec) + Double(ru.ru_stime.tv_usec) / 1e6
    }

    /// Seconds since a start time, for the compile log lines: a stall is only diagnosable if the log says
    /// which of the two frontend calls it happened in and how long it had been running.
    private static func seconds(since t: Date) -> String { String(format: "%.1fs", Date().timeIntervalSince(t)) }

    /// The app's own physical footprint. A package compile runs in-process, so a compile that ends in a jetsam
    /// kill leaves no diagnostic behind; this number before and after says whether memory was the wall.
    private static func footprint() -> String {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { q in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), q, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return "unknown" }
        return ByteCountFormatter.string(fromByteCount: Int64(info.phys_footprint), countStyle: .memory)
    }

    /// Modules that only exist on other platforms. A source file's `#if canImport(...)` branches mention them, and
    /// the import scan cannot tell a false branch from a live one, so they are dropped by name as well as by the
    /// SDK check: warming `Android` on an iPhone costs minutes and can never produce anything.
    static let neverOnIOS: Set<String> = ["Android", "Glibc", "Musl", "WASILibc", "WinSDK", "ucrt", "wasi_pthread",
                                          "CRT", "MSVC", "Bionic", "CoreFoundationAndroid"]

    /// The modules a Swift target's sources import, deduplicated to root module names: `import Foundation`,
    /// `import class Foundation.NSObject` and `@testable import X` all name one module. Used for the preflight log
    /// line that says whether the SDK ships a binary module or only an interface, and for the warm-up's module set.
    static func importedModules(in sources: [URL]) -> [String] {
        var names = Set<String>()
        for s in sources {
            guard let text = try? String(contentsOf: s, encoding: .utf8) else { continue }
            for line in text.split(separator: "\n") {
                var t = line.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("@testable import ") {
                    t = String(t.dropFirst("@testable import ".count))
                } else if t.hasPrefix("import ") {
                    t = String(t.dropFirst("import ".count))
                } else {
                    continue
                }
                // `import class Foundation.NSObject` puts the module second.
                let parts = t.split(separator: " ").map(String.init)
                var name = parts.count > 1 ? parts[1] : (parts.first ?? "")
                if let dot = name.firstIndex(of: ".") { name = String(name[name.startIndex..<dot]) }
                name = name.trimmingCharacters(in: CharacterSet(charactersIn: ";{}()"))
                if !name.isEmpty { names.insert(name) }
            }
        }
        return names.sorted()
    }

    /// The first line of a compiler failure that names something, so the log says which package failed and why
    /// instead of printing a wall of diagnostics.
    private static func failure(package: String, target: String, phase: String, output: String) -> String {
        let lines = output.split(separator: "\n").map(String.init)
        let err = lines.first { $0.contains("error:") } ?? lines.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? "no output"
        return "package \(package) target \(target) failed to build its \(phase): \(err.trimmingCharacters(in: .whitespaces))"
    }

    /// Extensions this builder compiles. Assembly is in the list because a C library can be part of its own
    /// build: swift-crypto's BoringSSL has 123 .S files, and skipping them leaves symbols undefined.
    static let sourceExtensions: Set<String> = ["swift", "c", "m", "mm", "cc", "cpp", "cxx", "s", "S"]
    static let cxxExtensions: Set<String> = ["cc", "cpp", "cxx"]

    private static func sourceFiles(under dir: URL) -> [URL] {
        guard let en = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.isDirectoryKey]) else { return [] }
        var out: [URL] = []
        for case let u as URL in en where sourceExtensions.contains(u.pathExtension) { out.append(u) }
        return out.sorted { $0.path < $1.path }
    }

    /// Same-package dependencies first. A cycle is left in its discovery order and reported, rather than
    /// looping forever.
    private static func topological(_ targets: [PackageManifest.TargetInfo], package: String) -> [PackageManifest.TargetInfo] {
        var byName: [String: PackageManifest.TargetInfo] = [:]
        for t in targets { byName[t.name] = t }
        var done = Set<String>()
        var out: [PackageManifest.TargetInfo] = []
        func visit(_ t: PackageManifest.TargetInfo, _ depth: Int) {
            if done.contains(t.name) { return }
            if depth > 64 { return }
            done.insert(t.name)
            for d in t.deps where !d.hasPrefix("product:") {
                if let dep = byName[d] { visit(dep, depth + 1) }
            }
            out.append(t)
        }
        for t in targets { visit(t, 0) }
        return out
    }
}
