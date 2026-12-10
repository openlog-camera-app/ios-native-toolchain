import Foundation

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
    static var ready: Bool { FileManager.default.fileExists(atPath: root.appendingPathComponent(marker).path) }

    static var sdkVersion: String {
        let f = root.appendingPathComponent("iPhoneOS.sdk/SDKSettings.json")
        if let d = try? Data(contentsOf: f),
           let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
           let v = j["Version"] as? String { return v }
        return "18.5"
    }

    static func ensure(log: (String) -> Void) throws {
        if ready { return }
        guard let zip = Bundle.main.url(forResource: "sdk", withExtension: "zip") else { throw ZipError("sdk.zip is not bundled in this build") }
        let t0 = Date()
        let tmp = root.deletingLastPathComponent().appendingPathComponent("toolchain.tmp")
        try? FileManager.default.removeItem(at: tmp)
        try? FileManager.default.removeItem(at: root)
        log("Unpacking SDK subset (first launch)...")
        let r = try ZipReader(url: zip)
        try r.extract(to: tmp)
        try FileManager.default.moveItem(at: tmp, to: root)
        try Data("ok".utf8).write(to: root.appendingPathComponent(marker))
        log(String(format: "SDK unpacked: %d entries in %.1fs", r.entries.count, Date().timeIntervalSince(t0)))
    }
}
