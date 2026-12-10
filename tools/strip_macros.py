#!/usr/bin/env python3
"""Remove `macro` declarations from .swiftinterface files.

The on-device frontend is built without SWIFT_BUILD_SWIFT_SYNTAX, so any
`macro X(...) = #externalMacro(...)` declaration in an interface it reads
aborts the module build with "macros are not supported in this compiler".
Removing the declaration (and only the attribute lines that belong to it)
keeps the rest of the interface intact; code that *uses* a macro still fails,
which the app reports with its own clear message.
"""
import re, sys, os

decl = re.compile(r'\bmacro\s+[A-Za-z_]\w*\s*(<[^>]*>)?\s*\(')
macro_attr = re.compile(r'@(attached|freestanding)\s*\(')
avail_attr = re.compile(r'^\s*@available\s*\(')
other_attr = re.compile(r'^\s*@\w')
decl_kw = re.compile(r'\b(func|struct|class|enum|var|let|protocol|extension|init|typealias|case|subscript|macro)\b')

def is_comment(s):
    return s.lstrip().startswith('//')

def drop_preceding_attrs(out):
    popped_macro_attr = False
    while out:
        prev = out[-1]
        if macro_attr.search(prev):
            out.pop(); popped_macro_attr = True; continue
        if is_comment(prev) or decl_kw.search(prev):
            break
        if popped_macro_attr and (avail_attr.match(prev) or other_attr.match(prev)):
            out.pop(); continue
        break

def strip_file(path):
    text = open(path, encoding='utf-8', errors='surrogateescape').read()
    lines = text.split('\n')
    out = []
    removed = 0
    i = 0
    while i < len(lines):
        ln = lines[i]
        if not is_comment(ln) and decl.search(ln) and (
                '#externalMacro' in ln or ln.rstrip().endswith((')', '(', '=', ',')) or '=' in ln):
            removed += 1
            depth = ln.count('(') - ln.count(')')
            ends_open = ln.rstrip().endswith(('=', ',', '('))
            i += 1
            while i < len(lines) and (depth > 0 or ends_open):
                nxt = lines[i]
                depth += nxt.count('(') - nxt.count(')')
                ends_open = nxt.rstrip().endswith(('=', ',', '('))
                i += 1
            drop_preceding_attrs(out)
            continue
        out.append(ln)
        i += 1
    if removed:
        open(path, 'w', encoding='utf-8', errors='surrogateescape').write('\n'.join(out))
    return removed

def main(root):
    total = files = 0
    bad = []
    for dirpath, _, names in os.walk(root):
        for n in names:
            if not n.endswith('.swiftinterface'):
                continue
            p = os.path.join(dirpath, n)
            before = open(p, encoding='utf-8', errors='surrogateescape').read()
            removed = strip_file(p)
            if not removed:
                continue
            total += removed; files += 1
            after = open(p, encoding='utf-8', errors='surrogateescape').read()
            if before.count('{') - before.count('}') != after.count('{') - after.count('}'):
                bad.append(p + ' (brace imbalance)')
            for ln in after.split('\n'):
                if not is_comment(ln) and decl.search(ln) and '#externalMacro' in ln:
                    bad.append(p + ' (macro decl left: ' + ln.strip()[:80] + ')')
                    break
            print('strip: %s removed %d' % (p, removed))
    print('TOTAL removed %d macro decl(s) in %d file(s)' % (total, files))
    for b in bad:
        print('WARN ' + b)
    if total == 0:
        print('WARN no macro declarations found - check the walk root')

if __name__ == '__main__':
    main(sys.argv[1] if len(sys.argv) > 1 else '.')
