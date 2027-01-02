import CoreAudio
import Foundation

extension SelfCheck {
    // MARK: - 语音输入（ADR-0026）：录音期间静音系统输出
    static func section60(_ support: SelfCheckSupport) {
        func check(_ name: String, _ cond: Bool) { support.check(name, cond) }

        func withMuter(
            _ device: FakeVoiceOutputDevice,
            _ body: (VoiceOutputMuter, UserDefaults) -> Void
        ) {
            let suite = "voice-output-mute-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let muter = VoiceOutputMuter(device: device, defaults: defaults)
            body(muter, defaults)
        }

        func writeResidual(_ residual: VoiceOutputMuter.Residual, to defaults: UserDefaults) {
            defaults.set(try! JSONEncoder().encode(residual), forKey: VoiceOutputMuter.residualDefaultsKey)
        }

        func hasResidual(_ defaults: UserDefaults) -> Bool {
            defaults.data(forKey: VoiceOutputMuter.residualDefaultsKey) != nil
        }

        // 开始提示音时长来自内嵌 WAV（当前约 0.18s），静音要等它放完。
        check("VoiceMute.startToneDuration", abs(VoiceAudio.startToneDuration - 0.18) < 0.001)
        check("VoiceMute.startToneDurationNonZero", VoiceAudio.startToneDuration > 0)
        check("VoiceMute.wavDurationEmpty", VoiceAudio.wavDuration(Data()) == 0)

        // MARK: 协调者时机

        // 60.1 确认录音：开始音先响，播完才静音；松键时先恢复再响结束音。
        do {
            let h = VoiceHarness()
            h.pressAndConfirm()
            check("VoiceMute.Coord.confirmSchedulesAfterStartTone",
                  h.scheduler.pendingDelays == [VoiceAudio.startToneDuration, 120])
            check("VoiceMute.Coord.notMutedBeforeToneEnds", h.muteCalls == 0)
            h.fireMute()
            check("VoiceMute.Coord.mutedAfterStartTone",
                  h.muteCalls == 1 && h.eventLog == ["startTone", "mute"])
            h.coordinator.triggerUp()
            check("VoiceMute.Coord.releaseRestoresBeforeEndTone",
                  h.restoreCalls == 1 && h.eventLog == ["startTone", "mute", "restore", "endTone"])
        }

        // 60.2 开始音还没放完就松键：本轮不静音，静音任务取消。
        do {
            let h = VoiceHarness()
            h.pressAndConfirm()
            h.coordinator.triggerUp()
            check("VoiceMute.Coord.shortReleaseNeverMutes", h.muteCalls == 0 && h.restoreCalls == 1)
            check("VoiceMute.Coord.shortReleaseRestoreBeforeEndTone",
                  h.eventLog == ["startTone", "restore", "endTone"])
            check("VoiceMute.Coord.shortReleaseMuteTaskCancelled", h.scheduler.pendingDelays == [0.15, 1.0])
        }

        // 60.3 录音中 Esc：恢复输出、取消静音与上限任务。
        do {
            let h = VoiceHarness()
            h.pressAndConfirm()
            h.fireMute()
            h.coordinator.escape()
            check("VoiceMute.Coord.escapeRestores",
                  h.muteCalls == 1 && h.restoreCalls == 1 && h.coordinator.phase == .idle)
            check("VoiceMute.Coord.escapeClearsTimers", h.scheduler.pendingDelays.isEmpty)
        }
        do {
            let h = VoiceHarness()
            h.pressAndConfirm()
            h.coordinator.escape()
            check("VoiceMute.Coord.escapeBeforeMuteCancels",
                  h.muteCalls == 0 && h.restoreCalls == 1 && h.scheduler.pendingDelays.isEmpty)
        }

        // 60.4 误触 / 组合键丢弃：从未进入录音，不静音也不恢复。
        do {
            let h = VoiceHarness()
            h.coordinator.triggerDown()
            h.coordinator.triggerUp()
            check("VoiceMute.Coord.tapNoMute", h.muteCalls == 0 && h.restoreCalls == 0)
            let combo = VoiceHarness()
            combo.coordinator.triggerDown()
            combo.coordinator.otherKeyDown()
            check("VoiceMute.Coord.comboNoMute",
                  combo.muteCalls == 0 && combo.restoreCalls == 0)
        }

        // 60.5 偏好关闭：不排静音任务，录音照常。
        do {
            let h = VoiceHarness()
            h.muteEnabled = false
            h.pressAndConfirm()
            check("VoiceMute.Coord.disabledNoMuteTask", h.scheduler.pendingDelays == [120])
            h.fireMute()
            h.coordinator.triggerUp()
            check("VoiceMute.Coord.disabledNeverMutes", h.muteCalls == 0)
        }

        // 60.6 120 秒自动结束：先恢复再响结束音。
        do {
            let h = VoiceHarness()
            h.pressAndConfirm()
            h.fireMute()
            h.scheduler.fireNextPending(matching: 120)
            check("VoiceMute.Coord.maxDurationRestores", h.muteCalls == 1 && h.restoreCalls == 1)
            check("VoiceMute.Coord.maxDurationRestoreBeforeEndTone",
                  h.eventLog == ["startTone", "mute", "restore", "endTone"])
        }

        // MARK: 静音器（替身输出设备）

        // 60.7 硬件静音优先：设静音、记残留，结束恢复并停止跟随。
        do {
            let device = FakeVoiceOutputDevice()
            device.devices[1] = .init(muted: false, volume: 0.8)
            device.defaultID = 1
            withMuter(device) { muter, defaults in
                muter.beginMuting()
                check("VoiceMute.Muter.hwSetsMuted", device.devices[1]?.muted == true)
                check("VoiceMute.Muter.hwObserves", device.observing)
                check("VoiceMute.Muter.hwStoresResidual", hasResidual(defaults))
                muter.endMuting()
                check("VoiceMute.Muter.hwRestores", device.devices[1]?.muted == false)
                check("VoiceMute.Muter.hwStopsObserving", !device.observing)
                check("VoiceMute.Muter.hwClearsResidual", !hasResidual(defaults))
                check("VoiceMute.Muter.hwCalls",
                      device.setMutedCalls.map { $0.1 } == [true, false])
                check("VoiceMute.Muter.hwDoesNotTouchVolume", device.setVolumeCalls.isEmpty)
            }
        }

        // 60.8 进入前已静音：不动，结束时也不取消静音。
        do {
            let device = FakeVoiceOutputDevice()
            device.devices[1] = .init(muted: true, volume: 0.8)
            device.defaultID = 1
            withMuter(device) { muter, defaults in
                muter.beginMuting()
                check("VoiceMute.Muter.alreadyMutedNoCall", device.setMutedCalls.isEmpty)
                check("VoiceMute.Muter.alreadyMutedNoResidual", !hasResidual(defaults))
                muter.endMuting()
                check("VoiceMute.Muter.alreadyMutedStaysMuted", device.devices[1]?.muted == true)
                check("VoiceMute.Muter.alreadyMutedNoRestoreCall", device.setMutedCalls.isEmpty)
            }
        }

        // 60.9 不支持硬件静音：回退为音量置 0，记录原音量，结束恢复。
        do {
            let device = FakeVoiceOutputDevice()
            device.devices[1] = .init(muted: nil, volume: 0.75)
            device.defaultID = 1
            withMuter(device) { muter, defaults in
                muter.beginMuting()
                check("VoiceMute.Muter.volumeFallbackSetsZero",
                      abs((device.devices[1]?.volume ?? 1)) < 0.0001)
                let residual = defaults.data(forKey: VoiceOutputMuter.residualDefaultsKey)
                    .flatMap { try? JSONDecoder().decode(VoiceOutputMuter.Residual.self, from: $0) }
                check("VoiceMute.Muter.volumeFallbackResidual",
                      residual?.mode == .volume && residual?.originalVolume == 0.75
                        && residual?.deviceID == 1)
                muter.endMuting()
                check("VoiceMute.Muter.volumeFallbackRestores",
                      device.devices[1]?.volume == 0.75 && !hasResidual(defaults))
                check("VoiceMute.Muter.volumeFallbackCalls",
                      device.setVolumeCalls.count == 2)
            }
        }

        // 60.10 进入前音量已为 0：视为已经无声，不动。
        do {
            let device = FakeVoiceOutputDevice()
            device.devices[1] = .init(muted: nil, volume: 0)
            device.defaultID = 1
            withMuter(device) { muter, defaults in
                muter.beginMuting()
                muter.endMuting()
                check("VoiceMute.Muter.alreadySilentNoCalls",
                      device.setVolumeCalls.isEmpty && !hasResidual(defaults))
                check("VoiceMute.Muter.alreadySilentStaysZero", device.devices[1]?.volume == 0)
            }
        }

        // 60.11 静音与音量都不支持：跳过，不报错。
        do {
            let device = FakeVoiceOutputDevice()
            device.devices[1] = .init(muted: nil, volume: nil)
            device.defaultID = 1
            withMuter(device) { muter, defaults in
                muter.beginMuting()
                check("VoiceMute.Muter.unsupportedSkips",
                      device.setMutedCalls.isEmpty && device.setVolumeCalls.isEmpty
                        && !hasResidual(defaults) && device.observing)
                muter.endMuting()
                check("VoiceMute.Muter.unsupportedStopsObserving", !device.observing)
            }
        }

        // 60.12 硬件静音写入失败：继续走音量 0 兜底。
        do {
            let device = FakeVoiceOutputDevice()
            device.devices[1] = .init(muted: false, volume: 0.5)
            device.defaultID = 1
            device.muteSetSucceeds = false
            withMuter(device) { muter, defaults in
                muter.beginMuting()
                check("VoiceMute.Muter.muteFailureFallsBackToVolume",
                      device.devices[1]?.muted == false && device.devices[1]?.volume == 0)
                muter.endMuting()
                check("VoiceMute.Muter.muteFailureFallbackRestoresVolume",
                      device.devices[1]?.volume == 0.5 && !hasResidual(defaults))
            }
        }

        // 60.13 录音中用户自己改了音量或取消静音：结束时保留用户结果。
        do {
            let device = FakeVoiceOutputDevice()
            device.devices[1] = .init(muted: nil, volume: 0.75)
            device.defaultID = 1
            withMuter(device) { muter, defaults in
                muter.beginMuting()
                device.devices[1]?.volume = 0.4
                muter.endMuting()
                check("VoiceMute.Muter.userVolumeChangeKept", device.devices[1]?.volume == 0.4)
                check("VoiceMute.Muter.userVolumeChangeNoRestoreCall",
                      device.setVolumeCalls.count == 1 && !hasResidual(defaults))
            }
        }
        do {
            let device = FakeVoiceOutputDevice()
            device.devices[1] = .init(muted: false, volume: 0.8)
            device.defaultID = 1
            withMuter(device) { muter, defaults in
                muter.beginMuting()
                device.devices[1]?.muted = false
                muter.endMuting()
                check("VoiceMute.Muter.userUnmuteKept",
                      device.devices[1]?.muted == false
                        && device.setMutedCalls.map { $0.1 } == [true]
                        && !hasResidual(defaults))
            }
        }

        // 60.14 录音中默认输出切换：恢复旧设备、静音新设备、残留跟着换；结束恢复新设备。
        do {
            let device = FakeVoiceOutputDevice()
            device.devices[1] = .init(muted: false, volume: 0.8)
            device.devices[2] = .init(muted: false, volume: 0.8)
            device.defaultID = 1
            withMuter(device) { muter, defaults in
                muter.beginMuting()
                check("VoiceMute.Muter.switchFirstMuted", device.devices[1]?.muted == true)
                device.changeDefaultOutput(to: 2)
                check("VoiceMute.Muter.switchRestoresOld", device.devices[1]?.muted == false)
                check("VoiceMute.Muter.switchMutesNew", device.devices[2]?.muted == true)
                let residual = defaults.data(forKey: VoiceOutputMuter.residualDefaultsKey)
                    .flatMap { try? JSONDecoder().decode(VoiceOutputMuter.Residual.self, from: $0) }
                check("VoiceMute.Muter.switchUpdatesResidual", residual?.deviceID == 2)
                muter.endMuting()
                check("VoiceMute.Muter.switchEndRestoresNew",
                      device.devices[1]?.muted == false && device.devices[2]?.muted == false
                        && !hasResidual(defaults))
            }
        }
        do {
            let device = FakeVoiceOutputDevice()
            device.devices[1] = .init(muted: false, volume: 0.8)
            device.devices[2] = .init(muted: true, volume: 0.8)
            device.defaultID = 1
            withMuter(device) { muter, defaults in
                muter.beginMuting()
                device.changeDefaultOutput(to: 2)
                check("VoiceMute.Muter.switchToMutedLeavesItMuted",
                      device.devices[1]?.muted == false && device.devices[2]?.muted == true
                        && !hasResidual(defaults))
                muter.endMuting()
                check("VoiceMute.Muter.switchToMutedEndNoUnmute",
                      device.devices[2]?.muted == true
                        && device.setMutedCalls.map { $0.1 } == [true, false])
            }
        }
        do {
            let device = FakeVoiceOutputDevice()
            device.devices[1] = .init(muted: false, volume: 0.8)
            device.devices[2] = .init(muted: false, volume: 0.8)
            device.defaultID = 1
            withMuter(device) { muter, defaults in
                muter.beginMuting()
                device.devices.removeValue(forKey: 1)
                device.changeDefaultOutput(to: 2)
                check("VoiceMute.Muter.switchOldGoneStillMutesNew",
                      device.devices[2]?.muted == true)
                muter.endMuting()
                check("VoiceMute.Muter.switchOldGoneEndRestoresNew",
                      device.devices[2]?.muted == false && !hasResidual(defaults))
            }
        }

        // 60.15 崩溃残留：下次启动恢复静音 / 音量；当前值已被用户改过或设备已不在则只清标记。
        do {
            let device = FakeVoiceOutputDevice()
            device.devices[1] = .init(muted: true, volume: 0.8)
            withMuter(device) { muter, defaults in
                writeResidual(.init(deviceID: 1, mode: .mute, originalVolume: nil), to: defaults)
                muter.recoverResidual()
                check("VoiceMute.Recover.muteRestored",
                      device.devices[1]?.muted == false && !hasResidual(defaults))
            }
        }
        do {
            let device = FakeVoiceOutputDevice()
            device.devices[1] = .init(muted: false, volume: 0.8)
            withMuter(device) { muter, defaults in
                writeResidual(.init(deviceID: 1, mode: .mute, originalVolume: nil), to: defaults)
                muter.recoverResidual()
                check("VoiceMute.Recover.muteAlreadyChanged",
                      device.setMutedCalls.isEmpty && !hasResidual(defaults)
                        && device.devices[1]?.muted == false)
            }
        }
        do {
            let device = FakeVoiceOutputDevice()
            device.devices[1] = .init(muted: true, volume: 0.8)
            withMuter(device) { muter, defaults in
                writeResidual(.init(deviceID: 99, mode: .mute, originalVolume: nil), to: defaults)
                muter.recoverResidual()
                check("VoiceMute.Recover.deviceGone",
                      device.setMutedCalls.isEmpty && !hasResidual(defaults)
                        && device.devices[1]?.muted == true)
            }
        }
        do {
            let device = FakeVoiceOutputDevice()
            device.devices[1] = .init(muted: nil, volume: 0)
            withMuter(device) { muter, defaults in
                writeResidual(
                    .init(deviceID: 1, mode: .volume, originalVolume: 0.6),
                    to: defaults
                )
                muter.recoverResidual()
                check("VoiceMute.Recover.volumeRestored",
                      device.devices[1]?.volume == 0.6 && !hasResidual(defaults))
            }
        }
        do {
            let device = FakeVoiceOutputDevice()
            device.devices[1] = .init(muted: nil, volume: 0.3)
            withMuter(device) { muter, defaults in
                writeResidual(
                    .init(deviceID: 1, mode: .volume, originalVolume: 0.6),
                    to: defaults
                )
                muter.recoverResidual()
                check("VoiceMute.Recover.volumeAlreadyChanged",
                      device.setVolumeCalls.isEmpty && !hasResidual(defaults)
                        && device.devices[1]?.volume == 0.3)
            }
        }
        do {
            let device = FakeVoiceOutputDevice()
            device.devices[1] = .init(muted: false, volume: 0.8)
            device.defaultID = 1
            withMuter(device) { muter, defaults in
                muter.beginMuting()
                muter.endMuting()
                let callsBefore = device.setMutedCalls.count
                let second = VoiceOutputMuter(device: device, defaults: defaults)
                second.recoverResidual()
                check("VoiceMute.Recover.afterNormalEndNoop",
                      device.setMutedCalls.count == callsBefore
                        && device.devices[1]?.muted == false)
            }
        }
        do {
            let device = FakeVoiceOutputDevice()
            device.devices[1] = .init(muted: false, volume: 0.8)
            device.defaultID = 1
            withMuter(device) { muter, defaults in
                muter.beginMuting()
                device.muteSetSucceeds = false
                muter.endMuting()
                check("VoiceMute.Recover.failedRestoreKeepsResidual",
                      device.devices[1]?.muted == true && hasResidual(defaults))
                device.muteSetSucceeds = true
                let next = VoiceOutputMuter(device: device, defaults: defaults)
                next.recoverResidual()
                check("VoiceMute.Recover.launchRetriesFailedRestore",
                      device.devices[1]?.muted == false && !hasResidual(defaults))
            }
        }

        // 60.16 偏好开关：默认开启且不写盘，改动持久化并可往返。
        do {
            let suite = "voice-mute-pref-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let store = SettingsStore(defaults: defaults)
            check("VoiceMute.Settings.defaultOn", store.voiceInputMuteOutputEnabled)
            check("VoiceMute.Settings.defaultDoesNotWrite",
                  defaults.object(forKey: SettingsStore.voiceInputMuteOutputEnabledKey) == nil)
            store.voiceInputMuteOutputEnabled = false
            check("VoiceMute.Settings.toggleOffWrites",
                  defaults.object(forKey: SettingsStore.voiceInputMuteOutputEnabledKey) != nil
                    && !defaults.bool(forKey: SettingsStore.voiceInputMuteOutputEnabledKey))
            let recreated = SettingsStore(defaults: defaults)
            check("VoiceMute.Settings.roundTrip", !recreated.voiceInputMuteOutputEnabled)
            recreated.voiceInputMuteOutputEnabled = true
            check("VoiceMute.Settings.toggleOnWrites",
                  defaults.bool(forKey: SettingsStore.voiceInputMuteOutputEnabledKey))
        }
    }
}

