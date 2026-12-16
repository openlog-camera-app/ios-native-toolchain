import Foundation

/// Pure-Foundation project analysis: Xcode .xcodeproj (pbxproj), Package.swift (basic), or fallback scan.
struct ProjectPlan {
    var name = "App"
    /// Empty means "derive one". The old default was the builder's own identifier, so a project with no
    /// bundle ID produced an app that could replace NativeIPA itself.
    var bundleID = ""

    /// Xcode's rfc1034identifier: alphanumerics, hyphens and dots only. "My App" is not a bundle ID.
    static func rfc1034(_ s: String) -> String {
        let ok = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-.")
        let mapped = String(s.map { ok.contains($0) ? $0 : "-" })
        return mapped.isEmpty ? "App" : mapped
    }

    /// A bundle identifier this build can own: the project's if it is one, otherwise one derived from the
    /// name inside a namespace the builder itself never uses.
    static func resolveBundleID(_ id: String, name: String) -> String {
        let t = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let valid = !t.isEmpty && t.contains(".") && t.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }
        return valid ? t : "dev.nativeipa.built." + rfc1034(name)
    }
    var resolvedBundleID: String { ProjectPlan.resolveBundleID(bundleID, name: name) }

    /// Package dependencies read out of project.pbxproj, for a project that has no root Package.swift.
    var packageDependencies: [ProjectPackages.Entry] = []
    var minOS = "15.0"
    var root: URL
    var sources: [URL] = []        // .c .m .mm .cpp .cc
    var swiftSources: [URL] = []
    var resources: [URL] = []      // copied into the bundle (relative path kept by lastPathComponent)
    var storyboards: [URL] = []
    var xcassets: [URL] = []
    var infoPlist: URL?
    /// `CODE_SIGN_ENTITLEMENTS` for the app target. Entitlements are applied by a signer, not by this builder,
    /// so this is read to report what the app needs from the user's signing identity.
    var entitlements: URL?
    var frameworks: [String] = []
    /// Frameworks the project marked -weak_framework. Linking them strong turns an optional dependency
    /// into a hard one, which fails at launch on a device that does not have it.
    var weakFrameworks: [String] = []
    var headerDirs: [URL] = []
    var defines: [String] = []
    var prefixHeader: URL?
    var notes: [String] = []
    /// App extension targets: each is its own bundle inside the app's PlugIns/, with its own executable and
    /// Info.plist, so it is planned separately rather than merged into the app's sources.
    var extensions: [ExtensionPlan] = []
    var kind = "fallback"
    var arc: Bool? = nil            // nil = unknown
    var fileFlags: [String: [String]] = [:]
    var otherFlags: [String] = []
    var libs: [BuildUnit] = []      // static-library targets the app depends on (same or referenced projects)
    var ldFlags: [String] = []      // extra linker args from OTHER_LDFLAGS / linked dylibs
}

/// One compile unit (a static-library target). Objects are linked straight into the app (equivalent to -all_load).
struct BuildUnit {
    var name: String
    var sources: [URL] = []
    var fileFlags: [String: [String]] = [:]
    var defines: [String] = []
    var prefixHeader: URL?
    var arc: Bool? = nil
    var otherFlags: [String] = []
}

enum ProjectScanner {
    static let srcExt: Set<String> = ["c", "m", "mm", "cpp", "cc", "cxx"]

    /// Find project root inside an extracted dir: descend through single-directory wrappers (GitHub zips).
    static func findRoot(_ dir: URL) -> URL {
        let fm = FileManager.default
        var cur = dir
        for _ in 0..<4 {
            let items = (try? fm.contentsOfDirectory(at: cur, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
            let vis = items.filter { !$0.lastPathComponent.hasPrefix(".") && $0.lastPathComponent != "__MACOSX" }
            if vis.contains(where: { $0.pathExtension == "xcodeproj" || $0.lastPathComponent == "Package.swift" }) { return cur }
            let dirs = vis.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            if dirs.count == 1 && vis.count == 1 { cur = dirs[0] } else { break }
        }
        return cur
    }

    static func scan(_ dir: URL) -> ProjectPlan {
        let root = findRoot(dir)
        let fm = FileManager.default
        // find every .xcodeproj in the tree (shallowest first, never Pods.xcodeproj), first one with an app target wins
        var projs: [URL] = []
        if let en = fm.enumerator(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for case let u as URL in en {
                if u.pathExtension == "xcodeproj" {
                    en.skipDescendants()
                    if u.lastPathComponent != "Pods.xcodeproj" && !u.path.contains("/Pods/") && !u.path.contains("/Carthage/") { projs.append(u) }
                } else if u.pathComponents.count - root.pathComponents.count > 5 { en.skipDescendants() }
            }
        }
        projs.sort { $0.pathComponents.count < $1.pathComponents.count }
        for xp in projs {
            if let p = try? fromXcodeproj(xp, root: root) { return p }
        }
        var plan = fallback(root)
        if !projs.isEmpty { plan.notes.append("found \(projs.count) .xcodeproj but none with a usable app target: generic source scan used.") }
        if (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil))?.contains(where: { $0.lastPathComponent == "Package.swift" }) == true {
            plan.notes.append("Package.swift found: using source scan (SwiftPM manifests are not evaluated).")
        }
        return plan
    }

    static func walk(_ root: URL) -> [URL] {
        let fm = FileManager.default
        guard let en = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return [] }
        var out: [URL] = []
        for case let u as URL in en {
            let n = u.lastPathComponent
            if n == "Pods" || n == "build" || n == "DerivedData" || n == "Tests" || n.hasSuffix("Tests") || n == "__MACOSX" || n == ".build" {
                en.skipDescendants(); continue
            }
            if n.hasSuffix(".xcassets") || n.hasSuffix(".xcodeproj") || n.hasSuffix(".xcworkspace") || n.hasSuffix(".lproj") && false { out.append(u); en.skipDescendants(); continue }
            out.append(u)
        }
        return out
    }

