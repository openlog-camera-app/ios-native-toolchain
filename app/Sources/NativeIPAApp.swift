import SwiftUI
import UniformTypeIdentifiers

@main
struct NativeIPAApp: App {
    init() {
        // Before anything can compile: a signal inside the in-process compiler must leave a line in the log,
        // because a silent exit is indistinguishable from a jetsam kill and the two need opposite fixes.
        CrashMarker.install()
    }
    @StateObject private var store = RecentStore()
    var body: some Scene {
        WindowGroup { HomeView().environmentObject(store) }
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: [url], applicationActivities: nil) }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

enum Style {
    static let gradient = LinearGradient(colors: [Color(red: 0.28, green: 0.36, blue: 0.97), Color(red: 0.56, green: 0.27, blue: 0.90)], startPoint: .topLeading, endPoint: .bottomTrailing)
    static let card = Color(.secondarySystemGroupedBackground)
    static let bg = Color(.systemGroupedBackground)
}

struct Card<Content: View>: View {
    let content: Content
    init(@ViewBuilder _ c: () -> Content) { content = c() }
    var body: some View {
        content.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(Style.card).clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

struct PrimaryButtonStyle: ButtonStyle {
    var enabled = true
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.headline).foregroundColor(.white).frame(maxWidth: .infinity).padding(.vertical, 14)
            .background(Group { if enabled { Style.gradient } else { Color.gray.opacity(0.4) } })
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

struct HomeView: View {
    @EnvironmentObject var store: RecentStore
    @State private var url = ""
    @State private var token = ""
    @State private var showImporter = false
    @State private var showSnippet = false
    @State private var session: BuildSession?
    @State private var shareURL: URL?
    @State private var showLogs = false
    @State private var lastLog: RunLogFile?
    @State private var crashLine: String?

    var validURL: Bool { !ProjectImport.githubZipURLs(url).isEmpty }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 18) {
                    header
                    inputCard
                    toolchainCard
                    logsCard
                    recents
                }.padding(16)
            }
            .background(Style.bg.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { showSnippet = true } label: { Label("Snippet", systemImage: "chevron.left.forwardslash.chevron.right") }
                }
            }
        }
        .navigationViewStyle(.stack)
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.zip]) { res in
            if case .success(let u) = res { run(.zip(u)) }
        }
        .sheet(isPresented: $showSnippet) { SnippetEditorView() }
        .sheet(item: $shareURL) { ShareSheet(url: $0) }
        .sheet(isPresented: $showLogs) { LogsView() }
        .fullScreenCover(item: $session) { s in BuildView(session: s, onClose: { session = nil; refreshLogs() }) }
        .onAppear { applyDemo(); refreshLogs() }
    }

    /// The last run's evidence, read at launch. A crash ends this app without an alert, so the log has to be
    /// findable from the home screen after the fact: this row is that way in, and the Files app sees the same
    /// folder.
    var logsCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                Label("Last run log", systemImage: "doc.text.magnifyingglass").font(.headline)
                if let f = lastLog {
                    Text(f.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text("\(ByteCountFormatter.string(fromByteCount: Int64(f.size), countStyle: .file)) · \(f.modified.formatted(date: .abbreviated, time: .standard))")
                        .font(.caption).foregroundColor(.secondary)
                } else {
                    Text("No build has run yet. Every build writes its log here as it goes.")
                        .font(.caption).foregroundColor(.secondary)
                }
                if let c = crashLine {
                    Label("The last run ended on a signal (\(c)). The newest log is the run that died.", systemImage: "exclamationmark.octagon.fill")
                        .font(.caption).foregroundColor(.red)
                }
                Button { showLogs = true } label: {
                    Label("Open logs and share", systemImage: "square.and.arrow.up")
                        .font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 12)
                        .background(Color(.tertiarySystemGroupedBackground)).clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }.buttonStyle(.plain)
            }
        }
    }

    func refreshLogs() {
        lastLog = RunLogs.newestBuildLog
        crashLine = RunLogs.lastRunCrashLine.map { $0.replacingOccurrences(of: "CRASH ", with: "") }
    }

    var header: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Style.gradient).frame(width: 56, height: 56)
                Image(systemName: "hammer.fill").font(.system(size: 26, weight: .semibold)).foregroundColor(.white)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("Native IPA").font(.system(size: 28, weight: .bold, design: .rounded))
                Text("Build iOS apps on this iPhone").font(.subheadline).foregroundColor(.secondary)
            }
            Spacer()
        }.padding(.top, 4)
    }

    var inputCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                Label("New build", systemImage: "plus.app").font(.headline)
                HStack(spacing: 8) {
                    Image(systemName: "link").foregroundColor(.secondary)
                    TextField("github.com/owner/repo", text: $url)
                        .textInputAutocapitalization(.never).disableAutocorrection(true).keyboardType(.URL)
                    if url.isEmpty {
                        Button("Paste") { if let s = UIPasteboard.general.string { url = s.trimmingCharacters(in: .whitespacesAndNewlines) } }.font(.subheadline.weight(.semibold))
                    } else {
                        Button { url = "" } label: { Image(systemName: "xmark.circle.fill").foregroundColor(.secondary) }
                    }
                }
                .padding(12).background(Color(.tertiarySystemGroupedBackground)).clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                if !url.isEmpty && !validURL {
                    Text("Use a GitHub repo link, like https://github.com/owner/repo").font(.footnote).foregroundColor(.orange)
                }
                DisclosureGroup("Private repository token") {
                    SecureField("GitHub token (optional)", text: $token).textInputAutocapitalization(.never)
                        .padding(10).background(Color(.tertiarySystemGroupedBackground)).clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    Text("Only used to download this repo. Not stored.").font(.caption).foregroundColor(.secondary)
                }.font(.subheadline)
                Button { run(.github(url, token)) } label: { Label("Build from GitHub", systemImage: "arrow.down.to.line") }
                    .buttonStyle(PrimaryButtonStyle(enabled: validURL)).disabled(!validURL)
                Button { showImporter = true } label: {
                    Label("Import a .zip from Files", systemImage: "folder").font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 12)
                        .background(Color(.tertiarySystemGroupedBackground)).clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }.buttonStyle(.plain)
            }
        }
    }

    var toolchainCard: some View {
        let tc = Toolchain.shared
        return Card {
            HStack(spacing: 10) {
                Image(systemName: tc.available ? "checkmark.seal.fill" : "exclamationmark.triangle.fill").foregroundColor(tc.available ? .green : .orange).font(.title3)
                VStack(alignment: .leading, spacing: 2) {
                    Text(tc.available ? "Compiler ready" : "Compiler not available").font(.subheadline.weight(.semibold))
                    Text(tc.available ? "clang + lld on device, SDK iOS \(SDKManager.sdkVersion)\(SDKManager.ready ? "" : " (unpacks on first build)")" : (tc.loadError ?? ""))
                        .font(.caption).foregroundColor(.secondary)
                }
                Spacer()
            }
        }
    }

    var recents: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !store.items.isEmpty {
                Text("Recent").font(.title3.weight(.bold)).padding(.top, 4)
                VStack(spacing: 0) {
                    ForEach(Array(store.items.enumerated()), id: \.element.id) { idx, r in
                        RecentRow(r: r)
                            .contentShape(Rectangle())
                            .onTapGesture { if let u = RecentStore.ipaURL(r) { shareURL = u } else { rebuild(r) } }
                            .contextMenu {
                                Button { rebuild(r) } label: { Label("Build again", systemImage: "arrow.clockwise") }
                                if let u = RecentStore.ipaURL(r) { Button { shareURL = u } label: { Label("Share IPA", systemImage: "square.and.arrow.up") } }
                                Button(role: .destructive) { store.remove(r) } label: { Label("Remove", systemImage: "trash") }
                            }
                        if idx < store.items.count - 1 { Divider().padding(.leading, 56) }
                    }
                }.background(Style.card).clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                Text("Tap to share the IPA, touch and hold to build again.").font(.caption).foregroundColor(.secondary)
            }
        }
    }

    func rebuild(_ r: RecentBuild) {
        if r.source.hasPrefix("http") { url = r.source; run(.github(r.source, "")) } else { showImporter = true }
    }

    /// Screenshots of the log screens need files to list, and a fresh simulator has none.
    func seedDemoLogs() {
        let dir = RunLogs.directory
        let newest = dir.appendingPathComponent("build-20261223-101500.log")
        let older = dir.appendingPathComponent("build-20261222-184000.log")
        let body = "run 2026-12-23T10:15:00Z ios 18.6 app 0.1 log build-20261223-101500.log\n"
            + "download https://codeload.github.com/apple/swift-log/zip/refs/tags/1.6.4\n"
            + "extracted 128 entries\n"
            + "project: swift-log [spm] bundle=com.apple.swift-log; 34 Swift file(s)\n"
            + "clang Sources/Logging/Logger.swift\n"
            + "clang Sources/Logging/LogHandler.swift\n"
        try? body.write(to: newest, atomically: true, encoding: .utf8)
        try? ("run 2026-12-22T18:40:00Z ios 18.6 app 0.1 log build-20261222-184000.log\n"
            + "download https://github.com/kouky/iOS-SpriteKit-Pong\n"
            + "compiled 4 file(s) in 1.25s\n").write(to: older, atomically: true, encoding: .utf8)
        try? ("RUN 2026-12-23T10:15:00Z\n"
            + "MARK stack requested=67108864 actual=67108864\n"
            + "CRASH signal=11\n")
            .write(to: dir.appendingPathComponent(RunLogs.crashMarkerName), atomically: true, encoding: .utf8)
    }

    func run(_ src: BuildSource) {
        let s = BuildSession(); session = s
        s.start(src, store: store)
    }

    func applyDemo() {
        let a = CommandLine.arguments
        guard let i = a.firstIndex(of: "-uidemo"), a.count > i + 1 else { return }
        let mode = a[i + 1]
        if store.items.isEmpty || mode != "home" {
            store.items = [
                RecentBuild(name: "Sample", source: "https://github.com/openlog-camera-app/sample-objc-app", date: Date().addingTimeInterval(-300), ok: true, ipaFile: "Sample.ipa", size: 18549),
                RecentBuild(name: "pong", source: "https://github.com/kouky/iOS-SpriteKit-Pong", date: Date().addingTimeInterval(-86400), ok: false, ipaFile: nil),
            ]
        }
        if mode == "snippet" { showSnippet = true }
        if mode == "logs" { seedDemoLogs(); refreshLogs(); showLogs = true }
        if ["running", "success", "error"].contains(mode) { session = BuildSession.demo(mode) }
    }
}

extension URL: Identifiable { public var id: String { absoluteString } }

struct RecentRow: View {
    let r: RecentBuild
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: r.ok ? "checkmark.circle.fill" : "xmark.octagon.fill").foregroundColor(r.ok ? .green : .red).font(.title2).frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(r.name).font(.body.weight(.semibold)).lineLimit(1)
                Text(r.source.replacingOccurrences(of: "https://github.com/", with: "")).font(.caption).foregroundColor(.secondary).lineLimit(1)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(r.date, style: .relative).font(.caption).foregroundColor(.secondary)
                if r.ok { Text(ByteCountFormatter.string(fromByteCount: Int64(r.size), countStyle: .file)).font(.caption2).foregroundColor(.secondary) }
            }
            Image(systemName: r.ok ? "square.and.arrow.up" : "arrow.clockwise").foregroundColor(.accentColor).font(.footnote)
        }.padding(.horizontal, 14).padding(.vertical, 12)
    }
}
