import Foundation

// macOS CI self-test for the xcconfig reader: #include and #include? following, and [config=...] conditionals.
// SideStore keeps the value its project file only points at inside this chain
// (PRODUCT_BUNDLE_IDENTIFIER = $(PRODUCT_BUNDLE_IDENTIFIER) in the project,
//  PRODUCT_BUNDLE_IDENTIFIER = $(MAIN_BUNDLE_IDENTIFIER) in AltStore.xcconfig,
//  MAIN_BUNDLE_IDENTIFIER[config=Release] = $(BASE_BUNDLE_ID) in Build.xcconfig),
// so a reader that stops at the first file collapses the whole thing into a cycle. Synthetic: no device.
// usage: xctest <workdir>

let work = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "/tmp/xctest")
let fm = FileManager.default
try? fm.removeItem(at: work)
try fm.createDirectory(at: work.appendingPathComponent("xcconfigs"), withIntermediateDirectories: true)

var failures: [String] = []
func check(_ ok: Bool, _ what: String) {
    print("\(ok ? "ok  " : "FAIL") \(what)")
    if !ok { failures.append(what) }
}

try """
// shared settings
BASE_BUNDLE_ID = com.example.base
MAIN_BUNDLE_IDENTIFIER[config=Debug] = $(BASE_BUNDLE_ID).$(DEVELOPMENT_TEAM)
MAIN_BUNDLE_IDENTIFIER[config=Release] = $(BASE_BUNDLE_ID)
#include? "local.xcconfig"
""".write(to: work.appendingPathComponent("Build.xcconfig"), atomically: true, encoding: .utf8)

try """
#include "../Build.xcconfig"
PRODUCT_BUNDLE_IDENTIFIER = $(MAIN_BUNDLE_IDENTIFIER)
SUFFIXED = $(MAIN_BUNDLE_IDENTIFIER).AltWidget
""".write(to: work.appendingPathComponent("xcconfigs/AltStore.xcconfig"), atomically: true, encoding: .utf8)

let parsed = Xcconfig.parse(work.appendingPathComponent("xcconfigs/AltStore.xcconfig"))
check(parsed["BASE_BUNDLE_ID"] == "com.example.base", "an #include brings in the file it names")
check(parsed["PRODUCT_BUNDLE_IDENTIFIER"] == "$(MAIN_BUNDLE_IDENTIFIER)", "the including file's own value is kept")
check(parsed["MAIN_BUNDLE_IDENTIFIER"] == "$(BASE_BUNDLE_ID)", "the Release conditional is the one that applies, got \(String(describing: parsed["MAIN_BUNDLE_IDENTIFIER"]))")
check(parsed["MAIN_BUNDLE_IDENTIFIER"] != "$(BASE_BUNDLE_ID).$(DEVELOPMENT_TEAM)", "the Debug conditional does not apply")
check(parsed["SUFFIXED"] == "$(MAIN_BUNDLE_IDENTIFIER).AltWidget", "a value with a suffix is kept as written")

let debug = Xcconfig.parse(work.appendingPathComponent("xcconfigs/AltStore.xcconfig"), configuration: "Debug")
check(debug["MAIN_BUNDLE_IDENTIFIER"] == "$(BASE_BUNDLE_ID).$(DEVELOPMENT_TEAM)", "asking for Debug picks the Debug conditional")

let noLocal = Xcconfig.parse(work.appendingPathComponent("Build.xcconfig"))
check(noLocal["BASE_BUNDLE_ID"] == "com.example.base", "an optional include that is absent leaves the rest of the file intact")

// An include is applied where it appears, so a value assigned after it in the same file wins.
try """
KEY = from-include
""".write(to: work.appendingPathComponent("inc.xcconfig"), atomically: true, encoding: .utf8)
try """
#include "inc.xcconfig"
KEY = from-main
OTHER = kept
""".write(to: work.appendingPathComponent("main.xcconfig"), atomically: true, encoding: .utf8)
let over = Xcconfig.parse(work.appendingPathComponent("main.xcconfig"))
check(over["KEY"] == "from-main", "a value assigned after an include overrides it, got \(String(describing: over["KEY"]))")
check(over["OTHER"] == "kept", "and the rest of the file is read")

// A file that does not exist is empty, not a crash.
check(Xcconfig.parse(work.appendingPathComponent("absent.xcconfig")).isEmpty, "a missing xcconfig reads as empty")

if failures.isEmpty {
    print("XCTEST OK")
} else {
    print("XCTEST FAILED: \(failures.count) check(s)")
    exit(1)
}
