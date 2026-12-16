import Foundation

/// Binary targets: the part of SwiftPM that hands a package a prebuilt .xcframework. Download the zip the
/// manifest names, verify the checksum it declares, unpack it, choose the device slice, and tell the builder
/// how to link it. Nothing here executes anything from the package; the binary is data until it is linked.
///
/// The rules below follow what an XCFramework actually contains, which is stricter than what its Info.plist
/// claims: the slice directory holds the library, `LibraryPath` and `BinaryPath` are both relative to that
/// directory, and a slice is only usable if the Mach-O inside it is an arm64 iOS image with a linkable type.
enum BinaryTargets {
    /// One linked binary, in the shape the link line and the IPA need.
    struct Framework {
        var package: String
        var name: String
        /// Directory to put on the framework search path: the parent of `<Name>.framework`.
        var searchDir: URL
        /// `<Name>.framework`, when the slice is a framework rather than a bare archive.
        var frameworkDir: URL?
        /// The bare `.a`, when the slice is an archive.
        var staticLib: URL?
        /// Where this slice's public headers are, when it has any.
        var headersDir: URL?
        var isDynamic: Bool
        var slice: String
        /// LC_ID_DYLIB of the chosen image, for a dynamic slice.
        var installName: String?
        /// The rpath the app needs so this framework is found at launch, when the install name requires one.
        var rpath: String?
        /// Minimum OS the image was built for, as written in its load commands.
        var minOS: String?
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
        var byName: [String: (checksum: String, framework: Framework)] = [:]
        for spec in specs {
            let root = try xcframeworkRoot(for: spec, cache: cache, log: log)
            let chosen = try choose(entryIn: root, spec: spec, log: log)
            let identity = spec.checksum?.lowercased() ?? "local:\(root.path)"
            if let seen = byName[chosen.name] {
                if seen.checksum == identity {
                    log("dep-binary: \(spec.package)/\(spec.name): \(chosen.name).framework is already provided by \(seen.framework.package) with the same checksum; linking it once")
                    continue
                }
                throw ZipError("dep-binary: two different binaries are both named \(chosen.name).framework: \(seen.framework.package) (sha256 \(seen.checksum.prefix(12))) and \(spec.package) (sha256 \(identity.prefix(12))). One of them would silently win at link time, so this is refused")
            }
            byName[chosen.name] = (identity, chosen)
            out.frameworks.append(chosen)
            if let fw = chosen.frameworkDir {
                log("dep-binary: \(spec.package)/\(spec.name): slice \(chosen.slice) (\(chosen.isDynamic ? "dynamic" : "static") framework \(fw.lastPathComponent)), linking -framework \(chosen.name)"
                    + (chosen.installName.map { ", install name \($0)" } ?? "")
                    + (chosen.minOS.map { ", built for iOS \($0)" } ?? "")
                    + (chosen.headersDir.map { ", headers \($0.lastPathComponent)/" } ?? "")
                    + (chosen.isDynamic ? ", embedding Frameworks/\(chosen.name).framework" + (chosen.rpath.map { " with \($0)" } ?? "") : ""))
            } else if let lib = chosen.staticLib {
                log("dep-binary: \(spec.package)/\(spec.name): slice \(chosen.slice) (static archive \(lib.lastPathComponent)), linking it by path"
                    + (chosen.headersDir.map { ", headers \($0.lastPathComponent)/" } ?? ""))
            }
        }
        return out
    }

    // MARK: - fetch, verify, unpack

