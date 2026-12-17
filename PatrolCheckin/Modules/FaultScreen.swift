import SwiftUI

// MARK: - 异常处理（严格照 res/layout/fragment_fault.xml 还原）

enum FaultTab: String, CaseIterable, Identifiable {
    case abnormity    = "异常上报"
    case repairTask   = "检修工单"
    case maintainTask = "维修工单"
    case dispose      = "异常处置"
    case dispatch     = "调度单"

    var id: String { rawValue }

    var shortTitle: String {
        switch self {
        case .abnormity:    return "上报"
        case .repairTask:   return "检修"
        case .maintainTask: return "维修"
        case .dispose:      return "处置"
        case .dispatch:     return "调度"
        }
    }

    var path: String {
        switch self {
        case .abnormity:    return "SIPAIIS_DataCenter/maintenance/abnormity/getList.do"
        case .repairTask:   return "SIPAIIS_Equipment/maintenance/getTaskList.do"
        case .maintainTask: return "SIPAIIS_Equipment/maintenance/getTaskList.do"
        case .dispose:      return "SIPAIIS_Equipment/maintenance/getTaskList.do"
        case .dispatch:     return "SIPAIIS_DataCenter/work/processAdjustment/getTaskList.do"
        }
    }

    /// 照 j5/a.smali 里的真实参数
    func params(unit: String, search: String, page: Int = 1, pageSize: Int = 20) -> [String: String] {
        let p = String(page)
        let r = String(pageSize)
        switch self {
        case .abnormity:
            return ["unitId": unit, "page": p, "rows": r, "status": "2",
                    "pSectionId": "", "search_name": search, "sort": "insdt", "order": "desc"]
        case .repairTask:
            return ["page": p, "rows": r, "searchName": search,
                    "sort": "insdt", "order": "desc", "searchType": "0"]
        case .maintainTask:
            return ["page": p, "rows": r, "searchName": search,
                    "sort": "insdt", "order": "desc", "searchType": "2"]
        case .dispose:
            return ["page": p, "rows": r, "searchName": search,
                    "sort": "insdt", "order": "desc", "searchType": "3"]
        case .dispatch:
            return ["page": p, "rows": r, "sort": "insdt",
                    "order": "desc", "taskIds": ""]
        }
    }
}

@MainActor
final class FaultStore: ObservableObject {
    @Published var rows: [GenericRow] = []
    @Published var loading = false
    @Published private(set) var loadingMore = false
    @Published var error: String?
    @Published private(set) var lastFailedWasNextPage = false
    @Published private(set) var hasMore = false
    @Published private(set) var updatedAt: Date?
    @Published private(set) var hasLoadedCurrent = false
    private var page = 0
    private let pageSize = 20
    private var requestNumber = 0
    private var inFlight = false
    private var filter: Filter?
    private var cache: [Filter: (rows: [GenericRow], hasMore: Bool, page: Int, date: Date)] = [:]

    private struct Filter: Equatable, Hashable {
        let tab: FaultTab
        let unit: String
        let search: String

        init(tab: FaultTab, unit: String, search: String) {
            self.tab = tab
            // 仅「上报」接口按厂区过滤；检修/维修/处置/调度按账号角色返回，切厂区时不破坏缓存
            self.unit = tab == .abnormity ? unit : ""
            self.search = search
        }
    }

    private static var writtenDiskKeys: Set<String> = []

    static func invalidateDiskCache(tabs: Set<FaultTab>? = nil, unit: String = "") {
        let ns = DiskSWRCache.currentNamespace()
        let targets = tabs ?? Set(FaultTab.allCases.filter { $0 != .dispatch })
        for t in targets where t != .dispatch {
            let prefix = "fault_list|\(t.rawValue)|"
            for key in Array(writtenDiskKeys) where key.hasPrefix(prefix) {
                if t == .abnormity && !unit.isEmpty && key != "\(prefix)\(unit)" { continue }
                DiskSWRCache.shared.remove(namespace: ns, key: key)
                writtenDiskKeys.remove(key)
            }
            if t != .abnormity || !unit.isEmpty {
                let explicitKey = "\(prefix)\(t == .abnormity ? unit : "")"
                DiskSWRCache.shared.remove(namespace: ns, key: explicitKey)
                writtenDiskKeys.remove(explicitKey)
            }
        }
    }

    func invalidateCache(only tabs: Set<FaultTab>? = nil, except active: (tab: FaultTab, unit: String, search: String)? = nil) {
        if let tabs {
            var affectedUnits = Set<String>()
            for key in Array(cache.keys) where tabs.contains(key.tab) {
                if key.tab == .abnormity && !key.unit.isEmpty { affectedUnits.insert(key.unit) }
                cache.removeValue(forKey: key)
            }
            if affectedUnits.isEmpty {
                Self.invalidateDiskCache(tabs: tabs)
            } else {
                for u in affectedUnits { Self.invalidateDiskCache(tabs: tabs, unit: u) }
            }
            return
        }
        if let active {
            let keep = Filter(tab: active.tab, unit: active.unit, search: active.search)
            if let entry = cache[keep] {
                cache = [keep: entry]
            } else {
                cache.removeAll()
            }
        } else {
            cache.removeAll()
            Self.invalidateDiskCache()
        }
    }

