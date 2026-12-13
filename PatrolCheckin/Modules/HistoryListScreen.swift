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
        guard !nextPage || !loading else { return }
        requestNumber += 1
        let request = requestNumber
        let nextFilter = Filter(unit: unit, abnormal: abnormal, status: status)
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
        if nextPage { loadingMore = true }
        error = nil
        defer {
            if request == requestNumber {
                loading = false
                loadingMore = false
            }
        }
        let requestedPage = nextPage ? page + 1 : 1
        var parameters = ["page": String(requestedPage), "rows": String(pageSize), "search_name": ""]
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
            if nextPage {
                var seen = Set(rows.map { Net.str($0, "id") }.filter { !$0.isEmpty })
                rows.append(contentsOf: received.filter {
                    let id = Net.str($0, "id")
                    return id.isEmpty || seen.insert(id).inserted
                })
            } else {
                rows = received
                cache[nextFilter] = received
                let now = Date()
                cacheDates[nextFilter] = now
                updatedAt = now
                hasLoadedCurrent = true
            }
            page = requestedPage
            let total = max(Net.int(root, "total"), Net.int(nested, "total"))
            hasMore = !received.isEmpty && (total > 0 ? page * pageSize < total : received.count == pageSize)
        } catch {
            if !Task.isCancelled && request == requestNumber { self.error = error.localizedDescription }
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
        .task(id: "\(app.unit)|\(status.rawValue)|\(app.foregroundRefresh)") {
            Task { await userDirectory.ensureLoaded() }
            let key = "\(app.unit)|\(status.rawValue)|\(app.foregroundRefresh)"
            if store.hasLoadedCurrent && store.error == nil && lastLoadedKey == key { return }
            lastLoadedKey = key
            await reload()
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
                VStack {
                    EmptyHint(text: store.error ?? "暂无历史记录")
                    if store.error != nil {
                        Button("重试") { Task { await reload() } }
                    }
                }
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(store.rows.indices, id: \.self) { idx in
                        let d = store.rows[idx]
                        NavigationLink {
                            HistoryDetailScreen(record: d, abnormal: abnormal)
                                .environmentObject(app)
                                .hideTabBar()
                        } label: {
                            if abnormal {
                                abnormalCard(d)
                            } else {
                                HistoryTaskRow(id: displayNumber(d), status: "已完成", fields: fields(d))
                            }
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                        .disabled(Net.str(d, "id").isEmpty)
                        .id(Net.str(d, "id").isEmpty ? "hist-\(idx)" : Net.str(d, "id"))
                        .onAppear {
                            if store.hasMore && !store.loading && idx >= store.rows.count - 3 {
                                Task { await reload(nextPage: true) }
                            }
                        }
                    }
                    if store.loadingMore { ProgressView().padding() }
                    if let error = store.error {
                        Text(error).font(.footnote).foregroundColor(C.sub)
                    }
                    if store.hasMore && !store.loading {
                        Button("加载更多") { Task { await reload(nextPage: true) } }
                            .padding(10)
                    }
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
        let number = Net.str(row, "detailNumber")
        return number.isEmpty ? Net.str(row, "id") : number
    }

    private func fields(_ row: [String: Any]) -> [(String, String)] {
        let content = Net.str(row, abnormal ? "abnormityDescription" : "problemcontent")
        let company = Net.str(Net.dict(row["company"]), "name")
        let result = Net.str(row, abnormal ? "remark" : "problemresult")
        let issuer = WorkOrderIssuerInfo.resolve(dicts: [row], userDirectory: userDirectory.namesByID)
        return [
            ("所属单位", company.isEmpty ? app.unitName : company),
            (abnormal ? "上报人" : "下发人", issuer.person),
            (abnormal ? "上报时间" : "下发时间", issuer.time),
            ("问题描述", content),
            ("处理内容", result)
        ].filter { !$0.1.isEmpty }
    }

    private func abnormalCard(_ row: [String: Any]) -> some View {
        let unit = Net.str(Net.dict(row["unit"]), "name")
        let section = Net.dict(row["processSection"])
        let shortSection = Net.str(section, "sname")
        let location = shortSection.isEmpty ? Net.str(section, "name") : shortSection
        let issuer = WorkOrderIssuerInfo.resolve(dicts: [row], userDirectory: userDirectory.namesByID)
        let description = Net.str(row, "abnormityDescription")
        let remark = Net.str(row, "remark")
        let rawStatus = Net.str(row, "status")
        let statusMap = ["0": "工单处理中", "1": "已完成", "2": "待处理", "3": "已关闭", "4": "已退回"]
        let statusLabel = statusMap[rawStatus] ?? ""
        let statusColor: Color = (rawStatus == "1" || rawStatus == "3") ? C.okGreen
            : (rawStatus == "4" ? C.dangerRed : (rawStatus == "2" ? C.warnOrange : C.bar))
        let content = [unit.isEmpty ? app.unitName : unit, location, Net.str(row, "equipmentNames"),
                       description, remark].filter { !$0.isEmpty && $0 != "null" }
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 7) {
                ForEach(Array(content.enumerated()), id: \.offset) { idx, value in
                    if idx == 0 && !statusLabel.isEmpty {
                        HStack(alignment: .center, spacing: 8) {
                            Text(value)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 6)
                            StatusPill(text: statusLabel, color: statusColor)
                        }
                    } else {
                        Text(value)
                            .font(idx == 0 ? .subheadline.weight(.semibold) : .subheadline)
                            .foregroundStyle(idx == 0 ? .primary : .secondary)
                            .multilineTextAlignment(.leading)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)

            if !issuer.isEmpty {
                WorkOrderIssuerLine(label: "上报", info: issuer)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 34)
                    .background(C.cardBg)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .elevatedCard(cornerRadius: 13)
        .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
    }
}
