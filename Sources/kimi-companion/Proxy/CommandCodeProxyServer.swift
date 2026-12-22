import Foundation
import Network

/// 本机 CommandCode 反向代理（ADR-0021）：只监听 127.0.0.1，透传 `/provider/v1/*`，
/// 仅在请求缺失 `CommandCode-Session-Id` 时从 JSON 请求体补入对话标识。
public final class CommandCodeProxyServer: @unchecked Sendable {

    public enum InitFailure: Error, Equatable, Sendable {
        case invalidUpstream(String)
    }

    public enum StartFailure: Error, Equatable, Sendable {
        case invalidPort
        case listenerFailed(String)
        case timedOut
    }

    public let port: UInt16
    let upstreamBaseTrimmed: String
    let basePath: String
    let upstreamClient: any ProxyUpstreamClient
    /// 监听 ready 后意外失败时通知协调器（队列回调；协调器自行跳主线程）。
    var onRuntimeFailure: (@Sendable (String) -> Void)?

    private let queue = DispatchQueue(label: "com.alfred-zhong.kimi-companion.commandcode-proxy")
    private let lock = NSLock()
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: ProxyClientConnection] = [:]

    public init(
        port: UInt16 = CommandCodeProxyConfigurator.defaultPort,
        upstreamBaseURL: String,
        upstreamClient: (any ProxyUpstreamClient)? = nil
    ) throws {
        var trimmed = upstreamBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard let url = URL(string: trimmed),
              url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty
        else { throw InitFailure.invalidUpstream(upstreamBaseURL) }

        self.port = port
        self.upstreamBaseTrimmed = trimmed
        var path = url.path
        if path == "/" { path = "" }
        while path.hasSuffix("/") { path.removeLast() }
        self.basePath = path
        self.upstreamClient = upstreamClient ?? URLSessionProxyUpstreamClient()
    }

    /// 同步等待监听就绪（成功返回实际端口，供测试用端口 0 取临时端口）。
    public func start(timeout: TimeInterval = 3) -> Result<UInt16, StartFailure> {
        lock.lock()
        if listener != nil {
            lock.unlock()
            return .failure(.listenerFailed("代理已在运行"))
        }
        lock.unlock()

        let nwPort: NWEndpoint.Port
        if port == 0 {
            nwPort = .any
        } else {
            guard let p = NWEndpoint.Port(rawValue: port) else {
                return .failure(.invalidPort)
            }
            nwPort = p
        }

        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: nwPort)
        let newListener: NWListener
        do {
            // requiredLocalEndpoint 已带端口；再传 on: 会以 EINVAL 初始化失败。
            newListener = try NWListener(using: parameters)
        } catch {
            return .failure(.listenerFailed("无法初始化本地监听：\(error.localizedDescription)"))
        }

        let state = ListenerStartState()
        let semaphore = DispatchSemaphore(value: 0)
        let configuredPort = self.port
        newListener.stateUpdateHandler = { [weak newListener, weak self] stateUpdate in
            switch stateUpdate {
            case .ready:
                let boundPort = newListener?.port?.rawValue ?? 0
                if state.resolve(.success(boundPort)) { semaphore.signal() }
            case .failed(let error):
                newListener?.cancel()
                let detail = "无法监听 127.0.0.1:\(configuredPort)：\(error.localizedDescription)"
                if state.resolve(.failure(.listenerFailed(detail))) {
                    semaphore.signal()
                } else {
                    self?.handleRuntimeListenerFailure(detail)
                }
            default:
                break
            }
        }
        newListener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }

        lock.lock()
        listener = newListener
        lock.unlock()
        newListener.start(queue: queue)

        if semaphore.wait(timeout: .now() + max(0.1, timeout)) == .timedOut {
            newListener.cancel()
            lock.lock()
            if listener === newListener { listener = nil }
            lock.unlock()
            return .failure(.timedOut)
        }

        switch state.result {
        case .success(let boundPort):
            return .success(boundPort)
        case .failure(let failure):
            lock.lock()
            if listener === newListener { listener = nil }
            lock.unlock()
            newListener.cancel()
            return .failure(failure)
        case .none:
            newListener.cancel()
            lock.lock()
            if listener === newListener { listener = nil }
            lock.unlock()
            return .failure(.timedOut)
        }
    }

    public func stop() {
        lock.lock()
        let currentListener = listener
        listener = nil
        let allConnections = Array(connections.values)
        connections.removeAll()
        lock.unlock()
        currentListener?.cancel()
        for connection in allConnections { connection.cancel() }
        upstreamClient.shutdown()
    }

    private func handleRuntimeListenerFailure(_ detail: String) {
        stop()
        onRuntimeFailure?(detail)
    }

    private func accept(_ connection: NWConnection) {
        let client = ProxyClientConnection(
            connection: connection,
            queue: queue,
            upstreamBaseTrimmed: upstreamBaseTrimmed,
            basePath: basePath,
            upstreamClient: upstreamClient
        )
        let key = ObjectIdentifier(client)
        client.onClose = { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.connections.removeValue(forKey: key)
            self.lock.unlock()
        }
        lock.lock()
        connections[key] = client
        lock.unlock()
        client.start()
    }
}

