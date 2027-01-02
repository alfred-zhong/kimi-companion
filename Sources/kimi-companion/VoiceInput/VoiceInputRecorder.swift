import AVFoundation
import Foundation

enum VoiceRecorderError: Error {
    case noInput
    case converterUnavailable
}

/// 麦克风录音器：`AVAudioEngine` 采集 → 转成 16 kHz 单声道 16 位 PCM（只在内存）→ 封 WAV。
final class VoiceInputRecorder: VoiceAudioRecording, @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var pcm = Data()
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var running = false

    func start() throws {
        cancel()
        lock.withLock { pcm = Data() }
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw VoiceRecorderError.noInput
        }
        guard let target = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: VoiceAudio.sampleRate,
            channels: 1,
            interleaved: true
        ), let converter = AVAudioConverter(from: inputFormat, to: target) else {
            throw VoiceRecorderError.converterUnavailable
        }
        lock.withLock {
            self.converter = converter
            self.targetFormat = target
        }
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            self?.append(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            lock.withLock {
                self.converter = nil
                self.targetFormat = nil
            }
            throw error
        }
        running = true
    }

    func stop() -> Data? {
        guard running else { return nil }
        running = false
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        let snapshot: Data = lock.withLock {
            let data = pcm
            pcm = Data()
            converter = nil
            targetFormat = nil
            return data
        }
        guard !snapshot.isEmpty else { return nil }
        return VoiceAudio.wavData(pcm: snapshot, sampleRate: Int(VoiceAudio.sampleRate))
    }

    func cancel() {
        if running {
            running = false
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        lock.withLock {
            pcm = Data()
            converter = nil
            targetFormat = nil
        }
    }

    private func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard let converter, let targetFormat else { return }
        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard capacity > 0, let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
            return
        }
        var supplied = false
        let inputBlock: AVAudioConverterInputBlock = { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return buffer
        }
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError, withInputFrom: inputBlock)
        guard conversionError == nil, status != .error, output.frameLength > 0,
              let channel = output.int16ChannelData?[0] else { return }
        let maxBytes = Int(VoiceAudio.maxDurationSeconds * VoiceAudio.sampleRate) * 2
        let remaining = maxBytes - pcm.count
        guard remaining > 0 else { return }
        let byteCount = min(Int(output.frameLength) * 2, remaining)
        pcm.append(UnsafeRawPointer(channel).assumingMemoryBound(to: UInt8.self), count: byteCount)
    }
}
