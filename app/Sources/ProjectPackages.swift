import Foundation

/// Dependencies declared in an Xcode project file rather than in a Package.swift.
///
/// SideStore is the shape this exists for: no root manifest, and every package declared as an
/// `XCRemoteSwiftPackageReference` or `XCLocalSwiftPackageReference` in project.pbxproj, with the app target
/// listing the products it actually links in `packageProductDependencies`. Reading that is not running anything:
/// the file is a plist and this only reads it.
enum ProjectPackages {
    struct Entry {
        var identity: String
        var url: String?
        var path: String?
        /// The resolver's own requirement wording: "from 1.7.3", "exact 1.2.3", "branch main", "revision <sha>".
        var requirement: String
        /// Products the app target lists for this package.
        var products: [String]
    }

    struct Result {
        var entries: [Entry] = []
        var notes: [String] = []
    }

    /// Reads every package reference in the project, then keeps the ones the given target links. A package the
    /// project declares but the app target does not use is reported, not silently resolved.
    static func dependencies(pbx: ProjectScanner.PBX, targetID: String) -> Result {
        var out = Result()
        var references: [String: Entry] = [:]

        for (id, obj) in pbx.objs {
            guard let isa = obj["isa"] as? String else { continue }
            if isa == "XCRemoteSwiftPackageReference" {
                guard let url = obj["repositoryURL"] as? String else {
                    out.notes.append("package reference \(id) has no repositoryURL")
                    continue
                }
                let requirement = self.requirement(from: obj["requirement"] as? [String: Any], id: id, notes: &out.notes)
                references[id] = Entry(identity: identity(from: url), url: url, path: nil, requirement: requirement, products: [])
            } else if isa == "XCLocalSwiftPackageReference" {
                guard let path = obj["relativePath"] as? String else {
                    out.notes.append("local package reference \(id) has no relativePath")
                    continue
                }
                references[id] = Entry(identity: path.split(separator: "/").last.map(String.init)?.lowercased() ?? path.lowercased(),
                                       url: nil, path: path, requirement: "", products: [])
            }
        }

        // product -> package, from the XCSwiftPackageProductDependency objects.
        var productToPackage: [String: String] = [:]
        for (id, obj) in pbx.objs where (obj["isa"] as? String) == "XCSwiftPackageProductDependency" {
            if let package = obj["package"] as? String { productToPackage[id] = package }
        }
        // Xcode 16 writes a product dependency for a *local* package without the `package` back-pointer
        // (SideStore's Minimuxer is one: the project declares XCLocalSwiftPackageReference "Dependencies/minimuxer"
        // and the product object only carries productName). Match such a product to a package reference by name:
        // the local path's last component, or the identity. Exactly one match is used and said out loud; no match
        // or several stay reported rather than guessed.
        for (id, obj) in pbx.objs where (obj["isa"] as? String) == "XCSwiftPackageProductDependency" {
            if productToPackage[id] != nil { continue }
            guard let name = obj["productName"] as? String else { continue }
            let matches = references.filter { (_, e) in
                if let path = e.path {
                    return path.split(separator: "/").last.map { $0.caseInsensitiveCompare(name) == .orderedSame } ?? false
                }
                return e.identity.caseInsensitiveCompare(name) == .orderedSame
            }
            if matches.count == 1, let only = matches.first {
                productToPackage[id] = only.key
                out.notes.append("product \(name) names no package reference; matched to \(only.value.path ?? only.value.identity) by name")
            }
        }

        guard let target = pbx.objs[targetID] else {
            out.notes.append("target \(targetID) is not in the project")
            return out
        }
        let listed = (target["packageProductDependencies"] as? [String]) ?? []
        if listed.isEmpty {
            out.notes.append("target \((target["name"] as? String) ?? targetID) lists no package products")
        }
        for productID in listed {
            guard let product = pbx.objs[productID], let name = product["productName"] as? String else {
                out.notes.append("package product \(productID) has no productName")
                continue
            }
            guard let packageID = productToPackage[productID], var entry = references[packageID] else {
                // A product with no package reference is a local package whose reference was written by hand.
                out.notes.append("product \(name) names no package reference; it cannot be resolved")
                continue
            }
            entry.products.append(name)
            references[packageID] = entry
        }

        // Keep only the packages that ended up with a product the target uses, in a stable order.
        let used = Set(listed.compactMap { productToPackage[$0] })
        for (id, entry) in references where used.contains(id) {
            out.entries.append(entry)
        }
        out.entries.sort { $0.identity < $1.identity }
        let unused = references.count - out.entries.count
        if unused > 0 { out.notes.append("\(unused) package reference(s) in the project are not linked by this target") }
        return out
    }

    /// Turns a pbxproj requirement dictionary into the wording the resolver already understands.
    static func requirement(from dict: [String: Any]?, id: String, notes: inout [String]) -> String {
        guard let dict, let kind = dict["kind"] as? String else {
            notes.append("package reference \(id) has no requirement")
            return "unreadable"
        }
        func value(_ key: String) -> String? { (dict[key] as? String).map { $0 } }
        switch kind {
        case "upToNextMajorVersion": return value("minimumVersion").map { "from \($0)" } ?? "unreadable"
        case "upToNextMinorVersion": return value("minimumVersion").map { "upToNextMinor \($0)" } ?? "unreadable"
        case "exactVersion": return value("version").map { "exact \($0)" } ?? "unreadable"
        case "branch": return value("branch").map { "branch \($0)" } ?? "unreadable"
        case "revision": return value("revision").map { "revision \($0)" } ?? "unreadable"
        case "range":
            if let lo = value("minimumVersion"), let hi = value("maximumVersion") { return "range \(lo)..<\(hi)" }
            return "unreadable"
        default:
            notes.append("package reference \(id) has requirement kind \(kind), which this builder does not know")
            return "unreadable"
        }
    }

    static func identity(from url: String) -> String {
        var s = url
        if s.hasSuffix(".git") { s.removeLast(4) }
        while s.hasSuffix("/") { s.removeLast() }
        let last = s.split(separator: "/").last.map(String.init) ?? s
        return last.lowercased()
    }
}
