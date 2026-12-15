// swift-tools-version:5.9
import PackageDescription

let version = "1.2.3"
let base = "https://example.invalid/downloads"

let package = Package(
    name: "Computed",
    products: [.library(name: "A", targets: ["A"])],
    targets: [
        .target(name: "A", path: "Sources/A"),
        .binaryTarget(name: "Prebuilt", url: "\(base)/Prebuilt-\(version).xcframework.zip", checksum: "deadbeef"),
    ]
)
