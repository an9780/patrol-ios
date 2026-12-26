import SwiftUI
import UIKit

// MARK: - 排班列表（照 activity_schedule_sheet_list.xml + item_schedule_sheet.xml）

@MainActor
final class ScheduleListStore: ObservableObject {
    struct IndexedRow: Identifiable {
        let id: String
        let index: Int
        let raw: [String: Any]
    }

    @Published var rows: [[String: Any]] = []
    @Published private(set) var indexedRows: [IndexedRow] = []
    @Published private(set) var resolvedStatuses: [String: String] = [:]
    @Published var loading = false
    @Published private(set) var loadingMore = false
    @Published var error: String?
    @Published private(set) var lastFailedWasNextPage = false
    @Published private(set) var hasMore = false
    @Published private(set) var updatedAt: Date?
    private var page = 0
    private var requestNumber = 0
    private var filters: [String: String] = [:]
    private let pageSize = 20
    private var statusEnrichTask: Task<Void, Never>?
    private static var cachedDiskKeys: Set<String> = []

    deinit {
        statusEnrichTask?.cancel()
    }

    func syncCachedStatuses() {
        var changed = false
        var next = resolvedStatuses
        let activeIDs = Set(rows.map { Net.str($0, "id") }.filter { !$0.isEmpty })
        for existingID in Array(next.keys) where !activeIDs.contains(existingID) {
            next.removeValue(forKey: existingID)
            changed = true
        }
        for row in rows {
            let id = Net.str(row, "id")
            guard !id.isEmpty else { continue }
            let cached = DispatchStore.cachedResolvedStatus(for: id)
            if let cached {
                if next[id] != cached {
                    next[id] = cached
                    changed = true
                }
            } else if next[id] != nil {
                // 缓存被审批/删除/过期失效后同步清除，避免列表死锁在旧状态
                next.removeValue(forKey: id)
                changed = true
            }
        }
        if changed {
            resolvedStatuses = next
        }
    }

    func cancelStatusEnrichment() {
        statusEnrichTask?.cancel()
        statusEnrichTask = nil
    }

    func resumeStatusEnrichmentIfNeeded() {
        scheduleStatusEnrichment(forceRefresh: false)
    }

    private func scheduleStatusEnrichment(forceRefresh: Bool = false) {
        statusEnrichTask?.cancel()
        statusEnrichTask = nil
        syncCachedStatuses()
        let hasAnyTasksField = rows.contains(where: { $0["tasks"] != nil })
        let allRowSnapshot = rows
        statusEnrichTask = Task(priority: .userInitiated) { @MainActor [weak self] in
            // 优先一步到位加载本地持久化的终态（已完成/已驳回）映射表，已办结单据 0ms 瞬显无需发网
            await DispatchStore.hydrateTerminalStatusMapIfNeeded()
            guard !Task.isCancelled, let self else { return }
            self.syncCachedStatuses()

            let ambiguousEntries: [(id: String, isTopVisible: Bool)] = allRowSnapshot.enumerated().compactMap { idx, row in
                let id = Net.str(row, "id")
                guard !id.isEmpty else { return nil }
                if !forceRefresh && self.resolvedStatuses[id] != nil { return nil }
                let rawSt = PlantReadingValue.clean(Net.str(row, "status"))
                guard rawSt == "1" else { return nil }
                if row["tasks"] != nil || hasAnyTasksField || DispatchStore.detectEnded(in: [row]) {
                    return nil
                }
                return (id, idx < 6)
            }
            guard !ambiguousEntries.isEmpty else { return }

            // 首屏前 6 张卡片走前台 6 路并发，单次 RTT（约 0.3~0.5s）全部亮出「已完成」；其余滑出屏外卡片走后台通道
            var idx = 0
            let maxConcurrent = 6
            await withTaskGroup(of: (String, String?).self) { group in
                while idx < min(maxConcurrent, ambiguousEntries.count) {
                    let entry = ambiguousEntries[idx]
                    idx += 1
                    group.addTask(priority: entry.isTopVisible ? .userInitiated : .utility) {
                        let st = await DispatchStore.fetchAndCacheResolvedStatus(
                            for: entry.id,
                            forceRefresh: forceRefresh,
                            background: !entry.isTopVisible
                        )
                        return (entry.id, st)
                    }
                }
                for await (id, st) in group {
                    guard !Task.isCancelled, let self else { break }
                    if let st, !st.isEmpty,
                       self.rows.contains(where: { Net.str($0, "id") == id }) {
                        self.resolvedStatuses[id] = st
                    }
                    if idx < ambiguousEntries.count {
                        let nextEntry = ambiguousEntries[idx]
                        idx += 1
                        group.addTask(priority: nextEntry.isTopVisible ? .userInitiated : .utility) {
                            let nextSt = await DispatchStore.fetchAndCacheResolvedStatus(
                                for: nextEntry.id,
                                forceRefresh: forceRefresh,
                                background: !nextEntry.isTopVisible
                            )
                            return (nextEntry.id, nextSt)
                        }
                    }
                }
            }
        }
    }

