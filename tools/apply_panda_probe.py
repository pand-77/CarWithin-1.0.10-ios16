#!/usr/bin/env python3
"""CarWithin 1.0.10 —— 熊猫 MINI 探针档。

没有第二台手机、也没有抓包工具，用 App 自己当 sniffer：
1. 监听 10922（16 字节控制头）与 10710（8 字节辅助头），接受任意来源 IP；
2. 只记录、不回任何字节，逐帧打印命令字、长度、标识与前 48 字节；
3. 菜单新增「熊猫 MINI（探针）」档，CarPlay 画面按 1024×496@30 请求。

不改任何既有输出路径的行为：探针类只在新档位下启动。
"""
import io
import os
import sys

TAILING_OUTPUT = os.path.join("App", "TailingOutput.swift")
CONFIGURATION = os.path.join("App", "ReceiverConfiguration.swift")
VIEW_CONTROLLER = os.path.join("App", "ReceiverViewController.swift")
RECEIVER = os.path.join("App", "NativeReceiver.swift")

IMPORT_OLD = "import ImageIO\n"
IMPORT_NEW = "import ImageIO\nimport Darwin\n"

PROBE = '''
// MARK: - 熊猫 MINI 探针
/// 没有第二台手机和抓包工具时，用 App 自己当 sniffer：监听 10922（控制头 16 字节）
/// 与 10710（辅助头 8 字节），只记录车机发来的每一个字节，不回任何包。
final class PandaProbe: @unchecked Sendable {
    var onLog: ((String) -> Void)?
    var onState: ((String) -> Void)?

    private let queue = DispatchQueue(label: "CarWithin.pandaProbe", qos: .userInitiated)
    private var sources: [DispatchSourceRead] = []
    private var buffers: [Int32: Data] = [:]
    private var frames: [Int32: Int] = [:]
    private var closed = false

    func start(localAddress: String) {
        queue.async { [self] in
            guard !closed else { return }
            var opened: [UInt16] = []
            for port: UInt16 in [10922, 10710] {
                do {
                    try open(port: port, address: localAddress)
                    opened.append(port)
                } catch {
                    log("熊猫探针：监听 \\(port) 失败（\\(error.localizedDescription)）")
                }
            }
            guard !opened.isEmpty else { return }
            let list = opened.map { String($0) }.joined(separator: "、")
            log("熊猫探针已监听 \\(list)：接受任意来源 IP，只记录不回包")
            state("熊猫探针就绪 · \\(list) · 等待车机回连")
        }
    }

    func stop() {
        queue.async { [self] in
            guard !closed else { return }
            closed = true
            for source in sources { source.cancel() }
            sources.removeAll()
            buffers.removeAll(); frames.removeAll()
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
            throw ProbeError.system("本机地址 \\(address) 无效", EINVAL)
        }
        let bound = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            let code = errno
            Darwin.close(fd)
            throw ProbeError.system("绑定 \\(port)", code)
        }
        guard listen(fd, 4) == 0 else {
            let code = errno
            Darwin.close(fd)
            throw ProbeError.system("监听 \\(port)", code)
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
            buffers[client] = Data(); frames[client] = 0
            log("熊猫探针：TCP\\(port) 收到回连，来自 \\(peer):\\(peerPort)")
            state("熊猫探针 · 车机已连 TCP\\(port)（\\(peer)）")
            attach(client, port: port)
        }
    }

    private func attach(_ fd: Int32, port: UInt16) {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.read(fd, port: port) }
        source.setCancelHandler { Darwin.close(fd) }
        sources.append(source)
        source.resume()
    }

    private func read(_ fd: Int32, port: UInt16) {
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = chunk.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
            if count > 0 {
                var buffer = buffers[fd] ?? Data()
                buffer.append(contentsOf: chunk[0..<count])
                buffers[fd] = buffer
                log("熊猫探针：TCP\\(port) 收到 \\(count) 字节（累计 \\(buffer.count) 字节）")
                parse(fd, port: port)
                continue
            }
            if count == 0 { drop(fd, port: port, reason: "车机关闭连接"); return }
            if errno == EAGAIN || errno == EWOULDBLOCK { return }
            if errno == EINTR { continue }
            drop(fd, port: port, reason: "读取失败（errno \\(errno)）")
            return
        }
    }

    private func parse(_ fd: Int32, port: UInt16) {
        guard var buffer = buffers[fd] else { return }
        let headerLength = port == 10922 ? 16 : 8
        while buffer.count >= headerLength {
            let head = [UInt8](buffer.prefix(headerLength))
            var command = 0
            var total = 0
            var extra = ""
            if port == 10922 {
                let cmd = Int(head[0]) | Int(head[1]) << 8 | Int(head[2]) << 16 | Int(head[3]) << 24
                let size = Int(head[4]) | Int(head[5]) << 8 | Int(head[6]) << 16 | Int(head[7]) << 24
                let check = Int(head[8]) | Int(head[9]) << 8 | Int(head[10]) << 16 | Int(head[11]) << 24
                let identifier = Int(head[12]) | Int(head[13]) << 8 | Int(head[14]) << 16 | Int(head[15]) << 24
                guard size >= 16, size <= 65_536, check == (cmd ^ size) else {
                    logRaw(fd, port: port, reason: "控制头校验不符")
                    return
                }
                command = cmd; total = size; extra = " id=\\(identifier)"
            } else {
                let cmd = Int(head[0]) | Int(head[1]) << 8
                let size = Int(head[2]) | Int(head[3]) << 8
                let token = Int(head[4]) | Int(head[5]) << 8 | Int(head[6]) << 16 | Int(head[7]) << 24
                guard size <= 8_192 else {
                    logRaw(fd, port: port, reason: "辅助头长度异常")
                    return
                }
                command = cmd; total = size + 8; extra = " token=\\(token)"
            }
            guard buffer.count >= total else { return }
            let payload = buffer.dropFirst(headerLength).prefix(48)
            let number = (frames[fd] ?? 0) + 1
            frames[fd] = number
            log("熊猫探针：TCP\\(port) 第 \\(number) 帧 cmd=0x\\(String(command, radix: 16)) len=\\(total)\\(extra) 载荷前\\(payload.count)字节 \\(hex(payload))")
            buffer.removeFirst(total)
        }
        buffers[fd] = buffer
    }

    private func logRaw(_ fd: Int32, port: UInt16, reason: String) {
        let buffer = buffers[fd] ?? Data()
        log("熊猫探针：TCP\\(port) \\(reason)，按原始字节记录 \\(buffer.count) 字节：\\(hex(buffer.prefix(96)))")
        buffers[fd] = Data()
    }

    private func drop(_ fd: Int32, port: UInt16, reason: String) {
        log("熊猫探针：TCP\\(port) 连接结束（\\(reason)，共 \\(frames[fd] ?? 0) 帧）")
        buffers[fd] = nil; frames[fd] = nil
        if let index = sources.firstIndex(where: { $0.handle == UInt(fd) }) {
            sources[index].cancel()
            sources.remove(at: index)
        }
    }

    private func hex(_ data: Data.SubSequence) -> String {
        data.map { String(format: "%02x", $0) }.joined(separator: " ")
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
        case let .system(text, code): return "\\(text)失败（errno \\(code)）"
        }
    }
}
'''

