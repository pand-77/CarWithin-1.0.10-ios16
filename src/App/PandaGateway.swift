import Foundation

/// 从本机 IP 推断网关：把最后一段换成 1。原先寄生在九号协议文件里，实为通用工具。
enum PandaGateway {
    static func gateway(for localIP: String) -> String? {
        var parts = localIP.split(separator: ".").map(String.init)
        guard parts.count == 4, Int(parts[3]) != nil else { return nil }
        parts[3] = "1"
        return parts.joined(separator: ".")
    }
}
