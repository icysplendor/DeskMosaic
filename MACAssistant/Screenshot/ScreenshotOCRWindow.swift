import AppKit
import Network
import WebKit

@MainActor
final class ScreenshotOCRWindow: NSWindowController, NSWindowDelegate, WKNavigationDelegate, WKScriptMessageHandler {
    private static var current: ScreenshotOCRWindow?
    private let browser: WKWebView
    private let server: ScreenshotOCRAssets
    private let english: Bool
    private var image: Data?
    private var page: URL?
    private var failed = false

    static func show(png: Data, english: Bool) {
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

    private init(png: Data, assets: URL, english: Bool) throws {
        image = png
        self.english = english
        server = try ScreenshotOCRAssets(folder: assets)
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
        if action == "ready", let image {
            self.image = nil
            browser.callAsyncJavaScript(
                "window.runScreenshotOCR(png, english)",
                arguments: ["png": image.base64EncodedString(), "english": english],
                in: nil, in: .page
            ) { [weak self] result in
                if case .failure = result { self?.showLoadError() }
            }
        } else if action == "copy", let text = body["text"] as? String {
            let clipboard = NSPasteboard.general
            clipboard.clearContents()
            let copied = clipboard.setString(text, forType: .string)
            browser.evaluateJavaScript("window.ocrCopyResult(\(copied))")
        }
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
        browser.stopLoading()
        browser.configuration.userContentController.removeScriptMessageHandler(forName: "ocr")
        server.stop()
        image = nil
        if Self.current === self { Self.current = nil }
    }
}

// WebKit needs an HTTP origin for the local module Worker and the WASM runtime.
private final class ScreenshotOCRAssets: @unchecked Sendable {
    private let listener: NWListener
    private let folder: URL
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
                let url = folder.appendingPathComponent(String(path))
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
        let headers = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(content?.count ?? 0)\r\nConnection: close\r\nX-Content-Type-Options: nosniff\r\n\r\n"
        let body = content ?? Data()
        connection.send(content: Data(headers.utf8), completion: .contentProcessed { [weak self] error in
            guard error == nil else { self?.finish(id); return }
            connection.send(content: body, isComplete: true, completion: .contentProcessed { [weak self] _ in self?.finish(id) })
        })
    }
}
