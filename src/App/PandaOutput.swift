import AVFoundation
import CoreImage
import Foundation
import UIKit
import VideoToolbox

/// Siri / 系统导航会把音频会话接管走：编码器被系统收掉（-12903）、音频路由抖动、
/// CarPlay 源头停帧能拖 40 秒才被拆会话。这里一发现音频被接管就先自己降档
/// （10 fps / 800 kbps），把编码余量让出来，尽量别被整条掐断。
final class MediaPressureGuard {
    static let shared = MediaPressureGuard()
    private let lock = NSLock()
    private var until: Double = 0
    private var fps: Int = 0
    private var observers: [NSObjectProtocol] = []
    private var onLog: ((String) -> Void)?

    func start(log: ((String) -> Void)? = nil) {
        if let log { onLog = log }
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
                let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
                let reason = AVAudioSession.RouteChangeReason(rawValue: raw)
                // 只有「分类变化」才代表 Siri/导航真正接管了音频；
                // 车机蓝牙 A2DP 上下线也会发路由变化，那种不能降画质（否则画面忽糊忽清）。
                guard reason == .categoryChange else { return }
                self?.hold(30, fps: 12, reason: "音频被系统接管（Siri/导航）")
            },
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
                self?.hold(60, fps: 10, reason: "音频被系统打断")
            }
        ]
    }

    var isUnderPressure: Bool {
        lock.lock(); defer { lock.unlock() }
        return ProcessInfo.processInfo.systemUptime < until
    }

    /// 保护期该按多少帧送（0 表示不在保护期）。导航接管 12 fps，音频被整个打断 10 fps。
    var pressureFPS: Int {
        lock.lock(); defer { lock.unlock() }
        switch ProcessInfo.processInfo.thermalState {
        case .critical: return 15
        case .serious: return 20
        default: break
        }
        return ProcessInfo.processInfo.systemUptime < until ? fps : 0
    }

    func hold(_ seconds: Double, fps newFPS: Int, reason: String) {
        lock.lock()
        let now = ProcessInfo.processInfo.systemUptime
        let already = now < until
        // 已经在保护期里就取更保守的那档（导航播报中途被完全打断 → 掉到 10 fps）。
        let effective = already ? min(fps, newFPS) : newFPS
        fps = effective
        until = max(until, now + seconds)
        lock.unlock()
        guard !already else { return }
        onLog?("检测到\(reason)：先降到 \(effective) fps / 800 kbps 保画面，稍后自动回升")
    }
}

/// 熊猫仪表（HUName 形如 CFMOTO-xxxxxx）的输出规格。
/// 仪表原生像素：5 寸 800×386，6.2 寸 1024×515；H.264 4:2:0 要求偶数，
/// 1024×515 按 1024×516 编码，协议里回给仪表的就是实际编码尺寸。
struct PandaProfile: Equatable {
    let width: Int
    let height: Int
    let fps: Int
    let bitrate: Int
    let label: String

    static let fiveInch = PandaProfile(width: 800, height: 386, fps: 30, bitrate: 3_500_000, label: "熊猫 5 寸")
    static let sixInch = PandaProfile(width: 1024, height: 515, fps: 30, bitrate: 4_500_000, label: "熊猫 8 寸")

    var encodeWidth: Int { width - width % 2 }
    var encodeHeight: Int { height % 2 == 0 ? height : height + 1 }
    var title: String { "\(width)×\(height)" }

    /// 仪表在 PXC 媒体配置里报的尺寸按 16 对齐（800×386 → 800×384，1024×515 → 1024×512）。
    var pxcWidth: Int { width & ~0xF }
    var pxcHeight: Int { height & ~0xF }
}

/// 投屏链路统一接口：车机回连 PXC 模式（PxcConnection）。
/// PandaOutput 只认这个接口，切链路不动上面的取帧/编码/推流逻辑。
protocol PandaCastLink: AnyObject {
    var onTouch: ((Int, Double, Double, Bool) -> Void)? { get set }
    var onInput: ((PandaInputEvent) -> Void)? { get set }
    var onVideoLost: (() -> Void)? { get set }
    var needsHardRestart: Bool { get }
    /// 真倒车刚回来（45 秒内）：这时候断链不再重试，直接整段重建 CarPlay。
    var recentlyReturnedFromReverse: Bool { get }
    /// 倒车回来车机一直不拉帧：画面卡住，直接整段重建 CarPlay。
    var stalledAfterReverseReturn: Bool { get }
    var mediaSize: PxcConnection.MediaSize { get }
    /// 车机是否已经认过身份并回过采集配置（握手真的成功了，只是可选通道没来）。
    var isHandshakeComplete: Bool { get }
    func start(watchdog: TimeInterval) throws
    func close()
    func checkHealth() throws
    func isReversing() -> Bool
    func hasVideoChannel() -> Bool
    func isPushMode() -> Bool
    func takeForceKeyframe() -> Bool
    func waitForH264Request() throws
    @discardableResult func sendH264(_ data: Data, dropIfBusy: Bool) throws -> Bool
}

/// 熊猫仪表投屏输出：把 CarPlay 的 H.264 解回像素，缩放成仪表尺寸重新编码，
/// 再按仪表逐帧请求（PXC 协议，10920/10921/10922）送过去。
/// 握手、身份、SN 校验、媒体配置全部由 PxcConnection 负责。
final class PandaOutput {
    private let queue: DispatchQueue
    private var session: Session?

    // 自动重连：车机会在 4 秒左右主动拆会话，拆了立刻重新拉起来，用户侧只看到一次很短的停顿。
    private var wantsRun = false
    private var restartScheduled = false
    private var savedLocal = ""
    private var savedTargets: [String] = ["192.168.0.1"]
    private var savedPhone: TailingPhoneInfo?
    private var savedProfile: PandaProfile = .sixInch
    private var savedState: ((String) -> Void)?
    private var savedLog: ((String) -> Void)?
    private var savedTouch: ((Int, Double, Double, Bool) -> Void)?
    private var savedInput: ((PandaInputEvent) -> Void)?
    private var savedKeyframe: (() -> Void)?
    private var savedStallRestart: ((String) -> Void)?

    init(name: String = "cfmoto") {
        queue = DispatchQueue(label: "guodutongxun.\(name)", qos: .userInitiated)
    }

    deinit { stop() }

