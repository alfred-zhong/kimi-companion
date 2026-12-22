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

/// 上游响应体的分块流；`cancel()` 立即取消上游请求（客户端断开 / 服务停止）。
public final class ProxyUpstreamBody: @unchecked Sendable {
    let stream: AsyncThrowingStream<Data, Error>
    private let cancelClosure: @Sendable () -> Void

    init(stream: AsyncThrowingStream<Data, Error>, cancel: @escaping @Sendable () -> Void) {
        self.stream = stream
        self.cancelClosure = cancel
    }

    public func cancel() {
        cancelClosure()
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

/// 代理的上游传输缝（生产 = ephemeral `URLSession` 流式请求；SelfCheck = fake）。
public protocol ProxyUpstreamClient: Sendable {
    func send(_ request: ProxyUpstreamRequest) async throws -> ProxyUpstreamResponse
}

/// 生产上游客户端：ephemeral HTTPS `URLSession`，不落盘缓存。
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

    public func send(_ request: ProxyUpstreamRequest) async throws -> ProxyUpstreamResponse {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        for header in request.headers {
            urlRequest.addValue(header.value, forHTTPHeaderField: header.name)
        }
        if request.method != "GET" && request.method != "HEAD" {
            urlRequest.httpBody = request.body
        }

        let (bytes, response) = try await session.bytes(for: urlRequest)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        let headers: [ProxyHeader] = http.allHeaderFields.compactMap { key, value in
            guard let name = key as? String else { return nil }
            return ProxyHeader(name: name, value: String(describing: value))
        }

        let state = UpstreamStreamState()
        let body = ProxyUpstreamBody(
            stream: AsyncThrowingStream<Data, Error> { continuation in
                state.set(continuation: continuation)
                state.set(task: bytes.task)
                let producer = Task {
                    var buffer = Data()
                    do {
                        for try await byte in bytes {
                            buffer.append(byte)
                            // SSE 按行到达：遇到换行立刻 flush，普通响应积累到 8KB 再 flush。
                            if byte == 0x0A || buffer.count >= 8_192 {
                                continuation.yield(buffer)
                                buffer = Data()
                            }
                        }
                        if !buffer.isEmpty { continuation.yield(buffer) }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
                state.set(producer: producer)
                continuation.onTermination = { _ in
                    producer.cancel()
                    bytes.task.cancel()
                }
            },
            cancel: {
                state.cancel()
            }
        )
        return ProxyUpstreamResponse(
            head: ProxyUpstreamResponseHead(statusCode: http.statusCode, headers: headers),
            body: body
        )
    }
}

private final class UpstreamStreamState: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<Data, Error>.Continuation?
    private var task: URLSessionTask?
    private var producer: Task<Void, Never>?
    private var cancelled = false

    func set(continuation: AsyncThrowingStream<Data, Error>.Continuation) {
        lock.lock()
        self.continuation = continuation
        let shouldCancel = cancelled
        lock.unlock()
        if shouldCancel { continuation.finish() }
    }

    func set(task: URLSessionTask) {
        lock.lock()
        self.task = task
        let shouldCancel = cancelled
        lock.unlock()
        if shouldCancel { task.cancel() }
    }

    func set(producer: Task<Void, Never>) {
        lock.lock()
        self.producer = producer
        let shouldCancel = cancelled
        lock.unlock()
        if shouldCancel { producer.cancel() }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let continuation = self.continuation
        let task = self.task
        let producer = self.producer
        lock.unlock()
        producer?.cancel()
        task?.cancel()
        continuation?.finish()
    }
}
