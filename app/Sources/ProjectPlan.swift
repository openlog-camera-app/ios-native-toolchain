import Foundation

/// Pure-Foundation project analysis: Xcode .xcodeproj (pbxproj), Package.swift (basic), or fallback scan.
struct ProjectPlan {
    var name = "App"
    var bundleID = "dev.nativeipa.app"
    var minOS = "15.0"
    var root: URL
    var sources: [URL] = []        // .c .m .mm .cpp .cc
    var swiftSources: [URL] = []
    var resources: [URL] = []      // copied into the bundle (relative path kept by lastPathComponent)
    var storyboards: [URL] = []
    var xcassets: [URL] = []
    var infoPlist: URL?
    var frameworks: [String] = []
    var headerDirs: [URL] = []
    var defines: [String] = []
    var prefixHeader: URL?
    var notes: [String] = []
    var kind = "fallback"
    var arc: Bool? = nil            // nil = unknown
    var fileFlags: [String: [String]] = [:]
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

    static func fromXcodeproj(_ xp: URL, root: URL) throws -> ProjectPlan? {
        let data = try Data(contentsOf: xp.appendingPathComponent("project.pbxproj"))
        guard let top = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let objs = top["objects"] as? [String: [String: Any]], let rootID = top["rootObject"] as? String,
              let proj = objs[rootID], let targets = proj["targets"] as? [String] else { return nil }
        let tid = targets.first { (objs[$0]?["productType"] as? String) == "com.apple.product-type.application" }
        guard let tid, let target = objs[tid] else { return nil }
        let projDir = xp.deletingLastPathComponent()

        // parent map for group path resolution
        var parent: [String: String] = [:]
        for (id, o) in objs { if let ch = o["children"] as? [String] { for c in ch { parent[c] = id } } }
        func resolve(_ id: String) -> URL? {
            guard let o = objs[id] else { return nil }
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
                _ = o
            }
            var u = base
            for c in comps { u.appendPathComponent(c) }
            return u
        }