    func invalidateUnitScopedCache() {
        var affectedUnits = Set<String>()
        for key in Array(cache.keys) where key.tab == .abnormity {
            if !key.unit.isEmpty { affectedUnits.insert(key.unit) }
            cache.removeValue(forKey: key)
        }
        if affectedUnits.isEmpty {
            Self.invalidateDiskCache(tabs: [.abnormity])
        } else {
            for u in affectedUnits { Self.invalidateDiskCache(tabs: [.abnormity], unit: u) }
        }
    }

    private static func diskKey(for filter: Filter) -> String? {
        guard filter.search.isEmpty else { return nil }
        return "fault_list|\(filter.tab.rawValue)|\(filter.unit)"
    }

    private func hydrateFromDiskIfNeeded(for filter: Filter, expectedRequest: Int) async -> Bool {
        guard rows.isEmpty, let dKey = Self.diskKey(for: filter) else { return false }
        let ns = DiskSWRCache.currentNamespace()
        guard let hit = await DiskSWRCache.shared.loadRawData(namespace: ns, key: dKey, freshTTL: 45, maxStaleTTL: 24 * 3600) else {
            return false
        }
        let tab = filter.tab
        let pageSize = self.pageSize
        let rawData = hit.value
        let decodedResult: (rows: [GenericRow], hasMore: Bool)? = await Task.detached(priority: .userInitiated) {
            guard let json = try? JSONSerialization.jsonObject(with: rawData),
                  let parsed = FaultStore.decodedRows(from: json, tab: tab),
                  !parsed.rows.isEmpty else { return nil }
            let root = Net.dict(json)
            let result = Net.dict(root["result"])
            let total = max(Net.int(root, "total"), Net.int(result, "total"))
            let more = total > 0 ? pageSize < total : parsed.rawCount == pageSize
            var seen = Set<String>()
            let uniqueRows = parsed.rows.filter { seen.insert($0.id).inserted }
            return (uniqueRows, more)
        }.value
        guard requestNumber == expectedRequest, self.filter == filter, rows.isEmpty, let decoded = decodedResult else {
            return false
        }
        rows = decoded.rows
        hasLoadedCurrent = true
        updatedAt = hit.savedAt
        page = 1
        hasMore = decoded.hasMore
        loading = false
        cache[filter] = (rows: decoded.rows, hasMore: decoded.hasMore, page: 1, date: hit.savedAt)
        Self.writtenDiskKeys.insert(dKey)
        return hit.isFresh
    }

    func isCacheFresh(tab: FaultTab, unit: String, search: String, maxAge: TimeInterval = 45) -> Bool {
        let key = Filter(tab: tab, unit: unit, search: search)
        guard let entry = cache[key] else { return false }
        return Date().timeIntervalSince(entry.date) <= maxAge
    }

    /// 切换页签时同步应用缓存或骨架态，避免异步 Task 启动前出现 1 帧空态闪烁
    func prepareTabSwitch(tab: FaultTab, unit: String, search: String) {
        let next = Filter(tab: tab, unit: unit, search: search)
        guard filter != next else { return }
        requestNumber += 1
        inFlight = false
        loadingMore = false
        filter = next
        error = nil
        lastFailedWasNextPage = false
        if let cached = cache[next] {
            rows = cached.rows
            hasLoadedCurrent = true
            updatedAt = cached.date
            page = cached.page
            hasMore = cached.hasMore
            loading = false
        } else {
            rows = []
            hasLoadedCurrent = false
            updatedAt = nil
            page = 0
            hasMore = false
            loading = true
        }
    }

    func removeRow(id: String) {
        rows.removeAll { $0.id == id }
        for key in Array(cache.keys) {
            if var entry = cache[key] {
                entry.rows.removeAll { $0.id == id }
                cache[key] = entry
            }
        }
        if let filter, let dKey = Self.diskKey(for: filter) {
            DiskSWRCache.shared.remove(namespace: DiskSWRCache.currentNamespace(), key: dKey)
        }
    }