    static func invalidateDiskCache(units: [String] = []) {
        let ns = DiskSWRCache.currentNamespace()
        for key in cachedDiskKeys {
            DiskSWRCache.shared.remove(namespace: ns, key: key)
        }
        cachedDiskKeys.removeAll()
        for unit in units where !unit.isEmpty {
            DiskSWRCache.shared.remove(namespace: ns, key: "schedule_list|\(unit)")
        }
    }

    private func updateRows(_ next: [[String: Any]]) {
        rows = next
        indexedRows = next.enumerated().map { idx, raw in
            let id = Net.str(raw, "id")
            return IndexedRow(id: id.isEmpty ? "sched-\(idx)" : id, index: idx, raw: raw)
        }
    }

    func load(unit: String, keyword: String, force: Bool = false) async {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextFilters = ["targetCompanyId": unit, "rows": String(pageSize), "sort": "insdt", "order": "desc",
                           "searchName": trimmed]
        if filters != nextFilters {
            cancelStatusEnrichment()
            resolvedStatuses.removeAll()
            updateRows([])
            page = 0
            hasMore = false
            updatedAt = nil
        } else if force {
            // 下拉强刷时清除非终态状态缓存，让网页端刚办结的单据立刻同步成「已完成」
            resolvedStatuses = resolvedStatuses.filter { $0.value == "已完成" || $0.value == "已驳回" }
        }
        filters = nextFilters
        await loadPage(requestedPage: 1, unit: unit, keyword: trimmed, force: force)
    }

    func loadMore() async {
        guard page > 0, hasMore, !loading else { return }
        await loadPage(requestedPage: page + 1, unit: filters["targetCompanyId"] ?? "", keyword: filters["searchName"] ?? "", force: true)
    }

    func removeRow(id: String) {
        updateRows(rows.filter { Net.str($0, "id") != id })
        resolvedStatuses.removeValue(forKey: id)
        if let unit = filters["targetCompanyId"] {
            DiskSWRCache.shared.remove(namespace: DiskSWRCache.currentNamespace(), key: "schedule_list|\(unit)")
        }
    }

