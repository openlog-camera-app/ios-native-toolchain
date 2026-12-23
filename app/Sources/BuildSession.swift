import SwiftUI
import UIKit

enum StepState { case pending, active, done, failed }

struct BuildStep: Identifiable {
    let id: Int
    let title: String
    let icon: String
    var detail: String = ""
    var state: StepState = .pending
}

struct RecentBuild: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var source: String       // GitHub URL or "zip: name"
    var date: Date
    var ok: Bool
    var ipaFile: String?     // file name in Documents
    var size: Int = 0
}

final class RecentStore: ObservableObject {
    @Published var items: [RecentBuild] = []
    private let key = "recent-builds-v1"
    init() {
        if let d = UserDefaults.standard.data(forKey: key), let v = try? JSONDecoder().decode([RecentBuild].self, from: d) { items = v }
    }
    func add(_ r: RecentBuild) {
        items.removeAll { $0.source == r.source }
        items.insert(r, at: 0)
        if items.count > 12 { items = Array(items.prefix(12)) }
        save()
    }
    func remove(_ r: RecentBuild) { items.removeAll { $0.id == r.id }; save() }
    private func save() { if let d = try? JSONEncoder().encode(items) { UserDefaults.standard.set(d, forKey: key) } }
    static func ipaURL(_ r: RecentBuild) -> URL? {
        guard let f = r.ipaFile else { return nil }
        let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent(f)
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }
}

enum BuildSource {
    case github(String, String)   // url, token
    case zip(URL)
    var label: String {
        switch self {
        case .github(let u, _): return u
        case .zip(let u): return "zip: " + u.lastPathComponent
        }
    }
}

final class BuildSession: ObservableObject, Identifiable {
    let id = UUID()
    @Published var steps: [BuildStep] = [
        BuildStep(id: 0, title: "Import", icon: "arrow.down.circle"),
        BuildStep(id: 1, title: "Analyze project", icon: "doc.text.magnifyingglass"),
        BuildStep(id: 2, title: "Compile", icon: "hammer"),
        BuildStep(id: 3, title: "Link and package", icon: "shippingbox"),
    ]
    @Published var log = ""
    @Published var projectName = "Project"
    @Published var progress: Double = 0
    @Published var finished = false
    @Published var error: String?
    @Published var ipaURL: URL?
    @Published var ipaSize = 0
    @Published var elapsed: TimeInterval = 0
    /// True from the moment a build starts until it finishes or fails. While it is true the screen is kept
    /// awake: iOS suspends the whole process when the screen locks, which kills the in-process compiler
    /// mid-call, so a locked screen used to look exactly like a build that stopped for no reason.
    @Published var running = false
    var source: BuildSource?
    /// The build log is also written to a file as it is produced. It used to live only in memory, so a run that
    /// was cancelled or that crashed left nothing behind and a 20-minute device run's evidence was lost. The file
    /// sits in Documents, which the app already exposes to the Files app (UIFileSharingEnabled and
    /// LSSupportsOpeningDocumentsInPlace in project.base.yml).
    let logFileURL: URL = RunLogs.newBuildLogURL()
    /// One descriptor, open for the life of the session, written with write(2) on every line. The log used to be
    /// reopened per line through FileHandle and, on a failure, the closing ERROR line was never written at all.
    private lazy var logWriter = RunLogWriter(url: logFileURL)
    private func appendToLogFile(_ line: String) {
        logWriter.append(line)
    }
    deinit {
        // The flag is process-wide. If this session is torn down while a build is still running, the screen
        // must not stay awake for the rest of the app's life.
        DispatchQueue.main.async { UIApplication.shared.isIdleTimerDisabled = false }
    }

    private var total = 0
    private var seen = Set<String>()
    private var t0 = Date()
    private var phase = 0

    func set(_ i: Int, _ s: StepState, _ d: String? = nil) {
        steps[i].state = s
        if let d { steps[i].detail = d }
    }