    private static func xcframeworkRoot(for spec: Spec, cache: URL, log: (String) -> Void) throws -> URL {
        let fm = FileManager.default
        // A local .binaryTarget(path:) resolves inside the package that was already unpacked, and may be either
        // the .xcframework itself or a zip holding it.
        if let p = spec.path, !p.isEmpty {
            guard let relative = SafePath(p) else {
                throw ZipError("dep-binary: \(spec.package)/\(spec.name): binaryTarget path \(p) is not a plain relative path")
            }
            let dir = spec.packageDir.appendingPathComponent(relative.value)
            guard fm.fileExists(atPath: dir.path) else {
                throw ZipError("dep-binary: \(spec.package)/\(spec.name): binaryTarget path \(p) is not in the unpacked package")
            }
            if dir.pathExtension == "zip" {
                log("dep-binary: \(spec.package)/\(spec.name): local \(p) in the package, unpacking it with no download and no checksum to check")
                return try unpack(zip: dir, into: cache.appendingPathComponent("local-\(stableName(dir.path))", isDirectory: true),
                                  marker: "local:\(dir.path)", log: log, spec: spec)
            }
            if dir.pathExtension == "xcframework" {
                // .binaryTarget(path:) names the xcframework itself, so there is nothing to search for.
                guard fm.fileExists(atPath: dir.appendingPathComponent("Info.plist").path) else {
                    throw ZipError("dep-binary: \(spec.package)/\(spec.name): \(p) has no readable Info.plist")
                }
                log("dep-binary: \(spec.package)/\(spec.name): local \(p) in the package, no download and no checksum to check")
                return dir
            }
            log("dep-binary: \(spec.package)/\(spec.name): local \(p) in the package, no download and no checksum to check")
            return try onlyXCFramework(in: dir, spec: spec)
        }
        guard let urlString = spec.url, let url = URL(string: urlString) else {
            throw ZipError("dep-binary: \(spec.package)/\(spec.name): binaryTarget has no url and no path this builder can read")
        }
        guard url.scheme?.lowercased() == "https", url.host != nil else {
            throw ZipError("dep-binary: \(spec.package)/\(spec.name): binaryTarget url \(urlString) is not https; only https downloads are allowed")
        }
        guard let raw = spec.checksum, let expected = normalizedChecksum(raw) else {
            throw ZipError("dep-binary: \(spec.package)/\(spec.name): binaryTarget checksum \(spec.checksum ?? "(none)") is not 64 hexadecimal characters; refusing to unpack an unverified binary")
        }
        let dir = cache.appendingPathComponent(expected, isDirectory: true)
        let marker = dir.appendingPathComponent(".verified")
        if let stored = try? String(contentsOf: marker, encoding: .utf8), stored == expected,
           let root = try? onlyXCFramework(in: dir, spec: spec) {
            log("dep-binary: \(spec.package)/\(spec.name): already unpacked and verified from a previous build (sha256 \(expected.prefix(12)))")
            return root
        }
        try? fm.removeItem(at: dir)

        let zip = cache.appendingPathComponent("\(expected).zip")
        if fm.fileExists(atPath: zip.path) {
            let actual = try SHA256Hash.hex(fileAt: zip)
            if actual != expected {
                // A cache that no longer matches is deleted, not merely reported: otherwise every retry fails
                // the same way.
                try? fm.removeItem(at: zip)
                throw ZipError("dep-binary: \(spec.package)/\(spec.name): the cached \(zip.lastPathComponent) hashed to \(actual), not the declared \(expected); it has been deleted, so the next build downloads it again")
            }
            log("dep-binary: \(spec.package)/\(spec.name): reusing the verified download")
        } else {
            log("dep-binary: \(spec.package)/\(spec.name): downloading \(url.lastPathComponent)")
            try fm.createDirectory(at: cache, withIntermediateDirectories: true)
            let partial = cache.appendingPathComponent("\(expected).zip.partial-\(UUID().uuidString)")
            // One retry, not three: each attempt has a 15-minute deadline, and a host that hangs rather than
            // refusing would otherwise hold the build for three quarters of an hour. A dropped connection fails
            // in a second, and that is the case this covers.
            try Retry.run("download \(url.lastPathComponent)", attempts: 2, log: log) { _ in
                try download(url, to: partial)
            }
            let actual = try SHA256Hash.hex(fileAt: partial)
            guard actual == expected else {
                try? fm.removeItem(at: partial)
                throw ZipError("dep-binary: \(spec.package)/\(spec.name): checksum mismatch for \(url.lastPathComponent): the manifest declares \(expected) and the download is \(actual)")
            }
            try? fm.removeItem(at: zip)
            try fm.moveItem(at: partial, to: zip)
            let size = (try? fm.attributesOfItem(atPath: zip.path))?[.size] as? Int ?? 0
            log("dep-binary: \(spec.package)/\(spec.name): \(url.lastPathComponent) \(size) bytes, sha256 matches the manifest")
        }
        return try unpack(zip: zip, into: dir, marker: expected, log: log, spec: spec)
    }