    private func loadPage(requestedPage: Int, unit: String, keyword: String, force: Bool) async {
        requestNumber += 1
        let request = requestNumber
        loading = true
        loadingMore = requestedPage > 1
        error = nil
        lastFailedWasNextPage = false
        defer {
            if requestNumber == request {
                loading = false
                loadingMore = false
            }
        }
        let ns = DiskSWRCache.currentNamespace()
        let diskKey = keyword.isEmpty ? "schedule_list|\(unit)" : nil
        if requestedPage == 1 && rows.isEmpty, let diskKey {
            if let hit = await DiskSWRCache.shared.loadRawData(namespace: ns, key: diskKey, freshTTL: 45, maxStaleTTL: 24 * 3600) {
                let pageSize = self.pageSize
                let rawData = hit.value
                let parsed: (rows: [[String: Any]], hasMore: Bool)? = await Task.detached(priority: .userInitiated) {
                    guard let raw = try? JSONSerialization.jsonObject(with: rawData) else { return nil }
                    let root = Net.dict(raw)
                    let result = Net.dict(root["result"])
                    guard let incoming = Net.objectRows(root["rows"] ?? result["rows"] ?? result["list"] ?? raw),
                          !incoming.isEmpty else { return nil }
                    var seen = Set<String>()
                    let deduped = incoming.filter {
                        let id = Net.str($0, "id")
                        return !id.isEmpty && seen.insert(id).inserted
                    }
                    let total = max(Net.int(root, "total"), Net.int(result, "total"))
                    let more = total > 0 ? pageSize < total : incoming.count == pageSize
                    return (deduped, more)
                }.value
                if requestNumber == request, rows.isEmpty, let parsed {
                    updateRows(parsed.rows)
                    page = 1
                    updatedAt = hit.savedAt
                    hasMore = parsed.hasMore
                    Self.cachedDiskKeys.insert(diskKey)
                    UserDirectoryCache.shared.learn(from: parsed.rows)
                    // 无论缓存是否过期，首屏渲染后立即回填/核实「已完成」状态，不傻等 getlist.do 返回
                    scheduleStatusEnrichment(forceRefresh: false)
                    if !force && hit.isFresh {
                        return
                    }
                }
            }
        }
        var parameters = filters
        parameters["page"] = String(requestedPage)
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_DataCenter/work/processAdjustment/getlist.do", parameters)
            try Task.checkCancellation()
            guard requestNumber == request else { return }
            let root = Net.dict(raw)
            let result = Net.dict(root["result"])
            let payload: Any = root["rows"] ?? result["rows"] ?? result["list"] ?? raw
            guard let incoming = Net.objectRows(payload) else {
                throw APIError.message("无法读取调度单列表，请重试")
            }
            var existing = requestedPage == 1 ? [] : rows
            var seen = Set(existing.map { Net.str($0, "id") })
            existing.append(contentsOf: incoming.filter {
                let id = Net.str($0, "id")
                return !id.isEmpty && seen.insert(id).inserted
            })
            updateRows(existing)
            UserDirectoryCache.shared.learn(from: incoming)
            scheduleStatusEnrichment(forceRefresh: force && requestedPage == 1)
            page = requestedPage
            if requestedPage == 1 {
                updatedAt = Date()
                if let diskKey {
                    Self.cachedDiskKeys.insert(diskKey)
                    Task.detached(priority: .utility) {
                        if JSONSerialization.isValidJSONObject(raw),
                           let data = try? JSONSerialization.data(withJSONObject: raw) {
                            DiskSWRCache.shared.saveRawData(data, namespace: ns, key: diskKey)
                        }
                    }
                }
            }
            let total = max(Net.int(root, "total"), Net.int(result, "total"))
            hasMore = !incoming.isEmpty && (total > 0 ? page * pageSize < total : incoming.count == pageSize)
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && requestNumber == request {
                self.error = error.localizedDescription
                self.lastFailedWasNextPage = requestedPage > 1
            }
        }
    }
}

struct ScheduleListScreen: View {
    @EnvironmentObject var app: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @StateObject private var store = ScheduleListStore()
    @ObservedObject private var userDirectory = UserDirectoryCache.shared
    @State private var keyword = ""
    @State private var appliedKeyword = ""
    @Environment(\.dismiss) private var dismiss
    private enum Route: Identifiable {
        case create
        case detail(SelectedScheduleRow)
        var id: String {
            switch self {
            case .create: return "create"
            case .detail(let row): return "detail-\(row.id)"
            }
        }
    }

    @State private var activeRoute: Route?
    @State private var lastLoadedKey = ""
    @State private var lastLoadedContextKey = ""
    @State private var ignoredDispatchRevision = -1
    @State private var isVisible = false
    @State private var deletingID: String?
    @State private var activeAlert: ActiveAlert?
    @State private var searchTask: Task<Void, Never>?

    private func triggerSearch(_ nextKeyword: String) {
        appliedKeyword = nextKeyword.trimmingCharacters(in: .whitespacesAndNewlines)
        searchTask?.cancel()
        searchTask = Task { await store.load(unit: app.unit, keyword: appliedKeyword, force: true) }
    }

