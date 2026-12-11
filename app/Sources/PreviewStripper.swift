import Foundation

/// Removes `#Preview` declarations from Swift source before it is compiled.
///
/// `#Preview` is a freestanding declaration macro whose only product is preview registration, so removing
/// the whole declaration has no effect on the built app. This toolchain has no macro support at all, so a
/// single `#Preview` in an otherwise buildable project fails the whole build today.
///
/// The declaration is removed by blanking its characters and keeping the newlines, never by deleting lines:
/// line numbers in compiler diagnostics then still match the user's file. A `#Preview` that cannot be
/// matched cleanly is left untouched and reported, because a half-removed declaration is worse than a
/// build error.
enum PreviewStripper {
    struct Result {
        var text: String
        /// 1-based line number of the first line of each removed declaration.
        var removedLines: [Int]
        /// 1-based line numbers of `#Preview` uses that were left in place.
        var unhandledLines: [Int]
    }

    static func strip(_ text: String) -> Result {
        let ch = Array(text)
        let n = ch.count
        let mask = codeMask(ch)
        var spans: [(Int, Int)] = []
        var removedLines: [Int] = []
        var unhandled: [Int] = []

        let name = Array("#Preview")
        var i = 0
        while i < n {
            if ch[i] == "#", i + name.count <= n, Array(ch[i..<(i + name.count)]) == name {
                let after = i + name.count
                let isWordChar = after < n && (ch[after].isLetter || ch[after].isNumber || ch[after] == "_")
                if !isWordChar && mask[i] {
                    if let span = declaration(ch, mask, at: i) {
                        spans.append(span)
                        removedLines.append(lineOf(ch, i))
                    } else {
                        unhandled.append(lineOf(ch, i))
                    }
                }
                i = after
                continue
            }
            i += 1
        }
        if spans.isEmpty { return Result(text: text, removedLines: [], unhandledLines: unhandled) }
        var out = ch
        for (a, b) in spans {
            var k = a
            while k < b && k < out.count {
                if out[k] != "\n" { out[k] = " " }
                k += 1
            }
        }
        return Result(text: String(out), removedLines: removedLines, unhandledLines: unhandled)
    }

    /// Whole-line span of one declaration: attribute lines above it through the end of the line that closes
    /// its trailing closure. Nil when the shape is not one we understand.
    private static func declaration(_ ch: [Character], _ mask: [Bool], at start: Int) -> (Int, Int)? {
        let n = ch.count
        // A declaration starts a line, or follows a statement boundary. Anything else is a use we do not
        // understand and must not touch.
        var lineStart = start
        while lineStart > 0 && ch[lineStart - 1] != "\n" { lineStart -= 1 }
        let atLineStart = String(ch[lineStart..<start]).trimmingCharacters(in: .whitespaces).isEmpty
        var p = start - 1
        while p >= 0 && (ch[p] == " " || ch[p] == "\t" || ch[p] == "\r" || ch[p] == "\n") { p -= 1 }
        if !atLineStart {
            if p >= 0 && ch[p] != ";" && ch[p] != "{" && ch[p] != "}" { return nil }
        }

        var i = skipSpace(ch, mask, start + Array("#Preview").count)
        if i < n && ch[i] == "(" {
            guard let close = matchPair(ch, mask, i, "(", ")") else { return nil }
            i = skipSpace(ch, mask, close + 1)
        }
        guard i < n && ch[i] == "{" else { return nil }
        guard let close = matchPair(ch, mask, i, "{", "}") else { return nil }

        var first = lineStart
        while first > 0 {
            let prevEnd = first - 1
            var prevStart = prevEnd
            while prevStart > 0 && ch[prevStart - 1] != "\n" { prevStart -= 1 }
            let prev = String(ch[prevStart..<prevEnd]).trimmingCharacters(in: .whitespaces)
            if prev.hasPrefix("@") { first = prevStart } else { break }
        }
        var last = close + 1
        while last < n && ch[last] != "\n" { last += 1 }
        return (first, last)
    }

    private static func skipSpace(_ ch: [Character], _ mask: [Bool], _ from: Int) -> Int {
        var i = from
        while i < ch.count && (ch[i] == " " || ch[i] == "\t" || ch[i] == "\r" || ch[i] == "\n" || !mask[i]) { i += 1 }
        return i
    }

    private static func matchPair(_ ch: [Character], _ mask: [Bool], _ open: Int, _ o: Character, _ c: Character) -> Int? {
        var depth = 0
        var i = open
        while i < ch.count {
            if mask[i] {
                if ch[i] == o { depth += 1 }
                else if ch[i] == c {
                    depth -= 1
                    if depth == 0 { return i }
                }
            }
            i += 1
        }
        return nil
    }

    private static func lineOf(_ ch: [Character], _ at: Int) -> Int {
        var line = 1
        var i = 0
        while i < at && i < ch.count {
            if ch[i] == "\n" { line += 1 }
            i += 1
        }
        return line
    }

    /// True where a character is code: not inside a string (including raw and multi-line) and not inside a
    /// comment (including nested block comments).
    private static func codeMask(_ ch: [Character]) -> [Bool] {
        let n = ch.count
        var mask = [Bool](repeating: true, count: n)
        var i = 0
        func blank(_ a: Int, _ b: Int) {
            var k = a
            while k < b && k < n { mask[k] = false; k += 1 }
        }
        while i < n {
            let c = ch[i]
            if c == "/", i + 1 < n, ch[i + 1] == "/" {
                var j = i
                while j < n && ch[j] != "\n" { j += 1 }
                blank(i, j); i = j; continue
            }
            if c == "/", i + 1 < n, ch[i + 1] == "*" {
                var depth = 1
                var j = i + 2
                while j < n && depth > 0 {
                    if j + 1 < n, ch[j] == "/", ch[j + 1] == "*" { depth += 1; j += 2 }
                    else if j + 1 < n, ch[j] == "*", ch[j + 1] == "/" { depth -= 1; j += 2 }
                    else { j += 1 }
                }
                blank(i, j); i = j; continue
            }
            if c == "#" {
                var hashes = 0
                var j = i
                while j < n && ch[j] == "#" { hashes += 1; j += 1 }
                if j < n && ch[j] == "\"" {
                    let multi = j + 2 < n && ch[j + 1] == "\"" && ch[j + 2] == "\""
                    let endMark = Array((multi ? "\"\"\"" : "\"") + String(repeating: "#", count: hashes))
                    var k = j + (multi ? 3 : 1)
                    while k < n {
                        if k + endMark.count <= n && Array(ch[k..<(k + endMark.count)]) == endMark {
                            k += endMark.count; break
                        }
                        k += 1
                    }
                    blank(i, k); i = k; continue
                }
            }
            if c == "\"" {
                let multi = i + 2 < n && ch[i + 1] == "\"" && ch[i + 2] == "\""
                var j = i + (multi ? 3 : 1)
                while j < n {
                    if multi {
                        if j + 2 < n && ch[j] == "\"" && ch[j + 1] == "\"" && ch[j + 2] == "\"" { j += 3; break }
                    } else {
                        if ch[j] == "\\" { j += 2; continue }
                        if ch[j] == "\"" { j += 1; break }
                    }
                    j += 1
                }
                blank(i, j); i = j; continue
            }
            i += 1
        }
        return mask
    }
}
