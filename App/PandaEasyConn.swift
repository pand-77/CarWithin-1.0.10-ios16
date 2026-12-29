// SPDX-License-Identifier: AGPL-3.0-only
// 亿连（EasyConn / PXC）熊猫车机链路：find(10930) → 车机回连 10922/10921/10920，
// 控制面握手 + 媒体协商 + 逐帧送 H.264。帧先经 PandaTranscoder 解回像素、按车机
// 报的尺寸重编，再送 10920（原始 CarPlay 码流的分辨率/SPS 与车机解码器不匹配，直传只会黑屏）。
import Foundation
#if canImport(UIKit)
import UIKit
#endif
import CoreImage
import CoreVideo
import VideoToolbox

final class PandaEasyConn {
    var onLog: ((String) -> Void)?
    var onState: ((String) -> Void)?
    var onKeyframeRequest: (() -> Void)?
    var onMediaSize: ((Int, Int) -> Void)?
    /// 车机触摸：像素坐标（以车机协商尺寸为坐标系）＋是否按下。
    var onCarTouch: ((Double, Double, Bool) -> Void)?
    /// 送帧前的授权闸门：返回 false 时这一帧直接丢弃（不写 socket）。
    var frameGate: (() -> Bool)?

    private let lock = NSLock()
    // 送帧线程与单槽待发帧：网络慢时只替换成最新帧，不在队列里堆积。
    private let sendQueue = DispatchQueue(label: "guodutongxun.panda.framesend", qos: .userInitiated)
    private var pendingSend: Data?
    private var pendingBytes = 0
    private var pendingCount = 0
    private var sending = false
    private var stopped = true
    private var controlHandle: Int32 = -1
    private var videoHandle: Int32 = -1
    private var listeners: [Int32] = []
    private var sessionRunning = false
    private var lastFrame: Data?
    private var pushes = 0
    private var controlRequests = 0
    private var mediaRequests = 0
    private var transcoder = PandaTranscoder(width: 1024, height: 496)
    private var sessionThread: Thread?
    // 直传：CarPlay 码流尺寸与车机协商尺寸一致时不解码不重编，原样转发（参考 PandaPlay+ 的 CaptureConfig 做法）。
    private var mediaWidth = 1024
    private var mediaHeight = 496
    private var streamSize: (Int, Int)?
    private var rawQueue: [Data] = []
    private var rawKeys: [Bool] = []
    private var lastRaw: Data?
    private var parameterHeader = Data()
    private var directFrames = 0
    private var droppedFrames = 0
    // —— 延迟观测与重复帧节流 ——
    // 车机在 10921 / 10920 两条链上各按约 30 Hz 拉帧，而内容只有 30 fps。
    // 逐条原样应答，等于让车机每秒解 60 帧、其中一半是同一帧，解码队列越攒越靠后，
    // 手感就是滑动要等半秒到一秒。没有新帧时直接空答，只在超时后补一帧保活。
    private var rawArrivals: [Double] = []
    private var lastRequestAt: Double = 0
    private var requestGaps: [Double] = []
    private var frameAges: [Double] = []
    private var duplicateSkips = 0
    private var lastRealSendAt: Double = 0
    /// 没有新帧时空转多久就补一帧，避免车机一直等帧。
    private static let repeatKeepAlive: Double = 0.25
    private var resyncPending = false
    private var lastKeyRequest: Double = 0
    private var identitySent = false
    private var identitySentAt: Double = 0
    private var identityVariant = 0
    private var variantAccepted = false
    private var framesSinceIdentity = 0
    private var probe = 0
    private var mediaProbe = 1
    private var carAddress: String?
    private var reverseFrames = 0
    private var mediaGot = false
    private var probeAccepted = false
    private var touchLogs = 0

    func start(host: String, localIP: String?, width: Int, height: Int, fps: Int) {
        stop()
        // 239 实测：10922 被上一个会话占着抢不到。stop() 只是关掉已经登记过的句柄，
        // 上一轮线程可能还卡在 bind 里、句柄还没保存，于是它绑到的端口永远不释放。
        // 这里先等旧线程退出，再开新监听。
        let waitUntil = Date().addingTimeInterval(8)
        while Date() < waitUntil, sessionRunning {
            Thread.sleep(forTimeInterval: 0.25)
        }
        if sessionRunning { log("⚠️ 上一轮会话线程 8 秒没退出，强制开新线程") }
        lock.lock(); stopped = false; lock.unlock()
        transcoder.onLog = { [weak self] in self?.log($0) }
        transcoder.onKeyframeRequest = { [weak self] in self?.onKeyframeRequest?() }
        transcoder.setActive(true)
        let thread = Thread { [weak self] in
            guard let self else { return }
            // 会话线程一旦意外退出，就没有任何重连动作、车机那边也看不到“正在连接”。
            // 这里做监管：只要没被主动 stop，就重启会话。
            for round in 1...5 {
                if self.isStopped() { return }
                if round > 1 { self.log("⚠️ EasyConn 会话重启第 \(round) 次") }
                self.lock.lock(); self.sessionRunning = true; self.lock.unlock()
                self.runSession(host: host, width: width, height: height, fps: fps)
                self.lock.lock(); self.sessionRunning = false; self.lock.unlock()
                if self.isStopped() { return }
                self.log("⚠️ EasyConn 会话线程退出（未被主动停止），1.5 秒后重启")
                Thread.sleep(forTimeInterval: 1.5)
            }
        }
        thread.name = "panda-easyconn"
        thread.qualityOfService = .userInitiated
        sessionThread = thread
        thread.start()
    }

    func append(_ data: Data, codec: VideoCodec, keyframe: Bool) {
        lock.lock(); let running = !stopped; lock.unlock()
        guard running, codec == .h264 else { return }
        var note: String?
        var needKey = false
        var direct = false
        lock.lock()
        if let size = Self.spsDimensions(in: data), streamSize.map({ $0 != size }) ?? true {
            streamSize = size
            note = size == (mediaWidth, mediaHeight)
                ? "[panda] 码流与车机尺寸一致 → 直传（不转码）"
                : "[panda] CarPlay 码流 \(size.0)×\(size.1) ≠ 车机 \(mediaWidth)×\(mediaHeight)，继续转码"
        }
        if let size = streamSize, size == (mediaWidth, mediaHeight) {
            direct = true
            if videoHandle < 0 {
                // 10920 还没连进来：攒帧只会积压，直接丢，连上以后从下一个关键帧开始送。
                droppedFrames += 1
            } else if resyncPending {
                // 参考链已经断了，先只收关键帧，中间的 P 帧送过去只会花屏。
                if keyframe {
                    resyncPending = false
                    parameterHeader = Self.parameterSetHeader(in: data)
                    rawQueue.append(data)
                    rawArrivals.append(ProcessInfo.processInfo.systemUptime)
                    rawKeys.append(true)
                    directFrames += 1
                }
            } else {
                if keyframe { parameterHeader = Self.parameterSetHeader(in: data) }
                rawQueue.append(data)
                rawArrivals.append(ProcessInfo.processInfo.systemUptime)
                rawKeys.append(keyframe)
                directFrames += 1
                // 对齐 1.5 单槽最新帧：不堆 8 帧造成触控滞后，只在超 2 帧时丢最老帧，
                // 保留连续 GOP，不主动清空等 IDR。
                while rawQueue.count > 2 {
                    rawQueue.removeFirst()
                    if !rawArrivals.isEmpty { rawArrivals.removeFirst() }
                    if !rawKeys.isEmpty { rawKeys.removeFirst() }
                }
            }
        }
        lock.unlock()
        if let note { log(note) }
        if direct {
            if needKey { requestKeyframe("直传积压") }
            return
        }
        transcoder.append(data, keyframe: keyframe)
    }

    /// 关键帧请求限速：车机没连上时不要再刷屏索要关键帧。
    private func requestKeyframe(_ reason: String) {
        let time = ProcessInfo.processInfo.systemUptime
        lock.lock()
        let allowed = videoHandle >= 0 && time - lastKeyRequest > 1.5
        if allowed { lastKeyRequest = time }
        lock.unlock()
        guard allowed else { return }
        log("[panda] \(reason)：索要关键帧重新对齐")
        onKeyframeRequest?()
    }