PROBE_MARK = "// MARK: - 熊猫 MINI 探针\n"

CONFIG_OLD = "    var tailingAddress: String?\n"
CONFIG_NEW = CONFIG_OLD + "    /// 熊猫 MINI 探针档：只监听、只记录，不涉及任何既有输出。\n    var pandaProbe = false\n"

PROPERTY_OLD = "    private let tailing = TailingOutput()\n"
PROPERTY_NEW = PROPERTY_OLD + "    private let pandaProbe = PandaProbe()\n"

START_OLD = "            if let target = configuration.tailingAddress {\n"
START_NEW = (
    "            if configuration.pandaProbe {\n"
    "                self.pandaProbe.onLog = { [weak self] in self?.log(\u00240) }\n"
    "                self.pandaProbe.onState = { [weak self] in self?.onTailingState?(\u00240) }\n"
    "                self.pandaProbe.start(localAddress: configuration.address)\n"
    "            }\n"
) + START_OLD

STOP_OLD = "        tailing.stop()\n"
STOP_NEW = STOP_OLD + "        pandaProbe.stop()\n"

ENUM_OLD = "        case ufr150vvl = 53\n"
ENUM_NEW = ENUM_OLD + "        case pandaProbe = 54\n"

MENU_OLD = ", .tailing, .zeeho,"
MENU_NEW = ", .tailing, .pandaProbe, .zeeho,"

