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
    p.write_text(t)
q = home / "llvm-project/lld/MachO/InputFiles.cpp"
if q.exists():
    x = q.read_text()
    x2 = re.sub(r'(// Swift LLVM fork downstream change start\n)(.*?)(// Swift LLVM fork downstream change end\n)',
                lambda m: m.group(1) + "/* disabled\n" + m.group(2) + "*/\n" + m.group(3), x, count=1, flags=re.S)
    print("patch2 changed", x2 != x)
    q.write_text(x2)