    private enum ActiveAlert: Identifiable {
        case confirmDelete(PendingDeleteRow)
        case deleteError(String)
        var id: String {
            switch self {
            case .confirmDelete(let row): return "del-\(row.id)"
            case .deleteError(let msg): return "err-\(msg)"
            }
        }
    }

    private struct IndexedScheduleRow: Identifiable {
        let id: String
        let index: Int
        let raw: [String: Any]
    }

    private struct SelectedScheduleRow: Identifiable {
        let id: String
        let raw: [String: Any]
        let status: String
    }

    private struct PendingDeleteRow: Identifiable {
        let id: String
        let contents: String
        let unitID: String
    }

    @ViewBuilder
    private var headerUnitPill: some View {
        HeaderGlassPill(subtlePillOnLegacy: true) {
            HStack(spacing: 3) {
                Text(app.unitName)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .frame(maxWidth: 58, alignment: .leading)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .fixedSize()
            }
            .foregroundColor(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .frame(minHeight: 44)
    }

    @ViewBuilder
    private var headerTrailing: some View {
        HStack(spacing: 6) {
            if app.orgUnits.count > 1 {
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
                    headerUnitPill
                }
                .accessibilityLabel("切换厂区")
                .accessibilityValue(app.unitName)
            }
            Button {
                Haptics.selection()
                activeRoute = .create
            } label: {
                HeaderGlassPill {
                    Text("新增")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundColor(.white)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                }
                .frame(minHeight: 44)
            }
            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
        }
    }

    @ViewBuilder
    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            TextField("搜索调度单", text: $keyword)
                .font(.system(size: 14))
                .submitLabel(.search)
                .onSubmit {
                    triggerSearch(keyword)
                }
                .onChange(of: keyword) { newValue in
                    if newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !appliedKeyword.isEmpty {
                        triggerSearch("")
                    }
                }
            if !keyword.isEmpty {
                Button {
                    keyword = ""
                    triggerSearch("")
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索")
            }
            Button("搜索") {
                UIApplication.shared.endEditing()
                triggerSearch(keyword)
            }
            .font(.subheadline.weight(.medium))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(C.barAccent)
            .frame(minHeight: 44)
            .disabled(store.loading)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .adaptiveSearchField()
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "调度单", trailing: AnyView(headerTrailing), back: { dismiss() })

            // 液态玻璃搜索胶囊
            searchBar

            let showInitialLoading = (store.loading || store.updatedAt == nil) && store.rows.isEmpty && store.error == nil
            PullRefreshScrollView(updatedAt: store.updatedAt,
                                  centerShortContent: !showInitialLoading && store.rows.isEmpty,
                                  refresh: { await store.load(unit: app.unit, keyword: appliedKeyword, force: true) }) {
                if showInitialLoading {
                    WorkOrderSkeletonList()
                } else if store.rows.isEmpty {
                    EmptyHint(
                        text: store.error ?? (appliedKeyword.isEmpty ? "暂无调度单" : "未找到匹配「\(appliedKeyword)」的调度单"),
                        systemImage: store.error == nil && !appliedKeyword.isEmpty ? "magnifyingglass" : nil,
                        isError: store.error != nil,
                        actionTitle: store.error != nil ? "重新加载" : (appliedKeyword.isEmpty ? nil : "清除搜索"),
                        action: store.error != nil
                            ? { Task { await store.load(unit: app.unit, keyword: appliedKeyword, force: true) } }
                            : (appliedKeyword.isEmpty ? nil : { keyword = ""; appliedKeyword = ""; Task { await store.load(unit: app.unit, keyword: "", force: true) } })
                    )
                } else {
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
                                    Task { await store.load(unit: app.unit, keyword: appliedKeyword, force: true) }
                                }
                                .font(.footnote.weight(.semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundColor(C.barAccent)
                                .frame(minWidth: 44, minHeight: 44)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                            .background(C.dangerRed.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                        }
                        let indexedRows = store.indexedRows
                        ForEach(indexedRows) { entry in
                            let d = entry.raw
                            let rowID = Net.str(d, "id")
                            let rowStatus = status(for: d)
                            card(d, rowID: rowID, rowStatus: rowStatus)
                                .onAppear {
                                    if store.hasMore && !store.loading && store.error == nil && entry.index >= store.rows.count - 3 {
                                        Task { await store.loadMore() }
                                    }
                                }
                        }
                        ListPaginationFooter(
                            loadingMore: store.loadingMore,
                            hasMore: store.hasMore,
                            error: store.lastFailedWasNextPage ? store.error : nil,
                            count: indexedRows.count,
                            onLoadMore: {
                                Task {
                                    if store.error != nil && !store.lastFailedWasNextPage {
                                        await store.load(unit: app.unit, keyword: appliedKeyword, force: true)
                                    } else {
                                        await store.loadMore()
                                    }
                                }
                            }
                        )
                    }
                }
            }
            .background(C.bg)
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .dismissKeyboardOnDrag()
        .onAppear {
            isVisible = true
            store.syncCachedStatuses()
            store.resumeStatusEnrichmentIfNeeded()
        }
        .onDisappear {
            isVisible = false
            searchTask?.cancel()
            store.cancelStatusEnrichment()
        }
        .push(item: $activeRoute) { route in
            switch route {
            case .create:
                ScheduleCreateScreen().environmentObject(app)
            case .detail(let item):
                DispatchDetailScreen(
                    orderId: item.id,
                    previewContents: Net.str(item.raw, "contents"),
                    previewOrder: item.raw,
                    previewStatus: item.status,
                    onDeleted: {
                        ignoredDispatchRevision = app.dispatchRevision
                        if reduceMotion {
                            store.removeRow(id: item.id)
                        } else {
                            withAnimation(.easeOut(duration: 0.2)) {
                                store.removeRow(id: item.id)
                            }
                        }
                    }
                )
                .environmentObject(app)
                .hideTabBar()
            }
        }
        .alert(item: $activeAlert) { alert in
            switch alert {
            case .confirmDelete(let target):
                let snippet = target.contents.isEmpty ? "该条调度单" : "「\(target.contents.prefix(40))」"
                return Alert(
                    title: Text("确认删除调度单"),
                    message: Text("确定要删除\(snippet)吗？删除后网页端与手机端将同步删除，不可恢复。"),
                    primaryButton: .destructive(Text("确认删除")) {
                        Task { await performDelete(target) }
                    },
                    secondaryButton: .cancel(Text("取消"))
                )
            case .deleteError(let msg):
                return Alert(
                    title: Text("删除失败"),
                    message: Text(msg),
                    dismissButton: .cancel(Text("知道了"))
                )
            }
        }
        .task(id: [app.unit, String(app.foregroundRefresh), String(app.dispatchRevision), String(isVisible)]) {
            guard isVisible else { return }
            Task { await userDirectory.ensureLoaded() }
            let contextKey = "\(app.unit)|\(app.foregroundRefresh)"
            let key = "\(contextKey)|\(app.dispatchRevision)"
            if app.dispatchRevision == ignoredDispatchRevision {
                ignoredDispatchRevision = -1
                if store.updatedAt != nil && store.error == nil && lastLoadedContextKey == contextKey {
                    lastLoadedKey = key
                    return
                }
            }
            if store.updatedAt != nil && store.error == nil && lastLoadedKey == key { return }
            let shouldForce = !lastLoadedKey.isEmpty
            await store.load(unit: app.unit, keyword: appliedKeyword, force: shouldForce)
            if !Task.isCancelled && store.error == nil {
                lastLoadedKey = key
                lastLoadedContextKey = contextKey
            }
        }
    }