    func start(localAddress: String, targetAddresses: [String], phone: TailingPhoneInfo, profile: PandaProfile,
               onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
               onInput: ((PandaInputEvent) -> Void)? = nil,
               onCarTouch: ((Int, Double, Double, Bool) -> Void)? = nil,
               onStallRestart: ((String) -> Void)? = nil,
               requestKeyframe: @escaping () -> Void) {
        stop()
        savedLocal = localAddress
        savedTargets = targetAddresses
        savedPhone = phone
        savedProfile = profile
        savedState = onState
        savedLog = onLog
        savedInput = onInput
        savedTouch = onCarTouch
        savedKeyframe = requestKeyframe
        savedStallRestart = onStallRestart
        wantsRun = true
        // 压力保护的观察者必须真的装上：以前 start() 从没人调用，
        // pressureFPS 永远靠热状态、Siri/导航接管降档从未生效。
        MediaPressureGuard.shared.start(log: onLog)
        begin()
    }

    private func begin() {
        guard wantsRun, let phone = savedPhone else { return }
        let next = Session(queue: queue, localAddress: savedLocal, targetAddresses: savedTargets,
                           phone: phone, profile: savedProfile,
                           onState: savedState ?? { _ in }, onLog: savedLog ?? { _ in },
                           onCarTouch: savedTouch,
                           onInput: savedInput,
                           onFailure: { [weak self] in
                               self?.queue.async { [weak self] in
                                   self?.consecutiveFailures += 1
                                   self?.scheduleRelaunch()
                               }
                           },
                           onReady: { [weak self] in
                               self?.queue.async { [weak self] in
                                   self?.relaunchDelay = 0.3
                                   self?.consecutiveFailures = 0
                               }
                           },
                           onStallRestart: savedStallRestart,
                           requestKeyframe: savedKeyframe ?? {})
        session = next
        next.start()
    }

    private var relaunchDelay: TimeInterval = 0.3
    private var relaunchGeneration = 0
    /// 连续几次没连上就算「自己救不回来了」——下车回来/倒车之后，车机常常已经换了会话，
    /// 光重连亿连没用，必须像手动关一次 CarPlay 那样整段重建。
    private var consecutiveFailures = 0
    private var lastEscalation = Date.distantPast

