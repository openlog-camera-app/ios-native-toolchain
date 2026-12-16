import Foundation

/// Stage 0 of package-dependency support: read a project's Package.swift and report the remote dependencies
/// it declares, with whatever the project's Package.resolved pins them to. Nothing is fetched, resolved over
/// the network or built here.
///
/// The manifest is a Swift program, and this does not run it. It is tokenised and the `.package(...)` calls
/// are read as text. A declaration this cannot read statically (a url held in a variable, a helper function
/// returning dependencies) is named with its line rather than skipped, because a silently empty dependency
/// list is the failure this whole toolchain has spent a day removing.
enum PackageManifest {
    struct Dependency {
        var line: Int
        var url: String?
        var path: String?
        var requirement: String
        var identity: String?
    }

    private enum Tok {
        case ident(String, Int)
        case str(String, Int, Bool)   // text, line, contains interpolation
        case num(String, Int)
        case punct(Character, Int)
        case op(String, Int)

        var line: Int {
            switch self {
            case .ident(_, let l), .str(_, let l, _), .num(_, let l), .punct(_, let l), .op(_, let l): return l
            }
        }
        var isOpen: Bool { if case .punct(let c, _) = self { return c == "(" || c == "[" || c == "{" }; return false }
        var isClose: Bool { if case .punct(let c, _) = self { return c == ")" || c == "]" || c == "}" }; return false }
        var isComma: Bool { if case .punct(let c, _) = self { return c == "," }; return false }
        var text: String {
            switch self {
            case .ident(let s, _), .str(let s, _, _), .num(let s, _), .op(let s, _): return s
            case .punct(let c, _): return String(c)
            }
        }
        var isString: Bool { if case .str = self { return true }; return false }
        /// The string's value, or nil for an interpolated one: `"\(name)"` is not a path the builder can read.
        var strValue: String? { if case .str(let s, _, let interpolated) = self, !interpolated { return s }; return nil }
        var isIdent: Bool { if case .ident = self { return true }; return false }
    }

    struct Scan {
        var dependencies: [Dependency] = []
        var problems: [(line: Int, reason: String)] = []
        var unsupported: [(name: String, line: Int)] = []
        /// Runtime environment conditionals this build decided, one line each, so the log shows the choice.
        var branchDecisions: [String] = []
        var remoteCount: Int { dependencies.filter { $0.url != nil }.count }
        var localCount: Int { dependencies.filter { $0.path != nil }.count }
    }

