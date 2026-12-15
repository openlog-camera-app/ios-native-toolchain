import Foundation

/// Git submodules: a repository that records other repositories at a fixed commit.
///
/// A source archive from GitHub never carries those commits. `.gitmodules` names a path and a url, but the
/// commit each submodule is pinned to lives in the *tree* of the superproject as a gitlink entry. So the commit is
/// read from GitHub's contents API for that path at the ref we fetched, and the submodule is fetched at that
/// commit, not at its branch head. Nothing here runs git; the archive is downloaded and unpacked like any other.
enum Submodules {
    struct Entry {
        var name: String
        var path: String
        var url: String
    }

    /// Depth limit: a submodule of a submodule of a submodule is already unusual; deeper than this is a cycle or
    /// a mistake, and either way the build should say so rather than walk forever.
    static let maxDepth = 4

    // MARK: - .gitmodules

    /// Reads `[submodule "name"]` sections with their `path` and `url` keys. Anything else in the file is ignored.
    static func parse(_ text: String) -> [Entry] {
        var out: [Entry] = []
        var name = ""
        var path: String?
        var url: String?
        func flush() {
            if let p = path, let u = url, !p.isEmpty, !u.isEmpty {
                out.append(Entry(name: name.isEmpty ? p : name, path: p, url: u))
            }
            path = nil; url = nil
        }
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                flush()
                if line.lowercased().hasPrefix("[submodule") {
                    if let open = line.firstIndex(of: "\""), let close = line.lastIndex(of: "\""), open < close {
                        name = String(line[line.index(after: open)..<close])
                    } else {
                        name = ""
                    }
                } else {
                    // A section that is not a submodule ends any submodule section we were reading.
                    name = "\u{0}"
                }
                continue
            }
            guard !name.isEmpty, name != "\u{0}", let eq = line.firstIndex(of: "=") else { continue }
            let key = line[line.startIndex..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if key == "path" { path = value }
            if key == "url" { url = value }
        }
        flush()
        return out
    }

    /// Turns a `.gitmodules` url into `owner/repo` on GitHub, resolving the relative form git allows
    /// (`../Other.git` next to the superproject).
    static func repository(from url: String, superproject: (owner: String, repo: String)) -> (owner: String, repo: String)? {
        var s = url.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("https://") || s.hasPrefix("http://") || s.hasPrefix("git@") {
            guard let parts = try? DependencyResolver.repositoryParts(from: s) else { return nil }
            return parts
        }
        // Relative: resolve against the superproject's own path.
        if s.hasPrefix("./") { s.removeFirst(2) }
        var stack = [superproject.owner, superproject.repo]
        while s.hasPrefix("../") {
            s.removeFirst(3)
            if !stack.isEmpty { stack.removeLast() }
        }
        if s.hasSuffix(".git") { s.removeLast(4) }
        while s.hasSuffix("/") { s.removeLast() }
        let tail = s.split(separator: "/").map(String.init)
        guard !tail.isEmpty, stack.count >= 1 else { return nil }
        // "../Other.git" replaces the last component; "sub/Other.git" appends.
        let owner = stack.first!
        let repo = tail.last!
        return (owner, repo)
    }

    // MARK: - materialize

    struct Report {
        var fetched: [String] = []
        var failures: [String] = []
    }

    /// Fetches every submodule recorded under `dir`, at the commit the superproject records, then recurses into
    /// each one. Returns what it did; throws only when a submodule could not be fetched, naming it.
    @discardableResult
    static func materialize(dir: URL, owner: String, repo: String, ref: String, log: (String) -> Void) throws -> Report {
        var report = Report()
        var seen = Set<String>()
        try walk(dir: dir, owner: owner, repo: repo, ref: ref, depth: 0, seen: &seen, report: &report, log: log)
        if !report.failures.isEmpty {
            throw DependencyResolver.ResolveError.message("submodule(s) could not be fetched: " + report.failures.joined(separator: "; "))
        }
        return report
    }

    private static func walk(dir: URL, owner: String, repo: String, ref: String, depth: Int,
                             seen: inout Set<String>, report: inout Report, log: (String) -> Void) throws {
        let fm = FileManager.default
        let gitmodules = dir.appendingPathComponent(".gitmodules")
        guard let text = try? String(contentsOf: gitmodules, encoding: .utf8) else { return }
        let entries = parse(text)
        guard !entries.isEmpty else { return }
        if depth >= maxDepth {
            let why = "\(owner)/\(repo): \(entries.count) submodule(s) at depth \(depth), past the limit of \(maxDepth)"
            report.failures.append(why)
            log("submodule: STOP \(why)")
            return
        }
        log("submodule: \(owner)/\(repo) declares \(entries.count) submodule(s)")
        for entry in entries {
            guard let target = repository(from: entry.url, superproject: (owner, repo)) else {
                let why = "\(owner)/\(repo) submodule \(entry.path): the url \(entry.url) is not a GitHub repository"
                report.failures.append(why)
                log("submodule: FAIL \(why)")
                continue
            }
            let commit: String
            do {
                commit = try recordedCommit(owner: owner, repo: repo, path: entry.path, ref: ref)
            } catch {
                let why = "\(owner)/\(repo) submodule \(entry.path): \(error.localizedDescription)"
                report.failures.append(why)
                log("submodule: FAIL \(why)")
                continue
            }
            let key = "\(target.owner)/\(target.repo)@\(commit)"
            let dest = dir.appendingPathComponent(entry.path)
            if seen.contains(key) {
                log("submodule: \(entry.path) @ \(String(commit.prefix(12))) (\(target.owner)/\(target.repo)) already fetched in this build; not fetching it twice")
                continue
            }
            seen.insert(key)
            log("submodule: \(entry.path) @ \(String(commit.prefix(12))) (\(target.owner)/\(target.repo))")
            do {
                let files = try fetch(owner: target.owner, repo: target.repo, commit: commit, into: dest, log: log)
                log("submodule: \(entry.path): \(files) file(s) at \(String(commit.prefix(12)))")
                report.fetched.append("\(entry.path)@\(commit)")
            } catch {
                let why = "\(entry.path) (\(target.owner)/\(target.repo)) at \(String(commit.prefix(12))): \(error.localizedDescription)"
                report.failures.append(why)
                log("submodule: FAIL \(why)")
                continue
            }
            // A submodule can carry its own submodules.
            try walk(dir: dest, owner: target.owner, repo: target.repo, ref: commit,
                     depth: depth + 1, seen: &seen, report: &report, log: log)
        }
    }

    /// The commit a superproject records for `path`: a gitlink entry in the tree at `ref`, which is what
    /// GitHub's contents API returns as `type: "submodule"` with the commit in `sha`.
    static func recordedCommit(owner: String, repo: String, path: String, ref: String) throws -> String {
        let encoded = path.split(separator: "/").map { String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }.joined(separator: "/")
        guard let url = URL(string: "https://api.github.com/repos/\(owner)/\(repo)/contents/\(encoded)?ref=\(ref)") else {
            throw DependencyResolver.ResolveError.message("cannot build a contents url for \(path)")
        }
        let (data, response) = try DependencyResolver.get(url, log: { _ in })
        guard response.statusCode == 200 else {
            throw DependencyResolver.ResolveError.message("GitHub answered \(response.statusCode) for \(path) at \(ref)")
        }
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw DependencyResolver.ResolveError.message("GitHub's answer for \(path) was not JSON")
        }
        guard let type = obj["type"] as? String, type == "submodule" else {
            // An empty directory in the archive, or a path that is not a gitlink: either way there is no commit
            // recorded here, and guessing one would break the guarantee.
            throw DependencyResolver.ResolveError.message("\(path) is recorded as \(obj["type"] as? String ?? "nothing"), not as a submodule")
        }
        guard let sha = obj["sha"] as? String, sha.count >= 7 else {
            throw DependencyResolver.ResolveError.message("\(path) has no recorded commit")
        }
        return sha
    }

    /// Downloads the submodule at an exact commit and unpacks it into `dest`. GitHub serves a source archive for a
    /// commit at `codeload.github.com/<owner>/<repo>/zip/<sha>`.
    static func fetch(owner: String, repo: String, commit: String, into dest: URL, log: (String) -> Void) throws -> Int {
        let fm = FileManager.default
        guard let zipURL = URL(string: "https://codeload.github.com/\(owner)/\(repo)/zip/\(commit)") else {
            throw DependencyResolver.ResolveError.message("bad archive url for \(owner)/\(repo) at \(commit)")
        }
        let data = try DependencyResolver.download(zipURL, log: log)
        let tmpZip = fm.temporaryDirectory.appendingPathComponent("sub-\(UUID().uuidString.prefix(8)).zip")
        try data.write(to: tmpZip)
        defer { try? fm.removeItem(at: tmpZip) }
        let reader = try ZipReader(url: tmpZip)
        let tops = Set(reader.entries.map { $0.name.split(separator: "/").first.map(String.init) ?? "" })
        guard tops.count == 1, let top = tops.first, !top.isEmpty else {
            throw DependencyResolver.ResolveError.message("the archive has \(tops.count) top-level entries, not one")
        }
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("subx-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let summary = try reader.extract(to: tmpDir, limits: .sourceArchive)
        defer { try? fm.removeItem(at: tmpDir) }
        let inner = tmpDir.appendingPathComponent(top, isDirectory: true)
        try? fm.removeItem(at: dest)
        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: inner, to: dest)
        return summary.files
    }
}
