import Foundation

/// A crash marker that survives the process.
///
/// The compiler runs in-process, so a SIGSEGV inside it kills the app with no message and the build log simply
/// stops. From inside the app that is indistinguishable from a jetsam kill, and the two need opposite fixes. This
/// installs a handler on an alternate signal stack (a stack overflow cannot run a handler on the stack it just
/// overflowed) that appends one line naming the signal, then restores the default action and re-raises. A jetsam
/// kill writes nothing, because the kernel ends the process without running any handler: a marker means signal,
/// no marker means the process was taken.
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
        var alt = stack_t()
        let size = 64 * 1024
        guard let mem = malloc(size) else { return }
        alt.ss_sp = mem
        alt.ss_size = size
        alt.ss_flags = 0
        guard sigaltstack(&alt, nil) == 0 else { return }
        for sig in [SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGTRAP] {
            var action = sigaction()
            // The single-argument handler form: a C function pointer, which a Swift closure cannot be.
            action.__sigaction_u.__sa_handler = crashHandler
            action.sa_flags = SA_ONSTACK
            sigemptyset(&action.sa_mask)
            sigaction(sig, &action, nil)
        }
        note("crash marker installed at " + markerPath)
    }

    /// A plain line for the build log, in non-signal context: what the compiler was doing and how much stack the
    /// thread actually got. Safe to call from anywhere.
    static func note(_ text: String) {
        guard crashFd >= 0 else { return }
        let line = "MARK " + text + "\n"
        _ = line.withCString { write(crashFd, $0, strlen($0)) }
    }
}

/// File-scope so the signal handler can reach it without touching Swift state that may be mid-mutation.
private var crashFd: Int32 = -1

/// Runs on the alternate signal stack. Only async-signal-safe calls: snprintf into a stack buffer, write, then
/// the default action and re-raise.
private func crashHandler(_ signo: Int32) {
    guard crashFd >= 0 else { return }
    var buf = [CChar](repeating: 0, count: 96)
    let n = snprintf(&buf, buf.count, "CRASH signal=%d\n", signo)
    if n > 0 { _ = write(crashFd, buf, Int(n)) }
    signal(signo, SIG_DFL)
    raise(signo)
}
