import Foundation
import Security
import CryptoKit

/// 隐藏的离线码管理入口：设置里「版本信息」长按 2 秒 → 输管理口令 → 进管理页。
/// 全部在本机完成，不连任何服务器：私钥存在钥匙串（首次手填一次），用来给设备签离线码。
enum AdminCenter {
    /// 管理口令。改这里就换口令。
    static let passphrase = "155328"

    private static let service = "guodutongxun.admin"
    private static let keyAccount = "offlineSigningKey"

    static func verify(_ pass: String) -> Bool {
        pass.trimmingCharacters(in: .whitespacesAndNewlines) == passphrase
    }

    // MARK: - 签名私钥

    static var hasSigningKey: Bool { signingKey != nil }

    private static var signingKey: String? { read(keyAccount) }

    /// 保存私钥（base64 的 32 字节种子，就是桌面工具里 panda-offline-key.txt 的内容）。
    static func saveSigningKey(_ raw: String) -> (Bool, String) {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = Data(base64Encoded: value), data.count == 32,
              let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: data),
              key.publicKey.rawRepresentation == LicenseCenterOfflinePublicKey.value else {
            return (false, CWL("私钥无效：需要 32 字节 base64，且要能对上本版公钥"))
        }
        write(keyAccount, value)
        return (true, CWL("私钥已保存到本机钥匙串"))
    }

    static func clearSigningKey() { delete(keyAccount) }

    // MARK: - 生成离线码

    /// 给指定设备签一张离线码。有效期从生成时刻起算。
    static func makeOfflineCode(deviceID: String, days: Int, seats: Int) -> (code: String, expiry: Date)? {
        let device = deviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !device.isEmpty, let raw = signingKey, let data = Data(base64Encoded: raw),
              let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: data) else { return nil }

        let expireAt = Int(Date().timeIntervalSince1970) + max(1, min(3650, days)) * 86_400
        var payload = [UInt8](repeating: 0, count: 12)
        payload[0] = 1
        payload[1] = UInt8((expireAt >> 24) & 0xFF)
        payload[2] = UInt8((expireAt >> 16) & 0xFF)
        payload[3] = UInt8((expireAt >> 8) & 0xFF)
        payload[4] = UInt8(expireAt & 0xFF)
        payload[5] = UInt8(max(1, min(255, seats)))
        let tag = Array(SHA256.hash(data: Data(device.utf8)).prefix(6))
        payload.replaceSubrange(6..<12, with: tag)

        let payloadData = Data(payload)
        guard let signature = try? key.signature(for: payloadData) else { return nil }
        let body = Self.base32Encode(Array(payloadData) + Array(signature))
        let grouped = stride(from: 0, to: body.count, by: 5).map { offset -> String in
            let start = body.index(body.startIndex, offsetBy: offset)
            let end = body.index(start, offsetBy: min(5, body.count - offset))
            return String(body[start..<end])
        }.joined(separator: "-")
        return ("PD-" + grouped, Date(timeIntervalSince1970: TimeInterval(expireAt)))
    }

    private static func base32Encode(_ bytes: [UInt8]) -> String {
        let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
        var bits = 0
        var value = 0
        var out = ""
        for byte in bytes {
            value = (value << 8) | Int(byte)
            bits += 8
            while bits >= 5 {
                out.append(alphabet[(value >> (bits - 5)) & 31])
                bits -= 5
            }
        }
        if bits > 0 { out.append(alphabet[(value << (5 - bits)) & 31]) }
        return out
    }

    // MARK: - 钥匙串

    private static func read(_ account: String) -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: account,
                                    kSecReturnData as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitOne]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, let value = String(data: data, encoding: .utf8) else { return nil }
        return value
    }

    private static func write(_ account: String, _ value: String) {
        delete(account)
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service,
                                   kSecAttrAccount as String: account]
        var item = base
        item[kSecValueData as String] = Data(value.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(item as CFDictionary, nil)
    }

    private static func delete(_ account: String) {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: account]
        SecItemDelete(query as CFDictionary)
    }
}

/// 校验私钥用的公钥，与 LicenseCenter 里那份完全一致（同 0x5A 混淆）。
enum LicenseCenterOfflinePublicKey {
    static let value: Data = {
        let scrambled: [UInt8] = [
            0x18, 0xB0, 0xDC, 0x1D, 0x66, 0x0F, 0xE0, 0xEB, 0x25, 0xEA, 0xAE, 0x6B, 0xAE, 0x43, 0x6E, 0xF8,
            0x9C, 0x32, 0x51, 0xCF, 0xCE, 0xAE, 0x16, 0xF9, 0x0F, 0xF0, 0x7E, 0xF6, 0x81, 0x0B, 0x66, 0x01,
        ]
        return Data(scrambled.map { $0 ^ 0x5A })
    }()
}
