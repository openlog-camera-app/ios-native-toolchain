import Foundation
import CryptoKit

/// Unpacks the bundled SDK subset (headers + .tbd stubs + clang resource headers) on first launch.
enum SDKManager {
    static let marker = "sdk-v2.ok"
    static var root: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("toolchain", isDirectory: true)
    }
    static var sdkPath: String { root.appendingPathComponent("iPhoneOS.sdk").path }
    static var resourceDir: String { root.appendingPathComponent("clang").path }
    static var swiftResourceDir: String { root.appendingPathComponent("swiftres").path }
    /// Identifies the bundled sdk.zip, so a new app build re-unpacks instead of reusing a stale container copy.
    private static var cachedID: String?
    static var bundledID: String {
        if let c = cachedID { return c }
        var id = "missing"
        if let zip = Bundle.main.url(forResource: "sdk", withExtension: "zip"),
           let d = try? Data(contentsOf: zip, options: .mappedIfSafe) {
            let hex = SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined()
            id = String(hex.prefix(16)) + "-" + String(d.count)
        }
        cachedID = id
        return id
    }
    static var idFile: URL { root.appendingPathComponent("sdk.id") }
    static var installedID: String {
        (try? String(contentsOf: idFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
    static var moduleCache: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("odmodcache", isDirectory: true)
    }
    static var ready: Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent(marker).path) && installedID == bundledID
    }

    static var sdkVersion: String {
        let f = root.appendingPathComponent("iPhoneOS.sdk/SDKSettings.json")
        if let d = try? Data(contentsOf: f),
           let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
           let v = j["Version"] as? String { return v }
        return "18.5"
    }

    static func ensure(log: (String) -> Void) throws {
        let want = bundledID
        if ready {
            log("SDK: reusing unpacked copy (id \(want), version \(sdkVersion))")
            return
        }
        if FileManager.default.fileExists(atPath: root.path) {
            log("SDK: installed copy is '\(installedID.isEmpty ? "unversioned" : installedID)', bundled is '\(want)' - re-unpacking and clearing the module cache")
            try? FileManager.default.removeItem(at: moduleCache)
        }
        guard let zip = Bundle.main.url(forResource: "sdk", withExtension: "zip") else { throw ZipError("sdk.zip is not bundled in this build") }
        let t0 = Date()
        let tmp = root.deletingLastPathComponent().appendingPathComponent("toolchain.tmp")
        try? FileManager.default.removeItem(at: tmp)
        try? FileManager.default.removeItem(at: root)
        log("Unpacking SDK subset (id \(want))...")
        let r = try ZipReader(url: zip)
        try r.extract(to: tmp)
        try FileManager.default.moveItem(at: tmp, to: root)
        try Data("ok".utf8).write(to: root.appendingPathComponent(marker))
        try Data(want.utf8).write(to: idFile)
        log(String(format: "SDK unpacked: %d entries in %.1fs (id %@, version %@)", r.entries.count, Date().timeIntervalSince(t0), want, sdkVersion))
        let iface = sdkPath + "/usr/lib/swift/Swift.swiftmodule/arm64-apple-ios.swiftinterface"
        if let text = try? String(contentsOfFile: iface, encoding: .utf8) {
            for line in text.split(separator: "\n").prefix(8) where line.hasPrefix("// swift-module-flags:") {
                log("Swift interface flags: " + line)
                break
            }
        }
    }
}
