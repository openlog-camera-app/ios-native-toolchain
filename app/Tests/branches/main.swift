import Foundation

// macOS CI self-test for runtime environment conditionals in a package manifest: the branch that runs is decided
// by whether the variable is in this build's environment, and only the branch that cannot be decided is reported.
// usage: branchtest

var failures: [String] = []
func check(_ ok: Bool, _ what: String) {
    print("\(ok ? "ok  " : "FAIL") \(what)")
    if !ok { failures.append(what) }
}

// The shape swift-crypto uses.
let crypto = """
// swift-tools-version:5.9
import PackageDescription
import Foundation

var package = Package(
    name: "swift-crypto",
    products: [.library(name: "Crypto", targets: ["Crypto"])],
    targets: [.target(name: "Crypto")]
)

if ProcessInfo.processInfo.environment["SWIFTCI_USE_LOCAL_DEPS"] == nil {
    package.dependencies = [
        .package(url: "https://github.com/apple/swift-asn1.git", from: "1.2.0"),
    ]
} else {
    package.dependencies = [
        .package(path: "../swift-asn1"),
    ]
}
"""

let absent = ManifestBranches.select(crypto, environment: [:])
check(absent.decided.count == 1, "the conditional is decided, got \(absent.decided.count) decision(s)")
check(absent.decided.first?.contains("not set") == true, "and the log says the variable is not set, got \(absent.decided.first ?? "none")")
check(absent.undecided.isEmpty, "nothing is left undecided, got \(absent.undecided)")
check(absent.text.contains("https://github.com/apple/swift-asn1.git"), "the remote branch survives when the variable is absent")
check(!absent.text.contains("../swift-asn1"), "and the local branch is blanked out")
check(absent.text.components(separatedBy: "\n").count == crypto.components(separatedBy: "\n").count,
      "line numbers are preserved for anything that reports one")

let present = ManifestBranches.select(crypto, environment: ["SWIFTCI_USE_LOCAL_DEPS": "1"])
check(present.text.contains("../swift-asn1"), "the local branch is taken when the variable is set")
check(!present.text.contains("https://github.com/apple/swift-asn1.git"), "and the remote branch is blanked out")

// The inverted test.
let inverted = """
if ProcessInfo.processInfo.environment["USE_LOCAL"] != nil {
    package.dependencies = [.package(path: "../local")]
} else {
    package.dependencies = [.package(url: "https://github.com/x/y.git", from: "1.0.0")]
}
"""
let invAbsent = ManifestBranches.select(inverted, environment: [:])
check(invAbsent.text.contains("https://github.com/x/y.git") && !invAbsent.text.contains("../local"),
      "!= nil takes the else branch when the variable is absent")

// Something that genuinely cannot be decided is reported, not guessed.
let undecidable = """
if ProcessInfo.processInfo.environment["MODE"] == "local" {
    package.dependencies = [.package(path: "../local")]
}
"""
let u = ManifestBranches.select(undecidable, environment: ["MODE": "local"])
check(u.undecided.count == 1, "a comparison against a value is reported as undecidable, got \(u.undecided.count)")
check(u.text == undecidable, "and the text is left exactly as it was, so nothing is guessed")
check(u.decided.isEmpty, "and no branch is claimed as decided")

// A manifest with no runtime conditional is untouched.
let plain = "let package = Package(name: \"x\")"
check(ManifestBranches.select(plain, environment: [:]).text == plain, "a manifest with no conditional is unchanged")
check(ManifestBranches.select(plain, environment: [:]).decided.isEmpty, "and nothing is decided")

if failures.isEmpty {
    print("BRANCHTEST OK")
} else {
    print("BRANCHTEST FAILED: \(failures.count) check(s)")
    exit(1)
}