    static func fallback(_ root: URL) -> ProjectPlan {
        var p = ProjectPlan(root: root)
        p.name = root.lastPathComponent
        var hdr = Set<String>()
        for u in walk(root) {
            let e = u.pathExtension.lowercased()
            if srcExt.contains(e) { p.sources.append(u); hdr.insert(u.deletingLastPathComponent().path) }
            else if e == "swift" && u.lastPathComponent != "Package.swift" { p.swiftSources.append(u) }
            else if e == "h" || e == "hpp" { hdr.insert(u.deletingLastPathComponent().path) }
            else if e == "storyboard" || e == "xib" { p.storyboards.append(u) }
            else if e == "xcassets" { p.xcassets.append(u) }
            else if u.lastPathComponent == "Info.plist" && p.infoPlist == nil { p.infoPlist = u }
            else if ["png", "jpg", "jpeg", "json", "plist", "strings", "mp3", "wav", "ttf", "otf", "html", "css", "js", "txt"].contains(e) && !u.path.contains(".xcassets") { p.resources.append(u) }
        }
        p.headerDirs = hdr.sorted().map { URL(fileURLWithPath: $0) } + [root]
        p.frameworks = ["Foundation", "UIKit", "CoreGraphics", "QuartzCore"]
        return p
    }

    // MARK: pbxproj

