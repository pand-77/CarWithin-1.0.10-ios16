import Darwin
import UIKit

/// 自定义 CarPlay 壁纸（机制参考 AirWall 静态分析）：
/// 读 com.apple.carplay.plist 找当前壁纸名，替换 wallpaper-images 容器里的
/// <name>-Light.cpbitmap / <name>-Dark.cpbitmap，重启 CarPlay 生效。
/// 需 TrollStore 私有 entitlement；无权限时明确提示。私有 API 动态调用。
enum CarPlayWallpaper {
    enum Scope { case light, dark, both }
    struct Info { let name: String; let light: UIImage?; let dark: UIImage?; let directory: URL }

    private static var backupDir: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WallpaperBackup", isDirectory: true)
    }

    static func current() -> Info? {
        let plistPath = "/var/mobile/Library/Preferences/com.apple.carplay.plist"
        guard let dict = NSDictionary(contentsOfFile: plistPath) as? [String: Any] else { return nil }
        // 壁纸名在设备条目里，字段名随 iOS 版本略有差异，深度搜索含 wallpaper 的字符串值。
        guard let name = findWallpaperName(in: dict),
              let dir = wallpaperDirectory() else { return nil }
        return Info(name: name,
                    light: imageFromCPBitmap(dir.appendingPathComponent("\(name)-Light.cpbitmap")),
                    dark: imageFromCPBitmap(dir.appendingPathComponent("\(name)-Dark.cpbitmap")),
                    directory: dir)
    }

    private static func findWallpaperName(in value: Any) -> String? {
        if let dict = value as? [String: Any] {
            for (key, v) in dict {
                if key.lowercased().contains("wallpaper"), let s = v as? String, !s.isEmpty { return s }
                if let found = findWallpaperName(in: v) { return found }
            }
        } else if let array = value as? [Any] {
            for v in array { if let found = findWallpaperName(in: v) { return found } }
        }
        return nil
    }

    /// 用 MobileContainerManager 动态查找 wallpaper-images 容器（私有 API，避免编译依赖）。
    private static func wallpaperDirectory() -> URL? {
        let base = "/var/mobile/Containers/Data/Application"
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: base) else { return nil }
        for entry in entries {
            let candidate = "\(base)/\(entry)"
            let meta = "\(candidate)/.com.apple.mobile_container_manager.metadata.plist"
            if let dict = NSDictionary(contentsOfFile: meta) as? [String: Any],
               (dict["MCMMetadataIdentifier"] as? String) == "com.apple.CarPlayApp.wallpaper-images" {
                return URL(fileURLWithPath: candidate)
            }
        }
        return nil
    }

    static func imageFromCPBitmap(_ url: URL) -> UIImage? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        // _CPBitmapCreateImagesFromData 动态调用
        typealias CreateImages = @convention(c) (CFData, UnsafeMutablePointer<UnsafeMutableRawPointer?>?, Int32, UnsafeMutableRawPointer?) -> Unmanaged<CFArray>?
        guard let handle = dlopen("/System/Library/PrivateFrameworks/AppSupport.framework/AppSupport", RTLD_NOW),
              let sym = dlsym(handle, "_CPBitmapCreateImagesFromData") else { return UIImage(data: data) }
        let create = unsafeBitCast(sym, to: CreateImages.self)
        guard let array = create(data as CFData, nil, 1, nil)?.takeRetainedValue() as? [Any],
              let first = array.first else { return nil }
        guard CFGetTypeID(first as CFTypeRef) == CGImage.typeID else { return nil }
        return UIImage(cgImage: first as! CGImage)
    }

    /// 应用壁纸：先备份，写入失败自动还原。返回错误文案，nil 为成功。
    static func apply(image: UIImage, scope: Scope) -> String? {
        guard let info = current() else {
            return "拿不到当前壁纸名。请先在 CarPlay 设置里重新选一次壁纸，再回来刷新。无权限时请用 TrollStore 安装。"
        }
        let fm = FileManager.default
        try? fm.createDirectory(at: backupDir, withIntermediateDirectories: true)
        let targets: [(String, URL)] = {
            switch scope {
            case .light: return [("Light", info.directory.appendingPathComponent("\(info.name)-Light.cpbitmap"))]
            case .dark: return [("Dark", info.directory.appendingPathComponent("\(info.name)-Dark.cpbitmap"))]
            case .both: return [("Light", info.directory.appendingPathComponent("\(info.name)-Light.cpbitmap")),
                                 ("Dark", info.directory.appendingPathComponent("\(info.name)-Dark.cpbitmap"))]
            }
        }()
        for (kind, url) in targets {
            let backup = backupDir.appendingPathComponent("\(info.name)-\(kind).cpbitmap.bak")
            if fm.fileExists(atPath: url.path), !fm.fileExists(atPath: backup.path) {
                try? fm.copyItem(at: url, to: backup)
            }
        }
        for (_, url) in targets {
            if !writeCPBitmap(image, to: url) {
                restoreBackup(info: info)
                return "写入失败，已还原原壁纸。请确认用 TrollStore 安装并保留私有权限。"
            }
        }
        return nil
    }

    static func restoreDefault() -> String? {
        guard let info = current() else { return "拿不到当前壁纸信息。" }
        restoreBackup(info: info)
        return nil
    }

    private static func restoreBackup(info: Info) {
        let fm = FileManager.default
        for kind in ["Light", "Dark"] {
            let backup = backupDir.appendingPathComponent("\(info.name)-\(kind).cpbitmap.bak")
            let target = info.directory.appendingPathComponent("\(info.name)-\(kind).cpbitmap")
            if fm.fileExists(atPath: backup.path) {
                try? fm.removeItem(at: target)
                try? fm.copyItem(at: backup, to: target)
            }
        }
    }

    private static func writeCPBitmap(_ image: UIImage, to url: URL) -> Bool {
        // UIImage writeToCPBitmapFile:flags: 动态调用
        let selector = NSSelectorFromString("writeToCPBitmapFile:flags:")
        guard image.responds(to: selector) else { return false }
        typealias Write = @convention(c) (AnyObject, Selector, NSString, Int32) -> Bool
        let imp = image.method(for: selector)
        let write = unsafeBitCast(imp, to: Write.self)
        return write(image, selector, url.path as NSString, 0)
    }

    /// 裁剪适配车机画布 1024×496。
    static func croppedForCarPlay(_ image: UIImage) -> UIImage {
        let target = CGSize(width: 1024, height: 496)
        let scale = max(target.width / image.size.width, target.height / image.size.height)
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: target)
        return renderer.image { _ in
            image.draw(in: CGRect(x: (target.width - size.width) / 2, y: (target.height - size.height) / 2,
                                  width: size.width, height: size.height))
        }
    }
}
