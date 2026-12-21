import Foundation

/// Builds a binary `Swift.swiftmodule` once, from the SDK subset's `Swift.swiftinterface`, at -Onone.
///
/// Why this exists: the SDK ships the standard library as an interface only (no binary module), so the
/// frontend SILGens the Swift module from that interface inside every compile. At -O that runs the
/// performance-diagnostics pass over the stdlib's `@_noLocks` entry points and reports
/// "Using type 'Int32' can cause metadata allocation or locks" as an error. Functions deserialized from
/// a binary module are skipped by that pass ("Don't rerun diagnostics on deserialized functions"), so a
/// prebuilt module both restores -O and removes the interface build from every compile.
///
/// The module is built with the interface's own module flags (minus the optimization level), so it is the
/// same module the loader would have produced itself, only unoptimized.
enum SwiftStdlibModule {
    static var moduleDir: String { SDKManager.sdkPath + "/usr/lib/swift/Swift.swiftmodule" }
    /// The slices Apple ships. Xcode 26's iOS SDK carries the stdlib as arm64e only, and its compiler maps that
    /// module onto an arm64 target, so the slice name must never be assumed.
    static let sliceNames = ["arm64-apple-ios.swiftmodule", "arm64e-apple-ios.swiftmodule"]
    /// The first slice actually on disk, or the arm64 path (the one we would write) when none is there.
    static var binary: String {
        for s in sliceNames {
            let p = moduleDir + "/" + s
            if FileManager.default.fileExists(atPath: p) { return p }
        }
        return moduleDir + "/" + sliceNames[0]
    }
    /// A directory holding nothing but binary modules, to put ahead of the SDK on the import path. With the
    /// interface beside the module the compiler prefers the interface and rebuilds it, which is minutes on a
    /// phone and crashed outright on the 26.2 subset; through this path the same default invocation loads the
    /// module in about three seconds on a cold cache.
    static var binarySearchPath: String? {
        let p = SDKManager.sdkPath + "/binmods"
        return FileManager.default.fileExists(atPath: p) ? p : nil
    }
    static var interfacePath: String { moduleDir + "/arm64-apple-ios.swiftinterface" }
    static var probeOK: URL { SDKManager.root.appendingPathComponent("swiftopt.ok") }
    /// Written when the module build itself failed, so later builds do not retry a minutes-long job.
    static var moduleFailed: URL { SDKManager.root.appendingPathComponent("swiftmod.off") }
    /// Written before the module build starts and removed after it finishes. If it is still there at launch,
    /// the build killed the app (the frontend runs in-process, so a stdlib module build can be jetsam-killed)
    /// and we must not try it again on this install.
    static var moduleBusy: URL { SDKManager.root.appendingPathComponent("swiftmod.busy") }
    static var probeFailed: URL { SDKManager.root.appendingPathComponent("swiftopt.off") }
    static let perfDiagnostic = "metadata allocation or locks"

    static var binaryPresent: Bool { FileManager.default.fileExists(atPath: binary) }

    // MARK: - Loader self-check
    //
    // A binary module is only usable if this compiler accepts it: the loader rejects a module whose
    // format version, compiler revision or target it does not recognise. A module built in CI by a
    // different compiler than the one on the phone can therefore be refused outright, and then every
    // compile fails. So we probe once per unpacked SDK, and if the loader refuses, we delete the
    // binaries and compile from the interface the way we did before they were shipped.
    static var selfCheckDone: URL { SDKManager.root.appendingPathComponent("swiftmod.checked") }
    static var selfCheckOK: URL { SDKManager.root.appendingPathComponent("swiftmod.loads") }
    static var selfCheckFailed: URL { SDKManager.root.appendingPathComponent("swiftmod.rejected") }

    /// Every binary SDK module that shipped in sdk.zip (Swift, Foundation, UIKit, ...), not just Swift.
    static func binaryModules() -> [String] {
        let fm = FileManager.default
        var out: [String] = []
        guard let en = fm.enumerator(atPath: SDKManager.sdkPath) else { return out }
        for case let rel as String in en where rel.hasSuffix(".swiftmodule") && rel.contains("-apple-ios") {
            out.append(SDKManager.sdkPath + "/" + rel)
        }
        return out
    }

    /// Module name for a shipped binary module path: ".../UIKit.swiftmodule/arm64-apple-ios.swiftmodule" -> UIKit.
    static func moduleName(of path: String) -> String {
        let dir = (path as NSString).deletingLastPathComponent
        let base = (dir as NSString).lastPathComponent
        return base.hasSuffix(".swiftmodule") ? String(base.dropLast(".swiftmodule".count)) : base
    }

