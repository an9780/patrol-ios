import SwiftUI

// MARK: - 维保列表（严格照 res/layout/item_maintenance.xml 还原）

@MainActor
final class MaintainStore: ObservableObject {
    @Published var rows: [GenericRow] = []
    @Published var loading = false
    @Published private(set) var loadingMore = false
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
            updatedAt = nil
        }
        let requestedPage = nextPage ? page + 1 : 1
        requestNumber += 1
        let request = requestNumber
        loading = true
        if nextPage { loadingMore = true }
        error = nil
        defer {
            if requestNumber == request {
                loading = false
                loadingMore = false
            }
        }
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
            guard let rawRows = Net.objectRows(records) else {
                throw APIError.message(Net.message(raw, fallback: "后台未返回维保工单"))
            }
            let baseOffset = (requestedPage - 1) * pageSize
            let incoming = rawRows.enumerated().map { GenericRow.from($0.element, index: baseOffset + $0.offset) }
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
    @ObservedObject private var userDirectory = UserDirectoryCache.shared
    @Environment(\.dismiss) private var dismiss
    @State private var status = ""
    @State private var start = DateRangeBar.calendar.dateInterval(of: .month, for: Date())?.start ?? Date()
    @State private var end = Date()
    @State private var lastLoadedTaskKey = ""

    private func reload(nextPage: Bool = false) async {
        await store.load(unit: app.unit, start: start, end: end, status: status, nextPage: nextPage)
        userDirectory.learn(from: store.rows.map(\.raw))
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

            VStack(spacing: 4) {
                DateRangeBar(start: $start, end: $end)
                Picker("工单状态", selection: $status) {
                    Text("全部").tag("")
                    Text("已开始").tag("1")
                    Text("处理中").tag("2")
                    Text("已完成").tag("3")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
                .onChange(of: status) { _ in Haptics.selection() }
            }

            if let error = store.error, !store.rows.isEmpty {
                Text(error).font(.footnote).foregroundColor(.red).padding(.bottom, 4)
            }

            let showInitialLoading = store.loading && store.updatedAt == nil && store.rows.isEmpty
            PullRefreshScrollView(updatedAt: store.updatedAt,
                                  centerShortContent: !showInitialLoading && store.rows.isEmpty,
                                  refresh: { await reload() }) {
                if showInitialLoading {
                    WorkOrderSkeletonList()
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
                                    .environmentObject(app)
                                    .hideTabBar()
                            } label: {
                                maintainCard(r)
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                            .onAppear {
                                if store.hasMore && !store.loading && r.id == store.rows.last?.id {
                                    Task { await reload(nextPage: true) }
                                }
                            }
                        }
                        if store.loadingMore {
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
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .task(id: "\(app.unit)|\(start.timeIntervalSince1970)|\(end.timeIntervalSince1970)|\(status)|\(app.foregroundRefresh)") {
            Task { await userDirectory.ensureLoaded() }
            let key = "\(app.unit)|\(start.timeIntervalSince1970)|\(end.timeIntervalSince1970)|\(status)|\(app.foregroundRefresh)"
            if store.updatedAt != nil && store.error == nil && lastLoadedTaskKey == key { return }
            lastLoadedTaskKey = key
            await reload()
            userDirectory.learn(from: store.rows.map(\.raw))
        }
    }

    private func maintainCard(_ row: GenericRow) -> some View {
        let meta = MaintainOrderMeta(order: row, fallbackPlant: app.unitName, userDirectory: userDirectory.namesByID)
        let badgeColor = statusColor(meta.statusCode)
        let issuerInfo = WorkOrderIssuerInfo(person: meta.issuer, time: meta.issuedAt)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(meta.plantName)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(C.text)
                    .lineLimit(1)
                if !meta.monthText.isEmpty {
                    Text(meta.monthText)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(C.bar)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(C.bar.opacity(0.11), in: Capsule())
                }
                Spacer(minLength: 6)
                Text(meta.statusText)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(badgeColor)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(badgeColor.opacity(0.12), in: Capsule())
            }
            if !meta.orderTitle.isEmpty && meta.orderTitle != meta.plantName {
                Text(meta.orderTitle)
                    .font(.system(size: 14))
                    .foregroundStyle(C.bodyText)
                    .lineLimit(1)
            }
            if !issuerInfo.isEmpty {
                WorkOrderIssuerLine(label: "下发", info: issuerInfo)
            }
            HStack(spacing: 6) {
                if !row.id.isEmpty {
                    Text("单号 " + row.id)
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundStyle(C.grayText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .elevatedCard(cornerRadius: 13, shadowRadius: 5)
    }

    private func statusColor(_ s: String) -> Color {
        switch s {
        case "1": return C.bar
        case "2": return C.warnOrange
        case "3": return C.infoTeal
        default:  return .secondary
        }
    }
}
