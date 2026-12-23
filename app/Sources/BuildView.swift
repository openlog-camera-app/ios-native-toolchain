import SwiftUI

struct BuildView: View {
    @ObservedObject var session: BuildSession
    var onClose: () -> Void
    @State private var showShare = false
    @State private var showLogShare = false
    @State private var showLogs = false
    @State private var logOpen = false
    @State private var copied = false

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 16) {
                    summary
                    stepsCard
                    if let e = session.error { errorCard(e) }
                    if session.finished && session.error == nil { successCard }
                    logCard
                }.padding(16)
            }
            .background(Style.bg.ignoresSafeArea())
            .navigationTitle(session.projectName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button(session.finished ? "Done" : "Hide") { onClose() }
                }
            }
        }
        .navigationViewStyle(.stack)
        .sheet(isPresented: $showShare) { if let u = session.ipaURL { ShareSheet(url: u) } }
        .sheet(isPresented: $showLogShare) { ShareSheet(url: session.logFileURL) }
        .sheet(isPresented: $showLogs) { LogsView() }
        .onAppear { if session.error != nil { logOpen = true } }
    }

    var summary: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(title).font(.headline)
                    Spacer()
                    if !session.finished { ProgressView() }
                }
                ProgressView(value: session.progress).tint(session.error != nil ? .red : .accentColor)
                if let s = session.source { Text(s.label).font(.caption).foregroundColor(.secondary).lineLimit(1) }
                if !session.finished {
                    Label("Keep this screen open. iOS suspends the app if you switch away, and the build stops there.", systemImage: "sun.max")
                        .font(.caption).foregroundColor(.secondary)
                }
            }
        }
    }

    var title: String {
        if session.error != nil { return "Build failed" }
        if session.finished { return "Build complete" }
        return "Building"
    }

    var stepsCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(session.steps) { st in
                    HStack(alignment: .top, spacing: 12) {
                        stepIcon(st).frame(width: 26, height: 26)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(st.title).font(.body.weight(.semibold)).foregroundColor(st.state == .pending ? .secondary : .primary)
                            if !st.detail.isEmpty { Text(st.detail).font(.caption).foregroundColor(.secondary).lineLimit(3) }
                        }
                        Spacer()
                    }
                }
            }
        }
    }

    @ViewBuilder func stepIcon(_ st: BuildStep) -> some View {
        switch st.state {
        case .pending: Image(systemName: "circle").foregroundColor(.secondary.opacity(0.6)).font(.title3)
        case .active: ProgressView()
        case .done: Image(systemName: "checkmark.circle.fill").foregroundColor(.green).font(.title3)
        case .failed: Image(systemName: "xmark.octagon.fill").foregroundColor(.red).font(.title3)
        }
    }

    var successCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: "shippingbox.fill").font(.title).foregroundStyle(Style.gradient)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(session.ipaURL?.lastPathComponent ?? "App.ipa").font(.headline)
                        Text("\(ByteCountFormatter.string(fromByteCount: Int64(session.ipaSize), countStyle: .file)) · built in \(String(format: "%.1f", session.elapsed))s · unsigned")
                            .font(.caption).foregroundColor(.secondary)
                    }
                }
                Button { showShare = true } label: { Label("Share IPA", systemImage: "square.and.arrow.up") }.buttonStyle(PrimaryButtonStyle())
                Text("Open it with SideStore or LiveContainer to sign and install.").font(.caption).foregroundColor(.secondary)
            }
        }
    }

    func errorCard(_ e: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("What went wrong", systemImage: "exclamationmark.triangle.fill").font(.headline).foregroundColor(.red)
            Text(e).font(.subheadline)
            let tail = session.log.split(separator: "\n").suffix(6).joined(separator: "\n")
            Text(tail).font(.system(size: 11, design: .monospaced)).foregroundColor(.secondary)
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.tertiarySystemGroupedBackground)).clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            Button { UIPasteboard.general.string = session.log; copied = true } label: {
                Label(copied ? "Copied" : "Copy full log", systemImage: copied ? "checkmark" : "doc.on.doc")
                    .font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 12)
                    .background(Color.red.opacity(0.12)).clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }.buttonStyle(.plain)
            Button { showLogShare = true } label: {
                Label("Share log file", systemImage: "square.and.arrow.up")
                    .font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 12)
                    .background(Color.red.opacity(0.12)).clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }.buttonStyle(.plain)
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.08)).clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Color.red.opacity(0.3), lineWidth: 1))
    }

    var logCard: some View {
        Card {
            DisclosureGroup(isExpanded: $logOpen) {
                Text(session.log.isEmpty ? "No output yet" : session.log)
                    .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
                Button { UIPasteboard.general.string = session.log; copied = true } label: { Label("Copy log", systemImage: "doc.on.doc").font(.footnote) }.padding(.top, 6)
                Button { showLogShare = true } label: { Label("Share log file", systemImage: "square.and.arrow.up").font(.footnote) }.padding(.top, 6)
                Button { showLogs = true } label: { Label("All logs", systemImage: "folder").font(.footnote) }.padding(.top, 6)
            } label: { Label("Build log", systemImage: "text.alignleft").font(.headline) }
        }
    }
}
