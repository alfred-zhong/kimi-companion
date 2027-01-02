import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation

enum VoiceRecorderError: Error {
    case noInput
    case converterUnavailable
    case startFailed
}

/// 输入设备候选：用于按系统默认输入自动选择麦克风。
struct VoiceInputDeviceCandidate: Equatable {
    enum Transport: Equatable {
        case builtIn
        case bluetooth
        case other
    }

    let id: AudioDeviceID
    let transport: Transport
    let hasInput: Bool
}

/// 输入设备选择规则：默认输入非蓝牙时跟随系统默认；默认输入是蓝牙耳机时改用内置麦克风，
/// 避免把耳机从 A2DP 切到 HFP 通话模式（系统音量 HUD、单声道、提示音走低音量）。
enum VoiceInputDeviceSelection {
    static func preferred(defaultID: AudioDeviceID?, devices: [VoiceInputDeviceCandidate]) -> AudioDeviceID? {
        guard let defaultID,
              let fallback = devices.first(where: { $0.id == defaultID && $0.hasInput }) else { return nil }
        guard fallback.transport == .bluetooth else { return fallback.id }
        if let builtIn = devices.first(where: { $0.hasInput && $0.transport == .builtIn }) {
            return builtIn.id
        }
        return fallback.id
    }
}

/// 麦克风录音器：每轮按系统默认输入设备选择录音设备，并用只开输入的 HAL 音频单元采集 →
/// 转成 16 kHz 单声道 16 位 PCM（只在内存）→ 封 WAV。
/// 默认输入是蓝牙耳机时改用内置麦克风，输出设备不受影响；录音期间输入设备变化时自动重建采集。
final class VoiceInputRecorder: VoiceAudioRecording, @unchecked Sendable {
    private final class CaptureContext {
        let token: Int
        let inputFormat: AVAudioFormat
        let converter: AVAudioConverter
        let targetFormat: AVAudioFormat
        weak var recorder: VoiceInputRecorder?

        init(token: Int, inputFormat: AVAudioFormat, converter: AVAudioConverter,
             targetFormat: AVAudioFormat, recorder: VoiceInputRecorder) {
            self.token = token
            self.inputFormat = inputFormat
            self.converter = converter
            self.targetFormat = targetFormat
            self.recorder = recorder
        }
    }

    /// 所有控制操作（启动 / 停止 / 取消 / 设备变化重建）串行化在这一条队列上；
    /// 渲染回调在 CoreAudio 线程只经 `lock` 访问共享状态。
    private let controlQueue = DispatchQueue(label: "kimi-companion.voice-input.recorder")
    private let lock = NSLock()
    private var pcm = Data()
    private var captureToken = 0
    private var activeUnit: AudioUnit?
    private var activeContext: CaptureContext?
    private var activeDeviceID: AudioDeviceID?
    private var running = false
    private var defaultInputListener: AudioObjectPropertyListenerBlock?
    private var devicesListener: AudioObjectPropertyListenerBlock?

    init() {}

    deinit {
        removeHardwareListeners()
    }

