import Foundation

/// 语音输入的音频约定与纯函数：WAV 封装、提示音合成（ADR-0024）。
public enum VoiceAudio {
    public static let sampleRate: Double = 16000
    public static let channels: UInt16 = 1
    public static let bitsPerSample: UInt16 = 16
    /// 单次录音上限（DeepSeek ASR 硬约束）。
    public static let maxDurationSeconds: Double = 120
    /// 上传体积上限（DeepSeek ASR 硬约束）。
    public static let maxUploadBytes = 8 * 1024 * 1024

    /// 把 16 kHz 单声道 16 位小端 PCM 封装成 WAV；尾部不足一个采样的字节丢弃。
    public static func wavData(pcm: Data, sampleRate: Int = Int(sampleRate)) -> Data {
        let alignedCount = pcm.count - (pcm.count % 2)
        let payload = alignedCount == pcm.count ? pcm : pcm.prefix(alignedCount)
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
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

    /// 一段由若干音符拼成的正弦短音（带首尾淡入淡出，避免爆音），封装成 16 kHz 单声道 WAV。
    public static func toneWAV(notes: [(frequency: Double, milliseconds: Int)]) -> Data {
        let rate = Int(sampleRate)
        var samples: [Int16] = []
        for note in notes {
            let count = max(1, rate * note.milliseconds / 1000)
            let fade = min(count / 6, rate / 200)
            for i in 0..<count {
                let t = Double(i) / Double(rate)
                // 三角波比正弦听感更清晰、合成代码更短。
                let phase = (t * note.frequency).truncatingRemainder(dividingBy: 1.0)
                let triangle = 4.0 * abs(phase - 0.5) - 1.0
                var envelope = 0.3
                if fade > 0 {
                    if i < fade {
                        envelope *= Double(i) / Double(fade)
                    } else if i >= count - fade {
                        envelope *= Double(count - i) / Double(fade)
                    }
                }
                let value = max(-1.0, min(1.0, triangle * envelope))
                samples.append(Int16(value * Double(Int16.max)))
            }
        }
        var pcm = Data(capacity: samples.count * 2)
        for sample in samples {
            appendUInt16(UInt16(bitPattern: sample), to: &pcm)
        }
        return wavData(pcm: pcm)
    }

    /// 开始提示音：确认进入录音时播放。
    public static func startToneWAV() -> Data {
        toneWAV(notes: [(frequency: 880, milliseconds: 70), (frequency: 1320, milliseconds: 70)])
    }

    /// 结束提示音：松开结束录音时播放。
    public static func endToneWAV() -> Data {
        toneWAV(notes: [(frequency: 1320, milliseconds: 60), (frequency: 880, milliseconds: 80)])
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