TITLE_OLD = '            case .tailing: return CWL("台铃 4.3 寸")\n'
TITLE_NEW = TITLE_OLD + '            case .pandaProbe: return CWL("熊猫 MINI（探针）")\n'

PLAN_OLD = (
    "        if let profile = outputMode.motorcycleProfile {\n"
    "            let icon = ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].widthMM\n"
)
PLAN_NEW = (
    "        if outputMode == .pandaProbe {\n"
    "            let icon = ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].widthMM\n"
    "            return DisplayPlan(width: 1024, height: 496, fps: 30, codec: .h264, iconWidthMM: icon)\n"
    "        }\n"
) + PLAN_OLD

CONFIGURE_OLD = "        if outputMode == .tailing {\n            config.tailingAddress ="
CONFIGURE_NEW = (
    "        config.pandaProbe = outputMode == .pandaProbe\n"
) + CONFIGURE_OLD

WIFI_OLD = "        var usesInstrumentWiFi: Bool { motorcycleProfile != nil || cfmoto || eylink || self == .tailing || isZXMoto || zeehoProfile != nil || ninebotMode != nil }\n"
WIFI_NEW = "        var usesInstrumentWiFi: Bool { motorcycleProfile != nil || cfmoto || eylink || self == .tailing || self == .pandaProbe || isZXMoto || zeehoProfile != nil || ninebotMode != nil }\n"

EDITS = [
    (TAILING_OUTPUT, IMPORT_OLD, IMPORT_NEW),
    (CONFIGURATION, CONFIG_OLD, CONFIG_NEW),
    (RECEIVER, PROPERTY_OLD, PROPERTY_NEW),
    (RECEIVER, START_OLD, START_NEW),
    (RECEIVER, STOP_OLD, STOP_NEW),
    (VIEW_CONTROLLER, ENUM_OLD, ENUM_NEW),
    (VIEW_CONTROLLER, MENU_OLD, MENU_NEW),
    (VIEW_CONTROLLER, TITLE_OLD, TITLE_NEW),
    (VIEW_CONTROLLER, PLAN_OLD, PLAN_NEW),
    (VIEW_CONTROLLER, CONFIGURE_OLD, CONFIGURE_NEW),
    (VIEW_CONTROLLER, WIFI_OLD, WIFI_NEW),
]


def main(root):
    appended = False
    for name, old, new in EDITS:
        path = os.path.join(root, name)
        with io.open(path, encoding="utf-8") as f:
            text = f.read()
        if new in text:
            print("already applied:", name)
            continue
        if text.count(old) != 1:
            sys.exit("failed: %s pattern found %d times" % (name, text.count(old)))
        text = text.replace(old, new)
        with io.open(path, "w", encoding="utf-8", newline="\n") as f:
            f.write(text)
        print("patched:", name)
    path = os.path.join(root, TAILING_OUTPUT)
    with io.open(path, encoding="utf-8") as f:
        text = f.read()
    if PROBE_MARK in text:
        print("already appended:", TAILING_OUTPUT)
        return
    with io.open(path, "a", encoding="utf-8", newline="\n") as f:
        f.write(PROBE)
    print("appended probe:", TAILING_OUTPUT)


if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else ".")