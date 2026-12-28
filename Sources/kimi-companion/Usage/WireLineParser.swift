import Foundation

/// `wire.jsonl` 单行解析：认 `usage.record`（token）、`step.begin`（请求次数）与
/// `step.end`（性能观测）三种行。
///
/// 一次模型调用在 wire 里留三条行（形状如下，`step.begin` 在发起前，
/// `usage.record` 与 `step.end` 在返回后）：
/// ```json
/// {"type":"context.append_loop_event","agentId":"main",
///  "event":{"type":"step.begin","uuid":"1f6250fd-…","turnId":"0","step":1},"time":1794549319126}
/// {"type":"usage.record","agentId":"main","model":"OpenCode Go/deepseek-v4.1-flash",
///  "usage":{"inputOther":18938,"output":187,"inputCacheRead":145024,"inputCacheCreation":0},
///  "usageScope":"turn","time":1794549322442}
/// {"type":"context.append_loop_event","agentId":"main",
///  "event":{"type":"step.end","uuid":"…","turnId":"0","step":1,"finishReason":"tool_use",
///           "usage":{"inputOther":18938,"output":187,"inputCacheRead":145024,"inputCacheCreation":0},
///           "llmFirstTokenLatencyMs":2918,"llmServerDecodeMs":1176},"time":1794549322442}
/// ```
/// 五条实测结论：
/// 1. `time` 是 **epoch 毫秒**；文件里没有任何 ISO 时间字段（`usage.record` 上尤其没有）。
/// 2. `usage.record` 是**单次 LLM 调用的增量**，不是累计快照
///    （同一 session 的 `output` 序列实测非单调：187 → 165 → 170 → 1654 → …）。
///    因此直接按其字段求和，**不做差分**。
/// 3. 请求次数取 `context.append_loop_event` 里 `event.type == "step.begin"` 的行，**不取** `llm.request`。
///    实测（2026-11-13，本机 67 个 wire 文件）Kimi Code **桌面版**根本不写 `llm.request`
///    （当日 0 条 `llm.request` / 498 条 `usage.record`），只有 CLI 写；`step.begin` 两种客户端都写，
///    是唯一客户端无关的「发起了一次模型调用」标记。同一时间窗内两种信号并存时 `step.begin` 不重复计。
/// 4. `step.begin` 在**发起前**落盘（`time` = 发起时刻），`usage.record` 在**返回后**落盘（`time` = 返回时刻）。
///    两者**不是一一对应**：被打断（`turn.cancel` / `prompt.aborted`）的尝试只有 `step.begin`。
///    因此 `step.begin` 行数 ≥ `usage.record` 行数（实测某桌面 session 133 : 123）。
///    同一 step 内的重试（`turn.step.retrying`）不新开 `step.begin`，这部分尝试不计入。
/// 5. 不读 `model` / `modelAlias` / `provider`：用量与请求数都已合并统计、不归属到 provider（ADR-0006），
///    parser 不解析任何归属字段。
/// 6. `step.end` 里的 `usage` 与 `usage.record` 是同一次调用的重复记录：只取
///    `llmServerDecodeMs` / `llmFirstTokenLatencyMs` / `finishReason` 与 `usage.output`
///    参与速度计算，token 与请求次数一律记 0，**绝不**并入 `TokenStats`（否则双计）。
public struct WireLineParser: Sendable {
    public init() {}

