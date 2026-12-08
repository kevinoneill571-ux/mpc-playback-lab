import AppKit
import WebKit
import UniformTypeIdentifiers

final class PlaybackLab: NSObject, NSApplicationDelegate, WKNavigationDelegate, WKDownloadDelegate, WKUIDelegate {
    private let backend = Process()
    private let pipe = Pipe()
    private var window: NSWindow!
    private var browser: WKWebView!
    private var origin: URL?
    private var exiting = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let config = WKWebViewConfiguration()
        config.mediaTypesRequiringUserActionForPlayback = []
        browser = WKWebView(frame: .zero, configuration: config)
        browser.navigationDelegate = self
        browser.uiDelegate = self
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1080, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.minSize = NSSize(width: 390, height: 460)
        window.title = "MPC Playback Lab"
        window.contentView = browser
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        browser.loadHTMLString(
            "<meta name='color-scheme' content='dark'><p style='font:16px system-ui;padding:28px'>Starting MPC Playback Lab…</p>",
            baseURL: nil
        )
        do {
            try startBackend()
        } catch {
            showError(error.localizedDescription)
        }
    }

    private func startBackend() throws {
        let resources = Bundle.main.resourceURL!
        let state = commandLineState() ?? FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        )[0].appendingPathComponent("MPC Playback Lab", isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let diagnostic = state.appendingPathComponent("launcher.log")
        if !FileManager.default.fileExists(atPath: diagnostic.path) {
            FileManager.default.createFile(atPath: diagnostic.path, contents: nil)
        }
        let log = try FileHandle(forWritingTo: diagnostic)
        try log.seekToEnd()
        backend.executableURL = resources.appendingPathComponent("runtime/python/bin/python3")
        backend.arguments = ["-I", "-B", resources.appendingPathComponent("dashboard/demo.py").path,
                             "--state", state.path]
        backend.currentDirectoryURL = state
        backend.standardOutput = pipe
        backend.standardError = log
        backend.standardInput = FileHandle.nullDevice
        backend.terminationHandler = { [weak self] process in
            let status = process.terminationStatus
            DispatchQueue.main.async {
                guard let self = self, !self.exiting else { return }
                self.showError("The local playback service exited with status \(status). See \(diagnostic.path).")
            }
        }
        try backend.run()
        let reader = pipe.fileHandleForReading
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var data = Data()
            while data.count < 512 {
                let byte = reader.readData(ofLength: 1)
                guard let first = byte.first, first != 10 else { break }
                data.append(first)
            }
            guard let address = String(data: data, encoding: .utf8),
                  let url = URL(string: address), url.scheme == "http", url.host == "127.0.0.1" else { return }
            DispatchQueue.main.async {
                guard let self = self, !self.exiting else { return }
                self.origin = url
                self.browser.load(URLRequest(url: url))
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
            guard let self = self, self.origin == nil, !self.exiting, self.backend.isRunning else { return }
            self.showError("The local playback service did not start. See \(diagnostic.path).")
        }
    }

    private func commandLineState() -> URL? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--state"), i + 1 < args.count else { return nil }
        return URL(fileURLWithPath: args[i + 1], isDirectory: true)
    }

    private func showError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "MPC Playback Lab"
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.beginSheetModal(for: window)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        exiting = true
        if backend.isRunning { backend.terminate() }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { return decisionHandler(.cancel) }
        if origin == nil, url.scheme == "about" { return decisionHandler(.allow) }
        guard let origin = origin, url.host == origin.host, url.port == origin.port,
              url.scheme == origin.scheme, url.path.hasPrefix(origin.path) else {
            return decisionHandler(.cancel)
        }
        decisionHandler(action.shouldPerformDownload ? .download : .allow)
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.wav]
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = false
        panel.beginSheetModal(for: window) { response in
            completionHandler(response == .OK ? panel.urls : nil)
        }
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedFilename
        panel.beginSheetModal(for: window) { result in
            completionHandler(result == .OK ? panel.url : nil)
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        showError(error.localizedDescription)
    }
}

let app = NSApplication.shared
let delegate = PlaybackLab()
app.delegate = delegate
app.setActivationPolicy(.regular)
let mainMenu = NSMenu()
let appMenuItem = NSMenuItem()
mainMenu.addItem(appMenuItem)
let appMenu = NSMenu()
appMenu.addItem(withTitle: "Quit MPC Playback Lab", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
appMenuItem.submenu = appMenu
app.mainMenu = mainMenu
app.run()
