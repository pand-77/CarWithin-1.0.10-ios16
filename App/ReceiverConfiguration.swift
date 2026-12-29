import Foundation
import Darwin
import Security
import UIKit
import CryptoKit

struct ReceiverConfiguration {
    var name = "熊猫"
    static let discoveryType = "_tds-carkit._tcp."
    var address: String
    var ssid: String
    var password: String
    var port: UInt16 = 7000
    var width = 1280
    var height = 720
    var maxFPS = 60
    var videoCodec: VideoCodec = .h264
    var wifiChannel: UInt8 = 36
    var audioEnabled = true
    var browserAudio = false
    var airPlayStreamID: UUID?
    var rightHandDrive = false
    var videoOutputPort: UInt16?
    /// HTTPS (WebCodecs) port; nil disables it. Defaults to the HTTP port + 1.
    var secureVideoOutputPort: UInt16?
    let deviceID: String
    /// Experimental CarLife output to a head unit; needs H.264 at or below 1920×1080.
    var carLifeEnabled = false
    /// Head unit IPv4 for CarLife discovery; nil sweeps the local network.
    /// 熊猫车机（panda-driver）：直连车机热点网络里的控制端口。
    var pandaEnabled = false
    var pandaAddress: String?
    var pandaPorts: [UInt16] = []
    /// 熊猫仪表（MotoPlay / PXC）：手机监听 10920/10921/10922，向仪表 10930 探测。
    /// 留空表示自动取本机所在网段的网关（仪表热点一般是 .1）。
    var cfmotoAddress: String?
    var cfmotoProfile: CfmotoProfile?
    var tailingPhoneInfo: TailingPhoneInfo?

    /// "7000 8000" → [7000, 8000]; empty stays empty so the output falls back to its candidates.
    static func pandaPortList(_ text: String?) -> [UInt16] {
        let values = (text ?? "").split(whereSeparator: { !$0.isNumber }).compactMap { UInt16($0) }
        return Array(values.prefix(3))
    }
    /// Physical width declared to the iPhone; larger values fit more (smaller) icons per page.
    var widthPhysicalMM = CarPlayInfo.defaultWidthPhysicalMM
    var browserPerformance: BrowserPerformance = .auto
    var showTouches = false
    /// Square PNG (≤ 192 px) for the car button on the CarPlay home screen; nil hides it.
    var oemIconPNG: Data?
    var oemIconLabel = "guodutongxun"

    /// Choices for "CarPlay 图标大小", as declared screen widths (OpenXPlay offers the same four).
    /// 熊猫车机是 1024×500 的面板：毫米写小 → 手机算出的 dpi 高 → 车机上图标/文字整体变大。
    static let iconSizes: [(title: String, widthMM: Int)] = [(CWL("较大"), 150), (CWL("默认"), 200), (CWL("较小"), 250)]

    /// CarPlay day/night appearance. Raw values are persisted.
    enum Appearance: Int, CaseIterable {
        case system = 0, light = 1, dark = 2
        var title: String { [CWL("跟随系统"), CWL("白天"), CWL("夜间")][rawValue] }
    }

    struct Resolution { let label: String; let width: Int; let height: Int }
    /// Offered display sizes, landscape. Index order matches the settings control.
    static let resolutions = [
        Resolution(label: "480P", width: 800, height: 480),
        Resolution(label: "720P", width: 1280, height: 720),
        Resolution(label: "1080P", width: 1920, height: 1080),
        Resolution(label: "2K", width: 2560, height: 1440),
        Resolution(label: "4K", width: 3840, height: 2160)
    ]
    static let defaultResolutionIndex = 1

    struct AspectRatio {
        let width: Int
        let height: Int
        var title: String { "\(width):\(height)" }
    }
    static let aspectRatios = [
        AspectRatio(width: 16, height: 9), .init(width: 16, height: 10),
        .init(width: 4, height: 3), .init(width: 3, height: 2), .init(width: 1, height: 1),
        .init(width: 21, height: 9), .init(width: 32, height: 9),
        .init(width: 3, height: 1), .init(width: 4, height: 1),
        .init(width: 3, height: 4), .init(width: 9, height: 16), .init(width: 9, height: 19),
        .init(width: 9, height: 20), .init(width: 1, height: 3), .init(width: 1, height: 4)
    ]