    /// 解析单行。返回 `nil` 表示不计入统计。
    /// - Parameters:
    ///   - line: 原始一行（不含换行符）
    ///   - relPath: 相对 sessions 根目录的 POSIX 路径，用作去重键的 file 段
    ///   - lineOffset: 该行在文件中的起始字节偏移，用作去重键的稳定序号
    public func parse(line: String, relPath: String, lineOffset: UInt64) -> UsageEvent? {
        // 行预过滤：必须含三种行标识之一（一行可达 21 KB，先做零解析的拒否）。
        // `context.append_loop_event` 的其它事件（content.part / tool.call）会通过这一关，
        // 但被下面的 `type` 判定挡掉。
        guard Self.mayContainUsageEvent(line) else { return nil }
        guard let data = line.data(using: .utf8) else { return nil }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        guard let tsMs = int64Value(json["time"]) else { return nil }

        switch json["type"] as? String {
        case "usage.record":
            let usage = json["usage"] as? [String: Any] ?? [:]
            return UsageEvent(
                tsMs: tsMs,
                inputOther: intValue(usage["inputOther"]),
                output: intValue(usage["output"]),
                cacheRead: intValue(usage["inputCacheRead"]),
                cacheCreation: intValue(usage["inputCacheCreation"]),
                requestCount: 0,
                dedupeKey: "\(relPath):\(lineOffset)"
            )
        case "context.append_loop_event":
            guard let event = json["event"] as? [String: Any],
                  let eventType = event["type"] as? String else { return nil }
            switch eventType {
            case "step.begin":
                // 一次实际发起的调用：只贡献请求计数，token 全 0。
                return UsageEvent(
                    tsMs: tsMs,
                    inputOther: 0,
                    output: 0,
                    cacheRead: 0,
                    cacheCreation: 0,
                    requestCount: 1,
                    dedupeKey: "\(relPath):\(lineOffset)"
                )
            case "step.end":
                // 性能观测：token / 请求次数都记 0，只把本次调用的输出量与耗时带出去。
                let usage = event["usage"] as? [String: Any]
                let decodeMs = optionalInt(event["llmServerDecodeMs"])
                let firstTokenMs = optionalInt(event["llmFirstTokenLatencyMs"])
                guard usage != nil || decodeMs != nil || firstTokenMs != nil else { return nil }
                return UsageEvent(
                    tsMs: tsMs,
                    inputOther: 0,
                    output: 0,
                    cacheRead: 0,
                    cacheCreation: 0,
                    requestCount: 0,
                    performance: StepPerformance(
                        outputTokens: intValue(usage?["output"]),
                        decodeMs: decodeMs ?? 0,
                        firstTokenMs: firstTokenMs,
                        finishReason: event["finishReason"] as? String
                    ),
                    dedupeKey: "\(relPath):\(lineOffset)"
                )
            default:
                // 同一行族的 content.part / tool.call 等一律不计。
                return nil
            }
        default:
            return nil
        }
    }

    /// 行预过滤（零解析）：是否含 `usage.record` / `step.begin` / `step.end` 三种标识之一。
    /// `WireLineParser.parse` 与 `DailyHistoryScanner` 共用这一份判据，避免两处清单漂移。
    public static func mayContainUsageEvent(_ line: String) -> Bool {
        line.contains("\"usage.record\"")
            || line.contains("\"step.begin\"")
            || line.contains("\"step.end\"")
    }

    public static func mayContainUsageEvent(_ line: Data) -> Bool {
        line.range(of: usageRecordMarker) != nil
            || line.range(of: stepBeginMarker) != nil
            || line.range(of: stepEndMarker) != nil
    }

    private static let usageRecordMarker = Data("\"usage.record\"".utf8)
    private static let stepBeginMarker = Data("\"step.begin\"".utf8)
    private static let stepEndMarker = Data("\"step.end\"".utf8)

    private func intValue(_ v: Any?) -> Int {
        if let n = v as? NSNumber { return n.intValue }
        if let s = v as? String, let i = Int(s) { return i }
        return 0
    }

    private func int64Value(_ v: Any?) -> Int64? {
        if let n = v as? NSNumber { return n.int64Value }
        if let s = v as? String, let i = Int64(s) { return i }
        return nil
    }

    private func optionalInt(_ v: Any?) -> Int? {
        if let n = v as? NSNumber { return n.intValue }
        if let s = v as? String, let i = Int(s) { return i }
        return nil
    }
}

public struct UsageEvent: Sendable, Equatable {
    public let tsMs: Int64
    public let inputOther: Int
    public let output: Int
    public let cacheRead: Int
    public let cacheCreation: Int
    /// `1` = 一条 `step.begin`（发起一次调用）；`0` = 不是发起事件。
    public let requestCount: Int
    /// `step.end` 才有的性能观测；`usage.record` / `step.begin` 为 nil。
    public let performance: StepPerformance?
    public let dedupeKey: String

    public init(
        tsMs: Int64,
        inputOther: Int,
        output: Int,
        cacheRead: Int,
        cacheCreation: Int,
        requestCount: Int = 0,
        performance: StepPerformance? = nil,
        dedupeKey: String
    ) {
        self.tsMs = tsMs
        self.inputOther = inputOther
        self.output = output
        self.cacheRead = cacheRead
        self.cacheCreation = cacheCreation
        self.requestCount = requestCount
        self.performance = performance
        self.dedupeKey = dedupeKey
    }

    public var stats: TokenStats {
        TokenStats(
            inputTokens: inputOther,
            outputTokens: output,
            cacheCreationTokens: cacheCreation,
            cacheReadTokens: cacheRead,
            requestCount: requestCount
        )
    }
}
