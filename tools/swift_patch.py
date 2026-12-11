# Patches from emexlab/LLVM-On-iOS (MIT): needed for the iOS cross stage of Swift's build-script.
import pathlib, re, sys, os
home = pathlib.Path(os.path.expanduser("~/sw"))
p = home / "swift/CMakeLists.txt"
t = p.read_text()
if "nyxian: inject" not in t:
    inj = ('# nyxian: inject CMAKE_Swift_COMPILER_TARGET from SWIFT_HOST_TRIPLE\n'
           'if(DEFINED SWIFT_HOST_TRIPLE AND NOT CMAKE_Swift_COMPILER_TARGET)\n'
           ' set(CMAKE_Swift_COMPILER_TARGET "${SWIFT_HOST_TRIPLE}" CACHE STRING "")\nendif()\n\n')
    t, n = re.subn(r'(^[ \t]*enable_language\(\s*Swift\b)', lambda m: inj + m.group(1), t, count=1, flags=re.M)
    print("patch1 count", n)
    if n == 0:
        print("FATAL patch1 did not apply: no enable_language(Swift in " + str(p))
        sys.exit(1)
    p.write_text(t)
q = home / "llvm-project/lld/MachO/InputFiles.cpp"
if q.exists():
    x = q.read_text()
    if "/* disabled" in x:
        # C++ comments do not nest: wrapping an already-wrapped block leaves a stray */ that breaks the
        # build. The cached ~/sw tree means this runs again on a tree that is already patched.
        print("patch2 already applied")
    else:
        x2 = re.sub(r'(// Swift LLVM fork downstream change start\n)(.*?)(// Swift LLVM fork downstream change end\n)',
                    lambda m: m.group(1) + "/* disabled\n" + m.group(2) + "*/\n" + m.group(3), x, count=1, flags=re.S)
        print("patch2 changed", x2 != x)
        if x2 == x:
            print("FATAL patch2 did not apply: the fork markers are not in " + str(q))
            sys.exit(1)
        q.write_text(x2)