        var p = ProjectPlan(root: root)
        p.kind = "xcodeproj"
        p.name = (target["productName"] as? String) ?? (target["name"] as? String) ?? "App"
        // build settings from the first (Release preferred) config
        var settings: [String: Any] = [:]
        if let cl = target["buildConfigurationList"] as? String, let l = objs[cl], let cfgs = l["buildConfigurations"] as? [String] {
            let pick = cfgs.first { (objs[$0]?["name"] as? String) == "Release" } ?? cfgs.first
            if let pick, let bs = objs[pick]?["buildSettings"] as? [String: Any] { settings = bs }
        }
        var psettings: [String: Any] = [:]
        if let cl = proj["buildConfigurationList"] as? String, let l = objs[cl], let cfgs = l["buildConfigurations"] as? [String] {
            let pick = cfgs.first { (objs[$0]?["name"] as? String) == "Release" } ?? cfgs.first
            if let pick, let bs = objs[pick]?["buildSettings"] as? [String: Any] { psettings = bs }
        }
        func setting(_ k: String) -> Any? { settings[k] ?? psettings[k] }
        func str(_ v: Any?) -> String? { if let s = v as? String { return s }; if let a = v as? [String] { return a.joined(separator: " ") }; return nil }
        if let b = str(setting("PRODUCT_BUNDLE_IDENTIFIER")) { p.bundleID = b.replacingOccurrences(of: "$(PRODUCT_NAME:rfc1034identifier)", with: p.name).replacingOccurrences(of: "$(PRODUCT_NAME)", with: p.name).replacingOccurrences(of: "${PRODUCT_NAME:rfc1034identifier}", with: p.name) }
        if let d = str(setting("IPHONEOS_DEPLOYMENT_TARGET")) { p.minOS = d }
        if let ip = str(setting("INFOPLIST_FILE")) { p.infoPlist = projDir.appendingPathComponent(ip.replacingOccurrences(of: "$(SRCROOT)/", with: "")) }
        if let pn = str(setting("PRODUCT_NAME")), !pn.contains("$") { p.name = pn }
        if let pre = str(setting("GCC_PREFIX_HEADER")) { p.prefixHeader = projDir.appendingPathComponent(pre.replacingOccurrences(of: "$(SRCROOT)/", with: "")) }
        if let defs = setting("GCC_PREPROCESSOR_DEFINITIONS") {
            let arr = (defs as? [String]) ?? (str(defs)?.split(separator: " ").map(String.init) ?? [])
            p.defines = arr.filter { !$0.contains("$(") }
        }
        if let v = str(setting("CLANG_ENABLE_OBJC_ARC")) { p.arc = (v.uppercased() == "YES") } else { p.arc = nil }
        if let o = setting("OTHER_CFLAGS") {
            let arr = (o as? [String]) ?? (str(o)?.split(separator: " ").map(String.init) ?? [])
            p.otherFlags = arr.filter { !$0.contains("$(") && !$0.contains("${") }.map { $0.replacingOccurrences(of: "\"", with: "") }
        }
        var hdr = Set<String>()
        for key in ["HEADER_SEARCH_PATHS", "USER_HEADER_SEARCH_PATHS"] {
            guard let h = setting(key) else { continue }
            let arr = (h as? [String]) ?? (str(h)?.split(separator: " ").map(String.init) ?? [])
            for x in arr where !x.contains("$(inherited)") && !x.contains("$(SDKROOT)") && !x.contains("$(DEVELOPER") {
                var c = x.replacingOccurrences(of: "\"", with: "").replacingOccurrences(of: "$(SRCROOT)", with: projDir.path).replacingOccurrences(of: "${SRCROOT}", with: projDir.path).replacingOccurrences(of: "$(PROJECT_DIR)", with: projDir.path).replacingOccurrences(of: "${PROJECT_DIR}", with: projDir.path)
                var recursive = false
                if c.hasSuffix("/**") { c.removeLast(3); recursive = true } else if c.hasSuffix("/*") { c.removeLast(2); recursive = true }
                let full = c.hasPrefix("/") ? c : projDir.appendingPathComponent(c).standardized.path
                hdr.insert(full)
                if recursive { for u in walk(URL(fileURLWithPath: full)) where (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { hdr.insert(u.path) } }
            }
        }
        var fws = Set<String>(["Foundation", "UIKit", "CoreGraphics"])
        for ph in (target["buildPhases"] as? [String]) ?? [] {
            guard let phase = objs[ph], let isa = phase["isa"] as? String, let files = phase["files"] as? [String] else { continue }
            for bf in files {
                guard let ref = objs[bf]?["fileRef"] as? String, let fo = objs[ref] else { continue }
                let cflags = ((objs[bf]?["settings"] as? [String: Any])?["COMPILER_FLAGS"] as? String)?.split(separator: " ").map(String.init) ?? []
                if isa == "PBXFrameworksBuildPhase" {
                    if let n = (fo["name"] as? String) ?? (fo["path"] as? String), n.hasSuffix(".framework") { fws.insert(String(n.dropLast(10))) }
                    continue
                }
                if fo["isa"] as? String == "PBXVariantGroup" {
                    for c in (fo["children"] as? [String]) ?? [] { if let u = resolve(c) { p.resources.append(u) } }
                    continue
                }
                guard let u = resolve(ref) else { continue }
                let e = u.pathExtension.lowercased()
                if isa == "PBXSourcesBuildPhase" {
                    if srcExt.contains(e) { p.sources.append(u); hdr.insert(u.deletingLastPathComponent().path); if !cflags.isEmpty { p.fileFlags[u.path] = cflags } }
                    else if e == "swift" { p.swiftSources.append(u) }
                } else if isa == "PBXResourcesBuildPhase" {
                    if e == "storyboard" || e == "xib" { p.storyboards.append(u) }
                    else if e == "xcassets" { p.xcassets.append(u) }
                    else { p.resources.append(u) }
                }
            }
        }
        // add every header's directory under the project dir so quoted/angle includes resolve
        for u in walk(root) where ["h", "hpp"].contains(u.pathExtension.lowercased()) { hdr.insert(u.deletingLastPathComponent().path) }
        hdr.insert(projDir.path)
        p.headerDirs = hdr.sorted().map { URL(fileURLWithPath: $0) }
        p.frameworks = fws.sorted()
        if p.sources.isEmpty && p.swiftSources.isEmpty { return nil }
        return p
    }
}
