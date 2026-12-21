import Foundation

struct ToolRunner {
    var cc: ([String]) -> (Int32, String)
    var ld: ([String]) -> (Int32, String)
    var sw: (([String]) -> (Int32, String))? = nil
    var swiftResourceDir: String = ""
    var sdk: String
    var resourceDir: String
    var sdkVersion: String
}

enum ProjectBuilder {
    /// Compile + link + package a ProjectPlan. Returns the IPA URL.
    static func build(_ plan: ProjectPlan, tools t: ToolRunner, output: URL, work: URL, log: @escaping (String) -> Void) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        if !plan.swiftSources.isEmpty && t.sw == nil {
            log("note: \(plan.swiftSources.count) Swift file(s) skipped (Swift compiler is not bundled in this build)")
            if plan.sources.isEmpty { throw ZipError("This project is Swift-only; the on-device Swift compiler is not bundled in this build.") }
        }
        for n in plan.notes { log("note: " + n) }
        // Dependency support, stages 0 and 1: report what the project declares, then resolve each dependency to
        // an exact tag and commit and fetch its source. Building them is stage 2 and is not in this version.
        PackageManifest.report(projectRoot: plan.root, log: log)
        // A project can declare its packages in project.pbxproj instead of a root Package.swift; in that case
        // those references are the graph's starting point.
        let pbxDependencies: [PackageManifest.Dependency]? = plan.packageDependencies.isEmpty ? nil : plan.packageDependencies.map { entry in
            PackageManifest.Dependency(line: 0, url: entry.url, path: entry.path,
                                       requirement: entry.requirement, identity: entry.identity)
        }
        if let deps = pbxDependencies {
            log("deps: \(deps.count) package(s) declared in the project file: " + deps.map { "\($0.identity) (\($0.requirement.isEmpty ? "local" : $0.requirement))" }.joined(separator: ", "))
        }
        let depGraph = try DependencyResolver.resolve(projectRoot: plan.root, log: log, dependencies: pbxDependencies)
        if !depGraph.failed.isEmpty {
            throw ZipError("dependency resolution failed: " + depGraph.failed.joined(separator: "; "))
        }
        if !depGraph.pins.isEmpty {
            log("deps: \(depGraph.pins.count) package(s) resolved; they are built before the app compiles")
        }
        var plan = plan
        if let v = Double(plan.minOS.split(separator: ".").prefix(2).joined(separator: ".")), v < 12.0 { log("min iOS \(plan.minOS) raised to 12.0"); plan.minOS = "12.0" }
        // The shipped Swift modules are emitted at a fixed target. A project that asks for an older
        // deployment target cannot use them, and the failure then reads as "module rejected" rather than
        // "target too old". Clamp, and say so in the log.
        if SwiftStdlibModule.binaryPresent,
           let v = Double(plan.minOS.split(separator: ".").prefix(2).joined(separator: ".")), v < 15.0 {
            log("min iOS \(plan.minOS) raised to 15.0: the bundled Swift modules are built for iOS 15.0")
            plan.minOS = "15.0"
        }
        SDKPatches.apply(sdk: t.sdk, log: log)
        let target = "arm64-apple-ios\(plan.minOS)"
        // A build setting that never got resolved must not reach the frontend: the error it produces
        // ("unable to load standard library for target 'arm64-apple-ios$(...)") names the target, not the
        // setting, and reads like a toolchain fault. Fail here, where the cause is obvious.
        if ProjectScanner.isUnresolved(target) {
            throw ZipError("the deployment target is still an unresolved build setting (\(plan.minOS)); not passing it to swift-frontend")
        }
        var objs: [String] = []
        let t0 = Date()
        var common = ["-target", target, "-isysroot", t.sdk, "-resource-dir", t.resourceDir, "-O1",
                      "-Wno-everything", "-fmodules-disable-diagnostic-validation",
                      "-Wno-error", "-Wno-implicit-function-declaration", "-Wno-incompatible-pointer-types", "-Wno-int-conversion",
                      "-Wno-return-type", "-Wno-implicit-int", "-Wno-deprecated-non-prototype", "-Wno-incompatible-function-pointer-types",
                      "-Wno-error=implicit-function-declaration", "-Wno-error=int-conversion", "-Wno-error=incompatible-pointer-types"]
        for d in plan.headerDirs { common += ["-I", d.path] }
        let aliasDir = work.appendingPathComponent("aliases")
        try fm.createDirectory(at: aliasDir, withIntermediateDirectories: true)
        let nAlias = HeaderAliases.generate(root: plan.root, includeDirs: plan.headerDirs, aliasDir: aliasDir, log: log)
        if nAlias > 0 { common += ["-I", aliasDir.path] }
        var units = [BuildUnit(name: plan.name, sources: plan.sources, fileFlags: plan.fileFlags, defines: plan.defines, prefixHeader: plan.prefixHeader, arc: plan.arc, otherFlags: plan.otherFlags)]
        units += plan.libs
        var idx = 0
        for unit in units {
          if units.count > 1 { log("target \(unit.name): \(unit.sources.count) file(s)") }
          var ucommon = common
          for d in unit.defines { ucommon += ["-D", d] }
          if let pre = unit.prefixHeader, fm.fileExists(atPath: pre.path) { ucommon += ["-include", pre.path] }
          for src in unit.sources {
            idx += 1
            let ext = src.pathExtension.lowercased()
            let obj = work.appendingPathComponent("\(idx)-\(src.lastPathComponent).o").path
            let objcLike = ext == "m" || ext == "mm"
            let flags = unit.fileFlags[src.path] ?? []
            // ARC decision: per-file flag wins, then target setting. Xcode's default for an unset setting is MRC, so an
            // xcodeproj project never retries in the other mode. Only the settings-less fallback scan tries both.
            var arcOrder: [Bool]
            if flags.contains("-fno-objc-arc") { arcOrder = [false] }
            else if flags.contains("-fobjc-arc") { arcOrder = [true] }
            else if let a = unit.arc { arcOrder = [a] }
            else { arcOrder = plan.kind == "fallback" ? [true, false] : [false] }
            if !objcLike { arcOrder = [false] }
            var errs: [String] = []
            var ok = false
            for (n, arc) in arcOrder.enumerated() {
                var args = ucommon
                if arc { args += ["-fobjc-arc"] }
                args += unit.otherFlags + flags.filter { $0 != "-fno-objc-arc" && $0 != "-fobjc-arc" }
                if ext == "mm" || ext == "cpp" || ext == "cc" || ext == "cxx" { args += ["-std=gnu++17", "-stdlib=libc++"] }
                if ext == "m" || ext == "c" { args += ["-std=gnu11"] }
                args += ["-c", src.path, "-o", obj]
                log("clang \(src.lastPathComponent)" + (objcLike ? (arc ? " (ARC)" : " (MRC)") : ""))
                let (rc, out) = t.cc(args)
                if rc == 0 { if !out.isEmpty && n == 0 { log(out) }; ok = true; break }
                errs.append("--- errors compiling \(src.lastPathComponent) as \(arc ? "ARC" : "MRC") (rc=\(rc)):\n" + out)
                if n + 1 < arcOrder.count { log("  failed, retrying with \(arcOrder[n + 1] ? "ARC" : "MRC")") }
            }
            if !ok { for e in errs { log(e) }; throw ZipError("compile failed: \(src.lastPathComponent)") }
            objs.append(obj)
          }
        }
        var depModulesDir: URL? = nil
        var depObjects: [URL] = []
        var depFrameworks: [BinaryTargets.Framework] = []
        var depHasCXX = false
        var depBundles: [URL] = []
        if !plan.swiftSources.isEmpty, let sw = t.sw {
            let t1 = Date()
            // #Preview only registers a preview, so the whole declaration can go before compiling. Strip it
            // first, then look for the macros that genuinely cannot be handled here.
            var compileSources: [URL] = []
            var scanTexts: [(String, String)] = []
            var previewCount = 0
            var previewUnhandled: [String] = []
            for (idx, f) in plan.swiftSources.enumerated() {
                guard let text = try? String(contentsOf: f, encoding: .utf8) else {
                    compileSources.append(f); continue
                }
                let r = PreviewStripper.strip(text)
                scanTexts.append((f.lastPathComponent, r.text))
                if r.removedLines.isEmpty && r.unhandledLines.isEmpty { compileSources.append(f); continue }
                for ln in r.removedLines { log("preview: \(f.lastPathComponent):\(ln): removed #Preview declaration") }
                for ln in r.unhandledLines { previewUnhandled.append("\(f.lastPathComponent):\(ln)") }
                previewCount += r.removedLines.count
                let dst = work.appendingPathComponent(String(format: "strip-%02d-%@", idx, f.lastPathComponent))
                if (try? r.text.write(to: dst, atomically: true, encoding: .utf8)) != nil {
                    compileSources.append(dst)
                } else {
                    log("WARN could not write a stripped copy of \(f.lastPathComponent); compiling it as it is")
                    compileSources.append(f)
                }
            }
            if previewCount > 0 { log("preview: removed \(previewCount) #Preview declaration(s); they have no effect on the built app") }
            if !previewUnhandled.isEmpty { log("preview: left in place, could not be matched cleanly: " + previewUnhandled.joined(separator: ", ")) }
            // Macros need swift-syntax, which this toolchain build does not include. Fail early with one clear message.
            let macroRE = try! NSRegularExpression(pattern: #"(@(Observable|Model|Query|Entry|Previewable|Test|Suite|ObservationTracked|ObservationIgnored|DebugDescription|Generable|Guide|TaskLocal|CasePathable)\b|#(Predicate|Expression|expect|require|externalMacro|Playground)\b)"#)
            var hits: [String] = []
            for (name, text) in scanTexts {
                for (i, line) in text.components(separatedBy: "\n").enumerated() {
                    let code = line.components(separatedBy: "//")[0]
                    if let m = macroRE.firstMatch(in: code, range: NSRange(code.startIndex..., in: code)), let r = Range(m.range, in: code) {
                        hits.append("\(name):\(i + 1): \(code[r])")
                    }
                }
            }
            if !hits.isEmpty {
                for h in hits.prefix(12) { log("macro use: " + h) }
                throw ZipError("Swift macros are not supported in this build of the toolchain (found \(hits.count) use(s), e.g. \(hits[0])). Remove them, or use the non-macro equivalent (e.g. ObservableObject/@Published instead of @Observable).")
            }
            let sobj = work.appendingPathComponent("swift-module.o").path
            let mod = IPAPackager.safeName(plan.name).filter { $0.isLetter || $0.isNumber || $0 == "_" }
            let modName = mod.isEmpty || mod.first!.isNumber ? "App" + mod : mod
            // Keyed by the bundled sdk.zip: modules built from one SDK's interfaces must never be reused
            // against another's. This used to be a single shared odmodcache directory.
            let cacheBase = SDKManager.moduleCache
            try? fm.createDirectory(at: cacheBase, withIntermediateDirectories: true)
            var cacheCleared = false
            log("module cache: \(cacheBase.path)")
            // Packages first, in their own dependency order, so the app can be compiled against their modules.
            if !depGraph.pins.isEmpty {
                let builtDeps = try PackageBuilder.build(pins: depGraph.pins, work: work, tools: t, cache: cacheBase, projectImports: PackageBuilder.importedModules(in: plan.swiftSources), log: log)
                depModulesDir = builtDeps.modulesDir
                depObjects = builtDeps.objects
                depFrameworks = builtDeps.frameworks
                depHasCXX = builtDeps.hasCXX
                depBundles = builtDeps.bundles
            }
            // Self-check every shipped binary module, one probe per module, once per unpacked SDK (bounded
            // to three rounds). Two rules matter here: a module the loader refuses is dropped on its own,
            // never the whole set, and a probe that fails without a loader diagnostic is treated as
            // inconclusive, so the module is kept and the check retries on the next build instead of
            // permanently discarding a module that may be fine. A rejected Foundation or UIKit must not
            // pass silently either, which is why this loops over every module and not just Swift.
            if !FileManager.default.fileExists(atPath: SwiftStdlibModule.selfCheckDone.path) {
                let modules = SwiftStdlibModule.binaryModules()
                if !modules.isEmpty, SwiftStdlibModule.bumpSelfCheckAttempts() <= 3 {
                    var inconclusive = 0
                    for path in modules {
                        let name = SwiftStdlibModule.moduleName(of: path)
                        let pf = work.appendingPathComponent("swiftmodprobe-\(name).swift")
                        try? "import \(name)\npublic func _odModuleProbe() {}\n".write(to: pf, atomically: true, encoding: .utf8)
                        let po = work.appendingPathComponent("swiftmodprobe-\(name).o").path
                        // Same clang flags as a real compile. Without them each probe built the SDK's C modules in
                        // clang's default cache, which the build never reads: up to 55 cold importer runs, invisible
                        // in every timing, and nothing shared with the compile that follows.
                        let pargs = ["swift-frontend", "-c", "-module-cache-path", cacheBase.path, "-target", target, "-sdk", t.sdk,
                                     "-resource-dir", t.swiftResourceDir, "-module-name", "OdModuleProbe\(name)", "-Onone",
                                     "-enable-objc-interop", "-swift-version", "5", "-runtime-compatibility-version", "none",
                                     "-Xcc", "-fmodules-cache-path=" + cacheBase.path, "-Xcc", "-isysroot", "-Xcc", t.sdk,
                                     "-Xcc", "-resource-dir", "-Xcc", t.resourceDir,
                                     pf.path, "-o", po]
                        let (prc, pout) = sw(pargs)
                        if prc == 0 {
                            SwiftStdlibModule.recordVerdict("\(name): ok")
                            continue
                        }
                        let first = pout.split(separator: "\n").first.map(String.init) ?? "rc=\(prc)"
                        let loaderRefusal = pout.contains("cannot load module") || pout.contains("created by a different version")
                            || pout.contains("malformed compiled module") || pout.contains("is not supported by the compiler")
                        if loaderRefusal {
                            SwiftStdlibModule.recordVerdict("\(name): REJECTED \(first)")
                            _ = SwiftStdlibModule.disableBinaryModule(at: path)
                            log("module self-check: \(name) rejected by the loader (\(first)); removed that module only")
                            log("sdk module \(name): " + (SwiftStdlibModule.resolution(ofModule: name) ?? "not in this SDK anymore"))
                        } else {
                            SwiftStdlibModule.recordVerdict("\(name): inconclusive \(first)")
                            log("module self-check: \(name) probe failed without a loader diagnostic (\(first)); keeping it, will retry")
                            inconclusive += 1
                        }
                    }
                    if inconclusive == 0 {
                        try? Data().write(to: SwiftStdlibModule.selfCheckOK)
                        try? Data().write(to: SwiftStdlibModule.selfCheckDone)
                        log("module self-check: every shipped module was accepted")
                        log("sdk module Swift: " + (SwiftStdlibModule.resolution(ofModule: "Swift") ?? "not in this SDK"))
                    } else {
                        log("module self-check: \(inconclusive) module(s) inconclusive, will retry on the next build")
                    }
                }
            }
            let useOpt = SwiftStdlibModule.optimizationUsable
            let optFlag = useOpt ? "-O" : "-Onone"
            var sargs = ["swift-frontend", "-c", "-module-cache-path", cacheBase.path, "-target", target, "-sdk", t.sdk, "-resource-dir", t.swiftResourceDir,
                         "-module-name", modName, optFlag, "-enable-objc-interop", "-swift-version", "5",
                         // Every remark names what the compiler actually did with each module: `loaded module
                         // 'Swift'; source: ...swiftmodule` means the binary was deserialized, while `rebuilding
                         // module 'Swift' from interface` means minutes of work on a phone. Without this line a
                         // slow first build in the field is undiagnosable, and the log otherwise says nothing.
                         "-Rmodule-loading",
                         "-module-load-mode", "prefer-serialized",
                         "-runtime-compatibility-version", "none",
                         "-disable-autolinking-runtime-compatibility-dynamic-replacements",
                         "-disable-autolinking-runtime-compatibility-concurrency",
                         "-Xcc", "-fmodules-cache-path=" + cacheBase.path, "-Xcc", "-isysroot", "-Xcc", t.sdk, "-Xcc", "-resource-dir", "-Xcc", t.resourceDir]
            if let bp = SwiftStdlibModule.binarySearchPath { sargs += ["-I", bp] }
            if let md = depModulesDir { sargs += ["-I", md.path] }
            for f in depFrameworks where f.frameworkDir != nil { sargs += ["-F", f.searchDir.path] }
            // A binary slice's public headers reach the app the same way a package's do.
            for f in depFrameworks { if let h = f.headersDir { sargs += ["-I", h.path] } }
            for d in plan.headerDirs { sargs += ["-Xcc", "-I", "-Xcc", d.path] }
            if !plan.swiftSources.contains(where: { $0.lastPathComponent == "main.swift" }) { sargs += ["-parse-as-library"] }
            sargs += compileSources.map { $0.path }
            sargs += ["-o", sobj]
            // No -sil-debug-serialization anywhere: it puts the module build into the Mandatory Debug
            // Serialization pipeline, which traps on the stdlib's SIL on device. With a prebuilt module the
            // stdlib is never built here; without one the interface build is expected to fail with the
            // performance diagnostic, which is a clean error rather than a trap.
            log("swift-frontend: \(plan.swiftSources.count) file(s), module \(modName) at \(optFlag)" + (useOpt ? " (prebuilt stdlib module)" : " (interface build; binary Swift module \(SwiftStdlibModule.binaryPresent ? "present but not certified" : "absent"))"))
            log("swift args: " + sargs.dropFirst().joined(separator: " "))
            log("swift module source: " + SwiftStdlibModule.moduleSourceDescription())
            var (src, sout) = sw(sargs)
            if !sout.isEmpty { log(sout) }
            if src != 0 && optFlag == "-O" {
                // -O needs the prebuilt stdlib module. If the interface build ran instead (or another interface
                // module tripped the same performance pass), fall back to -Onone so the build still lands.
                if sout.contains(SwiftStdlibModule.perfDiagnostic) {
                    SwiftStdlibModule.markOptimizationOff(reason: "-O build hit the stdlib performance diagnostic")
                }
                log("swift: -O build failed, retrying at -Onone")
                let alt = sargs.map { $0 == "-O" ? "-Onone" : $0 }
                (src, sout) = sw(alt)
                if !sout.isEmpty { log(sout) }
            }
            if src != 0 && !cacheCleared {
                // A cache truncated by a jetsam or a full disk fails every Swift build identically until the
                // SDK happens to change. Clear it once and retry before reporting a compile failure.
                let cacheish = ["module cache", "ModuleCache", "module file", "could not build module",
                                "unable to load module", "PCM", "malformed", "signature mismatch"]
                if cacheish.contains(where: { sout.localizedCaseInsensitiveContains($0) }) {
                    cacheCleared = true
                    log("swift: compile failed with a module-cache diagnostic, clearing the cache and retrying once")
                    log("swift: this clears the clang PCM cache as well as the Swift modules (they are one directory), so the next build's package compiles will be cold")
                    try? fm.removeItem(at: cacheBase)
                    try? fm.createDirectory(at: cacheBase, withIntermediateDirectories: true)
                    (src, sout) = sw(sargs)
                    if !sout.isEmpty { log(sout) }
                }
            }
            if src != 0 { throw ZipError("Swift compile failed (rc=\(src))") }
            objs.append(sobj)
            log(String(format: "swift compiled in %.2fs", Date().timeIntervalSince(t1)))
        }
        log(String(format: "compiled %d file(s) in %.2fs", objs.count, Date().timeIntervalSince(t0)))
        let exeName = IPAPackager.safeName(plan.name).replacingOccurrences(of: " ", with: "")
        let exe = work.appendingPathComponent(exeName).path
        // ld64.lld only ad-hoc signs arm64 macOS and simulator output, so a device link produces a binary
        // with no LC_CODE_SIGNATURE at all. -adhoc_codesign puts one there and headerpad leaves room for a
        // sideload tool to replace it; without the padding an in-place signer has nowhere to write.
        var largs: [String] = ["-arch", "arm64", "-platform_version", "ios", plan.minOS, t.sdkVersion, "-syslibroot", t.sdk,
                               "-adhoc_codesign", "-headerpad_max_install_names", "-o", exe]
        largs += objs
        // Package objects are linked into the app binary; the packages are static libraries in effect.
        for o in depObjects { largs.append(o.path) }
        // A package with C++ in it needs the C++ runtime on the line; nothing else adds it for us.
        if depHasCXX {
            largs += ["-lc++"]
            log("link: package objects include C++, linking -lc++")
        }
        // Prebuilt binaries from binaryTargets. A static slice is just another archive on the line; a dynamic
        // one needs its framework found at load time, hence the rpath.
        for f in depFrameworks {
            if f.frameworkDir == nil, let lib = f.staticLib { largs.append(lib.path) }
        }
        var rpaths: [String] = []
        for f in depFrameworks where f.frameworkDir != nil {
            largs += ["-F", f.searchDir.path, "-framework", f.name]
            // Only an @rpath install name needs one, and only once however many frameworks ask for it.
            if let rp = f.rpath, !rpaths.contains(rp) { rpaths.append(rp) }
        }
        for rp in rpaths { largs += ["-rpath", rp] }
        // compiler-rt is what clang adds implicitly to every device link. Without it the inlined Swift
        // availability helper has no definition for __isPlatformVersionAtLeast: no stub in the SDK declares
        // that symbol, which the build log proves with a grep and an nm.
        let crArchive = t.sdk + "/clang/lib/darwin/libclang_rt.ios.a"
        if fm.fileExists(atPath: crArchive) {
            largs += ["-L", t.sdk + "/clang/lib/darwin", "-lclang_rt.ios"]
            log("link: compiler-rt from \(crArchive)")
        } else {
            log("WARN compiler-rt is not in the SDK subset; a Swift link may fail on __isPlatformVersionAtLeast")
        }
        // Back-deployment compatibility libraries. A package object compiled without
        // -runtime-compatibility-version none autolinks swiftCompatibility56 and swiftCompatibilityPacks, which
        // Xcode's driver adds from the SDK's Swift runtime directory. We call ld64.lld ourselves, so nothing adds
        // them and _swift_FORCE_LOAD$_swiftCompatibility56 goes undefined. Same shape as the compiler-rt fix:
        // name them, log what was found, and say so when the SDK subset does not carry them.
        if !depObjects.isEmpty || !plan.swiftSources.isEmpty {
            let compatDir = t.sdk + "/usr/lib/swift/iphoneos"
            var foundCompat: [String] = []
            var missingCompat: [String] = []
            for lib in ["swiftCompatibility56", "swiftCompatibilityPacks"] {
                let archive = compatDir + "/lib" + lib + ".a"
                if fm.fileExists(atPath: archive) { largs.append(archive); foundCompat.append(lib) } else { missingCompat.append(lib) }
            }
            if fm.fileExists(atPath: compatDir) { largs += ["-L", compatDir] }
            log("link: compatibility libraries " + (foundCompat.isEmpty ? "none found in \(compatDir)" : "from \(compatDir): " + foundCompat.joined(separator: ", ")))
            if !missingCompat.isEmpty { log("link: not in this SDK: " + missingCompat.joined(separator: ", ")) }
        }
        largs += ["-lSystem", "-lobjc", "-lc++"]
        for f in plan.ldFlags where f != "-lc++" && f != "-lobjc" && f != "-lSystem" { largs.append(f) }
        // Framework search path. Without it every -framework, including the ones Swift autolinks, is
        // "auto-linked framework not found".
        largs += ["-F", t.sdk + "/System/Library/Frameworks"]
        if !plan.swiftSources.isEmpty {
            // We invoke the frontend and the linker ourselves, so the libraries a driver would have added
            // have to be named here: libswiftCore is what ___isPlatformVersionAtLeast comes from, and
            // each framework with a Swift overlay has its own libswift<Framework>.tbd.
            let swiftLibDir = t.sdk + "/usr/lib/swift"
            largs += ["-L", swiftLibDir, "-rpath", "/usr/lib/swift"]
            var want = ["swiftCore", "swift_Concurrency", "swiftos", "swiftObjectiveC", "swiftDispatch", "swiftDarwin"]
            for fw in plan.frameworks { want.append("swift" + fw) }
            for fw in plan.weakFrameworks { want.append("swift" + fw) }
            var added = Set<String>()
            for lib in want where added.insert(lib).inserted {
                if fm.fileExists(atPath: swiftLibDir + "/lib" + lib + ".tbd") { largs.append("-l" + lib) }
            }
            log("swift runtime libs linked: " + added.filter { fm.fileExists(atPath: swiftLibDir + "/lib" + $0 + ".tbd") }.sorted().joined(separator: ", "))
        }
        for fw in plan.frameworks { largs += ["-framework", fw] }
        for fw in plan.weakFrameworks { largs += ["-weak_framework", fw] }
        let (lrc, lout) = t.ld(largs)
        if !lout.isEmpty { log(lout) }
        if lrc != 0 { throw ZipError("link failed (rc=\(lrc))") }
        // A link that reports success and writes nothing (or an empty file) used to be packaged as an app.
        let exeSize = ((try? fm.attributesOfItem(atPath: exe))?[.size] as? NSNumber)?.intValue ?? 0
        if exeSize <= 0 { throw ZipError("link reported success but produced no executable at \(exeName)") }

        // Info.plist: start from the project's, force the keys the loader needs
        var info: [String: Any] = [:]
        if let ip = plan.infoPlist {
            if let d = try? Data(contentsOf: ip),
               let p = try PropertyListSerialization.propertyList(from: d, options: [], format: nil) as? [String: Any] {
                info = p
            } else {
                // A plist the project names but we cannot read used to be replaced by a generated one in
                // silence, so the app shipped without its own keys and nothing said why.
                log("WARN the project's Info.plist at \(ip.path) could not be read; generating one instead")
            }
        } else {
            log("note: the project has no INFOPLIST_FILE; generating an Info.plist from the project's settings")
        }
        // A project with no usable identifier used to fall back to the builder's own, so the built app could
        // replace NativeIPA. The fallback now lives in its own namespace, and the log says which was used.
        let resolvedID = plan.resolvedBundleID
        if resolvedID != plan.bundleID {
            log("bundle id: \(plan.bundleID.isEmpty ? "(none in the project)" : plan.bundleID + " is not a valid identifier") -> \(resolvedID)")
        }
        func sub(_ v: Any) -> Any {
            guard let s = v as? String else { return v }
            return s.replacingOccurrences(of: "$(EXECUTABLE_NAME)", with: exeName).replacingOccurrences(of: "$(PRODUCT_NAME)", with: plan.name)
                .replacingOccurrences(of: "$(PRODUCT_BUNDLE_IDENTIFIER)", with: resolvedID).replacingOccurrences(of: "${PRODUCT_NAME}", with: plan.name)
                .replacingOccurrences(of: "${PRODUCT_BUNDLE_IDENTIFIER}", with: resolvedID)
                .replacingOccurrences(of: "$(PRODUCT_NAME:rfc1034identifier)", with: ProjectPlan.rfc1034(plan.name)).replacingOccurrences(of: "${EXECUTABLE_NAME}", with: exeName)
                .replacingOccurrences(of: "$(MARKETING_VERSION)", with: "1.0").replacingOccurrences(of: "$(CURRENT_PROJECT_VERSION)", with: "1")
                .replacingOccurrences(of: "$(DEVELOPMENT_LANGUAGE)", with: "en")
        }
        info = info.mapValues(sub)
        info["CFBundleExecutable"] = exeName
        info["CFBundleIdentifier"] = resolvedID
        info["CFBundleName"] = info["CFBundleName"] ?? plan.name
        info["CFBundlePackageType"] = "APPL"
        info["CFBundleInfoDictionaryVersion"] = "6.0"
        info["CFBundleVersion"] = info["CFBundleVersion"] ?? "1"
        info["CFBundleShortVersionString"] = info["CFBundleShortVersionString"] ?? "1.0"
        info["MinimumOSVersion"] = plan.minOS
        info["CFBundleSupportedPlatforms"] = ["iPhoneOS"]
        info["DTPlatformName"] = "iphoneos"
        info["LSRequiresIPhoneOS"] = true
        info["UIDeviceFamily"] = info["UIDeviceFamily"] ?? [1, 2]
        if info["UILaunchStoryboardName"] == nil && info["UILaunchScreen"] == nil { info["UILaunchScreen"] = [String: Any]() }
        // Nothing here compiles a storyboard, so any reference to one is a launch crash waiting. The old
        // code removed three top-level keys only, and only when it had found storyboards to begin with; a
        // UISceneStoryboardFile nested inside UIApplicationSceneManifest survived.
        var droppedRefs = 0
        func dropStoryboardRefs(_ v: Any) -> Any {
            if var d = v as? [String: Any] {
                for (k, val) in d {
                    if k == "UISceneStoryboardFile" || k.hasPrefix("NSMainNibFile") || k == "UIMainStoryboardFile" {
                        d.removeValue(forKey: k); droppedRefs += 1
                    } else {
                        d[k] = dropStoryboardRefs(val)
                    }
                }
                return d
            }
            if let a = v as? [Any] { return a.map(dropStoryboardRefs) }
            return v
        }
        info = dropStoryboardRefs(info) as? [String: Any] ?? info
        if droppedRefs > 0 { log("Info.plist: removed \(droppedRefs) storyboard/nib reference(s); this build does not compile them") }
        // UIRequiredDeviceCapabilities is copied verbatim from the project. armv7 in an arm64-only binary is
        // an install rejection on a device that has none.
        if let caps = info["UIRequiredDeviceCapabilities"] as? [String] {
            let kept = caps.filter { $0 != "armv7" && $0 != "armv7s" }
            if kept.count != caps.count { log("Info.plist: dropped \(caps.count - kept.count) 32-bit device capability requirement(s)"); info["UIRequiredDeviceCapabilities"] = kept }
        }

        let w = ZipWriter()
        let app = "Payload/\(IPAPackager.safeName(plan.name)).app"
        w.addDirectory("Payload"); w.addDirectory(app)
        var copied = Set<String>()
        func addRes(_ u: URL, rel: String) {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: u.path, isDirectory: &isDir) else { return }
            if isDir.boolValue {
                guard let en = fm.enumerator(at: u, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
                for case let f as URL in en {
                    if (try? f.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { continue }
                    let sub = String(f.path.dropFirst(u.path.count + 1))
                    if copied.insert("\(rel)/\(sub)").inserted, let d = try? Data(contentsOf: f) { w.addFile("\(app)/\(rel)/\(sub)", data: d) }
                }
            } else if copied.insert(rel).inserted, let d = try? Data(contentsOf: u) { w.addFile("\(app)/\(rel)", data: d) }
        }
        // Resource bundles from package targets: each goes into the .app root under its own name, which is where
        // the generated Bundle.module accessor looks for it.
        for b in depBundles {
            for (rel, d) in ResourceBundles.entries(of: b) where copied.insert(rel).inserted {
                w.addFile("\(app)/\(rel)", data: d)
            }
        }
        // App extension targets: each is built into its own executable and embedded as PlugIns/<name>.appex with
        // its own Info.plist and resources. Xcode fails a build whose extension cannot be built, so this does too,
        // and the log names the extension and the exact error rather than shipping an app missing a piece of itself.
        for e in plan.extensions {
            for n in e.notes { log("appex \(e.name): " + n) }
            if e.sources.isEmpty && e.swiftSources.isEmpty { throw ZipError("app extension \(e.name) has no sources in the project file; nothing to build") }
            let appex = AppExtensions.plugInPath(name: e.name)
            let exeName = IPAPackager.safeName(e.name).replacingOccurrences(of: " ", with: "")
            let exe = try AppExtensionBuilder.build(e, tools: t, target: target, common: common, work: work,
                                                    depModulesDir: depModulesDir, depObjects: depObjects,
                                                    depFrameworks: depFrameworks, log: log)
            var srcInfo: Data? = nil
            if let ip = e.infoPlist { srcInfo = try? Data(contentsOf: ip) }
            let (infoData, infoNotes) = try AppExtensions.infoPlist(source: srcInfo, name: e.name, bundleID: e.bundleID,
                                                                    executable: exeName, minOS: e.minOS,
                                                                    productType: e.productType, sdkName: t.sdkVersion)
            for n in infoNotes { log("appex \(e.name): " + n) }
            var res: [(String, Data)] = []
            for r in e.resources {
                let parent = r.deletingLastPathComponent().lastPathComponent
                let rel = parent.hasSuffix(".lproj") ? "\(parent)/\(r.lastPathComponent)" : r.lastPathComponent
                if let d = try? Data(contentsOf: r) { res.append((rel, d)) }
            }
            if !e.storyboards.isEmpty { log("appex \(e.name): \(e.storyboards.count) storyboard/xib file(s) skipped: no nib compiler on device") }
            if !e.xcassets.isEmpty { log("appex \(e.name): \(e.xcassets.count) asset catalog(s) skipped: no actool on device") }
            if e.entitlements != nil { log("appex \(e.name): the target declares entitlements; this toolchain has no codesign step, so they are left to the installer") }
            for (path, data, mode) in try AppExtensions.entries(appex: appex, executableName: exeName, executable: exe, infoPlist: infoData, extra: res) where copied.insert(path).inserted {
                w.addFile("\(app)/\(path)", data: data, mode: mode)
            }
            log("appex \(e.name): embedded at \(app)/\(appex)")
        }
        for r in plan.resources {
            if r.lastPathComponent == "Info.plist" { continue }
            // keep .lproj parent so localized strings land in the right place
            let parent = r.deletingLastPathComponent().lastPathComponent
            addRes(r, rel: parent.hasSuffix(".lproj") ? "\(parent)/\(r.lastPathComponent)" : r.lastPathComponent)
        }
        // Stage B hooks: storyboard->nib and asset catalog compilation (added by ResourceCompilers)
        let rc = try ResourceCompilers.process(plan: plan, info: &info, log: log)
        for (name, data) in rc.files { if copied.insert(name).inserted { w.addFile("\(app)/\(name)", data: data) } }
        let infoData = try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
        w.addFile("\(app)/Info.plist", data: infoData)
        w.addFile("\(app)/PkgInfo", data: Data("APPL????".utf8))
        w.addFile("\(app)/\(exeName)", data: try Data(contentsOf: URL(fileURLWithPath: exe)), mode: 0o755)
        // A dynamic slice has to travel inside the bundle. Its signature, if it has one, is left exactly as the
        // package shipped it: this toolchain links with ld64.lld and has no codesign step, so the only thing it
        // can honestly do is say what it found and leave nested signing to whatever installs the app.
        for f in depFrameworks where f.isDynamic {
            guard let fwDir = f.frameworkDir else { continue }
            // The binary keeps the mode the package shipped; everything else is data. Relative paths come from
            // path components, so a symlinked or canonicalized temporary directory cannot confuse them.
            let binaryRelative = Array(fwDir.pathComponents.dropFirst(fwDir.deletingLastPathComponent().pathComponents.count))
            var count = 0
            guard let en = fm.enumerator(at: fwDir, includingPropertiesForKeys: [.isDirectoryKey]) else {
                throw ZipError("dep-binary: \(f.name).framework cannot be read from \(fwDir.path), so it cannot be embedded")
            }
            for case let file as URL in en {
                if (try? file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { continue }
                guard let d = try? Data(contentsOf: file) else {
                    throw ZipError("dep-binary: \(f.name).framework has an unreadable file at \(file.lastPathComponent); embedding it would produce a broken framework")
                }
                let parts = Array(file.pathComponents.dropFirst(fwDir.deletingLastPathComponent().pathComponents.count))
                let exec = parts == binaryRelative
                w.addFile("\(app)/Frameworks/\(parts.joined(separator: "/"))", data: d, mode: exec ? 0o755 : 0o644)
                count += 1
            }
            log("dep-binary: embedded Frameworks/\(f.name).framework (\(count) file(s)) exactly as the package shipped it, binary mode 755; this toolchain has no codesign step, so nested signing is left to the installer")
        }
        try? fm.removeItem(at: output)
        try w.finish().write(to: output)
        let sz = (try? fm.attributesOfItem(atPath: output.path)[.size] as? Int) ?? 0
        log("IPA written: \(output.lastPathComponent) (\(sz) bytes)")
        // Entitlements: what each target declares, and what of that only a provisioning profile can authorise.
        // The plist is written beside the IPA for the signer, because the IPA itself cannot carry entitlements:
        // they live in the code signature, and this toolchain does not create one.
        var declared: [Entitlements.Declared] = [Entitlements.read(plan.entitlements, target: plan.name, bundleID: resolvedID)]
        for e in plan.extensions { declared.append(Entitlements.read(e.entitlements, target: e.name, bundleID: e.bundleID)) }
        for d in declared {
            Entitlements.report(d, log: log)
            if let data = try? Entitlements.plist(d) {
                let side = output.deletingLastPathComponent().appendingPathComponent("entitlements-" + IPAPackager.safeName(d.target).replacingOccurrences(of: " ", with: "") + ".plist")
                if (try? data.write(to: side)) != nil {
                    log("entitlements: wrote \(side.lastPathComponent) beside the IPA for the signer")
                }
            }
        }
        return output
    }
}

/// Resource compilers: storyboard/xib -> nib, xcassets -> loose files. Filled in by later stages.
enum ResourceCompilers {
    struct Result { var files: [(String, Data)] = [] }
    static func process(plan: ProjectPlan, info: inout [String: Any], log: (String) -> Void) throws -> Result {
        var r = Result()
        // Asset catalogs (minimal actool): AppIcon/imagesets -> loose PNGs, icon keys.
        for cat in plan.xcassets { AssetCatalog.compile(cat, into: &r.files, info: &info, log: log) }
        if !plan.storyboards.isEmpty {
            log("note: \(plan.storyboards.count) storyboard/xib file(s): nib compiler not implemented yet; storyboard keys removed from Info.plist")
            info.removeValue(forKey: "UIMainStoryboardFile")
            info.removeValue(forKey: "UIMainStoryboardFile~ipad")
            info.removeValue(forKey: "UILaunchStoryboardName")
            if info["UILaunchScreen"] == nil { info["UILaunchScreen"] = [String: Any]() }
        }
        return r
    }
}

/// Minimal actool replacement: copies image sets as loose PNGs named by image-set name (works for UIImage imageNamed:), and
/// picks the largest AppIcon PNG as CFBundleIcons file entries.
enum AssetCatalog {
    static func compile(_ cat: URL, into files: inout [(String, Data)], info: inout [String: Any], log: (String) -> Void) {
        let fm = FileManager.default
        guard let en = fm.enumerator(at: cat, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
        var nsets = 0
        var iconFiles: [String] = []
        for case let u as URL in en where u.lastPathComponent == "Contents.json" {
            let dir = u.deletingLastPathComponent()
            guard let d = try? Data(contentsOf: u), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let imgs = j["images"] as? [[String: Any]] else { continue }
            let ext = dir.pathExtension
            if ext == "imageset" {
                let base = String(dir.lastPathComponent.dropLast(9))
                for im in imgs {
                    guard let fn = im["filename"] as? String, let data = try? Data(contentsOf: dir.appendingPathComponent(fn)) else { continue }
                    if let idiom = im["idiom"] as? String, idiom == "mac" { continue }
                    if let app = im["appearances"] as? [[String: Any]], !app.isEmpty { continue }
                    let scale = (im["scale"] as? String) ?? "1x"
                    let fe = (fn as NSString).pathExtension
                    let suffix = scale == "1x" ? "" : "@" + scale
                    let name = base + suffix + "." + fe
                    if !files.contains(where: { $0.0 == name }) { files.append((name, data)); }
                }
                nsets += 1
            } else if ext == "appiconset" {
                for im in imgs {
                    guard let fn = im["filename"] as? String, let data = try? Data(contentsOf: dir.appendingPathComponent(fn)) else { continue }
                    let name = "AppIcon-" + fn
                    files.append((name, data)); iconFiles.append(name)
                }
            }
        }
        if !iconFiles.isEmpty {
            let names = iconFiles.map { String($0.dropLast(4)) }
            info["CFBundleIcons"] = ["CFBundlePrimaryIcon": ["CFBundleIconFiles": names, "CFBundleIconName": "AppIcon"]]
        }
        log("asset catalog \(cat.lastPathComponent): \(nsets) image set(s), \(iconFiles.count) app icon file(s) copied as loose files (no Assets.car)")
    }
}

/// Compatibility patches to the bundled SDK headers (compile-time only, never touches runtime ABI).
/// Legacy ObjC code (cocos2d etc.) sends `rotation` to an `id`; without Xcode's module visibility clang picks
/// UIFocusMovementHint's `CGVector rotation` and errors. Dropping that one declaration restores the old behavior.
enum SDKPatches {
    static func apply(sdk: String, log: (String) -> Void) {
        stripInterfaceOptimization(sdk: sdk, log: log)
        let path = sdk + "/System/Library/Frameworks/UIKit.framework/Headers/UIFocusMovementHint.h"
        guard var text = try? String(contentsOfFile: path, encoding: .utf8), text.contains("CGVector rotation") else { return }
        text = text.split(separator: "\n", omittingEmptySubsequences: false).filter { !$0.contains("CGVector rotation") }.joined(separator: "\n")
        do { try text.write(toFile: path, atomically: true, encoding: .utf8); log("sdk patch: removed UIFocusMovementHint.rotation (id-dispatch ambiguity)") } catch {}
    }

    /// An interface module is built with the flags recorded in its own `swift-module-flags:` line, and those
    /// carry -O. That is what makes the stdlib's @_noLocks entry points trip the performance diagnostic on
    /// device no matter what optimization level the client asks for, so drop the optimization level from every
    /// recorded flag list. The module then builds unoptimized, and the client's own -O still optimizes the code
    /// it inlines from it.
    static func stripInterfaceOptimization(sdk: String, log: (String) -> Void) {
        let fm = FileManager.default
        guard let en = fm.enumerator(atPath: sdk) else { return }
        var patched = 0
        for case let rel as String in en where rel.hasSuffix(".swiftinterface") {
            let full = sdk + "/" + rel
            guard let text = try? String(contentsOfFile: full, encoding: .utf8),
                  let r = text.range(of: "// swift-module-flags:") else { continue }
            let lineEnd = text[r.upperBound...].firstIndex(of: "\n") ?? text.endIndex
            let line = String(text[r.lowerBound..<lineEnd])
            var flags = line.dropFirst("// swift-module-flags:".count).split(separator: " ").map(String.init)
            let before = flags.count
            flags.removeAll { $0 == "-O" || $0 == "-Ounchecked" || $0 == "-Osize" }
            guard flags.count != before else { continue }
            let newLine = "// swift-module-flags: " + flags.joined(separator: " ")
            let out = text.replacingCharacters(in: r.lowerBound..<lineEnd, with: newLine)
            if (try? out.write(toFile: full, atomically: true, encoding: .utf8)) != nil { patched += 1 }
        }
        if patched > 0 { log("sdk patch: dropped -O from the recorded module flags in \(patched) interface(s)") }
    }
}
