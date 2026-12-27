import SwiftUI
import UIKit

/// 持久化生产监视页上次选中的工艺段（「所有点」）与监视范围（「集控监视」），按服务器+账号+厂区隔离存储。
/// 首次打开某厂区时默认展示工艺段网格；选定后自动记住，重启应用直接进入上次工艺段。
enum MonitoringSelectionStore {
    private static let sectionPrefix = "com.patrol.checkin.monitor.section.v1."
    private static let groupPrefix = "com.patrol.checkin.monitor.group.v1."

    private static func storageKey(prefix: String, server: String, userID: String, unit: String) -> String {
        let uid = userID.trimmingCharacters(in: .whitespacesAndNewlines)
        return uid.isEmpty ? "\(prefix)\(server).\(unit)" : "\(prefix)\(server).\(uid).\(unit)"
    }

    static func savedSection(
        for unit: String,
        server: String = Net.server,
        userID: String = "",
        defaults: UserDefaults = .standard
    ) -> String {
        guard !unit.isEmpty else { return "" }
        return defaults.string(forKey: storageKey(prefix: sectionPrefix, server: server, userID: userID, unit: unit)) ?? ""
    }

    static func saveSection(
        _ code: String,
        for unit: String,
        server: String = Net.server,
        userID: String = "",
        defaults: UserDefaults = .standard
    ) {
        guard !unit.isEmpty else { return }
        let key = storageKey(prefix: sectionPrefix, server: server, userID: userID, unit: unit)
        if code.isEmpty {
            defaults.removeObject(forKey: key)
        } else {
            defaults.set(code, forKey: key)
        }
    }

    static func savedGroup(
        for unit: String,
        server: String = Net.server,
        userID: String = "",
        defaults: UserDefaults = .standard
    ) -> String {
        guard !unit.isEmpty else { return "" }
        return defaults.string(forKey: storageKey(prefix: groupPrefix, server: server, userID: userID, unit: unit)) ?? ""
    }

    static func saveGroup(
        _ groupID: String,
        for unit: String,
        server: String = Net.server,
        userID: String = "",
        defaults: UserDefaults = .standard
    ) {
        guard !unit.isEmpty else { return }
        let key = storageKey(prefix: groupPrefix, server: server, userID: userID, unit: unit)
        if groupID.isEmpty {
            defaults.removeObject(forKey: key)
        } else {
            defaults.set(groupID, forKey: key)
        }
    }
}

struct ProcessSectionItem: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let code: String
    let name: String

    var optionByCode: FormOption { FormOption(id: code, name: name) }
    var optionByID: FormOption { FormOption(id: id, name: name) }
}

/// 跨模块共享工艺段 SWR + Single-Flight 仓库（生产监视「所有点」与异常上报共享同一份磁盘/内存缓存）。
/// 每次仅拉取 `rows=100`（按需自动翻页），避免 `rows=1000` 慢查询与并发重复拉取。
@MainActor
final class ProcessSectionStore {
    static let shared = ProcessSectionStore()

    private let freshTTL: TimeInterval = 30 * 60
    private let maxStaleTTL: TimeInterval = 7 * 86400
    private var inFlight: [String: (token: UUID, task: Task<[ProcessSectionItem], Error>)] = [:]
    private var generation: UInt64 = 0

    private init() {}

    private static func cacheKey(unitId: String) -> String {
        "process_sections|\(unitId)"
    }

    func peekCached(unitId: String) -> DiskSWRCache.EntryResult<[ProcessSectionItem]>? {
        guard !unitId.isEmpty else { return nil }
        guard let hit = DiskSWRCache.shared.peekMemory(
            [ProcessSectionItem].self,
            namespace: DiskSWRCache.currentNamespace(),
            key: Self.cacheKey(unitId: unitId),
            freshTTL: freshTTL,
            maxStaleTTL: maxStaleTTL
        ) else { return nil }
        return DiskSWRCache.EntryResult(
            value: ProductionMonitoringScreen.sortProcessSectionItems(hit.value),
            savedAt: hit.savedAt,
            isFresh: hit.isFresh
        )
    }

    func loadCached(unitId: String) async -> DiskSWRCache.EntryResult<[ProcessSectionItem]>? {
        guard !unitId.isEmpty else { return nil }
        guard let hit = await DiskSWRCache.shared.load(
            [ProcessSectionItem].self,
            namespace: DiskSWRCache.currentNamespace(),
            key: Self.cacheKey(unitId: unitId),
            freshTTL: freshTTL,
            maxStaleTTL: maxStaleTTL
        ) else { return nil }
        return DiskSWRCache.EntryResult(
            value: ProductionMonitoringScreen.sortProcessSectionItems(hit.value),
            savedAt: hit.savedAt,
            isFresh: hit.isFresh
        )
    }

    func fetch(unitId: String, forceRefresh: Bool = false, background: Bool = false) async throws -> [ProcessSectionItem] {
        guard !unitId.isEmpty else { return [] }
        let ns = DiskSWRCache.currentNamespace()
        let key = Self.cacheKey(unitId: unitId)
        if !forceRefresh, let hit = await loadCached(unitId: unitId), hit.isFresh {
            return hit.value
        }
        let flightKey = "\(ns)|\(unitId)|\(background ? "bg" : "fg")"
        if forceRefresh, let stale = inFlight.removeValue(forKey: flightKey) {
            stale.task.cancel()
        } else if let existing = inFlight[flightKey] {
            return try await existing.task.value
        }
        let gen = generation
        let taskToken = UUID()
        let task = Task<[ProcessSectionItem], Error> {
            let pageSize = 100
            func fetchPage(_ page: Int) async throws -> (items: [ProcessSectionItem], rawCount: Int, total: Int) {
                let raw = try await Net.shared.query(
                    "SIPAIIS_DataCenter/work/processSection/getlist.do",
                    ["unitId": unitId, "page": String(page), "rows": String(pageSize)],
                    background: background
                )
                try Task.checkCancellation()
                return try await Task.detached(priority: .userInitiated) { () throws -> (items: [ProcessSectionItem], rawCount: Int, total: Int) in
                    let root = Net.dict(raw)
                    let records = root["rows"] ?? Net.dict(root["result"])["rows"] ?? root["result"] ?? raw
                    guard let rows = Net.objectRows(records) else {
                        throw APIError.message(Net.message(raw, fallback: "服务未返回工艺段列表"))
                    }
                    let total = max(Net.int(root, "total"), Net.int(Net.dict(root["result"]), "total"))
                    var pageItems: [ProcessSectionItem] = []
                    pageItems.reserveCapacity(rows.count)
                    for row in rows {
                        let rawID = Net.str(row, "id").trimmingCharacters(in: .whitespacesAndNewlines)
                        let code = Net.str(row, "code").trimmingCharacters(in: .whitespacesAndNewlines)
                        let name = Net.str(row, "name").trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !name.isEmpty, FormOption.showsProcessItem(name) else { continue }
                        let effectiveID = rawID.isEmpty ? code : rawID
                        let effectiveCode = code.isEmpty ? rawID : code
                        guard !effectiveID.isEmpty, !effectiveCode.isEmpty else { continue }
                        pageItems.append(ProcessSectionItem(id: effectiveID, code: effectiveCode, name: name))
                    }
                    return (pageItems, rows.count, total)
                }.value
            }

            let first = try await fetchPage(1)
            var orderedPages: [Int: [ProcessSectionItem]] = [1: first.items]
            if first.rawCount >= pageSize && first.total > pageSize {
                let totalPages = min(5, max(1, (first.total + pageSize - 1) / pageSize))
                if totalPages >= 2 {
                    try await withThrowingTaskGroup(of: (Int, [ProcessSectionItem]).self) { group in
                        for p in 2...totalPages {
                            group.addTask {
                                let res = try await fetchPage(p)
                                return (p, res.items)
                            }
                        }
                        for try await (p, items) in group {
                            orderedPages[p] = items
                        }
                    }
                }
            }
            var collected: [ProcessSectionItem] = []
            var seenCodes = Set<String>()
            var seenIDs = Set<String>()
            for p in orderedPages.keys.sorted() {
                for item in orderedPages[p] ?? [] {
                    let isNewCode = seenCodes.insert(item.code).inserted
                    let isNewID = seenIDs.insert(item.id).inserted
                    if isNewCode && isNewID {
                        collected.append(item)
                    }
                }
            }
            return ProductionMonitoringScreen.sortProcessSectionItems(collected)
        }
        inFlight[flightKey] = (token: taskToken, task: task)
        defer {
            if generation == gen && inFlight[flightKey]?.token == taskToken {
                inFlight.removeValue(forKey: flightKey)
            }
        }
        let items = try await task.value
        if generation == gen && !items.isEmpty {
            DiskSWRCache.shared.save(items, namespace: ns, key: key)
        }
        return items
    }

