import Foundation

struct SourceFile: Identifiable, Hashable { var id = UUID(); var name: String; var text: String }

struct BuildRequest {
    var appName: String
    var bundleID: String
    var files: [SourceFile]
    var minOS = "15.0"
    var extraFrameworks = ["Foundation", "UIKit", "CoreGraphics", "QuartzCore"]
    var optimization = "-O1"
}

enum NativeBuilder {
    static func build(_ req: BuildRequest, log: @escaping (String) -> Void) throws -> URL {
        let tc = Toolchain.shared
        guard tc.available else { throw ZipError("Toolchain unavailable: \(tc.loadError ?? "unknown")") }
        try SDKManager.ensure(log: log)
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("build-\(UUID().uuidString.prefix(8))")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let sdk = SDKManager.sdkPath
        let target = "arm64-apple-ios\(req.minOS)"
        var objs: [String] = []
        let t0 = Date()
        for f in req.files {
            let ext = (f.name as NSString).pathExtension.lowercased()
            guard ["c", "m", "mm", "cpp", "cc"].contains(ext) else { log("skip \(f.name)"); continue }
            let src = work.appendingPathComponent(f.name)
            try f.text.write(to: src, atomically: true, encoding: .utf8)
            let obj = work.appendingPathComponent(f.name + ".o").path
            var args = ["-target", target, "-isysroot", sdk, "-resource-dir", SDKManager.resourceDir,
                        "-fobjc-arc", req.optimization, "-c", src.path, "-o", obj]
            if ext == "mm" || ext == "cpp" || ext == "cc" { args += ["-std=gnu++17", "-stdlib=libc++"] }
            log("clang \(f.name) ...")
            let (rc, out) = tc.compile(args)
            if !out.isEmpty { log(out) }
            if rc != 0 { throw ZipError("compile failed (\(f.name), rc=\(rc))") }
            objs.append(obj)
        }
        if objs.isEmpty { throw ZipError("no compilable source files") }
        log(String(format: "compiled %d file(s) in %.2fs", objs.count, Date().timeIntervalSince(t0)))
        let exeName = IPAPackager.safeName(req.appName).replacingOccurrences(of: " ", with: "")
        let exe = work.appendingPathComponent(exeName).path
        var largs = ["-arch", "arm64", "-platform_version", "ios", req.minOS, SDKManager.sdkVersion,
                     "-syslibroot", sdk, "-adhoc_codesign", "-headerpad_max_install_names",
                     "-o", exe] + objs + ["-lSystem", "-lobjc", "-lc++"]
        for fw in req.extraFrameworks { largs += ["-framework", fw] }
        let t1 = Date()
        log("lld link ...")
        let (lrc, lout) = tc.link(largs)
        if !lout.isEmpty { log(lout) }
        if lrc != 0 { throw ZipError("link failed (rc=\(lrc))") }
        let size = (try? fm.attributesOfItem(atPath: exe)[.size] as? Int) ?? 0
        log(String(format: "linked %@ (%d bytes) in %.2fs", exeName, size, Date().timeIntervalSince(t1)))
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let ipa = docs.appendingPathComponent(IPAPackager.safeName(req.appName) + ".ipa")
        let spec = AppBundleSpec(name: req.appName, bundleID: plan.resolvedBundleID, executable: exeName, minOS: req.minOS)
        if plan.resolvedBundleID != req.bundleID { log("bundle id: \(req.bundleID.isEmpty ? "(none in the project)" : req.bundleID + " is not a valid identifier") -> \(plan.resolvedBundleID)") }
        try IPAPackager.packageNativeApp(executable: URL(fileURLWithPath: exe), spec: spec, output: ipa)
        let isz = (try? fm.attributesOfItem(atPath: ipa.path)[.size] as? Int) ?? 0
        log("IPA written: \(ipa.lastPathComponent) (\(isz) bytes)")
        return ipa
    }

    static func buildProject(dir: URL, log: @escaping (String) -> Void) throws -> URL {
        let tc = Toolchain.shared
        guard tc.available else { throw ZipError("Toolchain unavailable: \(tc.loadError ?? "unknown")") }
        try SDKManager.ensure(log: log)
        let plan = ProjectScanner.scan(dir)
        log("project: \(plan.name) [\(plan.kind)] bundle=\(plan.bundleID) min iOS \(plan.minOS); \(plan.sources.count + plan.libs.reduce(0) { $0 + $1.sources.count }) C/ObjC, \(plan.swiftSources.count) Swift, \(plan.storyboards.count) storyboard/xib, \(plan.xcassets.count) asset catalog(s)")
        if !plan.swiftSources.isEmpty { _ = SwiftStdlibModule.prepare(log: log) }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("pbuild-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: work) }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let out = docs.appendingPathComponent(IPAPackager.safeName(plan.name) + ".ipa")
        let tools = ToolRunner(cc: { tc.compile($0) }, ld: { tc.link($0) }, sw: tc.swiftAvailable ? { tc.swift($0) } : nil, swiftResourceDir: SDKManager.swiftResourceDir, sdk: SDKManager.sdkPath, resourceDir: SDKManager.resourceDir, sdkVersion: SDKManager.sdkVersion)
        return try ProjectBuilder.build(plan, tools: tools, output: out, work: work, log: log)
    }
}
