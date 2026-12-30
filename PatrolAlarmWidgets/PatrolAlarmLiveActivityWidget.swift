import ActivityKit
import SwiftUI
import WidgetKit

@main
struct PatrolAlarmWidgetBundle: WidgetBundle {
    var body: some Widget {
        PatrolAlarmLiveActivityWidget()
    }
}

struct PatrolAlarmLiveActivityWidget: Widget {
    private static let deepLinkURL = URL(string: "patrolcheckin://data-anomaly")
    private static let ackDeepLinkURL = URL(string: "patrolcheckin://ack-anomaly")

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: PatrolAlarmActivityAttributes.self) { context in
            lockScreenView(state: context.state, isStale: context.isStale)
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                .activityBackgroundTint(backgroundTint(for: context.state))
                .activitySystemActionForegroundColor(.white)
                .widgetURL(Self.deepLinkURL)
        } dynamicIsland: { context in
            let state = context.state
            let isStale = context.isStale
            let accent = accentColor(for: state)
            let pillBg = solidBadgeColor(for: state)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) {
                        Image(systemName: symbolName(for: state))
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(accent)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(kindTitle(for: state))
                                .font(.caption.weight(.bold))
                                .foregroundStyle(accent)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                            Text(state.plantName)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.leading, 4)
                    .dynamicTypeSize(...DynamicTypeSize.xLarge)
                }

                DynamicIslandExpandedRegion(.trailing) {
                    VStack(alignment: .trailing, spacing: 2) {
                        if state.isRecovered {
                            Text("已恢复")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(accent)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        } else if isStale {
                            Text("数据待更新")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        } else {
                            HStack(spacing: 3) {
                                Text("持续")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                Text(state.startedAt, style: .timer)
                                    .font(.caption.weight(.bold).monospacedDigit())
                                    .foregroundStyle(accent)
                                    .multilineTextAlignment(.trailing)
                                    .lineLimit(1)
                                    .frame(minWidth: 46, alignment: .trailing)
                            }
                            if state.ongoingCount > 1 {
                                Text("共 \(state.ongoingCount) 项未恢复")
                                    .font(.caption2.weight(.semibold).monospacedDigit())
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(pillBg, in: Capsule())
                            }
                        }
                    }
                    .padding(.trailing, 4)
                    .dynamicTypeSize(...DynamicTypeSize.xLarge)
                }

                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(alignment: .center, spacing: 6) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(state.pointName)
                                    .font(.subheadline.weight(.bold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                Text(state.detailText)
                                    .font(.caption.weight(.medium).monospacedDigit())
                                    .foregroundStyle(state.isRecovered ? accent : .white.opacity(0.92))
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 6)
                            if !state.isRecovered, let ackURL = Self.ackDeepLinkURL {
                                Link(destination: ackURL) {
                                    HStack(spacing: 3) {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 10, weight: .bold))
                                        Text("已知悉")
                                            .font(.caption2.weight(.bold))
                                    }
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Color.white.opacity(0.18), in: Capsule())
                                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.28), lineWidth: 0.8))
                                }
                            } else {
                                Text("点按查看报告 ›")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.top, 4)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                }
            } compactLeading: {
                Image(systemName: symbolName(for: state))
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(accent)
            } compactTrailing: {
                Text(state.compactTag)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(accent)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .dynamicTypeSize(...DynamicTypeSize.large)
            } minimal: {
                Image(systemName: symbolName(for: state))
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(accent)
            }
            .keylineTint(accent)
            .widgetURL(Self.deepLinkURL)
        }
    }

    @ViewBuilder
    private func lockScreenView(state: PatrolAlarmActivityAttributes.ContentState, isStale: Bool) -> some View {
        let accent = accentColor(for: state)
        let pillBg = solidBadgeColor(for: state)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(accent.opacity(0.22))
                        .frame(width: 30, height: 30)
                    Image(systemName: symbolName(for: state))
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(accent)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(state.plantName) · \(state.pointName)")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(state.detailText)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.88))
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Text(kindTitle(for: state))
                    .font(.caption2.weight(.bold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(pillBg, in: Capsule())
            }

            HStack(spacing: 8) {
                if state.isRecovered {
                    Label(
                        state.recoveredValue.isEmpty ? "已恢复正常" : "恢复读数 \(state.recoveredValue)",
                        systemImage: "checkmark.circle.fill"
                    )
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(accent)
                    .lineLimit(1)
                } else if isStale {
                    Label("数据待更新，点按进入刷新", systemImage: "clock.arrow.circlepath")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.white.opacity(0.76))
                        .lineLimit(1)
                } else {
                    HStack(spacing: 4) {
                        Text("已持续")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.74))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        Text(state.startedAt, style: .timer)
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .foregroundStyle(accent)
                            .lineLimit(1)
                    }
                    if state.ongoingCount > 1 {
                        Text("· 共 \(state.ongoingCount) 项未恢复")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.84))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                Spacer(minLength: 4)
                if !state.isRecovered, let ackURL = Self.ackDeepLinkURL {
                    Link(destination: ackURL) {
                        HStack(spacing: 3) {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10, weight: .bold))
                            Text("已知悉")
                                .font(.caption2.weight(.bold))
                        }
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color.white.opacity(0.20), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.32), lineWidth: 0.8))
                    }
                } else {
                    Text("运营管理 ›")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.70))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func accentColor(for state: PatrolAlarmActivityAttributes.ContentState) -> Color {
        if state.isRecovered || state.kind == "recovered" {
            return Color(red: 0.20, green: 0.84, blue: 0.45)
        }
        if state.kind == "flatline" {
            return Color(red: 1.0, green: 0.65, blue: 0.14)
        }
        return Color(red: 1.0, green: 0.40, blue: 0.38)
    }

    /// 供白字实底胶囊使用的高对比度色值（满足 WCAG AA ≥ 4.5:1）
    private func solidBadgeColor(for state: PatrolAlarmActivityAttributes.ContentState) -> Color {
        if state.isRecovered || state.kind == "recovered" {
            return Color(red: 0.04, green: 0.44, blue: 0.23)
        }
        if state.kind == "flatline" {
            return Color(red: 0.71, green: 0.33, blue: 0.04)
        }
        return Color(red: 0.75, green: 0.13, blue: 0.09)
    }

    private func backgroundTint(for state: PatrolAlarmActivityAttributes.ContentState) -> Color {
        if state.isRecovered || state.kind == "recovered" {
            return Color(red: 0.06, green: 0.16, blue: 0.10).opacity(0.90)
        }
        if state.kind == "flatline" {
            return Color(red: 0.18, green: 0.12, blue: 0.05).opacity(0.92)
        }
        return Color(red: 0.18, green: 0.07, blue: 0.08).opacity(0.92)
    }

    private func symbolName(for state: PatrolAlarmActivityAttributes.ContentState) -> String {
        if state.isRecovered || state.kind == "recovered" {
            return "checkmark.circle.fill"
        }
        return state.kind == "flatline" ? "clock.fill" : "exclamationmark.triangle.fill"
    }

    private func kindTitle(for state: PatrolAlarmActivityAttributes.ContentState) -> String {
        if state.isRecovered || state.kind == "recovered" {
            return "已恢复"
        }
        return state.kind == "flatline" ? "数据同值" : "数据超标"
    }
}
