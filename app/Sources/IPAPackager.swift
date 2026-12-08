import Foundation

struct AppBundleSpec {
    var name: String
    var bundleID: String
    var version: String = "1.0"
    var build: String = "1"
    var executable: String
    var minOS: String = "15.0"
    var sdkName: String = "iphoneos"
}

enum IPAPackager {
    static func safeName(_ s: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_ "))
        let cleaned = String(s.unicodeScalars.filter { allowed.contains($0) }).trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? "App" : cleaned
    }

    static func infoPlist(_ s: AppBundleSpec) throws -> Data {
        let plist: [String: Any] = [
            "CFBundleDevelopmentRegion": "en",
            "CFBundleExecutable": s.executable,
            "CFBundleIdentifier": s.bundleID,
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleName": s.name,
            "CFBundleDisplayName": s.name,
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": s.version,
            "CFBundleVersion": s.build,
            "CFBundleSupportedPlatforms": ["iPhoneOS"],
            "DTPlatformName": s.sdkName,
            "MinimumOSVersion": s.minOS,
            "LSRequiresIPhoneOS": true,
            "UIDeviceFamily": [1, 2],
            "UIRequiredDeviceCapabilities": ["arm64"],
            "UILaunchScreen": [String: Any](),
            "UISupportedInterfaceOrientations": ["UIInterfaceOrientationPortrait", "UIInterfaceOrientationLandscapeLeft", "UIInterfaceOrientationLandscapeRight"],
        ]
        return try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    }

    /// Builds Payload/<Name>.app/{Info.plist, <exe>, extra...} and writes the .ipa to `output`.
    static func packageNativeApp(executable: URL, spec: AppBundleSpec, extra: [(String, Data)] = [], output: URL) throws {
        let w = ZipWriter()
        let app = "Payload/\(safeName(spec.name)).app"
        w.addDirectory("Payload")
        w.addDirectory(app)
        w.addFile("\(app)/Info.plist", data: try infoPlist(spec))
        w.addFile("\(app)/PkgInfo", data: Data("APPL????".utf8))
        w.addFile("\(app)/\(spec.executable)", data: try Data(contentsOf: executable), mode: 0o755)
        for (n, d) in extra { w.addFile("\(app)/\(n)", data: d) }
        try? FileManager.default.removeItem(at: output)
        try w.finish().write(to: output)
    }
}
