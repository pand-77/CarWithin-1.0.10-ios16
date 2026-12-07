import Foundation
import CoreImage
import ImageIO
import Darwin
#if DEBUG
import Darwin
#endif

/// The instrument pulls JPEG frames. Neither its socket nor JPEG encoding may block CarPlay.
final class TailingOutput {
    var onLog: ((String) -> Void)?
    var onState: ((String) -> Void)?
    var onKeyframeRequest: (() -> Void)?
    private var session: TailingOutputSession?

    // Called only on NativeReceiver.queue.
    func start(localAddress: String, targetAddress: String, phone: TailingPhoneInfo) {
        stop()
        let run = TailingOutputSession(localAddress: localAddress, targetAddress: targetAddress, phone: phone, log: onLog ?? { _ in })
        session = run
        run.onLog = onLog
        run.onKeyframeRequest = onKeyframeRequest
        let state = onState
        run.onState = { [weak run] message in
            DispatchQueue.main.async { [weak run] in
                guard let run, !run.isClosed else { return }
                state?(message)
            }
        }
        run.start()
    }

    func append(_ data: Data, codec: VideoCodec) {
        guard codec == .h264 else { return }
        session?.append(data)
    }

    func stop() { session?.close(); session = nil }
    deinit { session?.close() }
}

final class TailingOutputSession: @unchecked Sendable {
    var onLog: ((String) -> Void)?
    var onState: ((String) -> Void)?
    var onKeyframeRequest: (() -> Void)?
    private let connection: TailingConnection
    private let decodeQueue = DispatchQueue(label: "CarWithin.tailing.decode", qos: .userInitiated)
    private let jpegQueue = DispatchQueue(label: "CarWithin.tailing.jpeg", qos: .userInitiated)
    private let condition = NSCondition()
    private var closed = false
    private var failed = false
    private var pending = 0
    private var skipping = false
    private var encoding = false
    private var latestJPEG: Data?
    private var latestReduced = false
    private var latestSequence: UInt64 = 0
    private var lastDecoderErrorAt: TimeInterval = -.infinity
    private var decoderNeedsRecovery = false
    private var lastDecoderRecoveryAt: TimeInterval = -.infinity
    private var reportedJPEGError = false // confined to jpegQueue
    private var lastEncode: TimeInterval = 0
    private var decoder: TailingH264Decoder?
    private var parameters = VideoParameterSets(codec: .h264)
    private var waitingForKeyframe = true
    // The 480×272 conversion must also run while locked. A GPU context cannot be
    // used by a background iOS app; always use CPU here to avoid transition races.
    private let context = CIContext(options: [.cacheIntermediates: false, .useSoftwareRenderer: true])
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    #if DEBUG
    private let performance = TailingPerformanceDiagnostics()
    #endif

    init(localAddress: String, targetAddress: String, phone: TailingPhoneInfo, log: @escaping (String) -> Void,
         ports: TailingPorts = .ios, identityProvider: @escaping () throws -> TailingIdentity = TailingIdentity.load) {
        // TailingConnection invokes log from its own socket workers.
        connection = TailingConnection(localIP: localAddress, targetIP: targetAddress,
            profile: .tailing43, phone: phone, ports: ports, identityProvider: identityProvider, log: log)
    }

    var isClosed: Bool { condition.lock(); defer { condition.unlock() }; return closed }
    private var isActive: Bool { condition.lock(); defer { condition.unlock() }; return !closed && !failed }

