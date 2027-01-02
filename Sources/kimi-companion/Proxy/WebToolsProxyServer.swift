import Foundation
import Network

/// 本机 Web 工具代理（ADR-0023）：只监听 127.0.0.1，路由 `/search` 与 `/fetch`，
/// 把 kimi-code 的 Moonshot 搜索 / 抓取协议翻译成 DeepSeek Search / Fetch API。
/// 鉴权头原样透传（凭据仍来自 config.toml 的 `services.*.api_key`）。
public final class WebToolsProxyServer: @unchecked Sendable {

    public typealias StartFailure = LoopbackProxyStartFailure

    public let port: UInt16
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
        port: UInt16 = WebToolsProxyConfigurator.defaultPort,
        upstreamClient: (any ProxyUpstreamClient)? = nil
    ) {
        let upstream = upstreamClient ?? URLSessionProxyUpstreamClient(configuration: Self.defaultUpstreamConfiguration())
        self.port = port
        self.upstreamClient = upstream
        self.proxy = LoopbackProxyListener(
            port: port,
            queueLabel: "com.alfred-zhong.kimi-companion.webtools-proxy"
        ) { connection, queue in
            WebToolsClientConnection(
                connection: connection,
                queue: queue,
                upstreamClient: upstream
            )
        }
    }

    static func defaultUpstreamConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionHTTPClient.ephemeralConfiguration()
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 120
        return configuration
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

private final class WebToolsClientConnection: ProxyConnection, @unchecked Sendable {

    override init(
        connection: NWConnection,
        queue: DispatchQueue,
        upstreamClient: any ProxyUpstreamClient
    ) {
        super.init(connection: connection, queue: queue, upstreamClient: upstreamClient)
    }

    // MARK: 处理

    override func handleRequest(_ request: ParsedProxyRequest) {
        watchForDisconnect()
        guard request.method.uppercased() == "POST" else {
            sendSimpleError(status: 405, message: "本地 Web 工具代理只接受 POST。")
            return
        }
        guard let target = Self.splitTarget(request.target) else {
            sendSimpleError(status: 400, message: "请求目标不合法。")
            return
        }
        guard let route = DeepSeekWebToolsTranslator.route(forLocalPath: target.path) else {
            sendSimpleError(status: 404, message: "本地 Web 工具代理只提供 /search 与 /fetch。")
            return
        }

        let task = Task { [weak self] in
            guard let self else { return }
            await self.handle(route: route, request: request)
        }
        setTask(task)
    }