    private func levelBadge(_ rawLevel: String) -> (text: String, color: Color)? {
        switch rawLevel {
        case "1": return ("一级", C.dangerRed)
        case "2": return ("二级", C.warnOrange)
        case "3": return ("三级", C.barAccent)
        default: return rawLevel.isEmpty ? nil : ("\(rawLevel)级", C.barAccent)
        }
    }

    /// item_schedule_sheet.xml
    private func card(_ d: [String: Any], rowID: String, rowStatus: String) -> some View {
        let task = Net.array(d, key: "tasks").first ?? [:]
        let candidates = Net.array(task, key: "candidates").map { Net.str($0, "caption") }
            .filter { !$0.isEmpty }.joined(separator: "、")
        let company = Net.dict(d["targetCompany"])
        let companyName = Net.str(company, "name")
        let resolvedCompany = companyName.isEmpty ? Net.str(company, "sname") : companyName
        let contents = Net.str(d, "contents")
        let isDeleting = !rowID.isEmpty && deletingID == rowID
        let issuerInfo = WorkOrderIssuerInfo.resolve(
            dicts: [d, task],
            userDirectory: userDirectory.namesByID
        )
        let levelInfo = levelBadge(PlantReadingValue.clean(Net.str(d, "adjustmentLevel")))
        let accentColor: Color = levelInfo?.color ?? C.barAccent
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                guard !rowID.isEmpty else { return }
                activeRoute = .detail(SelectedScheduleRow(id: rowID, raw: d, status: rowStatus))
            } label: {
                VStack(alignment: .leading, spacing: 8) {
                    // 1. 顶部一行对称排布：大字体或长状态时自动拆行防标题被挤扁
                    let stackPills = dynamicTypeSize >= .xxLarge || rowStatus.count > 5
                    let statusColor: Color = rowStatus == "已完成"
                        ? C.okGreen
                        : (rowStatus == "已驳回" ? C.dangerRed : (rowStatus == "草稿" ? C.sub : C.barAccent))
                    let pillsCluster = HStack(spacing: 5) {
                        if !rowStatus.isEmpty {
                            StatusPill(text: rowStatus, color: statusColor)
                        }
                        if let levelInfo {
                            StatusPill(text: levelInfo.text, color: levelInfo.color)
                        }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .center, spacing: 8) {
                            AdaptiveIconBadge(content: .symbol("arrow.triangle.branch"), accent: accentColor, size: 24)
                            let cardTitle = PlantReadingValue.clean(Net.str(d, "typeName"))
                            Text(cardTitle.isEmpty ? "工艺调度" : cardTitle)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(C.text)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if !stackPills {
                                pillsCluster
                            }
                        }
                        if stackPills && (!rowStatus.isEmpty || levelInfo != nil) {
                            pillsCluster
                        }
                    }

                    // 2. 调度正文（提升行距与阅读舒适度）
                    Text(contents)
                        .font(.system(size: 14.5))
                        .foregroundStyle(C.bodyText)
                        .lineSpacing(2.5)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)

