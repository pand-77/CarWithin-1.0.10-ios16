import Foundation
#if canImport(ActivityKit)
import ActivityKit
#endif

/// 锁屏 / 灵动岛胶囊的数据结构。
/// 这个文件要和 PandaActivity 扩展里的同名结构逐字一致，否则 ActivityKit 解不出来。
struct PandaCastAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var startedAt: Date
        var detail: String
    }

    var deviceName: String
}
