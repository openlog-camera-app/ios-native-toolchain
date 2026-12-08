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
print("ZIPTEST OK")
