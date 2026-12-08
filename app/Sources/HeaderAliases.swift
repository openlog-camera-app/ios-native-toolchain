import Foundation

/// iOS file systems are case-sensitive; many repos were written on case-insensitive macOS and #import "Foo.h" for Foo.h spelled differently on disk.
/// For every quoted include that does not resolve with exact case, write a tiny forwarding header into `aliasDir` (added with -I).
enum HeaderAliases {
    static let exts: Set<String> = ["h", "hpp", "hh", "pch", "inc", "m", "mm", "c", "cpp", "cc", "cxx"]

    static func exactExists(_ url: URL) -> Bool {
        // case-sensitive existence check using the directory listing, so it is correct even on a case-insensitive host FS
        let dir = url.deletingLastPathComponent()
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return false }
        return names.contains(url.lastPathComponent)
    }

    @discardableResult
    static func generate(root: URL, includeDirs: [URL], aliasDir: URL, log: (String) -> Void) -> Int {
        let fm = FileManager.default
        var files: [URL] = []
        var byLower: [String: [URL]] = [:]  // lowercased trailing path -> candidates
        for u in ProjectScanner.walk(root) {
            let e = u.pathExtension.lowercased()
            if exts.contains(e) { files.append(u) }
            if ["h", "hpp", "hh", "pch", "inc"].contains(e) {
                byLower[u.lastPathComponent.lowercased(), default: []].append(u)
            }
        }
        guard let rx = try? NSRegularExpression(pattern: #"^\s*#\s*(?:import|include)\s*"([^"]+)""#, options: [.anchorsMatchLines]) else { return 0 }
        var made = Set<String>()
        for f in files {
            guard let data = try? Data(contentsOf: f), let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else { continue }
            let ns = text as NSString
            for m in rx.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let req = ns.substring(with: m.range(at: 1))
                if req.hasPrefix("/") { continue }
                // exact-case resolution: including file's dir, then include dirs, then alias dir
                var found = false
                for d in [f.deletingLastPathComponent()] + includeDirs + [aliasDir] {
                    if exactExists(d.appendingPathComponent(req)) { found = true; break }
                }
                if found || made.contains(req) { continue }
                let want = (req as NSString).lastPathComponent.lowercased()
                guard let cands = byLower[want] else { continue }
                // prefer a candidate whose trailing components match the request case-insensitively
                let reqLower = req.lowercased()
                let pick = cands.first { $0.path.lowercased().hasSuffix("/" + reqLower) } ?? cands[0]
                let alias = aliasDir.appendingPathComponent(req)
                try? fm.createDirectory(at: alias.deletingLastPathComponent(), withIntermediateDirectories: true)
                let body = "#import \"\(pick.path)\"\n"
                if (try? body.write(to: alias, atomically: true, encoding: .utf8)) != nil {
                    made.insert(req)
                    log("case alias: \"\(req)\" -> \(pick.lastPathComponent)")
                }
            }
        }
        return made.count
    }
}
