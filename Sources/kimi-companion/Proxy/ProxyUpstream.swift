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

/// 生产上游客户端：ephemeral HTTPS `URLSession`，不落盘缓存；按块读取响应，
/// 消费者不取就不消费已到达的分块，避免逐字节 async 迭代与整段 SSE 常驻。
public final class URLSessionProxyUpstreamClient: ProxyUpstreamClient, @unchecked Sendable {

    private let session: URLSession
    private let delegate: ProxyUpstreamSessionDelegate

    public init(configuration: URLSessionConfiguration? = nil) {
        let config = configuration ?? Self.defaultConfiguration()
        let delegate = ProxyUpstreamSessionDelegate()
        self.delegate = delegate
        self.session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    static func defaultConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionHTTPClient.ephemeralConfiguration()
        configuration.timeoutIntervalForRequest = 600
        configuration.timeoutIntervalForResource = 3600
        return configuration
    }

    public func shutdown() {
        delegate.cancelAll()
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

        let stream = ProxyUpstreamStream()
        let task = session.dataTask(with: urlRequest)
        delegate.register(task: task, stream: stream)
        task.resume()

        let head: ProxyUpstreamResponseHead
        do {
            head = try await stream.waitForHead()
        } catch {
            task.cancel()
            delegate.unregister(taskIdentifier: task.taskIdentifier)
            throw error
        }
        let body = ProxyUpstreamBody(
            next: { try await stream.nextChunk() },
            cancel: {
                stream.cancel()
                task.cancel()
            }
        )
        return ProxyUpstreamResponse(head: head, body: body)
    }
}

/// 把所有 URLSession 回调按 taskIdentifier 路由到对应请求的流状态机。
private final class ProxyUpstreamSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var streams: [Int: ProxyUpstreamStream] = [:]

    func register(task: URLSessionTask, stream: ProxyUpstreamStream) {
        lock.lock()
        streams[task.taskIdentifier] = stream
        lock.unlock()
    }

    func unregister(taskIdentifier: Int) {
        lock.lock()
        streams.removeValue(forKey: taskIdentifier)
        lock.unlock()
    }

    func cancelAll() {
        lock.lock()
        let active = Array(streams.values)
        streams.removeAll()
        lock.unlock()
        for stream in active { stream.cancel() }
    }

    private func stream(for task: URLSessionTask) -> ProxyUpstreamStream? {
        lock.lock()
        defer { lock.unlock() }
        return streams[task.taskIdentifier]
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let stream = stream(for: dataTask) else {
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            stream.failHead(URLError(.badServerResponse))
            completionHandler(.cancel)
            return
        }
        let headers: [ProxyHeader] = http.allHeaderFields.compactMap { key, value in
            guard let name = key as? String else { return nil }
            return ProxyHeader(name: name, value: String(describing: value))
        }
        stream.receiveHead(ProxyUpstreamResponseHead(statusCode: http.statusCode, headers: headers))
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        stream(for: dataTask)?.receive(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let stream = stream(for: task)
        unregister(taskIdentifier: task.taskIdentifier)
        stream?.finish(error: error)
    }
}

/// 单个上游响应的拉取式分块队列：head 一次到达，body 按消费者拉取逐块出队并唤醒等待者。
private final class ProxyUpstreamStream: @unchecked Sendable {
    private let lock = NSLock()
    private var headResult: Result<ProxyUpstreamResponseHead, Error>?
    private var headWaiter: CheckedContinuation<ProxyUpstreamResponseHead, Error>?
    private var chunks: [Data] = []
    private var nextWaiter: CheckedContinuation<Data?, Error>?
    private var pendingError: Error?
    private var finished = false
    private var cancelled = false
    private var readBuffer = Data()

