import Foundation

/// 语音输入的音频约定与纯函数：WAV 封装、内嵌提示音（ADR-0024）。
public enum VoiceAudio {
    public static let sampleRate: Double = 16000
    public static let channels: UInt16 = 1
    public static let bitsPerSample: UInt16 = 16
    /// 单次录音上限（DeepSeek ASR 硬约束）。
    public static let maxDurationSeconds: Double = 120
    /// 上传体积上限（DeepSeek ASR 硬约束）。
    public static let maxUploadBytes = 8 * 1024 * 1024

    /// 把 16 kHz 单声道 16 位小端 PCM 封装成 WAV；尾部不足一个采样的字节丢弃。
    public static func wavData(pcm: Data) -> Data {
        let alignedCount = pcm.count - (pcm.count % 2)
        let payload = alignedCount == pcm.count ? pcm : pcm.prefix(alignedCount)
        let sampleRate = Int(Self.sampleRate)
        let blockAlign = channels * (bitsPerSample / 8)
        let byteRate = UInt32(sampleRate) * UInt32(blockAlign)

        var data = Data(capacity: 44 + payload.count)
        appendASCII("RIFF", to: &data)
        appendUInt32(UInt32(36 + payload.count), to: &data)
        appendASCII("WAVE", to: &data)
        appendASCII("fmt ", to: &data)
        appendUInt32(16, to: &data)
        appendUInt16(1, to: &data) // PCM
        appendUInt16(channels, to: &data)
        appendUInt32(UInt32(sampleRate), to: &data)
        appendUInt32(byteRate, to: &data)
        appendUInt16(blockAlign, to: &data)
        appendUInt16(bitsPerSample, to: &data)
        appendASCII("data", to: &data)
        appendUInt32(UInt32(payload.count), to: &data)
        data.append(payload)
        return data
    }

    /// 开始提示音：确认进入录音时播放（闪电说同款音色）。
    public static func startToneWAV() -> Data {
        VoiceTones.start()
    }

    /// 结束提示音：松开结束录音时播放（闪电说同款音色）。
    public static func endToneWAV() -> Data {
        VoiceTones.end()
    }

    /// 开始提示音时长（秒）：确认录音时先外放开始音，播完再静音输出。
    public static let startToneDuration: TimeInterval = wavDuration(startToneWAV())

    /// 解析本 app 封装的 WAV（44 字节头）时长。
    static func wavDuration(_ data: Data) -> TimeInterval {
        guard data.count >= 44 else { return 0 }
        func readUInt32(_ offset: Int) -> UInt32 {
            let base = data.startIndex + offset
            return UInt32(data[base])
                | (UInt32(data[base + 1]) << 8)
                | (UInt32(data[base + 2]) << 16)
                | (UInt32(data[base + 3]) << 24)
        }
        let byteRate = readUInt32(28)
        let dataSize = readUInt32(40)
        guard byteRate > 0 else { return 0 }
        return TimeInterval(dataSize) / TimeInterval(byteRate)
    }

    private static func appendASCII(_ string: String, to data: inout Data) {
        data.append(contentsOf: string.utf8)
    }

    private static func appendUInt16(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
    }

    private static func appendUInt32(_ value: UInt32, to data: inout Data) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }
}