    func start() {
        onState?(CWL("正在连接台铃仪表…"))
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            var lastSentJPEGBytes: Int?
            do {
                try connection.start()
                guard !isClosed else { return }
                onState?(CWL("仪表已连接，等待 CarPlay 画面。"))
                onLog?(CWL("台铃 JPEG 转码使用 CPU，锁屏后继续转换新画面"))
                var statistics = TailingDeliveryStatistics()
                var nextSend = Date.distantPast
                var sentFirst = false
                var lastSequence: UInt64?
                while !isClosed {
                    condition.lock()
                    // Keep only the newest image; repeat it when the CarPlay screen is static.
                    while !closed && (latestJPEG == nil || Date() < nextSend) {
                        _ = condition.wait(until: latestJPEG == nil ? Date().addingTimeInterval(0.5) : nextSend)
                        if latestJPEG == nil { break }
                    }
                    let image = latestJPEG
                    let reduced = latestReduced
                    let sequence = latestSequence
                    let stopped = closed
                    condition.unlock()
                    if stopped { break }
                    try connection.checkHealth()
                    guard let image else { continue }
                    let delivery = try connection.sendJPEG(image)
                    lastSentJPEGBytes = image.count
                    if let report = statistics.record(bytes: image.count, reduced: reduced, fresh: sequence != lastSequence,
                        pullWait: delivery.pullWait, writeTime: delivery.writeTime) {
                        onLog?(report)
                        #if DEBUG
                        onLog?(performance.report())
                        #endif
                    }
                    lastSequence = sequence
                    nextSend = Date().addingTimeInterval(1.0 / 20)
                    if !sentFirst {
                        sentFirst = true
                        onState?(CWL("正在投屏 · 480×272 · JPEG · 最高 20 FPS"))
                    }
                }
            } catch {
                if !isClosed {
                    if let lastSentJPEGBytes {
                        onLog?(String(format: CWL("台铃断流前最后一次 TCP 写入：JPEG %.1f KiB"), Double(lastSentJPEGBytes) / 1024))
                    }
                    let message = CWL("台铃连接失败：{1}", [String(describing: error.localizedDescription)])
                    onLog?(message)
                    onState?(message)
                    condition.lock(); failed = true; latestJPEG = nil; condition.unlock()
                    connection.close()
                    decodeQueue.async { [self] in decoder?.invalidate(); decoder = nil }
                }
            }
        }
    }

    func append(_ data: Data) {
        let keyframe = (try? AnnexB.units(in: data).contains { VideoCodec.h264.isRandomAccess($0) }) == true
        condition.lock()
        guard !closed, !failed else { condition.unlock(); return }
        if pending >= 8 || (skipping && !keyframe) {
            let request = !skipping
            skipping = true
            condition.unlock()
            if request { onKeyframeRequest?() }
            return
        }
        skipping = false
        pending += 1
        condition.unlock()
        #if DEBUG
        let enqueuedAt = ProcessInfo.processInfo.systemUptime
        #endif
        decodeQueue.async { [self] in
            #if DEBUG
            let startedAt = ProcessInfo.processInfo.systemUptime
            #endif
            defer {
                condition.lock(); pending -= 1; condition.unlock()
                #if DEBUG
                performance.decoded(duration: ProcessInfo.processInfo.systemUptime - startedAt, queueWait: startedAt - enqueuedAt)
                #endif
            }
            guard isActive else { return }
            do {
                condition.lock()
                let recovery = decoderNeedsRecovery
                let mayRecover = ProcessInfo.processInfo.systemUptime - lastDecoderRecoveryAt >= 2
                if recovery && keyframe && mayRecover {
                    decoderNeedsRecovery = false
                    lastDecoderRecoveryAt = ProcessInfo.processInfo.systemUptime
                }
                condition.unlock()
                if recovery {
                    guard keyframe, mayRecover else { return }
                    decoder?.invalidate(); decoder = nil; waitingForKeyframe = true
                    onLog?(CWL("台铃解码会话失效，正在从关键帧重建"))
                }
                let units = try AnnexB.units(in: data)
                var changed = false
                var picture: [Data] = []
                for unit in units {
                    if VideoCodec.h264.parameterSet(unit) != nil {
                        if parameters.absorb(unit) { changed = true }
                    } else { picture.append(unit) }
                }
                if parameters.isComplete && (changed || decoder == nil) {
                    guard keyframe else { onKeyframeRequest?(); return }
                    decoder?.invalidate()
                    decoder = try TailingH264Decoder(configuration: parameters.decoderConfigurationRecord(),
                        output: { [weak self] in self?.encode($0) },
                        failure: { [weak self] in self?.decoderFailed($0) })
                    onLog?(CWL("台铃 H.264：{1}", [String(describing: decoder?.backendDescription ?? CWL("未创建"))]))
                    waitingForKeyframe = true
                }
                guard let decoder, !picture.isEmpty, !waitingForKeyframe || keyframe else { return }
                waitingForKeyframe = false
                try decoder.decode(AnnexB.lengthPrefixed(picture),
                    presentationTimeMicroseconds: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000), isKeyframe: keyframe)
                decoder.waitForFrames()
            } catch {
                waitingForKeyframe = true
                decoderFailed(error)
            }
        }
    }

    private func decoderFailed(_ error: Error) {
        condition.lock()
        guard !closed, !failed else { condition.unlock(); return }
        decoderNeedsRecovery = true
        let now = ProcessInfo.processInfo.systemUptime
        let report = now - lastDecoderErrorAt >= 5
        if report { lastDecoderErrorAt = now }
        condition.unlock()
        if report { onLog?(CWL("台铃 H.264 解码失败：{1}", [String(describing: error.localizedDescription)])) }
        onKeyframeRequest?()
    }

    private func encode(_ buffer: CVPixelBuffer) {
        condition.lock()
        let now = ProcessInfo.processInfo.systemUptime
        guard !closed, !failed, !encoding, now - lastEncode >= 1.0 / 20 else { condition.unlock(); return }
        encoding = true; lastEncode = now
        condition.unlock()
        jpegQueue.async { [self] in
            #if DEBUG
            let startedAt = ProcessInfo.processInfo.systemUptime
            #endif
            defer {
                condition.lock(); encoding = false; condition.unlock()
                #if DEBUG
                performance.encoded(duration: ProcessInfo.processInfo.systemUptime - startedAt)
                #endif
            }
            guard isActive else { return }
            autoreleasepool {
                let source = CIImage(cvPixelBuffer: buffer)
                let bounds = CGRect(x: 0, y: 0, width: 480, height: 272)
                let scale = min(bounds.width / source.extent.width, bounds.height / source.extent.height)
                let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                let centered = scaled.transformed(by: CGAffineTransform(
                    translationX: (bounds.width - scaled.extent.width) / 2 - scaled.extent.minX,
                    y: (bounds.height - scaled.extent.height) / 2 - scaled.extent.minY))
                let image = centered.composited(over: CIImage(color: .black).cropped(to: bounds)).cropped(to: bounds)
                do {
                    let encoded = try TailingJPEGEncoder.encode(image, context: context, colorSpace: colorSpace)
                    reportedJPEGError = false
                    condition.lock()
                    if !closed && !failed {
                        latestJPEG = encoded.data; latestReduced = encoded.reduced
                        latestSequence &+= 1; condition.broadcast()
                    }
                    condition.unlock()
                } catch {
                    // A bad frame must not replace a valid cached image or flood the log.
                    if !reportedJPEGError && isActive {
                        reportedJPEGError = true
                        onLog?(CWL("台铃跳过无法编码的画面：{1}", [String(describing: error.localizedDescription)]))
                    }
                }
            }
        }
    }

    func close() {
        condition.lock(); closed = true; latestJPEG = nil; condition.broadcast(); condition.unlock()
        connection.close()
        decodeQueue.async { [self] in decoder?.invalidate(); decoder = nil }
    }
}

