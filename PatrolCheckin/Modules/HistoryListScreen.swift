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
        let query: String
    }

    func matches(unit: String, abnormal: Bool, status: String, query: String) -> Bool {
        filter == Filter(unit: unit, abnormal: abnormal, status: status, query: query)
    }

    func load(unit: String, abnormal: Bool, status: String, query: String = "", nextPage: Bool = false) async {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextFilter = Filter(unit: unit, abnormal: abnormal, status: status, query: trimmedQuery)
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
            "search_name": trimmedQuery,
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
            parameters["status"] = status.isEmpty ? "1" : status
        }
        do {
            let raw = try await Net.shared.query(path, parameters)
            try Task.checkCancellation()
            guard request == requestNumber else { return }
            let root = Net.dict(raw)
            let nested = Net.dict(root["result"])
            guard let received = Net.objectRows(root["rows"]) ?? Net.objectRows(nested["rows"]) ?? Net.objectRows(raw) else {
                throw APIError.message(Net.message(raw, fallback: "服务未返回历史记录"))
            }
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
    @State private var draftQuery: String
    @State private var appliedQuery: String
    @State private var lastLoadedKey = ""
    @State private var selectedRecord: IdentifiableHistoryRow?

    init(abnormal: Bool, initialQuery: String = "") {
        self.abnormal = abnormal
        let trimmed = initialQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        _draftQuery = State(initialValue: trimmed)
        _appliedQuery = State(initialValue: trimmed)
    }

    var body: some View {
        let statusStats = statusCounts
        VStack(spacing: 0) {
            SearchBlueHeader(
                placeholder: abnormal ? "搜索异常描述 / 设备 / 工艺段" : "搜索缺陷内容 / 设备名称",
                text: $draftQuery,
                onBack: { dismiss() },
                onSubmit: {
                    let trimmed = draftQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                    if appliedQuery == trimmed {
                        Task { await reload() }
                    } else {
                        appliedQuery = trimmed
                    }
                },
                onClear: {
                    if !appliedQuery.isEmpty {
                        appliedQuery = ""
                    }
                }
            )

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(AbnormalHistoryStatus.allCases) { option in
                        let selected = status == option
                        let cnt = statusStats[option.rawValue]
                        Button {
                            Haptics.selection()
                            status = option
                        } label: {
                            HStack(spacing: 4) {
                                Text(option.title)
                                    .font(.caption.weight(selected ? .semibold : .medium))
                                if let cnt, cnt > 0, (option == .all || status == .all || selected) {
                                    Text("\(cnt)")
                                        .font(.caption2.weight(.bold).monospacedDigit())
                                        .foregroundStyle(selected ? .white.opacity(0.92) : C.barAccent)
                                }
                            }
                            .foregroundStyle(selected ? .white : .primary)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 32)
                            .liquidGlassChip(selected: selected)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 2)
            }
            .padding(.top, 2)

            records
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .dismissKeyboardOnDrag()
        .push(item: $selectedRecord) { item in
            HistoryDetailScreen(record: item.data, abnormal: abnormal)
                .environmentObject(app)
        }
        .task(id: "\(app.unit)|\(status.rawValue)|\(appliedQuery)|\(app.foregroundRefresh)") {
            Task { await userDirectory.ensureLoaded() }
            let key = "\(app.unit)|\(status.rawValue)|\(appliedQuery)|\(app.foregroundRefresh)"
            if store.hasLoadedCurrent && store.error == nil && store.matches(unit: app.unit, abnormal: abnormal, status: status.rawValue, query: appliedQuery) && lastLoadedKey == key { return }
            await reload()
            if !Task.isCancelled && store.error == nil && store.matches(unit: app.unit, abnormal: abnormal, status: status.rawValue, query: appliedQuery) {
                lastLoadedKey = key
            }
        }
    }

    private var statusCounts: [String: Int] {
        var counts: [String: Int] = ["": store.rows.count]
        for row in store.rows {
            let s = PlantReadingValue.clean(Net.str(row, "status"))
            if !s.isEmpty { counts[s, default: 0] += 1 }
        }
        return counts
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
                    if let err = store.error, !store.lastFailedWasNextPage {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.footnote)
                                .foregroundColor(C.dangerRed)
                            Text(err)
                                .font(.footnote)
                                .foregroundColor(C.dangerRed)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Button("重试") {
                                Task { await reload() }
                            }
                            .font(.footnote.weight(.semibold))
                            .foregroundColor(C.barAccent)
                            .frame(minWidth: 44, minHeight: 44)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                        .background(C.dangerRed.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                    }
                    ForEach(items) { item in
                        let d = item.data
                        let canOpen = !Net.str(d, "id").isEmpty
                        Button {
                            selectedRecord = item
                        } label: {
                            if abnormal {
                                abnormalCard(d, canOpen: canOpen)
                            } else {
                                defectCard(d, canOpen: canOpen)
                            }
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                        .disabled(!canOpen)
                        .onAppear {
                            if store.hasMore && !store.loading && store.error == nil && item.index >= items.count - 3 {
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
        await store.load(unit: app.unit, abnormal: abnormal, status: status.rawValue, query: appliedQuery, nextPage: nextPage)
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

    private func defectCard(_ row: [String: Any], canOpen: Bool) -> some View {
        let number = displayNumber(row)
        let rawStatus = PlantReadingValue.clean(Net.str(row, "status"))
        let statusMap = ["0": "处理中", "1": "已完成", "2": "待处理", "3": "已关闭", "4": "已退回"]
        let statusLabel = statusMap[rawStatus] ?? (rawStatus.isEmpty ? "已完成" : rawStatus)
        let statusColor: Color = (rawStatus == "1" || rawStatus == "3" || rawStatus.isEmpty) ? C.okGreen
            : (rawStatus == "4" ? C.dangerRed : (rawStatus == "2" ? C.warnOrange : C.barAccent))

        let content = PlantReadingValue.clean(Net.str(row, "problemcontent")).isEmpty
            ? PlantReadingValue.clean(Net.str(row, "contents"))
            : PlantReadingValue.clean(Net.str(row, "problemcontent"))
        let result = PlantReadingValue.clean(Net.str(row, "problemresult"))
        let companyName = PlantReadingValue.clean(Net.str(Net.dict(row["company"]), "name"))
        let unitName = PlantReadingValue.clean(Net.str(Net.dict(row["unit"]), "name"))
        let org = !companyName.isEmpty ? companyName : (!unitName.isEmpty ? unitName : app.unitName)
        let section = Net.dict(row["processSection"])
        let secName = PlantReadingValue.clean(Net.str(section, "sname")).isEmpty
            ? PlantReadingValue.clean(Net.str(section, "name"))
            : PlantReadingValue.clean(Net.str(section, "sname"))
        let equipment = PlantReadingValue.clean(Net.str(row, "equipmentNames")).isEmpty
            ? PlantReadingValue.clean(Net.str(row, "equipmentName"))
            : PlantReadingValue.clean(Net.str(row, "equipmentNames"))
        let contextMeta = [org, secName, equipment].filter { !$0.isEmpty }.joined(separator: " · ")

        let issuer = WorkOrderIssuerInfo.resolve(dicts: [row], userDirectory: userDirectory.namesByID)
        let finishRaw = PlantReadingValue.clean(Net.str(row, "actualFinishDate")).isEmpty
            ? PlantReadingValue.clean(Net.str(row, "solvetime"))
            : PlantReadingValue.clean(Net.str(row, "actualFinishDate"))
        let finish = WorkOrderIssuerInfo.cleanTimestamp(finishRaw)
        let duration = finish.isEmpty ? "" : WorkOrderIssuerInfo.elapsedDurationText(from: issuer.time, to: finish)
        let plannedDue = WorkOrderIssuerInfo.cleanTimestamp(Net.str(row, "plannedenddt"))
        let isCompletedOrClosed = rawStatus == "1" || rawStatus == "3" || rawStatus.isEmpty
        let scheduleTag: (text: String, color: Color)? = {
            guard !plannedDue.isEmpty else { return nil }
            if isCompletedOrClosed && finish.isEmpty { return nil }
            let ref = WorkOrderIssuerInfo.parseFlexibleDate(finish) ?? Date()
            guard let diff = WorkOrderIssuerInfo.overdueDays(deadlineRaw: plannedDue, comparedTo: ref) else { return nil }
            if diff > 0 { return ("逾期 \(diff) 天", C.dangerRed) }
            if !finish.isEmpty { return ("按期", C.okGreen) }
            return nil
        }()
        let wayRaw = PlantReadingValue.clean(Net.str(row, "maintenanceWay"))
        let wayName = ["0": "内部处理", "1": "外包处理", "2": "联合处理"][wayRaw] ?? ""
        let actualMoney = PlantReadingValue.clean(Net.str(row, "actualMoney"))
        let planMoney = PlantReadingValue.clean(Net.str(row, "planMoney"))
        let moneyText: String = {
            if !actualMoney.isEmpty && !planMoney.isEmpty { return "计划 ¥\(planMoney) / 实际 ¥\(actualMoney)" }
            if !actualMoney.isEmpty { return "实际费用 ¥\(actualMoney)" }
            if !planMoney.isEmpty { return "计划费用 ¥\(planMoney)" }
            return ""
        }()

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Text(content.isEmpty ? (number.isEmpty ? "缺陷记录" : number) : content)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(C.text)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                StatusPill(text: statusLabel, color: statusColor)
                if canOpen {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .padding(.top, 3)
                        .accessibilityHidden(true)
                }
            }
            if !contextMeta.isEmpty || !number.isEmpty {
                HStack(spacing: 6) {
                    if !contextMeta.isEmpty {
                        Text(contextMeta)
                            .font(.caption)
                            .foregroundStyle(C.sub)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if !number.isEmpty {
                        Text(number)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(C.sub)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .layoutPriority(1)
                    }
                }
            }
            if scheduleTag != nil || !wayName.isEmpty || !duration.isEmpty || !moneyText.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    if scheduleTag != nil || !wayName.isEmpty {
                        HStack(spacing: 6) {
                            if let scheduleTag {
                                StatusPill(text: scheduleTag.text, color: scheduleTag.color)
                            }
                            if !wayName.isEmpty {
                                StatusPill(text: wayName, color: C.barAccent)
                            }
                            Spacer(minLength: 0)
                        }
                    }
                    if !duration.isEmpty || !moneyText.isEmpty {
                        let summaryLine = [duration.isEmpty ? "" : "耗时 \(duration)", moneyText]
                            .filter { !$0.isEmpty }
                            .joined(separator: "  ·  ")
                        Text(summaryLine)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(C.sub)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if !result.isEmpty {
                Text("处理：\(result)")
                    .font(.footnote)
                    .foregroundStyle(C.bodyText)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            if !finish.isEmpty {
                Text("完成时间：\(finish)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(C.okGreen)
            }
            if !issuer.isEmpty {
                Divider()
                WorkOrderIssuerLine(label: "下发", info: issuer)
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

    private func abnormalCard(_ row: [String: Any], canOpen: Bool) -> some View {
        let unit = PlantReadingValue.clean(Net.str(Net.dict(row["unit"]), "name"))
        let section = Net.dict(row["processSection"])
        let shortSection = PlantReadingValue.clean(Net.str(section, "sname"))
        let location = shortSection.isEmpty ? PlantReadingValue.clean(Net.str(section, "name")) : shortSection
        let equipment = PlantReadingValue.clean(Net.str(row, "equipmentNames"))
        let issuer = WorkOrderIssuerInfo.resolve(dicts: [row], userDirectory: userDirectory.namesByID)
        let description = PlantReadingValue.clean(Net.str(row, "abnormityDescription"))
        let remark = PlantReadingValue.clean(Net.str(row, "remark"))
        let rawStatus = PlantReadingValue.clean(Net.str(row, "status"))
        let statusMap = ["0": "工单处理中", "1": "已完成", "2": "待处理", "3": "已关闭", "4": "已退回"]
        let statusLabel = statusMap[rawStatus] ?? rawStatus
        let statusColor: Color = (rawStatus == "1" || rawStatus == "3") ? C.okGreen
            : (rawStatus == "4" ? C.dangerRed : (rawStatus == "2" ? C.warnOrange : C.barAccent))
        let contextMeta = [unit.isEmpty ? app.unitName : unit, location, equipment]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
        let headline = description.isEmpty ? (contextMeta.isEmpty ? "异常记录" : contextMeta) : description
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Text(headline)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(C.text)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !statusLabel.isEmpty {
                    StatusPill(text: statusLabel, color: statusColor)
                }
                if canOpen {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .padding(.top, 3)
                        .accessibilityHidden(true)
                }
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