private final class ListenerStartState: @unchecked Sendable {
    private let lock = NSLock()
    private var settled = false
    private var stored: Result<UInt16, CommandCodeProxyServer.StartFailure>?

    var result: Result<UInt16, CommandCodeProxyServer.StartFailure>? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func resolve(_ result: Result<UInt16, CommandCodeProxyServer.StartFailure>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !settled else { return false }
        settled = true
        stored = result
        return true
    }
}

// MARK: - HTTP/1.1 解析

struct ParsedProxyRequest {
    let method: String
    let target: String
    let headers: [ProxyHeader]
    let body: Data
}

enum ProxyHTTPParseResult {
    case incomplete(expectContinue: Bool)
    case complete(ParsedProxyRequest)
    case badRequest(status: Int, message: String)
}

enum ProxyHTTPParser {

    static let maxHeaderBytes = 128 * 1024
    static let maxBodyBytes = 33_554_432

    static func parse(_ buffer: Data) -> ProxyHTTPParseResult {
        guard let headerDelimiter = find([13, 10, 13, 10], in: buffer) else {
            if buffer.count > maxHeaderBytes {
                return .badRequest(status: 431, message: "请求头过大")
            }
            return .incomplete(expectContinue: false)
        }
        if headerDelimiter.lowerBound > maxHeaderBytes {
            return .badRequest(status: 431, message: "请求头过大")
        }
        let headerData = buffer.subdata(in: 0..<headerDelimiter.lowerBound)
        let headerText = String(data: headerData, encoding: .utf8)
            ?? String(data: headerData, encoding: .isoLatin1)
        guard let headerText else {
            return .badRequest(status: 400, message: "请求头不是有效文本")
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            return .badRequest(status: 400, message: "缺少请求行")
        }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard parts.count == 3, parts[2].hasPrefix("HTTP/1.") else {
            return .badRequest(status: 400, message: "请求行格式不正确")
        }
        let method = parts[0]
        let target = parts[1]

        var headers: [ProxyHeader] = []
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else {
                return .badRequest(status: 400, message: "请求头格式不正确")
            }
            let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else {
                return .badRequest(status: 400, message: "请求头名称为空")
            }
            headers.append(ProxyHeader(name: name, value: value))
        }

        let expectContinue = headers.contains {
            $0.name.lowercased() == "expect" && $0.value.lowercased().contains("100-continue")
        }
        let transferEncoding = headers
            .filter { $0.name.lowercased() == "transfer-encoding" }
            .map { $0.value.lowercased() }
            .joined(separator: ",")
        let bodyStart = headerDelimiter.upperBound

        if transferEncoding.contains("chunked") {
            switch decodeChunked(buffer, from: bodyStart) {
            case .complete(let body):
                return .complete(ParsedProxyRequest(method: method, target: target, headers: headers, body: body))
            case .incomplete:
                return .incomplete(expectContinue: expectContinue)
            case .badRequest(let status, let message):
                return .badRequest(status: status, message: message)
            }
        }

        let contentLengths = headers
            .filter { $0.name.lowercased() == "content-length" }
            .map { $0.value.trimmingCharacters(in: .whitespaces) }
        if let first = contentLengths.first {
            if contentLengths.contains(where: { $0 != first }) {
                return .badRequest(status: 400, message: "Content-Length 不一致")
            }
            guard let length = Int(first), length >= 0 else {
                return .badRequest(status: 400, message: "Content-Length 不合法")
            }
            if length > maxBodyBytes {
                return .badRequest(status: 413, message: "请求体超过 32 MiB")
            }
            let end = bodyStart + length
            guard buffer.count >= end else {
                return .incomplete(expectContinue: expectContinue)
            }
            let body = buffer.subdata(in: bodyStart..<end)
            return .complete(ParsedProxyRequest(method: method, target: target, headers: headers, body: body))
        }

