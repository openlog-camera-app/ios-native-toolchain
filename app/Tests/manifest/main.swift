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
if unsupported != 1 { failures.append("expected 1 unsupported construct (binaryTarget), got \(unsupported)") }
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
if failures.isEmpty { print("manifesttest: OK (\(remote) dependencies, \(unreadable) unreadable, \(unsupported) unsupported)"); exit(0) }
for f in failures { print("manifesttest: FAIL " + f) }
exit(1)
