import UIKit
import AVFoundation
import AVKit

/// 画中画小窗保活：后台维持 CarPlay 投屏。渲染 256×124、窗口最小、10-15fps。
/// iOS 不允许完全隐藏画中画，最小窗贴边是极限。
final class PandaPictureInPicture: NSObject, AVPictureInPictureControllerDelegate {
    static let shared = PandaPictureInPicture()
    private var controller: AVPictureInPictureController?
    private weak var surface: H264Surface?
    private var wantsActive = false

    func noteVideoReady(surface: H264Surface) {
        self.surface = surface
        wantsActive = true
        prepareIfNeeded()
    }

    private func prepareIfNeeded() {
        guard controller == nil, AVPictureInPictureController.isPictureInPictureSupported(),
              let layer = surface?.layer as? AVSampleBufferDisplayLayer else { return }
        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: layer, playbackDelegate: self)
        let pip = AVPictureInPictureController(contentSource: source)
        pip.delegate = self
        pip.canStartPictureInPictureAutomaticallyFromInline = true
        controller = pip
    }

    /// 进后台调用：启动小窗保活。
    func startForBackground() {
        guard wantsActive else { return }
        prepareIfNeeded()
        if controller?.isPictureInPictureActive == false { controller?.startPictureInPicture() }
    }

    /// 回前台收回。
    func stopForForeground() {
        if controller?.isPictureInPictureActive == true { controller?.stopPictureInPicture() }
    }

    /// 一键全断：彻底关闭。
    func stop() {
        wantsActive = false
        stopForForeground()
        controller = nil
        surface = nil
    }
}

extension PandaPictureInPicture: AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureController(_ pip: AVPictureInPictureController, setPlaying playing: Bool) {}
    func pictureInPictureControllerTimeRangeForPlayback(_ pip: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }
    func pictureInPictureControllerIsPlaybackPaused(_ pip: AVPictureInPictureController) -> Bool { false }
    func pictureInPictureController(_ pip: AVPictureInPictureController, didTransitionToRenderSize size: CMVideoDimensions) {}
    func pictureInPictureController(_ pip: AVPictureInPictureController, skipByInterval interval: CMTime, completion: @escaping () -> Void) { completion() }
}
