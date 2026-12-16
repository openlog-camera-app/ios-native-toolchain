import SwiftUI
import UniformTypeIdentifiers

let sampleMain = """
#import <UIKit/UIKit.h>

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (strong, nonatomic) UIWindow *window;
@end

@implementation AppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    UIViewController *vc = [UIViewController new];
    vc.view.backgroundColor = UIColor.systemTealColor;
    UILabel *label = [[UILabel alloc] initWithFrame:vc.view.bounds];
    label.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    label.textAlignment = NSTextAlignmentCenter;
    label.numberOfLines = 0;
    label.font = [UIFont boldSystemFontOfSize:28];
    label.textColor = UIColor.whiteColor;
    label.text = @"Compiled on my iPhone\\nclang + lld, no Mac";
    [vc.view addSubview:label];
    self.window.rootViewController = vc;
    [self.window makeKeyAndVisible];
    return YES;
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
    }
}
"""


struct SnippetEditorView: View {
    @State private var appName = "Hello Native"
    @State private var bundleID = "com.example.hellonative"
    @State private var files = [SourceFile(name: "main.m", text: sampleMain)]
    @State private var selected = 0
    @State private var logText = ""
    @State private var building = false
    @State private var ipaURL: URL?
    @State private var showShare = false
    @State private var newFile = ""
    @State private var repoURL = ""
    @State private var ghToken = ""
    @State private var showImporter = false

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("Toolchain")) {
                    Text("clang/lld: \(Toolchain.shared.available ? Toolchain.shared.version : (Toolchain.shared.loadError ?? "unavailable"))").font(.footnote)
                    Text("swift: \(Toolchain.shared.swiftAvailable ? Toolchain.shared.swiftVersion : (Toolchain.shared.swiftError ?? "unavailable"))").font(.footnote)
                    Text("SDK: \(SDKManager.ready ? "ready (iOS \(SDKManager.sdkVersion))" : "unpacks on first build")").font(.footnote)
                }
                Section(header: Text("Project (zip or GitHub)")) {
                    Button("Import project .zip from Files") { showImporter = true }.disabled(building)
                    TextField("https://github.com/owner/repo", text: $repoURL).autocapitalization(.none).disableAutocorrection(true)
                    SecureField("GitHub token (private repos only, optional)", text: $ghToken)
                    Button("Download repo and build IPA") { buildRepo() }.disabled(building || repoURL.isEmpty)
                }
                Section(header: Text("App")) {
                    TextField("Name", text: $appName)
                    TextField("Bundle ID", text: $bundleID).autocapitalization(.none).disableAutocorrection(true)
                }
                Section(header: Text("Sources")) {
                    Picker("File", selection: $selected) {
                        ForEach(files.indices, id: \.self) { Text(files[$0].name).tag($0) }
                    }
                    if files.indices.contains(selected) {
                        TextEditor(text: $files[selected].text)
                            .font(.system(size: 12, design: .monospaced))
                            .autocapitalization(.none).disableAutocorrection(true)
                            .frame(minHeight: 260)
                    }
                    HStack {
                        TextField("new file (e.g. util.c)", text: $newFile).autocapitalization(.none).disableAutocorrection(true)
                        Button("Add") {
                            if !newFile.isEmpty { files.append(SourceFile(name: newFile, text: "")); selected = files.count - 1; newFile = "" }
                        }
                    }
                }
                Section {
                    Button(building ? "Building..." : "Compile, link, package IPA") { runBuild() }.disabled(building)
                    if let u = ipaURL { Button("Share \(u.lastPathComponent)") { showShare = true } }
                }
                Section(header: Text("Log")) {
                    Text(logText.isEmpty ? "No build yet" : logText).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                }
            }
            .navigationTitle("Native IPA")
            .fileImporter(isPresented: $showImporter, allowedContentTypes: [.zip]) { res in
                if case .success(let u) = res { buildZip(u) }
            }
            .sheet(isPresented: $showShare) { if let u = ipaURL { ShareSheet(url: u) } }
        }
        .navigationViewStyle(.stack)
    }

    func append(_ s: String) { DispatchQueue.main.async { logText += s + "\n" } }

    func runBuild() {
        building = true; logText = ""; ipaURL = nil
        let req = BuildRequest(appName: appName, bundleID: bundleID, files: files)
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let u = try NativeBuilder.build(req, log: { append($0) })
                DispatchQueue.main.async { ipaURL = u; building = false; showShare = true }
            } catch {
                append("ERROR: \(error.localizedDescription)")
                DispatchQueue.main.async { building = false }
            }
        }
    }

    func runProject(_ prep: @escaping () throws -> URL) {
        building = true; logText = ""; ipaURL = nil
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let dir = try prep()
                defer { try? FileManager.default.removeItem(at: dir) }
                let u = try NativeBuilder.buildProject(dir: dir, log: { append($0) })
                DispatchQueue.main.async { ipaURL = u; building = false; showShare = true }
            } catch {
                append("ERROR: \(error.localizedDescription)")
                DispatchQueue.main.async { building = false }
            }
        }
    }

    func buildZip(_ picked: URL) {
        runProject {
            let ok = picked.startAccessingSecurityScopedResource(); defer { if ok { picked.stopAccessingSecurityScopedResource() } }
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("in-\(UUID().uuidString.prefix(6)).zip")
            try FileManager.default.copyItem(at: picked, to: tmp)
            return try ProjectImport.extract(zip: tmp, log: { append($0) })
        }
    }

    func buildRepo() {
        let url = repoURL, tok = ghToken
        runProject {
            let urls = ProjectImport.githubZipURLs(url)
            if urls.isEmpty { throw ZipError("not a GitHub repo URL") }
            let (z, used) = try ProjectImport.download(urls: urls, token: tok, log: { append($0) })
            let d = try ProjectImport.extract(zip: z, log: { append($0) })
            // Same submodule step as the main screen: a project archive never carries submodule contents.
            if let parts = ProjectImport.repositoryParts(from: used) {
                try Submodules.materialize(dir: d, owner: parts.owner, repo: parts.repo, ref: parts.ref, log: { append($0) })
            }
            return d
        }
    }
}