    func waitForHead() async throws -> ProxyUpstreamResponseHead {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let headResult {
                lock.unlock()
                switch headResult {
                case .success(let head): continuation.resume(returning: head)
                case .failure(let error): continuation.resume(throwing: error)
                }
                return
            }
            if cancelled {
                lock.unlock()
                continuation.resume(throwing: CancellationError())
                return
            }
            if finished {
                lock.unlock()
                continuation.resume(throwing: URLError(.badServerResponse))
                return
            }
            headWaiter = continuation
            lock.unlock()
        }
    }

    func receiveHead(_ head: ProxyUpstreamResponseHead) {
        lock.lock()
        headResult = .success(head)
        let waiter = headWaiter
        headWaiter = nil
        lock.unlock()
        waiter?.resume(returning: head)
    }

    func failHead(_ error: Error) {
        lock.lock()
        if headResult == nil { headResult = .failure(error) }
        let waiter = headWaiter
        headWaiter = nil
        lock.unlock()
        waiter?.resume(throwing: error)
    }

    func receive(_ data: Data) {
        if data.isEmpty { return }
        lock.lock()
        if cancelled || finished {
            lock.unlock()
            return
        }
        readBuffer.append(data)
        let newlyAvailable = extractChunksLocked()
        let waiter = nextWaiter
        var resumeValue: Result<Data?, Error>?
        if !newlyAvailable.isEmpty {
            if waiter != nil {
                nextWaiter = nil
                resumeValue = .success(newlyAvailable.first)
                if newlyAvailable.count > 1 {
                    chunks.append(contentsOf: newlyAvailable.dropFirst())
                }
            } else {
                chunks.append(contentsOf: newlyAvailable)
            }
        }
        lock.unlock()
        if let waiter, let resumeValue { waiter.resume(with: resumeValue) }
    }

    func nextChunk() async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if !chunks.isEmpty {
                let chunk = chunks.removeFirst()
                lock.unlock()
                continuation.resume(returning: chunk)
                return
            }
            if let error = pendingError {
                pendingError = nil
                lock.unlock()
                continuation.resume(throwing: error)
                return
            }
            if finished || cancelled {
                lock.unlock()
                continuation.resume(returning: nil)
                return
            }
            nextWaiter = continuation
            lock.unlock()
        }
    }

    private func extractChunksLocked() -> [Data] {
        var result: [Data] = []
        while !readBuffer.isEmpty {
            let newlineOffset = readBuffer.firstIndex(of: 0x0A)
                .map { readBuffer.distance(from: readBuffer.startIndex, to: $0) }
            if let newlineOffset, newlineOffset < 8_192 {
                let count = newlineOffset + 1
                result.append(Data(readBuffer.prefix(count)))
                readBuffer.removeFirst(count)
                continue
            }
            if readBuffer.count >= 8_192 {
                result.append(Data(readBuffer.prefix(8_192)))
                readBuffer.removeFirst(8_192)
                continue
            }
            break
        }
        return result
    }

    func finish(error: Error?) {
        lock.lock()
        finished = true
        let headError = error ?? URLError(.badServerResponse)
        if headResult == nil { headResult = .failure(headError) }
        let headWaiter = self.headWaiter
        self.headWaiter = nil
        let nextWaiter = self.nextWaiter
        self.nextWaiter = nil
        var nextValue: Result<Data?, Error>?
        var newChunks: [Data] = []
        if !cancelled { newChunks = extractChunksLocked() }
        if nextWaiter != nil {
            if !newChunks.isEmpty {
                nextValue = .success(newChunks.removeFirst())
            } else if let error {
                nextValue = .failure(error)
            } else {
                nextValue = .success(nil)
            }
        }
        // 尚有排队分块时错误留到分块读完后再抛；等待者被直接抛错时不再重复记录。
        if let error, !cancelled {
            let deliveredDirectly = nextWaiter != nil && newChunks.isEmpty
            if !deliveredDirectly { pendingError = error }
        }
        if !newChunks.isEmpty { chunks.append(contentsOf: newChunks) }
        lock.unlock()
        if let headWaiter {
            switch headResult! {
            case .success(let head): headWaiter.resume(returning: head)
            case .failure(let error): headWaiter.resume(throwing: error)
            }
        }
        if let nextWaiter, let nextValue { nextWaiter.resume(with: nextValue) }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        chunks.removeAll()
        let headWaiter = self.headWaiter
        self.headWaiter = nil
        let nextWaiter = self.nextWaiter
        self.nextWaiter = nil
        lock.unlock()
        headWaiter?.resume(throwing: CancellationError())
        nextWaiter?.resume(returning: nil)
    }
}
