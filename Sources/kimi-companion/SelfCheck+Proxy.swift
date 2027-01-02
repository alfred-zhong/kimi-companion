import AppKit
import Combine
import Foundation
import Network

extension SelfCheck {
    // MARK: - CommandCode 本地代理（ADR-0021）：HTTP 服务器端到端（本地回环 + fake 上游）
    static func section42(_ support: SelfCheckSupport) {
        func check(_ name: String, _ cond: Bool) { support.check(name, cond) }
        func shanghai(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
            support.shanghai(year, month, day, hour, minute)
        }
        func sync<T: Sendable>(_ op: @escaping @Sendable () async -> T) -> T { support.sync(op) }
        func syncResult<T: Sendable>(_ op: @escaping @Sendable () async throws -> T) -> Result<T, Error> {
            support.syncResult(op)
        }
        let now = support.now
        _ = now

        do {
            struct CallResult: @unchecked Sendable {
                let status: Int
                let body: Data
                let contentType: String?
            }

            final class FakeUpstream: ProxyUpstreamClient, @unchecked Sendable {
                private let lock = NSLock()
                private var recorded: [ProxyUpstreamRequest] = []
                var head = ProxyUpstreamResponseHead(statusCode: 200, headers: [])
                var chunks: [Data] = []
                var failure: Error?
                var bodyOverride: ProxyUpstreamBody?

                func configure(
                    head: ProxyUpstreamResponseHead,
                    chunks: [Data],
                    failure: Error? = nil
                ) {
                    lock.lock()
                    self.head = head
                    self.chunks = chunks
                    self.failure = failure
                    self.bodyOverride = nil
                    lock.unlock()
                }

                func setBodyOverride(_ body: ProxyUpstreamBody?) {
                    lock.lock()
                    self.bodyOverride = body
                    lock.unlock()
                }

                func resetRequests() {
                    lock.lock()
                    recorded = []
                    lock.unlock()
                }

                func requests() -> [ProxyUpstreamRequest] {
                    lock.lock()
                    defer { lock.unlock() }
                    return recorded
                }

                func send(_ request: ProxyUpstreamRequest) async throws -> ProxyUpstreamResponse {
                    let snapshot: (
                        head: ProxyUpstreamResponseHead,
                        chunks: [Data],
                        failure: Error?,
                        override: ProxyUpstreamBody?
                    ) = lock.withLock {
                        recorded.append(request)
                        return (self.head, self.chunks, self.failure, self.bodyOverride)
                    }
                    let head = snapshot.head
                    let chunks = snapshot.chunks
                    if let failure = snapshot.failure { throw failure }
                    if let override = snapshot.override {
                        return ProxyUpstreamResponse(head: head, body: override)
                    }
                    return ProxyUpstreamResponse(
                        head: head,
                        body: ProxyUpstreamBody(chunks: chunks, cancel: {})
                    )
                }
            }

            func upstreamHeader(_ request: ProxyUpstreamRequest, _ name: String) -> String? {
                request.headers.filter { $0.name.lowercased() == name.lowercased() }.map(\.value).last
            }

            let fake = FakeUpstream()
            let server = try? CommandCodeProxyServer(
                port: 0,
                upstreamBaseURL: "https://upstream.test/provider/v1",
                upstreamClient: fake
            )
            check("Proxy.Server.init", server != nil)
            if let server {
                let started = server.start(timeout: 3)
                check("Proxy.Server.start", started.value != nil)
                if let port = started.value {
                    let session = URLSession(configuration: URLSessionHTTPClient.ephemeralConfiguration())

                    func call(_ request: URLRequest) -> Result<CallResult, Error> {
                        syncResult {
                            let (data, response) = try await session.data(for: request)
                            guard let http = response as? HTTPURLResponse else {
                                throw URLError(.badServerResponse)
                            }
                            return CallResult(
                                status: http.statusCode,
                                body: data,
                                contentType: http.value(forHTTPHeaderField: "Content-Type")
                            )
                        }
                    }

                    func makeRequest(
                        path: String,
                        method: String = "POST",
                        headers: [String: String] = [:],
                        body: Data? = nil
                    ) -> URLRequest {
                        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
                        request.httpMethod = method
                        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
                        request.httpBody = body
                        return request
                    }

                    // 1. 流式响应 + 从 prompt_cache_key 注入 header + 头/体/查询串透传。
                    let promptBody = Data(#"{"model":"deepseek/deepseek-v4.1-flash","input":"hi","prompt_cache_key":"sess-A"}"#.utf8)
                    fake.configure(
                        head: ProxyUpstreamResponseHead(statusCode: 200, headers: [
                            ProxyHeader(name: "Content-Type", value: "text/event-stream"),
                            ProxyHeader(name: "X-Upstream", value: "yes"),
                        ]),
                        chunks: [Data("data: 1\n\n".utf8), Data("data: 2\n\n".utf8)]
                    )
                    let ok = call(makeRequest(
                        path: "/provider/v1/responses?x=1",
                        headers: [
                            "Authorization": "Bearer key",
                            "Content-Type": "application/json",
                            "x-cmd-zdr": "1",
                        ],
                        body: promptBody
                    ))
                    check("Proxy.Server.okStatus", ok.value?.status == 200)
                    check("Proxy.Server.streamedBody",
                          ok.value?.body == Data("data: 1\n\ndata: 2\n\n".utf8))
                    check("Proxy.Server.contentType", ok.value?.contentType == "text/event-stream")
                    let firstRequest = fake.requests().first
                    check("Proxy.Server.forwardedOnce", fake.requests().count == 1)
                    check("Proxy.Server.upstreamURL",
                          firstRequest?.url.absoluteString == "https://upstream.test/provider/v1/responses?x=1")
                    check("Proxy.Server.method", firstRequest?.method == "POST")
                    check("Proxy.Server.injectedPromptKey",
                          firstRequest.map { upstreamHeader($0, "CommandCode-Session-Id") == "sess-A" } == true)
                    check("Proxy.Server.authPassed",
                          firstRequest.map { upstreamHeader($0, "Authorization") == "Bearer key" } == true)
                    check("Proxy.Server.zdrPassed",
                          firstRequest.map { upstreamHeader($0, "x-cmd-zdr") == "1" } == true)
                    check("Proxy.Server.contentTypePassed",
                          firstRequest.map { upstreamHeader($0, "Content-Type") == "application/json" } == true)
                    check("Proxy.Server.bodyUntouched", firstRequest?.body == promptBody)
                    check("Proxy.Server.noHostHeader",
                          firstRequest.map { upstreamHeader($0, "Host") == nil } == true)
                    check("Proxy.Server.stripsAcceptEncoding",
                          firstRequest.map { upstreamHeader($0, "Accept-Encoding") == nil } == true)

                    // 2. 已有 header 原样保留，不覆盖。
                    fake.resetRequests()
                    _ = call(makeRequest(
                        path: "/provider/v1/responses",
                        headers: ["CommandCode-Session-Id": "manual-id"],
                        body: promptBody
                    ))
                    check("Proxy.Server.keepsExistingHeader",
                          fake.requests().first.map { upstreamHeader($0, "CommandCode-Session-Id") == "manual-id" } == true)
                    check("Proxy.Server.existingHeaderNotDuplicated",
                          fake.requests().first.map {
                              $0.headers.filter { $0.name.lowercased() == "commandcode-session-id" }.count == 1
                          } == true)

                    // 3. 取不到合法标识 → 不补 header，原样转发。
                    fake.resetRequests()
                    _ = call(makeRequest(
                        path: "/provider/v1/responses",
                        headers: ["Content-Type": "application/json"],
                        body: Data(#"{"model":"x"}"#.utf8)
                    ))
                    check("Proxy.Server.noHeaderWhenMissing",
                          fake.requests().first.map { upstreamHeader($0, "CommandCode-Session-Id") == nil } == true)

                    // 4. /messages 的 metadata.user_id。
                    fake.resetRequests()
                    _ = call(makeRequest(
                        path: "/provider/v1/messages",
                        headers: ["Content-Type": "application/json"],
                        body: Data(#"{"metadata":{"user_id":"sess-anth"}}"#.utf8)
                    ))
                    check("Proxy.Server.anthropicMetadata",
                          fake.requests().first.map { upstreamHeader($0, "CommandCode-Session-Id") == "sess-anth" } == true)

                    // 5. /models 透传（无 body 不补 header）。
                    fake.configure(
                        head: ProxyUpstreamResponseHead(statusCode: 200, headers: [
                            ProxyHeader(name: "Content-Type", value: "application/json"),
                        ]),
                        chunks: [Data(#"{"data":[]}"#.utf8)]
                    )
                    fake.resetRequests()
                    let models = call(makeRequest(path: "/provider/v1/models", method: "GET"))
                    check("Proxy.Server.modelsStatus", models.value?.status == 200)
                    check("Proxy.Server.modelsBody", models.value?.body == Data(#"{"data":[]}"#.utf8))
                    check("Proxy.Server.modelsMethod", fake.requests().first?.method == "GET")
                    check("Proxy.Server.modelsNoSession",
                          fake.requests().first.map { upstreamHeader($0, "CommandCode-Session-Id") == nil } == true)

                    // 6. 前缀之外 404，且不打上游；路径穿越（含百分号编码）同样拒绝。
                    fake.resetRequests()
                    let outside = call(makeRequest(path: "/alpha/billing/credits", method: "GET"))
                    check("Proxy.Server.outsideStatus", outside.value?.status == 404)
                    check("Proxy.Server.outsideNoUpstream", fake.requests().isEmpty)
                    fake.resetRequests()
                    let traversal = call(makeRequest(
                        path: "/provider/v1/../alpha/billing/credits", method: "GET"
                    ))
                    check("Proxy.Server.traversalRejected", traversal.value?.status == 400)
                    check("Proxy.Server.traversalNoUpstream", fake.requests().isEmpty)
                    let encodedTraversal = call(makeRequest(
                        path: "/provider/v1/%2e%2e/alpha/billing/credits", method: "GET"
                    ))
                    check("Proxy.Server.encodedTraversalRejected", encodedTraversal.value?.status == 400)
                    check("Proxy.Server.encodedTraversalNoUpstream", fake.requests().isEmpty)

                    // 7. 上游 4xx 状态码与错误体原样透传。
                    fake.configure(
                        head: ProxyUpstreamResponseHead(statusCode: 400, headers: [
                            ProxyHeader(name: "Content-Type", value: "application/json"),
                        ]),
                        chunks: [Data(#"{"error":{"code":"session_id_required"}}"#.utf8)]
                    )
                    let upstreamError = call(makeRequest(
                        path: "/provider/v1/responses",
                        headers: ["Content-Type": "application/json"],
                        body: promptBody
                    ))
                    check("Proxy.Server.upstreamStatusPassed", upstreamError.value?.status == 400)
                    check("Proxy.Server.upstreamBodyPassed",
                          upstreamError.value?.body == Data(#"{"error":{"code":"session_id_required"}}"#.utf8))

                    // 8. 代理自身连不上上游：502 / 504 合成错误信封。
                    fake.configure(
                        head: ProxyUpstreamResponseHead(statusCode: 200, headers: []),
                        chunks: [],
                        failure: URLError(.timedOut)
                    )
                    let timeout = call(makeRequest(
                        path: "/provider/v1/responses",
                        headers: ["Content-Type": "application/json"],
                        body: promptBody
                    ))
                    check("Proxy.Server.timeoutStatus", timeout.value?.status == 504)
                    if let data = timeout.value?.body,
                       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let error = json["error"] as? [String: Any] {
                        check("Proxy.Server.timeoutEnvelope",
                              error["code"] as? String == "proxy_upstream_timeout"
                                  && error["type"] as? String == "server_error"
                                  && (error["message"] as? String)?.isEmpty == false)
                    } else { check("Proxy.Server.timeoutEnvelope", false) }
                    let timeoutAnthropic = call(makeRequest(
                        path: "/provider/v1/messages",
                        headers: ["Content-Type": "application/json"],
                        body: Data(#"{"metadata":{"user_id":"sess-anth"}}"#.utf8)
                    ))
                    check("Proxy.Server.timeoutAnthropicStatus", timeoutAnthropic.value?.status == 504)
                    if let data = timeoutAnthropic.value?.body,
                       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let error = json["error"] as? [String: Any] {
                        check("Proxy.Server.timeoutAnthropicEnvelope",
                              json["type"] as? String == "error" && error["type"] as? String == "api_error")
                    } else { check("Proxy.Server.timeoutAnthropicEnvelope", false) }

                    fake.configure(
                        head: ProxyUpstreamResponseHead(statusCode: 200, headers: []),
                        chunks: [],
                        failure: URLError(.cannotConnectToHost)
                    )
                    let refused = call(makeRequest(
                        path: "/provider/v1/responses",
                        headers: ["Content-Type": "application/json"],
                        body: promptBody
                    ))
                    check("Proxy.Server.refusedStatus", refused.value?.status == 502)
                    if let data = refused.value?.body,
                       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let error = json["error"] as? [String: Any] {
                        check("Proxy.Server.refusedEnvelope", error["code"] as? String == "proxy_upstream_unreachable")
                    } else { check("Proxy.Server.refusedEnvelope", false) }

                    // 9. 客户端在流式中途断开 → 立刻取消上游（不让上游空跑 / 计费）。
                    final class BlockingBodyState: @unchecked Sendable {
                        private let lock = NSLock()
                        private var waiter: CheckedContinuation<Data?, Error>?
                        private var cancelled = false

                        func next() async throws -> Data? {
                            try await withCheckedThrowingContinuation { continuation in
                                lock.lock()
                                if cancelled {
                                    lock.unlock()
                                    continuation.resume(returning: nil)
                                } else {
                                    waiter = continuation
                                    lock.unlock()
                                }
                            }
                        }

                        func cancel() {
                            lock.lock()
                            cancelled = true
                            let pending = waiter
                            waiter = nil
                            lock.unlock()
                            pending?.resume(returning: nil)
                        }

                        func waitCancelled(timeout: TimeInterval) -> Bool {
                            let deadline = Date().addingTimeInterval(timeout)
                            while Date() < deadline {
                                lock.lock()
                                let value = cancelled
                                lock.unlock()
                                if value { return true }
                                usleep(5_000)
                            }
                            lock.lock()
                            let value = cancelled
                            lock.unlock()
                            return value
                        }
                    }

                    let blocker = BlockingBodyState()
                    fake.configure(
                        head: ProxyUpstreamResponseHead(statusCode: 200, headers: [
                            ProxyHeader(name: "Content-Type", value: "text/event-stream"),
                        ]),
                        chunks: []
                    )
                    fake.setBodyOverride(ProxyUpstreamBody(
                        next: { try await blocker.next() },
                        cancel: { blocker.cancel() }
                    ))
                    fake.resetRequests()
                    let rawQueue = DispatchQueue(label: "kimi-companion-selfcheck-proxy-client")
                    let rawClient = NWConnection(
                        host: "127.0.0.1",
                        port: NWEndpoint.Port(rawValue: port)!,
                        using: .tcp
                    )
                    let readySema = DispatchSemaphore(value: 0)
                    rawClient.stateUpdateHandler = { state in
                        if case .ready = state { readySema.signal() }
                    }
                    rawClient.start(queue: rawQueue)
                    let rawReady = readySema.wait(timeout: .now() + 2) == .success
                    check("Proxy.Server.rawClientReady", rawReady)
                    let rawBody = Data(#"{"prompt_cache_key":"sess-raw"}"#.utf8)
                    let rawHead = "POST /provider/v1/responses HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: \(rawBody.count)\r\n\r\n"
                    var rawPayload = Data(rawHead.utf8)
                    rawPayload.append(rawBody)
                    let rawSendSema = DispatchSemaphore(value: 0)
                    rawClient.send(content: rawPayload, completion: .contentProcessed { _ in rawSendSema.signal() })
                    _ = rawSendSema.wait(timeout: .now() + 2)
                    let waitDeadline = Date().addingTimeInterval(2)
                    while fake.requests().isEmpty && Date() < waitDeadline { usleep(5_000) }
                    check("Proxy.Server.disconnectUpstreamCalled", fake.requests().count == 1)
                    rawClient.cancel()
                    check("Proxy.Server.disconnectCancelsUpstream", blocker.waitCancelled(timeout: 2))
                    fake.resetRequests()

                    // 10. 端口被占用时第二次 start 失败。
                    let second = try? CommandCodeProxyServer(
                        port: port,
                        upstreamBaseURL: "https://upstream.test/provider/v1",
                        upstreamClient: fake
                    )
                    if let second {
                        check("Proxy.Server.portBusyFails", second.start(timeout: 1).value == nil)
                        second.stop()
                    } else { check("Proxy.Server.secondInit", false) }
                }
                server.stop()
            }

            // 固定端口（非 0）也必须能用 requiredLocalEndpoint 正常监听。
            var fixedPortStarted = false
            for candidate in UInt16(49200)..<UInt16(49220) {
                guard let fixed = try? CommandCodeProxyServer(
                    port: candidate,
                    upstreamBaseURL: "https://upstream.test/provider/v1"
                ) else { continue }
                if case .success(let bound) = fixed.start(timeout: 1) {
                    fixedPortStarted = bound == candidate
                    fixed.stop()
                    break
                }
                fixed.stop()
            }
            check("Proxy.Server.fixedPortStarts", fixedPortStarted)
        }

    }

    // MARK: - CommandCode 本地代理：真实 URLSession 上游客户端（URLProtocol 替身）
    static func section43(_ support: SelfCheckSupport) {
        func check(_ name: String, _ cond: Bool) { support.check(name, cond) }
        func shanghai(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
            support.shanghai(year, month, day, hour, minute)
        }
        func sync<T: Sendable>(_ op: @escaping @Sendable () async -> T) -> T { support.sync(op) }
        func syncResult<T: Sendable>(_ op: @escaping @Sendable () async throws -> T) -> Result<T, Error> {
            support.syncResult(op)
        }
        let now = support.now
        _ = now

        do {
            struct UpstreamTrip: @unchecked Sendable {
                let status: Int
                let headers: [ProxyHeader]
                let body: Data
                let chunkCount: Int
                let sentAuthorization: String?
                let sentSession: String?
                let sentMethod: String?
                let sentURL: String?
            }

            let responseBody = Data("data: one\n\ndata: two\n\n".utf8)
            MockProxyUpstreamURLProtocol.configure(
                statusCode: 200,
                headers: ["Content-Type": "text/event-stream", "X-Mock": "1"],
                body: responseBody
            )
            let config = URLSessionHTTPClient.ephemeralConfiguration()
            config.protocolClasses = [MockProxyUpstreamURLProtocol.self]
            let upstreamClient = URLSessionProxyUpstreamClient(configuration: config)
            let upstreamRequest = ProxyUpstreamRequest(
                method: "POST",
                url: URL(string: "https://mock.example/provider/v1/responses")!,
                headers: [
                    ProxyHeader(name: "Authorization", value: "Bearer test"),
                    ProxyHeader(name: "CommandCode-Session-Id", value: "sess-1"),
                    ProxyHeader(name: "Content-Type", value: "application/json"),
                ],
                body: Data(#"{"prompt_cache_key":"sess-1"}"#.utf8)
            )
            let trip = syncResult { () -> UpstreamTrip in
                let response = try await upstreamClient.send(upstreamRequest)
                var body = Data()
                var chunks = 0
                while let chunk = try await response.body.next() {
                    body.append(chunk)
                    chunks += 1
                }
                let captured = MockProxyUpstreamURLProtocol.lastRequest()
                let headers = captured?.allHTTPHeaderFields ?? [:]
                return UpstreamTrip(
                    status: response.head.statusCode,
                    headers: response.head.headers,
                    body: body,
                    chunkCount: chunks,
                    sentAuthorization: headers["Authorization"],
                    sentSession: headers["CommandCode-Session-Id"],
                    sentMethod: captured?.httpMethod,
                    sentURL: captured?.url?.absoluteString
                )
            }
            let value = trip.value
            check("Proxy.Client.status", value?.status == 200)
            check("Proxy.Client.body", value?.body == responseBody)
            check("Proxy.Client.streamedChunks", (value?.chunkCount ?? 0) > 1)
            check("Proxy.Client.contentType",
                  value?.headers.contains { $0.name.lowercased() == "content-type" && $0.value == "text/event-stream" } == true)
            check("Proxy.Client.forwardedAuth", value?.sentAuthorization == "Bearer test")
            check("Proxy.Client.forwardedSession", value?.sentSession == "sess-1")
            check("Proxy.Client.method", value?.sentMethod == "POST")
            check("Proxy.Client.url", value?.sentURL == "https://mock.example/provider/v1/responses")

            // 增量 HTTP/1.1 解码器：头和正文跨分片仍等价于整段解析，chunked 也保持逐字节边界。
            let splitHead = "POST /provider/v1/responses HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: 12\r\n\r\n"
            var decoder = ProxyHTTPRequestDecoder()
            var splitResult: ProxyHTTPParseResult?
            for chunk in [Data(splitHead.utf8), Data("{\"prompt\":".utf8), Data("1}".utf8)] {
                splitResult = decoder.append(chunk)
            }
            if case .complete(let request) = splitResult {
                check("Proxy.Parser.incrementalBody", request.body == Data("{\"prompt\":1}".utf8))
                check("Proxy.Parser.incrementalTarget", request.target == "/provider/v1/responses")
            } else {
                check("Proxy.Parser.incrementalComplete", false)
            }

            let chunked = "POST /provider/v1/responses HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n"
            var chunkDecoder = ProxyHTTPRequestDecoder()
            var chunkedResult: ProxyHTTPParseResult?
            for byte in chunked.utf8 {
                chunkedResult = chunkDecoder.append(Data([byte]))
            }
            if case .complete(let request) = chunkedResult {
                check("Proxy.Parser.chunkedBody", request.body == Data("hello world".utf8))
            } else {
                check("Proxy.Parser.chunkedComplete", false)
            }

            // 共享回环代理模块：端口占用检查。
            let shared = try? CommandCodeProxyServer(
                port: 0,
                upstreamBaseURL: "https://upstream.test/provider/v1",
                upstreamClient: nil
            )
            let sharedPort = shared?.start(timeout: 2).value
            check("Proxy.Loopback.starts", sharedPort != nil)
            if let sharedPort {
                let occupant = try? CommandCodeProxyServer(
                    port: sharedPort,
                    upstreamBaseURL: "https://upstream.test/provider/v1",
                    upstreamClient: nil
                )
                check("Proxy.Loopback.portBusy", occupant?.start(timeout: 1).value == nil)
                occupant?.stop()
            }
            shared?.stop()
        }

    }

    // MARK: - CommandCode 本地代理：配额抓取走代理上游（不读被改写的 localhost base_url）
    static func section44(_ support: SelfCheckSupport) {
        func check(_ name: String, _ cond: Bool) { support.check(name, cond) }
        func shanghai(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
            support.shanghai(year, month, day, hour, minute)
        }
        func sync<T: Sendable>(_ op: @escaping @Sendable () async -> T) -> T { support.sync(op) }
        func syncResult<T: Sendable>(_ op: @escaping @Sendable () async throws -> T) -> Result<T, Error> {
            support.syncResult(op)
        }
        let now = support.now
        _ = now

        do {
            let fm = FileManager.default
            let dir = fm.temporaryDirectory
                .appendingPathComponent("kimi-companion-proxy-balance-\(UUID().uuidString)", isDirectory: true)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: dir) }
            let configPath = dir.appendingPathComponent("config.toml").path
            let text = """
            default_model = "CommandCode/deepseek/deepseek-v4.1-flash"

            [providers.CommandCode]
            type = "openai_responses"
            api_key = "sk-commandcode"
            base_url = "http://127.0.0.1:48620/provider/v1"
            """
            try? Data(text.utf8).write(to: URL(fileURLWithPath: configPath))
            let http = RoutingHTTP(bodies: [
                "/alpha/billing/credits":
                    #"{"credits":{"monthlyCredits":69.9},"windowLimits":{"fiveHour":{"used":1,"cap":14,"exceeded":false,"resetAt":1796719801412},"weekly":{"used":1,"cap":35,"exceeded":false,"resetAt":1797306601412}}}"#,
                "/alpha/billing/subscriptions":
                    #"{"success":true,"data":{"planId":"individual-goat","currentPeriodEnd":"2027-01-08T03:44:48.000Z"}}"#,
                "/alpha/usage/summary":
                    #"{"totalMonthlyCredits":0.1}"#,
            ])
            let customUpstream = "https://custom.example/provider/v1"
            let source = LiveBalanceSource(
                config: KimiConfigSource(configPath: configPath),
                http: http,
                commandCodeUpstreamOverride: { customUpstream }
            )
            let capture = sync { await source.capture(now: now, enabledProviders: [.commandCode]) }
            check("Proxy.Balance.result", capture.capture(for: .commandCode).result != nil)
            check("Proxy.Balance.requestedThree", http.requestedURLs.count == 3)
            check("Proxy.Balance.usesStoredUpstream",
                  !http.requestedURLs.isEmpty
                      && http.requestedURLs.allSatisfy { $0.hasPrefix("https://custom.example/alpha/") })
            check("Proxy.Balance.notLocalhost",
                  http.requestedURLs.allSatisfy { !$0.contains("127.0.0.1") })
            check("Proxy.Balance.authPassed",
                  http.requestedHeaders["Authorization"] == "Bearer sk-commandcode")
        }

    }

    // MARK: - CommandCode 本地代理：协调器开关 / 启动对账 / fail-safe
    static func section45(_ support: SelfCheckSupport) {
        func check(_ name: String, _ cond: Bool) { support.check(name, cond) }
        func shanghai(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
            support.shanghai(year, month, day, hour, minute)
        }
        func sync<T: Sendable>(_ op: @escaping @Sendable () async -> T) -> T { support.sync(op) }
        func syncResult<T: Sendable>(_ op: @escaping @Sendable () async throws -> T) -> Result<T, Error> {
            support.syncResult(op)
        }
        let now = support.now
        _ = now

        do {
            let fm = FileManager.default
            let dir = fm.temporaryDirectory
                .appendingPathComponent("kimi-companion-proxy-coord-\(UUID().uuidString)", isDirectory: true)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: dir) }
            let file = dir.appendingPathComponent("config.toml")
            let upstream = "https://api.commandcode.ai/provider/v1"
            let local = "http://127.0.0.1:0/provider/v1"
            let baseConfig = """
            default_model = "CommandCode/deepseek/deepseek-v4.1-flash"

            [providers.CommandCode]
            type = "openai_responses"
            api_key = "sk-test"
            base_url = "\(upstream)"
            """
            try? Data(baseConfig.utf8).write(to: file)

            let suite = "kimi-companion-proxy-coord-\(UUID().uuidString)"
            if let defaults = UserDefaults(suiteName: suite) {
                defer { defaults.removePersistentDomain(forName: suite) }
                MainActor.assumeIsolated {
                let store = SettingsStore(defaults: defaults)
                let coordinator = CommandCodeProxyCoordinator(store: store, port: 0, configPath: file)

                let enableAlert = coordinator.enableFromUI()
                check("Proxy.Coord.enableAlert", enableAlert?.title == "CommandCode 本地代理已开启")
                check("Proxy.Coord.enabled", store.commandCodeProxyEnabled)
                check("Proxy.Coord.upstreamStored", store.commandCodeProxyUpstreamBaseURL == upstream)
                check("Proxy.Coord.statusRunning", store.commandCodeProxyStatus?.contains("运行中") == true)
                check("Proxy.Coord.rewroteConfig",
                      (try? String(contentsOf: file, encoding: .utf8))
                        .map { CommandCodeBaseURLEditor.baseURL(in: $0) } == .success(local))

                let disableAlert = coordinator.disableFromUI()
                check("Proxy.Coord.disableAlert", disableAlert?.title == "已关闭 CommandCode 本地代理")
                check("Proxy.Coord.disabled",
                      !store.commandCodeProxyEnabled
                          && store.commandCodeProxyUpstreamBaseURL == nil
                          && store.commandCodeProxyStatus == nil)
                check("Proxy.Coord.restoredConfig",
                      (try? String(contentsOf: file, encoding: .utf8))
                        .map { CommandCodeBaseURLEditor.baseURL(in: $0) } == .success(upstream))

                // 启动对账：开关持久化开启且配置仍是原上游 → 自动重新改写并起监听，不弹窗。
                defaults.set(true, forKey: SettingsStore.commandCodeProxyEnabledKey)
                defaults.set(upstream, forKey: SettingsStore.commandCodeProxyUpstreamKey)
                let launchStore = SettingsStore(defaults: defaults)
                let launchCoordinator = CommandCodeProxyCoordinator(store: launchStore, port: 0, configPath: file)
                let startupAlert = launchCoordinator.reconcileOnLaunch()
                check("Proxy.Coord.launchReconcileNoAlert", startupAlert == nil)
                check("Proxy.Coord.launchReconcileEnabled", launchStore.commandCodeProxyEnabled)
                check("Proxy.Coord.launchReconcileRewrote",
                      (try? String(contentsOf: file, encoding: .utf8))
                        .map { CommandCodeBaseURLEditor.baseURL(in: $0) } == .success(local))
                _ = launchCoordinator.disableFromUI()
                check("Proxy.Coord.launchRecleaned",
                      (try? String(contentsOf: file, encoding: .utf8))
                        .map { CommandCodeBaseURLEditor.baseURL(in: $0) } == .success(upstream))

                // 配置漂移：启动对账按失败处理、不改文件、开关落回关闭。
                let driftText = "[providers.CommandCode]\nbase_url = \"https://custom.example/provider/v1\"\n"
                try? Data(driftText.utf8).write(to: file)
                defaults.set(true, forKey: SettingsStore.commandCodeProxyEnabledKey)
                defaults.set(upstream, forKey: SettingsStore.commandCodeProxyUpstreamKey)
                let driftStore = SettingsStore(defaults: defaults)
                let driftCoordinator = CommandCodeProxyCoordinator(store: driftStore, port: 0, configPath: file)
                let driftAlert = driftCoordinator.reconcileOnLaunch()
                check("Proxy.Coord.driftAlert", driftAlert?.title == "CommandCode 本地代理未启动")
                check("Proxy.Coord.driftDisables", !driftStore.commandCodeProxyEnabled)
                check("Proxy.Coord.driftClearsUpstream", driftStore.commandCodeProxyUpstreamBaseURL == nil)
                check("Proxy.Coord.driftKeepsConfig",
                      (try? String(contentsOf: file, encoding: .utf8)) == driftText)

                // 还原失败：fail-safe 保留代理上游记录、明确提示「还原失败」，不静默吞掉。
                let readOnlyDir = dir.appendingPathComponent("ro-\(UUID().uuidString)", isDirectory: true)
                try? fm.createDirectory(at: readOnlyDir, withIntermediateDirectories: true)
                let roFile = readOnlyDir.appendingPathComponent("config.toml")
                let localText = "[providers.CommandCode]\nbase_url = \"\(local)\"\n"
                try? Data(localText.utf8).write(to: roFile)
                try? fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: readOnlyDir.path)
                defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: readOnlyDir.path) }
                defaults.set(true, forKey: SettingsStore.commandCodeProxyEnabledKey)
                defaults.set(upstream, forKey: SettingsStore.commandCodeProxyUpstreamKey)
                let restoreFailStore = SettingsStore(defaults: defaults)
                let restoreFailCoordinator = CommandCodeProxyCoordinator(
                    store: restoreFailStore,
                    port: 0,
                    configPath: roFile,
                    makeServer: { _, _ in nil }
                )
                let restoreFailAlert = restoreFailCoordinator.reconcileOnLaunch()
                check("Proxy.Coord.restoreFailAlert",
                      restoreFailAlert?.info.contains("还原 base_url 失败") == true)
                check("Proxy.Coord.restoreFailDisabled", !restoreFailStore.commandCodeProxyEnabled)
                check("Proxy.Coord.restoreFailKeepsRecord",
                      restoreFailStore.commandCodeProxyUpstreamBaseURL == upstream)
                check("Proxy.Coord.restoreFailConfigStillLocal",
                      (try? String(contentsOf: roFile, encoding: .utf8)) == localText)
                }
            } else {
                check("Proxy.Coord.suiteAvailable", false)
            }
        }

    }

    // MARK: - App 图标（Resources/AppIcon.icns + Info.plist 的 CFBundleIconFile）
    static func section46(_ support: SelfCheckSupport) {
        func check(_ name: String, _ cond: Bool) { support.check(name, cond) }
        func shanghai(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
            support.shanghai(year, month, day, hour, minute)
        }
        func sync<T: Sendable>(_ op: @escaping @Sendable () async -> T) -> T { support.sync(op) }
        func syncResult<T: Sendable>(_ op: @escaping @Sendable () async throws -> T) -> Result<T, Error> {
            support.syncResult(op)
        }
        let now = support.now
        _ = now

        do {
            let repoRoot = FileManager.default.currentDirectoryPath
            let icnsPath = "\(repoRoot)/Resources/AppIcon.icns"
            let data = try? Data(contentsOf: URL(fileURLWithPath: icnsPath))
            check("AppIcon.present", (data?.count ?? 0) > 8)
            check("AppIcon.signature", data.map { [UInt8]($0.prefix(4)) == Array("icns".utf8) } ?? false)

            // Info.plist 声明的图标名必须与实际落地的 .icns 同名：Finder / NSAlert 只认这个键。
            var declared: String?
            if let plistData = try? Data(contentsOf: URL(fileURLWithPath: "\(repoRoot)/Resources/Info.plist")),
               let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil),
               let dict = plist as? [String: Any] {
                declared = dict["CFBundleIconFile"] as? String
            }
            check("AppIcon.declared", declared == "AppIcon")
            check("AppIcon.declaredFilePresent",
                  declared.map { FileManager.default.fileExists(atPath: "\(repoRoot)/Resources/\($0).icns") } ?? false)

            // 尺寸必须成组齐全（16…1024），缺档会在 Finder / 弹窗里被放大糊掉。
            let img = NSImage(contentsOfFile: icnsPath)
            check("AppIcon.nsimage", img != nil)
            let pixelSides = Set((img?.representations ?? []).compactMap { rep -> Int? in
                let side = rep.pixelsWide
                return side > 0 && side == rep.pixelsHigh ? side : nil
            })
            check("AppIcon.sizes", Set([16, 32, 64, 128, 256, 512, 1024]).isSubset(of: pixelSides))
        }

    }
}