    /// Reads a manifest from text. Nothing is executed: `.package(...)` calls are parsed as arguments.
    static func scan(text: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> Scan {
        var deps: [Dependency] = []
        var problems: [(Int, String)] = []
        // A manifest can pick its dependency set at runtime from the environment (swift-crypto does). Reading both
        // branches would resolve a package that is not there, and the condition is not ambiguous: the variable is
        // either in this build's environment or it is not. Select the branch that runs; report only what cannot be
        // decided. Nothing is executed either way: this edits the text before it is read as tokens.
        var text = text
        var branchDecisions: [String] = []
        if text.contains("ProcessInfo.processInfo.environment") {
            let branch = ManifestBranches.select(text, environment: environment)
            text = branch.text
            branchDecisions = branch.decided
            for u in branch.undecided {
                problems.append((1, "this manifest chooses its dependencies at runtime from an environment variable and this build cannot decide which branch runs (\(u)); a dependency set chosen at build time has to be declared unconditionally"))
            }
        }
        let toks = activeTokens(tokenize(text)).tokens
        var unsupported: [(String, Int)] = []
        var i = 0
        while i < toks.count {
            if case .punct(".", _) = toks[i], i + 2 < toks.count, toks[i + 1].isIdent, toks[i + 2].text == "(" {
                let name = toks[i + 1].text
                // A package-level binaryTarget is downloaded, checksum-verified, unpacked and linked by
                // PackageBuilder/BinaryTargets, so it is not an unsupported construct. The others are: nothing in
                // this builder reads a system library's module map, runs a plugin, or expands a macro.
                if name == "systemLibrary" || name == "plugin" || name == "macro" {
                    unsupported.append((name, toks[i].line))
                }
                if name == "package" {
                    var depth = 0
                    var j = i + 2
                    var inner: [Tok] = []
                    while j < toks.count {
                        if toks[j].isOpen { depth += 1 }
                        else if toks[j].isClose {
                            depth -= 1
                            if depth == 0 { break }
                        }
                        if depth >= 1 && j > i + 2 { inner.append(toks[j]) }
                        j += 1
                    }
                    let parsed = parseArguments(splitArguments(inner))
                    if let why = parsed.problem {
                        problems.append((toks[i].line, why))
                    } else {
                        deps.append(Dependency(line: toks[i].line, url: parsed.url, path: parsed.path,
                                               requirement: parsed.requirement ?? "(none)", identity: identity(of: parsed.url)))
                    }
                    i = j + 1
                    continue
                }
            }
            i += 1
        }
        var scan = Scan()
        scan.dependencies = deps
        scan.problems = problems.map { (line: $0.0, reason: $0.1) }
        scan.unsupported = unsupported.map { (name: $0.0, line: $0.1) }
        scan.branchDecisions = branchDecisions
        return scan
    }

    // MARK: - targets and products

    /// One entry of a target's `resources:` list: `.process("X")` or `.copy("X")`. SwiftPM applies platform
    /// rules to `process` (compile asset catalogs and storyboards); this builder cannot, so it treats the two
    /// rules as "flatten into the bundle root" and "keep the directory as it is" and names what it skips.
    struct ResourceRule {
        var rule: String
        var path: String
    }

    struct TargetInfo {
        var name: String
        var kind: String
        var line: Int
        var path: String?
        /// binaryTarget only: where the prebuilt .xcframework comes from and what it must hash to.
        var url: String?
        var checksum: String?
        /// False when the url is built from a constant, interpolation or concatenation. This parser reads text,
        /// it does not evaluate Swift, so such a target is reported rather than guessed at.
        var urlIsLiteral = true
        var sources: [String] = []
        var resources: [ResourceRule] = []
        /// Target names in the same package, or "product:NAME" for a product of another package.
        var deps: [String] = []
        /// Paths the manifest tells SwiftPM to leave out of this target, relative to the target's path.
        var excludes: [String] = []
        /// `cSettings` defines, as `-D` flags: a C target is not the same target without them.
        var cDefines: [String] = []
    }

    struct TargetScan {
        var targets: [TargetInfo] = []
        var products: [String: [String]] = [:]
        /// Products that can be imported by another package. A package whose products are all plugins
        /// contributes nothing to a build, however many helper targets it declares internally: that is the
        /// shape of a doc plugin, and it is why this is recorded separately from the targets.
        var linkableProducts: [String] = []
        var pluginProducts: [String] = []
        /// `cxxLanguageStandard: .cxx17` and friends, as the flag clang wants.
        var cxxStandard: String?
    }

    /// Reads the `products:` and `targets:` declarations. Same rule as the dependency scan: text only, and
    /// anything unreadable is reported rather than guessed at.
    /// Which `.kind(` occurrences are target declarations rather than dependency references.
    ///
    /// `.target(name: "OpenSSL")` means two different things: a declaration when it sits in the package's
    /// `targets:` array, and a dependency when it sits in another target's `dependencies:` list. swift-crypto
    /// declares the same five C targets twice for exactly this reason, and a text scan that does not tell them
    /// apart builds each one twice. A declaration is therefore: anything inside the `Package(` call, plus anything
    /// in a top-level `[Target]` array that the `targets:` or `products:` expression appends
    /// (`targets: [...] + openSSLBinaryTargets`), which is how a Darwin-only binary target is usually added.
    private static func declarationIndices(_ toks: [Tok], kinds: Set<String>) -> Set<Int> {
        var out = Set<Int>()
        func isDeclaration(_ i: Int) -> Bool {
            guard i + 2 < toks.count, case .punct(".", _) = toks[i], toks[i + 1].isIdent, toks[i + 2].text == "(" else {
                return false
            }
            return kinds.contains(toks[i + 1].text)
        }
        // The Package( call, if this manifest has one.
        var open = -1
        var close = -1
        for i in 0..<toks.count where toks[i].isIdent && toks[i].text == "Package" {
            var j = i + 1
            while j < toks.count && toks[j].text == " " { j += 1 }
            guard j < toks.count, toks[j].text == "(" else { continue }
            var depth = 0
            var k = j
            while k < toks.count {
                if toks[k].isOpen { depth += 1 }
                else if toks[k].isClose {
                    depth -= 1
                    if depth == 0 { open = j; close = k; break }
                }
                k += 1
            }
            if open >= 0 { break }
        }
        guard open >= 0 else {
            // A manifest that assigns `package.targets = [...]` instead of building it in one call: read every
            // declaration, which is what this scanner did before it could tell the two apart.
            for i in 0..<toks.count where isDeclaration(i) { out.insert(i) }
            return out
        }
        for i in open...close where isDeclaration(i) { out.insert(i) }
        // Names the targets:/products: expressions append, so their declarations count too.
        var referenced = Set<String>()
        for i in open...close where toks[i].isIdent && (toks[i].text == "targets" || toks[i].text == "products") {
            var j = i + 1
            guard j < toks.count, toks[j].text == ":" else { continue }
            j += 1
            var depth = 0
            while j <= close {
                let t = toks[j]
                if t.isOpen { depth += 1 }
                else if t.isClose {
                    if depth == 0 { break }
                    depth -= 1
                } else if t.isComma && depth == 0 {
                    break
                } else if t.isIdent && depth == 0 {
                    referenced.insert(t.text)
                }
                j += 1
            }
        }
        for name in referenced {
            // `let name: [Target] = [ ... ]`, at the top level of the manifest.
            var i = 0
            while i + 3 < toks.count {
                if toks[i].isIdent, toks[i].text == "let", toks[i + 1].isIdent, toks[i + 1].text == name {
                    // Past the type annotation: `let name: [Target] = [ ... ]` starts at the bracket after "=".
                    var j = i + 2
                    while j < toks.count && toks[j].text != "=" { j += 1 }
                    j += 1
                    while j < toks.count && toks[j].text != "[" { j += 1 }
                    guard j < toks.count, toks[j].text == "[" else { i += 1; continue }
                    var depth = 0
                    var k = j
                    while k < toks.count {
                        if toks[k].isOpen { depth += 1 }
                        else if toks[k].isClose {
                            depth -= 1
                            if depth == 0 { break }
                        }
                        if isDeclaration(k) { out.insert(k) }
                        k += 1
                    }
                    break
                }
                i += 1
            }
        }
        return out
    }

    static func scanTargets(text: String) -> TargetScan {
        // The same `#if` filter the dependency scan uses. Without it a manifest that declares its targets twice
        // under `#if canImport(Darwin)` / `#else` (swift-crypto does, ZIPFoundation does for Compression) comes
        // back with two targets of the same name, and the second one carries dependencies for a platform this
        // build is not on. Keeping the Darwin branch matches what a Mac reads.
        let toks = activeTokens(tokenize(text)).tokens
        var out = TargetScan()
        // cxxLanguageStandard: .cxx17, at package level. Read before the targets so every C++ target gets it.
        for (idx, t) in toks.enumerated() where t.isIdent && t.text == "cxxLanguageStandard" {
            var j = idx + 1
            while j < toks.count && toks[j].text == ":" { j += 1 }
            if j < toks.count, toks[j].text == "." { j += 1 }
            if j < toks.count, toks[j].isIdent {
                switch toks[j].text {
                case "cxx11", "gnuPlusPlus11": out.cxxStandard = "c++11"
                case "cxx14", "gnuPlusPlus14": out.cxxStandard = "c++14"
                case "cxx17", "gnuPlusPlus17": out.cxxStandard = "c++17"
                case "cxx20", "gnuPlusPlus20": out.cxxStandard = "c++20"
                case "cxx1z", "gnuPlusPlus1z": out.cxxStandard = "c++1z"
                default: break
                }
            }
        }
        let known: Set<String> = ["library", "executable", "target", "executableTarget", "testTarget", "binaryTarget", "plugin", "systemLibrary", "macro"]
        let declarations = declarationIndices(toks, kinds: known)
        var i = 0
        while i < toks.count {
            guard case .punct(".", _) = toks[i], i + 2 < toks.count, toks[i + 1].isIdent, toks[i + 2].text == "(" else {
                i += 1
                continue
            }
            let kind = toks[i + 1].text
            // `.target(name:)` in another target's dependencies is a reference to a target, not a declaration of
            // one. Reading it as a declaration builds the same sources twice.
            guard known.contains(kind), declarations.contains(i) else { i += 1; continue }
            var depth = 0
            var j = i + 2
            var inner: [Tok] = []
            while j < toks.count {
                if toks[j].isOpen { depth += 1 }
                else if toks[j].isClose {
                    depth -= 1
                    if depth == 0 { break }
                }
                if depth >= 1 && j > i + 2 { inner.append(toks[j]) }
                j += 1
            }
            let args = splitArguments(inner)
            func label(_ want: String) -> [Tok]? {
                for a in args where a.count >= 2 && a[0].isIdent && a[1].text == ":" {
                    if a[0].text == want { return Array(a.dropFirst(2)) }
                }
                return nil
            }
            let name = label("name").flatMap { singleString($0) } ?? "(unnamed)"
            // A product and a target of the same kind read almost the same: `.plugin(name:targets:)` is a
            // product, `.plugin(name:capability:dependencies:)` is a target. The product is the one that names
            // other targets, so that is the test. Without it a package's plugin targets were counted as
            // products and every name appeared twice in the log.
            let targetNames = label("targets")
            let isProduct = targetNames != nil && ["library", "executable", "plugin", "macro"].contains(kind)
            if isProduct {
                out.products[name] = targetNames.map { arrayStrings($0) } ?? []
                if kind == "plugin" {
                    if !out.pluginProducts.contains(name) { out.pluginProducts.append(name) }
                } else if kind != "macro" {
                    if !out.linkableProducts.contains(name) { out.linkableProducts.append(name) }
                }
            } else {
                var t = TargetInfo(name: name, kind: kind, line: toks[i].line)
                t.path = label("path").flatMap { singleString($0) }
                t.sources = label("sources").map { arrayStrings($0) } ?? []
                t.resources = label("resources").map { resourceRules($0) } ?? []
                t.deps = label("dependencies").map { dependencyNames($0, all: toks) } ?? []
                t.excludes = label("exclude").map { arrayStrings($0) } ?? []
                if let settings = label("cSettings") {
                    // .define("NAME") and .define("NAME", to: "1"); anything conditional is left to the platform
                    // check SwiftPM would do, which this builder does not evaluate.
                    var i = 0
                    while i + 2 < settings.count {
                        if settings[i].text == ".", settings[i + 1].isIdent, settings[i + 1].text == "define",
                           settings[i + 2].text == "(" || settings[i + 2].isOpen {
                            var j = i + 3
                            var found: String?
                            if j < settings.count, settings[j].isString { found = settings[j].text }
                            if let f = found, !t.cDefines.contains(f) { t.cDefines.append(f) }
                        }
                        i += 1
                    }
                }
                if kind == "binaryTarget" {
                    if let u = label("url") {
                        t.url = singleString(u)
                        t.urlIsLiteral = t.url != nil
                    }
                    t.checksum = label("checksum").flatMap { singleString($0) }
                }
                out.targets.append(t)
            }
            i = j + 1
        }
        return out
    }

    /// `.process("Resources")`, `.copy("x.bin")`, or a bare "file.txt" (an older manifest spelling). The rule
    /// tokenizes as `. process ( "Resources" )`, so the rule is the identifier and the path is the first string in
    /// the element; a bare string is `process`.
    private static func resourceRules(_ toks: [Tok]) -> [ResourceRule] {
        var out: [ResourceRule] = []
        for el in arrayElements(toks) {
            if let s = singleString(el) { out.append(ResourceRule(rule: "process", path: s)); continue }
            var e = el
            if e.first?.text == "." { e.removeFirst() }
            guard let rule = e.first, rule.isIdent, let path = e.first(where: { $0.strValue != nil })?.strValue
            else { continue }
            out.append(ResourceRule(rule: rule.text, path: path))
        }
        return out
    }

    private static func singleString(_ toks: [Tok]) -> String? {
        let t = toks.filter { $0.text != ":" }
        if t.count == 1, case .str(let v, _, let interpolated) = t[0], !interpolated { return v }
        return nil
    }

    /// Elements of a `[...]` argument, split at top-level commas.
    private static func arrayElements(_ toks: [Tok]) -> [[Tok]] {
        var t = toks
        if t.first?.text == "[" { t.removeFirst() }
        if t.last?.text == "]" { t.removeLast() }
        var out: [[Tok]] = []
        var cur: [Tok] = []
        var depth = 0
        for tok in t {
            if tok.isOpen { depth += 1 }
            else if tok.isClose { depth -= 1 }
            if depth == 0 && tok.isComma { out.append(cur); cur = []; continue }
            cur.append(tok)
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    private static func arrayStrings(_ toks: [Tok]) -> [String] {
        arrayElements(toks).compactMap { singleString($0) }
    }

    /// A dependencies array: plain names, `.target(name:)`, `.byName(name:)`, `.product(name:package:)`.
    private static func dependencyNames(_ toks: [Tok]) -> [String] {
        var out: [String] = []
        for el in arrayElements(toks) {
            if let s = singleString(el) { out.append(s); continue }
            var e = el
            if e.first?.text == "." { e.removeFirst() }
            guard let kind = e.first, kind.isIdent else { continue }
            let isProduct = kind.text == "product"
            var name: String?
            var k = 1
            while k < e.count {
                if e[k].isIdent, k + 1 < e.count, e[k].text == "name", e[k + 1].text == ":", k + 2 < e.count {
                    name = e[k + 2].text
                    break
                }
                k += 1
            }
            if let n = name { out.append(isProduct ? "product:" + n : n) }
        }
        return out
    }

    /// The tokens of a top-level `let NAME ... = [ ... ]` array, without the brackets.
    private static func topLevelArray(named name: String, in toks: [Tok]) -> [Tok]? {
        var i = 0
        while i + 2 < toks.count {
            if toks[i].isIdent, toks[i].text == "let" || toks[i].text == "var",
               toks[i + 1].isIdent, toks[i + 1].text == name {
                var j = i + 2
                while j < toks.count && toks[j].text != "=" { j += 1 }
                j += 1
                while j < toks.count && toks[j].text != "[" { j += 1 }
                guard j < toks.count else { return nil }
                var depth = 0
                var inner: [Tok] = []
                var k = j
                while k < toks.count {
                    if toks[k].isOpen { depth += 1 }
                    else if toks[k].isClose {
                        depth -= 1
                        if depth == 0 { break }
                    }
                    if depth >= 1 && k > j { inner.append(toks[k]) }
                    k += 1
                }
                return inner
            }
            i += 1
        }
        return nil
    }

    /// A `dependencies:` value, following the arrays a manifest holds them in: AnisetteKit writes
    /// `dependencies: unicornCoreDependencies`, and reading only the literal would lose the dependency on its
    /// Unicorn binary entirely.
    private static func dependencyNames(_ toks: [Tok], all: [Tok]) -> [String] {
        // `["A"] + extra`: each side of the plus is read on its own.
        var parts: [[Tok]] = []
        var current: [Tok] = []
        var splitDepth = 0
        for t in toks {
            if t.isOpen { splitDepth += 1 }
            else if t.isClose { splitDepth -= 1 }
            if splitDepth == 0 && t.text == "+" {
                parts.append(current)
                current = []
                continue
            }
            current.append(t)
        }
        parts.append(current)
        if parts.count > 1 {
            var names: [String] = []
            for part in parts {
                for n in dependencyNames(part, all: all) where !names.contains(n) { names.append(n) }
            }
            return names
        }
        var names = dependencyNames(toks)
        // Names used at the top level of the expression: `unicornCoreDependencies`, or `["A"] + extra`.
        var depth = 0
        for t in toks {
            if t.isOpen { depth += 1; continue }
            if t.isClose { depth -= 1; continue }
            guard depth == 0, t.isIdent else { continue }
            if t.text == "product" || t.text == "target" || t.text == "name" || t.text == "condition" { continue }
            guard let arr = topLevelArray(named: t.text, in: all) else { continue }
            for n in dependencyNames(arr) where !names.contains(n) { names.append(n) }
        }
        return names
    }

    // MARK: - entry point

    static func report(projectRoot: URL, log: (String) -> Void) {
        guard let text = manifestText(projectRoot: projectRoot) else {
            log("deps: no readable Package.swift in this project")
            return
        }
        let scan = PackageManifest.scan(text: text)
        let deps = scan.dependencies
        let problems = scan.problems
        let unsupported = scan.unsupported
        let remote = scan.remoteCount
        let local = scan.localCount
        log("deps: Package.swift declares \(remote) remote package(s), \(local) local, \(problems.count) unreadable declaration(s)")
        for n in scan.branchDecisions { log("deps: " + n) }
        for n in PackageManifest.conditionalNotes(text: text) { log("deps: " + n) }
        let pins = readResolved(projectRoot: projectRoot, log: log)
        for d in deps {
            let pinned = d.identity.flatMap { pins[$0.lowercased()] }
            var resolved = "unpinned"
            if let p = pinned {
                if let v = p.version { resolved = v }
                else if let b = p.branch { resolved = "branch " + b }
                else if let r = p.revision { resolved = String(r.prefix(12)) }
            }
            log("dep: \(d.identity ?? d.path ?? "?") \(d.url ?? "local path") requirement=\(d.requirement) resolved=\(resolved) (manifest line \(d.line))")
        }
        for p in problems {
            log("deps: CANNOT READ the dependency declaration at Package.swift:\(p.line): \(p.reason)")
        }
        for (name, line) in unsupported {
            log("deps: unsupported: \(name) at Package.swift:\(line) (not supported by this builder)")
        }
        if !problems.isEmpty {
            log("deps: \(problems.count) declaration(s) above could not be read; a dependency held in a variable or built by a helper function cannot be resolved without running the manifest, which this builder never does")
        }
    }

    /// The manifest's text, or nil when there is none. Read only; never evaluated.
    static func manifestText(projectRoot: URL) -> String? {
        let manifest = projectRoot.appendingPathComponent("Package.swift")
        guard FileManager.default.fileExists(atPath: manifest.path) else { return nil }
        return try? String(contentsOf: manifest, encoding: .utf8)
    }

    private static func identity(of url: String?) -> String? {
        guard var u = url else { return nil }
        while u.hasSuffix("/") { u.removeLast() }
        var name = u.split(separator: "/").last.map(String.init) ?? u
        if name.hasSuffix(".git") { name.removeLast(4) }
        return name.isEmpty ? nil : name
    }

    // MARK: - Package.resolved

    private struct Pin {
        var version: String?
        var revision: String?
        var branch: String?
    }

    private static func readResolved(projectRoot: URL, log: (String) -> Void) -> [String: Pin] {
        var candidates = [projectRoot.appendingPathComponent("Package.resolved")]
        if let items = try? FileManager.default.contentsOfDirectory(at: projectRoot, includingPropertiesForKeys: nil) {
            for u in items where u.pathExtension == "xcodeproj" {
                candidates.append(u.appendingPathComponent("project.xcworkspace/xcshareddata/swiftpm/Package.resolved"))
            }
        }
        for c in candidates where FileManager.default.fileExists(atPath: c.path) {
            guard let d = try? Data(contentsOf: c),
                  let root = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
                log("deps: Package.resolved at \(c.path) could not be parsed")
                continue
            }
            var pins: [[String: Any]] = []
            if let direct = root["pins"] as? [[String: Any]] { pins = direct }
            else if let obj = root["object"] as? [String: Any], let nested = obj["pins"] as? [[String: Any]] { pins = nested }
            var out: [String: Pin] = [:]
            for p in pins {
                let ident = ((p["identity"] as? String) ?? (p["package"] as? String) ?? "").lowercased()
                if ident.isEmpty { continue }
                let st = (p["state"] as? [String: Any]) ?? [:]
                out[ident] = Pin(version: st["version"] as? String,
                                 revision: st["revision"] as? String,
                                 branch: st["branch"] as? String)
            }
            log("deps: Package.resolved: \(out.count) pin(s) from \(c.lastPathComponent)")
            return out
        }
        log("deps: no Package.resolved, so nothing is pinned yet")
        return [:]
    }

    // MARK: - tokeniser

    private static func tokenize(_ text: String) -> [Tok] {
        let ch = Array(text)
        var toks: [Tok] = []
        var i = 0
        var line = 1
        let n = ch.count
        func matches(_ s: String, _ at: Int) -> Bool {
            let a = Array(s)
            if at + a.count > n { return false }
            for k in 0..<a.count where ch[at + k] != a[k] { return false }
            return true
        }
        while i < n {
            let c = ch[i]
            if c == "\n" { line += 1; i += 1; continue }
            if c == " " || c == "\t" || c == "\r" { i += 1; continue }
            if c == "/", i + 1 < n, ch[i + 1] == "/" {
                while i < n && ch[i] != "\n" { i += 1 }
                continue
            }
            if c == "/", i + 1 < n, ch[i + 1] == "*" {
                var depth = 1
                i += 2
                while i < n && depth > 0 {
                    if matches("/*", i) { depth += 1; i += 2 }
                    else if matches("*/", i) { depth -= 1; i += 2 }
                    else { if ch[i] == "\n" { line += 1 }; i += 1 }
                }
                continue
            }
            if matches("\"\"\"", i) {
                let startLine = line
                var j = i + 3
                var buf = ""
                var interpolated = false
                while j < n && !matches("\"\"\"", j) {
                    if ch[j] == "\n" { line += 1 }
                    if ch[j] == "\\", j + 1 < n, ch[j + 1] == "(" { interpolated = true }
                    buf.append(ch[j]); j += 1
                }
                toks.append(.str(buf, startLine, interpolated))
                i = j + 3
                continue
            }
            if c == "\"" {
                let startLine = line
                var j = i + 1
                var buf = ""
                var interpolated = false
                while j < n {
                    if ch[j] == "\\", j + 1 < n {
                        // An interpolation is not a value this parser can know: mark it rather than dropping the
                        // backslash and reporting the pieces as a literal.
                        if ch[j + 1] == "(" { interpolated = true }
                        buf.append(ch[j + 1]); j += 2; continue
                    }
                    if ch[j] == "\"" { break }
                    if ch[j] == "\n" { line += 1 }
                    buf.append(ch[j]); j += 1
                }
                toks.append(.str(buf, startLine, interpolated))
                i = j + 1
                continue
            }
            if c.isLetter || c == "_" {
                let start = i
                while i < n && (ch[i].isLetter || ch[i].isNumber || ch[i] == "_") { i += 1 }
                toks.append(.ident(String(ch[start..<i]), line))
                continue
            }
            if c.isNumber {
                let start = i
                while i < n && (ch[i].isNumber || ch[i] == ".") { i += 1 }
                toks.append(.num(String(ch[start..<i]), line))
                continue
            }
            if matches("..<", i) { toks.append(.op("..<", line)); i += 3; continue }
            toks.append(.punct(c, line))
            i += 1
        }
        return toks
    }

    // MARK: - argument parsing

    /// Drops the parts of a manifest that a conditional-compilation block rules out for this build, and reports
    /// the blocks it could not decide.
    ///
    /// SwiftPM compiles a manifest and runs it, so `#if os(Linux)` is simply false there. This builder reads the
    /// manifest as text and cannot run it, and without this a Linux-only dependency was resolved into an iOS
    /// graph. Only conditions that are certainly false here are dropped: `os(Linux)`, `os(Windows)`,
    /// `os(Android)`, `os(WASI)` and the BSDs. Apple platforms other than iOS, and anything else such as
    /// `canImport(Darwin)`, are kept and reported, because dropping a dependency we cannot reason about would be
    /// worse than carrying one too many.
    private static func activeTokens(_ toks: [Tok]) -> (tokens: [Tok], notes: [String]) {
        struct Level { var enclosingActive: Bool; var thisActive: Bool; var taken: Bool }
        var stack: [Level] = []
        var out: [Tok] = []
        var notes: [String] = []
        var i = 0

        func active() -> Bool { stack.allSatisfy { $0.enclosingActive && $0.thisActive } }
        /// nil means "this builder cannot decide"; false means certainly false here.
        func verdict(_ cond: [Tok]) -> Bool? {
            let text = cond.map { $0.text }.joined()
            let nonApple = ["Linux", "Windows", "Android", "WASI", "FreeBSD", "OpenBSD", "NetBSD", "DragonFly", "Haiku"]
            if text.contains("!os(") { return nil }
            if text.hasPrefix("os("), text.hasSuffix(")") {
                let inner = String(text.dropFirst(3).dropLast())
                if nonApple.contains(inner) { return false }
                return nil
            }
            if nonApple.contains(where: { text.contains("os(\($0))") }) { return false }
            return nil
        }

        while i < toks.count {
            let t = toks[i]
            if case .punct(let c, _) = t, c == "#", i + 1 < toks.count, toks[i + 1].isIdent {
                let word = toks[i + 1].text
                if ["if", "elseif", "else", "endif"].contains(word) {
                    let line = toks[i].line
                    var j = i + 2
                    var cond: [Tok] = []
                    while j < toks.count && toks[j].line == line { cond.append(toks[j]); j += 1 }
                    let condition = cond.map { $0.text }.joined()
                    switch word {
                    case "if":
                        let enclosing = active()
                        let v = verdict(cond)
                        let thisActive = v ?? true
                        if v == nil, enclosing {
                            notes.append("line \(line): kept the declarations inside #if \(condition), which this builder cannot evaluate")
                        }
                        stack.append(Level(enclosingActive: enclosing, thisActive: thisActive, taken: thisActive))
                    case "elseif":
                        if var top = stack.popLast() {
                            let v = verdict(cond)
                            let thisActive = top.taken ? false : (v ?? true)
                            if v == nil, top.enclosingActive, !top.taken {
                                notes.append("line \(line): kept the declarations inside #elseif \(condition), which this builder cannot evaluate")
                            }
                            top.thisActive = thisActive
                            top.taken = top.taken || thisActive
                            stack.append(top)
                        }
                    case "else":
                        if var top = stack.popLast() {
                            top.thisActive = !top.taken
                            top.taken = true
                            stack.append(top)
                        }
                    default:
                        if !stack.isEmpty { stack.removeLast() }
                    }
                    i = j
                    continue
                }
            }
            if active() { out.append(t) }
            i += 1
        }
        return (out, notes)
    }

    /// Conditions this builder could not evaluate, for the log. Kept separate from `scan` because the resolver
    /// does not need them, but a person reading a device log does.
    static func conditionalNotes(text: String) -> [String] {
        activeTokens(tokenize(text)).notes
    }

    private static func splitArguments(_ toks: [Tok]) -> [[Tok]] {
        var args: [[Tok]] = []
        var cur: [Tok] = []
        var depth = 0
        for t in toks {
            if t.isOpen { depth += 1 }
            else if t.isClose { depth -= 1 }
            if depth == 0 && t.isComma { args.append(cur); cur = []; continue }
            cur.append(t)
        }
        if !cur.isEmpty { args.append(cur) }
        return args
    }

    private struct Parsed {
        var url: String?
        var path: String?
        var requirement: String?
        var problem: String?
    }

    private static func parseArguments(_ args: [[Tok]]) -> Parsed {
        var out = Parsed()
        let requirementLabels: Set<String> = ["from", "exact", "branch", "revision"]
        for arg in args where !arg.isEmpty {
            var label: String?
            var rest = arg
            if arg.count >= 2, arg[0].isIdent, arg[1].text == ":" {
                label = arg[0].text
                rest = Array(arg.dropFirst(2))
            }
            if label == "url" {
                if rest.count == 1, rest[0].isString { out.url = rest[0].text }
                else { out.problem = "the url is not a string literal (" + rest.map { $0.text }.joined(separator: " ") + ")"; return out }
                continue
            }
            if label == "path" {
                if rest.count == 1, rest[0].isString { out.path = rest[0].text }
                else { out.problem = "the path is not a string literal"; return out }
                continue
            }
            if label == "name" { continue }
            if let l = label, requirementLabels.contains(l) {
                if rest.count == 1, rest[0].isString { out.requirement = l + " " + rest[0].text }
                else { out.problem = "the \(l) requirement is not a string literal"; return out }
                continue
            }
            // an unlabelled requirement
            if rest.count == 1, rest[0].isString { out.requirement = "from " + rest[0].text; continue }
            if rest.count == 3, rest[0].isString, case .op(let op, _) = rest[1], op == "..<", rest[2].isString {
                out.requirement = "range " + rest[0].text + "..<" + rest[2].text
                continue
            }
            if rest.count >= 2, rest[0].text == ".", rest[1].isIdent {
                let kind = rest[1].text
                let inner = rest.dropFirst(2).filter { t in
                    if t.text == "(" || t.text == ")" || t.text == ":" { return false }
                    if t.isIdent && t.text == "from" { return false }
                    return true
                }
                if inner.count == 1, inner[0].isString,
                   ["upToNextMajor", "upToNextMinor", "exact", "branch", "revision"].contains(kind) {
                    out.requirement = kind + " " + inner[0].text
                    continue
                }
                out.problem = "unsupported requirement form ." + kind
                return out
            }
            out.problem = "unreadable argument: " + rest.map { $0.text }.joined(separator: " ")
            return out
        }
        if out.url == nil && out.path == nil {
            out.problem = "no url and no path in the declaration"
        }
        return out
    }
}
