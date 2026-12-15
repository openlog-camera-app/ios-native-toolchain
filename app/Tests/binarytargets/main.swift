import Foundation
// macOS CI self-test for BinaryTargets: the SHA-256 the checksum check depends on, the slice layout an
// xcframework really has, the Mach-O rules that decide static vs dynamic, and the unpack path. Everything here is
// synthetic, so it runs on every build without a network or a device.
// usage: binarytargettest <workdir>

let work = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "/tmp/bttest")
try? FileManager.default.removeItem(at: work)
try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

func check(_ ok: Bool, _ what: String) {
    // stderr, not stdout: a fatal error later in the run must not swallow the checks that already passed.
    FileHandle.standardError.write(Data("\(ok ? "ok  " : "FAIL") \(what)\n".utf8))
    if !ok { exit(1) }
}

// MARK: SHA-256

check(SHA256Hash.hex(Data()) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", "sha256 of empty input")
check(SHA256Hash.hex(Data("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "sha256 of abc")
check(SHA256Hash.hex(Data("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8))
      == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1", "sha256 of the 56-byte two-block vector")
check(SHA256Hash.hex(Data(repeating: 0x61, count: 1_000_000)) == "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0", "sha256 of a million 'a'")

// The streaming hasher is what the app actually uses, so prove it agrees with the in-memory one across chunk
// boundaries, including a size that is not a multiple of the 1 MB read.
do {
    var blob = Data()
    var x: UInt64 = 0x9e3779b97f4a7c15
    for _ in 0..<(1 << 21) + 37 { x = x &* 6364136223846793005 &+ 1442695040888963407; blob.append(UInt8((x >> 33) & 0xff)) }
    let file = work.appendingPathComponent("blob.bin")
    try blob.write(to: file)
    check(try SHA256Hash.hex(fileAt: file) == SHA256Hash.hex(blob), "streamed sha256 of a 2 MB file matches the in-memory hash")
}

check(BinaryTargets.normalizedChecksum(String(repeating: "A", count: 64)) == String(repeating: "a", count: 64), "checksum: uppercase hex is normalized")
check(BinaryTargets.normalizedChecksum(String(repeating: "a", count: 63)) == nil, "checksum: 63 characters refused")
check(BinaryTargets.normalizedChecksum(String(repeating: "../", count: 32)) == nil, "checksum: path characters refused")

// MARK: fixtures

let arMagic = Data("!<arch>\n".utf8)
let cpuArm64: UInt32 = 0x0100_000c

func put32(_ d: inout Data, _ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
func putBE32(_ d: inout Data, _ v: UInt32) { withUnsafeBytes(of: v.bigEndian) { d.append(contentsOf: $0) } }
func align8(_ n: Int) -> Int { (n + 7) & ~7 }

/// A thin arm64 Mach-O with an optional LC_ID_DYLIB and an LC_BUILD_VERSION for the given platform.
func machO(filetype: UInt32, installName: String? = nil, platform: UInt32? = 2, minOS: (Int, Int, Int) = (15, 0, 0)) -> Data {
    var cmds = Data()
    var ncmds: UInt32 = 0
    if let installName {
        var body = Data()
        let nameBytes = Array(installName.utf8) + [0]
        let size = align8(24 + nameBytes.count)
        put32(&body, 0x0d)                    // LC_ID_DYLIB
        put32(&body, UInt32(size))
        put32(&body, 24)                      // offset of the name from the command start
        put32(&body, 0)                       // timestamp
        put32(&body, 0)                       // current version
        put32(&body, 0)                       // compatibility version
        body.append(contentsOf: nameBytes)
        while body.count < size { body.append(0) }
        cmds.append(body)
        ncmds += 1
    }
    if let platform {
        var body = Data()
        put32(&body, 0x32)                    // LC_BUILD_VERSION
        put32(&body, 24)
        put32(&body, platform)
        put32(&body, UInt32((minOS.0 << 16) | (minOS.1 << 8) | minOS.2))
        put32(&body, UInt32((15 << 16)))      // sdk
        put32(&body, 0)                       // ntools
        cmds.append(body)
        ncmds += 1
    }
    var d = Data()
    put32(&d, 0xfeedfacf)                     // MH_MAGIC_64
    put32(&d, cpuArm64)
    put32(&d, 0)                              // cpusubtype
    put32(&d, filetype)
    put32(&d, ncmds)
    put32(&d, UInt32(cmds.count))
    put32(&d, 0)                              // flags
    put32(&d, 0)                              // reserved
    d.append(cmds)
    return d
}

/// A fat (universal) file holding one arm64 slice, the shape a universal static library has.
func fatArm64(_ inner: Data) -> Data {
    var d = Data()
    putBE32(&d, 0xcafebabe)
    putBE32(&d, 1)                            // one architecture
    putBE32(&d, cpuArm64)
    putBE32(&d, 0)
    putBE32(&d, 8 + 20)                       // offset of the slice
    putBE32(&d, UInt32(inner.count))
    putBE32(&d, 12)                           // align
    d.append(inner)
    return d
}

func writePlist(_ libraries: [[String: Any]], to root: URL) throws {
    let obj: [String: Any] = ["AvailableLibraries": libraries, "CFBundlePackageType": "XFWK",
                              "XCFrameworkFormatVersion": "1.0"]
    let data = try PropertyListSerialization.data(fromPropertyList: obj, format: .xml, options: 0)
    try data.write(to: root.appendingPathComponent("Info.plist"))
}

/// The layout Xcode writes: files under `<root>/<identifier>/`, and LibraryPath/BinaryPath relative to that
/// directory (verified against an archive built by `xcodebuild -create-xcframework` on macOS 15).
func frameworkSlice(root: URL, id: String, name: String, binary: Data) throws -> [String: Any] {
    let fw = root.appendingPathComponent(id).appendingPathComponent("\(name).framework")
    try FileManager.default.createDirectory(at: fw.appendingPathComponent("Modules"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: fw.appendingPathComponent("Headers"), withIntermediateDirectories: true)
    try binary.write(to: fw.appendingPathComponent(name))
    try Data("<?xml version=\"1.0\"?><plist version=\"1.0\"><dict/></plist>".utf8).write(to: fw.appendingPathComponent("Info.plist"))
    try Data("int \(name.lowercased())_answer(void);\n".utf8).write(to: fw.appendingPathComponent("Headers/\(name).h"))
    try Data("framework module \(name) { umbrella header \"\(name).h\" export * }".utf8)
        .write(to: fw.appendingPathComponent("Modules/module.modulemap"))
    return ["LibraryIdentifier": id, "LibraryPath": "\(name).framework", "BinaryPath": "\(name).framework/\(name)",
            "HeadersPath": "\(name).framework/Headers",
            "SupportedPlatform": "ios", "SupportedArchitectures": ["arm64"]]
}

func packageDir(_ name: String) throws -> URL {
    let dir = work.appendingPathComponent(name)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

func xcframework(_ pkg: URL, _ name: String) throws -> URL {
    let root = pkg.appendingPathComponent("\(name).xcframework")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

/// `local` picks `.binaryTarget(path:)` (the xcframework sitting in the package) instead of a url download.
func spec(_ name: String, pkg: URL, local: Bool = true, url: String? = nil, checksum: String? = nil) -> BinaryTargets.Spec {
    BinaryTargets.Spec(package: "pkg", name: name, url: url, checksum: checksum,
                       path: local ? "\(name).xcframework" : nil, packageDir: pkg)
}

let cache = work.appendingPathComponent("cache")
try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)

// MARK: a static framework slice, in the real layout

do {
    let pkg = try packageDir("static-fw")
    let root = try xcframework(pkg, "Foo")
    try writePlist([try frameworkSlice(root: root, id: "ios-arm64", name: "Foo", binary: arMagic)], to: root)
    var lines: [String] = []
    let prepared = try BinaryTargets.prepare(specs: [spec("Foo", pkg: pkg)], cache: cache, log: { lines.append($0) })
    let f = prepared.frameworks[0]
    check(prepared.frameworks.count == 1, "static framework: one binary")
    check(f.slice == "ios-arm64" && f.name == "Foo" && !f.isDynamic, "static framework: ios-arm64, static, named Foo")
    check(f.frameworkDir != nil && f.staticLib == nil, "static framework: linked as -framework")
    check(f.searchDir.lastPathComponent == "ios-arm64", "static framework: -F points at the slice directory")
    check(f.headersDir?.lastPathComponent == "Headers", "static framework: headers found through HeadersPath")
    check(lines.contains { $0.contains("slice ios-arm64 (static framework Foo.framework)") }, "static framework: log names the slice")
}

// MARK: a dynamic framework slice, with its install name

do {
    let pkg = try packageDir("dynamic-fw")
    let root = try xcframework(pkg, "Bar")
    try writePlist([try frameworkSlice(root: root, id: "ios-arm64", name: "Bar",
                                       binary: machO(filetype: 6, installName: "@rpath/Bar.framework/Bar"))], to: root)
    var lines: [String] = []
    let prepared = try BinaryTargets.prepare(specs: [spec("Bar", pkg: pkg)], cache: cache, log: { lines.append($0) })
    let f = prepared.frameworks[0]
    check(f.isDynamic, "dynamic framework: MH_DYLIB detected")
    check(f.installName == "@rpath/Bar.framework/Bar", "dynamic framework: install name read from LC_ID_DYLIB")
    check(f.rpath == "@executable_path/Frameworks", "dynamic framework: rpath derived from the @rpath install name")
    check(f.minOS == "15.0.0", "dynamic framework: minimum OS read from LC_BUILD_VERSION")
    check(lines.contains { $0.contains("embedding Frameworks/Bar.framework") && $0.contains("install name @rpath/Bar.framework/Bar") }, "dynamic framework: log names the install name")
}

// MARK: install names dyld could not resolve are refused, not linked

for (label, install) in [("absolute", "/Users/ci/Bar.framework/Bar"), ("bare", "Bar")] {
    let pkg = try packageDir("bad-install-\(label)")
    let root = try xcframework(pkg, "Bar")
    try writePlist([try frameworkSlice(root: root, id: "ios-arm64", name: "Bar",
                                       binary: machO(filetype: 6, installName: install))], to: root)
    do {
        _ = try BinaryTargets.prepare(specs: [spec("Bar", pkg: pkg)], cache: cache, log: { _ in })
        check(false, "\(label) install name should be refused")
    } catch {
        check("\(error)".contains(install), "\(label) install name: refused and quoted")
    }
}

// MARK: a dynamic slice with no LC_ID_DYLIB is refused

do {
    let pkg = try packageDir("no-id")
    let root = try xcframework(pkg, "Bar")
    try writePlist([try frameworkSlice(root: root, id: "ios-arm64", name: "Bar", binary: machO(filetype: 6))], to: root)
    do {
        _ = try BinaryTargets.prepare(specs: [spec("Bar", pkg: pkg)], cache: cache, log: { _ in })
        check(false, "a dylib with no LC_ID_DYLIB should be refused")
    } catch {
        check("\(error)".contains("no LC_ID_DYLIB"), "missing LC_ID_DYLIB: refused")
    }
}

// MARK: a fat static archive is static, not dynamic

do {
    let pkg = try packageDir("fat-static")
    let root = try xcframework(pkg, "Fat")
    try writePlist([try frameworkSlice(root: root, id: "ios-arm64", name: "Fat", binary: fatArm64(arMagic))], to: root)
    let prepared = try BinaryTargets.prepare(specs: [spec("Fat", pkg: pkg)], cache: cache, log: { _ in })
    check(!prepared.frameworks[0].isDynamic, "fat static archive: classified static, not dynamic")
}

// MARK: MH_BUNDLE is not linkable

do {
    let pkg = try packageDir("bundle")
    let root = try xcframework(pkg, "Bnd")
    try writePlist([try frameworkSlice(root: root, id: "ios-arm64", name: "Bnd", binary: machO(filetype: 8, installName: "@rpath/Bnd.framework/Bnd"))], to: root)
    do {
        _ = try BinaryTargets.prepare(specs: [spec("Bnd", pkg: pkg)], cache: cache, log: { _ in })
        check(false, "MH_BUNDLE should be refused")
    } catch {
        check("\(error)".contains("MH_BUNDLE"), "MH_BUNDLE: refused")
    }
}

// MARK: a simulator slice is refused, and the error says what the archive held

do {
    let pkg = try packageDir("sim-only")
    let root = try xcframework(pkg, "Baz")
    var sim = try frameworkSlice(root: root, id: "ios-arm64_x86_64-simulator", name: "Baz", binary: machO(filetype: 6, installName: "@rpath/Baz.framework/Baz", platform: 7))
    sim["SupportedPlatformVariant"] = "simulator"
    sim["SupportedArchitectures"] = ["arm64", "x86_64"]
    try writePlist([sim], to: root)
    do {
        _ = try BinaryTargets.prepare(specs: [spec("Baz", pkg: pkg)], cache: cache, log: { _ in })
        check(false, "simulator-only xcframework should be refused")
    } catch {
        let m = "\(error)"
        check(m.contains("no usable ios arm64 device slice") && m.contains("ios-arm64_x86_64-simulator"), "simulator-only: refused, error names what it contained")
    }
}

// MARK: a slice whose metadata says iOS but whose image is for the simulator is caught by the image

do {
    let pkg = try packageDir("lying-metadata")
    let root = try xcframework(pkg, "Liar")
    try writePlist([try frameworkSlice(root: root, id: "ios-arm64", name: "Liar",
                                       binary: machO(filetype: 6, installName: "@rpath/Liar.framework/Liar", platform: 7))], to: root)
    do {
        _ = try BinaryTargets.prepare(specs: [spec("Liar", pkg: pkg)], cache: cache, log: { _ in })
        check(false, "a simulator image labelled ios should be refused")
    } catch {
        check("\(error)".contains("simulator"), "mislabeled simulator image: refused on the image, not the metadata")
    }
}

// MARK: two usable device slices are ambiguous, not a preference

do {
    let pkg = try packageDir("ambiguous")
    let root = try xcframework(pkg, "Amb")
    let plain = try frameworkSlice(root: root, id: "ios-arm64", name: "Amb", binary: arMagic)
    var wide = try frameworkSlice(root: root, id: "ios-arm64_arm64e", name: "Amb2", binary: arMagic)
    wide["SupportedArchitectures"] = ["arm64", "arm64e"]
    try writePlist([plain, wide], to: root)
    do {
        _ = try BinaryTargets.prepare(specs: [spec("Amb", pkg: pkg)], cache: cache, log: { _ in })
        check(false, "two usable device slices should be refused as ambiguous")
    } catch {
        let m = "\(error)"
        check(m.contains("ambiguous") && m.contains("ios-arm64") && m.contains("ios-arm64_arm64e"), "two device slices: refused, both identifiers named")
    }
}

// MARK: a bare static archive slice, with its headers

do {
    let pkg = try packageDir("bare-archive")
    let root = try xcframework(pkg, "Lib")
    let slice = root.appendingPathComponent("ios-arm64")
    try FileManager.default.createDirectory(at: slice.appendingPathComponent("Headers"), withIntermediateDirectories: true)
    try arMagic.write(to: slice.appendingPathComponent("libLib.a"))
    try Data("int lib_answer(void);\n".utf8).write(to: slice.appendingPathComponent("Headers/Lib.h"))
    try writePlist([["LibraryIdentifier": "ios-arm64", "LibraryPath": "libLib.a", "BinaryPath": "libLib.a",
                     "HeadersPath": "Headers",
                     "SupportedPlatform": "ios", "SupportedArchitectures": ["arm64"]]], to: root)
    let prepared = try BinaryTargets.prepare(specs: [spec("Lib", pkg: pkg)], cache: cache, log: { _ in })
    let f = prepared.frameworks[0]
    check(f.frameworkDir == nil && f.staticLib?.lastPathComponent == "libLib.a", "bare archive: linked by path")
    check(f.searchDir.lastPathComponent == "ios-arm64", "bare archive: search dir is the slice directory")
    check(f.headersDir?.lastPathComponent == "Headers", "bare archive: HeadersPath honoured")
}

// MARK: paths that would leave the archive are refused

do {
    let pkg = try packageDir("escape")
    let root = try xcframework(pkg, "Esc")
    try FileManager.default.createDirectory(at: root.appendingPathComponent("ios-arm64"), withIntermediateDirectories: true)
    try writePlist([["LibraryIdentifier": "ios-arm64", "LibraryPath": "Esc.framework",
                     "BinaryPath": "../../../../etc/passwd", "SupportedPlatform": "ios",
                     "SupportedArchitectures": ["arm64"]]], to: root)
    do {
        _ = try BinaryTargets.prepare(specs: [spec("Esc", pkg: pkg)], cache: cache, log: { _ in })
        check(false, "a .. path should be refused")
    } catch {
        check("\(error)".contains("no usable ios arm64 device slice"), "path escape: slice rejected, nothing read outside the archive")
    }
}

// MARK: the download path, from a pre-seeded cache so no network is needed

func makeZip(_ entries: [(String, Data)]) -> Data {
    let w = ZipWriter()
    for (n, d) in entries { w.addFile(n, data: d) }
    return w.finish()
}

do {
    let pkg = try packageDir("zipped")
    let tree = work.appendingPathComponent("ziptree")
    let scratch = tree.appendingPathComponent("Release/Quux.xcframework")
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    try writePlist([try frameworkSlice(root: scratch, id: "ios-arm64", name: "Quux", binary: arMagic)], to: scratch)
    // An AppleDouble file next to the framework must not be mistaken for one.
    let macosx = tree.appendingPathComponent("Release/__MACOSX")
    try FileManager.default.createDirectory(at: macosx, withIntermediateDirectories: true)
    try Data("junk".utf8).write(to: macosx.appendingPathComponent("._Quux.xcframework"))
    let rels = ["Release/Quux.xcframework/Info.plist",
                "Release/Quux.xcframework/ios-arm64/Quux.framework/Quux",
                "Release/Quux.xcframework/ios-arm64/Quux.framework/Info.plist",
                "Release/Quux.xcframework/ios-arm64/Quux.framework/Headers/Quux.h",
                "Release/Quux.xcframework/ios-arm64/Quux.framework/Modules/module.modulemap",
                "Release/__MACOSX/._Quux.xcframework"]
    var entries: [(String, Data)] = []
    for rel in rels { entries.append((rel, try Data(contentsOf: tree.appendingPathComponent(rel)))) }
    check(entries.count >= 5, "zip fixture has the framework files")
    let zip = makeZip(entries)
    let sum = SHA256Hash.hex(zip)
    try zip.write(to: cache.appendingPathComponent("\(sum).zip"))
    let url = "https://example.invalid/Quux.xcframework.zip"

    var lines: [String] = []
    let prepared = try BinaryTargets.prepare(specs: [spec("Quux", pkg: pkg, local: false, url: url, checksum: sum.uppercased())], cache: cache, log: { lines.append($0) })
    check(prepared.frameworks[0].name == "Quux" && prepared.frameworks[0].slice == "ios-arm64", "verified zip: unpacked, AppleDouble ignored, slice chosen")
    check(lines.contains { $0.contains("reusing the verified download") }, "verified zip: checksum re-checked from cache")
    check(lines.contains { $0.contains("unpacked") }, "verified zip: log reports the unpack")

    // The second run uses the marker and does not unpack again.
    lines = []
    _ = try BinaryTargets.prepare(specs: [spec("Quux", pkg: pkg, local: false, url: url, checksum: sum)], cache: cache, log: { lines.append($0) })
    check(lines.contains { $0.contains("already unpacked and verified") }, "verified zip: second run reuses the verified extraction")

    // A tampered archive must not reach the unpacker, and must be deleted so the next build can recover.
    let bad = work.appendingPathComponent("bad-cache")
    try FileManager.default.createDirectory(at: bad, withIntermediateDirectories: true)
    var tampered = zip
    tampered[tampered.count - 1] = tampered[tampered.count - 1] ^ 0xff
    try tampered.write(to: bad.appendingPathComponent("\(sum).zip"))
    do {
        _ = try BinaryTargets.prepare(specs: [spec("Quux", pkg: pkg, local: false, url: url, checksum: sum)], cache: bad, log: { _ in })
        check(false, "tampered cached zip should be refused")
    } catch {
        check("\(error)".contains("no longer") || "\(error)".contains("hashed to"), "tampered cached zip: refused")
        check(!FileManager.default.fileExists(atPath: bad.appendingPathComponent("\(sum).zip").path), "tampered cached zip: deleted so the next build recovers")
    }

    // A manifest with no checksum, or a non-https url, is refused before anything is fetched.
    do {
        _ = try BinaryTargets.prepare(specs: [spec("Quux", pkg: pkg, local: false, url: url, checksum: nil)], cache: work.appendingPathComponent("empty-cache"), log: { _ in })
        check(false, "a binaryTarget without a checksum should be refused")
    } catch {
        check("\(error)".contains("not 64 hexadecimal characters"), "missing checksum: refused")
    }
    do {
        _ = try BinaryTargets.prepare(specs: [spec("Quux", pkg: pkg, local: false, url: "http://example.invalid/Q.zip", checksum: sum)], cache: work.appendingPathComponent("empty-cache"), log: { _ in })
        check(false, "an http url should be refused")
    } catch {
        check("\(error)".contains("not https"), "http url: refused")
    }
}

print("binarytargettest: all checks passed")
