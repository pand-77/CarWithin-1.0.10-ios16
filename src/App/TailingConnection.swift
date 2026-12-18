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
    private var localIP: String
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
    /// 入站监听口单独存：会话断了也只换会话 socket，监听一直绑着。
    /// 原来每轮重连都拆监听再重绑，出现 50~60 ms 的空窗；车机正好在这个窗口来连 10710
    /// 就会吃 ECONNREFUSED 并自己退避，这正是回连固定卡 2~3 秒的来源。
    private var listeners: [TailingSocket] = []
    /// 会话代次：拆会话时 +1，旧 socket 线程里迟到的错误按旧代次丢弃，不会误杀新一轮。
    private var generation = 0
    /// 自动查找失败时改直连上次成功地址；连续 6 次不行就回去自动查找，避免车机换 IP 后被缓存卡死。
    private var usedCachedAddress = false
    private var cachedAddressAttempts = 0
    private var closed = false
    private var announcesStop = true
    private var closeComplete = false
    private var failure: Error?
    private var identity: TailingIdentity?
    private var huid: String?
    private var signedHUID: Data?
    private var video: TailingSocket?
    /// 本轮会话里 10710 是否连到过。1.18 用它区分「完整会话」和「半截会话」：
    /// 三次死态（12:19 / 12:31 / 12:39）100% 是半截会话被剪断，完整会话从没出过事。
    private var videoEverConnected = false
    /// 本轮是不是半截会话（10710 从没连上）。重连循环用它决定剪断时要不要一起拆监听。
    var neverHadVideo: Bool {
        condition.lock(); defer { condition.unlock() }
        return !videoEverConnected
    }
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
    /// 本轮车机已经报过「切走投屏页」（0x10600 的 launcher_*/multimedia_*/bootwarning_*）。
    /// 这种断开不是故障：车机回桌面时会把三路 TCP 全关掉，停在多媒体页时又只关视频不关控制。
    /// 记下来只用于把日志和判据说清楚，以及重连时不再重复报同一条。
    private var carLeftPage = false
    /// 宽限期截止时刻：控制口短暂抖动时先别拆会话，看车机是否自己连回来。
    private var graceDeadline: TimeInterval = 0
    /// 等 10922 回连的门槛。全量日志 459 轮统计：中位 0.22 秒、P95 1.15 秒，
    /// 但有 22 轮超过 1.2 秒（最慢 9.22 秒）——那种轮次是真的在连，只是慢。
    /// 所以门槛做成阶梯：正常 1.2 秒；连续被打断就翻倍（最多 6 秒），
    /// 一旦 10922 起来就回到 1.2 秒。既不干等死轮，也不会把慢轮一刀切死。
    private var controlWaitLimit: TimeInterval = 1.2
    /// 收到任何入站消息（含车机新回连）就 +1。宽限结束时用它判断「车机到底回没回来」，
    /// 比记每个端口的 socket 状态简单，也不会被旧 socket 的迟到事件骗到。
    private var inboundCount = 0
    /// 车机把屏幕让出去了：0x10460 的 {"reversing": 4112}（倒车影像 / 转向影像 / 屏保），
    /// 让回来时发 {"reversing": 4113}。让屏期间车机不拉帧，这是它的正常行为，不是链路故障。
    /// 原来这里没有任何识别，5 秒读超时一到就把整条会话拆掉重握手，车机正显示着自己的画面，
    /// 被这一下打断只能退到首页——行车日志里 08:22:18 那次「黑一下再重连」就是这么来的。
    private var screenYielded = false
    /// 本次让屏的起点，用来给「它一直不发 4113」兜底，防止干等一辈子。
    private var screenYieldStarted: TimeInterval = 0
    /// 让屏结束后置位：下一帧必须重编成关键帧，否则车机拿到的是一串参考了已丢弃帧的 P 帧。
    private var screenResumed = false
    /// 「让屏诊断」用：最近若干条控制通道事件的一句话摘要（只在内存里滚，不落日志）。
    /// 车机发 4112 只说「我把屏幕让出去了」，不说让给谁；靠这条环形记录把前几秒的
    /// 页面切换、昼夜切换、旁听口回连串起来，才能回答「为什么让、让给谁」。
    private var recentEvents: [(at: TimeInterval, text: String)] = []
    /// 最近一次成功收到车机「逐帧请求」的时刻。让屏时它一定停拉，用它证明「是停止拉帧，不是断链」。
    private var lastFrameRequestAt: TimeInterval = 0
    /// 让屏最多等多久。实测 4112→4113 间隔 1.9~12 秒；倒车、屏保可能拖得更久，
    /// 所以给到 180 秒——期间 10922 的心跳还在，链路是活的，没必要拆。
    /// 超过这个数就当车机漏发 4113，按正常失败处理，免得永久挂在一个空等里。
    private let screenYieldLimit: TimeInterval = 180
    /// 10711 零字节探测的计数与限频时间：车机停在自己页面时每 200~400 ms 敲一次 10711
    /// 再立刻关（实测 35 秒 140 次），全打出来会把真日志淹掉，所以按时间窗汇总。
    private var probeOnlyCount = 0
    private var probeOnlyLoggedAt: TimeInterval = 0

    init(localIP: String, targetIP: String, profile: TailingDisplayProfile, phone: TailingPhoneInfo,
         ports: TailingPorts = .ios, identityProvider: @escaping () throws -> TailingIdentity = TailingIdentity.load,
         onInput: ((PandaInputEvent) -> Void)? = nil,
         log: @escaping (String) -> Void) {
        self.localIP = localIP; self.targetIP = targetIP; self.profile = profile; self.phone = phone
        self.ports = ports; self.identityProvider = identityProvider; self.onInput = onInput
        self.log = log
    }

    /// 重连循环用：本轮车机是否已经报过「切走投屏页」。
    /// 用它把「车机自己走了」和「真断链」分开记——回桌面那一路断开前一定有 0x10600，
    /// 记成链路故障会让人以为是软件把连接搞坏了。
    var leftProjectionPage: Bool {
        condition.lock(); defer { condition.unlock() }
        return carLeftPage
    }

    /// 重取本机 Wi-Fi 地址。换网、掉线重连、DHCP 续租之后旧地址可能已经不在网卡上，
    /// 继续往旧地址绑监听会一直 EADDRNOTAVAIL（49），车机敲不进来，表现为永远不出画面。
    /// 地址真的变了就关掉旧监听，交给 ensureListeners 按新地址重绑。
    @discardableResult
    private func refreshLocalAddress() -> Bool {
        guard let current = ReceiverConfiguration.wifiIPv4Address() else {
            // Wi-Fi 已经掉了：旧监听口绑在一个不存在的地址上，谁也敲不进来，直接拆掉等恢复。
            condition.lock()
            let stale = listeners
            listeners.removeAll()
            condition.unlock()
            if !stale.isEmpty {
                stale.forEach { $0.close() }
                log(CWL("本机没有 Wi-Fi 地址（可能已断开），已拆掉旧监听，等待 Wi-Fi 恢复"))
            }
            return false
        }
        guard current != localIP else { return false }
        condition.lock()
        let previous = localIP
        localIP = current
        let staleServers = listeners
        listeners.removeAll()
        // 换网之后车机地址基本一定跟着变（192.168.0.1 → 192.168.31.1 这种）。
        // 留着旧缓存会让重连先对着死地址试 6 轮，日志里那 35 次 192.168.31.244:0 就是这么来的。
        let staleCache = UserDefaults.standard.string(forKey: "pandaLastGoodIP") ?? ""
        UserDefaults.standard.removeObject(forKey: "pandaLastGoodIP")
        UserDefaults.standard.removeObject(forKey: TailingDiscovery.savedAddressKey)
        usedCachedAddress = false
        cachedAddressAttempts = 0
        condition.unlock()
        staleServers.forEach { $0.close() }
        log(CWL("本机 Wi-Fi 地址已变化：{1} → {2}，监听口按新地址重绑", [previous, current]))
        if !staleCache.isEmpty {
            log(CWL("已清除缓存的车机地址 {1}，换网后不再对旧地址试连", [staleCache]))
        }
        return true
    }

    /// 绑定 10922/10711/10710 与旁听口；已经绑过就什么都不做。返回是否是本次新绑的。
    @discardableResult
    private func ensureListeners() throws -> Bool {
        condition.lock()
        let already = !listeners.isEmpty || closed
        condition.unlock()
        guard !already else { return false }
        var servers: [(UInt16, TailingSocket)] = []
        for port in [ports.control, ports.auxiliary, ports.video] {
            let server = try TailingSocket.create()
            do { try server.listen(localIP: localIP, port: port) }
            catch { server.close(); servers.forEach { $0.1.close() }; throw error }
            servers.append((port, server))
        }
        // 旁听 10810/10811/10920/10921：只确认车机会不会走另一家的端口布局，不参与协商。
        for extra in [UInt16(10810), UInt16(10811), UInt16(10920), UInt16(10921)]
        where extra != ports.control && extra != ports.auxiliary && extra != ports.video {
            guard let server = try? TailingSocket.create() else { continue }
            do { try server.listen(localIP: localIP, port: extra) }
            catch { server.close(); continue }
            log("旁听 TCP\(extra) 已就绪（只记录，不参与协商）")
            servers.append((extra, server))
        }
        condition.lock()
        if closed {
            condition.unlock()
            servers.forEach { $0.1.close() }
            throw TailingError.closed
        }
        listeners = servers.map { $0.1 }
        condition.unlock()
        for (port, server) in servers {
            if port == ports.control || port == ports.auxiliary || port == ports.video {
                DispatchQueue.global(qos: .userInitiated).async { [self] in accept(server, port: port) }
            } else {
                DispatchQueue.global(qos: .userInitiated).async { [self] in observe(server, port: port) }
            }
        }
        return true
    }

    func start() throws -> InstrumentFrameSize {
        // 新一轮从零开始记「本轮连没连上过视频」。只在 start() 复位：
        // 放在 closeSessionOnly 里会被 fail → 抛错之前就清掉，外层就读不到半截状态了。
        condition.lock(); videoEverConnected = false; condition.unlock()
        let loaded = try identityProvider()
        condition.lock(); identity = loaded; condition.unlock()
        // 每轮先核对本机地址：地址变了旧监听口就没用了，必须按新地址重绑，
        // 否则会拿着已经不存在的地址反复 bind 出 49（日志里 1750 次风暴就是这个）。
        refreshLocalAddress()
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
        var boundNow = false
        do {
            boundNow = try ensureListeners()
        } catch {
            // 绑定失败（多为 49 地址不可用）不当作致命：刷新地址后再绑一次，还不行才抛。
            guard refreshLocalAddress() else { throw error }
            boundNow = try ensureListeners()
        }
        if boundNow {
            log("车机 TCP 已监听 \(localIP):\(ports.control)/\(ports.auxiliary)/\(ports.video)，正在协商")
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
        var halfStarted = Date()
        // 车机停在自己页面（0x10600 报 launcher_*/multimedia_*）的起点。非 0 表示这段时间
        // 不计握手超时——它在主页上本来就不会给 10922/10710，掐表等于逼我们反复拆会话，
        // 而每拆一次就消耗它一次重连额度（12:23 那次 3 次就没了）。
        var awaySince: TimeInterval = 0
        while !closed && failure == nil && (signedHUID == nil || video == nil || !mediaStarted || reverseControl == nil) {
            if carLeftPage {
                let now = ProcessInfo.processInfo.systemUptime
                if awaySince == 0 { awaySince = now }
                // 回到 1.5 的判据：车机一报切页就收工重建。1.5 的现场数据（1.6 的提交说明里
                // 引的是 1.5 日志 08:13:51→08:24:01，610 秒、在线 580 秒 95.1%）是
                // 「四次恢复 3.3 / 3.2 / 3.4 / 3.0 秒，最长一段稳了 494 秒」——它从来没锁过。
                // 坏在后面：1.6 加了「10922 没起来就丢弃 10711」，车机被逐条 RST 后只敲 10711、
                // 10922 再也不起来（1.7 自己的提交说明写着「这条是回归的根因」）。
                // 1.10 又为了躲那个死态改成持仓 15 秒，于是 17:39:55 那段连作废两轮、黑了 31.6 秒。
                // 0.25 秒只是吸收车机连发三四条 0x10600 的 50~120 毫秒抖动。
                // 1.16：快剪只给「视频通道已经连上过」的会话。
                // 实测（1.14 / 1.15 两份日志，7 轮）：视频通了之后被剪，车机 0.32~0.54 秒就重拨
                // 10922，这条路已经比 1.5 还快，别再动它。
                // 但半截会话（10710 从没连上）被剪断后，车机 3 次里有 2 次再也不拨 10922：
                // 12:19 卡 94 秒、12:39 卡 60 秒，都是 multimedia_btmusic / launcher_home 的半截轮次，
                // 会话寿命都只有约 1 秒。半截时改成陪它走完——1.12 的现场是车机 9.4~12.2 秒后
                // 自己关会话，26 轮零死态。慢一点，但不会一去不回。
                // 1.17：半截会话也回到 0.25 秒快剪（1.16 的 15 秒陪等实测要 10.14~10.24 秒才回来，
                // 最差一轮从切页到出画 19.76 秒）。剪得快本身不是问题，问题在剪的时候没拆监听——
                // 那一半已经由 PandaOutput 的 carLeft 分支补上了。
                let cutLimit: TimeInterval = 0.25
                if now - awaySince > cutLimit {
                    // 1.14：这里不再给车机发「停止投屏」。1.13 在活着的控制口上发过一次
                    // 0x20590(control:0)，车机收到后认定「App 收工了」，从此只敲 10711、
                    // 再也不拨 10922（12:19 那份日志：0 次 10922 回连 + 406 次 10711，卡 94 秒）。
                    // 1.5 的做法是安静关掉，让它当成掉线自己重拨——它从来没锁过。
                    throw TailingError.timeout(CWL("车机停在自己页面，交回重连"))
                }
                // 把计时起点往后推：等着它回来的这段时间不算「车机没回连」。
                halfStarted = Date()
            } else if awaySince != 0 {
                awaySince = 0
                halfStarted = Date()
            }
            // 没建控制口时 0.3 秒一醒：这颗循环靠间隔醒来做超时判断，
            // 0.5 秒一醒会让「1.2 秒」实际拖到 1.5 秒才生效。
            let wake = Date().addingTimeInterval(reverseControl == nil ? 0.3 : 0.5)
            let until = wake < deadline ? wake : deadline
            if !condition.wait(until: until), Date() >= deadline {
                throw TailingError.timeout(CWL("媒体会话未就绪，请退出官方投屏并重新开启车机投屏"))
            }
            // 车机连 10922 都没回时，这一轮基本是死的：实测有一轮整整静默 6 秒，
            // 期间一条消息都没有，重新打招呼后 10922 只用 0.15 秒就回来（08:23:50.9→56.99）；
            // 连着切页那 4 轮里 3 轮也是这样空转 1.8~2.3 秒。
            // 门槛不是固定值：全量 459 轮统计里 10922 中位 0.22 秒、P95 1.15 秒，
            // 但确有 22 轮超过 1.2 秒（最慢 9.22 秒）——雷打不动卡 1.2 秒会把它们全判死。
            // controlWaitLimit 从 1.2 秒起，每被打断一次翻倍（上限 6 秒），10922 一起来就复位。
            if reverseControl == nil, Date().timeIntervalSince(halfStarted) > controlWaitLimit {
                let limit = Int(controlWaitLimit * 1000)
                // 1.14：上限从 6 秒压到 2 秒。翻倍本是为了容忍慢轮，但一轮卡过之后，
                // 后面每一轮「等车机回来」都至少 6 秒才放手，会把「车机 0.2 秒就回连」
                // 生生拖成 6 秒（12:19 那份日志里 1.2→2.4→4.8→6→6 就是这么涨上去的）。
                // 2 秒仍高于 10922 的 P95 1.15 秒，够容忍正常慢轮。
                controlWaitLimit = min(controlWaitLimit * 2, 2)
                throw TailingError.timeout(CWL("车机未在 {1} ms 内回连会话控制口 10922，主动重试",
                                                [String(describing: limit)]))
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
        let request = try readAuxiliaryWaitingOutScreenYield(socket)
        condition.lock(); lastFrameRequestAt = ProcessInfo.processInfo.systemUptime; condition.unlock()
        let pullWait = ProcessInfo.processInfo.systemUptime - pullStarted
        guard request.command == 0x72, request.payload.isEmpty else {
            throw TailingError.protocolFailure(String(format: CWL("视频通道收到 0x%04x（%d 字节），预期空载荷 0x72"),
                                                     Int(request.command), request.payload.count))
        }
        return (socket, pullWait)
    }

    /// 车机让出屏幕（倒车 / 转向影像 / 屏保）时本来就不拉帧，这里必须等它让回来。
    /// 原来直接等 5 秒就抛错，整条会话被拆掉重握手；车机正显示着自己的画面，
    /// 被这一下打断只能退到首页——08:22:18 黑屏、08:22:25 和 08:22:29 两次回首页都是这条链。
    /// 上限 screenYieldLimit 秒，防车机漏发 4113 之后我们干等。
    private func readAuxiliaryWaitingOutScreenYield(_ socket: TailingSocket) throws -> TailingProtocol.Auxiliary {
        while true {
            do {
                return try TailingProtocol.readAuxiliary { try socket.readExactly($0, timeout: 5) }
            } catch {
                condition.lock()
                let yielding = screenYielded
                let waited = ProcessInfo.processInfo.systemUptime - screenYieldStarted
                condition.unlock()
                // 只有「读超时」才可能是车机在让屏。连接被重置（54）、端口被关（EOF）必须照旧判死：
                // 否则死连接会被当成让屏一直等下去，还会拿空 socket 反复空转。
                var timedOut = false
                if case .timeout? = error as? TailingError { timedOut = true }
                guard timedOut, yielding, waited < screenYieldLimit else {
                    throw terminalError(or: TailingError.channel(CWL("等待视频拉帧请求"), error))
                }
                try checkHealth()
            }
        }
    }

    /// 让屏结束后由送帧循环取走：取到 true 的那一帧要强制编成关键帧，
    /// 否则车机拿到的是一串参考了已丢弃帧的 P 帧，画面会花或直接不出。
    func takeScreenResumed() -> Bool {
        condition.lock(); defer { condition.unlock() }
        let resumed = screenResumed
        screenResumed = false
        return resumed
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
        let servers = listeners
        let reverse = (failure == nil && announcesStop) ? reverseControl : nil
        resources.removeAll(); timers.removeAll(); listeners.removeAll()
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
        servers.forEach { $0.close() }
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

    /// 诊断用：车机只敲 10711、始终不开 10922 时，看它自己的 10922 与公告口 10930 到底开没开。
    /// 开着说明它一直在等本机主动连（那就可以把主从掉过来）；关着说明它那边的会话已经卡死，
    /// 手机侧怎么敲都敲不开，只能重启车机。只连一下就关，一个字节也不发。
    func probeCarListeners() {
        condition.lock()
        let local = localIP
        let remote = targetIP
        condition.unlock()
        guard !remote.isEmpty else { return }
        for port in [ports.control, ports.announcement] {
            DispatchQueue.global(qos: .utility).async { [self] in
                guard let probe = try? TailingSocket.create() else { return }
                defer { probe.close() }
                do {
                    try probe.connect(localIP: local, remoteIP: remote, port: port, timeout: 0.6)
                    log(CWL("探测：车机 {1}:{2} 可连（它可能一直在等本机主动连）",
                            [remote, String(describing: port)]))
                } catch {
                    log(CWL("探测：车机 {1}:{2} 连不上（{3}）",
                            [remote, String(describing: port), error.localizedDescription]))
                }
            }
        }
    }

    /// 10711 零字节探测的限频记录：3 秒汇总一行，不参与任何判据。
    private func noteProbeOnly(_ error: Error) {
        condition.lock()
        probeOnlyCount += 1
        let now = ProcessInfo.processInfo.systemUptime
        let due = now - probeOnlyLoggedAt >= 3
        let count = probeOnlyCount
        if due { probeOnlyLoggedAt = now; probeOnlyCount = 0 }
        condition.unlock()
        guard due else { return }
        log("车机在媒体控制口做了 \(count) 次零字节探测（最近一次：\(error.localizedDescription)），不判链路中断，会话与退避都不动")
    }

    /// 记一条「刚刚发生过什么」，供让屏时还原上下文。不落日志、不参与判据。
    private func noteEvent(_ text: String) {
        condition.lock()
        let now = ProcessInfo.processInfo.systemUptime
        recentEvents.append((now, text))
        if recentEvents.count > 24 { recentEvents.removeFirst(recentEvents.count - 24) }
        condition.unlock()
    }

    /// 取最近 N 秒内的事件摘要，用于「让屏是跟什么挨着的」。
    private func recentEventSummary(within seconds: TimeInterval) -> String {
        condition.lock()
        let now = ProcessInfo.processInfo.systemUptime
        let picked = recentEvents.filter { now - $0.at <= seconds }.map { $0.text }
        condition.unlock()
        return picked.isEmpty ? "无" : picked.joined(separator: " → ")
    }

    /// 把一包 payload 压成一行可读摘要，给 noteEvent 用。
    private func briefEvent(_ command: UInt32, _ payload: Data) -> String {
        var body = payload
        // 0x10600 前 16 字节是头，真正的页面列表在后面，不去掉就只能记成「二进制」。
        if command == 0x10600, body.count > 16 { body = body.dropFirst(16) }
        guard !body.isEmpty else { return String(format: "0x%08x 空", command) }
        guard let text = String(data: body, encoding: .utf8) else {
            return String(format: "0x%08x ", command) + "\(body.count) 字节二进制"
        }
        let flat = text.replacingOccurrences(of: "\n", with: " ")
            .split(separator: " ").joined(separator: " ")
        return String(format: "0x%08x ", command) + String(flat.prefix(48))
    }

    /// 让屏归因：车机只说「让出去了」，不说让给谁；按前几秒的旁证给一个最可能的解释。
    private func screenYieldGuess(_ recent: String) -> String {
        var hints: [String] = []
        // 实测 4 次让屏里有多次紧贴着 0x10200（昼夜/界面状态重报），
        // 但 0x10200 单独出现并不等于让屏（17:30 那段连发三次也没让），所以只作旁证。
        if recent.contains("0x00010200") { hints.append("界面状态重报(0x10200，昼夜/重绘)") }
        if recent.contains("launcher_home") { hints.append("车机回桌面(launcher_home)") }
        if recent.contains("multimedia_") { hints.append("多媒体/蓝牙页(multimedia_*)") }
        if recent.contains("ac_home") || recent.contains("ac_seat") { hints.append("空调面板(ac_home/ac_seat)") }
        if recent.contains("[旁听]") { hints.append("旁听口有回连(可能接管显示)") }
        if hints.isEmpty {
            return "前 3 秒无任何前兆，属于车机自己决定让屏（倒车影像/转向影像/屏保/系统弹窗）"
        }
        return hints.joined(separator: "、") + "，与让屏挨在一起，很可能是同一动作引起的"
    }

    /// 只结束本轮会话的 socket 与定时器，入站监听口保持绑定。
    private func closeSessionOnly() {
        condition.lock()
        let sockets = resources
        let pendingTimers = timers
        resources.removeAll(); timers.removeAll()
        heartbeatTimer = nil
        graceDeadline = 0
        // 让屏状态必须跟着会话一起清：上一轮遗留的 screenYielded=true 会让新一轮的
        // 正常读超时被当成「车机还在让屏」，白等最多 screenYieldLimit 秒才判死。
        screenYielded = false; screenResumed = false; screenYieldStarted = 0; lastFrameRequestAt = 0
        video = nil; reverseControl = nil
        condition.broadcast()
        condition.unlock()
        pendingTimers.forEach { $0.cancel() }
        sockets.forEach { $0.close() }
    }

    /// 把 10922/10711/10710 的监听全部拆掉，下一轮 start() 会重新绑。
    /// 1.5 的 close() 就是这么干的（servers.forEach { $0.close() }）；1.12 之后改成
    /// 「监听一直绑着再握手」，省掉了端口 50~60 ms 的空窗——代价是车机的半截会话被剪断后，
    /// 它还能无限次连上 10711，于是永远不重拨 10922：12:19 那份 406 次 10711 / 0 次 10922
    /// 卡 94 秒，12:31 那份 281 次 / 0 次卡 60 秒，两次同签名。
    /// 拆掉监听让它吃一次 ECONNREFUSED，它才会退回「App 不在了」重新从 10922 开始。
    @discardableResult
    func dropListeners() -> Bool {
        condition.lock()
        let stale = listeners
        listeners.removeAll()
        condition.unlock()
        guard !stale.isEmpty else { return false }
        stale.forEach { $0.close() }
        log(CWL("车机只敲媒体口却不回连控制口：已拆掉 {1} 个监听，逼它重新握手", [String(describing: stale.count)]))
        return true
    }

    /// 重连循环用：代次 +1 让旧 socket 线程迟到的错误作废，清空会话状态后直接再握手。
    /// 监听口不动，所以车机随时敲门都能连上，不会因为端口被拆而吃 refused 再退避。
    func prepareForRetry() {
        condition.lock()
        generation += 1
        failure = nil
        announcesStop = true
        // 上一轮如果走的是缓存地址，按断在哪一步决定要不要清：
        // 已经握到车机身份（signedHUID 有值）说明地址是对的，断只因为车机回了桌面，
        // 这时清掉只会让下一轮重走 10930 discovery——车机正忙着切页，必然吃 61（refused），
        // 日志里 7 次「TCP10930失败（61）」连同多花的那一轮都是这么来的。
        if usedCachedAddress {
            if signedHUID == nil { targetIP = "" }
            usedCachedAddress = false
        }
        signedHUID = nil; video = nil; reverseControl = nil
        mediaStarted = false; mediaSize = nil; sentH264Prefix = false
        carLeftPage = false
        heartbeatFastUntil = 0; heartbeatFastLogged = false
        condition.unlock()
        closeSessionOnly()
    }

    /// 断链后没有车机地址时，先按上次成功地址直连，跳过 10930 自动查找。
    func useCachedAddressIfAllowed() {
        condition.lock()
        let empty = targetIP.isEmpty
        condition.unlock()
        guard empty, cachedAddressAttempts < 6,
              let cached = UserDefaults.standard.string(forKey: "pandaLastGoodIP"), !cached.isEmpty else { return }
        condition.lock()
        targetIP = cached
        usedCachedAddress = true
        cachedAddressAttempts += 1
        condition.unlock()
        log(CWL("车机重连优先直连缓存地址 {1}，跳过自动查找", [cached]))
    }

    /// 记一次入站（控制消息、媒体消息、车机新回连都算）。宽限期用它判断车机回没回来。
    private func noteInbound() {
        condition.lock(); inboundCount &+= 1; condition.unlock()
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
            noteEvent("[旁听] TCP\(port) 收到回连")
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
                noteInbound()
                condition.lock(); let gen = generation; condition.unlock()
                log(CWL("车机 TCP{1} 已回连", [String(describing: port)]))
                if port == ports.video {
                    condition.lock()
                    if video == nil && !closed {
                        video = socket
                        videoEverConnected = true
                        // 视频通道重新连上 = 车机回到投屏页了，撤掉「它不在」的标记，
                        // 否则宽限期和握手超时会被一直压着。
                        carLeftPage = false
                        condition.broadcast()
                    }
                    else { socket.close() }
                    condition.unlock()
                } else {
                    DispatchQueue.global(qos: .userInitiated).async { [self] in
                        let began = Date()
                        // 车机停在自己页面时只做 TCP 探测：连上、一个字节不发、立刻关。
                        // 以前每次探测都被当成「媒体控制通道断了」，于是拆会话、重新握手、
                        // 再被探测，35 秒里循环 163 次永远回不来（11:49 那次日志）。
                        // 判据用「这条连接累计收到 0 字节」，连半条消息都没收全也算探测。
                        do {
                            if port == ports.auxiliary { try auxiliary(socket) }
                            else { try control(socket) }
                        } catch {
                            let channel = port == ports.auxiliary ? CWL("媒体控制 TCP{1}", [String(describing: port)]) : CWL("会话控制 TCP{1}", [String(describing: port)])
                            if port == ports.auxiliary, socket.bytesReceived == 0 {
                                // 零字节连接 = 车机在探活，不是会话失败。不动链路、不动退避，
                                // 只按时间窗记一行，等它真的把字节发上来才做正式判定。
                                socket.close()
                                noteProbeOnly(error)
                                return
                            }
                            // 8 ms 断开是被拒，200 ms 断开是在等超时，两者含义完全不同。
                            log("\(channel) 断开：存活 \(Int(Date().timeIntervalSince(began) * 1000)) ms（\(error.localizedDescription)）")
                            // 拆会话时旧 socket 也会在这里抛错，按代次丢弃，别误杀新一轮。
                            // 只有 10922/10711 走宽限：10710 真断了就没画面，没什么可等的。
                            fail(TailingError.channel(channel, error), generation: gen,
                                 graceIfVideoAlive: port != ports.video)
                        }
                    }
                }
            }
        } catch {
            // 监听口是我们自己关掉的（地址重绑、停止投屏）时，accept 会抛「车机会话已关闭」。
            // 那不是会话失败：拿它去 fail 会把刚重绑好、正要重新握手的一轮当场判死，
            // 症状是地址一变就永远连不上，日志里只剩一句「车机会话已关闭」看不出真因。
            if let te = error as? TailingError, case .closed = te {
                log(CWL("监听 TCP\(port) 已关闭（主动重绑或停止投屏）"))
                return
            }
            fail(error)
        }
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
            noteInbound()
            // 帧级监听：保留字、帧头、命令字、长度全部可见，用来确认真实帧格式。
            log("RX +\(Int(Date().timeIntervalSince(sessionStart) * 1000))ms 0x\(String(format: "%08x", request.command)) n=\(request.payload.count) \(TailingConnection.hexPrefix(request.payload, limit: 16))")
            // 让屏诊断：每条非保活命令压成一行存进环形缓冲，4112 到来时一次性摊开。
            if request.command != 0x70000001 && request.command != 0x70000000 {
                noteEvent(briefEvent(request.command, request.payload))
            }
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
                // 实测四种列表，含义不同：
                //   ["launcher_home","launcher_app","bootwarning_home"] → 回桌面，
                //       150~200 ms 后 10922/10711/10710 全被关掉，我们继续推帧就吃 EPIPE(32)；
                //   ["multimedia_btmusic","multimedia_usb",…] → 停在多媒体页，
                //       10922 还活着，但它不会去连 10710，直到用户切回投屏页；
                //   ["ac_home","ac_seat"] / ["exit"] → 空调面板之类的小面板，
                //       实测 08:11:44 那次之后会话照常跑到 357 秒，不能当成离开。
                let hex = request.payload.map { String(format: "%02x", $0) }.joined(separator: " ")
                log("车机页面切换 0x10600（\(request.payload.count) 字节）hex：\(hex)")
                var pages = ""
                if request.payload.count > 16,
                   let text = String(data: request.payload.dropFirst(16), encoding: .utf8) {
                    pages = text
                    log("车机页面切换列表：\(text)")
                }
                // 同一会话只确认一次，避免车机重发时我们反复回包。
                if ackedCommands.insert(request.command).inserted {
                    try replyControl(socket, request, payload: Data())
                    log("车机页面切换 0x10600 已回空确认 0x10601")
                } else {
                    log("车机页面切换 0x10600 重发，本会话已确认过，不再回包")
                }
                let left = pages.contains("launcher_home") || pages.contains("multimedia_")
                    || pages.contains("bootwarning_home")
                if left {
                    condition.lock()
                    let already = carLeftPage
                    carLeftPage = true
                    let halfBuilt = video == nil
                    condition.unlock()
                    if !already {
                        let pageName = pages.isEmpty ? CWL("（未带列表）") : "（\(pages)）"
                        log("车机已离开投屏页\(pageName)，按「等它回来」处理，不算链路故障")
                    }
                    // 以前半截会话收到这条就立刻 fail 重建。12:23 那段证明这笔账算错了：
                    // 车机在主页时 4 秒里连了 3 次（存活 471 / 13 / 40 ms），三次都被我们
                    // 拆掉，之后它整整两分钟不再拨 10922，只剩 10711 零字节探活——
                    // 它的重连额度被我们自己打光了，用户再怎么点回投屏页也没东西可连。
                    // 现在改成留着控制口等它回来，超时由握手循环里的 15 秒上限兜底。
                    if halfBuilt {
                        log("车机还没给视频通道，先留着控制口等它切回投屏页（最多 15 秒）")
                    }
                } else if carLeftPage {
                    // 车机报了不带 launcher/multimedia 的页面（例如投屏页自己），撤掉离开标记。
                    condition.lock(); carLeftPage = false; condition.unlock()
                    log("车机不再报离开投屏页，恢复按正常会话处理")
                }
                continue
            case 0x10460:
                // 车机状态通知，payload 是纯 JSON，没有 16 字节头：
                //   {"reversing": 4112} → 把屏幕让出去（倒车影像 / 转向影像 / 主题重绘 / 屏保 / 系统弹窗）
                //   {"reversing": 4113} → 让回来了
                // 同一条消息还用它报 {"bluetooth": 4130/4131}，与画面无关。
                // 只认数字、不认 key：车机若换个 key 发同一个 4112，按 key 匹配就会漏掉——
                // 漏掉的代价是又一次黑屏重连，误判的代价只是多等一会，两者不对称。
                let status = String(data: request.payload, encoding: .utf8) ?? ""
                let screenOff = status.contains("4112")
                let screenBack = status.contains("4113")
                var yieldedNow = false
                var resumedNow = false
                var linkState = ""
                var sincePull: TimeInterval = -1
                var yieldSeconds: TimeInterval = 0
                if screenOff || screenBack {
                    condition.lock()
                    let now = ProcessInfo.processInfo.systemUptime
                    if reverseControl != nil { linkState += "10922 在，" } else { linkState += "10922 未连，" }
                    if mediaStarted { linkState += "10711 已协商，" } else { linkState += "10711 未协商，" }
                    if video != nil { linkState += "10710 在" } else { linkState += "10710 未连" }
                    sincePull = lastFrameRequestAt > 0 ? now - lastFrameRequestAt : -1
                    if screenOff, !screenYielded {
                        screenYielded = true
                        screenYieldStarted = now
                        yieldedNow = true
                    } else if screenBack, screenYielded {
                        yieldSeconds = now - screenYieldStarted
                        screenYielded = false
                        screenResumed = true
                        resumedNow = true
                    }
                    condition.unlock()
                }
                if ackedCommands.insert(request.command).inserted {
                    try replyControl(socket, request, payload: Data())
                    log("车机状态 0x10460 已回空确认 0x10461")
                } else {
                    log("车机状态 0x10460 再次到达，本会话已回包过，不再重复确认")
                }
                if yieldedNow {
                    // 车机只说「让出去了」，从不说让给谁。这里把前 3 秒的控制通道事件摊开，
                    // 加上链路与拉帧状态，再给一条最可能的归因——下次复现直接看这三行。
                    let recent = recentEventSummary(within: 3)
                    log(CWL("车机把屏幕让出去了（4112），暂停送帧，不判链路故障"))
                    log("  让屏前 3 秒控制通道：\(recent)")
                    log("  链路状态：\(linkState)；最后拉帧 \(sincePull < 0 ? "从未" : String(format: "%.2f 秒前", sincePull))")
                    log("  归因推断：\(screenYieldGuess(recent))")
                }
                if resumedNow {
                    log("车机把屏幕还回来了（4113）：让出 \(String(format: "%.2f", yieldSeconds)) 秒，恢复送帧，下一帧强制关键帧")
                    log("  让屏结束时链路：\(linkState)")
                }
                // 非 4112/4113 的同类消息（实测有 {"bluetooth": 4130/4131}）原样记一行。
                if !yieldedNow, !resumedNow, !screenOff, !screenBack, !status.isEmpty {
                    let oneLine = status.replacingOccurrences(of: "\n", with: " ")
                        .split(separator: " ").joined(separator: " ")
                    log("车机状态 0x10460：\(oneLine)")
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
        guard let existing = reverseControl else {
            try sendMirrorControl(socket, start: true, identifier: 6, timeout: 0.25)
            reverseControl = socket
            controlWaitLimit = 1.2
            log(CWL("车机已发送开始投屏通知"))
            condition.broadcast()
            return
        }
        // 宽限期间车机会重新连一条 10922，原来那只已经死了。
        // 这里只把反控口换成新的，不重发 0x20590：会话还在推流，
        // 重发「开始投屏」等于让车机把镜像状态重新初始化一次，画面会黑一下。
        // 不换的话，停止投屏时那句 0x20590(control:0) 会写到死连接上，车机收不到收尾。
        if existing !== socket {
            reverseControl = socket
            log(CWL("车机重连了会话控制口，反控口已切到新连接（不重发开始投屏）"))
        }
    }

    /// 在活着的控制口上发 0x20590（开始 / 停止投屏）。
    /// 注意：1.14 起「作废本轮」不再发 control:0，只有车机重连换口这类正常路径才会用到它。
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
                self.fail(TailingError.channel(CWL("发送会话保活"), error), graceIfVideoAlive: true)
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
            noteInbound()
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

    private func fail(_ error: Error, generation gen: Int? = nil, graceIfVideoAlive: Bool = false) {
        condition.lock()
        if let gen, gen != generation {
            condition.unlock()
            return
        }
        if graceIfVideoAlive {
            // 已经在宽限里了：后面同类的控制口错误（保活写失败之类）一律吞掉，
            // 否则宽限刚开始就会被心跳的错误顶掉。
            if graceDeadline != 0 {
                condition.unlock()
                return
            }
            // 视频通道还在、媒体已启动，断的只是控制口/媒体控制口时先给 0.9 秒。
            // 行车日志 08:20:11.250 车机把 10711 和 10922 一起关了，105 ms 后就自己连回来，
            // 10710 全程活着；那一次却把整个会话拆了、连拆三次，白丢 4 秒重新握手。
            // 用户看到的「连上又退出」就是这一串。
            // 车机真走掉（回桌面）时先发 0x10600，carLeftPage 已置位，不会走到这里等。
            if failure == nil, !closed, !carLeftPage, video != nil, mediaStarted {
                graceDeadline = ProcessInfo.processInfo.systemUptime + 0.9
                // 旧的控制口已经死了，保活定时器还攥着那只 socket：不停掉的话每 2 秒
                // 就往死连接写一次，每次都会把刚宽限下来的会话重新判死。
                // 车机重新连上 10922 后会在 0x20000 那条路上重新起心跳，停掉是安全的。
                let staleHeartbeat = heartbeatTimer
                heartbeatTimer = nil
                let startCount = inboundCount
                // 代次一起记：宽限这 0.9 秒里如果会话已经被重建（视频口也断了），
                // 就不能再报「会话保持」——否则日志会说一句跟现场相反的话。
                let beginGeneration = generation
                condition.unlock()
                staleHeartbeat?.cancel()
                log(CWL("控制口断开但视频通道仍在，先等 0.9 秒看车机是否自行回连"))
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.9) { [weak self] in
                    guard let self else { return }
                    self.condition.lock()
                    let recovered = self.inboundCount > startCount && !self.closed
                        && self.failure == nil && self.generation == beginGeneration
                    self.graceDeadline = 0
                    self.condition.unlock()
                    if recovered {
                        self.log(CWL("车机 0.9 秒内已自行回连，会话保持，不重新握手"))
                    } else {
                        self.fail(error, generation: gen)
                    }
                }
                return
            }
        }
        announcesStop = false
        let shouldFail = !closed && failure == nil
        if shouldFail { failure = error }
        condition.unlock()
        // 失败只拆本轮会话，监听口留着：车机回来时端口仍然开着。
        if shouldFail { closeSessionOnly() }
    }
}
