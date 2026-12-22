import Foundation

/// 一条 HTTP header 的原始名字与值（顺序保留）。
public struct ProxyHeader: Sendable, Equatable {
    public let name: String
    public let value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

public struct ProxyUpstreamRequest: Sendable {
    public let method: String
    public let url: URL
    public let headers: [ProxyHeader]
    public let body: Data

    public init(method: String, url: URL, headers: [ProxyHeader], body: Data) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
    }
}

public struct ProxyUpstreamResponseHead: Sendable {
    public let statusCode: Int
    public let headers: [ProxyHeader]

    public init(statusCode: Int, headers: [ProxyHeader]) {
        self.statusCode = statusCode
        self.headers = headers
    }
}

/// 上游响应体的拉取式分块流（无内部预取缓冲）；`cancel()` 立即取消上游请求。
public final class ProxyUpstreamBody: @unchecked Sendable {
    private let nextClosure: @Sendable () async throws -> Data?
    private let cancelClosure: @Sendable () -> Void

    init(
        next: @escaping @Sendable () async throws -> Data?,
        cancel: @escaping @Sendable () -> Void
    ) {
        self.nextClosure = next
        self.cancelClosure = cancel
    }

    /// 测试 / fake 上游用：按给定分块顺序返回。
    convenience init(chunks: [Data], cancel: @escaping @Sendable () -> Void = {}) {
        let queue = ChunkQueue(chunks: chunks)
        self.init(next: { await queue.next() }, cancel: {
            queue.cancel()
            cancel()
        })
    }

    func next() async throws -> Data? {
        try await nextClosure()
    }

    public func cancel() {
        cancelClosure()
    }
}

private final class ChunkQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [Data]
    private var index = 0
    private var cancelled = false

    init(chunks: [Data]) {
        self.chunks = chunks
    }

    func next() async -> Data? {
        takeNext()
    }

    private func takeNext() -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled, index < chunks.count else { return nil }
        let chunk = chunks[index]
        index += 1
        return chunk
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

public struct ProxyUpstreamResponse: Sendable {
    public let head: ProxyUpstreamResponseHead
    public let body: ProxyUpstreamBody

    public init(head: ProxyUpstreamResponseHead, body: ProxyUpstreamBody) {
        self.head = head
        self.body = body
    }
}

/// 代理的上游传输缝（生产 = ephemeral `URLSession` 拉取式流；SelfCheck = fake）。
public protocol ProxyUpstreamClient: Sendable {
    func send(_ request: ProxyUpstreamRequest) async throws -> ProxyUpstreamResponse
    /// 服务停止时释放上游会话（fake 默认 no-op）。
    func shutdown()
}

public extension ProxyUpstreamClient {
    func shutdown() {}
}

/// 生产上游客户端：ephemeral HTTPS `URLSession`，不落盘缓存；拉取式读取 `AsyncBytes`，
/// 消费者不取就不继续读上游，避免把整段 SSE 堆进内存。
public struct URLSessionProxyUpstreamClient: ProxyUpstreamClient {

    private let session: URLSession

    public init(configuration: URLSessionConfiguration? = nil) {
        let config = configuration ?? Self.defaultConfiguration()
        self.session = URLSession(configuration: config)
    }

    static func defaultConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionHTTPClient.ephemeralConfiguration()
        configuration.timeoutIntervalForRequest = 600
        configuration.timeoutIntervalForResource = 3600
        return configuration
    }

    public func shutdown() {
        session.invalidateAndCancel()
    }

    public func send(_ request: ProxyUpstreamRequest) async throws -> ProxyUpstreamResponse {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        for header in request.headers {
            urlRequest.addValue(header.value, forHTTPHeaderField: header.name)
        }
        if !request.body.isEmpty || (request.method != "GET" && request.method != "HEAD") {
            urlRequest.httpBody = request.body
        }

        let (bytes, response) = try await session.bytes(for: urlRequest)
        guard let http = response as? HTTPURLResponse else {
            bytes.task.cancel()
            throw URLError(.badServerResponse)
        }
        let headers: [ProxyHeader] = http.allHeaderFields.compactMap { key, value in
            guard let name = key as? String else { return nil }
            return ProxyHeader(name: name, value: String(describing: value))
        }

        let reader = URLSessionByteReader(bytes: bytes, task: bytes.task)
        let body = ProxyUpstreamBody(
            next: { try await reader.nextChunk() },
            cancel: { reader.cancel() }
        )
        return ProxyUpstreamResponse(
            head: ProxyUpstreamResponseHead(statusCode: http.statusCode, headers: headers),
            body: body
        )
    }
}

/// `URLSession.AsyncBytes` 的按行 / 8KB 拉取器：只在消费者调用 `nextChunk()` 时推进读取。
private final class URLSessionByteReader: @unchecked Sendable {
    private var iterator: URLSession.AsyncBytes.Iterator
    private let task: URLSessionTask
    private let lock = NSLock()
    private var cancelled = false

    init(bytes: URLSession.AsyncBytes, task: URLSessionTask) {
        self.iterator = bytes.makeAsyncIterator()
        self.task = task
    }

    func nextChunk() async throws -> Data? {
        if isCancelled { return nil }
        var buffer = Data()
        while let byte = try await iterator.next() {
            if isCancelled { return nil }
            buffer.append(byte)
            // SSE 按行到达：遇到换行立刻 flush；普通响应积累到 8KB 再返回。
            if byte == 0x0A || buffer.count >= 8_192 {
                return buffer
            }
        }
        return buffer.isEmpty ? nil : buffer
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
        task.cancel()
    }

    private var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}
