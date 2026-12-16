import Foundation

// macOS CI self-test for app extension bundles: which targets are extensions, the Info.plist an .appex needs
// (including the NSExtension dictionary without which iOS never offers it), the paths and modes it occupies
// inside the app, and the bundle identifier relation to the app. Everything here is synthetic: no device, no
// toolchain, no network.
// usage: exttest <workdir>

let work = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "/tmp/exttest")
let fm = FileManager.default
try? fm.removeItem(at: work)
try fm.createDirectory(at: work, withIntermediateDirectories: true)

var failures: [String] = []
func check(_ ok: Bool, _ what: String) {
    print("\(ok ? "ok  " : "FAIL") \(what)")
    if !ok { failures.append(what) }
}

// MARK: - 1. which product types are extensions

check(AppExtensions.isExtension("com.apple.product-type.app-extension"), "a share/action app extension is an extension")
check(AppExtensions.isExtension("com.apple.product-type.widgetkit-extension"), "a widgetkit extension is an extension")
check(AppExtensions.isExtension("com.apple.product-type.extensionkit-extension"), "an extensionkit extension is an extension")
check(!AppExtensions.isExtension("com.apple.product-type.application"), "the app itself is not an extension")
check(!AppExtensions.isExtension("com.apple.product-type.library.static"), "a static library is not an extension")
check(!AppExtensions.isExtension(nil), "a target with no product type is not an extension")

// MARK: - 2. the extension point, only where the product type fixes it

check(AppExtensions.extensionPoint(for: "com.apple.product-type.widgetkit-extension") == "com.apple.widgetkit-extension",
      "a widgetkit extension's point is fixed by its product type")
check(AppExtensions.extensionPoint(for: "com.apple.product-type.app-extension") == nil,
      "a generic app extension's point is the project's to declare, so none is invented")

// MARK: - 3. the path inside the app

check(AppExtensions.plugInPath(name: "Widgets Extension") == "PlugIns/WidgetsExtension.appex",
      "an appex lives at PlugIns/<name>.appex with spaces removed, got \(AppExtensions.plugInPath(name: "Widgets Extension"))")

// MARK: - 4. the Info.plist an appex needs

let projectPlist: [String: Any] = [
    "NSExtension": ["NSExtensionPointIdentifier": "com.apple.share-services", "NSExtensionPrincipalClass": "$(PRODUCT_MODULE_NAME).ShareViewController"],
    "CFBundleDisplayName": "Share to Fixture",
    "LSRequiresIPhoneOS": true,
    "UILaunchScreen": [String: Any](),
]
let projectData = try PropertyListSerialization.data(fromPropertyList: projectPlist, format: .xml, options: 0)
let made = try AppExtensions.infoPlist(source: projectData, name: "ShareExt", bundleID: "com.example.app.ShareExt",
                                       executable: "ShareExt", minOS: "15.0",
                                       productType: "com.apple.product-type.app-extension", sdkName: "iphoneos")
let info = (try PropertyListSerialization.propertyList(from: made.data, options: [], format: nil) as? [String: Any]) ?? [:]
check((info["NSExtension"] as? [String: Any])?["NSExtensionPointIdentifier"] as? String == "com.apple.share-services",
      "the project's own NSExtension dictionary is kept")
check(info["CFBundlePackageType"] as? String == "XPC!",
      "an appex carries CFBundlePackageType XPC!, got \(String(describing: info["CFBundlePackageType"]))")
check(info["CFBundleIdentifier"] as? String == "com.example.app.ShareExt", "the extension's own bundle identifier is set")
check(info["CFBundleExecutable"] as? String == "ShareExt", "the executable name is set")
check(info["MinimumOSVersion"] as? String == "15.0", "MinimumOSVersion is set")
check(info["CFBundleDisplayName"] as? String == "Share to Fixture", "the project's display name is kept")
check(info["LSRequiresIPhoneOS"] == nil, "an app-only key (LSRequiresIPhoneOS) is dropped from an extension")
check(info["UILaunchScreen"] == nil, "an app-only key (UILaunchScreen) is dropped from an extension")
check(made.notes.isEmpty, "a complete plist produces no notes, got \(made.notes)")

let bare = try AppExtensions.infoPlist(source: nil, name: "Widgets", bundleID: "com.example.app.Widgets",
                                       executable: "Widgets", minOS: "16.0",
                                       productType: "com.apple.product-type.widgetkit-extension", sdkName: "iphoneos")
let bareInfo = (try PropertyListSerialization.propertyList(from: bare.data, options: [], format: nil) as? [String: Any]) ?? [:]
check((bareInfo["NSExtension"] as? [String: Any])?["NSExtensionPointIdentifier"] as? String == "com.apple.widgetkit-extension",
      "a widgetkit extension with no plist gets its point from the product type")
