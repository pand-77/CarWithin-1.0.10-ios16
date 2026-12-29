import Foundation

struct WiFiPreset: Codable, Equatable {
    let ssid: String
    var channel: UInt8
    var isOpen: Bool
}

enum WiFiPresetStore {
    private static let presetsKey = "wifiPresets.v1"
    private static let selectedKey = "selectedWiFiPreset"

    static func presets() -> [WiFiPreset] {
        var values: [WiFiPreset] = []
        if let data = UserDefaults.standard.data(forKey: presetsKey),
           let decoded = try? JSONDecoder().decode([WiFiPreset].self, from: data) {
            values = decoded
        }
        if UserDefaults.standard.data(forKey: presetsKey) == nil, let legacy = UserDefaults.standard.string(forKey: "wifiSSID"), !legacy.isEmpty {
            let channel = UInt8(UserDefaults.standard.object(forKey: "wifiChannel") as? Int ?? 36)
            values = [WiFiPreset(ssid: legacy, channel: channel, isOpen: false)]
            persist(values)
            UserDefaults.standard.set(legacy, forKey: selectedKey)
        }
        return values.sorted { $0.ssid.localizedStandardCompare($1.ssid) == .orderedAscending }
    }

    static func selected() -> WiFiPreset? {
        let values = presets()
        guard !values.isEmpty else { return nil }
        let selected = UserDefaults.standard.string(forKey: selectedKey)
        return values.first { $0.ssid == selected } ?? values.first
    }

    static func upsert(ssid: String, channel: UInt8, isOpen: Bool) {
        var values = presets()
        if let index = values.firstIndex(where: { $0.ssid == ssid }) {
            values[index].channel = channel; values[index].isOpen = isOpen
        } else {
            values.append(WiFiPreset(ssid: ssid, channel: channel, isOpen: isOpen))
        }
        persist(values)
        UserDefaults.standard.set(ssid, forKey: "wifiSSID")
        UserDefaults.standard.set(Int(channel), forKey: "wifiChannel")
        UserDefaults.standard.set(ssid, forKey: selectedKey)
    }

    static func select(_ ssid: String) {
        guard presets().contains(where: { $0.ssid == ssid }) else { return }
        UserDefaults.standard.set(ssid, forKey: selectedKey)
    }

    static func remove(_ ssid: String) {
        let values = presets().filter { $0.ssid != ssid }
        persist(values)
        if UserDefaults.standard.string(forKey: "wifiSSID") == ssid {
            UserDefaults.standard.removeObject(forKey: "wifiSSID")
            UserDefaults.standard.removeObject(forKey: "wifiChannel")
        }
        if UserDefaults.standard.string(forKey: selectedKey) == ssid {
            UserDefaults.standard.set(values.first?.ssid, forKey: selectedKey)
        }
    }

    private static func persist(_ values: [WiFiPreset]) {
        if let data = try? JSONEncoder().encode(values) {
            UserDefaults.standard.set(data, forKey: presetsKey)
        }
    }

    // MARK: 网段 → 网络名

    /// 签名拿不到 Wi-Fi 名称时（没有「访问 Wi-Fi 信息」权限），靠当前网段反推是哪辆车：
    /// 每次真正连上某个网络，就把「网段 → SSID」记下来，下次在同一网段就能认出它。
    private static let subnetKey = "wifiSubnetMap.v1"

    static func currentSubnet() -> String? {
        let addresses = ReceiverConfiguration.localIPv4Addresses()
        let usable = addresses.first { !$0.hasPrefix("127.") && !$0.hasPrefix("172.20.10.") } ?? addresses.first
        guard let ip = usable else { return nil }
        let parts = ip.split(separator: ".")
        guard parts.count == 4 else { return nil }
        return parts.prefix(3).joined(separator: ".")
    }

    static func noteSubnet(for ssid: String) {
        guard !ssid.isEmpty, let subnet = currentSubnet() else { return }
        var map = UserDefaults.standard.dictionary(forKey: subnetKey) as? [String: String] ?? [:]
        map[subnet] = ssid
        UserDefaults.standard.set(map, forKey: subnetKey)
    }

