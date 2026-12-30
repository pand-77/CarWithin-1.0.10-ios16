import UIKit
import PhotosUI

/// CarPlay 壁纸页：蓝色毛玻璃，浅/深双预览，选图裁剪，应用/恢复默认。
final class WallpaperViewController: UIViewController, PHPickerViewControllerDelegate {
    private let preview = UIImageView()
    private let lightPreview = UIImageView()
    private let darkPreview = UIImageView()
    private let status = UILabel()
    private var picked: UIImage?
    private var scope: CarPlayWallpaper.Scope = .both

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "CarPlay 壁纸"
        view.backgroundColor = UIColor(red: 0.88, green: 0.94, blue: 1.0, alpha: 1)
        let stack = UIStackView(); stack.axis = .vertical; stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
        ])
        func glass(_ v: UIView) {
            v.backgroundColor = UIColor.white.withAlphaComponent(0.55)
            v.layer.cornerRadius = 20; v.layer.cornerCurve = .continuous
            v.layer.borderWidth = 1; v.layer.borderColor = UIColor.white.withAlphaComponent(0.8).cgColor
            v.clipsToBounds = true
        }
        preview.contentMode = .scaleAspectFill; glass(preview)
        preview.heightAnchor.constraint(equalTo: preview.widthAnchor, multiplier: 496.0/1024.0).isActive = true
        stack.addArrangedSubview(preview)
        let row = UIStackView(); row.axis = .horizontal; row.spacing = 12; row.distribution = .fillEqually
        for (imageView, label) in [(lightPreview, "浅色"), (darkPreview, "深色")] {
            let box = UIStackView(); box.axis = .vertical; box.spacing = 6
            imageView.contentMode = .scaleAspectFill; glass(imageView)
            imageView.heightAnchor.constraint(equalTo: imageView.widthAnchor, multiplier: 496.0/1024.0).isActive = true
            let title = UILabel(); title.text = label; title.textAlignment = .center
            title.font = .systemFont(ofSize: 15, weight: .semibold)
            box.addArrangedSubview(imageView); box.addArrangedSubview(title)
            row.addArrangedSubview(box)
        }
        stack.addArrangedSubview(row)
        let scopeControl = UISegmentedControl(items: ["浅色", "深色", "两者"])
        scopeControl.selectedSegmentIndex = 2
        scopeControl.addAction(UIAction { [weak self] _ in
            self?.scope = [.light, .dark, .both][scopeControl.selectedSegmentIndex]
        }, for: .valueChanged)
        stack.addArrangedSubview(scopeControl)
        func button(_ title: String, filled: Bool, action: @escaping () -> Void) -> UIButton {
            var config = filled ? UIButton.Configuration.filled() : UIButton.Configuration.tinted()
            config.title = title; config.cornerStyle = .capsule
            if filled { config.baseBackgroundColor = .systemBlue }
            let b = UIButton(configuration: config)
            b.heightAnchor.constraint(equalToConstant: 52).isActive = true
            b.addAction(UIAction { _ in action() }, for: .touchUpInside)
            return b
        }
        stack.addArrangedSubview(button("从相册选择", filled: false) { [weak self] in self?.pick() })
        stack.addArrangedSubview(button("应用壁纸", filled: true) { [weak self] in self?.apply() })
        stack.addArrangedSubview(button("恢复默认", filled: false) { [weak self] in
            self?.status.text = CarPlayWallpaper.restoreDefault() ?? "已恢复备份壁纸，重启 CarPlay 生效。"
            self?.reload()
        })
        status.numberOfLines = 0; status.font = .systemFont(ofSize: 13); status.textColor = .secondaryLabel
        stack.addArrangedSubview(status)
        reload()
    }

    private func reload() {
        if let info = CarPlayWallpaper.current() {
            lightPreview.image = info.light; darkPreview.image = info.dark
            preview.image = picked ?? info.dark ?? info.light
            status.text = "当前壁纸：\(info.name)"
        } else {
            preview.image = picked ?? UIImage(named: "PandaHero")
            status.text = "拿不到当前壁纸。请先在 CarPlay 设置里重新选一次壁纸，再回来；写入需 TrollStore 安装。"
        }
    }

    private func pick() {
        var config = PHPickerConfiguration(); config.filter = .images; config.selectionLimit = 1
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = self
        present(picker, animated: true)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        dismiss(animated: true)
        guard let provider = results.first?.itemProvider, provider.canLoadObject(ofClass: UIImage.self) else { return }
        provider.loadObject(ofClass: UIImage.self) { [weak self] object, _ in
            DispatchQueue.main.async {
                guard let image = object as? UIImage else { return }
                self?.picked = CarPlayWallpaper.croppedForCarPlay(image)
                self?.preview.image = self?.picked
                if self?.scope != .dark { self?.lightPreview.image = self?.picked }
                if self?.scope != .light { self?.darkPreview.image = self?.picked }
            }
        }
    }

    private func apply() {
        guard let picked else { status.text = "先从相册选一张图。"; return }
        status.text = CarPlayWallpaper.apply(image: picked, scope: scope)
            ?? "已应用。重启 CarPlay（停止后重新启动投屏）生效。"
        reload()
    }
}
