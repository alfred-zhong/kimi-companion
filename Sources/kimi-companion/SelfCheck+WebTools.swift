import AppKit
import Combine
import Foundation
import Network

extension SelfCheck {
    // MARK: - Web 工具本地代理（ADR-0023）：翻译层纯函数
    static func section52(_ support: SelfCheckSupport) {
        func check(_ name: String, _ cond: Bool) { support.check(name, cond) }

        do {
            let translator = DeepSeekWebToolsTranslator.self

            // search 请求翻译：text_query → query，丢弃 search_mode，固定 count。
            let searchOut = try? translator.deepSeekSearchRequest(
                fromMoonshotBody: Data(#"{"text_query":"kimi code","search_mode":"links"}"#.utf8)
            )
            let searchJSON = searchOut.flatMap {
                try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
            }
            check("WebTools.Trans.searchURL", translator.searchURL == "https://api.deepseek.com/v1/tools/search")
            check("WebTools.Trans.fetchURL", translator.fetchURL == "https://api.deepseek.com/v1/tools/fetch")
            check("WebTools.Trans.searchQuery", searchJSON?["query"] as? String == "kimi code")
            check("WebTools.Trans.searchCount", searchJSON?["count"] as? Int == translator.searchCount)
            check("WebTools.Trans.searchDropsSearchMode", searchJSON?["search_mode"] == nil)
            check("WebTools.Trans.searchMissingQuery",
                  (try? translator.deepSeekSearchRequest(fromMoonshotBody: Data(#"{}"#.utf8))) == nil)
            check("WebTools.Trans.searchInvalidJSON",
                  (try? translator.deepSeekSearchRequest(fromMoonshotBody: Data("nope".utf8))) == nil)

            // search 响应翻译：summary 填 snippet（空则回退 snippet），保留 date / site_name。
            let dsSearchResponse = Data("""
            {"type":"text","results":[
              {"title":"A","url":"https://a.example","snippet":"短摘要","summary":"长摘要","site_name":"A站","date":"2026-06-01T08:00:00+08:00","authority":3},
              {"title":"B","url":"https://b.example","snippet":"短摘要B","summary":"","site_name":"","date":""}
            ]}
            """.utf8)
            let mapped = translator.moonshotSearchResponse(fromDeepSeekBody: dsSearchResponse)
            let mappedJSON = try? JSONSerialization.jsonObject(with: mapped) as? [String: Any]
            let results = mappedJSON?["search_results"] as? [[String: Any]]
            check("WebTools.Trans.searchResultCount", results?.count == 2)
            check("WebTools.Trans.searchResultTitle", results?.first?["title"] as? String == "A")
            check("WebTools.Trans.searchResultURL", results?.first?["url"] as? String == "https://a.example")
            check("WebTools.Trans.searchResultPreferredSummary", results?.first?["snippet"] as? String == "长摘要")
            check("WebTools.Trans.searchResultFallbackSnippet", results?[1]["snippet"] as? String == "短摘要B")
            check("WebTools.Trans.searchResultSiteName", results?.first?["site_name"] as? String == "A站")
            check("WebTools.Trans.searchResultDate",
                  results?.first?["date"] as? String == "2026-06-01T08:00:00+08:00")
            check("WebTools.Trans.searchResultOmitsEmptyExtras",
                  results?[1]["site_name"] == nil && results?[1]["date"] == nil)
            check("WebTools.Trans.searchResultNoDeepSeekFields",
                  results?.first?["summary"] == nil && results?.first?["authority"] == nil)
            check("WebTools.Trans.searchBadJSON",
                  translator.moonshotSearchResponse(fromDeepSeekBody: Data("nope".utf8))
                    == Data(#"{"search_results":[]}"#.utf8))
            check("WebTools.Trans.searchEmptyResults",
                  translator.moonshotSearchResponse(fromDeepSeekBody: Data(#"{"type":"text","results":[]}"#.utf8))
                    == Data(#"{"search_results":[]}"#.utf8))

            // fetch 请求翻译：url 必填。
            let fetchOut = try? translator.deepSeekFetchRequest(
                fromMoonshotBody: Data(#"{"url":"https://example.com/"}"#.utf8)
            )
            let fetchJSON = fetchOut.flatMap {
                try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
            }
            check("WebTools.Trans.fetchURLField", fetchJSON?["url"] as? String == "https://example.com/")
            check("WebTools.Trans.fetchMissingURL",
                  (try? translator.deepSeekFetchRequest(fromMoonshotBody: Data(#"{}"#.utf8))) == nil)
            check("WebTools.Trans.fetchInvalidJSON",
                  (try? translator.deepSeekFetchRequest(fromMoonshotBody: Data("nope".utf8))) == nil)

            // fetch 响应翻译：DeepSeek JSON → 给模型读的 markdown 文本。
            let withTitle = translator.moonshotFetchResponse(
                fromDeepSeekBody: Data(##"{"title":"Example","content":"# Body\n\nText."}"##.utf8)
            )
            check("WebTools.Trans.fetchWithTitle",
                  String(data: withTitle, encoding: .utf8) == "# Example\n\n# Body\n\nText.")
            let noTitle = translator.moonshotFetchResponse(
                fromDeepSeekBody: Data(#"{"title":"","content":"Only body"}"#.utf8)
            )
            check("WebTools.Trans.fetchNoTitle", String(data: noTitle, encoding: .utf8) == "Only body")
            let noContent = translator.moonshotFetchResponse(
                fromDeepSeekBody: Data(#"{"title":"T"}"#.utf8)
            )
            check("WebTools.Trans.fetchNoContent", String(data: noContent, encoding: .utf8) == "# T")
            let plain = Data("legacy plain text".utf8)
            check("WebTools.Trans.fetchNonJSONPassthrough",
                  translator.moonshotFetchResponse(fromDeepSeekBody: plain) == plain)

            // 路由只认 /search 与 /fetch。
            check("WebTools.Trans.routeSearch", translator.route(forLocalPath: "/search") == .search)
            check("WebTools.Trans.routeFetch", translator.route(forLocalPath: "/fetch") == .fetch)
            check("WebTools.Trans.routeOther", translator.route(forLocalPath: "/search/extra") == nil)
            check("WebTools.Trans.routeRoot", translator.route(forLocalPath: "/") == nil)
        }
    }

    // MARK: - Web 工具本地代理（ADR-0023）：HTTP 服务器端到端（本地回环 + fake 上游）
    static func section53(_ support: SelfCheckSupport) {
        func check(_ name: String, _ cond: Bool) { support.check(name, cond) }
        func syncResult<T: Sendable>(_ op: @escaping @Sendable () async throws -> T) -> Result<T, Error> {
            support.syncResult(op)
        }

        do {
            struct CallResult: @unchecked Sendable {
                let status: Int
                let body: Data
                let contentType: String?
            }

            final class FakeUpstream: ProxyUpstreamClient, @unchecked Sendable {
                private let lock = NSLock()
                private var recorded: [ProxyUpstreamRequest] = []
                var statusCode: Int = 200
                var headers: [ProxyHeader] = []
                var body = Data()
                var failure: Error?

                func configure(statusCode: Int, headers: [ProxyHeader], body: Data, failure: Error? = nil) {
                    lock.lock()
                    self.statusCode = statusCode
                    self.headers = headers
                    self.body = body
                    self.failure = failure
                    self.recorded = []
                    lock.unlock()
                }

                func requests() -> [ProxyUpstreamRequest] {
                    lock.lock()
                    defer { lock.unlock() }
                    return recorded
                }

                func send(_ request: ProxyUpstreamRequest) async throws -> ProxyUpstreamResponse {
                    let snapshot: (Int, [ProxyHeader], Data, Error?) = lock.withLock {
                        recorded.append(request)
                        return (self.statusCode, self.headers, self.body, self.failure)
                    }
                    if let failure = snapshot.3 { throw failure }
                    return ProxyUpstreamResponse(
                        head: ProxyUpstreamResponseHead(statusCode: snapshot.0, headers: snapshot.1),
                        body: ProxyUpstreamBody(chunks: [snapshot.2], cancel: {})
                    )
                }
            }

            func upstreamHeader(_ request: ProxyUpstreamRequest, _ name: String) -> String? {
                request.headers.filter { $0.name.lowercased() == name.lowercased() }.map(\.value).last
            }

            let fake = FakeUpstream()
            let server = WebToolsProxyServer(port: 0, upstreamClient: fake)
            let started = server.start(timeout: 3)
            check("WebTools.Server.start", started.value != nil)
            if let port = started.value {
                let session = URLSession(configuration: URLSessionHTTPClient.ephemeralConfiguration())

                func call(
                    path: String,
                    method: String = "POST",
                    headers: [String: String] = ["Authorization": "Bearer ds-key", "Content-Type": "application/json"],
                    body: Data
                ) -> Result<CallResult, Error> {
                    syncResult {
                        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
                        request.httpMethod = method
                        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
                        request.httpBody = body
                        let (data, response) = try await session.data(for: request)
                        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
                        return CallResult(
                            status: http.statusCode,
                            body: data,
                            contentType: http.value(forHTTPHeaderField: "Content-Type")
                        )
                    }
                }

                // 1. search：请求改写、Authorization 透传、响应转回 Moonshot 形状。
                fake.configure(
                    statusCode: 200,
                    headers: [ProxyHeader(name: "Content-Type", value: "application/json")],
                    body: Data(#"{"type":"text","results":[{"title":"K","url":"https://k.example","snippet":"short","summary":"long summary","site_name":"Kimi","date":"2026-12-28T00:00:00+08:00"}]}"#.utf8)
                )
                let search = call(
                    path: "/search",
                    body: Data(#"{"text_query":"kimi code","search_mode":"links"}"#.utf8)
                )
                check("WebTools.Server.searchStatus", search.value?.status == 200)
                let upstreamSearch = fake.requests().first
                check("WebTools.Server.searchForwardedOnce", fake.requests().count == 1)
                check("WebTools.Server.searchUpstreamURL",
                      upstreamSearch?.url.absoluteString == "https://api.deepseek.com/v1/tools/search")
                check("WebTools.Server.searchUpstreamMethod", upstreamSearch?.method == "POST")
                check("WebTools.Server.searchAuthPassed",
                      upstreamSearch.map { upstreamHeader($0, "Authorization") == "Bearer ds-key" } == true)
                check("WebTools.Server.searchContentType",
                      upstreamSearch.map { upstreamHeader($0, "Content-Type") == "application/json" } == true)
                var sentSearch: [String: Any]?
                if let body = upstreamSearch?.body {
                    sentSearch = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
                }
                check("WebTools.Server.searchBodyQuery", sentSearch?["query"] as? String == "kimi code")
                check("WebTools.Server.searchBodyCount", sentSearch?["count"] as? Int == 10)
                check("WebTools.Server.searchBodyNoSearchMode", sentSearch?["search_mode"] == nil)
                var searchResponse: [String: Any]?
                if let body = search.value?.body {
                    searchResponse = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
                }
                let searchResults = searchResponse?["search_results"] as? [[String: Any]]
                check("WebTools.Server.searchResponseShape", searchResults?.count == 1)
                check("WebTools.Server.searchResponseSnippet", searchResults?.first?["snippet"] as? String == "long summary")
                check("WebTools.Server.searchResponseSiteName", searchResults?.first?["site_name"] as? String == "Kimi")
                check("WebTools.Server.searchResponseDate",
                      searchResults?.first?["date"] as? String == "2026-12-28T00:00:00+08:00")
                check("WebTools.Server.searchResponseJSON",
                      search.value?.contentType?.hasPrefix("application/json") == true)

                // 2. fetch：响应转成 markdown 文本（标题拼在正文前）。
                fake.configure(
                    statusCode: 200,
                    headers: [ProxyHeader(name: "Content-Type", value: "application/json")],
                    body: Data(##"{"title":"Example Domain","content":"# Hello\n\nWorld"}"##.utf8)
                )
                let fetch = call(path: "/fetch", body: Data(#"{"url":"https://example.com/"}"#.utf8))
                check("WebTools.Server.fetchStatus", fetch.value?.status == 200)
                let upstreamFetch = fake.requests().last
                check("WebTools.Server.fetchUpstreamURL",
                      upstreamFetch?.url.absoluteString == "https://api.deepseek.com/v1/tools/fetch")
                check("WebTools.Server.fetchBody",
                      String(data: upstreamFetch?.body ?? Data(), encoding: .utf8)
                        .flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }?["url"] as? String
                        == "https://example.com/")
                check("WebTools.Server.fetchResponseMarkdown",
                      String(data: fetch.value?.body ?? Data(), encoding: .utf8)
                        == "# Example Domain\n\n# Hello\n\nWorld")
                check("WebTools.Server.fetchResponseTextPlain",
                      fetch.value?.contentType?.hasPrefix("text/markdown") == true)

                // 3. 上游 4xx：状态码与错误体原样透传。
                fake.configure(
                    statusCode: 402,
                    headers: [ProxyHeader(name: "Content-Type", value: "application/json")],
                    body: Data(#"{"error":{"message":"Insufficient Balance","type":"invalid_request_error"}}"#.utf8)
                )
                let insufficient = call(path: "/search", body: Data(#"{"text_query":"q"}"#.utf8))
                check("WebTools.Server.upstreamErrorStatus", insufficient.value?.status == 402)
                check("WebTools.Server.upstreamErrorBody",
                      insufficient.value?.body
                        == Data(#"{"error":{"message":"Insufficient Balance","type":"invalid_request_error"}}"#.utf8))

                // 4. 上游 403 / 404 同样透传。
                fake.configure(
                    statusCode: 404,
                    headers: [ProxyHeader(name: "Content-Type", value: "application/json")],
                    body: Data(#"{"error":{"message":"failed to get page","type":"not_found_error"}}"#.utf8)
                )
                let notFound = call(path: "/fetch", body: Data(#"{"url":"https://gone.example/"}"#.utf8))
                check("WebTools.Server.fetchNotFoundPassed", notFound.value?.status == 404)

                // 5. 代理自身连不上上游：502 / 504 合成错误信封。
                fake.configure(
                    statusCode: 200, headers: [], body: Data(),
                    failure: URLError(.timedOut)
                )
                let timeout = call(path: "/search", body: Data(#"{"text_query":"q"}"#.utf8))
                check("WebTools.Server.timeoutStatus", timeout.value?.status == 504)
                var timeoutJSON: [String: Any]?
                if let body = timeout.value?.body {
                    timeoutJSON = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
                }
                check("WebTools.Server.timeoutEnvelope",
                      (timeoutJSON?["error"] as? [String: Any])?["code"] as? String == "proxy_upstream_timeout")
                fake.configure(
                    statusCode: 200, headers: [], body: Data(),
                    failure: URLError(.cannotConnectToHost)
                )
                let refused = call(path: "/fetch", body: Data(#"{"url":"https://example.com/"}"#.utf8))
                check("WebTools.Server.refusedStatus", refused.value?.status == 502)
                var refusedJSON: [String: Any]?
                if let body = refused.value?.body {
                    refusedJSON = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
                }
                check("WebTools.Server.refusedEnvelope",
                      (refusedJSON?["error"] as? [String: Any])?["code"] as? String == "proxy_upstream_unreachable")

                // 6. 路由与请求校验：未知路径 404、非 POST 405、缺字段 400，且不打上游。
                fake.configure(statusCode: 200, headers: [], body: Data(#"{}"#.utf8))
                let other = call(path: "/other", body: Data(#"{}"#.utf8))
                check("WebTools.Server.unknownPath404", other.value?.status == 404)
                check("WebTools.Server.unknownPathNoUpstream", fake.requests().isEmpty)
                let get = call(path: "/search", method: "GET", headers: [:], body: Data())
                check("WebTools.Server.get405", get.value?.status == 405)
                check("WebTools.Server.getNoUpstream", fake.requests().isEmpty)
                let noQuery = call(path: "/search", body: Data(#"{}"#.utf8))
                check("WebTools.Server.missingQuery400", noQuery.value?.status == 400)
                let noURL = call(path: "/fetch", body: Data(#"{}"#.utf8))
                check("WebTools.Server.missingURL400", noURL.value?.status == 400)
                let badJSON = call(path: "/search", body: Data("not json".utf8))
                check("WebTools.Server.badJSON400", badJSON.value?.status == 400)
                check("WebTools.Server.validationNoUpstream", fake.requests().isEmpty)

                // 7. 空 Authorization 也照常转发（让上游自己报 401），不伪造凭据。
                fake.configure(
                    statusCode: 401,
                    headers: [ProxyHeader(name: "Content-Type", value: "application/json")],
                    body: Data(#"{"error":{"message":"Authentication Fails","type":"authentication_error"}}"#.utf8)
                )
                let noAuth = call(
                    path: "/search",
                    headers: ["Content-Type": "application/json"],
                    body: Data(#"{"text_query":"q"}"#.utf8)
                )
                check("WebTools.Server.noAuthUpstream401", noAuth.value?.status == 401)
                check("WebTools.Server.noAuthForwardedEmpty",
                      fake.requests().last.map { upstreamHeader($0, "Authorization") == "" } == true)
            }
            server.stop()
        }
    }

    // MARK: - Web 工具本地代理（ADR-0023）：配置托管与协调器
    static func section54(_ support: SelfCheckSupport) {
        func check(_ name: String, _ cond: Bool) { support.check(name, cond) }
        _ = support

        do {
            let fm = FileManager.default
            let dir = fm.temporaryDirectory
                .appendingPathComponent("kimi-companion-webtools-\(UUID().uuidString)", isDirectory: true)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: dir) }
            let file = dir.appendingPathComponent("config.toml")
            let searchUpstream = "https://api.moonshot.cn/v1/tools/search"
            let fetchUpstream = "https://api.moonshot.cn/v1/tools/fetch"
            let searchLocal = "http://127.0.0.1:48621/search"
            let fetchLocal = "http://127.0.0.1:48621/fetch"
            let port: UInt16 = 48621
            let configurator = WebToolsProxyConfigurator(configPath: file, port: port)

            let sample = """
            default_model = "DeepSeek/deepseek-flash"

            [services.moonshot_search]
            base_url = "\(searchUpstream)"
            api_key = "sk-ds"

            [services.moonshot_fetch]
            base_url = "\(fetchUpstream)"
            api_key = "sk-ds"

            [providers.DeepSeek]
            base_url = "https://api.deepseek.com"
            """
            try? Data(sample.utf8).write(to: file)

            check("WebTools.Config.localURLs",
                  WebToolsProxyConfigurator.localSearchBaseURL(port: port) == searchLocal
                      && WebToolsProxyConfigurator.localFetchBaseURL(port: port) == fetchLocal)
            check("WebTools.Config.isLocal",
                  WebToolsProxyConfigurator.isLocalBaseURL(searchLocal, port: port)
                      && !WebToolsProxyConfigurator.isLocalBaseURL(searchUpstream, port: port))

            let plan = configurator.planEnable(storedUpstreams: nil)
            check("WebTools.Config.plan", plan == .success(.init(
                upstreams: .init(search: searchUpstream, fetch: fetchUpstream),
                currentSearchBaseURL: searchUpstream,
                currentFetchBaseURL: fetchUpstream,
                localSearchBaseURL: searchLocal,
                localFetchBaseURL: fetchLocal,
                needsRewrite: true
            )))
            let enableOutcome = plan.value.map { configurator.applyEnable($0) }
            check("WebTools.Config.enableOutcome",
                  enableOutcome == .success(.rewritten(
                      upstreams: .init(search: searchUpstream, fetch: fetchUpstream),
                      newSearchBaseURL: searchLocal,
                      newFetchBaseURL: fetchLocal
                  )))
            let afterEnable = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            check("WebTools.Config.rewroteBoth",
                  TOMLBaseURLEditor.baseURL(in: afterEnable, sectionPath: ["services", "moonshot_search"]) == .success(searchLocal)
                      && TOMLBaseURLEditor.baseURL(in: afterEnable, sectionPath: ["services", "moonshot_fetch"]) == .success(fetchLocal))
            check("WebTools.Config.preservedRest",
                  afterEnable.contains("api_key = \"sk-ds\"")
                      && afterEnable.contains("https://api.deepseek.com")
                      && afterEnable.contains("default_model = \"DeepSeek/deepseek-flash\""))
            check("WebTools.Config.noBackups",
                  ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).sorted() == ["config.toml"])

            check("WebTools.Config.alreadyLocalPlan",
                  configurator.planEnable(storedUpstreams: .init(search: searchUpstream, fetch: fetchUpstream))
                    == .success(.init(
                        upstreams: .init(search: searchUpstream, fetch: fetchUpstream),
                        currentSearchBaseURL: searchLocal,
                        currentFetchBaseURL: fetchLocal,
                        localSearchBaseURL: searchLocal,
                        localFetchBaseURL: fetchLocal,
                        needsRewrite: false
                    )))
            check("WebTools.Config.disableRestores",
                  configurator.disable(storedUpstreams: .init(search: searchUpstream, fetch: fetchUpstream))
                    == .success(.restored(upstreams: .init(search: searchUpstream, fetch: fetchUpstream))))
            let afterDisable = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            check("WebTools.Config.restoredBoth",
                  TOMLBaseURLEditor.baseURL(in: afterDisable, sectionPath: ["services", "moonshot_search"]) == .success(searchUpstream)
                      && TOMLBaseURLEditor.baseURL(in: afterDisable, sectionPath: ["services", "moonshot_fetch"]) == .success(fetchUpstream))
            check("WebTools.Config.disableAlreadyUpstream",
                  configurator.disable(storedUpstreams: .init(search: searchUpstream, fetch: fetchUpstream))
                    == .success(.alreadyUpstream(upstreams: .init(search: searchUpstream, fetch: fetchUpstream))))

            // 漂移：search 被改成第三方地址。
            let driftText = """
            [services.moonshot_search]
            base_url = "https://custom.example/search"
            [services.moonshot_fetch]
            base_url = "\(fetchUpstream)"
            """
            try? Data(driftText.utf8).write(to: file)
            check("WebTools.Config.planDrift",
                  configurator.planEnable(storedUpstreams: .init(search: searchUpstream, fetch: fetchUpstream))
                    == .failure(.drifted(current: "https://custom.example/search")))
            check("WebTools.Config.disableDriftLeftUntouched",
                  configurator.disable(storedUpstreams: .init(search: searchUpstream, fetch: fetchUpstream))
                    == .success(.leftUntouched(search: "https://custom.example/search", fetch: fetchUpstream)))
            check("WebTools.Config.driftFileUntouched",
                  (try? String(contentsOf: file, encoding: .utf8)) == driftText)

            // 半本地状态：search 已本地、fetch 还是上游 → 不一致，拒绝开启、不改文件。
            let halfText = """
            [services.moonshot_search]
            base_url = "\(searchLocal)"
            [services.moonshot_fetch]
            base_url = "\(fetchUpstream)"
            """
            try? Data(halfText.utf8).write(to: file)
            check("WebTools.Config.halfLocalPlanFails",
                  configurator.planEnable(storedUpstreams: nil)
                    == .failure(.inconsistentState(search: searchLocal, fetch: fetchUpstream)))
            check("WebTools.Config.halfLocalFileUntouched",
                  (try? String(contentsOf: file, encoding: .utf8)) == halfText)

            // 本地但路径不对：拒绝。
            let wrongLocalText = """
            [services.moonshot_search]
            base_url = "http://127.0.0.1:48621/wrong"
            [services.moonshot_fetch]
            base_url = "\(fetchLocal)"
            """
            try? Data(wrongLocalText.utf8).write(to: file)
            check("WebTools.Config.wrongLocalPathFails",
                  configurator.planEnable(storedUpstreams: nil)
                    == .failure(.unexpectedLocalBaseURL("http://127.0.0.1:48621/wrong")))

            // 已是本机托管地址但没有原上游记录：拒绝开启（不猜默认值），关闭也不改写。
            let localOnlyText = """
            [services.moonshot_search]
            base_url = "\(searchLocal)"
            [services.moonshot_fetch]
            base_url = "\(fetchLocal)"
            """
            try? Data(localOnlyText.utf8).write(to: file)
            check("WebTools.Config.localWithoutRecordFails",
                  configurator.planEnable(storedUpstreams: nil)
                    == .failure(.unexpectedLocalBaseURL(searchLocal)))
            check("WebTools.Config.disableLocalWithoutRecordLeftUntouched",
                  configurator.disable(storedUpstreams: nil)
                    == .success(.leftUntouched(search: searchLocal, fetch: fetchLocal)))
            check("WebTools.Config.localWithoutRecordFileUntouched",
                  (try? String(contentsOf: file, encoding: .utf8)) == localOnlyText)

            // 缺段 / 缺键 / 非字符串。
            try? Data("[services.moonshot_search]\nbase_url = \"\(searchUpstream)\"\n".utf8).write(to: file)
            check("WebTools.Config.missingFetchSection",
                  configurator.planEnable(storedUpstreams: nil)
                    == .failure(.edit(section: "[services.moonshot_fetch]", .sectionMissing)))
            try? Data("[services.moonshot_search]\ntype = \"x\"\n[services.moonshot_fetch]\nbase_url = \"\(fetchUpstream)\"\n".utf8).write(to: file)
            check("WebTools.Config.missingSearchKey",
                  configurator.planEnable(storedUpstreams: nil)
                    == .failure(.edit(section: "[services.moonshot_search]", .baseURLMissing)))
            try? Data("[services.moonshot_search]\nbase_url = 123\n[services.moonshot_fetch]\nbase_url = \"\(fetchUpstream)\"\n".utf8).write(to: file)
            check("WebTools.Config.unquotedValue",
                  configurator.planEnable(storedUpstreams: nil)
                    == .failure(.edit(section: "[services.moonshot_search]", .unsupportedValueShape)))
            let missingFile = WebToolsProxyConfigurator(configPath: dir.appendingPathComponent("gone.toml"), port: port)
            check("WebTools.Config.missingFile",
                  missingFile.planEnable(storedUpstreams: nil) == .failure(.configMissing))

            check("WebTools.Config.messages",
                  [WebToolsProxyConfigurator.Failure.configMissing,
                   .unreadable,
                   .edit(section: "[services.moonshot_search]", .sectionMissing),
                   .edit(section: "[services.moonshot_fetch]", .baseURLMissing),
                   .edit(section: "[services.moonshot_fetch]", .unsupportedValueShape),
                   .concurrentlyModified,
                   .writeFailed,
                   .unsupportedUpstream("http://x"),
                   .drifted(current: "https://x"),
                   .unexpectedLocalBaseURL("http://127.0.0.1:48621/search"),
                   .inconsistentState(search: "a", fetch: "b")]
                    .allSatisfy { !WebToolsProxyConfigurator.message(for: $0).isEmpty })
        }

        // 协调器：开启 / 关闭 / 启动对账 / 漂移 / fail-safe。
        do {
            let fm = FileManager.default
            let dir = fm.temporaryDirectory
                .appendingPathComponent("kimi-companion-webtools-coord-\(UUID().uuidString)", isDirectory: true)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: dir) }
            let file = dir.appendingPathComponent("config.toml")
            let upstreams = WebToolsProxyConfigurator.Upstreams(
                search: "https://api.moonshot.cn/v1/tools/search",
                fetch: "https://api.moonshot.cn/v1/tools/fetch"
            )
            let localSearch = "http://127.0.0.1:0/search"
            let localFetch = "http://127.0.0.1:0/fetch"
            let baseConfig = """
            [services.moonshot_search]
            base_url = "\(upstreams.search)"
            api_key = "sk-ds"

            [services.moonshot_fetch]
            base_url = "\(upstreams.fetch)"
            api_key = "sk-ds"
            """
            try? Data(baseConfig.utf8).write(to: file)

            let suite = "kimi-companion-webtools-coord-\(UUID().uuidString)"
            if let defaults = UserDefaults(suiteName: suite) {
                defer { defaults.removePersistentDomain(forName: suite) }
                MainActor.assumeIsolated {
                    let store = SettingsStore(defaults: defaults)
                    let coordinator = WebToolsProxyCoordinator(store: store, port: 0, configPath: file)

                    let enableAlert = coordinator.enableFromUI()
                    check("WebTools.Coord.enableAlert", enableAlert?.title == "Web 工具本地代理已开启")
                    check("WebTools.Coord.enabled", store.webToolsProxyEnabled)
                    check("WebTools.Coord.upstreamsStored", store.webToolsProxyUpstreams == upstreams)
                    check("WebTools.Coord.statusRunning", store.webToolsProxyStatus?.contains("运行中") == true)
                    check("WebTools.Coord.rewroteConfig",
                          (try? String(contentsOf: file, encoding: .utf8)).map {
                              TOMLBaseURLEditor.baseURL(in: $0, sectionPath: ["services", "moonshot_search"]) == .success(localSearch)
                                  && TOMLBaseURLEditor.baseURL(in: $0, sectionPath: ["services", "moonshot_fetch"]) == .success(localFetch)
                          } == true)

                    let disableAlert = coordinator.disableFromUI()
                    check("WebTools.Coord.disableAlert", disableAlert?.title == "已关闭 Web 工具本地代理")
                    check("WebTools.Coord.disabled",
                          !store.webToolsProxyEnabled
                              && store.webToolsProxyUpstreams == nil
                              && store.webToolsProxyStatus == nil)
                    check("WebTools.Coord.restoredConfig",
                          (try? String(contentsOf: file, encoding: .utf8)).map {
                              TOMLBaseURLEditor.baseURL(in: $0, sectionPath: ["services", "moonshot_search"]) == .success(upstreams.search)
                                  && TOMLBaseURLEditor.baseURL(in: $0, sectionPath: ["services", "moonshot_fetch"]) == .success(upstreams.fetch)
                          } == true)

                    // 启动对账：开关持久化开启且配置仍是原上游 → 自动改写并起监听，不弹窗。
                    defaults.set(true, forKey: SettingsStore.webToolsProxyEnabledKey)
                    store.webToolsProxyUpstreams = upstreams
                    let launchStore = SettingsStore(defaults: defaults)
                    let launchCoordinator = WebToolsProxyCoordinator(store: launchStore, port: 0, configPath: file)
                    let startupAlert = launchCoordinator.reconcileOnLaunch()
                    check("WebTools.Coord.launchReconcileNoAlert", startupAlert == nil)
                    check("WebTools.Coord.launchReconcileEnabled", launchStore.webToolsProxyEnabled)
                    _ = launchCoordinator.disableFromUI()
                    check("WebTools.Coord.launchRecleaned",
                          (try? String(contentsOf: file, encoding: .utf8)).map {
                              TOMLBaseURLEditor.baseURL(in: $0, sectionPath: ["services", "moonshot_search"]) == .success(upstreams.search)
                          } == true)

                    // 配置漂移：启动对账按失败处理、不改文件、开关落回关闭。
                    let driftText = """
                    [services.moonshot_search]
                    base_url = "https://custom.example/search"
                    [services.moonshot_fetch]
                    base_url = "https://custom.example/fetch"
                    """
                    try? Data(driftText.utf8).write(to: file)
                    defaults.set(true, forKey: SettingsStore.webToolsProxyEnabledKey)
                    let driftStore = SettingsStore(defaults: defaults)
                    let driftCoordinator = WebToolsProxyCoordinator(store: driftStore, port: 0, configPath: file)
                    driftStore.webToolsProxyUpstreams = upstreams
                    let driftAlert = driftCoordinator.reconcileOnLaunch()
                    check("WebTools.Coord.driftAlert", driftAlert?.title == "Web 工具本地代理未启动")
                    check("WebTools.Coord.driftDisables", !driftStore.webToolsProxyEnabled)
                    check("WebTools.Coord.driftKeepsConfig",
                          (try? String(contentsOf: file, encoding: .utf8)) == driftText)

                    // 还原失败：fail-safe 保留原上游记录、明确提示「还原失败」。
                    let readOnlyDir = dir.appendingPathComponent("ro-\(UUID().uuidString)", isDirectory: true)
                    try? fm.createDirectory(at: readOnlyDir, withIntermediateDirectories: true)
                    let roFile = readOnlyDir.appendingPathComponent("config.toml")
                    let localText = """
                    [services.moonshot_search]
                    base_url = "\(localSearch)"
                    [services.moonshot_fetch]
                    base_url = "\(localFetch)"
                    """
                    try? Data(localText.utf8).write(to: roFile)
                    try? fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: readOnlyDir.path)
                    defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: readOnlyDir.path) }
                    defaults.set(true, forKey: SettingsStore.webToolsProxyEnabledKey)
                    let restoreFailStore = SettingsStore(defaults: defaults)
                    let restoreFailCoordinator = WebToolsProxyCoordinator(
                        store: restoreFailStore,
                        port: 0,
                        configPath: roFile,
                        makeServer: { _ in nil }
                    )
                    restoreFailStore.webToolsProxyUpstreams = upstreams
                    let restoreFailAlert = restoreFailCoordinator.reconcileOnLaunch()
                    check("WebTools.Coord.restoreFailAlert",
                          restoreFailAlert?.info.contains("还原 base_url 失败") == true)
                    check("WebTools.Coord.restoreFailDisabled", !restoreFailStore.webToolsProxyEnabled)
                    check("WebTools.Coord.restoreFailKeepsRecord",
                          restoreFailStore.webToolsProxyUpstreams == upstreams)
                    check("WebTools.Coord.restoreFailConfigStillLocal",
                          (try? String(contentsOf: roFile, encoding: .utf8)) == localText)
                }
            } else {
                check("WebTools.Coord.suiteAvailable", false)
            }
        }

        // 启动失败（端口被占）：还原配置、开关落回关闭、不留指向本机的地址。
        do {
            let fm = FileManager.default
            let dir = fm.temporaryDirectory
                .appendingPathComponent("kimi-companion-webtools-portbusy-\(UUID().uuidString)", isDirectory: true)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: dir) }
            let file = dir.appendingPathComponent("config.toml")
            let upstreams = WebToolsProxyConfigurator.Upstreams(
                search: "https://api.moonshot.cn/v1/tools/search",
                fetch: "https://api.moonshot.cn/v1/tools/fetch"
            )
            let baseConfig = """
            [services.moonshot_search]
            base_url = "\(upstreams.search)"
            [services.moonshot_fetch]
            base_url = "\(upstreams.fetch)"
            """
            try? Data(baseConfig.utf8).write(to: file)

            // 先占住一个端口，再把协调器指向同一端口：applyEnable 会把 base_url 改成本机地址，
            // 随后监听因端口被占启动失败，failEnable 必须把配置还原。
            let occupant = WebToolsProxyServer(port: 0)
            let busy = occupant.start(timeout: 2).value
            check("WebTools.Coord.portBusyOccupantStarted", busy != nil)
            if let busy {
                let suite = "kimi-companion-webtools-portbusy-\(UUID().uuidString)"
                if let defaults = UserDefaults(suiteName: suite) {
                    defer { defaults.removePersistentDomain(forName: suite) }
                    MainActor.assumeIsolated {
                        let store = SettingsStore(defaults: defaults)
                        let coordinator = WebToolsProxyCoordinator(store: store, port: busy, configPath: file)
                        let alert = coordinator.enableFromUI()
                        check("WebTools.Coord.portBusyAlert", alert?.title == "未开启 Web 工具本地代理")
                        check("WebTools.Coord.portBusyDisabled", !store.webToolsProxyEnabled)
                        check("WebTools.Coord.portBusyRestored",
                              (try? String(contentsOf: file, encoding: .utf8)).map {
                                  TOMLBaseURLEditor.baseURL(in: $0, sectionPath: ["services", "moonshot_search"]) == .success(upstreams.search)
                                      && TOMLBaseURLEditor.baseURL(in: $0, sectionPath: ["services", "moonshot_fetch"]) == .success(upstreams.fetch)
                              } == true)
                    }
                }
            }
            occupant.stop()
        }
    }
}
