import Foundation
// usage: projtest <projectdir> <odcc-test> <sdk> <resdir> <sdkver> <out.ipa> <workdir>
let a = CommandLine.arguments
let plan = ProjectScanner.scan(URL(fileURLWithPath: a[1]))
print("PLAN kind=\(plan.kind) name=\(plan.name) bundle=\(plan.bundleID) minOS=\(plan.minOS) src=\(plan.sources.map{$0.lastPathComponent}) swift=\(plan.swiftSources.count) res=\(plan.resources.map{$0.lastPathComponent}) sb=\(plan.storyboards.map{$0.lastPathComponent}) assets=\(plan.xcassets.count) info=\(plan.infoPlist?.lastPathComponent ?? "nil") fw=\(plan.frameworks)")
func run(_ sub: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: a[2]); p.arguments = [sub] + args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    try! p.run(); let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}
let t = ToolRunner(cc: { run("cc", $0) }, ld: { run("ld", $0) }, sdk: a[3], resourceDir: a[4], sdkVersion: a[5])
do { _ = try ProjectBuilder.build(plan, tools: t, output: URL(fileURLWithPath: a[6]), work: URL(fileURLWithPath: a[7])) { print($0) }; print("PROJTEST OK") }
catch { print("PROJTEST FAIL: \(error)"); exit(1) }
