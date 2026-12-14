import SwiftUI

private enum AbnormalHistoryStatus: String, CaseIterable, Identifiable {
    case all = ""
    case processing = "0"
    case completed = "1"
    case pending = "2"
    case closed = "3"
    case returned = "4"

    var id: Self { self }
    var title: String {
        switch self {
        case .all: return "全部"
        case .processing: return "工单处理中"
        case .completed: return "已完成"
        case .pending: return "待处理"
        case .closed: return "已关闭"
        case .returned: return "已退回"
        }
    }
}

@MainActor
final class HistoryStore: ObservableObject {
    @Published var rows: [[String: Any]] = []
    @Published var loading = false
    @Published private(set) var loadingMore = false
    @Published var error: String?
    @Published private(set) var lastFailedWasNextPage = false
    @Published private(set) var hasMore = false
    @Published private(set) var updatedAt: Date?
    @Published private(set) var hasLoadedCurrent = false
    private var page = 0
    private var requestNumber = 0
    private let pageSize = 20
    private var filter: Filter?
    private var cache: [Filter: [[String: Any]]] = [:]
    private var cacheDates: [Filter: Date] = [:]

    private struct Filter: Equatable, Hashable {
        let unit: String
        let abnormal: Bool
        let status: String
    }

    func load(unit: String, abnormal: Bool, status: String, nextPage: Bool = false) async {
        let nextFilter = Filter(unit: unit, abnormal: abnormal, status: status)
        let effectiveNextPage = nextPage && filter == nextFilter
        guard !effectiveNextPage || !loading else { return }
        requestNumber += 1
        let request = requestNumber
        if filter != nextFilter {
            filter = nextFilter
            if let cached = cache[nextFilter] {
                rows = cached
                hasLoadedCurrent = true
                updatedAt = cacheDates[nextFilter]
            } else {
                rows = []
                hasLoadedCurrent = false
                updatedAt = nil
            }
            page = rows.isEmpty ? 0 : 1
            hasMore = false
        }
        loading = true
        loadingMore = effectiveNextPage
        error = nil
        lastFailedWasNextPage = false
        defer {
            if request == requestNumber {
                loading = false
                loadingMore = false
            }
        }
        let requestedPage = effectiveNextPage ? page + 1 : 1
        var parameters = [
            "page": String(requestedPage),
            "rows": String(pageSize),
            "search_name": "",
            "sort": "insdt",
            "order": "desc"
        ]
        let path: String
        if abnormal {
            path = "SIPAIIS_DataCenter/maintenance/abnormity/getList.do"
            parameters["unitId"] = unit
            parameters["pSectionId"] = ""
            parameters["status"] = status
        } else {
            path = "SIPAIIS_Equipment/maintenance/getMDetailList.do"
            parameters["type"] = "3"
            parameters["search_code"] = unit
            parameters["status"] = "1"
        }
        do {
            let raw = try await Net.shared.query(path, parameters)
            try Task.checkCancellation()
            guard request == requestNumber else { return }
            let root = Net.dict(raw)
            let nested = Net.dict(root["result"])
            guard let result = root["rows"] ?? nested["rows"] ?? (raw as? [[String: Any]]) else {
                throw APIError.message("服务未返回历史记录")
            }
            let received = Net.array(result)
            if effectiveNextPage {
                var seen = Set(rows.map { Net.str($0, "id") }.filter { !$0.isEmpty })
                rows.append(contentsOf: received.filter {
                    let id = Net.str($0, "id")
                    return id.isEmpty || seen.insert(id).inserted
                })
            } else {
                var seen = Set<String>()
                let deduped = received.filter {
                    let id = Net.str($0, "id")
                    return id.isEmpty || seen.insert(id).inserted
                }
                rows = deduped
                cache[nextFilter] = deduped
                let now = Date()
                cacheDates[nextFilter] = now
                updatedAt = now
                hasLoadedCurrent = true
            }
            page = requestedPage
            let total = max(Net.int(root, "total"), Net.int(nested, "total"))
            hasMore = !received.isEmpty && (total > 0 ? page * pageSize < total : received.count == pageSize)
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && request == requestNumber {
                self.error = error.localizedDescription
                self.lastFailedWasNextPage = effectiveNextPage
            }
        }
    }
}

