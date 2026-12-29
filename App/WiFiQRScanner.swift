import AVFoundation
import UIKit

/// 车机 Wi-Fi 二维码里的信息：名称、密码、兼容信道。
struct WiFiQRPayload: Equatable {
    var ssid: String
    var password: String
    var channel: UInt8?
    var isOpen: Bool { password.isEmpty }
}

/// 解析车机二维码。兼容几种常见写法：
/// 1) JSON：{"ssid":"GEELY_…","password":"…","channel":36}
/// 2) URL：easyconn://wifi?ssid=…&password=…&channel=36
/// 3) 标准 Wi-Fi 码：WIFI:T:WPA;S:名称;P:密码;;
/// 4) 纯文本：名称:密码
enum WiFiQRCodeParser {
    static func parse(_ raw: String) -> WiFiQRPayload? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if let data = text.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let ssid = (object["ssid"] ?? object["name"] ?? object["wifiName"] ?? object["S"]) as? String
            let password = (object["password"] ?? object["pwd"] ?? object["pass"] ?? object["P"]) as? String ?? ""
            if let ssid, !ssid.isEmpty {
                return WiFiQRPayload(ssid: ssid, password: password, channel: channelValue(object["channel"]))
            }
        }
        if text.uppercased().hasPrefix("WIFI:") {
            let body = String(text.dropFirst(5))
            var values: [String: String] = [:]
            for part in body.split(separator: ";") {
                let pieces = part.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                guard pieces.count == 2 else { continue }
                values[String(pieces[0]).uppercased()] = String(pieces[1])
            }
            if let ssid = values["S"], !ssid.isEmpty {
                return WiFiQRPayload(ssid: ssid, password: values["P"] ?? "", channel: channelValue(values["CHANNEL"]))
            }
        }
        if let components = URLComponents(string: text), let items = components.queryItems, !items.isEmpty {
            let ssid = items.first(where: { ["ssid", "name", "wifi"].contains($0.name.lowercased()) })?.value
            let password = items.first(where: { ["password", "pwd", "pass"].contains($0.name.lowercased()) })?.value ?? ""
            if let ssid, !ssid.isEmpty {
                return WiFiQRPayload(ssid: ssid, password: password,
                                     channel: channelValue(items.first(where: { $0.name.lowercased() == "channel" })?.value))
            }
        }
        if let colon = text.firstIndex(of: ":") {
            let ssid = String(text[text.startIndex..<colon]).trimmingCharacters(in: .whitespaces)
            let password = String(text[text.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if !ssid.isEmpty, ssid.utf8.count <= 32 {
                return WiFiQRPayload(ssid: ssid, password: password, channel: nil)
            }
        }
        return nil
    }

    private static func channelValue(_ raw: Any?) -> UInt8? {
        let number: Int?
        if let value = raw as? Int { number = value }
        else if let value = raw as? String { number = Int(value) }
        else if let value = raw as? NSNumber { number = value.intValue }
        else { number = nil }
        guard let number, (1...196).contains(number) else { return nil }
        return UInt8(number)
    }
}

/// 扫描车机屏幕上的 Wi-Fi 二维码。
final class WiFiQRScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCode: ((WiFiQRPayload) -> Void)?
    private let session = AVCaptureSession()
    private var preview: AVCaptureVideoPreviewLayer?
    private let hint = UILabel()
    private var handled = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        title = CWL("扫描车机二维码")
        navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .close,
            primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) })
        setUpHint()
        requestCamera()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        preview?.frame = view.bounds
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if session.isRunning == false, session.inputs.isEmpty == false {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in self?.session.startRunning() }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if session.isRunning {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in self?.session.stopRunning() }
        }
    }

    private func setUpHint() {
        hint.text = CWL("把车机屏幕上的 Wi-Fi 二维码放进框里")
        hint.textColor = .white
        hint.font = .preferredFont(forTextStyle: .subheadline)
        hint.numberOfLines = 0
        hint.textAlignment = .center
        hint.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hint)
        NSLayoutConstraint.activate([
            hint.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 24),
            hint.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -24),
            hint.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -28)
        ])
    }

    private func requestCamera() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: configureSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    if granted { self?.configureSession() } else { self?.showPermissionAlert() }
                }
            }
        default: showPermissionAlert()
        }
    }

    private func showPermissionAlert() {
        hint.text = CWL("没有相机权限。请在 iPhone「设置 › 熊猫车机互联」里打开「相机」后重试。")
    }

    private func configureSession() {
        guard session.inputs.isEmpty else {
            addPreview()
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in self?.session.startRunning() }
            return
        }
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            hint.text = CWL("这个设备没有可用的相机。")
            return
        }
        session.beginConfiguration()
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        if session.canAddOutput(output) {
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
        }
        session.commitConfiguration()
        addPreview()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in self?.session.startRunning() }
    }

    private func addPreview() {
        guard preview == nil else { return }
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.insertSublayer(layer, at: 0)
        preview = layer
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        guard !handled, let code = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let text = code.stringValue, let payload = WiFiQRCodeParser.parse(text) else { return }
        handled = true
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        if session.isRunning {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in self?.session.stopRunning() }
        }
        dismiss(animated: true) { [weak self] in self?.onCode?(payload) }
    }
}
