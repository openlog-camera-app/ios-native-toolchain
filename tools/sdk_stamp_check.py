#!/usr/bin/env python3
"""Fail when an SDK subset's Swift interfaces and the binary modules beside them come from different compilers.

Why this exists: the subset that shipped for two days held Xcode 16.4's iOS 18.5 interfaces next to Apple's
6.2.4 binary modules. Nothing compared the two, so every compile judged the module "out of date", rebuilt the
interface, and the 6.2.4 compiler then refused the SDK outright ("the SDK is built with 'Apple Swift version
6.1.2 effective-5.10 ..."). This check is the missing comparison.

usage: sdk_stamp_check.py <sdk.zip> [expected-major.minor.patch]
exit 0 = consistent, 1 = mixed or unexpected, 2 = could not read the zip
"""
import collections
import re
import sys
import zipfile

IFACE_STAMP = re.compile(rb"// swift-compiler-version: .*?Swift version (\d+\.\d+(?:\.\d+)?)")
MOD_STAMP = re.compile(rb"(?:Apple )?Swift version (\d+\.\d+(?:\.\d+)?) \(([^)\x00]{0,90})\)")


def norm(v):
    parts = (v.split(".") + ["0", "0"])[:3]
    return ".".join(parts)


def minor(v):
    """major.minor only.

    Apple itself ships 6.2.0 interfaces beside 6.2.4 binary modules in the iOS 26.2 SDK, so a patch-level
    difference is normal and must not fail the build. What must never happen is two different minor versions,
    which is what the shipped subset had: 6.1.2 interfaces beside 6.2.4 modules, from two different Xcodes.
    """
    return ".".join(v.split(".")[:2])


def main(argv):
    if len(argv) < 2:
        print("usage: sdk_stamp_check.py <sdk.zip> [expected-version]")
        return 2
    path = argv[1]
    expected = norm(argv[2]) if len(argv) > 2 and argv[2] else None
    try:
        z = zipfile.ZipFile(path)
    except Exception as exc:  # noqa: BLE001 - any read failure is the same verdict
        print("STAMP_CHECK unreadable: %s" % exc)
        return 2

    iface_versions = collections.Counter()
    mod_versions = collections.Counter()
    mismatched = []
    interface_only = []
    module_only = []
    checked = 0
    names = set(z.namelist())

    for name in sorted(names):
        if not name.endswith("-apple-ios.swiftinterface"):
            continue
        try:
            head = z.read(name)[:4096]
        except Exception:  # noqa: BLE001
            continue
        m = IFACE_STAMP.search(head)
        if not m:
            print("   no compiler stamp: %s" % name)
            continue
        iver = norm(m.group(1).decode())
        iface_versions[iver] += 1
        sibling = name[: -len(".swiftinterface")] + ".swiftmodule"
        if sibling not in names:
            interface_only.append(name)
            continue
        checked += 1
        blob = z.read(sibling)
        mm = MOD_STAMP.search(blob)
        if not mm:
            print("   no compiler stamp in the module beside %s" % name)
            continue
        mver = norm(mm.group(1).decode())
        mod_versions[mver] += 1
        if minor(mver) != minor(iver):
            mismatched.append((name, iver, mver, mm.group(2).decode("utf-8", "replace").strip()))

    for name in sorted(names):
        if name.endswith("-apple-ios.swiftmodule"):
            iface = name[: -len(".swiftmodule")] + ".swiftinterface"
            if iface not in names:
                module_only.append(name)

    print("STAMP_CHECK %s" % path)
    print("   interfaces: %d  with a binary module: %d  interface-only: %d  module-without-interface: %d"
          % (sum(iface_versions.values()), checked, len(interface_only), len(module_only)))
    print("   interface stamps: %s" % dict(iface_versions))
    print("   module stamps:    %s" % dict(mod_versions))
    bad = 0
    for name, iver, mver, full in mismatched:
        print("   MIXED %s interface=%s module=%s (%s)" % (name, iver, mver, full))
        bad += 1
    if expected:
        # A subset can legitimately ship binary modules and no interfaces at all: Xcode 26.3's iOS SDK has no
        # Swift interfaces, so the module is the only artefact there is. Check whichever half exists.
        checked_versions = iface_versions if iface_versions else mod_versions
        if not checked_versions:
            print("   no interfaces and no modules to check")
            bad += 1
        off = [(ver, cnt) for ver, cnt in checked_versions.items() if minor(ver) != minor(expected)]
        for ver, cnt in off:
            print("   UNEXPECTED stamp %s (%d files), expected %s" % (ver, cnt, expected))
            bad += 1
        if not off:
            print("   every artefact present is %s, as expected" % expected)
    if module_only and not interface_only:
        print("   %d modules ship with no interface beside them: expected for an Xcode 26 SDK, not a fault"
              % len(module_only))
    for name in interface_only[:12]:
        print("   interface-only: %s" % name)
    if len(interface_only) > 12:
        print("   ... and %d more interface-only" % (len(interface_only) - 12))
    if bad:
        print("STAMP_CHECK FAIL")
        return 1
    print("STAMP_CHECK OK")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