    /// 系统输入设备监听只在录音期间装；没有实际录音时系统设备变化不唤醒本进程。
    private func installHardwareListeners() {
        guard defaultInputListener == nil, devicesListener == nil else { return }
        let handler: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleHardwareChanged()
        }
        defaultInputListener = handler
        devicesListener = handler
        var inputAddress = Self.defaultInputAddress()
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &inputAddress,
            controlQueue,
            handler
        )
        var devicesAddress = Self.devicesAddress()
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &devicesAddress,
            controlQueue,
            handler
        )
    }

    private func removeHardwareListeners() {
        if let listener = defaultInputListener {
            var address = Self.defaultInputAddress()
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                controlQueue,
                listener
            )
            defaultInputListener = nil
        }
        if let listener = devicesListener {
            var address = Self.devicesAddress()
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                controlQueue,
                listener
            )
            devicesListener = nil
        }
    }

    private static func defaultInputAddress() -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func devicesAddress() -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    func start(completion: @escaping (Result<Void, Error>) -> Void) {
        controlQueue.async {
            let result: Result<Void, Error>
            do {
                try self.startLocked()
                result = .success(())
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    private func startLocked() throws {
        cancelLocked()
        installHardwareListeners()
        lock.withLock { pcm = Data() }
        do {
            try beginCapture()
        } catch {
            removeHardwareListeners()
            throw error
        }
        running = true
    }

    func stop(completion: @escaping (Data?) -> Void) {
        controlQueue.async {
            let wav = self.stopLocked()
            DispatchQueue.main.async { completion(wav) }
        }
    }

    private func stopLocked() -> Data? {
        guard running else {
            removeHardwareListeners()
            return nil
        }
        running = false
        teardownUnit()
        removeHardwareListeners()
        let snapshot: Data = lock.withLock {
            let data = pcm
            pcm = Data()
            return data
        }
        guard !snapshot.isEmpty else { return nil }
        return VoiceAudio.wavData(pcm: snapshot)
    }

    func cancel() {
        controlQueue.async { self.cancelLocked() }
    }

    private func cancelLocked() {
        running = false
        teardownUnit()
        removeHardwareListeners()
        lock.withLock {
            pcm = Data()
        }
    }

    private func beginCapture() throws {
        let deviceID = try Self.selectedInputDeviceID()
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &description) else {
            throw VoiceRecorderError.noInput
        }
        var createdUnit: AudioUnit?
        guard AudioComponentInstanceNew(component, &createdUnit) == noErr, let unit = createdUnit else {
            throw VoiceRecorderError.noInput
        }
        func dispose(_ error: VoiceRecorderError) -> VoiceRecorderError {
            AudioComponentInstanceDispose(unit)
            return error
        }

        var enableInput: UInt32 = 1
        var disableOutput: UInt32 = 0
        guard AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1,
            &enableInput, UInt32(MemoryLayout<UInt32>.size)
        ) == noErr else {
            throw dispose(.noInput)
        }
        guard AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0,
            &disableOutput, UInt32(MemoryLayout<UInt32>.size)
        ) == noErr else {
            throw dispose(.noInput)
        }
        var device = deviceID
        guard AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
            &device, UInt32(MemoryLayout<AudioDeviceID>.size)
        ) == noErr else {
            throw dispose(.noInput)
        }

        var nativeFormat = AudioStreamBasicDescription()
        var nativeSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioUnitGetProperty(
            unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1,
            &nativeFormat, &nativeSize
        ) == noErr,
            nativeFormat.mSampleRate > 0, nativeFormat.mChannelsPerFrame > 0,
            let inputFormat = AVAudioFormat(streamDescription: &nativeFormat) else {
            throw dispose(.noInput)
        }
        guard AudioUnitSetProperty(
            unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
            &nativeFormat, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        ) == noErr else {
            throw dispose(.noInput)
        }
        guard let target = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: VoiceAudio.sampleRate,
            channels: 1,
            interleaved: true
        ), let converter = AVAudioConverter(from: inputFormat, to: target) else {
            throw dispose(.converterUnavailable)
        }

        let token = lock.withLock { () -> Int in
            captureToken += 1
            return captureToken
        }
        let context = CaptureContext(
            token: token,
            inputFormat: inputFormat,
            converter: converter,
            targetFormat: target,
            recorder: self
        )
        var callback = AURenderCallbackStruct(
            inputProc: Self.inputCallback,
            inputProcRefCon: Unmanaged.passUnretained(context).toOpaque()
        )
        guard AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
            &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        ) == noErr else {
            throw dispose(.noInput)
        }
        guard AudioUnitInitialize(unit) == noErr else {
            throw dispose(.startFailed)
        }
        lock.withLock {
            activeUnit = unit
            activeContext = context
            activeDeviceID = deviceID
        }
        guard AudioOutputUnitStart(unit) == noErr else {
            lock.withLock {
                activeUnit = nil
                activeContext = nil
                activeDeviceID = nil
            }
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            throw VoiceRecorderError.startFailed
        }
    }

    private func teardownUnit() {
        let unit: AudioUnit?
        let context: CaptureContext?
        lock.lock()
        unit = activeUnit
        context = activeContext
        activeUnit = nil
        activeContext = nil
        activeDeviceID = nil
        captureToken += 1
        lock.unlock()
        if let unit {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
        }
        _ = context
    }

    private func handleHardwareChanged() {
        guard running else { return }
        guard let preferred = try? Self.selectedInputDeviceID(), preferred != activeDeviceID else { return }
        restartCapture()
    }

    private func restartCapture() {
        guard running else { return }
        teardownUnit()
        do {
            try beginCapture()
        } catch {
            // 新输入设备暂不可用：保留已录内容，本轮按已有数据结束。
        }
    }

    private static let inputCallback: AURenderCallback = { refCon, _, timeStamp, bus, frames, _ in
        let context = Unmanaged<CaptureContext>.fromOpaque(refCon).takeUnretainedValue()
        context.recorder?.handleInput(context, timestamp: timeStamp, bus: bus, frames: frames)
        return noErr
    }

    private func handleInput(
        _ context: CaptureContext,
        timestamp: UnsafePointer<AudioTimeStamp>,
        bus: UInt32,
        frames: AVAudioFrameCount
    ) {
        lock.lock()
        defer { lock.unlock() }
        guard context === activeContext, let unit = activeUnit else { return }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: context.inputFormat, frameCapacity: frames) else { return }
        buffer.frameLength = frames
        let status = AudioUnitRender(unit, nil, timestamp, bus, frames, buffer.mutableAudioBufferList)
        guard status == noErr else { return }
        buffer.frameLength = frames
        appendLocked(buffer, context: context)
    }

    private func appendLocked(_ buffer: AVAudioPCMBuffer, context: CaptureContext) {
        guard context.token == captureToken else { return }
        let ratio = context.targetFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard capacity > 0,
              let output = AVAudioPCMBuffer(pcmFormat: context.targetFormat, frameCapacity: capacity) else {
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
        let status = context.converter.convert(to: output, error: &conversionError, withInputFrom: inputBlock)
        guard conversionError == nil, status != .error, output.frameLength > 0,
              let channel = output.int16ChannelData?[0] else { return }
        let maxBytes = Int(VoiceAudio.maxDurationSeconds * VoiceAudio.sampleRate) * 2
        let remaining = maxBytes - pcm.count
        guard remaining > 0 else { return }
        let byteCount = min(Int(output.frameLength) * 2, remaining)
        pcm.append(UnsafeRawPointer(channel).assumingMemoryBound(to: UInt8.self), count: byteCount)
    }

    private static func selectedInputDeviceID() throws -> AudioDeviceID {
        let defaultID = defaultInputDeviceID()
        let devices = inputDeviceCandidates()
        guard let selected = VoiceInputDeviceSelection.preferred(defaultID: defaultID, devices: devices) else {
            throw VoiceRecorderError.noInput
        }
        return selected
    }

    private static func defaultInputDeviceID() -> AudioDeviceID? {
        var address = defaultInputAddress()
        var deviceID: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID
        ) == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    private static func inputDeviceCandidates() -> [VoiceInputDeviceCandidate] {
        var address = devicesAddress()
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size
        ) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids
        ) == noErr else { return [] }
        return ids.map { id in
            VoiceInputDeviceCandidate(
                id: id,
                transport: transport(for: id),
                hasInput: hasInput(id)
            )
        }
    }

    private static func transport(for deviceID: AudioDeviceID) -> VoiceInputDeviceCandidate.Transport {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transport) == noErr else {
            return .other
        }
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn:
            return .builtIn
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return .bluetooth
        default:
            return .other
        }
    }

    private static func hasInput(_ deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr else { return false }
        return size > 0
    }
}