    static func ssidMatchingCurrentSubnet() -> String? {
        guard let subnet = currentSubnet(),
              let map = UserDefaults.standard.dictionary(forKey: subnetKey) as? [String: String] else { return nil }
        return map[subnet]
    }
}

// MARK: - App 内快速切 Wi-Fi

import UIKit
import NetworkExtension
import SystemConfiguration.CaptiveNetwork

/// 在 App 里直接切到某个 Wi-Fi：签名带「热点配置」能力时，系统会当场连上，不用离开 App；
/// 签名没有这个能力（个人证书重签的常见情况）时，iOS 不允许 App 改 Wi-Fi，
/// 就退回到「一键打开系统 Wi-Fi 页 + 网络名放剪贴板」，比自己去设置里翻两层少很多步。
final class WiFiSwitcher {
    static let shared = WiFiSwitcher()

    enum JoinOutcome {
        case joined
        case alreadyJoined
        case needsSystemSettings(String)
    }

    private let recentKey = "wifiSwitcher.recent.v1"

    var recent: [String] { UserDefaults.standard.stringArray(forKey: recentKey) ?? [] }

    /// 当前手机连着的 Wi-Fi 名：NEHotspotNetwork 先试，CNCopyCurrentNetworkInfo 兜底。
    func currentSSID(completion: @escaping (String?) -> Void) {
        if #available(iOS 14.0, *) {
            NEHotspotNetwork.fetchCurrent { network in
                let ssid = network?.ssid
                DispatchQueue.main.async {
                    if let ssid, !ssid.isEmpty {
                        completion(ssid)
                    } else {
                        completion(WiFiSwitcher.legacySSID())
                    }
                }
            }
        } else {
            completion(WiFiSwitcher.legacySSID())
        }
    }

    private static func legacySSID() -> String? {
        guard let interfaces = CNCopySupportedInterfaces() as? [String] else { return nil }
        for name in interfaces {
            guard let info = CNCopyCurrentNetworkInfo(name as CFString) as? [String: Any],
                  let ssid = info[kCNNetworkInfoKeySSID as String] as? String, !ssid.isEmpty else { continue }
            return ssid
        }
        return nil
    }

    /// 主页快捷列表：本机存过的车机热点（含手动添加的）在前，最近切换过的补在后面。
    func suggestions() -> [String] {
        var values = WiFiPresetStore.presets().map(\.ssid)
        for ssid in recent where !values.contains(ssid) {
            values.append(ssid)
        }
        return values
    }

    func remember(ssid: String) {
        guard !ssid.isEmpty else { return }
        var values = recent.filter { $0 != ssid }
        values.insert(ssid, at: 0)
        UserDefaults.standard.set(Array(values.prefix(8)), forKey: recentKey)
    }

    /// 让系统切到指定网络。成功时系统会自己断开旧网络、连上新网络。
    func join(ssid: String, password: String?, completion: @escaping (JoinOutcome) -> Void) {
        guard !ssid.isEmpty else {
            completion(.needsSystemSettings(CWL("网络名为空")))
            return
        }
        let configuration: NEHotspotConfiguration
        if let password, !password.isEmpty {
            configuration = NEHotspotConfiguration(ssid: ssid, passphrase: password, isWEP: false)
        } else {
            configuration = NEHotspotConfiguration(ssid: ssid)
        }
        // joinOnce = false：连上后一直保持，不会一离开就掉回原网络。
        configuration.joinOnce = false
        NEHotspotConfigurationManager.shared.apply(configuration) { error in
            DispatchQueue.main.async {
                guard let error = error as NSError? else {
                    completion(.joined)
                    return
                }
                if error.domain == NEHotspotConfigurationErrorDomain,
                   error.code == NEHotspotConfigurationError.alreadyAssociated.rawValue {
                    completion(.alreadyJoined)
                    return
                }
                completion(.needsSystemSettings(error.localizedDescription))
            }
        }
    }

}
