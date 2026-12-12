// swift-tools-version:5.9
import PackageDescription

let someURL = "https://github.com/example/hidden.git"

let package = Package(
    name: "Fixture",
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.2.3"),
        .package(url: "https://github.com/apple/swift-log.git", exact: "1.5.0"),
        .package(url: "https://github.com/apple/swift-nio.git", "2.60.0" ..< "3.0.0"),
        .package(url: "https://github.com/apple/swift-collections.git", .upToNextMajor(from: "1.1.0")),
        .package(url: "https://github.com/apple/swift-algorithms", .upToNextMinor(from: "1.2.0")),
        .package(path: "../LocalThing"),
        .package(url: someURL, from: "1.0.0"),
        .package(url: "https://github.com/example/multi-line.git",
                 revision: "0123456789abcdef0123456789abcdef01234567"),
    ],
    products: [
        .library(name: "FixtureLib", targets: ["FixtureCore"]),
    ],
    targets: [
        .target(name: "FixtureCore", dependencies: []),
        .target(name: "FixtureExtra", dependencies: ["FixtureCore", .product(name: "Logging", package: "swift-log")]),
        .testTarget(name: "FixtureTests", dependencies: ["FixtureCore"]),
        .binaryTarget(name: "Prebuilt", url: "https://example.com/x.zip", checksum: "abc"),
    ]
)
