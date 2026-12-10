#!/usr/bin/env python3
"""Remove `macro` declarations from .swiftinterface files.

The on-device frontend is built without SWIFT_BUILD_SWIFT_SYNTAX, so any
`macro X(...) = #externalMacro(...)` declaration in an interface it reads
aborts the module build with "macros are not supported in this compiler".

Removing a declaration also has to clean up after it: interface files wrap
macro declarations in `#if $Macros` blocks and put their @available/@attached
lines either on the same line or on preceding lines, so a naive line delete
leaves dangling attributes or empty conditional blocks.  This script removes
the declaration, then any attribute lines left without a declaration, then any
conditional block left with no declarations in any clause.  Code that *uses* a
macro still fails, which the app reports with its own clear message.
"""
import re, sys, os

decl_re = re.compile(r'(?<![\w.])macro\s+[A-Za-z_]\w*\s*(<[^>]*>)?\s*\(')
boundary_re = re.compile(r'^\s*#(if|elseif|else|endif)\b')

def is_comment(s):
    s = s.lstrip()
    return s.startswith('//') or s.startswith('/*')

def is_blank(s):
    return s.strip() == ''

def is_boundary(s):
    return bool(boundary_re.match(s))

def is_attr_only(s):
    """True for a line made only of attributes, e.g. '@available(iOS 16.0, *)'."""
    t = s.strip()
    if not t.startswith('@'):
        return False
    while t.startswith('@'):
        m = re.match(r'@[\w.]+', t)
        if not m:
            return False
        t = t[m.end():].lstrip()
        if t.startswith('('):
            depth = 0
            for i, ch in enumerate(t):
                if ch == '(':
                    depth += 1
                elif ch == ')':
                    depth -= 1
                    if depth == 0:
                        t = t[i + 1:].lstrip()
                        break
            else:
                return False
    return t == ''

def is_macro_decl(s):
    if is_comment(s):
        return False
    if not decl_re.search(s):
        return False
    return ('#externalMacro' in s or '=' in s or s.rstrip().endswith((')', '(', ',')))

def strip_decls(lines):
    out = []
    removed = 0
    i = 0
    while i < len(lines):
        ln = lines[i]
        if is_macro_decl(ln):
            removed += 1
            depth = ln.count('(') - ln.count(')')
            open_ = ln.rstrip().endswith(('=', ',', '('))
            i += 1
            while i < len(lines) and (depth > 0 or open_):
                nxt = lines[i]
                depth += nxt.count('(') - nxt.count(')')
                open_ = nxt.rstrip().endswith(('=', ',', '('))
                i += 1
            continue
        out.append(ln)
        i += 1
    return out, removed

def drop_orphan_attrs(lines):
    """Delete attribute-only lines with no declaration left to attach to."""
    changed = True
    while changed:
        changed = False
        out = []
        i = 0
        while i < len(lines):
            ln = lines[i]
            if is_attr_only(ln):
                j = i + 1
                while j < len(lines) and (is_blank(lines[j]) or is_comment(lines[j])):
                    j += 1
                if j >= len(lines) or is_boundary(lines[j]) or is_attr_only(lines[j]):
                    i += 1
                    changed = True
                    continue
            out.append(ln)
            i += 1
        lines = out
    return lines

def drop_empty_blocks(lines):
    """Delete #if blocks whose every clause is empty once attributes are gone."""
    changed = True
    while changed:
        changed = False
        stack = []
        blocks = []
        for idx, ln in enumerate(lines):
            if boundary_re.match(ln):
                kind = boundary_re.match(ln).group(1)
                if kind == 'if':
                    stack.append([idx, []])
                elif kind in ('elseif', 'else') and stack:
                    stack[-1][1].append(idx)
                elif kind == 'endif' and stack:
                    start, mids = stack.pop()
                    blocks.append((start, mids, idx))
        # innermost first
        blocks.sort(key=lambda b: b[0], reverse=True)
        for start, mids, end in blocks:
            cuts = [start] + mids + [end]
            empty = True
            for k in range(len(cuts) - 1):
                for ln in lines[cuts[k] + 1:cuts[k + 1]]:
                    if not (is_blank(ln) or is_comment(ln)):
                        empty = False
                        break
                if not empty:
                    break
            if empty:
                del lines[start:end + 1]
                changed = True
                break
    return lines

def strip_file(path):
    text = open(path, encoding='utf-8', errors='surrogateescape').read()
    lines, removed = strip_decls(text.split('\n'))
    if not removed:
        return 0
    lines = drop_orphan_attrs(lines)
    lines = drop_empty_blocks(lines)
    open(path, 'w', encoding='utf-8', errors='surrogateescape').write('\n'.join(lines))
    return removed

def check(path):
    """Sanity checks that do not need a compiler."""
    problems = []
    lines = open(path, encoding='utf-8', errors='surrogateescape').read().split('\n')
    depth = 0
    for n, ln in enumerate(lines, 1):
        if is_boundary(ln):
            kind = boundary_re.match(ln).group(1)
            if kind == 'if':
                depth += 1
            elif kind == 'endif':
                depth -= 1
                if depth < 0:
                    problems.append('%s:%d unbalanced #endif' % (path, n))
                    depth = 0
        if is_macro_decl(ln):
            problems.append('%s:%d macro decl left' % (path, n))
    if depth != 0:
        problems.append('%s: %d unclosed #if' % (path, depth))
    for n, ln in enumerate(lines):
        if is_attr_only(ln):
            j = n + 1
            while j < len(lines) and (is_blank(lines[j]) or is_comment(lines[j])):
                j += 1
            if j >= len(lines) or is_boundary(lines[j]):
                problems.append('%s:%d orphan attribute' % (path, n + 1))
    return problems

def main(root):
    total = files = 0
    problems = []
    for dirpath, _, names in os.walk(root):
        for n in sorted(names):
            if not n.endswith('.swiftinterface'):
                continue
            p = os.path.join(dirpath, n)
            removed = strip_file(p)
            if removed:
                total += removed
                files += 1
                print('strip: %s removed %d macro decl(s)' % (p, removed))
            problems.extend(check(p))
    print('TOTAL removed %d macro decl(s) in %d file(s)' % (total, files))
    for pr in problems[:20]:
        print('WARN ' + pr)
    if total == 0:
        print('WARN no macro declarations found - check the walk root')

if __name__ == '__main__':
    main(sys.argv[1] if len(sys.argv) > 1 else '.')
