import Foundation
import Network

/// 车机热点自动起流。
/// App 常驻后台（不显示窗口，看起来就是“关着”）时，定时探测车机探测端口 10930，
/// 一旦手机连上车机热点、车机可探测，就在后台直接开始投屏，全程不解锁、不打开 App。
/// 注意：iOS 不允许“App 已被彻底关闭”时被 Wi-Fi 事件唤醒——这一步只能靠系统自动化或手动点一下，
/// 所以这里解决的是“App 在后台待着”的那 99% 情况。
final class HotspotAutoStart {
    static let shared = HotspotAutoStart()

    /// 车机探测端口：车机 dashboard 程序监听的 10930，只有连上车机热点且车机在线时才会通。
    /// 候选地址不能写死：每台车机的热点网段不一样（这台在 192.168.3.x），
    /// 先用当前本机地址推网关（x.y.z.1），再补常见网段。
    private var hosts: [(String, UInt16)] {
        let gateways = PxcConnection.dashboardAddresses(
            localAddresses: ReceiverConfiguration.localIPv4Addresses())
        var list = gateways.map { ($0, UInt16(10930)) }
        for fallback in ["192.168.0.1", "10.144.179.1", "192.168.2.1", "172.20.10.1", "192.168.1.1"]
        where !list.contains(where: { $0.0 == fallback }) {
            list.append((fallback, 10930))
        }
        return list
    }

    private let queue = DispatchQueue(label: "guodutongxun.panda.hotspot")
    private let monitor = NWPathMonitor()
    private var timer: DispatchSourceTimer?
    private var lastProbe = Date.distantPast
    private var lastTrigger = Date.distantPast
    private var pausedUntil = Date.distantPast
    private var began = false

    /// 暂停自动起流一段时间。
    /// 用在两种场合：用户手动点了停止（别立刻又替他连回去）、
    /// 以及预设网络还没配好（密码为空）——这时反复探测只会一直空转。
    func pause(for seconds: TimeInterval) {
        queue.async { [self] in
            let until = Date().addingTimeInterval(seconds)
            if until > pausedUntil { pausedUntil = until }
        }
    }

    /// 是否正处在暂停期内（给上层决定要不要提示）。
    var isPaused: Bool {
        queue.sync { Date() < pausedUntil }
    }

    /// 用户手动点了「开始连接」：立刻解除暂停。
    func resume() {
        queue.async { [self] in pausedUntil = .distantPast }
    }

    /// 探测到车机时回调（主线程）。由上层决定是不是真的要起流。
    var onTrigger: (() -> Void)?
    var onLog: ((String) -> Void)?
    var enabled = true

    /// 总开关：关掉就完全不再探测（连日志都不打），彻底不自动起流。
    func setEnabled(_ value: Bool) {
        queue.async { [self] in enabled = value }
    }

    func begin() {
        queue.async { [self] in
            guard !began else { return }
            began = true
            monitor.pathUpdateHandler = { [weak self] path in
                guard let self, path.status == .satisfied else { return }
                self.queue.async { self.probeNow(force: true) }
            }
            monitor.start(queue: queue)
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.schedule(deadline: .now() + 5, repeating: 12)
            source.setEventHandler { [weak self] in self?.probeNow(force: false) }
            source.resume()
            timer = source
            probeNow(force: true)
        }
    }

    /// 回前台/切了网络时立刻探一轮，别等 12 秒那轮定时。
    func probeSoon() {
        queue.async { [self] in probeNow(force: true) }
    }

    private func probeNow(force: Bool) {
        guard enabled else { return }
        let now = Date()
        // 暂停期内一次都不探：既不触发，也不打日志，免得看起来像"一直在尝试"。
        if now < pausedUntil { return }
        if !force, now.timeIntervalSince(lastProbe) < 10 { return }
        lastProbe = now
        for (host, port) in hosts {
            if reachable(host: host, port: port, timeout: 0.45) {
                guard now.timeIntervalSince(lastTrigger) >= 25 else { return }
                lastTrigger = now
                let text = "检测到车机在 \(host):\(port)，后台自动开始投屏"
                if let onLog { DispatchQueue.main.async { onLog(text) } }
                if let onTrigger { DispatchQueue.main.async { onTrigger() } }
                return
            }
        }
    }

    /// TCP 连通性探测：短超时，失败就当车机不在。
    private func reachable(host: String, port: UInt16, timeout: TimeInterval) -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return false }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let semaphore = DispatchSemaphore(value: 0)
        var settled = false
        var ok = false
        let lock = NSLock()
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                lock.lock()
                if !settled { settled = true; ok = true }
                lock.unlock()
                semaphore.signal()
            case .failed, .cancelled:
                lock.lock()
                let first = !settled
                settled = true
                lock.unlock()
                if first { semaphore.signal() }
            default:
                break
            }
        }
        connection.start(queue: DispatchQueue.global(qos: .utility))
        _ = semaphore.wait(timeout: .now() + timeout)
        connection.cancel()
        return ok
    }
}
