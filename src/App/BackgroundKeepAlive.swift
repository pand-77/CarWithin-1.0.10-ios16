import AVFoundation
import UIKit

/// Keeps CarWithin running after the user leaves the app or locks the phone.
///
/// iOS suspends a backgrounded app about 10 seconds after it stops doing declared background
/// work, which kills the CarPlay session, the browser receiver and every socket. CarPlay audio
/// only runs while the iPhone actually plays sound, and Picture in Picture would put a floating
/// window on screen (iOS never lets an app hide it), so the only background life left is looping
/// silent audio under the `audio` background mode.
///
/// 这条命很脆：画中画收尾、CarPlay 音频流结束、来电或别的 App 抢音频，都会把共享 session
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
    private(set) var isRunning = false
    var onLog: ((String) -> Void)?
    /// Siri / 通话 / 语音输入占用麦克风期间：静音保活主动退让，不与系统的
    /// `.playAndRecord` / 蓝牙 HFP 路由对抢，改用短时后台任务窗口维持进程。
    private var micInterrupted = false
    private var interruptionTask: UIBackgroundTaskIdentifier = .invalid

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
        // 这时共享 session 往往刚被画中画或其它 App 动过，等两秒轮询太慢。
        guard !isRunning else { revive(reason: CWL("进入后台或锁屏")); return true }
        Self.setHolding(true)
        guard play(reason: nil) else { Self.setHolding(false); return false }
        isRunning = true; restarts = 0
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                guard let self, let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                switch type {
                case .began:
                    self.beginInterruptionYield()
                case .ended:
                    let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt)
                        .map { AVAudioSession.InterruptionOptions(rawValue: $0) } ?? []
                    self.endInterruptionYield(shouldResume: options.contains(.shouldResume))
                }
            },
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
                // Every player is invalid after a media services reset; build a new one.
                self?.player = nil
                self?.revive(reason: CWL("系统媒体服务重置"))
            },
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
                guard let self, self.isRunning else { return }
                let raw = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                    .flatMap { AVAudioSession.RouteChangeReason(rawValue: $0) }
                let session = AVAudioSession.sharedInstance()
                self.onLog?(CWL("音频路由变化：原因 {1}，类别 {2}，输出 {3}，输入 {4}", [
                    String(describing: raw), String(describing: session.category.rawValue),
                    session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ","),
                    session.currentRoute.inputs.map { $0.portType.rawValue }.joined(separator: ",")
                ]))
                guard self.player?.isPlaying != true else { return }
                self.revive(reason: CWL("音频路由变化"))
            }
        ]
        // Catches every other way the player can be stopped (session deactivated, category change).
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, self.isRunning, self.player?.isPlaying != true else { return }
            self.revive(reason: CWL("检测到静音播放已停止"))
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
        onLog?(CWL("后台保持已开启"))
        return true
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        Self.setHolding(false)
        watchdog?.invalidate(); watchdog = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        endInterruptionTask()
        player?.stop()
        player = nil
        CarPlayAudio.endMediaSession()
        onLog?(CWL("后台保持已关闭"))
    }

    private func beginInterruptionYield() {
        guard isRunning else { return }
        micInterrupted = true
        // 作废在途的 0.5/1/2 秒补试，避免它们继续把 .playback 抢回来。
        retryGeneration += 1
        player?.stop()
        player = nil
        if interruptionTask == .invalid {
            interruptionTask = UIApplication.shared.beginBackgroundTask(withName: "CarWithin-AudioInterruption") { [weak self] in
                self?.endInterruptionTask()
            }
        }
        let session = AVAudioSession.sharedInstance()
        onLog?(CWL("音频中断开始：静音保活退让，类别 {1}，输入 {2}，后台任务维持会话", [
            String(describing: session.category.rawValue),
            session.currentRoute.inputs.map { $0.portType.rawValue }.joined(separator: ",")
        ]))
    }

    private func endInterruptionYield(shouldResume: Bool) {
        guard isRunning else { return }
        micInterrupted = false
        endInterruptionTask()
        // Apple 中断规范：优先按 shouldResume 判断；但 iOS 16.4.1 偶发不置位，
        // 静默不恢复意味着约 10 秒后被挂起，所以仍兜底 revive 一次。
        revive(reason: shouldResume ? CWL("音频中断结束（可恢复）") : CWL("音频中断结束"))
    }

    private func endInterruptionTask() {
        guard interruptionTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(interruptionTask)
        interruptionTask = .invalid
    }

    /// 麦克风占用时系统的会话类别是 .playAndRecord / .record，或蓝牙已切到 HFP 输入；
    /// 此时抢回 .playback 会打断语音并搅乱 CarPlay 音频路由，必须让路。
    private func microphoneIsOccupied(_ session: AVAudioSession) -> Bool {
        if micInterrupted { return true }
        if session.category == .playAndRecord || session.category == .record { return true }
        return session.currentRoute.inputs.contains { $0.portType == .bluetoothHFP }
    }

    private var retryGeneration = 0
    private var lastFailureDetail: TimeInterval = 0
    private var lastYieldLogAt: TimeInterval = 0

    private func revive(reason: String) {
        guard isRunning else { return }
        if microphoneIsOccupied(AVAudioSession.sharedInstance()) {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastYieldLogAt > 5 {
                lastYieldLogAt = now
                onLog?(CWL("麦克风占用中，静音保活退让（{1}）", [String(describing: reason)]))
            }
            return
        }
        restarts += 1
        let ok = play(reason: reason, hardReset: true)
        // 正常只记前三次和每第十次，失败则每次都记：一次抖动不该把日志刷满，
        // 但失守的每一秒都要能查。
        if restarts <= 3 || restarts % 10 == 0 || !ok {
            onLog?(ok ? CWL("后台保持已恢复（{1}，第 {2} 次）", [String(describing: reason), String(describing: restarts)])
                    : CWL("后台保持恢复失败（{1}，第 {2} 次），0.5 秒后再抢", [String(describing: reason), String(describing: restarts)]))
        }
        if !ok { scheduleRetry(reason: reason, attempt: 1) }
    }

    /// 失败后按 0.5/1/2 秒连试三次，每次都是硬恢复；三次全失败才交回两秒轮询。
    /// 原来只再 play 一次，session 没被抢回来时 play 恒返回 false，日志里出现长达 26 秒的空白。
    private func scheduleRetry(reason: String, attempt: Int) {
        guard attempt <= 3, isRunning else { return }
        retryGeneration += 1
        let generation = retryGeneration
        let delays: [Double] = [0.5, 1.0, 2.0]
        DispatchQueue.main.asyncAfter(deadline: .now() + delays[attempt - 1]) { [weak self] in
            guard let self, self.isRunning, self.retryGeneration == generation else { return }
            if self.player?.isPlaying == true { return }
            if self.microphoneIsOccupied(AVAudioSession.sharedInstance()) { return }
            if self.play(reason: reason, hardReset: true) {
                self.onLog?(CWL("后台保持已恢复（{1}，补试 {2} 次）", [String(describing: reason), String(describing: attempt)]))
            } else {
                self.scheduleRetry(reason: reason, attempt: attempt + 1)
            }
        }
    }

    private func play(reason: String?, hardReset: Bool = false) -> Bool {
        let session = AVAudioSession.sharedInstance()
        if microphoneIsOccupied(session) { return false }
        if reason == nil {
            onLog?(CWL("后台保持准备：类别 {1}，模式 {2}，选项 {3}，路由 {4}", [String(describing: session.category.rawValue), String(describing: session.mode.rawValue), String(describing: session.categoryOptions.rawValue), String(describing: session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ","))]))
        }
        do {
            if hardReset {
                // 画中画收尾、CarPlay 音频流结束、来电都会把共享 session 移走或停掉，
                // 只 play() 会一直失败；这里先把 .playback + mixWithOthers 抢回来再重建播放器。
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
                try session.setActive(true)
                player?.stop()
                player = nil
            } else {
                if session.category != .playback && session.category != .playAndRecord {
                    try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
                } else if session.category == .playback && !session.categoryOptions.contains(.mixWithOthers) {
                    // CarPlay playback may have selected this category without mixing. Silent
                    // keep-alive must not request exclusive audio focus from the source iPhone.
                    try session.setCategory(.playback, mode: session.mode,
                                            options: session.categoryOptions.union(.mixWithOthers))
                }
                try session.setActive(true)
            }
            if player == nil { player = try AVAudioPlayer(data: Self.silentWAV) }
            guard let current = player else {
                logFailure(session, reason: CWL("播放器重建失败"))
                return false
            }
            current.numberOfLoops = -1
            current.volume = 1
            guard current.play() else {
                logFailure(session, reason: CWL("系统拒绝播放"))
                player = nil
                return false
            }
            return true
        } catch {
            logFailure(session, reason: String(describing: error.localizedDescription))
            return false
        }
    }

    /// 失败详情最多五秒一条：category/options/路由/是否被别的音频占着，一次就能判断是谁抢的。
    private func logFailure(_ session: AVAudioSession, reason: String) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastFailureDetail > 5 else { return }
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

    /// 44.1 kHz ±1 LSB 抖动：全零采样会被系统当成空闲，A2DP 链路进待机，导航第一句被吞。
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
        for sample in 0..<Int(samples) where sample % 2 == 1 {
            pcm[sample * 2] = 0xFF; pcm[sample * 2 + 1] = 0xFF
        }
        wav.append(contentsOf: pcm)
        return wav
    }()

    deinit { stop() }
}
