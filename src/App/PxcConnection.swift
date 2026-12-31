import Foundation
import AVFoundation
#if canImport(UIKit)
import UIKit
#endif

/// 熊猫 CFMOTO 仪表（MotoPlay / EasyConn / PXC）会话。
///
/// 拓扑和熊猫/极核不同，是官方 APP 实车抓包确认的那一套：
/// 1. 手机是服务端，监听 10920（视频）/10921（媒体）/10922（控制）；
/// 2. 手机向 仪表:10930 发一次探测帧（0x70000010），仪表回 {"status":true} 后手机主动断开；
/// 3. 仪表反过来连回手机的三个端口，在 10922 上驱动控制握手（通道选择、身份、SN 校验）；
/// 4. 10921 上仪表下发采集配置与开流请求，10920 上仪表用 114 逐帧"拉"裸 H.264。
// 注意：1.5 底座的 BackgroundKeepAlive 保持原样不动，这里只带音频接管标记供信令心跳判断；
// 常态下 isActive 为 false，信令心跳保持上游默认的 2 秒节拍。
/// 音频被 Siri / 系统导航接管的全局标记：
/// 保活要靠它抢后台时间把静音播放抢回来，信令保活要靠它把空帧加密。
enum AudioTakeover {
    private static let lock = NSLock()
    private static var until: TimeInterval = 0

    static var isActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return ProcessInfo.processInfo.systemUptime < until
    }
    static func begin(seconds: TimeInterval = 90) {
        lock.lock()
        let now = ProcessInfo.processInfo.systemUptime
        until = max(until, now + seconds)
        lock.unlock()
    }
    /// 接管结束也留一小段尾巴：Siri 刚说完的时候车机最容易拆链。
    static func end(grace: TimeInterval = 15) {
        lock.lock()
        until = ProcessInfo.processInfo.systemUptime + grace
        lock.unlock()
    }
}

final class PxcConnection: @unchecked Sendable {
    struct MediaSize: Equatable {
        let width: Int
        let height: Int
        let fps: Int
    }

    /// 手机侧能力位：车机自报 159，我们把同样的位段报回去（252~258 一直报 0，
    /// 车机那边把 0 当成"这台手机什么能力都没有"）。
    static let phoneSupportFunction = 159

    private enum Port {
        static let video: UInt16 = 10920
        static let media: UInt16 = 10921
        static let control: UInt16 = 10922
        static let probe: UInt16 = 10930
    }

    private enum Command {
        static let channelControl: UInt32 = 0x10000
        static let channelData: UInt32 = 0x20000
        static let clientInfo: UInt32 = 0x10010
        static let querySpeed: UInt32 = 0x10690
        static let checkSN: UInt32 = 0x103e0
        static let heartbeat: UInt32 = 0x70000000
        static let probe: UInt32 = 0x70000010
        static let probeAck: UInt32 = 0x70000011

        static let configCapture: UInt16 = 16
        static let getVersion: UInt16 = 48
        static let mediaHeartbeat: UInt16 = 64
        static let configExtend: UInt16 = 96
        static let dataStart: UInt16 = 112
        static let dataNext: UInt16 = 114
    }

    private let localIP: String
    /// 探测阶段按顺序试的候选地址：本机网段的网关优先，再兜几个常见亿连网段。
    private var targets: [String]
    private let manualTarget: String?
    /// 探测成功后锁定的仪表地址，回连过滤也用它。
    private var targetIP: String
    /// 10920 单独断开时通知上层补一个关键帧，回连后第一帧就能直接看清。
    var onVideoLost: (() -> Void)?
    private let phone: TailingPhoneInfo
    private let dashboard: String
    private let identityProvider: () throws -> TailingIdentity
    private let log: (String) -> Void
    /// 车机屏触摸回调：(slot, 归一化 x, 归一化 y, 是否按下)
    var onTouch: ((Int, Double, Double, Bool) -> Void)?
    /// 1.5 原装触控/按键事件入口：由 PxcConnection 只收包，解析与分槽全部走 1.5。
    var onInput: ((PandaInputEvent) -> Void)?

    private let condition = NSCondition()
    private var resources: [TailingSocket] = []
    private var closed = false
    private var failure: Error?
    private var identity: TailingIdentity?
    private var huid: String?
    private var video: TailingSocket?
    private var configured = false
    private var mediaStarted = false
    private var frameRequested = false
    private var negotiated = MediaSize(width: 800, height: 384, fps: 30)
    private var framesSent = 0
    private var droppedFrames = 0
    private var videoSince: Date?
    /// 10920 断开的时刻；用来判断「倒车/切走后车机一直没回来」，超过 3 秒就主动踢一次。
    private var videoLostAt: Date?
    private var lastKickAt = Date.distantPast
    private var kicksThisLoss = 0
    /// 媒体协商（回过 17）完成的时刻。重连后车机常常只回连 10922/10921、不下 10920，
    /// 它自己那位「已有视频通道」的旧状态没清掉，就一直不来开流。
    private var mediaNegotiatedAt: Date?
    private var neverVideoKicks = 0
    private var lastNeverVideoKickAt = Date.distantPast
    private var recoveryWatch: DispatchSourceTimer?
    /// 车机重新发「开流」(112) 的时刻；倒车后车机会再开流一次，但它有时不再拉帧。
    private var resumePendingAt: Date?
    /// 最近一次收到「进倒车/切走」(4112) 的时刻。
    private var reverseSeenAt: Date?
    /// 真倒车的时刻：4112 之后 10920 真的被车机关掉了（车机去看后视摄像头）。
    /// 只有它才允许「关掉 CarPlay 再重开」这种全量重启 —— 普通切屏（Siri/导航/回主页）
    /// 车机只是不拉帧，随后自己把链路 reset，重连亿连就行，不该连 CarPlay 一起掀掉。
    private var reverseVideoClosedAt: Date?
    /// 是否正处在倒车/切走中（暂停送帧）；车机不发 4113 时 30 秒自动解锁，避免永远不送帧。
    private var reversingBeganAt: Date?
    /// 真的从倒车回来（4112 期间 10920 被关过）的时刻。回来之后车机常常自己把会话拆了，
    /// 这时只重连亿连会一直失败，得让上层直接关掉 CarPlay 再重开。
    private var reverseExitAt: Date?
    /// 从倒车/切屏回来（4113）的时刻和当时的拉帧计数：回来之后车机如果 10 秒还不拉帧，
    /// 说明它还停在后视画面，光推帧没用，直接整段重开 CarPlay。
    private var reverseReturnedAt: Date?
    private var pullsAtReturn = 0
    /// 最近一次拉帧（114）时刻：倒车回来只拉一帧就停的卡死靠它判定，
    /// 不能因为拉过一帧就把卡死检测整个撤掉。
    private var lastPullAt: Date?
    /// 4113 时的已送帧数：推帧模式下车机不拉帧但帧在持续送出，
    /// 不能因为 pulls 不涨就误判卡死。
    private var framesAtReturn = 0
    private var reverseNotifySent = false
    /// 判定「回来之后车机一直没拉帧」的时刻（卡死标记）。
    private var stallAfterReturnAt: Date?
    private var resumeKicks = 0
    private var lastResumeKickAt: Date?
    private var resumeKickBusy = false
    private var pushUntil: Date?
    private var pushRounds = 0
    /// 车机重连 10920 后第一帧必须给 IDR，否则车机解码器恢复不了。
    private var forceKeyframeOnce = false
    private var controlSocket: TailingSocket?
    private var signalHeartbeatActive = false
    /// 心跳线程单飞代号：每条新 10922 顶掉旧心跳线程，不许叠加多条
    /// 线程往不同 socket 写空帧（旧代码每 accept 一次就多一条）。
    private var signalHeartbeatGeneration = 0
    private var heartbeatGeneration = 0
    private var heartbeatSocket: TailingSocket?
    /// 信令保活分档（学 mini-1.5）：快速档截止时刻与原因。切屏/倒车/通道断开时进入
    /// 0.6 秒快速档防车机判会话死亡，窗口过后回落 2 秒常态节奏。
    private var signalFastUntil: Date?
    private var signalFastReason = ""
    /// 车机已离开投屏页面（4112 且未回来）：保活等待返回，期间不敲 10930 探测口
    /// （投屏期间该口本来就关着，敲了只会被拒、触发探测重启循环，日志实测）。
    private var leftProjectionPageAt: Date?
    /// 10930 探测连续失败退避：失败越多间隔越长（6→12→24→30 秒封顶），成功清零。
    private var consecutiveProbeFailures = 0
    private var probeBackoffUntil: Date?
    private var pulls = 0
    private var signatureBase64: String?
    private var heartbeatStarted = false
    private var touchParseFailures = 0
    private var heartbeatCount = 0
    private var beats = 0

    init(localIP: String, targets: [String], phone: TailingPhoneInfo, dashboard: String,
         identityProvider: @escaping () throws -> TailingIdentity = TailingIdentity.load,
         log: @escaping (String) -> Void) {
        self.localIP = localIP
        var list = targets.filter { !$0.isEmpty }
        self.manualTarget = list.first
        if let cached = UserDefaults.standard.string(forKey: "panda.lastDashboardIP"), !list.contains(cached) { list.insert(cached, at: min(1, list.count)) }
        self.targets = list.isEmpty ? ["192.168.0.1"] : list
        self.targetIP = self.targets[0]
        self.phone = phone
        self.dashboard = dashboard
        self.identityProvider = identityProvider
        self.log = log
    }

    /// 车机是否已经认过身份并回过采集配置。
    /// 这俩到位就说明握手成功，10920/开流只是「什么时候开始送帧」的事，不能拿来判定握手失败。
    var isHandshakeComplete: Bool {
        condition.lock(); defer { condition.unlock() }
        return huid != nil && configured
    }