    /// Maps pipeline log lines onto steps. Called on the main thread.
    func handle(_ line: String) {
        appendToLogFile(line)
        log += line + "\n"
        if line.hasPrefix("download") { set(0, .active, "Downloading repository") ; progress = 0.05 }
        else if line.hasPrefix("extracted") { set(0, .done, line.replacingOccurrences(of: "extracted ", with: "Unpacked ")); set(1, .active); progress = 0.15 }
        else if line.hasPrefix("project:") {
            let body = line.replacingOccurrences(of: "project: ", with: "")
            if let n = body.range(of: #"(\d+) C/ObjC"#, options: .regularExpression), let v = Int(body[n].split(separator: " ")[0]) { total = v }
            if let r = body.range(of: #"^[^\[]+"#, options: .regularExpression) { projectName = String(body[r]).trimmingCharacters(in: .whitespaces) }
            set(0, .done); set(1, .done, body); set(2, .active, total > 0 ? "0 of \(total) files" : ""); progress = 0.25
        }
        else if line.hasPrefix("clang ") {
            let name = line.split(separator: " ").dropFirst().first.map(String.init) ?? ""
            seen.insert(name)
            if steps[1].state != .done { set(1, .done) }
            set(2, .active, "\(seen.count) of \(max(total, seen.count)) files")
            progress = 0.25 + 0.55 * Double(seen.count) / Double(max(total, 1))
        }
        else if line.hasPrefix("compiled ") { set(2, .done, line.replacingOccurrences(of: "compiled ", with: "")); set(3, .active, "Linking"); progress = 0.85 }
        // The SDK warm-up is the one-time clang importer cost: minutes of silence on the first build after
        // installing. Show it as a named step with the elapsed time, so "still working" cannot be mistaken for
        // the stall it used to look like.
        else if line.hasPrefix("sdk warmup: preparing") {
            set(2, .active, "Preparing libraries, first time only - safe to close, progress is kept"); progress = max(progress, 0.18)
        }
        else if line.hasPrefix("sdk warmup: still preparing") {
            let secs = line.range(of: #"[0-9]+s elapsed"#, options: .regularExpression).map { String(line[$0]) } ?? "working"
            // "sdk warmup: still preparing Foundation: 120s elapsed, ..." - name the library so the step shows
            // movement even when the count does not.
            var what = "libraries"
            if let r = line.range(of: "still preparing "), let c = line.range(of: ":", range: r.upperBound..<line.endIndex) {
                what = String(line[r.upperBound..<c.lowerBound])
            }
            set(2, .active, "Preparing \(what) - \(secs) - safe to close, progress is kept"); progress = max(progress, 0.18)
        }
        else if line.hasPrefix("sdk warmup: preparing ") {
            var what = "libraries"
            if let r = line.range(of: "preparing "), let c = line.range(of: " (", range: r.upperBound..<line.endIndex) {
                what = String(line[r.upperBound..<c.lowerBound])
            }
            set(2, .active, "Preparing \(what) - safe to close, progress is kept"); progress = max(progress, 0.18)
        }
        else if line.hasPrefix("sdk warmup: module cache after") {
            set(2, .active, "Libraries ready, compiling packages"); progress = max(progress, 0.22)
        }
        else if (line.hasPrefix("asset catalog") || line.hasPrefix("note:")) && steps[2].state == .done { set(3, .active, "Packaging resources"); progress = 0.92 }
        else if line.hasPrefix("IPA written") { set(3, .done, line.replacingOccurrences(of: "IPA written: ", with: "")); progress = 1 }
    }

    func start(_ src: BuildSource, store: RecentStore) {
        source = src; t0 = Date()
        running = true
        UIApplication.shared.isIdleTimerDisabled = true
        // First line of the file, so a log found after a crash says which run it is and on what system.
        let stamp = ISO8601DateFormatter().string(from: Date())
        appendToLogFile("run \(stamp) ios \(UIDevice.current.systemVersion) app \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?") log \(logFileURL.lastPathComponent)")
        handle("build running: the screen is kept awake until this finishes. iOS suspends the app if you switch away, and the build stops there.")
        let line: (String) -> Void = { [weak self] s in DispatchQueue.main.async { self?.handle(s) } }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var dir: URL?
            do {
                let d: URL
                switch src {
                case .github(let url, let tok):
                    let urls = ProjectImport.githubZipURLs(url)
                    if urls.isEmpty { throw ZipError("That is not a GitHub repository link. Use https://github.com/owner/repo") }
                    let (z, used) = try ProjectImport.download(urls: urls, token: tok, log: line)
                    d = try ProjectImport.extract(zip: z, log: line)
                    // The project's own submodules, at the commits it records. A source archive carries the
                    // .gitmodules file and empty directories, nothing else.
                    if let parts = ProjectImport.repositoryParts(from: used) {
                        try Submodules.materialize(dir: d, owner: parts.owner, repo: parts.repo, ref: parts.ref, log: line)
                    }
                case .zip(let picked):
                    let ok = picked.startAccessingSecurityScopedResource(); defer { if ok { picked.stopAccessingSecurityScopedResource() } }
                    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("in-\(UUID().uuidString.prefix(6)).zip")
                    try FileManager.default.copyItem(at: picked, to: tmp)
                    line("download zip from Files")
                    d = try ProjectImport.extract(zip: tmp, log: line)
                }
                dir = d
                let u = try NativeBuilder.buildProject(dir: d, log: line)
                let sz = (try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? Int) ?? 0
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.ipaURL = u; self.ipaSize = sz; self.finished = true; self.progress = 1
                    self.running = false
                    UIApplication.shared.isIdleTimerDisabled = false
                    self.elapsed = Date().timeIntervalSince(self.t0)
                    for i in self.steps.indices where self.steps[i].state != .done { self.steps[i].state = .done }
                    store.add(RecentBuild(name: self.projectName, source: src.label, date: Date(), ok: true, ipaFile: u.lastPathComponent, size: sz))
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.error = error.localizedDescription; self.finished = true
                    self.running = false
                    UIApplication.shared.isIdleTimerDisabled = false
                    self.elapsed = Date().timeIntervalSince(self.t0)
                    if let i = self.steps.firstIndex(where: { $0.state == .active }) { self.steps[i].state = .failed }
                    else if let i = self.steps.firstIndex(where: { $0.state == .pending }) { self.steps[i].state = .failed }
                    self.log += "ERROR: \(error.localizedDescription)\n"
                    // The file is the copy that survives; it must carry the failure line too.
                    self.appendToLogFile("ERROR: \(error.localizedDescription)")
                    store.add(RecentBuild(name: self.projectName == "Project" ? src.label : self.projectName, source: src.label, date: Date(), ok: false, ipaFile: nil))
                }
            }
            if let dir { try? FileManager.default.removeItem(at: dir) }
        }
    }

    // MARK: demo data for UI previews (launch argument -uidemo)
    static func demo(_ mode: String) -> BuildSession {
        let s = BuildSession()
        s.projectName = "Sample"
        let lines = ["download https://codeload.github.com/openlog-camera-app/sample-objc-app/zip/refs/heads/main", "extracted 24 entries",
                     "project: Sample [xcodeproj] bundle=dev.openlog.sampleobjc min iOS 15.0; 4 C/ObjC, 0 Swift, 0 storyboard/xib, 1 asset catalog(s)",
                     "clang AppDelegate.m (ARC)", "clang Counter.m (ARC)", "clang RootViewController.m (ARC)", "clang main.m (ARC)",
                     "compiled 4 file(s) in 1.25s", "asset catalog Assets.xcassets: 1 image set(s), 1 app icon file(s)", "IPA written: Sample.ipa (18549 bytes)"]
        switch mode {
        case "running": for l in lines.prefix(6) { s.handle(l) }
        case "success": for l in lines { s.handle(l) }; s.finished = true; s.ipaSize = 18549; s.elapsed = 3.4; s.ipaURL = URL(fileURLWithPath: "/tmp/Sample.ipa"); for i in s.steps.indices { s.steps[i].state = .done }
        case "error":
            for l in lines.prefix(5) { s.handle(l) }
            s.handle("PlayfieldSceneContactVisitor.m:9:9: fatal error: 'Visitor.h' file not found")
            s.error = "compile failed: PlayfieldSceneContactVisitor.m (rc=1)"; s.finished = true; s.elapsed = 2.1; s.steps[2].state = .failed
        default: break
        }
        return s
    }
}
