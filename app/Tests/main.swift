import Foundation
// macOS CI self-test for ZipWriter/ZipReader/IPAPackager. usage: ziptest <workdir> [real-exe]
let work = URL(fileURLWithPath: CommandLine.arguments[1])
try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
var big = Data(); for i in 0..<20000 { big.append(contentsOf: Array("line \(i) hello hello hello\n".utf8)) }
let exe = work.appendingPathComponent("fakeexe")
if CommandLine.arguments.count > 2 { try FileManager.default.copyItem(at: URL(fileURLWithPath: CommandLine.arguments[2]), to: exe) } else { try big.write(to: exe) }
let ipa = work.appendingPathComponent("Test App.ipa")
let spec = AppBundleSpec(name: "Test App", bundleID: "com.example.testapp", executable: "TestApp")
try IPAPackager.packageNativeApp(executable: exe, spec: spec, extra: [("big.txt", big), ("tiny.txt", Data("x".utf8))], output: ipa)
let r = try ZipReader(url: ipa)
for e in r.entries { print(String(format: "%-40@ method=%d %d->%d mode=%o", e.name as NSString, e.method, e.usize, e.csize, e.unixMode)) }
let out = work.appendingPathComponent("extracted")
try? FileManager.default.removeItem(at: out)
try r.extract(to: out)
let got = try Data(contentsOf: out.appendingPathComponent("Payload/Test App.app/big.txt"))
precondition(got == big, "roundtrip mismatch")
let attrs = try FileManager.default.attributesOfItem(atPath: out.appendingPathComponent("Payload/Test App.app/TestApp").path)
precondition((attrs[.posixPermissions] as! NSNumber).intValue & 0o111 != 0, "exec bit lost")
precondition(CRC32.checksum(Data("123456789".utf8)) == 0xCBF43926, "crc")
// regression: codeload-style zip (top-level dir entry with trailing slash), extracted through a symlinked parent dir
let real = work.appendingPathComponent("real"); try? FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
let link = work.appendingPathComponent("link"); try? FileManager.default.removeItem(at: link)
try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
let w2 = ZipWriter(); w2.addDirectory("repo-main/"); w2.addDirectory("repo-main/Sources/"); w2.addFile("repo-main/Sources/a.m", data: Data("x".utf8))
let z2 = work.appendingPathComponent("codeload.zip"); try w2.finish().write(to: z2)
try ZipReader(url: z2).extract(to: link.appendingPathComponent("out"))
precondition(FileManager.default.fileExists(atPath: real.appendingPathComponent("out/repo-main/Sources/a.m").path), "dir-entry zip extract")
let w3 = ZipWriter(); w3.addFile("../evil", data: Data("x".utf8)); let z3 = work.appendingPathComponent("evil.zip"); try w3.finish().write(to: z3)
do { try ZipReader(url: z3).extract(to: real.appendingPathComponent("o3")); preconditionFailure("traversal accepted") } catch is ZipError {}
print("ZIPTEST OK")

// regression: every entry used to be stamped with one "now" and the reader set no date at all, so mtimes did not
// survive a round trip. A shipped clang module cache depends on them, so assert the exact seconds come back.
do {
    let when = Date(timeIntervalSince1970: 1_700_000_000)   // even second: zip stores seconds in pairs
    let w = ZipWriter()
    w.addFile("a/keep.txt", data: Data("keep".utf8), date: when)
    let z = work.appendingPathComponent("mtime.zip")
    try w.finish().write(to: z)
    let r = try ZipReader(url: z)
    let got = r.entries.first?.modificationDate
    precondition(got != nil, "entry has no modification date")
    precondition(abs((got ?? Date.distantPast).timeIntervalSince(when)) < 2.1, "mtime round trip: \(String(describing: got)) vs \(when)")
    let dir = work.appendingPathComponent("mtime-out")
    _ = try r.extract(to: dir)
    let attr = try FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent("a/keep.txt").path)
    let onDisk = attr[.modificationDate] as? Date
    precondition(onDisk != nil, "extracted file has no modification date")
    precondition(abs((onDisk ?? Date.distantPast).timeIntervalSince(when)) < 2.1, "mtime on disk: \(String(describing: onDisk)) vs \(when)")
    print("mtime round trip ok: \(String(describing: onDisk))")
}
