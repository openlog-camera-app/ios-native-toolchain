#!/usr/bin/env python3
"""Remove `macro` declarations from .swiftinterface files.

The on-device frontend is built without SWIFT_BUILD_SWIFT_SYNTAX, so any
`macro X(...) = #externalMacro(...)` declaration in an interface it reads
aborts the module build with "macros are not supported in this compiler".

A macro declaration can carry attributes on its own line and can be wrapped in
`#if $Macros` blocks, so removing the declaration line alone leaves dangling
attributes, and removing any `#if` block that holds attributes breaks the
declaration the block belongs to.  This script therefore removes, for each
macro declaration, exactly the declaration and the attribute/#if scaffolding
directly above it, then drops conditional blocks that are left empty.
Everything else in the file is left byte-identical.
"""
import re, sys, os

# One level of nested generic arguments, so macro M<T : P<Q>>() is seen as a declaration at all.
decl_re = re.compile(r'(?<![\w.])macro\s+[A-Za-z_]\w*\s*(<[^<>]*(?:<[^<>]*>[^<>]*)*>)?\s*\(')
pp_re = re.compile(r'^\s*#(if|elseif|else|endif)\b')

def is_comment(s):
    t = s.lstrip()
    return t.startswith('//') or t.startswith('/*') or t.startswith('*')

def is_blank(s):
    return s.strip() == ''

def pp_kind(s):
    m = pp_re.match(s)
    return m.group(1) if m else None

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

def decl_end(lines, i):
    """Index one past the last line of the declaration starting at i."""
    ln = lines[i]
    depth = ln.count('(') - ln.count(')')
    open_ = ln.rstrip().endswith(('=', ',', '('))
    i += 1
    while i < len(lines) and (depth > 0 or open_):
        nxt = lines[i]
        depth += nxt.count('(') - nxt.count(')')
        open_ = nxt.rstrip().endswith(('=', ',', '('))
        i += 1
    return i

def attr_start(lines, i):
    """Walk up from a removed declaration to the first line of its attribute scaffolding."""
    j = i - 1
    depth = 0
    while j >= 0:
        ln = lines[j]
        kind = pp_kind(ln)
        if kind == 'endif':
            depth += 1
            j -= 1
            continue
        if kind in ('else', 'elseif'):
            if depth > 0:
                j -= 1
                continue
            break
        if kind == 'if':
            if depth > 0:
                depth -= 1
                j -= 1
                continue
            break
        if is_attr_only(ln):
            j -= 1
            continue
        break
    # If the walk stopped while it still owed an #endif, the scaffolding it collected includes that
    # #endif but not its #if (a decl printed straight after "#endif" with no blank line). Deleting it
    # left the file with an unclosed #if, so abandon the scaffolding and remove only the declaration.
    if depth > 0:
        return i
    return j + 1

iso_use = re.compile(r'=\s*#isolation\b')

def fix_macro_uses(lines):
    """`#isolation` is a macro use, not a builtin literal: without its declaration it fails to
    typecheck. Replace it in default arguments with nil (nonisolated default)."""
    fixed = 0
    out = []
    for ln in lines:
        new, n = iso_use.subn('= nil', ln)
        if n:
            fixed += n
        out.append(new)
    return out, fixed

# An interface is compiled with the flags recorded in its own `swift-module-flags:` line, so a
# module built from an interface is always built at the optimization level Apple recorded (-O).
# Our frontend then reports ERROR(performance_metadata_type) from the SIL performance pass for
# generic calls inside stdlib bodies ("Using type 'Int32' can cause metadata allocation or
# locks") and refuses to build the module. Dropping -O from the recorded flags builds those
# modules unoptimized instead, which is the level our CI compile already proves works.
FLAGS_LINE = re.compile(r'^(//\s*swift-module-flags:.*)$', re.M)
QUERY_FIXED = 0
QUERY_SITES = []
ISO_FIXED = 0
ISO_SITES = []

def drop_recorded_O(text):
    """Recorded flags are what the implicit module build uses, so the client's own flags never reach it.
    Drop the optimization level, and drop -sil-debug-serialization too: that flag puts the module build
    into the Mandatory Debug Serialization pipeline, which traps on the stdlib's SIL
    ("Found unhandled forwarding inst: mark_unresolved_non_copyable_value"). The shipped interface must
    carry neither flag, so it matches the prebuilt binary module we ship next to it."""
    n = 0
    # Dropping a bare -O token that was written as "-Xfrontend -O" left a dangling -Xfrontend that then
    # ate the next flag (-module-name Swift became a positional). Remove the pair together, and cover the
    # whole optimization family the way the on-device patcher already did.
    drop = {'-O', '-Ounchecked', '-Osize', '-sil-debug-serialization'}
    def fix(m):
        nonlocal n
        line = m.group(1)
        toks = line.split(' ')
        out = []
        i = 0
        while i < len(toks):
            if toks[i] == '-Xfrontend' and i + 1 < len(toks) and toks[i + 1] in drop:
                i += 2
                continue
            if toks[i] in drop:
                i += 1
                continue
            out.append(toks[i])
            i += 1
        new_line = ' '.join(out)
        if new_line != line:
            n += 1
            return new_line
        return line
    return FLAGS_LINE.sub(fix, text), n

