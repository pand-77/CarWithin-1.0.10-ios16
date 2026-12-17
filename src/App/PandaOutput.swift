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
                // 10930 被拒（61）连续出现几次之后就不能再当「车机正忙」了：
                // 那说明它这个口是真的不接，得按正常失败退避，不能一直 50 ms 敲下去。
                var announcementBusyRounds = 0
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
                        if connectedAt > connectedBefore,
                           ProcessInfo.processInfo.systemUptime - connectedAt > 2 { attempt = 0 }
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
                        // 公告口 10930 被车机拒（61）不是断链：车机正忙着切页，
                        // 下一轮打招呼它就接了（08:23:38.58 被拒，0.36 秒后 10922 就回来了）。
                        // 记成链路中断会把日志读成「又断了一次」，也把退避越推越长。
                        var announcementBusy = false
                        if case .system(let what, let code)? = error as? TailingError,
                           code == 61, what.contains("10930") { announcementBusy = true }
                        if carLeft {
                            // 车机用 0x10600 明确说了「我切走了」，这一轮是按它自己的节奏结束的。
                            // 不累加重连次数、退避压回 50 ms：它一切回投屏页就能立刻握手，
                            // 不再走「等 6 秒看门狗 → 判死 → 白丢一轮 2.4 秒握手」那条路。
                            attempt = 1
                            announcementBusyRounds = 0
                            onLog(CWL("车机切走投屏页，立刻重建握手{1}", [alive]))
                            // 这句只在车机真的报了「离开投屏页」时才说，
                            // 否则界面会跟着 61 重试一遍遍闪同一句话。
                            report(CWL("车机已离开投屏页面，正在保活等待其返回…"))
                        } else if announcementBusy, announcementBusyRounds < 3 {
                            announcementBusyRounds += 1
                            attempt = 1
                            onLog(CWL("车机暂时拒了公告口 10930（61），正在重试{1}", [alive]))
                        } else {
                            // 61 连出 3 次以上就不是「正忙」了，按正常失败退避，别一直 50 ms 敲。
                            if announcementBusy { announcementBusyRounds += 1 }
                            onLog(CWL("车机链路中断：{1}，第 {2} 次重连{3}", [String(describing: error.localizedDescription), String(describing: attempt), alive]))
                        }
                        // 先要一个新 IDR：重连成功后第一帧就是关键帧，避免黑屏等 1 秒。
                        requestKeyframe()
                        // 只拆会话 socket，10922/10711/10710 的监听一直绑着再握手。
                        // 以前每轮都 close() 重建，端口会出现 50~60 ms 空窗，车机正好撞上就吃
                        // ECONNREFUSED、自己退避 2 秒再来，回连因此固定卡在 2~3 秒。
                        connection.prepareForRetry()
                        connection.useCachedAddressIfAllowed()
                        // 退避只跟 attempt 走，不加「车机离开就放慢」：放慢会让用户点回投屏页时
                        // 最多白等一个放慢周期，而车机要靠我们反复打招呼才会回拨 10922。
                        let backoff = min(0.05 * Double(attempt), 0.3)
                        onLog(String(format: CWL("退避 %.0f ms 后重新握手"), backoff * 1000))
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
