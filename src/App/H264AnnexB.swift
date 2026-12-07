import Foundation

/// AVCC → Annex-B 转换与 NAL 类型探测。
/// 这两个工具原本挂在九号协议文件里，九号输出整体移除后只剩 H.264 编码器在用，单独留一份。
enum H264AnnexB {
    static func convertFromAVCC(_ data: Data) throws -> Data {
        let bytes = [UInt8](data)
        guard !bytes.isEmpty else { return data }
        // VideoToolbox 输出始终是 AVCC。不能用"开头像起始码"来猜格式：
        // 长度 256–511 字节的 NAL，其 4 字节长度前缀是 00 00 01 xx，会被误判成 Annex-B
        // 而原样发出，仪表解出损坏的 P 帧，表现为重影、拖影和卡顿。

        var result = Data()
        result.reserveCapacity(bytes.count + 16)
        var index = 0
        while index < bytes.count {
            guard bytes.count - index >= 4 else { throw H264AnnexBError.incompleteAVCCLength }
            let size = Int(bytes.readBE32(at: index))
            index += 4
            guard size > 0, size <= bytes.count - index else { throw H264AnnexBError.unknownH264Framing }
            result.append(contentsOf: [0, 0, 0, 1])
            result.append(contentsOf: bytes[index..<(index + size)])
            index += size
        }
        return result
    }

    static func containsNAL(type: UInt8, in data: Data) -> Bool {
        let bytes = [UInt8](data)
        guard bytes.count >= 4 else { return false }
        for index in 0..<(bytes.count - 3) {
            let length = startCodeLength(in: bytes, at: index)
            if length > 0, index + length < bytes.count,
               bytes[index + length] & 0x1f == type { return true }
        }
        return false
    }

    private static func startCodeLength(in bytes: [UInt8], at index: Int) -> Int {
        guard index + 2 < bytes.count, bytes[index] == 0, bytes[index + 1] == 0 else { return 0 }
        if bytes[index + 2] == 1 { return 3 }
        if index + 3 < bytes.count, bytes[index + 2] == 0, bytes[index + 3] == 1 { return 4 }
        return 0
    }
}

enum H264AnnexBError: LocalizedError {
    case incompleteAVCCLength
    case unknownH264Framing

    var errorDescription: String? {
        switch self {
        case .incompleteAVCCLength: CWL("H.264 长度前缀不完整")
        case .unknownH264Framing: CWL("未知 H.264 封装")
        }
    }
}

private extension Array where Element == UInt8 {
    func readBE32(at index: Int) -> UInt32 {
        (UInt32(self[index]) << 24) |
        (UInt32(self[index + 1]) << 16) |
        (UInt32(self[index + 2]) << 8) |
        UInt32(self[index + 3])
    }
}
