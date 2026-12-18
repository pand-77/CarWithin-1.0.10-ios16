import Foundation
import VideoToolbox

/// Keeps encoding and the instrument's TCP frame requests off the CarPlay receive queue.
final class PandaOutput {
    private let queue = DispatchQueue(label: "CarWithin.panda", qos: .userInitiated)
    private var session: Session?
    deinit { stop() }

    func start(localAddress: String, targetAddress: String, profile: TailingDisplayProfile,
               frameRate: PandaFrameRate = .fps25,
               bitrateOverride: Int? = nil, encodeProfile: PandaEncodeProfile = .baseline,
               sourceSize: InstrumentFrameSize? = nil,
               phone: TailingPhoneInfo, onState: @escaping (String) -> Void,
               onLog: @escaping (String) -> Void, onInput: ((PandaInputEvent) -> Void)? = nil,
               requestKeyframe: @escaping () -> Void) {
        stop()
        // 自动档按像素数放大码率（2048×968 是旧款 1024×480 的 4 倍，再留余量给文字边缘），
        // 手动档直接采用用户选的 Mbit/s；上限跟手动档一样停在 8 Mbit/s。
        let automatic = min(8_000_000, Int((Double(frameRate.bitrate) * profile.bitrateScale).rounded()))
        let bitrate = bitrateOverride ?? automatic
        let level: CFString = encodeProfile == .main
            ? kVTProfileLevel_H264_Main_AutoLevel
            : kVTProfileLevel_H264_Baseline_AutoLevel
        let next = Session(queue: queue, localAddress: localAddress, targetAddress: targetAddress,
                           profile: profile, frameRate: frameRate,
                           sourceSize: sourceSize ?? profile.preferredSize, bitrate: bitrate,
                           prioritizeQuality: profile.prioritizesEncodingQuality,
                           profileLevel: level, encodeProfileName: encodeProfile.title, phone: phone,
                           onState: onState, onLog: onLog, onInput: onInput,
                           requestKeyframe: requestKeyframe)
        session = next
        queue.async { next.start() }
    }

    func append(_ data: Data, codec: VideoCodec, keyframe: Bool) {
        guard codec == .h264 else { return }
        session?.append(data, keyframe: keyframe)
    }

    func stop() {
        guard let previous = session else { return }
        session = nil
        previous.cancel()
        queue.async { previous.close() }
    }

    private final class Session: @unchecked Sendable {
        let queue: DispatchQueue
        let onState: (String) -> Void
        let onLog: (String) -> Void
        let requestKeyframe: () -> Void
        private let lock = NSLock()
        private var cancelled = false
        private var acceptingFrames = true
        private var queued = 0
        private var skipping = false
        private var decoded: CVPixelBuffer?
        private var decodeError: Error?
        private var encoded: Result<H264EncodedFrame, Error>?

        /// 一条连接跑完整个会话：断链只拆会话、重新握手，不再重建对象。
        private let connection: TailingConnection
        /// 环境快照用：本机与车机地址、包名版本、iOS 版本。诊断日志开头打一次，
        /// 换网、换车、换手机之后能一眼看出这次跑在什么环境里。
        private let localAddress: String
        private let targetAddress: String
        private let phoneInfo: TailingPhoneInfo
        private let frameRate: PandaFrameRate
        private let sourceSize: InstrumentFrameSize
        private let bitrate: Int
        private let prioritizeQuality: Bool
        private let profileLevel: CFString
        private let encodeProfileName: String
        private var decoder: TailingH264Decoder?
        private var encoder: H264Encoder?
        private var parameters = VideoParameterSets(codec: .h264)
        private var waitingForIDR = true
        private var latest: CVPixelBuffer?
        private let canvas = InstrumentVideoCanvas()
        private var fresh = false
        private var lastKeyframe = -Double.infinity
        private var lastCodecFailure = -Double.infinity
        private var counter: UInt32 = 0
        private var loggedSource = false
        private var lastReply: Double?
        private var sentPicture = false
        private var status = ""
        private var connectedAt = 0.0

