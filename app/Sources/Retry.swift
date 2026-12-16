import Foundation

/// A retry for network work, so a lost connection is a hiccup rather than a failed build.
///
/// On a phone the network drops for a second and comes back; the app used to turn that into "download failed: The
/// network connection was lost" and stop a build that had already resolved sixteen packages. Each attempt is
/// logged with its number, so a real outage (every attempt failing, minutes apart) reads differently from one
/// blip.
enum Retry {
    enum RetryError: Error, CustomStringConvertible {
        case failed(String)
        var description: String {
            switch self {
            case .failed(let label): return "\(label) failed"
            }
        }
    }

    /// Three attempts: one blip costs a second or two, a real outage still fails quickly enough to be useful.
    static let attempts = 3
    /// Backoff between attempts, in seconds. Short: a build is waiting on this.
    static let delays: [Double] = [1.5, 4]

    /// Runs `body`, retrying on any thrown error, and rethrows the last error when every attempt fails.
    /// `sleep` is injectable so a test does not actually wait.
    @discardableResult
    static func run<T>(_ label: String, attempts: Int = attempts, log: (String) -> Void,
                       sleep: (Double) -> Void = { Thread.sleep(forTimeInterval: $0) },
                       _ body: (Int) throws -> T) throws -> T {
        var lastError: Error?
        for attempt in 1...max(1, attempts) {
            do {
                return try body(attempt)
            } catch {
                lastError = error
                if attempt < attempts {
                    let delay = delays[min(attempt - 1, delays.count - 1)]
                    log("\(label): attempt \(attempt) of \(attempts) failed (\(short(error))); retrying in \(String(format: "%.1f", delay))s")
                    sleep(delay)
                } else {
                    log("\(label): attempt \(attempt) of \(attempts) failed (\(short(error))); giving up")
                }
            }
        }
        throw lastError ?? RetryError.failed(label)
    }

    /// The first line of an error, so a retry line stays one line.
    private static func short(_ error: Error) -> String {
        let text = "\(error)"
        return text.split(separator: "\n").first.map(String.init) ?? text
    }
}