        return .complete(ParsedProxyRequest(method: method, target: target, headers: headers, body: Data()))
    }

    private enum ChunkedResult {
        case incomplete
        case complete(Data)
        case badRequest(status: Int, message: String)
    }

    private static func decodeChunked(_ buffer: Data, from start: Int) -> ChunkedResult {
        var index = start
        var body = Data()
        let crlf: [UInt8] = [13, 10]
        while true {
            guard let lineRange = find(crlf, in: buffer, from: index) else {
                return .incomplete
            }
            let lineData = buffer.subdata(in: index..<lineRange.lowerBound)
            let line = String(data: lineData, encoding: .ascii) ?? ""
            let sizeText = line.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
                .first
                .map(String.init)?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard let size = Int(sizeText, radix: 16), size >= 0 else {
                return .badRequest(status: 400, message: "chunked 块大小不合法")
            }
            index = lineRange.upperBound
            if size == 0 {
                // Consume trailers until an empty line.
                while true {
                    guard let trailerRange = find(crlf, in: buffer, from: index) else {
                        return .incomplete
                    }
                    let empty = trailerRange.lowerBound == index
                    index = trailerRange.upperBound
                    if empty { return .complete(body) }
                }
            }
            if size > maxBodyBytes - body.count {
                return .badRequest(status: 413, message: "请求体超过 32 MiB")
            }
            guard size <= buffer.count - index else { return .incomplete }
            let end = index + size
            guard buffer.count >= end, buffer.count - end >= 2 else { return .incomplete }
            body.append(buffer.subdata(in: index..<end))
            index = end + 2
        }
    }

    static func find(_ needle: [UInt8], in data: Data, from start: Int = 0) -> Range<Int>? {
        let count = data.count
        guard !needle.isEmpty, start >= 0, count >= needle.count, start <= count - needle.count else {
            return nil
        }
        return data.withUnsafeBytes { raw -> Range<Int>? in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            let limit = count - needle.count
            var i = start
            while i <= limit {
                var matched = true
                var j = 0
                while j < needle.count {
                    if base[i + j] != needle[j] {
                        matched = false
                        break
                    }
                    j += 1
                }
                if matched { return i..<(i + needle.count) }
                i += 1
            }
            return nil
        }
    }
}

// MARK: - 单请求连接

private final class ProxyClientConnection: @unchecked Sendable {

    let connection: NWConnection
    let queue: DispatchQueue
    let upstreamBaseTrimmed: String
    let basePath: String
    let upstreamClient: any ProxyUpstreamClient
    /// 监听 ready 后意外失败时通知协调器（队列回调；协调器自行跳主线程）。
    var onRuntimeFailure: (@Sendable (String) -> Void)?
    var onClose: (() -> Void)?

    private var buffer = Data()
    private var sentContinue = false
    private let stateLock = NSLock()
    private var processingTask: Task<Void, Never>?
    private var cancelled = false
    private let closeLock = NSLock()
    private var didClose = false

