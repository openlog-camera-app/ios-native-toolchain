import Foundation
import Security

/// Where the optional GitHub token lives. Keychain only: it is never written to a plist, a file, the log or a
/// report, and the unauthenticated path is the default and works on its own.
enum GitHubToken {
    private static let service = "dev.nativeipa.github-token"
    private static let account = "github"

    static var current: String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: account,
                                kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let d = out as? Data, let s = String(data: d, encoding: .utf8),
              !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func store(_ token: String?) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: account]
        SecItemDelete(q as CFDictionary)
        guard let t = token?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty,
              let d = t.data(using: .utf8) else { return }
        var add = q
        add[kSecValueData as String] = d
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        _ = SecItemAdd(add as CFDictionary, nil)
    }
}

/// Stage 1 of package-dependency support: resolve every declared dependency to one exact tag and commit,
/// download its source, and walk its own dependencies. Nothing from a package is ever executed: manifests are
/// read as text, and the only network calls are the tag list and the archive download.
enum DependencyResolver {
    struct Pin: Codable {
        var identity: String
        var url: String
        var tag: String
        var sha: String
        var depth: Int
        /// Set when the dependency is a local package (a `.package(path:)`, usually a git submodule): the
        /// directory it lives in. Nothing is fetched for one of these.
        var localPath: String?
    }

    struct Graph {
        var pins: [Pin] = []
        var failed: [String] = []
    }

    enum ResolveError: LocalizedError {
        case message(String)
        var errorDescription: String? { if case .message(let m) = self { return m }; return nil }
    }

    static let maxDepth = 8

    // MARK: - entry point

