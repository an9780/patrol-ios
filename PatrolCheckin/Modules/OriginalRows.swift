import SwiftUI

// MARK: - 通用列表行组件

/// 树形分类行
struct TreeRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let title: String
    var expanded: Bool = false
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .rotationEffect(.degrees(expanded ? 90 : 0))
                .animation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.8), value: expanded)
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: 15, weight: .medium)).foregroundStyle(C.text)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 46)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityValue(expanded ? "已展开" : "已折叠")
    }
}

/// 历史工单卡片（连续圆角白卡 + 柔和投影 + 语义状态徽章）
struct HistoryTaskRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let id: String
    let status: String
    let fields: [(String, String)]

    private var statusColor: Color {
        if status.contains("退回") || status.contains("驳回") || status.contains("失败") || status.contains("异常") {
            return C.dangerRed
        }
        if status.contains("待") || status.contains("未") {
            return C.warnOrange
        }
        if status.contains("处理中") || status.contains("进行中") || status.contains("办理中") {
            return C.barAccent
        }
        return C.okGreen
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(id)
                    .font(.system(size: 15.5, weight: .semibold))
                    .foregroundStyle(C.text)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !status.isEmpty {
                    StatusPill(text: status, color: statusColor)
                }
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            Divider()

            ForEach(Array(fields.enumerated()), id: \.offset) { _, f in
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(f.0)
                            .font(.caption)
                            .foregroundStyle(C.sub)
                        Text(f.1)
                            .font(.subheadline)
                            .foregroundStyle(C.bodyText)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(f.0)
                            .font(.caption)
                            .foregroundStyle(C.sub)
                            .lineLimit(1)
                            .frame(minWidth: 64, alignment: .leading)
                            .fixedSize(horizontal: true, vertical: false)
                        Text(f.1)
                            .font(.subheadline)
                            .foregroundStyle(C.bodyText)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .padding(14)
        .elevatedCard(cornerRadius: 14)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}


/// 人员 / 备件选择行（深浅自适应高对比度勾选卡片，含 VoiceOver 选中状态）
struct SelectableGreenRow: View {
    let title: String
    let checked: Bool
    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.body.weight(checked ? .semibold : .regular))
                .foregroundStyle(checked ? C.barAccent : C.text)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 21))
                .foregroundStyle(checked ? C.barAccent : C.mutedIcon)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(minHeight: 50)
        .elevatedCard(
            fill: checked ? C.doingBg : C.surface,
            cornerRadius: 14,
            borderColor: checked ? C.barAccent.opacity(0.45) : C.cardHairline,
            borderWidth: checked ? 1.1 : 0.65,
            shadowOpacity: 0.03,
            shadowRadius: 4,
            shadowY: 1
        )
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(checked ? .isSelected : [])
    }
}
