import Foundation

enum ProjectImport {
    /// Accepts https://github.com/owner/repo[/tree/branch][.git] and returns candidate zip URLs.
    static func githubZipURLs(_ s: String) -> [URL] {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasSuffix(".git") { t.removeLast(4) }
        guard let u = URL(string: t), let host = u.host, host.contains("github.com") else { return [] }
        let parts = u.path.split(separator: "/").map(String.init)
        guard parts.count >= 2 else { return [] }
        let owner = parts[0], repo = parts[1]
        var branches = ["main", "master"]
        if parts.count >= 4 && parts[2] == "tree" { branches = [parts[3...].joined(separator: "/")] }
        return branches.compactMap { URL(string: "https://codeload.github.com/\(owner)/\(repo)/zip/refs/heads/\($0)") }
    }

    /// owner, repo and the ref a codeload url points at.
    static func repositoryParts(from url: URL) -> (owner: String, repo: String, ref: String)? {
        let parts = url.path.split(separator: "/").map(String.init)
        // /<owner>/<repo>/zip/refs/heads/<ref...>
        guard parts.count >= 6, parts[2] == "zip", parts[3] == "refs", parts[4] == "heads" else { return nil }
        return (parts[0], parts[1], parts[5...].joined(separator: "/"))
    }

    static func download(urls: [URL], token: String?, log: (String) -> Void) throws -> (file: URL, source: URL) {
        var lastErr = "no URL"
        for u in urls {
            var req = URLRequest(url: u); req.timeoutInterval = 120
            if let t = token, !t.isEmpty { req.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization") }
            log("download \(u.absoluteString)")
            let sem = DispatchSemaphore(value: 0)
            var result: URL?; var err: String?
            URLSession.shared.downloadTask(with: req) { loc, resp, e in
                if let e { err = e.localizedDescription }
                else if let h = resp as? HTTPURLResponse, h.statusCode != 200 { err = "HTTP \(h.statusCode)" }
                else if let loc {
                    let dst = FileManager.default.temporaryDirectory.appendingPathComponent("dl-\(UUID().uuidString.prefix(6)).zip")
                    try? FileManager.default.moveItem(at: loc, to: dst); result = dst
                }
                sem.signal()
            }.resume()
            sem.wait()
            if let r = result { return (r, u) }
            lastErr = err ?? "failed"; log("  -> \(lastErr)")
        }
        throw ZipError("download failed: \(lastErr)")
    }

    static func extract(zip: URL, log: (String) -> Void) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("proj-\(UUID().uuidString.prefix(6))")
        let r = try ZipReader(url: zip)
        try r.extract(to: dir)
        log("extracted \(r.entries.count) entries")
        return dir
    }
}
