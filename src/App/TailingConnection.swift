// 移植自上游工程，署名见 THIRD_PARTY_NOTICES.txt。
import Foundation

struct TailingPhoneInfo {
    let package: String
    let versionCode: Int
    let model: String
    let systemVersion: String
    let width: Int
    let height: Int
    let rotation: Int

    func display(mode: Int) -> [String: Any] {
        ["displayRotation": mode == 2 ? 0 : rotation,
         "width": mode == 2 ? min(width, height) : width,
         "height": mode == 2 ? max(width, height) : height,
         "enableAccessibility": false, "enableAOAHid": false, "mode": mode]
    }
}

struct TailingPorts {
    let control: UInt16
    let auxiliary: UInt16
    let video: UInt16
    let announcement: UInt16
    static let ios = TailingPorts(control: 10922, auxiliary: 10711, video: 10710, announcement: 10930)
}

/// 熊猫 MINI 车机的 PXC H.264 投屏会话。
final class TailingConnection: @unchecked Sendable {
    private let localIP: String
    private var targetIP: String
    private let profile: TailingDisplayProfile
    private let phone: TailingPhoneInfo
    private let ports: TailingPorts
    private let identityProvider: () throws -> TailingIdentity
    private let log: (String) -> Void
    private let onInput: ((PandaInputEvent) -> Void)?
    private let condition = NSCondition()
    private var resources: [TailingSocket] = []
    private var timers: [DispatchSourceTimer] = []
    private var closed = false
    private var announcesStop = true
    private var closeComplete = false
    private var failure: Error?
    private var identity: TailingIdentity?
    private var huid: String?
    private var signedHUID: Data?
    private var video: TailingSocket?
    private var reverseControl: TailingSocket?
    /// 车机实测「收到 0x70000000 保活 → 81 ms 内回 0x70000001 → 立刻回连 10711」。
    /// 它只认自己那 2 秒节拍，错过一次就白等两秒，所以关键节点上要按事件补一帧。
    private func pokeKeepAlive() {
        condition.lock(); let socket = reverseControl; condition.unlock()
        guard let socket else { return }
        do { try socket.write(TailingProtocol.control(0x70000000)) }
        catch { log(CWL("补发会话保活失败：{1}", [String(describing: error.localizedDescription)])) }
    }
    private var heartbeatIdentifier: UInt32 = 7
    private var heartbeatFastUntil: Double = 0
    private var heartbeatTimer: DispatchSourceTimer?
    private var heartbeatFastLogged = false
    private var sentH264Prefix = false
    private var mediaStarted = false
    private var mediaSize: InstrumentFrameSize?

    init(localIP: String, targetIP: String, profile: TailingDisplayProfile, phone: TailingPhoneInfo,
         ports: TailingPorts = .ios, identityProvider: @escaping () throws -> TailingIdentity = TailingIdentity.load,
         onInput: ((PandaInputEvent) -> Void)? = nil,
         log: @escaping (String) -> Void) {
        self.localIP = localIP; self.targetIP = targetIP; self.profile = profile; self.phone = phone
        self.ports = ports; self.identityProvider = identityProvider; self.onInput = onInput
        self.log = log
    }

