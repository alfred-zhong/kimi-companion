import Foundation

/// 生产 `BalanceSource`：持有 config 读取 + HTTP 客户端。
///
/// 内部对**每个已启用 provider 独立跑一遍**：凭据来源判定 → 凭据检查 → fetch。
/// 一个 provider 的失败绝不短路另一个，产出恒为「已启用项每个都有键」的完整事实。
/// 停用项完全不参与：不查凭据、不发请求（ADR-0020）。
public struct LiveBalanceSource: BalanceSource {
    public let config: KimiConfigSource
    public let http: HTTPClient
    /// 开启 CommandCode 本地代理时指向**代理上游**（ADR-0021）；nil / 空 → 直接用 config 的 `base_url`。
    public let commandCodeUpstreamOverride: @Sendable () -> String?

    public init(
        config: KimiConfigSource = KimiConfigSource(),
        http: HTTPClient = URLSessionHTTPClient(),
        commandCodeUpstreamOverride: @escaping @Sendable () -> String? = { nil }
    ) {
        self.config = config
        self.http = http
        self.commandCodeUpstreamOverride = commandCodeUpstreamOverride
    }

    public func capture(now: Date, enabledProviders: [ProviderID]) async -> BalanceCapture {
        // 顺序固定回 `supported` 相对顺序，便于断言与日志阅读；集合本身由偏好开关决定。
        let enabled = ProviderID.supported.filter { enabledProviders.contains($0) }
        switch config.load() {
        case .unreadable(let reason):
            return .allFailed(.configUnreadable(reason), providers: enabled, now: now)
        case .malformed:
            return .allFailed(.configUnreadable("config.toml 解析失败"), providers: enabled, now: now)
        case .loaded(let rawConfig):
            let cfg: KimiConfig
            if let override = commandCodeUpstreamOverride()?.trimmingCharacters(in: .whitespacesAndNewlines),
               !override.isEmpty {
                cfg = rawConfig.replacingProviderBaseURL(override, forProvider: ProviderID.commandCode.configSectionName)
            } else {
                cfg = rawConfig
            }
            // 全部停用：config 仍然读（`default_model` / `?kimi` 需要），但一条 provider 请求都不发。
            guard !enabled.isEmpty else {
                return BalanceCapture(
                    perProvider: [:],
                    configMissing: false,
                    defaultModel: cfg.defaultModel,
                    capturedAt: now
                )
            }
            let creds = TomlCredentialSource(config: cfg)
            // 已启用项并发抓：单个 provider 的失败仍被 `captureOne` 收敛成 `ProviderCapture(failure:)`，
            // 互不影响；并发只是让「最慢的一个」不再把其余请求串行拖长（moonshot 的 TLS 握手实测最慢）。
            let perProvider = await withTaskGroup(of: (ProviderID, ProviderCapture).self) { group in
                for pid in enabled {
                    group.addTask {
                        (pid, await captureOne(pid, cfg: cfg, creds: creds))
                    }
                }
                var merged: [ProviderID: ProviderCapture] = [:]
                for await (pid, capture) in group {
                    merged[pid] = capture
                }
                return merged
            }
            return BalanceCapture(
                perProvider: perProvider,
                configMissing: false,
                defaultModel: cfg.defaultModel,
                capturedAt: now
            )
        }
    }

    /// 单个 provider 的采集：凭据来源判定 → 凭据检查 → fetch。
    ///
    /// `capture` 只对 `ProviderID.supported` 调用；`internal` 供 `SelfCheck` 直接覆盖单个 provider。
    func captureOne(_ pid: ProviderID, cfg: KimiConfig, creds: any CredentialSource) async -> ProviderCapture {
        guard let provider = BalanceRegistry.provider(for: pid, config: cfg) else {
            return ProviderCapture(failure: .providerMissing)
        }
        // 凭据来源分两类（穷尽 switch：新增 provider 必须在这里做一次决定）：
        // - `Kimi` 读 kimi-code 的内置工具服务段，没有 provider 段可查（ADR-0008）；
        // - 其余读自己的 `[providers.<段名>]`。
        switch pid {
        case .kimi:
            if let failure = KimiProvider.credentialPreflight(cfg) {
                return ProviderCapture(failure: failure)
            }
        case .deepseek, .opencodeGo, .commandCode:
            guard let entry = cfg.provider(pid.configSectionName) else {
                return ProviderCapture(failure: .providerMissing)
            }
            // 段用 api_key_env 且没有内联 key → 凭据不可解析。刻意不调用 getenv（产品取舍）。
            if entry.apiKey == nil, entry.usesAPIKeyEnv {
                return ProviderCapture(failure: .credentialEnv)
            }
        case .unknown:
            // `.unknown` 不在 `ProviderID.supported` 里，走不到；保留分支只为穷尽。
            return ProviderCapture(failure: .providerMissing)
        }
        guard provider.hasCredential(creds: creds) else {
            return ProviderCapture(failure: .credentialEmpty)
        }
        do {
            return ProviderCapture(result: try await provider.fetch(creds: creds, http: http))
        } catch {
            return ProviderCapture(failure: .fetch(Self.humanReadable(error)))
        }
    }

    /// 把 `HTTPError` 映射到中文状态文案；`URLError` 的常见网络错误也给出中文短句，
    /// 其余缺省回退 `error.localizedDescription`。
    public static func humanReadable(_ error: Error) -> String {
        if let http = error as? HTTPError {
            switch http {
            case .timeout: return "请求超时 (10 秒)"
            case .unauthorized(let status): return "鉴权失败 (\(status))"
            case .rateLimited: return "请求过快 (429)"
            case .server(let status): return "服务异常 (\(status))"
            case .invalidResponse: return "响应解析失败"
            case .missingCredential: return "凭据缺失"
            }
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut: return "请求超时 (10 秒)"
            case .notConnectedToInternet: return "网络未连接"
            case .cannotFindHost, .dnsLookupFailed: return "无法解析服务器地址"
            case .cannotConnectToHost: return "无法连接服务器"
            case .networkConnectionLost: return "网络连接中断"
            case .secureConnectionFailed, .serverCertificateHasBadDate,
                 .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
                 .serverCertificateNotYetValid:
                return "TLS 证书校验失败"
            case .cancelled: return "请求已取消"
            default: break
            }
        }
        return error.localizedDescription
    }
}

/// 生产 `DailyUsageSource`：持有 `WireLogReader` + `DailyUsageAggregator`。
public struct LiveDailyUsageSource: DailyUsageSource {
    public let reader: WireLogReader
    public let aggregator: DailyUsageAggregator

    public init(reader: WireLogReader, aggregator: DailyUsageAggregator = DailyUsageAggregator()) {
        self.reader = reader
        self.aggregator = aggregator
    }

    public func capture(now: Date) async -> (DailyUsageSnapshot?, SnapshotError?) {
        var isDirectory: ObjCBool = false
        let root = reader.sessionsRoot
        guard FileManager.default.fileExists(atPath: root, isDirectory: &isDirectory), isDirectory.boolValue else {
            return (nil, .scanError("未找到 session 目录：\(root)"))
        }
        guard FileManager.default.isReadableFile(atPath: root) else {
            return (nil, .scanError("无法读取 session 目录：\(root)"))
        }
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let todayStartMs = reader.todayStartMs(now: now)
        let snapshot = reader.withEvents(now: now) { events in
            aggregator.aggregate(events: events, nowMs: nowMs, todayStartMs: todayStartMs)
        }
        return (snapshot, nil)
    }
}
