import Foundation

// macOS CI self-test for package resource bundles: the `<package>_<target>.bundle` name, the layout a target's
// `resources:` rules produce, the generated `Bundle.module` accessor, and the paths the packager writes into the
// .app. The accessor is compiled and run for real, so "Bundle.module finds the bundle" is checked rather than
// assumed. Everything here is synthetic: no network, no toolchain, no device.
// usage: resourcestest <workdir>

let work = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "/tmp/restest")
let fm = FileManager.default
try? fm.removeItem(at: work)
try fm.createDirectory(at: work, withIntermediateDirectories: true)

var failures: [String] = []
func check(_ ok: Bool, _ what: String) {
    print("\(ok ? "ok  " : "FAIL") \(what)")
    if !ok { failures.append(what) }
}

// MARK: - 1. the bundle name SwiftPM would give a target

check(ResourceBundles.bundleName(package: "Nuke", target: "Nuke") == "Nuke_Nuke.bundle",
      "a plain package and target name")
check(ResourceBundles.bundleName(package: "swift-crypto", target: "CCryptoBoringSSL") == "swift_crypto_CCryptoBoringSSL.bundle",
      "a hyphen becomes an underscore, the way SwiftPM names it")

// MARK: - 2. a manifest's resources: list is parsed into rules

let manifest = """
// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Fixture",
    products: [.library(name: "Feature", targets: ["Feature"])],
    targets: [
        .target(
            name: "Feature",
            path: "Sources/Feature",
            resources: [.process("Resources"), .copy("Extras"), "Loose.txt"]
        ),
    ]
)
"""
let scan = PackageManifest.scanTargets(text: manifest)
guard let feature = scan.targets.first(where: { $0.name == "Feature" }) else {
    print("FAIL the fixture manifest declared no Feature target")
    exit(1)
}
let rules = feature.resources
check(rules.count == 3, "three resource entries parsed, got \(rules.count)")
check(rules.first?.rule == "process" && rules.first?.path == "Resources",
      "process(\"Resources\") parsed, got \(String(describing: rules.first))")
check(rules.dropFirst().first?.rule == "copy" && rules.dropFirst().first?.path == "Extras",
      "copy(\"Extras\") parsed, got \(String(describing: rules.dropFirst().first))")
check(rules.last?.rule == "process" && rules.last?.path == "Loose.txt",
      "a bare string is process, got \(String(describing: rules.last))")

// MARK: - 3. the bundle a target's rules produce

let pkg = work.appendingPathComponent("Fixture")
let base = pkg.appendingPathComponent("Sources/Feature")
for dir in ["Resources/en.lproj", "Resources/Pic.xcassets", "Extras/nested"] {
    try fm.createDirectory(at: base.appendingPathComponent(dir), withIntermediateDirectories: true)
}
try Data("hello from a package resource\n".utf8).write(to: base.appendingPathComponent("Resources/greeting.txt"))
try Data("\"key\" = \"value\";\n".utf8).write(to: base.appendingPathComponent("Resources/en.lproj/Localizable.strings"))
try Data("{\"info\":{\"version\":1}}\n".utf8).write(to: base.appendingPathComponent("Resources/Pic.xcassets/Contents.json"))
try Data("nested payload\n".utf8).write(to: base.appendingPathComponent("Extras/nested/data.bin"))
try Data("loose\n".utf8).write(to: base.appendingPathComponent("Loose.txt"))

let bundlesDir = work.appendingPathComponent("dep-bundles")
try fm.createDirectory(at: bundlesDir, withIntermediateDirectories: true)
var logLines: [String] = []
let made = try ResourceBundles.makeBundle(
    name: ResourceBundles.bundleName(package: "Fixture", target: "Feature"),
    package: "Fixture", target: "Feature", base: base,
    rules: rules.map { ResourceBundles.Rule(rule: $0.rule, path: $0.path) },
    dir: bundlesDir, log: { logLines.append($0) })
let bundle = made.bundle
check(bundle.lastPathComponent == "Fixture_Feature.bundle", "the bundle is named Fixture_Feature.bundle")
check(fm.fileExists(atPath: bundle.appendingPathComponent("greeting.txt").path),
      "process flattens a directory: greeting.txt sits at the bundle root")
check(fm.fileExists(atPath: bundle.appendingPathComponent("en.lproj/Localizable.strings").path),
      "process keeps a .lproj directory, so the .strings file is where Bundle.localizedString looks")
