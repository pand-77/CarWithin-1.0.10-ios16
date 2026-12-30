// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import AVFoundation

/// 出声自检：诊断里用。目的很单纯——确认「投屏时车机到底还能不能听到蓝牙的声音」。
/// 响了说明 A2DP 这条在互联页面里是活的，把 App 音频接到同一条路上就行；
/// 不响就是车机在互联页面里静掉了蓝牙输入，App 侧改不出来。
final class AudioTone {
    static let shared = AudioTone()
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private let queue = DispatchQueue(label: "guodutongxun.tone")
    var onLog: ((String) -> Void)?

    func start(seconds: Double = 10) {
        queue.async { [self] in
            stopLocked()
            let session = AVAudioSession.sharedInstance()
            do {
                try session.setCategory(.playback, mode: .default, options: [.allowBluetoothA2DP, .allowBluetooth])
                try session.setActive(true)
            } catch {
                onLog?("出声自检：音频会话设不上（\(error.localizedDescription)）")
            }
            let route = session.currentRoute.outputs.map { "\($0.portType.rawValue)(\($0.portName))" }.joined(separator: ",")
            onLog?("出声自检：当前输出 \(route.isEmpty ? "无" : route)")

            let engine = AVAudioEngine()
            let player = AVAudioPlayerNode()
            let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            do { try engine.start() } catch {
                onLog?("出声自检：引擎起不来（\(error.localizedDescription)）")
                return
            }
            self.engine = engine
            self.player = player

            let frames = AVAudioFrameCount(44100 * seconds)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
            buffer.frameLength = frames
            if let channel = buffer.floatChannelData?[0] {
                for index in 0..<Int(frames) {
                    let phase = Double(index) / 44100 * 440 * 2 * Double.pi
                    channel[index] = Float(sin(phase)) * 0.35
                }
            }
            player.scheduleBuffer(buffer, at: nil, options: []) { [weak self] in
                self?.queue.async { [weak self] in
                    self?.stopLocked()
                    self?.onLog?("出声自检：播放结束")
                }
            }
            player.play()
            onLog?("出声自检：开始播 440Hz \(Int(seconds)) 秒，听车机")
        }
    }

    func stop() { queue.async { [self] in stopLocked() } }

    private func stopLocked() {
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
    }
}
