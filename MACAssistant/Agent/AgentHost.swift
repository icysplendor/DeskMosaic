import AppKit
import Combine
import CryptoKit
import CommonCrypto
import Network

@MainActor
final class AgentHost: ObservableObject {
    static let shared = AgentHost()
    private static let port: NWEndpoint.Port = 19885
    static let address = "127.0.0.1:\(port.rawValue)"
    static let instructions = "http://\(address)/ 请读取接入指南并按需查阅接口文档，使用已有凭据连接 DeskMosaic。首次配对时请单独向我索取密码，勿在回复中显示密码或令牌。"
    @Published var enabled = UserDefaults.standard.object(forKey: "agent.enabled") as? Bool ?? true
    @Published var notify = UserDefaults.standard.object(forKey: "agent.notify") as? Bool ?? true
    @Published var minutes = UserDefaults.standard.object(forKey: "agent.minutes") as? Int ?? 10
    @Published var rights = UserDefaults.standard.dictionary(forKey: "agent.rights") as? [String: Int] ?? [:]
    @Published private(set) var tokens = UserDefaults.standard.stringArray(forKey: "agent.tokens") ?? []
    @Published private(set) var running = false
    @Published private(set) var password = UserDefaults.standard.string(forKey: "agent.hash") ?? ""
    private var salt = UserDefaults.standard.string(forKey: "agent.salt") ?? ""
    private var listener: NWListener?
    private var clients: [ObjectIdentifier: NWConnection] = [:]
    private var attempts: [TimeInterval] = []
    var hasSession = false

