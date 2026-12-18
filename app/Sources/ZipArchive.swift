import Foundation
import Compression

struct ZipError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

enum CRC32 {
    static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1) }
        return c
    }
    static func checksum(_ data: Data) -> UInt32 {
        var c: UInt32 = 0xFFFFFFFF
        data.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
            for b in p { c = table[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        }
        return c ^ 0xFFFFFFFF
    }
}

private func rawDeflate(_ src: Data) -> Data? {
    if src.count < 32 { return nil }
    let cap = src.count + src.count / 8 + 1024
    var dst = Data(count: cap)
    let n: Int = dst.withUnsafeMutableBytes { (d: UnsafeMutableRawBufferPointer) -> Int in
        src.withUnsafeBytes { (s: UnsafeRawBufferPointer) -> Int in
            compression_encode_buffer(d.bindMemory(to: UInt8.self).baseAddress!, cap,
                                      s.bindMemory(to: UInt8.self).baseAddress!, src.count,
                                      nil, COMPRESSION_ZLIB)
        }
    }
    if n == 0 || n >= src.count { return nil }
    return Data(dst.prefix(n))
}

private func rawInflate(_ src: Data, expected: Int) -> Data? {
    if expected == 0 { return Data() }
    var dst = Data(count: expected)
    let n: Int = dst.withUnsafeMutableBytes { (d: UnsafeMutableRawBufferPointer) -> Int in
        src.withUnsafeBytes { (s: UnsafeRawBufferPointer) -> Int in
            compression_decode_buffer(d.bindMemory(to: UInt8.self).baseAddress!, expected,
                                      s.bindMemory(to: UInt8.self).baseAddress!, src.count,
                                      nil, COMPRESSION_ZLIB)
        }
    }
    return n == expected ? dst : nil
}

final class ZipWriter {
    private struct Entry {
        var name: String; var crc: UInt32; var csize: UInt32; var usize: UInt32
        var method: UInt16; var offset: UInt32; var mode: UInt16; var isDir: Bool
        var time: UInt16; var date: UInt16
    }
    private var out = Data()
    private var entries: [Entry] = []
    private let dosTime: UInt16
    private let dosDate: UInt16

    /// MS-DOS date and time, the only timestamp a zip can carry. Two-second resolution, no time zone.
    static func dosFields(_ date: Date) -> (time: UInt16, date: UInt16) {
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let y: Int = max(1980, min(2107, c.year ?? 1980))
        let mo: Int = c.month ?? 1
        let d: Int = c.day ?? 1
        let h: Int = c.hour ?? 0
        let mi: Int = c.minute ?? 0
        let se: Int = (c.second ?? 0) / 2
        return (UInt16((h << 11) | (mi << 5) | se), UInt16(((y - 1980) << 9) | (mo << 5) | d))
    }

    init(date: Date = Date()) {
        let f = ZipWriter.dosFields(date)
        dosTime = f.time
        dosDate = f.date
    }

    private func u16(_ v: UInt16) { out.append(UInt8(v & 0xFF)); out.append(UInt8(v >> 8)) }
    private func u32(_ v: UInt32) { u16(UInt16(v & 0xFFFF)); u16(UInt16(v >> 16)) }

    func addDirectory(_ name: String, mode: UInt16 = 0o755) {
        let n = name.hasSuffix("/") ? name : name + "/"
        write(name: n, data: Data(), mode: mode, isDir: true, allowCompress: false)
    }

    /// `date` is the file's own modification time. It matters: a clang module cache is keyed partly on the mtimes
    /// of the headers it was built from, so an archive that stamps every entry with one "now" turns a reusable
    /// cache into one that is rebuilt from scratch on the other side.
    func addFile(_ name: String, data: Data, mode: UInt16 = 0o644, date: Date? = nil) {
        write(name: name, data: data, mode: mode, isDir: false, allowCompress: true, date: date)
    }

    private func write(name: String, data: Data, mode: UInt16, isDir: Bool, allowCompress: Bool, date: Date? = nil) {
        let stamp = date.map { ZipWriter.dosFields($0) } ?? (time: dosTime, date: dosDate)
        let nameData = Data(name.utf8)
        let crc = CRC32.checksum(data)
        var payload = data
        var method: UInt16 = 0
        if allowCompress, let d = rawDeflate(data) { payload = d; method = 8 }
        let offset = UInt32(out.count)
        u32(0x04034b50); u16(20); u16(0x0800); u16(method); u16(stamp.time); u16(stamp.date)
        u32(crc); u32(UInt32(payload.count)); u32(UInt32(data.count))
        u16(UInt16(nameData.count)); u16(0)
        out.append(nameData); out.append(payload)
        entries.append(Entry(name: name, crc: crc, csize: UInt32(payload.count), usize: UInt32(data.count),
                             method: method, offset: offset, mode: mode, isDir: isDir,
                             time: stamp.time, date: stamp.date))
    }

