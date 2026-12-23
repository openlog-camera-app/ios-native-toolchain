import SwiftUI
import UIKit

/// One file in Documents/build-logs.
struct RunLogFile: Identifiable, Equatable {
    let url: URL
    let size: Int
    let modified: Date
    var id: String { url.path }
    var name: String { url.lastPathComponent }
    var isCrashMarker: Bool { name == RunLogs.crashMarkerName }
    /// Read as bytes: the String(contentsOf:) overloads are deprecated in the SDK this is built with, and a
    /// build log is text whatever the app happened to write into it.
    var text: String { String(decoding: (try? Data(contentsOf: url)) ?? Data(), as: UTF8.self) }
}

/// Where a run leaves its evidence.
///
/// The compiler runs in-process, so a crash ends the app with no alert and no chance to copy anything out of
/// the screen. Every line therefore goes to a file in Documents/build-logs as it is produced, with write(2) on
/// an open descriptor: the bytes are in the file, not in a buffer, so a signal or a memory kill cannot take
/// them along. The folder is also visible to the Files app (UIFileSharingEnabled and
/// LSSupportsOpeningDocumentsInPlace), and the home screen lists it so the last run's log can be opened and
/// shared after the app has come back from a crash.
enum RunLogs {
    static let crashMarkerName = "crash-marker.log"
    static let folderName = "build-logs"

    static var directory: URL {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(folderName, isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    static func newBuildLogURL() -> URL {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        return directory.appendingPathComponent("build-\(f.string(from: Date())).log")
    }

    /// Newest first, so the first entry is the run that just ended, crashed or not.
    static func files() -> [RunLogFile] {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: directory.path)) ?? []
        var out: [RunLogFile] = []
        for n in names where n.hasSuffix(".log") {
            let u = directory.appendingPathComponent(n)
            let a = (try? fm.attributesOfItem(atPath: u.path)) ?? [:]
            out.append(RunLogFile(url: u,
                                  size: (a[.size] as? NSNumber)?.intValue ?? 0,
                                  modified: (a[.modificationDate] as? Date) ?? .distantPast))
        }
        return out.sorted { $0.modified > $1.modified }
    }

    static var newestBuildLog: RunLogFile? { files().first { !$0.isCrashMarker } }

    /// The marker lines grouped by launch: each block starts at a RUN line. The last block is the app that is
    /// running now, so the block before it is the run that ended.
    static var markerBlocks: [[String]] {
        let path = directory.appendingPathComponent(crashMarkerName)
        guard let data = try? Data(contentsOf: path) else { return [] }
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
        var blocks: [[String]] = []
        for l in lines {
            if l.hasPrefix("RUN ") { blocks.append([l]) } else if !blocks.isEmpty { blocks[blocks.count - 1].append(l) }
        }
        return blocks
    }

    /// A signal line from the previous launch, or nil. Read from the block before the current one: this app
    /// writes its own RUN line at startup, so the newest block is always the one running now.
    static var lastRunCrashLine: String? {
        let blocks = markerBlocks
        guard blocks.count >= 2 else { return nil }
        return blocks[blocks.count - 2].first { $0.hasPrefix("CRASH") }
    }

    static var lastRunCrashed: Bool { lastRunCrashLine != nil }
}

/// Appends to the run's log with write(2). No FileHandle, no buffering, no flush to forget: the line is in the
/// file before the next compiler call starts, which is what makes it survive a signal.
final class RunLogWriter {
    let url: URL
    private var fd: Int32 = -1

    init(url: URL) {
        self.url = url
        fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
    }

    func append(_ line: String) {
        guard fd >= 0 else { return }
        var bytes = Array((line + "\n").utf8)
        bytes.withUnsafeMutableBufferPointer { p in
            guard let base = p.baseAddress else { return }
            var off = 0
            while off < p.count {
                let n = write(fd, base + off, p.count - off)
                if n <= 0 { break }
                off += n
            }
        }
    }

    deinit { if fd >= 0 { close(fd) } }
}

/// Every log the app has, newest first, with a share button per file: the way out of a crash when the build
/// screen is gone.
struct LogsView: View {
    @Environment(\.presentationMode) private var presentation
    @State private var files: [RunLogFile] = []
    @State private var share: URL?

    var body: some View {
        NavigationView {
            List {
                if files.isEmpty {
                    Text("No logs yet. Every build writes one here as it runs.")
                        .font(.footnote).foregroundColor(.secondary)
                }
                ForEach(files) { f in
                    NavigationLink(destination: LogDetailView(file: f)) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(f.name).font(.body.weight(.semibold)).lineLimit(1)
                            Text("\(ByteCountFormatter.string(fromByteCount: Int64(f.size), countStyle: .file)) · \(f.modified.formatted(date: .abbreviated, time: .standard))")
                                .font(.caption).foregroundColor(.secondary)
                        }
                    }
                    .swipeActions {
                        Button { share = f.url } label: { Label("Share", systemImage: "square.and.arrow.up") }.tint(.blue)
                    }
                }
            }
            .navigationTitle("Logs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) { Button("Done") { presentation.wrappedValue.dismiss() } }
            }
            .sheet(item: $share) { ShareSheet(url: $0) }
            .onAppear { files = RunLogs.files() }
        }
        .navigationViewStyle(.stack)
    }
}

struct LogDetailView: View {
    let file: RunLogFile
    @State private var share = false
    @State private var copied = false
    @State private var shown = ""

    /// A long build log is tens of thousands of lines. The screen shows the end of it, which is where the
    /// answer is; Share sends the whole file.
    private static let displayCap = 60_000

    var body: some View {
        ScrollView {
            Text(shown.isEmpty ? "(empty)" : shown)
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
        }
        .onAppear {
            let t = file.text
            shown = t.count <= Self.displayCap
                ? t
                : "[showing the last \(Self.displayCap) characters of \(t.count). Share sends the whole file.]\n\n" + String(t.suffix(Self.displayCap))
        }
        .navigationTitle(file.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button { UIPasteboard.general.string = file.text; copied = true } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                }
                Button { share = true } label: { Image(systemName: "square.and.arrow.up") }
            }
        }
        .sheet(isPresented: $share) { ShareSheet(url: file.url) }
    }
}