    func save() {
        let defaults = UserDefaults.standard
        defaults.set(enabled, forKey: "agent.enabled")
        defaults.set(notify, forKey: "agent.notify")
        defaults.set(minutes, forKey: "agent.minutes")
        defaults.set(rights, forKey: "agent.rights")
        defaults.set(salt, forKey: "agent.salt")
        defaults.set(password, forKey: "agent.hash")
        defaults.set(tokens, forKey: "agent.tokens")
        SessionAudio.shared.configure(enabled, minutes)
    }
    func revoke() { tokens.removeAll(); save() }
    private func derive(_ value: String) -> String {
        var output = [UInt8](repeating: 0, count: 32)
        let bytes = Array(salt.utf8)
        let status = CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), value, value.utf8.count, bytes, bytes.count,
                                          CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 150000, &output, 32)
        return status == kCCSuccess ? Data(output).base64EncodedString() : ""
    }
    func setPassword(_ value: String) -> Bool {
        guard (4...64).contains(value.count), value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return false }
        salt = UUID().uuidString
        password = derive(value)
        revoke()
        return !password.isEmpty
    }
    func restart() {
        listener?.cancel()
        listener = nil
        running = false
        for client in clients.values { client.cancel() }
        clients.removeAll()
        SessionAudio.shared.configure(enabled, minutes)
        guard enabled else { return }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: Self.port)
        guard let server = try? NWListener(using: params) else { return }
        listener = server
        server.stateUpdateHandler = { [weak server] state in
            Task { @MainActor in
                guard let server, self.listener === server else { return }
                if case .ready = state { self.running = true } else { self.running = false }
            }
        }
        server.newConnectionHandler = { [weak server] client in
            Task { @MainActor in
                guard let server, self.listener === server, self.clients.count < 8 else { client.cancel(); return }
                self.clients[ObjectIdentifier(client)] = client
                client.start(queue: .main)
                self.receive(client, Data())
                DispatchQueue.main.asyncAfter(deadline: .now() + 25) { [weak client] in
                    if let client { self.close(client) }
                }
            }
        }
        server.start(queue: .main)
    }
    private func close(_ client: NWConnection) {
        clients.removeValue(forKey: ObjectIdentifier(client))
        client.cancel()
    }
    private func receive(_ client: NWConnection, _ pending: Data) {
        client.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, done, error in
            Task { @MainActor in
                guard let data, !data.isEmpty, error == nil, self.clients[ObjectIdentifier(client)] != nil else { self.close(client); return }
                var buffer = pending
                buffer.append(data)
                guard let split = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                    if done || buffer.count > 8192 { self.close(client) } else { self.receive(client, buffer) }
                    return
                }
                guard split.lowerBound <= 8192, let header = String(data: buffer[..<split.lowerBound], encoding: .ascii) else { self.close(client); return }
                let lines = header.components(separatedBy: "\r\n")
                let request = lines[0].components(separatedBy: " ")
                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    let pair = line.components(separatedBy: ":")
                    let name = pair[0].lowercased().trimmingCharacters(in: .whitespaces)
                    guard pair.count > 1, headers[name] == nil else { self.close(client); return }
                    headers[name] = pair.dropFirst().joined(separator: ":").trimmingCharacters(in: .whitespaces)
                }
                guard request.count == 3, headers["host"] == Self.address, headers["origin"] == nil,
                      (headers["sec-fetch-site"] == nil || (request[0] == "GET" && request[1] == "/")),
                      headers["transfer-encoding"] == nil,
                      let length = Int(headers["content-length"] ?? "0"), (0...8388608).contains(length) else { self.close(client); return }
                let body = buffer[split.upperBound...]
                if body.count < length && !done { self.receive(client, buffer); return }
                guard body.count == length else { self.close(client); return }
                await self.route(client, method: request[0], path: request[1], headers: headers, body: body)
            }
        }
    }
    static func resource(_ name: String) -> Data? {
        guard let folder = Bundle.main.url(forResource: "NotebookWeb", withExtension: nil) else { return nil }
        return try? Data(contentsOf: folder.appendingPathComponent(name))
    }
    private func route(_ client: NWConnection, method: String, path: String, headers: [String: String], body: Data) async {
        func send(_ data: Data, _ status: Int = 200, _ type: String = "application/json") {
            let head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")\r\nContent-Type: \(type)\r\nContent-Length: \(data.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
            client.send(content: Data(head.utf8) + data, completion: .contentProcessed { _ in
                Task { @MainActor in self.close(client) }
            })
        }
        func json(_ result: [String: Any], _ code: Int = 200) {
            send((try? JSONSerialization.data(withJSONObject: result)) ?? Data("{}".utf8), code)
        }
        func fail(_ error: String, _ code: Int) { json(["error": error], code) }
        if method == "GET" {
            if path == "/health" { json(["service": "DeskMosaic", "version": 1]) }
            else if path == "/", let data = Self.resource("SKILL.md") { send(data, 200, "text/plain; charset=utf-8") }
            else if path == "/skill.md", let data = Self.resource("SKILL.md") { send(data, 200, "text/markdown; charset=utf-8") }
            else if path == "/openapi.json", let data = Self.resource("openapi.json") { send(data) }
            else { fail("not_found", 404) }
            return
        }
        guard method == "POST", path.hasPrefix("/api/v1/"), headers["content-type"]?.split(separator: ";").first == "application/json",
              let args = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { fail("invalid_request", 400); return }
        let tool = String(path.dropFirst(8))
        func hash(_ value: String) -> String { Data(SHA256.hash(data: Data(value.utf8))).base64EncodedString() }
        if tool == "pair" {
            let now = ProcessInfo.processInfo.systemUptime
            attempts.removeAll { now - $0 > 60 }
            guard attempts.count < 5 else { fail("retry_later", 429); return }
            attempts.append(now)
            guard !password.isEmpty, let value = args["password"] as? String, value.utf8.count <= 64, derive(value) == password else { fail("pairing_denied", 401); return }
            let token = UUID().uuidString + UUID().uuidString
            tokens.append(hash(token))
            save()
            json(["token": token])
            return
        }
        guard let auth = headers["authorization"], auth.hasPrefix("Bearer "), tokens.contains(hash(String(auth.dropFirst(7)))) else { fail("unauthorized", 401); return }
        if ["audio","status","transcript"].contains(tool) {
            guard hasSession else {
                if tool == "status" { json(["capture": false, "running": false, "recording": false]) }
                else { fail("no_session", 409) }
                return
            }
            let response = TranslationWindowController.shared.agentRead(tool, args)
            if tool == "audio" {
                guard let clip = await Task.detached(operation: { SessionAudio.shared.clip(args) }).value else { fail("range_unavailable", 416); return }
                send(clip, 200, "audio/wav")
            } else { json(response) }
            return
        }
        guard !["books","history","undo"].contains(tool) else { fail("not_found", 404); return }
        guard let result = await NotebookWindowController.shared.agentRequest(tool, args) else { fail("invalid_or_busy", 409); return }
        json(result, result["error"] == nil ? 200 : 409)
    }
}
