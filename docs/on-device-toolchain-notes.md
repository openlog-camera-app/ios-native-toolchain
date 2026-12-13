# On-device toolchain notes

Hard-won facts about building and linking Swift and C on an iPhone with our own frontend and linker.
Each entry is a failure we actually hit, what caused it, and where the fix lives. Read this before changing
the link line or the SDK subset.

## Linking

### `__isPlatformVersionAtLeast` is undefined

Symptom, at link time on the device:

```
ld64.lld: error: undefined symbol: ___isPlatformVersionAtLeast
referenced by swift-module.o:(symbol _$ss31_stdlib_isOSVersionAtLeast_AEICyBi1_Bw_BwBwtF+0x20)
```

Cause, established from the iPhoneOS SDK itself:

- No stub anywhere in the SDK declares `__isPlatformVersionAtLeast`. The SDK has no `usr/lib/system`
  directory at all, so there is no `libsystem_platform` stub either.
- `libswiftCore.tbd` declares `_stdlib_isOSVersionAtLeast`, and the stdlib's availability helper is
  inlinable, so its body is compiled into the app's own object, where it calls that C function.
- The provider is compiler-rt. clang adds `libclang_rt.ios.a` to every device link implicitly. We call
  `ld64.lld` directly, so nothing adds it.

Fix: `tools/build_sdk.sh` copies `$TC/lib/clang/*/lib/darwin/libclang_rt.ios.a` into the subset at
`clang/lib/darwin`, and both link paths (`ProjectBuilder`, `NativeBuilder`) add
`-L <sdk>/clang/lib/darwin -lclang_rt.ios` after the objects. The build log proves the archive defines the
symbol with `nm` rather than assuming it.

Do not hand-write an availability function to satisfy this. A guess about the OS version is a correctness
bug wearing a fix's clothes.

### The Swift runtime libraries have to be named

We invoke the frontend and the linker ourselves, so the libraries a driver would have added must be named on
the link line: `-lswiftCore`, `-lswift_Concurrency`, `-lswiftos`, `-lswiftObjectiveC`, `-lswiftDispatch`,
`-lswiftDarwin`, plus `libswift<Framework>` for every framework the project links, each only when the SDK
actually has that stub. `-L <sdk>/usr/lib/swift` and `-rpath /usr/lib/swift` go with them. The device log
prints `swift runtime libs linked: ...` so this can be checked from a log.

### Frameworks need a search path, and some stubs are somewhere else

`-F <sdk>/System/Library/Frameworks` is required; without it every `-framework`, including the ones Swift
autolinks, fails as "auto-linked framework not found".

Several frameworks keep their stub only under `System/Cryptexes/OS/System/Library/Frameworks` in the SDK
(WebKit, JavaScriptCore, SafariServices, AuthenticationServices, BrowserKit). `build_sdk.sh` copies the real
stub into the normal location and logs `cryptex tbd: <name>`. `AudioUnit` and `CoreAudioTypes` have no stub
anywhere and get an empty one; they are type-only.

### Ad-hoc signature

`ld64.lld` only ad-hoc signs arm64 macOS and simulator output, so a device link produces a binary with no
`LC_CODE_SIGNATURE`. Both links pass `-adhoc_codesign -headerpad_max_install_names`: the first puts a
signature there, the second leaves room for a sideload tool to replace it.

## Swift interface patching

The device builds modules from the SDK's `.swiftinterface` files, so those files are patched at SDK build
time by `tools/strip_macros.py`. It fails loudly: zero macro declarations, zero rewritten sites, a leftover
`#isolation`, a leftover `Int32(truncatingIfNeeded:)` in the stdlib interface, or any interface problem all
exit non-zero. Keep it that way; a silent no-op here ships an unpatched SDK and the failure only appears on
the phone.

- Macro declarations are removed because the frontend has no swift-syntax.
- `#isolation` uses are rewritten to `nil` **in every interface**, not only in files that also declared a
  macro. `_Concurrency` and `AVFoundation` were the ones that mattered: 54 uses between them.
- `Int32(truncatingIfNeeded: Int(queryVersion.N))` is rewritten to the truncating bitcast builtin, only in
  the stdlib's own interface, and only when the operand is exactly `queryVersion.N`. Any other shape is
  reported and fails the build rather than being rewritten into a type error.
- `-O` and `-sil-debug-serialization` are dropped from the recorded module flags. Never add
  `-sil-debug-serialization` anywhere: it puts the module build into the Mandatory Debug Serialization
  pipeline, which traps on the stdlib's SIL.

## Modules

- Binary Swift modules built by Xcode's own frontend crash our loader on device. Only a module built by our
  compiler can ship, so app builds are dispatched with `no_modules=1` (interfaces only) unless a host
  frontend is supplied.
- The self-check probes each shipped module separately, drops only the module the loader rejects, and treats
  a failure with no loader diagnostic as inconclusive rather than a rejection.

## Build scripts

Every check in `tools/*.sh` exists because a green build once lied:

- Capture `$?` immediately after the command. `PIPESTATUS` read after a `grep`/`tail` reports that pipeline's
  status, not the build's, and a script that never exits non-zero reports success for a failed compile.
- `grep` that finds nothing returns 1; under `pipefail` that fails the pipeline. Diagnostics use `|| true`,
  build steps do not.
- A dependency in the argument list is not a check: an empty or wrong artifact, a zero-module install, a
  no-op patch and a link that wrote no executable all have to fail explicitly.

## Where the Swift compiler framework lives

The app ships the Swift frontend as `Frameworks/odswift.framework`, built by `swiftfront` (stage B: LLVM and
Clang for iOS, stage C: the Swift frontend) and linked into the framework by `swiftlink`. The app build takes
it from the `lt` artifact, so an expired `lt` blocks a release even when nothing about the toolchain changed.

- `swfront-ios` and `lt` are kept 90 days, which is the maximum. The toolchain takes hours to rebuild, so a
  short retention turns a storage saving into an afternoon of build time.
- **Every published IPA contains a copy of the compiler that built it**, at
  `Payload/NativeIPA.app/Frameworks/odswift.framework`. That is the same framework `lt` carries, so a released
  IPA is a working fallback source for the app build: extract those entries and re-zip them as
  `odswift.framework.zip`. Each release publishes that zip as its own private asset for exactly this reason.
- The framework is also published as a public release asset, `toolchain-framework-v0.7.18/odswift.framework.zip`, and the app build can take it from there with `framework_url` instead of an `lt` artifact. It is public because it is our own compiled code from the open-source swift and LLVM projects (Apache-2.0 with the Swift runtime library exception), linking Apple's Foundation at runtime but containing no Apple SDK files, headers, stubs or libraries. The IPAs stay in the private repo, because those do contain SDK material. Do not treat this framework as SDK-derived when deciding where it may go.
- Stage B and stage C can run as two dispatches (`stage: b` then `stage: c` with `b_run`), so a stage that
  runs long cannot consume the other's six-hour budget.
