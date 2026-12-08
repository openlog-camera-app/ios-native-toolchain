import SwiftUI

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

@main
struct NativeIPAApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: [url], applicationActivities: nil) }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

struct ContentView: View {
    @State private var appName = "Hello Native"
    @State private var bundleID = "com.example.hellonative"
    @State private var files = [SourceFile(name: "main.m", text: sampleMain)]
    @State private var selected = 0
    @State private var logText = ""
    @State private var building = false
    @State private var ipaURL: URL?
    @State private var showShare = false
    @State private var newFile = ""

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("Toolchain")) {
                    Text("clang/lld: \(Toolchain.shared.available ? Toolchain.shared.version : (Toolchain.shared.loadError ?? "unavailable"))").font(.footnote)
                    Text("SDK: \(SDKManager.ready ? "ready (iOS \(SDKManager.sdkVersion))" : "unpacks on first build")").font(.footnote)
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
}