    private func handle(route: DeepSeekWebToolsTranslator.Route, request: ParsedProxyRequest) async {
        let outboundURLString: String
        let outboundBody: Data
        do {
            switch route {
            case .search:
                outboundURLString = DeepSeekWebToolsTranslator.searchURL
                outboundBody = try DeepSeekWebToolsTranslator.deepSeekSearchRequest(fromMoonshotBody: request.body)
            case .fetch:
                outboundURLString = DeepSeekWebToolsTranslator.fetchURL
                outboundBody = try DeepSeekWebToolsTranslator.deepSeekFetchRequest(fromMoonshotBody: request.body)
            }
        } catch {
            let message: String
            switch error {
            case DeepSeekWebToolsTranslator.ConversionError.missingQuery:
                message = "请求缺少 text_query。"
            case DeepSeekWebToolsTranslator.ConversionError.missingURL:
                message = "请求缺少 url。"
            default:
                message = "请求体不是合法 JSON。"
            }
            sendSimpleError(status: 400, message: message)
            return
        }

        let authorization = request.headers.first {
            $0.name.lowercased() == "authorization"
        }?.value ?? ""
        let outboundHeaders: [ProxyHeader] = [
            ProxyHeader(name: "Authorization", value: authorization),
            ProxyHeader(name: "Content-Type", value: "application/json"),
            ProxyHeader(name: "Accept", value: "application/json"),
        ]
        guard let outboundURL = URL(string: outboundURLString) else {
            sendSimpleError(status: 500, message: "代理内部配置的上游地址不可用。")
            return
        }
        let outbound = ProxyUpstreamRequest(
            method: "POST",
            url: outboundURL,
            headers: outboundHeaders,
            body: outboundBody
        )

        let response: ProxyUpstreamResponse
        do {
            response = try await upstreamClient.send(outbound)
        } catch {
            if Task.isCancelled { return }
            let status: Int
            if let urlError = error as? URLError, urlError.code == .timedOut {
                status = 504
            } else {
                status = 502
            }
            let message = status == 504
                ? "本地代理等待 DeepSeek 上游超时。"
                : "本地代理无法连接 DeepSeek 上游（\(error.localizedDescription)）。"
            sendSimpleError(status: status, message: message)
            return
        }
        if Task.isCancelled {
            response.body.cancel()
            return
        }

        // 一次性读完上游响应体（Search / Fetch 都不是流式接口，响应体有界）。
        let upstreamBody: Data
        do {
            upstreamBody = try await Self.readAll(response.body)
        } catch {
            response.body.cancel()
            if Task.isCancelled { return }
            let status: Int
            if let urlError = error as? URLError, urlError.code == .timedOut {
                status = 504
            } else {
                status = 502
            }
            let message = status == 504
                ? "本地代理读取 DeepSeek 上游响应超时。"
                : "读取 DeepSeek 上游响应失败（\(error.localizedDescription)）。"
            sendSimpleError(status: status, message: message)
            return
        }
        response.body.cancel()
        if Task.isCancelled { return }

        let status = response.head.statusCode
        guard status == 200 else {
            // 错误状态码与错误体原样透传，让 kimi-code 客户端按原始原因分类 / 展示。
            let passthrough = Self.headerValue("Content-Type", in: response.head.headers) ?? "application/json"
            sendRaw(status: status, contentType: passthrough, body: upstreamBody)
            return
        }

        switch route {
        case .search:
            let translated = DeepSeekWebToolsTranslator.moonshotSearchResponse(fromDeepSeekBody: upstreamBody)
            sendRaw(status: 200, contentType: "application/json; charset=utf-8", body: translated)
        case .fetch:
            let translated = DeepSeekWebToolsTranslator.moonshotFetchResponse(fromDeepSeekBody: upstreamBody)
            sendRaw(status: 200, contentType: "text/markdown; charset=utf-8", body: translated)
        }
    }

    private static func readAll(_ body: ProxyUpstreamBody) async throws -> Data {
        var data = Data()
        while let chunk = try await body.next() {
            data.append(chunk)
        }
        return data
    }

    private static func headerValue(_ name: String, in headers: [ProxyHeader]) -> String? {
        headers.first { $0.name.lowercased() == name.lowercased() }?.value
    }

    // MARK: 写回

    private func sendRaw(status: Int, contentType: String, body: Data) {
        var head = "HTTP/1.1 \(status) \(Self.reason(for: status))\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n\r\n"
        var payload = Data(head.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { [weak self] _ in
            self?.finishAfterResponse()
        })
    }

    override func sendError(status: Int, message: String) {
        sendSimpleError(status: status, message: message)
    }

    private func sendSimpleError(status: Int, message: String) {
        let body = Self.errorEnvelope(status: status, message: message)
        sendRaw(status: status, contentType: "application/json; charset=utf-8", body: body)
    }

    private static func errorEnvelope(status: Int, message: String) -> Data {
        let type: String
        let code: String
        switch status {
        case 400: type = "invalid_request_error"; code = "proxy_invalid_request"
        case 404: type = "invalid_request_error"; code = "proxy_not_found"
        case 405: type = "invalid_request_error"; code = "proxy_method_not_allowed"
        case 504: type = "server_error"; code = "proxy_upstream_timeout"
        default: type = "server_error"; code = "proxy_upstream_unreachable"
        }
        let object: [String: Any] = [
            "error": [
                "message": message,
                "type": type,
                "code": code,
            ],
        ]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
            ?? Data(#"{"error":{"message":"proxy error","type":"server_error"}}"#.utf8)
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

    private static func reason(for status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 402: return "Payment Required"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 408: return "Request Timeout"
        case 413: return "Payload Too Large"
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
