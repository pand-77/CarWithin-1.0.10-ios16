import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

/// 和 App 里 App/LiveCastAttributes.swift 逐字一致（ActivityKit 靠它配对）。
struct PandaCastAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var startedAt: Date
        var detail: String
    }

    var deviceName: String
}

extension Notification.Name {
    static let pandaStopRequested = Notification.Name("panda.stopRequested")
}

/// 胶囊上的停止按钮：openAppWhenRun 让这段代码在 App 进程里执行，App 收到通知后停投屏。
struct StopCastIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "停止投屏"
    static var openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult {
        NotificationCenter.default.post(name: .pandaStopRequested, object: nil)
        for activity in Activity<PandaCastAttributes>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
        return .result()
    }
}

@main
struct PandaActivityBundle: WidgetBundle {
    var body: some Widget {
        PandaCastLiveActivity()
        PandaConnectWidget()
    }
}

struct PandaCastLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: PandaCastAttributes.self) { context in
            PandaCastCard(context: context)
                .activityBackgroundTint(Color.black)
                .activitySystemActionForegroundColor(Color.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 8) {
                        Image(systemName: "play.tv.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Color.green)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("熊猫投屏")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(Color.white)
                            Text(context.state.detail)
                                .font(.system(size: 11))
                                .foregroundStyle(Color.white.opacity(0.65))
                        }
                    }
                    .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    StopButton()
                        .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack {
                        Text(context.attributes.deviceName)
                            .font(.system(size: 12))
                            .foregroundStyle(Color.white.opacity(0.65))
                        Spacer()
                        Text(context.state.startedAt, style: .timer)
                            .font(.system(size: 13, weight: .medium).monospacedDigit())
                            .foregroundStyle(Color.white)
                    }
                    .padding(.horizontal, 4)
                }
            } compactLeading: {
                Image(systemName: "play.tv.fill")
                    .foregroundStyle(Color.green)
            } compactTrailing: {
                Text(context.state.startedAt, style: .timer)
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(Color.white)
                    .frame(maxWidth: 48)
            } minimal: {
                Image(systemName: "play.tv.fill")
                    .foregroundStyle(Color.green)
            }
            .keylineTint(Color.green)
        }
    }
}

/// 锁屏卡片：黑底圆角，左边绿色图标，中间两行字，右边白色圆角停止按钮。
struct PandaCastCard: View {
    let context: ActivityViewContext<PandaCastAttributes>

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(LinearGradient(colors: [Color(red: 0.20, green: 0.78, blue: 0.36),
                                                  Color(red: 0.11, green: 0.60, blue: 0.27)],
                                         startPoint: .top, endPoint: .bottom))
                    .frame(width: 38, height: 38)
                Image(systemName: "play.tv.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Color.white)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text("熊猫投屏")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color.white)
                HStack(spacing: 6) {
                    Text(context.state.detail)
                        .font(.system(size: 12))
                        .foregroundStyle(Color.white.opacity(0.65))
                    Text(context.state.startedAt, style: .timer)
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                        .foregroundStyle(Color.white.opacity(0.85))
                }
            }
            Spacer(minLength: 8)
            StopButton()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

struct StopButton: View {
    var body: some View {
        if #available(iOSApplicationExtension 17.0, *) {
            Button(intent: StopCastIntent()) { glyph }
                .buttonStyle(.plain)
        } else {
            // iOS 16 的实时活动不支持按钮意图，只画图标，停止仍在 App 里点。
            glyph
        }
    }

    private var glyph: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.white)
                .frame(width: 44, height: 28)
            Image(systemName: "stop.fill")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(Color.black)
        }
    }
}