    /// Drops one binary module, keeping its interface, so that module alone is built from source again.
    @discardableResult
    static func disableBinaryModule(at path: String) -> Bool {
        let fm = FileManager.default
        let ok = (try? fm.removeItem(atPath: path)) != nil
        try? fm.removeItem(at: selfCheckOK)
        return ok
    }

    /// Drops every binary module. Only used when the caller has decided the whole set is unusable.
    @discardableResult
    static func disableBinaryModules() -> Int {
        let fm = FileManager.default
        var n = 0
        for p in binaryModules() where (try? fm.removeItem(atPath: p)) != nil { n += 1 }
        try? fm.removeItem(at: selfCheckOK)
        return n
    }

    /// How many self-check rounds this unpacked SDK has already had. Bounded so a probe that keeps
    /// failing for an unclear reason cannot loop forever, and so a single inconclusive probe never
    /// writes the permanent "done" marker on its own.
    static var selfCheckAttempts: URL { SDKManager.root.appendingPathComponent("swiftmod.attempts") }

    static func bumpSelfCheckAttempts() -> Int {
        let fm = FileManager.default
        let cur = (try? String(contentsOf: selfCheckAttempts, encoding: .utf8)).flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
        let next = cur + 1
        try? Data(String(next).utf8).write(to: selfCheckAttempts)
        return next
    }

    /// Per-module verdict log, so the user's log shows which modules were checked and which were dropped.
    static func recordVerdict(_ line: String) {
        let f = SDKManager.root.appendingPathComponent("swiftmod.verdicts")
        let prev = (try? String(contentsOf: f, encoding: .utf8)) ?? ""
        try? Data((prev + line + "\n").utf8).write(to: f)
    }
    /// True only when the module is installed and an -O probe compile passed on this device.
    static var optimizationUsable: Bool {
        binaryPresent && FileManager.default.fileExists(atPath: probeOK.path)
    }

    private static func sizeString(_ path: String) -> String {
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        let n = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        return ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }

    /// The interface's `swift-module-flags:` line, which is exactly what the loader builds the module with.
    private static func interfaceFlags() -> [String]? {
        guard let text = try? String(contentsOfFile: interfacePath, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n").prefix(6) {
            guard line.hasPrefix("// swift-module-flags:") else { continue }
            let rest = line.dropFirst("// swift-module-flags:".count)
            return rest.split(separator: " ").map(String.init)
        }
        return nil
    }

    /// The recorded flags are driver-style; we invoke swift-frontend directly, which rejects -Xfrontend.
    /// Unwrap those pairs (keeping the argument the driver would have forwarded) and drop -driver-mode.
    private static func frontendStyle(_ flags: [String]) -> [String] {
        var out: [String] = []
        var i = 0
        while i < flags.count {
            let f = flags[i]
            if f == "-Xfrontend" {
                if i + 1 < flags.count { out.append(flags[i + 1]) }
                i += 2
                continue
            }
            if f == "-driver-mode" {
                i += 2
                continue
            }
            if f.hasPrefix("-driver-mode=") {
                i += 1
                continue
            }
            out.append(f)
            i += 1
        }
        return out
    }

    private static func unoptimized(_ flags: [String]) -> [String] {
        flags.filter { $0 != "-O" && $0 != "-Ounchecked" && $0 != "-Osize" }
    }

