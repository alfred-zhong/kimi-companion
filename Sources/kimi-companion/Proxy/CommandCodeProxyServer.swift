import Foundation
import Network

/// 本机 CommandCode 反向代理（ADR-0021）：只监听 127.0.0.1，透传 `/provider/v1/*`，
/// 仅在请求缺失 `CommandCode-Session-Id` 时从 JSON 请求体补入对话标识。
public final class CommandCodeProxyServer: @unchecked Sendable {

    public enum InitFailure: Error, Equatable, Sendable {
        case invalidUpstream(String)
    }

    public typealias StartFailure = LoopbackProxyStartFailure

    public let port: UInt16
    let upstreamBaseTrimmed: String
    let basePath: String
    let upstreamClient: any ProxyUpstreamClient
    /// 监听 ready 后意外失败时通知协调器（队列回调；协调器自行跳主线程）。
    var onRuntimeFailure: (@Sendable (String) -> Void)? {
        get { proxy.onRuntimeFailure }
        set {
            proxy.onRuntimeFailure = { [weak self] detail in
                self?.upstreamClient.shutdown()
                newValue?(detail)
            }
        }
    }

    private let proxy: LoopbackProxyListener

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

        var path = url.path
        if path == "/" { path = "" }
        while path.hasSuffix("/") { path.removeLast() }
        let upstream = upstreamClient ?? URLSessionProxyUpstreamClient()
        self.port = port
        self.upstreamBaseTrimmed = trimmed
        self.basePath = path
        self.upstreamClient = upstream
        self.proxy = LoopbackProxyListener(
            port: port,
            queueLabel: "com.alfred-zhong.kimi-companion.commandcode-proxy"
        ) { connection, queue in
            ProxyClientConnection(
                connection: connection,
                queue: queue,
                upstreamBaseTrimmed: trimmed,
                basePath: path,
                upstreamClient: upstream
            )
        }
    }

    /// 同步等待监听就绪（成功返回实际端口，供测试用端口 0 取临时端口）。
    public func start(timeout: TimeInterval = 3) -> Result<UInt16, StartFailure> {
        proxy.start(timeout: timeout)
    }

    public func stop() {
        proxy.stop()
        upstreamClient.shutdown()
    }
}

// MARK: - 单请求连接

private final class ProxyClientConnection: ProxyConnection, @unchecked Sendable {
    let upstreamBaseTrimmed: String
    let basePath: String

    init(
        connection: NWConnection,
        queue: DispatchQueue,
        upstreamBaseTrimmed: String,
        basePath: String,
        upstreamClient: any ProxyUpstreamClient
    ) {
        self.upstreamBaseTrimmed = upstreamBaseTrimmed
        self.basePath = basePath
        super.init(connection: connection, queue: queue, upstreamClient: upstreamClient)
    }

    // MARK: 转发

    override func handleRequest(_ request: ParsedProxyRequest) {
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

    override func sendError(status: Int, message: String) {
        sendSimpleError(status: status, message: message, path: "/")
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
