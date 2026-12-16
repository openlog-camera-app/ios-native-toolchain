import Foundation

// macOS CI self-test for the target scanner's `#if` handling: a manifest that declares its targets twice, once
// per platform, must read the way a Mac reads it - one declaration per target, from the branch a Mac takes.
// usage: targetscantest

var failures: [String] = []
func check(_ ok: Bool, _ what: String) {
    print("\(ok ? "ok  " : "FAIL") \(what)")
    if !ok { failures.append(what) }
}

// ZIPFoundation's shape: Compression on Darwin, a system library elsewhere.
let zip = """
// swift-tools-version:5.9
import PackageDescription

#if canImport(Compression)
let extra: [Target] = []
#else
let extra: [Target] = [.systemLibrary(name: "CZLib", pkgConfig: "zlib")]
#endif

let package = Package(
    name: "ZIPFoundation",
    products: [.library(name: "ZIPFoundation", targets: ["ZIPFoundation"])],
    targets: [
        .target(name: "ZIPFoundation", path: "Sources/ZIPFoundation")
    ] + extra
)
"""
let z = PackageManifest.scanTargets(text: zip)
let zNames = z.targets.map { $0.name }
check(zNames.filter { $0 == "ZIPFoundation" }.count == 1, "ZIPFoundation is declared once, got \(zNames)")
check(!zNames.contains("CZLib"), "the non-Darwin system library is not read as a target of this build, got \(zNames)")

// swift-crypto's shape: the same target under two conditions.
let crypto = """
#if canImport(Darwin)
let platformTargets: [Target] = [
    .target(name: "CCryptoBoringSSL", path: "Sources/CCryptoBoringSSL")
]
#else
let platformTargets: [Target] = [
    .target(name: "CCryptoBoringSSL", path: "Sources/CCryptoBoringSSL-linux")
]
#endif

let package = Package(name: "swift-crypto", targets: platformTargets)
"""
let c = PackageManifest.scanTargets(text: crypto)
check(c.targets.filter { $0.name == "CCryptoBoringSSL" }.count == 1,
      "a target declared under both #if and #else is read once, got \(c.targets.map { $0.name })")

// A binary target behind #if canImport(Darwin) is kept, because a Mac has Darwin.
let bin = """
#if canImport(Darwin)
let openSSL: [Target] = [
    .binaryTarget(name: "OpenSSL", url: "https://example.com/OpenSSL.xcframework.zip", checksum: "37846a8bd302cb2443eff47f1045ab844d0cd40bf82cc6159cfad9aa5c3eff9e")
]
#else
let openSSL: [Target] = []
#endif
let package = Package(name: "p", targets: [.target(name: "A")] + openSSL)
"""
let b = PackageManifest.scanTargets(text: bin)
let binaries = b.targets.filter { $0.kind == "binaryTarget" }
check(binaries.count == 1, "the Darwin-only binary target is read once, got \(binaries.count)")
check(binaries.first?.url == "https://example.com/OpenSSL.xcframework.zip", "with its url, got \(binaries.first?.url ?? "none")")
check(binaries.first?.urlIsLiteral == true, "and the url is recognised as a literal")

// os(Linux) blocks are certainly not this build.
let linux = """
#if os(Linux)
let p: [Target] = [.target(name: "LinuxOnly")]
#else
let p: [Target] = [.target(name: "DarwinOnly")]
#endif
"""
let l = PackageManifest.scanTargets(text: linux)
check(l.targets.map { $0.name } == ["DarwinOnly"], "an os(Linux) target is dropped and the else branch kept, got \(l.targets.map { $0.name })")

// A `.target(name:)` inside another target's dependencies is a reference, not a declaration: swift-crypto
// declares the same five C targets a second time in a dependency list, and reading those as declarations built
// every one of them twice.
let refs = """
let package = Package(
    name: "swift-crypto",
    targets: [
        .target(name: "CCryptoBoringSSL", path: "Sources/CCryptoBoringSSL"),
        .target(
            name: "CryptoExtras",
            dependencies: [
                .target(name: "CCryptoBoringSSL", condition: .when(platforms: [.linux]))
            ],
            path: "Sources/CryptoExtras"
        )
    ]
)
"""
let r = PackageManifest.scanTargets(text: refs)
check(r.targets.filter { $0.name == "CCryptoBoringSSL" }.count == 1,
      "a dependency reference to a target is not read as a second declaration, got \(r.targets.map { $0.name })")