    /// 仪表在媒体配置里要求的实际编码尺寸（已按 16 对齐）。
    var mediaSize: MediaSize {
        condition.lock(); defer { condition.unlock() }
        return negotiated
    }

    /// 由本机 IP 推出来的仪表网关地址：熊猫仪表热点固定把仪表放在网关（.1）。
    static func gateway(for localIP: String) -> String? {
        var parts = localIP.split(separator: ".").map(String.init)
        guard parts.count == 4, Int(parts[3]) != nil else { return nil }
        parts[3] = "1"
        return parts.joined(separator: ".")
    }

    /// 按本机当前网段推出仪表可能的地址，再兜一圈常见亿连/热点的网关。
    /// 客户车的热点是 192.168.2.x 时，网关就是 192.168.2.1，写死 192.168.0.1 会永远探不到。
    static func dashboardAddresses(localAddresses: [String], manual: String? = nil) -> [String] {
        var list: [String] = []
        func add(_ value: String?) {
            guard let value, !value.isEmpty, !list.contains(value) else { return }
            list.append(value)
        }
        add(manual?.trimmingCharacters(in: .whitespaces))
        for address in localAddresses {
            let parts = address.split(separator: ".").map(String.init)
            guard parts.count == 4, Int(parts[3]) != nil else { continue }
            add(parts[0] + "." + parts[1] + "." + parts[2] + ".1")
        }
        for fallback in ["192.168.0.1", "192.168.2.1", "192.168.1.1", "192.168.43.1", "172.20.10.1"] { add(fallback) }
        return list
    }

    static func validatedMediaSize(_ body: Data) throws -> MediaSize {
        guard body.count >= 12 else { throw TailingError.protocolFailure("熊猫媒体配置不完整") }
        let width = Int(body.uint16LE(0)), height = Int(body.uint16LE(2))
        let fps = Int(body.uint32LE(4)), codec = body.uint32LE(8)
        guard (240...1920).contains(width), (240...1080).contains(height),
              (1...60).contains(fps), codec == 0 || codec == 2 else {
            throw TailingError.protocolFailure("熊猫媒体尺寸、帧率或编码格式无效")
        }
        return MediaSize(width: width & ~0xF, height: height & ~0xF, fps: fps)
    }

    func start(probeWindow: TimeInterval = 0) throws {
        let loaded = try identityProvider()
        condition.lock(); identity = loaded; condition.unlock()

        var listeners: [(UInt16, TailingSocket)] = []
        for port in [Port.control, Port.media, Port.video] {
            // 上一轮会话的监听可能还没释放（重连时上一个 Session 正被关掉），
            // 直接 bind 会拿到 EADDRINUSE(48)，然后每 0.3 秒重启一次空转，画面就一直出不来。
            // 这里自己等端口腾出来（最多 3 秒），别把「端口还没放」当成链路故障。
            var server: TailingSocket?
            var lastError: Error?
            for attempt in 1...30 {
                let candidate = try tracked(TailingSocket.create())
                do {
                    // 监听所有接口：无线走车机热点，USB 有线走 iPhone「个人热点」的 USB 共享网段，
                    // 只绑 Wi-Fi 地址的话车机从 usb 网段连进来会被拒。
                    try candidate.listen(localIP: "0.0.0.0", port: port)
                    server = candidate
                    break
                } catch {
                    candidate.close()
                    lastError = error
                    let code = (error as? TailingError).flatMap { if case .system(_, let c) = $0 { return c } else { return nil } }
                    guard code == EADDRINUSE || code == EACCES else { throw error }
                    if attempt == 1 { log("\(dashboard) 端口 \(port) 还占着（\(error.localizedDescription)），等它释放") }
                    Thread.sleep(forTimeInterval: 0.1)
                }
            }
            guard let server else { throw lastError ?? TailingError.timeout("等待端口 \(port) 释放") }
            listeners.append((port, server))
        }
        for (port, server) in listeners {
            DispatchQueue.global(qos: .userInitiated).async { [self] in accept(server, port: port) }
        }
        let localAddresses = ReceiverConfiguration.localIPv4Addresses()
        log("\(dashboard) TCP 已监听 0.0.0.0:\(Port.control)/\(Port.media)/\(Port.video)，本机地址 \(localAddresses.isEmpty ? "无" : localAddresses.joined(separator: " / "))，正在探测仪表 \(targetIP)")

        if targetIP.hasPrefix("172.20.10."), !localAddresses.contains(where: { $0.hasPrefix("172.20.10.") }) {
            log("\(dashboard) USB 网络未就绪：本机没有 172.20.10.x 地址，iPhone 的 USB 共享没起来（个人热点需要开启，且车机 USB 口要能识别）")
        }
        // 打开 App 就开始找车机：热点/仪表还没就绪时不能一次失败就放弃，
        // 每 3 秒重来一轮，并且重新算一遍候选网段（换了热点网段也能跟上）。
        var attempt = 0
        // 兼容模式要给回连模式一个明确的窗口：窗口到了还没等到车机就直接抛出去，
        // 让上层换成「手机主动连车机」，不再无限轮询把车机停在初始化。
        let probeDeadline = probeWindow > 0 ? Date().addingTimeInterval(probeWindow * 0.55) : Date.distantFuture
        while !closed && failure == nil {
            if Date() > probeDeadline {
                throw TailingError.timeout("车机\(Int(probeWindow)) 秒内没有回应探测")
            }
            attempt += 1
            do {
                try probe(force: true)
                break
            } catch {
                condition.lock(); let stopped = closed || failure != nil; condition.unlock()
                if stopped { throw error }
                if attempt % 4 == 1 {
                    log("\(dashboard) 还没找到车机（第 \(attempt) 轮），等热点/仪表就绪后自动接着找，不需要手动重开")
                }
                let refreshed = Self.dashboardAddresses(localAddresses: ReceiverConfiguration.localIPv4Addresses(), manual: manualTarget)
                if !refreshed.isEmpty { targets = refreshed }
                Thread.sleep(forTimeInterval: 3)
            }
        }

        let deadline = Date().addingTimeInterval(probeWindow > 0 ? max(probeWindow * 0.45, 3) : 35)
        condition.lock()
        defer { condition.unlock() }
        // 判定握手成功只认「认过身份 + 回过采集配置」。
        // 10920（视频）和开流请求（114）在 1.8 这类车机上根本不会来——它走 10922 拉帧。
        // 早先把 video 也当必要条件，结果车机明明连上了、画面也在送，等待窗口一到就误判成
        // 「仪表未完成媒体协商」，把好好的链路关掉去切兼容模式：表现就是「刚连上就断」。
        while !closed && failure == nil && (huid == nil || !configured) {
            if !condition.wait(until: deadline) {
                throw TailingError.timeout("仪表未完成媒体协商，请确认仪表停在「手机互联」页面并退出官方投屏")
            }
        }
        try checkLocked()
        log("\(dashboard) 媒体协商完成，\(negotiated.width)×\(negotiated.height)@\(negotiated.fps)，等待仪表逐帧请求")
        startRouteWatch()
        startChannelWatch()
    }

    /// 探测只是"通知仪表可以投屏"，探不到主机不该让整条链在原地空转 8 秒。
    /// 这里对候选地址逐个快探（0.7 秒超时），先回话的那个就是这台车的仪表。
    private var probeInFlight = false
    /// 探测统一入口：退避与单飞只在这里判，所有踢门路径都走这一道门。
    /// 以前退避检查散在各调用方，有的路径（倒车恢复通知）根本没查，
    /// 退避期内照样敲门。force 只给 start() 的首次找车用——那时还没
    /// 连上，退避只会拖慢发现；其余重连踢门一律受退避约束。
    private func probe(force: Bool = false) throws {
        // 三条重连踢门路径可能同时触发，同一时刻只允许一轮探测，
        // 避免 129 次探测互相抢网络、拖慢恢复（日志实测）。
        condition.lock()
        if probeInFlight {
            condition.unlock()
            throw TailingError.timeout("探测进行中，跳过本轮")
        }
        if !force, let until = probeBackoffUntil, Date() < until {
            condition.unlock()
            throw TailingError.timeout("探测退避中，暂不敲门")
        }
        if !force, leftProjectionPageAt != nil {
            condition.unlock()
            throw TailingError.timeout("车机离开投屏页，保活等待返回，不敲探测口")
        }
        probeInFlight = true
        condition.unlock()
        defer { condition.lock(); probeInFlight = false; condition.unlock() }
        var lastError: Error?
        // 并行快探：所有候选同时探，先回话者胜，避免串行等 20 秒。
        if targets.count > 1 {
            let group = DispatchGroup(); let lock = NSLock(); var found: String?
            for candidate in targets {
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async { [self] in
                    defer { group.leave() }
                    if let socket = try? TailingSocket.create() {
                        defer { socket.close() }
                        if (try? socket.connect(localIP: "0.0.0.0", remoteIP: candidate, port: Port.probe, timeout: 0.7)) != nil,
                           let body = try? TailingProtocol.json(["phoneType": "Android", "packageName": phone.package]),
                           (try? socket.write(TailingProtocol.control(Command.probe, payload: body))) != nil,
                           let reply = try? TailingProtocol.readControl({ try socket.readExactly($0, timeout: 1.2) }),
                           // 并行探测也要校验 status：只认 probeAck 会把明确
                           // 拒绝（status:false）的地址当成命中，后面全程连错车机。
                           reply.command == Command.probeAck,
                           (try? TailingProtocol.object(reply.payload))?["status"] as? Bool == true {
                            lock.lock(); if found == nil { found = candidate }; lock.unlock()
                        }
                    }
                }
            }
            _ = group.wait(timeout: .now() + 2.5)
            if let found { noteProbeResult(success: true); targetIP = found; UserDefaults.standard.set(found, forKey: "panda.lastDashboardIP"); log("\(dashboard) 并行探测命中仪表 \(found)"); return }
        }
        for round in 1...2 {
            for candidate in targets {
                do {
                    let socket = try TailingSocket.create()
                    defer { socket.close() }
                    // 源地址交给系统按路由挑选：USB 网段下绑 Wi-Fi 地址会直接 EINVAL。
                    try socket.connect(localIP: "0.0.0.0", remoteIP: candidate, port: Port.probe, timeout: 0.7)
                    let body = try TailingProtocol.json(["phoneType": "Android", "packageName": phone.package])
                    try socket.write(TailingProtocol.control(Command.probe, payload: body))
                    let reply = try TailingProtocol.readControl { try socket.readExactly($0, timeout: 1.2) }
                    let text = String(data: reply.payload, encoding: .utf8) ?? ""
                    log("\(dashboard) 探测 ← \(candidate):\(Port.probe) 0x\(String(format: "%08x", reply.command)) \(text)")
                    guard reply.command == Command.probeAck, try TailingProtocol.object(reply.payload)["status"] as? Bool == true else {
                        throw TailingError.protocolFailure("仪表拒绝了投屏探测：\(text)")
                    }
                    noteProbeResult(success: true)
                    targetIP = candidate
                    UserDefaults.standard.set(candidate, forKey: "panda.lastDashboardIP")
                    log("\(dashboard) 仪表在 \(candidate)，正在等它回连 \(Port.control)/\(Port.media)/\(Port.video)")
                    return
                } catch {
                    lastError = error
                    log("\(dashboard) 探测 \(candidate):\(Port.probe) 第 \(round) 轮不通：\(error.localizedDescription)")
                    if let tailing = error as? TailingError, case .system(_, let code) = tailing, code == EPERM {
                        log("系统拒绝访问局域网（EPERM）。请到 iPhone「设置 → 隐私与安全性 → 本地网络」把 guodutongxun 打开后重试。")
                    }
                }
            }
        }
        noteProbeResult(success: false)
        throw lastError ?? TailingError.timeout("探测仪表")
    }