# The diagnostic the phone hits with no binary module: Swift.swiftinterface builds its version
# accessors as Int32(truncatingIfNeeded: Int(<expr>)), and the generic Int32 initializer is a
# metadata-allocating call, which the SIL performance pass reports as an error ("Using type 'Int32' can
# cause metadata allocation or locks"). There is one of these per version component (major, minor, patch)
# and possibly elsewhere, so the whole shape is rewritten, not a single literal line:
#
#   Int32(truncatingIfNeeded: Int(queryVersion.1))
#   -> Int32(Builtin.truncOrBitCast_Int64_Int32(queryVersion.1._value))
#
# Int._value is a Builtin.Int64, the builtin yields Builtin.Int32, and Int32(Builtin.Int32) is the same
# initializer the interface itself uses in UInt32.init(_truncatingBits:), so every type is exact.
# The lookbehind matters: without it the pattern also matches inside UInt32(...) and MyInt32(...),
# because "Int32(" is a substring of both.
TRUNCATING_INT32 = re.compile(
    r'(?<![A-Za-z0-9_])Int32\(\s*truncatingIfNeeded:\s*Int\(\s*(queryVersion\.\d+)\s*\)\s*\)')
# Any remaining shape is one we must not rewrite: the bitcast is only exact when the operand is an Int
# property (queryVersion.N : Int). Rewriting Int(someInt32) to someInt32._value is a type error, and a
# call or subscript operand is not an Int at all. Detect the leftovers and fail instead of shipping them.
TRUNCATING_ANY = re.compile(r'(?<![A-Za-z0-9_])Int32\(\s*truncatingIfNeeded:\s*Int\(\s*[A-Za-z_][A-Za-z0-9_.]*\s*\)\s*\)')
# Deliberately narrow: a compound operand (Int(_bitCount) &+ growth &* w) is not Int-of-one-name, is
# not a shape this rewrite was ever meant to cover, and must not fail the build.
SWIFT_OWN_INTERFACE = re.compile(r'/Swift\.swiftmodule/[^/]*\.swiftinterface$')


def patch_truncating_int32(text):
    """Rewrites every Int32(truncatingIfNeeded: Int(x)) to the truncating bitcast builtin.
    Returns (text, [(line_number, before, after), ...])."""
    edits = []
    lines = text.split('\n')
    for i, line in enumerate(lines):
        if 'truncatingIfNeeded' not in line:
            continue
        def sub(m):
            return 'Int32(Builtin.truncOrBitCast_Int64_Int32(' + m.group(1) + '._value))'
        new_line, n = TRUNCATING_INT32.subn(sub, line)
        if n:
            edits.append((i + 1, line.strip(), new_line.strip()))
            lines[i] = new_line
    if not edits:
        return text, []
    return '\n'.join(lines), edits


def strip_file(path):
    global ISO_FIXED
    text = open(path, encoding='utf-8', errors='surrogateescape').read()
    text, flagfix = drop_recorded_O(text)
    # Only the stdlib's own interface carries the queryVersion shape. Rewriting it in every interface is
    # an unscoped textual match; anything left over anywhere is reported by main() as a fatal problem.
    if SWIFT_OWN_INTERFACE.search(path):
        text, qvedits = patch_truncating_int32(text)
    else:
        qvedits = []
    if flagfix or qvedits:
        global FLAGS_FIXED, QUERY_FIXED, QUERY_SITES
        FLAGS_FIXED += flagfix
        QUERY_FIXED += len(qvedits)
        for lineno, before, after in qvedits:
            QUERY_SITES.append((path, lineno, before, after))
        open(path, 'w', encoding='utf-8', errors='surrogateescape').write(text)
    lines = text.split('\n')
    # mark [start, end) ranges to delete, widest scaffolding included
    doomed = []
    i = 0
    removed = 0
    while i < len(lines):
        if is_macro_decl(lines[i]):
            end = decl_end(lines, i)
            start = attr_start(lines, i)
            doomed.append((start, end))
            removed += 1
            i = end
            continue
        i += 1
    if not removed:
        # #isolation is declared in the stdlib and used in other modules' interfaces, which carry no
        # macro declaration of their own. Running the use-site fix only after a removal left exactly
        # those modules unpatched, and they then fail to typecheck on device.
        lines, uses = fix_macro_uses(lines)
        if uses:
            ISO_FIXED += uses
            ISO_SITES.append((path, uses))
            print('strip: %s replaced %d #isolation use(s) (no macro decl)' % (path, uses))
            open(path, 'w', encoding='utf-8', errors='surrogateescape').write('\n'.join(lines))
        return 0
    keep = [True] * len(lines)
    for start, end in doomed:
        for k in range(start, end):
            keep[k] = False
    lines = [ln for ln, k in zip(lines, keep) if k]
    lines, uses = fix_macro_uses(lines)
    if uses:
        ISO_FIXED += uses
        ISO_SITES.append((path, uses))
        print('strip: %s replaced %d #isolation use(s)' % (path, uses))
    # drop conditional blocks left with nothing but blanks and comments
    changed = True
    while changed:
        changed = False
        stack, blocks = [], []
        for idx, ln in enumerate(lines):
            kind = pp_kind(ln)
            if kind == 'if':
                stack.append([idx, []])
            elif kind in ('else', 'elseif') and stack:
                stack[-1][1].append(idx)
            elif kind == 'endif' and stack:
                start, mids = stack.pop()
                blocks.append((start, mids, idx))
        for start, mids, end in sorted(blocks, key=lambda b: -b[0]):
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
    open(path, 'w', encoding='utf-8', errors='surrogateescape').write('\n'.join(lines))
    return removed