        init(queue: DispatchQueue, localAddress: String, targetAddress: String, profile: TailingDisplayProfile,
             frameRate: PandaFrameRate,
             sourceSize: InstrumentFrameSize, bitrate: Int,
             prioritizeQuality: Bool, profileLevel: CFString, encodeProfileName: String,
             phone: TailingPhoneInfo, onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
             onInput: ((PandaInputEvent) -> Void)?, requestKeyframe: @escaping () -> Void) {
            self.queue = queue
            self.frameRate = frameRate
            self.sourceSize = sourceSize
            self.bitrate = bitrate
            self.prioritizeQuality = prioritizeQuality
            self.profileLevel = profileLevel
            self.encodeProfileName = encodeProfileName
            self.localAddress = localAddress
            self.targetAddress = targetAddress
            self.phoneInfo = phone
            self.connection = TailingConnection(localIP: localAddress, targetIP: targetAddress,
                profile: profile, phone: phone, onInput: onInput, log: onLog)
            self.onState = onState
            self.onLog = onLog
            self.requestKeyframe = requestKeyframe
        }

        func start() {
            report(CWL("正在连接车机…"))
            onLog(CWL("投屏环境：本机 {1} → 车机 {2}，包名 {3} v{4}，iOS {5}，码率 {6}",
                [localAddress, targetAddress.isEmpty ? CWL("自动查找") : targetAddress,
                 phoneInfo.package, String(describing: phoneInfo.versionCode),
                 phoneInfo.systemVersion, String(format: "%.1f Mbit/s", Double(bitrate) / 1_000_000)]))
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                var attempt = 0
                // 车机明确不在投屏页（0x10600 报了别的页面，或公告口一直回 61）时进入「等车机」模式：
                // 敲门间隔从 1 秒起翻倍、上限 2 秒，不做 50 ms 连敲。上限压在 2 秒是因为
                // 车机不会主动回拨，只有被我们敲一次才会回连——敲太慢就等于让用户多点一次屏才回来。
                // 行车日志 11:53:44 那次：车机报 multimedia_btmusic 之后我们在 4 分钟里敲了 171 次，
                // 每次它都回 61，而它每次被敲都会开一条 10711 又立刻关，于是永远握不成手。
                var waitingForCar = false
                var waitBackoff: TimeInterval = 0
                // 车机只敲 10711、始终不给 10922 的连续轮数。这种状态 App 内部一切正常
                // （CarPlay 收到了、帧也在解码），但车机屏永远黑——12:26 那段就是这样，
                // 用户只看到「点了启动没反应」。攒够几轮就在界面上明说，别再让它无声重试。
                var blindRounds = 0
                var warnedBlind = false
                // 端口探测的限频：只在「一轮从来没连上过」的盲区里探，15 秒最多一次。
                // 这个状态本来就什么都连不上，探一下车机自己的 10922/10930 通不通，
                // 是唯一能判断「它到底在等我们连」还是「它自己卡死了」的办法。
                var lastProbeAt: TimeInterval = 0
                // 切页之后的第一次敲门提前到 0.3 秒。13:02 那段 5 个来回全是同一个形状：
                // 「等车机回来：2.0 秒后再敲一次」→ 敲完 0.19~0.2 秒车机就回连 10922。
                // 也就是说那 2 秒里它早就准备好了，是我们自己在门口站着不敲。
                // 但只在 3 秒内的第一次切页快敲：车机会连发三四条 0x10600，条条快敲就是风暴。
                var fastKnock = false
                var fastKnockAt: TimeInterval = 0
                // 上一次因「车机切页」作废本轮的时刻。间隔沿用 1.5 的「1 秒内只收工一次」——
                // 1.5 那段 610 秒在线 95.1% 的日志就是按 1 秒节流跑出来的，不用更保守。
                var lastCarLeftAbortAt: TimeInterval = 0
                // 等车机回来的计时起点：超过 3 秒它还不回 10922，就拆监听逼它重新握手
                // （详见下面 waitingForCar 分支里的说明）。
                var waitingSince: TimeInterval = 0
                var waitingCarIsFresh = false
                var waitedOnce = false
                var warnedWait = false
                while active {
                    let connectedBefore = connectedAt
                    do {
                        try runOnce()
                        break
                    } catch {
                        guard active else { break }
                        // 长时间正常投屏后再断开，把退避重置，回连仍然从 0.5 秒起步。
                        // connectedAt 初值 0 表示从没连上过，此时不能清零，否则退避永远停在“第 1 次”。
                        // 成功投屏超过 2 秒就算一轮正常会话：用户切主页的间隔实测都在 2 秒以上，
                        // 原来要 20 秒才清零，导致每轮都从"第 3 次"起算、固定等满 2 秒才开始监听。
                        // 只有「本轮真的连上了」才允许重置：之前只看 connectedAt 的绝对值，
                        // 一轮根本没连上（地址失效、bind 49）也会被当成正常会话结束，
                        // 于是 attempt 永远回到 1、退避永远 50 ms，日志里刷出 1750 次"第 1 次重连"。
                        // 连上并稳定超过 2 秒才算车机真的回来了：「等车机」模式结束、退避归零，
                        // 下一轮从 50 ms 起步。只连上几百毫秒又走的不算——那正是车子在
                        // 自己页面被别人敲出来的假连接，复位它会让 1 秒的等待永远长不大。
                        if connectedAt > connectedBefore,
                           ProcessInfo.processInfo.systemUptime - connectedAt > 2 {
                            attempt = 0
                            waitingForCar = false
                            waitBackoff = 0
                            blindRounds = 0
                            warnedBlind = false
                        }
                        // 车机回主页、退出投屏页、再点回来都会拆掉 10922/10711/10710 这几条 TCP。
                        // 这种断开不等于用户停止投屏：保持监听、退避重连，车机回来后画面自动恢复。
                        attempt += 1
                        // 断链到重连的间隔、以及这条错误属于哪个出口（10930/绑定/读超时），
                        // 一起记下来。以前只有一句话，分不清是公告口被拒还是真断链。
                        let alive: String
                        if connectedAt > 0 {
                            alive = String(format: CWL("，上次连接维持 %.1f 秒"), ProcessInfo.processInfo.systemUptime - connectedAt)
                        } else { alive = "" }
                        var carLeft = connection.leftProjectionPage
                        if case .carLeftPage? = error as? TailingError { carLeft = true }
                        // 「握手等不到车机」也当作车机没准备好：10922/10710 迟迟不回连，
                        // 说明它这会儿根本不在投屏流程里，不是链路断了。这种情况以前也按
                        // 快速退避连敲，等于每 6 秒去敲一次门，车机每被敲一次就开一条 10711 又关掉。
                        var carNotReady = false
                        if case .timeout(let what)? = error as? TailingError,
                           what.contains("10710") || what.contains("10922") { carNotReady = true }
                        // 公告口 10930 被车机拒（61）不是断链：车机正忙着切页，
                        // 下一轮打招呼它就接了（08:23:38.58 被拒，0.36 秒后 10922 就回来了）。
                        // 记成链路中断会把日志读成「又断了一次」，也把退避越推越长。
                        var announcementBusy = false
                        // 这一轮敲门要额外等的时间（连续作废时的间隔补偿）。
                        var carLeftSpacing: TimeInterval = 0
                        if case .system(let what, let code)? = error as? TailingError,
                           code == 61, what.contains("10930") { announcementBusy = true }
                        if carLeft {
                            // 车机用 0x10600 明确说了「我切走了」。这一轮按它自己的节奏结束，
                            // 但不能再「立刻重建握手 + 50 ms 连敲」：它在自己页面上根本不接公告口，
                            // 敲得越勤，它越会反复开 10711 又立刻关（11:53:44 那次 4 分钟 171 次）。
                            attempt = 1
                            waitingForCar = true
                            waitingCarIsFresh = false
                            waitedOnce = false
                            // 车机刚切页：3 秒内的第一次给它快敲一次（见 fastKnock 的说明）。
                            let nowPage = ProcessInfo.processInfo.systemUptime
                            // 上一轮刚因切页作废过，就先把不足 1 秒的那段等完；隔得够远就照旧 0.3 秒快敲，
                            // 正常切页回来（车机 0.2 秒就回连）的速度不受影响。
                            if lastCarLeftAbortAt > 0 {
                                carLeftSpacing = max(0, 1 - (nowPage - lastCarLeftAbortAt))
                            }
                            lastCarLeftAbortAt = nowPage
                            // 1.18：只有「半截会话」（10710 从没连上）才在剪断的同时拆监听。
                            // 三次死态（12:19 卡 94 秒 / 12:31 卡 60 秒 / 12:39 卡 60 秒）100% 是半截；
                            // 完整会话被剪 7 次，车机 0.32~0.54 秒就重拨，那条路不许碰。
                            // 1.5 的 close() 是「剪 + 拆」一起做（servers.forEach { $0.close() }），
                            // 所以它又快又不锁；1.13/1.15 只剪不拆 → 车机无限连 10711、不重拨 10922。
                            if connection.neverHadVideo, connection.dropListeners() {
                                // 空窗至少 0.6 秒：车机每 200 ms 敲一次 10711，1.5 只空 50~300 ms
                                // 会漏过去（它那两次 8.6 秒就是这么来的）。0.6 秒保证至少吃 2~3 次拒绝。
                                carLeftSpacing = max(carLeftSpacing, 0.6)
                            }
                            if nowPage - fastKnockAt > 3 {
                                fastKnockAt = nowPage
                                fastKnock = true
                            }
                            onLog(CWL("车机切走投屏页，按「等它回来」处理，不抢连接{1}", [alive]))
                            // 这句只在车机真的报了「离开投屏页」时才说，
                            // 否则界面会跟着 61 重试一遍遍闪同一句话。
                            report(CWL("车机已离开投屏页面，正在保活等待其返回…"))
                        } else if carNotReady {
                            // 车机没回连：不进界面提示（它可能只是短暂忙），只记诊断、
                            // 按「等它回来」的慢节奏重试，避免把它敲成探测风暴。
                            attempt = 1
                            waitingForCar = true
                            onLog(CWL("车机没在限时内回连（{1}），按「等它回来」处理{2}",
                                      [String(describing: error.localizedDescription), alive]))
                            // 连着几轮连 10922 都拿不到：车机侧会话大概率已经卡死
                            // （它只会敲 10711、一个字节不发）。这种情况重启 App 没用，
                            // 只有车机重启或热点重连能清——直接告诉用户，别让他干等。
                            // 判据是「这一轮没连上过」：以前用 connectedAt == 0，只有 App
                            // 冷启动那一段算得进去，投屏正常之后被卡死（12:23 那段）反而不提示。
                            if connectedAt == connectedBefore {
                                blindRounds += 1
                                let now = ProcessInfo.processInfo.systemUptime
                                if now - lastProbeAt > 15 {
                                    lastProbeAt = now
                                    connection.probeCarListeners()
                                }
                                if blindRounds >= 4, !warnedBlind {
                                    warnedBlind = true
                                    report(CWL("车机一直只敲媒体口、没开控制口，请在车机上重启一次或断开热点重连"))
                                }
                            }
                        } else if announcementBusy {
                            // 公告口 61 = 车机不在投屏页/还没准备好，不是断链。
                            // 记成链路中断会把日志读成「又断了一次」，也把退避越推越长。
                            attempt = 1
                            waitingForCar = true
                            onLog(CWL("车机暂时拒了公告口 10930（61），等它准备好再敲{1}", [alive]))
                        } else {
                            // 真的断了（RST / 读超时 / 绑定失败）：退出「等车机」模式，回到快速退避。
                            waitingForCar = false
                            waitBackoff = 0
                            fastKnock = false
                            onLog(CWL("车机链路中断：{1}，第 {2} 次重连{3}", [String(describing: error.localizedDescription), String(describing: attempt), alive]))
                        }
                        // 先要一个新 IDR：重连成功后第一帧就是关键帧，避免黑屏等 1 秒。
                        requestKeyframe()
                        // 只拆会话 socket，10922/10711/10710 的监听一直绑着再握手。
                        // 以前每轮都 close() 重建，端口会出现 50~60 ms 空窗，车机正好撞上就吃
                        // ECONNREFUSED、自己退避 2 秒再来，回连因此固定卡在 2~3 秒。
                        connection.prepareForRetry()
                        connection.useCachedAddressIfAllowed()
                        // 正常断链：50→300 ms 快速重试，避免正常的车机抖动被拖成秒级。
                        // 车机明确不在投屏页：第一次 0.3 秒就敲（它 0.2 秒内就回连），
                        // 之后固定 0.5 秒一次。1.13 这里是 1 秒起翻倍、上限 2 秒，再叠上
                        // carLeftSpacing 的 1 秒下限，等于把「车机 0.2 秒就回连」拖成最多 3 秒
                        // 才发现（12:19 那份死态日志里一轮比一轮晚）。0.5 秒仍慢于它的回连节拍，
                        // 不算连敲；accept() 的零字节探测本来就不判链路故障。
                        var backoff: TimeInterval
                        if waitingForCar {
                            if fastKnock {
                                fastKnock = false
                                waitBackoff = 0
                                backoff = 0.3
                            } else {
                                waitBackoff = 0.5
                                backoff = 0.5
                            }
                            // 1.5 的「1 秒内只收工一次」：连续作废时把不足 1 秒的那段等完，
                            // 否则会在车机上连拆会话（12:23 那次 4 秒拆 3 次，10922 两分钟没再开）。
                            if carLeftSpacing > 0 { backoff = max(backoff, carLeftSpacing) }
                            // 1.15：敲到第 6 次（约 3 秒）它还不回 10922，说明它半截会话被剪断后
                            // 只会在 10711 上无限重连（12:19 406 次 / 12:31 281 次，都 0 次 10922，
                            // 卡 60~94 秒）。这时拆掉监听，让它吃一次 ECONNREFUSED 才肯重新从
                            // 10922 开始——1.5 收工时本来就把监听一起关了，所以它从来不锁。
                            let nowWait = ProcessInfo.processInfo.systemUptime
                            if !waitingCarIsFresh { waitingCarIsFresh = true; waitingSince = nowWait }
                            let waited = nowWait - waitingSince
                            // 阶梯兜底：3 秒再拆一次（1 秒空窗），8 秒再拆一次（2 秒空窗）。
                            // 空窗越长，车机越没有机会在 10711 上「保持会话还活着」的错觉。
                            if waited > 8 {
                                waitingSince = nowWait
                                if connection.dropListeners() { backoff = 2.0 }
                            } else if waited > 3, !waitedOnce {
                                waitedOnce = true
                                if connection.dropListeners() { backoff = 1.0 }
                            }
                            // 20 秒还没回来，就是车机侧卡住了，别再假装能自动修。
                            if waited > 20, !warnedWait {
                                warnedWait = true
                                report(CWL("车机侧卡住了：请在车机上点一次亿连，或重启车机"))
                            }
                        } else {
                            waitBackoff = 0
                            waitingCarIsFresh = false
                            waitedOnce = false
                            warnedWait = false
                            backoff = min(0.05 * Double(attempt), 0.3)
                        }
                        if waitingForCar {
                            onLog(String(format: CWL("等车机回来：%.1f 秒后再敲一次"), backoff))
                        } else {
                            onLog(String(format: CWL("退避 %.0f ms 后重新握手"), backoff * 1000))
                        }
                        Thread.sleep(forTimeInterval: backoff)
                    }
                }
                connection.close()
                queue.async { [self] in close() }
            }
        }

