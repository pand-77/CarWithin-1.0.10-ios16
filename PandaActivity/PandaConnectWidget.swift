import AppIntents
import SwiftUI
import WidgetKit

extension Notification.Name {
    /// 桌面/锁屏小组件或控制中心点了「开始连接」时，在 App 进程里收到这条通知。
    static let pandaConnectRequested = Notification.Name("panda.connectRequested")
}

// MARK: - 桌面 / 锁屏小组件

struct ConnectEntry: TimelineEntry {
    let date: Date
}

struct ConnectProvider: TimelineProvider {
    func placeholder(in context: Context) -> ConnectEntry { ConnectEntry(date: Date()) }
    func getSnapshot(in context: Context, completion: @escaping (ConnectEntry) -> Void) {
        completion(ConnectEntry(date: Date()))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<ConnectEntry>) -> Void) {
        completion(Timeline(entries: [ConnectEntry(date: Date())], policy: .never))
    }
}

struct PandaConnectWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "com.guodutongxun.panda.widget.connect", provider: ConnectProvider()) { entry in
            ConnectWidgetView(entry: entry)
                .widgetURL(URL(string: "panda://connect"))
        }
        .configurationDisplayName("连接车机")
        .description("点一下打开熊猫车机互联并开始投屏")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryCircular, .accessoryRectangular])
    }
}

struct ConnectWidgetView: View {
    @Environment(\.widgetFamily) private var family
    var entry: ConnectEntry

    var body: some View {
        switch family {
        case .accessoryCircular: circular
        case .accessoryRectangular: rectangular
        default: card
        }
    }

    private var circular: some View {
        ZStack {
            AccessoryWidgetBackground()
            VStack(spacing: 0) {
                Image(systemName: "car.fill")
                    .font(.system(size: 16, weight: .semibold))
                Text("连接")
                    .font(.system(size: 9, weight: .semibold))
            }
        }
    }

    private var rectangular: some View {
        HStack(spacing: 8) {
            Image(systemName: "car.fill")
                .font(.system(size: 20, weight: .semibold))
            VStack(alignment: .leading, spacing: 1) {
                Text("熊猫车机互联")
                    .font(.system(size: 13, weight: .semibold))
                Text("点击开始连接")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                Circle().fill(Color.green.opacity(0.18))
                Image(systemName: "car.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(Color.green)
            }
            .frame(width: 44, height: 44)
            Spacer(minLength: 0)
            Text("熊猫车机互联")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.white)
            Text("点击开始连接")
                .font(.system(size: 11))
                .foregroundStyle(Color.white.opacity(0.65))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .pandaWidgetBackground(Color.black)
    }
}

extension View {
    @ViewBuilder
    func pandaWidgetBackground(_ color: Color) -> some View {
        if #available(iOSApplicationExtension 17.0, *) {
            containerBackground(for: .widget) { color }
        } else {
            background(color)
        }
    }
}
