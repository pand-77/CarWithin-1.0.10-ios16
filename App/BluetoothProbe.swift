import AVFAudio
import CoreMedia
import CoreVideo
import Foundation
import UIKit

/// 蓝牙诊断：**完全不建立 CarPlay 会话**，只把一张彩条测试画面按亿连协议推给车机。
/// 目的只有一个——验证「车机蓝牙是在 CarPlay 会话建立时被 iOS 让出去的」这个结论：
/// 如果这个模式下蓝牙一直连着车机，说明取屏方式换掉 CarPlay 就能保住蓝牙。
final class BluetoothProbe: @unchecked Sendable {
    private let output = CfmotoOutput(name: "probe")
    private let queue = DispatchQueue(label: "guodutongxun.bleprobe", qos: .userInitiated)
    private var encoder: H264Encoder?
    private var timer: DispatchSourceTimer?
    private var frame = 0
    private var running = false
    private var pending: H264EncodedFrame?
    private let keepAlive = BackgroundKeepAlive()
    private var routeSeen = [String: Int]()
    private var routeCount = 0
    private(set) var lastState = ""

    var onState: ((String) -> Void)?
    var onLog: ((String) -> Void)?
    var isRunning: Bool { running }

    static func lanAddress() -> String? {
        ReceiverConfiguration.localIPv4Addresses().first { $0.hasPrefix("192.168.0.") }
            ?? ReceiverConfiguration.localIPv4Addresses().first
    }

    func start() {
        guard !running else { return }
        guard let address = Self.lanAddress() else {
            onLog?("蓝牙诊断：本机没有可用的局域网地址，先连上车机 Wi-Fi")
            return
        }
        running = true
        frame = 0
        let width = CfmotoProfile.sixInch.pxcWidth
        let height = CfmotoProfile.sixInch.pxcHeight
        let phone = TailingPhoneInfo(package: Bundle.main.bundleIdentifier ?? "guodutongxun",
                                     versionCode: Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0,
                                     model: "iPhone", systemVersion: ProcessInfo.processInfo.operatingSystemVersionString,
                                     width: width, height: height, rotation: 1)
        onLog?("蓝牙诊断：不建 CarPlay 会话，只推 \(width)×\(height) 彩条到 \(PxcConnection.gateway(for: address) ?? "192.168.0.1")")
        do {
            encoder = try H264Encoder(width: width, height: height, fps: 30, bitrate: 2_000_000) { [weak self] result in
                guard let self, case .success(let encoded) = result else { return }
                self.pending = encoded
                self.output.append(encoded.data, codec: .h264, keyframe: encoded.isKeyframe)
            }
        } catch {
            onLog?("蓝牙诊断：编码器创建失败（\(error.localizedDescription)）")
            running = false
            return
        }
        output.start(localAddress: address,
                     targetAddresses: PxcConnection.dashboardAddresses(localAddresses: [address]),
                     phone: phone, profile: .sixInch,
                     onState: { [weak self] state in
                         self?.lastState = state
                         self?.onState?(state)
                     },
                     onLog: { [weak self] text in self?.onLog?(text) },
                     onCarTouch: nil,
                     requestKeyframe: {})
        // 没有音频会话时 AVAudioSession 的“当前路由”永远报扬声器，看不出蓝牙在不在。
        // 这里开一路静音播放（和「锁屏与后台继续运行」同一套），让路由真实反映蓝牙状态。
        keepAlive.onLog = { [weak self] text in self?.onLog?(text) }
        let ok = keepAlive.start()
        onLog?(ok ? "蓝牙诊断：已开一路静音播放，用来观察蓝牙是否还在音频路由里" : "蓝牙诊断：静音播放开启失败，路由一栏会一直显示扬声器，蓝牙状态看不出来")
        logRoute(tag: "开场")
        startTicking(width: width, height: height)
    }

    func stop() {
        guard running else { return }
        running = false
        logRoute(tag: "结束")
        summarize()
        keepAlive.stop()
        timer?.cancel(); timer = nil
        encoder?.invalidate(); encoder = nil
        output.stop()
        onLog?("蓝牙诊断已停止")
    }

    private func startTicking(width: Int, height: Int) {
        let tick = DispatchSource.makeTimerSource(queue: queue)
        tick.schedule(deadline: .now(), repeating: 1.0 / 30.0)
        tick.setEventHandler { [weak self] in self?.tick(width: width, height: height) }
        tick.resume()
        timer = tick
    }

    private func tick(width: Int, height: Int) {
        guard running, let encoder, let buffer = Self.makeBuffer(width: width, height: height, frame: frame) else { return }
        let force = frame % 30 == 0
        do {
            try encoder.encode(buffer, presentationTime: CMTime(value: CMTimeValue(frame), timescale: 30), forceKeyframe: force)
        } catch {
            onLog?("蓝牙诊断：编码失败（\(error.localizedDescription)）")
        }
        frame &+= 1
        if frame % 60 == 0 { logRoute(tag: "第 \(frame / 60) 次采样") }
    }

    private func logRoute(tag: String) {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        let text = outputs.map { "\($0.portType.rawValue)(\($0.portName))" }.joined(separator: " / ")
        let hasBT = outputs.contains { $0.portType == .bluetoothA2DP || $0.portType == .bluetoothHFP || $0.portType == .bluetoothLE }
        routeCount += 1
        routeSeen[text, default: 0] += 1
        if tag != "掉" { onLog?("蓝牙诊断 路由（\(tag)）：\(text.isEmpty ? "无" : text)\(hasBT ? "  ← 蓝牙在" : "  ← 蓝牙不在")") }
    }

    private func summarize() {
        let summary = routeSeen.map { "\($0.key)×\($0.value)" }.sorted().joined(separator: "；")
        onLog?("蓝牙诊断总结：共采样 \(routeCount) 次，出现过 \(summary)")
    }

    /// 彩条 + 一条随时间左右移动的白条，方便肉眼确认车机上画面是活的。
    private static func makeBuffer(width: Int, height: Int, frame: Int) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                                           kCVPixelBufferMetalCompatibilityKey: true]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                  attributes as CFDictionary, &buffer) == kCVReturnSuccess, let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let colors: [(UInt8, UInt8, UInt8)] = [(255, 255, 255), (255, 255, 0), (0, 255, 255),
                                              (0, 255, 0), (255, 0, 255), (255, 0, 0), (0, 0, 255), (16, 16, 16)]
        let barWidth = max(1, width / colors.count)
        let markerX = Int((Double(frame % 120) / 120.0) * Double(max(width - 40, 1)))
        for y in 0..<height {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width {
                let bar = colors[min(x / barWidth, colors.count - 1)]
                let isMarker = y > height - 60 && x >= markerX && x < markerX + 40
                let p = row.advanced(by: x * 4)
                if isMarker {
                    p[0] = 255; p[1] = 255; p[2] = 255; p[3] = 255
                } else {
                    p[0] = bar.2; p[1] = bar.1; p[2] = bar.0; p[3] = 255
                }
            }
        }
        return buffer
    }
}
