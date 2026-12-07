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
        // 手动档直接采用用户选的 Mbit/s；上限 24 Mbit/s 是为了压住帧率抖动。
        let automatic = min(24_000_000, Int((Double(frameRate.bitrate) * profile.bitrateScale).rounded()))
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

        private var connection: TailingConnection
        // 连接参数留档：车机拆掉 TCP 后旧对象已 closed，重连必须新建一个。
        private let localIP: String
        private let targetIP: String
        private let profile: TailingDisplayProfile
        private let phone: TailingPhoneInfo
        private let onInput: ((PandaInputEvent) -> Void)?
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
        /// 直连缓存地址连续失败的次数；超过上限就回到自动查找，避免车机换 IP 后被缓存卡死。
        private var directFailures = 0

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
            self.localIP = localAddress
            self.targetIP = targetAddress
            self.profile = profile
            self.phone = phone
            self.onInput = onInput
            self.connection = TailingConnection(localIP: localAddress, targetIP: targetAddress,
                profile: profile, phone: phone, onInput: onInput, log: onLog)
            self.onState = onState
            self.onLog = onLog
            self.requestKeyframe = requestKeyframe
        }

        func start() {
            report(CWL("正在连接车机…"))
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                var attempt = 0
                while active {
                    do {
                        try runOnce()
                        break
                    } catch {
                        guard active else { break }
                        // 长时间正常投屏后再断开，把退避重置，回连仍然从 0.5 秒起步。
                        // connectedAt 初值 0 表示从没连上过，此时不能清零，否则退避永远停在“第 1 次”。
                        // 成功投屏超过 2 秒就算一轮正常会话：用户切主页的间隔实测都在 2 秒以上，
                        // 原来要 20 秒才清零，导致每轮都从"第 3 次"起算、固定等满 2 秒才开始监听。
                        if connectedAt > 0, ProcessInfo.processInfo.systemUptime - connectedAt > 2 { attempt = 0 }
                        // 车机回主页、退出投屏页、再点回来都会拆掉 10922/10711/10710 这几条 TCP。
                        // 这种断开不等于用户停止投屏：保持监听、退避重连，车机回来后画面自动恢复。
                        attempt += 1
                        if targetIP.isEmpty { directFailures += 1 }
                        onLog(CWL("车机链路中断：{1}，第 {2} 次重连", [String(describing: error.localizedDescription), String(describing: attempt)]))
                        if attempt == 1 { report(CWL("车机已离开投屏页面，正在保活等待其返回…")) }
                        // 先要一个新 IDR：重连成功后第一帧就是关键帧，避免黑屏等 1 秒。
                        requestKeyframe()
                        connection.close()
                        // 半连接（车机只连了 10711）实测全部发生在断链后 1~4 秒内连续重连时，
                        // 给车机 1.2 秒释放旧会话再重新监听，第二次起 2 秒封顶。
                        // 退避不再等 1.2 秒：车机主动发过停止投屏时旧会话已干净关闭，
                        // 端口越早重新监听，用户快速点回来才越可能一次连上。
                        // 极短退避的代价是万一撞上半连接，靠 start() 里 6 秒的 10710 看门狗兜底重来。
                        // attempt 在 catch 里已经先 +1，所以这里首轮就是 0.05 秒。
                        let backoff = min(0.05 * Double(attempt), 0.3)
                        onLog(String(format: CWL("退避 %.0f ms 后重新监听车机端口"), backoff * 1000))
                        Thread.sleep(forTimeInterval: backoff)
                        connection = makeConnection()
                    }
                }
                connection.close()
                queue.async { [self] in close() }
            }
        }

        private func makeConnection() -> TailingConnection {
            var target = targetIP
            if target.isEmpty, directFailures < 6,
               let cached = UserDefaults.standard.string(forKey: "pandaLastGoodIP"), !cached.isEmpty {
                target = cached
                onLog(CWL("车机重连优先直连缓存地址 {1}，跳过自动查找", [cached]))
            }
            return TailingConnection(localIP: localIP, targetIP: target, profile: profile, phone: phone,
                onInput: onInput, log: onLog)
        }

        // 一次完整的“连接 + 推流”尝试；抛错交给 start() 的保活循环重连。
        private func runOnce() throws {
            let size = try connection.start()
            guard active else { return }
            connectedAt = ProcessInfo.processInfo.systemUptime
            directFailures = 0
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