    func finish() -> Data {
        let cdStart = UInt32(out.count)
        for e in entries {
            let nameData = Data(e.name.utf8)
            u32(0x02014b50); u16((3 << 8) | 20); u16(20); u16(0x0800); u16(e.method); u16(e.time); u16(e.date)
            u32(e.crc); u32(e.csize); u32(e.usize)
            u16(UInt16(nameData.count)); u16(0); u16(0); u16(0); u16(0)
            let typeBits: UInt32 = e.isDir ? 0o040000 : 0o100000
            let ext: UInt32 = ((typeBits | UInt32(e.mode)) << 16) | (e.isDir ? 0x10 : 0)
            u32(ext); u32(e.offset)
            out.append(nameData)
        }
        let cdSize = UInt32(out.count) - cdStart
        u32(0x06054b50); u16(0); u16(0); u16(UInt16(entries.count)); u16(UInt16(entries.count))
        u32(cdSize); u32(cdStart); u16(0)
        return out
    }
}

struct ZipEntry {
    let name: String; let method: UInt16; let csize: Int; let usize: Int
    let localOffset: Int; let unixMode: UInt32; let crc: UInt32
    var dosTime: UInt16 = 0; var dosDate: UInt16 = 0
    var isDirectory: Bool { name.hasSuffix("/") }

    /// The entry's own modification time, so an extracted file carries the timestamp it was archived with. A
    /// clang module cache depends on this: header mtimes are part of what decides whether a PCM is still valid.
    var modificationDate: Date? {
        guard dosDate != 0 else { return nil }
        var c = DateComponents()
        c.year = 1980 + Int((dosDate >> 9) & 0x7F)
        c.month = Int((dosDate >> 5) & 0x0F)
        c.day = Int(dosDate & 0x1F)
        c.hour = Int((dosTime >> 11) & 0x1F)
        c.minute = Int((dosTime >> 5) & 0x3F)
        c.second = Int(dosTime & 0x1F) * 2
        return Calendar(identifier: .gregorian).date(from: c)
    }
}

/// Caps for one archive. An archive that arrives over the network is untrusted input: a 2 KB zip can claim
/// a 4 GB entry, and a million empty entries cost nothing to write.
struct ZipLimits {
    var maxEntryBytes: Int
    var maxTotalBytes: Int
    var maxEntries: Int
    static let `default` = ZipLimits(maxEntryBytes: 512 << 20, maxTotalBytes: 4 << 30, maxEntries: 500_000)
    /// For a dependency source archive, which is somebody else's repository, not our own SDK.
    static let sourceArchive = ZipLimits(maxEntryBytes: 64 << 20, maxTotalBytes: 512 << 20, maxEntries: 20_000)
}

struct ZipExtractSummary {
    var files = 0
    var bytes = 0
    var skippedLinks = 0
}

final class ZipReader {
    private let data: Data
    let entries: [ZipEntry]

    private static func le16(_ d: Data, _ i: Int) -> Int { Int(d[d.startIndex + i]) | (Int(d[d.startIndex + i + 1]) << 8) }
    private static func le32(_ d: Data, _ i: Int) -> Int { le16(d, i) | (le16(d, i + 2) << 16) }

    init(url: URL) throws {
        let d = try Data(contentsOf: url, options: .mappedIfSafe)
        data = d
        let n = d.count
        if n < 22 { throw ZipError("zip too small") }
        var eocd = -1
        var i = n - 22
        let lowest = max(0, n - 22 - 65536)
        while i >= lowest {
            // A signature can appear inside the archive comment. Only a candidate whose recorded comment
            // length ends exactly at the end of the file is the real record; otherwise a truncated zip
            // reported zero entries and "succeeded".
            if ZipReader.le32(d, i) == 0x06054b50, i + 22 <= n {
                let commentLen = ZipReader.le16(d, i + 20)
                if i + 22 + commentLen == n { eocd = i; break }
            }
            i -= 1
        }
        if eocd < 0 { throw ZipError("zip end record not found") }
        let total = ZipReader.le16(d, eocd + 10)
        var p = ZipReader.le32(d, eocd + 16)
        var list: [ZipEntry] = []
        for _ in 0..<total {
            if p + 46 > n || ZipReader.le32(d, p) != 0x02014b50 { throw ZipError("bad central directory") }
            let madeBy = ZipReader.le16(d, p + 4)
            let modTime = UInt16(ZipReader.le16(d, p + 12))
            let modDate = UInt16(ZipReader.le16(d, p + 14))
            let method = UInt16(ZipReader.le16(d, p + 10))
            let crc = UInt32(ZipReader.le32(d, p + 16))
            let cs = ZipReader.le32(d, p + 20)
            let us = ZipReader.le32(d, p + 24)
            let nl = ZipReader.le16(d, p + 28), el = ZipReader.le16(d, p + 30), cl = ZipReader.le16(d, p + 32)
            let ext = ZipReader.le32(d, p + 38)
            let off = ZipReader.le32(d, p + 42)
            if cs == 0xFFFFFFFF || us == 0xFFFFFFFF || off == 0xFFFFFFFF { throw ZipError("zip64 not supported") }
            // The name length comes from the archive. Without this bound a truncated central directory
            // traps on a subdata range instead of failing as a bad zip.
            if p + 46 + nl + el + cl > n { throw ZipError("central directory entry runs past the end of the file") }
            if cs < 0 || us < 0 { throw ZipError("bad sizes in central directory") }
            let nameData = d.subdata(in: (d.startIndex + p + 46)..<(d.startIndex + p + 46 + nl))
            let name = String(decoding: nameData, as: UTF8.self)
            let mode: UInt32 = (madeBy >> 8) == 3 ? UInt32(ext >> 16) : 0
            list.append(ZipEntry(name: name, method: method, csize: cs, usize: us, localOffset: off, unixMode: mode, crc: crc,
                                 dosTime: modTime, dosDate: modDate))
            p += 46 + nl + el + cl
        }
        entries = list
    }