    func clear() {
        generation &+= 1
        for entry in inFlight.values { entry.task.cancel() }
        inFlight.removeAll()
    }
}

struct ProductionMonitoringScreen: View {
    var isTabActive: Bool = true
    @EnvironmentObject private var app: AppState
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject private var limitStore = SCADALimitStore.shared
    @State private var tab = 0
    @State private var visitedAllPoints = false
    @State private var groups: [FormOption] = []
    @State private var group = ""
    @State private var centralPoints: [Reading] = []
    @State private var centralLoading = false
    @State private var centralError: String?
    @State private var sectionCode = ""
    @State private var signal = ""
    @State private var sections: [FormOption] = []
    @State private var points: [Reading] = []
    @State private var page = 0
    @State private var more = false
    @State private var loading = false
    @State private var error: String?
    @State private var lastFailedWasNextPage = false
    @State private var sectionError: String?
    @State private var requestNumber = 0
    @State private var groupReqID = 0
    @State private var centralReqID = 0
    @State private var sectionReqID = 0
    @State private var sectionsLoaded = false
    @State private var sectionsAreFresh = false
    @State private var inFlightCentralKey = ""
    @State private var centralCache: [String: [Reading]] = [:]
    @State private var groupCache: [String: [FormOption]] = [:]
    @State private var lastLoadedAllFilter: PointFilter?
    @State private var lastLoadedCentralKey = ""
    @State private var loadedCentralGroupKey = ""
    @State private var lastLoadedUnit = ""
    @State private var loadedGroupsUnit = ""
    @State private var loadedSectionsUnit = ""

    private func limitAlerts(for list: [Reading]) -> [SCADALimitAlarmBanner.AlertItem] {
        list.compactMap { point in
            guard let violation = limitStore.evaluate(valueText: point.value, digital: point.digital, pointID: point.id, name: point.name) else {
                return nil
            }
            return SCADALimitAlarmBanner.AlertItem(
                id: point.id,
                pointID: point.id,
                name: point.name,
                valueText: point.value,
                violation: violation
            )
        }
    }

    private func checkThresholdAlarms(_ list: [Reading]) {
        guard !list.isEmpty else { return }
        let mapped = list.map { (pointID: $0.id, name: $0.name, valueText: $0.value, digital: $0.digital) }
        let limitSoundPlayed = limitStore.notifyIfNewlyExceeded(mapped)
        let resolvedPlantName = app.unitName == "正在加载…" ? "" : app.unitName
        DataAnomalyStore.shared.observeLiveReadings(
            plantID: app.unit,
            plantName: resolvedPlantName,
            readings: mapped,
            operatorName: app.currentUserName,
            playFeedback: !limitSoundPlayed
        )
    }

    private struct PointFilter: Equatable {
        let unit: String
        let section: String
        let signal: String
        let refresh: Int
    }

    private var filter: PointFilter {
        PointFilter(
            unit: app.unit,
            section: sectionCode,
            signal: signal,
            refresh: app.foregroundRefresh
        )
    }

    private struct LiveKey: Equatable {
        let tab: Int
        let group: String
        let points: PointFilter
    }

    private var liveKey: LiveKey {
        LiveKey(tab: tab, group: group, points: filter)
    }

    struct Reading: Identifiable, Codable, Equatable, Sendable {
        let id: String
        let name: String
        let value: String
        let unit: String
        let digital: Bool
    }

    private struct AllPointsPageCache: Codable {
        let points: [Reading]
        let more: Bool
    }

    var body: some View {
        Group {
            if app.isAggregateUnit {
                ProductionBoardScreen(
                    embedded: true,
                    isTabActive: isTabActive
                )
            } else {
                singlePlantBody
            }
        }
        .onChange(of: app.isAggregateUnit) { isAgg in
            if isAgg {
                lastLoadedUnit = ""
                lastLoadedAllFilter = nil
                lastLoadedCentralKey = ""
                loadedGroupsUnit = ""
                loadedSectionsUnit = ""
            }
        }
    }

    private static var chartCurveSymbol: String {
        if #available(iOS 16.0, *) { return "chart.xyaxis.line" }
        return "chart.line.uptrend.xyaxis"
    }

    private var selectedSectionTitle: String {
        if sections.isEmpty { return "工艺段" }
        if sectionCode.isEmpty { return "请选择工艺段" }
        return sections.first(where: { $0.id == sectionCode })?.name ?? "工艺段"
    }

    private var selectedSignalTitle: String {
        switch signal {
        case "AI": return "模拟量输入 (AI)"
        case "DI": return "开关量输入 (DI)"
        case "AO": return "模拟量输出 (AO)"
        case "DO": return "开关量输出 (DO)"
        default: return "全部信号"
        }
    }

    private var selectedGroupTitle: String {
        if groups.isEmpty { return "暂无监视范围" }
        return groups.first(where: { $0.id == group })?.name ?? groups.first?.name ?? "监视范围"
    }