    func load(tab: FaultTab, unit: String, search: String, nextPage: Bool = false, force: Bool = false) async {
        let next = Filter(tab: tab, unit: unit, search: search)
        let sameFilter = filter == next
        if nextPage {
            guard sameFilter, !inFlight, hasMore else { return }
        } else {
            guard force || !inFlight || !sameFilter || loadingMore else { return }
        }
        if !sameFilter {
            prepareTabSwitch(tab: tab, unit: unit, search: search)
        }
        let requestedPage = nextPage ? page + 1 : 1
        requestNumber += 1
        let request = requestNumber
        inFlight = true
        loading = true
        loadingMore = nextPage
        error = nil
        lastFailedWasNextPage = false
        defer {
            if requestNumber == request {
                inFlight = false
                loading = false
                loadingMore = false
            }
        }
        if !nextPage && rows.isEmpty {
            let diskFresh = await hydrateFromDiskIfNeeded(for: next, expectedRequest: request)
            if !force && diskFresh {
                return
            }
        }
        do {
            let raw = try await Net.shared.query(tab.path, tab.params(unit: unit, search: search, page: requestedPage, pageSize: pageSize))
            try Task.checkCancellation()
            guard requestNumber == request else { return }
            let currentTab = tab
            let parsed = await Task.detached(priority: .userInitiated) {
                FaultStore.decodedRows(from: raw, tab: currentTab)
            }.value
            try Task.checkCancellation()
            guard requestNumber == request else { return }
            guard let parsed else {
                throw APIError.message(Net.message(raw, fallback: "工单列表刷新失败"))
            }
            let decoded = parsed.rows
            let now = Date()
            if nextPage {
                var seen = Set(rows.map(\.id))
                rows.append(contentsOf: decoded.filter { seen.insert($0.id).inserted })
            } else {
                var seen = Set<String>()
                let unique = decoded.filter { seen.insert($0.id).inserted }
                rows = unique
                updatedAt = now
                hasLoadedCurrent = true
                if let dKey = Self.diskKey(for: next) {
                    Self.writtenDiskKeys.insert(dKey)
                    let ns = DiskSWRCache.currentNamespace()
                    Task.detached(priority: .utility) {
                        if JSONSerialization.isValidJSONObject(raw),
                           let data = try? JSONSerialization.data(withJSONObject: raw) {
                            DiskSWRCache.shared.saveRawData(data, namespace: ns, key: dKey)
                        }
                    }
                }
            }
            page = requestedPage
            let root = Net.dict(raw)
            let result = Net.dict(root["result"])
            let total = max(Net.int(root, "total"), Net.int(result, "total"))
            hasMore = parsed.rawCount > 0 && (total > 0 ? page * pageSize < total : parsed.rawCount == pageSize)
            cache[next] = (rows: rows, hasMore: hasMore, page: page, date: updatedAt ?? now)
            if cache.count > 16 {
                let oldest = cache.min(by: { $0.value.date < $1.value.date })?.key
                if let oldest, oldest != next { cache.removeValue(forKey: oldest) }
            }
        } catch {
            if requestNumber == request && !Task.isCancelled && !(error is CancellationError) {
                self.error = error.localizedDescription
                self.lastFailedWasNextPage = nextPage
            }
        }
    }

    nonisolated static func rows(from raw: Any, tab: FaultTab) -> [GenericRow]? {
        decodedRows(from: raw, tab: tab)?.rows
    }

    nonisolated private static func decodedRows(from raw: Any, tab: FaultTab) -> (rows: [GenericRow], rawCount: Int)? {
        let root = Net.dict(raw)
        let records = Net.objectRows(raw) ?? ["content1", "result", "rows", "list", "data"].lazy
            .compactMap { key in Net.objectRows(root[key]) ?? Net.objectRows(Net.dict(root[key])["rows"]) }
            .first
        guard let arr = records else { return nil }
        let decoded: [GenericRow] = arr.compactMap { row in
            if tab == .abnormity {
                let id = Net.str(row, "id")
                guard !id.isEmpty else { return nil }
                return GenericRow(id: id, title: Net.str(row, "abnormityDescription"),
                                  subtitle: Net.str(row, "insdt"), status: "", raw: row)
            }
            let task = Net.dict(row["task"])
            let taskId = Net.str(task, "id")
            let entity = Net.dict(row["businessEntity"])
            guard !taskId.isEmpty else { return nil }
            let problem = Net.str(entity, "problemcontent")
            let title = problem.isEmpty ? Net.str(entity, "contents") : problem
            return GenericRow(id: taskId, title: title,
                              subtitle: Net.str(task, "createTime"), status: Net.str(task, "name"), raw: row)
        }
        return (arr.isEmpty || !decoded.isEmpty) ? (decoded, arr.count) : nil
    }
}

struct FaultScreen: View {
    var isTabActive: Bool = true

    private enum OwnershipFilter: String, CaseIterable, Identifiable {
        case all = "全部"
        case mine = "待我处理"
        case unclaimed = "待认领"
        var id: Self { self }
    }

    @EnvironmentObject var app: AppState
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var store = FaultStore()
    @ObservedObject private var userDirectory = UserDirectoryCache.shared
    @State private var tab: FaultTab = .abnormity
    @State private var ownershipFilter: OwnershipFilter = .all
    @State private var visitedDispatch = false
    @State private var dispatchRefreshTrigger = 0
    @State private var search = ""
    @State private var appliedSearch = ""
    @State private var lastLoadedKey = ""
    @State private var lastForegroundRefresh = -1
    @State private var lastFaultRevision = -1
    @State private var lastObservedUnit = ""
    @State private var tabLoadTask: Task<Void, Never>?
    @State private var showDispatchComposeSheet = false
    @State private var showUnitPicker = false

    private func openFaultReport() {
        Haptics.selection()
        if app.isAggregateUnit {
            app.show("请先在顶部选择具体厂区后再上报异常", style: .warning)
        } else {
            app.pushRoot(.faultReport)
        }
    }