    // MARK: - 反向连接

    private func accept(_ server: TailingSocket, port: UInt16) {
        do {
            while true {
                let socket = try tracked(server.accept(remoteIP: targetIP))
                log("\(dashboard) ★ 仪表回连 TCP\(port)（来自 \(targetIP)）")
                if port == Port.control {
                    // 登记最新一条 10922：旧连接迟到的 FIN 不能误杀新连接。
                    condition.lock(); controlSocket = socket; condition.unlock()
                }
                if port == Port.video {
                    condition.lock()
                    if !closed {
                        // 倒车时车机会关掉 10920，回来时重新连一条。旧代码在 video 还占着时
                        // 直接把新连接关掉，车机之后就再也不来了——表现就是「车上黑屏、手机还在放」。
                        // 这里一律采用最新那条，旧的关掉。
                        let previous = video
                        video = socket
                        videoSince = Date()
                        videoLostAt = nil
                        leftProjectionPageAt = nil
                        kicksThisLoss = 0
                        neverVideoKicks = 0
                        lastNeverVideoKickAt = Date.distantPast
                        forceKeyframeOnce = true
                        condition.broadcast()
                        condition.unlock()
                        if previous != nil {
                            log("\(dashboard) ★ 车机重连 10920，用新通道顶掉旧通道")
                        }
                        previous?.close()
                    } else {
                        condition.unlock(); socket.close()
                    }
                }
                DispatchQueue.global(qos: .userInitiated).async { [self] in serve(socket, port: port) }
            }
        } catch { fail(error) }
    }

    /// 读一帧控制报文。不是所有车机都按「长度=整帧」写：
    /// 少数车机把长度写成负载长度、或者校验用别的算法。全按标准规则读会把整条链拆掉，
    /// 车机就一直停在「初始化中」。这里逐条试规则，试不出来就打出原始头部、跳过继续跑，
    /// 让日志留下证据而不是直接断开。
    private func readControlFrame(_ socket: TailingSocket) throws -> TailingProtocol.Control? {
        let head = try socket.readExactly(16, timeout: 3, waitForFirstByte: true)
        guard head.count == 16 else { throw TailingError.closed }
        let command = head.uint32LE(0)
        let lengthField = Int(head.uint32LE(4))
        let check = head.uint32LE(8)
        let identifier = head.uint32LE(12)
        let headHex = head.map { String(format: "%02x", $0) }.joined(separator: " ")
        var payloadLength: Int?
        var rule = ""
        if (16...8_388_608).contains(lengthField), check == command ^ UInt32(lengthField) {
            payloadLength = lengthField - 16; rule = "标准"
        } else if (16...8_388_608).contains(lengthField), check == command ^ UInt32(lengthField - 16) {
            // 长度是整帧、校验按负载长度算
            payloadLength = lengthField - 16; rule = "校验取负载长度"
        } else if lengthField <= 65_520, lengthField >= 0, check == command ^ UInt32(lengthField + 16) {
            // 长度字段本身是负载长度
            payloadLength = lengthField; rule = "长度取负载长度"
        } else if (16...8_388_608).contains(lengthField), check == UInt32(lengthField) {
            payloadLength = lengthField - 16; rule = "校验等于长度"
        } else if (16...8_388_608).contains(lengthField), check == command {
            payloadLength = lengthField - 16; rule = "校验等于命令"
        }
        guard let payloadLength else {
            let tail = (try? socket.readExactly(32, timeout: 0.3, waitForFirstByte: false)) ?? Data()
            let tailHex = tail.map { String(format: "%02x", $0) }.joined(separator: " ")
            log("\(dashboard) 控制帧头不认：hex=\(headHex)（命令=0x\(String(format: "%08x", command)) 长度=\(lengthField) 校验=0x\(String(format: "%08x", check))）后续字节=\(tailHex)")
            return nil
        }
        let payload = try socket.readExactly(payloadLength, timeout: 3, waitForFirstByte: false)
        guard payload.count == payloadLength else { throw TailingError.closed }
        if rule != "标准" { log("\(dashboard) 控制帧按备用规则解析（\(rule)）：命令=0x\(String(format: "%08x", command)) 头 hex=\(headHex)") }
        return TailingProtocol.Control(command: command, identifier: identifier, payload: payload)
    }

    private func serve(_ socket: TailingSocket, port: UInt16) {
        do {
            if port == Port.control {
                startSignalHeartbeat(socket)
                var unknownHeads = 0
                while true {
                    let request = try readControlFrame(socket)
                    if let request {
                        unknownHeads = 0
                        try control(socket, request)
                    } else {
                        unknownHeads += 1
                        if unknownHeads >= 12 { throw TailingError.protocolFailure(CWL("控制帧连续 12 次无法解析，放弃这条链路")) }
                    }
                }
            } else {
                var readingHeader = true
                while true {
                    let request = try TailingProtocol.readAuxiliary { count in
                        defer { readingHeader = false }
                        return try socket.readExactly(count, waitForFirstByte: readingHeader)
                    }
                    readingHeader = true
                    try media(socket, port: port, request)
                }
            }
        } catch {
            if port == Port.video, !isClosed {
                // 车机切回主页/切走投屏页/倒车只会关掉 10920，控制与媒体链路还在。
                // 这里不能整链拆掉（一整链拆就是 5 秒重新握手），只清掉视频通道等它回连。
                dropVideo(error, socket: socket)
                return
            }
            if port == Port.media, !isClosed {
                // 同理：10921 断掉时车机会自己重连（11:26 日志里 2 秒后就回来了），
                // 整链拆除会导致重新握手、黑屏几秒，这里只丢掉这一路。
                log("\(dashboard) 媒体通道断开（\(error.localizedDescription)），保留控制与视频链路，等车机回连 10921")
                enterSignalFastTier(reason: "媒体通道断开")
                condition.lock(); mediaStarted = false; condition.unlock()
                return
            }
            // 10922 干净断开（FIN）也是链路死亡：旧代码见 .closed 直接 return，
            // failure 不置位、checkHealth 永远通过，整条链变僵尸不重连。
            // 只有我们自己 close() 引发、或已被新 10922 顶掉的旧连接才静默。
            if port == Port.control {
                condition.lock(); let isCurrent = controlSocket == nil || controlSocket === socket; condition.unlock()
                if !isCurrent { return }
            }
            if let tailing = error as? TailingError, case .closed = tailing, isClosed { return }
            if !isClosed {
                condition.lock(); let since = videoSince; condition.unlock()
                let lived = since.map { String(format: "（10920 连入后 %.1f 秒）", Date().timeIntervalSince($0)) } ?? ""
                log("\(dashboard) TCP\(port) 链路中断：\(error.localizedDescription)\(lived)")
            }
            fail(error)
        }
    }

    // MARK: - 控制面