        // 一次完整的“连接 + 推流”尝试；抛错交给 start() 的保活循环重连。
        private func runOnce() throws {
            let size = try connection.start()
            guard active else { return }
            connectedAt = ProcessInfo.processInfo.systemUptime
            report("车机已连接 · \(size)，等待 CarPlay 画面…")
            if active {
                onLog("车机使用兼容转码，CarPlay 源画面 \(sourceSize)，车机输出 \(size)")
                var first = true
                var nextFrame = ProcessInfo.processInfo.systemUptime
                while active {
                    var shouldStop = false
                    try autoreleasepool {
                        try connection.checkHealth()
                        let ready = queue.sync { latest != nil }
                        if !ready { Thread.sleep(forTimeInterval: 0.05); return }
                        let remaining = nextFrame - ProcessInfo.processInfo.systemUptime
                        if remaining > 0 { Thread.sleep(forTimeInterval: min(remaining, 0.04)); return }
                        try connection.waitForH264Request()
                        // 车机让屏（倒车/切屏）回来后的第一帧必须重编成关键帧，
                        // 否则它拿到的是一串参考了已丢弃帧的 P 帧，画面会花甚至不出。
                        if connection.takeScreenResumed() { first = true }
                        nextFrame = ProcessInfo.processInfo.systemUptime + 1.0 / Double(frameRate.rawValue)
                        guard active else { shouldStop = true; return }
                        let result = queue.sync { () -> H264EncodedFrame? in
                            guard active, let image = latest else { return nil }
                            return encode(image, size: size, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: first)
                        }
                        guard let result else {
                            // Preserve the pending pull request until an encodable frame is available.
                            var recovered: H264EncodedFrame?
                            for _ in 0..<20 where active && recovered == nil {
                                Thread.sleep(forTimeInterval: 0.05)
                                recovered = queue.sync {
                                    guard let image = latest else { return nil }
                                    return encode(image, size: size, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: true)
                                }
                            }
                            guard let recovered else { throw TailingError.timeout(CWL("等待 H.264 编码画面")) }
                            try connection.sendH264(recovered.data)
                            first = false
                            reportFrameSent(size: size)
                            return
                        }
                        try connection.sendH264(result.data)
                        first = false
                        reportFrameSent(size: size)
                    }
                    if shouldStop { break }
                }
            }
        }