// MARK: - 输出设备控制替身

final class FakeVoiceOutputDevice: VoiceOutputDeviceControlling {
    struct DeviceState {
        var muted: Bool?
        var volume: Float?
    }

    var devices: [AudioDeviceID: DeviceState] = [:]
    var defaultID: AudioDeviceID?
    var muteSetSucceeds = true
    var volumeSetSucceeds = true
    private(set) var setMutedCalls: [(AudioDeviceID, Bool)] = []
    private(set) var setVolumeCalls: [(AudioDeviceID, Float)] = []
    private(set) var observing = false
    private var handler: (() -> Void)?

    func defaultOutputDeviceID() -> AudioDeviceID? {
        defaultID
    }

    func deviceExists(_ deviceID: AudioDeviceID) -> Bool {
        devices[deviceID] != nil
    }

    func isMuted(_ deviceID: AudioDeviceID) -> Bool? {
        devices[deviceID]?.muted
    }

    func setMuted(_ deviceID: AudioDeviceID, _ muted: Bool) -> Bool {
        setMutedCalls.append((deviceID, muted))
        guard muteSetSucceeds, var state = devices[deviceID], state.muted != nil else { return false }
        state.muted = muted
        devices[deviceID] = state
        return true
    }

    func volume(_ deviceID: AudioDeviceID) -> Float? {
        devices[deviceID]?.volume
    }

    func setVolume(_ deviceID: AudioDeviceID, _ volume: Float) -> Bool {
        setVolumeCalls.append((deviceID, volume))
        guard volumeSetSucceeds, var state = devices[deviceID], state.volume != nil else { return false }
        state.volume = volume
        devices[deviceID] = state
        return true
    }

    func beginObservingDefaultOutput(_ handler: @escaping () -> Void) {
        self.handler = handler
        observing = true
    }

    func endObservingDefaultOutput() {
        handler = nil
        observing = false
    }

    func changeDefaultOutput(to deviceID: AudioDeviceID?) {
        defaultID = deviceID
        handler?()
    }
}
