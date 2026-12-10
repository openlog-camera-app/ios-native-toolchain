#!/usr/bin/env python3
"""Remove `macro` declarations (and their attribute lines) from .swiftinterface files: the on-device frontend is built without swift-syntax."""
import re, sys, os
decl = re.compile(r'\bmacro\s+[A-Za-z_]\w*\s*(<[^>]*>)?\s*\(')
attr = re.compile(r'^\s*@(available|attached|freestanding|_[A-Za-z]\w*|usableFromInline|inlinable|discardableResult|backDeployed)\b')
total = 0; files = 0
for root, _, names in os.walk(sys.argv[1]):
    for n in names:
        if not n.endswith('.swiftinterface'): continue
        p = os.path.join(root, n)
        lines = open(p, encoding='utf-8', errors='surrogateescape').read().split('\n')
        out = []; removed = 0
        for ln in lines:
            if decl.search(ln) and ('#externalMacro' in ln or ln.rstrip().endswith(')') or '=' in ln) and not ln.lstrip().startswith('//'):
                removed += 1
                # drop attribute-only lines directly above
                while out and attr.match(out[-1]) and not re.search(r'\b(func|struct|class|enum|var|let|protocol|extension|init|typealias|case)\b', out[-1]):
                    out.pop()
                continue
            out.append(ln)
        if removed:
            open(p, 'w', encoding='utf-8', errors='surrogateescape').write('\n'.join(out))
            total += removed; files += 1
            print(f'{p}: removed {removed} macro decl(s)')
print(f'TOTAL removed {total} in {files} file(s)')