    func stop() {
        lock.lock()
        stopped = true
        let handles = listeners
        listeners = []
        let open = [controlHandle, videoHandle].filter { $0 >= 0 }
        controlHandle = -1
        videoHandle = -1
        lock.unlock()
        for handle in handles + open { close(handle) }
        rawQueue.removeAll()
        rawArrivals.removeAll()
        rawKeys.removeAll()
        lastRaw = nil
        requestGaps.removeAll()
        frameAges.removeAll()
        lastRequestAt = 0
        lastRealSendAt = 0
        duplicateSkips = 0
        resyncPending = false
        identitySent = false
        carAddress = nil
        reverseFrames = 0
        transcoder.setActive(false)
    }

    func diagnostics() -> String {
        lock.lock(); defer { lock.unlock() }
        return transcoder.diagnostics()
            + " 送帧=\(pushes) 直传=\(directFrames) 丢帧=\(droppedFrames) 待同步=\(resyncPending ? 1 : 0)"
            + " 控制=\(controlRequests) 媒体=\(mediaRequests)"
    }

    // MARK: - 会话

    private func isStopped() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped
    }

    private func log(_ text: String) { onLog?(text) }

    private func state(_ text: String) { onState?(text) }

    private func runSession(host: String, width: Int, height: Int, fps: Int) {
        let identity: TailingIdentity
        do { identity = try TailingIdentity.load() } catch {
            log("⚠️ 熊猫车机：身份载入失败"); state("身份载入失败"); return
        }

        // 239 实测：12922 被旧实例/上一不发包残留占着，一次 bind 失败就退出，整轮全废。
        // 改成最多重试 10 秒，每秒报一次进度，拿不到再退出。
        var local: [(UInt16, Int32)] = []
        var attempt = 0
        while true {
            attempt += 1
            local = []
            for port in [UInt16(10922), UInt16(10921), UInt16(10920)] {
                if let handle = makeListener(port) { local.append((port, handle)) }
            }
            if local.count == 3 { break }
            for (_, handle) in local { close(handle) }
            if attempt >= 10 || isStopped() {
                log("熊猫车机：10922/10921/10920 抢不到（还差 \(3 - local.count) 个），旧版 App 可能还在后台占着端口，请完全退出 App 再进")
                state("端口被占用")
                return
            }
            if attempt == 1 { log("  端口还没全占上（拿到 \(local.count)/3），1 秒后重试") }
            Thread.sleep(forTimeInterval: 1.0)
        }
        lock.lock()
        let bail = stopped
        if !bail { listeners = local.map { $0.1 } }
        lock.unlock()
        if bail { for (_, handle) in local { close(handle) }; return }
        log("熊猫车机：监听 10922/10921/10920，本机 IP = \(PandaEasyConn.localIPv4Addresses().joined(separator: " / "))")

        // find：车机在 10930 上，回 "true" 表示认了这台手机
        let phoneBody = "{\"phoneType\":\"Android\",\"packageName\":\"net.easyconn.carman.neutral\"}"
        var carHost: String?
        for attempt in 1...200 {
            if isStopped() { break }
            let list = candidates(host: host)
            if attempt == 1 { log("  熊猫车机：开始 find，候选 \(list.joined(separator: " / "))") }
            for candidate in list {
                if isStopped() { break }
                let t0 = Date()
                let reply = dialOnce(host: candidate, port: 10930, cmd: 0x70000010,
                                     body: Array(phoneBody.utf8), wait: 0.8)
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                if attempt <= 3 || attempt % 10 == 0 {
                    log("  find#\(attempt) \(candidate):10930 \(ms)ms 回=\"\(reply.prefix(30))\"")
                }
                if reply.contains("true") { carHost = candidate; break }
            }
            if carHost != nil { break }
            if attempt <= 3 || attempt % 10 == 0 {
                log("  熊猫车机：第 \(attempt) 次 find 无应答（车机端还没进互联模式？）")
            }
            Thread.sleep(forTimeInterval: 1.5)
        }
        guard let car = carHost else {
            log("⚠️ 熊猫车机：find 无应答（确认已连上车机热点 GEELY_…）")
            state("未发现车机")
            teardown()
            return
        }
        log("★ 熊猫车机：find 成功，车机 = \(car)")
        carAddress = car
        state("车机已应答，等待回连")

        var lastFindAt = ProcessInfo.processInfo.systemUptime
        while !isStopped() {
            // 车机一旦拆掉整段会话就不会自己回来，必须我们再 find 一次把它唤醒。
            let now = ProcessInfo.processInfo.systemUptime
            lock.lock(); let ctrl = controlHandle; lock.unlock()
            if ctrl < 0, now - lastFindAt > 10 {
                lastFindAt = now
                let reply = dialOnce(host: car, port: 10930, cmd: 0x70000010,
                                     body: Array(phoneBody.utf8), wait: 0.8)
                if reply.contains("true") { log("  ↻ 重新 find 唤醒车机（\(car)）") }
            }
            var fds = local.map { pollfd(fd: $0.1, events: Int16(POLLIN), revents: 0) }
            let ready = fds.withUnsafeMutableBufferPointer { buffer -> Int32 in
                poll(buffer.baseAddress, nfds_t(buffer.count), 300)
            }
            guard ready > 0 else { continue }
            let snapshot = fds
            for (offset, entry) in local.enumerated() {
                guard (snapshot[offset].revents & Int16(POLLIN)) != 0 else { continue }
                var peer = sockaddr_in()
                var length = socklen_t(MemoryLayout<sockaddr_in>.size)
                let handle = withUnsafeMutablePointer(to: &peer) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(entry.1, $0, &length) }
                }
                guard handle >= 0 else { continue }
                _ = fcntl(handle, F_SETFL, fcntl(handle, F_GETFL, 0) | O_NONBLOCK)
                fcntl(handle, F_SETNOSIGPIPE, 1)
                let value = handle
                let port = entry.0
                if port == 10922 {
                    lock.lock(); controlHandle = value; lock.unlock()
                    log("★ 熊猫车机：控制口 10922 连入")
                    state("控制通道已连接")
                    startHeartbeat(handle: value)
                    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                        self?.serveControl(value, identity: identity)
                        close(value)
                    }
                } else if port == 10921 {
                    lock.lock(); mediaRequests += 1; mediaGot = false; let mp = mediaProbe; lock.unlock()
                    log("★ 熊猫车机：媒体口 10921 连入（mediaProbe \(mp)）")
                    // 231 实测：车机连上 10921 后 250ms 内就 FIN，等 0.25 秒再报价根本来不及。
                    // 所以在 accept 的同一刻就把画面参数报出去（PandaPlay+ 的 configure(width:height:...)）。
                    if mp >= 1 {
                        var payload = Data()
                        switch mp {
                        case 1:
                            payload.appendLE(UInt32(2)); payload.appendLE(UInt16(1024)); payload.appendLE(UInt16(496))
                            payload.append(0)
                        case 2:
                            payload = (try? TailingProtocol.json(["width": 1024, "height": 496,
                                                                  "fps": 30, "codec": 2])) ?? Data()
                        default:
                            payload = Data()
                        }
                        if mp < 3 {
                            writeAux(value, 16, 0, payload)
                            log("  → 报画面参数 cmd16（mediaProbe \(mp)，\(payload.count) 字节，立即）")
                        } else {
                            writeAux(value, 112, 0, Data())
                            log("  → 直接发开流 112（mediaProbe \(mp)，空体，立即）")
                        }
                    }
                    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                        self?.serveMedia(value)
                        close(value)
                    }
                } else {
                    lock.lock()
                    videoHandle = value
                    // 车机刚连上，CarPlay 已经在跑了：从下一个关键帧开始送，别接手半截参考链。
                    resyncPending = true
                    rawQueue.removeAll()
                    rawKeys.removeAll()
                    lastRaw = nil
                    lock.unlock()
                    log("★ 熊猫车机：视频口 10920 连入")
                    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.2) { [weak self] in
                        self?.requestKeyframe("车机视频口刚连入")
                    }
                    state("画面通道已连接")
                    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                        self?.serveVideo(value)
                        close(value)
                    }
                }
            }
        }
        teardown()
    }

    private func teardown() {
        lock.lock()
        let handles = listeners
        listeners = []
        controlHandle = -1
        videoHandle = -1
        lock.unlock()
        for handle in handles { close(handle) }
    }

    private func candidates(host: String) -> [String] {
        var list: [String] = []
        let trimmed = host.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty { list.append(trimmed) }
        for address in PandaEasyConn.localIPv4Addresses() {
            let parts = address.split(separator: ".")
            if parts.count == 4 {
                let gateway = "\(parts[0]).\(parts[1]).\(parts[2]).1"
                if !list.contains(gateway) { list.append(gateway) }
            }
        }
        if !list.contains("192.168.0.1") { list.append("192.168.0.1") }
        return list
    }

    // MARK: - 心跳

    private func startHeartbeat(handle: Int32) {
        let thread = Thread { [weak self] in
            guard let self else { return }
            // 身份没交换完就发心跳，车机会判协议错误直接断开：等身份发出去再开始。
            var waited = 0.0
            while !self.isStopped(), self.controlHandleOpen(handle) {
                self.lock.lock()
                let sent = self.identitySent
                let at = self.identitySentAt
                let frames = self.framesSinceIdentity
                self.lock.unlock()
                // 225 实测：身份发出后立刻发心跳会被车机当越位帧踢线；
                // 但车机静默 1.5 秒就自己 FIN，所以固定 0.6 秒开始，既不当越位也不超时。
                if sent, frames >= 1, ProcessInfo.processInfo.systemUptime - at >= 0.6 { break }
                Thread.sleep(forTimeInterval: 0.2)
                waited += 0.2
                if waited > 10 { return }
            }
            while !self.isStopped(), self.controlHandleOpen(handle) {
                self.writeControl(handle, 0x70000000, 0, Data())
                Thread.sleep(forTimeInterval: 1)
            }
        }
        thread.name = "panda-heartbeat"
        thread.qualityOfService = .utility
        thread.start()
    }

    private func controlHandleOpen(_ handle: Int32) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return controlHandle == handle
    }

    // MARK: - 控制面

    private func serveControl(_ handle: Int32, identity: TailingIdentity) {
        var index = 0
        var reverseStarted = false
        var displayAcks = 0
        var streamAnnounced = false
        while !isStopped() {
            guard let head = readExactly(handle, 16, 40, true) else {
                log(isStopped() ? "熊猫车机：控制通道关闭（本轮已停止）" : "熊猫车机：控制通道关闭（车机侧断开或半截帧）")
                break
            }
            let cmd = head.uint32LE(0), length = Int(head.uint32LE(4)), identifier = head.uint32LE(12)
            guard (16...65536).contains(length) else {
                log("  控制帧长度异常 cmd=0x\(String(format: "%08X", cmd)) len=\(length)，断开")
                break
            }
            var body = Data()
            if length > 16 {
                guard let payload = readExactly(handle, length - 16, 8, true) else {
                    log("  ← 帧体没读全 cmd=0x\(String(format: "%08X", cmd)) 需 \(length - 16) 字节")
                    break
                }
                body = payload
            }
            index += 1
            lock.lock()
            controlRequests += 1
            var acceptedVariant = -1
            if identitySent {
                framesSinceIdentity += 1
                if !variantAccepted { variantAccepted = true; acceptedVariant = identityVariant }
            }
            lock.unlock()
            if acceptedVariant >= 0 { log("  ✅ 身份被车机接受（v\(acceptedVariant)），以后固定用它") }
            if (cmd & 0xFFFF0000) == 0x00010000, cmd != 0x00010000, cmd != 0x00010010, cmd != 0x00010690 {
                // 车机在我方某个回包之后又往前走了一步（SN / 蓝牙 / 0x10610 之类），说明这条回包是对的。
                lock.lock()
                var probeFixed = -1
                var wasSent = false
                if identitySent, !probeAccepted { probeAccepted = true; probeFixed = probe; wasSent = true }
                lock.unlock()
                if wasSent { log("  ✅ 车机继续发 0x\(String(format: "%08X", cmd))，probe \(probeFixed) 被接受") }
            }
            if cmd != 0x70000000 {
                let preview = String(decoding: body, as: UTF8.self).replacingOccurrences(of: "\n", with: "")
                log("  控制帧\(index) 0x\(String(format: "%08X", cmd)) | \(preview.prefix(80))")
            }
            // 0x70xxxxxx 是车机的高频回执：一律不回包（回包会触发风暴，把链路饿死）
            if (cmd & 0xFF000000) == 0x70000000 { continue }
            lock.lock(); reverseFrames += 1; lock.unlock()
            switch cmd {
            case 0x00010000:
                // 238 实测：不回这帧，车机 1–2 秒就 FIN 重连，永远到不了身份帧——必须回。
                // 241/242 实测：这帧带 67 字节 {"phoneType":"Android","packageName":...} 之后，
                // 车机收到身份就不认，每条连接在第二步直接 FIN。240 的空体回包才是它认的形态。
                writeControl(handle, 0x00010001, identifier, Data())
                log("  → 0x00010001 已回空（240 形态）")
            case 0x00010010:
                let object = (try? TailingProtocol.object(body)) ?? [:]
                let huid = (object["HUID"] ?? object["huid"]).map { "\($0)" } ?? ""
                let started = Date()
                guard !huid.isEmpty, let signature = try? identity.sign(huid),
                      let key = try? identity.publicKey() else {
                    writeControl(handle, cmd + 1, identifier, Data())
                    log("  → 0x00010011 身份回空（签名/公钥失败）")
                    continue
                }
                // 244：静态分析了 PandaPlay+ 1.3 的身份模板（二进制里的 JSON 分片）：
                // pxcVersion 1.0.2 / versionCode **1** / supportFunction **0** / appVersionFingerPrint **""**。
                // 它是在这台车机上真能跑的那个 App，supportFunction 是 0 而不是我们猜的 128。
                // 先按 PandaPlay+ 形态发一次；若车机仍不发 SN，下一轮连接回落到 236 形态，两条都试。
                let variant = PandaEasyConn.nextIdentityVariant()
                let payload = PandaEasyConn.identityPayload(variant: variant, identity: identity,
                                                           pubkey: key.base64EncodedString(),
                                                           signature: signature.base64EncodedString())
                // 身份包 identifier 回 0 也是车机的一种期望（198 环境里未曾验证）：交给变体梯子试。
                let replyIdentifier = variant == 3 ? UInt32(0) : identifier
                writeControl(handle, cmd + 1, replyIdentifier, payload)
                lock.lock()
                identitySent = true
                identitySentAt = ProcessInfo.processInfo.systemUptime
                framesSinceIdentity = 0
                lock.unlock()
                let ms = Int(Date().timeIntervalSince(started) * 1000)
                log("  → 0x00010011 身份已发 v\(variant) id=\(replyIdentifier) len=\(payload.count)（v4=PandaPlay+ 形态 sf=0 code=1，v0=236 形态 sf=128 code=198） sign=\(ms)ms")
                if variant == 0, payload.count < 1220 { log("  ⚠️ 身份包 \(payload.count) 字节，比 235 应有的 ~1230 短，说明装的可能不是本包") }
                // 245 实测：这里提前广播 0x20430/0x20590 → 车机收到身份立刻 FIN，每条连接死在第 2 帧。
                // 负结论：广播不能抢跑，必须等车机自己把显示模式谈完。已回滚。
            case 0x00010690:
                // 车机问完 usbSpeed / wifiSpeed 就不再说话等回应，1.5 秒无人应答即 FIN。
                writeControl(handle, 0x00010691, identifier, Data())
                log("  → 0x00010691 已回空")
            case 0x00020000:
                // 227 实测：回空后车机仍能连到 10921 才拆，说明这帧的空回包是能过的；
                // 229/230 的 probe 轮换把状态带偏（多连接反复断导致误升级），这里固定回空。
                // 231/232 实测：回空后车机只回心跳、12 秒探一次 10921 就整段拆除——「接管屏幕」
                // 的那组反向通知一直没发过。198 原始链路在 0x20000 之后立刻发 0x204C0/0x20020/
                // 0x20030/0x20050/0x205A0，这里照抄。
                writeControl(handle, 0x00020001, identifier, Data())
                log("  → 0x00020001 已回空")
                if !reverseStarted {
                    reverseStarted = true
                    sendReverseStart(handle)
                }
            case 0x000103E0, 0x000103e0:
                writeControl(handle, cmd + 1, identifier, Data())
                let sn = ((try? TailingProtocol.object(body))?["sn"]).map { "\($0)" } ?? ""
                if let payload = try? TailingProtocol.json(["isOk": true, "errCode": 0, "errMsg": "",
                                                            "id": sn, "client_set": "easy_conn"]) {
                    writeControl(handle, 0x000201C0, identifier, payload)
                    log("  SN \(sn) 已通过")
                }
            case 0x00010020:
                // 198 帧序里 SN 之后紧接着就是它（音频/语音能力通知），回空确认。
                writeControl(handle, 0x00010021, identifier, Data())
                log("  → 0x00010021 已回空")
            case 0x00010040:
                writeControl(handle, 0x00010041, identifier, (try? TailingProtocol.json(["supportFunction": 0])) ?? Data())
                log("  → 0x00010041 已回 supportFunction=0")
            case 0x00010450:
                let ms = Int64(Date().timeIntervalSince1970 * 1000)
                let payload = (try? TailingProtocol.json(["time": ms, "currentTime": ms,
                                                          "currentTimeZone": TimeZone.current.identifier])) ?? Data()
                writeControl(handle, 0x00010451, identifier, payload)
                log("  → 0x00010451 已回本机时间")
            case 0x000103F0:
                // 车机要求切到镜像界面：只回一个 0x000103F1 空体，其余一律不主动回包。
                writeControl(handle, 0x000103F1, identifier, Data())
                log("  → 0x000103F1 已回（mirror state=1）")
            case 0x00020021, 0x00020031, 0x00020051:
                // 246：车机把显示模式谈完了（三条应答齐）。198 是在这之后再宣告接管屏幕 + 开流的，
                // 但它在 SN 之后；我们 SN 从不来，所以只把「宣告」挪到车机确认显示模式这一格。
                displayAcks += 1
                log("  ✓ 车机确认显示模式 0x\(String(format: "%08X", cmd))（第 \(displayAcks) 条）")
                // 246 实测：这两条一广播，车机连回三个 0x80000010（不支持）——它根本不认 0x20430/0x20590。
                // 已删。改为在同一时刻做命令扫描，把车机「认哪些命令」摸清楚。
            case 0x80000010:
                log("  ⚠️ 车机回 0x80000010：刚发的某条反向通知它不认")
            default:
                // 亿连控制面里绝大多数是单向通知，多回一条就会被车机当成协议错误直接断连。
                if !body.isEmpty, !body.starts(with: Data("{".utf8)) {
                    log("  ? 控制帧 0x\(String(format: "%08X", cmd)) body(\(body.count)) = \(hex(body))")
                }
                absorbTouch(body)
            }
        }
        lock.lock()
        let diedAfterIdentity = identitySent && framesSinceIdentity < 3
        if controlHandle == handle { controlHandle = -1 }
        lock.unlock()
        if diedAfterIdentity { log("  ⚠️ 这条控制连接只走到第 \(index) 帧就断（车机侧开的多路连接常态）") }
    }

    // MARK: - 身份载荷变体

    /// 车机对 0x00010011 的字段/类型有强校验，逐轮试不同组合，谁活下来就用谁。
    /// 244：v4 = PandaPlay+ 1.3 二进制里的真实形态，v0 = 236 形态，轮流试。
    private static let variantLock = NSLock()
    private static var variantCursor = 0
    static func nextIdentityVariant() -> Int {
        variantLock.lock(); defer { variantLock.unlock() }
        let v = (variantCursor % 2 == 0) ? 4 : 0
        variantCursor += 1
        return v
    }

    /// 车机会拿这个 bluetoothName 去连手机的蓝牙；写死假名字会让它连不上，
    /// 甚至顺手把已经连好的那台顶掉。iOS 的蓝牙名就是设备名，直接用。
    static func phoneBluetoothName() -> String {
        #if canImport(UIKit)
        let name = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "iPhone" : name
        #else
        return "iPhone"
        #endif
    }

    static func identityPayload(variant: Int, identity: TailingIdentity,
                               pubkey: String, signature: String) -> Data {
        let base: [String: Any] = [
            "phoneUUID": identity.phoneID, "phoneBrand": "Apple", "phoneModel": "iPhone",
            "phoneOsVersion": "17.6", "phoneOs": "iOS",
            // 241 实测：这里也写成 net.easyconn.carman.neutral（身份 1234 字节）→ 车机看完身份立刻 FIN。
            // 说明它对 package 有自己的校验，写自家 bundle id（1236 字节那版）才是被接受的。
            "package": Bundle.main.bundleIdentifier ?? "com.hanlinzhou.guodutongxunPanda",
            "versionCode": "198", "supportFunction": 128, "appVersionFingerPrint": "carwithin",
            "mirrorRequestReconnect": true,
            "token": 0, "pubkey": pubkey, "encryptedHUID": signature,
            "bluetoothName": phoneBluetoothName(), "supportH264IFrame": true,
            "supportScreenMirroring": true, "supportScreenTouch": true
        ]
        var dict = base
        switch variant {
        case 4:
            // PandaPlay+ 1.3 身份（二进制 cstring 顺序还原）：
            // {"pxcVersion":"1.0.2","phoneUUID":…,"phoneBrand":…,"phoneModel":…,"phoneOsVersion":…,
            //  "phoneOs":…,"package":…,"versionCode":1,"supportH264IFrame":true,
            //  "supportFunction":0,"appVersionFingerPrint":"","pubkey":…,"encryptedHUID":…,"bluetoothName":…}
            dict = [
                "pxcVersion": "1.0.2",
                "phoneUUID": identity.phoneID, "phoneBrand": "Apple", "phoneModel": "iPhone",
                "phoneOsVersion": "17.6", "phoneOs": "iOS",
                "package": Bundle.main.bundleIdentifier ?? "com.hanlinzhou.guodutongxunPanda",
                "versionCode": 1, "supportH264IFrame": true,
                "supportFunction": 0, "appVersionFingerPrint": "",
                "pubkey": pubkey, "encryptedHUID": signature,
                "bluetoothName": phoneBluetoothName()
            ]
        case 1:
            break  // 只留 198 里出现过的键
        case 2:
            dict["token"] = "0"; dict["versionCode"] = 198
        case 3:
            dict["transportType"] = 2; dict["mirrorMode"] = 1; dict["pxcVersion"] = "1.0.2"
        default:
            dict["pxcVersion"] = "1.0.2"; dict["transportType"] = 2; dict["mirrorMode"] = 1
        }
        return (try? TailingProtocol.json(dict)) ?? Data()
    }

    // MARK: - 触摸

    private func hex(_ data: Data, limit: Int = 40) -> String {
        let bytes = [UInt8](data.prefix(limit))
        return bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
    }

    /// 车机触摸：坐标以协商尺寸为基准，回传给 CarPlay 前按 displaySize 归一化。
    private func absorbTouch(_ body: Data) {
        guard let object = try? TailingProtocol.object(body), body.count >= 8 else { return }
        func number(_ keys: [String]) -> Double? {
            for key in keys {
                if let value = object[key] {
                    if let double = value as? Double { return double }
                    if let int = value as? Int { return Double(int) }
                    if let text = value as? String, let double = Double(text) { return double }
                }
            }
            return nil
        }
        guard let x = number(["x", "X", "touchX", "px"]), let y = number(["y", "Y", "touchY", "py"]) else { return }
        let down = number(["down", "state", "action", "type"]).map { $0 > 0 } ?? true
        lock.lock()
        let w = Double(mediaWidth), h = Double(mediaHeight)
        let count = touchLogs; touchLogs += 1
        lock.unlock()
        guard w > 0, h > 0, x >= 0, y >= 0, x <= w, y <= h else { return }
        if count < 5 || count % 40 == 0 {
            log("  🖐 车机触摸 \(Int(x)),\(Int(y)) down=\(down)")
        }
        onCarTouch?(x, y, down)
    }

    // MARK: - 媒体面

    private func serveMedia(_ handle: Int32) {
        while !isStopped() {
            guard let head = readExactly(handle, 8, 40, true) else {
                lock.lock()
                let got = mediaGot
                var np = mediaProbe
                if !got, mediaProbe < 3 { mediaProbe += 1; np = mediaProbe }
                lock.unlock()
                log("熊猫车机：媒体通道关闭\(got ? "" : "（车机未发任何帧，下一轮 mediaProbe \(np)）")")
                break
            }
            lock.lock(); mediaGot = true; lock.unlock()
            let cmd = head.uint16LE(0), length = Int(head.uint16LE(2)), token = head.uint32LE(4)
            var body = Data()
            if length > 0 {
                guard let payload = readExactly(handle, length, 8) else { break }
                body = payload
            }
            switch cmd {
            case 16:
                guard body.count >= 12 else { break }
                let width = Int(body.uint16LE(0)), height = Int(body.uint16LE(2))
                let fps = Int(body.uint32LE(4)), codec = Int(body.uint32LE(8))
                // 协商尺寸、编码尺寸、标注尺寸统一 1024×496（496 = 31×16，天然对齐宏块，
                // 无需 500→512 补齐，也不留补边带），与 1.5 完全一致。
                let mediaW = 1024
                let mediaH = 496
                var payload = Data()
                payload.appendLE(UInt32(codec == 0 ? 2 : codec))
                payload.appendLE(UInt16(mediaW))
                payload.appendLE(UInt16(mediaH))
                payload.append(body.count >= 30 ? body[body.startIndex + 29] : 0)
                writeAux(handle, 17, token, payload)
                transcoder.setSize(width: mediaW, height: mediaH)
                lock.lock()
                mediaWidth = mediaW
                mediaHeight = mediaH
                rawQueue.removeAll()
                rawKeys.removeAll()
                lastRaw = nil
                lock.unlock()
                onMediaSize?(mediaW, mediaH)
                log("  ★ 车机要求 \(width)×\(height)@\(fps) 编码器=\(codec) → 统一回 17（\(mediaW)×\(mediaH)）")
            case 48:
                var payload = Data(); payload.appendLE(UInt32(3)); payload.appendLE(UInt32(1))
                writeAux(handle, 49, token, payload)
            case 64:
                writeAux(handle, 65, token, Data())
            case 96:
                if let payload = try? TailingProtocol.json(["state": 0]) { writeAux(handle, 97, token, payload) }
            case 112:
                writeAux(handle, 113, token, Data())
                log("  开流 112 → 113")
                // 198 实测：开流之后手机广播 0x00020430 / 0x00020590，车机才去连 10920。
                // 198 原始链路在这里广播的是 0x20430（空体）+ 0x20590（{"control":1}），
                // 紧接着车机就连上了 10920。两条都发。
                broadcastControl(0x00020430, Data())
                broadcastControl(0x00020590, (try? TailingProtocol.json(["control": 1])) ?? Data())
                log("  → 0x00020430 / 0x00020590 已广播（接管屏幕）")
            case 114:
                writeAux(handle, 115, token, Data())
                pushFrame()
            case 32:
                // ECP 控制帧（PandaPlay+ 里由 CaptureConfig / TouchMapper 消费）：先原样记录，触摸事件顺手解析。
                writeAux(handle, 33, token, Data())
                log("  ECP 32 body(\(body.count)) = \(hex(body))")
                absorbTouch(body)
            default:
                log("  媒体 aux \(cmd)（\(length) 字节）= \(hex(body))")
                absorbTouch(body)
            }
        }
    }

    private func serveVideo(_ handle: Int32) {
        while !isStopped() {
            guard let head = readExactly(handle, 8, 40, true) else { log("熊猫车机：视频通道关闭"); break }
            let cmd = head.uint16LE(0), length = Int(head.uint16LE(2)), token = head.uint32LE(4)
            var body = Data()
            if length > 0 {
                guard let payload = readExactly(handle, length, 8) else { break }
                body = payload
            }
            if cmd == 114 {
                pushFrame()
            } else {
                log("  视频口 aux cmd=\(cmd) len=\(length) = \(hex(body))")
                writeAux(handle, cmd + 1, token, Data())
            }
        }
        lock.lock(); if videoHandle == handle { videoHandle = -1 }; lock.unlock()
    }

    // MARK: - 送帧

    @discardableResult
    private func pushFrame() -> Bool {
        if let frameGate, !frameGate() { return false }
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        if lastRequestAt > 0 { requestGaps.append(now - lastRequestAt) }
        lastRequestAt = now
        let handle = videoHandle
        var direct: Data?
        var age: Double?
        let sized = streamSize.map { $0 == (mediaWidth, mediaHeight) } ?? false
        if !rawQueue.isEmpty {
            var data = rawQueue.removeFirst()
            let key = rawKeys.removeFirst()
            if !rawArrivals.isEmpty { age = now - rawArrivals.removeFirst() }
            if key, !Self.containsParameterSet(data), !parameterHeader.isEmpty {
                data = parameterHeader + data
            }
            lastRaw = data
            direct = data
        } else if sized, let last = lastRaw {
            // 车机这次拉帧时还没有新帧。原来是把上一帧原样再发一遍，车机就得再解一次，
            // 解码队列因此比内容帧率多跑一倍。这里改成空答，隔太久才补一帧保活。
            if now - lastRealSendAt < Self.repeatKeepAlive {
                duplicateSkips += 1
                lock.unlock()
                return false
            }
            direct = last
        }
        lock.unlock()
        guard handle >= 0 else { return false }
        var frame: Data?
        if let direct {
            frame = direct
        } else {
            frame = transcoder.takeFrame()
            if frame == nil { lock.lock(); frame = lastFrame; lock.unlock() }
        }
        guard let data = frame, data.count > 4 else { return false }
        lock.lock()
        lastFrame = data; pushes += 1; let count = pushes
        lastRealSendAt = now
        if let age { frameAges.append(age) }
        let gap = Self.millis(Self.median(requestGaps))
        let ageText = Self.millis(Self.median(frameAges))
        let skips = duplicateSkips
        if requestGaps.count > 120 { requestGaps.removeFirst(requestGaps.count - 120) }
        if frameAges.count > 120 { frameAges.removeFirst(frameAges.count - 120) }
        lock.unlock()
        var payload = Data()
        payload.appendLE(UInt32(data.count))
        payload.append(data)
        // 发送不占用读请求的线程：网络抖动时只丢旧帧，不把整条链路堵死。
        if count <= 3 || count % 60 == 0 {
            log("  ★ 第 \(count) 帧 \(data.count) 字节 已送 · 车机拉帧间隔中位 \(gap)ms · 帧在队列里等了 \(ageText)ms · 已空答重复 \(skips) 次")
        }
        enqueueSend(payload, bytes: data.count, count: count, handle: handle)
        return true
    }

    private static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
    }

    private static func millis(_ seconds: Double) -> Int {
        Int((seconds * 1000).rounded())
    }

    private func enqueueSend(_ payload: Data, bytes: Int, count: Int, handle: Int32) {
        lock.lock()
        if sending {
            // 上一帧还没发完：直接替换成最新帧，绝不在发送队列里堆积。
            pendingSend = payload; pendingBytes = bytes; pendingCount = count
            lock.unlock()
            return
        }
        sending = true
        pendingSend = payload; pendingBytes = bytes; pendingCount = count
        lock.unlock()
        sendQueue.async { [weak self] in self?.drainSend(handle: handle) }
    }

    private func drainSend(handle: Int32) {
        while true {
            lock.lock()
            guard let payload = pendingSend else { sending = false; lock.unlock(); return }
            let bytes = pendingBytes, count = pendingCount
            pendingSend = nil
            lock.unlock()
            let result = payload.withUnsafeBytes { pointer -> Int in
                guard let base = pointer.baseAddress else { return -1 }
                return send(handle, base, payload.count, 0)
            }
            if count <= 3 || count % 60 == 0 {
                log("  ★ 第 \(count) 帧 \(bytes) 字节 → 10920（send=\(result)）")
            }
        }
    }

    // MARK: - 底层

    private func sendReverseStart(_ handle: Int32) {
        let display2: [String: Any] = ["displayRotation": 0, "width": 496, "height": 1024,
                                       "enableAccessibility": false, "enableAOAHid": false, "mode": 2]
        let display1: [String: Any] = ["displayRotation": 0, "width": 1024, "height": 496,
                                       "enableAccessibility": false, "enableAOAHid": false, "mode": 1]
        // 236 只发了车机真应答的三条，SN 仍不来；239 回到 198 原始实现的完整五条 + identifier 1..5，
        // 连被 0x80000010 拒掉的那两条也一起发（拒归拒，不能少发）。
        writeControl(handle, 0x000204C0, 1, (try? TailingProtocol.json(["state": 0, "msg": ""])) ?? Data())
        writeControl(handle, 0x00020020, 2, (try? TailingProtocol.json(display2)) ?? Data())
        writeControl(handle, 0x00020030, 3, (try? TailingProtocol.json(display1)) ?? Data())
        writeControl(handle, 0x00020050, 4, Data())
        writeControl(handle, 0x000205A0, 5, (try? TailingProtocol.json(["isMaskVisible": false])) ?? Data())
        log("  → 反向开局 0x204C0/0x20020/0x20030/0x20050/0x205A0 已发（198 完整五条）")
    }

    private func broadcastControl(_ cmd: UInt32, _ body: Data) {
        lock.lock(); let target = controlHandle; lock.unlock()
        if target >= 0 { writeControl(target, cmd, 0, body) }
    }

    private func writeControl(_ handle: Int32, _ cmd: UInt32, _ identifier: UInt32, _ body: Data) {
        guard let bytes = try? TailingProtocol.control(cmd, identifier: identifier, payload: body) else { return }
        _ = bytes.withUnsafeBytes { pointer -> Int in
            guard let base = pointer.baseAddress else { return -1 }
            return send(handle, base, bytes.count, 0)
        }
    }

    private func writeAux(_ handle: Int32, _ cmd: UInt16, _ token: UInt32, _ body: Data) {
        guard let bytes = try? TailingProtocol.auxiliary(cmd, token: token, payload: body) else { return }
        _ = bytes.withUnsafeBytes { pointer -> Int in
            guard let base = pointer.baseAddress else { return -1 }
            return send(handle, base, bytes.count, 0)
        }
    }

    static func localIPv4Addresses() -> [String] {
        var addresses: [String] = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return addresses }
        defer { freeifaddrs(head) }
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = pointer {
            defer { pointer = entry.pointee.ifa_next }
            guard let address = entry.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(address, socklen_t(MemoryLayout<sockaddr_in>.size), &host, socklen_t(host.count),
                                     nil, 0, NI_NUMERICHOST)
            if result == 0 {
                let text = String(cString: host)
                if !text.isEmpty, text != "127.0.0.1", !addresses.contains(text) { addresses.append(text) }
            }
        }
        return addresses
    }

    private func makeListener(_ port: UInt16) -> Int32? {
        let handle = socket(AF_INET, SOCK_STREAM, 0)
        guard handle >= 0 else { return nil }
        var yes: Int32 = 1
        setsockopt(handle, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        address.sin_addr = in_addr(s_addr: 0)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(handle, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(handle, 16) == 0 else { close(handle); return nil }
        _ = fcntl(handle, F_SETFL, fcntl(handle, F_GETFL, 0) | O_NONBLOCK)
        return handle
    }

    /// 读满 count 字节：对端关闭（recv 返回 0）才算断开；暂时没数据就按 timeout 毫秒轮询继续等，
    /// 不能把「车机暂时不发」当成断线（一断就重连，整条握手永远走不完）。
    private func readExactly(_ handle: Int32, _ count: Int, _ timeout: Int32, _ trace: Bool = false) -> Data? {
        if count == 0 { return Data() }
        var data = Data()
        while data.count < count {
            if isStopped() { return nil }
            var chunk = [UInt8](repeating: 0, count: count - data.count)
            let got = recv(handle, &chunk, chunk.count, MSG_DONTWAIT)
            if got > 0 {
                data.append(contentsOf: chunk[0..<got])
                continue
            }
            if got == 0 { if trace { log("  ← 车机发了 FIN（本轮共收 \(data.count)/\(count) 字节）") }; return nil }
            var descriptor = pollfd(fd: handle, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, timeout)
            if ready < 0 { return nil }
            // 已经读到半截帧却等不到后续，才认为这一帧坏了
            if ready == 0, !data.isEmpty {
                if trace { log("  ← 半截帧 \(data.count)/\(count) = \(hex(data))") }
                return nil
            }
        }
        return data
    }

    /// 198 的行为：10921 的媒体协商不是车机连进来，而是手机先连车机 10921，
    /// 车机在**它接受的那条连接**上发 16（376 字节原始体）。车机连我们这个方向只探一下就 FIN。
    /// 12 秒拆除前的兜底：如果 6 秒内车机只回心跳、没往下走，把显示模式再补一遍。
    private func resendDisplayIfStalled() {
        lock.lock()
        let stalled = reverseFrames < 2
        lock.unlock()
        guard stalled, !isStopped() else { return }
        log("  车机 6 秒没往下走，补发显示模式 0x20020/0x20030/0x20050")
        lock.lock(); let target = controlHandle; lock.unlock()
        guard target >= 0 else { return }
        let display2: [String: Any] = ["displayRotation": 0, "width": 496, "height": 1024,
                                       "enableAccessibility": false, "enableAOAHid": false, "mode": 2]
        let display1: [String: Any] = ["displayRotation": 0, "width": 1024, "height": 496,
                                       "enableAccessibility": false, "enableAOAHid": false, "mode": 1]
        writeControl(target, 0x00020020, 2, (try? TailingProtocol.json(display2)) ?? Data())
        writeControl(target, 0x00020030, 3, (try? TailingProtocol.json(display1)) ?? Data())
        writeControl(target, 0x00020050, 4, Data())
    }

    private func dialMediaChannel() {
        guard !isStopped(), let host = carAddress else { return }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(10921).bigEndian
        address.sin_addr = in_addr(s_addr: host.withCString { inet_addr($0) })
        let handle = socket(AF_INET, SOCK_STREAM, 0)
        guard handle >= 0 else { return }
        let flags = fcntl(handle, F_GETFL, 0)
        _ = fcntl(handle, F_SETFL, flags | O_NONBLOCK)
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(handle, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        var reachable = connected == 0
        if !reachable, errno == EINPROGRESS {
            var descriptor = pollfd(fd: handle, events: Int16(POLLOUT), revents: 0)
            if poll(&descriptor, 1, 900) > 0 {
                var error: Int32 = 0
                var size = socklen_t(MemoryLayout<Int32>.size)
                _ = getsockopt(handle, SOL_SOCKET, SO_ERROR, &error, &size)
                reachable = error == 0
            }
        }
        _ = fcntl(handle, F_SETFL, flags)
        _ = fcntl(handle, F_SETNOSIGPIPE, 1)
        guard reachable else {
            close(handle)
            log("  主动连车机 10921 未成功（车机未在该端口监听）")
            return
        }
        log("★ 主动连上车机 10921，等车机发 16（PandaPlay 是手机先连这个方向）")
        let value = handle
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { close(value); return }
            self.serveMedia(value)
            close(value)
            self.log("  主动连的媒体连接关闭")
        }
    }

    private func dialOnce(host: String, port: UInt16, cmd: UInt32, body: [UInt8], wait: TimeInterval) -> String {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        address.sin_addr = in_addr(s_addr: host.withCString { inet_addr($0) })
        let handle = socket(AF_INET, SOCK_STREAM, 0)
        guard handle >= 0 else { return "" }
        defer { close(handle) }
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        _ = withUnsafePointer(to: &timeout) { pointer in
            setsockopt(handle, SOL_SOCKET, SO_RCVTIMEO, pointer, socklen_t(MemoryLayout<timeval>.size))
        }
        // 阻塞式 connect 在没有到车机路由时会卡 75 秒，整轮 find 就死在第一个候选上（226 就是这样哑掉的）。
        // 改非阻塞 connect + poll 0.9 秒：连不上立刻换下一个候选。
        let flags = fcntl(handle, F_GETFL, 0)
        _ = fcntl(handle, F_SETFL, flags | O_NONBLOCK)
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(handle, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        var reachable = connected == 0
        if !reachable, errno == EINPROGRESS {
            var descriptor = pollfd(fd: handle, events: Int16(POLLOUT), revents: 0)
            if poll(&descriptor, 1, 900) > 0 {
                var error: Int32 = 0
                var size = socklen_t(MemoryLayout<Int32>.size)
                _ = getsockopt(handle, SOL_SOCKET, SO_ERROR, &error, &size)
                reachable = error == 0
            }
        }
        _ = fcntl(handle, F_SETFL, flags)
        guard reachable, var payload = try? TailingProtocol.control(cmd, payload: Data(body)) else { return "" }
        payload.append(contentsOf: [])
        _ = payload.withUnsafeBytes { pointer -> Int in
            guard let base = pointer.baseAddress else { return -1 }
            return send(handle, base, payload.count, 0)
        }
        var answer = Data()
        let deadline = Date().addingTimeInterval(wait)
        while Date() < deadline {
            var buffer = [UInt8](repeating: 0, count: 4096)
            let got = recv(handle, &buffer, buffer.count, 0)
            if got <= 0 { break }
            answer.append(contentsOf: buffer[0..<got])
            if got < 4096 { break }
        }
        return String(decoding: answer, as: UTF8.self)
    }
}

// MARK: - 转码器

/// 车机按自己报的尺寸建解码器；CarPlay 原始码流的 SPS/分辨率对不上，直传只会黑屏。
/// 所以解回像素 → 按目标尺寸等比铺满 → VideoToolbox 重编 H.264 → 交给 EasyConn 逐帧送。
final class PandaTranscoder {
    private let queue = DispatchQueue(label: "guodutongxun.panda.transcode", qos: .userInitiated)
    private let lock = NSLock()
    private var outWidth = 1024
    private var outHeight = 500
    private var active = false
    private var parameters = VideoParameterSets(codec: .h264)
    private var waitingForIDR = true
    private var decoder: TailingH264Decoder?
    private var encoder: H264Encoder?
    private var latest: CVPixelBuffer?
    private var prepared: [Data] = []
    private var encoding = false
    private var encodeCount = 0
    private var keyframeCount = 0
    private var lastFailure = -Double.infinity
    private var encoderOutput: H264EncodedFrame?
    /// 最近一次“入包→编码完成”的耗时（毫秒），每 60 帧随日志打出来。
    private var pipelineMs: Double = 0
    // 用 GPU（Metal）做缩放：软件渲染每帧要十几到几十毫秒，直接反映成画面滞后。
    private let compositor = CIContext(options: [.cacheIntermediates: false, .highQualityDownsample: false])
    var onLog: ((String) -> Void)?
    var onKeyframeRequest: (() -> Void)?

    init(width: Int = 1024, height: Int = 496) {
        setSize(width: width, height: height)
    }

    func setSize(width: Int, height: Int) {
        let w = width % 2 == 0 ? width : width & ~1
        let h = height % 2 == 0 ? height : height & ~1
        guard w > 0, h > 0 else { return }
        lock.lock()
        let changed = (w != outWidth || h != outHeight)
        outWidth = w; outHeight = h
        if changed { encoder = nil; prepared.removeAll() }
        lock.unlock()
        if changed { onLog?("[panda] 转码目标尺寸 → \(w)×\(h)") }
    }

    func setActive(_ value: Bool) {
        lock.lock()
        active = value
        if !value { prepared.removeAll() }
        lock.unlock()
        queue.async { [weak self] in
            guard let self, !value else { return }
            self.decoder?.invalidate(); self.decoder = nil
            self.encoder?.invalidate(); self.encoder = nil
            self.latest = nil
            self.parameters = VideoParameterSets(codec: .h264)
            self.waitingForIDR = true
        }
    }

    func append(_ data: Data, keyframe: Bool) {
        lock.lock(); let armed = active; lock.unlock()
        guard armed else { return }
        queue.async { [weak self] in self?.decode(data, keyframe: keyframe) }
    }

    func takeFrame() -> Data? {
        lock.lock(); defer { lock.unlock() }
        guard !prepared.isEmpty else { return nil }
        // 低延迟：最多留 2 帧，滑动时丢旧的、不垫原来的 3 帧。
        if prepared.count > 2 { prepared.removeFirst(prepared.count - 2) }
        return prepared.removeFirst()
    }

    func diagnostics() -> String {
        lock.lock(); defer { lock.unlock() }
        return "转码=\(outWidth)×\(outHeight) 已编=\(encodeCount) 关键帧=\(keyframeCount) 待发=\(prepared.count)"
    }

    private var now: Double { ProcessInfo.processInfo.systemUptime }

    private func decode(_ data: Data, keyframe: Bool) {
        do {
            var picture: [Data] = []
            for unit in try AnnexB.units(in: data) {
                if VideoCodec.h264.parameterSet(unit) != nil {
                    if parameters.absorb(unit) { waitingForIDR = true }
                } else { picture.append(unit) }
            }
            if waitingForIDR {
                guard parameters.isComplete, keyframe, !picture.isEmpty else { return }
                guard now - lastFailure >= 0.4 else { return }
                decoder?.invalidate()
                decoder = try TailingH264Decoder(configuration: parameters.decoderConfigurationRecord(),
                    output: { [weak self] image in
                        guard let self else { return }
                        self.lock.lock(); self.latest = image; self.lock.unlock()
                        // 出图即入编码，不再在主链路上等 VT 异步帧，省掉约一帧延迟。
                        self.scheduleEncode()
                    }, failure: { [weak self] error in self?.logFailure("解码", error) })
                waitingForIDR = false
                onLog?("[panda] 转码解码器已按 CarPlay 参数集重建")
            }
            guard let decoder, !picture.isEmpty else { return }
            try decoder.decode(AnnexB.lengthPrefixed(picture),
                presentationTimeMicroseconds: Int64(now * 1_000_000), isKeyframe: keyframe)
            // 编码由输出回调触发；这里只兜底一次，避免回调被系统合并时丢帧。
            scheduleEncode()
        } catch {
            decoder?.invalidate(); decoder = nil
            waitingForIDR = true
            logFailure("解码", error)
            onKeyframeRequest?()
        }
    }

    private func scheduleEncode() {
        lock.lock()
        if encoding { lock.unlock(); return }
        encoding = true
        lock.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            defer { self.lock.lock(); self.encoding = false; self.lock.unlock() }
            self.lock.lock()
            guard self.active, let image = self.latest else { self.lock.unlock(); return }
            self.latest = nil
            let width = self.outWidth, height = self.outHeight
            self.lock.unlock()
            let started = self.now
            guard let frame = self.encode(image, width: width, height: height) else { return }
            self.lock.lock(); self.pipelineMs = (self.now - started) * 1000; self.lock.unlock()
            self.lock.lock()
            // 对齐 1.5 单槽最新帧：只留最新一帧，避免 6 帧积压把触控延迟拉到 70ms+。
            self.prepared = [frame.0]
            self.encodeCount += 1
            if frame.1 { self.keyframeCount += 1 }
            let count = self.encodeCount, keys = self.keyframeCount, queueDepth = self.prepared.count
            self.lock.unlock()
            if count <= 3 || count % 60 == 0 {
                self.lock.lock(); let cost = self.pipelineMs; self.lock.unlock()
                self.onLog?("[panda] 转码送出 #\(count) \(frame.0.count) 字节 关键帧=\(frame.1) 队列=\(queueDepth) 编码\(String(format: "%.1f", cost))ms 累计关键帧=\(keys)")
            }
        }
    }

    private func encode(_ image: CVPixelBuffer, width: Int, height: Int) -> (Data, Bool)? {
        do {
            lock.lock()
            var existing = encoder
            lock.unlock()
            if existing == nil {
                lock.lock(); let first = encodeCount == 0 && keyframeCount == 0; lock.unlock()
                _ = first
                let created = try H264Encoder(width: width, height: height, fps: 30, bitrate: 8_000_000) { [weak self] value in
                    guard let self, case .success(let frame) = value else { return }
                    self.lock.lock(); self.encoderOutput = frame; self.lock.unlock()
                }
                lock.lock(); encoder = created; lock.unlock()
                existing = created
            }
            guard let session = existing else { return nil }
            lock.lock(); let first = encodeCount == 0 && keyframeCount == 0; encoderOutput = nil; lock.unlock()
            try session.encode(fitted(image, width: width, height: height),
                               presentationTime: CMTime(seconds: now, preferredTimescale: 1_000_000),
                               forceKeyframe: first)
            session.complete()
            lock.lock(); let captured = encoderOutput; lock.unlock()
            guard let frame = captured else { return nil }
            return (frame.data, frame.isKeyframe)
        } catch H264EncoderError.frameDropped {
            return nil
        } catch {
            lock.lock(); encoder = nil; lock.unlock()
            logFailure("编码", error)
            return nil
        }
    }

    /// 等比放大到铺满目标尺寸，多余部分居中裁掉（不再留黑边）。
    private func fitted(_ image: CVPixelBuffer, width: Int, height: Int) -> CVPixelBuffer {
        if CVPixelBufferGetWidth(image) == width, CVPixelBufferGetHeight(image) == height { return image }
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                         [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        guard status == kCVReturnSuccess, let buffer else { return image }
        let source = CIImage(cvPixelBuffer: image)
        let scale = max(CGFloat(width) / source.extent.width, CGFloat(height) / source.extent.height)
        let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let positioned = scaled.transformed(by: CGAffineTransform(
            translationX: (CGFloat(width) - scaled.extent.width) / 2,
            y: (CGFloat(height) - scaled.extent.height) / 2))
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        compositor.render(positioned.cropped(to: bounds), to: buffer, bounds: bounds,
                          colorSpace: CGColorSpaceCreateDeviceRGB())
        return buffer
    }

    private func logFailure(_ stage: String, _ error: Error) {
        let time = now
        guard time - lastFailure > 4 else { lastFailure = time; return }
        lastFailure = time
        onLog?("[panda] 转码\(stage)失败：\(error.localizedDescription)")
    }
}

// MARK: - H.264 参数集解析（判断 CarPlay 码流尺寸是否已等于车机协商尺寸）

private struct PandaBitReader {
    let bytes: [UInt8]
    var pos = 0
    var overflow = false

    init(bytes: [UInt8]) { self.bytes = bytes }

    mutating func bit() -> Int {
        let index = pos >> 3
        guard index < bytes.count else {
            overflow = true
            pos += 1
            return 0
        }
        let value = Int((bytes[index] >> (7 - UInt8(pos & 7))) & 1)
        pos += 1
        return value
    }

    mutating func u(_ count: Int) -> Int {
        var value = 0
        for _ in 0..<max(0, count) { value = (value << 1) | bit() }
        return value
    }

    mutating func ue() -> Int {
        var zeros = 0
        while bit() == 0 {
            zeros += 1
            if zeros > 24 { overflow = true; return 0 }
        }
        if zeros == 0 { return 0 }
        return (1 << zeros) - 1 + u(zeros)
    }
}

extension PandaEasyConn {
    /// 拆出 Annex B 的 (NAL 类型, 含头字节的整段)
    static func nalUnits(in data: Data) -> [(UInt8, [UInt8])] {
        let bytes = [UInt8](data)
        var units: [(UInt8, [UInt8])] = []
        var start: Int?
        var index = 0
        while index + 3 < bytes.count {
            if bytes[index] == 0, bytes[index + 1] == 0, bytes[index + 2] == 1 {
                if let begin = start, index > begin {
                    units.append((bytes[begin] & 0x1F, Array(bytes[begin..<index])))
                }
                start = index + 3
                index += 3
                continue
            }
            index += 1
        }
        if let begin = start, begin < bytes.count {
            units.append((bytes[begin] & 0x1F, Array(bytes[begin..<bytes.count])))
        }
        return units
    }

    static func containsParameterSet(_ data: Data) -> Bool {
        nalUnits(in: data).contains { $0.0 == 7 || $0.0 == 8 }
    }

    static func parameterSetHeader(in data: Data) -> Data {
        var header = Data()
        for (type, payload) in nalUnits(in: data) where type == 7 || type == 8 {
            header.append(contentsOf: [0, 0, 0, 1])
            header.append(contentsOf: payload)
        }
        return header
    }

    static func spsDimensions(in data: Data) -> (Int, Int)? {
        for (type, payload) in nalUnits(in: data) where type == 7 {
            if let size = spsSize(payload) { return size }
        }
        return nil
    }

    private static func spsSize(_ payload: [UInt8]) -> (Int, Int)? {
        guard payload.count > 4 else { return nil }
        // 去掉防竞争字节
        var clean: [UInt8] = []
        var zeros = 0
        for byte in payload.dropFirst() {
            if zeros >= 2, byte == 3 { zeros = 0; continue }
            clean.append(byte)
            if byte == 0 { zeros += 1 } else { zeros = 0 }
        }
        var reader = PandaBitReader(bytes: clean)
        let profile = reader.u(8)
        _ = reader.u(8)   // constraint flags
        _ = reader.u(8)   // level
        _ = reader.ue()   // sps id
        var chroma = 1
        if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(profile) {
            chroma = reader.ue()
            if chroma == 3 { _ = reader.u(1) }
            _ = reader.ue()   // bit depth luma
            _ = reader.ue()   // bit depth chroma
            if reader.u(1) == 1, reader.u(1) == 1 { return nil }  // 有缩放矩阵，不解析
        }
        _ = reader.ue()   // log2_max_frame_num_minus4
        let orderType = reader.ue()
        if orderType == 0 {
            _ = reader.ue()
        } else if orderType == 1 {
            _ = reader.u(1)
            _ = reader.ue()
            _ = reader.ue()
            let cycle = reader.ue()
            for _ in 0..<min(cycle, 64) { _ = reader.ue() }
        }
        _ = reader.ue()   // max_num_ref_frames
        _ = reader.u(1)   // gaps_in_frame_num
        let widthMbs = reader.ue() + 1
        let heightMap = reader.ue() + 1
        let frameOnly = reader.u(1)
        if frameOnly == 0 { _ = reader.u(1) }
        _ = reader.u(1)   // direct_8x8_inference
        var cropLeft = 0, cropRight = 0, cropTop = 0, cropBottom = 0
        if reader.u(1) == 1 {
            cropLeft = reader.ue(); cropRight = reader.ue()
            cropTop = reader.ue(); cropBottom = reader.ue()
        }
        if reader.overflow { return nil }
        let subWidth = chroma == 3 ? 1 : 2
        let subHeight = chroma == 1 ? 2 : 1
        let width = widthMbs * 16 - (cropLeft + cropRight) * subWidth
        let height = (2 - frameOnly) * heightMap * 16 - (cropTop + cropBottom) * subHeight
        guard width > 0, height > 0, width <= 4096, height <= 4096 else { return nil }
        return (width, height)
    }
}
