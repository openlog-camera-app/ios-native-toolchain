import Foundation

/// Reads an `.xcconfig` file the way Xcode does: following `#include` and `#include?`, and keeping the values
/// that a conditional assignment (`KEY[config=Release] = …`) gives to the configuration being built.
///
/// This matters because a project can put the one setting that decides whether it builds at all in an xcconfig:
/// SideStore writes `PRODUCT_BUNDLE_IDENTIFIER = $(PRODUCT_BUNDLE_IDENTIFIER)` in every configuration and puts
/// the real value in `AltStore.xcconfig`, which includes `Build.xcconfig`, which defines
/// `MAIN_BUNDLE_IDENTIFIER[config=Release] = $(BASE_BUNDLE_ID)`. Read only the project file and the chain
/// collapses into an unresolved self-reference.
enum Xcconfig {
    static func parse(_ url: URL, configuration: String = "Release", depth: Int = 0) -> [String: String] {
        guard depth < 8, let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var out: [String: String] = [:]
        for raw in text.components(separatedBy: "\n") {
            let t = raw.trimmingCharacters(in: .whitespaces)
            if t.isEmpty || t.hasPrefix("//") || t.hasPrefix(";") { continue }
            if t.hasPrefix("#include") {
                // `#include "path"` must exist; `#include? "path"` may not. Both are relative to this file.
                let optional = t.hasPrefix("#include?")
                guard let q1 = t.firstIndex(of: "\""), let q2 = t.lastIndex(of: "\""), q1 < q2 else { continue }
                let rel = String(t[t.index(after: q1)..<q2])
                let inc = URL(fileURLWithPath: rel, relativeTo: url.deletingLastPathComponent()).standardizedFileURL
                let sub = parse(inc, configuration: configuration, depth: depth + 1)
                // An include applies where it appears: its values land here, and anything assigned after it in
                // this file still wins.
                for (k, v) in sub { out[k] = v }
                continue
            }
            if t.hasPrefix("#") { continue }
            // The first '=' can be inside a condition: `KEY[config=Release] = value`. Find the assignment
            // separator at bracket depth zero, or the condition itself is parsed as the key.
            var depth = 0
            var eqIndex: String.Index?
            var i = t.startIndex
            while i < t.endIndex {
                let c = t[i]
                if c == "[" { depth += 1 }
                else if c == "]" { depth -= 1 }
                else if c == "=" && depth == 0 { eqIndex = i; break }
                i = t.index(after: i)
            }
            guard let eq = eqIndex else { continue }
            var key = String(t[..<eq]).trimmingCharacters(in: .whitespaces)
            var condition: String?
            if let ob = key.firstIndex(of: "["), key.hasSuffix("]") {
                condition = String(key[key.index(after: ob)..<key.index(before: key.endIndex)])
                key = String(key[..<ob]).trimmingCharacters(in: .whitespaces)
            }
            let value = String(t[t.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if key.isEmpty { continue }
            if let condition {
                let parts = condition.split(separator: "=").map { $0.trimmingCharacters(in: .whitespaces) }
                if parts.count == 2, parts[0] == "config", parts[1].caseInsensitiveCompare(configuration) == .orderedSame {
                    out[key] = value
                }
                continue
            }
            out[key] = value
        }
        return out
    }
}