    func contents(of e: ZipEntry) throws -> Data {
        let p = e.localOffset
        if p + 30 > data.count || ZipReader.le32(data, p) != 0x04034b50 { throw ZipError("bad local header for \(e.name)") }
        let nl = ZipReader.le16(data, p + 26), el = ZipReader.le16(data, p + 28)
        let start = data.startIndex + p + 30 + nl + el
        guard start + e.csize <= data.endIndex else { throw ZipError("truncated entry \(e.name)") }
        let raw = data.subdata(in: start..<(start + e.csize))
        let out: Data
        switch e.method {
        case 0: out = raw
        case 8:
            guard let inflated = rawInflate(raw, expected: e.usize) else { throw ZipError("inflate failed for \(e.name)") }
            out = inflated
        default: throw ZipError("unsupported method \(e.method) for \(e.name)")
        }
        // The CRC was parsed and then ignored, so a corrupt or tampered entry was accepted. sdk.zip's own
        // hash is only an identity, not an expected value, so this check is the one that catches damage.
        if out.count != e.usize { throw ZipError("entry \(e.name) inflated to \(out.count) bytes, expected \(e.usize)") }
        if CRC32.checksum(out) != e.crc { throw ZipError("CRC mismatch in \(e.name)") }
        return out
    }

    @discardableResult
    func extract(to dir: URL, limits: ZipLimits = .default) throws -> ZipExtractSummary {
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if entries.count > limits.maxEntries { throw ZipError("archive has \(entries.count) entries, limit \(limits.maxEntries)") }
        var summary = ZipExtractSummary()
        var written = Set<String>()
        var linked = Set<String>()
        for e in entries {
            let comps = e.name.split(separator: "/", omittingEmptySubsequences: true)
            if e.name.hasPrefix("/") || comps.contains("..") || e.name.contains("\\") { throw ZipError("unsafe path \(e.name)") }
            if comps.isEmpty { continue }
            var dest = dir
            for c in comps { dest.appendPathComponent(String(c)) }
            if e.isDirectory { try fm.createDirectory(at: dest, withIntermediateDirectories: true); continue }
            // Writing a second entry with the same name, or writing through a symlink an earlier entry
            // created, is how an archive escapes its directory. Neither is ever legitimate here.
            if written.contains(dest.path) { throw ZipError("duplicate entry \(e.name)") }
            if linked.contains(dest.path) { throw ZipError("entry \(e.name) would write through a symlink") }
            if e.usize > limits.maxEntryBytes { throw ZipError("entry \(e.name) is \(e.usize) bytes, limit \(limits.maxEntryBytes)") }
            if summary.bytes + e.usize > limits.maxTotalBytes { throw ZipError("archive expands past \(limits.maxTotalBytes) bytes") }
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            let bytes = try contents(of: e)
            if (e.unixMode & 0o170000) == 0o120000 {
                let target = String(decoding: bytes, as: UTF8.self)
                if target.hasPrefix("/") || target.split(separator: "/").contains("..") { summary.skippedLinks += 1; continue } // never create escaping symlinks
                try? fm.removeItem(at: dest)
                try fm.createSymbolicLink(atPath: dest.path, withDestinationPath: String(decoding: bytes, as: UTF8.self))
                linked.insert(dest.path)
                continue
            }
            try bytes.write(to: dest)
            written.insert(dest.path)
            summary.files += 1
            summary.bytes += bytes.count
            let perm = e.unixMode & 0o777
            if perm != 0 { try fm.setAttributes([.posixPermissions: NSNumber(value: perm)], ofItemAtPath: dest.path) }
            if let when = e.modificationDate { try? fm.setAttributes([.modificationDate: when], ofItemAtPath: dest.path) }
        }
        return summary
    }
}
