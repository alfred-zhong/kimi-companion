import Foundation

public protocol HTTPClient: Sendable {
    /// GET；非 2xx 由实现转成 `HTTPError` 抛出。
    func get(url: URL, headers: [String: String], timeoutSeconds: Double) async throws -> (Data, HTTPURLResponse)
}

public enum HTTPError: Error, Equatable, Sendable {
    case timeout
    case unauthorized(status: Int)
    case rateLimited
    case server(status: Int)
    case invalidResponse
    case missingCredential
}

/// 只走 HTTPS 的 `URLSession` 实现。未配 `NSAppTransportSecurity` 例外。
///
/// 用 ephemeral 会话：余额 / 配额是实时数据，缓存零价值；而默认的 `URLSession.shared`
/// 会把响应写进 `~/Library/Caches/<bundle-id>/Cache.db`，与本 app「运行期只有 UserDefaults
/// 落盘」的约束冲突（ADR-0004）。
public struct URLSessionHTTPClient: HTTPClient {
    private let session: URLSession

    public init() {
        self.init(configuration: Self.ephemeralConfiguration())
    }

    init(configuration: URLSessionConfiguration) {
        self.session = URLSession(configuration: configuration)
    }

    static func ephemeralConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.httpShouldSetCookies = false
        return configuration
    }

    public func get(url: URL, headers: [String: String], timeoutSeconds: Double) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url, timeoutInterval: timeoutSeconds)
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        request.httpMethod = "GET"
        do {
            let (data, resp) = try await session.data(for: request)
            guard let http = resp as? HTTPURLResponse else { throw HTTPError.invalidResponse }
            switch http.statusCode {
            case 200..<300: return (data, http)
            case 401, 403: throw HTTPError.unauthorized(status: http.statusCode)
            case 429: throw HTTPError.rateLimited
            default: throw HTTPError.server(status: http.statusCode)
            }
        } catch let e as URLError where e.code == .timedOut {
            throw HTTPError.timeout
        }
    }
}
