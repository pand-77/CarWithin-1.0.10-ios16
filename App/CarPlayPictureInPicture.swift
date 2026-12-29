import AVFoundation
import AVKit
import UIKit

/// Coordinates system Picture in Picture for the live CarPlay sample-buffer layer.
/// PiP is intentionally view-only; UIKit cannot receive arbitrary touches inside the system PiP window.
final class CarPlayPictureInPicture: NSObject {
    private let surface: H264Surface
    private var controller: AVPictureInPictureController?
    private var possibleObservation: NSKeyValueObservation?
    private var startDeadline: DispatchWorkItem?
    private var waitingForReadiness = false
    private var awaitingSystemStart = false
    /// 上一次真正向系统发出启动请求的时间，用来限流（连着发只会被连着拒）。
    private var lastStartFireAt: TimeInterval = 0
    private var acceptsStarts = true
    private(set) var isStarting = false
    var isActive: Bool { controller?.isPictureInPictureActive == true }
    var canKeepSessionInBackground: Bool { isStarting || isActive || awaitingSystemStart }
    var onLog: ((String) -> Void)?
    var onFailure: (() -> Void)?
    var onStopped: (() -> Void)?
    var onRestore: (() -> Void)?

    init(surface: H264Surface) {
        self.surface = surface
        super.init()
        // 对齐 mini 1.5：后台不再弹画中画浮窗，只靠静音音频保活维持会话。
        return
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: surface.pictureInPictureLayer,
            playbackDelegate: self)
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.requiresLinearPlayback = true
        self.controller = controller
        possibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { [weak self] in self?.sourceMayBeReady() }
        }
        if #available(iOS 17.4, *) {
            NotificationCenter.default.addObserver(self, selector: #selector(sourceReadinessChanged),
                name: .AVSampleBufferDisplayLayerReadyForDisplayDidChange, object: surface.pictureInPictureLayer)
        }
    }

    @objc private func sourceReadinessChanged() {
        DispatchQueue.main.async { [weak self] in self?.sourceMayBeReady() }
    }

    func setAutomatic(_ enabled: Bool) {
        if enabled { acceptsStarts = true }
        guard let controller, controller.canStartPictureInPictureAutomaticallyFromInline != enabled else { return }
        if enabled { prepareAudioSession() }
        controller.canStartPictureInPictureAutomaticallyFromInline = enabled
    }

    /// iOS owns the Home gesture transition. Allow its delegate callbacks to arrive before
    /// deciding whether a session without silent audio can survive in the background.
    func awaitAutomaticStart() {
        guard let controller, controller.canStartPictureInPictureAutomaticallyFromInline,
              !isStarting, !isActive, !awaitingSystemStart, surface.isReadyForPictureInPicture else { return }
        waitingForReadiness = false
        awaitingSystemStart = true
        setStartDeadline(after: 4, message: CWL("iOS 未自动开启画中画，请检查系统的自动画中画设置"))
    }

    /// 离开 App 的那一刻就自己发一次画中画请求：这时 App 还是 `.inactive`，系统允许启动；
    /// 等到真正进入后台再请求，iOS 一律拒绝，画中画永远起不来，源头画面几十秒后就停发，
    /// 看门狗只能每 8 秒把整条 CarPlay 拆掉重建一次（车机上看到的就是不停断连）。
    func beginLeavingApp() {
        awaitAutomaticStart()
        _ = start()
    }

    func returnedToForeground() {
        if awaitingSystemStart {
            awaitingSystemStart = false
            cancelStartDeadline()
        }
        // 回到 App 就把系统画中画收掉：画面已经在首页车图里，留个小窗是重复的。
        if isActive || isStarting {
            onLog?(CWL("回到 App，自动收起画中画"))
            controller?.stopPictureInPicture()
        }
    }

    func cancelPendingStart() {
        guard waitingForReadiness else { return }
        waitingForReadiness = false
        cancelStartDeadline()
    }

    /// 用户自己点了「画中画」按钮：允许在前台起一次，不受下面的前台拦截限制。
    private var foregroundStartAllowed = false

    @discardableResult
    func start(force: Bool = false) -> Bool {
        foregroundStartAllowed = force
        guard controller != nil else {
            onLog?(CWL("当前设备不支持系统画中画"))
            return false
        }
        guard !isActive, !isStarting, !waitingForReadiness else { return true }
        acceptsStarts = true
        prepareAudioSession()
        waitingForReadiness = true
        setStartDeadline(after: 6, message: CWL("画中画未就绪：系统尚未允许启动或首帧未渲染"))
        sourceMayBeReady()
        return true
    }

    /// 供日志：为什么起不来（系统是否认为可启动、源图层是否就绪、App 处在什么状态）。
    var readinessDescription: String {
        let app: String
        switch UIApplication.shared.applicationState {
        case .active: app = "前台"
        case .inactive: app = "切换中"
        case .background: app = "后台"
        @unknown default: app = "未知"
        }
        let possible = controller?.isPictureInPicturePossible == true ? 1 : 0
        return "可启动=\(possible) 源就绪=\(surface.isReadyForPictureInPicture ? 1 : 0) App=\(app)"
    }

    func sourceMayBeReady(allowBackground: Bool = false) {
        // 只排除真正的后台：切出去的过渡期是 `.inactive`，那时还能起画中画。
        // 实测进后台后再补请求系统有时也会同意，补推那条路径把 allowBackground 打开。
        guard waitingForReadiness, let controller, surface.isReadyForPictureInPicture,
              controller.isPictureInPicturePossible,
              allowBackground || UIApplication.shared.applicationState != .background else { return }
        // 前台绝不去请求画中画：iOS 在前台一律拒绝（日志里就是连续
        // 「系统画中画启动失败：Failed to start picture in picture.」），
        // 而这几次失败会把源图层晃掉，CarPlay 画面随后就停发，看门狗只能反复重启——
        // 表现出来就是「一直断连重连」。只有用户自己点按钮时才放行一次。
        guard foregroundStartAllowed || UIApplication.shared.applicationState != .active else { return }
        // 0.8 秒内只发一次：连着发会被系统连着拒，日志里就是「尝试好几次才成功一次」。
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastStartFireAt > 0.8 else { return }
        lastStartFireAt = now
        waitingForReadiness = false
        isStarting = true
        setStartDeadline(after: 4, message: CWL("系统画中画 4 秒内没有启动"))
        controller.startPictureInPicture()
    }

    /// 补推一次：把上一次的等待/超时状态清掉，按当前情况立刻再请求（后台也允许）。
    func retryStart() {
        guard controller != nil, !isActive, !isStarting else { return }
        acceptsStarts = true
        cancelStartDeadline()
        waitingForReadiness = true
        setStartDeadline(after: 4, message: CWL("系统画中画 4 秒内没有启动"))
        sourceMayBeReady(allowBackground: true)
    }

    private func prepareAudioSession() {
        #if os(iOS)
        do {
            let session = AVAudioSession.sharedInstance()
            if session.category != .playback && session.category != .playAndRecord {
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            }
            try session.setActive(true)
        } catch {
            onLog?(CWL("画中画音频会话准备失败：{1}", [String(describing: error.localizedDescription)]))
        }
        #endif
    }

    private func setStartDeadline(after delay: TimeInterval, message: String) {
        cancelStartDeadline()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isActive else { return }
            self.clearStartState()
            self.onLog?(message + "；" + self.readinessDescription)
            self.onFailure?()
        }
        startDeadline = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelStartDeadline() {
        startDeadline?.cancel()
        startDeadline = nil
    }

    private func clearStartState() {
        waitingForReadiness = false
        awaitingSystemStart = false
        isStarting = false
        cancelStartDeadline()
    }

    func stop() {
        acceptsStarts = false
        setAutomatic(false)
        clearStartState()
        if isActive { controller?.stopPictureInPicture() }
    }

    /// CarPlay 会话整段重建之后，小窗会留着重建前的那一帧（下半截黑），
    /// 或者干脆停在黑屏。把画中画整个收掉，等新会话首帧到了再开一次，
    /// 系统会按新画面的比例重新建窗，内容也跟着刷新。
    func recycleAfterSessionRestart() {
        guard isActive || isStarting || awaitingSystemStart else { return }
        onLog?(CWL("会话重建：收起旧画中画，等新画面到了再开"))
        acceptsStarts = false
        clearStartState()
        awaitingSystemStart = false
        if isActive || isStarting { controller?.stopPictureInPicture() }
    }

}