    @ViewBuilder
    private var headerComposeAction: some View {
        if !AppDesignSystem.usesLegacyIOS15Fallbacks, tab == .dispatch {
            Menu {
                Button {
                    openFaultReport()
                } label: {
                    Label("异常上报", systemImage: "exclamationmark.triangle")
                }
                Button {
                    Haptics.selection()
                    app.pushRootView {
                        ScheduleCreateScreen(onCreated: {
                            dispatchRefreshTrigger += 1
                        })
                        .environmentObject(app)
                    }
                } label: {
                    Label("新增调度单", systemImage: "doc.badge.plus")
                }
            } label: {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 15.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .liquidGlassVividHeader(in: Circle(), interactive: true, fillOpacity: 0.16)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .fixedSize()
            .accessibilityLabel("新增或上报")
        } else {
            // iOS 15 统一使用常驻圆形按钮 + confirmationDialog，彻底杜绝切换 Menu 时按钮向上飘进状态栏的 iOS 15 SwiftUI Bug
            HeaderGlassCircleButton(
                systemName: "square.and.pencil",
                accessibilityLabel: tab == .dispatch ? "新增或上报" : "上报异常",
                fontSize: 15.5,
                hitWidth: 44
            ) {
                if tab == .dispatch {
                    Haptics.selection()
                    showDispatchComposeSheet = true
                } else {
                    openFaultReport()
                }
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // ── 标题栏：顶部渐变 + 统一液态玻璃容器（厂区切换 + 历史 + 精简撰写上报入口）──
            ZStack {
                Text("工单处理")
                    .font(.system(size: 17.5, weight: .semibold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .padding(.horizontal, 124)
                    .accessibilityAddTraits(.isHeader)

                AdaptiveGlassContainer(spacing: 6) {
                    HStack(spacing: 0) {
                        if app.orgUnits.count > 1 {
                            let unitPill = HeaderGlassPill(subtlePillOnLegacy: true) {
                                HStack(spacing: 3) {
                                    Text(app.unitName)
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 9, weight: .semibold))
                                        .fixedSize()
                                        .accessibilityHidden(true)
                                }
                                .foregroundColor(.white)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 6)
                            }
                            .frame(maxWidth: 118, minHeight: 44, alignment: .leading)

                            if app.orgUnits.count > 6 || app.plants.count > 6 {
                                Button {
                                    UIApplication.shared.endEditing()
                                    Haptics.selection()
                                    showUnitPicker = true
                                } label: {
                                    unitPill
                                }
                                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.95))
                                .accessibilityLabel("切换厂区")
                                .accessibilityValue(app.unitName)
                                .padding(.leading, 10)
                            } else {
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
                                    unitPill
                                }
                                .accessibilityLabel("切换厂区")
                                .accessibilityValue(app.unitName)
                                .padding(.leading, 10)
                            }
                        }

                        Spacer(minLength: 8)

                        HStack(spacing: 4) {
                            Button {
                                Haptics.selection()
                                app.pushRoot(.historyList(abnormal: tab == .abnormity))
                            } label: {
                                HeaderGlassPill {
                                    Text("历史")
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .foregroundColor(.white)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                }
                                .frame(minHeight: 44)
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
                            .accessibilityLabel("历史记录")

                            headerComposeAction
                        }
                        .padding(.trailing, 8)
                    }
                }
            }
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .frame(minHeight: BlueHeader.standardHeight)
            .background(
                C.headerGradient,
                ignoresSafeAreaEdges: .top
            )
            .overlay(alignment: .bottom) {
                if colorScheme == .dark {
                    Rectangle().fill(Color.white.opacity(0.08)).frame(height: 0.5)
                }
            }

            // ── 顶部固定操作区（zIndex 10 + 实色底衬，杜绝 iOS 15 下方列表回弹时覆盖分段栏）──
            VStack(spacing: 0) {
                // ── 搜索行 ──
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    TextField("搜索\(tab.rawValue)", text: $search)
                        .font(.system(size: 15))
                        .submitLabel(.search)
                        .onSubmit {
                            appliedSearch = search.trimmingCharacters(in: .whitespacesAndNewlines)
                            tabLoadTask?.cancel()
                            tabLoadTask = Task { await reload(force: true) }
                        }
                        .onChange(of: search) { newValue in
                            if newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !appliedSearch.isEmpty {
                                appliedSearch = ""
                                if tab != .dispatch {
                                    tabLoadTask?.cancel()
                                    tabLoadTask = Task { await reload(force: true) }
                                }
                            }
                        }
                    if !search.isEmpty {
                        Button {
                            search = ""
                            appliedSearch = ""
                            if tab != .dispatch {
                                tabLoadTask?.cancel()
                                tabLoadTask = Task { await reload(force: true) }
                            }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清除搜索")
                    }
                }
                .padding(.leading, 12)
                .padding(.trailing, search.isEmpty ? 12 : 0)
                .frame(minHeight: 44)
                .adaptiveSearchField()
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 4)

                // ── 5 个页签：iOS 16–27 原生系统 UISegmentedControl；iOS 15 固定高度经典苹果分段栏（根治 iOS 15 UISegmentedControl 塌陷/半截裁切）──
                let tabBinding = Binding<FaultTab>(
                    get: { tab },
                    set: { nextTab in selectFaultTab(nextTab) }
                )
                Group {
                    if !AppDesignSystem.usesLegacyIOS15Fallbacks {
                        Picker("工单分类", selection: tabBinding) {
                            ForEach(FaultTab.allCases) { item in
                                Text(item.shortTitle).tag(item)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(minHeight: 32)
                        .fixedSize(horizontal: false, vertical: true)
                    } else {
                        HStack(spacing: 2) {
                            ForEach(FaultTab.allCases) { item in
                                let selected = (tab == item)
                                Button {
                                    selectFaultTab(item)
                                } label: {
                                    Text(item.shortTitle)
                                        .font(.system(size: 13.5, weight: selected ? .semibold : .medium))
                                        .foregroundStyle(selected ? C.text : C.sub)
                                        .lineLimit(1)
                                        .frame(maxWidth: .infinity, minHeight: 30)
                                        .background {
                                            if selected {
                                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                                    .fill(colorScheme == .dark ? Color(hex: 0x3A3A3C) : C.surface)
                                                    .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.28 : 0.10), radius: 2, x: 0, y: 1)
                                            }
                                        }
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(selected ? [.isSelected] : [])
                            }
                        }
                        .padding(2)
                        .frame(height: 34)
                        .background(Color(UIColor.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .animation(.easeInOut(duration: 0.16), value: tab)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)

                if tab != .abnormity && tab != .dispatch && !store.rows.isEmpty {
                    ownershipFilterBar
                }
            }
            .background(C.bg)
            .zIndex(10)

            // ── 列表区：严格裁剪防向上溢出 + 保留调度单实例避免切换重建卡顿 ──
            ZStack {
                faultList
                    .opacity(tab == .dispatch ? 0 : 1)
                    .allowsHitTesting(tab != .dispatch)
                    .accessibilityHidden(tab == .dispatch)
                    .zIndex(tab == .dispatch ? 0 : 1)

                if tab == .dispatch || visitedDispatch {
                    DispatchScreen(
                        keyword: search,
                        refreshTrigger: dispatchRefreshTrigger,
                        isActive: tab == .dispatch && isTabActive
                    )
                        .environmentObject(app)
                        .opacity(tab == .dispatch ? 1 : 0)
                        .allowsHitTesting(tab == .dispatch)
                        .accessibilityHidden(tab != .dispatch)
                        .zIndex(tab == .dispatch ? 1 : 0)
                }
            }
            .clipped()
            .zIndex(0)
            .transaction { $0.animation = nil }
        }
        .background(C.bg, ignoresSafeAreaEdges: .bottom)
        .hideSystemNavBar()
        .dismissKeyboardOnDrag()
        .background {
            Color.clear.sheet(isPresented: $showUnitPicker) {
                OrgUnitPickerSheet(
                    orgUnits: app.orgUnits,
                    plants: app.plants,
                    selectedUnitID: app.unit
                ) { nextID in
                    if app.unit != nextID {
                        app.unit = nextID
                    }
                }
            }
        }
        .confirmationDialog("新增工单", isPresented: $showDispatchComposeSheet, titleVisibility: .visible) {
            Button("异常上报") {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    openFaultReport()
                }
            }
            Button("新增调度单") {
                Haptics.selection()
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    app.pushRootView {
                        ScheduleCreateScreen(onCreated: {
                            dispatchRefreshTrigger += 1
                        })
                        .environmentObject(app)
                    }
                }
            }
            Button("取消", role: .cancel) {}
        }
        .onDisappear { tabLoadTask?.cancel() }
        .task(id: [app.unit, String(app.foregroundRefresh), String(app.faultListRevision), String(isTabActive)]) {
            guard isTabActive else { return }
            Task { await userDirectory.ensureLoaded() }
            if !app.isAggregateUnit && !app.unit.isEmpty {
                let unitID = app.unit
                Task(priority: .utility) {
                    _ = try? await ProcessSectionStore.shared.fetch(unitId: unitID)
                }
            }
            let fgChanged = lastForegroundRefresh >= 0 && lastForegroundRefresh != app.foregroundRefresh
            let revChanged = lastFaultRevision >= 0 && lastFaultRevision != app.faultListRevision
            if fgChanged {
                store.invalidateCache()
                FaultStore.invalidateDiskCache(unit: app.unit)
            } else if revChanged {
                // 在异常页签生成缺陷/流转后，维修/保养/处置页签均可能新增待办，同步清掉内存与磁盘缓存
                var affected: Set<FaultTab> = (tab == .abnormity)
                    ? [.abnormity, .repairTask, .maintainTask, .dispose]
                    : [.abnormity]
                if tab != .dispatch { affected.insert(tab) }
                store.invalidateCache(only: affected)
                FaultStore.invalidateDiskCache(tabs: affected, unit: app.unit)
            } else if !lastObservedUnit.isEmpty && lastObservedUnit != app.unit {
                // Only `.abnormity` is plant-scoped; keep role-scoped repair/maintain/dispose caches intact
                store.invalidateUnitScopedCache()
            }
            lastForegroundRefresh = app.foregroundRefresh
            lastFaultRevision = app.faultListRevision
            lastObservedUnit = app.unit
            let globalKey = "\(app.foregroundRefresh)|\(app.faultListRevision)"
            let effectiveUnit = tab == .abnormity ? app.unit : ""
            let key = "\(effectiveUnit)|\(globalKey)"
            guard tab != .dispatch else { return }
            if store.hasLoadedCurrent && store.error == nil && lastLoadedKey == key { return }
            await reload(force: fgChanged || revChanged)
            if !Task.isCancelled && store.error == nil {
                lastLoadedKey = key
            }
        }
    }