/// Adapted from Ninebot Pro FrameCompositor.tailingJPEG. Keep the negotiated canvas size.
enum TailingJPEGEncoder {
    static let byteLimit = 24 * 1024

    static func encode(_ image: CIImage, context: CIContext, colorSpace: CGColorSpace,
                       quality: Int = 80) throws -> (data: Data, reduced: Bool) {
        func jpeg(_ source: CIImage, _ quality: Int) throws -> Data {
            guard let data = context.jpegRepresentation(of: source, colorSpace: colorSpace,
                options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: CGFloat(quality) / 100]) else {
                throw EncodingError.unavailable
            }
            return data
        }
        let quality = min(100, max(0, quality))
        let original = try jpeg(image, quality)
        guard original.count > byteLimit else { return (original, false) }
        let reducedQuality = max(0, Int(Double(quality) * Double(byteLimit) / Double(original.count)) - 5)
        var attemptedQuality = quality
        for candidate in [reducedQuality, reducedQuality / 2, 0] where candidate < attemptedQuality {
            let reduced = try jpeg(image, candidate)
            if reduced.count <= byteLimit { return (reduced, true) }
            attemptedQuality = candidate
        }
        for radius in [2.0, 5.0] {
            let softened = image.clampedToExtent().applyingGaussianBlur(sigma: radius).cropped(to: image.extent)
            let reduced = try jpeg(softened, 10)
            if reduced.count <= byteLimit { return (reduced, true) }
        }
        throw EncodingError.tooLarge
    }

    private enum EncodingError: LocalizedError {
        case unavailable, tooLarge
        var errorDescription: String? {
            switch self {
            case .unavailable: return CWL("JPEG 编码失败")
            case .tooLarge: return CWL("JPEG 无法压缩到单帧 24 KiB 以下")
            }
        }
    }
}

