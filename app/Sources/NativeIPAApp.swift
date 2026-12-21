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

    var validURL: Bool { !ProjectImport.githubZipURLs(url).isEmpty }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 18) {
                    header
                    inputCard
                    toolchainCard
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
        .fullScreenCover(item: $session) { s in BuildView(session: s, onClose: { session = nil }) }
        .onAppear { applyDemo() }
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
