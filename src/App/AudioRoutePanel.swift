import UIKit
import AVFoundation
import AVKit

/// App 内的「声音设备」面板：以系统路由选择器为主。
/// iOS 不允许第三方 App 搜索/配对经典蓝牙，所以这里点开的是系统音频选择器
/// （AVRoutePickerView），可以在本 App 内直接选中已配对的车机蓝牙。
final class AudioRoutePanel: UIViewController {

    var onLog: ((String) -> Void)?
    var onTestTone: (() -> Void)?

    private let routeLabel = UILabel()
    private let pickerCard = UIView()
    private let routePicker = AVRoutePickerView()
    private let tipLabel = UILabel()
    private var timer: Timer?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        title = CWL("声音设备")
        navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(done))
        buildUI()
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in self?.updateRoute() }
        updateRoute()
    }

    deinit { timer?.invalidate() }

    private func buildUI() {
        routeLabel.font = .systemFont(ofSize: 15, weight: .medium)
        routeLabel.numberOfLines = 0

        pickerCard.backgroundColor = .secondarySystemGroupedBackground
        pickerCard.layer.cornerRadius = 14
        pickerCard.translatesAutoresizingMaskIntoConstraints = false

        let cardTitle = UILabel()
        cardTitle.text = CWL("选择声音输出")
        cardTitle.font = .systemFont(ofSize: 17, weight: .semibold)

        let cardSubtitle = UILabel()
        cardSubtitle.text = CWL("点右边的图标，选车机（GEELY_BT2）或其他设备")
        cardSubtitle.font = .systemFont(ofSize: 13)
        cardSubtitle.textColor = .secondaryLabel
        cardSubtitle.numberOfLines = 0

        routePicker.prioritizesVideoDevices = false
        routePicker.tintColor = .systemBlue
        routePicker.translatesAutoresizingMaskIntoConstraints = false

        let texts = UIStackView(arrangedSubviews: [cardTitle, cardSubtitle])
        texts.axis = .vertical
        texts.spacing = 2
        let cardRow = UIStackView(arrangedSubviews: [texts, routePicker])
        cardRow.axis = .horizontal
        cardRow.alignment = .center
        cardRow.spacing = 12
        cardRow.translatesAutoresizingMaskIntoConstraints = false
        pickerCard.addSubview(cardRow)
        NSLayoutConstraint.activate([
            cardRow.topAnchor.constraint(equalTo: pickerCard.topAnchor, constant: 14),
            cardRow.bottomAnchor.constraint(equalTo: pickerCard.bottomAnchor, constant: -14),
            cardRow.leadingAnchor.constraint(equalTo: pickerCard.leadingAnchor, constant: 16),
            cardRow.trailingAnchor.constraint(equalTo: pickerCard.trailingAnchor, constant: -16),
            routePicker.widthAnchor.constraint(equalToConstant: 56),
            routePicker.heightAnchor.constraint(equalToConstant: 56)
        ])

        var testConfig = UIButton.Configuration.tinted()
        testConfig.title = CWL("声音测试（440Hz / 10 秒）")
        testConfig.image = UIImage(systemName: "waveform")
        testConfig.imagePadding = 6
        let testButton = UIButton(configuration: testConfig, primaryAction: UIAction { [weak self] _ in
            self?.onTestTone?()
        })
        testButton.configurationUpdateHandler = nil

        tipLabel.font = .systemFont(ofSize: 13)
        tipLabel.numberOfLines = 0
        tipLabel.textColor = .secondaryLabel
        tipLabel.text = CWL("系统不允许 App 自己搜蓝牙、配对，所以这里列出的是系统已经配好的设备。第一次用车机，去系统设置 → 蓝牙里配对一次（选 GEELY_BT2），之后在这里点一下就能切换。")

        let stack = UIStackView(arrangedSubviews: [routeLabel, pickerCard, testButton, tipLabel])
        stack.axis = .vertical
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16)
        ])
    }

    private func updateRoute() {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        routeLabel.text = outputs.isEmpty
            ? CWL("当前：无输出")
            : CWL("当前：{1}", [outputs.map { "\($0.portName)（\($0.portType.rawValue)）" }.joined(separator: "、")])
        routeLabel.textColor = isBluetoothRoute ? .systemGreen : .label
    }

    private var isBluetoothRoute: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains {
            $0.portType == .bluetoothA2DP || $0.portType == .bluetoothHFP || $0.portType == .bluetoothLE
        }
    }

    @objc private func done() {
        dismiss(animated: true)
    }
}
