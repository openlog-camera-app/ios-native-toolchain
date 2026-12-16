import Foundation

// Runs the dependency detector over the fixture manifest and asserts the counts it must produce. Compiled and
// executed by the macOS self-test step, so the detector's behaviour is checked on every build, not just its
// compilation.
var lines: [String] = []
PackageManifest.report(projectRoot: URL(fileURLWithPath: CommandLine.arguments[1])) { lines.append($0) }
for l in lines { print(l) }

func count(_ needle: String) -> Int { lines.filter { $0.contains(needle) }.count }
let remote = count("dep: ")
let unreadable = count("CANNOT READ")
let unsupported = count("unsupported:")
let resolved = count("resolved=")
var failures: [String] = []
// 6 literal remote declarations: from, exact, range, upToNextMajor, upToNextMinor, revision.
if remote != 7 { failures.append("expected 7 readable dependencies (6 remote + 1 local), got \(remote)") }
if unreadable != 1 { failures.append("expected exactly 1 unreadable declaration (the url in a variable), got \(unreadable)") }
if unsupported != 0 { failures.append("expected 0 unsupported constructs (a package-level binaryTarget is downloaded, checksum-verified and linked, not refused), got \(unsupported)") }
if resolved != remote { failures.append("every dependency line should report a resolved state") }
if !lines.contains(where: { $0.contains("requirement=from 1.2.3") }) { failures.append("missing from: requirement") }
if !lines.contains(where: { $0.contains("requirement=range 2.60.0..<3.0.0") }) { failures.append("missing range requirement") }
if !lines.contains(where: { $0.contains("requirement=upToNextMajor 1.1.0") }) { failures.append("missing .upToNextMajor form") }
if !lines.contains(where: { $0.contains("requirement=revision 0123456789ab") }) { failures.append("missing revision requirement") }
if !lines.contains(where: { $0.contains("local path") }) { failures.append("missing the local path dependency") }
// Targets and products, for the build stage.
let tscan = PackageManifest.scanTargets(text: (try? String(contentsOfFile: CommandLine.arguments[1] + "/Package.swift", encoding: .utf8)) ?? "")
if tscan.products["FixtureLib"] != ["FixtureCore"] { failures.append("product FixtureLib should map to FixtureCore, got \(String(describing: tscan.products["FixtureLib"]))") }
if !tscan.targets.contains(where: { $0.name == "FixtureExtra" && $0.deps.contains("FixtureCore") && $0.deps.contains("product:Logging") }) {
    failures.append("FixtureExtra should depend on FixtureCore and product:Logging")
}
if !tscan.targets.contains(where: { $0.name == "FixtureTests" && $0.kind == "testTarget" }) { failures.append("testTarget not detected") }
// A library product is what makes a package importable; a package whose only products are plugins must not
// look importable, or its dependency chain gets resolved for nothing.
if tscan.linkableProducts != ["FixtureLib"] { failures.append("linkable products should be [FixtureLib], got \(tscan.linkableProducts)") }
if !tscan.pluginProducts.isEmpty { failures.append("the fixture has no plugin product; got \(tscan.pluginProducts)") }
// The shape that fooled the resolver once: a package whose only products are plugins, but whose targets
// include ordinary ones. A plugin product and a plugin target both read as `.plugin(...)`, so the scan has to
// tell them apart by their arguments, and it must never list a name twice.
let docPlugin = """
// swift-tools-version:5.7
import PackageDescription
let package = Package(
    name: "SwiftDocCPlugin",
    products: [
        .plugin(name: "Swift-DocC", targets: ["Swift-DocC"]),
        .plugin(name: "Swift-DocC Preview", targets: ["Swift-DocC Preview"]),
    ],
    targets: [
        .plugin(name: "Swift-DocC", capability: .command(intent: .documentationGeneration()), dependencies: ["snippet-extract"], path: "Plugins/Swift-DocC Convert"),
        .plugin(name: "Swift-DocC Preview", capability: .command(intent: .custom(verb: "preview", description: "preview")), dependencies: ["snippet-extract"]),
        .target(name: "SwiftDocCPluginUtilities"),
        .testTarget(name: "SwiftDocCPluginUtilitiesTests", dependencies: ["SwiftDocCPluginUtilities"]),
        .executableTarget(name: "snippet-extract", dependencies: ["Snippets"]),
    ]
)
"""
let dscan = PackageManifest.scanTargets(text: docPlugin)
if !dscan.linkableProducts.isEmpty { failures.append("a plugin-only package must have no linkable product, got \(dscan.linkableProducts)") }
if dscan.pluginProducts != ["Swift-DocC", "Swift-DocC Preview"] { failures.append("plugin products should be listed once each, got \(dscan.pluginProducts)") }
// The product maps a name to the targets it ships; the plugin target of the same name must not overwrite
// that mapping, which is what happened when both were read as products.
if dscan.products["Swift-DocC"] != ["Swift-DocC"] { failures.append("the plugin product should map to [Swift-DocC], got \(String(describing: dscan.products["Swift-DocC"]))") }
if !dscan.targets.contains(where: { $0.name == "Swift-DocC" && $0.kind == "plugin" }) { failures.append("the plugin target should still be listed as a target") }
if !dscan.targets.contains(where: { $0.name == "SwiftDocCPluginUtilities" && $0.kind == "target" }) { failures.append("the plugin's helper target should still be a target") }
if !dscan.targets.contains(where: { $0.name == "snippet-extract" && $0.kind == "executableTarget" }) { failures.append("the plugin's executable target should still be a target") }
// A binaryTarget whose url is built from a constant and an interpolation must be reported as unreadable rather
// than silently treated as missing: real manifests write their urls this way.
let computed = """
// swift-tools-version:5.9
import PackageDescription
let version = "1.2.3"
let base = "https://example.invalid/downloads"
let package = Package(
    name: "Computed",
    targets: [
        .binaryTarget(name: "Prebuilt", url: "\\(base)/Prebuilt-\\(version).xcframework.zip", checksum: "deadbeef"),
        .binaryTarget(name: "Plain", url: "https://example.invalid/Plain.xcframework.zip", checksum: String(repeating: "a", count: 64)),
    ]
)
"""
let cscan = PackageManifest.scanTargets(text: computed)
if let p = cscan.targets.first(where: { $0.name == "Prebuilt" }) {
    if p.url != nil { failures.append("a computed url must not be reported as a literal, got \(String(describing: p.url))") }
    if p.urlIsLiteral { failures.append("a computed url must be flagged as not literal") }
} else { failures.append("the computed binaryTarget should still be listed") }
if let p = cscan.targets.first(where: { $0.name == "Plain" }), !p.urlIsLiteral || p.url == nil {
    failures.append("a plain literal url must be read")
}
// A conditional block that cannot be true for an iOS build must not contribute a dependency, and a block this
// builder cannot evaluate must be kept rather than dropped.
// The Darwin-only target is appended to the package's targets, the way a real manifest adds one: a declaration
// that nothing appends is not part of the build graph, so the appended form is what has to be read.
let conditional = """
// swift-tools-version:5.9
import PackageDescription
#if canImport(Darwin)
let extra: [Target] = [.binaryTarget(name: "DarwinOnly", url: "https://example.invalid/D.xcframework.zip", checksum: String(repeating: "a", count: 64))]
#else
let extra: [Target] = []
#endif
var package = Package(
    name: "Conditional",
    products: [.library(name: "A", targets: ["A"])],
    dependencies: [.package(url: "https://github.com/apple/swift-log.git", from: "1.5.4")],
    targets: [.target(name: "A")] + extra
)
#if os(Linux)
package.dependencies.append(.package(url: "https://github.com/apple/swift-nio-zlib-support.git", from: "1.0.0"))
#endif
"""
let condScan = PackageManifest.scan(text: conditional)
if condScan.remoteCount != 1 { failures.append("the #if os(Linux) dependency must not be counted, got \(condScan.remoteCount): \(condScan.dependencies.compactMap { $0.url })") }
if !condScan.dependencies.contains(where: { $0.url?.contains("swift-log") == true }) { failures.append("the unconditional dependency must still be there") }
let condTargets = PackageManifest.scanTargets(text: conditional)
if !condTargets.targets.contains(where: { $0.name == "DarwinOnly" }) { failures.append("a canImport(Darwin) binaryTarget must be kept: \(condTargets.targets.map { $0.name })") }
if !PackageManifest.conditionalNotes(text: conditional).contains(where: { $0.contains("canImport(Darwin)") }) {
    failures.append("a condition this builder cannot evaluate must be reported, got \(PackageManifest.conditionalNotes(text: conditional))")
}
// The #else of a Linux-only block is the branch an iOS build takes.
let elseBranch = """
import PackageDescription
let package = Package(
    name: "E",
    dependencies: [
#if os(Linux)
        .package(url: "https://github.com/linux/only.git", from: "1.0.0"),
#else
        .package(url: "https://github.com/apple/swift-log.git", from: "1.5.4"),
#endif
    ],
    targets: []
)
"""
let elseScan = PackageManifest.scan(text: elseBranch)
if elseScan.remoteCount != 1 || elseScan.dependencies.first?.url?.contains("swift-log") != true {
    failures.append("the #else branch must be the one read, got \(elseScan.dependencies.compactMap { $0.url })")
}

if failures.isEmpty { print("manifesttest: OK (\(remote) dependencies, \(unreadable) unreadable, \(unsupported) unsupported)"); exit(0) }
for f in failures { print("manifesttest: FAIL " + f) }
exit(1)
