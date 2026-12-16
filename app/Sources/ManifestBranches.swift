import Foundation

/// A manifest can choose its dependency set at *runtime* rather than at compile time:
///
///     if ProcessInfo.processInfo.environment["SWIFTCI_USE_LOCAL_DEPS"] == nil {
///         package.dependencies = [ remote set ]
///     } else {
///         package.dependencies = [ local set ]
///     }
///
/// swift-crypto does exactly this. Reading the text alone sees both branches, and resolving both would resolve a
/// package that is not there, so this used to be a named failure. It is not ambiguous, though: the condition is a
/// lookup in the environment this build actually runs with, so when the variable is absent the `== nil` branch is
/// the one that runs, deterministically. This selects that branch and blanks the other, keeping line numbers.
///
/// Anything it cannot decide - a comparison against a value, a variable rather than a literal key, an `else if`
/// chain - is left alone and reported, so the caller can name it instead of guessing.
enum ManifestBranches {
    struct Result {
        var text: String
        /// One entry per runtime conditional this build could not decide, with the reason.
        var undecided: [String] = []
        /// One entry per conditional it did decide, so the log shows the choice instead of hiding it.
        var decided: [String] = []
    }

    /// `if ProcessInfo.processInfo.environment["KEY"] == nil` and its `!= nil` twin.
    private struct Condition {
        var key: String
        var isNilTest: Bool   // true for `== nil`
    }

    private static func condition(in line: String) -> Condition? {
        guard line.contains("ProcessInfo.processInfo.environment[") else { return nil }
        guard let open = line.range(of: "environment[\""),
              let close = line.range(of: "\"]", range: open.upperBound..<line.endIndex) else { return nil }
        let key = String(line[open.upperBound..<close.lowerBound])
        guard !key.isEmpty else { return nil }
        let rest = String(line[close.upperBound...])
        if rest.contains("== nil") { return Condition(key: key, isNilTest: true) }
        if rest.contains("!= nil") { return Condition(key: key, isNilTest: false) }
        return nil
    }

    /// Where a block closes: the line, and how far into that line the closing brace sits. `skip` characters of the
    /// start line are ignored, so the `{` that opens an `else` block is counted and the `}` before it is not.
    private static func blockEnd(in lines: [String], from start: Int, skip: Int) -> (line: Int, offset: Int)? {
        var depth = 0
        var started = false
        var k = start
        while k < lines.count {
            let text = k == start ? String(lines[k].dropFirst(skip)) : lines[k]
            var idx = text.startIndex
            while idx < text.endIndex {
                let ch = text[idx]
                if ch == "{" {
                    depth += 1
                    started = true
                } else if ch == "}" {
                    depth -= 1
                    if started && depth == 0 {
                        return (k, text.distance(from: text.startIndex, to: text.index(after: idx)))
                    }
                }
                idx = text.index(after: idx)
            }
            k += 1
        }
        return nil
    }

    static func select(_ text: String, environment: [String: String]) -> Result {
        var lines = text.components(separatedBy: "\n")
        var out = Result(text: text)
        var i = 0
        while i < lines.count {
            guard lines[i].contains("ProcessInfo.processInfo.environment[") else {
                i += 1
                continue
            }
            guard let cond = condition(in: lines[i]) else {
                out.undecided.append("line \(i + 1): a runtime environment conditional this reader cannot decide, so it cannot tell which dependency set runs")
                i += 1
                continue
            }
            let lineNo = i + 1
            guard let end = blockEnd(in: lines, from: i, skip: 0) else {
                out.undecided.append("line \(lineNo): a runtime conditional on \(cond.key) whose block this reader could not find")
                i += 1
                continue
            }
            // The else-block: "} else {" after the closing brace, or "else" opening the next line.
            var elseStart = -1
            var elseEnd = -1
            var elseIsChain = false
            let afterClose = String(lines[end.line].dropFirst(min(end.offset, lines[end.line].count)))
            if let r = afterClose.range(of: "else") {
                elseStart = end.line
                let tail = String(afterClose[r.upperBound...]).trimmingCharacters(in: .whitespaces)
                elseIsChain = tail.hasPrefix("if")
                let skip = end.offset + afterClose.distance(from: afterClose.startIndex, to: r.upperBound)
                elseEnd = blockEnd(in: lines, from: end.line, skip: skip)?.line ?? -1
            } else if end.line + 1 < lines.count {
                let next = lines[end.line + 1].trimmingCharacters(in: .whitespaces)
                if next.hasPrefix("else") {
                    elseStart = end.line + 1
                    elseIsChain = next.hasPrefix("else if")
                    elseEnd = blockEnd(in: lines, from: end.line + 1, skip: 0)?.line ?? -1
                }
            }
            let present = environment[cond.key] != nil
            // `== nil` is true when the variable is absent; `!= nil` is its opposite.
            let takeIfBlock = cond.isNilTest ? !present : present
            let state = present ? "set" : "not set"
            let which = takeIfBlock ? "first" : "second"
            if !takeIfBlock && (elseStart < 0 || elseEnd <= elseStart || elseIsChain) {
                out.undecided.append("line \(lineNo): \(cond.key) is \(state), so the else branch of this runtime conditional runs, and this reader cannot follow that branch")
                i = end.line + 1
                continue
            }
            out.decided.append("line \(lineNo): \(cond.key) is \(state) in this build, so the \(which) branch is the one that runs")
            if takeIfBlock {
                if elseStart >= 0 && elseEnd > elseStart {
                    for k in elseStart...elseEnd { lines[k] = "" }
                }
                i = end.line + 1
            } else {
                for k in i...end.line { lines[k] = "" }
                i = elseEnd + 1
            }
        }
        out.text = lines.joined(separator: "\n")
        return out
    }
}
