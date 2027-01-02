import Foundation

/// kimi-code 内置 tool service（Moonshot 协议）与 DeepSeek Search / Fetch API 的字段翻译（ADR-0023）。
///
/// kimi-code 客户端（从 Kimi Code.app 的 server bundle 读出）：
/// - `WebSearch`：`POST base_url` 体 `{"text_query": "...", "search_mode": "links"}`，读响应 `search_results[].{title,url,snippet,date,site_name}`。
/// - `FetchURL`：`POST base_url` 体 `{"url": "..."}`，把响应体原样当作 markdown 文本。
///
/// DeepSeek：
/// - `POST https://api.deepseek.com/v1/tools/search` 体 `{"query": "...", "count": N}`，响应 `results[].{title,url,snippet,summary,content,site_name,date,authority,...}`。
/// - `POST https://api.deepseek.com/v1/tools/fetch` 体 `{"url": "..."}`，响应 JSON `{"title": "...", "content": "markdown"}`。
public enum DeepSeekWebToolsTranslator {

    public static let searchURL = "https://api.deepseek.com/v1/tools/search"
    public static let fetchURL = "https://api.deepseek.com/v1/tools/fetch"
    /// 每次 search 取多少条结果；Moonshot 默认 5，DeepSeek 默认 10，这里显式固定 10。
    public static let searchCount = 10

    public enum ConversionError: Error, Equatable, Sendable {
        case invalidJSONRequest
        case missingQuery
        case missingURL
    }

    /// Moonshot 请求体 → DeepSeek search 请求体。`search_mode` 是 Moonshot 专有字段，丢弃。
    public static func deepSeekSearchRequest(fromMoonshotBody body: Data) throws -> Data {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            throw ConversionError.invalidJSONRequest
        }
        guard let query = object["text_query"] as? String, !query.isEmpty else {
            throw ConversionError.missingQuery
        }
        let outbound: [String: Any] = ["query": query, "count": searchCount]
        return try JSONSerialization.data(withJSONObject: outbound, options: [.sortedKeys])
    }

    /// DeepSeek search 响应体 → Moonshot `search_results` 响应体。
    /// 取 `summary`（长摘要，给模型读）填 `snippet`；缺失时退回 `snippet`。
    public static func moonshotSearchResponse(fromDeepSeekBody body: Data) -> Data {
        let fallback = Data(#"{"search_results":[]}"#.utf8)
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let results = object["results"] as? [[String: Any]]
        else { return fallback }
        let mapped: [[String: Any]] = results.map { item in
            var entry: [String: Any] = [
                "title": item["title"] as? String ?? "",
                "url": item["url"] as? String ?? "",
            ]
            let summary = (item["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let snippet = item["snippet"] as? String ?? ""
            if let summary, !summary.isEmpty {
                entry["snippet"] = summary
            } else {
                entry["snippet"] = snippet
            }
            if let date = item["date"] as? String, !date.isEmpty { entry["date"] = date }
            if let siteName = item["site_name"] as? String, !siteName.isEmpty { entry["site_name"] = siteName }
            return entry
        }
        guard let data = try? JSONSerialization.data(withJSONObject: ["search_results": mapped], options: [])
        else { return fallback }
        return data
    }

    /// Moonshot fetch 请求体 → DeepSeek fetch 请求体（两者形状相同：`{"url": "..."}`）。
    public static func deepSeekFetchRequest(fromMoonshotBody body: Data) throws -> Data {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            throw ConversionError.invalidJSONRequest
        }
        guard let url = object["url"] as? String, !url.isEmpty else {
            throw ConversionError.missingURL
        }
        let outbound: [String: Any] = ["url": url]
        return try JSONSerialization.data(withJSONObject: outbound, options: [.sortedKeys])
    }

    /// DeepSeek fetch 响应体 → kimi-code 当作 markdown 文本读取的纯文本。
    /// 有标题时拼成 `# 标题\n\n正文`，模型能直接读到标题；无标题只返回正文。
    public static func moonshotFetchResponse(fromDeepSeekBody body: Data) -> Data {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            // 非 JSON（异常上游）：原样透传，让客户端把响应体当文本展示。
            return body
        }
        let title = (object["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let content = object["content"] as? String ?? ""
        let text: String
        if title.isEmpty {
            text = content
        } else if content.isEmpty {
            text = "# \(title)"
        } else {
            text = "# \(title)\n\n\(content)"
        }
        return Data(text.utf8)
    }

    /// 从路径判断是哪个 service：`/search` 或 `/fetch`，其余 nil。
    public static func route(forLocalPath path: String) -> Route? {
        switch path {
        case "/search": return .search
        case "/fetch": return .fetch
        default: return nil
        }
    }

    public enum Route: Equatable, Sendable {
        case search
        case fetch
    }
}