    final class PBX {
        let xp: URL; let objs: [String: [String: Any]]; let rootID: String; let proj: [String: Any]
        let projDir: URL; var parent: [String: String] = [:]
        init?(_ xp: URL) {
            guard let data = try? Data(contentsOf: xp.appendingPathComponent("project.pbxproj")),
                  let top = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any],
                  let o = top["objects"] as? [String: [String: Any]], let r = top["rootObject"] as? String, let p = o[r] else { return nil }
            self.xp = xp; objs = o; rootID = r; proj = p; projDir = xp.deletingLastPathComponent()
            for (id, ob) in o { if let ch = ob["children"] as? [String] { for c in ch { parent[c] = id } } }
        }
        var targets: [String] { (proj["targets"] as? [String]) ?? [] }
        func resolve(_ id: String) -> URL? {
            var comps: [String] = []
            var cur: String? = id
            var base = projDir
            while let c = cur, let oo = objs[c] {
                let tree = oo["sourceTree"] as? String ?? "<group>"
                let path = oo["path"] as? String
                if tree == "SOURCE_ROOT" { if let p = path { comps.insert(p, at: 0) }; base = projDir; break }
                if tree == "<absolute>" { if let p = path { return URL(fileURLWithPath: p) }; break }
                if tree == "BUILT_PRODUCTS_DIR" || tree == "SDKROOT" || tree == "DEVELOPER_DIR" { return nil }
                if let p = path { comps.insert(p, at: 0) }
                cur = parent[c]
                if cur == nil || objs[cur!]?["isa"] as? String == "PBXProject" { break }
            }
            var u = base
            for c in comps { u.appendPathComponent(c) }
            return u
        }
        /// The xcconfig assigned to the configuration we read, if any. Projects put the deployment target and
        /// the bundle identifier there as often as in buildSettings.
        func xcconfig(_ o: [String: Any]) -> [String: String] {
            guard let cl = o["buildConfigurationList"] as? String, let l = objs[cl], let cfgs = l["buildConfigurations"] as? [String] else { return [:] }
            let pick = cfgs.first { (objs[$0]?["name"] as? String) == "Release" } ?? cfgs.first
            guard let pick, let cfg = objs[pick] else { return [:] }
            // Two spellings: an object reference, and Xcode 16's anchor plus relative path (a group plus the file
            // inside it). SideStore uses the second, so reading only the first found no xcconfig at all and the
            // bundle identifier chain collapsed into a self-reference.
            if let ref = cfg["baseConfigurationReference"] as? String, let url = resolve(ref) {
                return ProjectScanner.parseXcconfig(url)
            }
            if let anchor = cfg["baseConfigurationReferenceAnchor"] as? String,
               let rel = cfg["baseConfigurationReferenceRelativePath"] as? String,
               let dir = resolve(anchor) {
                return ProjectScanner.parseXcconfig(dir.appendingPathComponent(rel))
            }
            return [:]
        }
        func configSettings(_ o: [String: Any]) -> [String: Any] {
            guard let cl = o["buildConfigurationList"] as? String, let l = objs[cl], let cfgs = l["buildConfigurations"] as? [String] else { return [:] }
            let pick = cfgs.first { (objs[$0]?["name"] as? String) == "Release" } ?? cfgs.first
            if let pick, let bs = objs[pick]?["buildSettings"] as? [String: Any] { return bs }
            return [:]
        }
    }

    /// Xcode expands build settings before the compiler ever sees them. This builder reads the project text and
    /// puts the values straight on the command line, so a project that writes
    /// $(RECOMMENDED_IPHONEOS_DEPLOYMENT_TARGET) used to reach swift-frontend as that literal string, and the
    /// frontend answered "unable to load standard library for target 'arm64-apple-ios$(...)'". Expand the
    /// settings we use, and never let a $() through.
    struct SettingExpander {
        var sdkVersion: String
        var value: (String) -> String?

        func expand(_ raw: String) -> String {
            var s = raw
            for _ in 0..<8 {
                let next = pass(s)
                if next == s { return s }
                s = next
            }
            return s
        }

        /// True when a string is a plain version, the only shape a deployment target may have.
        static func isVersion(_ s: String) -> Bool {
            let parts = s.split(separator: ".", omittingEmptySubsequences: false)
            guard (1...3).contains(parts.count) else { return false }
            return parts.allSatisfy { !$0.isEmpty && $0.allSatisfy { $0.isNumber } }
        }

        private func pass(_ s: String) -> String {
            var out = ""
            var i = s.startIndex
            while i < s.endIndex {
                if s[i] == "$", let tok = token(s, from: i) {
                    if let v = value(tok.name) {
                        out += tok.modifier == "rfc1034identifier" ? ProjectPlan.rfc1034(v) : v
                        i = tok.end
                        continue
                    }
                }
                out.append(s[i])
                i = s.index(after: i)
            }
            return out
        }

        /// Recognises $(NAME), $(NAME:modifier), ${NAME}, ${NAME:modifier} and bare $NAME.
        private func token(_ s: String, from start: String.Index) -> (name: String, modifier: String?, end: String.Index)? {
            var i = s.index(after: start)
            guard i < s.endIndex else { return nil }
            var closer: Character? = nil
            if s[i] == "(" { closer = ")"; i = s.index(after: i) } else if s[i] == "{" { closer = "}"; i = s.index(after: i) }
            let nameStart = i
            while i < s.endIndex {
                let c = s[i]
                if let cl = closer {
                    if c == cl {
                        let body = String(s[nameStart..<i])
                        i = s.index(after: i)
                        guard !body.isEmpty else { return nil }
                        if let colon = body.firstIndex(of: ":") {
                            return (String(body[..<colon]), String(body[body.index(after: colon)...]), i)
                        }
                        return (body, nil, i)
                    }
                    if !(c.isLetter || c.isNumber || c == "_" || c == ":") { return nil }
                } else {
                    if !(c.isLetter || c.isNumber || c == "_") { break }
                }
                i = s.index(after: i)
            }
            if closer == nil, i > nameStart { return (String(s[nameStart..<i]), nil, i) }
            return nil
        }
    }

    /// KEY = VALUE lines, which is all an xcconfig is. Includes are not followed: a value that depends on one
    /// resolves to nothing here and is reported instead of guessed.
    static func parseXcconfig(_ url: URL) -> [String: String] {
        // The real work is in Xcconfig: includes and [config=...] conditionals, which is where a project like
        // SideStore keeps the value the project file only points at.
        Xcconfig.parse(url)
    }

    static func strOf(_ v: Any?) -> String? { if let s = v as? String { return s }; if let a = v as? [String] { return a.joined(separator: " ") }; return nil }
    static func listOf(_ v: Any?) -> [String] { if let a = v as? [String] { return a }; return strOf(v)?.split(separator: " ").map(String.init) ?? [] }

    /// Flags whose value is the next token. Dropping only the token that mentions a build setting left the
    /// flag in front of it orphaned ("-I" with nothing after it), which then consumed the following flag.
    static let valueTakingFlags: Set<String> = ["-I", "-L", "-F", "-framework", "-weak_framework", "-isystem",
                                                "-iframework", "-include", "-iquote", "-Xcc", "-Xlinker", "-D", "-U",
                                                "-x", "-arch", "-target", "-u", "-force_load", "-load_hidden"]
    static func isUnresolved(_ t: String) -> Bool { t.contains("$(") || t.contains("${") }
    /// Drops unresolved build settings together with the flag that owns them, and reports each one.
    static func withoutUnresolved(_ toks: [String], label: String, notes: inout [String]) -> [String] {
        var out: [String] = []
        var i = 0
        while i < toks.count {
            let t = toks[i]
            if valueTakingFlags.contains(t), i + 1 < toks.count {
                let v = toks[i + 1]
                if isUnresolved(t) || isUnresolved(v) {
                    notes.append("\(label): dropped \(t) \(v) (build setting not resolved here)")
                    i += 2; continue
                }
                out.append(t); out.append(v); i += 2; continue
            }
            if isUnresolved(t) { notes.append("\(label): dropped \(t) (build setting not resolved here)"); i += 1; continue }
            out.append(t); i += 1
        }
        return out
    }
    static func isStaticLib(_ o: [String: Any]) -> Bool { (o["productType"] as? String) == "com.apple.product-type.library.static" }

    static func fromXcodeproj(_ xp: URL, root: URL) throws -> ProjectPlan? {
        guard let main = PBX(xp) else { return nil }
        let tid = main.targets.first { (main.objs[$0]?["productType"] as? String) == "com.apple.product-type.application" }
        guard let tid, let target = main.objs[tid] else { return nil }
        let projDir = main.projDir
        let psettings = main.configSettings(main.proj)
        let settings = main.configSettings(target)
        func setting(_ k: String) -> Any? { settings[k] ?? psettings[k] }
        let str = strOf

        var p = ProjectPlan(root: root)
        p.kind = "xcodeproj"
        // Packages declared in the project file itself. Xcode projects do not need a root Package.swift, and
        // without this the graph was empty and none of the package work ran for such a project.
        let packages = ProjectPackages.dependencies(pbx: main, targetID: tid)
        p.packageDependencies = packages.entries
        for n in packages.notes { p.notes.append("packages: \(n)") }
        p.name = (target["productName"] as? String) ?? (target["name"] as? String) ?? "App"
        // Build settings as Xcode would resolve them, for the handful of values that end up on a command line.
        let projConfig = main.xcconfig(main.proj)
        let targetConfig = main.xcconfig(target)
        func lookup(_ key: String) -> String? {
            if key == "RECOMMENDED_IPHONEOS_DEPLOYMENT_TARGET" { return SDKManager.recommendedDeploymentTarget }
            if key == "SRCROOT" || key == "PROJECT_DIR" { return projDir.path }
            if key == "PRODUCT_NAME" { return p.name }
            // `PRODUCT_BUNDLE_IDENTIFIER = $(PRODUCT_BUNDLE_IDENTIFIER)` is a deliberate indirection: the target
            // says "whatever the xcconfig says". Resolving it against the target's own settings is a cycle, so a
            // value that is only this setting's own reference falls through to the xcconfig and project levels.
            let selfRef = ["$(\(key))", "${\(key)}"]
            func isSelfRef(_ v: String?) -> Bool {
                guard let v else { return false }
                let t = v.trimmingCharacters(in: .whitespaces)
                return selfRef.contains(t)
            }
            if let v = str(setting(key)), !isSelfRef(v) { return v }
            if let v = targetConfig[key], !isSelfRef(v) { return v }
            if let v = projConfig[key], !isSelfRef(v) { return v }
            return nil
        }
        let expander = ProjectScanner.SettingExpander(sdkVersion: SDKManager.sdkVersion, value: lookup)

        if let b = str(setting("PRODUCT_BUNDLE_IDENTIFIER")) {
            // $(PRODUCT_NAME:rfc1034identifier) is the usual form; the expander applies the modifier, and
            // resolveBundleID sanitises whatever comes out.
            let resolved = expander.expand(b)
            if ProjectScanner.isUnresolved(resolved) {
                p.notes.append("PRODUCT_BUNDLE_IDENTIFIER \(b) could not be resolved (got \(resolved)); the identifier will be derived from the name")
            }
            p.bundleID = resolved
        }
        // The deployment target is the one setting that cannot be allowed to reach the frontend unresolved: it
        // becomes the -target triple. Resolve it, check it is a version, and say what was used when it is not.
        let rawTarget = str(setting("IPHONEOS_DEPLOYMENT_TARGET")) ?? targetConfig["IPHONEOS_DEPLOYMENT_TARGET"] ?? projConfig["IPHONEOS_DEPLOYMENT_TARGET"]
        if let d = rawTarget {
            let resolved = expander.expand(d).trimmingCharacters(in: .whitespaces)
            if ProjectScanner.SettingExpander.isVersion(resolved) {
                p.minOS = resolved
                if resolved != d { p.notes.append("IPHONEOS_DEPLOYMENT_TARGET \(d) resolved to \(resolved)") }
            } else {
                p.notes.append("IPHONEOS_DEPLOYMENT_TARGET \(d) could not be resolved (got \(resolved)); using \(p.minOS)")
            }
        }
        if let ip = str(setting("INFOPLIST_FILE")) ?? targetConfig["INFOPLIST_FILE"] ?? projConfig["INFOPLIST_FILE"] {
            p.infoPlist = projDir.appendingPathComponent(expander.expand(ip).replacingOccurrences(of: projDir.path + "/", with: ""))
        }
        // A project can put these in its xcconfig rather than in the target (SideStore sets
        // CODE_SIGN_ENTITLEMENTS in Build.xcconfig), so the target's own settings are only the first place to look.
        if let ent = str(setting("CODE_SIGN_ENTITLEMENTS")) ?? targetConfig["CODE_SIGN_ENTITLEMENTS"] ?? projConfig["CODE_SIGN_ENTITLEMENTS"] {
            p.entitlements = projDir.appendingPathComponent(expander.expand(ent).replacingOccurrences(of: projDir.path + "/", with: "").replacingOccurrences(of: "./", with: ""))
        }
        if let pn = str(setting("PRODUCT_NAME")), !pn.contains("$") { p.name = pn }
        if let pre = str(setting("GCC_PREFIX_HEADER")) { p.prefixHeader = projDir.appendingPathComponent(expander.expand(pre).replacingOccurrences(of: projDir.path + "/", with: "")) }

        var hdr = Set<String>()
        var fws = Set<String>(["Foundation", "UIKit", "CoreGraphics"])
        var weakFws = Set<String>()
        var ldflags: [String] = []
        var loaded: [String: PBX] = [main.xp.standardized.path: main]
        var seenUnits = Set<String>()
        var libs: [BuildUnit] = []
        var notes: [String] = []

        func headerDirs(_ ctx: PBX, _ get: (String) -> Any?) {
            for key in ["HEADER_SEARCH_PATHS", "USER_HEADER_SEARCH_PATHS"] {
                guard let h = get(key) else { continue }
                let pd = ctx.projDir.path
                for x in listOf(h) where !x.contains("$(inherited)") && !x.contains("$(SDKROOT)") && !x.contains("$(DEVELOPER") {
                    var c = x.replacingOccurrences(of: "\"", with: "").replacingOccurrences(of: "$(SRCROOT)", with: pd).replacingOccurrences(of: "${SRCROOT}", with: pd).replacingOccurrences(of: "$(PROJECT_DIR)", with: pd).replacingOccurrences(of: "${PROJECT_DIR}", with: pd)
                    var recursive = false
                    if c.hasSuffix("/**") { c.removeLast(3); recursive = true } else if c.hasSuffix("/*") { c.removeLast(2); recursive = true }
                    let full = c.hasPrefix("/") ? c : ctx.projDir.appendingPathComponent(c).standardized.path
                    hdr.insert(full)
                    if recursive { for u in walk(URL(fileURLWithPath: full)) where (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { hdr.insert(u.path) } }
                }
            }
        }

        /// Collect one target's sources/frameworks/ldflags. Returns its unit and the library targets it needs.
        func collect(_ ctx: PBX, _ tgt: [String: Any], isApp: Bool) -> (BuildUnit, [(PBX, String)]) {
            let ts = ctx.configSettings(tgt); let ps = ctx.configSettings(ctx.proj)
            func get(_ k: String) -> Any? { ts[k] ?? ps[k] }
            var u = BuildUnit(name: (tgt["name"] as? String) ?? "lib")
            if let pre = str(get("GCC_PREFIX_HEADER")) { u.prefixHeader = ctx.projDir.appendingPathComponent(pre.replacingOccurrences(of: "$(SRCROOT)/", with: "").replacingOccurrences(of: "$(PROJECT_DIR)/", with: "")) }
            if let defs = get("GCC_PREPROCESSOR_DEFINITIONS") { u.defines = listOf(defs).filter { !$0.contains("$(") } }
            if let v = str(get("CLANG_ENABLE_OBJC_ARC")) { u.arc = (v.uppercased() == "YES") }
            if let o = get("OTHER_CFLAGS") {
                let raw = listOf(o).map { $0.replacingOccurrences(of: "\"", with: "") }
                u.otherFlags = ProjectScanner.withoutUnresolved(raw, label: "OTHER_CFLAGS", notes: &notes)
            }
            headerDirs(ctx, get)
            // linker flags (-lfoo, -framework X, -ObjC)
            if let lf = get("OTHER_LDFLAGS") {
                let raw = listOf(lf).map { $0.replacingOccurrences(of: "\"", with: "") }
                let a = ProjectScanner.withoutUnresolved(raw, label: "OTHER_LDFLAGS", notes: &notes)
                var i = 0
                while i < a.count {
                    let t = a[i]
                    if t == "-weak_framework", i + 1 < a.count { weakFws.insert(a[i + 1]); i += 2; continue }
                    if t == "-framework", i + 1 < a.count { fws.insert(a[i + 1]); i += 2; continue }
                    // Search paths and the link-control flags were dropped entirely; they are what a project
                    // uses to link a vendored library.
                    if t.hasPrefix("-l") && t.count > 2 { ldflags.append(t) }
                    else if t.hasPrefix("-L") || t.hasPrefix("-F") { ldflags.append(t) }
                    else if t == "-force_load" || t == "-u" || t == "-Xlinker", i + 1 < a.count { ldflags.append(t); ldflags.append(a[i + 1]); i += 2; continue }
                    else if t == "-ObjC" || t == "-all_load" { ldflags.append(t) }
                    i += 1
                }
            }
            var need: [(PBX, String)] = []
            func addTarget(_ c: PBX, _ id: String) { need.append((c, id)) }
            // explicit target dependencies
            for d in (tgt["dependencies"] as? [String]) ?? [] {
                guard let dep = ctx.objs[d] else { continue }
                if let t = dep["target"] as? String { addTarget(ctx, t); continue }
                if let px = dep["targetProxy"] as? String, let proxy = ctx.objs[px], let rid = proxy["remoteGlobalIDString"] as? String {
                    if let c = containerCtx(ctx, proxy["containerPortal"] as? String) { addTarget(c, rid) }
                }
            }
            for ph in (tgt["buildPhases"] as? [String]) ?? [] {
                guard let phase = ctx.objs[ph], let isa = phase["isa"] as? String, let files = phase["files"] as? [String] else { continue }
                if isa == "PBXFrameworksBuildPhase" {
                    for bf in files {
                        guard let ref = ctx.objs[bf]?["fileRef"] as? String, let fo = ctx.objs[ref] else { continue }
                        let fisa = fo["isa"] as? String
                        let n = (fo["name"] as? String) ?? (fo["path"] as? String) ?? ""
                        if fisa == "PBXReferenceProxy" {
                            if let rr = fo["remoteRef"] as? String, let proxy = ctx.objs[rr], let rid = proxy["remoteGlobalIDString"] as? String,
                               let c = containerCtx(ctx, proxy["containerPortal"] as? String) {
                                if let t = c.targets.first(where: { (c.objs[$0]?["productReference"] as? String) == rid }) { addTarget(c, t) } else { addTarget(c, rid) }
                            }
                        } else if n.hasSuffix(".framework") { fws.insert(String(n.dropLast(10))) }
                        else if n.hasSuffix(".dylib") || n.hasSuffix(".tbd") {
                            var l = (n as NSString).deletingPathExtension; if l.hasPrefix("lib") { l.removeFirst(3) }; ldflags.append("-l" + l)
                        } else if n.hasSuffix(".a") {
                            if let t = ctx.targets.first(where: { (ctx.objs[$0]?["productReference"] as? String) == ref }) { addTarget(ctx, t) }
                            else if let t = ctx.targets.first(where: { isStaticLib(ctx.objs[$0] ?? [:]) && "lib\((ctx.objs[$0]?["productName"] as? String) ?? (ctx.objs[$0]?["name"] as? String) ?? "").a" == n }) { addTarget(ctx, t) }
                            else { notes.append("linked library \(n) has no matching static-library target; not built") }
                        }
                    }
                    continue
                }
                guard isa == "PBXSourcesBuildPhase" else { continue }
                // Xcode 16 can synchronize a whole folder with a target instead of listing every file, and a
                // project built that way has an empty Sources phase. Without this, SideStore's app target looked
                // like it had no sources at all.
                for g in (tgt["fileSystemSynchronizedGroups"] as? [String]) ?? [] {
                    guard let grp = ctx.objs[g], let rel = grp["path"] as? String else { continue }
                    let dir = ctx.projDir.appendingPathComponent(rel).standardized
                    var added = 0
                    for f in ProjectScanner.walk(dir) {
                        if (try? f.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                            if f.pathExtension == "xcassets" && isApp { p.xcassets.append(f) }
                            continue
                        }
                        let e = f.pathExtension.lowercased()
                        if srcExt.contains(e) { u.sources.append(f); hdr.insert(f.deletingLastPathComponent().path); added += 1 }
                        else if e == "swift" && isApp { p.swiftSources.append(f); added += 1 }
                        else if isApp && (e == "storyboard" || e == "xib") { p.storyboards.append(f) }
                    }
                    notes.append("target \((tgt["name"] as? String) ?? "?"): synchronized folder \(rel) contributed \(added) source file(s)")
                }
                for bf in files {
                    guard let ref = ctx.objs[bf]?["fileRef"] as? String, let fo = ctx.objs[ref], let url = ctx.resolve(ref) else { continue }
                    if fo["isa"] as? String == "PBXVariantGroup" { continue }
                    let cflags = ((ctx.objs[bf]?["settings"] as? [String: Any])?["COMPILER_FLAGS"] as? String)?.split(separator: " ").map(String.init) ?? []
                    let e = url.pathExtension.lowercased()
                    if srcExt.contains(e) { u.sources.append(url); hdr.insert(url.deletingLastPathComponent().path); if !cflags.isEmpty { u.fileFlags[url.path] = cflags } }
                    else if e == "swift" && isApp { p.swiftSources.append(url) }
                }
            }
            return (u, need)
        }
        func containerCtx(_ ctx: PBX, _ portal: String?) -> PBX? {
            guard let portal else { return nil }
            if portal == ctx.rootID { return ctx }
            guard let u = ctx.resolve(portal) else { return nil }
            let key = u.standardized.path
            if let c = loaded[key] { return c }
            guard let c = PBX(u) else { notes.append("referenced project \(u.lastPathComponent) not readable"); return nil }
            loaded[key] = c; return c
        }
        func visit(_ ctx: PBX, _ tid: String, depth: Int) {
            guard depth < 8, let t = ctx.objs[tid], isStaticLib(t) else { return }
            let key = ctx.xp.standardized.path + "#" + tid
            if !seenUnits.insert(key).inserted { return }
            let (u, need) = collect(ctx, t, isApp: false)
            for (c, id) in need { visit(c, id, depth: depth + 1) }
            if !u.sources.isEmpty { libs.append(u) }
        }

        // app target: unit + resources
        let (appUnit, need) = collect(main, target, isApp: true)
        p.sources = appUnit.sources; p.fileFlags = appUnit.fileFlags
        p.defines = appUnit.defines; p.arc = appUnit.arc; p.otherFlags = appUnit.otherFlags
        if appUnit.prefixHeader != nil { p.prefixHeader = appUnit.prefixHeader }
        for (c, id) in need { visit(c, id, depth: 0) }
        for ph in (target["buildPhases"] as? [String]) ?? [] {
            guard let phase = main.objs[ph], (phase["isa"] as? String) == "PBXResourcesBuildPhase", let files = phase["files"] as? [String] else { continue }
            for bf in files {
                guard let ref = main.objs[bf]?["fileRef"] as? String, let fo = main.objs[ref] else { continue }
                if fo["isa"] as? String == "PBXVariantGroup" {
                    for c in (fo["children"] as? [String]) ?? [] { if let u = main.resolve(c) { p.resources.append(u) } }
                    continue
                }
                guard let u = main.resolve(ref) else { continue }
                let e = u.pathExtension.lowercased()
                if e == "storyboard" || e == "xib" { p.storyboards.append(u) }
                else if e == "xcassets" { p.xcassets.append(u) }
                else { p.resources.append(u) }
            }
        }
        // every header directory in the repo, so quoted/angle includes resolve across targets
        for u in walk(root) where ["h", "hpp"].contains(u.pathExtension.lowercased()) { hdr.insert(u.deletingLastPathComponent().path) }
        for c in loaded.values { hdr.insert(c.projDir.path) }
        p.headerDirs = hdr.sorted().map { URL(fileURLWithPath: $0) }
        p.weakFrameworks = weakFws.subtracting(fws).sorted()
        p.frameworks = fws.sorted()
        p.libs = libs
        p.ldFlags = Array(NSOrderedSet(array: ldflags)) as? [String] ?? ldflags
        p.notes += notes
        if !libs.isEmpty { p.notes.append("static library targets: " + libs.map { "\($0.name) (\($0.sources.count) files)" }.joined(separator: ", ")) }

        // App extension targets. Each one is a separate bundle with its own executable, module name, bundle
        // identifier and Info.plist; merging its sources into the app would put a second entry point in one
        // binary. Its frameworks and flags are read from its own build settings, not the app's.
        for etid in main.targets where AppExtensions.isExtension(main.objs[etid]?["productType"] as? String) {
            guard let et = main.objs[etid] else { continue }
            let ets = main.configSettings(et); let eps = main.configSettings(main.proj)
            func eget(_ k: String) -> Any? { ets[k] ?? eps[k] }
            var e = ExtensionPlan()
            e.productType = (et["productType"] as? String) ?? ""
            e.name = (et["productName"] as? String) ?? (et["name"] as? String) ?? "Extension"
            let elookup: (String) -> String? = { key in
                if key == "PRODUCT_NAME" { return e.name }
                if key == "SRCROOT" || key == "PROJECT_DIR" { return projDir.path }
                if let v = str(eget(key)) { return v }
                return nil
            }
            let eexp = ProjectScanner.SettingExpander(sdkVersion: SDKManager.sdkVersion, value: elookup)
            if let b = str(eget("PRODUCT_BUNDLE_IDENTIFIER")) { e.bundleID = eexp.expand(b) }
            if e.bundleID.isEmpty || ProjectScanner.isUnresolved(e.bundleID) {
                e.bundleID = p.resolvedBundleID + "." + ProjectPlan.rfc1034(e.name)
                e.notes.append("no usable PRODUCT_BUNDLE_IDENTIFIER; using \(e.bundleID)")
            }
            if let ip = str(eget("INFOPLIST_FILE")) { e.infoPlist = projDir.appendingPathComponent(eexp.expand(ip).replacingOccurrences(of: projDir.path + "/", with: "")) }
            if let ent = str(eget("CODE_SIGN_ENTITLEMENTS")) { e.entitlements = projDir.appendingPathComponent(eexp.expand(ent)) }
            if let v = str(eget("IPHONEOS_DEPLOYMENT_TARGET")) {
                let rv = eexp.expand(v).trimmingCharacters(in: .whitespaces)
                if ProjectScanner.SettingExpander.isVersion(rv) { e.minOS = rv }
            } else { e.minOS = p.minOS }
            if let v = str(eget("CLANG_ENABLE_OBJC_ARC")) { e.arc = (v.uppercased() == "YES") }
            if let defs = eget("GCC_PREPROCESSOR_DEFINITIONS") { e.defines = listOf(defs).filter { !$0.contains("$(") } }
            if let o = eget("OTHER_CFLAGS") {
                let raw = listOf(o).map { $0.replacingOccurrences(of: "\"", with: "") }
                e.otherFlags = ProjectScanner.withoutUnresolved(raw, label: "OTHER_CFLAGS(\(e.name))", notes: &e.notes)
            }
            var efw = Set<String>()
            if let lf = eget("OTHER_LDFLAGS") {
                let raw = listOf(lf).map { $0.replacingOccurrences(of: "\"", with: "") }
                let a = ProjectScanner.withoutUnresolved(raw, label: "OTHER_LDFLAGS(\(e.name))", notes: &e.notes)
                var i = 0
                while i < a.count {
                    let t = a[i]
                    if t == "-framework", i + 1 < a.count { efw.insert(a[i + 1]); i += 2; continue }
                    if t == "-weak_framework", i + 1 < a.count { efw.insert(a[i + 1]); i += 2; continue }
                    if t.hasPrefix("-l") || t.hasPrefix("-L") || t.hasPrefix("-F") { e.ldFlags.append(t) }
                    i += 1
                }
            }
            for ph in (et["buildPhases"] as? [String]) ?? [] {
                guard let phase = main.objs[ph], let isa = phase["isa"] as? String, let files = phase["files"] as? [String] else { continue }
                if isa == "PBXFrameworksBuildPhase" {
                    for bf in files {
                        guard let ref = main.objs[bf]?["fileRef"] as? String, let fo = main.objs[ref] else { continue }
                        let n = (fo["name"] as? String) ?? (fo["path"] as? String) ?? ""
                        if n.hasSuffix(".framework") { efw.insert(String(n.dropLast(10))) }
                    }
                    continue
                }
                if isa == "PBXSourcesBuildPhase" {
                    for g in (et["fileSystemSynchronizedGroups"] as? [String]) ?? [] {
                        guard let grp = main.objs[g], let rel = grp["path"] as? String else { continue }
                        for f in ProjectScanner.walk(main.projDir.appendingPathComponent(rel).standardized) {
                            if (try? f.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                                if f.pathExtension == "xcassets" { e.xcassets.append(f) }
                                continue
                            }
                            let fe = f.pathExtension.lowercased()
                            if srcExt.contains(fe) { e.sources.append(f); e.headerDirs.append(f.deletingLastPathComponent()) }
                            else if fe == "swift" { e.swiftSources.append(f) }
                            else if fe == "storyboard" || fe == "xib" { e.storyboards.append(f) }
                        }
                    }
                    for bf in files {
                        guard let ref = main.objs[bf]?["fileRef"] as? String, let fo = main.objs[ref], let url = main.resolve(ref) else { continue }
                        let cflags = ((main.objs[bf]?["settings"] as? [String: Any])?["COMPILER_FLAGS"] as? String)?.split(separator: " ").map(String.init) ?? []
                        let fe = url.pathExtension.lowercased()
                        if srcExt.contains(fe) {
                            e.sources.append(url); e.headerDirs.append(url.deletingLastPathComponent())
                            if !cflags.isEmpty { e.fileFlags[url.path] = cflags }
                        } else if fe == "swift" { e.swiftSources.append(url) }
                        else if fe == "storyboard" || fe == "xib" { e.storyboards.append(url) }
                        else if fe == "xcassets" { e.xcassets.append(url) }
                        else if fo["isa"] as? String != "PBXVariantGroup" { e.resources.append(url) }
                    }
                    continue
                }
                if isa == "PBXResourcesBuildPhase" {
                    for bf in files {
                        guard let ref = main.objs[bf]?["fileRef"] as? String, let fo = main.objs[ref] else { continue }
                        if fo["isa"] as? String == "PBXVariantGroup" {
                            for c in (fo["children"] as? [String]) ?? [] { if let u = main.resolve(c) { e.resources.append(u) } }
                            continue
                        }
                        guard let u = main.resolve(ref) else { continue }
                        let fe = u.pathExtension.lowercased()
                        if fe == "storyboard" || fe == "xib" { e.storyboards.append(u) }
                        else if fe == "xcassets" { e.xcassets.append(u) }
                        else { e.resources.append(u) }
                    }
                }
            }
            e.frameworks = efw.sorted()
            for d in walk(root) where ["h", "hpp"].contains(d.pathExtension.lowercased()) { e.headerDirs.append(d.deletingLastPathComponent()) }
            if let n = AppExtensions.bundleIDNote(extension: e.bundleID, app: p.resolvedBundleID) { e.notes.append(n) }
            p.extensions.append(e)
            p.notes.append("app extension target \(e.name) (\(e.productType)): \(e.sources.count + e.swiftSources.count) source file(s), \(e.resources.count) resource(s), bundle id \(e.bundleID)")
        }
        if p.sources.isEmpty && p.swiftSources.isEmpty { return nil }
        return p
    }
}
