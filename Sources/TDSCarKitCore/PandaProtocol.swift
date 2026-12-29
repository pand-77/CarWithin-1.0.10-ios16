// SPDX-License-Identifier: AGPL-3.0-only
// Panda head unit link protocol ("panda-driver"), ported from the field names and state
// machine observed in PandaPlay+ 1.3 (top.shareway.pandaplayplus.ios). Experimental: the
// wire constants below still have to be confirmed against a real head unit capture.
import Foundation

/// Direction of a frame. The head unit uses c2p / p2c for "car to phone" and "phone to car".
public enum PandaRole: UInt8, Equatable {
    case carToPhone = 0
    case phoneToCar = 1
}

/// Logical channel carried by the frame. The head unit keeps four reserved channel words.
public enum PandaChannel: UInt8, Equatable, CaseIterable {
    case control = 1
    case video = 2
    case ready = 3
    case pull = 4
}

/// Commands seen in the binary's reflection metadata. Raw values are placeholders until a
/// capture pins them down; every call site uses the case, never the number.
public enum PandaCommand: UInt32, Equatable {
    case c2pHello = 0x0001_0001
    case p2cHello = 0x0001_0002
    case clientInfo = 0x0001_0003
    case nextStage = 0x0001_0004
    case heartbeat = 0x0001_0005
    case knownEmptyRequest = 0x0001_0006
    case timeRequest = 0x0001_0007
    case unsupportedRequest = 0x0001_0008
    case errorResponse = 0x0001_0009
    case c2pACK = 0x0001_000A
    case p2cACK = 0x0001_000B
    case wirelessConfiguration = 0x0002_0001
    case sessionStart = 0x0002_0002
    case identification = 0x0002_0003
    case takeScreen = 0x0003_0001
    case releaseScreen = 0x0003_0002
    case requestUI = 0x0003_0003
    case forceKeyFrame = 0x0003_0004
    case modesChanged = 0x0003_0005
    case nightMode = 0x0003_0006
    case hidSetInputMode = 0x0003_0007
    case touch = 0x0003_0010
    case videoFrame = 0x0004_0001
    case videoConfiguration = 0x0004_0002
}

/// Fixed header shared by every frame.
///
/// Layout (20 bytes): magic(4) bodyLength(4) command(4) role(1) channel(1) reserved(1)
/// headerXOR(1) payloadChecksum(4). XOR covers the first 15 bytes; the payload checksum is a
/// plain 32-bit sum, matching the separate `headerXOR` / `payloadChecksum` counters the head
/// unit app logs.
public struct PandaHeader: Equatable {
    public static let size = 20
    public static let magic: UInt32 = 0x5044_5256   // "PDRV": placeholder, confirm by capture

    public var bodyLength: UInt32
    public var command: UInt32
    public var role: PandaRole
    public var channel: PandaChannel
    public var payloadChecksum: UInt32

    public init(bodyLength: UInt32, command: UInt32, role: PandaRole,
                channel: PandaChannel, payloadChecksum: UInt32 = 0) {
        self.bodyLength = bodyLength
        self.command = command
        self.role = role
        self.channel = channel
        self.payloadChecksum = payloadChecksum
    }
}

public struct PandaFrame: Equatable {
    public var header: PandaHeader
    public var body: Data
    public init(header: PandaHeader, body: Data) {
        self.header = header
        self.body = body
    }
}

public enum PandaFraming {
    /// 16 MiB, the largest body the head unit reports accepting.
    public static let maximumBodyLength = 16 * 1024 * 1024
    /// Bodies above this size are clipped by the transport, not by the protocol.
    public static let preferredBodyLength = 1 << 20

    public static func encode(_ frame: PandaFrame) throws -> Data {
        guard frame.body.count <= maximumBodyLength else {
            throw ProtocolError.limitExceeded(CWL("熊猫车机帧过大：{1} 字节", [String(frame.body.count)]))
        }
        var data = Data()
        data.putBE32(PandaHeader.magic)
        data.putBE32(UInt32(frame.body.count))
        data.putBE32(frame.header.command)
        data.append(frame.header.role.rawValue)
        data.append(frame.header.channel.rawValue)
        data.append(0)
        data.append(xor(data, count: 15))
        data.putBE32(checksum(frame.body))
        data.append(frame.body)
        return data
    }

