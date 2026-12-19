import AppKit
import Network
import OSLog
import UniformTypeIdentifiers
import WebKit
import Vision

enum ScreenshotSystemOCR {
    static func read(_ png: Data, english: Bool) throws -> String {
        let request = VNRecognizeTextRequest()
        // The accurate path supports Chinese on macOS 13. Do not spell-correct code.
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.automaticallyDetectsLanguage = true
        let supported = try request.supportedRecognitionLanguages()
        let languages = english ? ["en-US", "zh-Hans", "zh-Hant"] : ["zh-Hans", "en-US", "zh-Hant"]
        let preferred = languages.filter { supported.contains($0) }
        if !preferred.isEmpty { request.recognitionLanguages = preferred }
        try Task.checkCancellation()
        try VNImageRequestHandler(data: png, options: [:]).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }
}

@MainActor
final class ScreenshotOCRWindow: NSWindowController, NSWindowDelegate, WKNavigationDelegate, WKScriptMessageHandler {
    private static var current: ScreenshotOCRWindow?
    private let browser: WKWebView
    private let server: ScreenshotOCRAssets
    private let english: Bool
    private let models: ScreenshotOCRModels
    private static var transfers: [String: Int] = [:]
    private static var errors: [String: String] = [:]
    private var startupTimeout: Task<Void, Never>?
    private var ready = false
    private var showingResult = false
    private var activePaths: [String: String] = [:]
    private var modelWork: Task<Void, Never>?
    private var systemResult: Task<String?, Never>?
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
            if png == nil { releaseIdleServer() }
            current = result
            NSApp.activate(ignoringOtherApps: true)
            result.showWindow(nil)
            result.window?.makeKeyAndOrderFront(nil)
            result.window?.orderFrontRegardless()
            screenshotOCRLog.notice("OCR window ordered front")
            result.start()
        } catch {
            screenshotOCRLog.error("OCR window creation failed")
            let alert = NSAlert()
            alert.messageText = english ? "Could not open OCR" : "无法打开 OCR"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    private init(png: Data?, assets: URL, english: Bool) throws {
        image = png
        self.english = english
        let catalog = try ScreenshotOCRModels(folder: assets)
        models = catalog
        server = try ScreenshotOCRAssets(folder: assets)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        browser = WKWebView(frame: .zero, configuration: configuration)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: png == nil ? 700 : 560, height: png == nil ? 520 : 320),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "OCR"
        window.minSize = NSSize(width: 360, height: png == nil ? 240 : 176)
        window.delegate = self
        window.contentView = browser
        window.tabbingMode = .disallowed
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        let pointer = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) {
            let area = screen.visibleFrame
            let frame = Self.centeredFrame(size: window.frame.size, in: area)
            window.setFrame(frame, display: false)
        } else {
            window.center()
        }
        browser.navigationDelegate = self
        browser.configuration.userContentController.add(self, name: "ocr")
    }

    required init?(coder: NSCoder) { return nil }

    static func centeredFrame(size: NSSize, in area: NSRect) -> NSRect {
        let width = min(size.width, area.width)
        let height = min(size.height, area.height)
        return NSRect(x: area.midX - width / 2, y: area.midY - height / 2, width: width, height: height)
    }

    private func start() {
        if let image {
            systemResult = Task.detached(priority: .userInitiated) { [english] in
                try? ScreenshotSystemOCR.read(image, english: english)
            }
        }
        startupTimeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard !Task.isCancelled, let self, !self.ready else { return }
            self.showLoadError(self.english ? "The local OCR page did not respond." : "本地 OCR 页面启动超时。")
        }
        server.start { [weak self] url in
            Task { @MainActor in
                guard let self, Self.current === self else { return }
                guard let url else {
                    self.showLoadError(self.english ? "Could not start the local OCR service." : "无法启动本地 OCR 服务。")
                    return
                }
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
            guard !failed, !ready else { return }
            startupTimeout?.cancel()
            screenshotOCRLog.notice("OCR page ready")
            ready = true
            refreshModels()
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
        case "download", "choose", "remove", "unlink":
            if let asset = body["asset"] as? String { manage(action, asset: asset) }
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

    private func manage(_ action: String, asset: String) {
        guard !showingResult, let archive = models.archive(asset), Self.transfers[asset] == nil else { return }
        Self.transfers[asset] = 0
        Self.errors[asset] = nil
        let catalog = models
        Task { [weak self] in
            defer {
                Self.transfers[asset] = nil
                Self.current?.refreshModels()
            }
            do {
                let path: String?
                switch action {
                case "choose":
                    guard let window = self?.window else { return }
                    let panel = NSOpenPanel()
                    panel.title = archive.name
                    panel.allowedContentTypes = [UTType(filenameExtension: archive.group == "fine" ? "gguf" : "tar") ?? .data]
                    guard await panel.beginSheetModal(for: window) == .OK, let url = panel.url else { return }
                    Self.report(asset, -1)
                    try await catalog.verify(archive, url)
                    path = url.path
                case "download":
                    Self.report(asset, 0)
                    path = try await archive.download.install(in: catalog.directory) { percent in
                        Task { @MainActor in Self.report(asset, percent) }
                    }
                case "remove":
                    try await catalog.remove(archive)
                    path = nil
                case "unlink":
                    path = nil
                default: return
                }
                PersistentConfigurationStore.shared.update { $0.ocrModelPaths[asset] = path }
            } catch {
                if let issue = error as? TranslationError {
                    Self.errors[asset] = Self.current?.english == true ? issue.english : issue.chinese
                } else {
                    Self.errors[asset] = error.localizedDescription
                }
            }
        }
    }

    private static func report(_ asset: String, _ percent: Int) {
        guard transfers[asset] != nil else { return }
        transfers[asset] = percent
        guard let window = current, window.ready, !window.showingResult else { return }
        window.browser.callAsyncJavaScript("window.ocrProgress(asset, percent)",
            arguments: ["asset": asset, "percent": percent], in: nil, in: .page, completionHandler: nil)
    }

    private func refreshModels() {
        guard ready, !showingResult else { return }
        modelWork?.cancel()
        modelWork = Task {
            do {
                let configured = PersistentConfigurationStore.shared.configuration.ocrModelPaths
                let (paths, external) = try await models.resolve(configured, includeQuick: image == nil)
                try Task.checkCancellation()
                activePaths = paths
                let fine = paths["vl"] != nil && paths["vision"] != nil
                showingResult = image != nil
                _ = try await browser.callAsyncJavaScript(
                    "window.ocrState(english, capture, 'Apple Vision', fine, paths, external, busy, errors)",
                    arguments: ["english": english, "capture": showingResult, "fine": fine, "paths": paths,
                                "external": external, "busy": Self.transfers, "errors": Self.errors],
                    in: nil, contentWorld: .page)
                guard let systemResult, let image else { return }
                let text = await systemResult.value
                try Task.checkCancellation()
                var fallback = ""
                if text == nil, let files = try? await models.verifiedFallback(configured) {
                    server.setModels(files)
                    fallback = image.base64EncodedString()
                }
                try Task.checkCancellation()
                _ = try await browser.callAsyncJavaScript(
                    "window.ocrSystemResult(text, unavailable, png)",
                    arguments: ["text": text ?? "", "unavailable": text == nil, "png": fallback],
                    in: nil, contentWorld: .page)
            } catch {
                if !Task.isCancelled { showLoadError(error.localizedDescription) }
            }
        }
    }

    private struct ModelFile: Equatable {
        let path: String
        let size: Int
        let modified: Date

        init(_ path: String) throws {
            let values = try URL(fileURLWithPath: path).resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            guard let size = values.fileSize, let modified = values.contentModificationDate else {
                throw CocoaError(.fileReadUnknown)
            }
            self.path = path
            self.size = size
            self.modified = modified
        }
    }

    private struct WarmServer {
        let files: [ModelFile]
        let runner: TranslationEngine
        let key: String
        let url: String
        let backend: String
    }

    private static var idle: WarmServer?
    private static var expiry: Task<Void, Never>?
    private var activeRunner: TranslationEngine?

    private static func releaseIdleServer() {
        expiry?.cancel()
        expiry = nil
        idle?.runner.stop()
        idle = nil
    }

    static func stopRecognition() {
        current?.recognition?.cancel()
        current?.activeRunner?.stop()
        releaseIdleServer()
    }

    private func recognize() {
        guard let image, recognition == nil else { return }
        recognition = Task {
            defer { recognition = nil }
            var text = ""
            var detail = ""
            do {
                text = try await readImage(image)
            } catch {
                detail = error.localizedDescription
            }
            guard !Task.isCancelled else { return }
            browser.callAsyncJavaScript("window.ocrFineResult(text, detail)",
                arguments: ["text": text, "detail": detail], in: nil, in: .page, completionHandler: nil)
        }
    }

    private func readImage(_ png: Data) async throws -> String {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 300
        let http = URLSession(configuration: config, delegate: TranslationHTTPDelegate(), delegateQueue: nil)
        defer { http.invalidateAndCancel() }
        let files = try ["vl", "vision"].map { try ModelFile(activePaths[$0] ?? "") }
        let server: WarmServer
        defer {
            activeRunner?.stop()
            activeRunner = nil
        }
        if let cached = Self.idle, cached.files == files, cached.runner.hasRunningServer {
            Self.expiry?.cancel()
            Self.idle = nil
            server = cached
            activeRunner = cached.runner
        } else {
            Self.releaseIdleServer()
            let paths = try await models.verifiedVisionFiles(activePaths)
            try Task.checkCancellation()
            let key = UUID().uuidString
            let runner = TranslationEngine()
            activeRunner = runner
            let started = try await runner.startServer(http,
                path: Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/llama-server").path,
                model: paths.model, arguments: ["--mmproj", paths.projector, "--api-key", key, "--ctx-size", "8192",
                                              "--parallel", "1", "--no-webui", "--poll", "0"],
                useBundledMetal: true, mode: "auto", command: [], diagnostic: nil)
            server = WarmServer(files: files, runner: runner, key: key, url: started.url, backend: started.backend)
        }
        try Task.checkCancellation()
        browser.callAsyncJavaScript("window.ocrFineBackend(backend)",
            arguments: ["backend": server.backend], in: nil, in: .page, completionHandler: nil)
        var request = URLRequest(url: URL(string: server.url + "/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 300
        request.setValue("Bearer " + server.key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let content: [[String: Any]] = [
            ["type": "image_url", "image_url": ["url": "data:image/png;base64," + png.base64EncodedString()]],
            ["type": "text", "text": "OCR:"]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": "PaddleOCR-VL-1.8", "temperature": 0, "cache_prompt": false, "max_tokens": 4096,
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
        let result = try JSONDecoder().decode(Response.self, from: data).choices.first?.message.content ?? ""
        try Task.checkCancellation()
        Self.idle = server
        activeRunner = nil
        Self.expiry = Task {
            do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch { return }
            guard !Task.isCancelled else { return }
            ScreenshotOCRWindow.releaseIdleServer()
        }
        return result
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(navigationAction.targetFrame?.isMainFrame == true && navigationAction.request.url == page ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        showLoadError(error.localizedDescription)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        showLoadError(error.localizedDescription)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        showLoadError(english ? "The OCR browser process stopped." : "OCR 浏览器进程已停止。")
    }

    private func showLoadError(_ detail: String) {
        guard Self.current === self, !failed, let window else { return }
        failed = true
        screenshotOCRLog.error("OCR page failed")
        let alert = NSAlert()
        alert.messageText = english ? "Could not load OCR" : "无法加载 OCR"
        alert.informativeText = detail
        alert.addButton(withTitle: english ? "Retry" : "重试")
        alert.addButton(withTitle: english ? "Close" : "关闭")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, Self.current === self else { return }
            if response == .alertFirstButtonReturn {
                Self.show(png: self.image, english: self.english)
            } else { self.close() }
        }
    }

    func windowWillStartLiveResize(_ notification: Notification) {
        resizedByUser = true
    }

    func windowWillClose(_ notification: Notification) {
        startupTimeout?.cancel()
        systemResult?.cancel()
        modelWork?.cancel()
        recognition?.cancel()
        activeRunner?.stop()
        browser.stopLoading()
        browser.configuration.userContentController.removeScriptMessageHandler(forName: "ocr")
        server.stop()
        image = nil
        if Self.current === self { Self.current = nil }
    }
}

private actor ScreenshotOCRModels {
    struct Archive: Decodable, Sendable {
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

    let directory: URL
    private let archives: [Archive]

    init(folder: URL) throws {
        let directory = try TranslationModelDownload.modelDirectory().appendingPathComponent("ScreenshotOCR", isDirectory: true)
        let archives = try JSONDecoder().decode([Archive].self,
                                                from: Data(contentsOf: folder.appendingPathComponent("models.json")))
        self.directory = directory
        self.archives = archives
    }

    nonisolated func sourceURL(for asset: String) -> URL? {
        archives.first { $0.asset == asset }?.preferredURL
    }

    nonisolated func archive(_ asset: String) -> Archive? {
        archives.first { $0.asset == asset }
    }

    func resolve(_ configured: [String: String], includeQuick: Bool = true) throws -> ([String: String], [String]) {
        var paths = [String: String]()
        var external = [String]()
        for file in archives where includeQuick || file.group != "quick" {
            let managed = directory.appendingPathComponent(file.name)
            let url: URL
            if let selected = configured[file.asset], file.download.hasExpectedSize(selected) {
                url = URL(fileURLWithPath: selected)
            } else { url = managed }
            guard file.download.hasExpectedSize(url.path) else { continue }
            if file.group == "quick", try !file.download.isVerified(url) { continue }
            paths[file.asset] = url.path
            if url.path != managed.path { external.append(file.asset) }
        }
        return (paths, external)
    }

    func verifiedFallback(_ configured: [String: String]) throws -> [String: String]? {
        let (paths, _) = try resolve(configured)
        guard paths["det.tar"] != nil, paths["rec.tar"] != nil else { return nil }
        return paths
    }

    func verify(_ file: Archive, _ url: URL) throws {
        guard try file.download.isVerified(url) else {
            throw TranslationError("请选择此行对应的模型文件。", "Choose the matching model file.")
        }
    }

    func verifiedVisionFiles(_ paths: [String: String]) throws -> (model: String, projector: String) {
        guard let model = paths["vl"], let projector = paths["vision"],
              let language = archive("vl"), let vision = archive("vision"),
              try language.download.isVerified(URL(fileURLWithPath: model)),
              try vision.download.isVerified(URL(fileURLWithPath: projector)) else {
            throw TranslationError("请重新选择或下载 PaddleOCR-VL-1.8。", "Choose or download PaddleOCR-VL-1.8 again.")
        }
        return (model, projector)
    }

    func remove(_ archive: Archive) throws {
        // Only managed downloads can be deleted. Chosen files are unlinked in settings.
        let path = directory.appendingPathComponent(archive.name)
        if FileManager.default.fileExists(atPath: path.path) { try FileManager.default.removeItem(at: path) }
    }
}

// WebKit needs an HTTP origin for the local module Worker and the WASM runtime.
private final class ScreenshotOCRAssets: @unchecked Sendable {
    private let listener: NWListener
    private let folder: URL
    private var modelFiles: [String: URL] = [:]
    private let queue = DispatchQueue(label: "Screenshot OCR assets")
    // Restrict the loopback asset origin to this window's private URL path.
    private let prefix = "/\(UUID().uuidString)/"
    private var connections: [ObjectIdentifier: NWConnection] = [:]

    init(folder: URL) throws {
        self.folder = folder
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters, on: .any)
    }

    func setModels(_ paths: [String: String]) {
        queue.async { [self] in
            modelFiles = paths.filter { $0.key == "det.tar" || $0.key == "rec.tar" }
                .mapValues { URL(fileURLWithPath: $0) }
        }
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