struct HistoryListScreen: View {
    @EnvironmentObject var app: AppState
    @StateObject private var store = HistoryStore()
    @ObservedObject private var userDirectory = UserDirectoryCache.shared
    @Environment(\.dismiss) private var dismiss
    let abnormal: Bool
    @State private var status: AbnormalHistoryStatus = .all
    @State private var lastLoadedKey = ""
    @State private var selectedRecord: IdentifiableHistoryRow?

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: abnormal ? "异常记录" : "缺陷记录", back: { dismiss() })

            if abnormal {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(AbnormalHistoryStatus.allCases) { option in
                            let selected = status == option
                            Button {
                                Haptics.selection()
                                status = option
                            } label: {
                                Text(option.title)
                                    .font(.caption.weight(selected ? .semibold : .medium))
                                    .foregroundStyle(selected ? .white : .primary)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .liquidGlassChip(selected: selected)
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                            .accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                }
                .padding(.top, 2)
            }

            records
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .push(item: $selectedRecord) { item in
            HistoryDetailScreen(record: item.data, abnormal: abnormal)
                .environmentObject(app)
        }
        .task(id: "\(app.unit)|\(status.rawValue)|\(app.foregroundRefresh)") {
            Task { await userDirectory.ensureLoaded() }
            let key = "\(app.unit)|\(status.rawValue)|\(app.foregroundRefresh)"
            if store.hasLoadedCurrent && store.error == nil && lastLoadedKey == key { return }
            await reload()
            if store.error == nil {
                lastLoadedKey = key
            }
        }
    }

    private struct IdentifiableHistoryRow: Identifiable {
        let id: String
        let index: Int
        let data: [String: Any]
    }

    private var indexedRows: [IdentifiableHistoryRow] {
        var seen = Set<String>()
        return store.rows.enumerated().map { idx, row in
            let rawID = Net.str(row, "id")
            let stableID = (!rawID.isEmpty && seen.insert(rawID).inserted) ? rawID : "hist-\(idx)"
            return IdentifiableHistoryRow(id: stableID, index: idx, data: row)
        }
    }

    private var records: some View {
        let showInitialLoading = store.loading && !store.hasLoadedCurrent && store.rows.isEmpty
        return PullRefreshScrollView(updatedAt: store.updatedAt,
                                     centerShortContent: !showInitialLoading && store.rows.isEmpty,
                                     refresh: { await reload() }) {
            if showInitialLoading {
                WorkOrderSkeletonList(topPadding: 10)
            } else if store.rows.isEmpty {
                EmptyHint(
                    text: store.error ?? "暂无历史记录",
                    isError: store.error != nil,
                    actionTitle: store.error != nil ? "重新加载" : nil,
                    action: store.error != nil ? { Task { await reload() } } : nil
                )
            } else {
                let items = indexedRows
                LazyVStack(spacing: 0) {
                    ForEach(items) { item in
                        let d = item.data
                        Button {
                            selectedRecord = item
                        } label: {
                            if abnormal {
                                abnormalCard(d)
                            } else {
                                HistoryTaskRow(id: displayNumber(d), status: "已完成", fields: fields(d))
                            }
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                        .disabled(Net.str(d, "id").isEmpty)
                        .onAppear {
                            if store.hasMore && !store.loading && item.index >= items.count - 3 {
                                Task { await reload(nextPage: true) }
                            }
                        }
                    }
                    ListPaginationFooter(
                        loadingMore: store.loadingMore,
                        hasMore: store.hasMore,
                        error: store.error,
                        count: items.count,
                        onLoadMore: { Task { await reload(nextPage: store.error == nil ? true : store.lastFailedWasNextPage) } }
                    )
                }
                .padding(.vertical, 4)
            }
        }
        .background(C.bg)
    }

    private func reload(nextPage: Bool = false) async {
        await store.load(unit: app.unit, abnormal: abnormal, status: status.rawValue, nextPage: nextPage)
        userDirectory.learn(from: store.rows)
    }

    private func displayNumber(_ row: [String: Any]) -> String {
        let number = PlantReadingValue.clean(Net.str(row, "detailNumber"))
        return number.isEmpty ? Net.str(row, "id") : number
    }

    private func fields(_ row: [String: Any]) -> [(String, String)] {
        let content = PlantReadingValue.clean(Net.str(row, abnormal ? "abnormityDescription" : "problemcontent"))
        let companyName = PlantReadingValue.clean(Net.str(Net.dict(row["company"]), "name"))
        let unitName = PlantReadingValue.clean(Net.str(Net.dict(row["unit"]), "name"))
        let org = !companyName.isEmpty ? companyName : (!unitName.isEmpty ? unitName : app.unitName)
        let result = PlantReadingValue.clean(Net.str(row, abnormal ? "remark" : "problemresult"))
        let issuer = WorkOrderIssuerInfo.resolve(dicts: [row], userDirectory: userDirectory.namesByID)
        return [
            ("所属单位", org),
            (abnormal ? "上报人" : "下发人", issuer.person),
            (abnormal ? "上报时间" : "下发时间", issuer.time),
            ("问题描述", content),
            ("处理内容", result)
        ].filter { !$0.1.isEmpty }
    }

    private func abnormalCard(_ row: [String: Any]) -> some View {
        let unit = PlantReadingValue.clean(Net.str(Net.dict(row["unit"]), "name"))
        let section = Net.dict(row["processSection"])
        let shortSection = PlantReadingValue.clean(Net.str(section, "sname"))
        let location = shortSection.isEmpty ? PlantReadingValue.clean(Net.str(section, "name")) : shortSection
        let equipment = PlantReadingValue.clean(Net.str(row, "equipmentNames"))
        let issuer = WorkOrderIssuerInfo.resolve(dicts: [row], userDirectory: userDirectory.namesByID)
        let description = PlantReadingValue.clean(Net.str(row, "abnormityDescription"))
        let remark = PlantReadingValue.clean(Net.str(row, "remark"))
        let rawStatus = Net.str(row, "status")
        let statusMap = ["0": "工单处理中", "1": "已完成", "2": "待处理", "3": "已关闭", "4": "已退回"]
        let statusLabel = statusMap[rawStatus] ?? ""
        let statusColor: Color = (rawStatus == "1" || rawStatus == "3") ? C.okGreen
            : (rawStatus == "4" ? C.dangerRed : (rawStatus == "2" ? C.warnOrange : C.bar))
        let contextMeta = [unit.isEmpty ? app.unitName : unit, location, equipment]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
        let headline = description.isEmpty ? (contextMeta.isEmpty ? "异常记录" : contextMeta) : description
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Text(headline)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(C.text)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !statusLabel.isEmpty {
                    StatusPill(text: statusLabel, color: statusColor)
                }
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .padding(.top, 3)
                    .accessibilityHidden(true)
            }
            if !contextMeta.isEmpty && contextMeta != headline {
                Text(contextMeta)
                    .font(.footnote)
                    .foregroundStyle(C.sub)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            if !remark.isEmpty {
                Text("备注：\(remark)")
                    .font(.footnote)
                    .foregroundStyle(C.bodyText)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            if !issuer.isEmpty {
                Divider()
                WorkOrderIssuerLine(label: "上报", info: issuer)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .elevatedCard(cornerRadius: 14)
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .accessibilityElement(children: .combine)
    }
}