    /// Parses a header from at least 20 bytes.
    public static func decodeHeader(_ data: Data) throws -> (header: PandaHeader, checksum: UInt32) {
        guard data.count >= PandaHeader.size else {
            throw ProtocolError.malformed(CWL("熊猫车机帧头不完整"))
        }
        guard data.be32(0) == PandaHeader.magic else {
            throw ProtocolError.malformed(CWL("熊猫车机帧头标识不匹配"))
        }
        let length = data.be32(4)
        guard length <= UInt32(maximumBodyLength) else {
            throw ProtocolError.limitExceeded(CWL("熊猫车机帧体超限：{1}", [String(length)]))
        }
        guard xor(data, count: 15) == data.byte(15) else {
            throw ProtocolError.malformed(CWL("熊猫车机帧头校验失败"))
        }
        guard let role = PandaRole(rawValue: data.byte(12)),
              let channel = PandaChannel(rawValue: data.byte(13)) else {
            throw ProtocolError.malformed(CWL("熊猫车机帧头角色或通道无效"))
        }
        let header = PandaHeader(bodyLength: length, command: data.be32(8),
                                 role: role, channel: channel, payloadChecksum: data.be32(16))
        return (header, data.be32(16))
    }

    public static func checksum(_ body: Data) -> UInt32 {
        var sum: UInt32 = 0
        for byte in body { sum = sum &+ UInt32(byte) }
        return sum
    }

    private static func xor(_ data: Data, count: Int) -> UInt8 {
        var value: UInt8 = 0
        for index in 0..<min(count, data.count) { value ^= data.byte(index) }
        return value
    }
}

/// Reassembles frames from a TCP stream: partial headers, partial bodies, several frames in
/// one read, and oversized bodies all end up here instead of in the session code.
public struct PandaStreamDecoder {
    private var buffer = Data()
    public private(set) var framesDecoded = 0
    public private(set) var bytesDecoded = 0
    public var maximumBuffered = PandaFraming.maximumBodyLength + PandaHeader.size

    public init() {}

    public mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
    }

    public mutating func push(_ chunk: Data) throws -> [PandaFrame] {
        buffer.append(chunk)
        guard buffer.count <= maximumBuffered else {
            buffer.removeAll(keepingCapacity: false)
            throw ProtocolError.limitExceeded(CWL("熊猫车机接收缓冲超出上限"))
        }
        var frames: [PandaFrame] = []
        while buffer.count >= PandaHeader.size {
            let (header, _) = try PandaFraming.decodeHeader(buffer)
            let total = PandaHeader.size + Int(header.bodyLength)
            guard total <= maximumBuffered else { throw ProtocolError.limitExceeded(CWL("熊猫车机帧体超限")) }
            guard buffer.count >= total else { break }
            let start = buffer.startIndex
            let body = buffer[(start + PandaHeader.size)..<(start + total)]
            let payload = Data(body)
            guard PandaFraming.checksum(payload) == header.payloadChecksum else {
                throw ProtocolError.malformed(CWL("熊猫车机帧体校验失败"))
            }
            buffer.removeFirst(total)
            frames.append(PandaFrame(header: header, body: payload))
            framesDecoded += 1
            bytesDecoded += total
        }
        return frames
    }
}

// MARK: - Bodies

/// The 15 fields the head unit whitelists when a phone identifies itself.
public struct PandaClientInfo: Codable, Equatable {
    public var phoneUUID: String
    public var phoneBrand: String
    public var phoneModel: String
    public var phoneOsVersion: String
    public var phoneOs: String
    public var package: String
    public var versionCode: Int
    public var supportFunction: Int
    public var appVersionFingerPrint: String
    public var token: String
    public var pubkey: String
    public var encryptedHUID: String
    public var bluetoothName: String
    public var supportH264IFrame: Bool
    public var type: Int

    public init(phoneUUID: String, phoneBrand: String = "Apple", phoneModel: String,
                phoneOsVersion: String, phoneOs: String = "iOS", package: String,
                versionCode: Int, supportFunction: Int = 0, appVersionFingerPrint: String,
                token: String = "", pubkey: String = "", encryptedHUID: String = "",
                bluetoothName: String = "", supportH264IFrame: Bool = true, type: Int = 0) {
        self.phoneUUID = phoneUUID
        self.phoneBrand = phoneBrand
        self.phoneModel = phoneModel
        self.phoneOsVersion = phoneOsVersion
        self.phoneOs = phoneOs
        self.package = package
        self.versionCode = versionCode
        self.supportFunction = supportFunction
        self.appVersionFingerPrint = appVersionFingerPrint
        self.token = token
        self.pubkey = pubkey
        self.encryptedHUID = encryptedHUID
        self.bluetoothName = bluetoothName
        self.supportH264IFrame = supportH264IFrame
        self.type = type
    }