    @discardableResult
    func start() throws -> InstrumentFrameSize {
        let loaded = try identityProvider()
        condition.lock(); identity = loaded; condition.unlock()
        var discoveredSocket: TailingSocket?
        if targetIP.isEmpty {
            log("车机正在自动查找车机 IP，本机 Wi-Fi 地址 \(localIP)")
            let discovered = try TailingDiscovery.connect(localIP: localIP, port: ports.announcement,
                track: { [self] in try tracked($0) }, check: { [self] in try checkHealth() })
            targetIP = discovered.address
            UserDefaults.standard.set(targetIP, forKey: "pandaLastGoodIP")
            discoveredSocket = discovered.socket
            log("车机发现车机候选地址 \(targetIP)，正在验证 PXC 投屏请求")
        }
        try checkHealth()
        // 先全部监听，再请求车机反向连接；不使用所有网卡的通配地址。
        var listeners: [(UInt16, TailingSocket)] = []
        for port in [ports.control, ports.auxiliary, ports.video] {
            let server = try tracked(TailingSocket.create())
            try server.listen(localIP: localIP, port: port)
            listeners.append((port, server))
        }
        for (port, server) in listeners {
            DispatchQueue.global(qos: .userInitiated).async { [self] in accept(server, port: port) }
        }
        log("车机 TCP 已监听 \(localIP):\(ports.control)/\(ports.auxiliary)/\(ports.video)，正在协商")
        // 旁听 10920/10921：只确认车机会不会走另一家的端口布局，不参与协商。
        for extra in [UInt16(10810), UInt16(10811), UInt16(10920), UInt16(10921)]
        where extra != ports.control && extra != ports.auxiliary && extra != ports.video {
            guard let server = try? TailingSocket.create() else { continue }
            do { try server.listen(localIP: localIP, port: extra) }
            catch { server.close(); continue }
            log("旁听 TCP\(extra) 已就绪（只记录，不参与协商）")
            DispatchQueue.global(qos: .userInitiated).async { [self] in observe(server, port: extra) }
        }
        let announcement: TailingSocket?
        if let discoveredSocket { announcement = discoveredSocket }
        else {
            let candidate = try tracked(TailingSocket.create())
            do {
                try candidate.connect(localIP: localIP, remoteIP: targetIP, port: ports.announcement)
                announcement = candidate
            } catch {
                candidate.close()
                throw error
            }
        }
        defer { announcement?.close() }
        if let announcement {
            try announcement.write(TailingProtocol.control(0x70000010, payload: TailingProtocol.json([
                "phoneType": "iOS", "packageName": phone.package
            ])))
            let reply = try TailingProtocol.readControl { try announcement.readExactly($0, timeout: 3) }
            guard reply.command == 0x70000011,
                  try TailingProtocol.object(reply.payload)["status"] as? Bool == true else {
                throw TailingError.protocolFailure(CWL("车机未接受 iOS 投屏请求"))
            }
            UserDefaults.standard.set(targetIP, forKey: "pandaLastGoodIP")
        }
        let deadline = Date().addingTimeInterval(20)
        condition.lock()
        defer { condition.unlock() }
        // 半连接看门狗：车机只回连了媒体通道（10711）、视频通道（10710）迟迟不来时，
        // 干等 20 秒上限没有意义——实测车机自己会在 13~18 秒后把会话关掉，这段时间车机是黑的。
        // 正常轮次 10710 必在 3.1 秒内到（16/16 轮实测），这里 6 秒没到就主动放弃、交给重连循环。
        let halfStarted = Date()
        while !closed && failure == nil && (signedHUID == nil || video == nil || !mediaStarted || reverseControl == nil) {
            let wake = Date().addingTimeInterval(0.5)
            let until = wake < deadline ? wake : deadline
            if !condition.wait(until: until), Date() >= deadline {
                throw TailingError.timeout(CWL("媒体会话未就绪，请退出官方投屏并重新开启车机投屏"))
            }
            if video == nil, Date().timeIntervalSince(halfStarted) > 6 {
                throw TailingError.timeout(CWL("车机未在 6 秒内回连视频通道 10710，主动重连"))
            }
        }
        try checkLocked()
        guard let mediaSize else { throw TailingError.protocolFailure("车机启动了视频但未协商画面尺寸") }
        UserDefaults.standard.set(targetIP, forKey: TailingDiscovery.savedAddressKey)
        log("车机连接地址 \(targetIP)，PXC 握手及媒体协商通过")
        log("车机媒体协商完成，等待车机逐帧请求")
        return mediaSize
    }

    func waitForH264Request() throws {
        _ = try readFrameRequest()
    }

    // 视频请求与发送由同一个会话任务顺序执行。
    func sendH264(_ accessUnit: Data) throws {
        let socket = try videoSocket()
        let packet = try TailingProtocol.h264(accessUnit, includePrefix: !sentH264Prefix)
        do {
            try socket.write(packet)
            sentH264Prefix = true
        } catch {
            throw terminalError(or: TailingError.channel(CWL("发送 H.264"), error))
        }
    }