    init(
        connection: NWConnection,
        queue: DispatchQueue,
        upstreamBaseTrimmed: String,
        basePath: String,
        upstreamClient: any ProxyUpstreamClient
    ) {
        self.connection = connection
        self.queue = queue
        self.upstreamBaseTrimmed = upstreamBaseTrimmed
        self.basePath = basePath
        self.upstreamClient = upstreamClient
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.receiveMore()
            case .failed, .cancelled:
                self.cancelProcessing()
                self.finishClose()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    func cancel() {
        cancelProcessing()
        connection.cancel()
        finishClose()
    }

    private func finishClose() {
        closeLock.lock()
        let first = !didClose
        didClose = true
        closeLock.unlock()
        guard first else { return }
        onClose?()
    }

    private func setTask(_ task: Task<Void, Never>) {
        stateLock.lock()
        if cancelled {
            stateLock.unlock()
            task.cancel()
        } else {
            processingTask = task
            stateLock.unlock()
        }
    }

    private func cancelProcessing() {
        stateLock.lock()
        cancelled = true
        let task = processingTask
        stateLock.unlock()
        task?.cancel()
    }

    // MARK: 接收

    private func receiveMore() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let error {
                _ = error
                self.closeFromPeer()
                return
            }
            if let data, !data.isEmpty { self.buffer.append(data) }

            switch ProxyHTTPParser.parse(self.buffer) {
            case .incomplete(let expectContinue):
                if expectContinue && !self.sentContinue {
                    self.sentContinue = true
                    self.connection.send(
                        content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8),
                        completion: .contentProcessed { _ in }
                    )
                }
                if isComplete {
                    self.closeFromPeer()
                } else {
                    self.receiveMore()
                }
            case .complete(let request):
                self.buffer = Data()
                self.beginProcessing(request)
            case .badRequest(let status, let message):
                self.buffer = Data()
                self.sendSimpleError(status: status, message: message, path: "/")
            }
        }
    }

    private func closeFromPeer() {
        cancelProcessing()
        connection.cancel()
        finishClose()
    }

    /// 请求解析完成后继续保持一次 receive：对端关闭（FIN / RST）时立刻取消上游任务。
    private func watchForDisconnect() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] _, _, isComplete, error in
            guard let self else { return }
            if error != nil || isComplete {
                self.cancelProcessing()
                return
            }
            self.watchForDisconnect()
        }
    }

    // MARK: 转发

    private func beginProcessing(_ request: ParsedProxyRequest) {
        watchForDisconnect()
        guard let target = Self.splitTarget(request.target) else {
            sendSimpleError(status: 400, message: "请求目标不合法", path: "/")
            return
        }
        guard Self.isSafePath(target.path) else {
            sendSimpleError(status: 400, message: "请求路径包含不安全的路径段。", path: "/")
            return
        }
        guard let upstreamURL = upstreamURL(path: target.path, query: target.query) else {
            let prefix = basePath.isEmpty ? "/" : "\(basePath)/"
            sendSimpleError(status: 404, message: "本地代理只转发 \(prefix) 下的路径。", path: target.path)
            return
        }
        let outbound = makeOutboundRequest(request, url: upstreamURL)

        let task = Task { [weak self] in
            guard let self else { return }
            let response: ProxyUpstreamResponse
            do {
                response = try await self.upstreamClient.send(outbound)
            } catch {
                if !Task.isCancelled {
                    self.sendProxyError(error, path: target.path)
                }
                return
            }
            if Task.isCancelled {
                response.body.cancel()
                return
            }
            do {
                try await self.sendUpstream(response)
                self.finishAfterResponse()
            } catch {
                response.body.cancel()
                self.connection.cancel()
                self.finishClose()
            }
        }
        setTask(task)
    }

    private func makeOutboundRequest(_ request: ParsedProxyRequest, url: URL) -> ProxyUpstreamRequest {
        var out: [ProxyHeader] = []
        var existingSessionValue: String?
        for header in request.headers {
            let lower = header.name.lowercased()
            if lower == CommandCodeSessionIdentity.headerName.lowercased() {
                let trimmed = header.value.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty {
                    if existingSessionValue == nil { existingSessionValue = trimmed }
                    out.append(header)
                }
                continue
            }
            if Self.forbiddenRequestHeaders.contains(lower) { continue }
            out.append(header)
        }
        switch CommandCodeSessionIdentity.resolve(existingHeader: existingSessionValue, body: request.body) {
        case .inject(let value):
            out.append(ProxyHeader(name: CommandCodeSessionIdentity.headerName, value: value))
        case .keepExisting, .none:
            break
        }
        return ProxyUpstreamRequest(
            method: request.method,
            url: url,
            headers: out,
            body: request.body
        )
    }

    private func sendUpstream(_ response: ProxyUpstreamResponse) async throws {
        let status = response.head.statusCode
        let bodyAllowed = !(100..<200).contains(status) && status != 204 && status != 304

        var head = "HTTP/1.1 \(status) \(Self.reason(for: status))\r\n"
        for header in response.head.headers {
            let lower = header.name.lowercased()
            if Self.forbiddenResponseHeaders.contains(lower) { continue }
            head += "\(header.name): \(header.value)\r\n"
        }
        if bodyAllowed {
            head += "Transfer-Encoding: chunked\r\n"
        }
        head += "Connection: close\r\n\r\n"
        try await sendAsync(Data(head.utf8))

        let body = response.body
        defer { body.cancel() }

        if bodyAllowed {
            try await withTaskCancellationHandler {
                while let chunk = try await body.next() {
                    try Task.checkCancellation()
                    if chunk.isEmpty { continue }
                    var framed = Data()
                    framed.append(Data(String(chunk.count, radix: 16).utf8))
                    framed.append(Data("\r\n".utf8))
                    framed.append(chunk)
                    framed.append(Data("\r\n".utf8))
                    try await sendAsync(framed)
                }
                try Task.checkCancellation()
                try await sendAsync(Data("0\r\n\r\n".utf8))
            } onCancel: {
                body.cancel()
            }
        }
    }

    private func sendAsync(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    private func finishAfterResponse() {
        connection.send(
            content: nil,
            contentContext: .defaultMessage,
            isComplete: true,
            completion: .contentProcessed { [weak self] _ in
                guard let self else { return }
                self.connection.cancel()
                self.finishClose()
            }
        )
    }

    private func sendProxyError(_ error: Error, path: String) {
        let status: Int
        if let urlError = error as? URLError, urlError.code == .timedOut {
            status = 504
        } else if error is CancellationError {
            return
        } else {
            status = 502
        }
        let detail: String
        if let urlError = error as? URLError {
            detail = urlError.localizedDescription
        } else {
            detail = error.localizedDescription
        }
        let message = status == 504
            ? "本地代理等待 CommandCode 上游超时。"
            : "本地代理无法连接 CommandCode 上游（\(detail)）。"
        sendSimpleError(status: status, message: message, path: path)
    }

    private func sendSimpleError(status: Int, message: String, path: String) {
        let body = Self.errorEnvelope(status: status, message: message, path: path)
        var payload = Data(
            "HTTP/1.1 \(status) \(Self.reason(for: status))\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8
        )
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { [weak self] _ in
            self?.finishAfterResponse()
        })
    }

    private static func errorEnvelope(status: Int, message: String, path: String) -> Data {
        let object: [String: Any]
        if path.hasSuffix("/messages") {
            let type: String
            switch status {
            case 400: type = "invalid_request_error"
            case 401, 403: type = "permission_error"
            case 429: type = "rate_limit_error"
            case 502, 503, 504, 500: type = "api_error"
            default: type = "api_error"
            }
            object = [
                "type": "error",
                "error": ["type": type, "message": message],
            ]
        } else {
            let type: String
            let code: String
            switch status {
            case 400: type = "invalid_request_error"; code = "proxy_invalid_request"
            case 404: type = "invalid_request_error"; code = "proxy_not_found"
            case 413: type = "invalid_request_error"; code = "proxy_request_too_large"
            case 504: type = "server_error"; code = "proxy_upstream_timeout"
            default: type = "server_error"; code = "proxy_upstream_unreachable"
            }
            object = [
                "error": [
                    "message": message,
                    "type": type,
                    "code": code,
                ],
            ]
        }
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
            ?? Data(#"{"error":{"message":"proxy error","type":"server_error"}}"#.utf8)
    }

    // MARK: 路由 / 头 / 状态码

    private func upstreamURL(path: String, query: String?) -> URL? {
        if path == "/alpha" || path.hasPrefix("/alpha/") { return nil }
        let suffix: String
        if basePath.isEmpty {
            guard path.hasPrefix("/") else { return nil }
            suffix = path
        } else if path == basePath {
            suffix = ""
        } else if path.hasPrefix(basePath + "/") {
            suffix = String(path.dropFirst(basePath.count))
        } else {
            return nil
        }
        var string = upstreamBaseTrimmed + suffix
        if let query { string += "?" + query }
        return URL(string: string)
    }

    private static func isSafePath(_ path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        if path.contains("\\") { return false }
        for rawSegment in path.split(separator: "/", omittingEmptySubsequences: false) {
            if rawSegment.isEmpty { continue }
            guard let decoded = String(rawSegment).removingPercentEncoding else { return false }
            if decoded == "." || decoded == ".." { return false }
            if decoded.contains("/") || decoded.contains("\\") { return false }
            if decoded.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
                return false
            }
        }
        return true
    }

    private static func splitTarget(_ target: String) -> (path: String, query: String?)? {
        guard target.hasPrefix("/") else { return nil }
        if let mark = target.firstIndex(of: "?") {
            let path = String(target[..<mark])
            let query = String(target[target.index(after: mark)...])
            return (path, query)
        }
        return (target, nil)
    }

    private static let forbiddenRequestHeaders: Set<String> = [
        "host", "connection", "keep-alive", "proxy-connection", "proxy-authorization",
        "transfer-encoding", "te", "trailer", "upgrade", "expect", "content-length",
        "accept-encoding",
    ]

    private static let forbiddenResponseHeaders: Set<String> = [
        "connection", "keep-alive", "proxy-connection", "transfer-encoding", "te",
        "trailer", "upgrade", "content-length", "content-encoding",
    ]

    private static func reason(for status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 201: return "Created"
        case 204: return "No Content"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 413: return "Payload Too Large"
        case 422: return "Unprocessable Entity"
        case 429: return "Too Many Requests"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        case 502: return "Bad Gateway"
        case 503: return "Service Unavailable"
        case 504: return "Gateway Timeout"
        default: return "Status"
        }
    }
}
