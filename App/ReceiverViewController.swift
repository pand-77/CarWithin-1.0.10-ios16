import UIKit
import ObjectiveC
import SwiftUI
import AVKit
import Network
import NetworkExtension
import SystemConfiguration.CaptiveNetwork
import CoreLocation
import PhotosUI
import ImageIO
import UniformTypeIdentifiers
import Security

final class ReceiverViewController: UIViewController, CLLocationManagerDelegate {
    private let receiver = NativeReceiver()
    private let bluetooth = BLEBootstrap()
    private let sameDevice = SameDeviceProbe()
    private let transportProbe = DirectAccessoryTransport()
    private let controlBrowser = CarPlayControlBrowser()
    private let receiverBrowser = TDSCarKitReceiverBrowser()
    private let receiverPicker = UIButton(type: .system)
    private var remoteTarget: TDSCarKitReceiverBrowser.Target?
    private let modeControl = UISegmentedControl(items: [CWL("接收其他设备"), CWL("本机 CarPlay"), CWL("投送到 iPad")])
    private let nameField = UITextField()
    private let ipField = UITextField()
    private let ssidField = UITextField()
    private let passwordField = UITextField()
    private var passwordLoadedForSSID: String?
    private let channelField = UITextField()
    private let openNetworkSwitch = UISwitch()
    private enum SoundOutput: Int, CaseIterable {
        // Retain the persisted values so the existing Wi-Fi preference survives this change.
        case carWithin = 0, phone = 1, browser = 2, carBluetooth = 3

        var title: String {
            switch self {
            case .carWithin: return CWL("WiFi 传输")
            case .phone: return CWL("由 iPhone 输出")
            case .browser: return CWL("WiFi 传输")
            case .carBluetooth: return CWL("车机蓝牙")
            }
        }

        var explanation: String {
            switch self {
            case .carWithin: return CWL("声音和画面一起经 Wi-Fi 送到车机，由车机音响播放。")
            case .phone: return CWL("声音留在 iPhone，例如手机扬声器或蓝牙耳机。")
            case .browser: return CWL("由接收画面的设备播放。画面自动播放后，若网页提示「开启声音」，点一下即可。")
            case .carBluetooth: return CWL("声音经蓝牙（A2DP）送到车机音响。先在系统设置里把车机蓝牙配对好。")
            }
        }
    }
    private var selectedSoundOutput: SoundOutput = {
        let defaults = UserDefaults.standard
        let receivesOnPad = UIDevice.current.userInterfaceIdiom == .pad
        let legacy: SoundOutput = receivesOnPad && (defaults.object(forKey: "speakerAudio") as? Bool ?? true)
            ? .carWithin : .phone
        let saved = (defaults.object(forKey: "soundOutput") as? Int).flatMap(SoundOutput.init(rawValue:)) ?? legacy
        if saved == .carWithin && !receivesOnPad {
            defaults.set(SoundOutput.phone.rawValue, forKey: "soundOutput")
            return .phone
        }
        return saved
    }()
    private var receivesAudioFromAnotherDevice: Bool { modeControl.selectedSegmentIndex == 0 }
    /// 熊猫模式的声音输出：默认车机蓝牙（老行为），用户也可以选回 iPhone 自带。
    private var pandaSoundOutput: SoundOutput {
        get {
            let saved = (UserDefaults.standard.object(forKey: "pandaSoundOutput") as? Int)
                .flatMap(SoundOutput.init(rawValue:))
            return saved == .phone ? .phone : .carBluetooth
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "pandaSoundOutput") }
    }
    private var soundOutput: SoundOutput {
        if outputMode == .airPlay { return .phone }
        if outputMode == .panda {
            // 画面走亿连链路；声音两条路可选：车机蓝牙（A2DP）或 iPhone 自带。
            return pandaSoundOutput
        }
        if selectedSoundOutput == .carWithin && !receivesAudioFromAnotherDevice { return .phone }
        if selectedSoundOutput == .browser && !videoOutputSwitch.isOn { return .phone }
        return selectedSoundOutput
    }
    private let videoOutputSwitch = UISwitch()
    private let videoOutputPortField = UITextField()
    private let secureVideoOutputPortField = UITextField()
    private let httpsMode = ChoiceMenu(items: [CWL("本地 IP"), "sslip.io", "DuckDNS"])
    private let httpsDomainField = UITextField()
    private let httpsTokenField = UITextField()
    private let httpsStatus = StatusLabel()
    private let portStatus = StatusLabel()
    private let pictureInPictureButton = UIButton(type: .system)
    private let driveControl = ChoiceMenu(items: [CWL("左舵"), CWL("右舵")])
    private let networkSummary = UILabel()
    private let locationManager = CLLocationManager()
    private var awaitingNetworkPermission = false
    private var activeWiFiForm: UUID?
    private var fetchingNetwork = false
    /// 「读取当前 Wi-Fi」正在等定位授权，授权回来后要继续读。
    private var awaitingReadResult = false
    private var canDetectWiFiName: Bool { (Bundle.main.object(forInfoDictionaryKey: "TDSWiFiNameDetection") as? String) == "YES" }
    /// The settings sheet while it is shown.
    private weak var settingsNavigation: UINavigationController?
    private let transportProbeButton = UIButton(type: .system)
    private let orientationControl = ChoiceMenu(items: [CWL("横屏"), CWL("竖屏")])
    private let wifiPathMonitor = NWPathMonitor(requiredInterfaceType: .wifi)
    private var networkStartupTask: Task<Void, Never>?
    private var waitingForNetwork = false
    private var networkRestartCount = 0
    private var localStartupID: UUID?
    private let aspectRatioControl = ChoiceMenu(items: [CWL("预设比例")] + ReceiverConfiguration.aspectRatios.map(\.title))
    private let resolutionControl = ChoiceMenu(items: ReceiverConfiguration.resolutions.map { "\($0.label)（\($0.width)×\($0.height)）" })
    private let frameRateControl = ChoiceMenu(items: [CWL("自动"), "30 FPS", "60 FPS"])
    private let codecControl = ChoiceMenu(items: [CWL("自动"), "H.264", "H.265"])
    /// 0 = follow the head unit's screen, 1 = the fixed resolution.
    private let sizeModeControl = ChoiceMenu(items: [CWL("跟随车机"), CWL("固定尺寸")])
    private let iconSizeControl = ChoiceMenu(items: ReceiverConfiguration.iconSizes.map { $0.title })
    private let autoRestartSwitch = UISwitch()
    /// 「检测到车机热点就自动连接」总开关。默认关：之前默认开，人还在输密码就被它抢去起流了。
    private let hotspotAutoStartSwitch = UISwitch()
    /// 上一次「画面断联→重启 CarPlay」的时间，用来避免连续重启把车机打得更乱。
    private var lastRestartCarPlayAt = Date.distantPast
    /// 主线程侧的总开关副本（默认关）。
    private var hotspotAutoStartEnabled = false
    private let performanceControl = ChoiceMenu(items: BrowserPerformance.allCases.map(\.title))
    private let showTouchesSwitch = UISwitch()
    private let carButtonSwitch = UISwitch()
    private static let customVehicleIconKey = "customVehicleButtonPNG"
    private var customVehicleIcon: Data? { UserDefaults.standard.data(forKey: Self.customVehicleIconKey) }
    private var importingVehicleIcon = false
    /// 0 = off, 1 = when leaving the app, 2 = as soon as CarPlay shows.
    private let pictureInPictureTiming = ChoiceMenu(items: [CWL("关闭"), CWL("离开 App 时"), CWL("出画面后立即")])
    private var didRequestImmediatePiP = false
    /// What the running session was started with; compared against what the head unit reports.
    private var liveDisplay: DisplayPlan?
    /// Screen reported by a browser in this run; it wins over the saved default.
    private var reportedScreen: CarScreen?
    private var primaryViewer: UUID?
    private var screenAdaptation: DispatchWorkItem?
    /// Automatic restarts for lighter settings in this connection; at most two.
    private var autoRestarts = 0
    /// 倒车断画面触发 CarPlay 重启的冷却时间，挪车反复挂挡时不要连着重启。
    private var lastPandaStallRestart = Date.distantPast
    private var stallRestartWindowStart = Date.distantPast
    private var stallRestartCount = 0
    private var autoRestartAttempt = 0
    private var autoRestartBgTask: UIBackgroundTaskIdentifier = .invalid
    private var restartHeartbeat: DispatchSourceTimer?
    private var heartbeatTick = 0
    /// 0 = normal, 1 = 30 FPS, 2 = also at most 720p. Raised by CWL("自动重启") when a browser keeps hitching.
    private var lightLevel = 0
    private var restartingAutomatically = false
    private var sessionWatchdog: Timer?
    /// 主页「WiFi 连接」那行要显示当前手机的 Wi-Fi 名称
    private var homeWiFiName: String?
    private weak var homeWiFiLabel: UILabel?
    /// 主页「WiFi 连接」整行：点一下就能在 App 里换网络
    private weak var homeWiFiRow: UIView?
    private var wifiNameTimer: Timer?
    private var pendingRestartReason: String?
    /// 意外断连（接收端报错等）后要自动把 CarPlay 拉回来，手动点停止不算
    private var wantsAutoRecovery = false
    /// 最近一次收到车机/源头动静的时刻，用来判断「进程活着但会话已经死了」。
    private var lastSessionActivityAt = Date()
    /// 锁屏时重建失败后的重试计数（每 15 秒一次，最多 8 次），回前台清零。
    private var lockedRetryCount = 0
    private var lockedRetryWork: DispatchWorkItem?
    private var recoveryAttempts = 0
    private var lastRecoveryAttemptAt: Date = .distantPast
    /// 用户自己点了停止：只有这种情况才不再自动连回去。
    private var userStopped = false
    /// 上一次真正启动成功用的本机地址。锁屏重建时 Wi-Fi 地址会短暂读不到，
    /// 用它顶上，别让重建卡在「等 Wi-Fi 分配地址」。
    private var lastKnownCarAddress: String?
    private let appearanceControl = ChoiceMenu(items: ReceiverConfiguration.Appearance.allCases.map(\.title))
    /// CarPlay keys under the inline video.
    private let controlBar = UIStackView()
    private let secureBrowserURLLabel = UILabel()
    private let secureBrowserCopyButton = UIButton(type: .system)
    private let secureBrowserRow = UIStackView()
    private let secureBrowserDisclosure = UIButton(type: .system)
    private let httpsExpandedKey = "browserHTTPSExpanded"
    private var httpsExpanded: Bool { UserDefaults.standard.bool(forKey: httpsExpandedKey) }
    private let browserCard = UIStackView()
    private var audioRouteDescription: String {
        AVAudioSession.sharedInstance().currentRoute.outputs.map { "\($0.portName)（\($0.portType.rawValue)）" }.joined(separator: "、")
    }
    private let audioRoutePicker: AVRoutePickerView = {
        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = false
        picker.widthAnchor.constraint(equalToConstant: 44).isActive = true
        picker.heightAnchor.constraint(equalToConstant: 36).isActive = true
        return picker
    }()
    private let airPlayCard = UIStackView()
    private let airPlayCardStatus = UILabel()
    private let airPlayRoutePicker = AVRoutePickerView()
    private let airPlayRetryButton = UIButton(type: .system)
    private let browserURLLabel = UILabel()
    private let browserViewersLabel = UILabel()
    private let browserCopyButton = UIButton(type: .system)
    private let bluetoothSetupSwitch = UISwitch()
    private var needsNetworkDetails: Bool { modeControl.selectedSegmentIndex != 0 || bluetoothSetupSwitch.isOn }
    private let startButton = UIButton(type: .system)
    private let heading = UILabel()
    private weak var homeHeroStack: UIStackView?
    private weak var homeStatusRow: UIStackView?
    // 「车机互联」配色：深色沿用参考图的深蓝 + 青色，浅色换成浅灰白底 + 蓝色强调。
    private static func dynamic(light: UIColor, dark: UIColor) -> UIColor {
        UIColor { trait in trait.userInterfaceStyle == .dark ? dark : light }
    }
    // 配色全部跟着主题走：樱花粉 / 竹叶青（App 已强制浅色，不再分深浅色两套）
    private static var homeNavy: UIColor { ThemeStore.current.navy }
    private static var homeCard: UIColor { ThemeStore.current.card }
    private static var homeStroke: UIColor { ThemeStore.current.stroke }
    private static var homeAccent: UIColor { ThemeStore.current.accent }
    private static var homeText: UIColor { ThemeStore.current.text }
    /// 压在背景图上的标题色：比 accent 深很多，浅色底上也读得清
    private static var homeInk: UIColor { ThemeStore.current.ink }
    private static var homeSecondary: UIColor { ThemeStore.current.secondary }
    /// 连上了的那颗点：绿＝已连接，灰＝还没连。
    static let connectedDot = UIColor(red: 0.196, green: 0.784, blue: 0.443, alpha: 1)
    static let idleDot = UIColor(red: 0.227, green: 0.165, blue: 0.180, alpha: 0.28)
    private static var homeOnAccent: UIColor { ThemeStore.current.onAccent }
    private let explanation = UILabel()
    private let statusLabel = UILabel()
    private let startupHint = UILabel()
    private var startupHintTask: DispatchWorkItem?
    private var startupHintGeneration = UUID()
    private let connectionHelp = UILabel()
    private let logView = UITextView()
    private let videoSurface = H264Surface()
    private weak var pandaBadge: StatusBadge?
    private weak var wifiBadge: StatusBadge?
    private weak var homeStartPill: PinkGlassButton?
    private weak var homeStatusDot: UIImageView?
    private weak var homeCarOff: UIImageView?
    private weak var homeCarLit: UIImageView?
    private weak var homeCarOn: UIImageView?
    // 主题切换要用到的引用
    private weak var homeBackdrop: FacetBackdropView?
    private weak var homeTitleLabel: UILabel?
    private weak var homeAdvancedTitle: UILabel?
    private weak var homeAdvancedChevron: UIImageView?
    private weak var homeThemeButton: GlassIconButton?
    private var homeStatusLabels: [UILabel] = []
    private var homeStatusIcons: [UIView] = []

    /// 底部三格：首页 / 导航 / 设置
    private enum HomeTab { case home, nav, settings }
    private var currentTab: HomeTab = .home
    private var tabButtons: [(HomeTab, UIButton)] = []
    private weak var homeScrollView: UIScrollView?
    private var homeTabBar: UIView?
    private let navVideoContainer = UIView()
    private let navPlaceholder = UILabel()
    private var navVideoConstraints: [NSLayoutConstraint] = []
    private var navTabActive = false
    private let startCaption = UILabel()
    private weak var advancedStack: UIStackView?
    private weak var powerButton: UIButton?
    private weak var powerDiscCircle: UIView?
    private let inlineVideoContainer = UIView()
    private let previewCover = UIImageView()
    private let previewBackdrop = UIImageView()
    private var inlineVideoConstraints: [NSLayoutConstraint] = []
    private lazy var pictureInPicture = CarPlayPictureInPicture(surface: videoSurface)
    private var pipRecoveryWork: DispatchWorkItem?
    private var pipRecoveryAttempts = 0
    private let keepAlive = BackgroundKeepAlive()
    private let bluetoothProbe = BluetoothProbe()
    private let keepAliveSwitch = UISwitch()
    private let backgroundRefreshSwitch = UISwitch()
    private let headUnitOutput = ChoiceMenu(items: HeadUnitOutput.menuOrder.map(\.title))
    private enum HeadUnitOutput: Int {
        // 熊猫单独版只保留三条通道：浏览器 / AirPlay / 熊猫车机。
        case browser = 0, airPlay = 1, panda = 2
        static let menuOrder: [Self] = [.panda]
        static func selectable(for raw: Int?) -> Self {
            guard let raw, let value = Self(rawValue: raw), menuOrder.contains(value) else { return .panda }
            return value
        }
        var menuIndex: Int { Self.menuOrder.firstIndex(of: self) ?? 0 }
        var title: String {
            switch self {
            case .browser: return CWL("浏览器")
            case .airPlay: return CWL("AirPlay")
            case .panda: return CWL("熊猫车机")
            }
        }
        var usesInstrumentWiFi: Bool { false }
    }
    private var airPlayStreamID: UUID?
    private var airPlayStreamURL: URL?
    private var airPlayPlayer: AVPlayer?
    private var airPlayRouteObservation: NSKeyValueObservation?
    private var airPlayItemObservation: NSKeyValueObservation?
    private var airPlayHealthTimer: Timer?
    private var airPlayLastVideoAt: TimeInterval?
    private var airPlayWaitingSince: TimeInterval?
    private var airPlaySourceWasStale = false
    private var airPlayTimeObservation: NSKeyValueObservation?
    #if DEBUG
    private var airPlayDiagnostic = ""
    #endif
    private static let lastAirPlayDeviceKey = "lastAirPlayDeviceName"
    private var airPlayReady = false
    private let airPlayStatus = StatusLabel()
    private func updateAirPlayStatus(_ message: String) {
        airPlayStatus.text = message
        airPlayCardStatus.text = message
        airPlayRoutePicker.isUserInteractionEnabled = airPlayReady
        airPlayRoutePicker.alpha = airPlayReady ? 1 : 0.45
        if airPlayReady {
            airPlayRoutePicker.accessibilityTraits.remove(.notEnabled)
        } else {
            airPlayRoutePicker.accessibilityTraits.insert(.notEnabled)
        }
    }
    private var outputMode: HeadUnitOutput {
        let index = headUnitOutput.selectedSegmentIndex
        return HeadUnitOutput.menuOrder.indices.contains(index) ? HeadUnitOutput.menuOrder[index] : .panda
    }
    private let pandaAddressField = UITextField()
    private let pandaPortField = UITextField()
    private let pandaStatus = StatusLabel()
    /// 熊猫 8 寸车机是否已经接上（三个状态分开用，别混）。
    private var pandaHeadUnitConnected = false

    private func updatePandaStatus(_ message: String) {
        pandaStatus.text = message
        // 车机报「仪表已连接」「正在投屏」才算真的连上；报失败就退回未连接。
        if message.contains("正在投屏") || message.contains("仪表已连接") {
            pandaHeadUnitConnected = true
        } else if message.contains("失败") || message.contains("未连接") {
            pandaHeadUnitConnected = false
        }
        refreshHomeStatus()
        updateNavPlaceholder()
    }

    // MARK: 底部三格切换

    private func handleTab(_ tab: HomeTab) {
        switch tab {
        case .settings:
            // 设置还是原来的弹出式导航页，不动里面的选项
            revealSettings()
            return
        case .home:
            currentTab = .home
            navTabActive = false
            navVideoContainer.isHidden = true
            homeScrollView?.isHidden = false
            if fullscreenContainer == nil { restoreVideoSurface() }
        case .nav:
            // 「投屏」那颗：再点一下就回首页，让底栏能双向切换
            if navTabActive { handleTab(.home); return }
            currentTab = .nav
            navTabActive = true
            homeScrollView?.isHidden = true
            navVideoContainer.isHidden = false
            if let bar = homeTabBar { view.bringSubviewToFront(bar) }
            view.bringSubviewToFront(navVideoContainer)
            if let bar = homeTabBar { view.bringSubviewToFront(bar) }
            if fullscreenContainer == nil, displayedVideo { attachVideoToNav() }
        }
        updateTabSelection()
        updateNavPlaceholder()
    }

    @objc private func openNavPreview() {
        // 没有画面时不要进那片黑屏：只在原位提示「未连接」
        guard running, displayedVideo else { refreshHomeStatus(); return }
        handleTab(.nav)
    }

    private func updateTabSelection() {
        for (tab, button) in tabButtons {
            guard var config = button.configuration else { continue }
            config.baseForegroundColor = (tab == currentTab) ? Self.homeAccent : Self.homeSecondary
            button.configuration = config
        }
    }

    private func updateNavPlaceholder() {
        guard !displayedVideo else { navPlaceholder.isHidden = true; return }
        navPlaceholder.isHidden = false
        if !running {
            navPlaceholder.text = CWL("未连接")
        } else if outputMode == .panda && !pandaHeadUnitConnected {
            navPlaceholder.text = CWL("熊猫 MINI 未连接，正在等待画面…")
        } else {
            navPlaceholder.text = CWL("正在等待画面…")
        }
    }

    private func syncNavVideo() {
        updateNavPlaceholder()
        guard navTabActive, displayedVideo, fullscreenContainer == nil else { return }
        attachVideoToNav()
    }

    private func detachVideoSurface() {
        NSLayoutConstraint.deactivate(inlineVideoConstraints)
        NSLayoutConstraint.deactivate(navVideoConstraints)
        NSLayoutConstraint.deactivate(homePreviewConstraints)
        inlineVideoConstraints = []
        navVideoConstraints = []
        homePreviewConstraints = []
        videoSurface.removeFromSuperview()
    }

    /// 车卡高度跟着画面比例走：显示画面时是 1024×500 那种宽扁比例（不留黑边、不裁不拉伸），
    /// 没连上时恢复原来的 0.60 车图比例。
    private func updateCarCardAspect(preview: Bool) {
        guard let aspectView = homeCarAspectView else { return }
        let multiplier = preview ? 1.0 / max(homePreviewAspect, 0.2) : 0.60
        if let current = homeCarAspect, abs(current.multiplier - multiplier) < 0.0005 { return }
        homeCarAspect?.isActive = false
        let fresh = aspectView.heightAnchor.constraint(equalTo: aspectView.widthAnchor, multiplier: multiplier)
        fresh.isActive = true
        homeCarAspect = fresh
        UIView.animate(withDuration: 0.22) { self.view.layoutIfNeeded() }
    }

    /// 连上以后把实时画面放到首页车图上；没连上就收回 1×1 容器（只给画中画撑着）。
    private func syncHomePreviewSurface() {
        guard let host = homePreviewHost else { return }
        let wantsHome = running && displayedVideo && !navTabActive && fullscreenContainer == nil
        // 车卡比例也是画中画源的比例：会话断了在重建、画中画还挂着的时候，
        // 千万别把卡片缩回 0.6 的车图比例（源变成 1.67，小窗就出现上下黑边）。
        updateCarCardAspect(preview: wantsHome || running || pictureInPicture.canKeepSessionInBackground)
        // 卡片固定 1024×500；解码高度若是 512，就用填充裁掉多出来的两行，不留黑边。
        videoSurface.fillsContainer = wantsHome
        if wantsHome {
            host.isHidden = false
            guard videoSurface.superview !== host else { return }
            // 系统画中画正在用这块图层：锁屏回连期间把它搬走，小窗会被系统收掉，
            // App 随即被挂起，回连就只能等解锁。等小窗收掉再搬。
            if pictureInPicture.isActive || pictureInPicture.isStarting { return }
            NSLayoutConstraint.deactivate(inlineVideoConstraints)
            NSLayoutConstraint.deactivate(navVideoConstraints)
            inlineVideoConstraints = []
            navVideoConstraints = []
            host.addSubview(videoSurface)
            videoSurface.translatesAutoresizingMaskIntoConstraints = false
            homePreviewConstraints = [
                videoSurface.leadingAnchor.constraint(equalTo: host.leadingAnchor),
                videoSurface.trailingAnchor.constraint(equalTo: host.trailingAnchor),
                videoSurface.topAnchor.constraint(equalTo: host.topAnchor),
                videoSurface.bottomAnchor.constraint(equalTo: host.bottomAnchor)
            ]
            NSLayoutConstraint.activate(homePreviewConstraints)
        } else {
            host.isHidden = true
            guard videoSurface.superview === host else { return }
            if pictureInPicture.isActive || pictureInPicture.isStarting { return }
            NSLayoutConstraint.deactivate(homePreviewConstraints)
            homePreviewConstraints = []
            restoreInlineVideoSurface()
        }
    }

    private func attachVideoToNav() {
        homePreviewHost?.isHidden = true
        if pictureInPicture.isActive || pictureInPicture.isStarting { return }
        detachVideoSurface()
        navVideoContainer.addSubview(videoSurface)
        videoSurface.translatesAutoresizingMaskIntoConstraints = false
        navVideoConstraints = [
            videoSurface.leadingAnchor.constraint(equalTo: navVideoContainer.leadingAnchor),
            videoSurface.trailingAnchor.constraint(equalTo: navVideoContainer.trailingAnchor),
            videoSurface.topAnchor.constraint(equalTo: navVideoContainer.topAnchor),
            videoSurface.bottomAnchor.constraint(equalTo: navVideoContainer.bottomAnchor)
        ]
        NSLayoutConstraint.activate(navVideoConstraints)
        navVideoContainer.bringSubviewToFront(navPlaceholder)
        navPlaceholder.isHidden = true
        if let bar = homeTabBar { view.bringSubviewToFront(bar) }
    }

    private func restoreVideoSurface() {
        if navTabActive { attachVideoToNav() } else { restoreInlineVideoSurface() }
        syncHomePreviewSurface()
    }

    /// 车灯：启动成功后先双闪两下再常亮，常亮时带轻微呼吸；没连上/停止就灭。
    /// 状态行：圆形粉色图标 + 标题 + 右侧状态胶囊
    private func glassStatusRow(symbol: String, title: String, subtitle: UILabel? = nil,
                                badge: StatusBadge) -> UIView {
        let iconBubble = UIView()
        iconBubble.translatesAutoresizingMaskIntoConstraints = false
        iconBubble.backgroundColor = ThemeStore.current.iconBubble
        iconBubble.layer.cornerRadius = 14
        iconBubble.layer.cornerCurve = .continuous
        NSLayoutConstraint.activate([
            iconBubble.widthAnchor.constraint(equalToConstant: 28),
            iconBubble.heightAnchor.constraint(equalToConstant: 28)
        ])
        let icon = UIImageView(image: UIImage(systemName: symbol,
                                              withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)))
        icon.tintColor = .white
        icon.contentMode = .scaleAspectFit
        icon.translatesAutoresizingMaskIntoConstraints = false
        iconBubble.addSubview(icon)
        NSLayoutConstraint.activate([
            icon.centerXAnchor.constraint(equalTo: iconBubble.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: iconBubble.centerYAnchor)
        ])
        let label = UILabel()
        label.text = title
        label.font = .systemFont(ofSize: 13.5, weight: .medium)
        label.textColor = Self.homeInk.withAlphaComponent(0.88)
        homeStatusLabels.append(label)
        homeStatusIcons.append(iconBubble)
        label.numberOfLines = 1
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.78
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // 有副标题（Wi-Fi 名称）时标题与名称竖排，显示在左侧
        let textBlock = UIStackView()
        textBlock.axis = .vertical
        textBlock.spacing = 2
        textBlock.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textBlock.addArrangedSubview(label)
        if let subtitle { textBlock.addArrangedSubview(subtitle) }
        let spacer = UIView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let row = UIStackView(arrangedSubviews: [iconBubble, textBlock, spacer, badge])
        row.axis = .horizontal; row.alignment = .center; row.spacing = 10
        row.isLayoutMarginsRelativeArrangement = true
        row.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 9, leading: 0, bottom: 9, trailing: 0)
        return row
    }

    private static func hairLine() -> UIView {
        let line = UIView()
        line.translatesAutoresizingMaskIntoConstraints = false
        line.backgroundColor = UIColor.white.withAlphaComponent(0.45)
        line.heightAnchor.constraint(equalToConstant: 0.8).isActive = true
        return line
    }

    private func setHeadlights(_ on: Bool) {
        // 车灯：没连上就是暗的（没有流光），连上以后车旁那几条流光淡入，断开淡出。
        // 不再做闪光，避免一下亮起来太突兀。
        guard let lit = homeCarLit, (lit.alpha > 0) != on else { return }
        UIView.animate(withDuration: on ? 0.6 : 0.35,
                       delay: 0,
                       options: [.beginFromCurrentState, .curveEaseInOut]) {
            lit.alpha = on ? 1 : 0
        }
    }

    /// 主页状态：主页未连接 / 熊猫 8 寸未连接 / 已连接；点：灰＝没连，绿＝连上。
    private func refreshHomeStatus() {
        defer { syncStatusBadges() }
        startCaption.text = running ? CWL("停止投屏") : CWL("启动投屏")
        inlineVideoContainer.isHidden = false
        // 还没收到画面时先喂一张占位帧，画中画才不会因为「没预览」被系统拒绝
        if running, !displayedVideo { videoSurface.primeWithPlaceholder(pipPlaceholderImage) }
        if outputMode != .panda {
            // 非车机模式也走同一套文案，避免出现「准备就绪」这种第四种状态
            if !running {
                statusLabel.text = CWL("未连接")
                homeStatusDot?.tintColor = Self.idleDot
            } else if displayedVideo {
                statusLabel.text = CWL("已连接")
                homeStatusDot?.tintColor = Self.connectedDot
            } else {
                statusLabel.text = CWL("熊猫 MINI 未连接")
                homeStatusDot?.tintColor = Self.idleDot
            }
            setHeadlights(running && displayedVideo)
            return
        }
        guard outputMode == .panda else {
            homeStatusDot?.tintColor = running ? Self.connectedDot : Self.idleDot
            return
        }
        if !running {
            statusLabel.text = CWL("未连接")
            homeStatusDot?.tintColor = Self.idleDot
            setHeadlights(false)
        } else if pandaHeadUnitConnected || displayedVideo {
            // 只要车机画面在推，就算连上了（有些车机不回报「仪表已连接」这句话）
            statusLabel.text = CWL("已连接")
            homeStatusDot?.tintColor = Self.connectedDot
            setHeadlights(true)
        } else {
            statusLabel.text = CWL("熊猫 MINI 未连接")
            homeStatusDot?.tintColor = Self.idleDot
            setHeadlights(false)
        }
    }
    /// 本机 Wi-Fi（en0）有没有 IPv4 地址：车机热点即使没外网，这里也是通的
    private var wifiHasAddress: Bool {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return false }
        defer { freeifaddrs(addrs) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let ptr = cursor {
            let ifa = ptr.pointee
            if let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
               String(cString: ifa.ifa_name) == "en0" {
                return true
            }
            cursor = ifa.ifa_next
        }
        return false
    }

    /// 把状态文案同步到玻璃卡片右侧的两颗胶囊上
    private func syncStatusBadges() {
        let text = statusLabel.text ?? CWL("未连接")
        pandaBadge?.set(on: text == CWL("已连接"), text: text)
        // Wi-Fi：车机热点通常没有外网，系统会把它判成 unsatisfied；本机当热点（车机反连）时
        // NWPath 也看不到 station 链路。所以除了 NWPath，再补两条：en0 有地址、或画面已经在推。
        let sessionUp = running && (pandaHeadUnitConnected || displayedVideo)
        let wifiOn = wifiPathMonitor.currentPath.status == .satisfied || wifiHasAddress || sessionUp
        wifiBadge?.set(on: wifiOn, text: wifiOn ? CWL("已连接") : CWL("未连接"))
        // Wi-Fi 名称显示在标题下面，只显示真正读到的名字（读不到就空着，不拿车机热点名顶替）
        if wifiOn, let name = homeWiFiName {
            homeWiFiLabel?.text = name
            homeWiFiLabel?.isHidden = false
        } else {
            homeWiFiLabel?.text = nil
            homeWiFiLabel?.isHidden = true
        }
        homeStartPill?.setPillTitle(running ? CWL("停止本机 CarPlay") : CWL("启动本机 CarPlay"))
    }

    struct DisplayPlan: Equatable {
        var width: Int; var height: Int; var fps: Int; var codec: VideoCodec; var iconWidthMM: Int
    }
    /// Local frames were dropped in the background; the display needs a new keyframe on return.
    private var skippedLocalVideo = false
    /// The session survives backgrounding through PiP or the silent keep-alive audio.
    private var canRunInBackground: Bool { keepAlive.isRunning || pictureInPicture.canKeepSessionInBackground }
    private let fullscreenButton = UIButton(type: .system)
    private let videoActions = UIStackView()
    private let passwordStatus = StatusLabel()
    private var videoHeight: NSLayoutConstraint!
    /// 首页车图上的实时画面容器：连上 CarPlay 后把 videoSurface 搬进来。
    private weak var homePreviewHost: UIView?
    private weak var homeCarAspectView: UIView?
    private var homeCarAspect: NSLayoutConstraint?
    /// 首页小窗固定按车机协商的 1024×500 摆，不跟解码尺寸跳。
    private var homePreviewAspect: CGFloat = 1024.0 / 500.0
    private var homePreviewConstraints: [NSLayoutConstraint] = []
    private var fullscreenContainer: UIView?
    private var fullscreenConstraints: [NSLayoutConstraint] = []
    private var sessionHasVehicleButton = false
    private weak var fullscreenExitButton: UIButton?
    private var fullscreenFadeTimer: Timer?
    override var prefersStatusBarHidden: Bool { fullscreenContainer != nil }
    override var prefersHomeIndicatorAutoHidden: Bool { fullscreenContainer != nil }
    private var displayedVideo = false
    private var identity: AccessoryIdentity?
    private var running = false
    /// 起流时拿到的运行时凭证，逐帧校验用；不是布尔开关，伪造需要会话密钥 + 设备标识。
    /// 运行中车机蓝牙是否已从音频路由里消失（用于去重日志）。
    private var bluetoothAudioLost = false
    private var checkingForUpdates = false
    private var updateCheckTask: Task<Void, Never>?
    private var updateDownloader: UpdateDownloader?
    private var updateProgressAlert: UIAlertController?
    private weak var updateSheet: UIViewController?
    private var updateSheetAutomatic = false
    private static let projectURL = URL(string: "https://github.com/CuiQiang0328/PandaCarPlay")!
    private static let releasesURL = projectURL.appendingPathComponent("releases")
    private static let authorURL = URL(string: "https://v.douyin.com/x64M2NbYj0A/")!
    private var lines: [String] = []
    /// 断链/崩溃/失败这类关键行不参与环形淘汰，永远留在导出里。
    private var keyLines: [String] = []
    private var lastLogAt: TimeInterval = 0
    private var launchedTransportTest = false
    private var sessionStartedAt: Date?
    private var memoryWatch: DispatchSourceTimer?
    private var peakFootprintMB: Int = 0
    private var didAutoLaunch = false
    private var didAutoCheckUpdates = false

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !running { modeChanged() }
        // 「打开 App 就自动开投」已按需求关闭：进软件不再自动启动 CarPlay，
        // 必须手动点「启动 CarPlay」，或从桌面/锁屏小组件、控制中心点「开始连接」。
        didAutoLaunch = true
        // 每次打开 App 跑一次更新检测：安静查，只有真的存在更高构建才弹一次提示；
        // 用户关过一次（不再提示）就记住这个构建号，以后打开不再打扰。
        if !didAutoCheckUpdates {
            didAutoCheckUpdates = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, !self.running, self.presentedViewController == nil else { return }
                self.checkForUpdatesSimple(silent: true)
            }
        }
        #if DEBUG
        if !launchedTransportTest, ProcessInfo.processInfo.arguments.contains("--test-same-device-transport") {
            launchedTransportTest = true
            revealSettings()
            testSameDeviceTransport()
        } else if !launchedTransportTest, ProcessInfo.processInfo.arguments.contains("--test-local-transport") {
            launchedTransportTest = true
            modeControl.selectedSegmentIndex = 1; modeChanged(); toggleReceiver()
        } else if !launchedTransportTest, let index = ProcessInfo.processInfo.arguments.firstIndex(of: "--open-settings") {
            // Screenshots: --open-settings [display|screens|wifi|presets|vehicle|sound|output|web|log|lab|about|usage]
            launchedTransportTest = true
            revealSettings()
            let arguments = ProcessInfo.processInfo.arguments
            let pages: [String: () -> UIViewController] = [
                "display": displayPage, "screens": screensPage, "wifi": wifiPage, "presets": presetsPage,
                "vehicle": vehiclePage, "sound": soundPage, "output": headUnitPage,
                "web": headUnitPage, "log": logPage, "lab": diagnosticsPage, "about": supportAuthorPage,
                "usage": usagePage, "updates": supportAuthorPage, "https": httpsSettingsPage,
                ]
            if arguments.indices.contains(index + 1), let make = pages[arguments[index + 1]] {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                    self?.settingsNavigation?.pushViewController(make(), animated: false)
                    if arguments[index + 1] == "updates" { self?.checkForUpdates() }
                }
            } else if arguments.indices.contains(index + 1), arguments[index + 1] == "history" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                    self?.showVersionHistory()
                }
            }
        }
        #endif
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // 设计稿没有系统导航栏，主页整屏自绘
        navigationController?.setNavigationBarHidden(true, animated: false)
    }

    /// 每 2 秒看一眼：CarPlay 模式下标了「该自动恢复」但会话没在跑，就立刻拉起来。
    /// 用来兜住 onFailure 根本没回调的情况（进程被挂起、系统直接掐链路）。
    @objc private func checkSessionRecovery() {
        // 每 2 秒顺带纠一次状态栏：画中画确实在跑、但状态还挂着「画中画未开启」时刷回正常文案。
        if running, pictureInPicture.isActive,
           statusLabel.text == CWL("画中画未开启，可点「画中画」重试") {
            refreshHomeStatus()
        }
        // 人在输密码/开着设置页时不许后台动作：一收键盘就没法把预设填完。
        guard !isTypingInField, presentedViewController == nil else { return }
        guard running == false, wantsAutoRecovery, !restartingAutomatically else { return }
        guard modeControl.selectedSegmentIndex == 1 else { return }
        guard autoRestartAttempt == 0 else { return }
        startRecovery(reason: CWL("会话看门狗：CarPlay 没在跑"))
    }

    /// 读当前手机连着的 Wi-Fi 名称。iOS 只有两条路：NEHotspotNetwork（要定位权限）
    /// 和老接口 CNCopyCurrentNetworkInfo（要「访问 Wi-Fi 信息」授权）。两条都试一遍，
    /// 都拿不到就留空显示「已连接」——绝不拿存着的车机热点名顶替，那样会显示成错的网。
    private func refreshHomeWiFiName() {
        if locationManager.authorizationStatus == .notDetermined {
            locationManager.requestWhenInUseAuthorization()
            return
        }
        NEHotspotNetwork.fetchCurrent { [weak self] network in
            DispatchQueue.main.async {
                guard let self else { return }
                if let ssid = network?.ssid, !ssid.isEmpty {
                    self.applyHomeWiFiName(ssid, source: "NEHotspotNetwork")
                } else {
                    self.applyHomeWiFiName(self.legacyWiFiSSID(), source: "CNCopy")
                }
            }
        }
    }

    /// 老接口兜底：有些签名带「访问 Wi-Fi 信息」但 NEHotspotNetwork 不给结果。
    private func legacyWiFiSSID() -> String? {
        guard let interfaces = CNCopySupportedInterfaces() as? [String] else { return nil }
        for name in interfaces {
            guard let info = CNCopyCurrentNetworkInfo(name as CFString) as? [String: Any],
                  let ssid = info[kCNNetworkInfoKeySSID as String] as? String, !ssid.isEmpty else { continue }
            return ssid
        }
        return nil
    }

    private func applyHomeWiFiName(_ name: String?, source: String) {
        guard name != homeWiFiName else { return }
        homeWiFiName = name
        log(name.map { "当前 Wi-Fi：\($0)（\(source)）" }
            ?? "读不到当前 Wi-Fi 名称（多半是没给定位权限，或签名没带「访问 Wi-Fi 信息」）")
        syncStatusBadges()
    }

    // MARK: - 主页直接切 Wi-Fi

    @objc private func openWiFiSwitcher() {
        view.endEditing(true)
        WiFiSwitcher.shared.currentSSID { [weak self] current in
            DispatchQueue.main.async { self?.showWiFiSwitcher(current: current) }
        }
    }

    /// 手机系统已经连上车机热点（GEELY 开头）时，App 不需要再要 Wi-Fi 密码。
    /// 那个密码只在「App 要自己去连/自建网络」时才用；系统已经连上，再逼用户填一遍
    /// 只会让自动连接一直卡在"请输入 Wi-Fi 密码"上反复空转。
    private var joinedCarHotspot: Bool {
        let name = (homeWiFiName ?? "").trimmingCharacters(in: .whitespaces)
        return !name.isEmpty && name.uppercased().hasPrefix("GEELY")
    }

    /// 启动前确认当前连着的是车机热点（GEELY 开头）。
    /// 读不到网络名（签名没有 Wi-Fi 信息权限）时按放行处理，否则整台手机都用不了。
    private func guardCarHotspot(_ proceed: @escaping () -> Void) {
        let cached = (homeWiFiName ?? "").trimmingCharacters(in: .whitespaces)
        if !cached.isEmpty {
            finishHotspotCheck(name: cached, proceed: proceed)
            return
        }
        WiFiSwitcher.shared.currentSSID { [weak self] current in
            DispatchQueue.main.async {
                guard let self else { return }
                self.finishHotspotCheck(name: (current ?? "").trimmingCharacters(in: .whitespaces), proceed: proceed)
            }
        }
    }

    private func finishHotspotCheck(name: String, proceed: @escaping () -> Void) {
        // 放开 GEELY 热点前缀硬校验：车机热点名字可以是任意自定义 SSID，
        // 只要车机 10930/10922 能探测到就允许启动，避免把非 GEELY 名字拦下。
        log(CWL("跳过车机热点名称校验（当前网络：{1}），由车机探测决定是否可连", [name]))
        proceed()
    }

    private func showWiFiSwitcher(current: String?) {
        // 只列设置里存好的 Wi-Fi 预设，点一下就换，别的入口一律不给。
        let presets = WiFiPresetStore.presets()
        let selectedSSID = WiFiPresetStore.selected()?.ssid
        let liveName = (current?.isEmpty == false) ? current : nil
        let choices = presets.map { preset -> WiFiSwitcherSheet.Choice in
            let isCurrent: Bool
            if let liveName {
                isCurrent = preset.ssid == liveName
            } else {
                isCurrent = preset.ssid == selectedSSID
            }
            return WiFiSwitcherSheet.Choice(ssid: preset.ssid, isCurrent: isCurrent)
        }
        let sheet = WiFiSwitcherSheet()
        sheet.choices = choices
        sheet.hint = choices.isEmpty ? CWL("还没有预设网络，先在下面的「管理 Wi-Fi 预设…」里加一个。") : nil
        sheet.onPick = { [weak self] ssid in
            self?.switchWiFi(to: ssid, password: nil)
        }
        sheet.onManage = { [weak self] in
            guard let self else { return }
            self.revealSettings()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                self.settingsNavigation?.pushViewController(self.presetsPage(), animated: true)
            }
        }
        sheet.modalPresentationStyle = .overFullScreen
        present(sheet, animated: false)
    }

    /// 切网络：签名允许就直接让系统切换，全程留在 App 内。
    private func switchWiFi(to ssid: String, password: String?) {
        let name = ssid.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        let stored = password ?? ((try? WiFiCredentials.password(for: name)) ?? nil)
        if WiFiPresetStore.presets().contains(where: { $0.ssid == name }) {
            WiFiPresetStore.select(name)
        }
        statusLabel.text = CWL("正在切换到 {1}…", [name])
        WiFiSwitcher.shared.join(ssid: name, password: stored) { [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case .joined, .alreadyJoined:
                WiFiSwitcher.shared.remember(ssid: name)
                if let stored, !stored.isEmpty { try? WiFiCredentials.save(stored, for: name) }
                self.log(CWL("已在 App 内切到 Wi-Fi：{1}", [name]))
                self.statusLabel.text = CWL("已切到 {1}", [name])
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                    self?.refreshHomeWiFiName()
                    self?.refreshNetworkAddresses()
                }
            case .needsSystemSettings(let reason):
                // 不给「跳系统设置」的入口：这个签名就是切不了，如实告知并把名字复制好。
                self.log(CWL("App 内切 Wi-Fi 失败：{1}", [reason]))
                self.statusLabel.text = CWL("未能切换到 {1}", [name])
                UIPasteboard.general.string = name
                let alert = UIAlertController(title: CWL("没能切换 Wi-Fi"),
                                              message: CWL("当前签名不允许 App 直接改 Wi-Fi（需要「热点配置」能力）。网络名已复制到剪贴板。"),
                                              preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: CWL("好"), style: .cancel))
                self.present(alert, animated: true)
            }
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = CWL("车机互联")
        navigationItem.largeTitleDisplayMode = .never
        view.backgroundColor = Self.homeNavy
        // 背景：纯色 + 棱角折面（设计稿那种一整块粉色，顶上山脊折线）
        let backdrop = FacetBackdropView()
        homeBackdrop = backdrop
        backdrop.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(backdrop, at: 0)
        NSLayoutConstraint.activate([
            backdrop.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            backdrop.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            backdrop.topAnchor.constraint(equalTo: view.topAnchor),
            backdrop.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        let bar = UINavigationBarAppearance()
        bar.configureWithOpaqueBackground()
        bar.backgroundColor = Self.homeNavy
        bar.shadowColor = .clear
        bar.titleTextAttributes = [.foregroundColor: Self.homeText]
        navigationItem.standardAppearance = bar
        navigationItem.scrollEdgeAppearance = bar
        navigationItem.rightBarButtonItem = UIBarButtonItem(image: UIImage(systemName: "gearshape.fill"), style: .plain, target: self, action: #selector(toggleSettings))
        navigationItem.rightBarButtonItem?.tintColor = Self.homeSecondary
        navigationItem.rightBarButtonItem?.accessibilityLabel = CWL("设置")
        locationManager.delegate = self
        heading.font = .systemFont(ofSize: 34, weight: .bold)
        heading.textColor = Self.homeText
        heading.numberOfLines = 0

        explanation.font = .preferredFont(forTextStyle: .subheadline); explanation.textColor = Self.homeSecondary; explanation.numberOfLines = 0
        [heading, explanation, statusLabel, connectionHelp, networkSummary].forEach { $0.adjustsFontForContentSizeCategory = true; $0.lineBreakMode = .byWordWrapping }
        statusLabel.font = .preferredFont(forTextStyle: .headline); statusLabel.numberOfLines = 0
        statusLabel.textColor = Self.homeText
        let savedName = UserDefaults.standard.string(forKey: "receiverName")
        // Earlier default names follow the rename; a name the user typed is kept.
        let legacyDefaults: Set<String> = ["TDS Car Kit", "CarPlays", "CarWithin", "guodutongxun"]
        nameField.text = savedName.map { legacyDefaults.contains($0) ? "熊猫" : $0 } ?? "熊猫"
        ipField.text = ReceiverConfiguration.localIPv4Addresses().first
        let selectedPreset = WiFiPresetStore.selected()
        ssidField.text = selectedPreset?.ssid ?? UserDefaults.standard.string(forKey: "wifiSSID")
        ssidField.addTarget(self, action: #selector(networkNameChanged), for: .editingChanged)
        ssidField.addTarget(self, action: #selector(loadWiFiPassword), for: .editingDidEnd)
        channelField.text = String(Int(selectedPreset?.channel ?? UInt8(UserDefaults.standard.object(forKey: "wifiChannel") as? Int ?? 36)))
        openNetworkSwitch.isOn = selectedPreset?.isOpen ?? false
        channelField.keyboardType = .numberPad
        channelField.placeholder = CWL("默认 36，一般无需修改")
        bluetoothSetupSwitch.addTarget(self, action: #selector(modeChanged), for: .valueChanged)
        modeControl.selectedSegmentIndex = UIDevice.current.userInterfaceIdiom == .phone ? 1 : 0
        modeControl.isHidden = UIDevice.current.userInterfaceIdiom == .phone
        modeControl.setEnabled(UIDevice.current.userInterfaceIdiom == .phone, forSegmentAt: 1)
        modeControl.setEnabled(UIDevice.current.userInterfaceIdiom == .phone, forSegmentAt: 2)
        modeControl.addTarget(self, action: #selector(modeChanged), for: .valueChanged)
        connectionHelp.font = .preferredFont(forTextStyle: .footnote)
        connectionHelp.textColor = Self.homeSecondary; connectionHelp.numberOfLines = 0
        receiverPicker.configuration = .bordered(); receiverPicker.showsMenuAsPrimaryAction = true
        // 顶部药丸：熊猫头像 + 名字，右上角齿轮（设计稿的玻璃胶囊）
        // 注意：不能用 heading（它被 modeChanged 拿去当 38pt 的大标题）
        let titleLabel = UILabel()
        titleLabel.text = CWL("Panda")
        titleLabel.font = .systemFont(ofSize: 17, weight: .semibold)
        titleLabel.textColor = Self.homeInk
        titleLabel.numberOfLines = 1
        titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        homeTitleLabel = titleLabel

        let avatarBubble = UIView()
        avatarBubble.translatesAutoresizingMaskIntoConstraints = false
        avatarBubble.backgroundColor = UIColor.white.withAlphaComponent(0.94)
        avatarBubble.layer.cornerRadius = 17
        avatarBubble.layer.cornerCurve = .continuous
        NSLayoutConstraint.activate([
            avatarBubble.widthAnchor.constraint(equalToConstant: 34),
            avatarBubble.heightAnchor.constraint(equalToConstant: 34)
        ])
        let avatarImage = UIImageView(image: UIImage(named: "HomePandaAvatar"))
        avatarImage.contentMode = .scaleAspectFill
        avatarImage.clipsToBounds = true
        avatarImage.layer.cornerRadius = 15
        avatarImage.translatesAutoresizingMaskIntoConstraints = false
        avatarBubble.addSubview(avatarImage)
        NSLayoutConstraint.activate([
            avatarImage.centerXAnchor.constraint(equalTo: avatarBubble.centerXAnchor),
            avatarImage.centerYAnchor.constraint(equalTo: avatarBubble.centerYAnchor),
            avatarImage.widthAnchor.constraint(equalToConstant: 30),
            avatarImage.heightAnchor.constraint(equalToConstant: 30)
        ])

        let titlePill = GlassCard(radius: 23, fill: 0.34)
        let titleRow = UIStackView(arrangedSubviews: [avatarBubble, titleLabel])
        titleRow.axis = .horizontal; titleRow.alignment = .center; titleRow.spacing = 9
        titleRow.translatesAutoresizingMaskIntoConstraints = false
        titlePill.addSubview(titleRow)
        NSLayoutConstraint.activate([
            titleRow.leadingAnchor.constraint(equalTo: titlePill.leadingAnchor, constant: 6),
            titleRow.trailingAnchor.constraint(equalTo: titlePill.trailingAnchor, constant: -16),
            titleRow.topAnchor.constraint(equalTo: titlePill.topAnchor, constant: 5),
            titleRow.bottomAnchor.constraint(equalTo: titlePill.bottomAnchor, constant: -5)
        ])
        // 右上角不放设置了（设置走底栏），这里改成主题切换：樱花粉 ↔ 竹叶青
        let themeButton = GlassIconButton(symbol: "leaf.fill")
        themeButton.setSymbol(ThemeStore.current.toggleSymbol, tint: ThemeStore.current.toggleTint)
        themeButton.accessibilityLabel = CWL("切换主题")
        themeButton.addTarget(self, action: #selector(toggleTheme), for: .touchUpInside)
        homeThemeButton = themeButton
        let spacer = UIView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let headerRow = UIStackView(arrangedSubviews: [titlePill, spacer, themeButton])
        headerRow.axis = .horizontal; headerRow.alignment = .center; headerRow.spacing = 12

        // 车卡：设计稿那张樱花湖畔的玻璃卡片，点一下进全屏预览
        // 底层是「车灯不亮」的车卡，上层盖一张带流光的同款车卡；连接成功后上层淡入
        let carView = UIImageView(image: UIImage(named: ThemeStore.current.carIdleImageName))
        carView.contentMode = .scaleAspectFill
        carView.clipsToBounds = true
        carView.layer.cornerRadius = 30
        carView.layer.cornerCurve = .continuous
        carView.translatesAutoresizingMaskIntoConstraints = false
        carView.isUserInteractionEnabled = false
        homeCarOff = carView

        let carLit = UIImageView(image: UIImage(named: ThemeStore.current.carImageName))
        carLit.contentMode = .scaleAspectFill
        carLit.clipsToBounds = true
        carLit.layer.cornerRadius = 30
        carLit.layer.cornerCurve = .continuous
        carLit.translatesAutoresizingMaskIntoConstraints = false
        carLit.isUserInteractionEnabled = false
        carLit.alpha = 0
        homeCarLit = carLit

        let carCard = GlassCard(radius: 34, fill: 0.20)
        // 不再点了放大：连上以后车图里就是实时画面，手指直接在上面滑动/点按操作 CarPlay。
        carCard.addSubview(carView)
        carCard.addSubview(carLit)
        // 连上以后在车图这一块显示实时画面；没连上整块隐藏，卡片还是那张车图。
        let previewHost = UIView()
        previewHost.translatesAutoresizingMaskIntoConstraints = false
        previewHost.backgroundColor = .black
        previewHost.layer.cornerRadius = 30
        previewHost.layer.cornerCurve = .continuous
        previewHost.clipsToBounds = true
        previewHost.isHidden = true
        // 触摸要能落到里面的显示层上，直接操作车机
        previewHost.isUserInteractionEnabled = true
        carCard.addSubview(previewHost)
        homePreviewHost = previewHost
        homeCarAspectView = carView
        let carAspect = carView.heightAnchor.constraint(equalTo: carView.widthAnchor, multiplier: 0.60)
        carAspect.isActive = true
        homeCarAspect = carAspect
        NSLayoutConstraint.activate([
            previewHost.leadingAnchor.constraint(equalTo: carView.leadingAnchor),
            previewHost.trailingAnchor.constraint(equalTo: carView.trailingAnchor),
            previewHost.topAnchor.constraint(equalTo: carView.topAnchor),
            previewHost.bottomAnchor.constraint(equalTo: carView.bottomAnchor)
        ])
        NSLayoutConstraint.activate([
            carView.leadingAnchor.constraint(equalTo: carCard.leadingAnchor, constant: 6),
            carView.trailingAnchor.constraint(equalTo: carCard.trailingAnchor, constant: -6),
            carView.topAnchor.constraint(equalTo: carCard.topAnchor, constant: 6),
            carView.bottomAnchor.constraint(equalTo: carCard.bottomAnchor, constant: -6),
            carLit.leadingAnchor.constraint(equalTo: carView.leadingAnchor),
            carLit.trailingAnchor.constraint(equalTo: carView.trailingAnchor),
            carLit.topAnchor.constraint(equalTo: carView.topAnchor),
            carLit.bottomAnchor.constraint(equalTo: carView.bottomAnchor)
        ])

        // 连接状态：两行玻璃小卡（CarPlay / Wi-Fi）
        let carPlayBadge = StatusBadge()
        pandaBadge = carPlayBadge
        let wifiBadgeView = StatusBadge()
        wifiBadge = wifiBadgeView
        let carPlayRow = glassStatusRow(symbol: "car.fill", title: CWL("熊猫车机互联 CarPlay 连接"),
                                        badge: carPlayBadge)
        let wifiNameLabel = UILabel()
        wifiNameLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        wifiNameLabel.textColor = ThemeStore.current.accent
        wifiNameLabel.numberOfLines = 1
        wifiNameLabel.adjustsFontSizeToFitWidth = true
        wifiNameLabel.minimumScaleFactor = 0.75
        wifiNameLabel.isHidden = true
        homeStatusLabels.append(wifiNameLabel)
        homeWiFiLabel = wifiNameLabel
        let wifiRow = glassStatusRow(symbol: "wifi", title: CWL("WiFi 连接"),
                                     subtitle: wifiNameLabel, badge: wifiBadgeView)
        // 整行可点：在 App 内直接换 Wi-Fi，不用去系统设置里翻。
        if let stack = wifiRow as? UIStackView {
            let chevron = UIImageView(image: UIImage(systemName: "chevron.right",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)))
            chevron.tintColor = Self.homeInk.withAlphaComponent(0.32)
            chevron.contentMode = .scaleAspectFit
            chevron.setContentHuggingPriority(.required, for: .horizontal)
            stack.insertArrangedSubview(chevron, at: max(0, stack.arrangedSubviews.count - 1))
        }
        wifiRow.isUserInteractionEnabled = true
        wifiRow.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(openWiFiSwitcher)))
        wifiRow.accessibilityLabel = CWL("切换 Wi-Fi")
        homeWiFiRow = wifiRow
        let statusStack = UIStackView(arrangedSubviews: [carPlayRow, Self.hairLine(), wifiRow])
        statusStack.axis = .vertical; statusStack.spacing = 0
        let statusCard = GlassCard(radius: 26, fill: 0.30)
        statusCard.addSubview(statusStack)
        statusStack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            statusStack.leadingAnchor.constraint(equalTo: statusCard.leadingAnchor, constant: 14),
            statusStack.trailingAnchor.constraint(equalTo: statusCard.trailingAnchor, constant: -14),
            statusStack.topAnchor.constraint(equalTo: statusCard.topAnchor, constant: 10),
            statusStack.bottomAnchor.constraint(equalTo: statusCard.bottomAnchor, constant: -10)
        ])
        // 状态文字仍然走原来那套逻辑（statusLabel），这里只是把它藏起来不重复显示
        statusLabel.isHidden = true

        // 大药丸：启动本机 CarPlay
        let startPill = PinkGlassButton()
        startPill.setPillTitle(CWL("启动本机 CarPlay"))
        startPill.addTarget(self, action: #selector(toggleReceiver), for: .touchUpInside)
        startPill.heightAnchor.constraint(equalToConstant: 62).isActive = true
        startPill.accessibilityLabel = CWL("启动本机 CarPlay")
        if var pillConfig = startPill.configuration {
            pillConfig.image = UIImage(systemName: "arrow.right",
                                       withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold))
            pillConfig.imagePlacement = .trailing
            pillConfig.imagePadding = 10
            startPill.configuration = pillConfig
        }
        homeStartPill = startPill

        let tagline = UILabel()
        tagline.text = CWL("智慧出行 · 与美好同行")
        tagline.numberOfLines = 0
        tagline.textAlignment = .center
        tagline.font = .systemFont(ofSize: 12, weight: .regular)
        tagline.textColor = Self.homeInk.withAlphaComponent(0.55)
        tagline.isHidden = true

        // 原来的连接说明/日志等收进「连接详情」，默认收起
        let advanced = UIStackView(arrangedSubviews: [explanation, startupHint, connectionHelp, receiverPicker, networkSummary])
        advanced.axis = .vertical; advanced.spacing = 12
        advanced.isHidden = true
        advanced.isLayoutMarginsRelativeArrangement = true
        advanced.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 12, leading: 24, bottom: 4, trailing: 24)
        advancedStack = advanced

        let advancedToggle = UIButton(type: .custom)
        let advTitle = UILabel()
        advTitle.text = CWL("连接详情")
        advTitle.font = .systemFont(ofSize: 14, weight: .semibold)
        advTitle.textColor = Self.homeInk.withAlphaComponent(0.82)
        advTitle.translatesAutoresizingMaskIntoConstraints = false
        advTitle.isUserInteractionEnabled = false
        homeAdvancedTitle = advTitle
        let advChevron = UIImageView(image: UIImage(systemName: "chevron.down",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)))
        advChevron.tintColor = Self.homeInk.withAlphaComponent(0.55)
        advChevron.contentMode = .scaleAspectFit
        advChevron.translatesAutoresizingMaskIntoConstraints = false
        advChevron.isUserInteractionEnabled = false
        homeAdvancedChevron = advChevron
        advancedToggle.addSubview(advTitle)
        advancedToggle.addSubview(advChevron)
        NSLayoutConstraint.activate([
            advTitle.leadingAnchor.constraint(equalTo: advancedToggle.leadingAnchor, constant: 20),
            advTitle.centerYAnchor.constraint(equalTo: advancedToggle.centerYAnchor),
            advancedToggle.heightAnchor.constraint(equalToConstant: 48),
            advChevron.trailingAnchor.constraint(equalTo: advancedToggle.trailingAnchor, constant: -20),
            advChevron.centerYAnchor.constraint(equalTo: advancedToggle.centerYAnchor),
            advChevron.widthAnchor.constraint(equalToConstant: 14)
        ])
        advancedToggle.backgroundColor = UIColor.white.withAlphaComponent(0.30)
        advancedToggle.layer.cornerRadius = 26
        advancedToggle.layer.cornerCurve = .continuous
        advancedToggle.layer.borderWidth = 1
        advancedToggle.layer.borderColor = UIColor.white.withAlphaComponent(0.62).cgColor
        advancedToggle.addAction(UIAction { [weak self] _ in
            guard let self, let panel = self.advancedStack else { return }
            panel.isHidden.toggle()
            UIView.animate(withDuration: 0.26) {
                advChevron.transform = panel.isHidden ? .identity : CGAffineTransform(rotationAngle: .pi)
                self.view.layoutIfNeeded()
            }
        }, for: .touchUpInside)

        // 连接详情整块已按用户要求从首页撤掉：上面的说明/日志控件仍在，但不再挂进视图层级。
        let heroStack = UIStackView(arrangedSubviews: [headerRow, carCard, statusCard, startPill])
        heroStack.axis = .vertical; heroStack.spacing = 18
        heroStack.setCustomSpacing(20, after: headerRow)
        heroStack.isLayoutMarginsRelativeArrangement = true
        heroStack.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 10, leading: 20, bottom: 6, trailing: 20)
        heroStack.backgroundColor = .clear
        homeHeroStack = heroStack
        let stack = UIStackView(arrangedSubviews: [heroStack])
        configureSettingsControls()
        if #available(iOS 17.0, *) {
            registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _: UITraitCollection) in
                self.applyAppearance()
                self.applyHomeTheme()
            }
        }
        applyAppearance()
        refreshVideoOutputSummary()

        var startConfig = UIButton.Configuration.filled()
        startConfig.title = CWL("启动 CarPlay")
        startConfig.image = UIImage(systemName: "play.fill")
        startConfig.imagePadding = 10
        startConfig.cornerStyle = .capsule
        startConfig.baseBackgroundColor = Self.homeAccent
        startConfig.baseForegroundColor = Self.homeOnAccent
        startConfig.contentInsets = NSDirectionalEdgeInsets(top: 16, leading: 28, bottom: 16, trailing: 28)
        startButton.configuration = startConfig
        startButton.addTarget(self, action: #selector(toggleReceiver), for: .touchUpInside)
        startButton.isHidden = true

        let browserIcon = UIImageView(image: UIImage(systemName: "globe"))
        browserIcon.tintColor = .systemGreen; browserIcon.contentMode = .scaleAspectFit
        browserIcon.widthAnchor.constraint(equalToConstant: 22).isActive = true
        let browserTitle = UILabel(); browserTitle.text = CWL("局域网浏览器访问")
        browserTitle.font = .preferredFont(forTextStyle: .headline); browserTitle.adjustsFontForContentSizeCategory = true
        let browserHeader = UIStackView(arrangedSubviews: [browserIcon, browserTitle])
        browserHeader.spacing = 8; browserHeader.alignment = .center
        browserURLLabel.font = .monospacedSystemFont(ofSize: 15, weight: .semibold)
        browserURLLabel.adjustsFontSizeToFitWidth = true; browserURLLabel.minimumScaleFactor = 0.65
        browserURLLabel.textColor = .label
        browserViewersLabel.font = .preferredFont(forTextStyle: .footnote); browserViewersLabel.textColor = .secondaryLabel
        browserViewersLabel.numberOfLines = 0
        browserCopyButton.configuration = .tinted()
        browserCopyButton.configuration?.image = UIImage(systemName: "doc.on.doc")
        browserCopyButton.configuration?.imagePadding = 6
        browserCopyButton.setTitle(CWL("复制"), for: .normal)
        browserCopyButton.addTarget(self, action: #selector(copyVideoURL), for: .touchUpInside)
        browserCopyButton.setContentHuggingPriority(.required, for: .horizontal)
        browserCopyButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        let urlRow = UIStackView(arrangedSubviews: [browserURLLabel, browserCopyButton])
        urlRow.spacing = 10; urlRow.alignment = .center
        secureBrowserURLLabel.font = browserURLLabel.font
        secureBrowserURLLabel.adjustsFontSizeToFitWidth = true; secureBrowserURLLabel.minimumScaleFactor = 0.65
        secureBrowserCopyButton.configuration = .tinted()
        secureBrowserCopyButton.configuration?.image = UIImage(systemName: "doc.on.doc")
        secureBrowserCopyButton.configuration?.imagePadding = 6
        secureBrowserCopyButton.setTitle(CWL("复制"), for: .normal)
        secureBrowserCopyButton.addTarget(self, action: #selector(copySecureVideoURL), for: .touchUpInside)
        secureBrowserCopyButton.setContentHuggingPriority(.required, for: .horizontal)
        secureBrowserCopyButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        secureBrowserRow.addArrangedSubview(secureBrowserURLLabel)
        secureBrowserRow.addArrangedSubview(secureBrowserCopyButton)
        secureBrowserRow.spacing = 10; secureBrowserRow.alignment = .center
        var disclosure = UIButton.Configuration.plain()
        disclosure.title = CWL("HTTPS（低延迟）")
        disclosure.imagePlacement = .trailing
        disclosure.imagePadding = 6
        disclosure.contentInsets = .zero
        secureBrowserDisclosure.configuration = disclosure
        secureBrowserDisclosure.contentHorizontalAlignment = .leading
        secureBrowserDisclosure.addTarget(self, action: #selector(toggleHTTPSAddress), for: .touchUpInside)
        func caption(_ text: String) -> UILabel {
            let label = UILabel(); label.text = text
            label.font = .preferredFont(forTextStyle: .caption1); label.textColor = .secondaryLabel
            return label
        }
        browserCard.addArrangedSubview(browserHeader)
        browserCard.addArrangedSubview(caption(CWL("兼容模式（HTTP）")))
        browserCard.addArrangedSubview(urlRow)
        browserCard.addArrangedSubview(secureBrowserDisclosure)
        browserCard.addArrangedSubview(secureBrowserRow)
        browserCard.addArrangedSubview(browserViewersLabel)
        configureOutputCard(browserCard)
        configureConnectionCard(airPlayCard, title: CWL("AirPlay 连接"), symbol: "airplayvideo", color: .systemBlue,
            instructions: CWL("接收设备与 iPhone 连同一 Wi-Fi。启动 CarPlay 后，可在这里选择设备。"),
            status: airPlayCardStatus)
        let routeTitle = UILabel()
        routeTitle.text = CWL("选择 AirPlay 设备")
        routeTitle.font = .preferredFont(forTextStyle: .body)
        routeTitle.adjustsFontForContentSizeCategory = true
        routeTitle.numberOfLines = 0
        airPlayRoutePicker.prioritizesVideoDevices = true
        airPlayRoutePicker.tintColor = .systemBlue
        airPlayRoutePicker.activeTintColor = .systemGreen
        airPlayRoutePicker.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.1)
        airPlayRoutePicker.layer.cornerRadius = 14
        airPlayRoutePicker.accessibilityLabel = routeTitle.text
        routeTitle.isAccessibilityElement = false
        NSLayoutConstraint.activate([
            airPlayRoutePicker.widthAnchor.constraint(equalToConstant: 44),
            airPlayRoutePicker.heightAnchor.constraint(equalToConstant: 44)
        ])
        let routeRow = UIStackView(arrangedSubviews: [routeTitle, airPlayRoutePicker])
        routeRow.alignment = .center
        routeRow.spacing = 8
        airPlayCard.addArrangedSubview(routeRow)
        airPlayRetryButton.configuration = .tinted()
        airPlayRetryButton.configuration?.title = CWL("重试 AirPlay")
        airPlayRetryButton.addAction(UIAction { [weak self] _ in self?.retryAirPlayTransport() }, for: .touchUpInside)
        airPlayRetryButton.isHidden = true
        airPlayCard.addArrangedSubview(airPlayRetryButton)

        // 按用户要求：主页不再显示 CarPlay 镜像，只靠状态点（灰＝未连接，绿＝已连接）表示。
        inlineVideoContainer.isHidden = true
        inlineVideoContainer.clipsToBounds = true
        inlineVideoContainer.backgroundColor = Self.homeCard
        previewBackdrop.image = UIImage(named: "HomePreviewBG")
        previewBackdrop.contentMode = .scaleAspectFill
        previewBackdrop.clipsToBounds = true
        previewBackdrop.translatesAutoresizingMaskIntoConstraints = false
        inlineVideoContainer.addSubview(previewBackdrop)
        NSLayoutConstraint.activate([
            previewBackdrop.leadingAnchor.constraint(equalTo: inlineVideoContainer.leadingAnchor),
            previewBackdrop.trailingAnchor.constraint(equalTo: inlineVideoContainer.trailingAnchor),
            previewBackdrop.topAnchor.constraint(equalTo: inlineVideoContainer.topAnchor),
            previewBackdrop.bottomAnchor.constraint(equalTo: inlineVideoContainer.bottomAnchor)
        ])
        inlineVideoContainer.layer.cornerRadius = 20
        inlineVideoContainer.layer.cornerCurve = .continuous
        previewCover.contentMode = .scaleAspectFill
        previewCover.clipsToBounds = true
        previewCover.translatesAutoresizingMaskIntoConstraints = false
        inlineVideoContainer.addSubview(previewCover)
        NSLayoutConstraint.activate([
            previewCover.leadingAnchor.constraint(equalTo: inlineVideoContainer.leadingAnchor),
            previewCover.trailingAnchor.constraint(equalTo: inlineVideoContainer.trailingAnchor),
            previewCover.topAnchor.constraint(equalTo: inlineVideoContainer.topAnchor),
            previewCover.bottomAnchor.constraint(equalTo: inlineVideoContainer.bottomAnchor)
        ])
        updatePreviewCover()
        videoSurface.translatesAutoresizingMaskIntoConstraints = false
        restoreInlineVideoSurface()
        videoHeight = inlineVideoContainer.heightAnchor.constraint(equalTo: inlineVideoContainer.widthAnchor,
                                                                    multiplier: previewAspectHeight)
        videoHeight.priority = UILayoutPriority(997)
        videoHeight.isActive = true
        // 这块容器只当画中画的画面源用：必须留在窗口内、且是真实尺寸和真实比例。
        // 之前是 1×1 点、1:1，系统画中画就按 1:1 建窗，2:1 的画面缩在中间，下半截全黑。
        // 但又不能挪到屏幕外：图层不在屏上，系统直接拒绝启动画中画（实测 22:27 两次失败）。
        // 所以按屏幕宽度 × 画面比例铺开，压在最底层（后面就是首页背景和卡片，看不见它）。
        inlineVideoContainer.translatesAutoresizingMaskIntoConstraints = false
        inlineVideoContainer.isHidden = false
        inlineVideoContainer.isUserInteractionEnabled = false
        view.insertSubview(inlineVideoContainer, at: 0)
        NSLayoutConstraint.activate([
            inlineVideoContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            inlineVideoContainer.topAnchor.constraint(equalTo: view.topAnchor),
            inlineVideoContainer.widthAnchor.constraint(equalTo: view.widthAnchor)
        ])
        logView.isEditable = false; logView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        logView.backgroundColor = Self.homeCard
        logView.textColor = Self.dynamic(light: UIColor(red: 0.055, green: 0.102, blue: 0.169, alpha: 0.82),
                                                dark: UIColor.white.withAlphaComponent(0.85))
        logView.layer.cornerRadius = 16; logView.layer.cornerCurve = .continuous
        logView.layer.borderWidth = 1
        logView.layer.borderColor = Self.homeStroke.cgColor
        logView.heightAnchor.constraint(equalToConstant: 220).isActive = true
        applyHomeTheme()
        transportProbeButton.addTarget(self, action: #selector(testSameDeviceTransport), for: .touchUpInside)
        stack.axis = .vertical; stack.spacing = 16; stack.translatesAutoresizingMaskIntoConstraints = false
        let scroll = UIScrollView(); scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.keyboardDismissMode = .interactive
        scroll.panGestureRecognizer.require(toFail: videoSurface.touchOwnershipGestureRecognizer)
        homeScrollView = scroll
        view.addSubview(scroll); scroll.addSubview(stack)

        // 按设计稿收成三格：首页 / 导航 / 设置
        let tabBar = GlassCard(radius: 26, fill: 0.32)
        tabBar.layer.shadowOpacity = 0.16
        let tabRow = UIStackView()
        tabRow.axis = .horizontal
        tabRow.distribution = .fillEqually
        tabRow.translatesAutoresizingMaskIntoConstraints = false
        tabBar.addSubview(tabRow)
        view.addSubview(tabBar)
        homeTabBar = tabBar
        NSLayoutConstraint.activate([
            tabRow.leadingAnchor.constraint(equalTo: tabBar.leadingAnchor, constant: 8),
            tabRow.trailingAnchor.constraint(equalTo: tabBar.trailingAnchor, constant: -8),
            tabRow.topAnchor.constraint(equalTo: tabBar.topAnchor, constant: 6),
            tabRow.bottomAnchor.constraint(equalTo: tabBar.bottomAnchor, constant: -6),
            tabBar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            tabBar.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            tabBar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -6),
            tabBar.heightAnchor.constraint(equalToConstant: 64)
        ])
        // 底栏两格：左边「反馈」默认去仓库的 GitHub 议题页提问题，右边「设置」。
        // 原来的「本机画面」入口撤掉了（车卡点一下仍然能进全屏画面）。
        let tabSpecs: [(String, String, () -> Void)] = [
            ("exclamationmark.bubble.fill", CWL("反馈"), { [weak self] in self?.showFeedbackOptions() }),
            ("gearshape.fill", CWL("设置"), { [weak self] in self?.handleTab(.settings) })
        ]
        for (symbol, title, action) in tabSpecs {
            var config = UIButton.Configuration.plain()
            config.title = title
            config.image = UIImage(systemName: symbol,
                                   withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold))
            config.imagePlacement = .top
            config.imagePadding = 2
            config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var out = incoming
                out.font = UIFont.systemFont(ofSize: 11, weight: .medium)
                return out
            }
            config.baseForegroundColor = Self.homeSecondary
            config.contentInsets = NSDirectionalEdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0)
            let button = UIButton(configuration: config)
            button.titleLabel?.font = .systemFont(ofSize: 11, weight: .medium)
            button.addAction(UIAction { _ in action() }, for: .touchUpInside)
            tabRow.addArrangedSubview(button)
        }

        // 导航页：全屏竖版 CarPlay 画面（启动投屏后才出现画面）
        navVideoContainer.translatesAutoresizingMaskIntoConstraints = false
        navVideoContainer.backgroundColor = .black
        navVideoContainer.clipsToBounds = true
        navVideoContainer.isHidden = true
        view.addSubview(navVideoContainer)
        navPlaceholder.translatesAutoresizingMaskIntoConstraints = false
        navPlaceholder.font = .preferredFont(forTextStyle: .subheadline)
        navPlaceholder.textColor = UIColor.white.withAlphaComponent(0.72)
        navPlaceholder.textAlignment = .center
        navPlaceholder.numberOfLines = 0
        navPlaceholder.text = CWL("启动投屏后，这里显示 CarPlay 竖屏画面")
        navVideoContainer.addSubview(navPlaceholder)
        NSLayoutConstraint.activate([
            navVideoContainer.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            navVideoContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            navVideoContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            navVideoContainer.bottomAnchor.constraint(equalTo: tabBar.topAnchor),
            navPlaceholder.centerXAnchor.constraint(equalTo: navVideoContainer.centerXAnchor),
            navPlaceholder.centerYAnchor.constraint(equalTo: navVideoContainer.centerYAnchor),
            navPlaceholder.leadingAnchor.constraint(equalTo: navVideoContainer.leadingAnchor, constant: 32),
            navPlaceholder.trailingAnchor.constraint(equalTo: navVideoContainer.trailingAnchor, constant: -32)
        ])
        let navClose = UIButton(type: .system)
        navClose.translatesAutoresizingMaskIntoConstraints = false
        navClose.setImage(UIImage(systemName: "xmark",
                                  withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .bold)),
                          for: .normal)
        navClose.tintColor = .white
        navClose.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        navClose.layer.cornerRadius = 17
        navClose.addAction(UIAction { [weak self] _ in self?.handleTab(.home) }, for: .touchUpInside)
        navVideoContainer.addSubview(navClose)
        NSLayoutConstraint.activate([
            navClose.topAnchor.constraint(equalTo: navVideoContainer.topAnchor, constant: 12),
            navClose.leadingAnchor.constraint(equalTo: navVideoContainer.leadingAnchor, constant: 14),
            navClose.widthAnchor.constraint(equalToConstant: 34),
            navClose.heightAnchor.constraint(equalToConstant: 34)
        ])
        let preferredWidth = stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -48)
        preferredWidth.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor), scroll.bottomAnchor.constraint(equalTo: tabBar.topAnchor, constant: -8),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -24),
            stack.centerXAnchor.constraint(equalTo: scroll.frameLayoutGuide.centerXAnchor),
            preferredWidth, stack.widthAnchor.constraint(lessThanOrEqualTo: scroll.frameLayoutGuide.widthAnchor, constant: -48),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 720)
        ])
        receiver.onLog = { [weak self] in self?.log($0) }; bluetooth.onLog = { [weak self] in self?.log($0) }
        receiver.onControlConnected = { [weak self] in self?.sameDevice.didConnectControl() }
        receiver.onVideo = { [weak self] data, codec in
            guard let self, self.running else { return }
            self.lastSessionActivityAt = Date()
            if self.outputMode == .airPlay { self.airPlayLastVideoAt = ProcessInfo.processInfo.systemUptime }
            // Nothing local is visible in the background without PiP: save the decoding work.
            // The browser output is fed before this callback and keeps running.
            if UIApplication.shared.applicationState == .background && !self.pictureInPicture.canKeepSessionInBackground {
                self.skippedLocalVideo = true; return
            }
            do {
                try self.videoSurface.enqueue(accessUnit: data, codec: codec)
                if !self.displayedVideo {
                    self.displayedVideo = true
                    self.syncNavVideo()
                    self.updatePreviewCover()
                    self.refreshHomeStatus()
                    self.clearStartupHint()
                    self.networkStartupTask?.cancel()
                    self.networkStartupTask = nil
                    self.videoActions.isHidden = false; self.controlBar.isHidden = false
                    self.log(CWL("视频已送入本机显示层"))
                    if UIDevice.current.userInterfaceIdiom == .pad { self.showFullscreen() }
                    self.updatePictureInPicturePolicy()
                }
                self.pictureInPicture.sourceMayBeReady()
            } catch {
                self.statusLabel.text = CWL("视频显示异常")
                self.log(CWL("视频显示失败：{1}", [String(describing: error.localizedDescription)]))
            }
        }
        videoSurface.onLog = { [weak self] in self?.log($0) }
        videoSurface.onKeyframeNeeded = { [weak self] reason in
            guard let self else { return }
            // In the background without PiP nothing is drawn locally; asking for keyframes then
            // would only bloat the browser stream with repeated IDRs.
            guard UIApplication.shared.applicationState != .background || self.pictureInPicture.canKeepSessionInBackground else { return }
            self.receiver.requestKeyFrame(reason: reason)
        }
        videoSurface.onTouches = { [weak self] points in
            self?.receiver.touches(source: "local", points)
            self?.refreshFullscreenExitButton()
        }
        receiver.onPandaState = { [weak self] message in
            guard let self, self.running, self.outputMode == .panda else { return }
            self.updatePandaStatus(message)
        }
        receiver.onCfmotoStallRestart = { [weak self] reason in
            guard let self, self.running, self.modeControl.selectedSegmentIndex == 1 else { return }
            // 断画面不再先重连一次，直接关掉 CarPlay 再打开把画面拉起来。
            // 这里只留一个很短的防抖，避免同一次断链连着触发两遍重启。
            let now = Date()
            guard now.timeIntervalSince(self.lastPandaStallRestart) >= 5 else {
                self.log(CWL("断画面已在重启中，忽略重复触发"))
                return
            }
            // 坏环境（Siri 一直占着音频、源头一直没画面）里别每 3 秒重启一次，
            // 90 秒内最多自动拉 4 次，再不行就把控制权交回给人。
            if now.timeIntervalSince(self.stallRestartWindowStart) > 90 {
                self.stallRestartWindowStart = now
                self.stallRestartCount = 0
            }
            guard self.stallRestartCount < 4 else {
                self.log(CWL("90 秒内已自动恢复 4 次仍不稳，先不再自动重启：请在手机上结束 Siri/导航后点一次「启动 CarPlay」"))
                return
            }
            self.stallRestartCount += 1
            self.lastPandaStallRestart = now
            self.log(CWL("画面断联，不重试，直接关掉 CarPlay 再打开（{1}）", [String(describing: reason)]))
            self.restartCarPlay(reason: CWL("画面断联，直接重启 CarPlay"))
        }
        receiver.onBrowserDisplay = { [weak self] display, viewerID in self?.browserReportedDisplay(display, viewerID: viewerID) }
        receiver.onBrowserStruggling = { [weak self] peer, reason in self?.browserStruggling(peer: peer, reason: reason) }
        receiver.onCarUIRequested = { [weak self] in
            guard let self else { return }
            self.log(CWL("在 CarPlay 中点按了 guodutongxun 车辆按钮"))
            self.hideFullscreen(); self.revealSettings()
        }
        receiver.onAirPlayReady = { [weak self] id in
            guard let self, self.airPlayStreamID == id else { return }
            self.airPlayReady = true
            self.startAirPlayTransport()
        }
        receiver.onVideoOutputState = { [weak self] message in
            self?.portStatus.text = message
            self?.browserViewersLabel.text = message
            if let self, self.outputMode == .airPlay, self.running, !self.airPlayReady { self.updateAirPlayStatus(message) }
        }
        pictureInPicture.onLog = { [weak self] in self?.log($0) }
        pictureInPicture.onFailure = { [weak self] in
            guard let self, self.running else { return }
            if UIApplication.shared.applicationState == .background {
                if !self.keepAlive.isRunning {
                    // 画中画没起来时先别停投屏：把静音保活补上，进程活着链路就不会被系统掐断。
                    if self.keepAlive.start() {
                        self.log(CWL("画中画没起来，自动打开后台保持撑住投屏"))
                    } else {
                        self.stop(CWL("画中画没起来且后台保持没在跑"))
                    }
                }
            } else if !self.pictureInPicture.isActive, !self.pictureInPicture.isStarting {
                // 别把这条写进状态栏：状态栏是「连接状态」，写进去会一直挂着错文案，
                // 用户看到的就是「明明连着、还显示画中画未开启」。只记日志。
                self.log(CWL("画中画没起来，可回 App 点一次「画中画」重试"))
            } else {
                self.log(CWL("画中画报了启动失败，但系统画中画已在运行：不改状态、不停投屏"))
            }
        }
        pictureInPicture.onStopped = { [weak self] in
            guard let self, self.running else { return }
            if UIApplication.shared.applicationState == .background {
                // 倒车/车机切屏时车机会掐掉 CarPlay 视频，系统顺手把画中画收走。
                // 这不是用户要停投屏，不能收摊：先把后台保持补回来，再反复重开画中画，等车机回来。
                if !self.keepAlive.isRunning { _ = self.keepAlive.start() }
                self.schedulePictureInPictureRecovery()
            } else {
                self.resumeLocalVideo()
                // 小窗已经收掉了，把画面放回首页车卡/导航页（之前被小窗占着没法搬）。
                self.restoreVideoSurface()
                self.updatePreviewCover()
                self.view.layoutIfNeeded()
            }
        }
        keepAlive.onLog = { [weak self] in self?.log($0) }
        keepAlive.onRecovered = { [weak self] in self?.verifySessionAfterKeepAlive() }
        let recoveryWatchdog = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            self?.checkSessionRecovery()
        }
        RunLoop.main.add(recoveryWatchdog, forMode: .common)
        sessionWatchdog = recoveryWatchdog
        let wifiWatcher = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            self?.refreshHomeWiFiName()
        }
        RunLoop.main.add(wifiWatcher, forMode: .common)
        wifiNameTimer = wifiWatcher
        refreshHomeWiFiName()
        // Siri/导航一接管音频就让编码降档，别等 -12903 把画面卡死（1.2.3-206 的做法）。
        MediaPressureGuard.shared.start { [weak self] message in self?.log(message) }
        pictureInPicture.onRestore = { [weak self] in
            self?.hideFullscreen()
        }
        receiver.onFailure = { [weak self] in
            guard let self else { return }
            let reason = CWL("CarPlay 接收端报错")
            self.wantsAutoRecovery = true
            // 保留后台层（保活/画中画），否则系统马上把 App 挂起，重启定时器跑不起来
            self.stop(reason, preserveBackground: true)
            self.startRecovery(reason: reason)
        }
        bluetooth.onFailure = { [weak self] message in
            self?.stop(CWL("蓝牙链路失败：{1}", [String(describing: message)]))
            self?.statusLabel.text = message
        }
        bluetooth.onAdvertising = { [weak self] in
            guard let self, self.running else { return }
            self.statusLabel.text = CWL("蓝牙广播已开启，正在等待 iPhone")
        }
        controlBrowser.onLog = { [weak self] in self?.log($0) }
        receiverBrowser.onLog = { [weak self] in self?.log($0) }
        receiverBrowser.onTargets = { [weak self] targets in
            guard let self, !self.running, self.modeControl.selectedSegmentIndex == 2 else { return }
            if let selected = self.remoteTarget, !targets.contains(selected) { self.remoteTarget = nil }
            self.receiverPicker.isEnabled = !targets.isEmpty
            self.receiverPicker.setTitle(self.remoteTarget.map { "\($0.name) · \($0.address)" }
                ?? (targets.isEmpty ? CWL("正在搜索 iPad 接收端…") : CWL("选择 iPad 接收端")), for: .normal)
            self.receiverPicker.menu = UIMenu(children: targets.map { target in
                UIAction(title: target.name, subtitle: "\(target.address):\(target.port)") { [weak self] _ in
                    self?.remoteTarget = target
                    self?.receiverPicker.setTitle("\(target.name) · \(target.address)", for: .normal)
                }
            })
        }
        sameDevice.onStage = { [weak self] message in
            guard let self, self.running, !self.displayedVideo else { return }
            if self.modeControl.selectedSegmentIndex == 2 {
                self.statusLabel.text = CWL("正在连接 iPad…")
            } else {
                self.statusLabel.text = CWL("正在连接 CarPlay…")
                self.scheduleStartupHint()
            }
        }
        sameDevice.onLog = { [weak self] in self?.log($0) }
        sameDevice.onFinished = { [weak self] message in
            self?.stop(CWL("同屏连接结束：{1}", [String(describing: message)]))
            self?.statusLabel.text = message
        }
        #if DEBUG
        // Clears screens recorded by automated tests with a simulated browser.
        if ProcessInfo.processInfo.arguments.contains("--reset-car-screens") {
            CarScreenStore.screens().forEach { CarScreenStore.remove($0.key) }
            refreshScreenMenu()
        }
        #endif
        wifiPathMonitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async {
                guard let self else { return }
                self.refreshNetworkAddresses()
                // 车机热点回来了（或手机刚连上它）：立刻探一次车机，能通就自动连回去，
                // 不用等 12 秒那轮定时、也不用用户点一下。
                guard path.status == .satisfied, !self.running, !self.userStopped,
                      self.modeControl.selectedSegmentIndex == 1 else { return }
                HotspotAutoStart.shared.probeSoon()
            }
        }
        wifiPathMonitor.start(queue: DispatchQueue(label: "guodutongxun.wifiPath"))
        loadIdentity()
        loadWiFiPassword()
        // 之前预设页被锁过、字段可能空着：启动时先把已选预设填回来，免得 SSID 空着去起流。
        if (ssidField.text ?? "").isEmpty,
           let preset = WiFiPresetStore.selected() ?? WiFiPresetStore.presets().first {
            applyWiFiPreset(preset)
        }
        modeChanged()
        #if targetEnvironment(macCatalyst)
        log(CWL("正在 Mac Catalyst 上运行原生 UIKit 接收端"))
        #elseif targetEnvironment(simulator)
        log(CWL("模拟器无法验证蓝牙和 CoreAccessories 真机能力"))
        #else
        log(CWL("正在 iPhone/iPad 真机上运行"))
        #endif
        NotificationCenter.default.addObserver(self, selector: #selector(willResignActive), name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(becameActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(foregrounded), name: UIApplication.willEnterForegroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(backgrounded), name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(stopCastFromLockScreen), name: .pandaStopRequested, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(connectFromShortcut), name: .pandaConnectRequested, object: nil)
        // 车机热点自动起流：App 常驻后台时探测车机 10930，通了就在后台直接开始投屏，锁屏也生效。
        HotspotAutoStart.shared.onLog = { [weak self] text in self?.log(text) }
        HotspotAutoStart.shared.onTrigger = { [weak self] in
            guard let self, self.hotspotAutoStartEnabled else { return }
            guard !self.running, !self.waitingForNetwork else { return }
            // 人正在输密码、或设置页还开着：这时插进来会收掉键盘、把设置页锁掉，什么都填不成。
            guard !self.isTypingInField, self.presentedViewController == nil else { return }
            // 用户手动点过停止就别替他连回去：等冷却期过了、或他自己点一次再说。
            guard !self.userStopped else { return }
            // 人正在输 Wi-Fi 密码、或开着设置页时一律不自动连：自动连接会 endEditing 收键盘，
            // 甚至把设置页锁成不可编辑，结果就是“密码还没输完就不让输了”。
            if self.isTypingInField || self.presentedViewController != nil {
                self.log(CWL("正在输入或设置中，自动连接先让开（20 秒后再看）"))
                HotspotAutoStart.shared.pause(for: 20)
                return
            }
            // 预设网络都没配（Wi-Fi 密码空着）时不要一直空转：暂停 10 分钟，并说清原因。
            // 但如果手机已经连在 GEELY 车机热点上，本来就不需要密码，照常往下走。
            if !self.openNetworkSwitch.isOn, (self.passwordField.text ?? "").isEmpty, !self.joinedCarHotspot {
                self.log(CWL("还没设置车机 Wi-Fi 密码，自动连接暂停 10 分钟：在设置里填一次密码就会恢复"))
                HotspotAutoStart.shared.pause(for: 600)
                return
            }
            self.log(CWL("检测到车机热点，后台自动开始投屏"))
            self.toggleReceiver()
        }
        HotspotAutoStart.shared.begin()
        BackgroundRefresh.shared.onWake = { [weak self] _ in
            guard let self else { return }
            if self.keepAliveSwitch.isOn, !self.keepAlive.isRunning, self.keepAlive.start() {
                self.log(CWL("后台刷新被系统唤醒，静音保活已重新拉起"))
            }
        }
        BackgroundRefresh.shared.onLog = { [weak self] text in self?.log(text) }
        LiveCastRunner.shared.onLog = { [weak self] text in self?.log(text) }
        NotificationCenter.default.addObserver(self, selector: #selector(airPlayAudioRouteChanged),
            name: AVAudioSession.routeChangeNotification, object: nil)
    }
    deinit {
        wifiPathMonitor.cancel()
        networkStartupTask?.cancel()
    }

    /// Presets are listed on their own settings page; refresh it if it is open.
    private func refreshWiFiPresetMenu() { reloadVisibleSettings() }
    private func applyWiFiPreset(_ preset: WiFiPreset) {
        WiFiPresetStore.select(preset.ssid)
        ssidField.text = preset.ssid
        channelField.text = String(preset.channel)
        openNetworkSwitch.isOn = preset.isOpen
        passwordField.text = ""
        passwordLoadedForSSID = nil
        loadWiFiPassword()
        refreshWiFiPresetMenu(); refreshNetworkSummary()
    }
    private func saveCurrentWiFiPreset() -> Bool {
        let ssid = ssidField.text ?? ""
        let channelText = channelField.text ?? ""
        let channel = channelText.isEmpty ? UInt8(36) : UInt8(channelText)
        guard !ssid.isEmpty, ssid.utf8.count <= 32, let channel, (1...196).contains(channel) else {
            passwordStatus.text = CWL("请输入有效的 Wi-Fi 名称和 1–196 的兼容信道。"); return false
        }
        let password = openNetworkSwitch.isOn ? "" : (passwordField.text ?? "")
        guard openNetworkSwitch.isOn || (8...63).contains(password.utf8.count) else {
            passwordStatus.text = CWL("Wi-Fi 密码需要 8–63 字节。"); return false
        }
        do {
            try WiFiCredentials.save(password, for: ssid)
            WiFiPresetStore.upsert(ssid: ssid, channel: channel, isOpen: openNetworkSwitch.isOn)
            passwordStatus.text = WiFiCredentials.isTemporary(for: ssid)
                ? WiFiCredentials.temporaryNotice : CWL("已保存 Wi-Fi 预设“{1}”", [String(describing: ssid)])
            // 预设填好了就把「没密码暂停 10 分钟」的锁解掉，车机还在就立刻能自动连。
            HotspotAutoStart.shared.resume()
            refreshWiFiPresetMenu()
            return true
        } catch { passwordStatus.text = CWL("保存 Wi-Fi 预设失败：{1}", [String(describing: error.localizedDescription)]); return false }
    }
    @objc private func hotspotAutoStartChanged() {
        UserDefaults.standard.set(hotspotAutoStartSwitch.isOn, forKey: "hotspotAutoStart")
        hotspotAutoStartEnabled = hotspotAutoStartSwitch.isOn
        HotspotAutoStart.shared.setEnabled(hotspotAutoStartSwitch.isOn)
        HotspotAutoStart.shared.resume()
        log(CWL("车机热点自动连接：{1}", [hotspotAutoStartSwitch.isOn ? CWL("已开启") : CWL("已关闭")]))
    }

    @objc private func displaySettingChanged() {
        guard !running else { return }
        saveDisplaySettings()
        updateVideoAspect()
        reloadVisibleSettings()
    }
    private func saveDisplaySettings() {
        let defaults = UserDefaults.standard
        defaults.set(resolutionControl.selectedSegmentIndex, forKey: "displayResolutionIndex")
        defaults.set(aspectRatioControl.selectedTitle, forKey: "displayAspectRatio")
        defaults.set([0, 30, 60][max(0, frameRateControl.selectedSegmentIndex)], forKey: "displayMaxFPS")
        defaults.set(["auto", "h264", "h265"][max(0, codecControl.selectedSegmentIndex)], forKey: "videoCodec")
        defaults.set(sizeModeControl.selectedSegmentIndex, forKey: "displaySizeMode")
        defaults.set(ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].widthMM, forKey: "widthPhysicalMM")
        defaults.set(selectedPerformance.rawValue, forKey: "browserPerformance")
        defaults.set(autoRestartSwitch.isOn, forKey: "autoRestart")
        defaults.set(showTouchesSwitch.isOn, forKey: "showTouches")
        defaults.set(carButtonSwitch.isOn, forKey: "carButton")
    }
    private var selectedPerformance: BrowserPerformance { BrowserPerformance.allCases[max(0, performanceControl.selectedSegmentIndex)] }
    private var followsCarScreen: Bool { sizeModeControl.selectedSegmentIndex == 0 }
    /// The screen CWL("跟随车机") sizes for: reported in this run, else the ticked or latest saved one.
    private var targetScreen: CarScreen? { outputMode == .browser ? reportedScreen ?? CarScreenStore.preferred() : nil }

    /// Size, frame rate and codec for the next session from the settings, the known head-unit
    /// screen and any lighter level chosen by CWL("自动重启").
    /// 熊猫模式的图标大小。
    /// iOS 26/27 的 CarPlay 主界面是按分辨率等比排版的：把渲染分辨率从 1024 改成 1146
    /// 再铺回 1024，等于原地缩放一进一出，车机上一点变化都没有（iOS 17 上那种
    /// 「改分辨率=改图标」的固定像素排版已经没有了）。
    /// 现在按 CarPlay 真正的伸缩参数走：渲染分辨率钉死 1024×500（和车机面板 1:1），
    /// 只改 /info 里 display 的 widthPhysical（毫米）——毫米给小的，手机的 dpi 变高，
    /// 车机上的图标、文字、Dock 整体变大；给大的就变小。
    private var pandaIconWidthMM: Int {
        ReceiverConfiguration.iconSizes[min(max(0, iconSizeControl.selectedSegmentIndex),
                                           ReceiverConfiguration.iconSizes.count - 1)].widthMM
    }

    /// 熊猫模式下 CarPlay 的渲染高度按系统版本分开报：
    /// iOS 16/17 里 500 不是 16 的整数倍，CarPlay 排版会在底部留 4 行零头（状态栏/圆角被压）；
    /// 报 496（16 的整数倍）时手机端排版是整块对齐的，车机上不再有那 4 行残影。
    /// iOS 18 起系统按真实高度排版，直接用面板的 500。
    private var pandaCarPlayHeight: Int {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion < 18 ? 496 : 500
    }

    private func planDisplay(for screen: CarScreen?) -> DisplayPlan {
        if outputMode == .panda {
            // 吉利原厂车机按像素 1:1 显示 1024×498（老车机 500），所以画面按 1024 宽、
            // 500 高的真实比例渲染，CarPlay 的图标、状态栏、Dock 都按这块排版，触摸坐标 1:1。
            // 500 到 16 的零头由 CfmotoOutput 在下面延展填充，不在可视区里，底部界面不会被裁出屏。
            // 图标大小走毫米，见 pandaIconWidthMM：宽度必须钉死 1024，一动就白动；
            // 高度只随系统版本在 496 / 500 之间切（见 pandaCarPlayHeight）。
            return DisplayPlan(width: 1024, height: pandaCarPlayHeight, fps: 30, codec: .h264,
                               iconWidthMM: pandaIconWidthMM)
        }
        let cap = selectedResolution()
        let portrait = UIDevice.current.userInterfaceIdiom == .pad && orientationControl.selectedSegmentIndex == 1
        var width = portrait ? cap.height : cap.width, height = portrait ? cap.width : cap.height
        var capArea = cap.width * cap.height
        if lightLevel >= 2 { capArea = min(capArea, 1280 * 720) }
        // CarLife head units decode H.264 up to 1080p and usually ask for 30 FPS.
        if outputMode != .browser { capArea = min(capArea, 1920 * 1080) }
        if followsCarScreen, let screen {
            width = screen.width; height = screen.height
        }
        // Scale down, keeping the aspect ratio, to the chosen maximum area and 3840 per side.
        var scale = min(1, (Double(capArea) / Double(width * height)).squareRoot(), 3840 / Double(max(width, height)))
        if outputMode != .browser {
            scale = min(scale, 1920 / Double(width), 1080 / Double(height))
        }
        width = max(320, Int(Double(width) * scale) / 2 * 2); height = max(320, Int(Double(height) * scale) / 2 * 2)
        if !followsCarScreen, let ratio = selectedAspectRatio {
            (width, height) = ReceiverConfiguration.fixedDisplaySize(area: capArea, ratio: ratio,
                maxWidth: outputMode == .browser ? 3840 : 1920,
                maxHeight: outputMode == .browser ? 3840 : 1080)
        }
        var fps: Int
        switch frameRateControl.selectedSegmentIndex {
        case 1: fps = 30
        case 2: fps = 60
        default: fps = screen.map { (1..<45).contains($0.refreshHz) ? 30 : 60 } ?? 60
        }
        if lightLevel >= 1 { fps = min(fps, 30) }
        if outputMode != .browser { fps = min(fps, 30) }
        var codec: VideoCodec
        switch codecControl.selectedSegmentIndex {
        case 1: codec = .h264
        case 2: codec = .h265
        default: codec = screen?.supportsH265 == true ? .h265 : .h264
        }
        if outputMode != .browser { codec = .h264 }
        let defaultIconWidth = ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].widthMM
        let iconWidth = followsCarScreen ? screen?.iconWidthMM ?? defaultIconWidth : defaultIconWidth
        return DisplayPlan(width: width, height: height, fps: fps, codec: codec, iconWidthMM: iconWidth)
    }
    private func refreshScreenMenu() { reloadVisibleSettings() }
    private var selectedAspectRatio: ReceiverConfiguration.AspectRatio? {
        ReceiverConfiguration.aspectRatios.first { $0.title == aspectRatioControl.selectedTitle }
    }
    private func selectedResolution() -> (width: Int, height: Int) {
        let options = ReceiverConfiguration.resolutions
        let index = resolutionControl.selectedSegmentIndex
        let option = options.indices.contains(index) ? options[index] : options[ReceiverConfiguration.defaultResolutionIndex]
        return (option.width, option.height)
    }
    private func reloadVisibleSettings() {
        (settingsNavigation?.topViewController as? SettingsPageController)?.reload()
    }
    private func updateVideoAspect() {
        guard videoHeight != nil else { return }
        let plan = running ? (liveDisplay ?? planDisplay(for: targetScreen)) : planDisplay(for: targetScreen)
        let width = plan.width, height = plan.height
        // 小窗比例跟着真实画面走：车机报 1024×500 就是 0.49，别再用固定的 0.5。
        if width > 0, height > 0 {
            let ratio = CGFloat(height) / CGFloat(width)
            if abs(previewAspectHeight - ratio) > 0.005 { previewAspectHeight = ratio }
        }
        videoHeight.isActive = false
        videoHeight = inlineVideoContainer.heightAnchor.constraint(equalTo: inlineVideoContainer.widthAnchor,
                                                           multiplier: previewAspectHeight)
        videoHeight.priority = UILayoutPriority(997)
        videoHeight.isActive = true
    }
    @objc private func keepAliveChanged() {
        UserDefaults.standard.set(keepAliveSwitch.isOn, forKey: "backgroundKeepAlive")
        if !keepAliveSwitch.isOn { keepAlive.stop() }
        else if running, UIApplication.shared.applicationState == .active { keepAlive.start() }
    }
    @objc private func backgroundRefreshChanged() {
        UserDefaults.standard.set(backgroundRefreshSwitch.isOn, forKey: "panda.backgroundRefresh")
        if backgroundRefreshSwitch.isOn, running { BackgroundRefresh.shared.schedule() }
    }
    @objc private func appearanceChanged() {
        UserDefaults.standard.set(appearanceControl.selectedSegmentIndex, forKey: "carPlayAppearance")
        applyAppearance()
    }
    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if #unavailable(iOS 17.0) { applyAppearance() }
    }
    /// Sends the wanted day/night state; the receiver keeps it for the next session too.
    /// 刷新首页自绘色（导航栏与 CALayer 边框色不会自动跟随深浅色）。
    // MARK: 主题切换（樱花粉 / 竹叶青）

    @objc private func toggleTheme() {
        ThemeStore.toggle()
        UIView.transition(with: view, duration: 0.32, options: [.transitionCrossDissolve, .allowUserInteraction]) {
            self.applyThemeChange()
        }
    }

    /// 换主题后把已经建好的界面逐项刷一遍（不重建视图，避免打断连接状态）
    private func applyThemeChange() {
        let theme = ThemeStore.current
        // 全局强调色（开关、对勾、返回箭头）也要跟着主题换，否则竹叶青下还是粉色
        view.window?.tintColor = theme.accent
        navigationController?.navigationBar.tintColor = theme.accent
        settingsNavigation?.navigationBar.tintColor = theme.accent
        homeBackdrop?.apply(theme)
        homeTitleLabel?.textColor = theme.ink
        homeCarOff?.image = UIImage(named: theme.carIdleImageName)
        homeCarLit?.image = UIImage(named: theme.carImageName)
        homeStatusLabels.forEach { $0.textColor = theme.ink.withAlphaComponent(0.88) }
        homeStatusIcons.forEach { $0.backgroundColor = theme.iconBubble }
        homeAdvancedTitle?.textColor = theme.ink.withAlphaComponent(0.82)
        homeAdvancedChevron?.tintColor = theme.ink.withAlphaComponent(0.55)
        pandaBadge?.applyTheme()
        wifiBadge?.applyTheme()
        homeStartPill?.applyTheme()
        homeThemeButton?.setSymbol(theme.toggleSymbol, tint: theme.toggleTint)
        applyHomeTheme()
        updateTabSelection()
        refreshHomeStatus()
    }

    private func applyHomeTheme() {
        view.backgroundColor = Self.homeNavy
        let bar = UINavigationBarAppearance()
        bar.configureWithOpaqueBackground()
        bar.backgroundColor = Self.homeNavy
        bar.shadowColor = .clear
        bar.titleTextAttributes = [.foregroundColor: Self.homeText]
        navigationItem.standardAppearance = bar
        navigationItem.scrollEdgeAppearance = bar
        navigationItem.rightBarButtonItem?.tintColor = Self.homeSecondary
        homeHeroStack?.backgroundColor = .clear
        powerButton?.backgroundColor = .clear
        startCaption.textColor = Self.homeInk
        homeStatusRow?.layer.borderColor = Self.homeAccent.withAlphaComponent(0.3).cgColor
        logView.layer.borderColor = Self.homeStroke.cgColor
        if var config = startButton.configuration {
            config.baseBackgroundColor = Self.homeAccent
            config.baseForegroundColor = Self.homeOnAccent
            startButton.configuration = config
        }
        refreshHomeStatus()
    }

    private func applyAppearance() {
        // iOS flips light/dark while taking the app-switcher snapshot; ignore changes off screen.
        guard UIApplication.shared.applicationState != .background else { return }
        let choice = ReceiverConfiguration.Appearance(rawValue: appearanceControl.selectedSegmentIndex) ?? .system
        let night: Bool
        switch choice {
        // App 自身强制浅色了（window.overrideUserInterfaceStyle + Info.plist），
        // 所以「跟随系统」不能再读 traitCollection，改读屏幕本身的深浅，否则车机永远不进夜间。
        case .system: night = UIScreen.main.traitCollection.userInterfaceStyle == .dark
        case .light: night = false
        case .dark: night = true
        }
        receiver.setNightMode(night)
    }
    private func makeControlButton(_ control: CarPlayControl) -> UIButton {
        var configuration = UIButton.Configuration.tinted()
        configuration.image = UIImage(systemName: control.symbol)
        configuration.cornerStyle = .capsule
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .body)
        let button = UIButton(configuration: configuration, primaryAction: UIAction { [weak self] _ in
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            self?.receiver.press(control)
        })
        button.accessibilityLabel = control.title
        button.showsLargeContentViewer = true; button.largeContentTitle = control.title
        return button
    }
    /// The keys worth a button on a touch screen; knob up/down/select stay on keyboards.
    private static let barControls: [CarPlayControl] = [.home, .back, .siri, .previous, .playPause, .next, .hookSwitch]
    @objc private func videoOutputSettingChanged() {
        guard !running else { return }
        refreshVideoOutputSummary()
        (settingsNavigation?.topViewController as? SettingsPageController)?.refreshDetails()
    }
    @objc private func saveBrowserPorts() {
        guard !running, let browserPort else { return }
        let defaults = UserDefaults.standard
        if outputMode == .airPlay {
            defaults.set(Int(browserPort), forKey: "videoOutputPort")
            return
        }
        guard browserPortError == nil else { return }
        defaults.set(Int(browserPort), forKey: "videoOutputPort")
        if secureVideoOutputPortField.text?.isEmpty == false, let secureBrowserPort {
            defaults.set(Int(secureBrowserPort), forKey: "secureVideoOutputPort")
        } else {
            defaults.removeObject(forKey: "secureVideoOutputPort")
        }
    }
    @objc private func videoOutputToggled() {
        guard !running else { return }
        UserDefaults.standard.set(videoOutputSwitch.isOn, forKey: "videoOutputEnabled")
        refreshVideoOutputSummary()
        reloadVisibleSettings()
    }
    private var browserAddress: String? {
        ReceiverConfiguration.wifiIPv4Address()
            ?? (UIDevice.current.userInterfaceIdiom == .phone ? nil : ReceiverConfiguration.localIPv4Addresses().first)
    }
    private func portNumber(_ text: String?) -> UInt16? {
        guard let text, let port = UInt16(text), port > 0 else { return nil }
        return port
    }
    private var browserPort: UInt16? { portNumber(videoOutputPortField.text) }
    private var defaultSecurePort: UInt16 {
        guard let browserPort, browserPort < UInt16.max else { return 9889 }
        return browserPort + 1
    }
    private var secureBrowserPort: UInt16? {
        if secureVideoOutputPortField.text?.isEmpty != false { return defaultSecurePort }
        return portNumber(secureVideoOutputPortField.text)
    }
    private var browserPortError: String? {
        guard let browserPort else { return CWL("HTTP 端口请输入 1–65535。") }
        guard let secureBrowserPort else { return CWL("HTTPS 端口请输入 1–65535，或留空使用默认值。") }
        guard browserPort != secureBrowserPort else { return CWL("HTTP 和 HTTPS 端口不能相同。") }
        return nil
    }
    private var browserURL: String? {
        guard let address = browserAddress, let browserPort else { return nil }
        return "http://\(address):\(browserPort)"
    }
    private var localBrowserURL: URL? {
        browserPort.flatMap { URL(string: "http://127.0.0.1:\($0)/") }
    }
    private var secureBrowserURL: String? {
        guard let address = browserAddress, let port = secureBrowserPort, port != browserPort else { return nil }
        guard let host = HTTPSConfiguration.host(address: address) else { return nil }
        return "https://\(host):\(port)"
    }
    private func configureOutputCard(_ card: UIStackView) {
        card.axis = .vertical
        card.spacing = 10
        card.isLayoutMarginsRelativeArrangement = true
        card.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 16, leading: 18, bottom: 16, trailing: 18)
        card.backgroundColor = .secondarySystemGroupedBackground
        card.layer.cornerRadius = 20
        card.layer.cornerCurve = .continuous
    }

    @discardableResult
    private func configureConnectionCard(_ card: UIStackView, title: String, symbol: String, color: UIColor,
                                         instructions: String, status: UILabel) -> UILabel {
        configureOutputCard(card)
        let icon = UIImageView(image: UIImage(systemName: symbol))
        icon.tintColor = color
        icon.contentMode = .scaleAspectFit
        icon.widthAnchor.constraint(equalToConstant: 22).isActive = true
        let titleLabel = UILabel()
        titleLabel.text = title
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.adjustsFontForContentSizeCategory = true
        let header = UIStackView(arrangedSubviews: [icon, titleLabel])
        header.spacing = 8; header.alignment = .center
        let help = UILabel()
        help.text = instructions
        help.font = .preferredFont(forTextStyle: .subheadline)
        status.font = .preferredFont(forTextStyle: .footnote)
        status.textColor = .secondaryLabel
        for label in [help, status] {
            label.numberOfLines = 0
            label.adjustsFontForContentSizeCategory = true
        }
        card.addArrangedSubview(header)
        card.addArrangedSubview(help)
        card.addArrangedSubview(status)
        return help
    }

    private func refreshBrowserAddressLabels() {
        browserURLLabel.text = browserURL ?? (browserPort == nil ? CWL("HTTP 端口无效") : CWL("未连接 Wi-Fi"))
        browserCopyButton.isEnabled = browserURL != nil
        secureBrowserURLLabel.text = secureBrowserURL ?? (browserPortError == nil ? CWL("未连接 Wi-Fi") : CWL("请检查 HTTPS 端口"))
        secureBrowserCopyButton.isEnabled = secureBrowserURL != nil
    }

    private func refreshVideoOutputSummary() {
        videoOutputSwitch.isEnabled = !running && outputMode == .browser
        videoOutputPortField.isEnabled = !running && outputMode == .browser && videoOutputSwitch.isOn
        secureVideoOutputPortField.isEnabled = videoOutputPortField.isEnabled
        if outputMode == .airPlay {
            videoOutputPortField.isEnabled = !running
            if !running {
                updateAirPlayStatus(browserPort == nil ? CWL("播放端口请输入 1–65535。") : CWL("等待启动 CarPlay。"))
            }
        }
        secureVideoOutputPortField.placeholder = String(defaultSecurePort)
        portStatus.text = browserPortError ?? (running ? CWL("停止 CarPlay 后可修改端口。") : CWL("启动 CarPlay 后即可打开上方地址。"))
        let showsLocalOutput = modeControl.selectedSegmentIndex != 2
        airPlayCard.isHidden = !showsLocalOutput || outputMode != .airPlay
        browserCard.isHidden = outputMode != .browser || !videoOutputSwitch.isOn
        guard outputMode == .browser, videoOutputSwitch.isOn else { return }
        refreshBrowserAddressLabels()
        secureBrowserDisclosure.configuration?.image = UIImage(systemName: httpsExpanded ? "chevron.up" : "chevron.down")
        secureBrowserDisclosure.accessibilityValue = httpsExpanded ? CWL("已展开") : CWL("已折叠")
        secureBrowserRow.isHidden = !httpsExpanded
        if !running {
            browserViewersLabel.text = CWL("启动后最多 {1} 台同时观看。", [String(describing: VideoOutputServer.maximumViewers)])
        }
    }
    @objc private func toggleHTTPSAddress() {
        UserDefaults.standard.set(!httpsExpanded, forKey: httpsExpandedKey)
        refreshVideoOutputSummary()
    }
    @objc private func copyVideoURL() { copy(browserURL, button: browserCopyButton) }
    @objc private func copySecureVideoURL() { copy(secureBrowserURL, button: secureBrowserCopyButton) }
    private func copy(_ url: String?, button: UIButton) {
        guard let url else { return }
        UIPasteboard.general.string = url
        button.setTitle(CWL("已复制"), for: .normal)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { button.setTitle(CWL("复制"), for: .normal) }
    }
    @objc private func startPictureInPicture() {
        preparePictureInPictureSource()
        if !pictureInPicture.start(force: true) { statusLabel.text = CWL("暂时无法开启画中画") }
    }
    /// 这块容器已经不在界面上显示，只用来给系统画中画当源：它的比例直接决定小窗比例，
    /// 所以跟着真实画面走（1024×500 → 0.49），不能再写死。
    private var previewAspectHeight: CGFloat = 0.5
    private var displayAspectHeight: CGFloat {
        let plan = planDisplay(for: targetScreen)
        return CGFloat(plan.height) / CGFloat(plan.width)
    }
    private func configureDisplay(_ config: inout ReceiverConfiguration) {
        let screen = targetScreen
        let plan = planDisplay(for: screen)
        config.rightHandDrive = driveControl.selectedSegmentIndex == 1
        config.width = plan.width; config.height = plan.height
        config.maxFPS = plan.fps; config.videoCodec = plan.codec
        config.widthPhysicalMM = plan.iconWidthMM
        config.browserPerformance = selectedPerformance
        config.showTouches = showTouchesSwitch.isOn
        if carButtonSwitch.isOn {
            config.oemIconPNG = Self.normalizedVehicleIcon(customVehicleIcon ?? Self.carButtonIcon)
            config.oemIconLabel = String((nameField.text ?? "").prefix(12)).isEmpty ? "熊猫" : String((nameField.text ?? "").prefix(12))
        }
        let source = outputMode != .browser ? headUnitOutput.selectedTitle
            : followsCarScreen ? (screen.map { CWL("车机屏幕 {1}", [String(describing: $0.title)]) } ?? CWL("尚无车机屏幕，用固定分辨率")) : CWL("固定尺寸")
        log(CWL("画面计划：{1}×{2} @ {3} FPS {4}（{5}{6}）", [String(describing: plan.width), String(describing: plan.height), String(describing: plan.fps), String(describing: plan.codec.displayName), String(describing: source), String(describing: lightLevel > 0 ? CWL("，减轻档 {1}", [String(describing: lightLevel)]) : "")]))
        if outputMode == .panda {
            log(CWL("图标大小：{1}（屏幕物理宽 {2} 毫米）", [String(describing: ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].title), String(describing: plan.iconWidthMM)]))
        }
        config.browserAudio = soundOutput == .browser && config.videoOutputPort != nil && outputMode == .browser
        if outputMode == .airPlay, config.videoOutputPort != nil { config.airPlayStreamID = UUID() }
        let pandaAddress = (pandaAddressField.text ?? "").trimmingCharacters(in: .whitespaces)
        if outputMode == .panda {
            // 250：249 证明 TailingConnection 是「熊猫 PXC/TL-DASH-V2」，不是亿连，车机一句话就拒了。
            // 仓库里真正的亿连实现是 PxcConnection（MotoPlay / EasyConn / PXC，含 clientInfo + SN 校验 + 媒体协商），
            // 由 CfmotoOutput 驱动。熊猫模式改走它：6.2 寸档 1024×515，最接近车机的 1024×500。
            config.pandaEnabled = false
            config.pandaAddress = nil
            config.cfmotoProfile = .sixInch
            config.cfmotoAddress = pandaAddress.isEmpty ? nil : pandaAddress
        } else {
            config.pandaEnabled = false
            config.pandaAddress = nil
        }
        config.pandaPorts = ReceiverConfiguration.pandaPortList(pandaPortField.text)
    }
    @objc private func toggleSettings() { revealSettings() }
    @objc private func driveChanged() {
        UserDefaults.standard.set(driveControl.selectedSegmentIndex == 1, forKey: "rightHandDrive")
    }
    @objc private func orientationChanged() {
        guard !running else { return }
        UserDefaults.standard.set(orientationControl.selectedSegmentIndex == 1, forKey: "portraitDisplay")
        updateVideoAspect()
        reloadVisibleSettings()
    }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        guard fullscreenContainer != nil, UIDevice.current.userInterfaceIdiom == .pad else { return .all }
        return orientationControl.selectedSegmentIndex == 1 ? .portrait : .landscape
    }
    @objc private func showFullscreen() {
        guard displayedVideo, fullscreenContainer == nil else { return }
        view.endEditing(true)
        detachVideoSurface()
        let container = UIView(); container.backgroundColor = .black; container.translatesAutoresizingMaskIntoConstraints = false
        fullscreenContainer = container; view.addSubview(container); container.addSubview(videoSurface)
        videoSurface.translatesAutoresizingMaskIntoConstraints = false
        fullscreenConstraints = [container.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: view.trailingAnchor), container.topAnchor.constraint(equalTo: view.topAnchor),
            container.bottomAnchor.constraint(equalTo: view.bottomAnchor), videoSurface.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            videoSurface.trailingAnchor.constraint(equalTo: container.trailingAnchor), videoSurface.topAnchor.constraint(equalTo: container.topAnchor),
            videoSurface.bottomAnchor.constraint(equalTo: container.bottomAnchor)]
        NSLayoutConstraint.activate(fullscreenConstraints)
        // 全屏始终显示退出按钮：车机自带返回键时也保留，避免车机侧返回键被 CarPlay 占用后点不出去。
        addFullscreenExitButton(to: container)
        navigationController?.setNavigationBarHidden(true, animated: false)
        setNeedsStatusBarAppearanceUpdate(); setNeedsUpdateOfHomeIndicatorAutoHidden()
        if UIDevice.current.userInterfaceIdiom == .pad {
            setNeedsUpdateOfSupportedInterfaceOrientations()
            view.window?.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: supportedInterfaceOrientations)) { [weak self] _ in
                self?.log(CWL("请把 iPad 旋转到所选方向以获得全屏画面"))
            }
        }
    }

    private func addFullscreenExitButton(to container: UIView) {
        let exit = UIButton(type: .system)
        // 参照用户给的样式：透明圆底 + 细白描边 + 黑色尖角箭头（不是实心三角）。
        let icon = UIImage(systemName: "chevron.left", withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .bold))
        exit.setImage(icon, for: .normal)
        exit.tintColor = .white
        exit.backgroundColor = .clear
        exit.layer.cornerRadius = 22
        exit.layer.borderWidth = 1
        exit.layer.borderColor = UIColor.white.withAlphaComponent(0.45).cgColor
        exit.layer.shadowOpacity = 0
        exit.accessibilityLabel = CWL("退出全屏")
        exit.addTarget(self, action: #selector(hideFullscreen), for: .touchUpInside)
        exit.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(exit)
        fullscreenExitButton = exit

        let constraints = [
            exit.widthAnchor.constraint(equalToConstant: 44), exit.heightAnchor.constraint(equalToConstant: 44),
            exit.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor, constant: 8),
            exit.leadingAnchor.constraint(equalTo: container.safeAreaLayoutGuide.leadingAnchor, constant: 8)]
        NSLayoutConstraint.activate(constraints)
        fullscreenConstraints += constraints
        refreshFullscreenExitButton()
    }
    private func refreshFullscreenExitButton() {
        guard let exit = fullscreenExitButton else { return }
        if exit.alpha < 1 {
            UIView.animate(withDuration: 0.18, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                exit.alpha = 1
            }
        }
        if let fullscreenFadeTimer {
            fullscreenFadeTimer.fireDate = Date(timeIntervalSinceNow: 5)
            return
        }
        let timer = Timer(timeInterval: 5, repeats: false) { [weak self, weak exit] _ in
            self?.fullscreenFadeTimer = nil
            UIView.animate(withDuration: 0.3, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                exit?.alpha = 0
            }
        }
        fullscreenFadeTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc private func hideFullscreen() {
        guard let container = fullscreenContainer else { return }
        fullscreenFadeTimer?.invalidate()
        fullscreenFadeTimer = nil
        fullscreenExitButton = nil
        UIView.performWithoutAnimation {
            NSLayoutConstraint.deactivate(fullscreenConstraints)
            fullscreenConstraints = []
            videoSurface.removeFromSuperview()
            container.removeFromSuperview()
            fullscreenContainer = nil
            restoreVideoSurface()
            navigationController?.setNavigationBarHidden(false, animated: false)
            setNeedsUpdateOfSupportedInterfaceOrientations()
            setNeedsStatusBarAppearanceUpdate()
            setNeedsUpdateOfHomeIndicatorAutoHidden()
            view.layoutIfNeeded()
        }
        pictureInPicture.sourceMayBeReady()
    }

    private func restoreInlineVideoSurface() {
        // 小窗在用这块图层时不要搬动它：搬走等于把小窗抽掉，App 会被挂起，锁屏回连就断了。
        if (pictureInPicture.isActive || pictureInPicture.isStarting),
           videoSurface.superview !== inlineVideoContainer { return }
        NSLayoutConstraint.deactivate(navVideoConstraints)
        NSLayoutConstraint.deactivate(inlineVideoConstraints)
        navVideoConstraints = []
        inlineVideoConstraints = []
        inlineVideoContainer.addSubview(videoSurface)
        inlineVideoConstraints = [
            videoSurface.leadingAnchor.constraint(equalTo: inlineVideoContainer.leadingAnchor),
            videoSurface.trailingAnchor.constraint(equalTo: inlineVideoContainer.trailingAnchor),
            videoSurface.topAnchor.constraint(equalTo: inlineVideoContainer.topAnchor),
            videoSurface.bottomAnchor.constraint(equalTo: inlineVideoContainer.bottomAnchor)
        ]
        NSLayoutConstraint.activate(inlineVideoConstraints)
        inlineVideoContainer.bringSubviewToFront(previewBackdrop)
        inlineVideoContainer.bringSubviewToFront(previewBackdrop)
        inlineVideoContainer.bringSubviewToFront(previewCover)
    }

    @objc private func networkNameChanged() {
        passwordLoadedForSSID = nil
        passwordField.text = ""; openNetworkSwitch.isOn = false; passwordStatus.text = ""
        // No table rebuild while the user is typing an SSID or composing Chinese text.
        refreshNetworkSummary()
    }
    @objc private func loadWiFiPassword() {
        let ssid = ssidField.text ?? ""
        // Merely revisiting the name field must not overwrite an edited password with Keychain.
        guard passwordLoadedForSSID != ssid else { return }
        passwordLoadedForSSID = ssid
        do {
            if let saved = try WiFiCredentials.password(for: ssid) {
                passwordField.text = saved; openNetworkSwitch.isOn = saved.isEmpty
                passwordStatus.text = WiFiCredentials.isTemporary(for: ssid)
                    ? WiFiCredentials.temporaryNotice : CWL("已读取保存的 Wi-Fi 配置")
            }
        } catch {
            if (error as NSError).domain == NSOSStatusErrorDomain,
               (error as NSError).code == Int(errSecMissingEntitlement) {
                passwordStatus.text = CWL("当前签名无法读取钥匙串（-34018）。请手动输入 Wi-Fi 密码，密码仅在本次 App 运行期间保留。")
            } else { passwordStatus.text = CWL("无法读取已保存的密码，请重新输入。") }
        }
    }
    private func refreshNetworkSummary() {
        let name = ssidField.text ?? ""
        if needsNetworkDetails, !name.isEmpty {
            networkSummary.text = CWL("CarPlay Wi-Fi 预设：{1}", [String(describing: name)])
        } else if needsNetworkDetails {
            networkSummary.text = CWL("请在设置中添加或选择 Wi-Fi 预设。")
        } else {
            networkSummary.text = CWL("让两台设备连接同一个 Wi-Fi。")
        }
    }
    @objc private func detectNetwork() { refreshCurrentNetwork(requestPermission: true) }

    // MARK: 读取当前 Wi-Fi（名称 + 本机存过的密码）

    private var currentWiFiDetail: String {
        WiFiPresetStore.selected()?.ssid ?? CWL("自动填名称与密码")
    }

    /// 设置里那一行的动作：读当前网络名，再把这个网络存过的密码带出来一起填好。
    private func readCurrentWiFi() {
        guard !running else {
            alert(CWL("投屏中"), CWL("先停止投屏，再读取当前 Wi-Fi。"))
            return
        }
        if locationManager.authorizationStatus == .notDetermined {
            awaitingReadResult = true
            awaitingNetworkPermission = true
            locationManager.requestWhenInUseAuthorization()
            return
        }
        performReadCurrentWiFi()
    }

    private func performReadCurrentWiFi() {
        let status = locationManager.authorizationStatus
        let located = status == .authorizedWhenInUse || status == .authorizedAlways
        // 不再看构建开关：主页能读到名称就说明这份签名带得上「访问 Wi-Fi 信息」，
        // 这里跟着用同一条读法，读不到再走老接口兜底。
        guard located else {
            finishReadCurrentWiFi(ssid: nil, note: CWL("没有定位权限，读不到 Wi-Fi 名称。"))
            return
        }
        NEHotspotNetwork.fetchCurrent { [weak self] network in
            DispatchQueue.main.async {
                guard let self else { return }
                if let ssid = network?.ssid, !ssid.isEmpty {
                    self.finishReadCurrentWiFi(ssid: ssid, note: nil)
                } else {
                    let legacy = self.legacyWiFiSSID()
                    self.finishReadCurrentWiFi(ssid: legacy,
                                               note: legacy == nil ? CWL("系统没有返回 Wi-Fi 名称。") : nil)
                }
            }
        }
    }

    private func finishReadCurrentWiFi(ssid systemSSID: String?, note: String?) {
        let fallback = WiFiPresetStore.ssidMatchingCurrentSubnet()
        guard let ssid = systemSSID ?? fallback, !ssid.isEmpty else {
            alert(CWL("没读到当前 Wi-Fi"), (note ?? "") + CWL("可以在「Wi-Fi 预设」里手动填写，或用「扫描车机二维码添加网络」导入。"))
            refreshWiFiPresetMenu()
            return
        }
        let bySubnet = systemSSID == nil
        ssidField.text = ssid
        networkNameChanged()
        WiFiPresetStore.upsert(ssid: ssid,
                               channel: UInt8(channelField.text.flatMap { Int($0) } ?? 36) ?? 36,
                               isOpen: openNetworkSwitch.isOn)
        WiFiPresetStore.select(ssid)
        // 密码只能在 App 自己存过的时候带出来：iOS 不允许读系统里已连接网络的密码。
        let stored = (try? WiFiCredentials.password(for: ssid)) ?? nil
        if let stored, !stored.isEmpty {
            passwordField.text = stored
            openNetworkSwitch.isOn = false
            passwordLoadedForSSID = ssid
            passwordStatus.text = CWL("已读取当前网络，密码来自本机保存的记录。")
        } else {
            passwordField.text = ""
            passwordLoadedForSSID = nil
            passwordStatus.text = CWL("已读到网络名称，但这个网络还没存过密码，请手动输入一次。")
        }
        refreshWiFiPresetMenu(); refreshNetworkSummary()
        let source = bySubnet ? CWL("\n（名称是按当前网段匹配出来的）") : ""
        let passwordLine = (stored?.isEmpty == false)
            ? CWL("\n密码：{1}", [String(describing: stored!)])
            : CWL("\n密码：这个网络还没存过，需要手动输入一次")
        alert(CWL("当前 Wi-Fi"), CWL("网络：{1}", [String(describing: ssid)]) + source + passwordLine)
    }
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard awaitingNetworkPermission, manager.authorizationStatus != .notDetermined else { return }
        awaitingNetworkPermission = false
        if awaitingReadResult {
            awaitingReadResult = false
            performReadCurrentWiFi()
            return
        }
        guard activeWiFiForm != nil else { return }
        refreshCurrentNetwork(requestPermission: true)
    }
    private func refreshCurrentNetwork(requestPermission: Bool) {
        guard canDetectWiFiName, !running, !waitingForNetwork, !fetchingNetwork, needsNetworkDetails,
              requestPermission || (activeWiFiForm == nil && (ssidField.text ?? "").isEmpty) else { return }
        let authorization = locationManager.authorizationStatus
        if authorization == .notDetermined, requestPermission {
            awaitingNetworkPermission = true; locationManager.requestWhenInUseAuthorization(); return
        }
        guard authorization == .authorizedWhenInUse || authorization == .authorizedAlways else {
            if requestPermission {
                passwordStatus.text = CWL("可以手动填写 Wi-Fi 名称，也可允许定位后自动读取。")
                reloadVisibleSettings()
            }
            return
        }
        fetchingNetwork = true
        let previousSSID = ssidField.text
        let form = activeWiFiForm
        NEHotspotNetwork.fetchCurrent { [weak self] network in
            DispatchQueue.main.async {
                guard let self else { return }; self.fetchingNetwork = false
                guard !self.running, !self.ssidField.isFirstResponder, !self.passwordField.isFirstResponder,
                      self.ssidField.text == previousSSID, self.activeWiFiForm == form, !self.waitingForNetwork else { return }
                guard let network else {
                    if requestPermission {
                        self.passwordStatus.text = CWL("无法读取 Wi-Fi 名称，请手动填写。")
                        self.reloadVisibleSettings()
                    }
                    return
                }
                if self.ssidField.text != network.ssid {
                    self.ssidField.text = network.ssid; self.networkNameChanged(); self.loadWiFiPassword()
                }
                self.refreshNetworkSummary()
                if requestPermission { self.reloadVisibleSettings() }
            }
        }
    }
    @objc private func forgetWiFiPassword() {
        let ssid = ssidField.text ?? ""
        guard !ssid.isEmpty else { return }
        do {
            try WiFiCredentials.forget(ssid)
            WiFiPresetStore.remove(ssid)
            if let next = WiFiPresetStore.selected() { applyWiFiPreset(next) }
            else {
                ssidField.text = ""; passwordField.text = ""; channelField.text = "36"; openNetworkSwitch.isOn = false
                passwordLoadedForSSID = nil
                refreshWiFiPresetMenu(); refreshNetworkSummary()
            }
            passwordStatus.text = CWL("已删除 Wi-Fi 预设“{1}”", [String(describing: ssid)])
        } catch { passwordStatus.text = CWL("无法删除 Wi-Fi 预设：{1}", [String(describing: error.localizedDescription)]) }
    }
    private func saveSettings(_ config: ReceiverConfiguration) -> Bool {
        do {
            // 锁屏时钥匙串是锁的，写密码会失败（errSecInteractionNotAllowed）。
            // 后台/锁屏时的重建本来就沿用已存的密码，这时跳过这次写。
            // 注意：restartingAutomatically 在 guardCarHotspot 的回调前就被复位成 false，
            // 只判它会把锁屏重建送进写钥匙串这条死路（实测：写完失败后静默 return，
            // 日志停在「图标大小」，看起来像重建卡住，实际一步都没起来）。
            // 没填名称/密码就不写钥匙串：以前这里会拿空 SSID 去写，
            // 顺带把一条空预设塞进网络预设列表，用户看到的就是"预设莫名其妙没了/多了一条空的"。
            if needsNetworkDetails, !config.ssid.isEmpty, !config.password.isEmpty {
                if UIApplication.shared.applicationState != .active {
                    log(CWL("锁屏状态下跳过 Wi-Fi 密码写入钥匙串，沿用已保存的密码"))
                } else {
                    try WiFiCredentials.save(config.password, for: config.ssid)
                }
            }
        }
        catch {
            if UIApplication.shared.applicationState != .active {
                log(CWL("锁屏时保存 Wi-Fi 密码失败（{1}），沿用已存密码继续重启", [String(describing: error.localizedDescription)]))
            } else {
                statusLabel.text = CWL("无法安全保存 Wi-Fi 密码，请重试。"); return false
            }
        }
        // 空 SSID 只跳过预设相关的写，别把空预设塞进列表。
        if needsNetworkDetails, !config.ssid.isEmpty {
            passwordStatus.text = WiFiCredentials.savedMessage(for: config.ssid)
            UserDefaults.standard.set(config.ssid, forKey: "wifiSSID")
            UserDefaults.standard.set(Int(config.wifiChannel), forKey: "wifiChannel")
            WiFiPresetStore.upsert(ssid: config.ssid, channel: config.wifiChannel, isOpen: openNetworkSwitch.isOn)
            WiFiPresetStore.noteSubnet(for: config.ssid)
            refreshWiFiPresetMenu()
        }
        audioSettingChanged()
        UserDefaults.standard.set(resolutionControl.selectedSegmentIndex, forKey: "displayResolutionIndex")
        saveDisplaySettings()
        UserDefaults.standard.set(pictureInPictureTiming.selectedSegmentIndex != 0, forKey: "pictureInPictureEnabled")
        UserDefaults.standard.set(pictureInPictureTiming.selectedSegmentIndex, forKey: "pictureInPictureTiming")
        UserDefaults.standard.set(videoOutputSwitch.isOn, forKey: "videoOutputEnabled")
        saveHeadUnitOutput()
        if config.videoOutputPort != nil { saveBrowserPorts() }
        if modeControl.selectedSegmentIndex != 2 { UserDefaults.standard.set(config.name, forKey: "receiverName") }
        return true
    }
    @objc private func testSameDeviceTransport() {
        guard !running else {
            statusLabel.text = CWL("请先停止 CarPlay，再测试本机传输。")
            saveTransportProbeResult(CWL("blocked: CarPlay 正在运行"))
            return
        }
        transportProbeButton.isEnabled = false
        transportProbe.stop()
        do {
            let identifier = "guodutongxun-Transport-Probe-\(UUID().uuidString)"
            try transportProbe.start(withIdentifier: identifier, transportType: 2)
            statusLabel.text = CWL("本机传输能力可用")
            log(CWL("CoreAccessories 已创建并发布 protocol-4 iAP2 endpoint"))
            saveTransportProbeResult(CWL("success: CoreAccessories 已发布 protocol-4 iAP2 endpoint"))
        } catch {
            statusLabel.text = CWL("本机传输能力不可用")
            log(CWL("CoreAccessories 传输测试失败：{1}", [String(describing: error.localizedDescription)]))
            saveTransportProbeResult("failure: \(error.localizedDescription)")
        }
        transportProbe.stop()
        transportProbeButton.isEnabled = true
    }
    private func saveTransportProbeResult(_ result: String) {
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let value = "\(ISO8601DateFormatter().string(from: Date()))\n\(result)\n"
        do {
            try value.write(to: documents.appendingPathComponent("transport-probe.txt"), atomically: true, encoding: .utf8)
        } catch {
            log(CWL("无法保存传输测试结果：{1}", [String(describing: error.localizedDescription)]))
        }
    }
    private func loadIdentity() {
        let importing = ProcessInfo.processInfo.arguments.contains("--import-mfi-identity")
        do {
            if importing {
                identity = try AccessoryIdentityStore.importFromDocuments()
                log(CWL("MFi 身份验证通过并已保存到本机 Keychain"))
                saveIdentityImportResult(CWL("success: MFi 身份已验证并保存到 Keychain"))
            } else if let keychainIdentity = try? AccessoryIdentityStore.load() {
                identity = keychainIdentity
                log(CWL("已从 Keychain 载入 MFi 身份，ECDSA 自检通过"))
            } else {
                identity = try AccessoryIdentityStore.loadFromBundle()
                log(CWL("已从内置资源载入 MFi 身份，ECDSA 自检通过"))
            }
            startButton.isEnabled = true
            statusLabel.text = CWL("可以开始连接")
        } catch {
            identity = nil
            statusLabel.text = CWL("尚未导入有效的 MFi 身份"); startButton.isEnabled = false
            log(CWL("请通过 Documents/IdentityImport 导入 certificate.p7b、leaf.cer 和 private.x963。错误：{1}", [String(describing: error.localizedDescription)]))
            if importing { saveIdentityImportResult("failure: \(error.localizedDescription)") }
        }
    }
    private func saveIdentityImportResult(_ result: String) {
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let value = "\(ISO8601DateFormatter().string(from: Date()))\n\(result)\n"
        do {
            try value.write(to: documents.appendingPathComponent("identity-import-result.txt"), atomically: true, encoding: .utf8)
        } catch {
            log(CWL("无法保存身份导入结果：{1}", [String(describing: error.localizedDescription)]))
        }
    }
    /// 小组件 / 锁屏 / 控制中心点了「开始连接」：没在运行就当点一下启动；已经在跑就回全屏。
    @objc private func connectFromShortcut() {
        log(CWL("收到小组件/控制中心的开始连接请求"))
        if running || waitingForNetwork {
            showFullscreen()
            return
        }
        toggleReceiver()
    }

    @objc private func toggleReceiver() {
        // 内部自动重启时绝不能走「停止」这一支：上次锁屏重建里 Wi-Fi 还没回来，
        // waitingForNetwork 是 true，于是每一步都被当成用户点停止，wantsAutoRecovery
        // 被清掉，之后解锁也不再自动回连（实测就是这么挂死的）。
        if !restartingAutomatically, running || waitingForNetwork {
            wantsAutoRecovery = false
            userStopped = true
            recoveryAttempts = 0
            autoRestartAttempt = 0
            // 内部自动重建也走这里，别把原因写死成「点了停止」，否则日志里
            // 分不清是用户手点还是程序自己重启的（排查闪屏最需要区分这一点）。
            stop(CWL(restartingAutomatically ? "自动重建 CarPlay（内部重启）" : "点了停止/切换按钮"))
            // 手动停止后给一段冷却：60 秒内不再自动连回去，避免"刚停又弹回来"；
            // 冷却结束若车机热点还在，会自己再连一次，不用人盯着。
            if !restartingAutomatically {
                HotspotAutoStart.shared.pause(for: 60)
                log(CWL("手动停止：60 秒内不再自动连接，之后车机热点还在就会再试"))
            }
            return
        }
        if restartingAutomatically {
            // 清掉上一次「等 Wi-Fi」留下的等待态，别让重建一进来就空转。
            waitingForNetwork = false
            networkStartupTask?.cancel()
            networkStartupTask = nil
        }
        // 车机热点校验：当前不是 GEELY 开头的热点就不让启动
        guardCarHotspot { [weak self] in self?.performToggleReceiver() }
    }

    /// 真正启动接收的那一段（过了车机热点校验才会走到这里）
    /// 用户正在某个输入框里打字（典型是输 Wi-Fi 密码）。
    /// 后台自动连接如果这时候闯进来，会 endEditing 把键盘收掉，人就没法接着输。
    private var isTypingInField: Bool {
        [nameField, ipField, ssidField, passwordField, channelField, pandaAddressField]
            .contains { $0.isFirstResponder }
    }

    /// 这次启动是不是「自动」发起的（车机热点探测/看门狗），而不是用户点的。
    private var pendingAutoStart = false

    private func performToggleReceiver() {
        // 自动发起的启动不许打断正在打字的人：键盘一收，密码就输不完了。
        let autoTriggered = pendingAutoStart
        pendingAutoStart = false
        if autoTriggered, isTypingInField {
            log(CWL("正在输入内容，先不自动连接（输完、车机还在会自动再连）"))
            HotspotAutoStart.shared.pause(for: 20)
            return
        }
        if !restartingAutomatically { networkRestartCount = 0; HotspotAutoStart.shared.resume() }
        clearStartupHint()
        updateCheckTask?.cancel()
        view.endEditing(true)
        refreshNetworkAddresses()
        let channel = UInt8(channelField.text ?? "") ?? 36
        guard (1...196).contains(channel) else {
            revealSettings(); statusLabel.text = CWL("兼容信道请输入 1–196，或留空使用默认值 36。"); return
        }
        let outputPort: UInt16?
        let httpsPort: UInt16?
        if outputMode == .browser && videoOutputSwitch.isOn {
            if let error = browserPortError {
                statusLabel.text = error
                revealSettings(output: true)
                return
            }
            outputPort = browserPort
            httpsPort = secureBrowserPort
        } else if outputMode == .airPlay {
            guard let browserPort else {
                revealSettings(output: true)
                return
            }
            outputPort = browserPort
            httpsPort = nil
        } else {
            outputPort = nil
            httpsPort = nil
        }
        // 已经连在 GEELY 车机热点上时不需要密码：那条密码是给 App 自己连网用的。
        guard !needsNetworkDetails || openNetworkSwitch.isOn || joinedCarHotspot || !(passwordField.text ?? "").isEmpty else {
            statusLabel.text = CWL("请输入 Wi-Fi 密码；开放网络请选择“无密码”。")
            revealSettings(wifi: true); return
        }
        let password = !needsNetworkDetails || openNetworkSwitch.isOn ? "" : (passwordField.text ?? "")
        if modeControl.selectedSegmentIndex == 2 {
            guard let identity, let target = remoteTarget else {
                statusLabel.text = CWL("请先选择 iPad 接收端，并确保两台设备位于同一 Wi-Fi。"); return
            }
            let config = ReceiverConfiguration(name: target.name, address: target.address,
                ssid: ssidField.text ?? "", password: password, port: target.port,
                wifiChannel: channel, audioEnabled: false, videoOutputPort: nil, deviceID: target.deviceID)
            do { try config.validate(requiresLocalAddress: false) } catch {
                revealSettings(); statusLabel.text = error.localizedDescription; return
            }
            guard saveSettings(config) else { return }
            if keepAliveSwitch.isOn { keepAlive.start() }
            view.endEditing(true); running = true; sessionStartedAt = Date(); modeControl.isEnabled = false; setEditing(false)
            receiverPicker.isEnabled = false; receiverBrowser.stop()
            UIApplication.shared.isIdleTimerDisabled = true
            startButton.setTitle(CWL("停止 iPad 连接"), for: .normal)
            log(CWL("正在请求把本机 CarPlay 投送到 {1}（{2}:{3}）", [String(describing: target.name), String(describing: target.address), String(describing: target.port)]))
            sameDevice.start(configuration: config, identity: identity, expectsLocalControl: false)
            return
        }
        if modeControl.selectedSegmentIndex == 1 {
            guard let identity else { return }
            CarPlayAudio.prefersCarBluetooth = (soundOutput == .carBluetooth)
            if outputMode == .panda {
                log(CWL("身份载荷里的车机蓝牙名：{1}", [PandaEasyConn.phoneBluetoothName()]))
            }
            // 锁屏重建时 Wi-Fi 地址常常一瞬间读不到（车机拆链会连带关热点再开），
            // 这时用上一次成功的地址顶上，别让重建空转成 running=0。
            let address = localCarPlayAddress ?? (restartingAutomatically ? lastKnownCarAddress : nil)
            guard let address else {
                // 自动发起、又根本没有 Wi-Fi 地址（手机连着 4G/5G，车机热点也没连）：
                // 这时候进 waitForLocalNetwork 会把界面锁 60 秒、把键盘收掉，人连密码都输不完。
                // 直接放弃这一轮，等真的连上 Wi-Fi 再说。
                if autoTriggered {
                    log(CWL("手机现在没有 Wi-Fi 地址（车机热点也没连），本轮自动连接跳过"))
                    HotspotAutoStart.shared.pause(for: 60)
                    return
                }
                waitForLocalNetwork(); return
            }
            lastKnownCarAddress = address
            // build 47：对齐 1.0.9（CarWithinPanda 1.0.9-285）的声音做法——App 完全不接管音频，
            // 不向 iOS 宣告音频流，声音全部交给 iPhone 当前的声音输出（已配对的车机蓝牙就走车机音响）。
            var config = ReceiverConfiguration(name: nameField.text ?? "熊猫", address: address,
                ssid: ssidField.text ?? "", password: password, wifiChannel: channel, audioEnabled: false,
                videoOutputPort: outputPort, secureVideoOutputPort: httpsPort,
                deviceID: ReceiverConfiguration.persistentDeviceID())
            if !restartingAutomatically { autoRestarts = 0; lightLevel = 0; reportedScreen = nil; primaryViewer = nil }
            configureDisplay(&config)
            do { try config.validate(requiresWiFiCredentials: needsNetworkDetails && !joinedCarHotspot) } catch {
                log(CWL("无法启动 CarPlay：{1}", [String(describing: error.localizedDescription)]))
                revealSettings(); statusLabel.text = error.localizedDescription; return
            }
            liveDisplay = DisplayPlan(width: config.width, height: config.height, fps: config.maxFPS,
                                      codec: config.videoCodec, iconWidthMM: config.widthPhysicalMM)
            updateVideoAspect()
            guard saveSettings(config) else { log(CWL("保存设置失败，本次启动中止（不会再静默）")); return }
            sessionHasVehicleButton = CarPlayInfo.vehicleButtonSize(in: config) != nil
            // Activate while foregrounded, before the virtual CarPlay route is selected.
            // Waiting until willResignActive can fail to acquire an audio session on CarAudio.
            if keepAliveSwitch.isOn { keepAlive.start() }
            view.endEditing(true)
            userStopped = false
            running = true; sessionStartedAt = Date(); modeControl.isEnabled = false; setEditing(false)
            updatePreviewCover()
            startButton.setTitle(CWL("停止 CarPlay"), for: .normal)
            startButton.configuration?.image = UIImage(systemName: "stop.fill")
            statusLabel.text = CWL("正在启动 CarPlay…")
            UIApplication.shared.isIdleTimerDisabled = true
            let startupID = UUID()
            localStartupID = startupID
            receiver.onListening = { [weak self] port in
                guard let self, self.running, self.localStartupID == startupID else { return }
                var live = config; live.port = port
                self.controlBrowser.start()
                self.sameDevice.start(configuration: live, identity: identity)
            }
            prepareExternalOutput(configuration: config)
            let startCallAt = ProcessInfo.processInfo.systemUptime
            receiver.start(configuration: config, identity: identity, preferredViewer: primaryViewer)
            let startMs = (ProcessInfo.processInfo.systemUptime - startCallAt) * 1000
            log(CWL("接收器启动调用返回：{1} ms", [String(format: "%.0f", startMs)]))
            watchStartupAddress(address)
            return
        }
        guard let identity else { return }
        let addresses = ReceiverConfiguration.localIPv4Addresses()
        if !addresses.contains(ipField.text ?? "") { ipField.text = browserAddress ?? addresses.first }
        // iOS 16 适配（对齐上游 CarWithinPro port117q）：熊猫模式也必须在 /info 里宣告音频能力。
        // 不宣告时 features 会掉 bit 9/11/20/22/26，iPhone 判定接收端“没有媒体能力”，
        // 只发一条不带 streams 的初始 SETUP，永远不请求 110 屏幕流 —— 现象就是一直停在
        // 「正在初始化」，车机那边什么都拿不到。宣告后 features 回到完整 0x615653aee2。
        // 代价是 iOS 会把音频路由交给这个虚拟接收器：所以音频流一律静默丢弃（不启动
        // AVAudioEngine、不改 AVAudioSession），不出声、不抢路由。
        // 开关：UserDefaults 键 panda.declareAudio，缺省 true（改成 false 即回到老行为）。
        let declareAudio = UserDefaults.standard.object(forKey: "panda.declareAudio") as? Bool ?? true
        let declaresAudio = outputMode == .panda ? declareAudio : soundOutput != .phone
        if outputMode == .panda {
            CarPlayAudio.silentPlayback = declaresAudio
            log(CWL("熊猫模式宣告音频={1}：iPhone 才会下发 110 屏幕流；音频流静默丢弃", [declaresAudio ? CWL("是") : CWL("否（画面可能起不来）")]))
        }
        var config = ReceiverConfiguration(name: nameField.text ?? "熊猫", address: ipField.text ?? "",
            ssid: ssidField.text ?? "", password: password, wifiChannel: channel, audioEnabled: declaresAudio,
            videoOutputPort: outputPort, secureVideoOutputPort: httpsPort,
            deviceID: ReceiverConfiguration.persistentDeviceID())
        configureDisplay(&config)
        do { try config.validate(requiresWiFiCredentials: needsNetworkDetails) } catch {
            statusLabel.text = error.localizedDescription
            log(CWL("无法启动：{1}", [String(describing: error.localizedDescription)]))
            revealSettings(wifi: config.ssid.isEmpty)
            return
        }
        guard saveSettings(config) else { return }
        sessionHasVehicleButton = CarPlayInfo.vehicleButtonSize(in: config) != nil
        if keepAliveSwitch.isOn { keepAlive.start() }
        view.endEditing(true)
        running = true; sessionStartedAt = Date(); modeControl.isEnabled = false; setEditing(false); startButton.setTitle(CWL("停止接收"), for: .normal)
        startButton.configuration?.image = UIImage(systemName: "stop.fill")
        UIApplication.shared.isIdleTimerDisabled = true; statusLabel.text = CWL("正在启动接收服务…")
        receiver.onListening = { [weak self] port in
            guard let self, self.running else { return }
            var live = config; live.port = port
            self.statusLabel.text = CWL("正在等待 iPhone 连接")
            if self.bluetoothSetupSwitch.isOn { self.bluetooth.start(configuration: live) }
        }
        prepareExternalOutput(configuration: config)
        receiver.start(configuration: config, identity: identity)
    }
    private var localCarPlayAddress: String? {
        outputMode.usesInstrumentWiFi ? ReceiverConfiguration.wifiIPv4Address() : browserAddress
    }

    private func refreshNetworkAddresses() {
        refreshBrowserAddressLabels()
    }

    private func waitForLocalNetwork() {
        waitingForNetwork = true
        modeControl.isEnabled = false
        setEditing(false)
        startButton.setTitle(CWL("取消连接"), for: .normal)
        statusLabel.text = CWL("正在等待 Wi-Fi 分配 IP 地址…")
        networkStartupTask?.cancel()
        networkStartupTask = Task { [weak self] in
            var candidate: String?
            for round in 0..<120 {
                if round > 0, round % 20 == 0 {
                    self?.log(CWL("仍在等 Wi-Fi 分配地址（已等 {1} 秒），热点连上就自动开始", ["\(round / 2)"]))
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, let self else { return }
                let address = self.localCarPlayAddress
                // 锁屏重建时 App 不在前台，但保活/画中画还在跑，照样要把流起回来；
                // 只认前台会让锁屏自动重连永远等不到。
                let canStartNow = UIApplication.shared.applicationState == .active
                    || self.keepAlive.isRunning || self.pictureInPicture.isActive || self.restartingAutomatically
                if let address, address == candidate, canStartNow {
                    self.waitingForNetwork = false
                    self.modeControl.isEnabled = true
                    self.setEditing(true)
                    self.restartingAutomatically = self.networkRestartCount > 0
                    self.toggleReceiver()
                    self.restartingAutomatically = false
                    return
                }
                candidate = address
            }
            guard let self else { return }
            self.waitingForNetwork = false
            if UIApplication.shared.applicationState != .active {
                // 锁屏时等不到地址（车机拆链会顺手关热点），别判死刑：继续等它回来再连。
                self.log(CWL("锁屏等 Wi-Fi 地址超时：15 秒后再试"))
                self.scheduleLockedRetry()
                return
            }
            self.stop(CWL("一直没拿到 Wi-Fi 地址"))
            self.statusLabel.text = CWL("未获得 Wi-Fi 地址。请连接正确的 Wi-Fi 后重试。")
        }
    }

    private func watchStartupAddress(_ initialAddress: String) {
        networkStartupTask?.cancel()
        networkStartupTask = Task { [weak self] in
            var candidate: String?
            var stableSamples = 0
            var lostAddress = false
            for _ in 0..<90 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, let self, self.running, !self.displayedVideo else { return }
                let address = self.localCarPlayAddress
                self.refreshNetworkAddresses()
                if address == nil { lostAddress = true }
                if address != candidate { candidate = address; stableSamples = 0 }
                stableSamples += 1
                guard let address, address != initialAddress || lostAddress, stableSamples >= 3,
                      self.networkRestartCount < 2, UIApplication.shared.applicationState == .active else { continue }
                self.networkRestartCount += 1
                self.log(CWL("启动期间 Wi-Fi 已切换或恢复，使用当前地址重新连接 CarPlay"))
                self.stop(CWL("启动期间 Wi-Fi 切换"))
                self.restartingAutomatically = true
                self.toggleReceiver()
                self.restartingAutomatically = false
                return
            }
        }
    }

    private func startMemoryWatch() {
        memoryWatch?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "guodutongxun.memory"))
        timer.schedule(deadline: .now() + 10, repeating: 10)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let (current, peak) = Self.memoryFootprint()
            let mb = Int(current / 1_048_576), peakMB = Int(peak / 1_048_576)
            if peakMB > self.peakFootprintMB { self.peakFootprintMB = peakMB }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.running else { return }
                self.log(CWL("内存占用 {1} MB（峰值 {2} MB）", ["\(mb)", "\(peakMB)"]))
            }
        }
        memoryWatch = timer
        timer.resume()
    }

    private func stopMemoryWatch() {
        memoryWatch?.cancel()
        memoryWatch = nil
    }

    private static func memoryFootprint() -> (UInt64, UInt64) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebased in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebased, &count)
            }
        }
        guard result == KERN_SUCCESS else { return (0, 0) }
        return (UInt64(info.phys_footprint), UInt64(info.ledger_phys_footprint_peak))
    }

    private func stop(_ reason: String = "", preserveBackground: Bool = false) {
        if !preserveBackground { endAutoRestartWindow(log: false) }
        if running, let startedAt = sessionStartedAt {
            let seconds = Int(Date().timeIntervalSince(startedAt))
            log(CWL("本次连接持续 {1} 秒（停止原因：{2}）", ["\(seconds)", reason.isEmpty ? CWL("未指明") : reason]))
        }
        sessionStartedAt = nil
        stopMemoryWatch()
        if !preserveBackground { LiveCastActivity.end() }
        bluetoothAudioLost = false
        localStartupID = nil
        networkStartupTask?.cancel()
        networkStartupTask = nil
        waitingForNetwork = false
        clearStartupHint()
        airPlayReady = false
        airPlayItemObservation = nil
        airPlayRouteObservation = nil
        airPlayTimeObservation = nil
        airPlayHealthTimer?.invalidate(); airPlayHealthTimer = nil
        airPlayLastVideoAt = nil; airPlayWaitingSince = nil
        airPlaySourceWasStale = false
        airPlayPlayer?.pause()
        airPlayPlayer?.replaceCurrentItem(with: nil)
        airPlayPlayer?.allowsExternalPlayback = false
        airPlayPlayer = nil
        airPlayStreamID = nil; airPlayStreamURL = nil
        airPlayRetryButton.isHidden = true
        updateAirPlayStatus(CWL("等待启动 CarPlay。"))
        running = false
        pandaHeadUnitConnected = false
        sessionHasVehicleButton = false
        screenAdaptation?.cancel(); screenAdaptation = nil
        reportedScreen = nil; primaryViewer = nil; pendingRestartReason = nil
        pipRecoveryWork?.cancel(); pipRecoveryWork = nil; pipRecoveryAttempts = 0
        if preserveBackground {
            // 自动重启只拆 CarPlay/亿连这一层，后台这层必须活着：
            // 画中画、锁屏卡片、音频后台会话一旦停掉，锁屏时 App 立刻被系统挂起，
            // 排好的重启定时器根本不会跑，只能等用户解锁才恢复。
            if !keepAlive.isRunning { _ = keepAlive.start() }
        } else {
            pictureInPicture.stop(); keepAlive.stop()
        }
        skippedLocalVideo = false
        hideFullscreen(); videoActions.isHidden = true; controlBar.isHidden = true
        displayedVideo = false; didRequestImmediatePiP = false
        // 后台重建（锁屏回连）时小窗还在用这块图层：保留最后一帧继续重投，
        // 让小窗一直有新样本，系统才不会把 App 挂起；前台正常停止则清画面。
        let keepPicture = preserveBackground || pictureInPicture.isActive || pictureInPicture.isStarting
        videoSurface.reset(preservePicture: keepPicture)
        if keepPicture, videoSurface.hasPictureToKeepAlive {
            log(CWL("小窗还在：保留最后一帧继续喂，等回连"))
        }
        updatePreviewCover()
        receiver.onListening = nil; bluetooth.stop(); sameDevice.stop(); controlBrowser.stop(); receiver.stop()
        receiverBrowser.stop()
        modeControl.isEnabled = true
        UIApplication.shared.isIdleTimerDisabled = false; setEditing(true)
        modeChanged()
        refreshHomeStatus()
        if identity == nil { statusLabel.text = CWL("需要导入 MFi 身份") }
        log(CWL("CarPlay 接收已停止"))
    }

    // MARK: - 画中画被系统收走后的自动恢复（倒车场景）

    private func schedulePictureInPictureRecovery() {
        pipRecoveryWork?.cancel()
        pipRecoveryAttempts = 0
        stepPictureInPictureRecovery()
    }

    /// 开画中画之前先把源图层摆正。
    /// 系统是照这块图层的尺寸和比例建小窗的：比例不对，小窗就成了「上面一帧、下面一片黑」。
    /// 首页车卡本身就是 2:1，这时候不用搬；在导航页/全屏里（竖屏或别的比例）才搬回比例正确的容器。
    private func preparePictureInPictureSource() {
        view.layoutIfNeeded()
        let target = videoSurface.pictureAspect ?? 2.0
        let current = videoSurface.bounds.width / max(videoSurface.bounds.height, 1)
        // 比例本来就对（首页车卡就是 2:1）时什么都不做：多一次布局/喂帧就可能让系统拒掉启动。
        guard abs(current - target) > 0.08, fullscreenContainer == nil else { return }
        videoSurface.fillsContainer = false
        restoreInlineVideoSurface()
        view.layoutIfNeeded()
        videoSurface.refreshPictureGeometry()
        log(CWL("画中画源已摆正：{1}", [videoSurface.geometryDescription]))
    }

    private func stepPictureInPictureRecovery() {
        guard running else { return }
        if pictureInPicture.isActive { return }
        guard UIApplication.shared.applicationState == .background else { return }
        if pipRecoveryAttempts >= 40 {
            log(CWL("系统画中画 80 秒没能恢复，停止投屏"))
            stop(CWL("画中画 80 秒没恢复"))
            return
        }
        if !keepAlive.isRunning { _ = keepAlive.start() }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.running else { return }
            if self.pictureInPicture.isActive { return }
            self.preparePictureInPictureSource()
            _ = self.pictureInPicture.start()
            self.stepPictureInPictureRecovery()
        }
        pipRecoveryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }

    /// 画中画占位画面：粉色渐变 + 一句「正在连接车机」，避免没有首帧时画中画是一片黑。
    private lazy var pipPlaceholderImage: UIImage = {
        let size = CGSize(width: 1024, height: 500)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { context in
            let cg = context.cgContext
            let colors = [UIColor(red: 1.0, green: 0.90, blue: 0.93, alpha: 1).cgColor,
                          UIColor(red: 0.97, green: 0.68, blue: 0.78, alpha: 1).cgColor]
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                         colors: colors as CFArray, locations: [0, 1]) {
                cg.drawLinearGradient(gradient, start: .zero,
                                      end: CGPoint(x: size.width, y: size.height), options: [])
            }
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            let title = CWL("Panda") as NSString
            title.draw(in: CGRect(x: 0, y: 196, width: size.width, height: 56),
                       withAttributes: [.font: UIFont.systemFont(ofSize: 34, weight: .heavy),
                                        .foregroundColor: UIColor(red: 0.545, green: 0.078, blue: 0.216, alpha: 1),
                                        .paragraphStyle: paragraph])
            let hint = CWL("正在连接车机…") as NSString
            hint.draw(in: CGRect(x: 0, y: 256, width: size.width, height: 40),
                      withAttributes: [.font: UIFont.systemFont(ofSize: 24, weight: .medium),
                                       .foregroundColor: UIColor(red: 0.545, green: 0.078, blue: 0.216, alpha: 0.7),
                                       .paragraphStyle: paragraph])
        }
    }()

    private func clearStartupHint() {
        startupHintTask?.cancel()
        startupHintTask = nil
        startupHintGeneration = UUID()
        startupHint.text = nil
        startupHint.isHidden = true
    }

    private func scheduleStartupHint() {
        guard modeControl.selectedSegmentIndex == 1, startupHintTask == nil else { return }
        let generation = startupHintGeneration
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.startupHintGeneration == generation, self.running,
                  !self.displayedVideo, self.modeControl.selectedSegmentIndex == 1 else { return }
            self.startupHint.text = CWL("连接较久时，可尝试在系统设置中关闭再打开 Wi-Fi。当前仍在继续连接。")
            self.startupHint.isHidden = false
        }
        startupHintTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: task)
    }
    /// 首页预览位固定显示图片：未启动是熊猫贴纸，连接后是 App 图标。
    /// 实时画面始终藏在封面后面，只供离开 App 时自动画中画使用。
    private func updatePreviewCover() {
        inlineVideoContainer.isHidden = false
        previewCover.image = UIImage(named: "HomeIdlePanda")
        // 未启动时盖熊猫贴纸；启动 CarPlay 后直接把实时画面露出来，不再有第二张过渡图。
        previewCover.isHidden = running
        inlineVideoContainer.bringSubviewToFront(previewBackdrop)
        inlineVideoContainer.bringSubviewToFront(running ? videoSurface : previewCover)
        syncHomePreviewSurface()
    }

    @objc private func modeChanged() {
        if UIDevice.current.userInterfaceIdiom == .phone { modeControl.selectedSegmentIndex = 1 }
        UserDefaults.standard.set(modeControl.selectedSegmentIndex, forKey: "connectionMode")
        let local = modeControl.selectedSegmentIndex == 1
        let remote = modeControl.selectedSegmentIndex == 2
        receiverBrowser.stop(); remoteTarget = nil
        receiverPicker.isHidden = !remote
        if remote {
            receiverPicker.menu = nil; receiverPicker.isEnabled = false
            receiverPicker.setTitle(CWL("正在搜索 iPad 接收端…"), for: .normal)
            receiverBrowser.start()
        }
        let title = remote ? CWL("连接到 iPad") : local ? CWL("Panda") : CWL("CarPlay 接收屏")
        heading.attributedText = NSMutableAttributedString(string: title, attributes: [
            .font: UIFont.systemFont(ofSize: 38, weight: .heavy),
            .foregroundColor: Self.homeInk
        ])
        explanation.isHidden = local
        explanation.text = remote ? CWL("选择一台 iPad，把这台 iPhone 的 CarPlay 投送到它的屏幕。")
            : CWL("接收另一台 iPhone 的导航、音乐和触控画面。")
        connectionHelp.text = remote
            ? CWL("让 iPhone 和 iPad 连接同一个 Wi-Fi。")
            : local ? CWL("先在系统设置内连接车机热点，再返回主页点击启动 CarPlay。")
            : CWL("先启动此接收屏，再从另一台 iPhone 发起连接。")
        refreshNetworkSummary()
        refreshVideoOutputSummary()
        startButton.isEnabled = identity != nil
        startButton.configuration?.image = UIImage(systemName: "play.fill")
        startButton.setTitle(remote ? CWL("连接到 iPad") : local ? CWL("启动 CarPlay") : CWL("启动 CarPlay 接收屏"), for: .normal)
        refreshHomeStatus()
        if identity == nil {
            statusLabel.text = CWL("需要导入 MFi 身份")
        } else if remote {
            statusLabel.text = CWL("熊猫 MINI 未连接")
        }
        refreshCurrentNetwork(requestPermission: false)
    }
    private func setEditing(_ value: Bool) {
        [nameField, ipField, ssidField, passwordField, channelField, videoOutputPortField, secureVideoOutputPortField].forEach { $0.isEnabled = value }
        openNetworkSwitch.isEnabled = value
        videoOutputSwitch.isEnabled = value && outputMode == .browser
        orientationControl.isEnabled = value
        resolutionControl.isEnabled = value
        aspectRatioControl.isEnabled = value
        frameRateControl.isEnabled = value
        codecControl.isEnabled = value
        [sizeModeControl, iconSizeControl, performanceControl].forEach { $0.isEnabled = value }
        [autoRestartSwitch, showTouchesSwitch, carButtonSwitch].forEach { $0.isEnabled = value }
        driveControl.isEnabled = value
        bluetoothSetupSwitch.isEnabled = value
        transportProbeButton.isEnabled = value
        headUnitOutput.isEnabled = value
    }
    @objc private func willResignActive() {
        guard running else { return }
        // Normally already running; retry if foreground activation failed.
        if keepAliveSwitch.isOn { keepAlive.start() }
        // 切出去这一刻自己就把画中画拉起来（`.inactive` 阶段系统才允许），
        // 别等 didEnterBackground，那时系统会拒掉，CarPlay 画面随后就停，车机反复断连。
        // 注意：这里不要再做布局/喂帧（会晃一下源图层，系统就拒第一次请求）。
        pictureInPicture.beginLeavingApp()
        nudgePictureInPicture()
    }

    private var pipNudgeWork: DispatchWorkItem?
    /// 退出 App 那一刻，系统常常先拒掉第一、第二次请求（源图层刚交出去、状态还没切完），
    /// 表现就是「要点好几次 / 退出好几秒才出小窗」。这里每 0.3 秒补推一次，
    /// 进后台也继续补（实测进后台后系统仍可能同意），起来了立刻停。
    private func nudgePictureInPicture(_ attempt: Int = 0) {
        pipNudgeWork?.cancel()
        guard attempt < 12 else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.running else { return }
            if self.pictureInPicture.isActive || self.pictureInPicture.isStarting { return }
            self.pictureInPicture.retryStart()
            // 源图层还没就绪（刚 flush / 等关键帧）时，催一路新关键帧，别干等。
            if !self.videoSurface.isReadyForPictureInPicture {
                self.receiver.requestKeyFrame(reason: CWL("画中画源未就绪"))
            }
            self.nudgePictureInPicture(attempt + 1)
        }
        pipNudgeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }
    @objc private func becameActive() {
        pipNudgeWork?.cancel()
        pipNudgeWork = nil
        refreshNetworkAddresses()
        refreshHomeWiFiName()
        // 一进 App 就先探一次车机：原来是 12 秒一轮的固定探测，而且候选里没有当前网段，
        // 这台车机在 192.168.3.1 上就一直探不到，看起来像「没有自动连接」。
        HotspotAutoStart.shared.probeSoon()
        pictureInPicture.returnedToForeground()
        receiver.setLocalVideoEnabled(true)
        if running { UIApplication.shared.isIdleTimerDisabled = true }
        resumeLocalVideo()
        pictureInPicture.sourceMayBeReady()
        // 小窗收掉后把实时画面放回原来的位置：不收这一次，首页车卡会停在黑底上（228 实测就是这样）。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, self.running else { return }
            self.restoreVideoSurface()
            self.updatePreviewCover()
            self.view.layoutIfNeeded()
        }
        if running, keepAliveSwitch.isOn { keepAlive.start() }
        if let reason = pendingRestartReason {
            pendingRestartReason = nil
            restartCarPlay(reason: reason, forPerformance: true)
        } else if !running, modeControl.selectedSegmentIndex == 1, !userStopped,
                  !isTypingInField, presentedViewController == nil {
            // 进 App 后不再自动启动 CarPlay：之前这里无条件 startRecovery，
            // 人一进 App 就被抓去起流，密码都输不完，还会把界面锁成「取消连接」。
            // 现在只在确实断过一次、且还没被用户停掉时，才等他自己点「启动本机 CarPlay」。
            log(CWL("回到 App：不自动启动 CarPlay，点「启动本机 CarPlay」再连"))
        } else {
            scheduleScreenAdaptation()
        }
    }
    @objc private func pictureInPictureTimingChanged() {
        UserDefaults.standard.set(pictureInPictureTiming.selectedSegmentIndex, forKey: "pictureInPictureTiming")
        UserDefaults.standard.set(pictureInPictureTiming.selectedSegmentIndex != 0, forKey: "pictureInPictureEnabled")
        didRequestImmediatePiP = false
        pictureInPicture.cancelPendingStart()
        updatePictureInPicturePolicy()
    }

    private func updatePictureInPicturePolicy() {
        let timing = pictureInPictureTiming.selectedSegmentIndex
        // 没有预览帧也允许自动开启：显示层里会先有占位帧撑着
        pictureInPicture.setAutomatic(running && timing != 0)
        guard running, timing == 2, !didRequestImmediatePiP,
              presentedViewController == nil else { return }
        didRequestImmediatePiP = true
        _ = pictureInPicture.start()
    }

    // MARK: Follow the head unit

    private func browserReportedDisplay(_ display: BrowserDisplay?, viewerID: UUID?) {
        guard running else { return }
        reportedScreen = display.map(CarScreenStore.record)
        primaryViewer = viewerID
        refreshScreenMenu()
        scheduleScreenAdaptation()
    }

    private func scheduleScreenAdaptation() {
        screenAdaptation?.cancel(); screenAdaptation = nil
        guard running, reportedScreen != nil, modeControl.selectedSegmentIndex == 1 else { return }
        // Refresh rate and viewport reports can arrive separately. Apply the settled plan once.
        let work = DispatchWorkItem { [weak self] in self?.adaptToPrimaryScreen() }
        screenAdaptation = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    private func adaptToPrimaryScreen() {
        guard running, UIApplication.shared.applicationState == .active,
              let screen = reportedScreen, let live = liveDisplay else { return }
        let wanted = planDisplay(for: screen)
        // Ignore differences under 4 %: rounding, or a browser bar appearing.
        func near(_ a: Int, _ b: Int) -> Bool { abs(a - b) * 25 <= max(a, b) }
        let sizeChanged = !(near(wanted.width, live.width) && near(wanted.height, live.height))
        var changes: [String] = []
        if sizeChanged { changes.append("\(live.width)×\(live.height) → \(wanted.width)×\(wanted.height)") }
        if wanted.fps != live.fps { changes.append("\(live.fps) → \(wanted.fps) FPS") }
        if wanted.codec != live.codec { changes.append("\(live.codec.displayName) → \(wanted.codec.displayName)") }
        if wanted.iconWidthMM != live.iconWidthMM { changes.append(CWL("图标大小")) }
        guard !changes.isEmpty else { return }
        restartCarPlay(reason: CWL("跟随主接收屏幕（{1}）", [String(describing: changes.joined(separator: "，"))]))
    }
    private func browserStruggling(peer: String, reason: String) {
        log(CWL("浏览器 {1} 持续卡顿（{2}）", [String(describing: peer), String(describing: reason)]))
        guard autoRestartSwitch.isOn, running, lightLevel < 2 else { return }
        lightLevel += 1
        requestRestart(reason: lightLevel == 1 ? CWL("画面卡顿，改用 30 FPS") : CWL("画面卡顿，改用 720P"))
    }
    private func requestRestart(reason: String) {
        guard autoRestarts < 2 else { log(CWL("本次连接已自动重启 2 次，不再重启：{1}", [String(describing: reason)])); return }
        // Restarting off screen would drop the background keep-alive; wait until the app is back.
        guard UIApplication.shared.applicationState == .active else {
            pendingRestartReason = reason; log(CWL("回到 guodutongxun 后重启：{1}", [String(describing: reason)])); return
        }
        restartCarPlay(reason: reason, forPerformance: true)
    }
    /// 保活刚把静音播放抢回来时主动核一次会话。
    /// 进程活下来不代表 CarPlay 还在：断链常常发生在挂起那段，而 2 秒看门狗在锁屏时不跑。
    /// 锁屏期间重建失败后每 15 秒再试一次：iOS 对新会话有限制，早一秒晚一秒都不同，
    /// 一直试到成功或回前台为止，免得整段时间都干等解锁。
    private func scheduleLockedRetry() {
        guard UIApplication.shared.applicationState != .active, lockedRetryCount < 30, lockedRetryWork == nil else { return }
        lockedRetryCount += 1
        log(CWL("锁屏时还没起来：1.5 秒后再试（第 {1} 次，最多 30 次）", ["\(lockedRetryCount)"]))
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lockedRetryWork = nil
            guard !self.running, self.modeControl.selectedSegmentIndex == 1,
                  UIApplication.shared.applicationState != .active else { return }
            self.recoveryAttempts = 0
            self.lastRecoveryAttemptAt = .distantPast
            self.log(CWL("锁屏重试开始：第 {1} 次就地重建", ["\(self.lockedRetryCount)"]))
            self.startRecovery(reason: CWL("锁屏重试"))
        }
        lockedRetryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    private func cancelLockedRetry() {
        lockedRetryWork?.cancel()
        lockedRetryWork = nil
        lockedRetryCount = 0
    }

    private func verifySessionAfterKeepAlive() {
        guard modeControl.selectedSegmentIndex == 1 else { return }
        if running {
            let idle = Date().timeIntervalSince(lastSessionActivityAt)
            guard idle > 12 else { return }
            log(CWL("保活恢复后核对：会话已 {1} 秒没动静，重建 CarPlay", [String(format: "%.0f", idle)]))
            restartCarPlay(reason: CWL("保活恢复后会话静默"))
        } else if wantsAutoRecovery {
            log(CWL("保活恢复后核对：CarPlay 已不在运行，立刻恢复"))
            startRecovery(reason: CWL("保活恢复后核对"))
        }
    }

    /// 意外断连后的自动恢复：带次数上限和最短间隔，避免坏环境下无限重启空转。
    /// 后台/锁屏时先排队，回到前台立刻补一次（挂起期间定时器不会跑）。
    private func startRecovery(reason: String) {
        guard modeControl.selectedSegmentIndex == 1 else { return }
        guard Date().timeIntervalSince(lastRecoveryAttemptAt) > 3 else { return }
        // 手机根本没连 Wi-Fi（也没记住过车机地址）：重试多少次都起不来，只会一直空转、
        // 还把界面锁成「取消连接」。等 Wi-Fi 真连上、热点探测再叫醒。
        guard localCarPlayAddress != nil || lastKnownCarAddress != nil else {
            log(CWL("现在没有 Wi-Fi 地址，自动恢复先不试了：连上车机热点后会自动继续"))
            return
        }
        guard recoveryAttempts < 3 else {
            log(CWL("连续 {1} 次自动恢复都没成功，请手动点一次「启动 CarPlay」", ["\(recoveryAttempts)"]))
            return
        }
        let active = UIApplication.shared.applicationState == .active
        // 锁屏断连也要能自己回来：只要静音保活还在跑（进程就还活着），用后台执行窗口
        // 把「关掉 → 重开」走完；保活已经没了才排队等回前台——挂起时定时器不会跑。
        guard active || keepAlive.isRunning || keepAliveSwitch.isOn else {
            log(CWL("断连时 App 在后台且保活没在跑，已排队：回到前台立刻恢复 CarPlay"))
            return
        }
        recoveryAttempts += 1
        lastRecoveryAttemptAt = Date()
        log(active ? CWL("连接意外中断，自动恢复第 {1} 次：{2}", ["\(recoveryAttempts)", String(describing: reason)])
                   : CWL("锁屏状态下断连，后台直接重建第 {1} 次：{2}", ["\(recoveryAttempts)", String(describing: reason)]))
        beginAutoRestartWindow()
        runAutoRestart(step: 1, screen: reportedScreen, viewer: primaryViewer, level: lightLevel, count: autoRestarts)
    }

    private func restartCarPlay(reason: String, forPerformance: Bool = false) {
        guard running, modeControl.selectedSegmentIndex == 1 else { return }
        if forPerformance {
            guard autoRestarts < 2 else { return }
            autoRestarts += 1
        }
        let gap = Date().timeIntervalSince(lastRestartCarPlayAt)
        if gap < 3 {
            let wait = 3 - gap
            log(CWL("刚重启过 {1} 秒，等 {2} 秒再重启，免得来回断连", [String(format: "%.1f", gap), String(format: "%.1f", wait)]))
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                guard let self else { return }
                if self.running {
                    self.restartCarPlay(reason: reason, forPerformance: forPerformance)
                } else if !self.userStopped {
                    self.startRecovery(reason: reason)
                }
            }
            return
        }
        lastRestartCarPlayAt = Date()
        log(CWL("自动重启 CarPlay：{1}", [String(describing: reason)]))
        let keepScreen = reportedScreen, keepViewer = primaryViewer, level = lightLevel, count = autoRestarts
        beginAutoRestartWindow()
        stop(CWL("自动重启 CarPlay（{1}）", [String(describing: reason)]), preserveBackground: true)
        statusLabel.text = CWL("正在按新的画面设置重启 CarPlay…")
        runAutoRestart(step: 1, screen: keepScreen, viewer: keepViewer, level: level, count: count)
    }

    /// 重启窗口：向系统申请一段后台执行时间，配合保活的音频会话，
    /// 保证锁屏状态下也能把「关掉 → 重新启动 CarPlay」走完。
    private func beginAutoRestartWindow() {
        endAutoRestartWindow(log: false)
        autoRestartBgTask = UIApplication.shared.beginBackgroundTask(withName: "panda.autoRestartCarPlay") { [weak self] in
            guard let self else { return }
            self.log(CWL("自动重启的后台窗口到期，系统准备挂起 App"))
            self.endAutoRestartWindow(log: false)
        }
        if autoRestartBgTask != .invalid { log(CWL("已申请后台执行窗口，锁屏时也能完成重启")) }
        startRestartHeartbeat()
    }

    /// 重建期间每 0.3 秒在后台线程打一次心跳。
    /// 日志里出现「空档」时，靠它区分两种完全不同的故障：
    /// 心跳照常打 = 进程活着、是接收器那一步卡住；心跳也断了 = 整进程被系统挂起。
    /// 以前没有这条，只能靠猜。
    private func startRestartHeartbeat() {
        restartHeartbeat?.cancel()
        heartbeatTick = 0
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + .milliseconds(300), repeating: .milliseconds(300))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.heartbeatTick += 1
            let tick = self.heartbeatTick
            DispatchQueue.main.async { [weak self] in
                guard let self, self.running == false || self.restartingAutomatically else { return }
                let app: String
                switch UIApplication.shared.applicationState {
                case .active: app = "前台"
                case .inactive: app = "切换中"
                case .background: app = "后台"
                @unknown default: app = "未知"
                }
                let bg = UIApplication.shared.backgroundTimeRemaining
                self.log(CWL("重建心跳 #{1}：App={2} 剩余后台时间={3}s 后台保持={4} 画中画={5}",
                              ["\(tick)", app, String(format: "%.0f", bg.isFinite ? bg : -1),
                               self.keepAlive.isRunning ? "在跑" : "已停",
                               self.pictureInPicture.isActive ? "在" : "无"]))
            }
        }
        restartHeartbeat = timer
        timer.resume()
    }

    private func stopRestartHeartbeat() {
        restartHeartbeat?.cancel()
        restartHeartbeat = nil
        heartbeatTick = 0
    }

    private func endAutoRestartWindow(log: Bool = true) {
        if autoRestartBgTask != .invalid {
            UIApplication.shared.endBackgroundTask(autoRestartBgTask)
            autoRestartBgTask = .invalid
            if log { self.log(CWL("后台执行窗口已释放")) }
        }
        stopRestartHeartbeat()
    }

    /// 停止之后必须真的把 CarPlay 再启动回来：关掉容易，起不来就是黑屏。
    /// 启动失败常见于锁屏时写钥匙串失败等，所以每次发起后核验 running，没起来换间隔重试，最多 3 次。
    private func runAutoRestart(step: Int, screen: CarScreen?, viewer: UUID?, level: Int, count: Int) {
        // 断连后越早接回来越好：第 1 步 0.2 秒就重建（CarPlay 会话本身约 1 秒起来）。
        // 间隔压到 1 秒级是为了锁屏时能在十几秒内多打几轮——实测锁屏自己回连成功那次，
        // 是第 4 次尝试才起来的；15 秒一轮根本轮不到。
        let delays: [TimeInterval] = [0.2, 0.6, 1.2]
        let delay = delays[min(max(step - 1, 0), delays.count - 1)]
        autoRestartAttempt = step
        log(CWL("自动重启第 {1} 步：{2} 秒后重建 CarPlay 会话", ["\(step)", String(format: "%.1f", delay)]))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            guard !self.running else {
                self.log(CWL("自动重启第 {1} 步：会话已在运行，跳过", ["\(step)"]))
                return
            }
            self.reportedScreen = screen; self.primaryViewer = viewer
            self.lightLevel = level; self.autoRestarts = count
            self.statusLabel.text = CWL("正在按新的画面设置重启 CarPlay…")
            self.restartingAutomatically = true
            self.log(CWL("自动重启第 {1} 步：开始重建 CarPlay", ["\(step)"]))
            self.toggleReceiver()
            self.log(CWL("自动重启第 {1} 步：重建请求已发出，running={2}", ["\(step)", self.running ? "1" : "0"]))
            self.restartingAutomatically = false
            // 1.6 秒就核验：CarPlay 会话本身约 1 秒起来，起不来就赶紧换下一个间隔，
            // 否则三步串下来要等十几秒（用户感知就是「断了好久才回来」）。
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
                guard let self else { return }
                if self.running {
                        self.endAutoRestartWindow()
                    self.wantsAutoRecovery = false
                    self.recoveryAttempts = 0
                    self.autoRestartAttempt = 0
                    self.cancelLockedRetry()
                    self.log(CWL("自动重启成功：CarPlay 会话已重新建立"))
                    if UIApplication.shared.applicationState != .active {
                        // 锁屏重建：小窗不能收。收掉就没画面喂系统了，App 立刻被挂起，
                        // 画面通道（10920）也就再回连不上——用户看到的就是「解锁才回连」。
                        // 小窗里先冻住旧帧，等新画面到了自己就活了。
                        self.schedulePictureInPictureRecovery()
                    }
                    return
                }
                if step < 3 {
                    self.log(CWL("自动重启第 {1} 步没起来，换个间隔再试", ["\(step)"]))
                    self.runAutoRestart(step: step + 1, screen: screen, viewer: viewer, level: level, count: count)
                } else {
                        self.endAutoRestartWindow()
                    self.log(CWL("自动重启连续 3 次没把 CarPlay 起来，请手动点一次「启动 CarPlay」"))
                    // 别把计数卡在 3：2 秒巡检只有计数为 0 时才敢再试，
                    // 卡住就等于之后再也不自动回连（解锁也只有人手动点才回来）。
                    self.autoRestartAttempt = 0
                    // 锁屏时 iPhone 常常要等一会儿才允许重新开 CarPlay，别就此撒手不管。
                    self.scheduleLockedRetry()
                }
            }
        }
    }

    /// CarPlay 的 OEM 车辆图标只接受正方形且边长 ≤ 192 像素的 PNG；
    /// 这里把任意图标（App 图标、用户自选照片）统一裁成 192×192 不透明方图，避免显示成空白块。
    private static func normalizedVehicleIcon(_ data: Data?) -> Data? {
        guard let data, let image = UIImage(data: data) else { return nil }
        let side: CGFloat = 192
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
            let scale = max(side / max(image.size.width, 1), side / max(image.size.height, 1))
            let width = image.size.width * scale, height = image.size.height * scale
            image.draw(in: CGRect(x: (side - width) / 2, y: (side - height) / 2, width: width, height: height))
        }.pngData()
    }

    /// CarPlay 车辆按钮的默认图标：直接用 App 图标（熊猫开粉色 mini）。
    private static let carButtonIcon: Data? = {
        if let icon = UIImage(named: "VehicleDefaultIcon")?.pngData() { return icon }
        let size = CGSize(width: 120, height: 120)
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            let colors = [UIColor(red: 0.18, green: 0.55, blue: 1, alpha: 1).cgColor, UIColor(red: 0.04, green: 0.32, blue: 0.86, alpha: 1).cgColor]
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 1]) {
                context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
            }
            let symbol = UIImage(systemName: "car.side.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 58, weight: .semibold))?
                .withTintColor(.white, renderingMode: .alwaysOriginal)
            if let symbol {
                symbol.draw(in: CGRect(x: (size.width - symbol.size.width) / 2, y: (size.height - symbol.size.height) / 2,
                                       width: symbol.size.width, height: symbol.size.height))
            }
        }
        return image.pngData()
    }()
    private func resumeLocalVideo() {
        guard running else { return }
        videoSurface.resumeAfterBackground(skippedFrames: skippedLocalVideo)
        skippedLocalVideo = false
    }
    @objc private func foregrounded() {
        cancelLockedRetry()
        refreshNetworkAddresses()
        guard running else {
            if !waitingForNetwork { modeChanged() }
            return
        }
        // Light/dark changes were ignored while off screen; send the current state once.
        DispatchQueue.main.async { [weak self] in self?.applyAppearance() }
    }
    @objc private func backgrounded() {
        updateCheckTask?.cancel()
        receiverBrowser.stop()
        guard running else { return }
        startLiveActivity()
        if backgroundRefreshSwitch.isOn { BackgroundRefresh.shared.schedule() }
        // willResignActive may have failed to start it (e.g. the session was busy); try once more
        // before deciding the session cannot survive in the background.
        if keepAliveSwitch.isOn, !keepAlive.isRunning, keepAlive.start() { log(CWL("后台保持在进入后台时重试成功")) }
        if canRunInBackground {
            LiveCastActivity.refresh(detail: keepAlive.isRunning ? CWL("后台投放") : CWL("画中画投放"))
            log(keepAlive.isRunning ? CWL("App 已进入后台，CarPlay 继续运行") : CWL("App 已进入后台，由画中画保持运行"))
        } else {
            log(CWL("App 已进入后台且没有画中画或后台保持，iOS 会挂起 App，已停止 CarPlay"))
            stop(CWL("后台没有保活手段"))
        }
    }
    /// 起投屏后把锁屏/灵动岛胶囊挂上；已在运行时只更新文字。
    private func startLiveActivity() {
        guard running else { return }
        LiveCastActivity.begin(deviceName: nameField.text?.isEmpty == false ? (nameField.text ?? "车机") : "车机")
        LiveCastActivity.refresh(detail: outputMode == .panda ? CWL("后台投放") : CWL("正在投屏"))
    }

    @objc private func stopCastFromLockScreen() {
        log(CWL("锁屏卡片上点了停止，正在停止投屏"))
        stop(CWL("锁屏卡片停止"))
    }

    /// 日志正文：优先用内存里的行，退回日志视图里已经渲染的文字。
    private func currentLogText() -> String {
        var parts: [String] = []
        if !keyLines.isEmpty {
            parts.append("【关键事件（不参与滚动淘汰）】")
            parts.append(keyLines.joined(separator: "\n"))
        }
        let fromLines = lines.joined(separator: "\n")
        if fromLines.isEmpty, let rendered = logView.text, !rendered.isEmpty {
            parts.append(rendered)
        } else if !fromLines.isEmpty {
            parts.append("【完整日志】")
            parts.append(fromLines)
        }
        let crashes = CrashReporter.recentSummary()
        if !crashes.isEmpty { parts.append(crashes) }
        return parts.joined(separator: "\n")
    }

    /// 写剪贴板：用 setItems 明确声明纯文本，写完核对 changeCount，
    /// 避免出现「提示已复制、粘出来是空的」。
    @discardableResult
    private func copyToPasteboard(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let pasteboard = UIPasteboard.general
        let before = pasteboard.changeCount
        pasteboard.setItems([[UTType.utf8PlainText.identifier: text]],
                            options: [.expirationDate: Date().addingTimeInterval(60 * 30)])
        return pasteboard.changeCount != before || pasteboard.string == text
    }

    @objc private func copyLog() {
        let text = currentLogText()
        guard !text.isEmpty else {
            alert(CWL("没有日志"), CWL("日志还是空的，先启动一次 CarPlay 再复制。"))
            return
        }
        let count = text.split(separator: "\n").count
        if copyToPasteboard(text) {
            alert(CWL("已复制"), CWL("共 {1} 行，{2} 字。", [String(count), String(text.count)]))
        } else {
            alert(CWL("复制失败"), CWL("系统没有接受这次剪贴板写入，改用「分享日志」导出成文件。"))
        }
    }

    /// 仓库的「新建议题」页，反馈按钮直接跳这里。
    private static let issueComposeURL = "https://github.com/CuiQiang0328/PandaCarPlay/issues/new"

    /// 首页「反馈」：默认去 GitHub 议题提问题，也能只把日志导出成文件。
    private func showFeedbackOptions() {
        let sheet = UIAlertController(title: CWL("反馈"),
                                      message: CWL("提问题时自动带上版本、机型和最近日志，定位会快很多。"),
                                      preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: CWL("提交到 GitHub 议题"), style: .default) { [weak self] _ in
            self?.openFeedbackIssue()
        })
        sheet.addAction(UIAlertAction(title: CWL("导出日志文件"), style: .default) { [weak self] _ in
            self?.shareLog()
        })
        sheet.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = view
            popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.maxY - 96, width: 1, height: 1)
        }
        (settingsNavigation ?? self).present(sheet, animated: true)
    }

    /// 带着环境信息和日志打开议题页：正文带最近几百行，完整日志同时放进剪贴板。
    private func openFeedbackIssue() {
        let full = currentLogText()
        let copied = full.isEmpty ? false : copyToPasteboard(full)
        var components = URLComponents(string: Self.issueComposeURL)
        components?.queryItems = [
            URLQueryItem(name: "title", value: CWL("反馈：")),
            URLQueryItem(name: "body", value: feedbackIssueBody(fullLogCopied: copied))
        ]
        guard let url = components?.url else { return }
        openExternal(url, failedTitle: CWL("未能打开 GitHub 议题页"))
    }

    private func feedbackIssueBody(fullLogCopied: Bool) -> String {
        let device = UIDevice.current
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "-"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "-"
        var body = """
        ### 问题描述
        （写一下遇到什么现象、什么时候出现、车机那边看到什么）

        ### 环境
        - 版本：\(version)（构建 \(build)）
        - 系统：\(device.systemName) \(device.systemVersion)
        - 机型：\(device.model)
        - 车机连接：\(running ? "CarPlay 运行中" : "未启动")
        """
        let excerpt = feedbackLogExcerpt()
        if !excerpt.isEmpty {
            body += "\n\n### 最近日志\n```\n" + excerpt + "\n```"
        }
        if fullLogCopied {
            let count = currentLogText().split(separator: "\n").count
            body += "\n\n> 完整日志（\(count) 行）已经从「反馈」复制到剪贴板，需要时用 ⌘V 整个粘贴替换上面这段。"
        } else {
            body += "\n\n> 需要完整日志请用「反馈 → 导出日志文件」，把 txt 拖到这里。"
        }
        return body
    }

    /// 议题正文带关键事件 + 最近日志；链接长度有限，控制在 6000 字以内。
    private func feedbackLogExcerpt() -> String {
        var picked: [String] = []
        if !keyLines.isEmpty {
            picked.append(contentsOf: ["【关键事件】"])
            picked.append(contentsOf: keyLines.suffix(60))
        }
        picked.append(contentsOf: ["【最近日志】"])
        picked.append(contentsOf: lines.suffix(400))
        var text = picked.joined(separator: "\n")
        if text.count > 6000 { text = String(text.suffix(6000)) }
        return text
    }

    /// 日志导出成 txt 再走系统分享：剪贴板被系统拦掉时的兜底。
    private func shareLog() {
        let text = currentLogText()
        guard !text.isEmpty else {
            alert(CWL("没有日志"), CWL("日志还是空的，先启动一次 CarPlay 再导出。"))
            return
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("熊猫日志.txt")
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            alert(CWL("导出失败"), error.localizedDescription)
            return
        }
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.popoverPresentationController?.sourceView = view
        (settingsNavigation ?? self).present(controller, animated: true)
    }

    /// 日志页刷新：NSString 长度算范围，位置夹在文本内，
    /// 避免把 NSRange 落在代理对中间（之前用 utf16.count-1 就会偶发闪退）。
    private func refreshLogView() {
        let text = lines.joined(separator: "\n")
        logView.text = text
        let length = (text as NSString).length
        guard length > 0 else { return }
        logView.scrollRangeToVisible(NSRange(location: length - 1, length: 1))
    }
    private static let logLimit = 2000

    /// 这些词一旦出现就是定位故障的关键行，单独留一份，防止被后面的刷屏挤掉。
    private func isKeyLine(_ message: String) -> Bool {
        let markers = ["断开", "重连", "链路", "失败", "超时", "错误", "崩溃", "闪退", "退出", "中断",
                       "10920", "10921", "10922", "授权", "关闭", "恢复", "暂停", "强制关键帧"]
        return markers.contains { message.localizedCaseInsensitiveContains($0) }
    }

    private func log(_ message: String) {
        let now = Date().timeIntervalSince1970
        let timestamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        var line = "\(timestamp)  \(message)"
        // 两行之间超过 2 秒说明中间发生了停帧/挂起，明确标出来，避免看起来像"没事"。
        if lastLogAt > 0, now - lastLogAt > 2 {
            lines.append("\(timestamp)  ⏱ 空档 \(String(format: "%.1f", now - lastLogAt))s（疑似停帧/挂起）")
        }
        lastLogAt = now
        if isKeyLine(message), !keyLines.contains(line) {
            keyLines.append(line)
            if keyLines.count > 300 { keyLines.removeFirst(keyLines.count - 300) }
        }
        lines.append(line)
        if lines.count > ReceiverViewController.logLimit { lines.removeFirst(lines.count - ReceiverViewController.logLimit) }
        if logView.window != nil { refreshLogView() }
        NSLog("[guodutongxun] %@", message)
    }
}

// MARK: - Settings pages

extension ReceiverViewController {
    /// Initial values and change handlers for every setting control. The controls live on the
    /// settings pages; the rest of this controller reads them directly.
    fileprivate func configureSettingsControls() {
        let defaults = UserDefaults.standard
        if !defaults.bool(forKey: "didApplyLeftHandDefaultV2") {
            defaults.set(false, forKey: "rightHandDrive"); defaults.set(true, forKey: "didApplyLeftHandDefaultV2")
        }
        if !defaults.bool(forKey: "didApplyBrowserDefaultV3") {
            defaults.set(true, forKey: "videoOutputEnabled"); defaults.set(60, forKey: "displayMaxFPS")
            defaults.set(true, forKey: "didApplyBrowserDefaultV3")
        }
        driveControl.selectedSegmentIndex = defaults.bool(forKey: "rightHandDrive") ? 1 : 0
        driveControl.addTarget(self, action: #selector(driveChanged), for: .valueChanged)
        orientationControl.selectedSegmentIndex = defaults.bool(forKey: "portraitDisplay") ? 1 : 0
        orientationControl.addTarget(self, action: #selector(orientationChanged), for: .valueChanged)
        resolutionControl.selectedSegmentIndex = min(ReceiverConfiguration.resolutions.count - 1, max(0,
            defaults.object(forKey: "displayResolutionIndex") as? Int ?? ReceiverConfiguration.defaultResolutionIndex))
        aspectRatioControl.selectedSegmentIndex = ReceiverConfiguration.aspectRatios.firstIndex {
            $0.title == defaults.string(forKey: "displayAspectRatio")
        }.map { $0 + 1 } ?? 0
        sizeModeControl.selectedSegmentIndex = defaults.object(forKey: "displaySizeMode") as? Int ?? 0
        frameRateControl.selectedSegmentIndex = [0: 0, 30: 1, 60: 2][defaults.object(forKey: "displayMaxFPS") as? Int ?? 60] ?? 2
        codecControl.selectedSegmentIndex = ["auto": 0, "h264": 1, "h265": 2][defaults.string(forKey: "videoCodec") ?? "h264"] ?? 1
        let savedWidth = defaults.object(forKey: "widthPhysicalMM") as? Int ?? CarPlayInfo.defaultWidthPhysicalMM
        iconSizeControl.selectedSegmentIndex = ReceiverConfiguration.iconSizes.firstIndex { $0.widthMM == savedWidth } ?? 1
        performanceControl.selectedSegmentIndex = BrowserPerformance.allCases.firstIndex(of:
            BrowserPerformance(rawValue: defaults.string(forKey: "browserPerformance") ?? "") ?? .auto) ?? 0
        autoRestartSwitch.isOn = defaults.object(forKey: "autoRestart") as? Bool ?? false
        // 默认关：默认开的时候，人一进 App 就被它抓去起流，密码都输不完。
        let hotspotOn = defaults.object(forKey: "hotspotAutoStart") as? Bool ?? false
        hotspotAutoStartSwitch.isOn = hotspotOn
        hotspotAutoStartEnabled = hotspotOn
        hotspotAutoStartSwitch.addTarget(self, action: #selector(hotspotAutoStartChanged), for: .valueChanged)
        HotspotAutoStart.shared.setEnabled(hotspotOn)
        showTouchesSwitch.isOn = defaults.bool(forKey: "showTouches")
        carButtonSwitch.isOn = defaults.object(forKey: "carButton") as? Bool ?? true
        let displayControls: [UIControl] = [resolutionControl, aspectRatioControl, sizeModeControl, frameRateControl, codecControl, iconSizeControl,
                                            performanceControl, autoRestartSwitch, showTouchesSwitch, carButtonSwitch]
        displayControls.forEach { $0.addTarget(self, action: #selector(displaySettingChanged), for: .valueChanged) }
        appearanceControl.selectedSegmentIndex = defaults.integer(forKey: "carPlayAppearance")
        appearanceControl.addTarget(self, action: #selector(appearanceChanged), for: .valueChanged)
        passwordField.isSecureTextEntry = true
        httpsMode.selectedSegmentIndex = HTTPSConfiguration.mode.rawValue
        httpsMode.addTarget(self, action: #selector(httpsModeChanged), for: .valueChanged)
        httpsDomainField.text = HTTPSConfiguration.domain
        httpsDomainField.keyboardType = .URL
        httpsTokenField.isSecureTextEntry = true
        httpsStatus.text = CWL("修改地址或证书后，重新启动 CarPlay 生效。")
        httpsTokenField.text = (try? HTTPSConfiguration.secret("duckToken")).flatMap { String(data: $0, encoding: .utf8) }
        httpsDomainField.addTarget(self, action: #selector(saveHTTPSFields), for: .editingDidEnd)
        httpsTokenField.addTarget(self, action: #selector(saveHTTPSFields), for: .editingDidEnd)
        passwordField.textContentType = .password
        ipField.keyboardType = .decimalPad
        // 「画中画开启时机」开关已恢复显示，读回上次保存的值，首次默认「离开 App 时」。
        // 后台保活开关仍隐藏，行为固定为常开。
        let savedPiPTiming = defaults.object(forKey: "pictureInPictureTiming") as? Int ?? 1
        pictureInPictureTiming.selectedSegmentIndex = max(0, min(2, savedPiPTiming))
        defaults.set(pictureInPictureTiming.selectedSegmentIndex, forKey: "pictureInPictureTiming")
        defaults.set(pictureInPictureTiming.selectedSegmentIndex != 0, forKey: "pictureInPictureEnabled")
        pictureInPictureTiming.addTarget(self, action: #selector(pictureInPictureTimingChanged), for: .valueChanged)
        keepAliveSwitch.isOn = true
        defaults.set(true, forKey: "backgroundKeepAlive")
        backgroundRefreshSwitch.isOn = defaults.object(forKey: "panda.backgroundRefresh") as? Bool ?? true
        keepAliveSwitch.addTarget(self, action: #selector(keepAliveChanged), for: .valueChanged)
        backgroundRefreshSwitch.addTarget(self, action: #selector(backgroundRefreshChanged), for: .valueChanged)
        let savedOutput = defaults.object(forKey: "headUnitOutputV2") as? Int
        headUnitOutput.selectedSegmentIndex = HeadUnitOutput.selectable(for: savedOutput).menuIndex
        headUnitOutput.addTarget(self, action: #selector(headUnitOutputChanged), for: .valueChanged)
        pandaAddressField.text = defaults.string(forKey: "pandaAddress")
        pandaAddressField.keyboardType = .decimalPad
        pandaAddressField.placeholder = CWL("留空自动")
        pandaAddressField.addTarget(self, action: #selector(saveHeadUnitOutput), for: .editingDidEnd)
        pandaPortField.text = defaults.string(forKey: "pandaPorts")
        pandaPortField.keyboardType = .numbersAndPunctuation
        pandaPortField.placeholder = "留空自动尝试"
        pandaPortField.addTarget(self, action: #selector(saveHeadUnitOutput), for: .editingDidEnd)
        updateAirPlayStatus(CWL("等待启动 CarPlay。"))
        videoOutputSwitch.isOn = defaults.object(forKey: "videoOutputEnabled") as? Bool ?? true
        videoOutputSwitch.addTarget(self, action: #selector(videoOutputToggled), for: .valueChanged)
        videoOutputPortField.text = String(defaults.object(forKey: "videoOutputPort") as? Int ?? 9888)
        secureVideoOutputPortField.text = (defaults.object(forKey: "secureVideoOutputPort") as? Int).map { String($0) }
        for (field, label) in [(videoOutputPortField, CWL("HTTP 端口")), (secureVideoOutputPortField, CWL("HTTPS 端口"))] {
            field.keyboardType = .numberPad
            field.accessibilityLabel = label
            field.addTarget(self, action: #selector(videoOutputSettingChanged), for: .editingChanged)
            field.addTarget(self, action: #selector(saveBrowserPorts), for: .editingDidEnd)
            let toolbar = UIToolbar()
            toolbar.items = [.flexibleSpace(), UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak field] _ in
                field?.resignFirstResponder()
            })]
            toolbar.sizeToFit()
            field.inputAccessoryView = toolbar
        }
        nameField.addTarget(self, action: #selector(receiverNameChanged), for: .editingDidEnd)
        channelField.keyboardType = .numberPad
        [nameField, ipField, ssidField, passwordField, channelField, pandaAddressField, videoOutputPortField, secureVideoOutputPortField, httpsDomainField, httpsTokenField].forEach {
            $0.returnKeyType = .done
            $0.addTarget($0, action: #selector(UIResponder.resignFirstResponder), for: .editingDidEndOnExit)
            if $0.inputAccessoryView == nil {
                let field = $0
                let toolbar = UIToolbar()
                toolbar.items = [.flexibleSpace(), UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak field] _ in
                    field?.resignFirstResponder()
                })]
                toolbar.sizeToFit()
                field.inputAccessoryView = toolbar
            }
        }
    }

    @objc private func saveHeadUnitOutput() {
        UserDefaults.standard.set(outputMode.rawValue, forKey: "headUnitOutputV2")
        UserDefaults.standard.set(pandaAddressField.text ?? "", forKey: "pandaAddress")
        UserDefaults.standard.set(pandaPortField.text ?? "", forKey: "pandaPorts")
        refreshVideoOutputSummary()
    }
    @objc private func headUnitOutputChanged() {
        saveHeadUnitOutput()
        refreshVideoOutputSummary()
        updateVideoAspect()
        reloadVisibleSettings()
    }
    @objc private func audioSettingChanged() {
        UserDefaults.standard.set(selectedSoundOutput.rawValue, forKey: "soundOutput")
    }
    @objc private func receiverNameChanged() {
        guard !running else { return }
        UserDefaults.standard.set(nameField.text ?? "熊猫", forKey: "receiverName")
    }

    /// Shows settings and, when needed, takes the user to the relevant connection settings.
    func revealSettings(wifi: Bool = false, output: Bool = false) {
        view.endEditing(true)
        if let navigation = settingsNavigation {
            if wifi, activeWiFiForm == nil {
                navigation.popToRootViewController(animated: false)
                navigation.pushViewController(wifiPage(), animated: true)
            }
            return
        }
        let root = rootSettingsPage()
        let navigation = UINavigationController(rootViewController: root)
        navigation.navigationBar.prefersLargeTitles = false
        root.navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
            self?.settingsNavigation?.view.endEditing(true)
            self?.settingsNavigation?.dismiss(animated: true) { self?.settingsDismissed() }
        })
        navigation.presentationController?.delegate = self
        if wifi { navigation.pushViewController(wifiPage(), animated: false) }
        if output { navigation.pushViewController(headUnitPage(), animated: false) }
        settingsNavigation = navigation
        present(navigation, animated: true)
    }

    fileprivate func settingsDismissed() {
        view.endEditing(true)
        UserDefaults.standard.set(nameField.text ?? "熊猫", forKey: "receiverName")
        saveHeadUnitOutput()
        refreshNetworkSummary(); refreshVideoOutputSummary(); updateVideoAspect()
        updatePictureInPicturePolicy()
    }

    private var editingLockedFooter: String? { running ? CWL("CarPlay 运行中，停止后才能修改这些设置。") : nil }
    private func onOff(_ toggle: UISwitch) -> () -> String? { { toggle.isOn ? CWL("开") : CWL("关") } }
    private func page(_ title: String, _ build: @escaping () -> [SettingsSection]) -> SettingsPageController {
        SettingsPageController(title: title, build: build)
    }
    private func alert(_ title: String, _ message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CWL("好"), style: .default))
        (settingsNavigation ?? self).present(alert, animated: true)
    }

    // MARK: 关于

    private func versionInfoRow() -> SettingsRow {
        var row = SettingsRow.page(CWL("版本信息"), icon: ("info.circle.fill", .systemGray), detail: { [unowned self] in self.versionText }) { [unowned self] in self.versionInfoPage() }
        return row
    }

    private func aboutLinks() -> [SettingsRow] {
        [
            .externalLink(CWL("GitHub 项目"), icon: ("chevron.left.forwardslash.chevron.right", .systemIndigo)) {
                UIApplication.shared.open(Self.projectURL)
            },
            .action(CWL("检查更新"), icon: ("arrow.clockwise.circle.fill", .systemBlue), detail: { [unowned self] in
                self.checkingForUpdates ? CWL("检查中…") : nil
            }) { [unowned self] in self.checkForUpdates() },
            .action(CWL("版本记录"), icon: ("clock.arrow.circlepath", .systemPurple)) { [unowned self] in
                self.showVersionHistory()
            }
        ]
    }

    private func usagePage() -> SettingsPageController {
        page(CWL("使用说明")) {
            [
                SettingsSection(CWL("1. 先连 Wi-Fi"), [
                    .guide(CWL("让 iPhone 加入车机 Wi-Fi"), icon: ("wifi", .systemBlue),
                           CWL("打开吉利车机上的「亿连」投屏，车机自己会发出一条 Wi-Fi。让 iPhone 加入这条 Wi-Fi，有网没网都能投屏。")),
                    .guide(CWL("保存这条网络"), icon: ("qrcode.viewfinder", .systemTeal),
                           CWL("在「Wi-Fi 预设」点「扫描车机二维码添加网络」扫车机屏幕上的配网二维码；也可以手动填名称和密码。扫完到 iPhone「设置 › 无线局域网」连上它。")),
                    .guide(CWL("选择同名预设"), icon: ("list.bullet", .systemBlue),
                           CWL("回到设置，在「Wi-Fi 预设」选中刚连的网络。"))
                ]),
                SettingsSection(CWL("2. 启动投屏"), [
                    .guide(CWL("启动 CarPlay"), icon: ("play.circle.fill", .systemGreen),
                           CWL("回到首页点「启动 CarPlay」。车机 IP 会自动识别，不用手填。")),
                    .guide(CWL("画面与触控"), icon: ("hand.tap", .systemBlue),
                           CWL("车机屏幕会显示 CarPlay 画面，直接在车机屏上点按即可操作。画面走 Wi-Fi，声音经蓝牙送到车机音响。")),
                    .guide(CWL("从主页切回来"), icon: ("arrow.uturn.backward", .systemIndigo),
                           CWL("车机回主页再进投屏页时会短暂断开，App 会自动重连并补一帧关键画面，不用重新启动。"))
                ]),
                SettingsSection(CWL("3. 常见问题"), [
                    .guide(CWL("卡在正在连接"), icon: ("arrow.clockwise", .systemOrange),
                           CWL("核对 iPhone 连的 Wi-Fi 和预设是否同名，车机是否已打开亿连投屏。仍连不上就关开一次 Wi-Fi，再回 App 重新启动。")),
                    .guide(CWL("车机没有画面"), icon: ("display", .systemPurple),
                           CWL("确认车机在投屏页而不是主页；确认 iPhone 还在这场 Wi-Fi 上。必要时回首页停掉再启动一次。")),
                    .guide(CWL("画面停了但没断"), icon: ("exclamationmark.circle", .systemOrange),
                           CWL("切到别的 App 再回来，App 会补一帧关键画面恢复显示。"))
                ])
            ]
        }
    }

    private func httpsHelpPage() -> SettingsPageController {
        page(CWL("HTTPS 低延迟")) {
            [
                SettingsSection(CWL("从 HTTP 接收页开始"), footer: CWL("在接收设备上打开 HTTP 接收页，点「配置 HTTPS」，再按页面步骤为该设备安装证书。"), []),
                SettingsSection(CWL("iPhone 和 iPad"), footer: CWL("下载描述文件后，在系统设置安装，再前往「通用 › 关于本机 › 证书信任设置」开启完全信任，最后打开 HTTPS 地址。"), []),
                SettingsSection("Android", footer: CWL("下载 Android 证书，按接收页指引在系统设置中安装为 CA 证书，再打开 HTTPS 地址。系统菜单名称随品牌而异。"), [])
            ]
        }
    }

    private var installedAppVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    private var canAutomaticallyCheckUpdates: Bool {
        UIApplication.shared.applicationState == .active && !running
            && viewIfLoaded?.window != nil && presentedViewController == nil
    }

    private var installedBuildText: String {
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "-"
        return CWL("当前 {1}", [build])
    }

    /// 检测更新：先问 Gitee（国内直连），拿不到再退 GitHub；
    /// 新版本直接在 App 内下载，不再跳浏览器。
    /// `silent` 为打开 App 时的自动检测：失败、已是最新都安静收场，只在新版本上弹一次提示。
    private func checkForUpdatesSimple(silent: Bool = false) {
        guard UIApplication.shared.applicationState == .active, !checkingForUpdates else { return }
        checkingForUpdates = true
        reloadVisibleSettings()
        UpdateFeed.latest { [weak self] result in
            guard let self else { return }
            self.checkingForUpdates = false
            self.reloadVisibleSettings()
            switch result {
            case .failure(let error):
                if silent { return }
                self.alert(CWL("检测更新失败"), error.localizedDescription)
            case .success(let release):
                let currentBuild = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
                guard release.build > currentBuild else {
                    if silent { return }
                    self.alert(CWL("已是最新版本"), CWL("当前 {1}，没有更新的构建。", [self.versionText]))
                    return
                }
                // 自动提示：这个构建被关过一次就彻底不再弹。
                guard !silent || !AppUpdatePolicy().isIgnored(build: release.build) else { return }
                let alert = UIAlertController(title: CWL("发现新版本 {1}", [release.name]),
                                              message: release.body.isEmpty ? CWL("可以直接在 App 内下载安装包。") : String(release.body.prefix(500)),
                                              preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: CWL("下载"), style: .default) { _ in
                    AppUpdatePolicy().ignore(build: release.build)
                    self.startInAppUpdate(release)
                })
                if let page = release.pageURL {
                    alert.addAction(UIAlertAction(title: CWL("打开网页"), style: .default) { _ in
                        AppUpdatePolicy().ignore(build: release.build)
                        UIApplication.shared.open(page)
                    })
                }
                if silent {
                    alert.addAction(UIAlertAction(title: CWL("不再提示"), style: .cancel) { _ in
                        AppUpdatePolicy().ignore(build: release.build)
                    })
                } else {
                    alert.addAction(UIAlertAction(title: CWL("稍后"), style: .cancel))
                }
                guard (self.settingsNavigation ?? self).presentedViewController == nil else { return }
                (self.settingsNavigation ?? self).present(alert, animated: true)
            }
        }
    }

    /// 在 App 内下载更新包：显示进度，下完存进「文件」App 里的本 App 目录。
    private func startInAppUpdate(_ release: UpdateRelease) {
        guard let address = release.downloadURL else {
            self.alert(CWL("下载失败"), CWL("这个版本没找到安装包地址，可以去网页手动下载。"))
            return
        }
        let name = address.lastPathComponent.isEmpty ? "PandaCarPlay-unsigned.ipa" : address.lastPathComponent
        let progress = UIAlertController(title: CWL("正在下载更新"), message: "0%", preferredStyle: .alert)
        self.updateProgressAlert = progress
        let downloader = UpdateDownloader()
        self.updateDownloader = downloader
        downloader.onProgress = { [weak progress] value in
            progress?.message = String(format: "%.0f%%", value * 100)
        }
        downloader.onFinish = { [weak self] result in
            guard let self else { return }
            let presenter = self.settingsNavigation ?? self
            self.updateProgressAlert?.dismiss(animated: true) {
                self.updateProgressAlert = nil
                self.updateDownloader = nil
                switch result {
                case .success(let file):
                    self.log(CWL("更新包已下载：{1}", [file.lastPathComponent]))
                    let done = UIAlertController(title: CWL("下载完成"),
                                                 message: CWL("{1} 已存到「文件」→「我的 iPhone」→「熊猫车机互联」，用签名工具安装即可。", [file.lastPathComponent]),
                                                 preferredStyle: .alert)
                    done.addAction(UIAlertAction(title: CWL("发送到签名工具"), style: .default) { [weak presenter] _ in
                        let share = UIActivityViewController(activityItems: [file], applicationActivities: nil)
                        share.popoverPresentationController?.sourceView = presenter?.view
                        (presenter ?? self).present(share, animated: true)
                    })
                    done.addAction(UIAlertAction(title: CWL("好"), style: .cancel))
                    presenter.present(done, animated: true)
                case .failure(let error):
                    if (error as NSError).code == NSURLErrorCancelled { return }
                    self.log(CWL("更新包下载失败：{1}", [error.localizedDescription]))
                    self.alert(CWL("下载失败"), error.localizedDescription)
                }
            }
        }
        progress.addAction(UIAlertAction(title: CWL("取消"), style: .cancel) { [weak self] _ in
            self?.updateDownloader?.cancel()
            self?.updateDownloader = nil
            self?.updateProgressAlert = nil
        })
        (settingsNavigation ?? self).present(progress, animated: true)
        downloader.start(url: address, suggestedName: name)
    }

    /// 只保留手动「检查更新」，不再自动探测 GitHub 版本。
    private func checkForUpdates() {
        guard UIApplication.shared.applicationState == .active, !checkingForUpdates else { return }
        checkingForUpdates = true
        reloadVisibleSettings()
        updateCheckTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.checkingForUpdates = false
                self.updateCheckTask = nil
                self.reloadVisibleSettings()
            }
            do {
                let release = try await AppReleaseService().latest()
                try Task.checkCancellation()
                guard UIApplication.shared.applicationState == .active else { return }
                guard self.settingsNavigation?.viewIfLoaded?.window != nil else { return }
                AppUpdatePolicy().succeeded()
                self.showVersionDetails(release, automatic: false)
            } catch {
                guard !Task.isCancelled else { return }
                AppUpdatePolicy().failed()
                if self.settingsNavigation?.viewIfLoaded?.window != nil {
                    self.alert(CWL("检查更新失败"), error.localizedDescription)
                }
            }
        }
    }

    private func showVersionHistory() {
        let history = ReleaseHistoryView(installed: installedAppVersion, canDownload: { [weak self] in
            self?.running == false && UIApplication.shared.applicationState == .active
        })
        let controller = UIHostingController(rootView: NavigationStack {
            history.toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(CWL("完成")) { [weak self] in self?.updateSheet?.dismiss(animated: true) }
                }
            }
        })
        presentReleaseController(controller, automatic: false)
    }

    private func showVersionDetails(_ release: AppRelease, automatic: Bool) {
        let details = ReleaseDetailView(
            release: release, installed: installedAppVersion, latestTag: release.tag_name,
            canDownload: { [weak self] in
                self?.running == false && UIApplication.shared.applicationState == .active
            }, automatic: automatic, close: { [weak self] in
                self?.updateSheet?.dismiss(animated: true)
            })
        presentReleaseController(UIHostingController(rootView: NavigationStack { details }), automatic: automatic)
    }

    private func presentReleaseController(_ controller: UIViewController, automatic: Bool) {
        let presenter = settingsNavigation ?? self
        guard presenter.presentedViewController == nil else { return }
        controller.modalPresentationStyle = .pageSheet
        controller.sheetPresentationController?.detents = [.large()]
        updateSheet = controller
        updateSheetAutomatic = automatic
        controller.presentationController?.delegate = self
        presenter.present(controller, animated: true)
    }

    // MARK: Root

    fileprivate func rootSettingsPage() -> SettingsPageController {
        page(CWL("设置")) { [unowned self] in
            var connection: [SettingsRow] = []
            connection.append(.page(CWL("Wi-Fi 预设"), icon: ("list.bullet", .systemBlue), detail: { WiFiPresetStore.selected()?.ssid ?? CWL("未选择") }) { [unowned self] in self.presetsPage() })
            if outputMode == .browser {
                connection.append(.page(CWL("HTTPS 设置"), icon: ("lock.shield", .systemBlue)) { [unowned self] in self.httpsSettingsPage() })
            }
            return [
                SettingsSection(CWL("网络"), connection),
                SettingsSection("CarPlay", [
                    .page(CWL("画面"), icon: ("rectangle.on.rectangle", .systemGreen), detail: { [unowned self] in
                        if self.outputMode == .panda { return "1024×500 · 30 FPS" }
                        return self.followsCarScreen ? CWL("跟随车机") : self.resolutionControl.selectedTitle.components(separatedBy: "（").first
                    }) { [unowned self] in self.displayPage() },
                    .control(CWL("CarPlay 外观"), icon: ("circle.lefthalf.filled", .systemBlue), appearanceControl),
                    .page(CWL("声音"), icon: ("speaker.wave.2.fill", .systemOrange), detail: { [unowned self] in
                        if self.outputMode == .panda { return CWL("车机蓝牙") }
                        switch self.soundOutput {
                        case .carWithin: return CWL("接收设备播放")
                        case .carBluetooth: return CWL("车机蓝牙")
                        case .phone: return CWL("iPhone 输出")
                        case .browser: return CWL("Wi-Fi 伴音")
                        }
                    }) { [unowned self] in self.soundPage() },
                    // 按要求隐藏设置根页的「车辆」入口，vehiclePage() 保留备用
                ]),
                // 已恢复「画中画开启时机」开关；「锁屏与后台继续运行」仍隐藏，行为固定常开。
                SettingsSection(CWL("后台与画中画"), [
                    .control(CWL("画中画开启时机"), icon: ("pip.fill", .systemIndigo), pictureInPictureTiming)
                ]),
                SettingsSection(CWL("关于"), [
                    .action(CWL("检测更新"), icon: ("arrow.triangle.2.circlepath", .systemBlue),
                            detail: { [unowned self] in
                                self.checkingForUpdates ? CWL("检测中…") : self.installedBuildText
                            }) { [unowned self] in self.checkForUpdatesSimple() },
                    .action(CWL("联系作者"), icon: ("person.crop.circle.fill", .systemGreen),
                            detail: { CWL("抖音") }) { [unowned self] in self.openAuthorDouyin() },
                    .page(CWL("鸣谢与许可"), icon: ("heart.text.square.fill", .systemPink)) { [unowned self] in
                        self.acknowledgementsPage()
                    },
                    self.versionInfoRow()
                ])
            ]
        }
    }

    // MARK: CarPlay 画面

    fileprivate func displayPage() -> SettingsPageController {
        page(CWL("画面")) { [unowned self] in
            if outputMode == .panda {
                return [
                    SettingsSection(CWL("熊猫车机"), [.info(CWL("仪表画面"), "1024×496 · H.264 · 30 FPS · PXC(TCP) · 图标\(iconSizeControl.selectedTitle)")]),
                    SettingsSection(CWL("图标"), [.control(CWL("CarPlay 图标大小"), icon: ("square.grid.2x2.fill", .systemPurple), iconSizeControl)])
                ]
            }
            var size: [SettingsRow] = [.control(CWL("画面尺寸"), icon: ("aspectratio.fill", .systemGreen), sizeModeControl)]
            if followsCarScreen {
                size.append(.page(CWL("车机屏幕"), icon: ("display", .systemGreen), detail: { [unowned self] in
                    self.targetScreen?.title ?? CWL("尚未记录")
                }) { [unowned self] in self.screensPage() })
            }
            size.append(.control(followsCarScreen ? CWL("最高分辨率") : CWL("分辨率"), icon: ("arrow.up.left.and.arrow.down.right", .systemGreen), resolutionControl))
            if !followsCarScreen {
                size.append(.control(CWL("画面比例"), icon: ("aspectratio", .systemGreen), aspectRatioControl))
            }
            if UIDevice.current.userInterfaceIdiom == .pad, modeControl.selectedSegmentIndex != 2 {
                size.append(.control(CWL("CarPlay 方向"), icon: ("rotate.right.fill", .systemGreen), orientationControl))
            }
            let plan = planDisplay(for: targetScreen)
            return [
                SettingsSection(footer: (followsCarScreen
                    ? CWL("启动时先用勾选的屏幕或最近一次设置。第一个网页接管后，窗口尺寸变化会在 guodutongxun 回到前台时应用。更大的窗口按最高分辨率等比缩小。")
                    : CWL("选择比例后按分辨率档位计算尺寸，短边至少 320 像素，实际值见下方。2K/4K 会增加发热和带宽。"))
                    + (!followsCarScreen && outputMode != .browser ? CWL("\n此输出受 1920×1080 限制，较长的竖屏比例以实际尺寸为准。") : "")
                    + CWL("\n下次启动：{1}×{2} · {3} FPS · {4}", [String(describing: plan.width), String(describing: plan.height), String(describing: plan.fps), String(describing: plan.codec.displayName)]), size),
                SettingsSection(footer: CWL("自动帧率根据主网页选择 30 或 60 FPS。支持 H.265 的主网页会优先使用 H.265。"), [
                    .control(CWL("视频编码"), icon: ("film.fill", .systemGreen), codecControl),
                    .control(CWL("帧率"), icon: ("gauge.with.dots.needle.67percent", .systemGreen), frameRateControl)
                ]),
                SettingsSection(footer: CWL("浏览器画面持续卡顿时，自动以更轻的画面重启 CarPlay（先降到 30 FPS，再降到 720P），每次连接最多两次。"), [
                    .control(CWL("自动重启"), icon: ("arrow.clockwise", .systemGreen), autoRestartSwitch)
                ]),
                SettingsSection(CWL("图标"), footer: CWL("图标越小，一页放下的越多。可以在「车机屏幕」为不同屏幕保存图标大小。"), [
                    .control(CWL("CarPlay 图标大小"), icon: ("square.grid.2x2.fill", .systemPurple), iconSizeControl)
                ]),
                SettingsSection(footer: editingLockedFooter, [])
            ].filter { !$0.rows.isEmpty || $0.footer != nil }
        }
    }

    /// Third level: screens CWL("跟随车机") has recorded. Tap to tick, swipe to delete.
    fileprivate func screensPage() -> SettingsPageController {
        page(CWL("车机屏幕")) { [unowned self] in
            let screens = CarScreenStore.screens()
            guard !screens.isEmpty else {
                return [SettingsSection(footer: CWL("启动 CarPlay 后，在车机浏览器打开接收页，屏幕会自动记录在这里。"), [])]
            }
            var rows: [SettingsRow] = screens.map { screen in
                var row = SettingsRow.action(screen.title) { CarScreenStore.setDefault(screen.key) }
                row.subtitle = { screen.subtitle }
                row.checked = { CarScreenStore.defaultKeyValue == screen.key }
                row.onDelete = { [unowned self] in
                    CarScreenStore.remove(screen.key)
                    if self.reportedScreen?.key == screen.key { self.reportedScreen = nil }
                }
                return row
            }
            var latest = SettingsRow.action(CWL("不勾选，使用最近一次")) { CarScreenStore.setDefault(nil) }
            latest.checked = { CarScreenStore.defaultKeyValue == nil }
            rows.append(latest)
            let iconRows = screens.map { screen in
                SettingsRow.page(screen.title, detail: {
                    ReceiverConfiguration.iconSizes.first { $0.widthMM == screen.iconWidthMM }?.title ?? CWL("跟随默认")
                }) { [unowned self] in
                    self.screenIconSizePage(key: screen.key, title: screen.title)
                }
            }
            return [
                SettingsSection(footer: CWL("启动时使用勾选的屏幕。左滑可删除。"), rows),
                SettingsSection(CWL("按屏幕设置图标大小"), iconRows)
            ]
        }
    }

    private func screenIconSizePage(key: String, title: String) -> SettingsPageController {
        page(title) {
            guard let screen = CarScreenStore.screens().first(where: { $0.key == key }) else { return [] }
            let choices: [(title: String, width: Int?)] =
                [(CWL("跟随默认"), nil)] + ReceiverConfiguration.iconSizes.map { ($0.title, Optional($0.widthMM)) }
            let rows = choices.map { choice in
                var row = SettingsRow.action(choice.title) { CarScreenStore.setIconWidth(choice.width, for: key) }
                row.checked = { screen.iconWidthMM == choice.width }
                return row
            }
            return [SettingsSection(footer: CWL("设置会在下次使用这块屏幕时应用。"), rows)]
        }
    }

    /// 蓝牙路由是否已经在用（A2DP）
    private var audioRouteIsBluetooth: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains {
            $0.portType == .bluetoothA2DP || $0.portType == .bluetoothLE || $0.portType == .bluetoothHFP
        }
    }

    /// 声音页的「连接车机蓝牙」：直接在 App 内的面板里选/连蓝牙，不再往系统设置跳。
    private func connectCarBluetooth() {
        let panel = AudioRoutePanel()
        panel.onLog = { [weak self] text in self?.log(text) }
        panel.onTestTone = { [weak self] in
            AudioTone.shared.onLog = { [weak self] text in self?.log(text) }
            AudioTone.shared.start()
        }
        let nav = UINavigationController(rootViewController: panel)
        nav.modalPresentationStyle = .pageSheet
        if let sheet = nav.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
        }
        (settingsNavigation ?? self).present(nav, animated: true)
    }

    // MARK: 声音 / 车辆

    fileprivate func soundPage() -> SettingsPageController {
        page(CWL("声音")) { [unowned self] in
            if outputMode == .panda {
                // 画面走亿连链路，声音有两条路：车机蓝牙（A2DP）或 iPhone 自带输出。
                let choices: [SoundOutput] = [.carBluetooth, .phone]
                let rows = choices.map { output in
                    var row = SettingsRow.action(output.title, icon: ((output == .carBluetooth ? "car.fill" : "iphone"), .systemOrange)) { [unowned self] in
                        guard !self.running else {
                            self.alert(CWL("请先停止 CarPlay"), CWL("停止后即可修改声音输出。"))
                            return
                        }
                        self.pandaSoundOutput = output
                        self.audioSettingChanged()
                    }
                    row.subtitle = { output.explanation }
                    row.checked = { [unowned self] in self.soundOutput == output }
                    return row
                }
                return [
                    SettingsSection(footer: CWL("画面走亿连链路。选「车机蓝牙」时声音经 A2DP 从车机音响出（第一次用车机要先去系统设置 → 蓝牙配对车机）；选「由 iPhone 输出」时声音留在手机（扬声器或耳机）。"), rows),
                    SettingsSection(footer: CWL("当前声音路由：") + audioRouteDescription, [
                        .control(CWL("选择耳机或扬声器"), icon: ("headphones", .systemOrange), audioRoutePicker)
                    ])
                ]
            }
            guard outputMode == .browser else {
                let phone = SoundOutput.phone
                return [SettingsSection(footer: phone.explanation + " 停止 CarPlay 后普通音乐仍无声时，先在这里或控制中心选中耳机，并检查媒体音量。", [
                    .info(CWL("声音输出"), CWL("由 iPhone 输出")),
                    .info("当前声音路由", audioRouteDescription),
                    .control("选择耳机或扬声器", icon: ("headphones", .systemOrange), audioRoutePicker)
                ])]
            }
            let choices = SoundOutput.allCases.filter { output in
                switch output {
                case .carWithin: return receivesAudioFromAnotherDevice
                case .phone: return true
                case .browser: return videoOutputSwitch.isOn
                case .carBluetooth: return false
                }
            }
            let rows = choices.map { output in
                let icons = ["speaker.wave.2.fill", "iphone", "wifi", "car.fill"]
                var row = SettingsRow.action(output.title, icon: (icons[min(output.rawValue, icons.count - 1)], .systemOrange)) { [unowned self] in
                    guard !self.running else {
                        self.alert(CWL("请先停止 CarPlay"), CWL("停止后即可修改声音输出。"))
                        return
                    }
                    self.selectedSoundOutput = output
                    self.audioSettingChanged()
                }
                row.subtitle = { output.explanation }
                row.checked = { [unowned self] in self.soundOutput == output }
                return row
            }
            let footer = videoOutputSwitch.isOn
                ? CWL("更改在下次启动 CarPlay 时生效。使用 Wi-Fi 伴音时，通话和 Siri 留在 iPhone。")
                : CWL("打开局域网接收页后可使用 Wi-Fi 伴音。更改在下次启动 CarPlay 时生效。")
            return [SettingsSection(footer: footer, rows)]
        }
    }

    fileprivate func vehiclePage() -> SettingsPageController {
        page(CWL("车辆")) { [unowned self] in
            var sections: [SettingsSection] = []
            if modeControl.selectedSegmentIndex != 2 {
                sections.append(SettingsSection(footer: CWL("车辆名称显示在 iPhone 的 CarPlay 车辆列表中。"), [
                    .field(CWL("车辆名称"), nameField, placeholder: "熊猫")
                ]))
            }
            var button: [SettingsRow] = [.control(CWL("显示车辆按钮"), icon: ("car.side.fill", .systemTeal), carButtonSwitch)]
            if let data = customVehicleIcon ?? Self.carButtonIcon, let image = UIImage(data: data) {
                let thumbnail = UIImageView(image: image)
                thumbnail.layer.cornerRadius = 8
                thumbnail.clipsToBounds = true
                thumbnail.widthAnchor.constraint(equalToConstant: 36).isActive = true
                thumbnail.heightAnchor.constraint(equalToConstant: 36).isActive = true
                let preview = UILabel()
                preview.text = customVehicleIcon == nil ? CWL("当前图标 · 默认") : CWL("当前图标 · 自选图片")
                preview.font = .preferredFont(forTextStyle: .body)
                let row = UIStackView(arrangedSubviews: [thumbnail, preview])
                row.spacing = 12; row.alignment = .center
                button.append(.view(row))
            }
            if importingVehicleIcon {
                button.append(.info(CWL("正在读取照片…"), ""))
            } else if !running {
                button.append(.action(CWL("从照片选择图标"), icon: ("photo", .systemBlue)) { [unowned self] in
                    self.pickVehicleIcon()
                })
                if customVehicleIcon != nil {
                    button.append(.action(CWL("恢复默认图标")) { [unowned self] in
                        UserDefaults.standard.removeObject(forKey: Self.customVehicleIconKey)
                        self.reloadVisibleSettings()
                    })
                }
            }
            let footer = running ? CWL("停止 CarPlay 后可更换图标。") : CWL("图片会居中裁成正方形，下次启动 CarPlay 时生效。")
            sections.append(SettingsSection(CWL("CarPlay 车辆按钮"), footer: footer, button))
            return sections
        }
    }

    private func pickVehicleIcon() {
        guard !running, !importingVehicleIcon else { return }
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = 1
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        (settingsNavigation ?? self).present(picker, animated: true)
    }

    private static func vehicleIconPNG(at url: URL) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 512,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        let size = CGSize(width: 120, height: 120)
        let image = UIImage(cgImage: thumbnail)
        let scale = max(size.width / image.size.width, size.height / image.size.height)
        let width = image.size.width * scale
        let height = image.size.height * scale
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).pngData { _ in
            image.draw(in: CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2, width: width, height: height))
        }
    }

    // MARK: Wi-Fi

    fileprivate func wifiPage() -> SettingsPageController { wifiForm(adding: false) }

    private func wifiForm(adding: Bool) -> SettingsPageController {
        let editable = !running   // 等待 Wi-Fi 地址时也允许改设置：之前一等待就把整页锁死，预设网络根本设不了
        let form = UUID()
        let previous = (ssidField.text, passwordField.text, channelField.text,
                        openNetworkSwitch.isOn, passwordLoadedForSSID, passwordStatus.text)
        let isAdding = adding && editable
        if isAdding {
            ssidField.text = ""; passwordField.text = ""; channelField.text = "36"
            openNetworkSwitch.isOn = false; passwordLoadedForSSID = nil; passwordStatus.text = nil
        }
        activeWiFiForm = form
        let title = isAdding ? CWL("添加 Wi-Fi") : editable ? CWL("编辑 Wi-Fi") : CWL("Wi-Fi 与网络")
        let controller = page(title) { [unowned self] in
            var current: [SettingsRow] = []
            if editable {
                // 直接读手机当前连的 Wi-Fi：名字填进下面的字段，本机存过的密码一起带出来。
                current.append(.action(CWL("读取当前 Wi-Fi"), icon: ("wifi", .systemBlue)) { [unowned self] in
                    self.readCurrentWiFi()
                })
            }
            if editable {
                current.append(.action(CWL("扫描车机二维码添加网络"), icon: ("qrcode.viewfinder", .systemTeal)) { [unowned self] in
                    guard !self.running else { return }
                    self.scanWiFiQRCode()
                })
            }
            var fields: [SettingsRow] = []
            if modeControl.selectedSegmentIndex == 0 {
                fields.append(.field(CWL("本机 IP 地址"), ipField))
            }
            fields += [
                .field(CWL("Wi-Fi 名称"), ssidField),
                .field(CWL("密码"), passwordField, placeholder: CWL("开放网络留空")),
                .control(CWL("开放网络（无密码）"), openNetworkSwitch),
                .control(CWL("检测到车机热点自动连接"), icon: ("wifi.router", .systemTeal), hotspotAutoStartSwitch),
                .field(CWL("兼容信道"), channelField, placeholder: "36")
            ]
            var sections: [SettingsSection] = []
            if !current.isEmpty { sections.append(SettingsSection(current)) }
            sections.append(SettingsSection(footer: editingLockedFooter ?? CWL("返回自动保存。同名网络会更新原预设，兼容信道通常保持 36。"), fields))
            if editable, passwordStatus.text?.isEmpty == false { sections.append(SettingsSection([.note(passwordStatus)])) }
            return sections
        }
        controller.onLeave = { [weak self] in
            guard let self, self.activeWiFiForm == form else { return }
            self.activeWiFiForm = nil
            self.awaitingNetworkPermission = false
            guard editable, !self.running, !self.waitingForNetwork else { return }
            let hasName = !(self.ssidField.text ?? "").isEmpty
            if hasName, self.saveCurrentWiFiPreset() {
                self.refreshNetworkSummary()
                if WiFiCredentials.isTemporary(for: self.ssidField.text ?? "") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                        self?.alert(CWL("Wi-Fi 密码仅本次使用"), WiFiCredentials.temporaryNotice)
                    }
                }
                return
            }
            let reason = hasName ? self.passwordStatus.text : nil
            (self.ssidField.text, self.passwordField.text, self.channelField.text,
             self.openNetworkSwitch.isOn, self.passwordLoadedForSSID, self.passwordStatus.text) = previous
            self.refreshNetworkSummary()
            if let reason {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    self?.alert(CWL("Wi-Fi 未保存"), reason)
                }
            }
        }
        return controller
    }

    /// 当前最上层的可呈现控制器（设置是以 modal 的方式盖在首页上的）。
    private var topMostPresenter: UIViewController {
        var top: UIViewController = settingsNavigation ?? self
        while let presented = top.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }

    /// 扫车机屏幕上的配网二维码，读出 Wi-Fi 名称/密码/信道并保存成预设。
    private func scanWiFiQRCode() {
        view.endEditing(true)
        let scanner = WiFiQRScannerController()
        scanner.onCode = { [weak self] payload in
            guard let self else { return }
            self.ssidField.text = payload.ssid
            self.passwordField.text = payload.password
            self.openNetworkSwitch.isOn = payload.isOpen
            if let channel = payload.channel { self.channelField.text = String(channel) }
            guard self.saveCurrentWiFiPreset() else {
                let reason = self.passwordStatus.text ?? CWL("无法保存这个网络。")
                self.alert(CWL("二维码已识别，网络未保存"), reason)
                return
            }
            self.refreshNetworkSummary()
            self.log(CWL("已通过车机二维码保存 Wi-Fi 预设：{1}", [String(describing: payload.ssid)]))
            self.alert(CWL("已添加网络「\(payload.ssid)」"),
                       CWL("密码已保存。请到 iPhone「设置 › 无线局域网」连接这个网络，再回 guodutongxun 启动 CarPlay。"))
        }
        let nav = UINavigationController(rootViewController: scanner)
        nav.modalPresentationStyle = .fullScreen
        topMostPresenter.present(nav, animated: true)
    }

    /// Select, edit or remove a saved Wi-Fi preset.
    fileprivate func presetsPage() -> SettingsPageController {
        page(CWL("Wi-Fi 预设")) { [unowned self] in
            let presets = WiFiPresetStore.presets()
            let editable = !running   // 等待 Wi-Fi 地址时也允许改设置：之前一等待就把整页锁死，预设网络根本设不了
            guard !presets.isEmpty else {
                return [SettingsSection(footer: editable ? CWL("添加预设后，切换网络时可直接选用。") : editingLockedFooter, editable ? [
                    .page(CWL("添加 Wi-Fi"), icon: ("plus", .systemBlue)) { [unowned self] in self.wifiForm(adding: true) }
                ] : [])]
            }
            let rows = presets.map { preset in
                var row = SettingsRow.action(preset.ssid) { [unowned self] in if editable { self.applyWiFiPreset(preset) } }
                if preset.isOpen { row.subtitle = { CWL("开放网络") } }
                row.checked = { WiFiPresetStore.selected()?.ssid == preset.ssid }
                row.onDelete = { [unowned self] in
                    guard !self.running else { return }
                    do { try WiFiCredentials.forget(preset.ssid) }
                    catch { self.alert(CWL("删除失败"), CWL("无法删除保存的密码，请重试。")); return }
                    WiFiPresetStore.remove(preset.ssid)
                    if self.ssidField.text == preset.ssid {
                        if let next = WiFiPresetStore.selected() { self.applyWiFiPreset(next) }
                        else {
                            self.ssidField.text = ""; self.passwordField.text = ""
                            self.passwordLoadedForSSID = nil; self.openNetworkSwitch.isOn = false
                            self.refreshNetworkSummary()
                        }
                    }
                }
                if !editable { row.onDelete = nil }
                return row
            }
            var sections = [SettingsSection(footer: editable ? CWL("轻点选用，左滑后确认删除。") : editingLockedFooter, rows)]
            if editable {
                sections.append(SettingsSection([
                    .page(CWL("编辑当前预设"), icon: ("pencil", .systemBlue)) { [unowned self] in self.wifiPage() }
                ]))
            }
            return sections
        }
    }

    // MARK: 输出方式

    fileprivate func headUnitPage() -> SettingsPageController {
        page(CWL("输出设置")) { [unowned self] in
            switch outputMode {
            case .browser: return browserOutputSections()
            case .panda: return pandaOutputSections()
            case .airPlay: return airPlayOutputSections()
            }
        }
    }

    private func airPlayOutputSections() -> [SettingsSection] {
        [
            SettingsSection(CWL("AirPlay（实验）"), footer: CWL("在主界面的 AirPlay 连接卡选择设备。画面有缓冲，触控在 iPhone 上操作，声音沿用 iPhone。"), [
                .field(CWL("播放端口"), videoOutputPortField),
                .note(airPlayStatus)
            ])
        ]
    }

    private func prepareExternalOutput(configuration: ReceiverConfiguration) {
        if configuration.cfmotoProfile != nil { updatePandaStatus(CWL("正在连接熊猫车机…")) }
        guard let id = configuration.airPlayStreamID, let port = configuration.videoOutputPort else { return }
        airPlayStreamID = id
        airPlayStreamURL = URL(string: "http://\(configuration.address):\(port)/airplay/\(id.uuidString)/master.m3u8")
        updateAirPlayStatus(CWL("正在准备直播画面…"))
    }

    private var airPlaySourceIsStale: Bool {
        guard let last = airPlayLastVideoAt else { return false }
        return ProcessInfo.processInfo.systemUptime - last >= 10
    }

    private func retryAirPlayTransport() {
        guard running, outputMode == .airPlay else { return }
        if airPlaySourceIsStale {
            // Reloading old HLS segments cannot restore the CarPlay producer.
            restartCarPlay(reason: CWL("AirPlay 长时间未收到新画面，重新建立 CarPlay 会话"))
        } else {
            startAirPlayTransport()
        }
    }

    private func startAirPlayTransport() {
        guard airPlayReady, let url = airPlayStreamURL else { return }
        let player: AVPlayer
        if let existing = airPlayPlayer {
            player = existing
        } else {
            // Local video stays on the CarPlay surface. Each session owns its player.
            player = AVPlayer()
            player.allowsExternalPlayback = true
            player.usesExternalPlaybackWhileExternalScreenIsActive = true
            airPlayRouteObservation = player.observe(\.isExternalPlaybackActive, options: [.new]) { [weak self] _, _ in
                DispatchQueue.main.async { [weak self] in self?.refreshAirPlayPlaybackStatus() }
            }
            airPlayPlayer = player
        }
        // Replacing an item must also discard observations of that item's wait state.
        airPlayItemObservation = nil
        airPlayTimeObservation = nil
        airPlayWaitingSince = nil
        let item = AVPlayerItem(url: url)
        if airPlayHealthTimer == nil {
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.refreshAirPlayPlaybackStatus() }
            RunLoop.main.add(timer, forMode: .common)
            airPlayHealthTimer = timer
        }
        #if DEBUG
        airPlayDiagnostic = ""
        log(CWL("AirPlay HLS 已就绪：{1}", [String(describing: url.absoluteString)]))
        #endif
        airPlayTimeObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { [weak self] in self?.refreshAirPlayPlaybackStatus() }
        }
        airPlayItemObservation = item.observe(\.status, options: [.new]) { [weak self, weak item] _, _ in
            DispatchQueue.main.async { [weak self, weak item] in
                guard let self, let item, self.airPlayPlayer?.currentItem === item else { return }
                self.refreshAirPlayPlaybackStatus()
            }
        }
        player.replaceCurrentItem(with: item)
        player.play()
        refreshAirPlayPlaybackStatus()
    }

    @objc private func airPlayAudioRouteChanged() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refreshAirPlayPlaybackStatus()
            let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
            let hasBluetooth = outputs.contains { $0.portType == .bluetoothA2DP || $0.portType == .bluetoothHFP || $0.portType == .bluetoothLE }
            if self.running, self.outputMode == .panda {
                if hasBluetooth {
                    self.bluetoothAudioLost = false
                    self.log(CWL("车机蓝牙已在音频路由里：{1}", [self.audioRouteDescription]))
                } else if !self.bluetoothAudioLost {
                    self.bluetoothAudioLost = true
                    self.log(CWL("⚠️ 车机蓝牙已从音频路由消失（当前：{1}）。若是车机侧断开无线投屏时会主动关蓝牙，App 侧无法阻止，只能记录。", [self.audioRouteDescription]))
                }
            }
            self.log("当前声音路由：\(self.audioRouteDescription)")
            self.reloadVisibleSettings()
        }
    }

    private func refreshAirPlayPlaybackStatus() {
        guard running, outputMode == .airPlay, airPlayReady, let player = airPlayPlayer,
              let item = player.currentItem else { return }
        #if DEBUG
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs.map { "\($0.portType.rawValue)/\($0.portName)" }.joined(separator: ", ")
        let error = item.error as NSError?
        let errorDetail = error.map { "\($0.domain)(\($0.code)) \($0.localizedDescription)" } ?? "–"
        let diagnostic = CWL("AirPlay 播放器：item={1} time={2} 外部视频={3} 路由={4} 等待={5} 错误={6}", [String(describing: item.status.rawValue), String(describing: player.timeControlStatus.rawValue), String(describing: player.isExternalPlaybackActive), String(describing: outputs), String(describing: player.reasonForWaitingToPlay?.rawValue ?? "–"), String(describing: errorDetail)])
        if diagnostic != airPlayDiagnostic { airPlayDiagnostic = diagnostic; log(diagnostic) }
        #endif
        let now = ProcessInfo.processInfo.systemUptime
        if player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
            if airPlayWaitingSince == nil { airPlayWaitingSince = now }
        } else { airPlayWaitingSince = nil }
        let prolongedWait = airPlayWaitingSince.map { now - $0 >= 10 } ?? false
        let sourceStale = airPlaySourceIsStale
        if sourceStale != airPlaySourceWasStale {
            airPlaySourceWasStale = sourceStale
            log(sourceStale ? CWL("已超过 10 秒未收到新画面，可重试连接 CarPlay。") : CWL("AirPlay 已恢复接收新画面。"))
        }
        let paused = item.status == .readyToPlay && player.timeControlStatus == .paused
        airPlayRetryButton.isHidden = item.status != .failed && !sourceStale && !prolongedWait && !paused
        if sourceStale {
            updateAirPlayStatus(CWL("已超过 10 秒未收到新画面，可重试连接 CarPlay。"))
            return
        }
        if item.status == .failed {
            updateAirPlayStatus(CWL("AirPlay 画面加载失败，可以重试。"))
            return
        }
        if player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
            updateAirPlayStatus(prolongedWait ? CWL("AirPlay 缓冲时间较长，可以重试。") : CWL("AirPlay 正在缓冲画面…"))
            return
        }
        if paused {
            updateAirPlayStatus(CWL("AirPlay 已暂停，可以重试。"))
            return
        }
        let defaults = UserDefaults.standard
        if player.isExternalPlaybackActive {
            let route = AVAudioSession.sharedInstance().currentRoute.outputs.first { $0.portType == .airPlay }
            if let name = route?.portName, !name.isEmpty {
                defaults.set(name, forKey: Self.lastAirPlayDeviceKey)
                updateAirPlayStatus(CWL("正在投放到 {1}", [String(describing: name)]))
            } else {
                updateAirPlayStatus(CWL("正在通过 AirPlay 投放"))
            }
        } else if let previous = defaults.string(forKey: Self.lastAirPlayDeviceKey) {
            updateAirPlayStatus(CWL("上次设备：{1}", [String(describing: previous)]))
        } else {
            updateAirPlayStatus(CWL("画面已就绪，可选择设备。"))
        }
    }

    private func pandaOutputSections() -> [SettingsSection] {
        [
            SettingsSection(CWL("熊猫车机"), footer: CWL("让 iPhone 与车机在同一 Wi-Fi，回首页点「启动 CarPlay」。车机 IP 留空时自动按当前网段推断，也可直接填车机地址。"), [
                .info(CWL("画面规格"), "1024×496 · H.264 · 30 FPS"),
                .field(CWL("车机 IP（留空自动）"), pandaAddressField),
                .info(CWL("车机状态"), pandaStatus.text)
            ])
        ]
    }

    private func browserOutputSections() -> [SettingsSection] {
        let browser = SettingsSection(footer: videoOutputSwitch.isOn ? nil : CWL("开启后，同一局域网的浏览器可以查看并触控 CarPlay。"), [
            .control(CWL("局域网接收页"), icon: ("globe", .systemTeal), videoOutputSwitch)
        ])
        guard videoOutputSwitch.isOn else { return [browser] }
        return [
            browser,
            SettingsSection(CWL("HTTP · 兼容模式"), [
                .field(CWL("HTTP 端口"), videoOutputPortField),
                browserAddressRow(secure: false),
                .action(CWL("在本机浏览器打开")) { [unowned self] in
                    guard self.running, let url = self.localBrowserURL else {
                        self.alert(CWL("请先启动 CarPlay"), CWL("启动后就可以在本机浏览器查看画面。"))
                        return
                    }
                    UIApplication.shared.open(url)
                }
            ]),
            SettingsSection(CWL("高级"), footer: CWL("浏览器性能默认自动。低延迟频繁跳帧时会回到兼容模式。"), [
                .control(CWL("浏览器性能"), icon: ("speedometer", .systemBlue), performanceControl),
                .control(CWL("显示触摸点"), icon: ("hand.tap.fill", .systemOrange), showTouchesSwitch)
            ])
        ]
    }

    @objc private func httpsModeChanged() {
        guard !running else { httpsMode.selectedSegmentIndex = HTTPSConfiguration.mode.rawValue; return }
        HTTPSConfiguration.mode = HTTPSConfiguration.Mode(rawValue: httpsMode.selectedSegmentIndex) ?? .local
        refreshVideoOutputSummary(); reloadVisibleSettings()
    }

    @objc private func saveHTTPSFields() {
        guard !running else { return }
        let input = httpsDomainField.text ?? ""
        if let domain = HTTPSConfiguration.normalizedDomain(input) {
            HTTPSConfiguration.domain = domain
        } else if input.isEmpty { HTTPSConfiguration.domain = "" }
        else { httpsStatus.text = CWL("域名格式应为 name.duckdns.org，不包含协议或端口。"); return }
        do {
            try HTTPSConfiguration.saveSecret(Data((httpsTokenField.text ?? "").utf8), name: "duckToken")
            httpsStatus.text = CWL("配置已保存，停止并重新启动 CarPlay 后使用新证书或地址。")
        } catch { httpsStatus.text = CWL("无法安全保存 Token，请重试。") }
        refreshVideoOutputSummary()
    }

    fileprivate func httpsSettingsPage() -> SettingsPageController {
        let controller = page(CWL("HTTPS 设置")) { [unowned self] in
            self.httpsMode.isEnabled = !self.running
            self.httpsDomainField.isEnabled = !self.running
            self.httpsTokenField.isEnabled = !self.running
            var sections = [SettingsSection(CWL("地址与证书"), footer: self.editingLockedFooter ?? CWL("本地 IP 和 sslip.io 使用这台设备的本地根证书。DuckDNS 可使用自行申请的公开 CA 证书。"), [
                .control(CWL("地址方案"), icon: ("globe", .systemTeal), self.httpsMode),
                .field(CWL("HTTPS 端口"), self.secureVideoOutputPortField), self.browserAddressRow(secure: true)
            ])]
            switch HTTPSConfiguration.mode {
            case .local:
                sections.append(SettingsSection(footer: CWL("在接收设备的 HTTP 页面点「配置 HTTPS」，安装并信任本机根证书。"), [
                    .page(CWL("证书安装说明"), icon: ("doc.text", .systemBlue)) { [unowned self] in self.httpsHelpPage() }
                ]))
            case .sslip:
                sections.append(SettingsSection(footer: CWL("地址根据手机当前 IP 自动生成，无需账号；DNS 解析需要网络。仍需在接收设备信任本机根证书。只改变域名，不保证绕过特斯拉的私网限制。"), [
                    .page(CWL("证书安装说明"), icon: ("doc.text", .systemBlue)) { [unowned self] in self.httpsHelpPage() }
                ]))
            case .duckDNS:
                sections.append(SettingsSection("DuckDNS", footer: CWL("先在 duckdns.org 注册自己的域名。Token 可修改账号中的域名，请像密码一样保管；仅保存在本机 Keychain。此处将域名指向当前局域网地址，不开放公网端口。"), [
                    .externalLink(CWL("注册或管理域名"), icon: ("link", .systemBlue)) { UIApplication.shared.open(URL(string: "https://www.duckdns.org")!) },
                    .field(CWL("域名"), self.httpsDomainField, placeholder: "name.duckdns.org"),
                    .field("Token", self.httpsTokenField),
                    .action(CWL("更新到当前 IP")) { [unowned self] in self.updateDuckDNS() }
                ]))
                sections.append(SettingsSection(CWL("受信任证书"), footer: CWL("使用 ACME DNS-01 等方式在外部申请该域名的公开证书，导出包含私钥与完整证书链的 P12 后导入。当前不自动签发或续期；到期后需重新导入。仅在本机受信任不能保证车机信任；域名和证书也不能保证绕过车机的私网限制。"), [
                    .action(CWL("导入 P12 证书")) { [unowned self] in self.chooseHTTPSCertificate() },
                    .info(CWL("证书文件"), (try? HTTPSConfiguration.secret("certificate")) == nil ? CWL("尚未导入") : CWL("已保存，启动时校验"))
                ]))
            }
            sections.append(SettingsSection([.note(self.httpsStatus), .note(self.portStatus)]))
            return sections
        }
        controller.onLeave = { [weak self] in self?.saveHTTPSFields() }
        return controller
    }

    private func updateDuckDNS() {
        guard !running, let address = browserAddress else { httpsStatus.text = CWL("请先停止 CarPlay，并连接 Wi-Fi。"); return }
        saveHTTPSFields()
        guard HTTPSConfiguration.normalizedDomain(httpsDomainField.text ?? "") != nil else { return }
        httpsStatus.text = CWL("正在更新解析…")
        Task { [weak self] in
            do { try await HTTPSConfiguration.updateDNS(address: address); self?.httpsStatus.text = CWL("解析已更新到 {1}，DNS 缓存生效可能需要稍等。", [String(describing: address)]) }
            catch { self?.httpsStatus.text = error.localizedDescription }
        }
    }

    private func chooseHTTPSCertificate() {
        guard !running else { return }
        saveHTTPSFields()
        guard HTTPSConfiguration.normalizedDomain(httpsDomainField.text ?? "") != nil else { httpsStatus.text = CWL("请先填写有效域名。"); return }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType(filenameExtension: "p12") ?? .data, UTType(filenameExtension: "pfx") ?? .data], asCopy: true)
        picker.delegate = self
        (settingsNavigation ?? self).present(picker, animated: true)
    }

    private func browserAddressRow(secure: Bool) -> SettingsRow {
        let address = { [unowned self] in secure ? self.secureBrowserURL : self.browserURL }
        var row = SettingsRow.action(secure ? CWL("复制 HTTPS 地址") : CWL("复制 HTTP 地址")) { [unowned self] in
            self.copySettingsAddress(address())
        }
        row.subtitle = { address() ?? CWL("地址暂不可用") }
        return row
    }

    private func copySettingsAddress(_ url: String?) {
        guard let url else {
            alert(CWL("无法复制地址"), browserPortError ?? CWL("请先连接 Wi-Fi。"))
            return
        }
        UIPasteboard.general.string = url
        alert(CWL("已复制"), url)
    }

    // MARK: 日志 / 实验 / 关于

    fileprivate func logPage() -> SettingsPageController {
        let controller = page(CWL("日志")) { [unowned self] in
            [
                SettingsSection(footer: CWL("最近 2000 条 + 关键事件与崩溃记录，不含 Wi-Fi 密码和 MFi 私钥。"), [.view(logView)]),
                SettingsSection([.action(CWL("复制日志"), icon: ("doc.on.doc.fill", .systemBlue)) { [unowned self] in
                    self.copyLog()
                }, .action(CWL("分享日志"), icon: ("square.and.arrow.up", .systemIndigo), detail: { CWL("导出 txt 直接发微信") }) { [unowned self] in
                    self.shareLog()
                }]),
            ]
        }
        logView.constraints.filter { $0.firstAttribute == .height }.forEach { $0.constant = 380 }
        controller.onAppear = { [unowned self] in self.refreshLogView() }
        return controller
    }

    /// 「联系作者」直接跳到作者抖音主页；没装抖音就退到浏览器打开。
    private func openAuthorDouyin() {
        let url = Self.douyinProfileURL
        UIApplication.shared.open(url, options: [:]) { [weak self] opened in
            guard !opened else { return }
            DispatchQueue.main.async {
                UIPasteboard.general.string = url.absoluteString
                self?.alert(CWL("未能打开抖音"), url.absoluteString)
            }
        }
    }

    private func showContactQR() {
        let controller = QRDisplayController(image: UIImage(named: "ContactQR"),
                                             title: CWL("联系作者"))
        controller.modalPresentationStyle = .fullScreen
        // 设置页在 settingsNavigation 里，直接用 self 去 present 会落在不可见层级、界面没反应。
        (settingsNavigation ?? self).present(controller, animated: true)
    }

    private func experimentSections() -> [SettingsSection] {
        var sections = [SettingsSection(CWL("实验性功能"), footer: CWL("检查这台 iPhone 是否允许 App 发布本机 iAP2 配件端点（本机 CarPlay 的前提）。CarPlay 运行中不能测试。"), [
            .action(CWL("测试本机传输能力"), icon: ("checkmark.shield.fill", .systemPink), detail: { [unowned self] in self.statusLabel.text }) { [unowned self] in
                self.testSameDeviceTransport()
            }
        ])]
        if UIDevice.current.userInterfaceIdiom == .pad {
            sections.append(SettingsSection(CWL("iPad 模式"), footer: CWL("接收其他 iPhone 的 CarPlay，或把这台设备的 CarPlay 投送到另一台 iPad。"), [.view(modeControl)]))
            if modeControl.selectedSegmentIndex == 0 {
                sections.append(SettingsSection(footer: CWL("用蓝牙通知 iPhone 连接这块接收屏。"), [
                    .control(CWL("蓝牙引导"), icon: ("dot.radiowaves.right", .systemBlue), bluetoothSetupSwitch)
                ]))
            }
        }
        return sections
    }

    private func diagnosticsSection() -> SettingsSection {
        var system = utsname(); uname(&system)
        let model = withUnsafeBytes(of: &system.machine) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        return SettingsSection(CWL("诊断信息"), [
            .page(CWL("日志"), icon: ("doc.text.fill", .systemGray)) { [unowned self] in self.logPage() },
            .info(CWL("设备"), "\(model) · iOS \(UIDevice.current.systemVersion)"),
            .info(CWL("MFi 身份"), identity != nil ? CWL("已载入") : CWL("未载入"))
        ])
    }

    /// 蓝牙诊断：完全不建立 CarPlay 会话，只推一张彩条到车机。
    /// 用来验证「蓝牙是 CarPlay 会话建立时被 iOS 让出去的」——这个模式下蓝牙正常，就说明换取屏方式能保蓝牙。
    private func toggleBluetoothProbe() {
        if bluetoothProbe.isRunning {
            bluetoothProbe.stop()
            return
        }
        guard !running else {
            alert(CWL("先停止 CarPlay"), CWL("蓝牙诊断要验证“不建 CarPlay”，请先点停止把当前投屏关掉再试。"))
            return
        }
        bluetoothProbe.onLog = { [weak self] text in self?.log(text) }
        bluetoothProbe.onState = { [weak self] text in
            guard let self else { return }
            self.statusLabel.text = text
            self.log(text)
        }
        bluetoothProbe.start()
    }

    private func diagnosticsPage() -> SettingsPageController {
        page(CWL("诊断与实验")) { [unowned self] in
            [diagnosticsSection()] + experimentSections()
        }
    }

    /// 熊猫单独版：关于页只保留版本号。
    private var versionText: String {
        let info = Bundle.main.infoDictionary ?? [:]
        return CWL("版本 {1}（{2}）", [String(describing: info["CFBundleShortVersionString"] as? String ?? "-"),
                                String(describing: info["CFBundleBuildVersion"] as? String ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "-")])
    }


    // MARK: 版本信息

    private func versionInfoPage() -> SettingsPageController {
        page(CWL("版本信息")) { [unowned self] in
            [
                SettingsSection([.info(CWL("版本"), self.versionText)])
            ]
        }
    }

    // MARK: 鸣谢与许可

    /// 鸣谢对象的抖音昵称（署名）。
    private static let creditDouyinName = "縂有刁民想害朕"

    /// 鸣谢对象的抖音号。
    private static let creditDouyinID = "VIPOOOO"

    /// 鸣谢对象的抖音主页分享链接，点一下直接跳抖音。
    private static let creditDouyinURL = URL(string: "https://v.douyin.com/C9qfs3a6akE/")!

    /// 本项目用到的开源项目及其许可证。
    private static let openSourceNotices: [(name: String, license: String, url: URL)] = [
        ("CarWithin", "AGPL-3.0", URL(string: "https://github.com/xmz28/CarWithin")!),
        ("PlayPort", "GPL-3.0", URL(string: "https://github.com/youcci/playport")!),
        ("DiPlay", "GPL-3.0", URL(string: "https://github.com/shihabal3amri/DiPlay")!),
        ("xcertplay", "GPL-3.0", URL(string: "https://github.com/shilapi/xcertplay")!),
        ("BigInt", "MIT", URL(string: "https://github.com/attaswift/BigInt")!),
        ("PandaCarPlay", "AGPL-3.0", URL(string: "https://github.com/CuiQiang0328/PandaCarPlay")!)
    ]

    /// 可在 App 内查看全文的许可证。
    private static let licenseDocuments: [(title: String, text: String)] = [
        ("GNU AGPL-3.0 许可证全文", agplLicenseText),
        ("GNU GPL-3.0 许可证全文", gplLicenseText),
        ("MIT 许可证全文", mitLicenseText)
    ]

    /// 设置里「关于」下面的「鸣谢与许可」：鸣谢名单 + 开源许可。
    private func acknowledgementsPage() -> SettingsPageController {
        page(CWL("鸣谢与许可")) { [unowned self] in
            let creditRows: [SettingsRow] = [
                .externalLink(Self.creditDouyinName, icon: ("person.crop.circle.fill", .systemPink), detail: "抖音号：" + Self.creditDouyinID) { [unowned self] in
                    self.openExternal(Self.creditDouyinURL, failedTitle: CWL("未能打开抖音"))
                }
            ]
            let projectRows: [SettingsRow] = Self.openSourceNotices.map { notice -> SettingsRow in
                .externalLink(notice.name, icon: ("chevron.left.forwardslash.chevron.right", .systemIndigo),
                             detail: notice.license) { [unowned self] in
                    self.openExternal(notice.url, failedTitle: CWL("未能打开链接"))
                }
            }
            var licenseRows: [SettingsRow] = []
            licenseRows += Self.licenseDocuments.map { document -> SettingsRow in
                .page(document.title, icon: ("book.fill", .systemGray), detail: { CWL("查看") }) { [unowned self] in
                    self.licenseTextPage(title: document.title, text: document.text)
                }
            }
            return [
                SettingsSection(CWL("鸣谢"), footer: CWL("感谢以下朋友对熊猫车机互联的帮助与支持。"), creditRows),
                SettingsSection(CWL("开源项目"), footer: CWL("本项目基于以下开源项目开发，点按可查看其项目主页。"), projectRows),
                SettingsSection(CWL("许可证全文"), footer: CWL("本项目按 GNU AGPL-3.0 发布，源代码可向软件提供方索取。"), licenseRows)
            ]
        }
    }

    /// 许可证全文，可滚动阅读。
    private func licenseTextPage(title: String, text body: String) -> SettingsPageController {
        page(title) { [unowned self] in
            let text = UITextView()
            text.isEditable = false
            text.isSelectable = true
            text.alwaysBounceVertical = true
            text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            text.adjustsFontForContentSizeCategory = true
            text.text = body
            text.textContainerInset = UIEdgeInsets(top: 12, left: 4, bottom: 12, right: 4)
            text.heightAnchor.constraint(equalToConstant: 520).isActive = true
            return [SettingsSection([.view(text)])]
        }
    }

    /// 打开外部链接；没装对应 App 时退到浏览器，仍失败则复制链接并提示。
    private func openExternal(_ url: URL, failedTitle: String) {
        UIApplication.shared.open(url, options: [:]) { [weak self] opened in
            guard !opened else { return }
            DispatchQueue.main.async {
                UIPasteboard.general.string = url.absoluteString
                self?.alert(failedTitle, url.absoluteString)
            }
        }
    }

    /// GNU AGPL-3.0 许可证全文（与仓库根目录 LICENSE 一致）。
    private static let agplLicenseText = """
GNU AFFERO GENERAL PUBLIC LICENSE
Version 3, 19 November 2007

Copyright (C) 2007 Free Software Foundation, Inc. <http://fsf.org/>

Everyone is permitted to copy and distribute verbatim copies of this license document, but changing it is not allowed.

                            Preamble

The GNU Affero General Public License is a free, copyleft license for software and other kinds of works, specifically designed to ensure cooperation with the community in the case of network server software.

The licenses for most software and other practical works are designed to take away your freedom to share and change the works.  By contrast, our General Public Licenses are intended to guarantee your freedom to share and change all versions of a program--to make sure it remains free software for all its users.

When we speak of free software, we are referring to freedom, not price.  Our General Public Licenses are designed to make sure that you have the freedom to distribute copies of free software (and charge for them if you wish), that you receive source code or can get it if you want it, that you can change the software or use pieces of it in new free programs, and that you know you can do these things.

Developers that use our General Public Licenses protect your rights with two steps: (1) assert copyright on the software, and (2) offer you this License which gives you legal permission to copy, distribute and/or modify the software.

A secondary benefit of defending all users' freedom is that improvements made in alternate versions of the program, if they receive widespread use, become available for other developers to incorporate.  Many developers of free software are heartened and encouraged by the resulting cooperation.  However, in the case of software used on network servers, this result may fail to come about. The GNU General Public License permits making a modified version and letting the public access it on a server without ever releasing its source code to the public.

The GNU Affero General Public License is designed specifically to ensure that, in such cases, the modified source code becomes available to the community.  It requires the operator of a network server to provide the source code of the modified version running there to the users of that server.  Therefore, public use of a modified version, on a publicly accessible server, gives the public access to the source code of the modified version.

An older license, called the Affero General Public License and published by Affero, was designed to accomplish similar goals.  This is a different license, not a version of the Affero GPL, but Affero has released a new version of the Affero GPL which permits relicensing under this license.

The precise terms and conditions for copying, distribution and modification follow.

                       TERMS AND CONDITIONS

0. Definitions.

"This License" refers to version 3 of the GNU Affero General Public License.

"Copyright" also means copyright-like laws that apply to other kinds of works, such as semiconductor masks.

"The Program" refers to any copyrightable work licensed under this License.  Each licensee is addressed as "you".  "Licensees" and "recipients" may be individuals or organizations.

To "modify" a work means to copy from or adapt all or part of the work in a fashion requiring copyright permission, other than the making of an exact copy.  The resulting work is called a "modified version" of the earlier work or a work "based on" the earlier work.

A "covered work" means either the unmodified Program or a work based on the Program.

To "propagate" a work means to do anything with it that, without permission, would make you directly or secondarily liable for infringement under applicable copyright law, except executing it on a computer or modifying a private copy.  Propagation includes copying, distribution (with or without modification), making available to the public, and in some countries other activities as well.

To "convey" a work means any kind of propagation that enables other parties to make or receive copies.  Mere interaction with a user through a computer network, with no transfer of a copy, is not conveying.

An interactive user interface displays "Appropriate Legal Notices" to the extent that it includes a convenient and prominently visible feature that (1) displays an appropriate copyright notice, and (2) tells the user that there is no warranty for the work (except to the extent that warranties are provided), that licensees may convey the work under this License, and how to view a copy of this License.  If the interface presents a list of user commands or options, such as a menu, a prominent item in the list meets this criterion.

1. Source Code.
The "source code" for a work means the preferred form of the work for making modifications to it.  "Object code" means any non-source form of a work.

A "Standard Interface" means an interface that either is an official standard defined by a recognized standards body, or, in the case of interfaces specified for a particular programming language, one that is widely used among developers working in that language.

The "System Libraries" of an executable work include anything, other than the work as a whole, that (a) is included in the normal form of packaging a Major Component, but which is not part of that Major Component, and (b) serves only to enable use of the work with that Major Component, or to implement a Standard Interface for which an implementation is available to the public in source code form.  A "Major Component", in this context, means a major essential component (kernel, window system, and so on) of the specific operating system (if any) on which the executable work runs, or a compiler used to produce the work, or an object code interpreter used to run it.

The "Corresponding Source" for a work in object code form means all the source code needed to generate, install, and (for an executable work) run the object code and to modify the work, including scripts to control those activities.  However, it does not include the work's System Libraries, or general-purpose tools or generally available free programs which are used unmodified in performing those activities but which are not part of the work.  For example, Corresponding Source includes interface definition files associated with source files for the work, and the source code for shared libraries and dynamically linked subprograms that the work is specifically designed to require, such as by intimate data communication or control flow between those
subprograms and other parts of the work.

The Corresponding Source need not include anything that users can regenerate automatically from other parts of the Corresponding Source.

The Corresponding Source for a work in source code form is that same work.

2. Basic Permissions.
All rights granted under this License are granted for the term of copyright on the Program, and are irrevocable provided the stated conditions are met.  This License explicitly affirms your unlimited permission to run the unmodified Program.  The output from running a covered work is covered by this License only if the output, given its content, constitutes a covered work.  This License acknowledges your rights of fair use or other equivalent, as provided by copyright law.

You may make, run and propagate covered works that you do not convey, without conditions so long as your license otherwise remains in force.  You may convey covered works to others for the sole purpose of having them make modifications exclusively for you, or provide you with facilities for running those works, provided that you comply with the terms of this License in conveying all material for which you do not control copyright.  Those thus making or running the covered works for you must do so exclusively on your behalf, under your direction and control, on terms that prohibit them from making any copies of your copyrighted material outside their relationship with you.

Conveying under any other circumstances is permitted solely under the conditions stated below.  Sublicensing is not allowed; section 10 makes it unnecessary.

3. Protecting Users' Legal Rights From Anti-Circumvention Law.
No covered work shall be deemed part of an effective technological measure under any applicable law fulfilling obligations under article 11 of the WIPO copyright treaty adopted on 20 December 1996, or similar laws prohibiting or restricting circumvention of such measures.

When you convey a covered work, you waive any legal power to forbid circumvention of technological measures to the extent such circumvention is effected by exercising rights under this License with respect to the covered work, and you disclaim any intention to limit operation or modification of the work as a means of enforcing, against the work's users, your or third parties' legal rights to forbid circumvention of technological measures.

4. Conveying Verbatim Copies.
You may convey verbatim copies of the Program's source code as you receive it, in any medium, provided that you conspicuously and appropriately publish on each copy an appropriate copyright notice; keep intact all notices stating that this License and any non-permissive terms added in accord with section 7 apply to the code; keep intact all notices of the absence of any warranty; and give all recipients a copy of this License along with the Program.

You may charge any price or no price for each copy that you convey, and you may offer support or warranty protection for a fee.

5. Conveying Modified Source Versions.
You may convey a work based on the Program, or the modifications to produce it from the Program, in the form of source code under the terms of section 4, provided that you also meet all of these conditions:

    a) The work must carry prominent notices stating that you modified it, and giving a relevant date.

    b) The work must carry prominent notices stating that it is released under this License and any conditions added under section 7.  This requirement modifies the requirement in section 4 to "keep intact all notices".

    c) You must license the entire work, as a whole, under this License to anyone who comes into possession of a copy.  This License will therefore apply, along with any applicable section 7 additional terms, to the whole of the work, and all its parts, regardless of how they are packaged.  This License gives no permission to license the work in any other way, but it does not invalidate such permission if you have separately received it.

    d) If the work has interactive user interfaces, each must display Appropriate Legal Notices; however, if the Program has interactive interfaces that do not display Appropriate Legal Notices, your work need not make them do so.

A compilation of a covered work with other separate and independent works, which are not by their nature extensions of the covered work, and which are not combined with it such as to form a larger program, in or on a volume of a storage or distribution medium, is called an "aggregate" if the compilation and its resulting copyright are not used to limit the access or legal rights of the compilation's users beyond what the individual works permit.  Inclusion of a covered work in an aggregate does not cause this License to apply to the other parts of the aggregate.

6. Conveying Non-Source Forms.
You may convey a covered work in object code form under the terms of sections 4 and 5, provided that you also convey the machine-readable Corresponding Source under the terms of this License, in one of these ways:

    a) Convey the object code in, or embodied in, a physical product (including a physical distribution medium), accompanied by the Corresponding Source fixed on a durable physical medium customarily used for software interchange.

    b) Convey the object code in, or embodied in, a physical product (including a physical distribution medium), accompanied by a written offer, valid for at least three years and valid for as long as you offer spare parts or customer support for that product model, to give anyone who possesses the object code either (1) a copy of the Corresponding Source for all the software in the product that is covered by this License, on a durable physical medium customarily used for software interchange, for a price no more than your reasonable cost of physically performing this conveying of source, or (2) access to copy the Corresponding Source from a network server at no charge.

    c) Convey individual copies of the object code with a copy of the written offer to provide the Corresponding Source.  This alternative is allowed only occasionally and noncommercially, and only if you received the object code with such an offer, in accord with subsection 6b.

    d) Convey the object code by offering access from a designated place (gratis or for a charge), and offer equivalent access to the Corresponding Source in the same way through the same place at no further charge.  You need not require recipients to copy the Corresponding Source along with the object code.  If the place to copy the object code is a network server, the Corresponding Source may be on a different server (operated by you or a third party) that supports equivalent copying facilities, provided you maintain clear directions next to the object code saying where to find the Corresponding Source.  Regardless of what server hosts the Corresponding Source, you remain obligated to ensure that it is available for as long as needed to satisfy these requirements.

    e) Convey the object code using peer-to-peer transmission, provided you inform other peers where the object code and Corresponding Source of the work are being offered to the general public at no charge under subsection 6d.

A separable portion of the object code, whose source code is excluded from the Corresponding Source as a System Library, need not be included in conveying the object code work.

A "User Product" is either (1) a "consumer product", which means any tangible personal property which is normally used for personal, family, or household purposes, or (2) anything designed or sold for incorporation into a dwelling.  In determining whether a product is a consumer product, doubtful cases shall be resolved in favor of coverage.  For a particular product received by a particular user, "normally used" refers to a typical or common use of that class of product, regardless of the status of the particular user or of the way in which the particular user actually uses, or expects or is expected to use, the product.  A product is a consumer product regardless of whether the product has substantial commercial, industrial or non-consumer uses, unless such uses represent the only significant mode of use of the product.

"Installation Information" for a User Product means any methods, procedures, authorization keys, or other information required to install and execute modified versions of a covered work in that User Product from a modified version of its Corresponding Source.  The information must suffice to ensure that the continued functioning of the modified object code is in no case prevented or interfered with solely because modification has been made.

If you convey an object code work under this section in, or with, or specifically for use in, a User Product, and the conveying occurs as part of a transaction in which the right of possession and use of the User Product is transferred to the recipient in perpetuity or for a fixed term (regardless of how the transaction is characterized), the Corresponding Source conveyed under this section must be accompanied by the Installation Information.  But this requirement does not apply if neither you nor any third party retains the ability to install modified object code on the User Product (for example, the work has been installed in ROM).

The requirement to provide Installation Information does not include a requirement to continue to provide support service, warranty, or updates for a work that has been modified or installed by the recipient, or for the User Product in which it has been modified or installed.  Access to a network may be denied when the modification itself materially and adversely affects the operation of the network or violates the rules and protocols for communication across the network.

Corresponding Source conveyed, and Installation Information provided, in accord with this section must be in a format that is publicly documented (and with an implementation available to the public in source code form), and must require no special password or key for unpacking, reading or copying.

7. Additional Terms.
"Additional permissions" are terms that supplement the terms of this License by making exceptions from one or more of its conditions. Additional permissions that are applicable to the entire Program shall be treated as though they were included in this License, to the extent that they are valid under applicable law.  If additional permissions apply only to part of the Program, that part may be used separately under those permissions, but the entire Program remains governed by this License without regard to the additional permissions.

When you convey a copy of a covered work, you may at your option remove any additional permissions from that copy, or from any part of it.  (Additional permissions may be written to require their own removal in certain cases when you modify the work.)  You may place additional permissions on material, added by you to a covered work, for which you have or can give appropriate copyright permission.

Notwithstanding any other provision of this License, for material you add to a covered work, you may (if authorized by the copyright holders of that material) supplement the terms of this License with terms:

    a) Disclaiming warranty or limiting liability differently from the terms of sections 15 and 16 of this License; or

    b) Requiring preservation of specified reasonable legal notices or author attributions in that material or in the Appropriate Legal Notices displayed by works containing it; or

    c) Prohibiting misrepresentation of the origin of that material, or requiring that modified versions of such material be marked in reasonable ways as different from the original version; or

    d) Limiting the use for publicity purposes of names of licensors or authors of the material; or

    e) Declining to grant rights under trademark law for use of some trade names, trademarks, or service marks; or

    f) Requiring indemnification of licensors and authors of that material by anyone who conveys the material (or modified versions of it) with contractual assumptions of liability to the recipient, for any liability that these contractual assumptions directly impose on those licensors and authors.

All other non-permissive additional terms are considered "further restrictions" within the meaning of section 10.  If the Program as you received it, or any part of it, contains a notice stating that it is governed by this License along with a term that is a further restriction, you may remove that term.  If a license document contains a further restriction but permits relicensing or conveying under this License, you may add to a covered work material governed by the terms of that license document, provided that the further restriction does not survive such relicensing or conveying.

If you add terms to a covered work in accord with this section, you must place, in the relevant source files, a statement of the additional terms that apply to those files, or a notice indicating where to find the applicable terms.

Additional terms, permissive or non-permissive, may be stated in the form of a separately written license, or stated as exceptions; the above requirements apply either way.

8. Termination.

You may not propagate or modify a covered work except as expressly provided under this License.  Any attempt otherwise to propagate or modify it is void, and will automatically terminate your rights under this License (including any patent licenses granted under the third paragraph of section 11).

However, if you cease all violation of this License, then your license from a particular copyright holder is reinstated (a) provisionally, unless and until the copyright holder explicitly and finally terminates your license, and (b) permanently, if the copyright holder fails to notify you of the violation by some reasonable means prior to 60 days after the cessation.

Moreover, your license from a particular copyright holder is reinstated permanently if the copyright holder notifies you of the violation by some reasonable means, this is the first time you have received notice of violation of this License (for any work) from that copyright holder, and you cure the violation prior to 30 days after your receipt of the notice.

Termination of your rights under this section does not terminate the licenses of parties who have received copies or rights from you under this License.  If your rights have been terminated and not permanently reinstated, you do not qualify to receive new licenses for the same material under section 10.

9. Acceptance Not Required for Having Copies.

You are not required to accept this License in order to receive or run a copy of the Program.  Ancillary propagation of a covered work occurring solely as a consequence of using peer-to-peer transmission to receive a copy likewise does not require acceptance.  However, nothing other than this License grants you permission to propagate or modify any covered work.  These actions infringe copyright if you do not accept this License.  Therefore, by modifying or propagating a covered work, you indicate your acceptance of this License to do so.

10. Automatic Licensing of Downstream Recipients.

Each time you convey a covered work, the recipient automatically receives a license from the original licensors, to run, modify and propagate that work, subject to this License.  You are not responsible for enforcing compliance by third parties with this License.

An "entity transaction" is a transaction transferring control of an organization, or substantially all assets of one, or subdividing an organization, or merging organizations.  If propagation of a covered work results from an entity transaction, each party to that transaction who receives a copy of the work also receives whatever licenses to the work the party's predecessor in interest had or could give under the previous paragraph, plus a right to possession of the Corresponding Source of the work from the predecessor in interest, if the predecessor has it or can get it with reasonable efforts.

You may not impose any further restrictions on the exercise of the rights granted or affirmed under this License.  For example, you may not impose a license fee, royalty, or other charge for exercise of rights granted under this License, and you may not initiate litigation (including a cross-claim or counterclaim in a lawsuit) alleging that any patent claim is infringed by making, using, selling, offering for sale, or importing the Program or any portion of it.

11. Patents.

A "contributor" is a copyright holder who authorizes use under this License of the Program or a work on which the Program is based.  The work thus licensed is called the contributor's "contributor version".

A contributor's "essential patent claims" are all patent claims owned or controlled by the contributor, whether already acquired or hereafter acquired, that would be infringed by some manner, permitted by this License, of making, using, or selling its contributor version, but do not include claims that would be infringed only as a consequence of further modification of the contributor version.  For purposes of this definition, "control" includes the right to grant patent sublicenses in a manner consistent with the requirements of this License.

Each contributor grants you a non-exclusive, worldwide, royalty-free patent license under the contributor's essential patent claims, to make, use, sell, offer for sale, import and otherwise run, modify and propagate the contents of its contributor version.

In the following three paragraphs, a "patent license" is any express agreement or commitment, however denominated, not to enforce a patent (such as an express permission to practice a patent or covenant not to sue for patent infringement).  To "grant" such a patent license to a party means to make such an agreement or commitment not to enforce a patent against the party.

If you convey a covered work, knowingly relying on a patent license, and the Corresponding Source of the work is not available for anyone to copy, free of charge and under the terms of this License, through a publicly available network server or other readily accessible means, then you must either (1) cause the Corresponding Source to be so available, or (2) arrange to deprive yourself of the benefit of the patent license for this particular work, or (3) arrange, in a manner consistent with the requirements of this License, to extend the patent
license to downstream recipients.  "Knowingly relying" means you have actual knowledge that, but for the patent license, your conveying the covered work in a country, or your recipient's use of the covered work in a country, would infringe one or more identifiable patents in that country that you have reason to believe are valid.

If, pursuant to or in connection with a single transaction or arrangement, you convey, or propagate by procuring conveyance of, a covered work, and grant a patent license to some of the parties receiving the covered work authorizing them to use, propagate, modify or convey a specific copy of the covered work, then the patent license you grant is automatically extended to all recipients of the covered work and works based on it.

A patent license is "discriminatory" if it does not include within the scope of its coverage, prohibits the exercise of, or is conditioned on the non-exercise of one or more of the rights that are specifically granted under this License.  You may not convey a covered work if you are a party to an arrangement with a third party that is in the business of distributing software, under which you make payment to the third party based on the extent of your activity of conveying the work, and under which the third party grants, to any of the parties who would receive the covered work from you, a discriminatory patent license (a) in connection with copies of the covered work conveyed by you (or copies made from those copies), or (b) primarily for and in connection with specific products or compilations that contain the covered work, unless you entered into that arrangement, or that patent license was granted, prior to 28 March 2007.

Nothing in this License shall be construed as excluding or limiting any implied license or other defenses to infringement that may otherwise be available to you under applicable patent law.

12. No Surrender of Others' Freedom.

If conditions are imposed on you (whether by court order, agreement or otherwise) that contradict the conditions of this License, they do not excuse you from the conditions of this License.  If you cannot convey a covered work so as to satisfy simultaneously your obligations under this License and any other pertinent obligations, then as a consequence you may
not convey it at all.  For example, if you agree to terms that obligate you to collect a royalty for further conveying from those to whom you convey the Program, the only way you could satisfy both those terms and this License would be to refrain entirely from conveying the Program.

13. Remote Network Interaction; Use with the GNU General Public License.

Notwithstanding any other provision of this License, if you modify the Program, your modified version must prominently offer all users interacting with it remotely through a computer network (if your version supports such interaction) an opportunity to receive the Corresponding Source of your version by providing access to the Corresponding Source from a network server at no charge, through some standard or customary means of facilitating copying of software.  This Corresponding Source shall include the Corresponding Source for any work covered by version 3 of the GNU General Public License that is incorporated pursuant to the following paragraph.

Notwithstanding any other provision of this License, you have permission to link or combine any covered work with a work licensed under version 3 of the GNU General Public License into a single combined work, and to convey the resulting work.  The terms of this License will continue to apply to the part which is the covered work, but the work with which it is combined will remain governed by version 3 of the GNU General Public License.

14. Revised Versions of this License.

The Free Software Foundation may publish revised and/or new versions of the GNU Affero General Public License from time to time.  Such new versions will be similar in spirit to the present version, but may differ in detail to address new problems or concerns.

Each version is given a distinguishing version number.  If the Program specifies that a certain numbered version of the GNU Affero General Public License "or any later version" applies to it, you have the option of following the terms and conditions either of that numbered version or of any later version published by the Free Software Foundation.  If the Program does not specify a version number of the GNU Affero General Public License, you may choose any version ever published by the Free Software Foundation.

If the Program specifies that a proxy can decide which future versions of the GNU Affero General Public License can be used, that proxy's public statement of acceptance of a version permanently authorizes you to choose that version for the Program.

Later license versions may give you additional or different permissions.  However, no additional obligations are imposed on any author or copyright holder as a result of your choosing to follow a later version.

15. Disclaimer of Warranty.

THERE IS NO WARRANTY FOR THE PROGRAM, TO THE EXTENT PERMITTED BY APPLICABLE LAW.  EXCEPT WHEN OTHERWISE STATED IN WRITING THE COPYRIGHT HOLDERS AND/OR OTHER PARTIES PROVIDE THE PROGRAM "AS IS" WITHOUT WARRANTY OF ANY KIND, EITHER EXPRESSED OR IMPLIED, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE.  THE ENTIRE RISK AS TO THE QUALITY AND PERFORMANCE OF THE PROGRAM IS WITH YOU.  SHOULD THE PROGRAM PROVE DEFECTIVE, YOU ASSUME THE COST OF ALL NECESSARY SERVICING, REPAIR OR CORRECTION.

16. Limitation of Liability.

IN NO EVENT UNLESS REQUIRED BY APPLICABLE LAW OR AGREED TO IN WRITING WILL ANY COPYRIGHT HOLDER, OR ANY OTHER PARTY WHO MODIFIES AND/OR CONVEYS THE PROGRAM AS PERMITTED ABOVE, BE LIABLE TO YOU FOR DAMAGES, INCLUDING ANY GENERAL, SPECIAL, INCIDENTAL OR CONSEQUENTIAL DAMAGES ARISING OUT OF THE USE OR INABILITY TO USE THE PROGRAM (INCLUDING BUT NOT LIMITED TO LOSS OF DATA OR DATA BEING RENDERED INACCURATE OR LOSSES SUSTAINED BY YOU OR THIRD PARTIES OR A FAILURE OF THE PROGRAM TO OPERATE WITH ANY OTHER PROGRAMS), EVEN IF SUCH HOLDER OR OTHER PARTY HAS BEEN ADVISED OF THE POSSIBILITY OF SUCH DAMAGES.

17. Interpretation of Sections 15 and 16.

If the disclaimer of warranty and limitation of liability provided above cannot be given local legal effect according to their terms, reviewing courts shall apply local law that most closely approximates an absolute waiver of all civil liability in connection with the Program, unless a warranty or assumption of liability accompanies a copy of the Program in return for a fee.

END OF TERMS AND CONDITIONS

            How to Apply These Terms to Your New Programs

If you develop a new program, and you want it to be of the greatest possible use to the public, the best way to achieve this is to make it free software which everyone can redistribute and change under these terms.

To do so, attach the following notices to the program.  It is safest to attach them to the start of each source file to most effectively state the exclusion of warranty; and each file should have at least the "copyright" line and a pointer to where the full notice is found.

     <one line to give the program's name and a brief idea of what it does.>
     Copyright (C) <year>  <name of author>

     This program is free software: you can redistribute it and/or modify it under the terms of the GNU Affero General Public License as published by the Free Software Foundation, either version 3 of the License, or (at your option) any later version.

     This program is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU Affero General Public License for more details.

     You should have received a copy of the GNU Affero General Public License along with this program.  If not, see <http://www.gnu.org/licenses/>.

Also add information on how to contact you by electronic and paper mail.

If your software can interact with users remotely through a computer network, you should also make sure that it provides a way for users to get its source.  For example, if your program is a web application, its interface could display a "Source" link that leads users to an archive of the code.  There are many ways you could offer source, and different solutions will be better for different programs; see section 13 for the specific requirements.

You should also get your employer (if you work as a programmer) or school, if any, to sign a "copyright disclaimer" for the program, if necessary. For more information on this, and how to apply and follow the GNU AGPL, see <http://www.gnu.org/licenses/>.
"""

    /// GNU GPL-3.0 许可证全文（与仓库 LICENSES/GPL-3.0.txt 一致）。
    private static let gplLicenseText = """
GNU GENERAL PUBLIC LICENSE
                       Version 3, 29 June 2007

 Copyright (C) 2007 Free Software Foundation, Inc. <https://fsf.org/>
 Everyone is permitted to copy and distribute verbatim copies
 of this license document, but changing it is not allowed.

                            Preamble

  The GNU General Public License is a free, copyleft license for
software and other kinds of works.

  The licenses for most software and other practical works are designed
to take away your freedom to share and change the works.  By contrast,
the GNU General Public License is intended to guarantee your freedom to
share and change all versions of a program--to make sure it remains free
software for all its users.  We, the Free Software Foundation, use the
GNU General Public License for most of our software; it applies also to
any other work released this way by its authors.  You can apply it to
your programs, too.

  When we speak of free software, we are referring to freedom, not
price.  Our General Public Licenses are designed to make sure that you
have the freedom to distribute copies of free software (and charge for
them if you wish), that you receive source code or can get it if you
want it, that you can change the software or use pieces of it in new
free programs, and that you know you can do these things.

  To protect your rights, we need to prevent others from denying you
these rights or asking you to surrender the rights.  Therefore, you have
certain responsibilities if you distribute copies of the software, or if
you modify it: responsibilities to respect the freedom of others.

  For example, if you distribute copies of such a program, whether
gratis or for a fee, you must pass on to the recipients the same
freedoms that you received.  You must make sure that they, too, receive
or can get the source code.  And you must show them these terms so they
know their rights.

  Developers that use the GNU GPL protect your rights with two steps:
(1) assert copyright on the software, and (2) offer you this License
giving you legal permission to copy, distribute and/or modify it.

  For the developers' and authors' protection, the GPL clearly explains
that there is no warranty for this free software.  For both users' and
authors' sake, the GPL requires that modified versions be marked as
changed, so that their problems will not be attributed erroneously to
authors of previous versions.

  Some devices are designed to deny users access to install or run
modified versions of the software inside them, although the manufacturer
can do so.  This is fundamentally incompatible with the aim of
protecting users' freedom to change the software.  The systematic
pattern of such abuse occurs in the area of products for individuals to
use, which is precisely where it is most unacceptable.  Therefore, we
have designed this version of the GPL to prohibit the practice for those
products.  If such problems arise substantially in other domains, we
stand ready to extend this provision to those domains in future versions
of the GPL, as needed to protect the freedom of users.

  Finally, every program is threatened constantly by software patents.
States should not allow patents to restrict development and use of
software on general-purpose computers, but in those that do, we wish to
avoid the special danger that patents applied to a free program could
make it effectively proprietary.  To prevent this, the GPL assures that
patents cannot be used to render the program non-free.

  The precise terms and conditions for copying, distribution and
modification follow.

                       TERMS AND CONDITIONS

  0. Definitions.

  "This License" refers to version 3 of the GNU General Public License.

  "Copyright" also means copyright-like laws that apply to other kinds of
works, such as semiconductor masks.

  "The Program" refers to any copyrightable work licensed under this
License.  Each licensee is addressed as "you".  "Licensees" and
"recipients" may be individuals or organizations.

  To "modify" a work means to copy from or adapt all or part of the work
in a fashion requiring copyright permission, other than the making of an
exact copy.  The resulting work is called a "modified version" of the
earlier work or a work "based on" the earlier work.

  A "covered work" means either the unmodified Program or a work based
on the Program.

  To "propagate" a work means to do anything with it that, without
permission, would make you directly or secondarily liable for
infringement under applicable copyright law, except executing it on a
computer or modifying a private copy.  Propagation includes copying,
distribution (with or without modification), making available to the
public, and in some countries other activities as well.

  To "convey" a work means any kind of propagation that enables other
parties to make or receive copies.  Mere interaction with a user through
a computer network, with no transfer of a copy, is not conveying.

  An interactive user interface displays "Appropriate Legal Notices"
to the extent that it includes a convenient and prominently visible
feature that (1) displays an appropriate copyright notice, and (2)
tells the user that there is no warranty for the work (except to the
extent that warranties are provided), that licensees may convey the
work under this License, and how to view a copy of this License.  If
the interface presents a list of user commands or options, such as a
menu, a prominent item in the list meets this criterion.

  1. Source Code.

  The "source code" for a work means the preferred form of the work
for making modifications to it.  "Object code" means any non-source
form of a work.

  A "Standard Interface" means an interface that either is an official
standard defined by a recognized standards body, or, in the case of
interfaces specified for a particular programming language, one that
is widely used among developers working in that language.

  The "System Libraries" of an executable work include anything, other
than the work as a whole, that (a) is included in the normal form of
packaging a Major Component, but which is not part of that Major
Component, and (b) serves only to enable use of the work with that
Major Component, or to implement a Standard Interface for which an
implementation is available to the public in source code form.  A
"Major Component", in this context, means a major essential component
(kernel, window system, and so on) of the specific operating system
(if any) on which the executable work runs, or a compiler used to
produce the work, or an object code interpreter used to run it.

  The "Corresponding Source" for a work in object code form means all
the source code needed to generate, install, and (for an executable
work) run the object code and to modify the work, including scripts to
control those activities.  However, it does not include the work's
System Libraries, or general-purpose tools or generally available free
programs which are used unmodified in performing those activities but
which are not part of the work.  For example, Corresponding Source
includes interface definition files associated with source files for
the work, and the source code for shared libraries and dynamically
linked subprograms that the work is specifically designed to require,
such as by intimate data communication or control flow between those
subprograms and other parts of the work.

  The Corresponding Source need not include anything that users
can regenerate automatically from other parts of the Corresponding
Source.

  The Corresponding Source for a work in source code form is that
same work.

  2. Basic Permissions.

  All rights granted under this License are granted for the term of
copyright on the Program, and are irrevocable provided the stated
conditions are met.  This License explicitly affirms your unlimited
permission to run the unmodified Program.  The output from running a
covered work is covered by this License only if the output, given its
content, constitutes a covered work.  This License acknowledges your
rights of fair use or other equivalent, as provided by copyright law.

  You may make, run and propagate covered works that you do not
convey, without conditions so long as your license otherwise remains
in force.  You may convey covered works to others for the sole purpose
of having them make modifications exclusively for you, or provide you
with facilities for running those works, provided that you comply with
the terms of this License in conveying all material for which you do
not control copyright.  Those thus making or running the covered works
for you must do so exclusively on your behalf, under your direction
and control, on terms that prohibit them from making any copies of
your copyrighted material outside their relationship with you.

  Conveying under any other circumstances is permitted solely under
the conditions stated below.  Sublicensing is not allowed; section 10
makes it unnecessary.

  3. Protecting Users' Legal Rights From Anti-Circumvention Law.

  No covered work shall be deemed part of an effective technological
measure under any applicable law fulfilling obligations under article
11 of the WIPO copyright treaty adopted on 20 December 1996, or
similar laws prohibiting or restricting circumvention of such
measures.

  When you convey a covered work, you waive any legal power to forbid
circumvention of technological measures to the extent such circumvention
is effected by exercising rights under this License with respect to
the covered work, and you disclaim any intention to limit operation or
modification of the work as a means of enforcing, against the work's
users, your or third parties' legal rights to forbid circumvention of
technological measures.

  4. Conveying Verbatim Copies.

  You may convey verbatim copies of the Program's source code as you
receive it, in any medium, provided that you conspicuously and
appropriately publish on each copy an appropriate copyright notice;
keep intact all notices stating that this License and any
non-permissive terms added in accord with section 7 apply to the code;
keep intact all notices of the absence of any warranty; and give all
recipients a copy of this License along with the Program.

  You may charge any price or no price for each copy that you convey,
and you may offer support or warranty protection for a fee.

  5. Conveying Modified Source Versions.

  You may convey a work based on the Program, or the modifications to
produce it from the Program, in the form of source code under the
terms of section 4, provided that you also meet all of these conditions:

    a) The work must carry prominent notices stating that you modified
    it, and giving a relevant date.

    b) The work must carry prominent notices stating that it is
    released under this License and any conditions added under section
    7.  This requirement modifies the requirement in section 4 to
    "keep intact all notices".

    c) You must license the entire work, as a whole, under this
    License to anyone who comes into possession of a copy.  This
    License will therefore apply, along with any applicable section 7
    additional terms, to the whole of the work, and all its parts,
    regardless of how they are packaged.  This License gives no
    permission to license the work in any other way, but it does not
    invalidate such permission if you have separately received it.

    d) If the work has interactive user interfaces, each must display
    Appropriate Legal Notices; however, if the Program has interactive
    interfaces that do not display Appropriate Legal Notices, your
    work need not make them do so.

  A compilation of a covered work with other separate and independent
works, which are not by their nature extensions of the covered work,
and which are not combined with it such as to form a larger program,
in or on a volume of a storage or distribution medium, is called an
"aggregate" if the compilation and its resulting copyright are not
used to limit the access or legal rights of the compilation's users
beyond what the individual works permit.  Inclusion of a covered work
in an aggregate does not cause this License to apply to the other
parts of the aggregate.

  6. Conveying Non-Source Forms.

  You may convey a covered work in object code form under the terms
of sections 4 and 5, provided that you also convey the
machine-readable Corresponding Source under the terms of this License,
in one of these ways:

    a) Convey the object code in, or embodied in, a physical product
    (including a physical distribution medium), accompanied by the
    Corresponding Source fixed on a durable physical medium
    customarily used for software interchange.

    b) Convey the object code in, or embodied in, a physical product
    (including a physical distribution medium), accompanied by a
    written offer, valid for at least three years and valid for as
    long as you offer spare parts or customer support for that product
    model, to give anyone who possesses the object code either (1) a
    copy of the Corresponding Source for all the software in the
    product that is covered by this License, on a durable physical
    medium customarily used for software interchange, for a price no
    more than your reasonable cost of physically performing this
    conveying of source, or (2) access to copy the
    Corresponding Source from a network server at no charge.

    c) Convey individual copies of the object code with a copy of the
    written offer to provide the Corresponding Source.  This
    alternative is allowed only occasionally and noncommercially, and
    only if you received the object code with such an offer, in accord
    with subsection 6b.

    d) Convey the object code by offering access from a designated
    place (gratis or for a charge), and offer equivalent access to the
    Corresponding Source in the same way through the same place at no
    further charge.  You need not require recipients to copy the
    Corresponding Source along with the object code.  If the place to
    copy the object code is a network server, the Corresponding Source
    may be on a different server (operated by you or a third party)
    that supports equivalent copying facilities, provided you maintain
    clear directions next to the object code saying where to find the
    Corresponding Source.  Regardless of what server hosts the
    Corresponding Source, you remain obligated to ensure that it is
    available for as long as needed to satisfy these requirements.

    e) Convey the object code using peer-to-peer transmission, provided
    you inform other peers where the object code and Corresponding
    Source of the work are being offered to the general public at no
    charge under subsection 6d.

  A separable portion of the object code, whose source code is excluded
from the Corresponding Source as a System Library, need not be
included in conveying the object code work.

  A "User Product" is either (1) a "consumer product", which means any
tangible personal property which is normally used for personal, family,
or household purposes, or (2) anything designed or sold for incorporation
into a dwelling.  In determining whether a product is a consumer product,
doubtful cases shall be resolved in favor of coverage.  For a particular
product received by a particular user, "normally used" refers to a
typical or common use of that class of product, regardless of the status
of the particular user or of the way in which the particular user
actually uses, or expects or is expected to use, the product.  A product
is a consumer product regardless of whether the product has substantial
commercial, industrial or non-consumer uses, unless such uses represent
the only significant mode of use of the product.

  "Installation Information" for a User Product means any methods,
procedures, authorization keys, or other information required to install
and execute modified versions of a covered work in that User Product from
a modified version of its Corresponding Source.  The information must
suffice to ensure that the continued functioning of the modified object
code is in no case prevented or interfered with solely because
modification has been made.

  If you convey an object code work under this section in, or with, or
specifically for use in, a User Product, and the conveying occurs as
part of a transaction in which the right of possession and use of the
User Product is transferred to the recipient in perpetuity or for a
fixed term (regardless of how the transaction is characterized), the
Corresponding Source conveyed under this section must be accompanied
by the Installation Information.  But this requirement does not apply
if neither you nor any third party retains the ability to install
modified object code on the User Product (for example, the work has
been installed in ROM).

  The requirement to provide Installation Information does not include a
requirement to continue to provide support service, warranty, or updates
for a work that has been modified or installed by the recipient, or for
the User Product in which it has been modified or installed.  Access to a
network may be denied when the modification itself materially and
adversely affects the operation of the network or violates the rules and
protocols for communication across the network.

  Corresponding Source conveyed, and Installation Information provided,
in accord with this section must be in a format that is publicly
documented (and with an implementation available to the public in
source code form), and must require no special password or key for
unpacking, reading or copying.

  7. Additional Terms.

  "Additional permissions" are terms that supplement the terms of this
License by making exceptions from one or more of its conditions.
Additional permissions that are applicable to the entire Program shall
be treated as though they were included in this License, to the extent
that they are valid under applicable law.  If additional permissions
apply only to part of the Program, that part may be used separately
under those permissions, but the entire Program remains governed by
this License without regard to the additional permissions.

  When you convey a copy of a covered work, you may at your option
remove any additional permissions from that copy, or from any part of
it.  (Additional permissions may be written to require their own
removal in certain cases when you modify the work.)  You may place
additional permissions on material, added by you to a covered work,
for which you have or can give appropriate copyright permission.

  Notwithstanding any other provision of this License, for material you
add to a covered work, you may (if authorized by the copyright holders of
that material) supplement the terms of this License with terms:

    a) Disclaiming warranty or limiting liability differently from the
    terms of sections 15 and 16 of this License; or

    b) Requiring preservation of specified reasonable legal notices or
    author attributions in that material or in the Appropriate Legal
    Notices displayed by works containing it; or

    c) Prohibiting misrepresentation of the origin of that material, or
    requiring that modified versions of such material be marked in
    reasonable ways as different from the original version; or

    d) Limiting the use for publicity purposes of names of licensors or
    authors of the material; or

    e) Declining to grant rights under trademark law for use of some
    trade names, trademarks, or service marks; or

    f) Requiring indemnification of licensors and authors of that
    material by anyone who conveys the material (or modified versions of
    it) with contractual assumptions of liability to the recipient, for
    any liability that these contractual assumptions directly impose on
    those licensors and authors.

  All other non-permissive additional terms are considered "further
restrictions" within the meaning of section 10.  If the Program as you
received it, or any part of it, contains a notice stating that it is
governed by this License along with a term that is a further
restriction, you may remove that term.  If a license document contains
a further restriction but permits relicensing or conveying under this
License, you may add to a covered work material governed by the terms
of that license document, provided that the further restriction does
not survive such relicensing or conveying.

  If you add terms to a covered work in accord with this section, you
must place, in the relevant source files, a statement of the
additional terms that apply to those files, or a notice indicating
where to find the applicable terms.

  Additional terms, permissive or non-permissive, may be stated in the
form of a separately written license, or stated as exceptions;
the above requirements apply either way.

  8. Termination.

  You may not propagate or modify a covered work except as expressly
provided under this License.  Any attempt otherwise to propagate or
modify it is void, and will automatically terminate your rights under
this License (including any patent licenses granted under the third
paragraph of section 11).

  However, if you cease all violation of this License, then your
license from a particular copyright holder is reinstated (a)
provisionally, unless and until the copyright holder explicitly and
finally terminates your license, and (b) permanently, if the copyright
holder fails to notify you of the violation by some reasonable means
prior to 60 days after the cessation.

  Moreover, your license from a particular copyright holder is
reinstated permanently if the copyright holder notifies you of the
violation by some reasonable means, this is the first time you have
received notice of violation of this License (for any work) from that
copyright holder, and you cure the violation prior to 30 days after
your receipt of the notice.

  Termination of your rights under this section does not terminate the
licenses of parties who have received copies or rights from you under
this License.  If your rights have been terminated and not permanently
reinstated, you do not qualify to receive new licenses for the same
material under section 10.

  9. Acceptance Not Required for Having Copies.

  You are not required to accept this License in order to receive or
run a copy of the Program.  Ancillary propagation of a covered work
occurring solely as a consequence of using peer-to-peer transmission
to receive a copy likewise does not require acceptance.  However,
nothing other than this License grants you permission to propagate or
modify any covered work.  These actions infringe copyright if you do
not accept this License.  Therefore, by modifying or propagating a
covered work, you indicate your acceptance of this License to do so.

  10. Automatic Licensing of Downstream Recipients.

  Each time you convey a covered work, the recipient automatically
receives a license from the original licensors, to run, modify and
propagate that work, subject to this License.  You are not responsible
for enforcing compliance by third parties with this License.

  An "entity transaction" is a transaction transferring control of an
organization, or substantially all assets of one, or subdividing an
organization, or merging organizations.  If propagation of a covered
work results from an entity transaction, each party to that
transaction who receives a copy of the work also receives whatever
licenses to the work the party's predecessor in interest had or could
give under the previous paragraph, plus a right to possession of the
Corresponding Source of the work from the predecessor in interest, if
the predecessor has it or can get it with reasonable efforts.

  You may not impose any further restrictions on the exercise of the
rights granted or affirmed under this License.  For example, you may
not impose a license fee, royalty, or other charge for exercise of
rights granted under this License, and you may not initiate litigation
(including a cross-claim or counterclaim in a lawsuit) alleging that
any patent claim is infringed by making, using, selling, offering for
sale, or importing the Program or any portion of it.

  11. Patents.

  A "contributor" is a copyright holder who authorizes use under this
License of the Program or a work on which the Program is based.  The
work thus licensed is called the contributor's "contributor version".

  A contributor's "essential patent claims" are all patent claims
owned or controlled by the contributor, whether already acquired or
hereafter acquired, that would be infringed by some manner, permitted
by this License, of making, using, or selling its contributor version,
but do not include claims that would be infringed only as a
consequence of further modification of the contributor version.  For
purposes of this definition, "control" includes the right to grant
patent sublicenses in a manner consistent with the requirements of
this License.

  Each contributor grants you a non-exclusive, worldwide, royalty-free
patent license under the contributor's essential patent claims, to
make, use, sell, offer for sale, import and otherwise run, modify and
propagate the contents of its contributor version.

  In the following three paragraphs, a "patent license" is any express
agreement or commitment, however denominated, not to enforce a patent
(such as an express permission to practice a patent or covenant not to
sue for patent infringement).  To "grant" such a patent license to a
party means to make such an agreement or commitment not to enforce a
patent against the party.

  If you convey a covered work, knowingly relying on a patent license,
and the Corresponding Source of the work is not available for anyone
to copy, free of charge and under the terms of this License, through a
publicly available network server or other readily accessible means,
then you must either (1) cause the Corresponding Source to be so
available, or (2) arrange to deprive yourself of the benefit of the
patent license for this particular work, or (3) arrange, in a manner
consistent with the requirements of this License, to extend the patent
license to downstream recipients.  "Knowingly relying" means you have
actual knowledge that, but for the patent license, your conveying the
covered work in a country, or your recipient's use of the covered work
in a country, would infringe one or more identifiable patents in that
country that you have reason to believe are valid.

  If, pursuant to or in connection with a single transaction or
arrangement, you convey, or propagate by procuring conveyance of, a
covered work, and grant a patent license to some of the parties
receiving the covered work authorizing them to use, propagate, modify
or convey a specific copy of the covered work, then the patent license
you grant is automatically extended to all recipients of the covered
work and works based on it.

  A patent license is "discriminatory" if it does not include within
the scope of its coverage, prohibits the exercise of, or is
conditioned on the non-exercise of one or more of the rights that are
specifically granted under this License.  You may not convey a covered
work if you are a party to an arrangement with a third party that is
in the business of distributing software, under which you make payment
to the third party based on the extent of your activity of conveying
the work, and under which the third party grants, to any of the
parties who would receive the covered work from you, a discriminatory
patent license (a) in connection with copies of the covered work
conveyed by you (or copies made from those copies), or (b) primarily
for and in connection with specific products or compilations that
contain the covered work, unless you entered into that arrangement,
or that patent license was granted, prior to 28 March 2007.

  Nothing in this License shall be construed as excluding or limiting
any implied license or other defenses to infringement that may
otherwise be available to you under applicable patent law.

  12. No Surrender of Others' Freedom.

  If conditions are imposed on you (whether by court order, agreement or
otherwise) that contradict the conditions of this License, they do not
excuse you from the conditions of this License.  If you cannot convey a
covered work so as to satisfy simultaneously your obligations under this
License and any other pertinent obligations, then as a consequence you may
not convey it at all.  For example, if you agree to terms that obligate you
to collect a royalty for further conveying from those to whom you convey
the Program, the only way you could satisfy both those terms and this
License would be to refrain entirely from conveying the Program.

  13. Use with the GNU Affero General Public License.

  Notwithstanding any other provision of this License, you have
permission to link or combine any covered work with a work licensed
under version 3 of the GNU Affero General Public License into a single
combined work, and to convey the resulting work.  The terms of this
License will continue to apply to the part which is the covered work,
but the special requirements of the GNU Affero General Public License,
section 13, concerning interaction through a network will apply to the
combination as such.

  14. Revised Versions of this License.

  The Free Software Foundation may publish revised and/or new versions of
the GNU General Public License from time to time.  Such new versions will
be similar in spirit to the present version, but may differ in detail to
address new problems or concerns.

  Each version is given a distinguishing version number.  If the
Program specifies that a certain numbered version of the GNU General
Public License "or any later version" applies to it, you have the
option of following the terms and conditions either of that numbered
version or of any later version published by the Free Software
Foundation.  If the Program does not specify a version number of the
GNU General Public License, you may choose any version ever published
by the Free Software Foundation.

  If the Program specifies that a proxy can decide which future
versions of the GNU General Public License can be used, that proxy's
public statement of acceptance of a version permanently authorizes you
to choose that version for the Program.

  Later license versions may give you additional or different
permissions.  However, no additional obligations are imposed on any
author or copyright holder as a result of your choosing to follow a
later version.

  15. Disclaimer of Warranty.

  THERE IS NO WARRANTY FOR THE PROGRAM, TO THE EXTENT PERMITTED BY
APPLICABLE LAW.  EXCEPT WHEN OTHERWISE STATED IN WRITING THE COPYRIGHT
HOLDERS AND/OR OTHER PARTIES PROVIDE THE PROGRAM "AS IS" WITHOUT WARRANTY
OF ANY KIND, EITHER EXPRESSED OR IMPLIED, INCLUDING, BUT NOT LIMITED TO,
THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
PURPOSE.  THE ENTIRE RISK AS TO THE QUALITY AND PERFORMANCE OF THE PROGRAM
IS WITH YOU.  SHOULD THE PROGRAM PROVE DEFECTIVE, YOU ASSUME THE COST OF
ALL NECESSARY SERVICING, REPAIR OR CORRECTION.

  16. Limitation of Liability.

  IN NO EVENT UNLESS REQUIRED BY APPLICABLE LAW OR AGREED TO IN WRITING
WILL ANY COPYRIGHT HOLDER, OR ANY OTHER PARTY WHO MODIFIES AND/OR CONVEYS
THE PROGRAM AS PERMITTED ABOVE, BE LIABLE TO YOU FOR DAMAGES, INCLUDING ANY
GENERAL, SPECIAL, INCIDENTAL OR CONSEQUENTIAL DAMAGES ARISING OUT OF THE
USE OR INABILITY TO USE THE PROGRAM (INCLUDING BUT NOT LIMITED TO LOSS OF
DATA OR DATA BEING RENDERED INACCURATE OR LOSSES SUSTAINED BY YOU OR THIRD
PARTIES OR A FAILURE OF THE PROGRAM TO OPERATE WITH ANY OTHER PROGRAMS),
EVEN IF SUCH HOLDER OR OTHER PARTY HAS BEEN ADVISED OF THE POSSIBILITY OF
SUCH DAMAGES.

  17. Interpretation of Sections 15 and 16.

  If the disclaimer of warranty and limitation of liability provided
above cannot be given local legal effect according to their terms,
reviewing courts shall apply local law that most closely approximates
an absolute waiver of all civil liability in connection with the
Program, unless a warranty or assumption of liability accompanies a
copy of the Program in return for a fee.

                     END OF TERMS AND CONDITIONS

            How to Apply These Terms to Your New Programs

  If you develop a new program, and you want it to be of the greatest
possible use to the public, the best way to achieve this is to make it
free software which everyone can redistribute and change under these terms.

  To do so, attach the following notices to the program.  It is safest
to attach them to the start of each source file to most effectively
state the exclusion of warranty; and each file should have at least
the "copyright" line and a pointer to where the full notice is found.

    <one line to give the program's name and a brief idea of what it does.>
    Copyright (C) <year>  <name of author>

    This program is free software: you can redistribute it and/or modify
    it under the terms of the GNU General Public License as published by
    the Free Software Foundation, either version 3 of the License, or
    (at your option) any later version.

    This program is distributed in the hope that it will be useful,
    but WITHOUT ANY WARRANTY; without even the implied warranty of
    MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
    GNU General Public License for more details.

    You should have received a copy of the GNU General Public License
    along with this program.  If not, see <https://www.gnu.org/licenses/>.

Also add information on how to contact you by electronic and paper mail.

  If the program does terminal interaction, make it output a short
notice like this when it starts in an interactive mode:

    <program>  Copyright (C) <year>  <name of author>
    This program comes with ABSOLUTELY NO WARRANTY; for details type `show w'.
    This is free software, and you are welcome to redistribute it
    under certain conditions; type `show c' for details.

The hypothetical commands `show w' and `show c' should show the appropriate
parts of the General Public License.  Of course, your program's commands
might be different; for a GUI interface, you would use an "about box".

  You should also get your employer (if you work as a programmer) or school,
if any, to sign a "copyright disclaimer" for the program, if necessary.
For more information on this, and how to apply and follow the GNU GPL, see
<https://www.gnu.org/licenses/>.

  The GNU General Public License does not permit incorporating your program
into proprietary programs.  If your program is a subroutine library, you
may consider it more useful to permit linking proprietary applications with
the library.  If this is what you want to do, use the GNU Lesser General
Public License instead of this License.  But first, please read
<https://www.gnu.org/licenses/why-not-lgpl.html>.
"""

    /// MIT 许可证全文（BigInt 随附的许可文本）。
    private static let mitLicenseText = """
Copyright (c) 2016-2017 Károly Lőrentey

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
"""

    // MARK: 支持作者

    private static let douyinProfileURL = URL(string: "https://v.douyin.com/Kccc9R8uwJ4/")!

    private static let alipaySupportCode = "https://qr.alipay.com/2m619894vtloxv4oje3fn4d"

    private func supportAuthorPage() -> SettingsPageController {
        page(CWL("支持作者")) { [unowned self] in
            [self.supportAuthorSection()]
        }
    }

    /// 关于页下面的「支持作者」：支付宝收款码，点一下直接跳付款页。
    private func supportAuthorSection() -> SettingsSection {
        let cards = UIStackView(arrangedSubviews: [supportCard()])
        cards.axis = .vertical
        cards.spacing = 12
        cards.isLayoutMarginsRelativeArrangement = true
        cards.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 14, leading: 40, bottom: 14, trailing: 40)
        return SettingsSection(CWL("支持作者"), footer: CWL("点按收款码即可直接打开支付宝付款页，收款方「果度通讯」。感谢支持！"), [.view(cards)])
    }

    private func supportCard() -> UIView {
        let card = UIView()
        card.backgroundColor = .secondarySystemGroupedBackground
        card.layer.cornerRadius = 18
        card.layer.cornerCurve = .continuous
        let accent: UIColor = .systemBlue
        let title = UILabel()
        title.text = CWL("支付宝")
        title.font = .preferredFont(forTextStyle: .headline)
        title.adjustsFontForContentSizeCategory = true
        title.textAlignment = .center
        title.numberOfLines = 0
        let image = UIImageView(image: UIImage(named: "AlipaySupportQR"))
        image.contentMode = .scaleAspectFit
        image.backgroundColor = .white
        image.layer.cornerRadius = 12
        image.layer.cornerCurve = .continuous
        image.clipsToBounds = true
        image.translatesAutoresizingMaskIntoConstraints = false
        image.heightAnchor.constraint(equalTo: image.widthAnchor).isActive = true
        image.isUserInteractionEnabled = true
        image.tag = 0
        image.isAccessibilityElement = true
        image.accessibilityTraits.insert(.button)
        image.accessibilityLabel = CWL("支付宝收款码")
        image.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tappedSupportCode(_:))))
        let hint = UILabel()
        hint.text = CWL("点按直接打开支付宝付款")
        hint.font = .preferredFont(forTextStyle: .caption1)
        hint.adjustsFontForContentSizeCategory = true
        hint.textColor = .secondaryLabel
        hint.textAlignment = .center
        hint.numberOfLines = 0
        let stack = UIStackView(arrangedSubviews: [title, image, hint])
        stack.axis = .vertical
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -14)
        ])
        _ = accent
        return card
    }

    @objc private func tappedSupportCode(_ gesture: UITapGestureRecognizer) {
        openAlipaySupport()
    }

    /// 支付宝商户收款码用 alipayqr 深链，直接进付款页；没装支付宝就退回提示。
    private func openAlipaySupport() {
        let encoded = Self.alipaySupportCode.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? Self.alipaySupportCode
        let schemes = ["alipayqr://platformapi/startapp?saId=10000007&qrcode=\(encoded)", "alipay://"]
        let target = schemes.compactMap { URL(string: $0) }.first { UIApplication.shared.canOpenURL($0) }
        guard let target else {
            UIPasteboard.general.string = Self.alipaySupportCode
            alert(CWL("没有找到支付宝"), CWL("收款码链接已复制，可粘贴到支付宝扫一扫里打开。"))
            return
        }
        UIApplication.shared.open(target) { [weak self] opened in
            guard !opened else { return }
            DispatchQueue.main.async {
                UIPasteboard.general.string = Self.alipaySupportCode
                self?.alert(CWL("未能打开支付宝"), CWL("收款码链接已复制，可在支付宝里粘贴打开，或让另一台手机扫这张码。"))
            }
        }
    }

    private func aboutIdentityCard() -> UIView {
        let info = Bundle.main.infoDictionary ?? [:]
        let primaryIcon = (info["CFBundleIcons"] as? [String: Any])?["CFBundlePrimaryIcon"] as? [String: Any]
        let iconName = (primaryIcon?["CFBundleIconFiles"] as? [String])?.first
        let image = iconName.flatMap { UIImage(named: $0) } ?? Self.carButtonIcon.flatMap { UIImage(data: $0) }
        let icon = UIImageView(image: image)
        icon.contentMode = .scaleAspectFit
        icon.layer.cornerRadius = 17
        icon.layer.cornerCurve = .continuous
        icon.clipsToBounds = true
        icon.isAccessibilityElement = false
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 76),
            icon.heightAnchor.constraint(equalTo: icon.widthAnchor)
        ])
        let name = UILabel()
        name.text = "熊猫车机互联"
        name.font = .preferredFont(forTextStyle: .title2)
        name.adjustsFontForContentSizeCategory = true
        name.accessibilityTraits.insert(.header)
        let version = UILabel()
        version.text = CWL("版本 {1}（{2}）", [String(describing: info["CFBundleShortVersionString"] as? String ?? "-"), String(describing: info["CFBundleVersion"] as? String ?? "-")])
        version.font = .preferredFont(forTextStyle: .subheadline)
        version.textColor = .secondaryLabel
        version.adjustsFontForContentSizeCategory = true
        let introduction = UILabel()
        introduction.text = CWL("在 iPhone 上启动 CarPlay，通过浏览器或兼容的 CarLife 车机查看和操控。")
        introduction.font = .preferredFont(forTextStyle: .subheadline)
        introduction.textColor = .secondaryLabel
        introduction.adjustsFontForContentSizeCategory = true
        introduction.textAlignment = .center
        introduction.numberOfLines = 0

        let card = UIStackView(arrangedSubviews: [icon, name, version, introduction])
        card.axis = .vertical
        card.alignment = .center
        card.spacing = 4
        card.setCustomSpacing(12, after: icon)
        card.setCustomSpacing(12, after: version)
        card.isLayoutMarginsRelativeArrangement = true
        card.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 16, leading: 8, bottom: 16, trailing: 8)
        return card
    }

}

extension ReceiverViewController: UIDocumentPickerDelegate {
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first, !running else { return }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 512 * 1024,
              let data = try? Data(contentsOf: url) else { alert(CWL("无法导入"), CWL("请选择不超过 512 KB 的 P12 证书。")); return }
        let prompt = UIAlertController(title: CWL("证书密码"), message: CWL("密码与证书仅保存在本机 Keychain。"), preferredStyle: .alert)
        prompt.addTextField { $0.isSecureTextEntry = true; $0.placeholder = CWL("P12 密码，可为空") }
        prompt.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        prompt.addAction(UIAlertAction(title: CWL("导入"), style: .default) { [weak self, weak prompt] _ in
            do {
                try HTTPSConfiguration.importCertificate(data, password: prompt?.textFields?.first?.text ?? "")
                self?.httpsStatus.text = CWL("证书通过本机域名、有效期和信任校验，重新启动 CarPlay 后生效。")
                self?.reloadVisibleSettings()
            } catch { self?.httpsStatus.text = error.localizedDescription }
        })
        let presentPrompt = { [weak self] in
            guard let self else { return }
            (self.settingsNavigation ?? self).present(prompt, animated: true)
        }
        if controller.presentingViewController != nil {
            controller.dismiss(animated: true, completion: presentPrompt)
        } else {
            DispatchQueue.main.async(execute: presentPrompt)
        }
    }
}

extension ReceiverViewController: UIAdaptivePresentationControllerDelegate {
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        if presentationController.presentedViewController === updateSheet {
            if updateSheetAutomatic { AppUpdatePolicy().snooze() }
            updateSheetAutomatic = false
        } else {
            settingsDismissed()
        }
    }
}

extension ReceiverViewController: PHPickerViewControllerDelegate {
    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        guard let provider = results.first?.itemProvider else {
            picker.dismiss(animated: true)
            return
        }
        let identifier = provider.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .image) == true }
            ?? UTType.image.identifier
        picker.dismiss(animated: true) { [weak self] in
            self?.importVehicleIcon(from: provider, typeIdentifier: identifier)
        }
    }

    private func importVehicleIcon(from provider: NSItemProvider, typeIdentifier: String) {
        importingVehicleIcon = true
        reloadVisibleSettings()
        provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { [weak self] url, _ in
            let png = url.flatMap(Self.vehicleIconPNG(at:))
            DispatchQueue.main.async {
                guard let self else { return }
                self.importingVehicleIcon = false
                defer { self.reloadVisibleSettings() }
                guard let png else {
                    self.alert(CWL("无法读取图片"), CWL("请选择另一张照片再试。"))
                    return
                }
                UserDefaults.standard.set(png, forKey: Self.customVehicleIconKey)
            }
        }
    }
}
