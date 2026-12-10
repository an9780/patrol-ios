import SwiftUI

// MARK: - 维保列表（严格照 res/layout/item_maintenance.xml 还原）

@MainActor
final class MaintainStore: ObservableObject {
    @Published var rows: [GenericRow] = []
    @Published var loading = false
    @Published var error: String?
    @Published private(set) var hasMore = false
    @Published private(set) var updatedAt: Date?
    private var page = 0
    private let pageSize = 20
    private var requestNumber = 0
    private var lastFilter = ""

    private static let dateFormatter: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "Asia/Shanghai")
        format.dateFormat = "yyyy-MM-dd"
        return format
    }()

    func load(unit: String, start: Date, end: Date, status: String, nextPage: Bool = false) async {
        guard DateRangeBar.calendar.compare(start, to: end, toGranularity: .day) != .orderedDescending else {
            error = "开始日期应早于结束日期"
            loading = false
            return
        }
        let format = Self.dateFormatter
        let from = format.string(from: start)
        let through = format.string(from: end)
        let filterKey = "\(unit)|\(from)|\(through)|\(status)"
        if nextPage {
            guard filterKey == lastFilter, !loading, hasMore else { return }
        }
        if filterKey != lastFilter {
            lastFilter = filterKey
            rows = []
            page = 0
            hasMore = false
        }
        let requestedPage = nextPage ? page + 1 : 1
        requestNumber += 1
        let request = requestNumber
        loading = true
        error = nil
        defer { if requestNumber == request { loading = false } }
        do {
            var fields = ["page": String(requestedPage), "rows": String(pageSize), "sort": "insdt", "order": "desc",
                          "companyid": unit, "begin_time": from,
                          "end_time": through]
            if !status.isEmpty { fields["status"] = status }
            let raw = try await Net.shared.getQuery("SIPAIIS_Equipment/maintenance/getListMaintenance.do", fields)
            try Task.checkCancellation()
            guard requestNumber == request else { return }
            let root = Net.dict(raw)
            let result = Net.dict(root["result"])
            let records = root["rows"] ?? result["rows"] ?? raw
            let incoming = Net.array(records).enumerated().map { GenericRow.from($0.element, index: $0.offset) }
            if nextPage {
                var seen = Set(rows.map(\.id))
                rows.append(contentsOf: incoming.filter { seen.insert($0.id).inserted })
            } else {
                rows = incoming
                updatedAt = Date()
            }
            page = requestedPage
            let total = max(Net.int(root, "total"), Net.int(result, "total"))
            hasMore = !incoming.isEmpty && (total > 0 ? page * pageSize < total : incoming.count == pageSize)
        } catch {
            if requestNumber == request && !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}

struct MaintainScreen: View {
    @EnvironmentObject var app: AppState
    @StateObject private var store = MaintainStore()
    @Environment(\.dismiss) private var dismiss
    @State private var status = ""
    @State private var start = DateRangeBar.calendar.dateInterval(of: .month, for: Date())?.start ?? Date()
    @State private var end = Date()

    private func reload(nextPage: Bool = false) async {
        await store.load(unit: app.unit, start: start, end: end, status: status, nextPage: nextPage)
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(
                title: "保养工单",
                trailing: app.orgUnits.count > 1 ? AnyView(
                    Menu {
                        ForEach(app.orgUnits) { node in
                            Button {
                                if app.unit != node.id {
                                    Haptics.selection()
                                    app.unit = node.id
                                }
                            } label: {
                                let indent = String(repeating: "　", count: min(node.depth, 3))
                                let prefix = node.isAggregate ? "[\(node.levelBadge)] " : ""
                                let label = "\(indent)\(prefix)\(node.name)"
                                if app.unit == node.id { Label(label, systemImage: "checkmark") }
                                else { Text(label) }
                            }
                        }
                    } label: {
                        HeaderGlassPill(subtlePillOnLegacy: true) {
                            HStack(spacing: 3) {
                                Text(app.unitName).font(.caption.weight(.medium)).lineLimit(1)
                                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                        }
                        .frame(maxWidth: 112, minHeight: 44, alignment: .trailing)
                    }
                ) : nil,
                back: { dismiss() }
            )

            VStack(spacing: 6) {
                DateRangeBar(start: $start, end: $end)
                AdaptiveGlassContainer(spacing: 8) {
                    HStack(spacing: 8) {
                        ForEach(["", "1", "2", "3"], id: \.self) { value in
                            let title = value.isEmpty ? "全部状态" : statusText(value)
                            let selected = status == value
                            Button {
                                Haptics.selection()
                                status = value
                            } label: {
                                Text(title)
                                    .font(.caption.weight(selected ? .semibold : .medium))
                                    .foregroundStyle(selected ? .white : .primary)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .liquidGlassChip(selected: selected)
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                        }
                        Spacer()
                    }
                    .padding(.vertical, 4)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 4)
            }

            if let error = store.error, !store.rows.isEmpty {
                Text(error).font(.footnote).foregroundColor(.red).padding(.bottom, 4)
            }

            PullRefreshScrollView(updatedAt: store.updatedAt,
                                  centerShortContent: store.rows.isEmpty,
                                  refresh: { await reload() }) {
                if store.loading && store.rows.isEmpty {
                    ProgressView()
                } else if store.rows.isEmpty {
                    VStack(spacing: 10) {
                        EmptyHint(text: store.error ?? "暂无维保工单")
                        if store.error != nil {
                            Button("重试") { Task { await reload() } }
                        }
                    }
                } else {
                    LazyVStack(spacing: 10) {
                        ForEach(store.rows) { r in
                            NavigationLink {
                                MaintainDetailScreen(order: r)
                            } label: {
                                maintainCard(r)
                            }
                            .buttonStyle(.plain)
                        }
                        if store.loading {
                            ProgressView().padding()
                        } else if store.hasMore {
                            Button("加载更多") { Task { await reload(nextPage: true) } }
                                .frame(minHeight: 44)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                }
            }
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea(edges: .bottom))
        .navigationBarHidden(true)
        .task(id: "\(app.unit)|\(start.timeIntervalSince1970)|\(end.timeIntervalSince1970)|\(status)|\(app.foregroundRefresh)") {
            await reload()
        }
    }

    private func maintainCard(_ row: GenericRow) -> some View {
        let company = Net.dict(row.raw["company"])
        let name = Net.str(company, "name")
        let date = Net.str(row.raw, "insdt")
        let badgeColor = statusColor(row.status)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(name.isEmpty ? (row.subtitle.isEmpty ? row.title : row.subtitle) : name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text(statusText(row.status))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(badgeColor)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(badgeColor.opacity(0.12), in: Capsule())
            }
            HStack(spacing: 12) {
                if !date.isEmpty {
                    Label(String(date.prefix(10)), systemImage: "calendar")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if !row.id.isEmpty {
                    Text("单号 \(row.id.prefix(12))")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .elevatedCard(cornerRadius: 14, shadowRadius: 5)
    }

    private func statusColor(_ s: String) -> Color {
        switch s {
        case "1": return C.bar
        case "2": return Color(hex: 0xFB8C00)
        case "3": return Color(hex: 0x00897B)
        default:  return .secondary
        }
    }

    private func statusText(_ s: String) -> String {
        switch s {
        case "1": return "已开始"
        case "2": return "处理中"
        case "3": return "已完成"
        default:  return s
        }
    }
}