    private func selectFaultTab(_ newTab: FaultTab) {
        guard tab != newTab else { return }
        Haptics.selection()
        tabLoadTask?.cancel()
        ownershipFilter = .all
        if newTab == .dispatch {
            visitedDispatch = true
            tab = newTab
        } else {
            // 同步更新缓存/骨架状态与 tab，彻底避免切页首帧拿旧 rows 渲染新页签引发 iOS 15 布局跳动与崩溃
            store.prepareTabSwitch(tab: newTab, unit: app.unit, search: appliedSearch)
            tab = newTab
            if !store.isCacheFresh(tab: newTab, unit: app.unit, search: appliedSearch, maxAge: 45) {
                tabLoadTask = Task { await reload(force: false) }
            } else {
                let effectiveUnit = newTab == .abnormity ? app.unit : ""
                let globalKey = "\(app.foregroundRefresh)|\(app.faultListRevision)"
                lastLoadedKey = "\(effectiveUnit)|\(globalKey)"
            }
        }
    }

    private func rowAssigneeID(_ row: GenericRow) -> String {
        let task = Net.dict(row.raw["task"])
        let raw = Net.str(task, "assignee").trimmingCharacters(in: .whitespacesAndNewlines)
        return ["null", "<null>"].contains(raw.lowercased()) ? "" : raw
    }

