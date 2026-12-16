import Foundation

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
    static func build(pins: [DependencyResolver.Pin], work: URL, tools t: ToolRunner, cache: URL, log: (String) -> Void) throws -> Built {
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

        var built = Built(modulesDir: modulesDir)
        built.frameworks = binaries
        built.hasCXX = units.contains { u in u.sources.contains { PackageBuilder.cxxExtensions.contains($0.pathExtension) } }
        var cModules: [String: BuiltC] = [:]
        for u in units {
            let modulePath = modulesDir.appendingPathComponent("\(u.target.name).swiftmodule")
            var common = ["-target", "arm64-apple-ios15.0", "-sdk", t.sdk, "-resource-dir", t.swiftResourceDir,
                          "-module-name", u.target.name, "-swift-version", "5", "-enable-objc-interop",
                          // Same runtime assumption as the app: without this the object autolinks
                          // swiftCompatibility56 and swiftCompatibilityPacks, which only Xcode's driver supplies.
                          "-runtime-compatibility-version", "none",
                          "-module-cache-path", cache.path, "-I", modulesDir.path,
                          "-Xcc", "-fmodules-cache-path=" + cache.path, "-Xcc", "-isysroot", "-Xcc", t.sdk]
            // A binary framework's Swift module (or module map) is found through -F, not -I.
            for f in binaries where f.frameworkDir != nil { common += ["-F", f.searchDir.path] }
            // Headers from a binary slice, whether it is a framework or a bare archive: SwiftPM exposes them to
            // every target that depends on the binary, not only to Swift ones.
            for f in binaries { if let h = f.headersDir { common += ["-I", h.path] } }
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
            if u.language == .c {
                let builtC = try buildC(u, modulesDir: modulesDir, objsDir: objsDir, tools: t, cModules: cModules, binaries: binaries, log: log)
                cModules[u.target.name] = builtC
                for o in builtC.objects { built.objects.append(o) }
                built.modules.append(u.target.name)
                continue
            }
            var sources = u.sources.map { $0.path }
            var resourceBundle: URL?
            if !u.target.resources.isEmpty {
                // SwiftPM generates this accessor for a target with resources; without it a package that uses
                // Bundle.module does not compile at all, so the bundle and the accessor are made together.
                let bname = bundleName(package: u.package, target: u.target.name)
                let acc = work.appendingPathComponent("accessor-\(u.package)-\(u.target.name).swift")
                try accessorSource(bundleName: bname).write(to: acc, atomically: true, encoding: .utf8)
                sources.append(acc.path)
                resourceBundle = try makeBundle(name: bname, unit: u, dir: bundlesDir, log: log)
            }
            // A Swift target that depends on a C target in the same package imports it through the generated
            // module map, so that map and its include directory go on the clang importer's search path.
            for d in u.target.deps where !d.hasPrefix("product:") {
                if let cm = cModules[d] {
                    common += ["-Xcc", "-fmodule-map-file=\(cm.mapPath.path)", "-Xcc", "-I", "-Xcc", cm.includeDir.path]
                }
            }
            var moduleArgs = ["swift-frontend", "-emit-module", "-parse-as-library"] + common + ["-emit-module-path", modulePath.path] + sources
            var (rc, out) = sw(moduleArgs)
            if rc != 0 {
                throw ZipError(failure(package: u.package, target: u.target.name, phase: "module", output: out))
            }
            let obj = objsDir.appendingPathComponent("\(u.target.name).o")
            var objArgs = ["swift-frontend", "-c", "-parse-as-library"] + common + ["-o", obj.path] + sources
            (rc, out) = sw(objArgs)
            if rc != 0 {
                throw ZipError(failure(package: u.package, target: u.target.name, phase: "object", output: out))
            }
            built.objects.append(obj)
            built.modules.append(u.target.name)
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

    /// The first line of a compiler failure that names something, so the log says which package failed and why
    /// instead of printing a wall of diagnostics.
    /// `<package>_<target>.bundle`, the name SwiftPM gives a target's resource bundle.
    private static func bundleName(package: String, target: String) -> String {
        func clean(_ s: String) -> String { String(s.map { ($0.isLetter || $0.isNumber) ? $0 : "_" }) }
        return clean(package) + "_" + clean(target) + ".bundle"
    }

    /// The accessor SwiftPM generates for a target with resources, adapted to look beside the app bundle.
    private static func accessorSource(bundleName: String) -> String {
        """
        // Generated by the on-device builder: the resource bundle accessor SwiftPM would emit for this target.
        import Foundation

        extension Foundation.Bundle {
            static let module: Bundle = {
                let name = "\(bundleName)"
                let main = Bundle.main.bundleURL
                for dir in [main, main.appendingPathComponent("Frameworks")] {
                    if let b = Bundle(path: dir.appendingPathComponent(name).path) { return b }
                }
                fatalError("unable to find resource bundle \\(name)")
            }()
        }

        """
    }

    /// Copies a target's declared resources into its bundle. `process` flattens a directory into the bundle root
    /// the way SwiftPM does, `copy` keeps the directory as declared. Asset catalogs and storyboards are named as
    /// skipped: compiling them needs actool/ibtool, which do not exist on the device.
    private static func makeBundle(name: String, unit: Unit, dir: URL, log: (String) -> Void) throws -> URL {
        let fm = FileManager.default
        let base = unit.target.path.map { unit.packageDir.appendingPathComponent($0, isDirectory: true) }
            ?? unit.packageDir.appendingPathComponent("Sources/\(unit.target.name)", isDirectory: true)
        let bundle = dir.appendingPathComponent(name, isDirectory: true)
        try? fm.removeItem(at: bundle)
        try fm.createDirectory(at: bundle, withIntermediateDirectories: true)
        var copied = 0
        var skipped: [String] = []
        for r in unit.target.resources {
            let src = base.appendingPathComponent(r.path)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: src.path, isDirectory: &isDir) else {
                log("dep-resources: \(unit.package)/\(unit.target.name): \(r.rule)(\(r.path)) is not under \(base.lastPathComponent); skipped by name")
                continue
            }
            if !isDir.boolValue {
                let dest = bundle.appendingPathComponent(src.lastPathComponent)
                try? fm.removeItem(at: dest)
                if (try? fm.copyItem(at: src, to: dest)) != nil { copied += 1 }
                continue
            }
            guard let en = fm.enumerator(at: src, includingPropertiesForKeys: [.isDirectoryKey]) else { continue }
            for case let f as URL in en {
                if (try? f.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { continue }
                if ["xcassets", "storyboard", "xib", "xcstickers"].contains(f.pathExtension.lowercased()) {
                    skipped.append(f.lastPathComponent)
                    continue
                }
                var sub = String(f.path.dropFirst(src.path.count + 1))
                // .process flattens, but a localized .lproj directory has to survive: flattening it would leave
                // the .strings files at the root, where nothing looks for them.
                if r.rule != "copy", let r0 = sub.range(of: ".lproj/") {
                    sub = String(sub[r0.lowerBound...])
                }
                let rel = r.rule == "copy" ? "\(src.lastPathComponent)/\(sub)" : sub
                let dest = bundle.appendingPathComponent(rel)
                try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                if (try? fm.copyItem(at: f, to: dest)) != nil { copied += 1 }
            }
        }
        if !skipped.isEmpty {
            log("dep-resources: \(unit.package)/\(unit.target.name): \(skipped.count) file(s) need actool/ibtool, which this device does not have, so they are left out by name: \(skipped.prefix(5).joined(separator: ", "))")
        }
        log("dep-resources: \(unit.package)/\(unit.target.name): \(copied) file(s) copied into \(name)")
        return bundle
    }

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
