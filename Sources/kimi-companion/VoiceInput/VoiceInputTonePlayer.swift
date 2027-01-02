import AVFoundation

/// 提示音播放：内嵌的开始 / 结束短音。每次播放都新建 `AVAudioPlayer`，跟随当时的系统默认输出设备，音量跟随系统。
final class VoiceInputTonePlayer {
    private let startData = VoiceAudio.startToneWAV()
    private let endData = VoiceAudio.endToneWAV()
    private var current: AVAudioPlayer?

    func playStart() {
        play(startData)
    }

    func playEnd() {
        play(endData)
    }

    private func play(_ data: Data) {
        guard let player = try? AVAudioPlayer(data: data) else { return }
        player.prepareToPlay()
        player.play()
        // 保持引用直到下一个提示音，避免播放中途被释放。
        current = player
    }
}