private struct TailingDeliveryStatistics {
    private var started = ProcessInfo.processInfo.systemUptime
    private var frames = 0, freshFrames = 0, totalBytes = 0, maximumBytes = 0, reducedFrames = 0
    private var maximumPull = 0.0, maximumWrite = 0.0

    mutating func record(bytes: Int, reduced: Bool, fresh: Bool, pullWait: TimeInterval, writeTime: TimeInterval) -> String? {
        frames += 1; totalBytes += bytes; maximumBytes = max(maximumBytes, bytes)
        if reduced { reducedFrames += 1 }
        if fresh { freshFrames += 1 }
        maximumPull = max(maximumPull, pullWait); maximumWrite = max(maximumWrite, writeTime)
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - started
        guard elapsed >= 5 else { return nil }
        let report = String(format: CWL("台铃窗口 %.1f 秒：发送 %.1f FPS，新画面 %d/%d 帧，JPEG 平均 %.1f / 最大 %.1f KiB，限幅 %d 帧，最长等待拉帧 %.0f ms / 写入 %.0f ms"),
            elapsed, Double(frames) / elapsed, freshFrames, frames, Double(totalBytes) / Double(frames) / 1024,
            Double(maximumBytes) / 1024, reducedFrames, maximumPull * 1000, maximumWrite * 1000)
        self = TailingDeliveryStatistics()
        return report
    }
}


#if DEBUG
/// Low-frequency diagnostics; does not change the shipping pipeline or add per-frame logging.
final class TailingPerformanceDiagnostics: @unchecked Sendable {
    private let lock = NSLock()
    private var decodeCount = 0, encodeCount = 0
    private var decodeTime = 0.0, decodeMaximum = 0.0, queueMaximum = 0.0
    private var encodeTime = 0.0, encodeMaximum = 0.0
    private var lastTime = ProcessInfo.processInfo.systemUptime
    private var lastCPU = cpuTime()

    func decoded(duration: Double, queueWait: Double) {
        lock.lock(); defer { lock.unlock() }
        decodeCount += 1; decodeTime += duration
        decodeMaximum = max(decodeMaximum, duration); queueMaximum = max(queueMaximum, queueWait)
    }
    func encoded(duration: Double) {
        lock.lock(); defer { lock.unlock() }
        encodeCount += 1; encodeTime += duration; encodeMaximum = max(encodeMaximum, duration)
    }
    func report() -> String {
        lock.lock(); defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime, cpu = Self.cpuTime()
        let elapsed = max(0.001, now - lastTime)
        let text = String(format: CWL("台铃性能：进程 CPU %.0f%%（单核100%%），解码 %d 帧 平均/最大 %.1f/%.1f ms，解码排队最大 %.1f ms，JPEG %d 帧 平均/最大 %.1f/%.1f ms，热状态 %d"),
            (cpu - lastCPU) / elapsed * 100, decodeCount, decodeTime / Double(max(1, decodeCount)) * 1000,
            decodeMaximum * 1000, queueMaximum * 1000, encodeCount,
            encodeTime / Double(max(1, encodeCount)) * 1000, encodeMaximum * 1000,
            ProcessInfo.processInfo.thermalState.rawValue)
        lastTime = now; lastCPU = cpu
        decodeCount = 0; encodeCount = 0
        decodeTime = 0; decodeMaximum = 0; queueMaximum = 0; encodeTime = 0; encodeMaximum = 0
        return text
    }
    static func cpuTime() -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        return Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000
            + Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000
    }
}
#endif

