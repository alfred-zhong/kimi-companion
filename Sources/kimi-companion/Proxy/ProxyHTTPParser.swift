import Foundation

struct ParsedProxyRequest {
    let method: String
    let target: String
    let headers: [ProxyHeader]
    let body: Data
}

enum ProxyHTTPParseResult {
    case incomplete(expectContinue: Bool)
    case complete(ParsedProxyRequest)
    case badRequest(status: Int, message: String)
}

/// 增量 HTTP/1.1 请求解码器：每个连接持有一份状态，分片到达时只处理尚未消费的字节。
/// 头只解析一次，Content-Length 只保留未收满的部分，chunked 按块游标推进，避免大请求体从偏移 0 反复重扫。
struct ProxyHTTPRequestDecoder {
    private static let crlf: [UInt8] = [13, 10]
    private static let headerDelimiter: [UInt8] = [13, 10, 13, 10]

    private var headerBuffer = Data()
    private var head: ProxyHTTPParser.ParsedHead?
    private var bodyBuffer = Data()
    private var bodyMode = BodyMode.none
    private var chunkedBody = Data()
    private var chunkState = ChunkState.sizeLine

    private enum BodyMode {
        case none
        case contentLength(remaining: Int)
        case chunked
    }

    private enum ChunkState {
        case sizeLine
        case data(remaining: Int)
        case trailerLine
    }

    mutating func append(_ data: Data) -> ProxyHTTPParseResult {
        if head == nil {
            return appendHeaderBytes(data)
        }
        return consumeBody(data)
    }

    private mutating func appendHeaderBytes(_ data: Data) -> ProxyHTTPParseResult {
        let oldCount = headerBuffer.count
        if !data.isEmpty { headerBuffer.append(data) }
        // 本次新增之前的尾部不可能构成完整分隔符，搜索起点最多回退分隔符长度减 1。
        let searchFrom = max(0, oldCount - Self.headerDelimiter.count + 1)
        guard let delimiter = ProxyHTTPParser.find(
            Self.headerDelimiter,
            in: headerBuffer,
            from: searchFrom
        ) else {
            if headerBuffer.count > ProxyHTTPParser.maxHeaderBytes {
                return .badRequest(status: 431, message: "请求头过大")
            }
            return .incomplete(expectContinue: false)
        }
        if delimiter.lowerBound > ProxyHTTPParser.maxHeaderBytes {
            return .badRequest(status: 431, message: "请求头过大")
        }

        let headerData = headerBuffer.subdata(in: 0..<delimiter.lowerBound)
        switch ProxyHTTPParser.parseHeaders(headerData) {
        case .badRequest(let status, let message):
            return .badRequest(status: status, message: message)
        case .success(let parsed):
            head = parsed
            let rest = headerBuffer.subdata(in: delimiter.upperBound..<headerBuffer.count)
            headerBuffer = Data()
            return startBody(rest, headers: parsed.headers, expectContinue: parsed.expectContinue)
        }
    }

    private mutating func startBody(
        _ initial: Data,
        headers: [ProxyHeader],
        expectContinue: Bool
    ) -> ProxyHTTPParseResult {
        let transferEncoding = headers
            .filter { $0.name.lowercased() == "transfer-encoding" }
            .map { $0.value.lowercased() }
            .joined(separator: ",")
        if transferEncoding.contains("chunked") {
            bodyMode = .chunked
            chunkState = .sizeLine
            return consumeBody(initial)
        }

        let contentLengths = headers
            .filter { $0.name.lowercased() == "content-length" }
            .map { $0.value.trimmingCharacters(in: .whitespaces) }
        if let first = contentLengths.first {
            if contentLengths.contains(where: { $0 != first }) {
                return .badRequest(status: 400, message: "Content-Length 不一致")
            }
            guard let length = Int(first), length >= 0 else {
                return .badRequest(status: 400, message: "Content-Length 不合法")
            }
            if length > ProxyHTTPParser.maxBodyBytes {
                return .badRequest(status: 413, message: "请求体超过 32 MiB")
            }
            bodyMode = .contentLength(remaining: length)
            return consumeBody(initial)
        }

        bodyMode = .none
        return completeRequest()
    }

    private mutating func consumeBody(_ data: Data) -> ProxyHTTPParseResult {
        if !data.isEmpty { bodyBuffer.append(data) }
        switch bodyMode {
        case .none:
            return completeRequest()
        case .contentLength(let remaining):
            if remaining == 0 { return completeRequest() }
            let take = min(remaining, bodyBuffer.count)
            if take > 0 {
                chunkedBody.append(bodyBuffer.subdata(in: 0..<take))
                bodyBuffer = bodyBuffer.subdata(in: take..<bodyBuffer.count)
            }
            let left = remaining - take
            bodyMode = .contentLength(remaining: left)
            guard left == 0 else {
                return .incomplete(expectContinue: head?.expectContinue ?? false)
            }
            return completeRequest()
        case .chunked:
            switch decodeChunkedIncrementally() {
            case .incomplete:
                return .incomplete(expectContinue: head?.expectContinue ?? false)
            case .complete:
                return completeRequest()
            case .badRequest(let status, let message):
                return .badRequest(status: status, message: message)
            }
        }
    }

