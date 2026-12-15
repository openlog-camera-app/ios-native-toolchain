import Foundation

/// Binary targets: the part of SwiftPM that hands a package a prebuilt .xcframework. Download the zip the
/// manifest names, verify the checksum it declares, unpack it, choose the device slice, and tell the builder
/// how to link it. Nothing here executes anything from the package; the binary is data until it is linked.
enum BinaryTargets {
    /// One linked binary, in the shape the link line and the IPA need.
    struct Framework {
        var package: String
        var name: String
        /// Directory that goes on the framework search path: the parent of `<Name>.framework`.
        var searchDir: URL
        /// `<Name>.framework`, when the slice is a framework rather than a bare archive.
        var frameworkDir: URL?
        var staticLib: URL?
        var isDynamic: Bool
        var slice: String
    }

    struct Prepared {
        var frameworks: [Framework] = []
    }

    struct Spec {
        var package: String
        var name: String
        var url: String?
        var checksum: String?
        var path: String?
        var packageDir: URL
    }

    // MARK: - entry point

    static func prepare(specs: [Spec], cache: URL, log: (String) -> Void) throws -> Prepared {
        var out = Prepared()
        for spec in specs {
            let root = try xcframeworkRoot(for: spec, cache: cache, log: log)
            let (slice, entry) = try choose(entryIn: root, spec: spec)
            guard let resolved = resolve(root: root, lib: entry) else {
                throw ZipError("dep-binary: \(spec.package)/\(spec.name): the slice \(slice) names \(entry.libraryPath) / \(entry.binaryPath) but neither is in the archive")
            }
            let kind = try classify(resolved.binary)
            if resolved.libraryPath.pathExtension == "framework" {
                let name = resolved.libraryPath.deletingPathExtension().lastPathComponent
                let search = resolved.libraryPath.deletingLastPathComponent()
                out.frameworks.append(Framework(package: spec.package, name: name, searchDir: search,
                                                frameworkDir: resolved.libraryPath, staticLib: nil,
                                                isDynamic: kind == .dynamic, slice: slice))
                log("dep-binary: \(spec.package)/\(spec.name): slice \(slice) (\(kind == .dynamic ? "dynamic" : "static") framework), linking -framework \(name)"
                    + (kind == .dynamic ? ", embedding Frameworks/\(name).framework" : ""))
            } else {
                // A bare archive: the search path is its slice directory, which is also where its headers live.
                out.frameworks.append(Framework(package: spec.package, name: spec.name,
                                                searchDir: resolved.libraryPath.deletingLastPathComponent(),
                                                frameworkDir: nil, staticLib: resolved.binary,
                                                isDynamic: kind == .dynamic, slice: slice))
                log("dep-binary: \(spec.package)/\(spec.name): slice \(slice) (\(kind == .dynamic ? "dynamic" : "static") archive), linking \(resolved.binary.lastPathComponent)")
            }
        }
        return out
    }

    // MARK: - fetch, verify, unpack

    private static func xcframeworkRoot(for spec: Spec, cache: URL, log: (String) -> Void) throws -> URL {
        let fm = FileManager.default
        // A local .binaryTarget(path:) resolves inside the package that was already unpacked.
        if let p = spec.path, !p.isEmpty {
            let dir = spec.packageDir.appendingPathComponent(p)
            // .binaryTarget(path:) names the xcframework itself; tolerate a wrapper directory too.
            if dir.pathExtension == "xcframework", fm.fileExists(atPath: dir.appendingPathComponent("Info.plist").path) {
                log("dep-binary: \(spec.package)/\(spec.name): local \(p) in the package, no download")
                return dir
            }
            guard let root = findXCFramework(in: dir) else {
                throw ZipError("dep-binary: \(spec.package)/\(spec.name): \(p) is not an .xcframework in the unpacked package")
            }
            log("dep-binary: \(spec.package)/\(spec.name): local \(p) in the package, no download")
            return root
        }
        guard let urlString = spec.url, let url = URL(string: urlString) else {
            throw ZipError("dep-binary: \(spec.package)/\(spec.name): binaryTarget has no url and no path this builder can read")
        }
        guard let expected = spec.checksum, expected.count == 64 else {
            throw ZipError("dep-binary: \(spec.package)/\(spec.name): binaryTarget has no usable checksum; refusing to unpack an unverified binary")
        }
        let dir = cache.appendingPathComponent(expected, isDirectory: true)
        if let root = findXCFramework(in: dir) {
            log("dep-binary: \(spec.package)/\(spec.name): already unpacked from a previous build (sha256 \(expected.prefix(12)))")
            return root
        }
        let zip = cache.appendingPathComponent("\(expected).zip")
        if !fm.fileExists(atPath: zip.path) {
            log("dep-binary: \(spec.package)/\(spec.name): downloading \(url.lastPathComponent)")
            let data = try download(url)
            let actual = SHA256.hex(data)
            guard actual == expected.lowercased() else {
                throw ZipError("dep-binary: \(spec.package)/\(spec.name): checksum mismatch for \(url.lastPathComponent): the manifest declares \(expected) and the download is \(actual)")
            }
            try fm.createDirectory(at: cache, withIntermediateDirectories: true)
            try data.write(to: zip)
            log("dep-binary: \(spec.package)/\(spec.name): \(url.lastPathComponent) \(data.count) bytes, sha256 matches the manifest")
        } else {
            let data = try Data(contentsOf: zip, options: .mappedIfSafe)
            guard SHA256.hex(data) == expected.lowercased() else {
                throw ZipError("dep-binary: \(spec.package)/\(spec.name): the cached \(zip.lastPathComponent) no longer matches its checksum; deleting it")
            }
            log("dep-binary: \(spec.package)/\(spec.name): reusing the verified download")
        }
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let reader = try ZipReader(url: zip)
        let summary = try reader.extract(to: dir)
        log("dep-binary: \(spec.package)/\(spec.name): unpacked \(summary.files) file(s), \(summary.bytes) bytes")
        guard let root = findXCFramework(in: dir) else {
            throw ZipError("dep-binary: \(spec.package)/\(spec.name): the archive has no .xcframework inside it")
        }
        return root
    }