    private var singlePlantBody: some View {
        VStack(spacing: 0) {
            BlueHeader(
                title: "生产监视",
                leading: app.orgUnits.count > 1 ? AnyView(singlePlantUnitSwitchControl) : nil,
                trailing: AnyView(
                    Button {
                        app.pushRoot(.productionBoard)
                    } label: {
                        HeaderGlassPill {
                            Text("生产看板")
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundColor(.white)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                        }
                        .frame(minHeight: 44)
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
                )
            )
            MonitoringTabs(titles: ["集控监视", "所有点"], selection: $tab)
            let activeLimitAlerts: [SCADALimitAlarmBanner.AlertItem] = {
                if tab == 0 { return loadedGroupsUnit == app.unit ? limitAlerts(for: centralPoints) : [] }
                return loadedSectionsUnit == app.unit ? limitAlerts(for: points) : []
            }()
            DataAnomalyOngoingBanner(
                plantID: app.unit,
                excludingExceedancePointIDs: Set(activeLimitAlerts.map(\.pointID)),
                excludingExceedancePointNames: Set(activeLimitAlerts.map { DataAnomalyDetector.normalizedPointName($0.name) }),
                onTapRecord: { rec in
                    if !rec.pointID.isEmpty {
                        let start = rec.startedAt.addingTimeInterval(-2 * 3600)
                        let end = Date()
                        app.pushRoot(.pointHistory(id: rec.pointID, name: rec.pointName, interval: DateInterval(start: start, end: max(start.addingTimeInterval(3600), end)), unit: rec.unitText))
                    } else {
                        app.pushRoot(.dataAnomaly)
                    }
                },
                onOpenReport: {
                    app.pushRoot(.dataAnomaly)
                }
            )
            ZStack {
                centralMonitoring(alerts: tab == 0 ? activeLimitAlerts : [])
                    .opacity(tab == 0 ? 1 : 0)
                    .allowsHitTesting(tab == 0)
                    .accessibilityHidden(tab != 0)
                    .zIndex(tab == 0 ? 1 : 0)

                if tab == 1 || visitedAllPoints {
                    allPointsMonitoring(alerts: tab == 1 ? activeLimitAlerts : [])
                        .opacity(tab == 1 ? 1 : 0)
                        .allowsHitTesting(tab == 1)
                        .accessibilityHidden(tab != 1)
                        .zIndex(tab == 1 ? 1 : 0)
                }
            }
            .clipped()
            .zIndex(0)
            .transaction { $0.animation = nil }
            .onChange(of: tab) { newTab in
                if newTab == 1 {
                    visitedAllPoints = true
                }
            }
        }
        .task(id: "\(app.unit)|\(isTabActive)") {
            guard isTabActive else { return }
            let unitKey = app.unit
            guard !app.isAggregateUnit, !unitKey.isEmpty else { return }
            if lastLoadedUnit == unitKey && loadedGroupsUnit == unitKey { return }
            let unitChanged = (lastLoadedUnit != unitKey)
            lastLoadedUnit = unitKey
            let ns = DiskSWRCache.currentNamespace()
            let rememberedGroup = MonitoringSelectionStore.savedGroup(for: unitKey, userID: Net.shared.userid)
            let rememberedSection = MonitoringSelectionStore.savedSection(for: unitKey, userID: Net.shared.userid)
            if unitChanged {
                lastLoadedAllFilter = nil
                lastLoadedCentralKey = ""
                loadedCentralGroupKey = ""
                loadedSectionsUnit = ""
                sectionsAreFresh = false
                sectionCode = rememberedSection
                sections = []
                sectionsLoaded = false
                points = []
                page = 0
                more = false
            }
            loadedGroupsUnit = ""

            // 并行读取集控分组、工艺段、记忆集控测点与记忆工艺段测点磁盘缓存，消除串行等待
            let needGroupDisk = (groupCache[unitKey] ?? []).isEmpty
                && DiskSWRCache.shared.peekMemory([FormOption].self, namespace: ns, key: "scada_groups|\(unitKey)", freshTTL: 30 * 60) == nil
            let needSectionDisk = (unitChanged || !sectionsLoaded)
                && ProcessSectionStore.shared.peekCached(unitId: unitKey) == nil
            let rememberedCentralCacheKey = "\(unitKey)|\(rememberedGroup)"
            let needCentralDisk = !rememberedGroup.isEmpty
                && (centralCache[rememberedCentralCacheKey] ?? []).isEmpty
                && DiskSWRCache.shared.peekMemory([Reading].self, namespace: ns, key: "scada_central|\(rememberedCentralCacheKey)", freshTTL: 30) == nil
            let rememberedAllDiskKey = "scada_all|\(unitKey)|\(rememberedSection)|\(signal)"
            let needAllPointsDisk = !rememberedSection.isEmpty
                && DiskSWRCache.shared.peekMemory(AllPointsPageCache.self, namespace: ns, key: rememberedAllDiskKey, freshTTL: 30) == nil

            async let diskGroupHit: DiskSWRCache.EntryResult<[FormOption]>? = needGroupDisk
                ? DiskSWRCache.shared.load([FormOption].self, namespace: ns, key: "scada_groups|\(unitKey)", freshTTL: 30 * 60)
                : nil
            async let diskSectionHit: DiskSWRCache.EntryResult<[ProcessSectionItem]>? = needSectionDisk
                ? ProcessSectionStore.shared.loadCached(unitId: unitKey)
                : nil
            async let diskCentralHit: DiskSWRCache.EntryResult<[Reading]>? = needCentralDisk
                ? DiskSWRCache.shared.load([Reading].self, namespace: ns, key: "scada_central|\(rememberedCentralCacheKey)", freshTTL: 30)
                : nil
            async let diskAllPointsHit: DiskSWRCache.EntryResult<AllPointsPageCache>? = needAllPointsDisk
                ? DiskSWRCache.shared.load(AllPointsPageCache.self, namespace: ns, key: rememberedAllDiskKey, freshTTL: 30)
                : nil

            var hydratedGroups = groupCache[unitKey] ?? []
            var groupsAreFresh = false
            if hydratedGroups.isEmpty {
                if let memHit = DiskSWRCache.shared.peekMemory([FormOption].self, namespace: ns, key: "scada_groups|\(unitKey)", freshTTL: 30 * 60) {
                    hydratedGroups = memHit.value
                    groupsAreFresh = memHit.isFresh
                } else if let diskHit = await diskGroupHit {
                    guard app.unit == unitKey else { return }
                    hydratedGroups = diskHit.value
                    groupsAreFresh = diskHit.isFresh
                }
            }
            let resolvedSectionHit: DiskSWRCache.EntryResult<[ProcessSectionItem]>?
            if let memSection = ProcessSectionStore.shared.peekCached(unitId: unitKey) {
                resolvedSectionHit = memSection
            } else {
                resolvedSectionHit = await diskSectionHit
            }
            let prefetchedCentralHit = await diskCentralHit
            let prefetchedAllPointsHit = await diskAllPointsHit
            guard app.unit == unitKey else { return }

            if !hydratedGroups.isEmpty {
                groupCache[unitKey] = hydratedGroups
                groups = hydratedGroups
                let nextGroup: String
                if !rememberedGroup.isEmpty, hydratedGroups.contains(where: { $0.id == rememberedGroup }) {
                    nextGroup = rememberedGroup
                } else {
                    nextGroup = hydratedGroups.first?.id ?? ""
                }
                group = nextGroup
                let cacheKey = "\(unitKey)|\(nextGroup)"
                var cachedCentral = centralCache[cacheKey] ?? []
                if cachedCentral.isEmpty, !nextGroup.isEmpty {
                    if let mem = DiskSWRCache.shared.peekMemory([Reading].self, namespace: ns, key: "scada_central|\(cacheKey)", freshTTL: 30) {
                        cachedCentral = mem.value
                        centralCache[cacheKey] = cachedCentral
                    } else if cacheKey == rememberedCentralCacheKey, let pre = prefetchedCentralHit {
                        cachedCentral = pre.value
                        centralCache[cacheKey] = cachedCentral
                    } else if let hit = await DiskSWRCache.shared.load([Reading].self, namespace: ns, key: "scada_central|\(cacheKey)", freshTTL: 30) {
                        guard app.unit == unitKey else { return }
                        cachedCentral = hit.value
                        centralCache[cacheKey] = cachedCentral
                    }
                }
                centralPoints = cachedCentral
                loadedCentralGroupKey = cachedCentral.isEmpty ? "" : cacheKey
                loadedGroupsUnit = unitKey
            } else {
                groups = []
                group = rememberedGroup
                centralPoints = []
                centralLoading = true
            }

            if loadedSectionsUnit != unitKey && !sectionsLoaded {
                if sectionCode.isEmpty {
                    sectionCode = rememberedSection
                }
                if let secHit = resolvedSectionHit, !secHit.value.isEmpty {
                    sections = Self.sortProcessSections(secHit.value.map(\.optionByCode))
                    sectionsLoaded = true
                    sectionsAreFresh = secHit.isFresh
                    loadedSectionsUnit = unitKey
                    if !rememberedSection.isEmpty,
                       let ptHit = DiskSWRCache.shared.peekMemory(AllPointsPageCache.self, namespace: ns, key: rememberedAllDiskKey, freshTTL: 30) ?? prefetchedAllPointsHit {
                        points = ptHit.value.points
                        more = ptHit.value.more
                        page = ptHit.value.points.isEmpty ? 0 : 1
                    } else if unitChanged {
                        points = []
                        page = 0
                        more = false
                    }
                } else if unitChanged {
                    points = []
                    sections = []
                    sectionsLoaded = false
                    sectionsAreFresh = false
                }
            }
            // 在集控监视页时后台低优先级预热工艺段，切换到「所有点」0ms 秒开
            if tab == 0 && (!sectionsLoaded || !sectionsAreFresh) {
                Task(priority: .utility) {
                    _ = try? await ProcessSectionStore.shared.fetch(unitId: unitKey)
                }
            }
            // 仅负责加载集控分组（工艺段由 allPointsMonitoring 的唯一 .task 负责，杜绝重复请求与自取消）
            if !groupsAreFresh {
                if tab == 0 && !rememberedGroup.isEmpty && centralPoints.isEmpty && !groups.isEmpty {
                    async let centralOptions: Void = loadGroups()
                    async let rememberedPoints: Void = loadGroupPoints(quiet: false)
                    _ = await (centralOptions, rememberedPoints)
                } else if tab == 0 || groups.isEmpty {
                    await loadGroups()
                }
            }
        }
        .onChange(of: app.foregroundRefresh) { _ in
            guard isTabActive, !app.isAggregateUnit else { return }
            if tab == 0 && groups.isEmpty {
                Task { await loadGroups() }
            }
        }
        .background(
            TabScopedPoller(
                tabRouter: app.tabRouter,
                activeTab: 2,
                enabled: scenePhase == .active && !app.isAggregateUnit,
                key: liveKey,
                intervalSeconds: 30
            ) {
                if tab == 0 && !centralLoading {
                    await loadGroupPoints(quiet: true, silentError: true)
                } else if tab == 1 && !loading {
                    await load(page: 1, quiet: true, silentError: true)
                }
            }
        )
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
    }

    @ViewBuilder
    private var singlePlantUnitSwitchControl: some View {
        let unitPill = HeaderGlassPill(subtlePillOnLegacy: true) {
            HStack(spacing: 3) {
                Text(app.unitName)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .frame(maxWidth: 84, alignment: .leading)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .fixedSize()
                    .accessibilityHidden(true)
            }
            .foregroundColor(.white)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
        }
        .frame(minHeight: 44)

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
    }

    @ViewBuilder
    private var sectionPickerControl: some View {
        let sectionLabel = HStack(spacing: 5) {
            Text(selectedSectionTitle)
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 2)
            Image(systemName: "chevron.up.chevron.down")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .foregroundStyle(sectionsLoaded ? C.text : .secondary)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, minHeight: 44)
        .adaptiveInputControl(in: Capsule(), legacyCornerRadius: 10)
        .contentShape(Capsule())

        Menu {
            Button {
                if !sectionCode.isEmpty {
                    Haptics.selection()
                    sectionCode = ""
                }
            } label: {
                let resetTitle = sections.isEmpty ? "工艺段" : (sectionCode.isEmpty ? "请选择工艺段" : "全部工艺段总览")
                if sectionCode.isEmpty { Label(resetTitle, systemImage: "checkmark") }
                else { Label(resetTitle, systemImage: "square.grid.2x2") }
            }
            ForEach(sections) { section in
                Button {
                    if sectionCode != section.id {
                        Haptics.selection()
                        sectionCode = section.id
                    }
                } label: {
                    if sectionCode == section.id { Label(section.name, systemImage: "checkmark") }
                    else { Text(section.name) }
                }
            }
        } label: {
            sectionLabel
        }
        .modifier(FixedMenuOrderModifier())
        .accessibilityLabel("工艺段")
        .accessibilityValue(selectedSectionTitle)
        .onChange(of: sectionCode) { newCode in
            guard sectionsLoaded && loadedSectionsUnit == app.unit else { return }
            MonitoringSelectionStore.saveSection(newCode, for: app.unit, userID: Net.shared.userid)
        }
    }