        private var active: Bool { lock.withLock { !cancelled } }

        func cancel() {
            lock.withLock { cancelled = true }
            connection.close()
        }

        func append(_ data: Data, keyframe: Bool) {
            let (accepted, needsKeyframe) = lock.withLock {
                guard !cancelled, acceptingFrames else { return (false, false) }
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
                defer { lock.withLock { queued -= 1 } }
                guard lock.withLock({ !cancelled && acceptingFrames }) else { return }
                decode(data, keyframe: keyframe)
            }
        }

        private func decode(_ data: Data, keyframe: Bool) {
            autoreleasepool {
                do {
                    var picture: [Data] = []
                    for unit in try AnnexB.units(in: data) {
                        if VideoCodec.h264.parameterSet(unit) != nil {
                            if parameters.absorb(unit) { waitingForIDR = true }
                        } else { picture.append(unit) }
                    }
                    if waitingForIDR {
                        // Throttle rebuilds while VideoToolbox is unavailable during a lock transition.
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
                    if let image { latest = image; fresh = true }
                } catch {
                    decoder?.invalidate()
                    decoder = nil
                    lock.withLock { decoded = nil; decodeError = nil }
                    waitingForIDR = true
                    logCodecFailure(CWL("解码"), error)
                    requestKeyframe()
                }
            }
        }

        private func encode(_ image: CVPixelBuffer, size: InstrumentFrameSize, at now: Double, forceKeyframe: Bool) -> H264EncodedFrame? {
            autoreleasepool {
                do {
                    if !loggedSource {
                        loggedSource = true
                        let source = InstrumentFrameSize(width: CVPixelBufferGetWidth(image),
                                                         height: CVPixelBufferGetHeight(image))
                        onLog("车机源画面 \(source) → 输出 \(size)\(source == size ? "（一比一）" : "（\(source) 已缩放）")")
                    }
                    if encoder == nil {
                        guard now - lastCodecFailure >= 0.5 else { return nil }
                        encoder = try H264Encoder(width: size.width, height: size.height,
                                                  fps: frameRate.rawValue, bitrate: bitrate,
                                                  prioritizeQuality: prioritizeQuality,
                                                  profileLevel: profileLevel) { [weak self] result in
                            guard let self else { return }
                            self.lock.withLock { self.encoded = result }
                        }
                        lastKeyframe = -.infinity
                    }
                    guard let encoder else { return nil }
                    try encoder.encode(try fittedImage(image, to: size), presentationTime: CMTime(seconds: now, preferredTimescale: 1_000_000),
                                       forceKeyframe: forceKeyframe || lastKeyframe == -.infinity)
                    encoder.complete()
                    let result = lock.withLock {
                        defer { encoded = nil }
                        return encoded
                    }
                    let frame = try result?.get()
                    if frame?.isKeyframe == true { lastKeyframe = now }
                    return frame
                } catch H264EncoderError.frameDropped {
                    return nil
                } catch {
                    encoder?.invalidate()
                    encoder = nil
                    lastKeyframe = -.infinity
                    lock.withLock { encoded = nil }
                    logCodecFailure(CWL("编码"), error)
                    return nil
                }
            }
        }

        private func fittedImage(_ image: CVPixelBuffer, to size: InstrumentFrameSize) throws -> CVPixelBuffer {
            try canvas.fittedImage(image, width: size.width, height: size.height)
        }

        private func reportFrameSent(size: InstrumentFrameSize) {
            let now = ProcessInfo.processInfo.systemUptime
            if !sentPicture {
                sentPicture = true
                let actual = String(format: "%.1f", Double(bitrate) / 1_000_000)
                onLog("车机首帧已发送 · \(size) · 兼容转码 · 目标 \(frameRate.rawValue) FPS · 码率 \(actual) Mbit/s")
            }
            if let started = lastReply {
                counter &+= 1
                let duration = now - started
                if duration >= 5 {
                    let rate = Double(counter) / duration
                    onLog(String(format: "车机实际发送 %.1f FPS，目标 %d FPS（%.1f 秒 / %u 帧）",
                                 rate, frameRate.rawValue, duration, counter))
                    counter = 0
                    lastReply = now
                }
            } else {
                lastReply = now
            }
            report("正在投屏 · \(size) · H.264 · 目标 \(frameRate.rawValue) FPS")
        }

        private func logCodecFailure(_ stage: String, _ error: Error) {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastCodecFailure > 4 { onLog(CWL("车机{1}恢复：{2}", [String(describing: stage), String(describing: error.localizedDescription)])) }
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

        private func fail(_ error: Error) {
            let message = CWL("车机输出失败：{1}", [String(describing: error.localizedDescription)])
            onLog(message)
            report(message)
            close()
        }

        func close() {
            lock.withLock { acceptingFrames = false }
            connection.close()
            decoder?.invalidate()
            decoder = nil
            encoder?.invalidate()
            encoder = nil
            latest = nil
            canvas.reset()
        }
    }
}
