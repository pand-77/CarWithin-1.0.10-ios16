import Foundation

/// 「手机主动连车机」的兼容通道（1.4 硬件版本车机）。
///
/// 原来的 PxcConnection 走的是车机回连手机：手机监听 10920/10921/10922，仪表自己连回来。
/// 1.4 硬件那批车机不走这条路（车机停在「正在初始化」不动），它对的是老亿连的主动模式：
/// 手机去连车机的 10922（信令）/10921（控制）/10920（视频），先发 HELLO，再发
/// MIRROR_CONTROL 让车机开画面通道，然后按车机逐帧「拉」裸 H.264。
/// 这一段是从 CarWithin-carbit 的 ECPSession（按桥接版 APK 逐字节还原）移植过来的。
///
/// 对上层暴露的接口和 PxcConnection 完全一样（PandaCastLink），PandaOutput 那边只换对象。
final class EcpLink: PandaCastLink {
    var onTouch: ((Int, Double, Double, Bool) -> Void)?
    var onInput: ((PandaInputEvent) -> Void)?
    var onVideoLost: (() -> Void)?

    private let hosts: [String]
    private let dashboard: String
    private let log: (String) -> Void
    private let condition = NSCondition()

    private var session: ECPSession?
    private var size = PxcConnection.MediaSize(width: 1024, height: 512, fps: 30)
    private var canvasReady = false
    private var frameRequested = false
    private var forceKeyOnce = true
    private var stopped = false
    private var talkative = 0

    var needsHardRestart: Bool { false }
    var recentlyReturnedFromReverse: Bool { false }
    var stalledAfterReverseReturn: Bool { false }

    var mediaSize: PxcConnection.MediaSize {
        condition.lock(); defer { condition.unlock() }
        return size
    }

    init(targets: [String], dashboard: String, log: @escaping (String) -> Void) {
        var list: [String] = []
        for item in targets where !item.isEmpty && !list.contains(item) { list.append(item) }
        self.hosts = list.isEmpty ? ["192.168.0.1"] : list
        self.dashboard = dashboard
        self.log = log
    }

    // MARK: - 生命周期

    func start(watchdog: TimeInterval) throws { try start() }

    func start() throws {
        var lastError: Error = TailingError.timeout("车机没有响应兼容投屏（10922/10921/10920 都不通）")
        // 只按顺序试前三个候选（网关优先），每个给 8 秒，别让一次兼容尝试拖太久。
        for host in hosts.prefix(3) {
            if stopped { throw TailingError.closed }
            if try attempt(host: host) { return }
            lastError = TailingError.timeout("车机 \(host) 的 10922/10921/10920 没完成握手")
            if stopped { throw lastError }
            log("\(dashboard) 兼容模式：\(host) 没握上手，换下一个候选地址")
        }
        throw lastError
    }

