import UIKit

/// 棱角背景里的一块折面：normalized 坐标（0…1）的多边形 + 平涂色。
struct PandaFacet {
    let points: [CGPoint]
    let color: UIColor
}

/// 应用内两套配色主题：樱花粉 / 竹叶青。
/// 只影响视觉（背景图、车卡图、强调色、按钮渐变、状态胶囊、光环），不动任何功能与选项。
enum PandaTheme: String, CaseIterable {
    case sakura
    case bamboo

    var displayName: String { self == .sakura ? "樱花粉" : "竹叶青" }

    /// 主页右上角切换按钮的图标：显示「另一个」主题的意象，点了就切过去。
    var toggleSymbol: String { self == .sakura ? "leaf.fill" : "camera.macro" }
    var toggleTint: UIColor { self == .sakura ? PandaTheme.bamboo.accent : PandaTheme.sakura.accent }

    // MARK: - 文字与底色

    /// 压在背景上的主文字（标题）
    var ink: UIColor {
        self == .sakura ? UIColor(red: 0.545, green: 0.078, blue: 0.216, alpha: 1)
                        : UIColor(red: 0.118, green: 0.216, blue: 0.204, alpha: 1)
    }
    var text: UIColor {
        self == .sakura ? UIColor(red: 0.227, green: 0.165, blue: 0.180, alpha: 1)
                        : UIColor(red: 0.137, green: 0.204, blue: 0.196, alpha: 1)
    }
    var secondary: UIColor { text.withAlphaComponent(0.58) }

    /// 强调色（胶囊底、图标、底栏选中）
    var accent: UIColor {
        self == .sakura ? UIColor(red: 0.878, green: 0.318, blue: 0.478, alpha: 1)
                        : UIColor(red: 0.176, green: 0.702, blue: 0.592, alpha: 1)
    }
    var stroke: UIColor { accent.withAlphaComponent(0.18) }
    var navy: UIColor {
        self == .sakura ? UIColor(red: 0.992, green: 0.945, blue: 0.953, alpha: 1)
                        : UIColor(red: 0.945, green: 0.980, blue: 0.972, alpha: 1)
    }
    var card: UIColor {
        self == .sakura ? UIColor(red: 1.0, green: 0.969, blue: 0.976, alpha: 1)
                        : UIColor(red: 0.949, green: 0.988, blue: 0.980, alpha: 1)
    }
    var onAccent: UIColor { .white }

    // MARK: - 背景渐变（无图时的兜底底色）

    var bgTop: UIColor {
        self == .sakura ? UIColor(red: 1.0, green: 0.945, blue: 0.957, alpha: 1)
                        : UIColor(red: 0.929, green: 0.980, blue: 0.969, alpha: 1)
    }
    var bgMid: UIColor {
        self == .sakura ? UIColor(red: 0.996, green: 0.906, blue: 0.929, alpha: 1)
                        : UIColor(red: 0.878, green: 0.957, blue: 0.941, alpha: 1)
    }
    var bgBottom: UIColor {
        self == .sakura ? UIColor(red: 1.0, green: 0.965, blue: 0.973, alpha: 1)
                        : UIColor(red: 0.945, green: 0.984, blue: 0.976, alpha: 1)
    }

    // MARK: - 纯色棱角背景（主页与设置页共用）

    /// 底色：一整块平涂，不铺渐变。
    var facetBase: UIColor {
        self == .sakura ? UIColor(red: 0.984, green: 0.867, blue: 0.910, alpha: 1)
                        : UIColor(red: 0.902, green: 0.961, blue: 0.933, alpha: 1)
    }