    private var signalPickerControl: some View {
        Menu {
            ForEach([
                ("", "全部信号"),
                ("AI", "模拟量输入 (AI)"),
                ("DI", "开关量输入 (DI)"),
                ("AO", "模拟量输出 (AO)"),
                ("DO", "开关量输出 (DO)")
            ], id: \.0) { code, title in
                Button {
                    if signal != code {
                        Haptics.selection()
                        signal = code
                    }
                } label: {
                    if signal == code { Label(title, systemImage: "checkmark") }
                    else { Text(title) }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Text(selectedSignalTitle)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 2)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .foregroundStyle(sectionsLoaded ? C.text : .secondary)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 44)
            .adaptiveInputControl(in: Capsule(), legacyCornerRadius: 10)
            .contentShape(Capsule())
        }
        .accessibilityLabel("信号类型")
        .accessibilityValue(selectedSignalTitle)
    }

    private func allPointsMonitoring(alerts allAlerts: [SCADALimitAlarmBanner.AlertItem]) -> some View {
        let showSectionGrid = sectionsLoaded && sectionError == nil && sectionCode.isEmpty && !sections.isEmpty
        return VStack(spacing: 0) {
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(spacing: 8) {
                        sectionPickerControl
                        signalPickerControl
                    }
                } else {
                    HStack(spacing: 10) {
                        sectionPickerControl
                        signalPickerControl
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 2)
            .padding(.bottom, 8)
            .disabled(!sectionsLoaded)
            Divider()
                .opacity(0.45)

            if !allAlerts.isEmpty {
                SCADALimitAlarmBanner(alerts: allAlerts) { alert in
                    let matchedUnit = points.first(where: { $0.id == alert.pointID })?.unit ?? ""
                    app.pushRoot(.pointHistory(id: alert.pointID, name: alert.name, unit: matchedUnit))
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 8)
            }

            if showSectionGrid {
                PullRefreshScrollView(
                    refresh: {
                        await loadSections(quiet: sectionsLoaded, forceRefresh: true)
                    }
                ) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("请选择工艺段查看测点")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                        if sections.isEmpty {
                            EmptyHint(
                                text: "暂无工艺段",
                                systemImage: "square.grid.2x2"
                            )
                        } else {
                            let chipCols = dynamicTypeSize >= .xxLarge
                                ? [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
                                : [GridItem(.adaptive(minimum: 102), spacing: 8)]
                            LazyVGrid(
                                columns: chipCols,
                                spacing: 8
                            ) {
                                ForEach(sections) { sec in
                                    Button {
                                        Haptics.selection()
                                        sectionCode = sec.id
                                    } label: {
                                        Text(sec.name)
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(C.text)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.center)
                                            .frame(maxWidth: .infinity, minHeight: 44, maxHeight: .infinity)
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 6)
                                            .background(C.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                    .strokeBorder(C.cardHairline, lineWidth: 0.7)
                                            )
                                            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    }
                                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
                .background(C.bg)
            } else {
                PullRefreshScrollView(
                    centerShortContent: points.isEmpty && !loading && (sectionError != nil || error != nil || sectionsLoaded),
                    softEdges: .bottom,
                    refresh: {
                        if sectionCode.isEmpty || !sectionsLoaded {
                            await loadSections(quiet: sectionsLoaded, forceRefresh: true)
                        } else {
                            await load(page: 1, quiet: !points.isEmpty)
                        }
                    }
                ) {
                    LazyVStack(spacing: 10) {
                        if !sectionsLoaded && sectionError == nil && sectionCode.isEmpty && points.isEmpty {
                            HStack {
                                Spacer()
                                ProgressView("正在读取工艺段…")
                                    .font(.footnote)
                                Spacer()
                            }
                            .padding(.vertical, 24)
                        } else if let sectionError = sectionError {
                            EmptyHint(
                                text: sectionError,
                                isError: true,
                                actionTitle: "重试读取工艺段",
                                action: { Task { await loadSections(forceRefresh: true) } }
                            )
                        } else if let error = error, points.isEmpty {
                            EmptyHint(
                                text: error,
                                isError: true,
                                actionTitle: "重试",
                                action: { Task { await load(page: 1) } }
                            )
                        } else if loading && points.isEmpty && !sectionCode.isEmpty {
                            HStack {
                                Spacer()
                                ProgressView("正在读取测点…")
                                    .font(.footnote)
                                Spacer()
                            }
                            .padding(.vertical, 24)
                        } else if sectionsLoaded && points.isEmpty && !loading {
                            EmptyHint(
                                text: "暂无测点",
                                systemImage: "waveform.path.ecg"
                            )
                            .frame(maxWidth: .infinity)
                        } else {
                            if let error, !points.isEmpty, !lastFailedWasNextPage {
                                HStack(spacing: 8) {
                                    Text(error)
                                        .foregroundColor(C.dangerRed)
                                        .font(.footnote)
                                        .lineLimit(2)
                                    Spacer(minLength: 4)
                                    Button("重试") {
                                        Task { await load(page: 1, quiet: true) }
                                    }
                                    .font(.caption.weight(.semibold))
                                    .foregroundColor(C.barAccent)
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 4)
                                .background(C.dangerRed.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                            groupedReadingsCards(points, triggerLoadMore: true)

                            if !sectionCode.isEmpty {
                                ListPaginationFooter(
                                    loadingMore: loading && !points.isEmpty,
                                    hasMore: more,
                                    error: lastFailedWasNextPage ? error : nil,
                                    count: points.count,
                                    itemUnit: "个测点",
                                    onLoadMore: { Task { await load(page: page + 1) } }
                                )
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                    .padding(.bottom, 16)
                }
                .background(C.bg)
            }
        }
        // 任务 1：工艺段目录（独立生命周期，不因 sectionsLoaded 变化而自取消！）
        .task(id: "\(app.unit)|\(tab == 1 && isTabActive && !app.isAggregateUnit)") {
            guard tab == 1 && isTabActive && !app.isAggregateUnit, !app.unit.isEmpty else { return }
            if loadedSectionsUnit == app.unit && sectionsLoaded && sectionsAreFresh && sectionError == nil { return }
            await loadSections(quiet: !sections.isEmpty)
        }
        // 任务 2：测点列表（有记忆工艺段时与工艺段目录并发拉取，彻底消除 2-RTT 串行瀑布）
        .task(id: "\(filter.unit)|\(filter.section)|\(filter.signal)|\(filter.refresh)|\(tab == 1 && isTabActive && !app.isAggregateUnit)") {
            guard tab == 1 && isTabActive && !app.isAggregateUnit else { return }
            let targetFilter = filter
            if targetFilter.section.isEmpty {
                if !points.isEmpty {
                    points = []
                    page = 0
                    more = false
                }
                loading = false
                error = nil
                lastFailedWasNextPage = false
                return
            }
            if lastLoadedAllFilter == targetFilter && error == nil { return }
            let isOnlyForegroundBump = lastLoadedAllFilter != nil
                && lastLoadedAllFilter?.unit == targetFilter.unit
                && lastLoadedAllFilter?.section == targetFilter.section
                && lastLoadedAllFilter?.signal == targetFilter.signal
            await load(page: 1, quiet: isOnlyForegroundBump && !points.isEmpty)
            if !Task.isCancelled && error == nil && self.filter == targetFilter {
                lastLoadedAllFilter = targetFilter
            }
        }
    }

    private func centralMonitoring(alerts centralAlerts: [SCADALimitAlarmBanner.AlertItem]) -> some View {
        let groupLabel = HStack(spacing: 6) {
            Text(selectedGroupTitle)
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Image(systemName: "chevron.up.chevron.down")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .foregroundStyle(groups.isEmpty ? .secondary : C.text)
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, minHeight: 44)
        .adaptiveInputControl(in: Capsule(), legacyCornerRadius: 10)
        .contentShape(Capsule())

        return VStack(spacing: 0) {
            Menu {
                if groups.isEmpty {
                    Text("暂无监视范围")
                } else {
                    ForEach(groups) { item in
                        Button {
                            if group != item.id {
                                Haptics.selection()
                                group = item.id
                            }
                        } label: {
                            if group == item.id { Label(item.name, systemImage: "checkmark") }
                            else { Text(item.name) }
                        }
                    }
                }
            } label: {
                groupLabel
            }
            .accessibilityLabel("监视范围")
            .accessibilityValue(selectedGroupTitle)
            .padding(.horizontal, 12)
            .padding(.top, 2)
            .padding(.bottom, 8)
            .disabled(groups.isEmpty)
            Divider()
                .opacity(0.45)
            .onChange(of: group) { newGroup in
                guard !groups.isEmpty, !newGroup.isEmpty, loadedGroupsUnit == app.unit else { return }
                MonitoringSelectionStore.saveGroup(newGroup, for: app.unit, userID: Net.shared.userid)
            }

            if !centralAlerts.isEmpty {
                SCADALimitAlarmBanner(alerts: centralAlerts) { alert in
                    let matchedUnit = centralPoints.first(where: { $0.id == alert.pointID })?.unit ?? ""
                    app.pushRoot(.pointHistory(id: alert.pointID, name: alert.name, unit: matchedUnit))
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 8)
            }

            PullRefreshScrollView(
                centerShortContent: centralPoints.isEmpty && !centralLoading,
                softEdges: .bottom,
                refresh: {
                    if groups.isEmpty {
                        await loadGroups()
                    } else {
                        await loadGroupPoints(quiet: !centralPoints.isEmpty)
                    }
                }
            ) {
                LazyVStack(spacing: 10) {
                    if centralLoading && centralPoints.isEmpty {
                        HStack {
                            Spacer()
                            ProgressView("正在读取集控测点…")
                                .font(.footnote)
                            Spacer()
                        }
                        .padding(.vertical, 24)
                    } else if let error = centralError, centralPoints.isEmpty {
                        EmptyHint(
                            text: error,
                            isError: true,
                            actionTitle: "重试",
                            action: {
                                Task {
                                    if groups.isEmpty { await loadGroups() }
                                    else { await loadGroupPoints() }
                                }
                            }
                        )
                    } else if !centralLoading && centralPoints.isEmpty {
                        EmptyHint(
                            text: "暂无测点",
                            systemImage: "waveform.path.ecg"
                        )
                    } else {
                        if let error = centralError, !centralPoints.isEmpty {
                            HStack(spacing: 8) {
                                Text(error)
                                    .font(.footnote)
                                    .foregroundColor(C.dangerRed)
                                    .lineLimit(2)
                                Spacer(minLength: 4)
                                Button("重试") {
                                    Task { await loadGroupPoints(quiet: true) }
                                }
                                .font(.caption.weight(.semibold))
                                .foregroundColor(C.barAccent)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                            .background(C.dangerRed.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        groupedReadingsCards(centralPoints, triggerLoadMore: false)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 16)
            }
            .background(C.bg)
        }
        .task(id: [app.unit, group, loadedGroupsUnit, String(app.foregroundRefresh), String(tab == 0 && isTabActive)]) {
            guard tab == 0, isTabActive, !app.isAggregateUnit, loadedGroupsUnit == app.unit, !group.isEmpty else { return }
            let key = "\(app.unit)|\(group)|\(app.foregroundRefresh)"
            if lastLoadedCentralKey == key && centralError == nil { return }
            await loadGroupPoints(quiet: !centralPoints.isEmpty && loadedCentralGroupKey == "\(app.unit)|\(group)")
            if !Task.isCancelled && centralError == nil && loadedCentralGroupKey == "\(app.unit)|\(group)" {
                lastLoadedCentralKey = key
            }
        }
    }

    /// 将测点按「实时有效数据」与「待机 / 无数据」智能分组与优先级排序：
    /// 有效非零水质/液位/流量/工艺参数及运行/告警状态排在前面；停止/正常待机及 0 值/空值无数据项统一沉底。
    nonisolated static func sortAndPartitionReadings(_ items: [Reading]) -> (active: [Reading], inactive: [Reading]) {
        func isZeroOrEmptyAnalog(_ r: Reading) -> Bool {
            guard !r.digital else { return false }
            let trimmed = r.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != "—", trimmed != "-", trimmed != "--" else { return true }
            guard let num = SCADALimitStore.parseNumericValue(trimmed), num.isFinite else { return true }
            return abs(num) <= 1e-9
        }

        func activeCategoryRank(_ r: Reading) -> Int {
            let n = r.name.replacingOccurrences(of: " ", with: "").lowercased()
            if !r.digital {
                let isQuality = n.contains("cod") || n.contains("氨氮") || n.contains("nh3")
                    || n.contains("总氮") || n.contains("tn") || n.contains("总磷") || n.contains("tp") || n.contains("ph")
                if isQuality && (n.contains("出水") || n.contains("总排")) { return 0 }
                if isQuality && (n.contains("进水") || n.contains("入水")) { return 1 }
                if n.contains("流量") || n.contains("水量") || n.contains("液位") { return 2 }
                if n.contains("do") || n.contains("溶氧") || n.contains("mlss") || n.contains("污泥浓度")
                    || n.contains("温度") || n.contains("频率") || n.contains("电流") || n.contains("压力") { return 3 }
                return 4
            } else {
                let st = PlantReadingValue.digitalStatus(name: r.name, value: r.value)
                let isAlarm = n.contains("故障") || n.contains("报警") || n.contains("异常")
                if isAlarm && st.active { return 5 }
                return 6
            }
        }

        func isActiveReading(_ r: Reading) -> Bool {
            if !r.digital {
                return !isZeroOrEmptyAnalog(r)
            }
            let st = PlantReadingValue.digitalStatus(name: r.name, value: r.value)
            return st.label == "运行" || st.label == "故障报警" || st.label == "预警"
        }

        let indexed = items.enumerated()
        let active = indexed
            .filter { isActiveReading($0.element) }
            .sorted { lhs, rhs in
                let lr = activeCategoryRank(lhs.element)
                let rr = activeCategoryRank(rhs.element)
                if lr != rr { return lr < rr }
                return lhs.offset < rhs.offset
            }
            .map(\.element)

        let inactive = indexed
            .filter { !isActiveReading($0.element) }
            .sorted { lhs, rhs in
                // 正常/停止的开关量排在零值/空值无数据模拟量之前
                let lRank = lhs.element.digital ? 0 : (lhs.element.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 2 : 1)
                let rRank = rhs.element.digital ? 0 : (rhs.element.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 2 : 1)
                if lRank != rRank { return lRank < rRank }
                return lhs.offset < rhs.offset
            }
            .map(\.element)

        return (active, inactive)
    }

    nonisolated static func processSectionRank(_ name: String) -> Int {
        let n = name.replacingOccurrences(of: " ", with: "").lowercased()
        // 非核心/配电/外围泵站严格排到末尾（配电房绝不出现在前面）
        if n.contains("配电") || n.contains("变电") || n.contains("高压") || n.contains("低压") || n.contains("变压器") {
            return 95
        }
        // 在线水质仪表与核心主工艺按重要度与流程从前到后排序
        if n.contains("出水") && n.contains("仪表") { return 0 }
        if (n.contains("进水") || n.contains("入水")) && n.contains("仪表") { return 1 }
        if n.contains("仪表") || n.contains("在线监测") { return 2 }
        if (n.contains("进水") || n.contains("粗格栅") || n.contains("细格栅") || n.contains("格栅")) && !n.contains("尾水") { return 3 }
        if n.contains("提升泵") && !n.contains("中间") && !n.contains("尾水") && !n.contains("回流") { return 4 }
        if n.contains("沉砂") || n.contains("调节池") || n.contains("水解") { return 5 }
        if n.contains("生化") || n.contains("厌氧") || n.contains("缺氧") || n.contains("好氧") || n.contains("氧化沟") || n.contains("生物池") || n.contains("mbr") || n.contains("aao") { return 6 }
        if n.contains("二沉") || n.contains("终沉") || n.contains("沉淀池") { return 7 }
        if n.contains("风机") || n.contains("鼓风") { return 8 }
        if n.contains("回流") || n.contains("污泥泵") { return 9 }
        if n.contains("中间提升") { return 10 }
        if n.contains("深度处理") || n.contains("纤维转盘") || n.contains("转盘") || n.contains("滤池") || n.contains("高效沉淀") || n.contains("加药") { return 11 }
        if n.contains("消毒") || n.contains("紫外") { return 12 }
        if n.contains("尾水") || n.contains("出水") || n.contains("巴氏") { return 13 }
        if n.contains("脱水") || n.contains("储泥") || n.contains("污泥") { return 20 }
        if n.contains("除臭") { return 25 }
        if n.contains("应急") || n.contains("事故") { return 30 }
        if n.contains("泵站") { return 85 }
        return 40
    }

    nonisolated static func sortProcessSections(_ items: [FormOption]) -> [FormOption] {
        items.enumerated().sorted { lhs, rhs in
            let lr = processSectionRank(lhs.element.name)
            let rr = processSectionRank(rhs.element.name)
            if lr != rr { return lr < rr }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    nonisolated static func sortProcessSectionItems(_ items: [ProcessSectionItem]) -> [ProcessSectionItem] {
        items.enumerated().sorted { lhs, rhs in
            let lr = processSectionRank(lhs.element.name)
            let rr = processSectionRank(rhs.element.name)
            if lr != rr { return lr < rr }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    @ViewBuilder
    private func groupedReadingsCards(_ items: [Reading], triggerLoadMore: Bool) -> some View {
        let grouped = Self.sortAndPartitionReadings(items)
        let showHeaders = !grouped.active.isEmpty && !grouped.inactive.isEmpty
        let lastID = (grouped.inactive.last ?? grouped.active.last)?.id

        if !grouped.active.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                if showHeaders {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(C.okGreen)
                            .frame(width: 6.5, height: 6.5)
                        Text("实时数据")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(C.bodyText)
                        Text("\(grouped.active.count) 项")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(C.sub)
                        Spacer()
                    }
                    .padding(.horizontal, 4)
                }
                LazyVStack(spacing: 0) {
                    ForEach(Array(grouped.active.enumerated()), id: \.element.id) { idx, pt in
                        readingLink(pt, dimmed: false)
                            .onAppear {
                                if triggerLoadMore && more && !loading && error == nil && pt.id == lastID {
                                    Task { await load(page: page + 1) }
                                }
                            }
                        if idx + 1 < grouped.active.count {
                            Divider().padding(.leading, 52)
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
            }
        }

        if !grouped.inactive.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                if showHeaders {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(C.sub.opacity(0.65))
                            .frame(width: 6.5, height: 6.5)
                        Text("待机 / 无数据")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(C.sub)
                        Text("\(grouped.inactive.count) 项")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(C.sub.opacity(0.85))
                        Spacer()
                    }
                    .padding(.horizontal, 4)
                    .padding(.top, 4)
                }
                LazyVStack(spacing: 0) {
                    ForEach(Array(grouped.inactive.enumerated()), id: \.element.id) { idx, pt in
                        readingLink(pt, dimmed: !pt.digital)
                            .onAppear {
                                if triggerLoadMore && more && !loading && error == nil && pt.id == lastID {
                                    Task { await load(page: page + 1) }
                                }
                            }
                        if idx + 1 < grouped.inactive.count {
                            Divider().padding(.leading, 52)
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .elevatedCard(cornerRadius: 14, shadowOpacity: 0.03, shadowRadius: 4, shadowY: 1.5)
            }
        }
    }

    private func readingLink(_ point: Reading, dimmed: Bool = false) -> some View {
        let violation = limitStore.evaluate(valueText: point.value, digital: point.digital, pointID: point.id, name: point.name)
        let configuredLimit = point.digital ? nil : limitStore.limit(forPointID: point.id, name: point.name)
        let titleColor: Color = violation != nil ? C.dangerRed : (dimmed ? C.sub : C.bodyText)
        let valColor: Color = violation != nil ? C.dangerRed : (dimmed ? C.sub : C.bodyText)
        return Button {
            app.pushRoot(.pointHistory(id: point.id, name: point.name, unit: point.unit))
        } label: {
            Group {
                if dynamicTypeSize >= .xxLarge {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 9) {
                            PlantReadingIcon(name: point.name, size: 28).equatable()
                            Text(point.name)
                                .font(.subheadline.weight(violation != nil ? .semibold : .regular))
                                .foregroundColor(titleColor)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        HStack(spacing: 8) {
                            if let violation {
                                Text(violation.detailText)
                                    .font(.caption2.weight(.semibold))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.80)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(C.dangerRedSolid, in: Capsule())
                            } else if let configuredLimit {
                                Text("警戒 \(configuredLimit.compactRangeText)")
                                    .font(.caption2)
                                    .foregroundColor(C.sub)
                            }
                            Spacer(minLength: 4)
                            PlantReadingValue(
                                name: point.name,
                                value: point.value,
                                digital: point.digital,
                                valueColor: valColor,
                                numberSize: 15,
                                unitSize: 11.5,
                                numberWeight: violation != nil ? .bold : .medium
                            )
                        }
                    }
                    .padding(.vertical, 4)
                } else {
                    HStack(spacing: 9) {
                        PlantReadingIcon(name: point.name, size: 28).equatable()
                        VStack(alignment: .leading, spacing: 2.5) {
                            Text(point.name)
                                .font(.subheadline.weight(violation != nil ? .semibold : .regular))
                                .foregroundColor(titleColor)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                            if let violation {
                                HStack(spacing: 4) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .font(.caption2.weight(.bold))
                                    Text(violation.detailText)
                                        .font(.caption2.weight(.semibold))
                                        .minimumScaleFactor(0.80)
                                }
                                .foregroundColor(.white)
                                .lineLimit(1)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(C.dangerRedSolid, in: Capsule())
                            } else if let configuredLimit {
                                Text("警戒 \(configuredLimit.compactRangeText)")
                                    .font(.caption2)
                                    .foregroundColor(C.sub)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 6)
                        PlantReadingValue(
                            name: point.name,
                            value: point.value,
                            digital: point.digital,
                            valueColor: valColor,
                            numberSize: 14.5,
                            unitSize: 11.5,
                            numberWeight: violation != nil ? .bold : .medium
                        )
                        .layoutPriority(1)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(minHeight: 50)
            .background(violation != nil ? C.dangerRed.opacity(colorScheme == .dark ? 0.15 : 0.08) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.99))
        .contextMenu {
            Button {
                let text = point.digital
                    ? "\(point.name)：\(PlantReadingValue.digitalStatus(name: point.name, value: point.value).label)"
                    : "\(point.name)：\(PlantReadingValue.displayValue(point.value))"
                UIPasteboard.general.string = text
                app.show("已复制读数")
            } label: {
                Label("复制当前读数", systemImage: "doc.on.doc")
            }
            Button {
                app.pushRoot(.pointHistory(id: point.id, name: point.name, unit: point.unit))
            } label: {
                Label("查看历史曲线", systemImage: Self.chartCurveSymbol)
            }
        }
    }

    private func loadGroups() async {
        let requestedUnit = app.unit
        guard !app.isAggregateUnit, !requestedUnit.isEmpty else { return }
        groupReqID += 1
        let reqID = groupReqID
        centralError = nil
        if centralPoints.isEmpty { centralLoading = true }
        defer {
            if groupReqID == reqID {
                let willLoadPointsNext = !Task.isCancelled
                    && isTabActive
                    && centralError == nil
                    && requestedUnit == app.unit
                    && tab == 0
                    && !group.isEmpty
                    && centralPoints.isEmpty
                    && loadedGroupsUnit == requestedUnit
                    && lastLoadedCentralKey != "\(requestedUnit)|\(group)|\(app.foregroundRefresh)"
                if !willLoadPointsNext {
                    centralLoading = false
                }
            }
        }
        do {
            let response = try await Net.shared.query(
                "SIPAIIS_DataCenter/work/scadaPic/getlist4Combo.do",
                ["companyId": requestedUnit, "type": "1"])
            try Task.checkCancellation()
            guard groupReqID == reqID, requestedUnit == app.unit else { return }
            let decodedGroups = try await Task.detached(priority: .userInitiated) { () throws -> [FormOption] in
                guard let rows = Net.objectRows(response) else {
                    throw APIError.message(Net.message(response, fallback: "监视范围加载失败"))
                }
                var seenIDs = Set<String>()
                return rows.compactMap { item in
                    let id = Net.str(item, "id")
                    let name = Net.str(item, "text")
                    guard !id.isEmpty, !name.isEmpty, FormOption.showsProcessItem(name), seenIDs.insert(id).inserted else { return nil }
                    return FormOption(id: id, name: name)
                }
            }.value
            try Task.checkCancellation()
            guard groupReqID == reqID, requestedUnit == app.unit else { return }
            groups = decodedGroups
            groupCache[requestedUnit] = decodedGroups
            if !decodedGroups.isEmpty {
                DiskSWRCache.shared.save(decodedGroups, namespace: DiskSWRCache.currentNamespace(), key: "scada_groups|\(requestedUnit)")
            }
            let rememberedGroup = MonitoringSelectionStore.savedGroup(for: requestedUnit, userID: Net.shared.userid)
            let newGroup: String
            if !rememberedGroup.isEmpty, groups.contains(where: { $0.id == rememberedGroup }) {
                newGroup = rememberedGroup
            } else if groups.contains(where: { $0.id == group }) {
                newGroup = group
            } else {
                newGroup = groups.first?.id ?? ""
            }
            group = newGroup
            loadedGroupsUnit = requestedUnit
            if newGroup.isEmpty {
                centralLoading = false
            }
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && groupReqID == reqID && requestedUnit == app.unit {
                centralLoading = false
                if groups.isEmpty { centralError = error.localizedDescription }
            }
        }
    }

    private func loadGroupPoints(quiet: Bool = false, silentError: Bool = false) async {
        let requestedUnit = app.unit
        let requestedGroup = group
        guard !app.isAggregateUnit, !requestedUnit.isEmpty, !requestedGroup.isEmpty else {
            centralPoints = []
            loadedCentralGroupKey = ""
            centralLoading = false
            return
        }
        let cacheKey = "\(requestedUnit)|\(requestedGroup)"
        if inFlightCentralKey == cacheKey { return }
        inFlightCentralKey = cacheKey
        centralReqID += 1
        let reqID = centralReqID
        defer {
            if centralReqID == reqID { centralLoading = false }
            if inFlightCentralKey == cacheKey { inFlightCentralKey = "" }
        }
        let ns = DiskSWRCache.currentNamespace()
        let switchingGroup = loadedCentralGroupKey != cacheKey
        if switchingGroup {
            var cached = centralCache[cacheKey] ?? []
            if cached.isEmpty,
               let memHit = DiskSWRCache.shared.peekMemory([Reading].self, namespace: ns, key: "scada_central|\(cacheKey)", freshTTL: 30) {
                cached = memHit.value
                centralCache[cacheKey] = cached
            } else if cached.isEmpty,
               let diskHit = await DiskSWRCache.shared.load([Reading].self, namespace: ns, key: "scada_central|\(cacheKey)", freshTTL: 30) {
                guard centralReqID == reqID, requestedGroup == group, requestedUnit == app.unit else { return }
                cached = diskHit.value
                centralCache[cacheKey] = cached
            }
            guard !Task.isCancelled, centralReqID == reqID, requestedGroup == group, requestedUnit == app.unit else { return }
            centralPoints = cached
            loadedCentralGroupKey = cached.isEmpty ? "" : cacheKey
            centralError = nil
        }
        let showSpinner = !quiet && centralPoints.isEmpty
        let suppressError = silentError && !centralPoints.isEmpty
        if showSpinner { centralLoading = true }
        if !silentError { centralError = nil }
        do {
            let response = try await Net.shared.query(
                "SIPAIIS_DataCenter/work/scadaPic/getMPointList.do",
                ["companyId": requestedUnit, "pid": requestedGroup])
            try Task.checkCancellation()
            guard centralReqID == reqID, requestedGroup == group, requestedUnit == app.unit else { return }
            let groupName = groups.first { $0.id == requestedGroup }?.name ?? ""
            let decoded = try await Task.detached(priority: .userInitiated) { () throws -> [Reading] in
                guard let rows = Net.objectRows(response) else {
                    throw APIError.message(Net.message(response, fallback: "测点加载失败"))
                }
                var seen = Set<String>()
                return rows.compactMap { item -> Reading? in
                    guard let reading = Self.makeReading(Net.dict(item["mPoint"]), sectionName: groupName), seen.insert(reading.id).inserted else { return nil }
                    return reading
                }
            }.value
            try Task.checkCancellation()
            guard centralReqID == reqID, requestedGroup == group, requestedUnit == app.unit else { return }
            let changed = centralPoints != decoded
            if changed {
                centralPoints = decoded
            }
            loadedCentralGroupKey = cacheKey
            lastLoadedCentralKey = "\(requestedUnit)|\(requestedGroup)|\(app.foregroundRefresh)"
            if changed || centralCache[cacheKey] == nil {
                centralCache[cacheKey] = decoded
                if !decoded.isEmpty {
                    DiskSWRCache.shared.save(decoded, namespace: ns, key: "scada_central|\(cacheKey)")
                }
            }
            if centralError != nil { centralError = nil }
            if tab == 0 {
                checkThresholdAlarms(decoded)
            }
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && centralReqID == reqID && requestedGroup == group && requestedUnit == app.unit {
                if !suppressError {
                    centralError = error.localizedDescription
                }
            }
        }
    }

    private nonisolated static func makeReading(_ row: [String: Any], sectionName: String = "") -> Reading? {
        let id = Net.str(row, "id")
        guard !id.isEmpty else { return nil }
        let name = Net.str(row, "parmname").replacingOccurrences(of: "入水", with: "进水")
        guard FormOption.showsProcessItem(name) else { return nil }
        let location = sectionName.replacingOccurrences(of: "入水", with: "进水")
        let inflowTokens = ["进水", "原水", "进厂", "粗格栅", "细格栅", "调节池", "提升泵"]
        let outflowTokens = ["出水", "排口", "排放", "总排", "尾水", "外排"]
        let nameHasDir = inflowTokens.contains { name.contains($0) } || outflowTokens.contains { name.contains($0) }
        let locIn = inflowTokens.contains { location.contains($0) }
        let locOut = outflowTokens.contains { location.contains($0) }
        let label: String = {
            guard !nameHasDir && !name.isEmpty else { return name }
            if locIn && !locOut { return "进水" + name }
            if locOut && !locIn { return "出水" + name }
            return name
        }()
        let value = PlantReadingValue.clean(Net.str(row, "parmvalue"))
        let unitText = PlantReadingValue.normalizeUnit(PlantReadingValue.clean(Net.str(row, "unit")))
        let kind = Net.str(row, "signaltype")
        let signalType = (kind.isEmpty ? Net.str(row, "signalType") : kind).uppercased()
        let digital = signalType == "DI" || signalType == "DO"
        return Reading(id: id, name: label.isEmpty ? id : label,
                       value: digital || value.isEmpty ? value : PlantReadingValue.withUnit(value, unit: unitText),
                       unit: digital ? "" : unitText,
                       digital: digital)
    }

    private func load(page requestedPage: Int, quiet: Bool = false, silentError: Bool = false) async {
        let current = filter
        guard !current.unit.isEmpty, !current.section.isEmpty else {
            if current.section.isEmpty {
                requestNumber += 1
                points = []
                page = 0
                more = false
                loading = false
                error = nil
                lastFailedWasNextPage = false
            }
            return
        }
        guard requestedPage == 1 || !loading else { return }
        requestNumber += 1
        let request = requestNumber
        let ns = DiskSWRCache.currentNamespace()
        let page1CacheKey = "scada_all|\(current.unit)|\(current.section)|\(current.signal)"
        var hydratedFromCache = false
        if requestedPage == 1 && !quiet {
            if let hit = await DiskSWRCache.shared.load(AllPointsPageCache.self, namespace: ns, key: page1CacheKey, freshTTL: 30) {
                guard !Task.isCancelled, requestNumber == request, filter == current else { return }
                points = hit.value.points
                more = hit.value.more
                page = hit.value.points.isEmpty ? 0 : 1
                hydratedFromCache = !hit.value.points.isEmpty
            } else {
                guard !Task.isCancelled, requestNumber == request, filter == current else { return }
                points = []
                page = 0
                more = false
            }
        }
        let effectiveQuiet = quiet || hydratedFromCache
        if !effectiveQuiet {
            loading = true
            error = nil
            lastFailedWasNextPage = false
        } else if !silentError {
            error = nil
            lastFailedWasNextPage = false
        }
        defer { if requestNumber == request { loading = false } }
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_DataCenter/work/processSection/getMPointByProcessSection4APP.do",
                ["bizid": current.unit, "processSectionCode": current.section,
                 "page": String(requestedPage), "rows": "20", "sort": "ParmName", "signaltype": current.signal])
            try Task.checkCancellation()
            guard requestNumber == request, filter == current else { return }
            let sectionName = sections.first { $0.id == current.section }?.name ?? ""
            let parsed = try await Task.detached(priority: .userInitiated) { () throws -> (decoded: [Reading], rawCount: Int, total: Int) in
                let root = Net.dict(raw)
                let result = Net.dict(root["result"])
                let payload = result["list"] ?? result["rows"] ?? root["rows"] ?? root["result"] ?? raw
                guard let rows = Net.objectRows(payload) else {
                    throw APIError.message(Net.message(raw, fallback: "服务未返回测点列表"))
                }
                var seenIDs = Set<String>()
                let decoded = rows.compactMap { row -> Reading? in
                    guard let reading = Self.makeReading(row, sectionName: sectionName),
                          seenIDs.insert(reading.id).inserted else { return nil }
                    return reading
                }
                let total = max(Net.int(root, "total"), Net.int(result, "total"))
                return (decoded, rows.count, total)
            }.value
            try Task.checkCancellation()
            guard requestNumber == request, filter == current else { return }
            let decoded = parsed.decoded
            if effectiveQuiet && requestedPage == 1 && page > 1 {
                let updates = Dictionary(decoded.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                var merged = points.map { updates[$0.id] ?? $0 }
                let existingIDs = Set(merged.map(\.id))
                let freshOnes = decoded.filter { !existingIDs.contains($0.id) }
                if !freshOnes.isEmpty { merged.insert(contentsOf: freshOnes, at: 0) }
                if points != merged { points = merged }
                if error != nil { error = nil }
                if lastFailedWasNextPage { lastFailedWasNextPage = false }
                if tab == 1 { checkThresholdAlarms(decoded) }
                return
            }
            var nextPoints = requestedPage == 1 ? [] : points
            var ids = Set(nextPoints.map(\.id))
            for point in decoded where ids.insert(point.id).inserted {
                nextPoints.append(point)
            }
            let nextMore = parsed.rawCount > 0 && (parsed.total > 0 ? requestedPage * 20 < parsed.total : parsed.rawCount == 20)
            let changed = points != nextPoints || more != nextMore
            if points != nextPoints { points = nextPoints }
            page = requestedPage
            if more != nextMore { more = nextMore }
            if requestedPage == 1 && !nextPoints.isEmpty && (changed || !effectiveQuiet) {
                DiskSWRCache.shared.save(AllPointsPageCache(points: nextPoints, more: nextMore), namespace: ns, key: page1CacheKey)
            }
            if error != nil { error = nil }
            if lastFailedWasNextPage { lastFailedWasNextPage = false }
            if tab == 1 { checkThresholdAlarms(decoded) }
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && requestNumber == request && filter == current && (!silentError || points.isEmpty) {
                self.error = error.localizedDescription
                self.lastFailedWasNextPage = requestedPage > 1
            }
        }
    }

    private func loadSections(quiet: Bool = false, forceRefresh: Bool = false) async {
        let requestedUnit = app.unit
        guard !app.isAggregateUnit, !requestedUnit.isEmpty else { return }
        sectionReqID += 1
        let reqID = sectionReqID
        sectionError = nil

        // 0ms SWR hydration from shared ProcessSectionStore (memory/disk)
        var hydratedFresh = false
        if !forceRefresh, let cached = await ProcessSectionStore.shared.loadCached(unitId: requestedUnit), !cached.value.isEmpty {
            guard sectionReqID == reqID, app.unit == requestedUnit else { return }
            applySections(cached.value.map(\.optionByCode), for: requestedUnit)
            hydratedFresh = cached.isFresh
            sectionsAreFresh = cached.isFresh
            if hydratedFresh { return }
        } else if !quiet && sections.isEmpty {
            sectionsLoaded = false
            sectionsAreFresh = false
        }

        do {
            let items = try await ProcessSectionStore.shared.fetch(unitId: requestedUnit, forceRefresh: forceRefresh)
            try Task.checkCancellation()
            guard sectionReqID == reqID, app.unit == requestedUnit else { return }
            applySections(items.map(\.optionByCode), for: requestedUnit)
            sectionsAreFresh = true
            if sections.isEmpty { sectionError = "当前厂区暂无可用工艺段" }
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && sectionReqID == reqID && app.unit == requestedUnit {
                if sections.isEmpty {
                    sectionError = error.localizedDescription
                }
            }
        }
    }

    private func applySections(_ decoded: [FormOption], for requestedUnit: String) {
        let savedForUnit = MonitoringSelectionStore.savedSection(for: requestedUnit, userID: Net.shared.userid)
        let currentCodeMatchesUnit = (loadedSectionsUnit == requestedUnit) && !sectionCode.isEmpty
        let preferredCode = currentCodeMatchesUnit ? sectionCode : savedForUnit
        sections = Self.sortProcessSections(decoded)
        loadedSectionsUnit = requestedUnit
        if !preferredCode.isEmpty && sections.contains(where: { $0.id == preferredCode }) {
            if sectionCode != preferredCode {
                sectionCode = preferredCode
            }
        } else if !sections.isEmpty {
            if !savedForUnit.isEmpty && !sections.contains(where: { $0.id == savedForUnit }) {
                MonitoringSelectionStore.saveSection("", for: requestedUnit, userID: Net.shared.userid)
            }
            sectionCode = ""
            points = []
            page = 0
            more = false
        }
        sectionsLoaded = true
    }
}



struct MonitoringTabs: View {
    @Environment(\.colorScheme) private var colorScheme
    let titles: [String]
    @Binding var selection: Int
    var horizontalPadding: CGFloat = 12
    var verticalPadding: CGFloat = 6
    var accessibilityTitle: String = "切换视图"
    var backgroundColor: Color = C.bg

    var body: some View {
        // iOS 16–27: Native Apple UISegmentedControl (iOS 26/27 Liquid Glass draggable thumb);
        // iOS 15: Fixed-height classic Apple segmented control avoiding UISegmentedControl height collapse above GeometryReader.
        Group {
            if !AppDesignSystem.usesLegacyIOS15Fallbacks {
                Picker(accessibilityTitle, selection: $selection) {
                    ForEach(titles.indices, id: \.self) { index in
                        Text(titles[index]).tag(index)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(minHeight: 32)
                .fixedSize(horizontal: false, vertical: true)
            } else {
                HStack(spacing: 2) {
                    ForEach(titles.indices, id: \.self) { index in
                        let selected = (selection == index)
                        Button {
                            guard selection != index else { return }
                            selection = index
                        } label: {
                            Text(titles[index])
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
                .animation(.easeInOut(duration: 0.16), value: selection)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityLabel(accessibilityTitle)
        .onChange(of: selection) { _ in Haptics.selection() }
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, verticalPadding)
        .background(backgroundColor)
        .zIndex(10)
    }
}

private struct FixedMenuOrderModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content.menuOrder(.fixed)
        } else {
            content
        }
    }
}
