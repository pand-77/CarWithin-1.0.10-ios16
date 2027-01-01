// 移植自上游工程，署名见 THIRD_PARTY_NOTICES.txt。
import Foundation

struct TailingPhoneInfo {
    let package: String
    let versionCode: Int
    let model: String
    let systemVersion: String
    let width: Int
    let height: Int
    let rotation: Int

    func display(mode: Int) -> [String: Any] {
        ["displayRotation": mode == 2 ? 0 : rotation,
         "width": mode == 2 ? min(width, height) : width,
         "height": mode == 2 ? max(width, height) : height,
         "enableAccessibility": false, "enableAOAHid": false, "mode": mode]
    }
}

/// 熊猫 MINI 的 PXC 控制、ReqBase 配套通道和 H.264 帧封装。
enum TailingProtocol {
    struct Control: Equatable {
        let command: UInt32
        let identifier: UInt32
        let payload: Data
    }

    struct Auxiliary: Equatable {
        let command: UInt16
        let token: UInt32
        let payload: Data
    }

    static func control(_ command: UInt32, identifier: UInt32 = 0, payload: Data = Data()) throws -> Data {
        guard payload.count <= 65_536 - 16 else { throw TailingError.protocolFailure(CWL("控制帧过长")) }
        let size = UInt32(16 + payload.count)
        var data = Data()
        for value in [command, size, command ^ size, identifier] { data.appendLE(value) }
        data.append(payload)
        return data
    }

    static func readControl(_ read: (Int) throws -> Data) throws -> Control {
        let head = try read(16)
        guard head.count == 16 else { throw TailingError.protocolFailure(CWL("控制头截断")) }
        let command = head.uint32LE(0), length = Int(head.uint32LE(4))
        guard (16...65_536).contains(length), head.uint32LE(8) == command ^ UInt32(length) else {
            throw TailingError.protocolFailure(CWL("控制帧长度或异或校验错误"))
        }
        // iOS 样本第 4 字段存在非零值；保存并在回复时回显，不将其强制视为零。
        let payload = try read(length - 16)
        guard payload.count == length - 16 else { throw TailingError.protocolFailure(CWL("控制载荷截断")) }
        return Control(command: command, identifier: head.uint32LE(12), payload: payload)
    }

    /// MotoPlay waits for an empty, identifier-preserving ack for these notifications.
    /// Commands that require a response body retain their dedicated handlers.
    static func pandaExtensionReply(to request: Control, profile: TailingDisplayProfile) throws -> Data? {
        // 熊猫 MINI 车机（HUName EC-GJ-6858）在 10922 上会下发 0x00010470 功能清单
        // （28947 字节 JSON），要一个 cmd+1 的空 ack 才继续；熊猫档原来不在名单里，
        // 车机等 12 秒后去敲 10711 一次就放弃。
        guard profile == .pandaMini, request.command == 0x10470 else { return nil }
        switch request.command {
        case 0x103b0, 0x103a0, 0x10470, 0x104a0, 0x10020:
            return try control(request.command + 1, identifier: request.identifier)
        default:
            return nil
        }
    }

    static func auxiliary(_ command: UInt16, token: UInt32 = 0, payload: Data = Data()) throws -> Data {
        guard payload.count <= 8_192 else { throw TailingError.protocolFailure(CWL("媒体控制帧过长")) }
        var data = Data()
        data.appendLE(command); data.appendLE(UInt16(payload.count)); data.appendLE(token)
        data.append(payload)
        return data
    }

    static func readAuxiliary(_ read: (Int) throws -> Data) throws -> Auxiliary {
        let head = try read(8)
        guard head.count == 8 else { throw TailingError.protocolFailure(CWL("媒体控制头截断")) }
        let length = Int(head.uint16LE(2))
        guard length <= 8_192 else { throw TailingError.protocolFailure(CWL("媒体控制载荷过长")) }
        let payload = try read(length)
        guard payload.count == length else { throw TailingError.protocolFailure(CWL("媒体控制载荷截断")) }
        return Auxiliary(command: head.uint16LE(0), token: head.uint32LE(4), payload: payload)
    }

    static func mediaConfiguration(size: InstrumentFrameSize) -> Data {
        var payload = Data()
        payload.appendLE(UInt32(2))
        payload.appendLE(UInt16(size.width))
        payload.appendLE(UInt16(size.height))
        return payload
    }

    static func h264(_ accessUnit: Data, includePrefix: Bool) throws -> Data {
        guard accessUnit.count > 4, accessUnit.count <= 8 * 1_024 * 1_024,
              accessUnit.starts(with: [0, 0, 0, 1]) else {
            throw TailingError.protocolFailure(CWL("H.264 Annex B 帧无效或过长"))
        }
        var data = Data(count: includePrefix ? 8 : 0)
        data.appendLE(UInt32(accessUnit.count))
        data.append(accessUnit)
        return data
    }

    static func json(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    static func object(_ data: Data) throws -> [String: Any] {
        // 官方 iOS 的部分 JSON 以 NUL 结尾。
        var payload = data
        while payload.last == 0 { payload.removeLast() }
        guard let object = try JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
            throw TailingError.protocolFailure(CWL("控制 JSON 无效"))
        }
        return object
    }
}

extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }

    func uint16LE(_ offset: Int) -> UInt16 {
        // 车机异常短包不能崩：越界字节按 0 读，调用方靠合理性校验兜底。
        guard offset >= 0, offset + 1 < count else {
            return offset >= 0 && offset < count ? UInt16(self[startIndex + offset]) : 0
        }
        return UInt16(self[startIndex + offset]) | UInt16(self[startIndex + offset + 1]) << 8
    }

    func uint32LE(_ offset: Int) -> UInt32 {
        UInt32(uint16LE(offset)) | UInt32(uint16LE(offset + 2)) << 16
    }
}

enum TailingError: LocalizedError {
    case protocolFailure(String)
    case timeout(String)
    case closed
    case system(String, Int32)
    case channel(String, Error)
    /// 车机主动切走投屏页（0x10600 报 launcher_*/multimedia_*）。不是故障，是它不要画面了：
    /// 半截会话被它打断时立刻收工重建，不能等 6 秒看门狗。
    case carLeftPage

    var errorDescription: String? {
        switch self {
        case .protocolFailure(let text): return CWL("车机协议错误：{1}", [text])
        case .timeout(let text): return CWL("车机连接超时：{1}", [text])
        case .closed: return CWL("车机会话已关闭")
        case .carLeftPage: return CWL("车机切走投屏页")
        case .channel(let name, let error): return "\(name)：\(error.localizedDescription)"
        case .system(let text, let code): return CWL("车机{1}失败（{2}）", [String(describing: text), String(describing: code)])
        }
    }
}