    private func scheduleRelaunch() {
        queue.async { [self] in
            guard wantsRun else { return }
            // 只试 1 次重连（约 0.3 秒后再拉一次）：还不成功就按「手动关掉 CarPlay
            // 再重开」的路子整段重建，不再空耗 3 次。30 秒冷却，避免挪车反复挂挡时不停重启。
            if consecutiveFailures >= 2, Date().timeIntervalSince(lastEscalation) >= 30, let escalate = savedStallRestart {
                lastEscalation = Date()
                consecutiveFailures = 0
                relaunchDelay = 0.3
                savedLog?("\(savedProfile.label)重连 1 次失败，自动关掉 CarPlay 再重开（等同手动切换）")
                DispatchQueue.main.async { escalate("重连 1 次失败，自动关掉再重开 CarPlay") }
                return
            }
            restartScheduled = true
            let delay = relaunchDelay
            relaunchDelay = min(relaunchDelay * 2, 3)
            relaunchGeneration += 1
            let generation = relaunchGeneration
            savedLog?("\(savedProfile.label)链路断开，\(String(format: "%.1f", delay)) 秒后自动重连")
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                self.queue.async { [self] in
                    restartScheduled = false
                    guard wantsRun, generation == relaunchGeneration else { return }
                    // 先把上一轮会话彻底关掉（监听端口要立刻释放），再起新的，否则新会话
                    // 绑 10922 会撞 EADDRINUSE，一路空转黑屏。
                    let previous = session
                    session = nil
                    previous?.cancel()
                    previous?.close()
                    begin()
                }
            }
        }
    }

    private var loggedHEVC = false
    func append(_ data: Data, codec: VideoCodec, keyframe: Bool) {
        guard codec == .h264 else {
            if !loggedHEVC { loggedHEVC = true; savedLog?("协商出 HEVC，车机链路只支持 H.264，已丢弃并请求重新协商") }
            savedKeyframe?(); return
        }
        session?.append(data, keyframe: keyframe)
    }

    func stop() {
        wantsRun = false
        // 作废掉已经排上的自动重连，别让它在 CarPlay 重建时抢 10920/10921/10922。
        relaunchGeneration += 1
        restartScheduled = false
        guard let previous = session else { return }
        session = nil
        previous.cancel()
        queue.async { previous.close() }
    }

    private final class Session: @unchecked Sendable {
        let queue: DispatchQueue
        let profile: PandaProfile
        let onState: (String) -> Void
        let onLog: (String) -> Void
        let requestKeyframe: () -> Void
        let onFailure: () -> Void
        private let stallRestart: ((String) -> Void)?
        private let lock = NSLock()
        private var cancelled = false
        private var acceptingFrames = true
        private var queued = 0
        private var skipping = false
        private var decoded: CVPixelBuffer?
        private var decodeError: Error?
        private var encoded: Result<H264EncodedFrame, Error>?

        private var encodeWidth: Int
        private var encodeHeight: Int
        /// 已经和车机谈成媒体通道（说明画面真的拉开过）。
        /// 只有这种「本来好好的、突然断了」才值得整段重启；压根没连上就重启只会空转。
        private var mediaReady = false
        /// 车机真正显示的高度（协商结果，这台 1.2 车机是 498）。
        /// 编码高度会补到 16 的整数倍，多出来的行留在最下面、不在可视区里。
        private var displayHeight = 0
        private var encodeFPS: Int
        private var encodeBitrate: Int
        private var link: PandaCastLink
        private let localAddress: String
        private let targetAddresses: [String]
        private let touchHook: ((Int, Double, Double, Bool) -> Void)?
        private let keyframeHook: () -> Void
        private var decoder: TailingH264Decoder?
        private var encoder: H264Encoder?
        private var parameters = VideoParameterSets(codec: .h264)
        private var waitingForIDR = true
        private var latest: CVPixelBuffer?
        /// 每来一帧新画面就加一，用来区分「车机拉的这一下有没有新内容」。
        private var latestStamp = 0
        /// 这帧画面是什么时候从 CarPlay 解出来的，用来算它在我们手里等了多久。
        private var latestArrival: Double = 0
        private var decodedAt: Double = 0
        private var decodedGaps: [Double] = []
        private var decodedCount = 0
        // 原来用软件渲染（useSoftwareRenderer）在 30 帧下直接把内存和 CPU 顶满，改成 GPU 渲染。
        private lazy var compositor = CIContext(options: [.cacheIntermediates: false])
        private var scalerPool: CVPixelBufferPool?
        /// 只在第一次适配时打一条「CarPlay 画面尺寸 → 编码尺寸」，用来核对 iOS 16/17 底部溢出。
        private var loggedFit = false
        private var scalerPoolKey = ""
        private var lastKeyframe = -Double.infinity
        /// 正常码率（降档前的值），保护期结束后要能还原
        private var normalBitrate = 3_500_000
        private var inPressure = false
    private var inPressureFPS = 0
        private var lastSentUptime: Double = 0
        /// 独立停帧看门狗：主循环会卡在 waitForH264Request（最长 10 秒），
        /// 靠它才能做到「CarPlay 一停数据就立刻整段重启」。
        private var stallWatchdog: DispatchSourceTimer?
        private var appStateObservers: [NSObjectProtocol] = []
        private var stallReported = false
        /// 编码器被系统回收（-12903）后置位：后台不再反复重建 VTCompressionSession，
        /// 回到前台的下一帧才重建并强制关键帧。只在 encode 所在的 queue 上读写。
        private var encoderNeedsRebuild = false
        /// App 是否在前台：看门狗（主队列）每 0.5 秒刷新，encode（queue）读，统一走 lock。
        private var appIsActive = true
        /// 以下两个只在看门狗的主队列回调里读写：记录刚从后台/锁屏回来，
        /// 回前台后给 5 秒宽限等 CarPlay 关键帧，宽限内不判定停帧。
        private var appWasBackground = false
        private var foregroundGraceUntil: Double = 0
        /// 最近一次从 CarPlay 收到视频数据的时刻。
        /// 看门狗必须看这个，不能看「解出来的画面」——后台/锁屏时 VideoToolbox 解码器会被收走
        /// （-12903），画面解不出来但数据一直在来，按画面判定就会把好链路误杀，反复重启。
        private var lastDataUptime: Double = 0
        private var lastCodecFailure = -Double.infinity
        /// 后台/编码器被回收时用来保活的最后一帧：新帧编不出来就重发它，车机不会因为拉不到帧拆链路。
        private var lastGoodFrame: H264EncodedFrame?
        private var frozenNotice = false
        /// 后台零转码直通队列：源 CarPlay H.264 原始访问单元（Annex-B）。
        /// 后台/锁屏时 VideoToolbox 解码+编码都被系统回收（-12903），转码链路必然冻屏；
        /// 源画布与车机同为 1024×496，直通原码流绕开编解码器，后台画面继续动。
        private var rawQueue: [(data: Data, keyframe: Bool)] = []
        private var passthroughNotice = false
        private var passthroughPrimed = false
        /// 源流最近的 SPS/PPS（append 在关键帧上吸收，lock 保护）：
        /// 直通 priming 时拼到 IDR 前面，车机解码器才有参数可依。
        private var rawParameterSets = VideoParameterSets(codec: .h264)
        private var primingWaitLogged = false
        private var status = ""
        private let onReady: () -> Void

        init(queue: DispatchQueue, localAddress: String, targetAddresses: [String], phone: TailingPhoneInfo,
             profile: PandaProfile, onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
             onCarTouch: ((Int, Double, Double, Bool) -> Void)?,
             onInput: ((PandaInputEvent) -> Void)?,
             onFailure: @escaping () -> Void,
             onReady: @escaping () -> Void = {},
             onStallRestart: ((String) -> Void)? = nil,
             requestKeyframe: @escaping () -> Void) {
            self.stallRestart = onStallRestart
            self.queue = queue
            self.profile = profile
            self.encodeWidth = profile.pxcWidth
            self.encodeHeight = profile.pxcHeight
            self.encodeFPS = profile.fps
            self.encodeBitrate = profile.bitrate
            self.link = PxcConnection(localIP: localAddress, targets: targetAddresses,
                                      phone: phone, dashboard: profile.label, log: onLog)
            self.localAddress = localAddress
            self.targetAddresses = targetAddresses
            self.touchHook = onCarTouch
            self.keyframeHook = requestKeyframe
            self.onState = onState
            self.onLog = onLog
            self.onFailure = onFailure
            self.onReady = onReady
            self.requestKeyframe = requestKeyframe
            self.link.onInput = onInput
            self.link.onTouch = onInput == nil ? onCarTouch : nil
            self.link.onVideoLost = requestKeyframe
        }

        func start() {
            report("正在连接\(profile.label)仪表…")
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                do {
                    do {
                        // 回连模式：手机监听 10920/10921/10922，等车机连回来（1.2 / 1.6 硬件走这条）。
                        // 12 秒还没等到车机，就说明这台车机不走回连，换成主动连车机的兼容模式。
                        try link.start(watchdog: 12)
                    } catch {
                        guard active else { return }
                        // 车机已经认过身份、回过采集配置，就说明握手是成功的，只是 10920/开流
                        // 这种可选步骤没来。这时候绝不能把链路关掉去试兼容模式——那等于自己把
                        // 唯一能用的一条拆了，现象就是「刚连上就断」。
                        if link.isHandshakeComplete {
                            onLog("\(profile.label)等可选通道超时，但握手已完成：继续用现有链路（不切兼容模式）")
                        } else {
                            onLog("\(profile.label)车机没有回连（\(error.localizedDescription)），切成手机主动连车机的兼容模式（1.4 硬件）")
                            let currentInput = self.link.onInput
                            link.close()
                            let compat = EcpLink(targets: targetAddresses, dashboard: profile.label, log: onLog)
                            compat.onInput = currentInput
                            compat.onTouch = currentInput == nil ? touchHook : nil
                            compat.onVideoLost = keyframeHook
                            self.link = compat
                            try compat.start()
                        }
                    }
                    guard active else { return }
                    onReady()
                    // 车机把整幅编码画面（512 行）都铺进它的可视区。所以只有一个办法能「整屏铺满
                    // 又不出补丁带」：编码高度按 16 补齐（500→512），并且把画面整幅拉满 512 行，
                    // 每一行都是真实像素——不再留 12 行补边，也不再拿最后一行去延展（那就是「修补带」）。
                    // 代价是纵向被拉伸 2.4%，肉眼基本看不出。
                    let size = link.mediaSize
                    encodeWidth = Self.even(size.width)
                    encodeHeight = Self.padded16(size.height)
                    displayHeight = encodeHeight
                    encodeFPS = min(max(15, size.fps), 30)
                    // 清晰度优先：原来按 0.09 bit/pixel 算出来只有 1.5 Mbps（1024×498@30 约 0.098
                    // bit/像素），静态够用，一滑动整屏都在动就会严重糊一下。现在给到 0.22 bit/pixel，
                    // 下限 3.5 Mbps，上限仍取 profile 码率（车机自己报过 4 Mbps，吃得下）。
                    let budget = Int(Double(encodeWidth * encodeHeight) * Double(encodeFPS) * 0.22)
                    encodeBitrate = min(profile.bitrate, max(3_500_000, budget))
                    normalBitrate = encodeBitrate
                    mediaReady = true
                    startStallWatchdog()
                    onLog("\(profile.label)自适应画面：编码 \(encodeWidth)×\(encodeHeight)@\(encodeFPS) 码率 \(encodeBitrate / 1000) kbps（车机协商 \(size.width)×\(size.height)@\(size.fps)，整幅铺满 \(encodeHeight) 行，无补边）")
                    report("仪表已连接，等待 CarPlay 画面…")
                    var first = true
                    // 177 试过「没有新帧就空答」，车机直接黑屏：它每次拉帧收到空就停解码。
                    // 所以这里保留一拉一帧，改为把每段的耗时打出来，先定位时间花在哪。
                    var encodeTimes: [Double] = []
                    var ageTimes: [Double] = []
                    var sendTimes: [Double] = []
                    var sentCount = 0
                    while active {
                        try link.checkHealth()
                        // 一被系统接管音频（Siri、导航播报）就先把画质降下来：等编码器被收干
                        // （-12903）就来不及了，那时只能眼睁睁看着它卡 40 秒再断。
                        let pressureFPS = MediaPressureGuard.shared.pressureFPS
                        let pressure = pressureFPS > 0
                        if pressure != inPressure || (pressure && pressureFPS != inPressureFPS) {
                            let switched = pressure && inPressure && pressureFPS != inPressureFPS
                            inPressure = pressure
                            inPressureFPS = pressureFPS
                            lock.withLock {
                                encoder = nil
                                lastKeyframe = -Double.infinity
                            }
                            encodeBitrate = pressure ? min(normalBitrate, 800_000) : normalBitrate
                            if switched {
                                onLog("\(profile.label)保护档调整：\(encodeWidth)×\(encodeHeight)@\(pressureFPS) 码率 \(encodeBitrate / 1000) kbps")
                            }
                            onLog(pressure
                                ? "\(profile.label)进入低画质保护：\(encodeWidth)×\(encodeHeight)@\(pressureFPS) 码率 \(encodeBitrate / 1000) kbps（Siri 说完自动回升）"
                                : "\(profile.label)低画质保护结束：回到 \(encodeWidth)×\(encodeHeight)@\(encodeFPS) 码率 \(encodeBitrate / 1000) kbps")
                        }
                        // 保护期按档位帧率送帧（导航 12 fps / 被打断 10 fps），编码器压力小得多，就不容易被系统掐掉。
                        if pressure, ProcessInfo.processInfo.systemUptime - lastSentUptime < 1.0 / Double(max(pressureFPS, 1)) - 0.002 {
                            Thread.sleep(forTimeInterval: 0.02)
                            continue
                        }
                        // 倒车回来车机一直不拉帧（画面卡在后视/自己的界面）：推帧没用，抛错交给上层整段重开。
                        if link.stalledAfterReverseReturn, !link.isReversing() {
                            throw TailingError.timeout("倒车回来车机一直不拉帧")
                        }
                        // 倒车/切走期间车机不拉帧：不要继续编码，也不要因为写失败把链路判死。
                        if link.isReversing() {
                            Thread.sleep(forTimeInterval: 0.1)
                            continue
                        }
                        // 车机把 10920 关了（切回主页/离开投屏页）时先别编码，等它回连，
                        // 这样不会因为写帧失败把整条链路拆掉、重握手黑屏。
                        if !link.hasVideoChannel() {
                            Thread.sleep(forTimeInterval: 0.1)
                            continue
                        }
                        // 直通只看是否真后台。以前 encoderNeedsRebuild 也进直通，
                        // 而该标记只在 encode() 重建时清除——前台被回收后永远直通、
                        // 永不重建，自锁。现在前台 encoderNeedsRebuild 落到下面
                        // encode 路径重建；后台才直通。
                        var inBackground = !lock.withLock { appIsActive }
                        let arrival = queue.sync { latest == nil ? nil : latestArrival }
                        // latest 为 nil（还没解出过画面就进后台）时后台直通照样要能进：
                        // 直通送的是源原始帧，不依赖解码结果。
                        if !inBackground, arrival == nil { Thread.sleep(forTimeInterval: 0.05); continue }
                        let forceKey = link.takeForceKeyframe()
                        // 纯请求驱动：车机拉一帧才发一帧，不再自己按 1/fps 卡时间戳。
                        do {
                            try link.waitForH264Request()
                        } catch TailingError.timeout {
                            // 车机切回自己的页面、暂时不拉帧，不是故障：保持心跳等它回来，
                            // 不拆链路、不重连，否则就是用户看到的「过一会卡住、然后断连」。
                            continue
                        }
                        if !link.hasVideoChannel() { continue }
                        // 等拉帧最长 10 秒，期间前后台可能已切换，按现在的状态判。
                        inBackground = !lock.withLock { appIsActive }
                        // 后台/锁屏：零转码直通源 H.264，不走解码+编码。
                        if inBackground {
                            if !passthroughNotice {
                                // 切流必须从带 SPS/PPS 的关键帧开始，否则车机解码器参数对不上会花屏/冻屏。
                                passthroughNotice = true
                                passthroughPrimed = false
                                primingWaitLogged = false
                                lock.withLock { rawQueue.removeAll() }
                                requestKeyframe()
                                onLog("\(profile.label)后台零转码直通源 H.264（绕开被系统回收的编解码器），等关键帧切流")
                            } else if forceKey {
                                // 车机在直通中主动要关键帧（解码器已重置）：重置 priming、
                                // 清积压、向源头要 IDR，下一帧带 SPS/PPS 重新切流，
                                // 不能继续送依赖旧参考帧的 P 帧。
                                passthroughPrimed = false
                                primingWaitLogged = false
                                lock.withLock { rawQueue.removeAll() }
                                requestKeyframe()
                                onLog("\(profile.label)直通中车机请求关键帧：重置 priming，等源 IDR 带参数集重切")
                            }
                            var droppedBacklog = false
                            let raw: (data: Data, keyframe: Bool)? = lock.withLock {
                                guard !rawQueue.isEmpty else { return nil }
                                // 积压丢旧：拉帧慢于源帧率时队列只会越积越旧，
                                // 跳到最新关键帧（IDR 可独立解），延迟回到一帧内。
                                if rawQueue.count > 45 {
                                    if let idx = rawQueue.lastIndex(where: { $0.keyframe }), idx > 0 {
                                        rawQueue.removeFirst(idx)
                                        passthroughPrimed = false
                                    } else if rawQueue.count > 90 {
                                        // 没有可用关键帧的积压全是依赖帧，留着也解不了。
                                        rawQueue.removeAll()
                                        passthroughPrimed = false
                                        droppedBacklog = true
                                        return nil
                                    }
                                }
                                if !passthroughPrimed {
                                    guard let idx = rawQueue.firstIndex(where: { $0.keyframe }) else {
                                        rawQueue.removeAll(); return nil
                                    }
                                    rawQueue.removeFirst(idx)
                                }
                                return rawQueue.removeFirst()
                            }
                            if droppedBacklog { requestKeyframe() }
                            if let raw {
                                // priming 第一帧拼 SPS/PPS 参数集；参数集凑不齐就等
                                // 下一个带参数集的 IDR，不把裸 IDR 喂给没参数的解码器。
                                let payload = passthroughPrimed ? raw.data : primedPayload(raw.data)
                                guard let payload else {
                                    if !primingWaitLogged {
                                        primingWaitLogged = true
                                        onLog("\(profile.label)直通 priming 缺 SPS/PPS，等源头带参数集的关键帧")
                                    }
                                    requestKeyframe()
                                    Thread.sleep(forTimeInterval: 0.05)
                                    continue
                                }
                                passthroughPrimed = true
                                primingWaitLogged = false
                                try link.sendH264(payload, dropIfBusy: link.isPushMode())
                                lastSentUptime = ProcessInfo.processInfo.systemUptime
                                first = false
                                continue
                            }
                            // priming/等帧期间绝不混送转码冻结帧：两条流参数集不同，
                            // 混送会把车机解码器打花且 priming 状态对不上。宁可这一拉
                            // 不答、等源 IDR（车机下一次拉帧再送）。
                            Thread.sleep(forTimeInterval: 0.05)
                            continue
                        }
                        if passthroughNotice {
                            passthroughNotice = false
                            passthroughPrimed = false
                            lock.withLock { rawQueue.removeAll() }
                            // 退出直通强制编码 IDR：车机解码器还停在源流参数上，
                            // 转码第一帧必须是带新参数集的关键帧，不能是 P 帧。
                            first = true
                            requestKeyframe()
                            onLog("\(profile.label)回到前台：退出直通，恢复转码并强制编码 IDR")
                        }
                        guard let arrival else { Thread.sleep(forTimeInterval: 0.05); continue }
                        // 等拉帧期间 latest 一直在更新，帧龄必须按等待结束后的最新帧算，
                        // 否则通道断开几秒的等待会被误报成帧积压（日志峰值 8 秒即此）。
                        var freshArrival = queue.sync { latest == nil ? nil : latestArrival }
                        // 最新帧也已超过 150ms 说明源画面停了：丢弃旧帧等新帧（最多 100ms），
                        // 恢复时强制关键帧，避免把几秒前的画面送到车机造成触控跟手感丢失。
                        var staleWaited = 0.0
                        while let fa = freshArrival, (ProcessInfo.processInfo.systemUptime - fa) > 0.15, staleWaited < 0.1, active {
                            Thread.sleep(forTimeInterval: 0.01); staleWaited += 0.01
                            freshArrival = queue.sync { latest == nil ? nil : latestArrival }
                        }
                        let staleDropped = freshArrival.map { (ProcessInfo.processInfo.systemUptime - $0) > 0.15 } ?? false
                        // 主动推帧模式：车机不拉 114 了，我们按 30 帧自己往前推。
                        let pushing = link.isPushMode()
                        if pushing { Thread.sleep(forTimeInterval: 0.033) }
                        guard active else { break }
                        let encodeStarted = ProcessInfo.processInfo.systemUptime
                        let result = queue.sync { () -> H264EncodedFrame? in
                            autoreleasepool {
                                guard active, let image = latest else { return nil }
                                return encode(image, at: ProcessInfo.processInfo.systemUptime,
                                              forceKeyframe: first || forceKey || staleDropped)
                            }
                        }
                        let encodeMs = (ProcessInfo.processInfo.systemUptime - encodeStarted) * 1000
                        // 这一帧从 CarPlay 解出来到现在过了多久，就是它在我们手里积压的时间。
                        let ageMs = (ProcessInfo.processInfo.systemUptime - (freshArrival ?? arrival)) * 1000
                        guard let result else {
                            // 仪表已经拉帧，这里保留请求，等一帧可编码画面用关键帧补上。
                            var recovered: H264EncodedFrame?
                            for _ in 0..<20 where active && recovered == nil && link.hasVideoChannel() {
                                Thread.sleep(forTimeInterval: 0.05)
                                recovered = queue.sync {
                                    autoreleasepool {
                                        guard let image = latest else { return nil }
                                        return encode(image, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: true)
                                    }
                                }
                            }
                            if recovered == nil, let frozen = lock.withLock({ lastGoodFrame }) {
                                // 回到桌面/后台时 VideoToolbox 会被系统收走（-12903），编不出新帧。
                                // 这时继续重发最后一帧：画面冻结，但车机拉得到帧，不会拆 10920/10921 链路。
                                if !frozenNotice {
                                    onLog("\(profile.label)后台编不出新帧，改为重发上一帧保持投屏（画面暂时冻结）")
                                    frozenNotice = true
                                }
                                try link.sendH264(frozen.data, dropIfBusy: link.isPushMode())
                                lastSentUptime = ProcessInfo.processInfo.systemUptime
                                first = false
                                continue
                            }
                            guard let recovered else { throw TailingError.timeout("等待 H.264 编码画面") }
                            try link.sendH264(recovered.data, dropIfBusy: link.isPushMode())
                            first = false
                            report("正在投屏 · \(profile.title) · H.264")
                            continue
                        }
                        try link.sendH264(result.data, dropIfBusy: link.isPushMode())
                        lastSentUptime = ProcessInfo.processInfo.systemUptime
                        sentCount += 1
                        encodeTimes.append(encodeMs)
                        ageTimes.append(ageMs)
                        sendTimes.append((ProcessInfo.processInfo.systemUptime - encodeStarted) * 1000)
                        if sentCount % 300 == 0 {
                            let e = encodeTimes.sorted(); let t = sendTimes.sorted(); let a = ageTimes.sorted()
                            onLog("\(profile.label)送帧耗时：编码 \(Int(e[e.count / 2].rounded()))ms（最大 \(Int((e.last ?? 0).rounded()))ms）· 拉帧到发出 \(Int(t[t.count / 2].rounded()))ms（最大 \(Int((t.last ?? 0).rounded()))ms）· 帧积压 \(Int(a[a.count / 2].rounded()))ms（最大 \(Int((a.last ?? 0).rounded()))ms）")
                            encodeTimes.removeAll(); sendTimes.removeAll(); ageTimes.removeAll()
                        }
                        first = false
                        report("正在投屏 · \(profile.title) · H.264")
                    }
                } catch {
                    if active {
                        onLog("\(profile.label)输出失败：\(error.localizedDescription)")
                        report("\(profile.label)连接失败：\(error.localizedDescription)")
                        // 画面断联（倒车、切屏、车机拆链路）一律不再自己重连一次：
                        // 实测重连亿连基本是 10922 一接上就被车机关掉，白耗十几秒还是黑屏。
                        // 直接交给上层「关掉 CarPlay 再打开」，把画面整段重新拉起来。
                        let reverseRelated = link.needsHardRestart || link.recentlyReturnedFromReverse
                            || link.stalledAfterReverseReturn || link.isReversing()
                        let reason = reverseRelated
                            ? "倒车后断画面（\(error.localizedDescription)），不重试，直接重启"
                            : "画面断联（\(error.localizedDescription)），不重试，直接重启"
                        onLog("\(profile.label)\(reason)")
                        if mediaReady, let stallRestart {
                            DispatchQueue.main.async { stallRestart(reason) }
                        } else {
                            onFailure()
                        }
                    }
                }
                link.close()
                queue.async { [self] in close() }
            }
        }

        private var active: Bool { lock.withLock { !cancelled } }

        /// 向上补到 16 的整数倍（H.264 整宏块），只补不满 3% 的那点零头；差值大就原样返回。
        /// H.264 4:2:0 只要宽高是偶数。
        static func even(_ value: Int) -> Int {
            guard value > 0 else { return value }
            return value - value % 2
        }

        /// 高度按 16 补齐（500→512）：补齐后整幅拉满，每行都是真实像素，不留补边带。
        static func padded16(_ value: Int) -> Int {
            guard value > 0 else { return value }
            let pad = (16 - value % 16) % 16
            return value + pad
        }

        /// priming 载荷：IDR 前拼齐缺失的 SPS/PPS。帧里已带的不重复拼；
        /// 本地也没存到参数集时返回 nil，调用方等下一个关键帧。
        private func primedPayload(_ data: Data) -> Data? {
            let sets = lock.withLock { rawParameterSets }
            // 按 Annex-B 结构解析判有无参数集，不能在载荷里搜起始码字节
            // （slice 数据里会出现假起始码，误判已带 SPS 就不拼了）。
            guard let units = try? AnnexB.units(in: data) else { return nil }
            let hasSPS = units.contains { VideoCodec.h264.parameterSet($0) == .sps }
            let hasPPS = units.contains { VideoCodec.h264.parameterSet($0) == .pps }
            var prefix = Data()
            if !hasSPS {
                guard let sps = sets.sps else { return nil }
                prefix.append(contentsOf: [0, 0, 0, 1]); prefix.append(sps)
            }
            if !hasPPS {
                guard let pps = sets.pps else { return nil }
                prefix.append(contentsOf: [0, 0, 0, 1]); prefix.append(pps)
            }
            return prefix.isEmpty ? data : prefix + data
        }

        func cancel() { lock.withLock { cancelled = true }; link.close() }

        func append(_ data: Data, keyframe: Bool) {
            // 关键帧上吸收 SPS/PPS 供直通 priming 拼接。后台跳过 decode 后
            // parameters 不再更新，这份必须在 append 独立维护。
            if keyframe, let units = try? AnnexB.units(in: data) {
                lock.withLock { for unit in units { rawParameterSets.absorb(unit) } }
            }
            let (accepted, needsKeyframe) = lock.withLock {
                guard !cancelled, acceptingFrames else { return (false, false) }
                // 后台跳过 decode：解码器已被系统回收，排队只会积压、触发
                // skipping 丢帧，还和直通抢 CPU。源帧走 rawQueue 直通即可。
                guard appIsActive else { return (false, false) }
                if queued >= 6 {
                    let request = !skipping
                    skipping = true
                    return (false, request)
                }
                guard !skipping || keyframe else { return (false, false) }
                skipping = false
                queued += 1
                return (true, false)
            }
            if needsKeyframe { requestKeyframe() }
            // 直通队列独立于解码积压：后台解码器失效时 queued 会满、skipping 丢帧，
            // 若 raw 也跟着丢，后台直通就没帧可送。先入直通队列再判解码接受。
            let now = ProcessInfo.processInfo.systemUptime
            var droppedBacklog = false
            lock.withLock {
                guard !cancelled, acceptingFrames else { return }
                lastDataUptime = now
                rawQueue.append((data, keyframe))
                // raw 积压丢旧：超过约 1.5 秒就跳到最新关键帧，别让延迟
                // 一路积到几秒；没有关键帧可跳且积压过深时整队丢弃要 IDR。
                // （旧逻辑 >90 先命中第一分支，>180 分支永远走不到。）
                if rawQueue.count > 45 {
                    if let idx = rawQueue.lastIndex(where: { $0.keyframe }), idx > 0 {
                        rawQueue.removeFirst(idx)
                    } else if rawQueue.count > 90 {
                        rawQueue.removeAll()
                        droppedBacklog = true
                    }
                }
            }
            if droppedBacklog { requestKeyframe() }
            guard accepted else { return }
            queue.async { [self] in
                autoreleasepool {
                    defer { lock.withLock { queued -= 1 } }
                    guard lock.withLock({ !cancelled && acceptingFrames }) else { return }
                    decode(data, keyframe: keyframe)
                }
            }
        }

        private func decode(_ data: Data, keyframe: Bool) {
            do {
                var picture: [Data] = []
                for unit in try AnnexB.units(in: data) {
                    if VideoCodec.h264.parameterSet(unit) != nil {
                        if parameters.absorb(unit) { waitingForIDR = true }
                    } else { picture.append(unit) }
                }
                if waitingForIDR {
                    guard parameters.isComplete, keyframe, !picture.isEmpty else { return }
                    guard ProcessInfo.processInfo.systemUptime - lastCodecFailure >= 0.5 else {
                        requestKeyframe()
                        return
                    }
                    decoder?.invalidate()
                    decoder = try TailingH264Decoder(configuration: parameters.decoderConfigurationRecord(),
                        output: { [weak self] image in
                            guard let self else { return }
                            self.lock.withLock { self.decoded = image }
                        }, failure: { [weak self] error in
                            guard let self else { return }
                            self.lock.withLock { self.decodeError = error }
                        })
                    waitingForIDR = false
                }
                guard let decoder, !picture.isEmpty else { return }
                try decoder.decode(AnnexB.lengthPrefixed(picture),
                    presentationTimeMicroseconds: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000), isKeyframe: keyframe)
                decoder.waitForFrames()
                let (image, error) = lock.withLock {
                    defer { decoded = nil; decodeError = nil }
                    return (decoded, decodeError)
                }
                if let error { throw error }
                if let image {
                    let now = ProcessInfo.processInfo.systemUptime
                    latest = image; latestStamp &+= 1; latestArrival = now
                    // CarPlay 画面自己的到达节奏：中位/最大间隔能区分「源头就抖」还是「我们送得慢」。
                    if decodedAt > 0 { decodedGaps.append((now - decodedAt) * 1000) }
                    decodedAt = now
                    decodedCount += 1
                    if decodedCount % 30 == 0, !decodedGaps.isEmpty {
                        let g = decodedGaps.sorted()
                        onLog("\(profile.label)CarPlay 画面到达：间隔 \(Int(g[g.count / 2].rounded()))ms（最大 \(Int((g.last ?? 0).rounded()))ms）")
                        decodedGaps.removeAll()
                    }
                }
            } catch {
                decoder?.invalidate()
                decoder = nil
                lock.withLock { decoded = nil; decodeError = nil }
                waitingForIDR = true
                logCodecFailure("解码", error)
                requestKeyframe()
            }
        }

        private func encode(_ image: CVPixelBuffer, at now: Double, forceKeyframe: Bool) -> H264EncodedFrame? {
            // -12903 后编码器已标记失效：后台重建 VTCompressionSession 只会再次被系统
            // 收回（日志里反复失败），先返回 nil 走冻结帧保链路；回前台后下一帧再重建。
            if encoderNeedsRebuild, !lock.withLock({ appIsActive }) { return nil }
            do {
                if encoder == nil {
                    guard now - lastCodecFailure >= 0.5 else { return nil }
                    encoder = try H264Encoder(width: encodeWidth, height: encodeHeight,
                                              fps: encodeFPS, bitrate: encodeBitrate) { [weak self] result in
                        guard let self else { return }
                        self.lock.withLock { self.encoded = result }
                    }
                    lastKeyframe = -.infinity
                    if encoderNeedsRebuild {
                        encoderNeedsRebuild = false
                        onLog("\(profile.label)编码器已在前台重建（-12903 恢复），本帧强制关键帧")
                    }
                }
                guard let encoder else { return nil }
                let stamp = CMTime(seconds: now, preferredTimescale: 1_000_000)
                try encoder.encode(try fittedImage(image), presentationTime: stamp,
                                   forceKeyframe: forceKeyframe || lastKeyframe == -.infinity)
                encoder.complete()
                let result = lock.withLock {
                    defer { encoded = nil }
                    return encoded
                }
                let frame = try result?.get()
                if let frame {
                    if frame.isKeyframe { lastKeyframe = now }
                    lastGoodFrame = frame
                    frozenNotice = false
                }
                return frame
            } catch H264EncoderError.frameDropped {
                return nil
            } catch {
                // -12903 = 系统在后台/锁屏收回了编码资源：标记失效而不是立刻重建，
                // 等回前台下一帧再建新 VTCompressionSession（见 encode 开头）。
                if (error as? H264EncoderError)?.osStatus == -12903, !encoderNeedsRebuild {
                    encoderNeedsRebuild = true
                    onLog("\(profile.label)编码器被系统回收（-12903），已标记失效：后台不重建，回前台后重建并强制关键帧")
                }
                encoder?.invalidate()
                encoder = nil
                lastKeyframe = -.infinity
                lock.withLock { encoded = nil }
                logCodecFailure("编码", error)
                return nil
            }
        }

        /// 复用一块缩放用缓冲：原来每帧都新建 2MB 的 IOSurface，30 帧下来就是每秒 60MB 的分配，
        /// 内存峰值被顶到几 GB，App 直接被系统当内存超限杀掉（日志里连停止原因都没有）。
        private func pooledScaledBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
            let key = "\(width)x\(height)"
            if scalerPool == nil || scalerPoolKey != key {
                let attributes: [CFString: Any] = [
                    kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey: width,
                    kCVPixelBufferHeightKey: height,
                    kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                    kCVPixelBufferMetalCompatibilityKey: true,
                    kCVPixelBufferPoolMinimumBufferCountKey: 3
                ]
                var pool: CVPixelBufferPool?
                let made = CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &pool)
                guard made == kCVReturnSuccess, let pool else {
                    throw ConfigurationError("无法创建\(profile.label)画面缓冲池（\(made)）")
                }
                scalerPool = pool
                scalerPoolKey = key
            }
            var buffer: CVPixelBuffer?
            let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, scalerPool!, &buffer)
            guard status == kCVReturnSuccess, let buffer else {
                throw ConfigurationError("无法从缓冲池取\(profile.label)画面（\(status)）")
            }
            return buffer
        }

        private func fittedImage(_ image: CVPixelBuffer) throws -> CVPixelBuffer {
            let width = encodeWidth, height = encodeHeight
            if CVPixelBufferGetWidth(image) == width, CVPixelBufferGetHeight(image) == height { return image }
            let buffer = try pooledScaledBuffer(width: width, height: height)
            let source = CIImage(cvPixelBuffer: image)
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            // 车机按像素 1:1 显示，只露出协商尺寸那么多行（这台 1.2 车机是 1024×498）。
            // 之前把画面整幅拉满 512 行，超出 498 的那 14 行被车机裁掉，
            // 于是 CarPlay 底部那一截界面就跑到屏幕外面去了（用户说的「下面超出画面」）。
            //
            // 现在的做法：画面只在 498 行里排版，然后顶到第 0 行；编码多出来的十几行留在最下面，
            // 用最后一行像素延展填满——它们在车机可视区之外，看不到，也不会把内容挤出去。
            // 横向铺满编码宽度（最多 1% 的拉伸，肉眼看不出来），避免右侧出现缝。
            let shownHeight = displayHeight > 0 ? min(displayHeight, height) : height
            let sx = CGFloat(width) / source.extent.width
            let sy = CGFloat(shownHeight) / source.extent.height
            let gapY = height - shownHeight
            if !loggedFit {
                loggedFit = true
                onLog("画面适配：CarPlay 送来 \(Int(source.extent.width))×\(Int(source.extent.height))，"
                      + "编码 \(width)×\(height)，可视 \(shownHeight) 行，纵向缩放 \(String(format: "%.3f", sy))")
            }
            if abs(sx - sy) <= 0.035 {
                let scaled = source.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                var canvas = scaled.transformed(by: CGAffineTransform(translationX: 0,
                                                                     y: CGFloat(gapY)))
                if gapY > 0, scaled.extent.height >= 1 {
                    // 取缩放后图像的底边一行（CI 坐标原点在左下），纵向拉伸填满下方填充区。
                    let filler = scaled
                        .cropped(to: CGRect(x: 0, y: 0, width: scaled.extent.width, height: 1))
                        .transformed(by: CGAffineTransform(scaleX: 1, y: CGFloat(gapY)))
                    canvas = canvas.composited(over: filler)
                }
                compositor.render(canvas.cropped(to: bounds), to: buffer, bounds: bounds,
                                  colorSpace: CGColorSpaceCreateDeviceRGB())
                return buffer
            }
            let scale = min(sx, sy)
            let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let positioned = scaled.transformed(by: CGAffineTransform(
                translationX: (CGFloat(width) - scaled.extent.width) / 2,
                y: (CGFloat(height) - scaled.extent.height) / 2))
            compositor.render(positioned.composited(over: CIImage(color: .black)).cropped(to: bounds),
                              to: buffer, bounds: bounds, colorSpace: CGColorSpaceCreateDeviceRGB())
            return buffer
        }

        private func logCodecFailure(_ stage: String, _ error: Error) {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastCodecFailure > 4 { onLog("\(profile.label)\(stage)恢复：\(error.localizedDescription)") }
            lastCodecFailure = now
        }

        private func report(_ message: String) {
            guard active, message != status else { return }
            status = message
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active else { return }
                self.onState(message)
            }
        }

        /// 停帧看门狗：前台时 CarPlay 6 秒没有送来任何画面数据才判定这条流死了，
        /// 立刻通知上层「关掉 CarPlay 再打开」，不再等主循环从 10 秒拉帧等待里醒过来。
        /// 后台/锁屏时 iOS 本来就会收回 CarPlay 画面资源（modesChanged）停送画面，
        /// 这时重启只会在后台再次停送、死循环（日志里 12 次），所以后台一律不判定、
        /// 不重启；回到前台先请求关键帧并给 5 秒宽限，宽限后仍无画面才判定。
        private func startStallWatchdog() {
            stopStallWatchdog()
            // 前后台切换即时更新直通判定并预请求关键帧，不等 0.5 秒轮询：
            // 1.48 日志第一次进后台直通日志都没出现就冻住，切换太慢。
            let center = NotificationCenter.default
            appStateObservers = [
                center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in
                    guard let self else { return }
                    self.lock.withLock { self.appIsActive = false; self.rawQueue.removeAll() }
                    self.requestKeyframe()
                },
                center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { [weak self] _ in
                    guard let self else { return }
                    self.lock.withLock { self.appIsActive = true }
                    self.requestKeyframe()
                }
            ]
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now() + 1, repeating: 0.5)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                guard self.mediaReady, self.active else { return }
                let now = ProcessInfo.processInfo.systemUptime
                let state = UIApplication.shared.applicationState
                // .inactive（控制中心、来电横幅、切换器预览）不当后台：
                // 编解码器这时还没被回收，按后台切直通只会来回抖动切流。
                self.lock.withLock { self.appIsActive = state != .background }
                // 后台/锁屏：iOS 收回画面资源停送是预期行为，看门狗暂停判定、不重启，
                // 静音保活维持会话即可；重启在后台起不来新画面，只会死循环。
                guard state != .background else {
                    if !self.appWasBackground {
                        self.appWasBackground = true
                        self.onLog("\(self.profile.label)App 进入后台/锁屏：停帧看门狗暂停，不重启 CarPlay，等回前台")
                    }
                    self.foregroundGraceUntil = 0
                    return
                }
                if self.appWasBackground {
                    self.appWasBackground = false
                    self.foregroundGraceUntil = now + 5
                    self.requestKeyframe()
                    self.onLog("\(self.profile.label)App 回到前台：已请求关键帧，停帧看门狗宽限 5 秒再判定")
                }
                if now < self.foregroundGraceUntil { return }
                // 车机在倒车/切屏时会自己停拉帧，这时候画面本来就不动，不能算断。
                // （倒车 4113 恢复逻辑在 PxcConnection，保持不变。）
                if self.link.isReversing() { return }
                let (arrival, data) = self.lock.withLock { (self.latestArrival, self.lastDataUptime) }
                let last = max(data, arrival)
                // Siri / 导航接管期间源头停帧十几秒是正常的（导航播报、Siri 在等结果），
                // 这时候重启等于自己把整条会话掐了。这期间把阈值放到 60 秒，
                // 冻结帧照旧重发，链路不断就行。平时前台 6 秒。
                let limit: TimeInterval = MediaPressureGuard.shared.isUnderPressure ? 60.0 : 6.0
                guard last > 0, now - last > limit else { return }
                let stalled = self.lock.withLock { () -> Bool in
                    if self.stallReported { return false }
                    self.stallReported = true
                    self.cancelled = true
                    return true
                }
                guard stalled else { return }
                let seconds = Int(now - last)
                self.onLog("\(self.profile.label)CarPlay 已经 \(seconds) 秒没送来任何画面数据：不再硬撑，直接重启 CarPlay")
                self.link.close()
                if let stallRestart = self.stallRestart {
                    DispatchQueue.main.async { stallRestart("CarPlay \(seconds) 秒没有新画面") }
                } else {
                    DispatchQueue.main.async { self.onFailure() }
                }
            }
            timer.resume()
            stallWatchdog = timer
        }

        private func stopStallWatchdog() {
            stallWatchdog?.cancel()
            stallWatchdog = nil
            appStateObservers.forEach(NotificationCenter.default.removeObserver)
            appStateObservers = []
        }

        func close() {
            stopStallWatchdog()
            lock.withLock { acceptingFrames = false; rawQueue.removeAll() }
            passthroughNotice = false
            passthroughPrimed = false
            link.close()
            decoder?.invalidate()
            decoder = nil
            encoder?.invalidate()
            encoder = nil
            latest = nil
        }
    }
}