    private func videoSocket() throws -> TailingSocket {
        condition.lock()
        defer { condition.unlock() }
        try checkLocked()
        guard let video else { throw TailingError.closed }
        return video
    }

    private func readFrameRequest() throws -> (TailingSocket, TimeInterval) {
        let socket = try videoSocket()
        let pullStarted = ProcessInfo.processInfo.systemUptime
        let request: TailingProtocol.Auxiliary
        do {
            request = try TailingProtocol.readAuxiliary { try socket.readExactly($0, timeout: 5) }
        } catch {
            throw terminalError(or: TailingError.channel(CWL("等待视频拉帧请求"), error))
        }
        let pullWait = ProcessInfo.processInfo.systemUptime - pullStarted
        guard request.command == 0x72, request.payload.isEmpty else {
            throw TailingError.protocolFailure(String(format: CWL("视频通道收到 0x%04x（%d 字节），预期空载荷 0x72"),
                                                     Int(request.command), request.payload.count))
        }
        return (socket, pullWait)
    }

    func checkHealth() throws {
        condition.lock()
        defer { condition.unlock() }
        try checkLocked()
    }

    private func terminalError(or fallback: Error) -> Error {
        do { try checkHealth() } catch { return error }
        return fallback
    }

    func close() {
        condition.lock()
        if closed {
            while !closeComplete { condition.wait() }
            condition.unlock()
            return
        }
        closed = true
        let sockets = resources
        let pendingTimers = timers
        let reverse = (failure == nil && announcesStop) ? reverseControl : nil
        resources.removeAll(); timers.removeAll()
        condition.broadcast()
        condition.unlock()
        pendingTimers.forEach { $0.cancel() }
        if let reverse {
            do {
                try sendMirrorControl(reverse, start: false, identifier: UInt32.max, timeout: 0.25)
                log(CWL("车机已发送停止投屏通知"))
            } catch {
                log(CWL("车机停止通知发送失败：{1}", [String(describing: error.localizedDescription)]))
            }
        }
        sockets.forEach { $0.close() }
        condition.lock()
        closeComplete = true
        condition.broadcast()
        condition.unlock()
    }

    private func tracked(_ socket: TailingSocket) throws -> TailingSocket {
        condition.lock()
        defer { condition.unlock() }
        if closed { socket.close(); throw TailingError.closed }
        resources.append(socket)
        return socket
    }

    /// 输入诊断：按字节打印车机发来的输入帧，用来确认按键/触摸的真实格式。
    private func logInput(_ name: String, _ payload: Data) {
        let head = payload.prefix(48).map { String(format: "%02x", $0) }.joined(separator: " ")
        log("[输入诊断] \(name) \(payload.count) 字节: \(head)\(payload.count > 48 ? " …" : "")")
    }