    /// Resolves and fetches the graph, then compares it with the recorded pins. Throws rather than returning a
    /// partial graph: a half-resolved dependency set is exactly the kind of quiet wrong answer this toolchain
    /// no longer ships.
    /// `dependencies` lets a caller supply the project's dependencies from somewhere other than a root
    /// Package.swift, which is what an Xcode project with package references in project.pbxproj needs. Everything
    /// after that point is the same resolver either way.
    static func resolve(projectRoot: URL, log: (String) -> Void, dependencies: [PackageManifest.Dependency]? = nil) throws -> Graph {
        let rootDependencies: [PackageManifest.Dependency]
        if let dependencies {
            rootDependencies = dependencies
            log("deps: \(dependencies.count) package reference(s) taken from the project file")
        } else {
            guard let text = PackageManifest.manifestText(projectRoot: projectRoot) else { return Graph() }
            let rootScan = PackageManifest.scan(text: text)
            if !rootScan.problems.isEmpty {
                let first = rootScan.problems[0]
                throw ResolveError.message("the project's Package.swift cannot be read at line \(first.line): \(first.reason). A dependency declared through a variable or a helper function cannot be resolved without running the manifest, and this builder never runs package code.")
            }
            rootDependencies = rootScan.dependencies
        }
        for d in rootDependencies where d.url == nil && d.path == nil {
            log("deps: a dependency declaration on manifest line \(d.line) has neither a url nor a path; it is not used")
        }
        let remote = rootDependencies.filter { $0.url != nil }
        let local = rootDependencies.filter { $0.path != nil }
        if remote.isEmpty && local.isEmpty {
            log("deps: no package dependencies to resolve")
            return Graph()
        }
        if !remote.isEmpty { log("deps: resolving \(remote.count) remote package(s)") }
        if !local.isEmpty { log("deps: \(local.count) local package(s) in the project") }
        var graph = Graph()
        var seen = Set<String>()
        var queue: [(DependencyRef, Int)] = remote.map { (DependencyRef(url: $0.url ?? "", requirement: $0.requirement, identity: $0.identity ?? "?", parent: nil, base: projectRoot), 1) }
        queue += local.map { (DependencyRef(url: "", requirement: "", identity: $0.identity ?? localIdentity($0.path), parent: nil, base: projectRoot, path: $0.path), 1) }
        var index = 0
        while index < queue.count {
            let (ref, depth) = queue[index]
            index += 1
            let key = ref.identity.lowercased()
            if seen.contains(key) { continue }
            seen.insert(key)
            if depth > maxDepth {
                graph.failed.append("\(ref.identity): dependency depth exceeds \(maxDepth)")
                log("deps: \(ref.identity) is deeper than \(maxDepth); stopped")
                continue
            }
            if let rel = ref.path, let base = ref.base {
                // A local package: a directory in the project or in a dependency, which is what a git submodule
                // becomes once it is fetched. Nothing to download, but it still has to exist, and it still has
                // its own dependencies.
                let dir = URL(fileURLWithPath: rel, relativeTo: base).standardizedFileURL
                guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("Package.swift").path) else {
                    let why = "local package \(rel) declared by \(ref.parent ?? "the project") is not there"
                        + (ref.parent == nil ? "; if it is a git submodule it was not fetched" : "")
                    graph.failed.append("\(ref.identity): \(why)")
                    log("deps: FAIL \(ref.identity): \(why)")
                    continue
                }
                let depText = PackageManifest.manifestText(projectRoot: dir)
                let targetScan = PackageManifest.scanTargets(text: depText ?? "")
                let buildable = targetScan.targets.filter { $0.kind == "target" || $0.kind == "executableTarget" }
                if targetScan.linkableProducts.isEmpty || buildable.isEmpty {
                    log("dep: \(ref.identity) local package at \(rel) contributes nothing buildable, pruned")
                    continue
                }
                let pin = Pin(identity: ref.identity, url: "path:\(rel)", tag: "local", sha: "", depth: depth, localPath: dir.path)
                graph.pins.append(pin)
                log("dep: \(ref.identity) local package at \(rel), \(buildable.count) buildable target(s), nothing to fetch")
                if let depText {
                    let sub = PackageManifest.scan(text: depText)
                    if !sub.problems.isEmpty {
                        let p = sub.problems[0]
                        log("deps: \(pin.identity) has a manifest line \(p.line) that cannot be read: \(p.reason)")
                        graph.failed.append("\(pin.identity): \(p.reason)")
                    }
                    for d in sub.dependencies {
                        queue.append((DependencyRef(url: d.url ?? "", requirement: d.requirement,
                                                    identity: d.identity ?? localIdentity(d.path),
                                                    parent: pin.identity, base: dir, path: d.path), depth + 1))
                    }
                }
                continue
            }
            do {
                let pin = try resolveOne(ref, depth: depth, log: log)
                // Fetch first, because whether this package is worth keeping depends on what its manifest
                // declares. A package whose every target is a plugin, a binary target or a test target adds
                // nothing to the build, and its own dependencies must not be resolved: that is how a doc
                // plugin's dependency chain once failed a build that had no use for any of it.
                let dir = try fetchedDirectory(for: pin, log: log)
                let depText = PackageManifest.manifestText(projectRoot: dir)
                let targetScan = PackageManifest.scanTargets(text: depText ?? "")
                let buildable = targetScan.targets.filter { $0.kind == "target" || $0.kind == "executableTarget" }
                // A package contributes something only if it has a product another package can import AND a
                // target that can be compiled. A plugin package has neither: its products are all plugins and
                // its helper targets exist only to serve them. Testing the targets alone was too strict, and
                // a doc plugin's helper target was enough to keep it in the graph and drag its dependency
                // chain in behind it.
                var pruneReason: String? = nil
                if targetScan.linkableProducts.isEmpty {
                    pruneReason = "no library or executable product (products: \(targetScan.pluginProducts.isEmpty ? "none" : targetScan.pluginProducts.joined(separator: ", ")))"
                } else if buildable.isEmpty {
                    pruneReason = "no buildable target"
                }
                if let reason = pruneReason {
                    let declared = (depText.map { PackageManifest.scan(text: $0).dependencies.filter { $0.url != nil }.count }) ?? 0
                    log("dep: \(pin.identity) tag=\(pin.tag) contributes nothing buildable: \(reason), pruned with its \(declared) dependency(ies)")
                    continue
                }
                graph.pins.append(pin)
                log("dep: \(pin.identity) tag=\(pin.tag) sha=\(String(pin.sha.prefix(12))) depth=\(depth)")
                if let depText {
                    let sub = PackageManifest.scan(text: depText)
                    if !sub.problems.isEmpty {
                        let p = sub.problems[0]
                        log("deps: \(pin.identity) has a manifest line \(p.line) that cannot be read: \(p.reason)")
                        graph.failed.append("\(pin.identity): \(p.reason)")
                    }
                    for d in sub.dependencies where d.url != nil {
                        queue.append((DependencyRef(url: d.url ?? "", requirement: d.requirement, identity: d.identity ?? "?", parent: pin.identity, base: dir, path: nil), depth + 1))
                    }
                    if !sub.unsupported.isEmpty {
                        for u in sub.unsupported {
                            log("deps: \(pin.identity) declares a \(u.name) (line \(u.line)); that is not supported")
                        }
                    }
                }
            } catch {
                // A package that only exists because something prunable asked for it must not be able to fail
                // the build. Direct dependencies of the app, and anything reachable through a package that was
                // kept, still fail loudly.
                if let parent = ref.parent, !graph.pins.contains(where: { $0.identity.lowercased() == parent.lowercased() }) {
                    log("deps: dropped \(ref.identity): \(error.localizedDescription) (only reachable through \(parent), which contributes nothing buildable)")
                } else {
                    graph.failed.append("\(ref.identity): \(error.localizedDescription)")
                    log("deps: FAILED \(ref.identity): \(error.localizedDescription)")
                }
            }
        }
        log("deps: graph: \(graph.pins.count) package(s) resolved, \(graph.failed.count) failure(s)")
        try checkPins(projectRoot: projectRoot, graph: graph, log: log)
        return graph
    }

    private struct DependencyRef {
        var url: String
        var requirement: String
        var identity: String
        /// The package that declared this dependency, nil for a dependency of the project itself.
        var parent: String?
        /// Set for a `.package(path:)`: the directory the declaring package lives in, so the path can be resolved.
        var base: URL?
        /// The relative path of a local package, nil for a remote one.
        var path: String?
    }

    // MARK: - one dependency

    private static func resolveOne(_ ref: DependencyRef, depth: Int, log: (String) -> Void) throws -> Pin {
        let (owner, repo) = try repositoryParts(from: ref.url)
        var tag: String
        var sha: String
        if ref.requirement.hasPrefix("branch ") {
            // A branch is not a version: it moves. It is resolved once, here, to the commit it points at now,
            // and from then on the build uses that commit. The lock file records it, so a later build that
            // resolves the branch to a different commit fails instead of quietly building something else.
            let branch = String(ref.requirement.dropFirst("branch ".count)).trimmingCharacters(in: .whitespaces)
            guard !branch.isEmpty else { throw ResolveError.message("a branch requirement with no branch name") }
            sha = try headCommit(owner: owner, repo: repo, branch: branch, log: log)
            tag = sha
            log("deps: \(ref.identity) branch \(branch) resolved to \(String(sha.prefix(12))) at fetch time and pinned to that commit")
        } else if ref.requirement.hasPrefix("revision ") {
            sha = String(ref.requirement.dropFirst("revision ".count))
            tag = sha
            log("deps: \(ref.identity) pinned to revision \(String(sha.prefix(12)))")
        } else {
            let tags = try fetchTags(owner: owner, repo: repo, log: log)
            guard !tags.isEmpty else { throw ResolveError.message("no version tags on \(owner)/\(repo)") }
            guard let picked = selectTag(tags: tags, requirement: ref.requirement) else {
                throw ResolveError.message("no tag on \(owner)/\(repo) satisfies \(ref.requirement); saw \(tags.prefix(5).map { $0.name }.joined(separator: ", ")) and \(tags.count) more")
            }
            tag = picked.name
            sha = picked.sha
        }
        return Pin(identity: ref.identity, url: ref.url, tag: tag, sha: sha, depth: depth)
    }

    /// The commit a branch points at right now. This is the only place a branch is ever looked at; everything
    /// after it works from the commit.
    static func headCommit(owner: String, repo: String, branch: String, log: (String) -> Void) throws -> String {
        let encoded = branch.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? branch
        guard let url = URL(string: "https://api.github.com/repos/\(owner)/\(repo)/commits/\(encoded)") else {
            throw ResolveError.message("cannot build a commits url for \(owner)/\(repo) branch \(branch)")
        }
        let (data, response) = try get(url, log: log)
        guard response.statusCode == 200 else {
            throw ResolveError.message("\(owner)/\(repo) has no branch \(branch) (GitHub answered \(response.statusCode))")
        }
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let sha = obj["sha"] as? String, sha.count == 40 else {
            throw ResolveError.message("\(owner)/\(repo) branch \(branch): GitHub's answer carried no commit")
        }
        return sha
    }

    static func repositoryParts(from url: String) throws -> (String, String) {
        var s = url
        // The host is checked, not assumed: without this a gitlab url was read as owner "gitlab.com", which
        // then failed much later with a confusing 404 instead of here.
        if let u = URL(string: url), let host = u.host, url.contains("://") {
            guard host == "github.com" || host == "www.github.com" else {
                throw ResolveError.message("\(url) is not a GitHub repository URL; only GitHub is supported")
            }
            s = u.path
        } else if s.hasPrefix("git@") {
            guard s.hasPrefix("git@github.com:") else {
                throw ResolveError.message("\(url) is not a GitHub repository URL; only GitHub is supported")
            }
            s = String(s.dropFirst("git@github.com:".count))
        }
        for prefix in ["https://github.com/", "http://github.com/", "git@github.com:"] where s.hasPrefix(prefix) {
            s = String(s.dropFirst(prefix.count))
        }
        if s.hasSuffix(".git") { s.removeLast(4) }
        while s.hasSuffix("/") { s.removeLast() }
        let parts = s.split(separator: "/").map(String.init)
        guard parts.count >= 2 else {
            throw ResolveError.message("\(url) is not a GitHub repository URL; only GitHub is supported")
        }
        return (parts[0], parts[1])
    }

    // MARK: - semver

    struct SemVer: Comparable {
        var major: Int, minor: Int, patch: Int
        var prerelease: String?

        static func parse(_ s: String) -> SemVer? {
            var t = s
            if t.hasPrefix("v") { t.removeFirst() }
            var pre: String?
            if let i = t.firstIndex(where: { $0 == "-" || $0 == "+" }) {
                pre = String(t[i...])
                t = String(t[..<i])
            }
            let parts = t.split(separator: ".").map(String.init)
            guard parts.count == 3, let a = Int(parts[0]), let b = Int(parts[1]), let c = Int(parts[2]) else { return nil }
            return SemVer(major: a, minor: b, patch: c, prerelease: pre)
        }
        static func < (l: SemVer, r: SemVer) -> Bool {
            if l.major != r.major { return l.major < r.major }
            if l.minor != r.minor { return l.minor < r.minor }
            if l.patch != r.patch { return l.patch < r.patch }
            switch (l.prerelease, r.prerelease) {
            case (nil, nil): return false
            case (nil, _): return false      // a release outranks its prereleases
            case (_, nil): return true
            case (let a?, let b?): return a < b
            }
        }
        static func == (l: SemVer, r: SemVer) -> Bool {
            l.major == r.major && l.minor == r.minor && l.patch == r.patch && l.prerelease == r.prerelease
        }
    }

    private struct Tag { var name: String; var sha: String; var version: SemVer }

    /// SwiftPM's rules, as far as a tag list can express them.
    private static func selectTag(tags: [Tag], requirement: String) -> Tag? {
        let released = tags.filter { $0.version.prerelease == nil }.sorted { $0.version > $1.version }
        let candidates = released.isEmpty ? tags.sorted { $0.version > $1.version } : released
        let words = requirement.split(separator: " ").map(String.init)
        guard words.count >= 2, let base = SemVer.parse(words[1]) else { return candidates.first }
        switch words[0] {
        case "exact":
            return candidates.first { $0.version == base }
        case "from", "upToNextMajor":
            return candidates.first { $0.version >= base && $0.version.major == base.major }
        case "upToNextMinor":
            return candidates.first { $0.version >= base && $0.version.major == base.major && $0.version.minor == base.minor }
        case "range":
            // components(separatedBy:) rather than split(separator:) with a string separator: the latter is
            // iOS 16+ on String.
            let bits = words[1].components(separatedBy: "..<")
            if bits.count == 2, let hi = SemVer.parse(bits[1]) {
                return candidates.first { $0.version >= base && $0.version < hi }
            }
            return candidates.first { $0.version >= base }
        case "revision", "branch":
            return nil
        default:
            return candidates.first { $0.version >= base && $0.version.major == base.major }
        }
    }

    // MARK: - network

    private static func fetchTags(owner: String, repo: String, log: (String) -> Void) throws -> [Tag] {
        var out: [Tag] = []
        for page in 1...3 {
            guard let url = URL(string: "https://api.github.com/repos/\(owner)/\(repo)/tags?per_page=100&page=\(page)") else { break }
            let (data, response) = try get(url, log: log)
            guard response.statusCode == 200 else {
                throw ResolveError.message("the GitHub tag list for \(owner)/\(repo) returned HTTP \(response.statusCode)")
            }
            guard let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                throw ResolveError.message("the GitHub tag list for \(owner)/\(repo) was not JSON")
            }
            for item in list {
                guard let name = item["name"] as? String,
                      let commit = item["commit"] as? [String: Any],
                      let sha = commit["sha"] as? String,
                      let v = SemVer.parse(name) else { continue }
                out.append(Tag(name: name, sha: sha, version: v))
            }
            if list.count < 100 { break }
        }
        return out
    }

    /// One GET. The token, when there is one, only ever goes into the request headers.
    static func get(_ url: URL, log: (String) -> Void) throws -> (Data, HTTPURLResponse) {
        // A phone's network drops and comes back; one lost connection must not fail a build.
        return try Retry.run("GET \(url.lastPathComponent.isEmpty ? url.absoluteString : url.lastPathComponent)", log: log) { _ in
            try getOnce(url, log: log)
        }
    }

    private static func getOnce(_ url: URL, log: (String) -> Void) throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("NativeIPA", forHTTPHeaderField: "User-Agent")
        if let token = GitHubToken.current {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        var result: (Data, HTTPURLResponse)?
        var failure: Error?
        let sem = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: request) { data, response, error in
            if let error { failure = error }
            else if let data, let http = response as? HTTPURLResponse { result = (data, http) }
            sem.signal()
        }.resume()
        sem.wait()
        if let failure { throw ResolveError.message("network error: \(failure.localizedDescription)") }
        guard let (data, http) = result else { throw ResolveError.message("no response") }
        let remaining = http.value(forHTTPHeaderField: "X-RateLimit-Remaining") ?? "?"
        if http.statusCode == 403 || http.statusCode == 429 || remaining == "0" {
            let who = GitHubToken.current == nil ? "unauthenticated (60 requests an hour)" : "with your token"
            throw ResolveError.message("GitHub's API rate limit was reached \(who). Add a token in Settings to raise the limit; nothing was written to the log.")
        }
        return (data, http)
    }

    static func download(_ url: URL, log: (String) -> Void) throws -> Data {
        // Named by the archive, so a retry line says which package it was fetching.
        let name = url.pathComponents.last ?? url.absoluteString
        return try Retry.run("download \(name)", log: log) { _ in
            try downloadOnce(url, log: log)
        }
    }

    private static func downloadOnce(_ url: URL, log: (String) -> Void) throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 120
        request.setValue("NativeIPA", forHTTPHeaderField: "User-Agent")
        if let token = GitHubToken.current {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        var result: (Data, URLResponse)?
        var failure: Error?
        let sem = DispatchSemaphore(value: 0)
        URLSession.shared.downloadTask(with: request) { location, response, error in
            if let error { failure = error }
            else if let location, let response, let d = try? Data(contentsOf: location) { result = (d, response) }
            sem.signal()
        }.resume()
        sem.wait()
        if let failure { throw ResolveError.message("download failed: \(failure.localizedDescription)") }
        guard let (data, response) = result else { throw ResolveError.message("empty download") }
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw ResolveError.message("download returned HTTP \(http.statusCode)")
        }
        return data
    }

    // MARK: - fetch and extract

    private static var depsRoot: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("oddeps", isDirectory: true)
    }

    /// Where a pin's source lives once fetched. Deterministic, so the builder can find it without a map.
    /// A local package's identity when the manifest does not name one: its directory name, lowercased, which is
    /// what SwiftPM would use too.
    private static func localIdentity(_ path: String?) -> String {
        guard let p = path else { return "?" }
        let trimmed = p.hasSuffix("/") ? String(p.dropLast()) : p
        return (trimmed.split(separator: "/").last.map(String.init) ?? trimmed).lowercased()
    }

    static func directory(for pin: Pin) -> URL {
        if let local = pin.localPath { return URL(fileURLWithPath: local, isDirectory: true) }
        return depsRoot.appendingPathComponent("\(pin.identity.lowercased())-\(pin.tag)", isDirectory: true)
    }

    private static func fetchedDirectory(for pin: Pin, log: (String) -> Void) throws -> URL {
        let fm = FileManager.default
        let dest = DependencyResolver.directory(for: pin)
        if fm.fileExists(atPath: dest.appendingPathComponent("Package.swift").path) { return dest }
        let (owner, repo) = try repositoryParts(from: pin.url)
        guard let zipURL = URL(string: "https://codeload.github.com/\(owner)/\(repo)/zip/\(pin.tag)") else {
            throw ResolveError.message("bad archive URL for \(pin.identity)")
        }
        let data = try download(zipURL, log: log)
        try fm.createDirectory(at: depsRoot, withIntermediateDirectories: true)
        let tmpZip = depsRoot.appendingPathComponent("\(pin.identity)-\(pin.tag).zip")
        try data.write(to: tmpZip)
        defer { try? fm.removeItem(at: tmpZip) }
        // One top-level directory is what a source archive from GitHub has; anything else is not one.
        let reader = try ZipReader(url: tmpZip)
        let tops = Set(reader.entries.map { $0.name.split(separator: "/").first.map(String.init) ?? "" })
        if tops.count != 1 || tops.first?.isEmpty == true {
            throw ResolveError.message("the archive for \(pin.identity) has \(tops.count) top-level entries, not one")
        }
        let tmpDir = depsRoot.appendingPathComponent("tmp-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let summary = try reader.extract(to: tmpDir, limits: .sourceArchive)
        let inner = tmpDir.appendingPathComponent(tops.first!, isDirectory: true)
        guard fm.fileExists(atPath: inner.appendingPathComponent("Package.swift").path) else {
            try? fm.removeItem(at: tmpDir)
            throw ResolveError.message("the archive for \(pin.identity) has no Package.swift at its root")
        }
        try? fm.removeItem(at: dest)
        try fm.moveItem(at: inner, to: dest)
        try? fm.removeItem(at: tmpDir)
        log("dep: \(pin.identity) fetched \(summary.files) file(s), \(summary.bytes) bytes")
        // A package can carry git submodules; they are part of its sources even though a source archive never
        // includes them.
        do {
            try Submodules.materialize(dir: dest, owner: owner, repo: repo, ref: pin.sha, log: log)
        } catch {
            throw ResolveError.message("\(pin.identity): \(error.localizedDescription)")
        }
        return dest
    }

    // MARK: - pins

    private static func lockURL(projectRoot: URL) -> URL {
        let h = projectRoot.path.utf8.reduce(UInt64(1469598103934665603)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        return depsRoot.appendingPathComponent("lock-\(String(h, radix: 16)).json")
    }

    private static func checkPins(projectRoot: URL, graph: Graph, log: (String) -> Void) throws {
        let fm = FileManager.default
        let url = lockURL(projectRoot: projectRoot)
        var previous: [String: Pin] = [:]
        if let d = try? Data(contentsOf: url),
           let list = try? JSONDecoder().decode([Pin].self, from: d) {
            for p in list { previous[p.identity.lowercased()] = p }
        }
        for pin in graph.pins {
            if let old = previous[pin.identity.lowercased()], old.sha != pin.sha {
                throw ResolveError.message("\(pin.identity) resolved to a different commit than last time: \(old.tag) (\(String(old.sha.prefix(12)))) became \(pin.tag) (\(String(pin.sha.prefix(12)))). Refusing to build; nothing was written.")
            }
        }
        try? fm.createDirectory(at: depsRoot, withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(graph.pins) { try? d.write(to: url) }
        log("deps: pins recorded for \(graph.pins.count) package(s)")
    }
}
