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

    /// The compiler recurses deeply on real code, and the stack it gets decides whether it lives.
    /// Measured on swift-log 1.18.0's Logging target, same subset and flags: 512 KB, 1 MB and 8 MB stacks all end
    /// in SIGSEGV (rc=139), a 64 MB stack compiles it cleanly. Apple's own 6.2.4 frontend manages in 8 MB, so this
    /// is our build's appetite, not the code's; the app controls the thread it hands the compiler, so it gives it
    /// room. The pages are only committed as they are touched, so a large stack costs address space, not memory.
    static let compilerStackBytes = 64 * 1024 * 1024

    private func call(_ fn: Fn, _ args: [String]) -> (Int32, String) {
        var result: (Int32, String) = (139, "the compiler call did not return")
        let done = DispatchSemaphore(value: 0)
        let work = {
            // What the thread actually got, not what we asked for: Thread.stackSize must be set before start, a
            // failed creation is silent, and a call that runs on an existing thread keeps that thread's size.
            let actual = pthread_get_stacksize_np(pthread_self())
            // The whole invocation goes into the crash marker's buffer as well as the log line: if this call
            // traps, the marker has to be able to say what the compiler was asked to do.
            CrashMarker.setInvocation(args)
            CrashMarker.note("compiler call: thread=\(pthread_self()) stack_bytes=\(actual) requested=\(Toolchain.compilerStackBytes) args=\(args.first ?? "?")")
            var cstrs: [UnsafePointer<CChar>?] = args.map { UnsafePointer(strdup($0)) }
            defer { for p in cstrs { free(UnsafeMutablePointer(mutating: p)) } }
            var log: UnsafeMutablePointer<CChar>? = nil
            let rc = cstrs.withUnsafeBufferPointer { fn(Int32(args.count), $0.baseAddress, &log) }
            let s = log.map { String(cString: $0) } ?? ""
            free(log)
            result = (rc, s)
            done.signal()
        }
        // Already on a thread with room (the build runs off the main thread with this stack size): call directly
        // rather than nesting another thread for every compile.
        if Thread.current.stackSize >= Toolchain.compilerStackBytes {
            work()
            return result
        }
        let t = Thread(block: work)
        t.stackSize = Toolchain.compilerStackBytes
        t.start()
        done.wait()
        return result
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
