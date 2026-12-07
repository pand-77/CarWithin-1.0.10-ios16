import Foundation
import CoreGraphics

enum ZeehoFrameRate: Int, CaseIterable, Sendable {
    case fps25 = 25
    case fps30 = 30
    /// 贴着仪表拉帧上限跑的两档：波动比「目标 60、实际 40–55」更均匀。
    case fps45 = 45
    case fps50 = 50
    case fps60 = 60

    var title: String { self == .fps60 ? "60 FPS（实验）" : "\(rawValue) FPS" }
    var sourceFPS: Int { max(30, rawValue) }
    var bitrate: Int { 2_500_000 * rawValue / 25 }
}

enum ZeehoVideoMode: Int, CaseIterable, Sendable {
    case transcode = 0, relay = 1
    var title: String { self == .relay ? "H.264 直传（实验）" : "兼容转码" }
    func effective(for rate: ZeehoFrameRate) -> Self {
        // A compressed P-frame cannot be discarded to turn a 30 FPS source into 25 FPS.
        rate == .fps25 ? .transcode : self
    }
}

enum ZeehoCanvas: Int, CaseIterable, Sendable {
    case wide = 0, compatible = 1
    var title: String { self == .wide ? "全宽 1600×770" : "兼容 800×480" }
    var size: InstrumentFrameSize {
        self == .wide ? InstrumentFrameSize(width: 1600, height: 770) : InstrumentFrameSize(width: 800, height: 480)
    }
}

/// 仪表输出的编码码率。自动档按 profile 的像素倍率从 2.5 Mbit/s 起算并随帧率放大；
/// 手动档直接给定值。码率越高越清晰，也越吃仪表 Wi-Fi 和解码能力。
enum ZeehoBitrate: Int, CaseIterable, Sendable {
    case auto = 0, m2 = 2, m3 = 3, m12 = 12, m15 = 15, m18 = 18, m24 = 24, m30 = 30

    var title: String { self == .auto ? CWL("自动（随帧率）") : "\(rawValue) Mbit/s" }
    var bitsPerSecond: Int? { self == .auto ? nil : rawValue * 1_000_000 }
}

/// H.264 编码档位。Main 允许 CABAC，同码率下文字更干净；极个别老解码器只认 Baseline。
enum ZeehoEncodeProfile: Int, CaseIterable, Sendable {
    case baseline = 0, main = 1

    var title: String { self == .baseline ? CWL("Baseline（兼容）") : CWL("Main（更清晰）") }
}

/// A bounded compressed-frame FIFO. On overflow, discard the dependent GOP and wait for IDR.
/// The owner supplies synchronization and SPS/PPS with every keyframe.
struct ZeehoRelayBuffer {
    private var frames: [Data] = []
    private var bytes = 0
    private(set) var waitingForKeyframe = true
    private(set) var discardedGroups = 0
    let maximumFrames: Int
    let maximumBytes: Int

    init(maximumFrames: Int = 30, maximumBytes: Int = 8 * 1024 * 1024) {
        precondition(maximumFrames > 0 && maximumBytes > 0)
        self.maximumFrames = maximumFrames
        self.maximumBytes = maximumBytes
    }

    mutating func reset() {
        frames.removeAll(keepingCapacity: true)
        bytes = 0
        waitingForKeyframe = true
    }

    /// True means that a new keyframe is required. Never retain a dependent tail after overflow.
    mutating func append(_ data: Data, keyframe: Bool) -> Bool {
        if data.count > maximumBytes {
            reset(); discardedGroups += 1
            return true
        }
        if frames.count >= maximumFrames || bytes + data.count > maximumBytes {
            reset(); discardedGroups += 1
        }
        guard !waitingForKeyframe || keyframe else { return true }
        waitingForKeyframe = false
        frames.append(data); bytes += data.count
        return false
    }

    mutating func pop() -> Data? {
        guard !frames.isEmpty else { return nil }
        let result = frames.removeFirst()
        bytes -= result.count
        return result
    }
}

struct InstrumentFrameSize: Equatable, Sendable, CustomStringConvertible {
    let width: Int
    let height: Int

    var description: String { "\(width)×\(height)" }

    func fittedRect(for source: CGSize) -> CGRect {
        let canvasWidth = CGFloat(width), canvasHeight = CGFloat(height)
        let scale = min(canvasWidth / source.width, canvasHeight / source.height)
        let w = source.width * scale, h = source.height * scale
        return CGRect(x: (canvasWidth - w) / 2, y: (canvasHeight - h) / 2, width: w, height: h)
    }
}

enum TailingDisplayProfile: Equatable, Sendable {
    /// 熊猫 MINI 车机（HUName EC-GJ-6858，亿连/YL 家族）：媒体身份握手时上报面板 1024×500，
    /// 官方 App 实发 1024×496。画布取 1024×496：源与编码输出等值，不缩放、四周不留黑边。
    case zeehoAE5i

    var isZeeho: Bool { true }

    /// CarPlay starts producing frames before the instrument reports its media dimensions.
    var preferredSize: InstrumentFrameSize { InstrumentFrameSize(width: 1024, height: 496) }

    /// 编码码率随仪表输出像素数放大。
    var bitrateScale: Double { 1.5 }

    /// 2 倍屏上的文字边缘对量化很敏感，编码时优先画质而不是编码速度。
    var prioritizesEncodingQuality: Bool { false }

    func outputSize(for reported: InstrumentFrameSize) -> InstrumentFrameSize? {
        // 车机面板报 1024×500，官方 App 实际发的是 1024×496。
        // 两个都认，但一律输出 1024×496，保证 CarPlay 源与编码输出等值。
        guard reported.width == 1024, [496, 500].contains(reported.height) else { return nil }
        return preferredSize
    }
}