    /// The zip usually wraps the xcframework in a directory; find it at a shallow depth rather than guessing
    /// the wrapper's name.
    private static func findXCFramework(in dir: URL) -> URL? {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey]) else { return nil }
        for u in items where u.pathExtension == "xcframework" { return u }
        for u in items where (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            if let inner = findXCFramework(in: u) { return inner }
        }
        return nil
    }

    private static func download(_ url: URL) throws -> Data {
        var result: Result<Data, Error>?
        let sem = DispatchSemaphore(value: 0)
        let task = URLSession.shared.dataTask(with: url) { data, response, error in
            if let error { result = .failure(error); sem.signal(); return }
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                result = .failure(ZipError("HTTP \(http.statusCode) from \(url.absoluteString)"))
                sem.signal(); return
            }
            result = .success(data ?? Data())
            sem.signal()
        }
        task.resume()
        sem.wait()
        switch result {
        case .success(let d): return d
        case .failure(let e): throw ZipError("dep-binary: download failed: \(e.localizedDescription)")
        case nil: throw ZipError("dep-binary: download produced no result")
        }
    }

    // MARK: - slice choice

    struct Library {
        var libraryPath: String
        var binaryPath: String
        var identifier: String
        var platform: String
        var variant: String?
        var archs: [String]
    }

    struct Resolved {
        /// `<Name>.framework`, or the `.a` itself.
        var libraryPath: URL
        var binary: URL
    }

    /// Reads the xcframework's own Info.plist. The device slice is the only one this builder can link: iOS,
    /// arm64, and not the simulator variant.
    private static func choose(entryIn root: URL, spec: Spec) throws -> (String, Library) {
        let plist = root.appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let obj = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any],
              let libs = obj["AvailableLibraries"] as? [[String: Any]] else {
            throw ZipError("dep-binary: \(spec.package)/\(spec.name): the .xcframework has no readable Info.plist")
        }
        var described: [String] = []
        var device: [Library] = []
        for l in libs {
            let libraryPath = l["LibraryPath"] as? String ?? ""
            let binaryPath = l["BinaryPath"] as? String ?? ""
            let identifier = l["LibraryIdentifier"] as? String ?? libraryPath
            let platform = l["SupportedPlatform"] as? String ?? "?"
            let variant = l["SupportedPlatformVariant"] as? String
            let archs = l["SupportedArchitectures"] as? [String] ?? []
            described.append("\(identifier) [\(platform)\(variant.map { "/\($0)" } ?? "") \(archs.joined(separator: ","))]")
            guard platform == "ios", variant == nil, archs.contains("arm64"), !libraryPath.isEmpty, !binaryPath.isEmpty else { continue }
            device.append(Library(libraryPath: libraryPath, binaryPath: binaryPath, identifier: identifier,
                                  platform: platform, variant: variant, archs: archs))
        }
        guard !device.isEmpty else {
            throw ZipError("dep-binary: \(spec.package)/\(spec.name): no ios arm64 device slice in the xcframework; it contains \(described.joined(separator: ", "))")
        }
        // Prefer a static slice when the xcframework offers both: a static slice needs no embed and no nested
        // signing, which is the safer default for an app that is going to be re-signed and sideloaded.
        for lib in device {
            guard let binary = resolve(root: root, lib: lib)?.binary else { continue }
            if (try? classify(binary)) == .staticArchive { return (lib.identifier, lib) }
        }
        return (device[0].identifier, device[0])
    }

    /// Where a slice's files actually are. Xcode writes LibraryPath relative to the slice directory
    /// (`ios-arm64/ODProbe.framework` on disk, `ODProbe.framework` in the plist) while some archives in the wild
    /// write it relative to the xcframework root, and a few write BinaryPath relative to LibraryPath. Try each
    /// rather than trusting one.
    private static func resolve(root: URL, lib: Library) -> Resolved? {
        let fm = FileManager.default
        func exists(_ u: URL) -> Bool { fm.fileExists(atPath: u.path) }
        let sliceDir = root.appendingPathComponent(lib.identifier, isDirectory: true)
        let libraryCandidates = [sliceDir.appendingPathComponent(lib.libraryPath),
                                 root.appendingPathComponent(lib.libraryPath)]
        guard let library = libraryCandidates.first(where: exists) else { return nil }
        let base = (lib.binaryPath as NSString).lastPathComponent
        let binaryCandidates = [library.appendingPathComponent(base),
                                sliceDir.appendingPathComponent(lib.binaryPath),
                                root.appendingPathComponent(lib.binaryPath),
                                library.appendingPathComponent(lib.binaryPath)]
        guard let binary = binaryCandidates.first(where: exists) else { return nil }
        return Resolved(libraryPath: library, binary: binary)
    }

    enum Kind { case staticArchive, staticFramework, dynamic }

    /// Decided from the file, not from its name: a static archive starts with the ar magic, a dynamic library
    /// is a Mach-O whose filetype is MH_DYLIB.
    private static func classify(_ binary: URL) throws -> Kind {
        guard let h = try? FileHandle(forReadingFrom: binary) else {
            throw ZipError("dep-binary: cannot read \(binary.lastPathComponent)")
        }
        defer { try? h.close() }
        let head = h.readData(ofLength: 32)
        guard head.count >= 4 else { throw ZipError("dep-binary: \(binary.lastPathComponent) is empty") }
        if head.prefix(8) == Data("!<arch>\n".utf8) { return .staticArchive }
        let magic = head.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        // MH_MAGIC_64 little endian, MH_MAGIC big endian, and the fat wrappers.
        let isMachO64 = magic == 0xfeedfacf || magic == 0xcffaedfe
        let isFat = magic == 0xcafebabe || magic == 0xbebafeca
        guard isMachO64 || isFat else {
            throw ZipError("dep-binary: \(binary.lastPathComponent) is neither a static archive nor a Mach-O binary")
        }
        if isFat { return .dynamic }
        guard head.count >= 16 else { throw ZipError("dep-binary: \(binary.lastPathComponent) has a truncated Mach-O header") }
        let filetype = head.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 12, as: UInt32.self) }
        // MH_DYLIB = 6, MH_BUNDLE = 8. Anything else (MH_OBJECT = 1) is not a linkable image on its own.
        return (filetype == 6 || filetype == 8) ? .dynamic : .staticFramework
    }
}