    /// Unpacks into a fresh temporary directory, proves the xcframework is there, writes a marker naming the
    /// checksum, and only then moves it into place. A half-written extraction can never be mistaken for a good
    /// one, because it has no marker and does not live at the final path.
    private static func unpack(zip: URL, into dir: URL, marker: String, log: (String) -> Void, spec: Spec) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: dir.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = dir.deletingLastPathComponent().appendingPathComponent(".unpack-\(UUID().uuidString)", isDirectory: true)
        try? fm.removeItem(at: tmp)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        let reader = try ZipReader(url: zip)
        let summary = try reader.extract(to: tmp)
        _ = try onlyXCFramework(in: tmp, spec: spec)
        try marker.write(to: tmp.appendingPathComponent(".verified"), atomically: true, encoding: .utf8)
        try? fm.removeItem(at: dir)
        try fm.moveItem(at: tmp, to: dir)
        log("dep-binary: \(spec.package)/\(spec.name): unpacked \(summary.files) file(s), \(summary.bytes) bytes")
        return try onlyXCFramework(in: dir, spec: spec)
    }

    /// Exactly one `.xcframework` with a readable Info.plist, at the archive root or inside one wrapper
    /// directory. AppleDouble files and anything hidden are ignored, and two candidates are an error rather than
    /// whichever the directory listing happened to return first.
    private static func onlyXCFramework(in dir: URL, spec: Spec) throws -> URL {
        let fm = FileManager.default
        func candidates(in d: URL) -> [URL] {
            guard let items = try? fm.contentsOfDirectory(at: d, includingPropertiesForKeys: [.isDirectoryKey]) else { return [] }
            return items.filter { u in
                guard u.pathExtension == "xcframework" else { return false }
                if u.lastPathComponent.hasPrefix(".") { return false }
                guard (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return false }
                return fm.fileExists(atPath: u.appendingPathComponent("Info.plist").path)
            }
        }
        let atRoot = candidates(in: dir)
        if atRoot.count == 1 { return atRoot[0] }
        if atRoot.count > 1 {
            throw ZipError("dep-binary: \(spec.package)/\(spec.name): the archive holds \(atRoot.count) xcframeworks (\(atRoot.map { $0.lastPathComponent }.joined(separator: ", "))); a binary target names exactly one")
        }
        let wrappers = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey])) ?? [])
            .filter { u in
                guard (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return false }
                let n = u.lastPathComponent
                return !n.hasPrefix(".") && n != "__MACOSX"
            }
        for w in wrappers {
            let inner = candidates(in: w)
            if inner.count == 1 { return inner[0] }
            if inner.count > 1 {
                throw ZipError("dep-binary: \(spec.package)/\(spec.name): \(w.lastPathComponent) holds \(inner.count) xcframeworks; a binary target names exactly one")
            }
        }
        let seen = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).sorted().prefix(8).joined(separator: ", ")
        throw ZipError("dep-binary: \(spec.package)/\(spec.name): no .xcframework with a readable Info.plist at the archive root; what is there: \(seen.isEmpty ? "(nothing)" : seen)")
    }

    private static func stableName(_ s: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in Array(s.utf8) { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return String(h, radix: 16)
    }

    /// HTTPS only, straight to a file, with a deadline. The build thread waits here, so the timeouts are short
    /// enough that a stuck host cannot hang the app.
    private static func download(_ url: URL, to destination: URL) throws {
        var outcome: Result<Void, Error>?
        let sem = DispatchSemaphore(value: 0)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 900
        let session = URLSession(configuration: config)
        let task = session.downloadTask(with: url) { tmp, response, error in
            defer { sem.signal() }
            if let error { outcome = .failure(error); return }
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                outcome = .failure(ZipError("HTTP \(http.statusCode) from \(url.absoluteString)" + (http.statusCode == 404 ? " (a private artifact needs credentials this builder does not have)" : "")))
                return
            }
            guard let tmp else { outcome = .failure(ZipError("the download produced no file")); return }
            do {
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: tmp, to: destination)
                outcome = .success(())
            } catch {
                outcome = .failure(error)
            }
        }
        task.resume()
        if sem.wait(timeout: .now() + 900) == .timedOut {
            task.cancel()
            throw ZipError("dep-binary: download of \(url.absoluteString) did not finish within 15 minutes")
        }
        session.finishTasksAndInvalidate()
        switch outcome {
        case .success: return
        case .failure(let e): throw ZipError("dep-binary: download failed: \(e.localizedDescription)")
        case nil: throw ZipError("dep-binary: download produced no result")
        }
    }

    // MARK: - slice choice

    struct Library {
        var identifier: String
        var libraryPath: String
        var binaryPath: String
        var headersPath: String?
        var platform: String
        var variant: String?
        var archs: [String]
    }

    /// Reads the xcframework's own Info.plist, then checks the file it points at. Metadata is only a hint: the
    /// Mach-O has the last word on architecture, platform and type.
    private static func choose(entryIn root: URL, spec: Spec, log: (String) -> Void) throws -> Framework {
        let plist = root.appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let obj = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any],
              let libs = obj["AvailableLibraries"] as? [[String: Any]] else {
            throw ZipError("dep-binary: \(spec.package)/\(spec.name): the .xcframework has no readable Info.plist")
        }
        var described: [String] = []
        var rejected: [String] = []
        var usable: [(lib: Library, slice: MachO.Slice)] = []
        for l in libs {
            let identifier = l["LibraryIdentifier"] as? String ?? ""
            let libraryPath = l["LibraryPath"] as? String ?? ""
            let binaryPath = l["BinaryPath"] as? String
            let headersPath = l["HeadersPath"] as? String
            let platform = l["SupportedPlatform"] as? String ?? "?"
            let variant = l["SupportedPlatformVariant"] as? String
            let archs = l["SupportedArchitectures"] as? [String] ?? []
            described.append("\(identifier.isEmpty ? "(no identifier)" : identifier) [\(platform)\(variant.map { "/\($0)" } ?? "") \(archs.joined(separator: ","))]")
            guard !identifier.isEmpty, !libraryPath.isEmpty else {
                rejected.append("\(identifier.isEmpty ? "(no identifier)" : identifier): no LibraryIdentifier or LibraryPath")
                continue
            }
            guard platform == "ios", variant == nil, archs.contains("arm64") else {
                rejected.append("\(identifier): \(platform)\(variant.map { "/\($0)" } ?? "") \(archs.joined(separator: ",")), not an iOS arm64 device slice")
                continue
            }
            let sliceDir = root.appendingPathComponent(identifier, isDirectory: true)
            guard let library = safeJoin(sliceDir, libraryPath, root: root) else {
                rejected.append("\(identifier): LibraryPath \(libraryPath) is not a plain relative path inside the xcframework")
                continue
            }
            let isFramework = library.pathExtension == "framework"
            let derived: String
            if let binaryPath, !binaryPath.isEmpty {
                derived = binaryPath
            } else if isFramework {
                // Older and handmade archives omit BinaryPath; the executable is named by the framework.
                derived = libraryPath + "/" + library.deletingPathExtension().lastPathComponent
            } else {
                derived = libraryPath
            }
            guard let binary = safeJoin(sliceDir, derived, root: root) else {
                rejected.append("\(identifier): BinaryPath \(derived) is not a plain relative path inside the xcframework")
                continue
            }
            guard FileManager.default.fileExists(atPath: library.path) else {
                rejected.append("\(identifier): \(libraryPath) is not in the archive")
                continue
            }
            guard FileManager.default.fileExists(atPath: binary.path) else {
                rejected.append("\(identifier): the binary \(derived) is not in the archive")
                continue
            }
            let headers: URL?
            if let headersPath, let h = safeJoin(sliceDir, headersPath, root: root), FileManager.default.fileExists(atPath: h.path) {
                headers = h
            } else if isFramework {
                let h = library.appendingPathComponent("Headers")
                headers = FileManager.default.fileExists(atPath: h.path) ? h : nil
            } else {
                let h = library.deletingLastPathComponent().appendingPathComponent("Headers")
                headers = FileManager.default.fileExists(atPath: h.path) ? h : nil
            }
            let slice: MachO.Slice
            do {
                slice = try MachO.inspect(binary)
            } catch {
                rejected.append("\(identifier): \(error.localizedDescription)")
                continue
            }
            let lib = Library(identifier: identifier, libraryPath: libraryPath, binaryPath: derived,
                              headersPath: headersPath, platform: platform, variant: variant, archs: archs)
            usable.append((lib, slice))
            _ = headers
        }
        if !rejected.isEmpty { log("dep-binary: \(spec.package)/\(spec.name): rejected \(rejected.count) slice(s): \(rejected.joined(separator: "; "))") }
        guard !usable.isEmpty else {
            // The reasons matter more than the list: they say which rule each slice failed.
            let why = rejected.isEmpty ? "" : ". Rejected: " + rejected.joined(separator: "; ")
            throw ZipError("dep-binary: \(spec.package)/\(spec.name): no usable ios arm64 device slice in the xcframework; it contains \(described.joined(separator: ", "))\(why)")
        }
        guard usable.count == 1 else {
            // A valid xcframework holds one kind of library for one destination. Two usable entries means an
            // ambiguous or handmade artifact, and picking one silently could break resource lookup, dynamic
            // loading or categories.
            let list = usable.map { "\($0.lib.identifier) [\($0.lib.archs.joined(separator: ",")), \($0.slice.kind == .dynamic ? "dynamic" : "static")]" }
            throw ZipError("dep-binary: \(spec.package)/\(spec.name): \(usable.count) ios arm64 slices match (\(list.joined(separator: ", "))); a valid xcframework has exactly one, so this one is ambiguous")
        }
        let chosen = usable[0]
        let sliceDir = root.appendingPathComponent(chosen.lib.identifier, isDirectory: true)
        guard let library = safeJoin(sliceDir, chosen.lib.libraryPath, root: root),
              let binary = safeJoin(sliceDir, chosen.lib.binaryPath, root: root) else {
            throw ZipError("dep-binary: \(spec.package)/\(spec.name): the chosen slice path does not resolve inside the xcframework")
        }
        let isFramework = library.pathExtension == "framework"
        let name = isFramework ? library.deletingPathExtension().lastPathComponent : binary.lastPathComponent
        let headers: URL?
        if let hp = chosen.lib.headersPath, let h = safeJoin(sliceDir, hp, root: root) {
            headers = FileManager.default.fileExists(atPath: h.path) ? h : nil
        } else if isFramework {
            let h = library.appendingPathComponent("Headers")
            headers = FileManager.default.fileExists(atPath: h.path) ? h : nil
        } else {
            let h = library.deletingLastPathComponent().appendingPathComponent("Headers")
            headers = FileManager.default.fileExists(atPath: h.path) ? h : nil
        }
        let dynamic = chosen.slice.kind == .dynamic
        if dynamic && !isFramework {
            // iOS loads dynamic code from framework bundles; a bare dylib would link and then not be found.
            throw ZipError("dep-binary: \(spec.package)/\(spec.name): slice \(chosen.lib.identifier) is a bare dynamic library; iOS needs a framework bundle for a dynamic binary target")
        }
        var rpath: String?
        if dynamic {
            guard let install = chosen.slice.installName else {
                throw ZipError("dep-binary: \(spec.package)/\(spec.name): \(name).framework has no LC_ID_DYLIB, so there is no name dyld could load it by")
            }
            if install.hasPrefix("@rpath/") {
                rpath = "@executable_path/Frameworks"
            } else if install.hasPrefix("@executable_path/") || install.hasPrefix("@loader_path/") {
                rpath = nil
            } else {
                throw ZipError("dep-binary: \(spec.package)/\(spec.name): \(name).framework records the install name \(install), which dyld cannot resolve from an app bundle; refusing to link it")
            }
        }
        return Framework(package: spec.package, name: name, searchDir: library.deletingLastPathComponent(),
                         frameworkDir: isFramework ? library : nil,
                         staticLib: isFramework ? nil : binary,
                         headersDir: headers, isDynamic: dynamic, slice: chosen.lib.identifier,
                         installName: chosen.slice.installName, rpath: rpath, minOS: chosen.slice.minOS)
    }

    // MARK: - paths

    /// A plain relative path: no absolute prefix, no `..`, no backslashes, nothing that could leave the archive.
    struct SafePath {
        let value: String
        init?(_ raw: String) {
            let t = raw.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty, !t.hasPrefix("/"), !t.contains("\\"), !t.hasPrefix("~") else { return nil }
            let parts = t.split(separator: "/", omittingEmptySubsequences: true)
            guard !parts.isEmpty, !parts.contains("..") else { return nil }
            value = parts.joined(separator: "/")
        }
    }

    /// Joins a relative path onto a directory and refuses anything that resolves outside the xcframework.
    static func safeJoin(_ dir: URL, _ relative: String, root: URL) -> URL? {
        guard let safe = SafePath(relative) else { return nil }
        let joined = dir.appendingPathComponent(safe.value).standardizedFileURL
        let base = root.standardizedFileURL.path.hasSuffix("/") ? root.standardizedFileURL.path : root.standardizedFileURL.path + "/"
        guard joined.path == root.standardizedFileURL.path || joined.path.hasPrefix(base) else { return nil }
        return joined
    }

    static func normalizedChecksum(_ raw: String) -> String? {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard t.count == 64 else { return nil }
        let hex = Set("0123456789abcdef")
        guard t.allSatisfy({ hex.contains($0) }) else { return nil }
        return t
    }
}