    /// Installs the binary module if it is missing. Returns true when it is on disk afterwards.
    @discardableResult
    static func ensureModule(log: (String) -> Void) -> Bool {
        let fm = FileManager.default
        if binaryPresent {
            log("Swift module: binary present (\(sizeString(binary))), interface build skipped")
            return true
        }
        if fm.fileExists(atPath: moduleFailed.path) {
            let why = (try? String(contentsOf: moduleFailed, encoding: .utf8)) ?? "failed earlier"
            log("Swift module: not built on this install (\(why)); staying at -Onone")
            return false
        }
        guard Toolchain.shared.swiftAvailable else {
            log("Swift module: no Swift compiler in this build; staying at -Onone")
            return false
        }
        guard fm.fileExists(atPath: interfacePath) else {
            log("Swift module: no interface in this SDK subset; staying at -Onone")
            return false
        }
        if fm.fileExists(atPath: moduleBusy.path) {
            log("Swift module: previous attempt killed the app (still busy at launch); not retrying, using fallback mode")
            try? Data("previous attempt crashed the app".utf8).write(to: moduleFailed)
            try? fm.removeItem(at: moduleBusy)
            return false
        }
        guard let raw = interfaceFlags() else {
            log("Swift module: interface has no swift-module-flags line; staying at -Onone")
            return false
        }
        log("Swift module: interface flags: " + raw.joined(separator: " "))
        let flags = unoptimized(frontendStyle(raw))
        log("Swift module: passing \(flags.count) frontend flags (driver wrappers unwrapped)")
        let tmp = SDKManager.root.appendingPathComponent("swiftmod.tmp")
        try? fm.removeItem(at: tmp)
        let outDir = tmp.appendingPathComponent("Swift.swiftmodule")
        try? fm.createDirectory(at: outDir, withIntermediateDirectories: true)
        let out = outDir.appendingPathComponent("arm64-apple-ios.swiftmodule")
        var args = ["swift-frontend", "-emit-module", "-parse-as-library",
                    "-emit-module-path", out.path,
                    "-module-cache-path", SDKManager.moduleCache.path,
                    "-sdk", SDKManager.sdkPath,
                    "-resource-dir", SDKManager.swiftResourceDir]
        args += flags
        // The diagnostic pass pipeline runs for every module; -sil-debug-serialization is the one mode that
        // skips it, so the module build cannot die on a stdlib body the way a normal compile does.
        args.append(interfacePath)
        log("Swift module: building binary module at -Onone from the interface (\(raw.count) flags)...")
        try? Data("building".utf8).write(to: moduleBusy)
        let t0 = Date()
        let (rc, output) = Toolchain.shared.swift(args)
        try? fm.removeItem(at: moduleBusy)
        guard rc == 0 else {
            log("Swift module: build failed (rc=\(rc)); staying at -Onone")
            for l in output.split(separator: "\n").suffix(8) { log("  " + l) }
            try? Data("interface build failed rc=\(rc)".utf8).write(to: moduleFailed)
            try? fm.removeItem(at: tmp)
            return false
        }
        do {
            try? fm.removeItem(atPath: binary)
            try fm.moveItem(at: out, to: URL(fileURLWithPath: binary))
        } catch {
            log("Swift module: could not install (\(error.localizedDescription)); staying at -Onone")
            try? Data("install failed".utf8).write(to: moduleFailed)
            try? fm.removeItem(at: tmp)
            return false
        }
        try? fm.removeItem(at: tmp)
        log(String(format: "Swift module: built in %.1fs, %@", Date().timeIntervalSince(t0), sizeString(binary)))
        return true
    }

    /// Compiles a small file at -O that forces an availability check, exercising the exact path that failed
    /// on device before we promise the user -O. Its Foundation import also drags in a second interface module.
    @discardableResult
    static func probe(log: (String) -> Void) -> Bool {
        let fm = FileManager.default
        guard binaryPresent, Toolchain.shared.swiftAvailable else { return false }
        let work = fm.temporaryDirectory.appendingPathComponent("swiftopt-\(UUID().uuidString.prefix(6))")
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let src = work.appendingPathComponent("probe.swift")
        let code = """
        import Foundation
        public func optProbe() -> String {
            if #available(iOS 16.0, *) { return ProcessInfo.processInfo.operatingSystemVersionString }
            return "old"
        }
        """
        try? code.write(to: src, atomically: true, encoding: .utf8)
        var args = ["swift-frontend", "-c", "-module-cache-path", SDKManager.moduleCache.path,
                    "-target", "arm64-apple-ios15.0", "-sdk", SDKManager.sdkPath,
                    "-resource-dir", SDKManager.swiftResourceDir,
                    "-module-name", "OptProbe", "-O", "-enable-objc-interop", "-swift-version", "5",
                    "-runtime-compatibility-version", "none",
                    "-disable-autolinking-runtime-compatibility-dynamic-replacements",
                    "-disable-autolinking-runtime-compatibility-concurrency",
                    "-Xcc", "-fmodules-cache-path=" + SDKManager.moduleCache.path,
                    "-Xcc", "-isysroot", "-Xcc", SDKManager.sdkPath,
                    "-Xcc", "-resource-dir", "-Xcc", SDKManager.resourceDir,
                    src.path, "-o", work.appendingPathComponent("probe.o").path]
        args.removeAll { $0.isEmpty }
        let t0 = Date()
        let (rc, output) = Toolchain.shared.swift(args)
        if rc == 0 {
            try? Data("ok".utf8).write(to: probeOK)
            try? fm.removeItem(at: probeFailed)
            log(String(format: "Swift -O probe: passed in %.1fs (binary module used, no performance diagnostics)", Date().timeIntervalSince(t0)))
            return true
        }
        markOptimizationOff(reason: "probe failed rc=\(rc)")
        for l in output.split(separator: "\n").suffix(10) { log("  " + l) }
        return false
    }

