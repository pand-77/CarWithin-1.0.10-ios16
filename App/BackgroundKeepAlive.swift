import AVFoundation
import UIKit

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

/// Keeps guodutongxun running after the user leaves the app or locks the phone.
///
/// iOS suspends a backgrounded app about 10 seconds after it stops doing declared background
/// work, which kills the CarPlay session, the browser receiver and every socket. CarPlay audio
/// only runs while the iPhone actually plays sound, and Picture in Picture is not shown on the
/// lock screen. Looping silent audio counts as playback for the `audio` background mode.
///
/// It starts in the foreground before requesting CarPlay and stays active for the session.
/// Waiting for the app to resign active can fail once the virtual CarAudio route is selected.
/// It uses `AVAudioPlayer` rather than a second
/// `AVAudioEngine`: an extra engine that restarted on configuration changes stalled every CarPlay
/// audio stream SETUP for ~8 s and broke the connection. It never changes an audio session
/// category that CarPlay audio or PiP has already chosen.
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
    private var interruptWindow: UIBackgroundTaskIdentifier = .invalid
    private var restarts = 0
    /// 静音播放抢不回来时的持续重试（一秒一次）。
    private var retryWork: DispatchWorkItem?
    private var retryCount = 0
    private(set) var isRunning = false
    var onLog: ((String) -> Void)?
    /// 静音播放刚被抢回来时回调一次：让上层去核一下 CarPlay 会话还活着没有。
    var onRecovered: (() -> Void)?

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
        guard !isRunning else { return true }
        Self.setHolding(true)
        guard play(reason: nil) else { Self.setHolding(false); return false }
        isRunning = true; restarts = 0
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                guard let self else { return }
                switch type {
                case .began:
                    // Siri / 导航一接管音频，静音播放就被停掉；这时不马上抢一段后台时间，
                    // 进程几秒内就被挂起，信令保活和所有 socket 一起静止，只能等解锁回前台再重连。
                    AudioTakeover.begin()
                    self.beginInterruptWindow()
                    self.onLog?(CWL("音频被系统接管（Siri/导航）：已申请后台时间，准备抢回静音播放"))
                case .ended:
                    AudioTakeover.end()
                    // Resume whether or not iOS sets shouldResume: staying silent means being suspended.
                    self.revive(reason: CWL("音频中断结束"))
                @unknown default:
                    break
                }
            },
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
                // Every player is invalid after a media services reset; build a new one.
                self?.player = nil
                self?.revive(reason: CWL("系统媒体服务重置"))
            },
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self, self.isRunning, self.player?.isPlaying != true else { return }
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
        retryWork?.cancel(); retryWork = nil; retryCount = 0
        watchdog?.invalidate(); watchdog = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        player?.stop()
        player = nil
        endInterruptWindow()
        AudioTakeover.end(grace: 0)
        CarPlayAudio.endMediaSession()
        onLog?(CWL("后台保持已关闭"))
    }

    private func revive(reason: String) {
        guard isRunning else { return }
        restarts += 1
        let first = attempt(reason: reason)
        noteRevive(ok: first, reason: reason, extra: nil)
        if first {
            endInterruptWindow()
            retryCount = 0
            onRecovered?()
            return
        }
        // 抢不回来时先续一段后台时间，再一秒一次地一直试：
        // 倒车切屏那几秒车机蓝牙在 A2DP/HFP 间来回切，音频会话是抢不到的，
        // 等车机切回投屏它自己就回来了。以前试 5 次就撒手，锁屏期间再没有执行权。
        beginInterruptWindow()
        schedulePersistentRetry(reason: reason)
    }

    /// 一秒一次，最多 60 秒，直到静音播放真的回来了为止。
    private func schedulePersistentRetry(reason: String) {
        retryWork?.cancel()
        retryCount += 1
        guard retryCount <= 60 else {
            onLog?(CWL("后台保持连续 60 秒都没抢回静音播放，锁屏期间随时可能被挂起"))
            return
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isRunning, self.player?.isPlaying != true else { return }
            self.restarts += 1
            let ok = self.attempt(reason: reason)
            if ok {
                self.retryCount = 0
                self.noteRevive(ok: true, reason: reason,
                                extra: CWL("持续重试第 {1} 次抢回", ["\(self.restarts)"]))
                self.endInterruptWindow()
                self.onRecovered?()
                return
            }
            self.noteRevive(ok: false, reason: reason, extra: CWL("持续重试第 {1} 次", ["\(self.restarts)"]))
            self.schedulePersistentRetry(reason: reason)
        }
        retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    /// 一次「重播 + 失败就硬重置会话再重播」的组合，成功返回 true。
    private func attempt(reason: String) -> Bool {
        if play(reason: reason) { return true }
        // 不在这里 setActive(false)：那是把 CarPlay 正在用的音频会话一起拆掉，
        // 锁屏时拆完经常再也激活不回来（实测倒车切屏后连着 4 次恢复失败就是这么来的）。
        // 只丢掉坏掉的播放器，重新建一个再播。
        player?.stop(); player = nil
        return play(reason: reason)
    }

    private func noteRevive(ok: Bool, reason: String, extra: String?) {
        // 前几次和每 10 次都记，抖动会话不至于把日志刷满。
        guard !ok || restarts <= 3 || restarts % 10 == 0 else { return }
        let detail = extra ?? CWL("直接重播")
        onLog?(ok ? CWL("后台保持已恢复（{1}，第 {2} 次，{3}）", [reason, "\(restarts)", detail])
                : CWL("后台保持恢复失败（{1}，第 {2} 次，{3}）", [reason, "\(restarts)", detail]))
    }

    private func beginInterruptWindow() {
        guard interruptWindow == .invalid else { return }
        interruptWindow = UIApplication.shared.beginBackgroundTask(withName: "panda.audioTakeover") { [weak self] in
            guard let self else { return }
            self.onLog?(CWL("Siri 接管后的后台时间到期，静音播放还没抢回来"))
            self.endInterruptWindow()
        }
        if interruptWindow != .invalid { onLog?(CWL("已申请后台执行窗口，锁屏时用来抢回静音播放")) }
    }

    private func endInterruptWindow() {
        guard interruptWindow != .invalid else { return }
        UIApplication.shared.endBackgroundTask(interruptWindow)
        interruptWindow = .invalid
    }

    private func play(reason: String?) -> Bool {
        let session = AVAudioSession.sharedInstance()
        if reason == nil {
            onLog?(CWL("后台保持准备：类别 {1}，模式 {2}，选项 {3}，路由 {4}", [String(describing: session.category.rawValue), String(describing: session.mode.rawValue), String(describing: session.categoryOptions.rawValue), String(describing: session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ","))]))
        }
        // 类别只在明显不是播放类时才改，改失败也继续往下走：
        // 倒车切屏时车机蓝牙在 A2DP/HFP 之间来回切，会话类别常被 CarPlay 音频占着改不动。
        // 以前这里一抛异常就整次算失败，静音播放永远抢不回来，App 随后就被挂起。
        let category = session.category
        if category != .playback && category != .playAndRecord {
            try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        }
        try? session.setActive(true)
        if let existing = player {
            existing.numberOfLoops = -1
            existing.volume = 0
            if existing.play() { return true }
            existing.stop()
            player = nil
        }
        do {
            let fresh = try AVAudioPlayer(data: Self.silentWAV)
            player = fresh
            fresh.numberOfLoops = -1
            fresh.volume = 0
            if fresh.play() { return true }
        } catch {
            if reason == nil {
                onLog?(CWL("后台保持开启失败：{1}", [String(describing: error.localizedDescription)]))
            }
            return false
        }
        if reason == nil {
            onLog?(CWL("后台保持开启失败：静音播放起不来"))
        }
        return false
    }

    /// One second of 8 kHz mono 16-bit silence.
    private static let silentWAV: Data = {
        let rate: UInt32 = 8_000, samples = rate
        let dataBytes = samples * 2
        var wav = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        wav.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes); wav.append(contentsOf: Array("WAVE".utf8))
        wav.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
        wav.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        wav.append(Data(count: Int(dataBytes)))
        return wav
    }()

    deinit { stop() }
}