// MARK: - Mach-O

/// Just enough of the Mach-O format to answer the questions a link decision depends on: is this an arm64 iOS
/// image, what kind is it, what is its install name, and what minimum OS was it built for.
enum MachO {
    struct Slice {
        enum Kind { case staticArchive, staticObject, dynamic }
        var kind: Kind
        var installName: String?
        var minOS: String?
    }

    private enum FormatError: Error, LocalizedError {
        case message(String)
        var errorDescription: String? { if case .message(let m) = self { return m }; return nil }
    }

    static func inspect(_ url: URL) throws -> Slice {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            throw FormatError.message("\(url.lastPathComponent) cannot be read")
        }
        return try inspect(data: data, label: url.lastPathComponent)
    }

    static func inspect(data whole: Data, label: String) throws -> Slice {
        let bytes = [UInt8](whole.prefix(8))
        guard bytes.count == 8 else { throw FormatError.message("\(label) is too short to be a binary") }
        if Array(bytes[0..<8]) == Array("!<arch>\n".utf8) { return Slice(kind: .staticArchive) }
        if Array(bytes[0..<8]) == Array("!<thin>\n".utf8) {
            throw FormatError.message("\(label) is a thin archive, whose members live outside it; it cannot be distributed in an xcframework")
        }
        let magicBE = be32(bytes, 0)
        if magicBE == 0xcafebabe || magicBE == 0xcafebabf {
            let fat64 = magicBE == 0xcafebabf
            return try inspectFat(whole, fat64: fat64, label: label)
        }
        return try inspectThin(whole, label: label)
    }

    private static func inspectFat(_ whole: Data, fat64: Bool, label: String) throws -> Slice {
        let b = [UInt8](whole)
        guard b.count >= 8 else { throw FormatError.message("\(label) has a truncated fat header") }
        let count = Int(be32(b, 4))
        guard count > 0, count < 64 else { throw FormatError.message("\(label) has a fat header with \(count) architectures") }
        let entrySize = fat64 ? 32 : 20
        let tableEnd = 8 + count * entrySize
        guard b.count >= tableEnd else { throw FormatError.message("\(label) has a truncated fat architecture table") }
        for i in 0..<count {
            let base = 8 + i * entrySize
            let cputype = be32(b, base)
            let cpusubtype = be32(b, base + 4) & 0x00ff_ffff   // capability bits masked off
            let offset = fat64 ? Int(be64(b, base + 8)) : Int(be32(b, base + 8))
            let size = fat64 ? Int(be64(b, base + 16)) : Int(be32(b, base + 12))
            guard cputype == 0x0100_000c else { continue }      // CPU_TYPE_ARM64
            guard cpusubtype == 0 || cpusubtype == 2 else { continue }   // arm64, arm64e
            guard offset >= tableEnd, size > 0, offset <= b.count, size <= b.count - offset else {
                throw FormatError.message("\(label) has an arm64 fat entry pointing outside the file")
            }
            let inner = whole.subdata(in: offset..<(offset + size))
            // The arm64 entry may itself be an archive: a universal static library is fat around ar members.
            return try inspect(data: inner, label: label)
        }
        throw FormatError.message("\(label) is a fat binary with no arm64 slice")
    }

    private static func inspectThin(_ data: Data, label: String) throws -> Slice {
        let b = [UInt8](data)
        guard b.count >= 32 else { throw FormatError.message("\(label) has a truncated Mach-O header") }
        let magic = le32(b, 0)
        guard magic == 0xfeedfacf else {
            if magic == 0xcffaedfe { throw FormatError.message("\(label) is a big-endian Mach-O, which an iOS arm64 device never loads") }
            throw FormatError.message("\(label) is neither a static archive nor a 64-bit Mach-O image")
        }
        let cputype = le32(b, 4)
        let cpusubtype = le32(b, 8) & 0x00ff_ffff
        guard cputype == 0x0100_000c else { throw FormatError.message("\(label) is not an arm64 image") }
        guard cpusubtype == 0 || cpusubtype == 2 else { throw FormatError.message("\(label) is an arm64 image of subtype \(cpusubtype)") }
        let filetype = le32(b, 12)
        let ncmds = Int(le32(b, 16))
        let sizeofcmds = Int(le32(b, 20))
        guard ncmds > 0, ncmds < 4096, sizeofcmds > 0, 32 + sizeofcmds <= b.count else {
            throw FormatError.message("\(label) has a Mach-O header whose load commands do not fit the file")
        }
        var kind: Slice.Kind
        switch filetype {
        case 6: kind = .dynamic            // MH_DYLIB
        case 1: kind = .staticObject       // MH_OBJECT
        case 8: throw FormatError.message("\(label) is a Mach-O bundle (MH_BUNDLE), which is not a linkable framework image")
        case 2: throw FormatError.message("\(label) is a Mach-O executable, not a library")
        default: throw FormatError.message("\(label) has Mach-O filetype \(filetype), which this builder cannot link")
        }
        var installName: String?
        var minOS: String?
        var platform: UInt32?
        var p = 32
        let end = 32 + sizeofcmds
        for _ in 0..<ncmds {
            guard p + 8 <= end else { throw FormatError.message("\(label) has a load command that runs past the command region") }
            let cmd = le32(b, p)
            let cmdsize = Int(le32(b, p + 4))
            guard cmdsize >= 8, p + cmdsize <= end else { throw FormatError.message("\(label) has a load command with a bad size") }
            if cmd == 0x0d {   // LC_ID_DYLIB
                let strOff = Int(le32(b, p + 8))
                if strOff > 0, p + strOff < p + cmdsize {
                    let start = p + strOff
                    let stop = min(p + cmdsize, b.count)
                    let name = String(decoding: b[start..<stop].prefix { $0 != 0 }, as: UTF8.self)
                    installName = name.isEmpty ? nil : name
                }
            } else if cmd == 0x32 {   // LC_BUILD_VERSION
                platform = le32(b, p + 8)
                minOS = formatVersion(le32(b, p + 12))
            } else if cmd == 0x25 {   // LC_VERSION_MIN_IPHONEOS
                platform = 2
                minOS = formatVersion(le32(b, p + 8))
            }
            p += cmdsize
        }
        if kind == .dynamic {
            guard let platform else {
                throw FormatError.message("\(label) has no LC_BUILD_VERSION or LC_VERSION_MIN_IPHONEOS, so its platform is unknown")
            }
            guard platform == 2 else {
                throw FormatError.message("\(label) was built for platform \(platformName(platform)), not iOS")
            }
        }
        return Slice(kind: kind, installName: installName, minOS: minOS)
    }

    private static func platformName(_ p: UInt32) -> String {
        switch p {
        case 1: return "macOS"
        case 2: return "iOS"
        case 3: return "tvOS"
        case 4: return "watchOS"
        case 6: return "Mac Catalyst"
        case 7: return "the iOS simulator"
        case 8: return "the tvOS simulator"
        case 9: return "the watchOS simulator"
        case 11: return "visionOS"
        case 12: return "the visionOS simulator"
        default: return "platform \(p)"
        }
    }

    private static func formatVersion(_ v: UInt32) -> String {
        "\((v >> 16) & 0xffff).\((v >> 8) & 0xff).\(v & 0xff)"
    }

    private static func le32(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o]) | (UInt32(b[o + 1]) << 8) | (UInt32(b[o + 2]) << 16) | (UInt32(b[o + 3]) << 24)
    }

    private static func be32(_ b: [UInt8], _ o: Int) -> UInt32 {
        (UInt32(b[o]) << 24) | (UInt32(b[o + 1]) << 16) | (UInt32(b[o + 2]) << 8) | UInt32(b[o + 3])
    }

    private static func be64(_ b: [UInt8], _ o: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<8 { v = (v << 8) | UInt64(b[o + i]) }
        return v
    }
}