    /// Called when an -O build trips the stdlib performance diagnostic: stop offering -O until the app
    /// re-unpacks its toolchain, so the next build goes straight to -Onone instead of failing twice.
    static func markOptimizationOff(reason: String) {
        let fm = FileManager.default
        try? fm.removeItem(at: probeOK)
        try? Data(reason.utf8).write(to: probeFailed)
    }

    /// The on-device module build is off by default: the frontend runs in-process, and building the stdlib
    /// interface that way exceeded the app's memory budget on a phone. Compiles run at -Onone with
    /// a prebuilt module from CI instead. The optimized path belongs there, where memory is not the limit.
    static let enabledOnDevice = false

    /// What the compiler will actually load for `import Swift`, so the log proves it instead of us guessing.
    /// A binary module next to the interface wins; otherwise a cached build is reused; otherwise the
    /// frontend builds the module from the interface inside the compile, which is the expensive path.
    static func moduleSourceDescription() -> String {
        let fm = FileManager.default
        if let a = try? fm.attributesOfItem(atPath: binary), let n = a[.size] as? NSNumber {
            return "SDK binary module " + binary + " (" + ByteCountFormatter.string(fromByteCount: n.int64Value, countStyle: .file) + ")"
        }
        let cache = SDKManager.moduleCache.path
        if let items = try? fm.contentsOfDirectory(atPath: cache) {
            let mods = items.filter { $0.hasSuffix(".swiftmodule") }
            if !mods.isEmpty {
                return "module cache " + cache + ": " + mods.prefix(3).joined(separator: ", ") + (mods.count > 3 ? " (+\(mods.count - 3) more)" : "")
            }
        }
        if let why = try? String(contentsOf: selfCheckFailed, encoding: .utf8), !why.isEmpty {
            return "interface build inside the compile (the shipped binary module was rejected by the loader: " + why + ")"
        }
        return "interface build inside the compile (no binary or cached Swift module found)"
    }

    /// What the frontend will find for one imported module in this SDK subset, in the words the build log
    /// uses: a binary module it deserializes, or an interface it type-checks in-process during the compile.
    /// That second case is minutes of work on a phone and prints nothing while it runs, so a package build
    /// looks stalled; naming it per import is what turns the log into an answer. nil means this SDK has no
    /// Swift module of that name (a clang-only framework, or a module another package target provides).
    static func resolution(ofModule name: String) -> String? {
        let fm = FileManager.default
        let sdk = SDKManager.sdkPath
        let dirs = [sdk + "/usr/lib/swift/" + name + ".swiftmodule",
                    sdk + "/System/Library/Frameworks/" + name + ".framework/Modules/" + name + ".swiftmodule",
                    sdk + "/System/Library/PrivateFrameworks/" + name + ".framework/Modules/" + name + ".swiftmodule"]
        for d in dirs {
            for slice in sliceNames {
                let bin = d + "/" + slice
                if let a = try? fm.attributesOfItem(atPath: bin), let n = a[.size] as? NSNumber {
                    return "binary module shipped in the subset (" + ByteCountFormatter.string(fromByteCount: n.int64Value, countStyle: .file) + "); this line is a file check, not a load"
                }
            }
            let iface = d + "/arm64-apple-ios.swiftinterface"
            if let a = try? fm.attributesOfItem(atPath: iface), let n = a[.size] as? NSNumber {
                return "interface only, built in-process during this compile (" + ByteCountFormatter.string(fromByteCount: n.int64Value, countStyle: .file) + " of Swift)"
            }
        }
        let maps = [sdk + "/System/Library/Frameworks/" + name + ".framework/Modules/module.modulemap",
                    sdk + "/usr/include/" + name + "/module.modulemap"]
        for m in maps where fm.fileExists(atPath: m) { return "clang module (module map, nothing to build)" }
        return nil
    }

    /// Module build plus probe, once per unpacked toolchain. Returns whether -O may be used.
    static func prepare(log: (String) -> Void) -> Bool {
        if !enabledOnDevice {
            log("module step disabled: on-device build exceeds memory budget; compiling unoptimized")
            return false
        }
        let fm = FileManager.default
        guard ensureModule(log: log) else { return false }
        if fm.fileExists(atPath: probeOK.path) { return true }
        if fm.fileExists(atPath: probeFailed.path) {
            let why = (try? String(contentsOf: probeFailed, encoding: .utf8)) ?? "failed earlier"
            log("Swift: -O unavailable on this device (\(why)); building at -Onone")
            return false
        }
        if probe(log: log) { return true }
        log("Swift: -O probe failed, builds stay at -Onone")
        return false
    }
}