    private func rowSupportsClaim(_ row: GenericRow) -> Bool {
        let task = Net.dict(row.raw["task"])
        let node = WorkOrderNode.fromStatus(Net.str(task, "status"))
        return node?.supportsClaim == true && rowAssigneeID(row).isEmpty
    }

    private var visibleFaultRows: [GenericRow] {
        guard tab != .abnormity && tab != .dispatch else { return store.rows }
        let uid = Net.shared.userid
        switch ownershipFilter {
        case .all:
            return store.rows
        case .mine:
            return store.rows.filter { !uid.isEmpty && rowAssigneeID($0) == uid }
        case .unclaimed:
            return store.rows.filter { rowSupportsClaim($0) }
        }
    }

    private var ownershipFilterBar: some View {
        let uid = Net.shared.userid
        let mineCount = uid.isEmpty ? 0 : store.rows.filter { rowAssigneeID($0) == uid }.count
        let unclaimedCount = store.rows.filter { rowSupportsClaim($0) }.count
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                ownershipChip(.all, count: store.rows.count, tint: C.barAccent)
                ownershipChip(.mine, count: mineCount, tint: C.okGreen)
                ownershipChip(.unclaimed, count: unclaimedCount, tint: C.warnOrange)
            }
            .padding(.horizontal, 12)
        }
    }

    private func ownershipChip(_ option: OwnershipFilter, count: Int, tint: Color) -> some View {
        let selected = ownershipFilter == option
        return Button {
            Haptics.selection()
            ownershipFilter = option
        } label: {
            HStack(spacing: 4) {
                Text(option.rawValue)
                    .font(.caption.weight(selected ? .semibold : .medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Text("\(count)")
                    .font(.caption2.weight(.bold).monospacedDigit())
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(selected ? Color.white : tint)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 1)
                    .background(selected ? Color.white.opacity(0.24) : tint.opacity(0.14), in: Capsule())
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(selected ? Color.white : C.text)
            .padding(.horizontal, 11)
            .frame(minHeight: 34)
            .liquidGlassChip(selected: selected, tint: C.bar, unselectedFill: C.surface)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private var faultList: some View {
        let items = visibleFaultRows
        let showInitialLoading = (store.loading || !store.hasLoadedCurrent) && store.rows.isEmpty && store.error == nil
        return PullRefreshScrollView(updatedAt: store.updatedAt,
                                     centerShortContent: !showInitialLoading && items.isEmpty,
                                     refresh: { await reload(force: true) }) {
            if showInitialLoading {
                WorkOrderSkeletonList()
            } else if items.isEmpty {
                let emptyText: String = {
                    if let err = store.error { return err }
                    if ownershipFilter != .all && !store.rows.isEmpty {
                        return "当前已加载工单中暂无「\(ownershipFilter.rawValue)」任务"
                    }
                    return appliedSearch.isEmpty ? "暂无工单" : "未找到匹配「\(appliedSearch)」的工单"
                }()
                VStack(spacing: 12) {
                    EmptyHint(
                        text: emptyText,
                        systemImage: store.error == nil && !appliedSearch.isEmpty ? "magnifyingglass" : nil,
                        isError: store.error != nil,
                        actionTitle: store.error != nil ? "重新加载" : (ownershipFilter != .all ? "查看全部" : (appliedSearch.isEmpty ? nil : "清除搜索")),
                        action: store.error != nil
                            ? { Task { await reload(force: true) } }
                            : (ownershipFilter != .all ? { ownershipFilter = .all } : (appliedSearch.isEmpty ? nil : { search = ""; appliedSearch = ""; Task { await reload(force: true) } }))
                    )
                    if store.error == nil && ownershipFilter != .all && store.hasMore {
                        Button {
                            Task { await reload(nextPage: true) }
                        } label: {
                            HStack(spacing: 6) {
                                if store.loadingMore {
                                    ProgressView().scaleEffect(0.8)
                                }
                                Text(store.loadingMore ? "正在加载下一页…" : "加载下一页继续查找")
                                    .font(.footnote.weight(.medium))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            .foregroundColor(C.barAccent)
                            .padding(.horizontal, 16)
                            .frame(minHeight: 44)
                            .background(C.barAccent.opacity(0.12), in: Capsule())
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                        .disabled(store.loadingMore)
                    }
                }
            } else {
                LazyVStack(spacing: 10) {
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
                                Task { await reload(force: true) }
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
                    }
                    ForEach(items) { row in
                        let capturedTab = tab
                        Button {
                            app.pushRootView {
                                destination(for: row, activeTab: capturedTab)
                            }
                        } label: {
                            faultRow(row)
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                        .onAppear {
                            if isTabActive && tab != .dispatch && store.hasMore && !store.loading && store.error == nil && row.id == items.last?.id {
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
                .padding(.horizontal, 12)
                .padding(.top, 6)
                .padding(.bottom, 16)
            }
        }
        .id(tab)
        .background(C.bg)
    }

    private func firstNonEmpty(_ values: String...) -> String {
        for v in values {
            let cleaned = PlantReadingValue.clean(v)
            if !cleaned.isEmpty { return cleaned }
        }
        return ""
    }

    private func faultRow(_ r: GenericRow) -> some View {
        let entity = Net.dict(r.raw["businessEntity"])
        let task = Net.dict(r.raw["task"])
        let nestedAbnormal = Net.dict(entity["abnormity"]).isEmpty ? Net.dict(entity["abnormal"]) : Net.dict(entity["abnormity"])
        let issuerInfo = WorkOrderIssuerInfo.resolve(
            dicts: tab == .abnormity ? [r.raw] : [entity, nestedAbnormal, r.raw, task],
            userDirectory: userDirectory.namesByID
        )
        let displayTime = issuerInfo.time.isEmpty ? WorkOrderIssuerInfo.cleanTimestamp(r.subtitle) : issuerInfo.time
        let effectiveInfo = WorkOrderIssuerInfo(person: issuerInfo.person, time: displayTime)
        let issuerLabel = tab == .abnormity ? "上报" : "下发"

        let sectionDict = Net.dict(tab == .abnormity ? r.raw["processSection"] : entity["processSection"])
        let sectionName = firstNonEmpty(
            Net.str(sectionDict, "sname"), Net.str(sectionDict, "name"),
            Net.str(entity, "processSectionName"), Net.str(r.raw, "processSectionName")
        )
        let equipmentName = firstNonEmpty(
            Net.str(entity, "equipmentNames"), Net.str(entity, "equipmentName"),
            Net.str(r.raw, "equipmentNames"), Net.str(r.raw, "equipmentName")
        )
        let plantName: String = {
            guard app.orgUnits.count > 1 || app.isAggregateUnit else { return "" }
            return firstNonEmpty(
                Net.str(Net.dict(entity["unit"]), "name"), Net.str(Net.dict(entity["company"]), "name"),
                Net.str(Net.dict(r.raw["unit"]), "name"), Net.str(Net.dict(r.raw["company"]), "name"),
                Net.str(entity, "unitName"), Net.str(r.raw, "unitName")
            )
        }()
        let orderNo = firstNonEmpty(Net.str(entity, "detailNumber"), Net.str(r.raw, "detailNumber"))
        let contextMeta = [plantName, sectionName, equipmentName].filter { !$0.isEmpty }.joined(separator: " · ")

        let assigneeID = rowAssigneeID(r)
        let isUnclaimed = tab != .abnormity && rowSupportsClaim(r)
        let isMine = tab != .abnormity && !Net.shared.userid.isEmpty && assigneeID == Net.shared.userid
        let assigneeName: String = {
            guard tab != .abnormity, !assigneeID.isEmpty else { return "" }
            let rawName: String
            if let mapped = userDirectory.namesByID[assigneeID], WorkOrderIssuerInfo.isReadableHumanName(mapped) {
                rawName = mapped
            } else {
                let targetUsers = firstNonEmpty(Net.str(r.raw, "targetUsersName"), Net.str(task, "assigneeName"))
                if !targetUsers.isEmpty {
                    rawName = targetUsers
                } else {
                    rawName = WorkOrderIssuerInfo.isReadableHumanName(assigneeID) ? assigneeID : ""
                }
            }
            let parts = rawName
                .components(separatedBy: CharacterSet(charactersIn: ",，、;；"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if parts.count > 1, let first = parts.first {
                return "\(first) 等\(parts.count)人"
            }
            return rawName
        }()

        let plannedDue = WorkOrderIssuerInfo.cleanTimestamp(firstNonEmpty(Net.str(entity, "plannedenddt"), Net.str(r.raw, "plannedenddt")))
        let waitSource = firstNonEmpty(Net.str(task, "createTime"), displayTime)
        let waitText = waitSource.isEmpty ? "" : WorkOrderIssuerInfo.elapsedDurationText(from: waitSource)
        let attachmentCount: Int = {
            if let c = Net.optionalInt(r.raw, "fileCount") ?? Net.optionalInt(entity, "fileCount"), c > 0 { return c }
            let list = Net.array(r.raw, key: "files").count + Net.array(entity, key: "files").count
            return list
        }()

        return VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top, spacing: 8) {
                Text(r.title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(C.text)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !r.status.isEmpty {
                    let resolvedStatus = statusText(r.status)
                    StatusPill(text: resolvedStatus, color: resolvedStatus == "待认领" ? C.warnOrange : C.barAccent)
                }
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .padding(.top, 3)
                    .accessibilityHidden(true)
            }

            if !contextMeta.isEmpty || !orderNo.isEmpty {
                HStack(spacing: 6) {
                    if !contextMeta.isEmpty {
                        Text(contextMeta)
                            .font(.caption)
                            .foregroundStyle(C.sub)
                            .lineLimit(1)
                            .layoutPriority(1)
                    }
                    Spacer(minLength: 4)
                    if !orderNo.isEmpty {
                        Text(orderNo)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(C.sub)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 132, alignment: .trailing)
                    }
                }
            }

            let showUnclaimedPill = isUnclaimed && statusText(r.status) != "待认领"
            let hasStatusPills = showUnclaimedPill || isMine || !assigneeName.isEmpty
            let showPlannedDue = !plannedDue.isEmpty
            let hasTimingMeta = showPlannedDue || !waitText.isEmpty || attachmentCount > 0

            if hasStatusPills {
                HStack(spacing: 6) {
                    if showUnclaimedPill {
                        StatusPill(text: "待认领", color: C.warnOrange)
                    } else if isMine {
                        StatusPill(text: "我负责", color: C.okGreen)
                    } else if !assigneeName.isEmpty {
                        StatusPill(text: "处理人 \(assigneeName)", color: C.barAccent)
                    }
                    Spacer(minLength: 0)
                }
            }

            if hasTimingMeta {
                HStack(spacing: 8) {
                    if showPlannedDue {
                        Text("截止 \(String(plannedDue.prefix(10)))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(C.sub)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    if !waitText.isEmpty {
                        Text("已等 \(waitText)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(C.sub)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    if attachmentCount > 0 {
                        Label("\(attachmentCount)", systemImage: "paperclip")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(C.barAccent)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    Spacer(minLength: 0)
                }
            }

            if !effectiveInfo.isEmpty {
                Divider()
                WorkOrderIssuerLine(label: issuerLabel, info: effectiveInfo)
            }
        }
        .padding(14)
        .elevatedCard(cornerRadius: 14)
        .accessibilityElement(children: .combine)
    }

    private func statusText(_ s: String) -> String {
        switch s {
        case "1": return "进行中"
        case "2": return "已完成"
        case "3": return "已关闭"
        default:  return s
        }
    }

    @ViewBuilder
    private func destination(for r: GenericRow, activeTab: FaultTab) -> some View {
        switch activeTab {
        case .abnormity:
            FaultDetailScreen(report: r) {
                store.removeRow(id: r.id)
                // FaultDetailScreen 已触发 app.faultListRevision += 1，不再二次并发 reload 造成双发
            }
        case .dispose, .repairTask, .maintainTask:
            FaultAuditScreen(
                order: r,
                title: activeTab.rawValue,
                onChanged: {
                    store.removeRow(id: r.id)
                    // FaultAuditScreen 已触发 app.faultListRevision += 1，不再二次并发 reload 造成双发
                },
                onClaimed: {
                    Task { await reload(force: true) }
                }
            )
        case .dispatch:
            EmptyView()
        }
    }

    private func reload(nextPage: Bool = false, force: Bool = false) async {
        guard tab != .dispatch else { return }
        await store.load(tab: tab, unit: app.unit, search: appliedSearch, nextPage: nextPage, force: force)
        guard !Task.isCancelled && store.error == nil else { return }
        if !nextPage {
            let effectiveUnit = tab == .abnormity ? app.unit : ""
            lastLoadedKey = "\(effectiveUnit)|\(app.foregroundRefresh)|\(app.faultListRevision)"
        }
        userDirectory.learn(from: store.rows.flatMap { row -> [[String: Any]] in
            [row.raw, Net.dict(row.raw["businessEntity"]), Net.dict(row.raw["task"])]
        })
    }
}
