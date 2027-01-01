import Darwin
import Foundation
import VideoToolbox

/// 熊猫仪表（HUName 形如 CFMOTO-xxxxxx）的输出规格。
/// 熊猫 MINI 按 1.5 编码 1024×496（面板上报 1024×500，协商对齐为 496），
/// 协议里回给车机的就是实际编码尺寸，不补齐到 512。
struct PandaProfile: Equatable {
    let width: Int
    let height: Int
    let fps: Int
    let bitrate: Int
    let label: String

    static let fiveInch = PandaProfile(width: 800, height: 386, fps: 30, bitrate: 3_500_000, label: "熊猫 5 寸")
    static let sixInch = PandaProfile(width: 1024, height: 496, fps: 30, bitrate: 4_500_000, label: "熊猫 8 寸")

    var encodeWidth: Int { width - width % 2 }
    var encodeHeight: Int { height % 2 == 0 ? height : height + 1 }
    var title: String { "\(width)×\(height)" }

    /// 仪表在 PXC 媒体配置里报的尺寸按 16 对齐向下取（1024×500 → 1024×496）。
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
    private var savedEncodeProfile: PandaEncodeProfile = .baseline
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
               encodeProfile: PandaEncodeProfile = .baseline,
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
        savedEncodeProfile = encodeProfile
        savedState = onState
        savedLog = onLog
        savedInput = onInput
        savedTouch = onCarTouch
        savedKeyframe = requestKeyframe
        savedStallRestart = onStallRestart
        wantsRun = true
        begin()
    }

    private func begin() {
        guard wantsRun, let phone = savedPhone else { return }
        let next = Session(queue: queue, localAddress: savedLocal, targetAddresses: savedTargets,
                           phone: phone, profile: savedProfile, encodeProfile: savedEncodeProfile,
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
        private let encodeProfile: PandaEncodeProfile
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
        /// 车机真正显示的高度（协商结果，熊猫 MINI 是 496，与编码高度一致）。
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
        private let canvas = InstrumentVideoCanvas()
        private var lastKeyframe = -Double.infinity
        private var lastSentUptime: Double = 0
        /// 独立停帧看门狗：主循环会卡在 waitForH264Request（最长 10 秒），
        /// 靠它才能做到「CarPlay 一停数据就立刻整段重启」。
        private var stallWatchdog: DispatchSourceTimer?
        private var stallReported = false
        private var lastDataUptime: Double = 0
        private var lastCodecFailure = -Double.infinity
        /// 后台/编码器被回收时用来保活的最后一帧：新帧编不出来就重发它，车机不会因为拉不到帧拆链路。
        private var lastGoodFrame: H264EncodedFrame?
        private var frozenNotice = false
        /// 编码器无报错却连续不出帧（frameDropped/回调为空）的计数：
        /// 后台被系统收资源不一定报 -12903，只靠报错回调会永远定格。
        private var encodeNilStreak = 0
        private var status = ""
        private let onReady: () -> Void

        init(queue: DispatchQueue, localAddress: String, targetAddresses: [String], phone: TailingPhoneInfo,
             profile: PandaProfile, encodeProfile: PandaEncodeProfile = .baseline, onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
             onCarTouch: ((Int, Double, Double, Bool) -> Void)?,
             onInput: ((PandaInputEvent) -> Void)?,
             onFailure: @escaping () -> Void,
             onReady: @escaping () -> Void = {},
             onStallRestart: ((String) -> Void)? = nil,
             requestKeyframe: @escaping () -> Void) {
            self.stallRestart = onStallRestart
            self.encodeProfile = encodeProfile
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
                    // 画面按 1.5：编码 1024×496。PXC/ECP 协商回的尺寸已是
                    // 1024×496（面板报 500，按 16 对齐向下取 496），编码直接用
                    // 协商尺寸，不再向上补齐到 512——补齐会把 496 行纵向拉伸
                    // 重采样，画面发糊，也和回给车机的 496 对不上。
                    let size = link.mediaSize
                    encodeWidth = Self.even(size.width)
                    encodeHeight = Self.even(size.height)
                    displayHeight = encodeHeight
                    encodeFPS = min(max(15, size.fps), 30)
                    // 画质按 1.5：直接用设置里的码率（默认 6 Mbit/s），
                    // 不再按 0.22 bit/pixel 算出 3.5 Mbit/s 封顶——那正是画面发糊的主因。
                    encodeBitrate = profile.bitrate
                    mediaReady = true
                    startStallWatchdog()
                    onLog("\(profile.label)自适应画面：编码 \(encodeWidth)×\(encodeHeight)@\(encodeFPS) 码率 \(encodeBitrate / 1000) kbps（车机协商 \(size.width)×\(size.height)@\(size.fps)，按 1.5 编码 1024×496，不补齐不拉伸）")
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
                        let arrival = queue.sync { latest == nil ? nil : latestArrival }
                        guard let arrival else { Thread.sleep(forTimeInterval: 0.05); continue }
                        let forceKey = link.takeForceKeyframe()
                        do {
                            try link.waitForH264Request()
                        } catch TailingError.timeout {
                            continue
                        }
                        if !link.hasVideoChannel() { continue }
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
                                    onLog("\(profile.label)编码器重建中暂无新帧，重发上一帧保持链路（1 秒内恢复出画）")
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

        /// H.264 4:2:0 只要宽高是偶数；1024×496 本身就是偶数，
        /// 不做 16 补齐（496→512 会纵向拉伸重采样，画面发糊）。
        static func even(_ value: Int) -> Int {
            guard value > 0 else { return value }
            return value - value % 2
        }

        func cancel() { lock.withLock { cancelled = true }; link.close() }

        func append(_ data: Data, keyframe: Bool) {
            // 后台本地解码绝不能停：解码停了 latest 就不再更新，编码器重建好
            // 也没新画面可编，车机只能定格。不分前后台一律解码。
            let now = ProcessInfo.processInfo.systemUptime
            let (accepted, needsKeyframe) = lock.withLock {
                guard !cancelled, acceptingFrames else { return (false, false) }
                lastDataUptime = now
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
            // 编码器失效不分前后台原地自愈：作废后按 0.5 秒限频重建并强制
            // 关键帧（lastCodecFailure 限频），调用方短重试到出帧再发。
            do {
                if encoder == nil {
                    guard now - lastCodecFailure >= 0.5 else { return nil }
                    // 画质按 1.5：优先画质而非编码速度，档位跟设置走（Baseline/Main）。
                    encoder = try H264Encoder(width: encodeWidth, height: encodeHeight,
                                              fps: encodeFPS, bitrate: encodeBitrate,
                                              prioritizeQuality: true,
                                              profileLevel: encodeProfile == .main
                                                  ? kVTProfileLevel_H264_Main_AutoLevel
                                                  : kVTProfileLevel_H264_Baseline_AutoLevel) { [weak self] result in
                        guard let self else { return }
                        self.lock.withLock { self.encoded = result }
                    }
                    lastKeyframe = -.infinity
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
                    encodeNilStreak = 0
                } else {
                    noteEncodeNil()
                }
                return frame
            } catch H264EncoderError.frameDropped {
                noteEncodeNil()
                return nil
            } catch {
                // -12903 = 系统收回编码资源：不分前后台立刻作废，下一轮短重试
                // 按 0.5 秒限频原地重建 VTCompressionSession 并强制关键帧，
                // 1 秒内恢复出画；绝不「等回前台」死等（人退后台后一直在
                // 车机上操作，根本不会回手机前台）。
                if (error as? H264EncoderError)?.osStatus == -12903 {
                    onLog("\(profile.label)编码器被系统回收（-12903），原地重建并强制关键帧")
                }
                encoder?.invalidate()
                encoder = nil
                lastKeyframe = -.infinity
                lock.withLock { encoded = nil }
                logCodecFailure("编码", error)
                return nil
            }
        }

        /// 无报错不出帧的原地自愈：连续 5 次编不出就作废编码器，
        /// 下一轮短重试按 0.5 秒限频重建并强制关键帧，不等 -12903。
        private func noteEncodeNil() {
            encodeNilStreak += 1
            guard encodeNilStreak >= 5 else { return }
            encodeNilStreak = 0
            onLog("\(profile.label)编码器无报错连续不出帧，原地重建并强制关键帧")
            encoder?.invalidate()
            encoder = nil
            lastKeyframe = -.infinity
            lock.withLock { encoded = nil }
            lastCodecFailure = ProcessInfo.processInfo.systemUptime
        }

        /// 缩放按 1.5：InstrumentVideoCanvas 软件渲染（useSoftwareRenderer），
        /// 后台不碰 GPU；不再用最近邻行拷贝（那会让文字边缘发糊/锯齿）。
        private func fittedImage(_ image: CVPixelBuffer) throws -> CVPixelBuffer {
            if CVPixelBufferGetWidth(image) == encodeWidth,
               CVPixelBufferGetHeight(image) == encodeHeight { return image }
            return try canvas.fittedImage(image, width: encodeWidth, height: encodeHeight)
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

        /// 停帧看门狗：不分前后台，CarPlay 6 秒没有送来任何画面数据才判定
        /// 这条流死了，通知上层整段重启。进后台不暂停判定——暂停只会让
        /// 冻屏无人处理、车机定格到人回手机前台为止。
        private func startStallWatchdog() {
            stopStallWatchdog()
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now() + 1, repeating: 0.5)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                guard self.mediaReady, self.active else { return }
                let now = ProcessInfo.processInfo.systemUptime
                if self.link.isReversing() { return }
                let (arrival, data) = self.lock.withLock { (self.latestArrival, self.lastDataUptime) }
                let last = max(data, arrival)
                let limit: TimeInterval = 6.0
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
        }

        func close() {
            stopStallWatchdog()
            lock.withLock { acceptingFrames = false }
            link.close()
            decoder?.invalidate()
            decoder = nil
            encoder?.invalidate()
            encoder = nil
            latest = nil
            canvas.reset()
        }
    }
}