    private func control(_ socket: TailingSocket, _ request: TailingProtocol.Control) throws {
        controlSocket = socket
        let audioReply = (request.command & 0x7F000000) == 0x02000000 || (request.command & 0x7F000000) == 0x60000000
        if audioReply {
            let text = String(data: request.payload.prefix(120), encoding: .utf8) ?? "\(request.payload.count) 字节"
            log("\(dashboard) ★★ 车机回了音频通道命令 0x\(String(format: "%08x", request.command))：\(text)")
        }
        switch request.command {
        case Command.channelControl:
            try reply(socket, request.command, payload: Data())
        case Command.channelData:
            try reply(socket, request.command, payload: Data())
        case Command.clientInfo:
            try clientInfo(socket, request)
        case Command.querySpeed:
            log("\(dashboard) 仪表查询链路速度：\(String(data: request.payload, encoding: .utf8) ?? "")")
            try reply(socket, request.command,
                      payload: try TailingProtocol.json(["usbSpeed": 480, "wifiSpeed": 150]))
        case Command.checkSN:
            try checkSerialNumber(socket, request)
        case Command.heartbeat:
            try reply(socket, request.command, payload: Data())
        case 0x00010400:
            // 仪表要蓝牙 MAC（198 实测这一条必到）。真实亿连 App（驾驶伴侣 13.3.0）回的是
            // CLIENT_INFO 里的 bluetoothAddress/bluetoothName，回空的话车机拿不到地址就关蓝牙。
            // 12:47 日志看清了：这条不是“查询”，是仪表把**它自己**的蓝牙名/地址/PIN 告诉我们
            // （{"address":"2E:71:46:66:30:48","name":"GEELY_BT","pin":""}）。
            // 所以按 1.0.9 的做法只回空 ack，别塞我们自己的地址进去。
            let text = String(data: request.payload, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            log("\(dashboard) 仪表通报自家蓝牙：\(text.isEmpty ? "\(request.payload.count) 字节（非文本）" : text)")
            try reply(socket, request.command, payload: Data())
            // 不再主动向车机公告 {"bluetooth":4129}：这句会招来车机掐蓝牙。
            if !Self.skipBluetoothAnnounce {
                let announce = try TailingProtocol.json(["bluetooth": 4129])
                try socket.write(TailingProtocol.control(0x10460, payload: announce))
            } else {
                log("\(dashboard) 跳过 0x10460 蓝牙公告（保住 A2DP）")
            }
        case 0x00010040:
            log("\(dashboard) 仪表查询能力位 → 回 {supportFunction:\(Self.phoneSupportFunction)}")
            try reply(socket, request.command, payload: try TailingProtocol.json(["supportFunction": Self.phoneSupportFunction]))
        case 0x00010450:
            let now = Int(Date().timeIntervalSince1970)
            let body = try TailingProtocol.json(["time": now, "currentTime": now,
                                                 "currentTimeZone": TimeZone.current.identifier])
            try reply(socket, request.command, payload: body)
        case 0x00010020:
            log("\(dashboard) 仪表下发能力清单（\(request.payload.count) 字节）→ 回 \(String(format: "0x%08x", request.command &+ 1))")
            let hex = request.payload.prefix(104).map { String(format: "%02x", $0) }.joined(separator: " ")
            log("\(dashboard) 能力清单原始 hex=\(hex)")
            let caps: [String: Any] = ["supportFunction": Self.phoneSupportFunction,
                                       "supportH264IFrame": true,
                                       "supportScreenTouch": true,
                                       "supportExtendProtocol": true]
            try reply(socket, request.command, payload: try TailingProtocol.json(caps))
        case 0x00010350:
            // 1.5 原装把件按键解析（JSON 或小端 code/type），回 0x10351 空应答防车机重发。
            if let button = PandaInputParsing.parseButton(request.payload) {
                onInput?(.button(code: button.code, type: button.type))
            }
            try reply(socket, request.command &+ 1, payload: Data())
        case 0x00010470:
            // 车机把**它支持的全部命令**用一条 28947 字节的 {"cmds":[…]} 发过来。
            // 这是唯一能查到音频/TTS 命令号的入口，以前只打了前 24 字节 hex 等于白瞎。
            dumpCommandList(request.payload)
            try reply(socket, request.command &+ 1, payload: Data())
        default:
            // 198 实测：除 0x70xxxxxx 心跳与 0x80xxxxxx 拒绝回执外，车机对每条命令都等 cmd+1 空回包，
            // 少回一条它就不再往下走（250 实测卡在 0x10400 上就是这个原因）。
            if (request.command & 0xFF000000) == 0x70000000 || (request.command & 0xFF000000) == 0x80000000 {
                // 0x8xxxxxxx 是车机每两秒一条的拒绝回执，全打会把日志刷满，20 条汇总一条。
                rejectionEchoes += 1
                if rejectionEchoes == 1 || rejectionEchoes % 20 == 0 {
                    log(String(format: "\(dashboard) 控制通道回执 0x%08x（%d 字节，不回；累计 %d 条）",
                               request.command, request.payload.count, rejectionEchoes))
                }
            } else {
                let hex = request.payload.prefix(24).map { String(format: "%02x", $0) }.joined(separator: " ")
                // 实测车机对多数命令只要 cmd+1 的空回包就继续走；回 0x7F02（不支持）会让它把
                // 10920/10921 视频通道拆掉重连（11:26 日志：0x10600 回 0x7F02 后立刻 视频通道断开）。
                if request.command == 0x00010460,
                   let object = try? TailingProtocol.object(request.payload),
                   let reversing = object["reversing"] {
                    log("\(dashboard) 车机状态 0x10460 reversing=\(reversing)（倒车/屏幕切换）→ 回 0x10461 空")
                    handleReversing((reversing as? Int) ?? Int("\(reversing)") ?? 0)
                } else {
                    log(String(format: "\(dashboard) 未登记控制请求 0x%08x（%d 字节 hex=%@）→ 回 0x%08x 空",
                               request.command, request.payload.count, hex, request.command &+ 1))
                }
                try reply(socket, request.command &+ 1, payload: Data())
            }
        }
    }

    /// 0x10470：车机把"它支持哪些命令"整包发过来（实测 28947 字节）。
    /// 一次性刷 300 条日志会把日志页拖崩，所以这里只打前 240 条的摘要、
    /// 每条压到 220 字符以内，完整原文另存一份到沙盒 Documents 里供导出。
    private func dumpCommandList(_ payload: Data) {
        var cleaned = payload
        while cleaned.last == 0 { cleaned.removeLast() }
        // 原样存档，不管是不是合法 JSON，后面都有东西可查。
        if let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            try? cleaned.write(to: documents.appendingPathComponent("easyconn-cmds.json"))
        }
        guard let object = try? TailingProtocol.object(payload),
              let cmds = object["cmds"] as? [[String: Any]] else {
            let text = String(data: cleaned, encoding: .utf8) ?? ""
            log("\(dashboard) 0x10470 不是 {cmds:[…]} 结构（\(cleaned.count) 字节），原文前 200 字节：\(clip(text, 200))")
            return
        }
        let keys = Set(cmds.flatMap { $0.keys }).sorted()
        log("\(dashboard) 车机命令清单：共 \(cmds.count) 条，字段：\(clip(keys.joined(separator: ","), 300))")
        let shown = min(cmds.count, 40)
        for index in 0..<shown {
            let cmd = cmds[index]
            let scalars = keys.compactMap { key -> String? in
                guard let value = cmd[key] else { return nil }
                if let text = value as? String { return "\(key)=\(clip(text, 32))" }
                if let number = value as? NSNumber { return "\(key)=\(number)" }
                return nil
            }
            log("\(dashboard) #[\(index)] \(clip(scalars.joined(separator: " "), 220))")
        }
        if cmds.count > shown { log("\(dashboard) …其余 \(cmds.count - shown) 条见 Documents/easyconn-cmds.json") }
    }

    /// 按字符数截断，顺带保证不把代理对切开（切开会让日志页的 NSRange 崩）。
    private func clip(_ text: String, _ limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "…"
    }

    private func clientInfo(_ socket: TailingSocket, _ request: TailingProtocol.Control) throws {
        let encoded = String(data: request.payload, encoding: .utf8) ?? ""
        log("\(dashboard) ★ 仪表自报身份：\(encoded.prefix(240))")
        guard let object = try? TailingProtocol.object(request.payload) else {
            log("\(dashboard) 仪表身份不是 JSON，跳过")
            return
        }
        let name = (object["HUName"] ?? object["huName"]).map { "\($0)" } ?? "-"
        guard let huid = (object["HUID"] ?? object["huid"]).map({ "\($0)" }), !huid.isEmpty else {
            throw TailingError.protocolFailure("仪表自报身份缺少 HUID")
        }
        condition.lock(); let identity = self.identity; condition.unlock()
        guard let identity else { throw TailingError.closed }
        let signature = try identity.sign(huid)
        let replyObject: [String: Any] = [
            "pxcVersion": "1.0.2",
            "phoneUUID": identity.phoneID,
            "phoneBrand": "Apple",
            "phoneModel": phone.model,
            "phoneOsVersion": phone.systemVersion,
            "phoneOs": "iOS",
            "package": phone.package,
            "versionCode": phone.versionCode,
            "token": 0,
            "pubkey": try identity.publicKey().base64EncodedString(),
            "encryptedHUID": signature.base64EncodedString(),
            "bluetoothName": Self.reportBluetoothName(),
            "supportH264IFrame": true,
            "supportFunction": Self.phoneSupportFunction,
            "appVersionFingerPrint": "carwithin"
        ]
        try reply(socket, request.command, payload: try TailingProtocol.json(replyObject))
        condition.lock(); controlSocket = socket; condition.unlock()
        // 278：实测断开时间≈控制心跳次数的 3~4 倍（1.2s→4.2s，0.5s→1.8s），
        // 说明很可能是我们自己发的 0x70000000 触发了车机侧拆除。这里先完全不发。
        if ProcessInfo.processInfo.environment["CW_CONTROL_HEARTBEAT"] == "1" { startHeartbeat(socket) }
        condition.lock()
        self.signatureBase64 = signature.base64EncodedString()
        self.huid = huid
        condition.broadcast()
        condition.unlock()
        let channel = object["channel"].map { "\($0)" } ?? "-"
        let flavor = object["flavor"].map { "\($0)" } ?? "-"
        let btName = (object["btName"] ?? object["BTName"]).map { "\($0)" } ?? ""
        let btAddress = (object["btAddress"] ?? object["btAddr"]).map { "\($0)" } ?? ""
        let btPolicy = (object["bluetoothPolicy"]).map { "\($0)" } ?? "-"
        log("\(dashboard) 仪表蓝牙：name=\(btName.isEmpty ? "空" : btName) addr=\(btAddress.isEmpty ? "空" : btAddress) policy=\(btPolicy)")
        log("\(dashboard) 本机回应蓝牙名：\(Self.reportBluetoothName().isEmpty ? "空（有意不上报，保住 A2DP）" : Self.reportBluetoothName())")
        log("\(dashboard) 仪表型号=\(name) HUID=\(huid) channel=\(channel) flavor=\(flavor)，已回应本机 RSA 身份")
    }

