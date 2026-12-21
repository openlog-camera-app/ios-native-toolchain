import Foundation

/// Builds one app extension into its own device executable. Kept apart from AppExtensions (which is pure
/// planning and bundling, and is self-tested on its own) because this needs the toolchain runner.
///
/// The flags mirror the app's own compile and link, because an appex is the same kind of device binary with a
/// different module name: same SDK, same target, same Swift runtime libraries.
enum AppExtensionBuilder {
    static func build(_ e: ExtensionPlan, tools t: ToolRunner, target: String, common: [String],
                      work: URL, depModulesDir: URL?, depObjects: [URL],
                      depFrameworks: [BinaryTargets.Framework], log: @escaping (String) -> Void) throws -> URL {
        let fm = FileManager.default
        let dir = work.appendingPathComponent("appex-\(IPAPackager.safeName(e.name).replacingOccurrences(of: " ", with: ""))", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var objs: [String] = []
        var ucommon = common
        for d in e.defines { ucommon += ["-D", d] }
        if let pre = e.prefixHeader, fm.fileExists(atPath: pre.path) { ucommon += ["-include", pre.path] }
        var idx = 0
        for src in e.sources {
            idx += 1
            let ext = src.pathExtension.lowercased()
            let obj = dir.appendingPathComponent("\(idx)-\(src.lastPathComponent).o").path
            let objcLike = ext == "m" || ext == "mm"
            let flags = e.fileFlags[src.path] ?? []
            var arcOrder: [Bool]
            if flags.contains("-fno-objc-arc") { arcOrder = [false] }
            else if flags.contains("-fobjc-arc") { arcOrder = [true] }
            else if let a = e.arc { arcOrder = [a] }
            else { arcOrder = [false] }
            if !objcLike { arcOrder = [false] }
            var ok = false
            var errs: [String] = []
            for (n, arc) in arcOrder.enumerated() {
                var args = ucommon
                if arc { args += ["-fobjc-arc"] }
                args += e.otherFlags + flags.filter { $0 != "-fno-objc-arc" && $0 != "-fobjc-arc" }
                if ext == "mm" || ext == "cpp" || ext == "cc" || ext == "cxx" { args += ["-std=gnu++17", "-stdlib=libc++"] }
                if ext == "m" || ext == "c" { args += ["-std=gnu11"] }
                args += ["-c", src.path, "-o", obj]
                log("appex \(e.name): clang \(src.lastPathComponent)" + (objcLike ? (arc ? " (ARC)" : " (MRC)") : ""))
                let (rc, out) = t.cc(args)
                if rc == 0 { ok = true; break }
                errs.append("--- errors compiling \(src.lastPathComponent) for extension \(e.name) (rc=\(rc)):\n" + out)
                if n + 1 < arcOrder.count { log("  failed, retrying with \(arcOrder[n + 1] ? "ARC" : "MRC")") }
            }
            if !ok { for err in errs { log(err) }; throw ZipError("extension \(e.name): compile failed: \(src.lastPathComponent)") }
            objs.append(obj)
        }
        if !e.swiftSources.isEmpty {
            guard let sw = t.sw else { throw ZipError("extension \(e.name) has \(e.swiftSources.count) Swift file(s) but this build has no Swift compiler") }
            let cache = work.appendingPathComponent("appex-modulecache", isDirectory: true)
            try? fm.createDirectory(at: cache, withIntermediateDirectories: true)
            let modName = IPAPackager.safeName(e.name).replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "-", with: "_")
            let sobj = dir.appendingPathComponent("\(modName).o").path
            let optFlag = SwiftStdlibModule.optimizationUsable ? "-O" : "-Onone"
            var sargs = ["swift-frontend", "-c", "-module-cache-path", cache.path, "-target", target, "-sdk", t.sdk,
                         "-resource-dir", t.swiftResourceDir, "-module-name", "-module-load-mode", "prefer-serialized", modName, optFlag, "-enable-objc-interop",
                         "-swift-version", "5", "-runtime-compatibility-version", "none",
                         "-disable-autolinking-runtime-compatibility-dynamic-replacements",
                         "-disable-autolinking-runtime-compatibility-concurrency",
                         "-Xcc", "-fmodules-cache-path=" + cache.path, "-Xcc", "-isysroot", "-Xcc", t.sdk,
                         "-Xcc", "-resource-dir", "-Xcc", t.resourceDir]
            if let bp = SwiftStdlibModule.binarySearchPath { sargs += ["-I", bp] }
            if let md = depModulesDir { sargs += ["-I", md.path] }
            for f in depFrameworks where f.frameworkDir != nil { sargs += ["-F", f.searchDir.path] }
            for f in depFrameworks { if let h = f.headersDir { sargs += ["-I", h.path] } }
            for d in e.headerDirs { sargs += ["-Xcc", "-I", "-Xcc", d.path] }
            // An extension has no top-level code of its own: its entry point is the extension point.
            sargs += ["-parse-as-library"]
            sargs += e.swiftSources.map { $0.path }
            sargs += ["-o", sobj]
            log("appex \(e.name): swift-frontend \(e.swiftSources.count) file(s), module \(modName) at \(optFlag)")
            let (src, sout) = sw(sargs)
            if !sout.isEmpty { log(sout) }
            if src != 0 { throw ZipError("extension \(e.name): Swift compile failed (rc=\(src))") }
            objs.append(sobj)
        }
        if objs.isEmpty { throw ZipError("extension \(e.name) has no sources to build") }
        let exeName = IPAPackager.safeName(e.name).replacingOccurrences(of: " ", with: "")
        let exe = dir.appendingPathComponent(exeName).path
        var largs: [String] = ["-arch", "arm64", "-platform_version", "ios", e.minOS, t.sdkVersion, "-syslibroot", t.sdk,
                               "-adhoc_codesign", "-headerpad_max_install_names", "-o", exe]
        largs += objs
        for o in depObjects { largs.append(o.path) }
        for f in depFrameworks where f.frameworkDir == nil { if let lib = f.staticLib { largs.append(lib.path) } }
        var rpaths: [String] = []
        for f in depFrameworks where f.frameworkDir != nil {
            largs += ["-F", f.searchDir.path, "-framework", f.name]
            if let rp = f.rpath, !rpaths.contains(rp) { rpaths.append(rp) }
        }
        for rp in rpaths { largs += ["-rpath", rp] }
        let crArchive = t.sdk + "/clang/lib/darwin/libclang_rt.ios.a"
        if fm.fileExists(atPath: crArchive) { largs += ["-L", t.sdk + "/clang/lib/darwin", "-lclang_rt.ios"] }
        if !e.swiftSources.isEmpty || !depObjects.isEmpty {
            let compatDir = t.sdk + "/usr/lib/swift/iphoneos"
            for lib in ["swiftCompatibility56", "swiftCompatibilityPacks"] {
                let archive = compatDir + "/lib" + lib + ".a"
                if fm.fileExists(atPath: archive) { largs.append(archive) }
            }
            if fm.fileExists(atPath: compatDir) { largs += ["-L", compatDir] }
        }
        largs += ["-lSystem", "-lobjc", "-lc++"]
        for f in e.ldFlags where f != "-lc++" && f != "-lobjc" && f != "-lSystem" { largs.append(f) }
        largs += ["-F", t.sdk + "/System/Library/Frameworks"]
        if !e.swiftSources.isEmpty {
            let swiftLibDir = t.sdk + "/usr/lib/swift"
            largs += ["-L", swiftLibDir, "-rpath", "/usr/lib/swift"]
            var want = ["swiftCore", "swift_Concurrency", "swiftos", "swiftObjectiveC", "swiftDispatch", "swiftDarwin"]
            for fw in e.frameworks { want.append("swift" + fw) }
            for fw in e.weakFrameworks { want.append("swift" + fw) }
            var added = Set<String>()
            for lib in want where added.insert(lib).inserted {
                if fm.fileExists(atPath: swiftLibDir + "/lib" + lib + ".tbd") { largs.append("-l" + lib) }
            }
        }
        for fw in e.frameworks { largs += ["-framework", fw] }
        for fw in e.weakFrameworks { largs += ["-weak_framework", fw] }
        let (lrc, lout) = t.ld(largs)
        if !lout.isEmpty { log(lout) }
        if lrc != 0 { throw ZipError("extension \(e.name): link failed (rc=\(lrc))") }
        let size = ((try? fm.attributesOfItem(atPath: exe))?[.size] as? NSNumber)?.intValue ?? 0
        if size == 0 { throw ZipError("extension \(e.name): link reported success but wrote no executable") }
        log("appex \(e.name): linked \(URL(fileURLWithPath: exe).lastPathComponent) (\(size) bytes)")
        return URL(fileURLWithPath: exe)
    }
}
