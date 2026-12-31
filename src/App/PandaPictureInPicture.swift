import UIKit
import AVFoundation
import AVKit

/// 画中画保活（用户 2026-12-31 澄清恢复：退后台要弹出来）。
///
/// mini-1.5 包内其实没有 PiP（无 AVKit、后台模式只有 audio，见 mini15-analysis），
/// 所以画布按车机画布 1024×496 的同比例做独立小层：256×124（四分之一），
/// 不再把完整预览层（跟车机 1024×496 走）直接挂上 PiP，避免浮窗特别大。
/// 车机输出 1024×496 不动，这里只处理手机端 PiP 画布。
final class PandaPictureInPicture: NSObject {
    /// PiP 专用小画布：与车机 1024×496 同比例（约 2.06:1），尺寸取四分之一。
    static let canvasSize = CGSize(width: 256, height: 124)

    let surface = H264Surface(frame: CGRect(origin: .zero, size: canvasSize))
    private var controller: AVPictureInPictureController?
    var onLog: ((String) -> Void)?
    var onKeyframeNeeded: ((String) -> Void)?

    var isActive: Bool { controller?.isPictureInPictureActive ?? false }
    var isPossible: Bool { AVPictureInPictureController.isPictureInPictureSupported() }

    override init() {
        super.init()
        surface.backgroundColor = .black
        surface.isUserInteractionEnabled = false
        surface.onKeyframeNeeded = { [weak self] reason in self?.onKeyframeNeeded?(reason) }
        surface.onLog = { [weak self] in self?.onLog?($0) }
    }

    /// 把小画布挂进视图层级并建控制器。前台先喂帧，退后台时系统才有画面可弹。
    func attach(to view: UIView) {
        guard isPossible else {
            onLog?(CWL("本机不支持画中画，后台只靠静音音频保活"))
            return
        }
        if surface.superview == nil {
            // 必须在层级里 PiP 才能启动；放在角落小尺寸，不遮挡首页内容。
            surface.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(surface)
            NSLayoutConstraint.activate([
                surface.widthAnchor.constraint(equalToConstant: Self.canvasSize.width),
                surface.heightAnchor.constraint(equalToConstant: Self.canvasSize.height),
                surface.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
                surface.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -8)
            ])
            surface.alpha = 0.01
        }
        guard controller == nil,
              let layer = surface.layer as? AVSampleBufferDisplayLayer else { return }
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: layer, playbackDelegate: self)
        let pip = AVPictureInPictureController(contentSource: source)
        pip.delegate = self
        pip.requiresLinearPlayback = true
        // 退后台自动弹出（iOS 14.2+）；手动 start 兜底。
        pip.canStartPictureInPictureAutomaticallyFromInline = true
        controller = pip
    }

    func enqueue(accessUnit data: Data, codec: VideoCodec) {
        try? surface.enqueue(accessUnit: data, codec: codec)
    }

    /// 退后台/锁屏前调用：弹出小窗保活。已在 PiP 或不支持时静默跳过。
    @discardableResult
    func start() -> Bool {
        guard let controller, !controller.isPictureInPictureActive else { return isActive }
        guard controller.isPictureInPicturePossible else {
            onLog?(CWL("画中画暂不可用（无画面或系统限制），后台只靠静音音频保活"))
            return false
        }
        controller.startPictureInPicture()
        return true
    }

    /// 回前台/一键全断时收回小窗。
    func stop() {
        guard let controller, controller.isPictureInPictureActive else { return }
        controller.stopPictureInPicture()
    }

    func reset() {
        stop()
        surface.reset()
    }
}

extension PandaPictureInPicture: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        onLog?(CWL("画中画已弹出，后台保活中（小窗 256×124）"))
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        onLog?(CWL("画中画已收回"))
    }
    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        onLog?(CWL("画中画启动失败：{1}", [String(describing: error.localizedDescription)]))
    }
}

extension PandaPictureInPicture: AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    setPlaying playing: Bool) {}
    func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        // 直播流：无限时长，系统不显示进度条。
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }
    func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool { false }
    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}
    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    skipByInterval skipInterval: CMTime,
                                    completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }
}
