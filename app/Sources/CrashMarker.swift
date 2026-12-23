import Foundation

/// A crash marker that survives the process, and that records enough for the crash to be diagnosed off-device.
///
/// The compiler runs in-process, so a signal inside it kills the app with no message and the build log simply
/// stops. This installs a handler on an alternate signal stack (a stack overflow cannot run a handler on the
/// stack it just overflowed) that writes one CRASH line and then restores the default action and re-raises.
///
/// The first version of this file re-raised with the signal number alone, which threw away the only evidence
/// there is: the siginfo block (signo, errno, code, and the faulting address), the faulting instruction
/// pointer, and what the compiler had been asked to do. A device crash report then showed a SIGTRAP inside
/// Sema with no way to say which address or which invocation, so this line now carries all of it.
///
/// Everything the handler touches is a plain C buffer or an integer: a Swift String, Array or object is not
/// safe to touch while a signal is being handled, because the allocation it lives in may be mid-mutation.
enum CrashMarker {
    private static let markerPath: String = {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("build-logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("crash-marker.log").path
    }()

    static func install() {
        crashFd = open(markerPath, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        guard crashFd >= 0 else { return }
        // Fixed buffers, allocated once, so the handler never allocates.
        if let raw = calloc(1, invocationCap) { invocationBuf = raw.assumingMemoryBound(to: CChar.self) }
        if let raw = calloc(1, breadcrumbCap) { breadcrumbBuf = raw.assumingMemoryBound(to: CChar.self) }
        if let raw = malloc(32) { scratch = raw.assumingMemoryBound(to: CChar.self) }
        crashFrames = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: frameCap)
        for i in 0..<frameCap { crashFrames?[i] = nil }
        // Warm backtrace up: its first call may allocate, and the handler must not.
        _ = backtrace(crashFrames, Int32(frameCap))
        var alt = stack_t()
        let size = 64 * 1024
        guard let mem = malloc(size) else { return }
        alt.ss_sp = mem
        alt.ss_size = size
        alt.ss_flags = 0
        guard sigaltstack(&alt, nil) == 0 else { return }
        // Each launch opens a block of its own, so the app can tell what the most recent run wrote (and whether
        // that run ended on a signal) instead of showing every marker the app has ever written.
        writeLine("RUN " + ISO8601DateFormatter().string(from: Date()))
        for sig in [SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGTRAP] {
            var action = sigaction()
            // The three-argument form: siginfo and the ucontext are only delivered when SA_SIGINFO is set.
            action.__sigaction_u.__sa_sigaction = crashHandler
            action.sa_flags = SA_ONSTACK | SA_SIGINFO
            sigemptyset(&action.sa_mask)
            sigaction(sig, &action, nil)
        }
        note("crash marker installed at " + markerPath)
    }

    /// A plain line for the build log, in non-signal context: what the compiler was doing and how much stack the
    /// thread actually got. Safe to call from anywhere.
    static func note(_ text: String) {
        writeLine("MARK " + text)
    }

    /// What the compiler is about to be asked to do. Kept in a C buffer so the signal handler can print it.
    static func setInvocation(_ args: [String]) {
        guard let buf = invocationBuf else { return }
        let s = args.joined(separator: " ")
        let n = min(s.utf8.count, invocationCap - 1)
        s.withCString { src in
            buf.withMemoryRebound(to: UInt8.self, capacity: invocationCap) { dst in
                _ = memcpy(dst, src, n)
                dst[n] = 0
            }
        }
    }

    /// What the compiler is doing right now: package, file, subset and an abbreviated argv. Updated before every
    /// call and every file, because at crash time the handler cannot look anything up.
    static func setBreadcrumb(package: String?, file: String?, subset: String?) {
        guard let buf = breadcrumbBuf else { return }
        var parts: [String] = []
        if let package = package { parts.append("package=" + package) }
        if let file = file { parts.append("file=" + file) }
        if let subset = subset { parts.append("subset=" + subset) }
        let s = parts.joined(separator: " ")
        let n = min(s.utf8.count, breadcrumbCap - 1)
        s.withCString { src in
            buf.withMemoryRebound(to: UInt8.self, capacity: breadcrumbCap) { dst in
                _ = memcpy(dst, src, n)
                dst[n] = 0
            }
        }
    }

    private static func writeLine(_ text: String) {
        guard crashFd >= 0 else { return }
        let line = text + "\n"
        _ = line.withCString { write(crashFd, $0, strlen($0)) }
    }
}

/// File-scope so the signal handler can reach them without touching Swift state that may be mid-mutation.
private var crashFd: Int32 = -1
private let invocationCap = 2048
private var invocationBuf: UnsafeMutablePointer<CChar>? = nil
private let breadcrumbCap = 1024
private var breadcrumbBuf: UnsafeMutablePointer<CChar>? = nil
private let frameCap = 16
private var crashFrames: UnsafeMutablePointer<UnsafeMutableRawPointer?>? = nil
/// One scratch buffer for number formatting: the handler must not allocate, so nothing here builds an Array.
private var scratch: UnsafeMutablePointer<CChar>? = nil

// MARK: - async-signal-safe writers

private func sigWrite(_ s: UnsafePointer<CChar>) {
    guard crashFd >= 0 else { return }
    _ = write(crashFd, s, strlen(s))
}

private func sigWrite(_ s: String) {
    s.withCString { sigWrite($0) }
}

private func sigWriteDec(_ v: Int32) {
    guard let buf = scratch else { return }
    var n = v
    var negative = false
    if n < 0 { negative = true; n = -n }
    var i = 20
    if n == 0 { i -= 1; buf[i] = 48 }
    while n > 0 && i > 1 {
        i -= 1
        buf[i] = CChar(48 + Int(n % 10))
        n /= 10
    }
    if negative && i > 1 { i -= 1; buf[i] = 45 }
    guard crashFd >= 0 else { return }
    _ = write(crashFd, buf + i, 20 - i)
}

private func sigWriteHex(_ v: UInt) {
    guard let buf = scratch else { return }
    var i = 20
    var x = v
    if x == 0 { i -= 1; buf[i] = 48 }
    while x > 0 && i > 3 {
        i -= 1
        let d = Int(x & 0xF)
        buf[i] = CChar(d < 10 ? 48 + d : 87 + d)
        x >>= 4
    }
    i -= 1; buf[i] = 48
    i -= 1; buf[i] = 120
    guard crashFd >= 0 else { return }
    _ = write(crashFd, buf + i, 20 - i)
}

/// Runs on the alternate signal stack. Only async-signal-safe calls: write, backtrace into a preallocated
/// buffer, then the default action and re-raise.
private func crashHandler(_ signo: Int32, _ info: UnsafeMutablePointer<siginfo_t>?, _ ctx: UnsafeMutableRawPointer?) {
    guard crashFd >= 0 else { return }
    sigWrite("CRASH signal=")
    sigWriteDec(signo)
    if let info = info {
        // The raw siginfo bytes rather than named fields: on arm64 Darwin the layout is signo, errno, code,
        // padding, then the union whose first member is si_addr, so 24 bytes carry all four values without
        // depending on how Swift imports a C union.
        let bytes = UnsafeRawPointer(info).assumingMemoryBound(to: UInt8.self)
        sigWrite(" code=")
        sigWriteDec(info.pointee.si_code)
        sigWrite(" info=")
        var pair = (CChar(0), CChar(0))
        for k in 0..<24 {
            let hi = Int(bytes[k] >> 4), lo = Int(bytes[k] & 0xF)
            pair.0 = CChar(hi < 10 ? 48 + hi : 87 + hi)
            pair.1 = CChar(lo < 10 ? 48 + lo : 87 + lo)
            withUnsafeBytes(of: &pair) { _ = write(crashFd, $0.baseAddress, 2) }
        }
    }
    // Where it was executing: the handler's own frames, the interrupted code above them. Resolve the addresses
    // with the odswift link map that ships beside the IPA.
    if let frames = crashFrames {
        let n = backtrace(frames, Int32(frameCap))
        sigWrite(" frames=")
        var k = 1
        while k < Int(n) && k < 6 {
            sigWriteHex(UInt(bitPattern: frames[k]))
            sigWrite(" ")
            k += 1
        }
    }
    // Registers from the interrupted context: the pc settles trap-versus-fault, and the instruction bytes at it
    // settle it for good - a brk is a software trap, a load or store is not.
    if let ctx = ctx {
        let uc = ctx.assumingMemoryBound(to: ucontext_t.self).pointee
        if let mc = uc.uc_mcontext {
            let ss = mc.pointee.__ss
            sigWrite(" pc=")
            sigWriteHex(UInt(truncatingIfNeeded: ss.__pc))
            sigWrite(" sp=")
            sigWriteHex(UInt(truncatingIfNeeded: ss.__sp))
            sigWrite(" lr=")
            sigWriteHex(UInt(truncatingIfNeeded: ss.__lr))
            sigWrite(" insn=")
            if let p = UnsafeRawPointer(bitPattern: UInt(truncatingIfNeeded: ss.__pc)) {
                let bytes = p.assumingMemoryBound(to: UInt8.self)
                var pair = (CChar(0), CChar(0))
                for k in 0..<4 {
                    let hi = Int(bytes[k] >> 4), lo = Int(bytes[k] & 0xF)
                    pair.0 = CChar(hi < 10 ? 48 + hi : 87 + hi)
                    pair.1 = CChar(lo < 10 ? 48 + lo : 87 + lo)
                    withUnsafeBytes(of: &pair) { _ = write(crashFd, $0.baseAddress, 2) }
                }
            }
        }
    }
    let t = pthread_self()
    sigWrite(" stack=[")
    sigWriteHex(UInt(bitPattern: pthread_get_stackaddr_np(t)))
    sigWrite(" size=")
    sigWriteHex(UInt(pthread_get_stacksize_np(t)))
    sigWrite("]")
    sigWrite(" last=")
    if let buf = invocationBuf { sigWrite(buf) }
    sigWrite(" crumb=")
    if let buf = breadcrumbBuf { sigWrite(buf) }
    sigWrite("\n")
    signal(signo, SIG_DFL)
    raise(signo)
}