    /// Treat the resolution tier as a pixel budget. Align both edges for video encoding.
    static func fixedDisplaySize(area: Int, ratio: AspectRatio, maxWidth: Int, maxHeight: Int) -> (Int, Int) {
        let aspect = min(max(Double(ratio.width) / Double(ratio.height), 320 / Double(maxHeight)),
                         Double(maxWidth) / 320)
        let height = max(320, 320 / aspect, min(Double(maxHeight), Double(maxWidth) / aspect,
                                               (Double(area) / aspect).squareRoot()))
        return (min(maxWidth, max(320, Int(height * aspect / 2) * 2)),
                min(maxHeight, max(320, Int(height / 2) * 2)))
    }

    static func wifiIPv4Address() -> String? {
        localIPv4Addresses(interface: "en0").first
    }

    static func localIPv4Addresses(interface: String? = nil) -> [String] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        var result: [String] = []
        var current = first
        while let entry = current {
            defer { current = entry.pointee.ifa_next }
            let name = String(cString: entry.pointee.ifa_name)
            guard interface == nil || interface == name,
                  let address = entry.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  entry.pointee.ifa_flags & UInt32(IFF_UP) != 0,
                  entry.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let value = String(cString: host)
                if interface != nil && (value.hasPrefix("169.254.") || value.hasPrefix("0.")) { continue }
                if name == "en0" { result.insert(value, at: 0) }
                else { result.append(value) }
            }
        }
        return result
    }

    // 配件身份（iAP2 deviceID）：iOS 的 CarPlay 配对按这个 MAC 记。
    // 只放 UserDefaults 会随 App 容器（换 bundle id / 重装）一起丢，所以存钥匙串。
    private static let deviceIDService = "CarWithinPanda.receiverDeviceID"
    private static let deviceIDAccount = "receiverDeviceID"

    private static func keychainDeviceID() -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                     kSecAttrService as String: deviceIDService,
                                     kSecAttrAccount as String: deviceIDAccount,
                                     kSecReturnData as String: true,
                                     kSecMatchLimit as String: kSecMatchLimitOne]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, let value = String(data: data, encoding: .utf8), !value.isEmpty else { return nil }
        return value
    }

    /// 设备 ID 要经得起「掉签 → 换另一张证书重签」：
    /// 1) 钥匙串条目挂在签名 Team 的 access group 上，换证书后旧条目就读不到了；
    /// 2) 重装/换签时 App 容器可能被清掉，UserDefaults 也跟着没；
    /// 所以再冗余存一份到 Application Support 的文件里，三处互为备份。
    private static var deviceIDFileURL: URL? {
        guard let directory = FileManager.default.urls(for: .applicationSupportDirectory,
                                                       in: .userDomainMask).first else { return nil }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("panda-device-id.txt")
    }

    private static func fileDeviceID() -> String? {
        guard let url = deviceIDFileURL,
              let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func storeDeviceID(_ value: String) {
        UserDefaults.standard.set(value, forKey: "receiverDeviceID")
        if let url = deviceIDFileURL {
            try? Data(value.utf8).write(to: url, options: .atomic)
        }
        let data = Data(value.utf8)
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: deviceIDService,
                                   kSecAttrAccount as String: deviceIDAccount]
        SecItemDelete(base as CFDictionary)
        var item = base
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(item as CFDictionary, nil)
    }

    static func persistentDeviceID() -> String {
        if let existing = keychainDeviceID()
            ?? UserDefaults.standard.string(forKey: "receiverDeviceID")
            ?? fileDeviceID() {
            // 只要有一处还活着就认它，并回填另外两处：换证书后钥匙串读不到也能当场自愈。
            if keychainDeviceID() != existing
                || UserDefaults.standard.string(forKey: "receiverDeviceID") != existing
                || fileDeviceID() != existing {
                storeDeviceID(existing)
            }
            return existing
        }
        // 三处都丢了（掉签后被卸载重装）：绝不能再随机生成，否则设备 ID 一换，
        // 已经发出去的 PD- 授权码全部验签失败。改用 identifierForVendor 派生：
        // 它按 bundle id 前缀（com.guodutongxun）归属，换证书重签、覆盖安装都不变，
        // 只有同一厂商的所有 App 都被删干净时才会重置。
        let value = derivedDeviceID()
        storeDeviceID(value)
        return value
    }

    /// 掉签换证书后用个人证书重签，安装工具往往会先卸载再装：该厂商下唯一的 App 被删掉，
    /// IDFV 会重置，派生出来的 ID 就变了。这种情况只能把原 ID 手工写回去。
    /// 输入形如 1A:2B:3C:4D:5E:6F（12 位十六进制、冒号分隔），成功返回 true。
    @discardableResult
    static func restoreDeviceID(_ raw: String) -> Bool {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "：", with: ":")
            .replacingOccurrences(of: " ", with: "")
        let parts = cleaned.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 6,
              parts.allSatisfy({ $0.count == 2 && $0.allSatisfy { $0.isHexDigit } }) else { return false }
        let value = parts.map { $0.uppercased() }.joined(separator: ":")
        storeDeviceID(value)
        return true
    }

    private static func derivedDeviceID() -> String {
        let vendor = UIDevice.current.identifierForVendor?.uuidString ?? "no-vendor-identifier"
        let digest = SHA256.hash(data: Data(("panda-device-" + vendor).utf8))
        var bytes = Array(digest.prefix(6))
        bytes[0] = (bytes[0] | 2) & 0xfe
        return bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    func validate(requiresLocalAddress: Bool = true, requiresWiFiCredentials: Bool = true) throws {
        var parsed = in_addr()
        guard inet_pton(AF_INET, address, &parsed) == 1 else {
            throw ConfigurationError(CWL("请选择有效的 IPv4 地址。"))
        }
        if requiresLocalAddress && !Self.localIPv4Addresses().contains(address) {
            throw ConfigurationError(CWL("请选择属于本机当前网络连接的 IP 地址。"))
        }
        // Fixed presets or a size that follows the head unit: even, within 320…3840 per side and
        // at most 4K in area; the requested CarPlay frame rate is 30–60 in steps of 5.
        guard (320...3840).contains(width), (320...3840).contains(height), width % 2 == 0, height % 2 == 0,
              width * height <= 3840 * 2160,
              (30...60).contains(maxFPS), maxFPS % 5 == 0, (100...400).contains(widthPhysicalMM) else {
            throw ConfigurationError(CWL("请选择受支持的分辨率和帧率。"))
        }
        if let cfmotoAddress, !cfmotoAddress.isEmpty {
            var target = in_addr()
            guard inet_pton(AF_INET, cfmotoAddress, &target) == 1, cfmotoAddress != address,
                  !cfmotoAddress.hasPrefix("127."), !cfmotoAddress.hasPrefix("0."),
                  !cfmotoAddress.hasPrefix("169.254."), UInt32(bigEndian: target.s_addr) < 0xe0000000,
                  !cfmotoAddress.hasSuffix(".0"), !cfmotoAddress.hasSuffix(".255") else {
                throw ConfigurationError("请输入熊猫仪表真实的 IPv4 地址（不能用网段地址 .0 或广播地址 .255），留空则自动取网关 .1。")
            }
        }
        guard requiresWiFiCredentials else { return }
        guard !ssid.isEmpty, ssid.utf8.count <= 32 else {
            throw ConfigurationError(ssid.isEmpty ? CWL("启动前请输入 Wi-Fi 名称。") : CWL("Wi-Fi 名称不能超过 32 个 UTF-8 字节。"))
        }
        guard password.isEmpty || (8...63).contains(password.utf8.count) else {
            throw ConfigurationError(CWL("请输入 8–63 字节的 Wi-Fi 密码，开放网络则留空。"))
        }
    }
}

struct ConfigurationError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