// MARK: - 熊猫 MINI 探针
/// 没有第二台手机和抓包工具时，用 App 自己当 sniffer：把 v13 抓包里出现过的
/// 端口段全部监听（10700–10730 视频/辅助、10900–10940 控制/公告），
/// 帧头自适应（16 字节控制头 xor 校验 / 8 字节辅助头），只记录不回任何字节。
final class PandaProbe: @unchecked Sendable {
    var onLog: ((String) -> Void)?
    var onState: ((String) -> Void)?

    static let ports: [UInt16] = Array(UInt16(10700)...UInt16(10730)) + Array(UInt16(10900)...UInt16(10940))

    private struct Frame {
        let command: Int
        let total: Int
        let header: Int
        let extra: String
    }

    private let queue = DispatchQueue(label: "CarWithin.pandaProbe", qos: .userInitiated)
    private var sources: [DispatchSourceRead] = []
    private var buffers: [Int32: Data] = [:]
    private var frames: [Int32: Int] = [:]
    private var framings: [Int32: Int] = [:]
    private var ports: [Int32: UInt16] = [:]
    private var counts: [Int32: [Int: Int]] = [:]
    private var nextSummary: [Int32: Int] = [:]
    private var chunkLogs: [Int32: Int] = [:]
    private var rawLogged: [Int32: Int] = [:]
    private var closed = false
    private var startedAt = ProcessInfo.processInfo.systemUptime
    /// 10930 探测走独立队列：它是阻塞式 socket，不能占住接受连接的 queue。
    private let wakeQueue = DispatchQueue(label: "CarWithin.pandaProbe.wake", qos: .userInitiated)
    private var wakeAttempts = 0
    private var acknowledgedJSON: [Int32: Bool] = [:]
    private var connectCounts: [UInt16: Int] = [:]
    private var closeCounts: [UInt16: Int] = [:]

    func start(localAddress: String) {
        queue.async { [self] in
            // NativeReceiver.start() 第一件事就是 stopOnQueue()，那里会调 stop()；
            // 若此处还留 closed 判断，探针永远起不来。
            closed = false
            startedAt = ProcessInfo.processInfo.systemUptime
            var opened = 0
            for port in Self.ports {
                do {
                    try open(port: port, address: localAddress)
                    opened += 1
                } catch {
                    continue
                }
            }
            guard opened > 0 else {
                log("熊猫探针：没有端口监听成功（本机地址 \(localAddress)）")
                return
            }
            log("熊猫探针已监听 \(opened) 个端口（10700–10730、10900–10940）：接受任意来源 IP，只记录；"
                + "仅对 0x00010470 回空 ack，另发一次 10930 探测")
            state("熊猫探针就绪 · \(opened) 个端口 · 等待车机回连")
            wakeControl(localAddress: localAddress)
        }
    }

    func stop() {
        queue.async { [self] in
            guard !closed else { return }
            closed = true
            for source in sources { source.cancel() }
            sources.removeAll()
            buffers.removeAll(); frames.removeAll(); framings.removeAll(); ports.removeAll()
            counts.removeAll(); nextSummary.removeAll(); chunkLogs.removeAll(); rawLogged.removeAll()
        }
    }

    /// 车机只有在收到 10930 探测帧（0x70000010）之后才会回连 10922 控制通道。
    /// 前几轮探针只监听不敲门，所以车机永远只在自己敲 10711。
    private func wakeControl(localAddress: String) {
        var parts = localAddress.split(separator: ".").map(String.init)
        guard parts.count == 4, Int(parts[3]) != nil else {
            log("熊猫探针：本机地址 \(localAddress) 推不出网关，跳过 10930 探测")
            return
        }
        parts[3] = "1"
        let gateway = parts.joined(separator: ".")
        wakeAttempts = 0
        wakeOnce(localAddress: localAddress, gateway: gateway)
    }