                    // 3. 下发人与时间信息条
                    if !issuerInfo.isEmpty {
                        WorkOrderIssuerLine(label: "下发", info: issuerInfo)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .background(C.cardBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
            .disabled(isDeleting)

            Divider()

            // 4. 紧凑清爽底栏：左侧厂区（+ 待办），右侧精巧删除胶囊（保留 44pt 触控区但不撑高卡片）
            HStack(alignment: .center, spacing: 8) {
                Button {
                    guard !rowID.isEmpty, !isDeleting else { return }
                    activeRoute = .detail(SelectedScheduleRow(id: rowID, raw: d, status: rowStatus))
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        if !resolvedCompany.isEmpty {
                            HStack(spacing: 4) {
                                Image(systemName: "building.2.fill")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(C.barAccent)
                                Text(resolvedCompany)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(C.barAccent)
                                    .lineLimit(1)
                            }
                        }
                        if !candidates.isEmpty {
                            Text("待办：" + candidates)
                                .font(.caption2)
                                .foregroundStyle(C.sub)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isDeleting)

                if !rowID.isEmpty {
                    let rowCompanyID = Net.str(company, "id")
                    Button {
                        Haptics.selection()
                        activeAlert = .confirmDelete(PendingDeleteRow(id: rowID, contents: contents, unitID: rowCompanyID))
                    } label: {
                        HStack(spacing: 3) {
                            if isDeleting {
                                ProgressView().scaleEffect(0.65)
                            } else {
                                Image(systemName: "trash")
                                    .font(.system(size: 10.5, weight: .semibold))
                            }
                            Text(isDeleting ? "删除中" : "删除")
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(C.dangerRed)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5.5)
                        .background(C.dangerRed.opacity(0.10), in: Capsule())
                        .frame(minHeight: 40)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
                    .padding(.vertical, -5)
                    .disabled(deletingID != nil)
                    .accessibilityLabel("删除调度单")
                }
            }
        }
        .padding(.top, 12)
        .padding(.bottom, 10)
        .padding(.trailing, 13)
        .padding(.leading, 16)
        .overlay(alignment: .leading) {
            Capsule()
                .fill(accentColor.opacity(0.88))
                .frame(width: 3.5)
                .padding(.vertical, 12)
                .padding(.leading, 5)
        }
        .elevatedCard(cornerRadius: 15)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .contextMenu {
            if !rowID.isEmpty && deletingID == nil {
                let rowCompanyID = Net.str(company, "id")
                Button(role: .destructive) {
                    Haptics.selection()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        activeAlert = .confirmDelete(PendingDeleteRow(id: rowID, contents: contents, unitID: rowCompanyID))
                    }
                } label: {
                    Label("删除调度单", systemImage: "trash")
                }
            }
        }
    }

    private func performDelete(_ target: PendingDeleteRow) async {
        guard deletingID == nil else { return }
        let startedAt = Date()
        deletingID = target.id
        defer { deletingID = nil }
        do {
            try await DispatchStore.deleteOrder(id: target.id)
            let affectedUnits = Array(Set([app.unit, target.unitID].filter { !$0.isEmpty }))
            DispatchStore.invalidateAllCaches(businessId: target.id, unitIDs: affectedUnits)
            Haptics.success()
            if reduceMotion {
                store.removeRow(id: target.id)
            } else {
                withAnimation(.easeOut(duration: 0.2)) {
                    store.removeRow(id: target.id)
                }
            }
            ignoredDispatchRevision = app.dispatchRevision + 1
            app.dispatchRevision += 1
            app.show("调度单已同步删除", style: .success)
        } catch {
            Haptics.error()
            let elapsed = Date().timeIntervalSince(startedAt)
            if elapsed < 0.28 {
                try? await Task.sleep(nanoseconds: UInt64((0.28 - elapsed) * 1_000_000_000))
            }
            guard isVisible else { return }
            activeAlert = .deleteError(error.localizedDescription)
        }
    }

    private func status(for order: [String: Any]) -> String {
        let id = Net.str(order, "id")
        if !id.isEmpty, let verified = store.resolvedStatuses[id] ?? DispatchStore.cachedResolvedStatus(for: id), !verified.isEmpty {
            return verified
        }
        let explicitTasks: [[String: Any]]?
        if let rows = Net.objectRows(order["tasks"]) {
            explicitTasks = rows
        } else if order["tasks"] is NSNull {
            explicitTasks = []
        } else if order["tasks"] == nil && order["task"] == nil
                    && store.rows.contains(where: { $0["tasks"] != nil }) {
            // 同批次列表行携带 tasks 字段，但已办结记录在 JSON 序列化时省略了 tasks 键
            explicitTasks = []
        } else {
            explicitTasks = nil
        }
        let rawStatus = PlantReadingValue.clean(Net.str(order, "status"))
        let isEnded = DispatchStore.detectEnded(in: [order])
        let statusName = PlantReadingValue.clean(Net.str(order, "statusName"))
        // SIPAIIS 调度单列表接口对「办理中」与「已完成」统一返回 status="1" 且省略 tasks/endTime；
        // 在后台 showView.do 核实真实终态之前，不伪造「办理中」徽章，避免已办结单据误显办理中。
        if rawStatus == "1" && explicitTasks == nil && !isEnded && statusName.isEmpty {
            return ""
        }
        return DispatchStore.resolveStatus(
            rawStatus: rawStatus,
            tasks: explicitTasks,
            isEnded: isEnded,
            fallback: statusName
        )
    }
}
