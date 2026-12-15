import Foundation
// macOS CI self-test for BinaryTargets: the SHA-256 the checksum check depends on, the slice choice, and the
// unpack path. Everything here is synthetic, so it runs on every build without a network or a device.
// usage: binarytargettest <workdir>

let work = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "/tmp/bttest")
try? FileManager.default.removeItem(at: work)
try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

func check(_ ok: Bool, _ what: String) {
    print("\(ok ? "ok  " : "FAIL") \(what)")
    if !ok { exit(1) }
}

// MARK: SHA-256

// FIPS 180-4 vectors plus a long one, so a padding or block-count mistake cannot pass.
check(SHA256.hex(Data()) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", "sha256 of empty input")
check(SHA256.hex(Data("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "sha256 of abc")
check(SHA256.hex(Data("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8))
      == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1", "sha256 of the 56-byte two-block vector")
check(SHA256.hex(Data(repeating: 0x61, count: 1_000_000)) == "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0", "sha256 of a million 'a'")

// MARK: fixtures

let arMagic = Data("!<arch>\n".utf8)
/// A 32-byte 64-bit Mach-O header with the given filetype: 6 is MH_DYLIB, 8 is MH_BUNDLE.
func machO(_ filetype: UInt32) -> Data {
    var d = Data()
    func put(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
    put(0xfeedfacf)   // MH_MAGIC_64
    put(0x0100000c)   // CPU_TYPE_ARM64
    put(0)            // cpusubtype
    put(filetype)
    put(6)            // ncmds
    put(0)            // sizeofcmds
    put(0)            // flags
    put(0)            // reserved
    return d
}

func writePlist(_ libraries: [[String: Any]], to root: URL) throws {
    let obj: [String: Any] = ["AvailableLibraries": libraries, "CFBundlePackageType": "XFWK",
                              "XCFrameworkFormatVersion": "1.0"]
    let data = try PropertyListSerialization.data(fromPropertyList: obj, format: .xml, options: 0)
    try data.write(to: root.appendingPathComponent("Info.plist"))
}

/// A framework slice: `<root>/<id>/<Name>.framework/{<Name>, Info.plist, Modules/module.modulemap}`.
func frameworkSlice(root: URL, id: String, name: String, binary: Data) throws -> [String: Any] {
    let fw = root.appendingPathComponent(id).appendingPathComponent("\(name).framework")
    try FileManager.default.createDirectory(at: fw.appendingPathComponent("Modules"), withIntermediateDirectories: true)
    try binary.write(to: fw.appendingPathComponent(name))
    try Data("<?xml version=\"1.0\"?><plist version=\"1.0\"><dict/></plist>".utf8).write(to: fw.appendingPathComponent("Info.plist"))
    try Data("framework module \(name) { umbrella header \"\(name).h\" export * }".utf8)
        .write(to: fw.appendingPathComponent("Modules/module.modulemap"))
    // The shape Xcode 16 actually writes, checked against an archive built by xcodebuild: the files sit under
    // the slice directory, and both paths are relative to that directory, not to the .xcframework root.
    return ["LibraryIdentifier": id, "LibraryPath": "\(name).framework", "BinaryPath": "\(name).framework/\(name)",
            "SupportedPlatform": "ios", "SupportedArchitectures": ["arm64"]]
}

func packageDir(_ name: String) throws -> URL {
    let dir = work.appendingPathComponent(name)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

let cache = work.appendingPathComponent("cache")
try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)

// MARK: local .binaryTarget(path:), static framework

do {
    let pkg = try packageDir("static-fw")
    let root = pkg.appendingPathComponent("Foo.xcframework")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try writePlist([try frameworkSlice(root: root, id: "ios-arm64", name: "Foo", binary: arMagic)], to: root)
    let spec = BinaryTargets.Spec(package: "pkg", name: "Foo", url: nil, checksum: nil, path: "Foo.xcframework", packageDir: pkg)
    var lines: [String] = []
    let prepared = try BinaryTargets.prepare(specs: [spec], cache: cache, log: { lines.append($0) })
    let f = prepared.frameworks[0]
    check(prepared.frameworks.count == 1, "local static framework: one binary")
    check(f.slice == "ios-arm64" && f.name == "Foo" && f.isDynamic == false, "local static framework: ios-arm64 slice, not dynamic")
    check(f.frameworkDir != nil && f.staticLib == nil, "local static framework: linked as -framework")
    check(f.searchDir.lastPathComponent == "ios-arm64", "local static framework: search dir is the slice directory")
    check(lines.contains { $0.contains("slice ios-arm64 (static framework)") }, "local static framework: log names the slice")
}

// MARK: dynamic slice, embedded

do {
    let pkg = try packageDir("dynamic-fw")
    let root = pkg.appendingPathComponent("Bar.xcframework")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try writePlist([try frameworkSlice(root: root, id: "ios-arm64", name: "Bar", binary: machO(6))], to: root)
    let spec = BinaryTargets.Spec(package: "pkg", name: "Bar", url: nil, checksum: nil, path: "Bar.xcframework", packageDir: pkg)
    var lines: [String] = []
    let prepared = try BinaryTargets.prepare(specs: [spec], cache: cache, log: { lines.append($0) })
    check(prepared.frameworks[0].isDynamic, "dynamic framework: MH_DYLIB slice detected as dynamic")
    check(lines.contains { $0.contains("embedding Frameworks/Bar.framework") }, "dynamic framework: log says it will be embedded")
}

// MARK: simulator slices are refused, and the error says what was in the archive

do {
    let pkg = try packageDir("sim-only")
    let root = pkg.appendingPathComponent("Baz.xcframework")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    var sim = try frameworkSlice(root: root, id: "ios-arm64_x86_64-simulator", name: "Baz", binary: machO(6))
    sim["SupportedPlatformVariant"] = "simulator"
    sim["SupportedArchitectures"] = ["arm64", "x86_64"]
    try writePlist([sim], to: root)
    let spec = BinaryTargets.Spec(package: "pkg", name: "Baz", url: nil, checksum: nil, path: "Baz.xcframework", packageDir: pkg)
    do {
        _ = try BinaryTargets.prepare(specs: [spec], cache: cache, log: { _ in })
        check(false, "simulator-only xcframework should be refused")
    } catch {
        let m = "\(error)"
        check(m.contains("no ios arm64 device slice") && m.contains("ios-arm64_x86_64-simulator"), "simulator-only xcframework: refused, error names what it contains")
    }
}

// MARK: the same framework, with LibraryPath written relative to the .xcframework root instead of the slice

do {
    let pkg = try packageDir("root-relative")
    let root = pkg.appendingPathComponent("Rel.xcframework")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    var lib = try frameworkSlice(root: root, id: "ios-arm64", name: "Rel", binary: arMagic)
    lib["LibraryPath"] = "ios-arm64/Rel.framework"
    lib["BinaryPath"] = "ios-arm64/Rel.framework/Rel"
    try writePlist([lib], to: root)
    let spec = BinaryTargets.Spec(package: "pkg", name: "Rel", url: nil, checksum: nil, path: "Rel.xcframework", packageDir: pkg)
    let prepared = try BinaryTargets.prepare(specs: [spec], cache: cache, log: { _ in })
    check(prepared.frameworks[0].name == "Rel" && prepared.frameworks[0].isDynamic == false, "root-relative paths: framework found and linked")
}

// MARK: a bare static archive slice

do {
    let pkg = try packageDir("bare-archive")
    let root = pkg.appendingPathComponent("Lib.xcframework")
    let slice = root.appendingPathComponent("ios-arm64")
    try FileManager.default.createDirectory(at: slice.appendingPathComponent("Headers"), withIntermediateDirectories: true)
    try arMagic.write(to: slice.appendingPathComponent("libLib.a"))
    try Data("int lib_answer(void);\n".utf8).write(to: slice.appendingPathComponent("Headers/Lib.h"))
    try writePlist([["LibraryIdentifier": "ios-arm64", "LibraryPath": "libLib.a", "BinaryPath": "libLib.a",
                     "SupportedPlatform": "ios", "SupportedArchitectures": ["arm64"]]], to: root)
    let spec = BinaryTargets.Spec(package: "pkg", name: "Lib", url: nil, checksum: nil, path: "Lib.xcframework", packageDir: pkg)
    let prepared = try BinaryTargets.prepare(specs: [spec], cache: cache, log: { _ in })
    let f = prepared.frameworks[0]
    check(f.frameworkDir == nil && f.staticLib?.lastPathComponent == "libLib.a", "bare archive slice: linked by path, not -framework")
    check(f.searchDir.lastPathComponent == "ios-arm64", "bare archive slice: search dir is the slice directory")
    check(FileManager.default.fileExists(atPath: f.searchDir.appendingPathComponent("Headers/Lib.h").path), "bare archive slice: headers found beside the archive")
}

// MARK: the download path, from a pre-seeded cache so no network is needed

func makeZip(_ entries: [(String, Data)]) -> Data {
    let w = ZipWriter()
    for (n, d) in entries { w.addFile(n, data: d) }
    return w.finish()
}

do {
    let pkg = try packageDir("zipped")
    // Build the tree in a scratch dir, then zip it under a wrapper directory the way a release zip looks.
    let tree = work.appendingPathComponent("ziptree")
    let scratch = tree.appendingPathComponent("Release/Quux.xcframework")
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    try writePlist([try frameworkSlice(root: scratch, id: "ios-arm64", name: "Quux", binary: arMagic)], to: scratch)
    var entries: [(String, Data)] = []
    let fm = FileManager.default
    let base = tree.path
    if let en = fm.enumerator(at: tree, includingPropertiesForKeys: [.isDirectoryKey]) {
        for case let f as URL in en {
            if (try? f.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { continue }
            entries.append((String(f.path.dropFirst(base.count + 1)), try Data(contentsOf: f)))
        }
    }
    check(entries.count >= 4, "zip fixture has the framework files")
    let zip = makeZip(entries)
    let sum = SHA256.hex(zip)
    try zip.write(to: cache.appendingPathComponent("\(sum).zip"))

    let spec = BinaryTargets.Spec(package: "pkg", name: "Quux", url: "https://example.invalid/Quux.zip", checksum: sum, path: nil, packageDir: pkg)
    var lines: [String] = []
    let prepared = try BinaryTargets.prepare(specs: [spec], cache: cache, log: { lines.append($0) })
    check(prepared.frameworks[0].name == "Quux" && prepared.frameworks[0].slice == "ios-arm64", "verified zip: unpacked and slice chosen")
    check(lines.contains { $0.contains("reusing the verified download") }, "verified zip: checksum re-checked from cache")
    check(lines.contains { $0.contains("unpacked") }, "verified zip: log reports the unpack")

    // A tampered archive must not reach the unpacker.
    let bad = work.appendingPathComponent("bad-cache")
    try FileManager.default.createDirectory(at: bad, withIntermediateDirectories: true)
    var tampered = zip
    tampered[tampered.count - 1] = tampered[tampered.count - 1] ^ 0xff
    try tampered.write(to: bad.appendingPathComponent("\(sum).zip"))
    do {
        _ = try BinaryTargets.prepare(specs: [spec], cache: bad, log: { _ in })
        check(false, "tampered cached zip should be refused")
    } catch {
        check("\(error)".contains("no longer matches its checksum"), "tampered cached zip: refused before unpacking")
    }

    // And a manifest with no checksum must not be unpacked at all.
    let noSum = BinaryTargets.Spec(package: "pkg", name: "Quux", url: "https://example.invalid/Quux.zip", checksum: nil, path: nil, packageDir: pkg)
    do {
        _ = try BinaryTargets.prepare(specs: [noSum], cache: work.appendingPathComponent("empty-cache"), log: { _ in })
        check(false, "a binaryTarget without a checksum should be refused")
    } catch {
        check("\(error)".contains("no usable checksum"), "missing checksum: refused")
    }
}

print("binarytargettest: all checks passed")