extension CarPlayPictureInPicture: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        guard acceptsStarts else { return }
        waitingForReadiness = false
        awaitingSystemStart = false
        isStarting = true
        setStartDeadline(after: 4, message: CWL("系统画中画 4 秒内没有启动"))
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        clearStartState()
        guard acceptsStarts else {
            pictureInPictureController.stopPictureInPicture()
            return
        }
        // 已经回到 App 才起来的小窗直接收掉，避免和首页车图重复。
        if UIApplication.shared.applicationState == .active {
            onLog?(CWL("回到 App，自动收起画中画"))
            pictureInPictureController.stopPictureInPicture()
            return
        }
        onLog?(CWL("系统画中画已开启（源 {1}）", [surface.geometryDescription]))
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        clearStartState()
        guard acceptsStarts else { return }
        onLog?(CWL("系统画中画启动失败：{1}", [String(describing: error.localizedDescription)]))
        onFailure?()
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        clearStartState()
        guard acceptsStarts else { return }
        onLog?(CWL("系统画中画已关闭"))
        onStopped?()
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        onRestore?()
        completionHandler(true)
    }
}

extension CarPlayPictureInPicture: AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    setPlaying playing: Bool) {
        // CarPlay is a live stream and cannot be paused independently.
    }

    func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        false
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    didTransitionToRenderSize newRenderSize: CMVideoDimensions) {
        // 系统真正给小窗分配的画面尺寸：比例和画面不一致，就会出现上下黑边。
        let ratio = CGFloat(newRenderSize.width) / CGFloat(max(newRenderSize.height, 1))
        let window = "\(newRenderSize.width)×\(newRenderSize.height) 比例 " + String(format: "%.2f", ratio)
        onLog?(CWL("系统画中画窗口 {1}；源 {2}", [window, surface.geometryDescription]))
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    skipByInterval skipInterval: CMTime,
                                    completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }
}