check(r.targets.first { $0.name == "CryptoExtras" }?.deps == ["CCryptoBoringSSL"],
      "and the reference is still recorded as a dependency, got \(r.targets.first { $0.name == "CryptoExtras" }?.deps ?? [])")

// A binary target appended from a top-level array is still a declaration: `targets: [...] + extraTargets`.
let appended = """
#if canImport(Darwin)
let extraTargets: [Target] = [
    .binaryTarget(name: "OpenSSL", url: "https://example.com/OpenSSL.xcframework.zip", checksum: "37846a8bd302cb2443eff47f1045ab844d0cd40bf82cc6159cfad9aa5c3eff9e")
]
#else
let extraTargets: [Target] = []
#endif
let package = Package(
    name: "CodeSignKit",
    targets: [
        .target(name: "CodeSignKit", path: "Sources")
    ] + extraTargets
)
"""
let a = PackageManifest.scanTargets(text: appended)
check(a.targets.filter { $0.kind == "binaryTarget" }.count == 1,
      "a binary target appended from a top-level array is read, got \(a.targets.map { $0.kind + ":" + $0.name })")
check(a.targets.filter { $0.name == "CodeSignKit" }.count == 1, "and the target itself is read once")

// An array that only a test target uses is not a declaration of a build target.
let testOnly = """
let testOnlyTargets: [Target] = [
    .target(name: "OpenSSL")
]
let package = Package(
    name: "p",
    targets: [
        .target(name: "A"),
        .testTarget(name: "ATests", dependencies: ["A"] + testOnlyTargets)
    ]
)
"""
let t = PackageManifest.scanTargets(text: testOnly)
check(!t.targets.contains { $0.name == "OpenSSL" },
      "a target name that only a test target depends on is not read as a declaration, got \(t.targets.map { $0.name })")

// Dependencies held in a variable: AnisetteKit writes `dependencies: unicornCoreDependencies`, and losing them
// loses the dependency on its Unicorn binary.
let variableDeps = """
let unicornCoreDependencies: [Target.Dependency] = [
    "Unicorn"
]
let package = Package(
    name: "AnisetteKit",
    targets: [
        .target(name: "anisette_core", dependencies: unicornCoreDependencies, path: "Native"),
        .target(name: "AnisetteKit", dependencies: ["anisette_core"], path: ".")
    ] + unicornBinaryTargets
)
let unicornBinaryTargets: [Target] = [
    .binaryTarget(name: "Unicorn", url: "https://example.com/Unicorn.xcframework.zip", checksum: "52e4ac9e2d704c4941adc2c381df8706aabf673dc843611a90b33ad349d562db")
]
"""
let v = PackageManifest.scanTargets(text: variableDeps)
check(v.targets.first { $0.name == "anisette_core" }?.deps == ["Unicorn"],
      "a dependencies: array held in a variable is followed, got \(v.targets.first { $0.name == "anisette_core" }?.deps ?? [])")
check(v.targets.filter { $0.kind == "binaryTarget" }.count == 1, "and the binary target appended from a variable is read")

// The same for an array plus a variable.
let mixed = """
let extra: [Target.Dependency] = ["B"]
let package = Package(
    name: "p",
    targets: [.target(name: "A", dependencies: ["C"] + extra)]
)
"""
let m = PackageManifest.scanTargets(text: mixed)
check(m.targets.first { $0.name == "A" }?.deps.sorted() == ["B", "C"],
      "an array plus a variable in dependencies: reads both, got \(m.targets.first { $0.name == "A" }?.deps ?? [])")

if failures.isEmpty {
    print("TARGETSCANTEST OK")
} else {
    print("TARGETSCANTEST FAILED: \(failures.count) check(s)")
    exit(1)
}
