import SwiftUI

// MARK: - 原版列表行组件（逐条对应 APK 的 item_*.xml）

/// item_equipment_class.xml：16sp 文本，padding 5，下方 0.2dp #9FA2A3 分隔线
struct SimpleTextRow: View {
    let text: String
    var body: some View {
        VStack(spacing: 0) {
            Text(text)
                .font(.system(size: 16)).foregroundColor(.black)
                .padding(5)
                .frame(maxWidth: .infinity, alignment: .leading)
            Rectangle().fill(Color(hex: 0x9FA2A3)).frame(height: 0.2)
        }
    }
}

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
                .font(.system(size: 16, weight: .medium)).foregroundStyle(.primary)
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
                    .foregroundColor(Color(hex: 0x0E8F4E))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color(hex: 0xE6F7EE), in: Capsule())
            }
            Divider()

            ForEach(Array(fields.enumerated()), id: \.offset) { _, f in
                HStack(alignment: .top, spacing: 8) {
                    Text(f.0)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 64, alignment: .leading)
                    Text(f.1)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(14)
        .elevatedCard(cornerRadius: 14)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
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
                .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 21))
                .foregroundStyle(checked ? C.bar : Color.secondary.opacity(0.45))
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 50)
        .elevatedCard(
            fill: checked ? C.bar.opacity(0.08) : Color.white,
            cornerRadius: 14,
            borderColor: checked ? C.bar.opacity(0.32) : Color.black.opacity(0.05),
            borderWidth: checked ? 1 : 0.6,
            shadowOpacity: 0.03,
            shadowRadius: 4,
            shadowY: 1
        )
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }
}

/// item_measurepoint.xml：48dp 行，图标 45dp，名称 15sp（权重 6）/ 值 15sp（权重 3）/ 按钮（权重 3）
struct MeasurePointRow: View {
    let name: String
    let value: String
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Image("iv_cod")
                    .resizable().scaledToFit()
                    .padding(8).frame(width: 45, height: 45)
                HStack(spacing: 0) {
                    Text(name)
                        .font(.system(size: 15)).foregroundColor(.black)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .layoutPriority(6)
                    Text(value)
                        .font(.system(size: 15)).foregroundColor(.black)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .layoutPriority(3)
                    Image("green_btn")
                        .resizable().scaledToFit()
                        .padding(9).frame(maxWidth: .infinity, maxHeight: 45)
                        .layoutPriority(3)
                }
                .frame(height: 45)
            }
            .frame(height: 45)
            Rectangle().fill(Color(hex: 0xDADDE2)).frame(height: 0.7)
        }
        .frame(height: 48)
    }
}