    /// 旁听口：接受后只读最多 8 字节，记录完立刻断开，绝不参与协商。
    private func observe(_ server: TailingSocket, port: UInt16) {
        while true {
            let socket: TailingSocket
            do { socket = try server.accept(remoteIP: targetIP) }
            catch { log("旁听 TCP\(port) 结束：\(error.localizedDescription)"); return }
            log("旁听 TCP\(port) 收到回连")
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                defer { socket.close() }
                do {
                    let head = try socket.readExactly(8, timeout: 3)
                    log("[旁听] TCP\(port) 首 8 字节：\(head.map { String(format: "%02x", $0) }.joined(separator: " "))")
                } catch {
                    log("[旁听] TCP\(port) 没有任何字节就断开")
                }
            }
        }
    }

    private func accept(_ server: TailingSocket, port: UInt16) {
        do {
            while true {
                let socket = try tracked(server.accept(remoteIP: targetIP))
                log(CWL("车机 TCP{1} 已回连", [String(describing: port)]))
                if port == ports.video {
                    condition.lock()
                    if video == nil && !closed { video = socket; condition.broadcast() }
                    else { socket.close() }
                    condition.unlock()
                } else {
                    DispatchQueue.global(qos: .userInitiated).async { [self] in
                        let began = Date()
                        do {
                            if port == ports.auxiliary { try auxiliary(socket) }
                            else { try control(socket) }
                        } catch {
                            let channel = port == ports.auxiliary ? CWL("媒体控制 TCP{1}", [String(describing: port)]) : CWL("会话控制 TCP{1}", [String(describing: port)])
                            // 8 ms 断开是被拒，200 ms 断开是在等超时，两者含义完全不同。
                            log("\(channel) 断开：存活 \(Int(Date().timeIntervalSince(began) * 1000)) ms（\(error.localizedDescription)）")
                            fail(TailingError.channel(channel, error))
                        }
                    }
                }
            }
        } catch { fail(error) }
    }

    private func control(_ socket: TailingSocket) throws {
        var reverseStarted = false
        var reportedUnsupported = false
        // 同一条未识别命令只确认一次，避免和车机来回互相确认。
        var ackedCommands = Set<UInt32>()
        // 帧间空档是定位“卡在第几帧之后”的唯一线索，所以从会话起点计毫秒。
        let sessionStart = Date()
        while true {
            // 连接在两条完整消息之间可以静默，收到半条消息后仍限制读取时间。
            var readingHeader = true
            let request = try TailingProtocol.readControl { count in
                defer { readingHeader = false }
                return try socket.readExactly(count, waitForFirstByte: readingHeader)
            }
            // 帧级监听：保留字、帧头、命令字、长度全部可见，用来确认真实帧格式。
            log("RX +\(Int(Date().timeIntervalSince(sessionStart) * 1000))ms 0x\(String(format: "%08x", request.command)) n=\(request.payload.count) \(TailingConnection.hexPrefix(request.payload, limit: 16))")
            var payload = Data()
            switch request.command {
            case 0x10000, 0x20000, 0x10740, 0x10040, 0x70000000:
                break
            case 0x10690, 0x10780:
                // 车机上报 FTP 速率和运行日志，投屏会话只确认收到。
                break
            case 0x103e0:
                // 0x103e1 是收件确认。序列号校验结果使用独立命令。
                log(CWL("车机收到序列号校验请求，等待车机继续媒体协商"))
            case 0x10350 where onInput != nil:
                // 车机把件按键：{"code":ECBtnCode,"type":ECBtnEventType}；不确认时车机会重发。
                if let button = PandaInputParsing.parseButton(request.payload) {
                    log(String(format: CWL("车机按键 %@（0x%04X），事件 %@"),
                               PandaButtonCode.name(button.code), button.code,
                               PandaKeyEventType.name(button.type)))
                    onInput?(.button(code: button.code, type: button.type))
                } else {
                    logInput("车机按键 0x10350", request.payload)
                }
                // 空载荷，稍后统一回 0x10351。
            case 0x10010:
                let object = try TailingProtocol.object(request.payload)
                guard let name = object["HUName"] as? String, !name.isEmpty, name.utf8.count <= 128,
                      let huid = object["HUID"] as? String, !huid.isEmpty else {
                    throw TailingError.protocolFailure(CWL("车机设备资料不完整"))
                }
                condition.lock(); let identity = self.identity; condition.unlock()
                guard let identity else { throw TailingError.closed }
                let signature = try identity.sign(huid)
                payload = try TailingProtocol.json([
                    "pxcVersion": "1.0.2", "phoneUUID": identity.phoneID,
                    "phoneBrand": "iPhone", "phoneModel": phone.model,
                    "phoneOsVersion": phone.systemVersion, "phoneOs": "iOS",
                    "package": phone.package, "versionCode": phone.versionCode, "token": 0,
                    "pubkey": try identity.publicKey().base64EncodedString(),
                    "encryptedHUID": signature.base64EncodedString(), "bluetoothName": "",
                    "supportH264IFrame": true, "supportFunction": 128, "mirrorRequestReconnect": true
                ])
                try replyControl(socket, request, payload: payload)
                condition.lock()
                self.huid = huid; signedHUID = signature; condition.broadcast()
                condition.unlock()
                log(CWL("车机报告 HUName={1}，已回应本机 RSA2048 身份", [String(describing: name.debugDescription)]))
                continue
            case 0x10450:
                let time = Int64(Date().timeIntervalSince1970 * 1_000)
                payload = try TailingProtocol.json([
                    "time": time, "currentTime": time + Int64(TimeZone.current.secondsFromGMT()) * 1_000,
                    "currentTimeZone": TimeZone.current.identifier
                ])
            case 0x80000010:
                // 与安卓修正一致：这是“不支持”回应，不是请求。可选状态不被支持时，
                // 仍等待身份、媒体配置与启动三个必要条件，不触发额外状态发送。
                if !reportedUnsupported {
                    reportedUnsupported = true
                    log(CWL("车机报告不支持某项控制消息，继续核对必要媒体协商"))
                }
                continue
            case 0x20021, 0x20031, 0x204c1, 0x20491, 0x20051, 0x20591, 0x205a1, 0x70000001:
                continue // 回应不再回应，避免往返循环。
            case 0x10610:
                // 官方抓包：0x10610 → 0x10611，之后才进入主动推送阶段。
                // 实测 0x10610 常比首届保活晚到几十毫秒，那一届保活就白发了，车机要等满 2 秒才回连 10711。
                // 把 0x10611、应用列表、保活拼成一次写：媒体就绪的同时把车机叫回来。
                var burst = try TailingProtocol.control(0x10611, identifier: request.identifier)
                burst.append(try TailingProtocol.control(0x20320, identifier: 200,
                    payload: try TailingProtocol.json(["cnt": 0, "list": [[String: Any]]()])))
                burst.append(try TailingProtocol.control(0x70000000))
                try socket.write(burst)
                log("媒体就绪 0x10610（\(request.payload.count) 字节）→ 已合并回 0x10611、应用列表并补发保活")
                continue
            case 0x10600:
                // 车机切页面的通知：16 字节头（含时间戳与自增序号）+ JSON 页面列表。
                // 现在回空确认后约 77 ms 车机就发「停止投屏」。先把完整载荷留档，供后续判断怎么应答。
                let hex = request.payload.map { String(format: "%02x", $0) }.joined(separator: " ")
                log("车机页面切换 0x10600（\(request.payload.count) 字节）hex：\(hex)")
                if request.payload.count > 16,
                   let text = String(data: request.payload.dropFirst(16), encoding: .utf8) {
                    log("车机页面切换列表：\(text)")
                }
                // 同一会话只确认一次，避免车机重发时我们反复回包。
                if ackedCommands.insert(request.command).inserted {
                    try replyControl(socket, request, payload: Data())
                    log("车机页面切换 0x10600 已回空确认 0x10601")
                } else {
                    log("车机页面切换 0x10600 重发，本会话已确认过，不再回包")
                }
                continue
            default:
                if let acknowledgement = try TailingProtocol.pandaExtensionReply(to: request, profile: profile) {
                    try socket.write(acknowledgement)
                    log(String(format: "车机扩展通知 0x%08x（%d 字节），已回复 0x%08x 接收确认",
                               request.command, request.payload.count, request.command + 1))
                    continue
                }
                // 1.0.5 的语义：未识别命令一律回空确认，既沉默也不拆链路。
                // 1.0.10 在这里退化成只记日志，是相对 1.0.5 的行为回归。
                logInput(String(format: "会话控制 0x%08x", request.command), request.payload)
                if ackedCommands.contains(request.command) {
                    log(String(format: "0x%08x 已确认过，不再回包", request.command))
                    continue
                }
                ackedCommands.insert(request.command)
                try replyControl(socket, request, payload: Data())
                log(String(format: "未识别 0x%08x（%d 字节），已回空确认 0x%08x",
                           request.command, request.payload.count, request.command + 1))
                continue
            }
            // 已知命令原来一条都不记，车机停在半路时无法定位是哪一条之后停的。
            if request.command != 0x70000000 {
                log("控制通道 ← 0x\(String(format: "%08x", request.command))（\(request.payload.count) 字节）")
            }
            try replyControl(socket, request, payload: payload)
            if request.command == 0x20000 && !reverseStarted {
                reverseStarted = true
                log("车机请求开屏通道 0x20000，开始回送能力与投屏通知")
                try sendControl(socket, command: 0x204c0, identifier: 1, object: ["state": 0, "msg": ""])
                try sendControl(socket, command: 0x20020, identifier: 2, object: phone.display(mode: 2))
                try sendControl(socket, command: 0x20030, identifier: 3, object: phone.display(mode: 1))
                try socket.write(TailingProtocol.control(0x20050, identifier: 4))
                try sendControl(socket, command: 0x205a0, identifier: 5, object: ["isMaskVisible": false])
                try startPandaMirror(socket)
                startHeartbeat(socket)
                log("能力与投屏通知已发送完毕（0x204c0 / 0x20020 / 0x20030 / 0x20050 / 0x205a0 / 0x20590）")
            }
        }
    }

    private func replyControl(_ socket: TailingSocket, _ request: TailingProtocol.Control, payload: Data) throws {
        try socket.write(TailingProtocol.control(request.command &+ 1, identifier: request.identifier, payload: payload))
    }

    /// 帧级监听用：只取前若干字节，够认出帧头与保留字即可。
    private static func hexPrefix(_ data: Data, limit: Int) -> String {
        data.prefix(limit).map { String(format: "%02x", $0) }.joined(separator: " ")
    }

    private func sendControl(_ socket: TailingSocket, command: UInt32, identifier: UInt32,
                             object: [String: Any]) throws {
        try socket.write(TailingProtocol.control(command, identifier: identifier, payload: TailingProtocol.json(object)))
    }

    private func startPandaMirror(_ socket: TailingSocket) throws {
        condition.lock()
        defer { condition.unlock() }
        try checkLocked()
        guard reverseControl == nil else { return }
        try sendMirrorControl(socket, start: true, identifier: 6, timeout: 0.25)
        reverseControl = socket
        log(CWL("车机已发送开始投屏通知"))
        condition.broadcast()
    }

    private func sendMirrorControl(_ socket: TailingSocket, start: Bool, identifier: UInt32,
                                   timeout: TimeInterval) throws {
        let payload = try TailingProtocol.json(["control": start ? 1 : 0])
        try socket.write(TailingProtocol.control(0x20590, identifier: identifier, payload: payload), timeout: timeout)
    }

    private func startHeartbeat(_ socket: TailingSocket) {
        // iOS 成功抓包中同屏状态只在启动时发送，反向连接随后用 0x70000000 保活。
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "com.hanlin.carwithin.tailing.status"))
        // 车机是收到本机保活（0x70000000）之后才回连媒体/视频通道的：
        // 实测全是「保活 → 车机回 0x70000001 → +0.08~0.45 s 回连 10711」。
        // 但它只认自己那个 2 秒节拍：媒体就绪（0x10610）常比上一拍晚几十毫秒，那一拍就白发，
        // 下一次要等满 2 秒。所以这里按通道状态分两档：10711/10710 还没全连上时 0.25 秒一拍，
        // 全连上（或快速档超时 4 秒）后回落 2 秒，避免长会话里一直高频吵车机。
        heartbeatIdentifier = 7
        heartbeatFastLogged = false
        heartbeatFastUntil = ProcessInfo.processInfo.systemUptime + 4
        condition.lock(); heartbeatTimer = timer; condition.unlock()
        timer.schedule(deadline: .now() + 0.1)
        timer.setEventHandler { [weak self, weak socket] in
            guard let self, let socket else { return }
            self.condition.lock()
            let stopped = self.closed
            let ready = self.mediaStarted && self.video != nil
            self.condition.unlock()
            guard !stopped else { return }
            do {
                try socket.write(TailingProtocol.control(0x70000000, identifier: self.heartbeatIdentifier))
                self.heartbeatIdentifier &+= 1
            } catch {
                self.fail(TailingError.channel(CWL("发送会话保活"), error))
                return
            }
            let fast = !ready && ProcessInfo.processInfo.systemUptime < self.heartbeatFastUntil
            if fast != self.heartbeatFastLogged {
                self.heartbeatFastLogged = fast
                self.log(fast ? CWL("会话保活进入快速档：0.25 秒一拍，等 10711/10710 回连")
                              : CWL("会话保活回落 2 秒节奏"))
            }
            self.heartbeatTimer?.schedule(deadline: .now() + (fast ? 0.25 : 2))
        }
        condition.lock()
        let stopped = closed
        if !stopped { timers.append(timer) }
        // 即便已经停止，也先激活再取消，避免释放未激活的 dispatch source。
        timer.resume()
        if stopped { timer.cancel() }
        condition.unlock()
    }

    private func auxiliary(_ socket: TailingSocket) throws {
        while true {
            // 此通道可能长时间空闲，停止通过 shutdown 唤醒。
            var readingHeader = true
            let request = try TailingProtocol.readAuxiliary { count in
                defer { readingHeader = false }
                return try socket.readExactly(count, waitForFirstByte: readingHeader)
            }
            var payload = Data()
            let response: UInt16
            var pokeAfterReply = false
            switch request.command {
            case 0x10:
                guard request.payload.count >= 32 else {
                    throw TailingError.protocolFailure(CWL("媒体配置载荷不足 32 字节"))
                }
                let reported = InstrumentFrameSize(width: Int(request.payload.uint16LE(0)),
                                                   height: Int(request.payload.uint16LE(2)))
                guard let size = profile.outputSize(for: reported) else {
                    throw TailingError.protocolFailure("车机媒体尺寸 \(reported) 与熊猫 MINI 配置不符")
                }
                let deadline = Date().addingTimeInterval(5)
                condition.lock()
                while signedHUID == nil && !closed {
                    if !condition.wait(until: deadline) { break }
                }
                let signature = signedHUID, huid = self.huid, identity = self.identity
                condition.unlock()
                guard let signature, let huid, let identity,
                      let echoed = Data(base64Encoded: request.payload.dropFirst(32), options: .ignoreUnknownCharacters),
                      echoed == signature else { throw TailingError.protocolFailure(CWL("媒体身份回显不匹配")) }
                try identity.verify(echoed, huid: huid)
                condition.lock()
                if mediaStarted, mediaSize != size {
                    condition.unlock()
                    throw TailingError.protocolFailure("车机已改为 \(size)，请重新连接以切换编码尺寸")
                }
                mediaSize = size
                condition.unlock()
                payload = TailingProtocol.mediaConfiguration(size: size)
                response = 0x11
                log("媒体身份回显校验通过，车机报告 \(reported)，回应 H.264 / \(size)")
                // 10711 校验完车机还要再连 10710，实测这一段 0.47 s；同样用一帧保活催它。
                pokeAfterReply = true
            case 0x70:
                condition.lock(); let ready = mediaSize != nil; condition.unlock()
                guard ready else { throw TailingError.protocolFailure(CWL("车机在配置完成前请求媒体启动")) }
                try socket.write(TailingProtocol.auxiliary(0x71, token: request.token))
                condition.lock(); mediaStarted = true; condition.broadcast(); condition.unlock()
                continue
            case 0x40: response = 0x41
            case 0x30:
                response = 0x31; payload.appendLE(UInt32(5002)); payload.appendLE(UInt32(1))
            case 0x60:
                response = 0x61; payload = try TailingProtocol.json(["supportFunction": 0])
            case 0x20:
                logInput("反控触摸 0x20", request.payload)
                // 车机屏触摸走辅助通道 0x20：type(u16) x(u16) y(u16) slot(u16)。
                if let touch = PandaInputParsing.parseTouch(request.payload) {
                    onInput?(.touch(x: touch.x, y: touch.y, slot: touch.slot, down: touch.down))
                } else {
                    log("反控触摸 0x20 载荷无法解析，已忽略")
                }
                continue
            default:
                response = 0x7f02
                logInput(String(format: "媒体控制 0x%04x", request.command), request.payload)
            }
            try socket.write(TailingProtocol.auxiliary(response, token: request.token, payload: payload))
            if pokeAfterReply { pokeKeepAlive() }
        }
    }

    private func checkLocked() throws {
        if let failure { throw failure }
        if closed { throw TailingError.closed }
    }

    private func fail(_ error: Error) {
        condition.lock()
        announcesStop = false
        let shouldFail = !closed && failure == nil
        if shouldFail { failure = error }
        condition.unlock()
        if shouldFail { close() }
    }
}
