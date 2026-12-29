import UIKit
import AVFoundation

/// Receives complete Annex-B access units; transport decryption/demux precedes this layer.
final class H264Surface: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    private var display: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
    var pictureInPictureLayer: AVSampleBufferDisplayLayer { display }
    var isReadyForPictureInPicture: Bool {
        guard format != nil, !awaitingKeyframe, !rendererNeedsRecovery, window != nil, !isHidden, !bounds.isEmpty else { return false }
        if #available(iOS 17.4, *) { return display.isReadyForDisplay }
        return hasEnqueuedFrame
    }
    lazy var touchOwnershipGestureRecognizer: UILongPressGestureRecognizer = {
        let gesture = UILongPressGestureRecognizer(target: self, action: #selector(holdTouchOwnership(_:)))
        gesture.minimumPressDuration = 0
        gesture.allowableMovement = 10_000
        gesture.cancelsTouchesInView = false
        return gesture
    }()

    private var format: CMVideoFormatDescription?
    private var parameters: VideoParameterSets?
    private var pending: [(CMSampleBuffer, Int)] = []
    private var pendingBytes = 0
    private var requesting = false
    private var hasEnqueuedFrame = false
    /// 倒车/切走后 CarPlay 停推流时，用最后一帧反复喂显示层，
    /// 让系统画中画不因为「没新内容」被 iOS 收走，App 才不会跟着被挂起。
    private var lastSample: CMSampleBuffer?
    private var lastFrameAt: TimeInterval = 0
    private var repeatTimer: DispatchSourceTimer?
    private var lastRepeatAt: TimeInterval = 0
    private var awaitingKeyframe = false
    private var suspended = false
    private var lastRecovery = -Double.infinity
    private var checkingDisplaySince: TimeInterval?
    private var rendererNeedsRecovery: Bool { display.requiresFlushToResumeDecoding || display.status == .failed }
    var onLog: ((String) -> Void)?
    /// Every finger currently on the surface, normalized to the video picture (0…1).
    /// 真实解码画面的宽高比（宽/高）。外面按它摆容器，就不会拉伸也不会黑边。
    private(set) var pictureAspect: CGFloat?
    var onPictureAspect: ((CGFloat) -> Void)?
    /// 首页小窗要铺满不留黑边：按填充裁剪，触控坐标同步换算。
    var fillsContainer = false {
        didSet {
            guard fillsContainer != oldValue else { return }
            display.videoGravity = fillsContainer ? .resizeAspectFill : .resizeAspect
        }
    }
    var onTouches: (([TouchPoint]) -> Void)?
    /// Called whenever the renderer discarded frames and can only resume at a new keyframe.
    var onKeyframeNeeded: ((String) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        display.videoGravity = .resizeAspect
        isUserInteractionEnabled = true
        isMultipleTouchEnabled = true
        addGestureRecognizer(touchOwnershipGestureRecognizer)
        NotificationCenter.default.addObserver(self, selector: #selector(decodeFailed(_:)),
            name: .AVSampleBufferDisplayLayerFailedToDecode, object: display)
        NotificationCenter.default.addObserver(self, selector: #selector(rendererFlushChanged),
            name: .AVSampleBufferDisplayLayerRequiresFlushToResumeDecodingDidChange, object: display)
        startRepeatTimer()
    }

    @objc private func decodeFailed(_ note: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.suspended, self.format != nil, self.rendererNeedsRecovery,
                  ProcessInfo.processInfo.systemUptime - self.lastRecovery >= 0.5 else { return }
            let error = note.userInfo?[AVSampleBufferDisplayLayerFailedToDecodeNotificationErrorKey] as? NSError
            self.recover(reason: CWL("本机解码失败{1}", [String(describing: error.map { "（\($0.code)）" } ?? "")]))
        }
    }

    @objc private func rendererFlushChanged() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.suspended, self.format != nil, self.display.requiresFlushToResumeDecoding,
                  ProcessInfo.processInfo.systemUptime - self.lastRecovery >= 0.5 else { return }
            self.recover(reason: CWL("系统要求恢复视频解码"))
        }
    }

    private func recover(reason: String) {
        guard !suspended else { return }
        display.stopRequestingMediaData(); requesting = false
        pending.removeAll(); pendingBytes = 0
        display.flush()
        hasEnqueuedFrame = false
        checkingDisplaySince = nil
        lastRecovery = ProcessInfo.processInfo.systemUptime
        if !awaitingKeyframe { onLog?(CWL("视频渲染器将在下一个关键帧恢复：{1}", [String(describing: reason)])) }
        awaitingKeyframe = true
        onKeyframeNeeded?(reason)
    }

    required init?(coder: NSCoder) { fatalError(CWL("不支持从 Storyboard 创建 H264Surface")) }

    @objc private func holdTouchOwnership(_ gesture: UILongPressGestureRecognizer) {
        // The recognizer intentionally does no work. It prevents the parent scroll view
        // from cancelling a CarPlay drag while raw touch callbacks keep their HID semantics.
    }

    /// Frames were skipped while the app was in the background: start again at a fresh keyframe.
    func resumeAfterBackground(skippedFrames: Bool) {
        suspended = false
        guard format != nil else { return }
        if skippedFrames || rendererNeedsRecovery {
            recover(reason: CWL("回到前台"))
        } else if awaitingKeyframe {
            onKeyframeNeeded?(CWL("回到前台等待关键帧"))
        }
        if #available(iOS 17.4, *), !display.isReadyForDisplay {
            checkingDisplaySince = ProcessInfo.processInfo.systemUptime
            onKeyframeNeeded?(CWL("回到前台等待显示"))
        }
    }

    func reset(preservePicture: Bool = false) {
        suspended = false
        checkingDisplaySince = nil; lastRecovery = -.infinity
        releaseAllTouches()
        display.stopRequestingMediaData(); requesting = false
        pending.removeAll(); pendingBytes = 0; awaitingKeyframe = false
        if preservePicture, hasEnqueuedFrame, let last = lastSample {
            // 后台重建会话期间小窗还在：绝对不能清画面。
            // 显示层一旦没内容、也没有新样本进来，系统会判定画中画已经停住，
            // 顺手把 App 挂起——重启定时器只能断断续续跑，回连就得等解锁。
            // 这里保留最后一帧，再交给 repeatTimer 每 0.5 秒重投一次，撑住小窗。
            format = nil; parameters = nil
            lastFrameAt = 0
            pending.append((last, 0))
            requesting = true
            display.requestMediaDataWhenReady(on: .main) { [weak self] in self?.drain() }
            startRepeatTimer()
            return
        }
        display.flushAndRemoveImage(); format = nil; parameters = nil; hasEnqueuedFrame = false
        lastSample = nil; lastFrameAt = 0
    }

    /// 是否还留着一帧可以重投（小窗撑命用）。
    var hasPictureToKeepAlive: Bool { hasEnqueuedFrame && lastSample != nil }

    private func makeFormat(_ sets: VideoParameterSets) throws -> CMVideoFormatDescription {
        let units = sets.ordered.map { $0 as NSData }
        let pointers = units.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
        let sizes = units.map(\.length)
        var description: CMVideoFormatDescription?
        let status: OSStatus
        switch sets.codec {
        case .h264:
            status = CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault,
                parameterSetCount: pointers.count, parameterSetPointers: pointers, parameterSetSizes: sizes,
                nalUnitHeaderLength: 4, formatDescriptionOut: &description)
        case .h265:
            status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: kCFAllocatorDefault,
                parameterSetCount: pointers.count, parameterSetPointers: pointers, parameterSetSizes: sizes,
                nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &description)
        }
        guard status == noErr, let description else {
            throw ProtocolError.malformed(CWL("{1} 参数无效（{2}）", [String(describing: sets.codec.displayName), String(describing: status)]))
        }
        return description
    }

    func enqueue(accessUnit: Data, codec: VideoCodec) throws {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !suspended else { return }
        let units = try AnnexB.units(in: accessUnit)
        if parameters?.codec != codec { parameters = VideoParameterSets(codec: codec); format = nil }
        var picture: [Data] = []
        var changed = false
        for unit in units {
            if codec.parameterSet(unit) != nil { if parameters!.absorb(unit) { changed = true } }
            else { picture.append(unit) }
        }
        if changed || format == nil, let sets = parameters, sets.isComplete {
            let newFormat = try makeFormat(sets)
            display.stopRequestingMediaData(); requesting = false
            pending.removeAll(); pendingBytes = 0
            display.flush(); format = newFormat
            publishPictureAspect(of: newFormat)
            onLog?(CWL("本机显示层使用 {1}", [String(describing: codec.displayName)]))
        }
        guard !picture.isEmpty else { return }
        guard let format else {
            // Parameter sets were lost (e.g. after a reset); only a new IDR carries them again.
            if !awaitingKeyframe { awaitingKeyframe = true; onKeyframeNeeded?(CWL("缺少参数集")) }
            return
        }
        let keyframe = picture.contains { codec.isRandomAccess($0) }
        let now = ProcessInfo.processInfo.systemUptime
        if rendererNeedsRecovery {
            // During lock transitions the decoder may stay unavailable for a short time.
            guard now - lastRecovery >= 0.5 else { return }
            recover(reason: CWL("显示层需要恢复：{1}", [String(describing: display.error?.localizedDescription ?? CWL("系统状态变化"))]))
            guard !rendererNeedsRecovery else { return }
        } else if pending.count >= 30 || pendingBytes > 16 * 1024 * 1024 {
            recover(reason: CWL("显示积压 {1} 帧", [String(describing: pending.count)]))
        } else if #available(iOS 17.4, *) {
            if display.isReadyForDisplay {
                checkingDisplaySince = nil
            } else if hasEnqueuedFrame {
                let started = checkingDisplaySince ?? now
                checkingDisplaySince = started
                if now - started >= 1.5, now - lastRecovery >= 1.5 {
                    recover(reason: CWL("收到视频帧后显示层仍未就绪"))
                }
            }
        }
        if awaitingKeyframe {
            guard keyframe else { return }
            awaitingKeyframe = false
        }
        let bytes = try AnnexB.lengthPrefixed(picture)
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
            blockLength: bytes.count, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: bytes.count, flags: 0, blockBufferOut: &block)
        guard status == noErr, let block else { throw ProtocolError.malformed(CWL("无法分配视频缓冲区")) }
        status = bytes.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes.count) }
        guard status == noErr else { throw ProtocolError.malformed(CWL("无法写入视频缓冲区")) }
        var sample: CMSampleBuffer?
        var size = bytes.count
        var timing = CMSampleTimingInfo(duration: .invalid,
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        status = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        guard status == noErr, let sample else { throw ProtocolError.malformed(CWL("无法创建视频帧")) }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary] {
            attachments.first?[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        lastSample = sample
        lastFrameAt = now
        pending.append((sample, bytes.count)); pendingBytes += bytes.count
        // Retain dependent compressed frames until the decoder is ready. Dropping
        // an arbitrary P-frame corrupts every dependent frame up to the next IDR.
        if !requesting {
            requesting = true
            display.requestMediaDataWhenReady(on: .main) { [weak self] in self?.drain() }
        }
    }

    private func startRepeatTimer() {
        guard repeatTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        // 0.5 秒一次就够让系统认为 PiP 还有新样本；高频重投同一帧会把显示层的
        // 样本引用堆起来，反而可能把内存顶爆。
        timer.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(500))
        timer.setEventHandler { [weak self] in self?.repeatLastFrameIfStalled() }
        repeatTimer = timer
        timer.resume()
    }

    /// 后台时 0.7 秒没有新画面，就把最后一帧重新喂给显示层：
    /// 内容冻结，但画中画一直有新样本，iOS 不会把它收掉，App 也就不会被挂起。
    private func repeatLastFrameIfStalled() {
        guard !suspended,
              UIApplication.shared.applicationState == .background,
              hasEnqueuedFrame, !awaitingKeyframe,
              let sample = lastSample,
              display.isReadyForMoreMediaData,
              ProcessInfo.processInfo.systemUptime - lastFrameAt >= 1.2 else { return }
        lastRepeatAt = ProcessInfo.processInfo.systemUptime
        display.enqueue(sample)
    }

    /// 画中画建窗时，系统是照这块显示层的尺寸和画面比例来定小窗形状的。
    /// App 的源容器在窗口外面，尺寸不会自己刷新；尺寸/比例一旦落后（比如还停在 1×1），
    /// 小窗就成了「画面挤在上半截、下半截一片黑」。
    /// 这里把图层按当前 bounds 落一次版，再把最后一帧重新喂进去，逼系统按新比例重画。
    func refreshPictureGeometry() {
        dispatchPrecondition(condition: .onQueue(.main))
        setNeedsLayout()
        layoutIfNeeded()
        display.videoGravity = fillsContainer ? .resizeAspectFill : .resizeAspect
        guard format != nil, !awaitingKeyframe, display.isReadyForMoreMediaData,
              let sample = lastSample else { return }
        display.enqueue(sample)
        hasEnqueuedFrame = true
        lastFrameAt = ProcessInfo.processInfo.systemUptime
    }

    /// 供日志用的几何摘要：显示层实际尺寸、它的比例、画面本身的比例。
    var geometryDescription: String {
        let size = bounds.size
        let box = size.width / max(size.height, 1)
        return String(format: "%.0f×%.0f 容器比例 %.2f 画面比例 %.2f",
                      size.width, size.height, box, pictureAspect ?? 0)
    }

    /// 还没有任何视频帧时先塞一张静态占位图进显示层：
    /// 显示层有了内容、系统才认为「可以画中画」，退出 App 时不会因为没画面而被拒。
    func primeWithPlaceholder(_ image: UIImage) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !hasEnqueuedFrame, !suspended else { return }
        guard let buffer = H264Surface.pixelBuffer(from: image) else { return }
        var description: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
            imageBuffer: buffer, formatDescriptionOut: &description) == noErr,
              let description else { return }
        var timing = CMSampleTimingInfo(duration: .invalid,
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
            formatDescription: description, sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
              let sample else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary] {
            attachments.first?[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        display.stopRequestingMediaData(); requesting = false
        pending.removeAll(); pendingBytes = 0
        display.flush()
        format = description
        awaitingKeyframe = false
        lastSample = sample
        lastFrameAt = ProcessInfo.processInfo.systemUptime
        pending.append((sample, 0))
        requesting = true
        display.requestMediaDataWhenReady(on: .main) { [weak self] in self?.drain() }
    }

    private static func pixelBuffer(from image: UIImage) -> CVPixelBuffer? {
        guard let cgImage = image.cgImage else { return nil }
        let width = cgImage.width, height = cgImage.height
        guard width > 0, height > 0 else { return nil }
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:],
                                           kCVPixelBufferCGImageCompatibilityKey: true,
                                           kCVPixelBufferCGBitmapContextCompatibilityKey: true]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
            attributes as CFDictionary, &buffer) == kCVReturnSuccess, let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let context = CGContext(data: base, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return buffer
    }

    func suspendForExternalOutput() {
        suspended = true
        display.stopRequestingMediaData(); requesting = false
        pending.removeAll(); pendingBytes = 0
        display.flush()
    }

    private func drain() {
        guard !suspended else { return }
        while display.isReadyForMoreMediaData, !pending.isEmpty {
            let (sample, bytes) = pending.removeFirst(); pendingBytes -= bytes
            display.enqueue(sample)
            hasEnqueuedFrame = true
        }
        if pending.isEmpty {
            display.stopRequestingMediaData(); requesting = false
        }
    }

    // Each UITouch keeps a small id from touchesBegan to touchesEnded, so a finger keeps its HID slot.
    private var fingers: [ObjectIdentifier: (id: Int, touch: UITouch)] = [:]
    private var nextFingerID = 0

    private func publishPictureAspect(of description: CMVideoFormatDescription) {
        let dimensions = CMVideoFormatDescriptionGetDimensions(description)
        guard dimensions.width > 0, dimensions.height > 0 else { return }
        let aspect = CGFloat(dimensions.width) / CGFloat(dimensions.height)
        guard abs(aspect - (pictureAspect ?? 0)) > 0.001 else { return }
        pictureAspect = aspect
        onPictureAspect?(aspect)
    }

    private func normalized(_ touch: UITouch) -> CGPoint? {
        guard let format else { return nil }
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        let aspect = CGSize(width: Int(dimensions.width), height: Int(dimensions.height))
        let rect: CGRect
        if fillsContainer {
            // 填充模式的画面比容器大，按等比放大后居中裁剪来换算
            let scale = max(bounds.width / aspect.width, bounds.height / aspect.height)
            let size = CGSize(width: aspect.width * scale, height: aspect.height * scale)
            rect = CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                          width: size.width, height: size.height)
        } else {
            rect = AVMakeRect(aspectRatio: aspect, insideRect: bounds)
        }
        guard rect.width > 0, rect.height > 0 else { return nil }
        let point = touch.location(in: self)
        return CGPoint(x: min(max((point.x - rect.minX) / rect.width, 0), 1),
                       y: min(max((point.y - rect.minY) / rect.height, 0), 1))
    }

    private func publish() {
        let points = fingers.values.sorted { $0.id < $1.id }.compactMap { finger in
            normalized(finger.touch).map { TouchPoint(id: finger.id, x: $0.x, y: $0.y) }
        }
        onTouches?(points)
    }

    /// Releases every finger, e.g. when the view leaves the screen mid-gesture.
    func releaseAllTouches() {
        guard !fingers.isEmpty else { return }
        fingers.removeAll(); onTouches?([])
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            fingers[ObjectIdentifier(touch)] = (nextFingerID, touch); nextFingerID = (nextFingerID + 1) & 0xff
        }
        publish()
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) { publish() }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        touches.forEach { fingers.removeValue(forKey: ObjectIdentifier($0)) }; publish()
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        touches.forEach { fingers.removeValue(forKey: ObjectIdentifier($0)) }; publish()
    }
}
