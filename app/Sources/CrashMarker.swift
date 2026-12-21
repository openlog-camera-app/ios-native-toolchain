import Foundation

/// A crash marker that survives the process.
///
/// The compiler runs in-process, so a SIGSEGV inside it kills the app with no message and the build log simply
/// stops. That is indistinguishable, from inside the app, from a jetsam kill - and the two need opposite fixes.
/// This installs signal handlers on an alternate stack (a stack overflow cannot run a handler on the stack that
/// just overflowed) which append one line naming the signal, the faulting address and the stack pointer, then
/// restore the default handler and re-raise. A jetsam kill writes nothing, because the kernel kills the process
/// without running any handler at all: a marker in the log means signal, no marker means the process was taken.
enum CrashMarker {
    private static var fd: Int32 = -1
    private static let path: String = {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("build-logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("crash-marker.log").path
    }()

    static func install() {
        fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        guard fd >= 0 else { return }
        var alt = stack_t()
        let size = 64 * 1024
        guard let mem = malloc(size) else { return }
        alt.ss_sp = mem
        alt.ss_size = size
        alt.ss_flags = 0
        guard sigaltstack(&alt, nil) == 0 else { return }
        for sig in [SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGTRAP] {
            var action = sigaction()
            action.__sigaction_u.__sa_sigaction = { signo, info, _ in
                var line = "CRASH signal=\(signo)"
                if let info = info {
                    line += " addr=\(UInt(bitPattern: info.pointee.si_addr))"
                }
                line += " stack_pointer=\(UInt(bitPattern: withUnsafeMutablePointer(to: &line) { $0 }))\n"
                if CrashMarker.fd >= 0 { _ = line.withCString { write(CrashMarker.fd, $0, strlen($0)) } }
                signal(signo, SIG_DFL)
                raise(signo)
            }
            action.sa_flags = SA_SIGINFO | SA_ONSTACK
            sigemptyset(&action.sa_mask)
            sigaction(sig, &action, nil)
        }
    }

    /// A plain line for the build log, in non-signal context: what the compiler was doing and how much stack it
    /// actually got. `requested` is what we asked Thread for; `actual` is what the thread really has.
    static func note(_ text: String) {
        guard fd >= 0 else { return }
        let line = "MARK " + text + "\n"
        _ = line.withCString { write(fd, $0, strlen($0)) }
    }
}
