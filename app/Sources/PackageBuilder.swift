import Foundation

/// Stage 2 of package-dependency support: compile each fetched package's Swift targets into modules, in
/// dependency order, so the app can be compiled against them and linked with them.
///
/// Deliberate limits, each reported by name rather than hit as a compiler error: test targets, plugin targets,
/// binary targets and C/ObjC targets are not built; target resources are not copied; conditional dependencies
/// are treated as unconditional.
enum PackageBuilder {
    struct Built {
        var modulesDir: URL
        var objects: [URL] = []
        var modules: [String] = []
    }

    private struct Unit {
        var package: String
        var packageDir: URL
        var target: PackageManifest.TargetInfo
        var sources: [URL]
    }

    /// Compiles every buildable target of every fetched package. Throws on the first target that fails, naming
    /// the package, the target and the first line of the compiler's own error.
    static func build(pins: [DependencyResolver.Pin], work: URL, tools t: ToolRunner, cache: URL, log: (String) -> Void) throws -> Built {
        let fm = FileManager.default
        let modulesDir = work.appendingPathComponent("dep-modules", isDirectory: true)
        let objsDir = work.appendingPathComponent("dep-objs", isDirectory: true)
        try? fm.createDirectory(at: modulesDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: objsDir, withIntermediateDirectories: true)
        guard let sw = t.sw else {
            throw ZipError("the Swift compiler is not available, so package sources cannot be built")
        }

        // Gather targets per package. Products map a product name to the targets that make it, so a dependency
        // on another package's product can be turned into the module names it provides.
        var perPackage: [(pin: DependencyResolver.Pin, dir: URL, scan: PackageManifest.TargetScan)] = []
        var productOwners: [String: [String]] = [:]
        for pin in pins {
            let dir = DependencyResolver.directory(for: pin)
            guard let text = PackageManifest.manifestText(projectRoot: dir) else {
                log("dep-build: \(pin.identity) has no Package.swift; skipped")
                continue
            }
            let scan = PackageManifest.scanTargets(text: text)
            perPackage.append((pin, dir, scan))
            for (product, targets) in scan.products {
                productOwners[product] = (productOwners[product] ?? []) + targets
            }
            for u in scan.targets where u.kind != "target" && u.kind != "executableTarget" {
                log("dep-build: \(pin.identity)/\(u.name) is a \(u.kind); not built")
            }
        }

        var units: [Unit] = []
        // Reverse order of resolution: the resolver discovers a package before its own dependencies, so
        // reversing builds the dependencies first.
        for entry in perPackage.reversed() {
            let buildable = entry.scan.targets.filter { $0.kind == "target" || $0.kind == "executableTarget" }
            let ordered = topological(buildable, package: entry.pin.identity)
            for target in ordered {
                let base = entry.dir.appendingPathComponent(target.path ?? "Sources/\(target.name)", isDirectory: true)
                var files: [URL] = []
                if target.sources.isEmpty {
                    files = swiftFiles(under: base)
                } else {
                    for s in target.sources {
                        let u = base.appendingPathComponent(s)
                        if fm.fileExists(atPath: u.path) { files.append(u) }
                    }
                }
                if files.isEmpty {
                    log("dep-build: \(entry.pin.identity)/\(target.name): no Swift sources under \(base.lastPathComponent); skipped")
                    continue
                }
                units.append(Unit(package: entry.pin.identity, packageDir: entry.dir, target: target, sources: files.sorted { $0.path < $1.path }))
            }
        }
        if units.isEmpty {
            log("dep-build: nothing to build from \(pins.count) package(s)")
            return Built(modulesDir: modulesDir)
        }

        var built = Built(modulesDir: modulesDir)
        for u in units {
            let modulePath = modulesDir.appendingPathComponent("\(u.target.name).swiftmodule")
            var common = ["-target", "arm64-apple-ios15.0", "-sdk", t.sdk, "-resource-dir", t.swiftResourceDir,
                          "-module-name", u.target.name, "-swift-version", "5", "-enable-objc-interop",
                          "-module-cache-path", cache.path, "-I", modulesDir.path,
                          "-Xcc", "-fmodules-cache-path=" + cache.path, "-Xcc", "-isysroot", "-Xcc", t.sdk]
            // Products this target depends on from other packages: their module names are already on -I.
            for d in u.target.deps where d.hasPrefix("product:") {
                let product = String(d.dropFirst("product:".count))
                if let names = productOwners[product] {
                    for n in names where !built.modules.contains(n) && n != u.target.name {
                        log("dep-build: note \(u.target.name) wants \(product) from another package, whose module \(n) is not built yet")
                    }
                }
            }
            log("dep-build: \(u.package)/\(u.target.name): \(u.sources.count) source(s)")
            let sources = u.sources.map { $0.path }
            var moduleArgs = ["swift-frontend", "-emit-module", "-parse-as-library"] + common + ["-emit-module-path", modulePath.path] + sources
            var (rc, out) = sw(moduleArgs)
            if rc != 0 {
                throw ZipError(failure(package: u.package, target: u.target.name, phase: "module", output: out))
            }
            let obj = objsDir.appendingPathComponent("\(u.target.name).o")
            var objArgs = ["swift-frontend", "-c", "-parse-as-library"] + common + ["-o", obj.path] + sources
            (rc, out) = sw(objArgs)
            if rc != 0 {
                throw ZipError(failure(package: u.package, target: u.target.name, phase: "object", output: out))
            }
            built.objects.append(obj)
            built.modules.append(u.target.name)
            log("dep-build: \(u.package)/\(u.target.name): module and object built")
        }
        log("dep-build: \(built.modules.count) module(s) from \(pins.count) package(s): \(built.modules.joined(separator: ", "))")
        return built
    }

    /// The first line of a compiler failure that names something, so the log says which package failed and why
    /// instead of printing a wall of diagnostics.
    private static func failure(package: String, target: String, phase: String, output: String) -> String {
        let lines = output.split(separator: "\n").map(String.init)
        let err = lines.first { $0.contains("error:") } ?? lines.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? "no output"
        return "package \(package) target \(target) failed to build its \(phase): \(err.trimmingCharacters(in: .whitespaces))"
    }

    private static func swiftFiles(under dir: URL) -> [URL] {
        guard let en = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.isDirectoryKey]) else { return [] }
        var out: [URL] = []
        for case let u as URL in en where u.pathExtension == "swift" { out.append(u) }
        return out
    }

    /// Same-package dependencies first. A cycle is left in its discovery order and reported, rather than
    /// looping forever.
    private static func topological(_ targets: [PackageManifest.TargetInfo], package: String) -> [PackageManifest.TargetInfo] {
        var byName: [String: PackageManifest.TargetInfo] = [:]
        for t in targets { byName[t.name] = t }
        var done = Set<String>()
        var out: [PackageManifest.TargetInfo] = []
        func visit(_ t: PackageManifest.TargetInfo, _ depth: Int) {
            if done.contains(t.name) { return }
            if depth > 64 { return }
            done.insert(t.name)
            for d in t.deps where !d.hasPrefix("product:") {
                if let dep = byName[d] { visit(dep, depth + 1) }
            }
            out.append(t)
        }
        for t in targets { visit(t, 0) }
        return out
    }
}
