import Foundation
// macOS CI self-test for the submodule reader: the `.gitmodules` parser and the url resolution. The network half
// (reading the recorded commit from GitHub and fetching it) cannot be tested here, so it is not pretended to be.
// usage: submoduletest

var failures: [String] = []
func check(_ ok: Bool, _ what: String) {
    FileHandle.standardError.write(Data("\(ok ? "ok  " : "FAIL") \(what)\n".utf8))
    if !ok { failures.append(what) }
}

// The shape SideStore's repository has: two submodules, one by absolute https, one relative to the superproject.
let gitmodules = """
[submodule "minimuxer"]
\tpath = minimuxer
\turl = https://github.com/SideStore/minimuxer.git
[submodule "SideSign"]
\tpath = SideSign
\turl = ../SideSign.git
[submodule "deps/libimobiledevice"]
\tpath = deps/libimobiledevice
\turl = git@github.com:SideStore/libimobiledevice.git
\tbranch = master
"""

let entries = Submodules.parse(gitmodules)
check(entries.count == 3, "three submodule sections parsed, got \(entries.count)")
check(entries.first?.path == "minimuxer" && entries.first?.url.hasSuffix("minimuxer.git") == true, "first entry: path and url")
check(entries.contains { $0.path == "SideSign" && $0.url == "../SideSign.git" }, "relative url kept as written")
check(entries.contains { $0.path == "deps/libimobiledevice" }, "nested path kept")
check(!entries.contains { $0.url == "master" }, "the branch key is not mistaken for a url")

// A file with other sections must not invent submodules.
let mixed = """
[core]
\trepositoryformatversion = 0
[submodule "one"]
\tpath = one
\turl = https://github.com/o/one.git
[remote "origin"]
\turl = https://github.com/o/two.git
"""
let mixedEntries = Submodules.parse(mixed)
check(mixedEntries.count == 1 && mixedEntries[0].path == "one", "only submodule sections count, got \(mixedEntries.map { $0.path })")

check(Submodules.parse("").isEmpty, "an empty file has no submodules")

// Url resolution.
let sup = (owner: "SideStore", repo: "SideStore")
if let a = Submodules.repository(from: "https://github.com/SideStore/minimuxer.git", superproject: sup) {
    check(a.owner == "SideStore" && a.repo == "minimuxer", "absolute https url resolves")
} else { check(false, "absolute https url resolves") }
if let b = Submodules.repository(from: "git@github.com:SideStore/libimobiledevice.git", superproject: sup) {
    check(b.owner == "SideStore" && b.repo == "libimobiledevice", "git@ url resolves")
} else { check(false, "git@ url resolves") }
if let c = Submodules.repository(from: "../SideSign.git", superproject: sup) {
    check(c.owner == "SideStore" && c.repo == "SideSign", "../ sibling resolves next to the superproject, got \(c)")
} else { check(false, "../ sibling resolves") }
if let d = Submodules.repository(from: "https://github.com/SideStore/minimuxer", superproject: sup) {
    check(d.repo == "minimuxer", "url without .git resolves")
} else { check(false, "url without .git resolves") }
check(Submodules.repository(from: "https://gitlab.com/x/y.git", superproject: sup) == nil, "a non-GitHub url is refused rather than guessed")
check(Submodules.repository(from: "", superproject: sup) == nil, "an empty url is refused")

// The depth limit is a real number, not a suggestion.
check(Submodules.maxDepth >= 1 && Submodules.maxDepth <= 8, "depth limit is sane (\(Submodules.maxDepth))")

if failures.isEmpty {
    print("submoduletest: OK")
    exit(0)
}
for f in failures { print("submoduletest: FAIL " + f) }
exit(1)