check(fm.fileExists(atPath: bundle.appendingPathComponent("Extras/nested/data.bin").path),
      "copy keeps the directory it was declared with")
check(fm.fileExists(atPath: bundle.appendingPathComponent("Loose.txt").path),
      "a single-file resource is copied to the root")
check(!fm.fileExists(atPath: bundle.appendingPathComponent("Pic.xcassets/Contents.json").path),
      "an asset catalog is not copied uncompiled")
check(fm.fileExists(atPath: bundle.appendingPathComponent("Info.plist").path),
      "the bundle carries an Info.plist, so Foundation opens it as a bundle")
check(made.skipped.contains("Contents.json"), "the skipped asset catalog file is named in the log, got \(made.skipped)")
check(logLines.contains { $0.contains("actool/ibtool") }, "the log says why it was skipped")

// MARK: - 4. the accessor SwiftPM would emit compiles and Bundle.module resolves at run time

let accessor = work.appendingPathComponent("resource_bundle_accessor.swift")
try ResourceBundles.accessorSource(bundleName: bundle.lastPathComponent)
    .write(to: accessor, atomically: true, encoding: .utf8)
// Top-level expressions are only allowed in a file called main.swift, so the driver gets its own directory.
let driverDir = work.appendingPathComponent("driver")
try fm.createDirectory(at: driverDir, withIntermediateDirectories: true)
let driver = driverDir.appendingPathComponent("main.swift")
try """
import Foundation
let text = try String(contentsOf: Bundle.module.url(forResource: "greeting", withExtension: "txt")!, encoding: .utf8)
print("BUNDLE_MODULE_SAYS: " + text.trimmingCharacters(in: .whitespacesAndNewlines))
""".write(to: driver, atomically: true, encoding: .utf8)

let bin = work.appendingPathComponent("bin")
try fm.createDirectory(at: bin, withIntermediateDirectories: true)
let exe = bin.appendingPathComponent("driver")
let swiftc = Process()
swiftc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
swiftc.arguments = ["swiftc", "-O", accessor.path, driver.path, "-o", exe.path]
try swiftc.run()
swiftc.waitUntilExit()
check(swiftc.terminationStatus == 0, "the generated accessor compiles (swiftc exit \(swiftc.terminationStatus))")
if swiftc.terminationStatus == 0 {
    // the bundle goes beside the executable, which is where the accessor looks when there is no .app
    try fm.copyItem(at: bundle, to: bin.appendingPathComponent(bundle.lastPathComponent))
    let run = Process()
    let pipe = Pipe()
    run.executableURL = exe
    run.standardOutput = pipe
    try run.run()
    let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    run.waitUntilExit()
    check(run.terminationStatus == 0, "Bundle.module resolved instead of trapping (exit \(run.terminationStatus))")
    check(out.contains("BUNDLE_MODULE_SAYS: hello from a package resource"),
          "Bundle.module read the resource, got \(out.trimmingCharacters(in: .whitespacesAndNewlines))")
}

// MARK: - 5. the paths the packager writes into the .app

let entries = ResourceBundles.entries(of: bundle)
check(entries.count == 5, "five files in the bundle (four resources + Info.plist), got \(entries.count)")
check(entries.contains { $0.0 == "Fixture_Feature.bundle/en.lproj/Localizable.strings" },
      "the .lproj path is kept under the bundle name in the .app")
check(!entries.contains { $0.0.hasPrefix("Payload/") }, "entries are relative to the .app root")

let ipa = work.appendingPathComponent("res.ipa")
let fake = work.appendingPathComponent("fakeexe")
try Data("#!/bin/sh\nexit 0\n".utf8).write(to: fake)
try IPAPackager.packageNativeApp(executable: fake,
                                 spec: AppBundleSpec(name: "Res Test", bundleID: "com.example.restest", executable: "ResTest"),
                                 extra: entries, output: ipa)
let out = work.appendingPathComponent("unpacked")
try ZipReader(url: ipa).extract(to: out)
let inApp = out.appendingPathComponent("Payload/Res Test.app/Fixture_Feature.bundle/en.lproj/Localizable.strings")
check(fm.fileExists(atPath: inApp.path),
      "the bundle lands at Payload/<App>.app/<bundle>/en.lproj/Localizable.strings, where Bundle.main finds it")

if failures.isEmpty {
    print("RESOURCESTEST OK")
} else {
    print("RESOURCESTEST FAILED: \(failures.count) check(s)")
    exit(1)
}
