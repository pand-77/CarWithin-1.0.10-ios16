import AVFoundation
import UIKit

/// 画中画专用的独立小画布：只循环一张纯黑帧，车机画面不进浮窗。
///
/// 系统按内容宽高比决定浮窗大小，App 没有任何接口能指定尺寸，所以这里用 16×16 的 1:1 黑帧，
/// 弹出来的就是一个很小的方块，里面是黑的。真正要显示的车机画面仍在内嵌的 H264Surface 上，
/// 两者互不影响：前台预览不会被画黑，画中画也不会泄露车机屏幕。
final class PiPBlackCanvas: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    private var display: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }

    /// 交给 AVPictureInPictureController 的图层。
    var contentLayer: AVSampleBufferDisplayLayer { display }

    private static let side = 16
    private var format: CMVideoFormatDescription?
    private var timer: Timer?
    private var frameIndex: Int64 = 0
    private(set) var hasFrame = false

    enum CanvasError: Error {
        case pixelBuffer(OSStatus)
        case format(OSStatus)
        case sample(OSStatus)
    }

    /// PiP 只在“图层有内容且可见”时允许启动，所以这两个条件必须同时成立。
    var isReady: Bool {
        guard hasFrame, window != nil, !isHidden, !bounds.isEmpty else { return false }
        if #available(iOS 17.4, *) { return display.isReadyForDisplay }
        return true
    }

    /// 投屏开始后调用：立刻铺一帧，之后每 0.5 秒补一帧，保持 PiP 的“实时播放”状态。
    func start() {
        guard timer == nil else { return }
        enqueueBlackFrame()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.enqueueBlackFrame() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate(); timer = nil
        display.flushAndRemoveImage()
        hasFrame = false
    }

    private func enqueueBlackFrame() {
        if display.status == .failed || display.requiresFlushToResumeDecoding {
            display.flush()
        }
        do {
            display.enqueue(try makeBlackSample())
            hasFrame = true
        } catch {
            // 画中画用不上时静默失败：真正显示车机画面的是 H264Surface，这里只是保活着色。
        }
    }

    private func makeBlackSample() throws -> CMSampleBuffer {
        let side = Self.side
        var pixelBuffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [String: Any]()] as CFDictionary
        let status = CVPixelBufferCreate(kCFAllocatorDefault, side, side,
                                         kCVPixelFormatType_32BGRA, attributes, &pixelBuffer)
        guard status == kCVReturnSuccess, let pixelBuffer else { throw CanvasError.pixelBuffer(status) }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
            memset(base, 0, CVPixelBufferGetBytesPerRow(pixelBuffer) * side)
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

        if format == nil {
            var description: CMVideoFormatDescription?
            let result = CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                                                                      imageBuffer: pixelBuffer,
                                                                      extensions: nil,
                                                                      formatDescriptionOut: &description)
            guard result == noErr, let description else { throw CanvasError.format(result) }
            format = description
        }
        guard let format else { throw CanvasError.format(-1) }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: CMTime(value: frameIndex, timescale: 30),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let result = CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault,
                                                              imageBuffer: pixelBuffer,
                                                              formatDescription: format,
                                                              sampleTiming: &timing,
                                                              sampleBufferOut: &sampleBuffer)
        guard result == noErr, let sampleBuffer else { throw CanvasError.sample(result) }
        // 立即显示，不等 PTS 调度：静态黑帧没有时间轴意义。
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dictionary,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        frameIndex &+= 1
        return sampleBuffer
    }
}