    /// 实测结论（b62/b63）：只要在 CLIENT_INFO 里报出手机蓝牙名、并主动发 0x10460 公告，
    /// 车机就会去把 A2DP 掐掉；两条都撤掉之后蓝牙一路不断，声音走 GEELY_BT2 正常出声。
    /// 所以这里固定不上报名字、不公告。
    static let skipBluetoothAnnounce = true
    static var reportBluetoothName: () -> String = { "" }

    /// 车机会拿这个 bluetoothName 去连手机的蓝牙；写死假名字会让它连不上、甚至顶掉已有连接。
    static func phoneBluetoothName() -> String {
        #if canImport(UIKit)
        let name = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "iPhone" : name
        #else
        return "iPhone"
        #endif
    }

    /// 身份应答成功的那条控制连接上，手机侧要主动发心跳（198 的链路就是靠它撑住 21 秒+）。
    /// 少发这一路，车机在 2~4 秒后就把 10920/10921 一起 RST 掉（252~255 实测）。
    private func startHeartbeat(_ socket: TailingSocket) {
        condition.lock()
        // 单飞：同一 socket 不重复起；新 socket 顶掉旧线程（旧标记
        // heartbeatStarted 永不复位，新连接的心跳永远起不来）。
        if heartbeatStarted, heartbeatSocket === socket { condition.unlock(); return }
        heartbeatStarted = true
        heartbeatSocket = socket
        heartbeatGeneration += 1
        let generation = heartbeatGeneration
        condition.unlock()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            while true {
                Thread.sleep(forTimeInterval: 0.5)
                self.condition.lock()
                let current = self.heartbeatGeneration == generation
                self.condition.unlock()
                if self.isClosed || !current { return }
                do {
                    try socket.write(TailingProtocol.control(Command.heartbeat, payload: Data()))
                } catch {
                    self.condition.lock()
                    if self.heartbeatGeneration == generation {
                        self.heartbeatStarted = false; self.heartbeatSocket = nil
                    }
                    self.condition.unlock()
                    return
                }
                self.condition.lock()
                self.heartbeatCount += 1
                let count = self.heartbeatCount
                self.condition.unlock()
                if count <= 3 || count % 10 == 0 {
                    self.log("\(self.dashboard) 手机心跳 #\(count) 已发 0x70000000")
                }
            }
        }
    }

    private func checkSerialNumber(_ socket: TailingSocket, _ request: TailingProtocol.Control) throws {
        let text = String(data: request.payload, encoding: .utf8) ?? ""
        let object = (try? TailingProtocol.object(request.payload)) ?? [:]
        let sn = object["sn"].map { "\($0)" } ?? ""
        log("\(dashboard) SN 校验：\(text)")
        let ack: [String: Any] = ["isOk": true, "errCode": 0, "errMsg": "", "id": sn, "client_set": "easy_conn"]
        try reply(socket, request.command, payload: try TailingProtocol.json(ack))
        let result: [String: Any] = ["isOk": true, "errCode": 0, "errMsg": "", "id": sn, "client_set": "easy_conn"]
        try socket.write(TailingProtocol.control(0x201c0, payload: try TailingProtocol.json(result)))
        log("\(dashboard) → SN 校验通过")
    }

    /// 198 原始链路在开流后立刻发的五条反向通知（identifier 1..5）：
    /// 0x204C0 状态、0x20020 竖屏虚拟显示、0x20030 横屏虚拟显示、0x20050 空、0x205A0 遮罩。
    /// 车机靠这几条知道"手机开了一个 1024×500 的虚拟显示给它"，缺了它 4 秒就把会话拆掉。
    private func sendReverseStart(_ socket: TailingSocket) {
        let portrait: [String: Any] = ["displayRotation": 0, "width": 500, "height": 1024,
                                      "enableAccessibility": false, "enableAOAHid": false, "mode": 2]
        let landscape: [String: Any] = ["displayRotation": 0, "width": 1024, "height": 500,
                                        "enableAccessibility": false, "enableAOAHid": false, "mode": 1]
        do {
            try socket.write(TailingProtocol.control(0x000204C0, identifier: 1,
                                                     payload: TailingProtocol.json(["state": 0, "msg": ""])))
            try socket.write(TailingProtocol.control(0x00020020, identifier: 2,
                                                     payload: TailingProtocol.json(portrait)))
            try socket.write(TailingProtocol.control(0x00020030, identifier: 3,
                                                     payload: TailingProtocol.json(landscape)))
            try socket.write(TailingProtocol.control(0x00020050, identifier: 4, payload: Data()))
            try socket.write(TailingProtocol.control(0x000205A0, identifier: 5,
                                                     payload: TailingProtocol.json(["isMaskVisible": false])))
            log("\(dashboard) → 反向开局 0x204C0/0x20020/0x20030/0x20050/0x205A0 已发（198 五条）")
        } catch {
            log("\(dashboard) 反向开局发送失败：\(error.localizedDescription)")
        }
    }

    /// 官方（亿连 ECP 参考实现）的信令通道保活：收到 HELLO 后周期发空帧，
    /// 期间每 14 秒补一条 0x70000000。这条链断了车机会在 ~4 秒后整链 RST。
    /// Siri / 导航接管音频时源头停帧，正是车机最容易拆链的时候：这段时间把空帧
    /// 加密到 0.6 秒；0x70000000 仍按 14 秒一条发——278 实测按「心跳次数」算，
    /// 密集发 0x70000000 反而让车机更快把链路拆掉。
    private func noteProbeResult(success: Bool) {
        condition.lock()
        if success {
            consecutiveProbeFailures = 0; probeBackoffUntil = nil
        } else {
            consecutiveProbeFailures += 1
            let backoff = min(30.0, 6.0 * pow(2.0, Double(min(consecutiveProbeFailures - 1, 3))))
            probeBackoffUntil = Date().addingTimeInterval(backoff)
        }
        condition.unlock()
    }

    /// 进入信令保活快速档并立即补发一条空帧（1.5 的「补发保活」）：
    /// 会话最容易被车机判死的时刻（切屏/倒车/通道断开/刚回来）把节拍加密，
    /// 窗口过后心跳线程自己回落 2 秒节奏。
    private func enterSignalFastTier(reason: String, seconds: TimeInterval = 15) {
        condition.lock()
        let until = Date().addingTimeInterval(seconds)
        if signalFastUntil == nil || until > (signalFastUntil ?? .distantPast) {
            signalFastUntil = until; signalFastReason = reason
        }
        let socket = controlSocket
        condition.unlock()
        if let socket, !isClosed {
            try? socket.write(TailingProtocol.control(0, payload: Data()))
        }
    }

    private func startSignalHeartbeat(_ socket: TailingSocket) {
        if ProcessInfo.processInfo.environment["CW_SIGNAL_HEARTBEAT"] == "0" {
            log("\(dashboard) 信令保活被 CW_SIGNAL_HEARTBEAT=0 关闭")
            return
        }
        condition.lock()
        signalHeartbeatActive = true
        signalHeartbeatGeneration += 1
        let generation = signalHeartbeatGeneration
        controlSocket = socket
        condition.unlock()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var tick = 0
            var fast = false
            var lastWake: TimeInterval = ProcessInfo.processInfo.systemUptime
            while true {
                guard let self = self, self.signalHeartbeatActive, !self.isClosed else { return }
                self.condition.lock()
                let current = self.signalHeartbeatGeneration == generation
                self.condition.unlock()
                guard current else { return }
                self.condition.lock()
                let fastUntil = self.signalFastUntil
                let fastReason = self.signalFastReason
                let waitingReturn = self.leftProjectionPageAt != nil
                self.condition.unlock()
                let inFastWindow = fastUntil.map { Date() < $0 } ?? false
                let wanted = AudioTakeover.isActive || inFastWindow || waitingReturn
                if wanted != fast {
                    fast = wanted
                    if fast {
                        let why = AudioTakeover.isActive ? "Siri 接管期间"
                            : (waitingReturn ? "车机离开投屏页，保活等待返回" : fastReason)
                        self.log("\(self.dashboard) 会话保活进入快速档：0.6 秒（\(why)）")
                    } else {
                        self.log("\(self.dashboard) 会话保活回落 2 秒节奏")
                    }
                }
                Thread.sleep(forTimeInterval: fast ? 0.6 : 2.0)
                guard !self.isClosed else { return }
                tick += 1
                let now = ProcessInfo.processInfo.systemUptime
                let wake = now - lastWake >= 14
                do {
                    try socket.write(TailingProtocol.control(wake ? Command.heartbeat : 0, payload: Data()))
                    if wake {
                        lastWake = now
                        self.log("\(self.dashboard) 信令保活 #\(tick) → 0x70000000")
                    }
                } catch {
                    return
                }
            }
        }
    }

    private func reply(_ socket: TailingSocket, _ command: UInt32, payload: Data) throws {
        try socket.write(TailingProtocol.control(command &+ 1, payload: payload))
    }

    /// 官方（亿连 ECP 参考实现）对「未知控制请求」的应答：cmd 固定 0x7F02、负载空。
    private func replyUnsupported(_ socket: TailingSocket) throws {
        try socket.write(TailingProtocol.control(0x00007F02, payload: Data()))
    }

    // MARK: - 通道看门狗（倒车/车机切走后车机不回连时主动踢一次）

    private func startChannelWatch() {
        guard recoveryWatch == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "guodutongxun.channel.watch"))
        timer.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1))
        timer.setEventHandler { [weak self] in self?.checkChannels() }
        recoveryWatch = timer
        timer.resume()
    }

    /// 车机 0x10460 的 reversing：4112=进倒车/切走，4113=回来。
    private func handleReversing(_ code: Int) {
        condition.lock()
        if code == 4112 {
            reverseSeenAt = Date()
            reversingBeganAt = Date()
            leftProjectionPageAt = Date()
            stallAfterReturnAt = nil
            reverseReturnedAt = nil
            condition.broadcast(); condition.unlock()
            log("\(dashboard) 车机报了 4112（倒车/切屏）：先看 10920 会不会关——关了才是真倒车")
            log("\(dashboard) 车机已离开投屏页面，正在保活等待其返回")
            enterSignalFastTier(reason: "车机离开投屏页")
        } else if code == 4113 {
            // 只有「真的停过帧的倒车」才算：普通切屏（Siri/导航/回主页）在 isReversing()
            // 里已经把 reversingBeganAt 清掉，这里不会记，避免喊 Siri 也被整段重启。
            if reversingBeganAt != nil { reverseExitAt = Date() }
            // 无论真倒车还是单纯切屏，都记下「回来」这一刻：后面 10 秒不拉帧就是卡死。
            reverseReturnedAt = Date()
            pullsAtReturn = pulls
            framesAtReturn = framesSent
            reverseNotifySent = false
            forceKeyframeOnce = true
            reversingBeganAt = nil
            leftProjectionPageAt = nil
            condition.broadcast(); condition.unlock()
            log("\(dashboard) 车机离开倒车/切走（4113），恢复送帧")
            enterSignalFastTier(reason: "车机刚回到投屏页", seconds: 10)
        } else {
            condition.unlock()
        }
    }

    /// 倒车/切走期间不送帧（送也白送，车机不拉）。
    ///
    /// 关键：4112 只是「倒车或切屏」的统称，真倒车时车机会把 10920 一起关掉，
    /// 而 Siri / 导航 / 回主页这类切屏不会关。以前 4112 一到就无条件停帧，
    /// 车机的亿连客户端等画面等不到（144 实测 09:20:04 收到 4112、09:20:11 就把
    /// 10920/10921/10922 一起 reset），于是被判成「倒车断画面」整条 CarPlay 重启 ——
    /// 用户看到的就是「一喊 Siri 就断连」。现在只有 10920 真的不在才停帧。
    func isReversing() -> Bool {
        condition.lock()
        guard let began = reversingBeganAt else { condition.unlock(); return false }
        let waited = Date().timeIntervalSince(began)
        let videoAlive = video != nil
        var clearedByScreenSwitch = false
        if videoAlive, waited >= 1.5 {
            reversingBeganAt = nil
            leftProjectionPageAt = nil
            clearedByScreenSwitch = true
        } else if !videoAlive {
            // 4112 + 10920 真没了 = 车机去看后视了，这才是需要全量重启的真倒车。
            reverseVideoClosedAt = Date()
            if waited >= 30 { reversingBeganAt = nil; leftProjectionPageAt = nil }
        }
        let counting = reversingBeganAt != nil
        condition.unlock()
        if clearedByScreenSwitch {
            log("\(dashboard) 4112 但 10920 还在：只是切屏，继续送帧")
        }
        // 10920 还连着就不算倒车：继续送，别让车机等不到画面把链路拆了。
        if videoAlive { return false }
        return counting
    }

    /// 倒车后车机把链路拆了：这时必须让上层真正 stop + toggle 一次 CarPlay，只重绑端口是没用的。
    ///
    /// 只认「4112 且 10920 被关掉」的真倒车。以前只要 60 秒内见过 4112 就判定倒车，
    /// 结果喊 Siri 导航时车机切屏、自己把链路 reset，也会被当成倒车把整条 CarPlay 重启
    /// （147 实测 09:43:44 收到 4112、09:44:07 车机静默 18 秒后 reset，白黑屏 20 秒）。
    var needsHardRestart: Bool {
        condition.lock(); defer { condition.unlock() }
        guard let seen = reverseVideoClosedAt else { return false }
        return Date().timeIntervalSince(seen) <= 60
    }

    /// 真倒车回来后的 45 秒内：车机经常把 10922/10921/10920 整条拆掉，只重连亿连必然空转，
    /// 这时不再重试，直接交给上层「关掉 CarPlay 再重开」。
    var recentlyReturnedFromReverse: Bool {
        condition.lock(); defer { condition.unlock() }
        guard let exit = reverseExitAt else { return false }
        return Date().timeIntervalSince(exit) <= 45
    }

    /// 倒车/切屏回来之后车机一直不拉帧（前台 15 秒、锁屏 3 秒判定，30 秒内有效）。
    var stalledAfterReverseReturn: Bool {
        condition.lock(); defer { condition.unlock() }
        guard let at = stallAfterReturnAt else { return false }
        // 锁屏也要能立刻回连：之前后台一律不判定，结果整段锁屏只能等解锁。
        // 现在后台只等 3 秒，车机回来不拉帧就马上整段重连。
        return Date().timeIntervalSince(at) <= 30
    }

    private func checkChannels() {
        condition.lock()
        let stopped = closed || failure != nil
        let lostAt = videoLostAt
        let missingVideo = video == nil
        let needMedia = !mediaStarted
        let pending = resumePendingAt
        let hasVideo = video != nil
        let negotiatedAt = mediaNegotiatedAt
        let sincePending = pending.map { Date().timeIntervalSince($0) } ?? 0
        // 10922/10921/10920 都还在：车机只是不拉帧，10930 这个探测口在投屏期间本来就是关的，
        // 去敲门只会白等。这种情况改成主动推帧。
        // 通道真的没了（video 没了或媒体没起来）才值得去敲门重连。
        let channelsBroken = missingVideo || needMedia
        var extendPush = false
        if pending != nil, !channelsBroken, video != nil, pushRounds < 60,
           pushUntil == nil || Date() >= (pushUntil ?? Date()) {
            pushRounds += 1
            pushUntil = Date().addingTimeInterval(8)
            extendPush = true
        }
        let sinceKick = lastResumeKickAt.map { Date().timeIntervalSince($0) } ?? 999
        // 离开投屏页等待返回期间不敲 10930（会被拒）；探测退避期内也不重复敲门。
        let waitingReturn = leftProjectionPageAt != nil
        let probeCoolingDown = probeBackoffUntil.map { Date() < $0 } ?? false
        let resumeReady = pending != nil && channelsBroken && !resumeKickBusy && !probeCoolingDown
            && (resumeKicks == 0 ? sincePending >= 2 : sinceKick >= 6)
        // 倒车/切屏回来车机还不拉帧：它停在后视或卡在自己的画面，推帧没用，
        // 标记卡死，让推流线程抛错，走上层「关掉 CarPlay 再重开」。
        // 前台给 15 秒（车机自己回来的情况不少），锁屏只给 3 秒——锁屏时用户看不见画面，
        // 干等就是「断了半天不回连」，所以尽早整段重连。
        var stalledNow = false
        // 4113 回来 2 秒不拉帧先重新通知仪表开投屏；最后拉帧看门狗：
        // 回来后拉帧没有持续恢复（<30 帧）且距最后一次拉帧 ≥5 秒，
        // 或回来满 10 秒仍没拉满 30 帧（慢拉也算卡），判定卡死整段重启。
        // 只拉一帧就停的情况由此覆盖，不再被一帧清掉检测。
        let stallWindow: TimeInterval = 5
        var reverseNotify = false
        if reverseReturnedAt != nil, framesSent - framesAtReturn >= 30, pulls == pullsAtReturn {
            // 推帧模式恢复：帧持续送出满约 1 秒，撤卡死检测。
            reverseReturnedAt = nil
            stallAfterReturnAt = nil
            reverseNotifySent = false
        }
        if let returned = reverseReturnedAt, !stopped, pulls - pullsAtReturn < 30 {
            let sinceReturn = Date().timeIntervalSince(returned)
            let sinceLastPull = lastPullAt.map { Date().timeIntervalSince($0) } ?? sinceReturn
            if sinceReturn >= 2, pulls == pullsAtReturn, !reverseNotifySent {
                reverseNotifySent = true
                reverseNotify = true
                forceKeyframeOnce = true
            }
            if (sinceReturn >= stallWindow && sinceLastPull >= stallWindow) || sinceReturn >= 10,
               stallAfterReturnAt == nil {
                stallAfterReturnAt = Date()
                stalledNow = true
            }
        }
        let canKickResume = hasVideo && resumeReady
        if canKickResume {
            resumeKicks += 1
            lastResumeKickAt = Date()
            resumeKickBusy = true
        }
        // 重连后车机只回连 10922/10921、迟迟不下 10920（它自己以为视频通道还开着）。
        // 这时干等就是「车上一直黑、手机上看不出在回连」，主动去 10930 再敲一次门，
        // 让它重新走一遍开投屏流程、把 10920 连上来。
        var neverVideoKick = false
        if configured, missingVideo, !stopped, !waitingReturn, !probeCoolingDown, let negotiatedAt,
           Date().timeIntervalSince(negotiatedAt) >= 2.5,
           neverVideoKicks < 8,
           Date().timeIntervalSince(lastNeverVideoKickAt) >= 6 {
            neverVideoKicks += 1
            lastNeverVideoKickAt = Date()
            neverVideoKick = true
        }
        let kickNo = neverVideoKicks
        condition.broadcast()
        condition.unlock()

        if reverseNotify, !stopped {
            log("\(dashboard) 倒车回来 2 秒没拉帧，重新通知仪表开投屏")
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self, !self.isClosed else { return }
                // probe() 自带单飞锁，与其它探测路径不冲突；全断时 closed 已置位不会发。
                do { try self.probe(); self.log("\(self.dashboard) 倒车恢复通知已发出，等它拉帧") }
                catch { self.log("\(self.dashboard) 倒车恢复通知失败：\(error.localizedDescription)") }
            }
        }
        if extendPush {
            log("\(dashboard) 车机不拉帧，改为主动推帧（第 \(pushRounds) 轮，8 秒）")
        }
        if neverVideoKick {
            log("\(dashboard) 车机还没连 10920，重新通知仪表开投屏（第 \(kickNo) 次）")
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self, !self.isClosed else { return }
                do {
                    try self.probe()
                    self.log("\(self.dashboard) 开投屏通知已发出，等车机连 10920")
                } catch {
                    self.log("\(self.dashboard) 开投屏通知失败：\(error.localizedDescription)")
                }
            }
        }
        if stalledNow {
            log("\(dashboard) 倒车回来后拉帧未持续恢复（最后拉帧看门狗），准备立刻整段重开 CarPlay")
        }
        guard !stopped else { return }

        if canKickResume {
            log("\(dashboard) 倒车回来没拉帧，主动拉起画面（第 \(resumeKicks) 次，已等 \(String(format: "%.1f", sincePending)) 秒）")
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { return }
                defer {
                    self.condition.lock(); self.resumeKickBusy = false; self.condition.unlock()
                }
                guard !self.isClosed else { return }
                do {
                    try self.probe()
                    self.log("\(self.dashboard) 拉起画面的通知已发出（第 \(self.resumeKicks) 次），等仪表回连并继续拉帧")
                } catch {
                    self.log("\(self.dashboard) 拉起画面第 \(self.resumeKicks) 次失败：\(error.localizedDescription)")
                }
            }
        }

        guard missingVideo, let lostAt, !waitingReturn, !probeCoolingDown else { return }
        let since = Date().timeIntervalSince(lostAt)
        guard since >= 3, Date().timeIntervalSince(lastKickAt) >= 8 else { return }
        lastKickAt = Date()
        kicksThisLoss += 1
        log("\(dashboard) 视频通道已断开 \(String(format: "%.1f", since)) 秒，重新通知仪表开投屏（第 \(kicksThisLoss) 次）"
            + (needMedia ? "，媒体通道也不在" : ""))
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self, !self.isClosed else { return }
            do {
                try self.probe()
                self.log("\(self.dashboard) 重连通知已发出，等仪表回连 10920/10921")
            } catch {
                self.log("\(self.dashboard) 重连通知失败：\(error.localizedDescription)")
            }
        }
    }

    // MARK: - 路由采样（b62 用来判断蓝牙到底什么时候掉）

    private var routeWatch: DispatchSourceTimer?
    private var rejectionEchoes = 0

    private func startRouteWatch() {
        guard routeWatch == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "guodutongxun.route.watch"))
        timer.schedule(deadline: .now() + .seconds(5), repeating: .seconds(10))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let session = AVAudioSession.sharedInstance()
            let outputs = session.currentRoute.outputs.map { "\($0.portType.rawValue)(\($0.portName))" }.joined(separator: ",")
            let inputs = session.currentRoute.inputs.map { $0.portType.rawValue }.joined(separator: ",")
            self.log("\(self.dashboard) 路由采样：出=\(outputs.isEmpty ? "无" : outputs) 入=\(inputs.isEmpty ? "无" : inputs)")
        }
        routeWatch = timer
        timer.resume()
    }

    // MARK: - 媒体面

    private func media(_ socket: TailingSocket, port: UInt16, _ request: TailingProtocol.Auxiliary) throws {
        switch request.command {
        case Command.configCapture:
            let body = request.payload
            let hex = body.prefix(64).map { String(format: "%02x", $0) }.joined(separator: " ")
            log("\(dashboard) 仪表下发采集配置 \(body.count) 字节 hex=\(hex)")
            var size: MediaSize
            var width = 1024, height = 500, fps = 30, encoder = 2, ext = 0
            if let parsed = try? Self.validatedMediaSize(body) {
                size = parsed
                width = Int(body.uint16LE(0)); height = Int(body.uint16LE(2))
                fps = parsed.fps; encoder = Int(body.uint32LE(8))
                ext = body.count >= 30 ? Int(body[body.startIndex + 29]) : 0
            } else {
                // 车机实际用的是官方 ReqConfig 结构（宽高/帧率/displayId/方向位/码率/HUID…），
                // 各品牌字节不完全一致：能取到合理值就用它，取不到才退回 1024×500@30。
                // 这套结构不写死某一台车机，换成别的安卓亿连车机也能按它自己的要求投。
                let rawWidth = Int(body.uint16LE(0))
                let rawHeight = body.count >= 4 ? Int(body.uint16LE(2)) : 0
                let rawFPS = body.count >= 8 ? Int(body.uint32LE(4)) : 0
                let bitrate = body.count >= 24 ? Int(body.uint32LE(20)) : 0
                width = (240...1920).contains(rawWidth) ? rawWidth : 1024
                height = (240...1080).contains(rawHeight) ? rawHeight : 500
                fps = min((15...60).contains(rawFPS) ? rawFPS : 30, 30)
                encoder = body.count >= 32 ? 2 : 2
                size = MediaSize(width: width & ~1, height: height & ~1, fps: fps)
                log("\(dashboard) 采集配置按官方 ReqConfig 解析：原始 \(rawWidth)×\(rawHeight)@\(rawFPS) 码率字段=\(bitrate) → 采用 \(width)×\(height)@\(fps)")
            }
            let alignedWidth = size.width, alignedHeight = size.height
            condition.lock()
            let changed = configured && negotiated != size
            condition.unlock()
            guard !changed else { throw TailingError.protocolFailure("熊猫会话内媒体尺寸发生变化，请重新连接") }
            // 263：照官方 ECRVControlManager -setRvConfig:Rly:originData: 的字节形态回 17。
            // 官方解析 16 的位置（相对 payload）：[0..1] 宽 u16、[2..3] 高 u16、[4..7] fps、
            // [8..11] displayId、[12..15] 方向位掩码（0x2/0x4/0x1）、[16..17] minQ、[18..19] maxQ、
            // [20..23] bitRate、[26..29] videoType/supportExtend、[32..] base64(HUID)。
            // 官方 17 = 8 字节：[0..3] displayId（为 0 时取方向位掩码命中值）、[4..7] = 高<<16 | 宽。
            var oriented: UInt32 = 0
            if body.count >= 0x10 {
                let displayId = body.uint32LE(8)
                let flags = body.uint32LE(12)
                if displayId != 0 {
                    oriented = displayId
                } else if flags & 0x2 != 0 {
                    oriented = 2
                } else if flags & 0x4 != 0 {
                    oriented = 4
                } else if flags & 0x1 != 0 {
                    oriented = 1
                }
                log("\(dashboard) 官方字段：displayId=\(displayId) 方向位=0x\(String(flags, radix: 16)) minQ=\(body.uint16LE(16)) maxQ=\(body.uint16LE(18))")
            }
            // 255 实测可用的 17：9 字节负载（编码器 u32 + 宽 u16 + 高 u16 + ext）。
            // 263 的官方 8 字节形态反而让车机只拉 1 帧就停，这里回退。
            var payload = Data()
            payload.appendLE(UInt32(encoder == 0 ? 2 : encoder))
            payload.appendLE(UInt16(alignedWidth))
            payload.appendLE(UInt16(alignedHeight))
            payload.append(UInt8(truncatingIfNeeded: ext))
            try socket.write(TailingProtocol.auxiliary(Command.configCapture + 1, token: request.token, payload: payload))
            condition.lock()
            negotiated = MediaSize(width: alignedWidth, height: alignedHeight, fps: fps > 0 ? fps : 30)
            configured = true
            mediaNegotiatedAt = Date()
            condition.broadcast()
            condition.unlock()
            log("\(dashboard) 仪表要求 \(width)×\(height)@\(fps) 编码器=\(encoder) → 回 17（\(alignedWidth)×\(alignedHeight)）")
        case Command.getVersion:
            var payload = Data()
            payload.appendLE(UInt32(3))
            payload.appendLE(UInt32(1))
            try socket.write(TailingProtocol.auxiliary(Command.getVersion + 1, token: request.token, payload: payload))
        case Command.mediaHeartbeat:
            condition.lock(); beats += 1; let beatNo = beats; condition.unlock()
            log("\(dashboard) 媒体心跳 #\(beatNo) → 回 65")
            try socket.write(TailingProtocol.auxiliary(Command.mediaHeartbeat + 1, token: request.token, payload: Data()))
        case Command.configExtend:
            let payload = try TailingProtocol.json(["state": 0])
            try socket.write(TailingProtocol.auxiliary(Command.configExtend + 1, token: request.token, payload: payload))
            log("\(dashboard) 扩展采集配置 \(request.payload.count) 字节 → 回 97")
        case Command.dataStart:
            condition.lock()
            guard configured else { condition.unlock(); throw TailingError.protocolFailure("熊猫在媒体配置前请求开流") }
            let repeated = mediaStarted
            mediaStarted = true
            if repeated {
                resumePendingAt = Date(); resumeKicks = 0; lastResumeKickAt = nil
                // 车机倒车回来发了一次 112，然后就不发 114 了。这时不能干等：
                // 直接把帧主动推上去，车机肯收就会亮；它一拉 114 就自动退回拉帧驱动。
                pushRounds = 0
                pushUntil = Date().addingTimeInterval(8)
                forceKeyframeOnce = true
            }
            condition.broadcast(); condition.unlock()
            try socket.write(TailingProtocol.auxiliary(Command.dataStart + 1, token: request.token, payload: Data()))
            log(repeated
                ? "\(dashboard) 仪表再次开流（倒车/切走回来后恢复）→ 回 113，等它拉帧"
                : "\(dashboard) 仪表要求开流，已回 113（空负载）")
        case Command.dataNext:
            condition.lock()
            pushUntil = nil; pushRounds = 0
            resumePendingAt = nil
            resumeKicks = 0
            lastResumeKickAt = nil
            resumeKickBusy = false
            pulls += 1
            lastPullAt = Date()
            // 只拉一帧不算恢复：持续拉满约 1 秒（30 帧）才撤卡死检测。
            // 旧代码一拉帧就清 reverseReturnedAt/stall，回来拉一帧再卡死
            // 就永远没人判定，画面冻在最后一帧。
            if reverseReturnedAt != nil, pulls - pullsAtReturn >= 30 {
                stallAfterReturnAt = nil
                reverseReturnedAt = nil
                reverseNotifySent = false
            }
            let pullNo = pulls
            if pullNo <= 5 || pullNo % 300 == 0 {
                log("\(dashboard) 拉帧 #\(pullNo)（已送 \(framesSent) 帧）")
            }
            frameRequested = true
            condition.broadcast()
            condition.unlock()
        case 32:
            // 触控严格按 1.5 来：1.5 的 parseTouch 解析 (x, y, slot, down) 原像素与真实槽位，
            // 再交回 1.5 的 handlePandaInput（/1024、/500 归一化 + TouchSlots + 原装日志）。
            // 协议应答按 PXC 规矩立即回 33（cmd+1）并放在最前，绝不让 CarPlay HID 处理拖慢回包。
            let body = request.payload
            condition.lock()
            let inputHook = onInput
            let legacyTouch = onTouch
            let w = Double(negotiated.width), h = Double(negotiated.height)
            condition.unlock()
            try socket.write(TailingProtocol.auxiliary(33, token: request.token, payload: Data()))
            // parseTouch 失败就丢弃，绝不伪造：旧兜底把解析不了的包硬凑成
            // slot 0 的触摸（坐标/按下全是猜的），会凭空点按、还会顶掉真手指。
            if let touch = PandaInputParsing.parseTouch(body) {
                if let inputHook {
                    inputHook(.touch(x: touch.x, y: touch.y, slot: touch.slot, down: touch.down))
                } else {
                    let nx = w > 0 ? min(max(Double(touch.x) / w, 0), 1) : 0
                    let ny = h > 0 ? min(max(Double(touch.y) / h, 0), 1) : 0
                    legacyTouch?(touch.slot, nx, ny, touch.down)
                }
            } else {
                condition.lock(); touchParseFailures += 1; let failures = touchParseFailures; condition.unlock()
                if failures == 1 || failures % 50 == 0 {
                    let hex = body.prefix(16).map { String(format: "%02x", $0) }.joined(separator: " ")
                    log("\(dashboard) 触摸包解析失败已丢弃（累计 \(failures) 次，\(body.count) 字节）hex=\(hex)")
                }
            }
        default:
            log(String(format: "\(dashboard) 媒体通道 TCP%d 未命名命令 %d（%d 字节）→ 回 cmd+1 空",
                       Int(port), Int(request.command), request.payload.count))
            try socket.write(TailingProtocol.auxiliary(request.command &+ 1, token: request.token, payload: Data()))
        }
    }

    // MARK: - 逐帧发送

    func waitForH264Request() throws {
        condition.lock()
        defer { condition.unlock() }
        var waited = 0.0
        while !closed && failure == nil && !frameRequested && video != nil {
            // 倒车回来卡死已判定：立刻抛错整段重启，不等满 10 秒拉帧超时。
            if stallAfterReturnAt != nil { throw TailingError.timeout("倒车回来车机一直不拉帧") }
            if let until = pushUntil, Date() < until { return }   // 推帧模式放行
            if waited >= 10 {
                if video == nil { frameRequested = false; return }
                throw TailingError.timeout("等待仪表逐帧拉取画面")
            }
            _ = condition.wait(until: Date().addingTimeInterval(1))
            waited += 1
        }
        try checkLocked()
        frameRequested = false
    }

    @discardableResult
    func sendH264(_ accessUnit: Data, dropIfBusy: Bool = false) throws -> Bool {
        guard accessUnit.count > 4, accessUnit.count <= 8 * 1_024 * 1_024,
              accessUnit.prefix(4) == Data([0, 0, 0, 1]) else {
            throw TailingError.protocolFailure("H.264 Annex B 帧无效或过长")
        }
        condition.lock()
        guard !closed else { condition.unlock(); throw TailingError.closed }
        guard let socket = video else {
            // 10920 暂时不在：车机在看它自己的界面，帧直接丢掉，等它回连再续，不拆整条链路。
            condition.unlock()
            return false
        }
        condition.unlock()
        var packet = Data()
        packet.appendLE(UInt32(accessUnit.count))
        packet.append(accessUnit)
        var delivered = true
        do {
            if dropIfBusy {
                // 车机倒车切到后视、暂时不读 10920：整包丢掉，一个字节都不写，
                // 这样送帧线程不会被写超时卡住 5 秒，更不会因为超时把整条链路拆掉。
                delivered = try socket.writeIfRoom(packet, readyWait: 0.05)
            } else {
                try socket.write(packet)
            }
        } catch {
            throw terminalError(or: TailingError.channel("发送 H.264", error))
        }
        condition.lock()
        if delivered {
            let count = framesSent + 1
            framesSent = count
            condition.unlock()
            if count <= 5 || count % 300 == 0 {
                log("\(dashboard) 第 \(count) 帧 \(accessUnit.count) 字节 已送")
            }
        } else {
            // 丢了一帧，车机侧的解码链就断了：下一帧必须重新送关键帧。
            forceKeyframeOnce = true
            droppedFrames += 1
            let drops = droppedFrames
            condition.unlock()
            if drops == 1 || drops % 30 == 0 {
                log("\(dashboard) 车机没在读画面，先丢帧保链路（已丢 \(drops) 帧，恢复时自动补关键帧）")
            }
        }
        return delivered
    }

    /// 车机要的“手机蓝牙地址”。iOS 拿不到真实 BT MAC，用同一个稳定设备号（MAC 格式）代替，
    /// 只要每次会话一致，车机侧就能用它把我们当成同一个配件。
    static func phoneBluetoothAddress() -> String {
        let raw = ReceiverConfiguration.persistentDeviceID()
        return raw.isEmpty ? "02:00:00:00:00:00" : raw
    }

    /// 10920 是否在线（车机切回主页时会短暂断掉）。
    func isPushMode() -> Bool {
        condition.lock(); defer { condition.unlock() }
        guard !closed, video != nil, let until = pushUntil else { return false }
        return Date() < until
    }

    func hasVideoChannel() -> Bool {
        condition.lock(); defer { condition.unlock() }
        return video != nil && !closed
    }

    /// 车机刚回连 10920：取一次“需要关键帧”的标记。
    func takeForceKeyframe() -> Bool {
        condition.lock(); defer { condition.unlock() }
        let value = forceKeyframeOnce; forceKeyframeOnce = false
        return value
    }

    private var isClosed: Bool { condition.lock(); defer { condition.unlock() }; return closed }

    func checkHealth() throws {
        condition.lock()
        defer { condition.unlock() }
        try checkLocked()
    }

    private func checkLocked() throws {
        if let failure { throw failure }
        if closed { throw TailingError.closed }
    }

    private func terminalError(or fallback: Error) -> Error {
        do { try checkHealth() } catch { return error }
        return fallback
    }

    private func tracked(_ socket: TailingSocket) throws -> TailingSocket {
        condition.lock()
        defer { condition.unlock() }
        if closed { socket.close(); throw TailingError.closed }
        resources.append(socket)
        return socket
    }

    /// 只丢掉 10920，保留 10922/10921 与编码器，车机重新回连后立刻续上画面。
    private func dropVideo(_ error: Error?, socket: TailingSocket? = nil) {
        condition.lock()
        if closed { condition.unlock(); return }
        if let socket, let current = video, current !== socket {
            // 这条是已经被新连接顶掉的旧通道，别把新通道一起清掉。
            condition.unlock()
            return
        }
        let previous = video
        video = nil
        videoSince = nil
        videoLostAt = Date()
        kicksThisLoss = 0
        condition.broadcast()
        condition.unlock()
        previous?.close()
        log("\(dashboard) 视频通道断开（\(error?.localizedDescription ?? "对端关闭")），保留控制链路，等车机回连 10920")
        enterSignalFastTier(reason: "视频通道断开")
        onVideoLost?()
    }

    private func fail(_ error: Error) {
        condition.lock()
        let shouldFail = !closed && failure == nil
        if shouldFail { failure = error }
        condition.unlock()
        if shouldFail { close() }
    }

    func close() {
        routeWatch?.cancel(); routeWatch = nil
        recoveryWatch?.cancel(); recoveryWatch = nil
        condition.lock()
        if closed { condition.unlock(); return }
        closed = true
        signalHeartbeatActive = false
        signalHeartbeatGeneration += 1
        heartbeatGeneration += 1
        heartbeatStarted = false
        heartbeatSocket = nil
        let sockets = resources
        resources.removeAll()
        condition.broadcast()
        condition.unlock()
        sockets.forEach { $0.close() }
    }
}


// MARK: - 统一链路接口

extension PxcConnection: PandaCastLink {
    /// 回连模式：watchdog 就是「等车机回连」的总窗口（探测占 55%，剩下给车机连进来）。
    func start(watchdog: TimeInterval) throws { try start(probeWindow: watchdog) }
}