    private mutating func decodeChunkedIncrementally() -> ChunkDecodeOutcome {
        while true {
            switch chunkState {
            case .sizeLine:
                guard let lineRange = ProxyHTTPParser.find(
                    Self.crlf,
                    in: bodyBuffer,
                    from: 0
                ) else {
                    return .incomplete
                }
                let lineData = bodyBuffer.subdata(in: 0..<lineRange.lowerBound)
                let line = String(data: lineData, encoding: .ascii) ?? ""
                let sizeText = line.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
                    .first
                    .map(String.init)?
                    .trimmingCharacters(in: .whitespaces) ?? ""
                guard let size = Int(sizeText, radix: 16), size >= 0 else {
                    return .badRequest(status: 400, message: "chunked 块大小不合法")
                }
                consumePrefix(lineRange.upperBound)
                if size == 0 {
                    chunkState = .trailerLine
                } else {
                    if size > ProxyHTTPParser.maxBodyBytes - chunkedBody.count {
                        return .badRequest(status: 413, message: "请求体超过 32 MiB")
                    }
                    chunkState = .data(remaining: size)
                }
            case .data(let remaining):
                guard bodyBuffer.count >= remaining + 2 else { return .incomplete }
                chunkedBody.append(bodyBuffer.subdata(in: 0..<remaining))
                consumePrefix(remaining + 2)
                chunkState = .sizeLine
            case .trailerLine:
                guard let trailerRange = ProxyHTTPParser.find(
                    Self.crlf,
                    in: bodyBuffer,
                    from: 0
                ) else {
                    return .incomplete
                }
                let empty = trailerRange.lowerBound == 0
                consumePrefix(trailerRange.upperBound)
                if empty { return .complete }
            }
        }
    }

    private mutating func consumePrefix(_ count: Int) {
        guard count > 0 else { return }
        if count >= bodyBuffer.count {
            bodyBuffer = Data()
        } else {
            bodyBuffer = bodyBuffer.subdata(in: count..<bodyBuffer.count)
        }
    }

    private enum ChunkDecodeOutcome {
        case incomplete
        case complete
        case badRequest(status: Int, message: String)
    }

    private mutating func completeRequest() -> ProxyHTTPParseResult {
        guard let head else {
            return .badRequest(status: 400, message: "缺少请求头")
        }
        let body = chunkedBody
        return .complete(ParsedProxyRequest(
            method: head.method,
            target: head.target,
            headers: head.headers,
            body: body
        ))
    }
}

enum ProxyHTTPParser {
    static let maxHeaderBytes = 128 * 1024
    static let maxBodyBytes = 33_554_432

    struct ParsedHead {
        let method: String
        let target: String
        let headers: [ProxyHeader]
        let expectContinue: Bool
    }

    enum HeaderParseResult {
        case success(ParsedHead)
        case badRequest(status: Int, message: String)
    }

    static func parseHeaders(_ headerData: Data) -> HeaderParseResult {
        let headerText = String(data: headerData, encoding: .utf8)
            ?? String(data: headerData, encoding: .isoLatin1)
        guard let headerText else {
            return .badRequest(status: 400, message: "请求头不是有效文本")
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            return .badRequest(status: 400, message: "缺少请求行")
        }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard parts.count == 3, parts[2].hasPrefix("HTTP/1.") else {
            return .badRequest(status: 400, message: "请求行格式不正确")
        }

        var headers: [ProxyHeader] = []
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else {
                return .badRequest(status: 400, message: "请求头格式不正确")
            }
            let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else {
                return .badRequest(status: 400, message: "请求头名称为空")
            }
            headers.append(ProxyHeader(name: name, value: value))
        }
        let expectContinue = headers.contains {
            $0.name.lowercased() == "expect" && $0.value.lowercased().contains("100-continue")
        }
        return .success(ParsedHead(
            method: parts[0],
            target: parts[1],
            headers: headers,
            expectContinue: expectContinue
        ))
    }

    static func find(_ needle: [UInt8], in data: Data, from start: Int = 0) -> Range<Int>? {
        let count = data.count
        guard !needle.isEmpty, start >= 0, count >= needle.count, start <= count - needle.count else {
            return nil
        }
        return data.withUnsafeBytes { raw -> Range<Int>? in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            let limit = count - needle.count
            var i = start
            while i <= limit {
                var matched = true
                var j = 0
                while j < needle.count {
                    if base[i + j] != needle[j] {
                        matched = false
                        break
                    }
                    j += 1
                }
                if matched { return i..<(i + needle.count) }
                i += 1
            }
            return nil
        }
    }
}
