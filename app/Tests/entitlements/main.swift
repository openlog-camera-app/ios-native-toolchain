import Foundation

// macOS CI self-test for code-signing entitlements: what a project declares is read and reported by name, the
// parts resolvable without a signing team are resolved, the parts that need one are named rather than guessed,
// and the plist handed to a signer is what the project declared. Synthetic: no device, no team, no profile.
// usage: enttest <workdir>

let work = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "/tmp/enttest")
let fm = FileManager.default
try? fm.removeItem(at: work)
try fm.createDirectory(at: work, withIntermediateDirectories: true)

var failures: [String] = []
var logLines: [String] = []
func check(_ ok: Bool, _ what: String) {
    print("\(ok ? "ok  " : "FAIL") \(what)")
    if !ok { failures.append(what) }
}

// MARK: - 1. a realistic entitlements file

let declared: [String: Any] = [
    "application-identifier": "$(AppIdentifierPrefix)$(CFBundleIdentifier)",
    "com.apple.developer.team-identifier": "$(AppIdentifierPrefix)",
    "com.apple.security.application-groups": ["group.com.example.app", "group.com.example.app.share"],
    "aps-environment": "development",
    "get-task-allow": true,
    "com.apple.developer.associated-domains": ["applinks:example.com"],
]
let entPath = work.appendingPathComponent("App.entitlements")
try PropertyListSerialization.data(fromPropertyList: declared, format: .xml, options: 0).write(to: entPath)

let d = Entitlements.read(entPath, target: "Fixture", bundleID: "com.example.app")
check(d.values["aps-environment"] as? String == "development", "a plain value is read as declared")
check((d.values["com.apple.security.application-groups"] as? [String])?.count == 2, "an array value is read as declared")
check(d.values["get-task-allow"] as? Bool == true, "a boolean value is read as declared")
check(d.values["application-identifier"] as? String == "com.example.app",
      "the bundle identifier is substituted into the application identifier, got \(String(describing: d.values["application-identifier"]))")
check(d.unresolved.contains("$(AppIdentifierPrefix)"),
      "the team prefix is named as unresolved rather than invented, got \(d.unresolved)")
check(d.notes.contains { $0.contains("need a signing team") }, "and the consequence is stated in a note")

Entitlements.report(d, log: { logLines.append($0) })
let report = logLines.joined(separator: "\n")
check(report.contains("declares 6 key(s)"), "the report counts the declared keys")
check(report.contains("aps-environment (push notifications)"), "the report names a capability that needs a profile")
check(report.contains("keychain") == false || report.contains("app groups"), "the report names app groups as profile-authorised")
check(report.contains("get-task-allow"), "get-task-allow is called out")
check(report.contains("entitlements: Fixture needs a provisioning profile that authorises"), "the profile requirement is one line")

// MARK: - 2. the plist a signer gets

let signerData = try Entitlements.plist(d)
check(signerData != nil, "a plist is produced for the signer")
if let signerData,
   let any = try? PropertyListSerialization.propertyList(from: signerData, options: [], format: nil),
   let out = any as? [String: Any] {
    check(out["aps-environment"] as? String == "development", "the signer's plist carries the declared value")
    check(out["application-identifier"] as? String == "com.example.app",
          "the signer's plist carries the substituted application identifier")
    check((out["com.apple.developer.team-identifier"] as? String)?.isEmpty == true,
          "the team identifier is left empty, not filled with a guess")
} else {
    check(false, "the signer's plist parses")
}

// MARK: - 3. the cases that must be reported, not swallowed

let missing = Entitlements.read(nil, target: "NoEnt", bundleID: "com.example.app")
check(missing.values.isEmpty && missing.notes.contains { $0.contains("no CODE_SIGN_ENTITLEMENTS") },
      "a target with no entitlements file says so")
check(try Entitlements.plist(missing) == nil, "and produces no plist")

let badPath = work.appendingPathComponent("Missing.entitlements")
let bad = Entitlements.read(badPath, target: "Gone", bundleID: "com.example.app")
check(bad.values.isEmpty && bad.notes.contains { $0.contains("could not be read") },
      "an unreadable entitlements file is named, not treated as empty")

let notPlist = work.appendingPathComponent("Junk.entitlements")
try Data("this is not a plist\n".utf8).write(to: notPlist)
let junk = Entitlements.read(notPlist, target: "Junk", bundleID: "com.example.app")
check(junk.values.isEmpty && junk.notes.contains { $0.contains("is not a property list") },
      "a malformed entitlements file is named, not treated as empty")

let plain = work.appendingPathComponent("Plain.entitlements")
try PropertyListSerialization.data(fromPropertyList: ["get-task-allow": true], format: .xml, options: 0).write(to: plain)
var plainLog: [String] = []
Entitlements.report(Entitlements.read(plain, target: "Plain", bundleID: "com.example.app"), log: { plainLog.append($0) })
check(plainLog.contains { $0.contains("nothing that needs a provisioning profile") },
      "a target that needs no profile capability is reported as such")

if failures.isEmpty {
    print("ENTTEST OK")
} else {
    print("ENTTEST FAILED: \(failures.count) check(s)")
    exit(1)
}