/// SHA-256, because SwiftPM's binaryTarget checksum is the SHA-256 of the archive and the app must verify it
/// itself: CryptoKit would add a framework dependency and CommonCrypto needs a module map this SDK subset
/// does not ship.
enum SHA256 {
    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]

    static func hex(_ data: Data) -> String {
        digest(data).map { String(format: "%02x", $0) }.joined()
    }

    static func digest(_ data: Data) -> [UInt8] {
        var h: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
        var msg = [UInt8](data)
        let bitLen = UInt64(msg.count) * 8
        msg.append(0x80)
        while msg.count % 64 != 56 { msg.append(0) }
        for i in (0..<8).reversed() { msg.append(UInt8((bitLen >> (UInt64(i) * 8)) & 0xff)) }
        var w = [UInt32](repeating: 0, count: 64)
        var block = 0
        while block < msg.count {
            for i in 0..<16 {
                let j = block + i * 4
                w[i] = (UInt32(msg[j]) << 24) | (UInt32(msg[j + 1]) << 16) | (UInt32(msg[j + 2]) << 8) | UInt32(msg[j + 3])
            }
            for i in 16..<64 {
                let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7]
            for i in 0..<64 {
                let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let ch = (e & f) ^ (~e & g)
                let t1 = hh &+ s1 &+ ch &+ k[i] &+ w[i]
                let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let t2 = s0 &+ maj
                hh = g; g = f; f = e; e = d &+ t1; d = c; c = b; b = a; a = t1 &+ t2
            }
            h[0] = h[0] &+ a; h[1] = h[1] &+ b; h[2] = h[2] &+ c; h[3] = h[3] &+ d
            h[4] = h[4] &+ e; h[5] = h[5] &+ f; h[6] = h[6] &+ g; h[7] = h[7] &+ hh
            block += 64
        }
        var out = [UInt8]()
        for v in h { out.append(UInt8((v >> 24) & 0xff)); out.append(UInt8((v >> 16) & 0xff)); out.append(UInt8((v >> 8) & 0xff)); out.append(UInt8(v & 0xff)) }
        return out
    }

    private static func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }
}
