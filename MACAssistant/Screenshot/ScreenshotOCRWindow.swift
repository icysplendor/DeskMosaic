import AppKit
import Network
import UniformTypeIdentifiers
import WebKit

@MainActor
final class ScreenshotOCRWindow: NSWindowController, NSWindowDelegate, WKNavigationDelegate, WKScriptMessageHandler {
    private static var current: ScreenshotOCRWindow?
    private let browser: WKWebView
    private let server: ScreenshotOCRAssets
    private let english: Bool
    private let models: ScreenshotOCRModels
    private var modelWork: Task<Void, Never>?
    private var image: Data?
    private var page: URL?
    private var failed = false

    static func show(png: Data? = nil, english: Bool) {
        do {
            guard let folder = Bundle.main.url(forResource: "ScreenshotOCR", withExtension: nil) else {
                throw CocoaError(.fileNoSuchFile)
            }
            let result = try ScreenshotOCRWindow(png: png, assets: folder, english: english)
            current?.close()
            current = result
            result.showWindow(nil)
            NSApp.activate(ignoringOtherApps: true)
            result.window?.makeKeyAndOrderFront(nil)
            result.start()
        } catch {
            let alert = NSAlert()
            alert.messageText = english ? "Could not open OCR" : "无法打开 OCR"
            alert.informativeText = english ? "Check that the app includes the OCR resources." : "请检查应用是否包含 OCR 资源。"
            alert.runModal()
        }
    }

    private init(png: Data?, assets: URL, english: Bool) throws {
        image = png
        self.english = english
        let catalog = try ScreenshotOCRModels(folder: assets)
        models = catalog
        server = try ScreenshotOCRAssets(folder: assets, modelFiles: catalog.modelFiles)
        browser = WKWebView(frame: .zero)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 480),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "OCR"
        window.minSize = NSSize(width: 360, height: 240)
        window.delegate = self
        window.contentView = browser
        window.center()
        browser.navigationDelegate = self
        browser.configuration.userContentController.add(self, name: "ocr")
    }

    required init?(coder: NSCoder) { return nil }

    private func start() {
        server.start { [weak self] url in
            Task { @MainActor in
                guard let self, Self.current === self else { return }
                guard let url else { self.showLoadError(); return }
                self.page = url
                self.browser.load(URLRequest(url: url))
            }
        }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, message.frameInfo.request.url == page,
              let body = message.body as? [String: Any], let action = body["action"] as? String else { return }
        switch action {
        case "ready":
            withModels { try await self.showModelState() }
        case "download":
            withModels {
                self.showModelState("downloading")
                try await self.models.download()
                try await self.showModelState()
            }
        case "import":
            withModels {
                guard let window = self.window else { return }
                let panel = NSOpenPanel()
                panel.allowedContentTypes = [UTType(filenameExtension: "tar") ?? .archive]
                panel.allowsMultipleSelection = true
                guard await panel.beginSheetModal(for: window) == .OK else { return }
                try Task.checkCancellation()
                self.showModelState("importing")
                try await self.models.importFiles(panel.urls)
                try await self.showModelState()
            }
        case "source":
            if let asset = body["asset"] as? String, let url = models.sourceURL(for: asset) {
                NSWorkspace.shared.open(url)
            }
        case "copy":
            guard let text = body["text"] as? String else { return }
            let clipboard = NSPasteboard.general
            clipboard.clearContents()
            let copied = clipboard.setString(text, forType: .string)
            browser.evaluateJavaScript("window.ocrCopyResult(\(copied))")
        default: break
        }
    }

    private func withModels(_ operation: @escaping @MainActor () async throws -> Void) {
        guard modelWork == nil else { return }
        modelWork = Task {
            defer { modelWork = nil }
            do {
                try await operation()
            } catch {
                if !Task.isCancelled { showModelState("failed", detail: error.localizedDescription) }
            }
        }
    }

    private func showModelState() async throws {
        let installed = try await models.isInstalled()
        try Task.checkCancellation()
        guard installed else { showModelState("missing"); return }
        guard let image else { showModelState("installed"); return }
        self.image = nil
        browser.callAsyncJavaScript(
            "window.runScreenshotOCR(png, english)",
            arguments: ["png": image.base64EncodedString(), "english": english],
            in: nil, in: .page
        ) { [weak self] result in
            if case .failure = result { self?.showLoadError() }
        }
    }

    private func showModelState(_ state: String, detail: String = "") {
        browser.callAsyncJavaScript(
            "window.ocrModelState(state, english, detail)",
            arguments: ["state": state, "english": english, "detail": detail],
            in: nil, in: .page, completionHandler: nil
        )
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(navigationAction.targetFrame?.isMainFrame == true && navigationAction.request.url == page ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        showLoadError()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        showLoadError()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        showLoadError()
    }

    private func showLoadError() {
        guard Self.current === self, !failed, let window else { return }
        failed = true
        let alert = NSAlert()
        alert.messageText = english ? "Could not load OCR" : "无法加载 OCR"
        alert.beginSheetModal(for: window, completionHandler: nil)
    }

    func windowWillClose(_ notification: Notification) {
        modelWork?.cancel()
        browser.stopLoading()
        browser.configuration.userContentController.removeScriptMessageHandler(forName: "ocr")
        server.stop()
        image = nil
        if Self.current === self { Self.current = nil }
    }
}

