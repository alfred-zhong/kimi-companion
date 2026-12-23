import Foundation

/// SelfCheck 的共享断言记录与 async 桥接。
final class SelfCheckSupport: @unchecked Sendable {
    private let lock = NSLock()
    private var collected: [String] = []
    let now = Date()

    var failures: [String] {
        lock.lock()
        defer { lock.unlock() }
        return collected
    }

    func check(_ name: String, _ cond: Bool) {
        guard !cond else { return }
        lock.lock()
        collected.append(name)
        lock.unlock()
    }

    /// 北京时间构造固定时刻：峰谷断言必须钉死时刻，不能跟墙上时钟走。
    func shanghai(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar.date(from: DateComponents(
            year: year, month: month, day: day, hour: hour, minute: minute
        ))!
    }

    /// 等 async 结果时泵主 runloop，让 RefreshController 能在 MainActor 上发布。
    func sync<T: Sendable>(_ op: @escaping @Sendable () async -> T) -> T {
        let sema = DispatchSemaphore(value: 0)
        let box = UncheckedSendableBox<T>(nil)
        Task.detached {
            let v = await op()
            box.set(v)
            sema.signal()
        }
        while sema.wait(timeout: .now()) == .timedOut {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.001))
        }
        return box.get()!
    }

    func syncResult<T: Sendable>(_ op: @escaping @Sendable () async throws -> T) -> Result<T, Error> {
        let sema = DispatchSemaphore(value: 0)
        let box = UncheckedSendableBox<Result<T, Error>>(nil)
        Task.detached {
            do { box.set(.success(try await op())) }
            catch { box.set(.failure(error)) }
            sema.signal()
        }
        while sema.wait(timeout: .now()) == .timedOut {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.001))
        }
        return box.get()!
    }
}

/// 内存凭据源：绕过 config.toml，直接指定「段名 → key」。
struct MapCredentialSource: CredentialSource {
    let values: [String: String]
    init(values: [String: String] = [:]) { self.values = values }
    func resolve(_ name: String) -> String? {
        guard let v = values[name]?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else {
            return nil
        }
        return v
    }
}

// 固定响应的 fake HTTP（可选回传 statusCode 以模拟 401）。
struct FixedHTTP: HTTPClient {
    let body: String
    var statusCode: Int = 200
    func get(url: URL, headers: [String: String], timeoutSeconds: Double) async throws -> (Data, HTTPURLResponse) {
        let resp = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: nil)!
        return (Data(body.utf8), resp)
    }
}

// 记录请求的 fake HTTP：用于断言 URL 归一化与 Authorization 头。
final class RecordingHTTP: HTTPClient, @unchecked Sendable {
    var calls = 0
    var requestedURLs: [String] = []
    var requestedHeaders: [String: String] = [:]
    var body: String = "{}"
    var statusCode: Int = 200

    func get(url: URL, headers: [String: String], timeoutSeconds: Double) async throws -> (Data, HTTPURLResponse) {
        calls += 1
        requestedURLs.append(url.absoluteString)
        requestedHeaders = headers
        let resp = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: nil)!
        return (Data(body.utf8), resp)
    }
}

/// 按路径返回不同响应的 fake：`CommandCode` 一次要打三个不同端点。
/// `failingPaths` 里的路径返回 500，用来验证分级降级。
final class RoutingHTTP: HTTPClient, @unchecked Sendable {
    let bodies: [String: String]
    let failingPaths: Set<String>
    var requestedURLs: [String] = []
    var requestedHeaders: [String: String] = [:]
    private let lock = NSLock()

    init(bodies: [String: String], failingPaths: Set<String> = []) {
        self.bodies = bodies
        self.failingPaths = failingPaths
    }

    func get(url: URL, headers: [String: String], timeoutSeconds: Double) async throws -> (Data, HTTPURLResponse) {
        lock.withLock {
            requestedURLs.append(url.absoluteString)
            requestedHeaders.merge(headers) { _, new in new }
        }
        let path = url.path
        if failingPaths.contains(path) {
            throw HTTPError.server(status: 500)
        }
        let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        return (Data((bodies[path] ?? "{}").utf8), resp)
    }
}


/// SelfCheck 用 URLProtocol 替身：验证生产 `URLSessionProxyUpstreamClient` 的流式解码。
final class  MockProxyUpstreamURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var statusCode = 200
    private static var responseHeaders: [String: String] = [:]
    private static var responseBody = Data()
    private static var requests: [URLRequest] = []

    static func configure(statusCode: Int, headers: [String: String], body: Data) {
        lock.withLock {
            Self.statusCode = statusCode
            Self.responseHeaders = headers
            Self.responseBody = body
            Self.requests = []
        }
    }

    static func lastRequest() -> URLRequest? {
        lock.withLock { requests.last }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "mock.example"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let snapshot: (Int, [String: String], Data) = Self.lock.withLock {
            Self.requests.append(request)
            return (Self.statusCode, Self.responseHeaders, Self.responseBody)
        }
        guard let url = request.url,
              let response = HTTPURLResponse(
                url: url,
                statusCode: snapshot.0,
                httpVersion: "HTTP/1.1",
                headerFields: snapshot.1
              )
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if snapshot.2.count > 1 {
            let mid = snapshot.2.count / 2
            client?.urlProtocol(self, didLoad: snapshot.2.subdata(in: 0..<mid))
            client?.urlProtocol(self, didLoad: snapshot.2.subdata(in: mid..<snapshot.2.count))
        } else {
            client?.urlProtocol(self, didLoad: snapshot.2)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// SelfCheck 内 async 桥接用的单槽盒子。
final class  UncheckedSendableBox<T>: @unchecked Sendable {
    private var v: T?
    private let lock = NSLock()
    init(_ initial: T?) { self.v = initial }
    func set(_ x: T) { lock.lock(); v = x; lock.unlock() }
    func get() -> T? { lock.lock(); defer { lock.unlock() }; return v }
}

extension  Result {
    /// 成功时的值（`check` 断言用）。
    var value: Success? {
        if case .success(let v) = self { return v }
        return nil
    }

    /// 失败时的 `HTTPError`（断言网络 / 解码失败用）；成功或非 HTTP 错误时为 nil。
    var failure: HTTPError? {
        if case .failure(let e) = self { return e as? HTTPError }
        return nil
    }
}