    private func wakeOnce(localAddress: String, gateway: String) {
        wakeAttempts += 1
        let attempt = wakeAttempts
        wakeQueue.async { [weak self] in
            guard let self else { return }
            var accepted = false
            do {
                let socket = try TailingSocket.create()
                defer { socket.close() }
                try socket.connect(localIP: localAddress, remoteIP: gateway, port: 10930, timeout: 0.8)
                let body = try TailingProtocol.json(["phoneType": "iOS",
                                                     "packageName": Bundle.main.bundleIdentifier ?? "CarWithin"])
                try socket.write(TailingProtocol.control(0x70000010, payload: body), timeout: 1.5)
                self.log("熊猫探针：已向 \(gateway):10930 发送投屏探测（第 \(attempt) 次）")
                let reply = try TailingProtocol.readControl { count in
                    guard count <= 1_024 else { throw TailingError.protocolFailure(CWL("探测应答过长")) }
                    return try socket.readExactly(count, timeout: 1.5)
                }
                accepted = reply.command == 0x70000011
                let text = String(decoding: reply.payload, as: UTF8.self)
                self.log("熊猫探针：10930 回答 cmd=0x\(String(format: "%08x", reply.command)) \(text)")
            } catch {
                self.log("熊猫探针：10930 探测第 \(attempt) 次失败：\(error.localizedDescription)")
            }
            if accepted || attempt >= 3 || self.closed { return }
            self.queue.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self, !self.closed else { return }
                self.wakeOnce(localAddress: localAddress, gateway: gateway)
            }
        }
    }

    private func open(port: UInt16, address: String) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ProbeError.system("创建套接字", errno) }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, address, &addr.sin_addr) == 1 else {
            Darwin.close(fd)
            throw ProbeError.system("本机地址 \(address) 无效", EINVAL)
        }
        let bound = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            let code = errno
            Darwin.close(fd)
            throw ProbeError.system("绑定 \(port)", code)
        }
        guard listen(fd, 4) == 0 else {
            let code = errno
            Darwin.close(fd)
            throw ProbeError.system("监听 \(port)", code)
        }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptPending(fd, port: port) }
        source.setCancelHandler { Darwin.close(fd) }
        sources.append(source)
        source.resume()
    }

    private func acceptPending(_ fd: Int32, port: UInt16) {
        while true {
            var addr = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(to: &addr) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(fd, $0, &length)
                }
            }
            guard client >= 0 else { return }
            let flags = fcntl(client, F_GETFL, 0)
            _ = fcntl(client, F_SETFL, flags | O_NONBLOCK)
            let peer = String(cString: inet_ntoa(addr.sin_addr))
            let peerPort = UInt16(bigEndian: addr.sin_port)
            buffers[client] = Data(); frames[client] = 0; ports[client] = port
            let connects = (connectCounts[port] ?? 0) + 1
            connectCounts[port] = connects
            if connects <= 5 || connects % 50 == 0 {
                log("熊猫探针：\(stamp()) TCP\(port) 收到回连（该口第 \(connects) 次），来自 \(peer):\(peerPort)")
            }
            state("熊猫探针 · 车机已连 TCP\(port)（\(peer)）")
            attach(client)
        }
    }

    private func attach(_ fd: Int32) {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.read(fd) }
        source.setCancelHandler { Darwin.close(fd) }
        sources.append(source)
        source.resume()
    }

    private func read(_ fd: Int32) {
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = chunk.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
            if count > 0 {
                var buffer = buffers[fd] ?? Data()
                buffer.append(contentsOf: chunk[0..<count])
                buffers[fd] = buffer
                let chunkSeen = (chunkLogs[fd] ?? 0) + 1
                chunkLogs[fd] = chunkSeen
                if chunkSeen <= 3 || chunkSeen % 100 == 0 {
                    log("熊猫探针：\(stamp()) TCP\(ports[fd] ?? 0) 收到 \(count) 字节（累计 \(buffer.count) 字节，第 \(chunkSeen) 次）")
                }
                parse(fd)
                continue
            }
            if count == 0 { drop(fd, reason: "车机关闭连接"); return }
            if errno == EAGAIN || errno == EWOULDBLOCK { return }
            if errno == EINTR { continue }
            drop(fd, reason: "读取失败（errno \(errno)）")
            return
        }
    }

    private func parse(_ fd: Int32) {
        guard let data = buffers[fd] else { return }
        let port = ports[fd] ?? 0
        buffers[fd] = drain(data, fd: fd, port: port)
    }

    /// 消费完整帧，返回剩余字节。剩余字节必须写回 buffers[fd]，
    /// 否则同一批帧会被反复解析、缓冲无限增长。
    private func drain(_ data: Data, fd: Int32, port: UInt16) -> Data {
        var buffer = data
        while true {
            var mode = framings[fd] ?? 0
            if mode == 0 {
                guard buffer.count >= 8 else { return buffer }
                if buffer.count >= 16, controlFrame(buffer) != nil {
                    mode = 1
                } else if auxiliaryFrame(buffer) != nil {
                    mode = 2
                } else {
                    if buffer.count >= 16 {
                        logRaw(fd, reason: "两套帧头都对不上")
                    }
                    return buffer
                }
                framings[fd] = mode
                log("熊猫探针：TCP\(port) 判定为 \(mode == 1 ? 16 : 8) 字节帧头")
            }
            let frame: Frame
            if mode == 1 {
                guard buffer.count >= 16, let control = controlFrame(buffer) else {
                    if buffer.count >= 16 { logRaw(fd, reason: "控制头校验不符") }
                    return buffer
                }
                frame = control
            } else {
                guard let auxiliary = auxiliaryFrame(buffer) else {
                    logRaw(fd, reason: "辅助头长度异常")
                    return buffer
                }
                frame = auxiliary
            }
            guard buffer.count >= frame.total else { return buffer }
            emit(fd, port: port, frame, buffer)
            buffer.removeFirst(frame.total)
        }
    }

    private func controlFrame(_ data: Data) -> Frame? {
        guard data.count >= 16 else { return nil }
        let head = [UInt8](data.prefix(16))
        let command = Int(head[0]) | Int(head[1]) << 8 | Int(head[2]) << 16 | Int(head[3]) << 24
        let size = Int(head[4]) | Int(head[5]) << 8 | Int(head[6]) << 16 | Int(head[7]) << 24
        let check = Int(head[8]) | Int(head[9]) << 8 | Int(head[10]) << 16 | Int(head[11]) << 24
        let identifier = Int(head[12]) | Int(head[13]) << 8 | Int(head[14]) << 16 | Int(head[15]) << 24
        guard size >= 16, size <= 65_536, (command ^ size) == check else { return nil }
        return Frame(command: command, total: size, header: 16, extra: " id=\(identifier)")
    }

    private func auxiliaryFrame(_ data: Data) -> Frame? {
        guard data.count >= 8 else { return nil }
        let head = [UInt8](data.prefix(8))
        let command = Int(head[0]) | Int(head[1]) << 8
        let size = Int(head[2]) | Int(head[3]) << 8
        let token = Int(head[4]) | Int(head[5]) << 8 | Int(head[6]) << 16 | Int(head[7]) << 24
        // 视频口 10710 上是裸 H.264：7.6 Mbps / 22 fps 的单帧平均 40 KB 左右，
        // 上限按 u16 取满，否则大帧会被判成“辅助头长度异常”而卡死解析。
        guard size <= 65_535 else { return nil }
        return Frame(command: command, total: size + 8, header: 8, extra: " token=\(token)")
    }

    private func emit(_ fd: Int32, port: UInt16, _ frame: Frame, _ buffer: Data) {
        var table = counts[fd] ?? [:]
        let seen = (table[frame.command] ?? 0) + 1
        table[frame.command] = seen
        counts[fd] = table
        let number = (frames[fd] ?? 0) + 1
        frames[fd] = number
        // 0x00010470 是车机下发的功能清单（28947 字节 JSON），官方 MotoPlay 语义是回空 ack，
        // 极核档不认识这条命令直接抛错退出，才有“未支持的协商命令”。
        if frame.command == 0x0001_0470, frame.header == 16, acknowledgedJSON[fd] == nil {
            acknowledgedJSON[fd] = true
            replyAcknowledge(fd, port: port, buffer: buffer)
        }
        if frame.header == 16, buffer.count > frame.header {
            // 只取这一帧自己的载荷：buffer 里可能还排着后续帧。
            let bodyLength = frame.total - frame.header
            let body = buffer.dropFirst(frame.header).prefix(min(512, bodyLength))
            if body.first == 0x7b {  // 0x7b 是左花括号，车机 0x00010470 的载荷就是 JSON
                let text = String(decoding: body, as: UTF8.self)
                log("熊猫探针：\(stamp()) TCP\(port) JSON 载荷 \(bodyLength) 字节：\(text)")
            }
        }
        // 同类命令前 5 条逐条记，之后每 50 条记一条：车机刷拉帧命令时不把日志冲爆。
        if seen <= 5 || seen % 50 == 0 {
            let payload = buffer.dropFirst(frame.header).prefix(48)
            let body = payload.isEmpty ? "空载荷" : hex(payload)
            let repeatText = seen > 1 ? "（该命令第 \(seen) 条）" : ""
            log("熊猫探针：\(stamp()) TCP\(port) 第 \(number) 帧 cmd=0x\(String(frame.command, radix: 16)) len=\(frame.total)\(frame.extra)\(repeatText) 载荷\(payload.count)字节 \(body)")
        }
        let threshold = nextSummary[fd] ?? 500
        if number >= threshold {
            nextSummary[fd] = number + 500
            log("熊猫探针：\(stamp()) TCP\(port) 累计 \(number) 帧：\(distribution(table))")
        }
    }

    /// 回显 identifier 的空 ack：cmd+1、len=16、无载荷。
    private func replyAcknowledge(_ fd: Int32, port: UInt16, buffer: Data) {
        guard buffer.count >= 16 else { return }
        let head = [UInt8](buffer.prefix(16))
        let identifier = UInt32(head[12]) | UInt32(head[13]) << 8
            | UInt32(head[14]) << 16 | UInt32(head[15]) << 24
        do {
            let data = try TailingProtocol.control(0x0001_0471, identifier: identifier)
            let sent = data.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return send(fd, base, raw.count, 0)
            }
            log("熊猫探针：\(stamp()) TCP\(port) 已对 0x00010470 回空 ack 0x00010471（id=\(identifier)，写入 \(sent) 字节）")
        } catch {
            log("熊猫探针：\(stamp()) TCP\(port) 回 ack 失败：\(error.localizedDescription)")
        }
    }

    private func distribution(_ table: [Int: Int]) -> String {
        table.sorted { $0.value > $1.value }
            .prefix(6)
            .map { "0x\(String($0.key, radix: 16))×\($0.value)" }
            .joined(separator: "、")
    }

    private func logRaw(_ fd: Int32, reason: String) {
        let port = ports[fd] ?? 0
        let buffer = buffers[fd] ?? Data()
        let last = rawLogged[fd] ?? 0
        guard buffer.count >= last + 1_024 else { return }
        rawLogged[fd] = buffer.count
        log("熊猫探针：\(stamp()) TCP\(port) \(reason)，原始 \(buffer.count) 字节：\(hex(buffer.prefix(96)))")
    }

    private func drop(_ fd: Int32, reason: String) {
        let table = counts[fd] ?? [:]
        let tail = table.isEmpty ? "无完整帧" : distribution(table)
        let port = ports[fd] ?? 0
        let closes = (closeCounts[port] ?? 0) + 1
        closeCounts[port] = closes
        // 车机在 10711 上每 200 ms 连一次断一次：只有带帧或前几次值得逐条看。
        if !table.isEmpty || closes <= 5 || closes % 50 == 0 {
            log("熊猫探针：\(stamp()) TCP\(port) 连接结束（\(reason)，共 \(frames[fd] ?? 0) 帧：\(tail)，该口第 \(closes) 次断开）")
        }
        buffers[fd] = nil; frames[fd] = nil; framings[fd] = nil; ports[fd] = nil
        counts[fd] = nil; nextSummary[fd] = nil; chunkLogs[fd] = nil; rawLogged[fd] = nil
        acknowledgedJSON[fd] = nil
        if let index = sources.firstIndex(where: { $0.handle == UInt(fd) }) {
            sources[index].cancel()
            sources.remove(at: index)
        }
    }

    private func hex(_ data: Data.SubSequence) -> String {
        data.map { String(format: "%02x", $0) }.joined(separator: " ")
    }

    private func stamp() -> String {
        String(format: "+%.0f ms", (ProcessInfo.processInfo.systemUptime - startedAt) * 1000)
    }

    private func log(_ text: String) { onLog?(text) }

    private func state(_ text: String) {
        guard let onState else { return }
        DispatchQueue.main.async { onState(text) }
    }
}

private enum ProbeError: LocalizedError {
    case system(String, Int32)

    var errorDescription: String? {
        switch self {
        case let .system(text, code): return "\(text)失败（errno \(code)）"
        }
    }
}