private actor ScreenshotOCRModels {
    private struct Archive: Decodable, Sendable {
        let asset: String
        let name: String
        let size: UInt64
        let sha256: String
        let preferredURL: URL
        let fallbackURL: URL

        var download: TranslationModelDownload {
            TranslationModelDownload(url: fallbackURL, name: name, size: size, sha256: sha256, preferredURL: preferredURL)
        }
    }

    private let directory: URL
    private let archives: [Archive]
    let modelFiles: [String: URL]

    init(folder: URL) throws {
        let directory = try TranslationModelDownload.modelDirectory().appendingPathComponent("ScreenshotOCR", isDirectory: true)
        let archives = try JSONDecoder().decode([Archive].self,
                                                from: Data(contentsOf: folder.appendingPathComponent("models.json")))
        self.directory = directory
        self.archives = archives
        modelFiles = Dictionary(uniqueKeysWithValues: archives.map { ($0.asset, directory.appendingPathComponent($0.name)) })
    }

    nonisolated func sourceURL(for asset: String) -> URL? {
        archives.first { $0.asset == asset }?.preferredURL
    }

    func isInstalled() throws -> Bool {
        try archives.allSatisfy { try $0.download.isVerified(directory.appendingPathComponent($0.name)) }
    }

    func download() async throws {
        for archive in archives {
            try Task.checkCancellation()
            _ = try await archive.download.install(in: directory)
        }
    }

    func importFiles(_ urls: [URL]) throws {
        let selected = try urls.map { url in
            guard let archive = try archives.first(where: { try $0.download.isVerified(url) }) else {
                throw TranslationError("模型文件大小或校验值不匹配：\(url.lastPathComponent)",
                                       "Invalid OCR model archive: \(url.lastPathComponent)")
            }
            return (archive, url)
        }
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        for (archive, url) in selected {
            try Task.checkCancellation()
            let temporary = directory.appendingPathComponent(".\(UUID().uuidString).part")
            defer { try? files.removeItem(at: temporary) }
            try files.copyItem(at: url, to: temporary)
            guard try archive.download.isVerified(temporary) else { throw CocoaError(.fileReadCorruptFile) }
            let destination = directory.appendingPathComponent(archive.name)
            if files.fileExists(atPath: destination.path) {
                _ = try files.replaceItemAt(destination, withItemAt: temporary)
            } else {
                try files.moveItem(at: temporary, to: destination)
            }
        }
    }
}

// WebKit needs an HTTP origin for the local module Worker and the WASM runtime.
private final class ScreenshotOCRAssets: @unchecked Sendable {
    private let listener: NWListener
    private let folder: URL
    private let modelFiles: [String: URL]
    private let queue = DispatchQueue(label: "Screenshot OCR assets")
    // Restrict the loopback asset origin to this window's private URL path.
    private let prefix = "/\(UUID().uuidString)/"
    private var connections: [ObjectIdentifier: NWConnection] = [:]

    init(folder: URL, modelFiles: [String: URL]) throws {
        self.folder = folder
        self.modelFiles = modelFiles
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters, on: .any)
    }

    func start(ready: @escaping @Sendable (URL?) -> Void) {
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                if let port = listener.port {
                    ready(URL(string: "http://127.0.0.1:\(port.rawValue)\(prefix)index.html"))
                } else { ready(nil) }
            case .failed:
                ready(nil)
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            let id = ObjectIdentifier(connection)
            connections[id] = connection
            connection.start(queue: queue)
            receive(on: connection, id: id, header: Data())
            queue.asyncAfter(deadline: .now() + 30) { [weak self] in self?.finish(id) }
        }
        listener.start(queue: queue)
    }

    func stop() {
        listener.cancel()
        queue.async { [self] in
            for connection in connections.values { connection.cancel() }
            connections.removeAll()
        }
    }

    private func finish(_ id: ObjectIdentifier) {
        connections.removeValue(forKey: id)?.cancel()
    }

    private func receive(on connection: NWConnection, id: ObjectIdentifier, header: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, complete, error in
            guard let self else { connection.cancel(); return }
            let header = header + (data ?? Data())
            if header.count <= 8192, header.range(of: Data("\r\n\r\n".utf8)) != nil {
                sendResponse(to: connection, id: id, request: String(decoding: header, as: UTF8.self))
            } else if header.count <= 8192, !complete, error == nil {
                receive(on: connection, id: id, header: header)
            } else {
                finish(id)
            }
        }
    }

    private func sendResponse(to connection: NWConnection, id: ObjectIdentifier, request: String) {
        let firstLine = request.components(separatedBy: "\r\n").first ?? ""
        let components = firstLine.split(separator: " ")
        var content: Data?
        var type = "application/octet-stream"
        if components.count == 3, components[0] == "GET", components[1].hasPrefix(prefix) {
            let path = components[1].dropFirst(prefix.count)
            let segments = path.split(separator: "/", omittingEmptySubsequences: false)
            let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
            if segments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.unicodeScalars.allSatisfy(allowed.contains) }) {
                let url = modelFiles[String(path)] ?? folder.appendingPathComponent(String(path))
                switch url.pathExtension {
                case "html": type = "text/html; charset=utf-8"
                case "js", "mjs": type = "text/javascript; charset=utf-8"
                case "css": type = "text/css; charset=utf-8"
                case "wasm": type = "application/wasm"
                default: break
                }
                content = try? Data(contentsOf: url, options: .mappedIfSafe)
            }
        }
        let status = content == nil ? "404 Not Found" : "200 OK"
        let headers = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(content?.count ?? 0)\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n\r\n"
        let body = content ?? Data()
        connection.send(content: Data(headers.utf8), completion: .contentProcessed { [weak self] error in
            guard error == nil else { self?.finish(id); return }
            connection.send(content: body, isComplete: true, completion: .contentProcessed { [weak self] _ in self?.finish(id) })
        })
    }
}
