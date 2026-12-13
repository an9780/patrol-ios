import SwiftUI

// MARK: - 通用列表行组件

/// 树形分类行
struct TreeRow: View {
    let title: String
    var expanded: Bool = false
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .rotationEffect(.degrees(expanded ? 90 : 0))
                .animation(.spring(response: 0.24, dampingFraction: 0.8), value: expanded)
            Text(title)
                .font(.system(size: 15, weight: .medium)).foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 46)
    }
}

/// 历史工单卡片（连续圆角白卡 + 柔和投影）
struct HistoryTaskRow: View {
    let id: String
    let status: String
    let fields: [(String, String)]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(id)
                    .font(.system(size: 15.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(status)
                    .font(.caption.weight(.semibold))
                    .foregroundColor(C.okGreen)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(C.okGreen.opacity(0.14), in: Capsule())
            }
            Divider()

            ForEach(Array(fields.enumerated()), id: \.offset) { _, f in
                HStack(alignment: .top, spacing: 8) {
                    Text(f.0)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 64, alignment: .leading)
                    Text(f.1)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(12)
        .elevatedCard(cornerRadius: 13)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }
}


/// 人员 / 备件选择行（现代原生 iOS 勾选卡片，告别旧式绿底直角条）
struct SelectableGreenRow: View {
    let title: String
    let checked: Bool
    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.body.weight(checked ? .semibold : .regular))
                .foregroundStyle(checked ? C.bar : .primary)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 21))
                .foregroundStyle(checked ? C.bar : Color.secondary.opacity(0.45))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(minHeight: 50)
        .elevatedCard(
            fill: checked ? C.bar.opacity(0.14) : C.surface,
            cornerRadius: 13,
            borderColor: checked ? C.bar.opacity(0.38) : C.cardHairline,
            borderWidth: checked ? 1 : 0.6,
            shadowOpacity: 0.03,
            shadowRadius: 4,
            shadowY: 1
        )
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }
}
