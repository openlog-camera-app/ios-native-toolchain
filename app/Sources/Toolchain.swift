import Foundation

/// Loads the in-process clang+lld library (odcc.framework) with dlopen so the app still launches if it is missing.
final class Toolchain {
    typealias Fn = @convention(c) (Int32, UnsafePointer<UnsafePointer<CChar>?>?, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32
    typealias VerFn = @convention(c) () -> UnsafePointer<CChar>?
    static let shared = Toolchain()
    private var cc: Fn?
    private var ld: Fn?
    private var sw: Fn?
    private(set) var swiftError: String?
    private(set) var version = "not loaded"
    private(set) var swiftVersion = "not loaded"
    private(set) var loadError: String?

    init() {
        let path = (Bundle.main.privateFrameworksPath ?? "") + "/odcc.framework/odcc"
        guard FileManager.default.fileExists(atPath: path) else { loadError = "odcc.framework is not bundled in this build"; return }
        guard let h = dlopen(path, RTLD_NOW) else { loadError = "dlopen failed: " + String(cString: dlerror()); return }
        guard let a = dlsym(h, "odcc_cc"), let b = dlsym(h, "odcc_ld") else { loadError = "odcc symbols missing"; return }
        cc = unsafeBitCast(a, to: Fn.self)
        ld = unsafeBitCast(b, to: Fn.self)
        let sp = (Bundle.main.privateFrameworksPath ?? "") + "/odswift.framework/odswift"
        if FileManager.default.fileExists(atPath: sp) {
            if let sh = dlopen(sp, RTLD_NOW) { if let f = dlsym(sh, "odswift_run") { sw = unsafeBitCast(f, to: Fn.self) } else { swiftError = "odswift_run missing" } }
            else { swiftError = "odswift dlopen failed: " + String(cString: dlerror()) }
        } else { swiftError = "odswift.framework is not bundled in this build" }
        if let v = dlsym(h, "odcc_version") { version = String(cString: unsafeBitCast(v, to: VerFn.self)()!) }
        if let sh = dlopen(sp, RTLD_NOW), let v = dlsym(sh, "odswift_version") { swiftVersion = String(cString: unsafeBitCast(v, to: VerFn.self)()!) }
    }

    var swiftAvailable: Bool { sw != nil }
    func swift(_ args: [String]) -> (Int32, String) {
        guard let f = sw else { return (97, swiftError ?? "Swift compiler unavailable") }
        return call(f, args)
    }
    var available: Bool { cc != nil && ld != nil }

    private func call(_ fn: Fn, _ args: [String]) -> (Int32, String) {
        var cstrs: [UnsafePointer<CChar>?] = args.map { UnsafePointer(strdup($0)) }
        defer { for p in cstrs { free(UnsafeMutablePointer(mutating: p)) } }
        var log: UnsafeMutablePointer<CChar>? = nil
        let rc = cstrs.withUnsafeBufferPointer { fn(Int32(args.count), $0.baseAddress, &log) }
        let s = log.map { String(cString: $0) } ?? ""
        free(log)
        return (rc, s)
    }

    func compile(_ args: [String]) -> (Int32, String) {
        guard let f = cc else { return (97, loadError ?? "toolchain unavailable") }
        return call(f, args)
    }
    func link(_ args: [String]) -> (Int32, String) {
        guard let f = ld else { return (97, loadError ?? "toolchain unavailable") }
        return call(f, args)
    }
}
