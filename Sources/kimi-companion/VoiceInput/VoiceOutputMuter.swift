import CoreAudio
import Foundation

/// 输出设备控制边界：生产实现走 CoreAudio HAL，自检用替身。
protocol VoiceOutputDeviceControlling: AnyObject {
    func defaultOutputDeviceID() -> AudioDeviceID?
    func deviceExists(_ deviceID: AudioDeviceID) -> Bool
    func isMuted(_ deviceID: AudioDeviceID) -> Bool?
    func setMuted(_ deviceID: AudioDeviceID, _ muted: Bool) -> Bool
    func volume(_ deviceID: AudioDeviceID) -> Float?
    func setVolume(_ deviceID: AudioDeviceID, _ volume: Float) -> Bool
    func beginObservingDefaultOutput(_ handler: @escaping () -> Void)
    func endObservingDefaultOutput()
}

/// CoreAudio HAL 薄适配器：直接读写设备属性，不经过系统音量键 / AppleScript，
/// 因此不会触发右上角的系统音量 HUD（ADR-0026）。
final class CoreAudioOutputDeviceController: VoiceOutputDeviceControlling {
    private var defaultOutputListener: AudioObjectPropertyListenerBlock?
    private var defaultOutputHandler: (() -> Void)?

    func defaultOutputDeviceID() -> AudioDeviceID? {
        var address = Self.defaultOutputAddress()
        var deviceID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID
        ) == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    func deviceExists(_ deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return false }
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &alive) == noErr else {
            return false
        }
        return alive != 0
    }

    func isMuted(_ deviceID: AudioDeviceID) -> Bool? {
        var address = Self.muteAddress()
        guard AudioObjectHasProperty(deviceID, &address) else { return nil }
        var muted: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &muted) == noErr else {
            return nil
        }
        return muted != 0
    }

    func setMuted(_ deviceID: AudioDeviceID, _ muted: Bool) -> Bool {
        var address = Self.muteAddress()
        guard Self.isSettable(deviceID, &address) else { return false }
        var value: UInt32 = muted ? 1 : 0
        return AudioObjectSetPropertyData(
            deviceID, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value
        ) == noErr
    }

    func volume(_ deviceID: AudioDeviceID) -> Float? {
        var address = Self.volumeAddress()
        guard AudioObjectHasProperty(deviceID, &address) else { return nil }
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr else {
            return nil
        }
        return value
    }

    func setVolume(_ deviceID: AudioDeviceID, _ volume: Float) -> Bool {
        var address = Self.volumeAddress()
        guard Self.isSettable(deviceID, &address) else { return false }
        var value: Float32 = volume
        return AudioObjectSetPropertyData(
            deviceID, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &value
        ) == noErr
    }

    func beginObservingDefaultOutput(_ handler: @escaping () -> Void) {
        guard defaultOutputListener == nil else { return }
        defaultOutputHandler = handler
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.defaultOutputHandler?()
        }
        defaultOutputListener = listener
        var address = Self.defaultOutputAddress()
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main, listener
        )
    }

    func endObservingDefaultOutput() {
        defaultOutputHandler = nil
        guard let listener = defaultOutputListener else { return }
        defaultOutputListener = nil
        var address = Self.defaultOutputAddress()
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main, listener
        )
    }

    private static func defaultOutputAddress() -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func muteAddress() -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func volumeAddress() -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func isSettable(_ deviceID: AudioDeviceID, _ address: inout AudioObjectPropertyAddress) -> Bool {
        guard AudioObjectHasProperty(deviceID, &address) else { return false }
        var settable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(deviceID, &address, &settable) == noErr else { return false }
        return settable.boolValue
    }
}

/// 录音期间静音系统默认输出设备，结束即恢复（ADR-0026）。
///
/// 只恢复自己改过的状态：进入前已静音 / 音量已为 0 就不动；结束后当前值仍是我们设的值才恢复，
/// 用户在录音中自己改了音量或取消静音则保留用户结果。静音期间跟随默认输出设备切换。
/// 主线程独占；由协调者在本轮录音起止时调用。
final class VoiceOutputMuter {
    enum Mode: String, Codable, Equatable {
        case mute
        case volume
    }

