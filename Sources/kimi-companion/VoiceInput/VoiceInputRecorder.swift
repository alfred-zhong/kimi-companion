import AVFoundation
import CoreAudio
import Foundation

enum VoiceRecorderError: Error {
    case noInput
    case converterUnavailable
}

/// 麦克风录音器：每轮按系统默认输入设备新建 `AVAudioEngine` 采集 → 转成 16 kHz 单声道 16 位 PCM（只在内存）→ 封 WAV。
/// 不指定输入设备；录音期间系统默认输入设备变化时自动切到新的默认设备继续采集。
final class VoiceInputRecorder: VoiceAudioRecording, @unchecked Sendable {
    private let lock = NSLock()
    private var pcm = Data()
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var captureToken = 0
    private var engine: AVAudioEngine?
    private var configObserver: NSObjectProtocol?
    private var activeInputFormat: AVAudioFormat?
    private var running = false
    private var deviceListener: AudioObjectPropertyListenerBlock?

    init() {
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleDefaultInputDeviceChanged()
        }
        deviceListener = listener
        var address = Self.defaultInputAddress()
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main,
            listener
        )
    }

    deinit {
        guard let deviceListener else { return }
        var address = Self.defaultInputAddress()
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main,
            deviceListener
        )
    }

    private static func defaultInputAddress() -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    func start() throws {
        cancel()
        lock.withLock { pcm = Data() }
        try beginCapture()
        running = true
    }

    func stop() -> Data? {
        guard running else { return nil }
        running = false
        teardownEngine()
        let snapshot: Data = lock.withLock {
            let data = pcm
            pcm = Data()
            return data
        }
        guard !snapshot.isEmpty else { return nil }
        return VoiceAudio.wavData(pcm: snapshot)
    }

    func cancel() {
        running = false
        teardownEngine()
        lock.withLock {
            pcm = Data()
        }
    }

    private func beginCapture() throws {
        let engine = AVAudioEngine()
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
        let token = lock.withLock { () -> Int in
            captureToken += 1
            self.converter = converter
            self.targetFormat = target
            return captureToken
        }
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            self?.append(buffer, token: token)
        }
        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self, weak engine] _ in
            guard let self, let engine else { return }
            self.handleEngineConfigurationChange(engine: engine)
        }
        self.configObserver = observer
        self.activeInputFormat = inputFormat
        engine.prepare()
        do {
            try engine.start()
        } catch {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
            activeInputFormat = nil
            input.removeTap(onBus: 0)
            lock.withLock {
                if captureToken == token {
                    captureToken += 1
                    self.converter = nil
                    targetFormat = nil
                }
            }
            throw error
        }
        self.engine = engine
    }

    private func teardownEngine() {
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        activeInputFormat = nil
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            self.engine = nil
        }
        lock.withLock {
            captureToken += 1
            converter = nil
            targetFormat = nil
        }
    }

    private func handleDefaultInputDeviceChanged() {
        restartCapture()
    }

    /// 引擎因输入设备变化（如蓝牙 A2DP / HFP 切换）被系统停掉或换格式时，用当前默认输入设备重建采集。
    private func handleEngineConfigurationChange(engine: AVAudioEngine) {
        guard running, self.engine === engine else { return }
        if engine.isRunning, let activeInputFormat {
            let current = engine.inputNode.outputFormat(forBus: 0)
            if current.sampleRate == activeInputFormat.sampleRate,
               current.channelCount == activeInputFormat.channelCount {
                return
            }
        }
        restartCapture()
    }

    private func restartCapture() {
        guard running else { return }
        teardownEngine()
        do {
            try beginCapture()
        } catch {
            // 新默认输入设备暂不可用（如蓝牙耳机正在切换模式）：保留已录内容，本轮按已有数据结束。
        }
    }

    private func append(_ buffer: AVAudioPCMBuffer, token: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard token == captureToken, let converter, let targetFormat else { return }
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