// MARK: - SHA-256

/// SHA-256 (named SHA256Hash so it cannot shadow CryptoKit's SHA256 in files that import CryptoKit), because
/// SwiftPM's binaryTarget checksum is the SHA-256 of the archive and the app must verify it
/// itself: CryptoKit would add a framework dependency and CommonCrypto needs a module map this SDK subset does
/// not ship. Fed in chunks so a 300 MB archive is never held twice in memory.
enum SHA256Hash {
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
        var h = Hasher()
        h.update(data)
        return h.final().map { String(format: "%02x", $0) }.joined()
    }

    /// Streams a file through the hasher in 1 MB chunks: the archive never has to fit in memory as an array.
    static func hex(fileAt url: URL) throws -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw ZipError("dep-binary: cannot read \(url.lastPathComponent) to hash it")
        }
        defer { try? handle.close() }
        var h = Hasher()
        while true {
            let chunk = handle.readData(ofLength: 1 << 20)
            if chunk.isEmpty { break }
            h.update(chunk)
        }
        return h.final().map { String(format: "%02x", $0) }.joined()
    }

    struct Hasher {
        private var state: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
                                       0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
        private var pending: [UInt8] = []
        private var totalBytes: UInt64 = 0

        mutating func update(_ data: Data) {
            totalBytes &+= UInt64(data.count)
            pending.append(contentsOf: data)
            var offset = 0
            while pending.count - offset >= 64 {
                compress(Array(pending[offset..<(offset + 64)]))
                offset += 64
            }
            if offset > 0 { pending.removeFirst(offset) }
        }

        mutating func final() -> [UInt8] {
            let bitLen = totalBytes &* 8
            var tail = pending
            tail.append(0x80)
            while tail.count % 64 != 56 { tail.append(0) }
            for i in (0..<8).reversed() { tail.append(UInt8((bitLen >> (UInt64(i) * 8)) & 0xff)) }
            var offset = 0
            while offset < tail.count {
                compress(Array(tail[offset..<(offset + 64)]))
                offset += 64
            }
            var out = [UInt8]()
            for v in state {
                out.append(UInt8((v >> 24) & 0xff)); out.append(UInt8((v >> 16) & 0xff))
                out.append(UInt8((v >> 8) & 0xff)); out.append(UInt8(v & 0xff))
            }
            return out
        }

        private mutating func compress(_ block: [UInt8]) {
            var w = [UInt32](repeating: 0, count: 64)
            for i in 0..<16 {
                let j = i * 4
                w[i] = (UInt32(block[j]) << 24) | (UInt32(block[j + 1]) << 16) | (UInt32(block[j + 2]) << 8) | UInt32(block[j + 3])
            }
            for i in 16..<64 {
                let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var a = state[0], b = state[1], c = state[2], d = state[3]
            var e = state[4], f = state[5], g = state[6], hh = state[7]
            for i in 0..<64 {
                let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let ch = (e & f) ^ (~e & g)
                let t1 = hh &+ s1 &+ ch &+ SHA256Hash.k[i] &+ w[i]
                let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let t2 = s0 &+ maj
                hh = g; g = f; f = e; e = d &+ t1; d = c; c = b; b = a; a = t1 &+ t2
            }
            state[0] = state[0] &+ a; state[1] = state[1] &+ b; state[2] = state[2] &+ c; state[3] = state[3] &+ d
            state[4] = state[4] &+ e; state[5] = state[5] &+ f; state[6] = state[6] &+ g; state[7] = state[7] &+ hh
        }

        private func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }
    }
}
