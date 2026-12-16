import Foundation

/// An app extension target: its own bundle (`.appex`) inside the app's `PlugIns/` directory, with its own
/// executable, its own Info.plist carrying the `NSExtension` dictionary, and its own resources.
///
/// This is a separate bundle, not more sources for the app: iOS loads an extension in its own process, and a
/// project's extension target links against the same SDK but has its own module name, its own bundle
/// identifier and its own entitlements.
struct ExtensionPlan {
    var name = "Extension"
    var bundleID = ""
    var productType = ""
    var sources: [URL] = []
    var swiftSources: [URL] = []
    var resources: [URL] = []
    var storyboards: [URL] = []
    var xcassets: [URL] = []
    var infoPlist: URL?
    /// `CODE_SIGN_ENTITLEMENTS`. Recorded so the build can say what it could not apply: this toolchain has no
    /// codesign step, so an extension's entitlements are the installer's job, not this builder's.
    var entitlements: URL?
    var defines: [String] = []
    var frameworks: [String] = []
    var weakFrameworks: [String] = []
    var headerDirs: [URL] = []
    var ldFlags: [String] = []
    var minOS = "15.0"
    var fileFlags: [String: [String]] = [:]
    var arc: Bool? = nil
    var otherFlags: [String] = []
    var prefixHeader: URL?
    var notes: [String] = []
}

enum AppExtensions {
    /// Product types Xcode gives an `.appex` bundle. Everything else is either the app or a library.
    static let productTypes: Set<String> = [
        "com.apple.product-type.app-extension",
        "com.apple.product-type.app-extension.messages",
        "com.apple.product-type.app-extension.messages-sticker-pack",
        "com.apple.product-type.app-extension.intents-service",
        "com.apple.product-type.widgetkit-extension",
        "com.apple.product-type.extensionkit-extension",
        "com.apple.product-type.tv-app-extension",
    ]

    static func isExtension(_ productType: String?) -> Bool {
        guard let p = productType else { return false }
        return productTypes.contains(p)
    }

    /// The extension point an extension of this product type belongs to. Only the types whose point identifier
    /// is fixed are mapped: a generic app extension's point (share, action, keyboard, notification, ...) is the
    /// project's choice and cannot be inferred, so it is reported instead of guessed.
    static func extensionPoint(for productType: String) -> String? {
        switch productType {
        case "com.apple.product-type.widgetkit-extension": return "com.apple.widgetkit-extension"
        case "com.apple.product-type.app-extension.messages": return "com.apple.messages.extension"
        case "com.apple.product-type.app-extension.intents-service": return "com.apple.intents-service"
        case "com.apple.product-type.app-extension.messages-sticker-pack": return "com.apple.messages.extension"
        default: return nil
        }
    }

    /// `PlugIns/<name>.appex`, the path an appex occupies inside the app bundle.
    static func plugInPath(name: String) -> String {
        "PlugIns/" + IPAPackager.safeName(name).replacingOccurrences(of: " ", with: "") + ".appex"
    }

    /// The Info.plist an appex needs. The project's own plist is the source of truth for `NSExtension` and the
    /// display keys; the keys that identify the bundle are set here, because they must match this build's
    /// executable name and bundle identifier rather than whatever the template carried.
    static func infoPlist(source: Data?, name: String, bundleID: String, executable: String,
                          minOS: String, productType: String, sdkName: String) throws -> (data: Data, notes: [String]) {
        var notes: [String] = []
        var info: [String: Any] = [:]
        if let source {
            if let any = try? PropertyListSerialization.propertyList(from: source, options: [], format: nil),
               let d = any as? [String: Any] {
                info = d
            } else {
                notes.append("the extension's Info.plist could not be read; the bundle keys are generated")
            }
        } else {
            notes.append("the extension has no INFOPLIST_FILE; the bundle keys are generated")
        }
        if info["NSExtension"] == nil {
            if let point = extensionPoint(for: productType) {
                info["NSExtension"] = ["NSExtensionPointIdentifier": point]
                notes.append("NSExtension was missing; set NSExtensionPointIdentifier \(point) from the target's product type")
            } else {
                // An appex with no NSExtension dictionary is inert: iOS loads it and finds no extension point.
                // This extension's point is the project's to declare, so say so by name rather than invent one.
                notes.append("NSExtension is missing from the extension's Info.plist and this target's product type does not fix its extension point; the .appex will be embedded but iOS will not offer it")
            }
        }
        info["CFBundleExecutable"] = executable
        info["CFBundleIdentifier"] = bundleID
        info["CFBundleName"] = info["CFBundleName"] ?? name
        info["CFBundlePackageType"] = "XPC!"
        info["CFBundleInfoDictionaryVersion"] = info["CFBundleInfoDictionaryVersion"] ?? "6.0"
        info["CFBundleShortVersionString"] = info["CFBundleShortVersionString"] ?? "1.0"
        info["CFBundleVersion"] = info["CFBundleVersion"] ?? "1"
        info["CFBundleSupportedPlatforms"] = info["CFBundleSupportedPlatforms"] ?? ["iPhoneOS"]
        info["DTPlatformName"] = info["DTPlatformName"] ?? sdkName
        info["MinimumOSVersion"] = info["MinimumOSVersion"] ?? minOS
        // The extension is not an app: an app-only key left in the template would make iOS treat it as one.
        info.removeValue(forKey: "LSRequiresIPhoneOS")
        info.removeValue(forKey: "UILaunchScreen")
        return (try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0), notes)
    }

    /// Xcode's convention is `<app bundle id>.<something>`. A mismatch is not a build error, but it almost always
    /// means the project's identifiers and the signing profile disagree, so it is worth naming.
    static func bundleIDNote(extension ext: String, app: String) -> String? {
        if ext.isEmpty { return "the extension has no bundle identifier; the app's is used with a suffix" }
        if !ext.hasPrefix(app + ".") {
            return "the extension's bundle identifier \(ext) does not start with the app's (\(app).); a signing profile has to cover both"
        }
        return nil
    }

    /// Everything the packager adds for one extension, as (path under the .app root, contents, unix mode).
    static func entries(appex: String, executableName: String, executable: URL, infoPlist: Data,
                        extra: [(String, Data)]) throws -> [(String, Data, UInt16)] {
        var out: [(String, Data, UInt16)] = []
        out.append(("\(appex)/\(executableName)", try Data(contentsOf: executable), 0o755))
        out.append(("\(appex)/Info.plist", infoPlist, 0o644))
        // An .appex carries XPC! where an .app carries APPL????.
        out.append(("\(appex)/PkgInfo", Data("XPC!".utf8), 0o644))
        for (rel, d) in extra { out.append(("\(appex)/\(rel)", d, 0o644)) }
        return out
    }
}
