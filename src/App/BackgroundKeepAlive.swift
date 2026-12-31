import AVFoundation

/// Keeps CarWithin running after the user leaves the app or locks the phone.
///
/// iOS suspends a backgrounded app about 10 seconds after it stops doing declared background
/// work, which kills the CarPlay session, the browser receiver and every socket. CarPlay audio
/// only runs while the iPhone actually plays sound, and Picture in Picture would put a floating
/// window on screen (iOS never lets an app hide it), so the only background life left is looping
/// silent audio under the `audio` background mode.
///
/// 这条命很脆：其它 App 抢音频、CarPlay 音频流结束、来电或别的 App 抢音频，都会把共享 session
/// 改走或直接 deactivate，此时 `play()` 一律返回 false，App 十秒后就被挂起。所以恢复不能只
/// 再 play 一次，必须先把 session 抢回来（重设 category + setActive + 重建 player），并且
/// 失败后按 0.5/1/2 秒连试三次，不能躺在失败态里等下一次两秒轮询。
///
/// It starts in the foreground before requesting CarPlay and stays active for the session.
/// Waiting for the app to resign active can fail once the virtual CarAudio route is selected.
/// It uses `AVAudioPlayer` rather than a second
/// `AVAudioEngine`: an extra engine that restarted on configuration changes stalled every CarPlay
/// audio stream SETUP for ~8 s and broke the connection. A normal revive keeps the category
/// CarPlay already chose; only the hard reset path below reasserts `.playback` + mixing.
///
/// The shared audio session is the weak point: when the last CarPlay audio stream ends (a
/// navigation prompt, paused music) `CarPlayAudio` used to deactivate the session, which also
/// stopped this player, and the app was suspended ~10 s later. `CarPlayAudio` now checks
/// `holdsAudioSession` before deactivating, and a watchdog restarts the player if anything
/// else stops it.
final class BackgroundKeepAlive {
    private var player: AVAudioPlayer?
    private var observers: [NSObjectProtocol] = []
    private var watchdog: Timer?
    private var restarts = 0
    /// 是否要求保活（意图），与真实播放状态分开：isRunning 只报真值。
    private var wanted = false
    /// 音频中断期间暂停抢：Siri/来电占着会话时硬抢只会失败或打断对方，
    /// 等中断结束通知再 revive。带起始时刻防结束通知丢失后永远不抢。
    private var interruptedSince: TimeInterval?
    /// 真实状态：要求保活且静音播放器真的在播。旧标记位播放器被停掉后
    /// 仍报 true，上层据此以为后台能活，实际 App 已被挂起。
    var isRunning: Bool { wanted && player?.isPlaying == true }
    /// 是否要求保活（哪怕播放器此刻被打断/停了）：自动重启与进后台
    /// 判定用它决定「保留还是拆除」，不能用瞬时 isPlaying 误杀。
    var wantsBackgroundAudio: Bool { wanted }
    var onLog: ((String) -> Void)?

    private static let lock = NSLock()
    private static var holding = false
    /// True while the keep-alive needs the shared audio session active. Read from any queue.
    static var holdsAudioSession: Bool {
        lock.lock(); defer { lock.unlock() }
        return holding
    }
    private static func setHolding(_ value: Bool) { lock.lock(); holding = value; lock.unlock() }