check(bare.notes.contains { $0.contains("no INFOPLIST_FILE") }, "the missing plist is reported by name")

let generic = try AppExtensions.infoPlist(source: nil, name: "Action", bundleID: "com.example.app.Action",
                                          executable: "Action", minOS: "15.0",
                                          productType: "com.apple.product-type.app-extension", sdkName: "iphoneos")
let genericInfo = (try PropertyListSerialization.propertyList(from: generic.data, options: [], format: nil) as? [String: Any]) ?? [:]
check(genericInfo["NSExtension"] == nil, "no extension point is invented for a generic app extension")
check(generic.notes.contains { $0.contains("iOS will not offer it") },
      "and the consequence is stated plainly, got \(generic.notes)")

// MARK: - 5. bundle identifiers

check(AppExtensions.bundleIDNote(extension: "com.example.app.Widgets", app: "com.example.app") == nil,
      "an extension id under the app's id needs no note")
check(AppExtensions.bundleIDNote(extension: "com.other.thing", app: "com.example.app") != nil,
      "a mismatched extension id is reported")
check(AppExtensions.bundleIDNote(extension: "", app: "com.example.app") != nil,
      "an empty extension id is reported")

// MARK: - 6. the entries an appex contributes, and where they land in a real IPA

let appex = AppExtensions.plugInPath(name: "ShareExt")
let fakeExe = work.appendingPathComponent("ShareExt")
try Data("#!/bin/sh\nexit 0\n".utf8).write(to: fakeExe)
let entries = try AppExtensions.entries(appex: appex, executableName: "ShareExt", executable: fakeExe,
                                        infoPlist: made.data, extra: [("en.lproj/Localizable.strings", Data("\"k\" = \"v\";\n".utf8))])
check(entries.contains { $0.0 == "PlugIns/ShareExt.appex/ShareExt" && $0.2 == 0o755 },
      "the appex executable is an entry at mode 0755")
check(entries.contains { $0.0 == "PlugIns/ShareExt.appex/Info.plist" && $0.2 == 0o644 }, "the appex Info.plist is an entry")
check(entries.contains { $0.0 == "PlugIns/ShareExt.appex/PkgInfo" && $0.1 == Data("XPC!".utf8) },
      "an appex carries XPC! in PkgInfo, not APPL????")
check(entries.contains { $0.0 == "PlugIns/ShareExt.appex/en.lproj/Localizable.strings" },
      "the extension's own resources keep their .lproj path")

let ipa = work.appendingPathComponent("ext.ipa")
let w = ZipWriter()
let appRoot = "Payload/Fixture.app"
w.addDirectory("Payload"); w.addDirectory(appRoot)
w.addDirectory("\(appRoot)/PlugIns")
w.addFile("\(appRoot)/Info.plist", data: try IPAPackager.infoPlist(AppBundleSpec(name: "Fixture", bundleID: "com.example.app", executable: "Fixture")))
w.addFile("\(appRoot)/Fixture", data: Data("#!/bin/sh\nexit 0\n".utf8), mode: 0o755)
for (path, data, mode) in entries { w.addFile("\(appRoot)/\(path)", data: data, mode: mode) }
try w.finish().write(to: ipa)
let out = work.appendingPathComponent("unpacked")
try ZipReader(url: ipa).extract(to: out)
check(fm.fileExists(atPath: out.appendingPathComponent("\(appRoot)/PlugIns/ShareExt.appex/ShareExt").path),
      "the appex executable lands inside the app's PlugIns directory")
let exeAttrs = try fm.attributesOfItem(atPath: out.appendingPathComponent("\(appRoot)/PlugIns/ShareExt.appex/ShareExt").path)
check(((exeAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o111 != 0,
      "the appex executable keeps its executable bit through the zip")
let shippedPlist = try Data(contentsOf: out.appendingPathComponent("\(appRoot)/PlugIns/ShareExt.appex/Info.plist"))
let shippedInfo = (try PropertyListSerialization.propertyList(from: shippedPlist, options: [], format: nil) as? [String: Any]) ?? [:]
check((shippedInfo["NSExtension"] as? [String: Any])?["NSExtensionPointIdentifier"] as? String == "com.apple.share-services",
      "the shipped appex Info.plist still carries NSExtension")
let appPlist = (try PropertyListSerialization.propertyList(from: try Data(contentsOf: out.appendingPathComponent("\(appRoot)/Info.plist")), options: [], format: nil) as? [String: Any]) ?? [:]
check(appPlist["CFBundlePackageType"] as? String == "APPL", "the app's own Info.plist is untouched (APPL)")
check(appPlist["CFBundleIdentifier"] as? String == "com.example.app", "the app keeps its own bundle identifier")

if failures.isEmpty {
    print("EXTTEST OK")
} else {
    print("EXTTEST FAILED: \(failures.count) check(s)")
    exit(1)
}