    /// 折面：normalized 坐标（0…1）连出的多边形，硬边平涂。
    /// 造型照参考图：从屏幕上沿往下切出一条折线（两个山脊 + 两个谷），
    /// 折面比底色更亮一点，像一张纸被折过，全部是直线硬边。
    var facets: [PandaFacet] {
        let pale, fold, cool: UIColor
        switch self {
        case .sakura:
            pale = UIColor(red: 0.988, green: 0.914, blue: 0.945, alpha: 1)   // 折面主体（比底色亮一点）
            fold = UIColor(red: 0.961, green: 0.871, blue: 0.914, alpha: 1)   // 折回去的暗面
            cool = UIColor(red: 0.965, green: 0.918, blue: 0.969, alpha: 1)   // 带一点藕紫的远面
        case .bamboo:
            pale = UIColor(red: 0.945, green: 0.980, blue: 0.965, alpha: 1)
            fold = UIColor(red: 0.894, green: 0.949, blue: 0.925, alpha: 1)
            cool = UIColor(red: 0.925, green: 0.965, blue: 0.984, alpha: 1)
        }
        return [
            // 1. 折面带：上沿贴屏幕顶，下沿是「山脊—谷—山脊—谷」的硬折线
            PandaFacet(points: [
                CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 0.255),
                CGPoint(x: 0.175, y: 0.145), CGPoint(x: 0.365, y: 0.295),
                CGPoint(x: 0.585, y: 0.128), CGPoint(x: 0.79, y: 0.268),
                CGPoint(x: 1, y: 0.168), CGPoint(x: 1, y: 0)
            ], color: pale),
            // 2. 左山脊外侧的暗面：从谷底斜切回屏幕左边，做出厚度
            PandaFacet(points: [
                CGPoint(x: 0, y: 0.255), CGPoint(x: 0.175, y: 0.145),
                CGPoint(x: 0.365, y: 0.295), CGPoint(x: 0.175, y: 0.36)
            ], color: fold),
            // 3. 右山脊外侧的远面，冷一点点
            PandaFacet(points: [
                CGPoint(x: 0.585, y: 0.128), CGPoint(x: 1, y: 0.168),
                CGPoint(x: 1, y: 0.30), CGPoint(x: 0.79, y: 0.268)
            ], color: cool)
        ]
    }

    // MARK: - 图片资源

    var sceneryImageName: String { self == .sakura ? "HomeScenicBG" : "BambooScenicBG" }
    var carImageName: String { self == .sakura ? "HomeCardScene" : "BambooCardScene" }
    /// 未连接时用的车卡：同一张图但没有车旁那几条流光（车灯不亮）
    var carIdleImageName: String { self == .sakura ? "HomeCardSceneIdle" : "BambooCardSceneIdle" }

    // MARK: - 大按钮渐变

    var buttonTop: UIColor {
        self == .sakura ? UIColor(red: 0.98, green: 0.63, blue: 0.73, alpha: 1)
                        : UIColor(red: 0.639, green: 0.937, blue: 0.858, alpha: 1)
    }
    var buttonMid: UIColor {
        self == .sakura ? UIColor(red: 0.91, green: 0.38, blue: 0.55, alpha: 1)
                        : UIColor(red: 0.286, green: 0.808, blue: 0.706, alpha: 1)
    }
    var buttonDeep: UIColor {
        self == .sakura ? UIColor(red: 0.85, green: 0.24, blue: 0.45, alpha: 1)
                        : UIColor(red: 0.157, green: 0.663, blue: 0.576, alpha: 1)
    }
    var buttonShadow: UIColor {
        self == .sakura ? UIColor(red: 0.85, green: 0.28, blue: 0.47, alpha: 1)
                        : UIColor(red: 0.106, green: 0.549, blue: 0.478, alpha: 1)
    }

    /// 状态行左侧圆形图标底
    var iconBubble: UIColor {
        self == .sakura ? UIColor(red: 0.96, green: 0.55, blue: 0.68, alpha: 0.92)
                        : UIColor(red: 0.318, green: 0.804, blue: 0.706, alpha: 0.92)
    }

    /// 车卡上那圈会呼吸的光环
    var ring: UIColor {
        self == .sakura ? UIColor(red: 0.99, green: 0.63, blue: 0.78, alpha: 1)
                        : UIColor(red: 0.470, green: 0.965, blue: 0.855, alpha: 1)
    }
    /// 连接成功后车身周围那层柔光
    var glow: UIColor {
        self == .sakura ? UIColor(red: 1.0, green: 0.93, blue: 0.86, alpha: 1)
                        : UIColor(red: 0.78, green: 1.0, blue: 0.94, alpha: 1)
    }

    /// 背景上那层白纱的浓度（顶部标题区最重，中间最轻）
    var scrimAlphas: [CGFloat] {
        self == .sakura ? [0.72, 0.34, 0.06, 0.16, 0.52]
                        : [0.52, 0.20, 0.02, 0.10, 0.34]
    }
    var scrimTint: UIColor {
        self == .sakura ? .white : UIColor(red: 0.94, green: 1.0, blue: 0.97, alpha: 1)
    }

}

enum ThemeStore {
    private static let key = "pandaHomeTheme"

    static var current: PandaTheme {
        get { PandaTheme(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .sakura }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }

    static func toggle() { current = current == .sakura ? .bamboo : .sakura }
}