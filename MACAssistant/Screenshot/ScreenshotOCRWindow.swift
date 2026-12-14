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
    private var recognition: Task<Void, Never>?
    private var image: Data?
    private var page: URL?
    private var failed = false
    private var resizedByUser = false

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
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: png == nil ? 700 : 560, height: png == nil ? 520 : 320),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "OCR"
        window.minSize = NSSize(width: 360, height: png == nil ? 240 : 176)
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
        case "fit":
            guard image != nil, !resizedByUser, let window, !window.isZoomed, !window.styleMask.contains(.fullScreen),
                  let height = body["height"] as? Int else { return }
            var frame = window.frame
            let top = frame.maxY
            let available = top - (window.screen?.visibleFrame.minY ?? frame.minY)
            let chrome = frame.height - browser.bounds.height
            frame.size.height = max(window.minSize.height, min(available, CGFloat(min(height, 480)) + chrome))
            frame.origin.y = top - frame.height
            window.setFrame(frame, display: true)
        case "recognize":
            recognize()
        case "download", "import", "remove":
            guard let group = body["group"] as? String, ["quick", "fine"].contains(group),
                  recognition == nil else { return }
            withModels {
                if action == "import" {
                    guard let window = self.window else { return }
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [UTType(filenameExtension: group == "fine" ? "gguf" : "tar") ?? .data]
                    panel.allowsMultipleSelection = true
                    guard await panel.beginSheetModal(for: window) == .OK else { return }
                    try Task.checkCancellation()
                    self.progress(group, action, 0)
                    try await self.models.importFiles(panel.urls, group: group)
                } else if action == "remove" {
                    self.progress(group, action, 0)
                    try await self.models.remove(group)
                } else {
                    for index in 0..<2 {
                        try Task.checkCancellation()
                        self.progress(group, action, index + 1)
                        try await self.models.download(group, index: index) { [weak self] percent in
                            Task { @MainActor in
                                guard let self, self.modelWork != nil else { return }
                                self.browser.evaluateJavaScript("window.ocrPercent(\(index + 1), \(percent))", completionHandler: nil)
                            }
                        }
                    }
                }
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
                if !Task.isCancelled {
                    do { try await showModelState(error.localizedDescription) }
                    catch { showLoadError() }
                }
            }
        }
    }

    private func showModelState(_ error: String = "") async throws {
        let quick = try await models.isInstalled("quick", verify: true)
        // Keep the full GGUF integrity check off the quick recognition path.
        let fine = try await models.isInstalled("fine", verify: false)
        let partial = await models.partialGroups()
        try Task.checkCancellation()
        browser.callAsyncJavaScript(
            "window.ocrState(english, capture, quick, fine, png, detail, partial)",
            arguments: ["english": english, "capture": image != nil, "quick": quick, "fine": fine,
                        "png": quick ? (image?.base64EncodedString() ?? "") : "", "detail": error, "partial": partial],
            in: nil, in: .page
        ) { [weak self] result in
            if case .failure = result { self?.showLoadError() }
        }
    }

    private func progress(_ group: String, _ action: String, _ index: Int) {
        browser.callAsyncJavaScript(
            "window.ocrProgress(group, action, index)",
            arguments: ["group": group, "action": action, "index": index],
            in: nil, in: .page, completionHandler: nil
        )
    }

    private func recognize() {
        guard let image, recognition == nil else { return }
        recognition = Task {
            defer { recognition = nil }
            var text = ""
            var detail = ""
            do {
                let files = try await models.verifiedVisionFiles()
                text = try await readImage(image, model: files.model, projector: files.projector)
            } catch {
                detail = error.localizedDescription
            }
            guard !Task.isCancelled else { return }
            browser.callAsyncJavaScript("window.ocrFineResult(text, detail)",
                arguments: ["text": text, "detail": detail], in: nil, in: .page, completionHandler: nil)
        }
    }

    private func readImage(_ png: Data, model: String, projector: String) async throws -> String {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 300
        let http = URLSession(configuration: config, delegate: TranslationHTTPDelegate(), delegateQueue: nil)
        defer { http.invalidateAndCancel() }
        let key = UUID().uuidString
        let runner = TranslationEngine()
        defer { runner.stop() }
        let server = try await runner.startServer(http,
            path: Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/llama-server").path,
            model: model, arguments: ["--mmproj", projector, "--api-key", key, "--ctx-size", "8192",
                                      "--parallel", "1", "--no-webui", "--poll", "0"],
            useBundledMetal: true, mode: "auto", command: [], diagnostic: nil)
        try Task.checkCancellation()
        var request = URLRequest(url: URL(string: server.url + "/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 300
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let content: [[String: Any]] = [
            ["type": "image_url", "image_url": ["url": "data:image/png;base64," + png.base64EncodedString()]],
            ["type": "text", "text": "OCR:"]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": "PaddleOCR-VL-1.8", "temperature": 0, "max_tokens": 4096,
            "messages": [["role": "user", "content": content]]
        ] as [String: Any])
        let (data, response) = try await http.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        struct Response: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable { let content: String }
                let message: Message
            }
            let choices: [Choice]
        }
        return try JSONDecoder().decode(Response.self, from: data).choices.first?.message.content ?? ""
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

    func windowWillStartLiveResize(_ notification: Notification) {
        resizedByUser = true
    }

    func windowWillClose(_ notification: Notification) {
        modelWork?.cancel()
        recognition?.cancel()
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

        var group: String { name.hasSuffix(".gguf") ? "fine" : "quick" }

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
        modelFiles = Dictionary(uniqueKeysWithValues: archives.filter { $0.group == "quick" }.map { ($0.asset, directory.appendingPathComponent($0.name)) })
    }

    nonisolated func sourceURL(for asset: String) -> URL? {
        archives.first { $0.asset == asset }?.preferredURL
    }

    func partialGroups() -> [String] {
        archives.compactMap {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent($0.name).path) ? $0.group : nil
        }
    }

    func isInstalled(_ group: String, verify: Bool) throws -> Bool {
        let files = archives.filter { $0.group == group }
        guard files.count == 2 else { return false }
        return try files.allSatisfy {
            let file = directory.appendingPathComponent($0.name)
            return verify ? try $0.download.isVerified(file) : $0.download.hasExpectedSize(file.path)
        }
    }

    func verifiedVisionFiles() throws -> (model: String, projector: String) {
        guard try isInstalled("fine", verify: true),
              let model = archives.first(where: { $0.asset == "vl" }),
              let projector = archives.first(where: { $0.asset == "vision" }) else {
            throw TranslationError("请在 OCR 模型中重新安装 PaddleOCR-VL-1.8。",
                                   "Reinstall PaddleOCR-VL-1.8 in OCR models.")
        }
        return (directory.appendingPathComponent(model.name).path, directory.appendingPathComponent(projector.name).path)
    }

    func remove(_ group: String) throws {
        for archive in archives where archive.group == group {
            let path = directory.appendingPathComponent(archive.name)
            if FileManager.default.fileExists(atPath: path.path) { try FileManager.default.removeItem(at: path) }
        }
    }

    func download(_ group: String, index: Int, progress: @escaping @Sendable (Int) -> Void) async throws {
        let files = archives.filter { $0.group == group }
        guard files.indices.contains(index) else { throw CocoaError(.fileReadCorruptFile) }
        _ = try await files[index].download.install(in: directory, progress: progress)
    }

    func importFiles(_ urls: [URL], group: String) throws {
        let candidates = archives.filter { $0.group == group }
        let selected = try urls.map { url in
            guard let archive = try candidates.first(where: { try $0.download.isVerified(url) }) else {
                throw TranslationError("模型文件大小或校验值不匹配：\(url.lastPathComponent)",
                                       "Invalid OCR model archive: \(url.lastPathComponent)")
            }
            return (archive, url)
        }
        guard Set(selected.map { $0.0.asset }).count == 2 else {
            throw TranslationError("请同时选择两个模型文件。", "Select both model files.")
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