    @discardableResult
    func start() -> Bool {
        // 已经在跑时再次调用（例如锁屏前的 willResignActive）当作一次主动抢回：
        // 这时共享 session 往往刚被其它 App 动过，等两秒轮询太慢。
        guard !wanted else { return revive(reason: CWL("进入后台或锁屏")) }
        Self.setHolding(true)
        // 首次启动失败（日志里类别为空时 OSStatus -50）不能直接放弃：先按常规路径试，
        // 失败就以 .playback/.default/mixWithOthers 硬重置连试两次——每步都是先
        // setCategory 再 setActive，失败阶段和当时类别/模式都写进日志。
        var started = play(reason: nil)
        for attempt in 1...2 where !started {
            onLog?(CWL("后台保持首次启动失败，硬重试第 {1} 次（强制 playback/default/mixWithOthers）",
                       [String(describing: attempt)]))
            started = play(reason: nil, hardReset: true)
        }
        guard started else {
            onLog?(CWL("后台保持启动失败：常规路径加两次硬重试均未成功，等进入后台/回前台时再试"))
            Self.setHolding(false); return false
        }
        wanted = true; restarts = 0
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                guard let self, let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                if type == .began {
                    // 中断期间暂停抢：对方（Siri/来电）正占着会话。
                    self.interruptedSince = ProcessInfo.processInfo.systemUptime
                    self.onLog?(CWL("音频中断开始，后台保持暂停抢回，等中断结束"))
                    return
                }
                self.interruptedSince = nil
                // Resume whether or not iOS sets shouldResume: staying silent means being suspended.
                self.revive(reason: CWL("音频中断结束"))
            },
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
                // Every player is invalid after a media services reset; build a new one.
                self?.player = nil
                self?.revive(reason: CWL("系统媒体服务重置"))
            },
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self, self.wanted, self.player?.isPlaying != true else { return }
                self.revive(reason: CWL("音频路由变化"))
            }
        ]
        // Catches every other way the player can be stopped (session deactivated, category change).
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, self.wanted, self.player?.isPlaying != true else { return }
            self.revive(reason: CWL("检测到静音播放已停止"))
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
        onLog?(CWL("后台保持已开启"))
        return true
    }

    func stop() {
        guard wanted else { return }
        wanted = false
        interruptedSince = nil
        retryGeneration += 1
        Self.setHolding(false)
        watchdog?.invalidate(); watchdog = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        player?.stop()
        player = nil
        CarPlayAudio.endMediaSession()
        onLog?(CWL("后台保持已关闭"))
    }

    private var retryGeneration = 0
    private var lastFailureDetail: TimeInterval = 0

    @discardableResult
    private func revive(reason: String) -> Bool {
        guard wanted else { return false }
        // 播放器在播但共享会话类别已被别的 App 改走时不能算保活成功：
        // willResignActive/didBecomeActive 抢回必须真抢，失败走 0.5/1/2 秒补试。
        let category = AVAudioSession.sharedInstance().category
        if player?.isPlaying == true, category == .playback || category == .playAndRecord {
            return true
        }
        // 中断期间暂停抢（结束通知丢失时 180 秒后放行，避免永远不抢）。
        if let since = interruptedSince, ProcessInfo.processInfo.systemUptime - since < 180 {
            return false
        }
        interruptedSince = nil
        restarts += 1
        // 非硬重置优先：先按当前类别/模式续播，不行再硬重置抢类别。
        // 旧代码每次都硬重置，把 CarPlay 选好的类别/模式（Siri 的
        // playAndRecord 等）一并踩掉，路由抖动时越抢越乱。
        let ok = play(reason: reason, hardReset: false) || play(reason: reason, hardReset: true)
        // 正常只记前三次和每第十次，失败则每次都记：一次抖动不该把日志刷满，
        // 但失守的每一秒都要能查。
        if restarts <= 3 || restarts % 10 == 0 || !ok {
            onLog?(ok ? CWL("后台保持已恢复（{1}，第 {2} 次）", [String(describing: reason), String(describing: restarts)])
                    : CWL("后台保持恢复失败（{1}，第 {2} 次），0.5 秒后再抢", [String(describing: reason), String(describing: restarts)]))
        }
        if !ok { scheduleRetry(reason: reason, attempt: 1) }
        return ok
    }

    /// 失败后按 0.5/1/2 秒连试三次（同样非硬优先、硬兜底）；
    /// 三次全失败才交回两秒轮询。
    /// 原来只再 play 一次，session 没被抢回来时 play 恒返回 false，日志里出现长达 26 秒的空白。
    private func scheduleRetry(reason: String, attempt: Int) {
        guard attempt <= 3, wanted else { return }
        retryGeneration += 1
        let generation = retryGeneration
        let delays: [Double] = [0.5, 1.0, 2.0]
        DispatchQueue.main.asyncAfter(deadline: .now() + delays[attempt - 1]) { [weak self] in
            guard let self, self.wanted, self.retryGeneration == generation else { return }
            if self.player?.isPlaying == true { return }
            // 中断期间同样暂停抢，等中断结束通知统一 revive。
            if let since = self.interruptedSince, ProcessInfo.processInfo.systemUptime - since < 180 { return }
            if self.play(reason: reason, hardReset: false) || self.play(reason: reason, hardReset: true) {
                self.onLog?(CWL("后台保持已恢复（{1}，补试 {2} 次）", [String(describing: reason), String(describing: attempt)]))
            } else {
                self.scheduleRetry(reason: reason, attempt: attempt + 1)
            }
        }
    }

    private func play(reason: String?, hardReset: Bool = false) -> Bool {
        let session = AVAudioSession.sharedInstance()
        // 记录失败发生在哪一步：-50 这类参数错误只看错误码分不清是 setCategory、
        // setActive 还是播放器的问题，日志必须带阶段。
        var stage = CWL("设置音频类别")
        if reason == nil {
            onLog?(CWL("后台保持准备：类别 {1}，模式 {2}，选项 {3}，路由 {4}", [String(describing: session.category.rawValue), String(describing: session.mode.rawValue), String(describing: session.categoryOptions.rawValue), String(describing: session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ","))]))
        }
        do {
            if hardReset {
                // 其它 App 抢音频、CarPlay 音频流结束、来电都会把共享 session 移走或停掉，
                // 只 play() 会一直失败；这里先把 .playback + mixWithOthers 抢回来再重建播放器。
                // 类别为空（首次启动还没人设过）时也走这里：明确给 .playback/.default，
                // 不拿空类别/空模式去 setActive，那正是 -50 的来源。
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
                stage = CWL("激活音频会话")
                try session.setActive(true)
                player?.stop()
                player = nil
            } else {
                if session.category != .playback && session.category != .playAndRecord {
                    try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
                } else if session.category == .playback && !session.categoryOptions.contains(.mixWithOthers) {
                    // CarPlay playback may have selected this category without mixing. Silent
                    // keep-alive must not request exclusive audio focus from the source iPhone.
                    // 模式为空时不能原样传回去（-50），回落到 .default。
                    let mode: AVAudioSession.Mode = session.mode.rawValue.isEmpty ? .default : session.mode
                    try session.setCategory(.playback, mode: mode,
                                            options: session.categoryOptions.union(.mixWithOthers))
                }
                stage = CWL("激活音频会话")
                try session.setActive(true)
            }
            // setCategory+setActive 都成功才算抢到会话；类别没落到预期值就明确报出来，
            // 不能带着空类别继续建播放器、把失败拖到后台才暴露。
            guard session.category == .playback || session.category == .playAndRecord else {
                logFailure(session, reason: CWL("音频类别未生效（当前 {1}）",
                                                [String(describing: session.category.rawValue)]),
                           force: reason == nil)
                return false
            }
            if reason == nil {
                onLog?(CWL("后台保持音频会话已激活：类别 {1}，模式 {2}，选项 {3}",
                           [String(describing: session.category.rawValue),
                            String(describing: session.mode.rawValue),
                            String(describing: session.categoryOptions.rawValue)]))
            }
            stage = CWL("创建静音播放器")
            if player == nil { player = try AVAudioPlayer(data: Self.silentWAV) }
            guard let current = player else {
                logFailure(session, reason: CWL("播放器重建失败"), force: reason == nil)
                return false
            }
            current.numberOfLoops = -1
            current.volume = 1
            stage = CWL("播放静音音频")
            guard current.play() else {
                logFailure(session, reason: CWL("系统拒绝播放"), force: reason == nil)
                player = nil
                return false
            }
            return true
        } catch {
            logFailure(session, reason: CWL("{1}失败：{2}",
                                            [stage, String(describing: error.localizedDescription)]),
                       force: reason == nil)
            return false
        }
    }

    /// 失败详情最多五秒一条：category/options/路由/是否被别的音频占着，一次就能判断是谁抢的。
    private func logFailure(_ session: AVAudioSession, reason: String, force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        // 首次启动的失败和每次硬重试都要能查，不受五秒节流；运行中恢复失败才节流防刷屏。
        guard force || now - lastFailureDetail > 5 else { return }
        lastFailureDetail = now
        onLog?(CWL("后台保持失败详情：{1}，类别 {2}，模式 {3}，选项 {4}，路由 {5}，其他音频在响 {6}", [
            reason,
            String(describing: session.category.rawValue),
            String(describing: session.mode.rawValue),
            String(describing: session.categoryOptions.rawValue),
            session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ","),
            String(describing: session.isOtherAudioPlaying)
        ]))
    }

    /// 1.5 原实现：±1 LSB 微抖动静音。纯 0 采样会被系统当空闲挂起，
    /// ±1 LSB 是听不见但真实存在的信号；不要自改成正弦/改振幅，
    /// 1.48 的 -32 dBFS 正弦版实测后台照样被挂起。
    private static let silentWAV: Data = {
        let rate: UInt32 = 44_100, samples = rate
        let dataBytes = samples * 2
        var wav = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        wav.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes); wav.append(contentsOf: Array("WAVE".utf8))
        wav.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
        wav.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        var pcm = [UInt8](repeating: 0, count: Int(dataBytes))
        // 确定性伪随机微抖动：每采样 ±1 LSB，不用真随机也保证非全零。
        var seed: UInt32 = 0x2545F491
        for sample in 0..<Int(samples) {
            seed = seed &* 1664525 &+ 1013904223
            let value: Int16 = (seed >> 31) == 0 ? 1 : -1
            pcm[sample * 2] = UInt8(truncatingIfNeeded: value)
            pcm[sample * 2 + 1] = UInt8(truncatingIfNeeded: value >> 8)
        }
        wav.append(contentsOf: pcm)
        return wav
    }()

    deinit { stop() }
}