FLAGS_FIXED = 0

def check(path):
    problems = []
    lines = open(path, encoding='utf-8', errors='surrogateescape').read().split('\n')
    depth = 0
    for n, ln in enumerate(lines, 1):
        kind = pp_kind(ln)
        if kind == 'if':
            depth += 1
        elif kind == 'endif':
            depth -= 1
            if depth < 0:
                problems.append('%s:%d unbalanced #endif' % (path, n))
                depth = 0
        if is_macro_decl(ln):
            problems.append('%s:%d macro decl left' % (path, n))
    if depth:
        problems.append('%s: %d unclosed #if' % (path, depth))
    return problems

def main(root):
    total = files = 0
    problems = []
    leftovers = []
    iso_left = []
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
            for n2, ln in enumerate(open(p, encoding='utf-8', errors='surrogateescape').read().split('\n'), 1):
                if TRUNCATING_ANY.search(ln):
                    leftovers.append('%s:%d %s' % (p, n2, ln.strip()))
                # #isolation is a macro use: an interface that still has one in code fails on device with
                # "macros are not supported in this compiler", which is how AVFoundation failed on v0.7.11.
                if '#isolation' in ln.split('//')[0]:
                    iso_left.append('%s:%d %s' % (p, n2, ln.strip()))
    print('TOTAL removed %d macro decl(s) in %d file(s)' % (total, files))
    print('sdk patch: dropped -O from the recorded module flags in %d interface(s)' % FLAGS_FIXED)
    print('sdk patch: rewrote %d Int32(truncatingIfNeeded:Int(queryVersion.N)) site(s)' % QUERY_FIXED)
    print('sdk patch: fixed %d #isolation use(s) in total (every interface that had one)' % ISO_FIXED)
    for path, lineno, before, after in QUERY_SITES:
        print('  %s:%d  %s  ->  %s' % (path, lineno, before, after))
    for path, count in ISO_SITES:
        print('isolation: %s: %d use(s) rewritten' % (path, count))
    print('isolation: %d interface(s) had #isolation uses' % len(ISO_SITES))
    for pr in problems[:20]:
        print('WARN ' + pr)
    # Loud failures. A silent zero here is how a build ships an unpatched SDK: every one of these has
    # happened for real (no macro decls because the walk root was wrong, a site that stopped matching,
    # a #if left unbalanced by a bad strip).
    fatal = []
    if total == 0:
        fatal.append('no macro declarations found in %s - wrong walk root, or the interface format changed' % root)
    if QUERY_FIXED == 0:
        fatal.append('no Int32(truncatingIfNeeded: Int(...)) site rewritten - the interface text changed')
    if problems:
        fatal.append('%d interface problem(s), first: %s' % (len(problems), problems[0]))
    if iso_left:
        for lo in iso_left[:20]:
            print('WARN #isolation left in ' + lo)
        msg = ('%d #isolation use(s) remain after the patch; every one of them is a "macros are not '
               'supported in this compiler" error on the phone' % len(iso_left))
        # A diagnostic build may go on with these, because the question it is asking (does this compiler
        # version still trap on this package) does not depend on them. It must never be a quiet pass: the
        # override is named in the log, and a shipped subset is built without it.
        if os.environ.get('STRIP_ALLOW_ISOLATION_LEFTOVER') == '1':
            print('OVERRIDE STRIP_ALLOW_ISOLATION_LEFTOVER=1: going on with ' + msg)
        else:
            fatal.append(msg)
    if leftovers:
        for lo in leftovers[:10]:
            print('WARN unhandled truncatingIfNeeded site: ' + lo)
        # In the stdlib's own interface a site we cannot rewrite is a regression: the rewrite exists for a
        # shape we know is there. In another module it is a shape we have never seen fail, so it is loud
        # but not fatal.
        own = [lo for lo in leftovers if SWIFT_OWN_INTERFACE.search(lo.split(':')[0])]
        if own:
            fatal.append('%d Int32(truncatingIfNeeded: ...) site(s) in the stdlib interface were not '
                         'rewritten; the operand is not a queryVersion.N Int' % len(own))
    if fatal:
        for f in fatal:
            print('FATAL ' + f)
        sys.exit(2)

if __name__ == '__main__':
    main(sys.argv[1] if len(sys.argv) > 1 else '.')
