import Foundation
import Network

/// All listener/session state is confined to queue. UI callbacks are always main-thread.
final class NativeReceiver {
    private let queue = DispatchQueue(label: "TDSCarKit.receiver")
    private var listener: NWListener?
    /// 监听失败原地重建的连续次数（就绪清零），防无限重建空转。
    private var listenerRebuilds = 0
    private var connections: [UUID: NWConnection] = [:]
    private var sessions: [UUID: SessionState] = [:]
    /// Access units handed to the main thread but not yet consumed. Over the limit, the local
    /// display skips to the next keyframe instead of dropping arbitrary (dependent) P-frames.
    private var localInFlight = 0
    private var localSkipping = false
    private let maximumLocalInFlight = 12
    private var localVideoEnabled = true

    func setLocalVideoEnabled(_ enabled: Bool) {
        queue.async { [weak self] in
            self?.localVideoEnabled = enabled
            if !enabled { self?.localSkipping = false }
        }
    }
    #if DEBUG
    private var diagnosticStarted = ProcessInfo.processInfo.systemUptime
    private var diagnosticCPU = NativeReceiver.cpuTime()
    private var diagnosticFrames = 0, diagnosticBytes = 0
    private var diagnosticPreviousArrival: Double?
    private var diagnosticGap = 0.0, diagnosticWork = 0.0, diagnosticMainDelay = 0.0, diagnosticMainWork = 0.0
    static func cpuTime() -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        return Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000
    }
    private func recordPerformance(arrival: Double, bytes: Int, work: Double) {
        diagnosticFrames += 1; diagnosticBytes += bytes
        if let previous = diagnosticPreviousArrival { diagnosticGap = max(diagnosticGap, arrival - previous) }
        diagnosticPreviousArrival = arrival; diagnosticWork = max(diagnosticWork, work)
        let elapsed = arrival - diagnosticStarted
        guard elapsed >= 5 else { return }
        let cpu = NativeReceiver.cpuTime()
        log(String(format: CWL("接收性能：输入 %.1f FPS / %.0f KiB/s，最大帧间隔 %.0f ms，转发最大 %.1f ms，本机队列 %d，主线程排队/处理最大 %.1f/%.1f ms，CPU %.0f%%（单核100%%），热状态 %d，低电量模式 %d"),
            Double(diagnosticFrames) / elapsed, Double(diagnosticBytes) / elapsed / 1024,
            diagnosticGap * 1000, diagnosticWork * 1000, localInFlight,
            diagnosticMainDelay * 1000, diagnosticMainWork * 1000,
            (cpu - diagnosticCPU) / elapsed * 100, ProcessInfo.processInfo.thermalState.rawValue,
            ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : 0))
        diagnosticStarted = arrival; diagnosticCPU = cpu; diagnosticFrames = 0; diagnosticBytes = 0
        diagnosticGap = 0; diagnosticWork = 0; diagnosticMainDelay = 0; diagnosticMainWork = 0
    }
    #endif
    // forceKeyFrame state: throttled sends, resent every second until a keyframe arrives.
    private var keyframeWantedSince: DispatchTime?
    private var keyframeLastSent: DispatchTime?
    private var keyframeAttempts = 0
    private var keyframeReason = ""
    /// 重试链单飞：已有链在跑时新请求只更新原因，不再叠加第二条链
    /// （叠加会让 attempts 双倍消耗、请求风暴）。
    private var keyframeRetryScheduled = false
    private var touchSlots = TouchSlots(count: CarPlayInfo.touchContacts)
    private var displaySize: (width: Int, height: Int)?
    private var nightMode: Bool?
    private var generation = UUID()
    private var sessionStartUptime: TimeInterval?
    private var loggedFirstVideo = false
    private var airPlayIdentity: AirPlayCredentials?
    private let panda = PandaOutput(name: "panda_pxc")
    var onPandaState: ((String) -> Void)?
    /// Main thread: the CarPlay car button was tapped (requestUI).
    var onCarUIRequested: (() -> Void)?
    // NetService must be published/stopped on a thread with a run loop (main).
    private var discoveryService: NetService?
    var onLog: ((String) -> Void)?
    var onListening: ((UInt16) -> Void)?
    var onControlConnected: (() -> Void)?
    var onVideo: ((Data, VideoCodec) -> Void)?
    var onProjectionVideoReady: (() -> Void)?
    var onFailure: (() -> Void)?
    var onStallRestart: ((String) -> Void)?
    private var pandaTouches: [Int: TouchPoint] = [:]
    var panelSize: (width: Int, height: Int) = (1024, 500)

    func start(configuration: ReceiverConfiguration, identity: AccessoryIdentity, advertise: Bool = true) {
        let listening = onListening
        queue.async { [weak self] in
            guard let self else { return }
            self.stopOnQueue()
            self.sessionStartUptime = ProcessInfo.processInfo.systemUptime
            self.loggedFirstVideo = false
            self.displaySize = (configuration.width, configuration.height)
            if let target = configuration.pandaAddress {
                let phone = configuration.tailingPhoneInfo ?? TailingPhoneInfo(package: Bundle.main.bundleIdentifier ?? "CarWithin",
                    versionCode: Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0,
                    model: "iPhone", systemVersion: ProcessInfo.processInfo.operatingSystemVersionString,
                    width: configuration.width, height: configuration.height, rotation: 1)
                // 车机握手与传输改用新包 PXC 协议（10922 信令、10921 控制、10920 视频、10930 探测）；
                // 画面尺寸/帧率/码率仍取 1.5 的 pandaProfile / pandaFrameRate / outputBitrate 设置。
                let manualIP = configuration.pandaAutomaticAddress ? nil : target
                let candidates = PxcConnection.dashboardAddresses(
                    localAddresses: ReceiverConfiguration.localIPv4Addresses(), manual: manualIP)
                let spec = configuration.pandaProfile.preferredSize
                let bitrate = configuration.outputBitrate.bitsPerSecond
                    ?? min(8_000_000, Int(Double(configuration.pandaFrameRate.bitrate) * configuration.pandaProfile.bitrateScale))
                let profile = PandaProfile(width: spec.width, height: spec.height,
                    fps: configuration.pandaFrameRate.rawValue, bitrate: bitrate,
                    label: "熊猫 8 寸")
                self.panda.start(localAddress: configuration.address, targetAddresses: candidates,
                    phone: phone, profile: profile,
                    onState: { [weak self] in self?.onPandaState?($0) },
                    onLog: { [weak self] in self?.log($0) },
                    onInput: configuration.pandaHandlebarInput ? { [weak self, token = self.generation] event in
                        self?.handlePandaInput(event, generation: token)
                    } : nil,
                    onStallRestart: { [weak self] reason in DispatchQueue.main.async { self?.onStallRestart?(reason) } },
                    requestKeyframe: { [weak self] in self?.requestKeyFrame(reason: CWL("车机解码恢复")) })
            }
            do { self.airPlayIdentity = advertise ? try AirPlayCredentials() : nil }
            catch { self.fail(CWL("AirPlay 身份创建失败：{1}", [String(describing: error.localizedDescription)])); return }
            if configuration.audioEnabled {
                do {
                    for bits: UInt64 in [0x10000000, 0x20000000, 0x40000000] {
                        let format = try ReceiverAudioFormat(bits: bits)
                        _ = try NativeAudioDecoder(format: format)
                        _ = try NativeOpusEncoder(rate: format.sampleRate)
                    }
                    self.log(CWL("原生 Opus 语音编解码器可用（16/24/48 kHz）"))
                } catch { self.fail(CWL("无线音频编解码器不可用：{1}", [String(describing: error.localizedDescription)])); return }
            }
            self.log(CWL("请求 {1}×{2} @ {3} FPS，{4}；音频{5}", [String(describing: configuration.width), String(describing: configuration.height), String(describing: configuration.maxFPS), String(describing: configuration.videoCodec.displayName), String(describing: configuration.audioEnabled ? CWL("已启用（PCM/AAC/Opus）") : CWL("已关闭"))]))
            self.listen(configuration: configuration, identity: identity, port: configuration.port, onReady: listening)
        }
    }
    private func listen(configuration: ReceiverConfiguration, identity: AccessoryIdentity, port: UInt16?, onReady: ((UInt16) -> Void)?) {
        let generation = self.generation
        do {
            let candidate = try NWListener(using: .tcp, on: port.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any)
            if let airPlayIdentity {
                let features = CarPlayInfo.features(audio: configuration.audioEnabled)
                let txt: [String: String] = ["deviceid": configuration.deviceID,
                    "features": String(format: "0x%x,0x%x", UInt32(truncatingIfNeeded: features), UInt32(truncatingIfNeeded: features >> 32)),
                    "flags": "0x4", "model": "TDSCarKit1,1", "srcvers": "509.11", "protovers": "1.1",
                    "pi": airPlayIdentity.identifier, "pk": airPlayIdentity.signingKey.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined()]
                candidate.service = NWListener.Service(name: configuration.name, type: "_airplay._tcp", txtRecord: NWTXTRecord(txt))
                candidate.serviceRegistrationUpdateHandler = { [weak self] change in self?.log(CWL("Bonjour 注册状态：{1}", [String(describing: change)])) }
            }
            listener = candidate
            candidate.stateUpdateHandler = { [weak self, weak candidate] state in
                guard let self, let candidate, self.generation == generation, self.listener === candidate else { return }
                switch state {
                case .ready:
                    self.listenerRebuilds = 0
                    guard let actualPort = candidate.port?.rawValue else { self.fail(CWL("监听器未获得端口")); return }
                    self.log(CWL("原生 RTSP 监听器已在端口 {1} 就绪", [String(describing: actualPort)]))
                    let advertiseDiscovery = self.airPlayIdentity != nil
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        if advertiseDiscovery {
                            let service = NetService(domain: "local.", type: ReceiverConfiguration.discoveryType,
                                name: configuration.name, port: Int32(actualPort))
                            service.setTXTRecord(NetService.data(fromTXTRecord: [
                                "app": Data("TDSCarKit".utf8), "deviceid": Data(configuration.deviceID.utf8)]))
                            self.discoveryService?.stop(); self.discoveryService = service; service.publish()
                            self.onLog?(CWL("正在通过 {1} 发布 {2}", [String(describing: ReceiverConfiguration.discoveryType), String(describing: configuration.name)]))
                        }
                        onReady?(actualPort)
                    }
                case .failed(let error):
                    if port != nil, case .posix(.EADDRINUSE) = error {
                        self.log(CWL("端口 {1} 已被占用，正在申请可用端口", [String(describing: port!)]))
                        candidate.cancel(); self.listener = nil
                        self.listen(configuration: configuration, identity: identity, port: nil, onReady: onReady)
                    } else {
                        // 监听器失败 / -65569 DefunctConnection 只原地重建监听，
                        // 禁止拆 iAP2 与 CarPlay 会话整段重启：已有控制/媒体会话
                        // 原地保留，监听恢复后新连接照常进来。退避重建，上限后才上报。
                        self.listenerRebuilds += 1
                        self.log(CWL("监听器失败：{1}；原地重建监听（第 {2} 次），不拆 CarPlay 会话",
                                     [String(describing: error.localizedDescription),
                                      String(describing: self.listenerRebuilds)]))
                        candidate.cancel(); self.listener = nil
                        guard self.listenerRebuilds <= 10 else {
                            self.fail(CWL("监听器连续重建失败"))
                            return
                        }
                        let delay = min(0.5 * Double(self.listenerRebuilds), 3.0)
                        self.queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                            guard let self, self.generation == generation, self.listener == nil else { return }
                            self.listen(configuration: configuration, identity: identity,
                                        port: port, onReady: onReady)
                        }
                    }
                default: break
                }
            }
            candidate.newConnectionHandler = { [weak self, weak candidate] connection in
                guard let self, self.generation == generation, self.listener === candidate,
                      self.connections.count < 8 else { connection.cancel(); return }
                let id = UUID(); self.connections[id] = connection
                let state = SessionState(credentials: self.airPlayIdentity)
                self.sessions[id] = state
                if case .hostPort(let host, _) = connection.endpoint { state.peerAddress = "\(host)" }
                connection.stateUpdateHandler = { [weak self, weak connection] update in
                    guard let self, let connection else { return }
                    guard self.connections[id] === connection, self.sessions[id] === state else { return }
                    switch update {
                    case .ready:
                        self.log(CWL("收到控制连接"))
                        DispatchQueue.main.async { [weak self] in self?.onControlConnected?() }
                        self.receive(connection, id: id, state: state, configuration: configuration, identity: identity)
                    case .failed, .cancelled:
                        state.media?.stop(); self.sessions.removeValue(forKey: id); self.connections.removeValue(forKey: id)
                    default: break
                    }
                }
                connection.start(queue: self.queue)
            }
            candidate.start(queue: queue)
        } catch let error as NWError {
            if port != nil, case .posix(.EADDRINUSE) = error {
                log(CWL("端口 {1} 已被占用，正在申请可用端口", [String(describing: port!)]))
                listen(configuration: configuration, identity: identity, port: nil, onReady: onReady)
            } else { fail(CWL("无法创建监听器：{1}", [String(describing: error.localizedDescription)])) }
        } catch { fail(CWL("无法创建监听器：{1}", [String(describing: error)])) }
    }
    private func fail(_ message: String) {
        log(message); stopOnQueue()
        DispatchQueue.main.async { [weak self] in self?.onFailure?() }
    }
    func stop() { queue.async { [weak self] in self?.stopOnQueue() } }
    private var activeMedia: CarPlayMediaSession? { sessions.values.first(where: { $0.media != nil })?.media }
    /// All fingers currently held by `source` (normalized 0…1); an empty list releases them.
    func touches(source: String, _ points: [TouchPoint]) {
        queue.async { [weak self] in
            guard let self, let size = self.displaySize else { return }
            let report = self.touchSlots.update(source: source, points: points)
            guard !report.isEmpty else { return }
            let contacts = report.map { entry in
                CarPlayInfo.TouchContact(slot: entry.slot,
                    x: UInt16(clamping: Int((min(max(entry.x, 0), 1) * Double(max(size.width - 1, 0))).rounded())),
                    y: UInt16(clamping: Int((min(max(entry.y, 0), 1) * Double(max(size.height - 1, 0))).rounded())),
                    down: entry.down)
            }
            self.activeMedia?.touch(contacts)
        }
    }
    private var pandaConfirmHeld = false

    private func handlePandaInput(_ event: PandaInputEvent, generation: UUID) {
        queue.async { [weak self] in
            guard let self, self.generation == generation else { return }
            // 触摸状态先记账再谈发送：activeMedia 暂时不在（会话重建中）时
            // 抬起也不能吞——吞了 pandaTouches 里就留一根永远按下的假手指，
            // 下一轮会话一摸就把旧位置一起报上去。按键才要求媒体在场。
            if case let .touch(x, y, slot, down) = event {
                // 车机触摸坐标用的是它自己的面板尺寸（熊猫 MINI 上报 1024×500），
                // 这里先归一化，再交给 touches() 按 CarPlay 画布换算，两处不重复写像素。
                let nx = min(max(Double(x) / Double(max(self.panelSize.width, 1)), 0), 1)
                let ny = min(max(Double(y) / Double(max(self.panelSize.height, 1)), 0), 1)
                let wasDown = self.pandaTouches[slot] != nil
                if down { self.pandaTouches[slot] = TouchPoint(id: slot, x: nx, y: ny) } else { self.pandaTouches.removeValue(forKey: slot) }
                // 只记按下/抬起（移动不记），带单调时间戳，下次可与帧积压对齐定位触控延迟。
                if down != wasDown {
                    self.log("触摸\(down ? "按下" : "抬起") 槽\(slot) (\(x),\(y)) t=\(String(format: "%.3f", ProcessInfo.processInfo.systemUptime))")
                }
                // 快通道：已在 receiver 队列，直接上报全量接触点，不再二次跳队列；移动不打日志。
                if let size = self.displaySize {
                    let report = self.touchSlots.update(source: "panda", points: Array(self.pandaTouches.values))
                    let contacts = report.map { entry in CarPlayInfo.TouchContact(slot: entry.slot, x: UInt16(clamping: Int((min(max(entry.x,0),1) * Double(max(size.width-1,0))).rounded())), y: UInt16(clamping: Int((min(max(entry.y,0),1) * Double(max(size.height-1,0))).rounded())), down: entry.down) }
                    if !contacts.isEmpty { self.activeMedia?.touch(contacts) }
                }
                return
            }
            guard case let .button(code, type) = event else { return }
            let confirm = code == PandaButtonCode.dpadCenter
            if confirm, type == PandaKeyEventType.down {
                self.pandaConfirmHeld = false
            }
            let control: CarPlayControl
            switch (code, type) {
            case (PandaButtonCode.dpadUp, PandaKeyEventType.click): control = .knobPrevious
            case (PandaButtonCode.dpadDown, PandaKeyEventType.click): control = .knobNext
            case (PandaButtonCode.dpadCenter, PandaKeyEventType.click) where !self.pandaConfirmHeld:
                control = .select
            case (PandaButtonCode.dpadCenter, PandaKeyEventType.longPress) where !self.pandaConfirmHeld:
                self.pandaConfirmHeld = true
                control = .siri
            default: return
            }
            self.log("车机按键 → " + control.title)
            self.pressOnQueue(control)
        }
    }

    func press(_ control: CarPlayControl) {
        queue.async { [weak self] in self?.pressOnQueue(control) }
    }

    private func pressOnQueue(_ control: CarPlayControl) {
        guard let media = activeMedia else {
            log(CWL("CarPlay 尚未连接，无法发送「{1}」", [control.title]))
            return
        }
        let knobUp = CarPlayInfo.knobReport()
        switch control {
        case .home: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(home: true), release: knobUp)
        case .back: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(back: true), release: knobUp)
        case .select: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(select: true), release: knobUp)
        case .knobPrevious: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(wheel: -1), release: knobUp)
        case .knobNext: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(wheel: 1), release: knobUp)
        case .previous: media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.previous.rawValue]), release: Data([0]))
        case .playPause: media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.playPause.rawValue]), release: Data([0]))
        case .next: media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.next.rawValue]), release: Data([0]))
        case .siri: media.requestSiri()
        case .hookSwitch: media.pressHID(CarPlayInfo.HID.telephony, Data([CarPlayInfo.TelephonyKey.hookSwitch.rawValue]), release: Data([0]))
        }
    }
    /// Day/night appearance for CarPlay. Remembered across sessions and sent once the event channel is up.
    func setNightMode(_ night: Bool) {
        queue.async { [weak self] in
            guard let self, self.nightMode != night else { return }
            self.nightMode = night
            self.sessions.values.forEach { $0.media?.setNightMode(night) }
        }
    }
    /// Thread-safe entry for decoders (local display, browser viewers) that need a fresh keyframe.
    func requestKeyFrame(reason: String) {
        queue.async { [weak self] in self?.requestKeyFrameOnQueue(reason: reason) }
    }
    private func requestKeyFrameOnQueue(reason: String) {
        let now = DispatchTime.now()
        if keyframeWantedSince == nil { keyframeWantedSince = now; keyframeAttempts = 0; keyframeReason = reason }
        // 250 ms throttle: several viewers recovering together share one request.
        if let last = keyframeLastSent, now.uptimeNanoseconds - last.uptimeNanoseconds < 250_000_000 { return }
        if keyframeRetryScheduled { return }
        sendLegacyKeyFrameRequest()
    }
    private func sendLegacyKeyFrameRequest() {
        keyframeRetryScheduled = false
        guard keyframeWantedSince != nil else { return }
        keyframeAttempts += 1
        keyframeLastSent = .now()
        // 发送失败（事件通道刚断/还没建）也要排重试：旧代码失败直接 return，
        // wanted 标记留着、节流又挡住新请求，这次关键帧就永远没人再发了。
        let sent = sessions.values.first(where: { $0.media?.hasEventChannel == true })?.media?.requestKeyFrame() ?? false
        if sent, keyframeAttempts == 1 { log(CWL("已请求关键帧（{1}）", [String(describing: keyframeReason)])) }
        if !sent {
            log(CWL("关键帧请求未送出（事件通道不可用，第 {1} 次），稍后重试", [String(describing: keyframeAttempts)]))
        }
        guard keyframeAttempts < 8 else {
            log(CWL("iPhone 未响应关键帧请求（已重试 {1} 次），等待自然关键帧", [String(describing: keyframeAttempts)]))
            keyframeWantedSince = nil; keyframeRetryScheduled = false; return
        }
        let run = generation
        keyframeRetryScheduled = true
        // 原先是固定 1 秒重试，日志里 p90 恢复时间正好卡在 1035 ms——就是"第一请求丢了、
        // 等满一秒才发第二发"的样子。前几次缩到 0.4 秒，最坏恢复时间从 9.5 秒压到 3 秒出头。
        queue.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, self.generation == run, self.keyframeWantedSince != nil else { return }
            self.sendLegacyKeyFrameRequest()
        }
    }
    private func keyframeArrived() {
        guard let since = keyframeWantedSince else { return }
        keyframeWantedSince = nil
        let ms = (DispatchTime.now().uptimeNanoseconds - since.uptimeNanoseconds) / 1_000_000
        log(CWL("关键帧已到达（{1} ms，{2} 次请求）", [String(describing: ms), String(describing: keyframeAttempts)]))
    }
    private static func containsRandomAccess(_ accessUnit: Data, codec: VideoCodec) -> Bool {
        (try? AnnexB.units(in: accessUnit))?.contains { codec.isRandomAccess($0) } ?? false
    }
    private func stopOnQueue() {
        pandaConfirmHeld = false
        generation = UUID(); listener?.cancel(); listener = nil; listenerRebuilds = 0
        #if DEBUG
        diagnosticStarted = ProcessInfo.processInfo.systemUptime
        diagnosticCPU = NativeReceiver.cpuTime()
        diagnosticFrames = 0; diagnosticBytes = 0; diagnosticPreviousArrival = nil
        diagnosticGap = 0; diagnosticWork = 0; diagnosticMainDelay = 0; diagnosticMainWork = 0
        #endif
        localSkipping = false; keyframeWantedSince = nil; keyframeLastSent = nil; keyframeAttempts = 0; keyframeRetryScheduled = false
        touchSlots.reset()
        // 触摸账本一并清：不清的话下一轮会话第一摸就把上一轮没抬起的
        // 假手指带出去（车机断链时抬起事件根本到不了）。
        pandaTouches.removeAll()
        let controlCount = connections.count, sessionCount = sessions.count
        // 停止顺序：媒体流先断。iOS 先收到视频/事件/音频流的 FIN，才会把
        // 这一轮当作「镜像已结束」；先断控制连接或先停车机链路，它看到的
        // 是配件凭空消失，转头就往重连上跑，车机停在最后一帧不黑。
        sessions.values.forEach { $0.media?.stop() }; sessions.removeAll()
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        panda.stop()
        DispatchQueue.main.async { [weak self] in self?.discoveryService?.stop(); self?.discoveryService = nil }
        if controlCount > 0 || sessionCount > 0 {
            log(CWL("媒体流已断开：{1} 条控制连接、{2} 个会话", [String(describing: controlCount), String(describing: sessionCount)]))
        }
    }
    private final class SessionState {
        let verifiedStreams = CarPlayMediaSession.VerifiedMediaStreams()
        var parser = RTSPParser()
        var authenticated = false
        var setup: PairSetup?
        var verify: PairVerify?
        var cipher: ControlCipher?
        var media: CarPlayMediaSession?
        var peerAddress = ""
        init(credentials: AirPlayCredentials?) {
            if let credentials {
                setup = PairSetup(identifier: credentials.identifier, signingKey: credentials.signingKey) {
                    try credentials.saveController($0, key: $1)
                }
                verify = PairVerify(identifier: credentials.identifier, signingKey: credentials.signingKey) {
                    try? credentials.controller($0)
                }
            }
        }
    }
    private func receive(_ connection: NWConnection, id: UUID, state: SessionState,
                         configuration: ReceiverConfiguration, identity: AccessoryIdentity) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [weak self] data, _, complete, error in
            guard let self, self.connections[id] != nil else { return }
            guard self.connections[id] === connection, self.sessions[id] === state else { return }
            do {
                if let data, !data.isEmpty {
                    var input = data
                    while true {
                        let plaintext = try state.cipher?.receive(input) ?? input
                        guard let request = try state.parser.append(plaintext, maximumRequests: 1).first else { break }
                        self.log(CWL("{1} {2} [{3} 字节]", [String(describing: request.method), String(describing: request.target.prefix(100)), String(describing: request.body.count)]))
                        let response = try self.respond(request, state: state, configuration: configuration, identity: identity)
                        let encoded = response.encoded(for: request)
                        let wire = try state.cipher?.encrypt(encoded) ?? encoded
                        connection.send(content: wire, completion: .contentProcessed { [weak self] error in
                            if let error { self?.log(CWL("控制通道写入失败：{1}", [String(describing: error.localizedDescription)])); connection.cancel() }
                        })
                        input = Data()
                        if state.cipher == nil, let keys = state.verify?.keys {
                            // M4 is plaintext. Only subsequent bytes use the negotiated record keys.
                            state.cipher = ControlCipher(readKey: keys.read, writeKey: keys.write)
                            input = state.parser.takeBufferedData()
                            self.log(CWL("Pair-Verify 已通过，已启用加密控制"))
                        }
                    }
                }
                if complete || error != nil {
                    self.finishReceive(connection, id: id)
                }
                else { self.receive(connection, id: id, state: state, configuration: configuration, identity: identity) }
            } catch {
                self.log(CWL("控制连接被拒绝：{1}", [String(describing: error)]))
                self.finishReceive(connection, id: id)
            }
        }
    }
    private func finishReceive(_ connection: NWConnection, id: UUID) {
        connection.cancel(); connections.removeValue(forKey: id)
    }
    private func respond(_ request: RTSPRequest, state: SessionState, configuration: ReceiverConfiguration,
                         identity: AccessoryIdentity) throws -> RTSPResponse {
        let requestPath = request.target.components(separatedBy: "?").first ?? request.target
        if requestPath != "/feedback", let start = sessionStartUptime {
            log(CWL("RTSP {1} {2}（+{3} ms）", [request.method, requestPath,
                String(format: "%.0f", (ProcessInfo.processInfo.systemUptime - start) * 1000)]))
        }
        switch (request.method, request.target.components(separatedBy: "?")[0]) {
        case ("OPTIONS", _): return RTSPResponse()
        case ("SETUP", _):
            // iOS 16 在已配对会话恢复时不会再发 POST /auth-setup，若仍要求 state.authenticated
            // 就会把 SETUP 判为「未验证」并直接失败（表现为收不到控制连接/画面）。
            // 只要 Pair-Verify 已完成（控制通道已加密且拿到媒体密钥），就按已配对会话继续。
            guard state.cipher != nil, let secret = state.verify?.mediaSecret else {
                throw ProtocolError.malformed(CWL("在配件会话通过验证前收到 SETUP"))
            }
            if !state.authenticated {
                log(CWL("SETUP 到达时尚未收到 auth-setup（iOS 16 行为），按已配对会话继续"))
            }
            if state.media == nil {
                let media = CarPlayMediaSession(queue: queue, secret: secret, peerAddress: state.peerAddress,
                                                audioEnabled: configuration.audioEnabled, hevc: configuration.videoCodec == .h265,
                                                verifiedStreams: nil)
                media.onLog = { [weak self] in self?.log($0) }
                if let nightMode { media.setNightMode(nightMode) }
                var reportedProjectionVideo = false
                let projectionVideoReady = onProjectionVideoReady
                media.onVideo = { [weak self, weak media, weak state] data, codec in
                    guard let self, let media, state?.media === media else { return }
                    if !self.loggedFirstVideo {
                        self.loggedFirstVideo = true
                        let elapsed = self.sessionStartUptime.map { (ProcessInfo.processInfo.systemUptime - $0) * 1000 } ?? 0
                        self.log(CWL("首帧到达：启动后 {1} ms（{2} 字节）", [String(format: "%.0f", elapsed), String(describing: data.count)]))
                    }
                    #if DEBUG
                    let diagnosticArrival = ProcessInfo.processInfo.systemUptime
                    defer { self.recordPerformance(arrival: diagnosticArrival, bytes: data.count,
                        work: ProcessInfo.processInfo.systemUptime - diagnosticArrival) }
                    #endif
                    let keyframe = Self.containsRandomAccess(data, codec: codec)
                    if keyframe, !reportedProjectionVideo, let projectionVideoReady {
                        reportedProjectionVideo = true
                        DispatchQueue.main.async { projectionVideoReady() }
                    }
                    if keyframe { self.keyframeArrived() }
                    if configuration.pandaAddress != nil {
                        self.panda.append(data, codec: codec, keyframe: keyframe)
                    }
                    guard self.localVideoEnabled else { return }
                    if self.localSkipping {
                        guard keyframe, self.localInFlight < self.maximumLocalInFlight / 2 else { return }
                        self.localSkipping = false
                    } else if self.localInFlight >= self.maximumLocalInFlight, !keyframe {
                        self.localSkipping = true
                        self.requestKeyFrameOnQueue(reason: CWL("本机显示积压"))
                        return
                    }
                    self.localInFlight += 1
                    DispatchQueue.main.async { [weak self] in
                        #if DEBUG
                        let mainStarted = ProcessInfo.processInfo.systemUptime
                        #endif
                        self?.onVideo?(data, codec)
                        #if DEBUG
                        let mainElapsed = ProcessInfo.processInfo.systemUptime - mainStarted
                        #endif
                        self?.queue.async { [weak self] in
                            if let self {
                                self.localInFlight = max(0, self.localInFlight - 1)
                                #if DEBUG
                                self.diagnosticMainDelay = max(self.diagnosticMainDelay, mainStarted - diagnosticArrival)
                                self.diagnosticMainWork = max(self.diagnosticMainWork, mainElapsed)
                                #endif
                            }
                        }
                    }
                }
                state.media = media
            }
            do {
                return RTSPResponse(body: try state.media!.setup(request.body), contentType: "application/x-apple-binary-plist")
            } catch let refusal as CarPlayMediaSession.VerifiedMediaStreams.Refusal {
                log(refusal == .reusedID ? "CarPlay screen: retired stream ID; a fresh video SETUP is required"
                                         : "CarPlay screen: stream ID history full; a new verified control session is required")
                return RTSPResponse(status: 455, reason: "Method Not Valid in This State")
            }
        case ("RECORD", _):
            guard state.media != nil else { throw ProtocolError.malformed(CWL("在 SETUP 前收到 RECORD")) }
            log(CWL("已接受 CarPlay RECORD，正在等待视频"))
            return RTSPResponse()
        case ("POST", "/pair-setup"):
            guard state.cipher == nil, let setup = state.setup else { throw ProtocolError.malformed(CWL("pair-setup 不可用")) }
            let fields = try TLV8.decode(request.body)
            log(CWL("Pair-Setup 状态 {1}，方法 {2}", [String(describing: fields[6]?.first ?? 0), String(describing: fields[0]?.first.map(String.init) ?? CWL("缺失"))]))
            let pairingState = fields[6]?.first ?? 0
            if pairingState == 3 {
                let publicKeyLength = fields[3].map { String($0.count) } ?? "缺失"
                let proofLength = fields[4].map { String($0.count) } ?? "缺失"
                log("Pair-Setup SRP 字段长度：公钥 \(publicKeyLength) 字节，证明 \(proofLength) 字节")
            }
            let started = ProcessInfo.processInfo.systemUptime
            defer {
                let elapsed = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
                log("Pair-Setup 状态 \(pairingState) 处理耗时：\(elapsed) ms")
            }
            let body = try setup.handle(request.body)
            if setup.complete { log(CWL("Pair-Setup 已完成，已保存通过验证的控制端")) }
            return RTSPResponse(body: body, contentType: "application/pairing+tlv8")
        case ("POST", "/pair-verify"):
            guard state.cipher == nil, let verify = state.verify else { throw ProtocolError.malformed(CWL("pair-verify 不可用")) }
            return RTSPResponse(body: try verify.handle(request.body), contentType: "application/pairing+tlv8")
        case ("GET", "/info"), ("POST", "/info"):
            let info = CarPlayInfo.build(configuration)
            log(CWL("/info 下发：displays={1}，features=0x{2}，audioFormats={3}，modes 资源={4}", [
                String(describing: (info["displays"] as? [Any])?.count ?? -1),
                String(format: "%llx", (info["features"] as? NSNumber)?.uint64Value ?? 0),
                String(describing: (info["audioFormats"] as? [Any])?.count ?? -1),
                String(describing: ((info["modes"] as? [String: Any])?["resources"] as? [Any])?.count ?? -1)]))
            return RTSPResponse(body: try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0),
                                contentType: "application/x-apple-binary-plist")
        case ("POST", "/auth-setup"):
            let body = try MFiSAP.respond(to: request.body, identity: identity)
            state.authenticated = true
            log(CWL("已生成 MFiSAP 响应，正在等待 iPhone 接受"))
            return RTSPResponse(body: body)
        case ("POST", "/feedback"):
            if let feedback = try state.media?.feedback() {
                return RTSPResponse(body: feedback, contentType: "application/x-apple-binary-plist")
            }
            return RTSPResponse()
        case ("POST", "/command"):
            guard state.cipher != nil else { throw ProtocolError.malformed(CWL("验证完成前收到 command")) }
            if let command = try PropertyListSerialization.propertyList(from: request.body, format: nil) as? [String: Any] {
                let type = command["type"] as? String ?? CWL("未知")
                log(CWL("CarPlay 命令：{1}；字段：{2}", [String(describing: type), String(describing: command.keys.sorted().joined(separator: ", "))]))
                if type == "requestUI" {
                    let url = (command["params"] as? [String: Any])?["url"] as? String
                    // "videoplayback:" is the parked-video player, which CarWithin does not offer.
                    if url == nil || url?.hasPrefix("videoplayback") == false {
                        DispatchQueue.main.async { [weak self] in self?.onCarUIRequested?() }
                    }
                }
                if type == "modesChanged", let params = command["params"] as? [String: Any] {
                    for resource in params["resources"] as? [[String: Any]] ?? [] {
                        let fields = ["resourceID", "entity", "permanentEntity"].compactMap { key -> String? in
                            guard let value = resource[key] as? NSNumber else { return nil }
                            return "\(key)=\(value)"
                        }
                        log(CWL("CarPlay 资源：{1}", [String(describing: fields.joined(separator: ", "))]))
                    }
                }

            }
            return RTSPResponse()
        case ("TEARDOWN", _):
            // Log only protocol structure, never arbitrary values or credentials.
            if let values = try? PropertyListSerialization.propertyList(from: request.body, format: nil) as? [String: Any] {
                let types = (values["streams"] as? [[String: Any]])?.compactMap { ($0["type"] as? NSNumber)?.intValue }
                log("CarPlay TEARDOWN details: keys=\(values.keys.sorted().joined(separator: ",")); streams=\(types.map { String(describing: $0) } ?? "absent (entire media session)")")
            } else {
                log("CarPlay TEARDOWN details: no property-list dictionary; bytes=\(request.body.count)")
            }
            if try state.media?.teardown(request.body) == true {
                state.media = nil
                log("CarPlay TEARDOWN: all media stopped; control connection may remain open")
            }
            return RTSPResponse()
        default:
            log(CWL("尚未实现：{1} {2}；未占用会话", [String(describing: request.method), String(describing: request.target.prefix(80))]))
            return RTSPResponse(status: 501, reason: "Not Implemented")
        }
    }
    private func log(_ message: String) { DispatchQueue.main.async { [weak self] in self?.onLog?(message) } }
}
