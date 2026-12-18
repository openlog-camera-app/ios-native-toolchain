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
    /// Keyed by the bundled sdk.zip id. A module built from one SDK's interfaces must never be reused
    /// against another SDK's: the cache is derived data, so the cheap fix is a directory per zip.
    /// Application Support, not Caches, and deliberately so. iOS purges Library/Caches under memory pressure
    /// without telling the app, and a clang module cache that disappears mid-build makes the importer rebuild
    /// Darwin, ObjectiveC and CoreFoundation for every primary file instead of once: the cost is multiplied by
    /// the number of files rather than paid once. Application Support is not purged.
    static var moduleCacheBase: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }
    static var moduleCache: URL {
        let sdkKey = bundledID.split(separator: "-").first.map(String.init) ?? "unkeyed"
        // The app version too: the frontend ships inside the app, and PCMs it rejects on its own fingerprint would
        // otherwise sit in a cache named only for the SDK, costing a rebuild nobody can explain from the log.
        let appVer = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "0"
        return moduleCacheBase.appendingPathComponent("odmodcache-" + sdkKey + "-v" + appVer, isDirectory: true)
    }

    /// Every module-cache directory this app has ever created, so old ones can be swept. Checks both places:
    /// older installs left theirs in Caches, and those are swept too.
    static var allModuleCaches: [URL] {
        var out: [URL] = []
        for base in [moduleCacheBase, FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]] {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? []
            out += names.filter { $0.hasPrefix("odmodcache") }.map { base.appendingPathComponent($0, isDirectory: true) }
        }
        return out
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

    /// The SDK's own recommended deployment target, which is what $(RECOMMENDED_IPHONEOS_DEPLOYMENT_TARGET)
    /// expands to. Read from the SDK's SDKSettings.json rather than assumed: on the iOS 18.5 SDK that value is
    /// 15.0 while the SDK version is 18.5, and using the version would make every project that writes
    /// $(RECOMMENDED...) demand iOS 18.5 to install.
    static var recommendedDeploymentTarget: String {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: sdkPath + "/SDKSettings.json")),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return sdkVersion }
        if let targets = obj["SupportedTargets"] as? [String: Any], let ios = targets["iphoneos"] as? [String: Any],
           let rec = ios["RecommendedDeploymentTarget"] as? String, !rec.isEmpty { return rec }
        if let def = obj["DefaultDeploymentTarget"] as? String, !def.isEmpty { return def }
        return sdkVersion
    }

    /// Seeds the module cache from `odmodcache.zip` when the build ships one. That archive is built in CI by
    /// tools/shipped_cache_build.sh with relative SDK paths and preserved mtimes, which is what makes it usable
    /// here at all. It is never the only path: absent, unreadable or already superseded, the app clears what it
    /// wrote and builds the modules on device exactly as before, and says which happened.
    static func seedShippedCache(log: (String) -> Void) {
        let fm = FileManager.default
        guard let zip = Bundle.main.url(forResource: "odmodcache", withExtension: "zip") else {
            log("shipped cache: not bundled in this build; the SDK's modules are built on device")
            return
        }
        let existing = (try? fm.contentsOfDirectory(atPath: moduleCache.path).count) ?? 0
        if existing > 0 {
            log("shipped cache: \(existing) entry(ies) already present; not overwriting")
            return
        }
        let t0 = Date()
        do {
            let r = try ZipReader(url: zip)
            try fm.createDirectory(at: moduleCache, withIntermediateDirectories: true)
            let ex = try r.extract(to: moduleCache)
            let top = ((try? fm.contentsOfDirectory(atPath: moduleCache.path)) ?? []).sorted()
            let pcm = (try? fm.subpathsOfDirectory(atPath: moduleCache.path).filter { $0.hasSuffix(".pcm") }.count) ?? 0
            log(String(format: "shipped cache: seeded %d file(s), %d bytes in %.1fs; %d pcm, top level: %@",
                       ex.files, ex.bytes, Date().timeIntervalSince(t0), pcm, top.prefix(4).joined(separator: ", ")))
        } catch {
            log("shipped cache: could not seed (\(error.localizedDescription)); discarding the partial copy and building on device")
            try? fm.removeItem(at: moduleCache)
        }
    }

    static func ensure(log: (String) -> Void) throws {
        let want = bundledID
        if ready {
            log("SDK: reusing unpacked copy (id \(want), version \(sdkVersion))")
            seedShippedCache(log: log)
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
        log("Unpacking SDK subset (id \(want))...")
        // Extract first, swap second: the previous unpacked SDK stays usable if this extraction throws.
        let r = try ZipReader(url: zip)
        let ex = try r.extract(to: tmp)
        log("sdk unpack: \(ex.files) file(s), \(ex.bytes) bytes, \(ex.skippedLinks) symlink(s) skipped")
        if FileManager.default.fileExists(atPath: root.path) {
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.moveItem(at: tmp, to: root)
        // The new SDK is in place; sweep the module caches that belong to older zips.
        for c in allModuleCaches where c.path != moduleCache.path {
            try? FileManager.default.removeItem(at: c)
        }
        try Data("ok".utf8).write(to: root.appendingPathComponent(marker))
        try Data(want.utf8).write(to: idFile)
        log(String(format: "SDK unpacked: %d entries in %.1fs (id %@, version %@)", r.entries.count, Date().timeIntervalSince(t0), want, sdkVersion))
        seedShippedCache(log: log)
        let iface = sdkPath + "/usr/lib/swift/Swift.swiftmodule/arm64-apple-ios.swiftinterface"
        if let text = try? String(contentsOfFile: iface, encoding: .utf8) {
            for line in text.split(separator: "\n").prefix(8) where line.hasPrefix("// swift-module-flags:") {
                log("Swift interface flags: " + line)
                break
            }
        }
    }
}