    public static let fieldNames = [
        "phoneUUID", "phoneBrand", "phoneModel", "phoneOsVersion", "phoneOs", "package",
        "versionCode", "supportFunction", "appVersionFingerPrint", "token", "pubkey",
        "encryptedHUID", "bluetoothName", "supportH264IFrame", "type"
    ]
}

/// What the head unit hands the phone over USB or over the hotspot handshake.
public struct PandaWirelessConfiguration: Codable, Equatable {
    public enum Security: String, Codable, Equatable {
        case open
        case wpaWpa2
    }

    public var ssid: String
    public var password: String
    public var channel: Int
    public var security: Security
    public var addresses: [String]
    public var port: Int
    public var deviceID: String
    public var publicKey: String
    public var sourceVersion: Int

    public init(ssid: String, password: String, channel: Int = 0, security: Security = .wpaWpa2,
                addresses: [String], port: Int, deviceID: String, publicKey: String,
                sourceVersion: Int = 1) {
        self.ssid = ssid
        self.password = password
        self.channel = channel
        self.security = security
        self.addresses = addresses
        self.port = port
        self.deviceID = deviceID
        self.publicKey = publicKey
        self.sourceVersion = sourceVersion
    }
}

/// Declared picture size: the head unit answers with its own panel before streaming.
public struct PandaDisplayProfile: Codable, Equatable {
    public var width: Int
    public var height: Int
    public var framesPerSecond: Int
    public var touchMode: Int
    public var singleTouch: Bool
    public var displayUUID: String
    public var name: String

    public init(width: Int, height: Int, framesPerSecond: Int, touchMode: Int = 0,
                singleTouch: Bool = true, displayUUID: String = UUID().uuidString,
                name: String = "guodutongxun") {
        self.width = width
        self.height = height
        self.framesPerSecond = framesPerSecond
        self.touchMode = touchMode
        self.singleTouch = singleTouch
        self.displayUUID = displayUUID
        self.name = name
    }
}

/// Touch report from the head unit. Coordinates arrive in panel pixels; the caller converts to
/// the normalised 0…1 space CarPlay expects.
public struct PandaTouchEvent: Codable, Equatable {
    public enum Action: Int, Codable, Equatable {
        case down = 0, move = 1, up = 2, cancel = 3
    }

    public var action: Action
    public var x: Int
    public var y: Int
    public var id: Int
    public var active: Bool
    public var xs: [Int]
    public var ys: [Int]

    public init(action: Action, x: Int, y: Int, id: Int = 0, active: Bool = true,
                xs: [Int] = [], ys: [Int] = []) {
        self.action = action
        self.x = x
        self.y = y
        self.id = id
        self.active = active
        self.xs = xs
        self.ys = ys
    }

    /// Points the head unit holds now. A release reports nothing, which lifts every finger.
    public func points(in size: (width: Int, height: Int)) -> [(id: Int, x: Double, y: Double)] {
        let width = Double(max(size.width, 1))
        let height = Double(max(size.height, 1))
        guard active, action != .up, action != .cancel else { return [] }
        if xs.isEmpty {
            let px = min(max(Double(x) / width, 0), 1)
            let py = min(max(Double(y) / height, 0), 1)
            return [(id: id, x: px, y: py)]
        }
        var result: [(id: Int, x: Double, y: Double)] = []
        for index in xs.indices {
            let py = ys.indices.contains(index) ? Double(ys[index]) : 0
            result.append((id: index,
                           x: min(max(Double(xs[index]) / width, 0), 1),
                           y: min(max(py / height, 0), 1)))
        }
        return result
    }
}

/// Ports the head unit listens on. The capture still has to confirm the real numbers; until
/// then the caller tries a short candidate list and stops at the first accepted socket.
public enum PandaPorts {
    public static let candidates: [UInt16] = [7000, 7001, 8000, 8080, 9000, 30100]
    public static let minimum: UInt16 = 1024
    public static let maximum: UInt16 = 65535

    public static func sanitize(_ values: [UInt16]) -> [UInt16] {
        var seen = Set<UInt16>()
        var result: [UInt16] = []
        for value in values where value >= minimum && value <= maximum {
            if seen.insert(value).inserted { result.append(value) }
        }
        return Array(result.prefix(5))
    }
}