    private func attempt(host: String) throws -> Bool {
        condition.lock()
        canvasReady = false
        frameRequested = false
        forceKeyOnce = true
        condition.unlock()

        var callbacks = ECPSession.Callbacks(log: { [weak self] message in
            self?.log("\(self?.dashboard ?? "")兼容模式 \(message)")
        })
        callbacks.onEvent = { [weak self] event in
            self?.log("\(self?.dashboard ?? "")兼容模式事件：\(event)")
        }
        callbacks.onCaptureConfig = { [weak self] width, height, fps, orientation in
            guard let self else { return }
            self.condition.lock()
            // ECPSession 给的宽高已经按 16 对齐；fps 为 0 时按 30 兜。
            self.size = PxcConnection.MediaSize(width: width, height: height, fps: fps > 0 ? min(fps, 30) : 30)
            self.canvasReady = true
            let result = self.size
            self.condition.broadcast()
            self.condition.unlock()
            self.log("\(self.dashboard)兼容模式：车机协商画布 \(result.width)×\(result.height)@\(result.fps) 方向 \(orientation)")
        }
        callbacks.onTouch = { [weak self] event in
            guard let self else { return }
            self.condition.lock()
            let canvas = self.size
            let hook = self.onTouch
            let inputHook = self.onInput
            self.condition.unlock()
            let w = Double(max(canvas.width, 1)), h = Double(max(canvas.height, 1))
            let nx = min(max(Double(event.x) / w, 0), 1)
            let ny = min(max(Double(event.y) / h, 0), 1)
            // slot 透传真实槽位（多指不能全挤 0 号槽互相顶掉）；
            // down 只认 down/move，up/key(4) 都是释放（与 parseTouch 一致）。
            let down = event.action == .down || event.action == .move
            if let inputHook {
                // 触控严格按 1.5：换算到 1.5 面板 1024×500 原像素，交给 1.5 handlePandaInput 归一化与 TouchSlots。
                inputHook(.touch(x: Int((nx * 1024).rounded()), y: Int((ny * 500).rounded()), slot: event.slot, down: down))
            } else {
                hook?(event.slot, nx, ny, down)
            }
        }
        callbacks.onVideoPull = { [weak self] in
            guard let self else { return }
            self.condition.lock()
            self.frameRequested = true
            self.condition.broadcast()
            self.condition.unlock()
        }

        let next = ECPSession(host: host, callbacks: callbacks)
        next.enableAudio = false          // 伴音早已按你的要求砍掉，10923 不连
        next.pullDriven = true
        condition.lock(); session = next; condition.unlock()
        log("\(dashboard)兼容模式：连车机 \(host) 的 10922/10921/10920（手机主动连）")
        next.start()

        let deadline = Date().addingTimeInterval(9)
        while Date() < deadline, !stopped {
            condition.lock()
            let ready = canvasReady || next.isVideoConnected
            condition.unlock()
            if ready { return true }
            Thread.sleep(forTimeInterval: 0.2)
        }
        next.stop()
        return false
    }

    func close() {
        condition.lock()
        stopped = true
        let target = session
        session = nil
        condition.broadcast()
        condition.unlock()
        target?.stop()
    }

    // MARK: - 与回连模式对齐的接口

    func checkHealth() throws {
        condition.lock()
        let dying = stopped || session == nil
        condition.unlock()
        if dying { throw TailingError.closed }
        guard let session, session.isSignalingConnected else {
            throw TailingError.protocolFailure("兼容投屏的 10922 信令已断开")
        }
    }

    func isReversing() -> Bool { false }

    /// 兼容模式能 start() 成功就已经握手了，这条路径不走回连等待窗口。
    var isHandshakeComplete: Bool { true }

    func hasVideoChannel() -> Bool {
        condition.lock(); let s = session; condition.unlock()
        return s?.isVideoConnected ?? false
    }

    func isPushMode() -> Bool { false }

    func takeForceKeyframe() -> Bool {
        condition.lock(); defer { condition.unlock() }
        let value = forceKeyOnce
        forceKeyOnce = false
        return value
    }

    func waitForH264Request() throws {
        condition.lock()
        defer { condition.unlock() }
        var waited = 0.0
        while !stopped && !frameRequested {
            if waited >= 10 { throw TailingError.timeout("等待车机逐帧拉取画面（兼容模式）") }
            _ = condition.wait(until: Date().addingTimeInterval(1))
            waited += 1
        }
        frameRequested = false
        if stopped { throw TailingError.closed }
    }

    @discardableResult
    func sendH264(_ accessUnit: Data, dropIfBusy: Bool = false) throws -> Bool {
        guard accessUnit.count > 4, accessUnit.prefix(4) == Data([0, 0, 0, 1]) else {
            throw TailingError.protocolFailure("H.264 Annex B 帧无效或过长")
        }
        condition.lock()
        let target = session
        condition.unlock()
        guard let target else { throw TailingError.closed }
        let delivered = target.sendVideo(annexB: accessUnit)
        if !delivered {
            condition.lock()
            forceKeyOnce = true
            talkative += 1
            let count = talkative
            condition.unlock()
            if count == 1 || count % 30 == 0 {
                log("\(dashboard)兼容模式：车机这一帧没吃下（已丢 \(count) 帧，恢复时补关键帧）")
            }
        }
        return delivered
    }
}