    /// 崩溃 / 强杀残留的恢复标记：记录被改的设备、方式与原音量。
    struct Residual: Codable, Equatable {
        var deviceID: AudioDeviceID
        var mode: Mode
        var originalVolume: Float?
    }

    static let residualDefaultsKey = "voiceOutputMuteResidual"
    private static let silentThreshold: Float = 0.0001

    private let device: VoiceOutputDeviceControlling
    private let defaults: UserDefaults
    private let residualKey: String
    private var active = false
    private var owned: Residual?

    init(
        device: VoiceOutputDeviceControlling = CoreAudioOutputDeviceController(),
        defaults: UserDefaults = .standard,
        residualKey: String = VoiceOutputMuter.residualDefaultsKey
    ) {
        self.device = device
        self.defaults = defaults
        self.residualKey = residualKey
    }

    deinit {
        endMuting()
    }

    /// 开始静音本轮录音的输出设备；已处于静音状态时忽略。
    func beginMuting() {
        guard !active else { return }
        active = true
        device.beginObservingDefaultOutput { [weak self] in self?.handleDefaultOutputChanged() }
        muteDefaultOutput()
    }

    /// 结束本轮录音：停止跟随设备变化并恢复自己改过的状态。
    func endMuting() {
        guard active else { return }
        active = false
        device.endObservingDefaultOutput()
        restoreOwned()
    }

    /// 启动时恢复上次崩溃 / 强杀遗留的静音；当前值已被用户改过或设备已不存在就只清标记。
    func recoverResidual() {
        guard let residual = loadResidual() else { return }
        if case .done = restore(residual) {
            clearResidual()
        }
    }

    private func handleDefaultOutputChanged() {
        guard active else { return }
        restoreOwned()
        muteDefaultOutput()
    }

    private func muteDefaultOutput() {
        guard let deviceID = device.defaultOutputDeviceID() else { return }
        if let muted = device.isMuted(deviceID) {
            if muted { return }
            if device.setMuted(deviceID, true) {
                markOwned(Residual(deviceID: deviceID, mode: .mute, originalVolume: nil))
                return
            }
        }
        if let volume = device.volume(deviceID) {
            if volume <= Self.silentThreshold { return }
            if device.setVolume(deviceID, 0) {
                markOwned(Residual(deviceID: deviceID, mode: .volume, originalVolume: volume))
            }
        }
    }

    private enum RestoreOutcome {
        case done
        case failed
    }

    private func restoreOwned() {
        guard let residual = owned else { return }
        owned = nil
        if case .done = restore(residual) {
            clearResidual()
        }
    }

    /// 按「只恢复自己改过的状态」恢复一台设备：设备不在、当前值已不是我们设的值都视为无需恢复。
    private func restore(_ residual: Residual) -> RestoreOutcome {
        guard device.deviceExists(residual.deviceID) else { return .done }
        switch residual.mode {
        case .mute:
            guard device.isMuted(residual.deviceID) == true else { return .done }
            return device.setMuted(residual.deviceID, false) ? .done : .failed
        case .volume:
            guard let original = residual.originalVolume,
                  let current = device.volume(residual.deviceID),
                  current <= Self.silentThreshold else { return .done }
            return device.setVolume(residual.deviceID, original) ? .done : .failed
        }
    }

    private func markOwned(_ residual: Residual) {
        owned = residual
        saveResidual(residual)
    }

    private func saveResidual(_ residual: Residual) {
        guard let data = try? JSONEncoder().encode(residual) else { return }
        defaults.set(data, forKey: residualKey)
    }

    private func loadResidual() -> Residual? {
        guard let data = defaults.data(forKey: residualKey),
              let residual = try? JSONDecoder().decode(Residual.self, from: data) else { return nil }
        return residual
    }

    private func clearResidual() {
        defaults.removeObject(forKey: residualKey)
    }
}
