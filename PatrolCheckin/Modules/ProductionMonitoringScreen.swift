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
    @State private var visitedFuzzyControl = false
    @State private var fuzzyGroupID = ""
    @State private var fuzzyPoints: [Reading] = []
    @State private var fuzzyLoading = false
    @State private var fuzzyError: String?
    @State private var fuzzyReqID = 0
    @State private var inFlightFuzzyKey = ""
    @State private var lastLoadedFuzzyKey = ""
    @State private var loadedFuzzyGroupKey = ""
    @State private var fuzzyBundle: FuzzyBundle = .empty
    @State private var centralFuzzyBundle: FuzzyBundle = .empty
    @State private var fuzzyAuthState: FuzzyControlAuthState = .checking
    @State private var fuzzyAuthUnit = ""
    @State private var centralEquipment: [ScadaEquipmentStatusItem] = []
    @State private var centralEquipmentCache: [String: [ScadaEquipmentStatusItem]] = [:]
    @State private var livePlantEquipment: [ScadaEquipmentStatusItem] = []
    @State private var livePlantPoints: [Reading] = []
    @State private var showStoppedCentralEquipment = false
    @State private var livePlantLoadedKey = ""
    @State private var livePlantLoadedAt: Date = .distantPast
    @State private var centralActivePoints: [Reading] = []
    @State private var centralInactivePoints: [Reading] = []
    @State private var allActivePoints: [Reading] = []
    @State private var allInactivePoints: [Reading] = []

    private func setCentralPoints(_ next: [Reading]) {
        centralPoints = next
        let grouped = Self.sortAndPartitionReadings(next)
        centralActivePoints = grouped.active
        centralInactivePoints = grouped.inactive
    }

    private func setAllPoints(_ next: [Reading]) {
        points = next
        let grouped = Self.sortAndPartitionReadings(next)
        allActivePoints = grouped.active
        allInactivePoints = grouped.inactive
    }

    private var primaryScadaGroup: FormOption? {
        groups.first(where: { !Self.isFuzzyControlGroupName($0.name) })
    }

    nonisolated static func isFuzzyControlGroupName(_ name: String) -> Bool {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.contains("模糊")
    }

    private var fuzzyGroups: [FormOption] {
        groups.filter { Self.isFuzzyControlGroupName($0.name) }
    }

    private var resolvedFuzzyGroupID: String {
        if !fuzzyGroupID.isEmpty, fuzzyGroups.contains(where: { $0.id == fuzzyGroupID }) {
            return fuzzyGroupID
        }
        return fuzzyGroups.first?.id ?? ""
    }

    private var selectedFuzzyGroupTitle: String {
        guard !fuzzyGroups.isEmpty else { return "暂无模糊控制画面" }
        return fuzzyGroups.first(where: { $0.id == resolvedFuzzyGroupID })?.name ?? fuzzyGroups.first?.name ?? "模糊化控制"
    }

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
        let fuzzyGroup: String
        let points: PointFilter
    }

    private var liveKey: LiveKey {
        LiveKey(tab: tab, group: group, fuzzyGroup: resolvedFuzzyGroupID, points: filter)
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
                fuzzyGroupID = ""
                fuzzyPoints = []
                fuzzyBundle = .empty
                centralFuzzyBundle = .empty
                fuzzyAuthState = .checking
                fuzzyAuthUnit = ""
                centralEquipment = []
                livePlantEquipment = []
                livePlantPoints = []
                showStoppedCentralEquipment = false
                livePlantLoadedKey = ""
                livePlantLoadedAt = .distantPast
                fuzzyError = nil
                lastLoadedFuzzyKey = ""
                loadedFuzzyGroupKey = ""
            }
        }
    }

    fileprivate static var chartCurveSymbol: String {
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
            MonitoringTabs(titles: ["集控监视", "所有点", "模糊控制"], selection: $tab)
            let activeLimitAlerts: [SCADALimitAlarmBanner.AlertItem] = {
                if tab == 0 { return loadedGroupsUnit == app.unit ? limitAlerts(for: centralPoints) : [] }
                if tab == 2 { return loadedGroupsUnit == app.unit ? limitAlerts(for: fuzzyPoints) : [] }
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

                if tab == 2 || visitedFuzzyControl {
                    fuzzyControlMonitoring(alerts: tab == 2 ? activeLimitAlerts : [])
                        .opacity(tab == 2 ? 1 : 0)
                        .allowsHitTesting(tab == 2)
                        .accessibilityHidden(tab != 2)
                        .zIndex(tab == 2 ? 1 : 0)
                }
            }
            .clipped()
            .zIndex(0)
            .transaction { $0.animation = nil }
            .onChange(of: tab) { newTab in
                if newTab == 1 {
                    visitedAllPoints = true
                } else if newTab == 2 {
                    visitedFuzzyControl = true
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
                setAllPoints([])
                page = 0
                more = false
                groups = []
                fuzzyGroupID = ""
                fuzzyPoints = []
                fuzzyBundle = .empty
                centralFuzzyBundle = .empty
                fuzzyAuthState = .checking
                fuzzyAuthUnit = ""
                centralEquipment = []
                livePlantEquipment = []
                livePlantPoints = []
                showStoppedCentralEquipment = false
                livePlantLoadedKey = ""
                livePlantLoadedAt = .distantPast
                fuzzyError = nil
                lastLoadedFuzzyKey = ""
                loadedFuzzyGroupKey = ""
            }
            loadedGroupsUnit = ""

            // 并行读取集控分组、工艺段、记忆集控测点与记忆工艺段测点磁盘缓存，消除串行等待
            let needGroupDisk = (groupCache[unitKey] ?? []).isEmpty
                && DiskSWRCache.shared.peekMemory([FormOption].self, namespace: ns, key: "scada_groups_v2|\(unitKey)", freshTTL: 30 * 60) == nil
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
                ? DiskSWRCache.shared.load([FormOption].self, namespace: ns, key: "scada_groups_v2|\(unitKey)", freshTTL: 30 * 60)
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
                if let memHit = DiskSWRCache.shared.peekMemory([FormOption].self, namespace: ns, key: "scada_groups_v2|\(unitKey)", freshTTL: 30 * 60) {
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
                let nextGroupName = hydratedGroups.first(where: { $0.id == nextGroup })?.name ?? ""
                if Self.isFuzzyControlGroupName(nextGroupName), !nextGroup.isEmpty {
                    var hydratedFuzzy: FuzzyBundle?
                    if let mem = DiskSWRCache.shared.peekMemory(FuzzyBundle.self, namespace: ns, key: "scada_fuzzy_v2|\(cacheKey)", freshTTL: 30) {
                        hydratedFuzzy = mem.value
                    } else if let hit = await DiskSWRCache.shared.load(FuzzyBundle.self, namespace: ns, key: "scada_fuzzy_v2|\(cacheKey)", freshTTL: 30) {
                        guard app.unit == unitKey else { return }
                        hydratedFuzzy = hit.value
                    }
                    if let hydratedFuzzy, !hydratedFuzzy.isEmpty {
                        centralFuzzyBundle = hydratedFuzzy
                        setCentralPoints(hydratedFuzzy.points.map(\.reading))
                        loadedCentralGroupKey = cacheKey
                    } else {
                        centralFuzzyBundle = .empty
                        setCentralPoints([])
                        loadedCentralGroupKey = ""
                    }
                } else {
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
                    setCentralPoints(cachedCentral)
                    loadedCentralGroupKey = cachedCentral.isEmpty ? "" : cacheKey
                    var cachedEm = centralEquipmentCache[cacheKey] ?? []
                    if cachedEm.isEmpty, !nextGroup.isEmpty {
                        if let memEm = DiskSWRCache.shared.peekMemory([ScadaEquipmentStatusItem].self, namespace: ns, key: "scada_central_em|\(cacheKey)", freshTTL: 30) {
                            cachedEm = memEm.value
                            centralEquipmentCache[cacheKey] = cachedEm
                        } else if let hitEm = await DiskSWRCache.shared.load([ScadaEquipmentStatusItem].self, namespace: ns, key: "scada_central_em|\(cacheKey)", freshTTL: 30) {
                            guard app.unit == unitKey else { return }
                            cachedEm = hitEm.value
                            centralEquipmentCache[cacheKey] = cachedEm
                        }
                    }
                    centralEquipment = cachedEm
                    if nextGroup == primaryScadaGroup?.id {
                        livePlantEquipment = cachedEm
                        livePlantPoints = cachedCentral
                    }
                }
                loadedGroupsUnit = unitKey
            } else {
                groups = []
                group = rememberedGroup
                setCentralPoints([])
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
                        setAllPoints(ptHit.value.points)
                        more = ptHit.value.more
                        page = ptHit.value.points.isEmpty ? 0 : 1
                    } else if unitChanged {
                        setAllPoints([])
                        page = 0
                        more = false
                    }
                } else if unitChanged {
                    setAllPoints([])
                    sections = []
                    sectionsLoaded = false
                    sectionsAreFresh = false
                }
            }
            // 在集控监视页时后台低优先级预热工艺段与模糊控制数据，切换标签页 0ms 秒开
            if tab == 0 && (!sectionsLoaded || !sectionsAreFresh) {
                Task(priority: .utility) {
                    _ = try? await ProcessSectionStore.shared.fetch(unitId: unitKey)
                }
            }
            if tab == 0, !hydratedGroups.isEmpty {
                prewarmFuzzyBundleIfNeeded(unitId: unitKey, sourceGroups: hydratedGroups)
            }
            // 仅负责加载集控分组（工艺段由 allPointsMonitoring 的唯一 .task 负责，杜绝重复请求与自取消）
            if !groupsAreFresh {
                if tab == 0 && !rememberedGroup.isEmpty && centralPoints.isEmpty && !groups.isEmpty {
                    async let centralOptions: Void = loadGroups()
                    async let rememberedPoints: Void = loadGroupPoints(quiet: false)
                    _ = await (centralOptions, rememberedPoints)
                } else if tab == 0 || tab == 2 || groups.isEmpty {
                    await loadGroups()
                }
            }
        }
        .onChange(of: app.foregroundRefresh) { _ in
            guard isTabActive, !app.isAggregateUnit else { return }
            if (tab == 0 || tab == 2) && groups.isEmpty {
                Task { await loadGroups() }
            }
        }
        .task(id: "\(app.unit)|\(isTabActive)|\(tab == 2 || Self.isFuzzyControlGroupName(selectedGroupTitle))") {
            guard isTabActive, !app.isAggregateUnit, !app.unit.isEmpty else { return }
            let needAuth = (tab == 2 || Self.isFuzzyControlGroupName(selectedGroupTitle)) && fuzzyAuthUnit != app.unit
            if needAuth {
                let targetUnit = app.unit
                fuzzyAuthState = .checking
                let resolved = await FuzzyControlService.checkControlAuth(unitId: targetUnit)
                if app.unit == targetUnit {
                    fuzzyAuthState = resolved
                    fuzzyAuthUnit = targetUnit
                }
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
                } else if tab == 2 && !fuzzyLoading {
                    await loadFuzzyPoints(quiet: true, silentError: true)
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
                            groupedReadingsCards(active: allActivePoints, inactive: allInactivePoints, triggerLoadMore: true)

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
                    setAllPoints([])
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
                showStoppedCentralEquipment = false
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

            let centralHasContent = !centralPoints.isEmpty || !centralEquipment.isEmpty || (Self.isFuzzyControlGroupName(selectedGroupTitle) && !centralFuzzyBundle.isEmpty)
            ScrollViewReader { scrollProxy in
                PullRefreshScrollView(
                    centerShortContent: !centralHasContent && !centralLoading,
                    softEdges: .bottom,
                    refresh: {
                        let targetUnit = app.unit
                        let isFuzzy = Self.isFuzzyControlGroupName(selectedGroupTitle)
                        if groups.isEmpty {
                            await loadGroups()
                        } else if isFuzzy {
                            async let authRefresh: FuzzyControlAuthState = FuzzyControlService.checkControlAuth(unitId: targetUnit)
                            await loadGroupPoints(quiet: centralHasContent)
                            let resolvedAuth = await authRefresh
                            if app.unit == targetUnit {
                                fuzzyAuthState = resolvedAuth
                                fuzzyAuthUnit = targetUnit
                            }
                        } else {
                            await loadGroupPoints(quiet: centralHasContent)
                        }
                    }
                ) {
                    LazyVStack(spacing: 10) {
                        Color.clear.frame(height: 0).id("central-scroll-top")
                        if centralLoading && !centralHasContent {
                            HStack {
                                Spacer()
                                ProgressView("正在读取集控测点…")
                                    .font(.footnote)
                                Spacer()
                            }
                            .padding(.vertical, 24)
                        } else if let error = centralError, !centralHasContent {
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
                        } else if !centralLoading && !centralHasContent {
                            EmptyHint(
                                text: "暂无测点",
                                systemImage: "waveform.path.ecg"
                            )
                        } else {
                            if let error = centralError, centralHasContent {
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
                            if Self.isFuzzyControlGroupName(selectedGroupTitle) {
                                FuzzyControlDashboardView(
                                    bundle: centralFuzzyBundle,
                                    authState: fuzzyAuthState,
                                    unitId: app.unit,
                                    liveEquipment: livePlantEquipment,
                                    livePoints: livePlantPoints,
                                    onTapHistory: { id, name, unit, isControlOrDigital in
                                        app.pushRoot(.pointHistory(id: id, name: name, unit: unit, isControlOrDigital: isControlOrDigital))
                                    },
                                    onRefreshAfterWrite: {
                                        await loadGroupPoints(quiet: true, silentError: false)
                                    },
                                    onRecheckAuth: {
                                        let targetUnit = app.unit
                                        let resolved = await FuzzyControlService.checkControlAuth(unitId: targetUnit)
                                        if app.unit == targetUnit {
                                            fuzzyAuthState = resolved
                                            fuzzyAuthUnit = targetUnit
                                        }
                                    }
                                )
                            } else {
                                if !centralEquipment.isEmpty {
                                    centralEquipmentStatusCard(centralEquipment)
                                }
                                if !centralPoints.isEmpty {
                                    groupedReadingsCards(active: centralActivePoints, inactive: centralInactivePoints, triggerLoadMore: false)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                    .padding(.bottom, 16)
                }
                .onChange(of: app.unit) { _ in
                    scrollProxy.scrollTo("central-scroll-top", anchor: .top)
                }
                .onChange(of: group) { _ in
                    scrollProxy.scrollTo("central-scroll-top", anchor: .top)
                }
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

    // MARK: - 方案 A：独立「模糊控制」标签页（与方案 B 共用 FuzzyControlDashboardView 与集控 SWR 缓存）

    private func fuzzyControlMonitoring(alerts fuzzyAlerts: [SCADALimitAlarmBanner.AlertItem]) -> some View {
        let groupLabel = HStack(spacing: 6) {
            Text(selectedFuzzyGroupTitle)
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Image(systemName: "chevron.up.chevron.down")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .foregroundStyle(C.text)
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, minHeight: 44)
        .adaptiveInputControl(in: Capsule(), legacyCornerRadius: 10)
        .contentShape(Capsule())

        return VStack(spacing: 0) {
            if fuzzyGroups.count > 1 {
                VStack(spacing: 0) {
                    Menu {
                        ForEach(fuzzyGroups) { item in
                            Button {
                                let target = item.id
                                if resolvedFuzzyGroupID != target {
                                    Haptics.selection()
                                    fuzzyGroupID = target
                                }
                            } label: {
                                if resolvedFuzzyGroupID == item.id { Label(item.name, systemImage: "checkmark") }
                                else { Text(item.name) }
                            }
                        }
                    } label: {
                        groupLabel
                    }
                    .accessibilityLabel("模糊控制画面")
                    .accessibilityValue(selectedFuzzyGroupTitle)
                    .padding(.horizontal, 12)
                    .padding(.top, 2)
                    .padding(.bottom, 8)
                    Divider()
                        .opacity(0.45)
                }
                .background(C.bg)
                .zIndex(10)
            }

            if !fuzzyAlerts.isEmpty {
                SCADALimitAlarmBanner(alerts: fuzzyAlerts) { alert in
                    let matchedUnit = fuzzyPoints.first(where: { $0.id == alert.pointID })?.unit ?? ""
                    app.pushRoot(.pointHistory(id: alert.pointID, name: alert.name, unit: matchedUnit))
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 8)
            }

            let isWaitingInitialFuzzy = fuzzyBundle.isEmpty && fuzzyError == nil && centralError == nil && (
                fuzzyLoading
                || loadedGroupsUnit != app.unit
                || (centralLoading && groups.isEmpty)
                || (!resolvedFuzzyGroupID.isEmpty && loadedFuzzyGroupKey != "\(app.unit)|\(resolvedFuzzyGroupID)")
            )
            ScrollViewReader { scrollProxy in
                PullRefreshScrollView(
                    centerShortContent: fuzzyBundle.isEmpty && !isWaitingInitialFuzzy && fuzzyError != nil,
                    softEdges: .bottom,
                    refresh: {
                        let targetUnit = app.unit
                        if fuzzyGroups.isEmpty {
                            await loadGroups()
                        }
                        async let authRefresh: FuzzyControlAuthState = FuzzyControlService.checkControlAuth(unitId: targetUnit)
                        if !resolvedFuzzyGroupID.isEmpty {
                            await loadFuzzyPoints(quiet: !fuzzyPoints.isEmpty)
                        }
                        let resolvedAuth = await authRefresh
                        if app.unit == targetUnit {
                            fuzzyAuthState = resolvedAuth
                            fuzzyAuthUnit = targetUnit
                        }
                    }
                ) {
                    LazyVStack(spacing: 12) {
                        Color.clear.frame(height: 0).id("fuzzy-scroll-top")
                        if isWaitingInitialFuzzy {
                            HStack {
                                Spacer()
                                ProgressView("正在读取模糊化控制参数…")
                                    .font(.footnote)
                                Spacer()
                            }
                            .padding(.vertical, 28)
                        } else if fuzzyGroups.isEmpty {
                            if let error = centralError {
                                EmptyHint(
                                    text: error,
                                    isError: true,
                                    actionTitle: "重试",
                                    action: { Task { await loadGroups() } }
                                )
                            } else {
                                EmptyHint(
                                    text: "当前厂区暂未配置「模糊化控制」画面",
                                    systemImage: "slider.horizontal.3",
                                    actionTitle: "刷新",
                                    action: { Task { await loadGroups() } }
                                )
                            }
                        } else if let error = fuzzyError, fuzzyPoints.isEmpty {
                            EmptyHint(
                                text: error,
                                isError: true,
                                actionTitle: "重试",
                                action: { Task { await loadFuzzyPoints() } }
                            )
                        } else if !fuzzyLoading && fuzzyBundle.isEmpty && fuzzyPoints.isEmpty {
                            EmptyHint(
                                text: "暂无模糊化控制测点",
                                systemImage: "slider.horizontal.3",
                                actionTitle: "刷新",
                                action: { Task { await loadFuzzyPoints() } }
                            )
                        } else {
                            if let error = fuzzyError, (!fuzzyBundle.isEmpty || !fuzzyPoints.isEmpty) {
                                HStack(spacing: 8) {
                                    Text(error)
                                        .font(.footnote)
                                        .foregroundColor(C.dangerRed)
                                        .lineLimit(2)
                                    Spacer(minLength: 4)
                                    Button("重试") {
                                        Task { await loadFuzzyPoints(quiet: true) }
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
                            FuzzyControlDashboardView(
                                bundle: fuzzyBundle,
                                authState: fuzzyAuthState,
                                unitId: app.unit,
                                liveEquipment: livePlantEquipment,
                                livePoints: livePlantPoints,
                                onTapHistory: { id, name, unit, isControlOrDigital in
                                    app.pushRoot(.pointHistory(id: id, name: name, unit: unit, isControlOrDigital: isControlOrDigital))
                                },
                                onRefreshAfterWrite: {
                                    await loadFuzzyPoints(quiet: true, silentError: false)
                                },
                                onRecheckAuth: {
                                    let targetUnit = app.unit
                                    let resolved = await FuzzyControlService.checkControlAuth(unitId: targetUnit)
                                    if app.unit == targetUnit {
                                        fuzzyAuthState = resolved
                                        fuzzyAuthUnit = targetUnit
                                    }
                                }
                            )
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                    .padding(.bottom, 16)
                }
                .onChange(of: app.unit) { _ in
                    scrollProxy.scrollTo("fuzzy-scroll-top", anchor: .top)
                }
                .onChange(of: resolvedFuzzyGroupID) { _ in
                    scrollProxy.scrollTo("fuzzy-scroll-top", anchor: .top)
                }
            }
            .clipped()
            .background(C.bg)
        }
        .task(id: [app.unit, resolvedFuzzyGroupID, loadedGroupsUnit, String(app.foregroundRefresh), String(tab == 2 && isTabActive)]) {
            guard tab == 2, isTabActive, !app.isAggregateUnit else { return }
            if loadedGroupsUnit != app.unit && groups.isEmpty && !centralLoading {
                await loadGroups()
                return
            }
            let targetPID = resolvedFuzzyGroupID
            guard loadedGroupsUnit == app.unit, !targetPID.isEmpty else { return }
            let key = "\(app.unit)|\(targetPID)|\(app.foregroundRefresh)"
            if lastLoadedFuzzyKey == key && fuzzyError == nil { return }
            await loadFuzzyPoints(quiet: !fuzzyPoints.isEmpty && loadedFuzzyGroupKey == "\(app.unit)|\(targetPID)")
            if !Task.isCancelled && fuzzyError == nil && loadedFuzzyGroupKey == "\(app.unit)|\(targetPID)" {
                lastLoadedFuzzyKey = key
            }
        }
    }

    private func loadFuzzyPoints(quiet: Bool = false, silentError: Bool = false) async {
        let requestedUnit = app.unit
        let requestedGroup = resolvedFuzzyGroupID
        guard !app.isAggregateUnit, !requestedUnit.isEmpty, !requestedGroup.isEmpty else {
            fuzzyPoints = []
            fuzzyBundle = .empty
            loadedFuzzyGroupKey = ""
            fuzzyLoading = false
            return
        }
        let cacheKey = "\(requestedUnit)|\(requestedGroup)"
        if inFlightFuzzyKey == cacheKey { return }
        inFlightFuzzyKey = cacheKey
        fuzzyReqID += 1
        let reqID = fuzzyReqID
        defer {
            if fuzzyReqID == reqID { fuzzyLoading = false }
            if inFlightFuzzyKey == cacheKey { inFlightFuzzyKey = "" }
        }
        let ns = DiskSWRCache.currentNamespace()
        let switchingGroup = loadedFuzzyGroupKey != cacheKey
        if switchingGroup {
            if let memHit = DiskSWRCache.shared.peekMemory(FuzzyBundle.self, namespace: ns, key: "scada_fuzzy_v2|\(cacheKey)", freshTTL: 30) {
                fuzzyBundle = memHit.value
                fuzzyPoints = memHit.value.points.map(\.reading)
                loadedFuzzyGroupKey = memHit.value.isEmpty ? "" : cacheKey
                fuzzyError = nil
            } else if let diskHit = await DiskSWRCache.shared.load(FuzzyBundle.self, namespace: ns, key: "scada_fuzzy_v2|\(cacheKey)", freshTTL: 30) {
                guard fuzzyReqID == reqID, resolvedFuzzyGroupID == requestedGroup, requestedUnit == app.unit else { return }
                fuzzyBundle = diskHit.value
                fuzzyPoints = diskHit.value.points.map(\.reading)
                loadedFuzzyGroupKey = diskHit.value.isEmpty ? "" : cacheKey
                fuzzyError = nil
            } else {
                fuzzyBundle = .empty
                fuzzyPoints = []
                loadedFuzzyGroupKey = ""
                fuzzyError = nil
            }
        }
        let showSpinner = !quiet && fuzzyBundle.isEmpty
        let suppressError = silentError && !fuzzyBundle.isEmpty
        if showSpinner { fuzzyLoading = true }
        if !silentError { fuzzyError = nil }
        do {
            let groupName = fuzzyGroups.first { $0.id == requestedGroup }?.name ?? ""
            let freshBundle = try await FuzzyControlService.fetchBundle(
                unitId: requestedUnit,
                pid: requestedGroup,
                groupName: groupName
            )
            try Task.checkCancellation()
            guard fuzzyReqID == reqID, resolvedFuzzyGroupID == requestedGroup, requestedUnit == app.unit else { return }
            let changed = fuzzyBundle != freshBundle
            if changed {
                fuzzyBundle = freshBundle
                fuzzyPoints = freshBundle.points.map(\.reading)
            }
            loadedFuzzyGroupKey = cacheKey
            lastLoadedFuzzyKey = "\(requestedUnit)|\(requestedGroup)|\(app.foregroundRefresh)"
            fuzzyLoading = false
            if changed && !freshBundle.isEmpty {
                DiskSWRCache.shared.save(freshBundle, namespace: ns, key: "scada_fuzzy_v2|\(cacheKey)")
            }
            if fuzzyError != nil { fuzzyError = nil }
            if tab == 2 {
                checkThresholdAlarms(fuzzyPoints)
            }
            if let primary = primaryScadaGroup {
                refreshPrimaryPlantLiveStatusInBackground(unitId: requestedUnit, primaryGroup: primary, force: !quiet)
            }
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && fuzzyReqID == reqID && resolvedFuzzyGroupID == requestedGroup && requestedUnit == app.unit {
                if !suppressError {
                    fuzzyError = error.localizedDescription
                }
            }
        }
    }

    private func prewarmFuzzyBundleIfNeeded(unitId: String, sourceGroups: [FormOption]) {
        guard let firstFuzzy = sourceGroups.first(where: { Self.isFuzzyControlGroupName($0.name) }) else { return }
        let ns = DiskSWRCache.currentNamespace()
        let key = "scada_fuzzy_v2|\(unitId)|\(firstFuzzy.id)"
        if DiskSWRCache.shared.peekMemory(FuzzyBundle.self, namespace: ns, key: key, freshTTL: 30) != nil {
            return
        }
        let pid = firstFuzzy.id
        let name = firstFuzzy.name
        Task(priority: .utility) {
            if let fresh = try? await FuzzyControlService.fetchBundle(unitId: unitId, pid: pid, groupName: name, background: true),
               !fresh.isEmpty,
               DiskSWRCache.currentNamespace() == ns {
                DiskSWRCache.shared.save(fresh, namespace: ns, key: key)
            }
        }
    }

    private func refreshPrimaryPlantLiveStatusInBackground(unitId: String, primaryGroup: FormOption, force: Bool = false) {
        let pKey = "\(unitId)|\(primaryGroup.id)"
        let ns = DiskSWRCache.currentNamespace()
        if livePlantEquipment.isEmpty {
            if let cached = centralEquipmentCache[pKey], !cached.isEmpty {
                livePlantEquipment = cached
            } else if let memEm = DiskSWRCache.shared.peekMemory([ScadaEquipmentStatusItem].self, namespace: ns, key: "scada_central_em|\(pKey)", freshTTL: 30) {
                livePlantEquipment = memEm.value
                centralEquipmentCache[pKey] = memEm.value
            }
        }
        if livePlantPoints.isEmpty {
            if let cachedPts = centralCache[pKey], !cachedPts.isEmpty {
                livePlantPoints = cachedPts
            } else if let memPts = DiskSWRCache.shared.peekMemory([Reading].self, namespace: ns, key: "scada_central|\(pKey)", freshTTL: 30) {
                livePlantPoints = memPts.value
                centralCache[pKey] = memPts.value
            }
        }
        if !force && livePlantLoadedKey == pKey && Date().timeIntervalSince(livePlantLoadedAt) < 25 && !livePlantEquipment.isEmpty {
            return
        }
        let pid = primaryGroup.id
        let pName = primaryGroup.name
        Task(priority: .utility) {
            async let primaryEmTask: Any? = try? await Net.shared.query(
                "SIPAIIS_DataCenter/work/scadaPic/getEMList.do",
                ["pid": pid],
                background: true
            )
            async let primaryMpTask: Any? = try? await Net.shared.query(
                "SIPAIIS_DataCenter/work/scadaPic/getMPointList.do",
                ["companyId": unitId, "pid": pid],
                background: true
            )
            let (primaryEmRaw, primaryMpRaw) = await (primaryEmTask, primaryMpTask)
            guard !Task.isCancelled else { return }
            var parsedEm: [ScadaEquipmentStatusItem] = []
            if let primaryEmRaw {
                parsedEm = await Task.detached(priority: .utility) {
                    ScadaEquipmentStatusItem.parseRows(primaryEmRaw)
                }.value
            }
            var parsedMp: [Reading] = []
            if let primaryMpRaw {
                parsedMp = await Task.detached(priority: .utility) { () -> [Reading] in
                    guard let rows = Net.objectRows(primaryMpRaw) else { return [] }
                    var seen = Set<String>()
                    return rows.compactMap { item -> Reading? in
                        guard let reading = Self.makeReading(Net.dict(item["mPoint"]), sectionName: pName),
                              seen.insert(reading.id).inserted else { return nil }
                        return reading
                    }
                }.value
            }
            guard !Task.isCancelled, app.unit == unitId else { return }
            if !parsedEm.isEmpty {
                livePlantEquipment = parsedEm
                centralEquipmentCache[pKey] = parsedEm
                DiskSWRCache.shared.save(parsedEm, namespace: ns, key: "scada_central_em|\(pKey)")
            }
            if !parsedMp.isEmpty {
                livePlantPoints = parsedMp
                centralCache[pKey] = parsedMp
                DiskSWRCache.shared.save(parsedMp, namespace: ns, key: "scada_central|\(pKey)")
            }
            if !parsedEm.isEmpty || !parsedMp.isEmpty {
                livePlantLoadedKey = pKey
                livePlantLoadedAt = Date()
            }
        }
    }

    nonisolated static func containsASCIIWord(_ text: String, _ word: String) -> Bool {
        let lowerText = text.lowercased()
        let lowerWord = word.lowercased()
        var searchStart = lowerText.startIndex
        while let range = lowerText.range(of: lowerWord, range: searchStart..<lowerText.endIndex) {
            let leftOK: Bool = {
                guard range.lowerBound > lowerText.startIndex else { return true }
                let ch = lowerText[lowerText.index(before: range.lowerBound)]
                return !(ch.isASCII && (ch.isLetter || ch.isNumber))
            }()
            let rightOK: Bool = {
                guard range.upperBound < lowerText.endIndex else { return true }
                let ch = lowerText[range.upperBound]
                return !(ch.isASCII && (ch.isLetter || ch.isNumber))
            }()
            if leftOK && rightOK { return true }
            searchStart = range.upperBound
        }
        return false
    }

    /// 将测点按「实时有效数据」与「待机 / 无数据」智能分组与优先级排序：
    /// 有效非零水质/液位/流量/工艺参数及运行/告警状态排在前面（出水核心水质 0 值仍保留）；停止/正常待机及无数据项沉底。
    nonisolated static func sortAndPartitionReadings(_ items: [Reading]) -> (active: [Reading], inactive: [Reading]) {
        func isZeroOrEmptyAnalog(_ r: Reading) -> Bool {
            guard !r.digital else { return false }
            let trimmed = r.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != "—", trimmed != "-", trimmed != "--" else { return true }
            guard let num = SCADALimitStore.parseNumericValue(trimmed), num.isFinite else { return true }
            return abs(num) <= 1e-9
        }

        func isWaterQualityName(_ n: String) -> Bool {
            containsASCIIWord(n, "cod") || n.contains("氨氮") || containsASCIIWord(n, "nh3")
                || n.contains("总氮") || containsASCIIWord(n, "tn")
                || n.contains("总磷") || containsASCIIWord(n, "tp")
                || containsASCIIWord(n, "ph") || containsASCIIWord(n, "ss") || n.contains("浊度")
        }

        func activeCategoryRank(_ r: Reading) -> Int {
            let n = r.name.replacingOccurrences(of: " ", with: "").lowercased()
            if !r.digital {
                let isQuality = isWaterQualityName(n)
                if isQuality && (n.contains("出水") || n.contains("总排")) { return 0 }
                if isQuality && (n.contains("进水") || n.contains("入水")) { return 1 }
                if n.contains("流量") || n.contains("水量") || n.contains("液位") { return 2 }
                if containsASCIIWord(n, "do") || n.contains("溶氧") || containsASCIIWord(n, "mlss") || n.contains("污泥浓度")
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
                let n = r.name.replacingOccurrences(of: " ", with: "").lowercased()
                let isOutflowQuality = isWaterQualityName(n) && (n.contains("出水") || n.contains("总排"))
                let trimmed = r.value.trimmingCharacters(in: .whitespacesAndNewlines)
                if isOutflowQuality && !trimmed.isEmpty && trimmed != "—" && trimmed != "-" && trimmed != "--" {
                    return true
                }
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
        // 在线水质仪表排在出水池（尾水/出水/巴氏）之后、脱水污泥之前；匹配仍置于进水/出水前避免被池体关键词抢走
        if n.contains("出水") && n.contains("仪表") { return 14 }
        if (n.contains("进水") || n.contains("入水")) && n.contains("仪表") { return 15 }
        if n.contains("仪表") || n.contains("在线监测") { return 16 }
        if (n.contains("进水") || n.contains("粗格栅") || n.contains("细格栅") || n.contains("格栅")) && !n.contains("尾水") { return 1 }
        if n.contains("提升泵") && !n.contains("中间") && !n.contains("尾水") && !n.contains("回流") { return 2 }
        if n.contains("沉砂") || n.contains("调节池") || n.contains("水解") { return 3 }
        if n.contains("生化") || n.contains("厌氧") || n.contains("缺氧") || n.contains("好氧") || n.contains("氧化沟") || n.contains("生物池") || n.contains("mbr") || n.contains("aao") { return 4 }
        if n.contains("二沉") || n.contains("终沉") || n.contains("沉淀池") { return 5 }
        if n.contains("风机") || n.contains("鼓风") { return 6 }
        if n.contains("回流") || n.contains("污泥泵") { return 7 }
        if n.contains("中间提升") { return 8 }
        if n.contains("深度处理") || n.contains("纤维转盘") || n.contains("转盘") || n.contains("滤池") || n.contains("高效沉淀") || n.contains("加药") { return 9 }
        if n.contains("消毒") || n.contains("紫外") { return 10 }
        if n.contains("尾水") || n.contains("出水") || n.contains("巴氏") { return 11 }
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
    private func centralEquipmentStatusCard(_ items: [ScadaEquipmentStatusItem]) -> some View {
        let columns: [GridItem] = (dynamicTypeSize.isAccessibilitySize || dynamicTypeSize >= .xxLarge)
            ? [GridItem(.flexible(), spacing: 8)]
            : [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
        let activeItems = items.filter { $0.isFault || $0.isRunning == true }
        let stoppedItems = items.filter { !$0.isFault && $0.isRunning != true }
        let runCount = items.filter { $0.isRunning == true && !$0.isFault }.count
        let faultCount = items.filter(\.isFault).count
        let freqByEquipID: [String: String] = Dictionary(
            LiveBlowerStatus.match(equipment: items, points: centralPoints).compactMap { blower in
                guard let freq = blower.frequencyText else { return nil }
                return (blower.id, freq)
            },
            uniquingKeysWith: { first, _ in first }
        )

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "gearshape.2.fill")
                    .font(.caption.weight(.bold))
                    .foregroundColor(C.barAccent)
                    .frame(width: 24, height: 24)
                    .background(C.barAccent.opacity(colorScheme == .dark ? 0.22 : 0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                Text("现场设备实时状态")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(C.text)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if faultCount > 0 {
                    Text("故障 \(faultCount)")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundColor(C.warnOrange)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(C.warnOrange.opacity(colorScheme == .dark ? 0.22 : 0.12), in: Capsule())
                }
                Text("运行 \(runCount)/\(items.count)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundColor(runCount > 0 ? C.okGreen : C.sub)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background((runCount > 0 ? C.okGreen : C.sub).opacity(colorScheme == .dark ? 0.22 : 0.11), in: Capsule())
            }

            if !activeItems.isEmpty {
                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(activeItems) { item in
                        centralEquipmentTile(item, frequencyText: freqByEquipID[item.id])
                    }
                }
            }

            if !stoppedItems.isEmpty {
                Button {
                    Haptics.selection()
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showStoppedCentralEquipment.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(Color(uiColor: .systemGray3))
                            .frame(width: 6, height: 6)
                        Text(activeItems.isEmpty
                             ? "全部 \(stoppedItems.count) 台设备当前已停止"
                             : "已停止 / 待机设备（\(stoppedItems.count) 台）")
                            .font(.caption.weight(.medium))
                            .foregroundColor(C.sub)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text(showStoppedCentralEquipment ? "收起" : "展开")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(C.barAccent)
                        Image(systemName: showStoppedCentralEquipment ? "chevron.up" : "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(C.barAccent)
                    }
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, minHeight: 36)
                    .background(C.cardBg, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(C.cardHairline, lineWidth: 0.6)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if showStoppedCentralEquipment {
                    LazyVGrid(columns: columns, spacing: 8) {
                        ForEach(stoppedItems) { item in
                            centralEquipmentTile(item, frequencyText: freqByEquipID[item.id])
                        }
                    }
                }
            }
        }
        .padding(12)
        .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
    }

    private func centralEquipmentTile(_ item: ScadaEquipmentStatusItem, frequencyText: String? = nil) -> some View {
        let statusColor: Color = item.isFault
            ? C.warnOrange
            : (item.isRunning == true ? C.okGreen : (item.isRunning == false ? C.dangerRed : C.sub))
        let fill: Color = item.isFault
            ? C.warnOrange.opacity(colorScheme == .dark ? 0.10 : 0.06)
            : (item.isRunning == true ? C.okGreen.opacity(colorScheme == .dark ? 0.08 : 0.045) : C.cardBg)
        let border: Color = item.isFault
            ? C.warnOrange.opacity(0.45)
            : (item.isRunning == true ? C.okGreen.opacity(0.45) : (colorScheme == .dark ? C.cardHairline : C.controlBorder.opacity(0.65)))
        let canOpenHistory = !item.historyPointID.isEmpty
        let modeParts = [item.remoteModeLabel, item.autoModeLabel].compactMap { $0 }
        let combinedMode = modeParts.isEmpty ? nil : modeParts.joined(separator: "·")
        let modeColor: Color = item.autoModeLabel != nil ? C.barAccent : C.sub
        let modeBg: Color = item.autoModeLabel != nil
            ? C.barAccent.opacity(colorScheme == .dark ? 0.22 : 0.10)
            : C.trackBg

        return Button {
            guard canOpenHistory else { return }
            Haptics.selection()
            app.pushRoot(.pointHistory(id: item.historyPointID, name: item.historyPointName, unit: "", isControlOrDigital: true))
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .center, spacing: 6) {
                    ScadaStatusLedDot(isOn: item.isRunning, isFault: item.isFault, size: 11)
                    Text(item.name)
                        .font(.caption.weight(.medium))
                        .foregroundColor(C.text)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Spacer(minLength: 0)
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(item.statusText)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(statusColor)
                        .lineLimit(1)
                    if let freq = frequencyText {
                        Text(freq)
                            .font(.system(size: 11.5, weight: .bold).monospacedDigit())
                            .foregroundColor(C.barAccent)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    } else if let combinedMode {
                        Text(combinedMode)
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundColor(modeColor)
                            .padding(.horizontal, 4.5)
                            .padding(.vertical, 1.5)
                            .background(modeBg, in: Capsule())
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if canOpenHistory {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 54, maxHeight: .infinity, alignment: .topLeading)
            .background(fill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(border, lineWidth: (item.isRunning == true || item.isFault) ? 1.0 : 0.65)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.98))
        .disabled(!canOpenHistory)
    }

    @ViewBuilder
    private func groupedReadingsCards(active: [Reading], inactive: [Reading], triggerLoadMore: Bool) -> some View {
        let showHeaders = !active.isEmpty && !inactive.isEmpty
        let lastID = (inactive.last ?? active.last)?.id

        if !active.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                if showHeaders {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(C.okGreen)
                            .frame(width: 6.5, height: 6.5)
                        Text("实时数据")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(C.bodyText)
                        Text("\(active.count) 项")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(C.sub)
                        Spacer()
                    }
                    .padding(.horizontal, 4)
                }
                LazyVStack(spacing: 0) {
                    ForEach(Array(active.enumerated()), id: \.element.id) { idx, pt in
                        readingLink(pt, dimmed: false)
                            .onAppear {
                                if triggerLoadMore && more && !loading && error == nil && pt.id == lastID {
                                    Task { await load(page: page + 1) }
                                }
                            }
                        if idx + 1 < active.count {
                            Divider().padding(.leading, 52)
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
            }
        }

        if !inactive.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                if showHeaders {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(C.sub.opacity(0.65))
                            .frame(width: 6.5, height: 6.5)
                        Text("待机 / 无数据")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(C.sub)
                        Text("\(inactive.count) 项")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(C.sub.opacity(0.85))
                        Spacer()
                    }
                    .padding(.horizontal, 4)
                    .padding(.top, 4)
                }
                LazyVStack(spacing: 0) {
                    ForEach(Array(inactive.enumerated()), id: \.element.id) { idx, pt in
                        readingLink(pt, dimmed: !pt.digital)
                            .onAppear {
                                if triggerLoadMore && more && !loading && error == nil && pt.id == lastID {
                                    Task { await load(page: page + 1) }
                                }
                            }
                        if idx + 1 < inactive.count {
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
            app.pushRoot(.pointHistory(id: point.id, name: point.name, unit: point.unit, isControlOrDigital: point.digital))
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
                app.pushRoot(.pointHistory(id: point.id, name: point.name, unit: point.unit, isControlOrDigital: point.digital))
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
            let parseGroupRows: @Sendable (Any) throws -> [FormOption] = { raw in
                guard let rows = Net.objectRows(raw) else {
                    throw APIError.message(Net.message(raw, fallback: "监视范围加载失败"))
                }
                var seenIDs = Set<String>()
                return rows.compactMap { item in
                    let id = Net.str(item, "id")
                    let name = Net.str(item, "text")
                    guard !id.isEmpty, !name.isEmpty, FormOption.showsProcessItem(name), seenIDs.insert(id).inserted else { return nil }
                    return FormOption(id: id, name: name)
                }
            }
            // 不传 type（与网页版组团集控一致），同时拉取全厂总览(type=1)与泵站/模糊化控制等子画面(type=2)
            let response = try await Net.shared.query(
                "SIPAIIS_DataCenter/work/scadaPic/getlist4Combo.do",
                ["companyId": requestedUnit])
            try Task.checkCancellation()
            guard groupReqID == reqID, requestedUnit == app.unit else { return }
            var decodedGroups = try await Task.detached(priority: .userInitiated) { () throws -> [FormOption] in
                try parseGroupRows(response)
            }.value
            // 兜底：若个别站点不传 type 返回空，则并行补查 type=1 与 type=2 合并去重
            if decodedGroups.isEmpty {
                async let r1 = Net.shared.query("SIPAIIS_DataCenter/work/scadaPic/getlist4Combo.do", ["companyId": requestedUnit, "type": "1"])
                async let r2 = Net.shared.query("SIPAIIS_DataCenter/work/scadaPic/getlist4Combo.do", ["companyId": requestedUnit, "type": "2"])
                let (raw1, raw2) = (try? await r1, try? await r2)
                try Task.checkCancellation()
                guard groupReqID == reqID, requestedUnit == app.unit else { return }
                let g1 = (raw1.flatMap { try? parseGroupRows($0) }) ?? []
                let g2 = (raw2.flatMap { try? parseGroupRows($0) }) ?? []
                var seen = Set<String>()
                decodedGroups = (g1 + g2).filter { seen.insert($0.id).inserted }
            }
            try Task.checkCancellation()
            guard groupReqID == reqID, requestedUnit == app.unit else { return }
            groups = decodedGroups
            groupCache[requestedUnit] = decodedGroups
            if !decodedGroups.isEmpty {
                DiskSWRCache.shared.save(decodedGroups, namespace: DiskSWRCache.currentNamespace(), key: "scada_groups_v2|\(requestedUnit)")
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
            if tab == 0, !decodedGroups.isEmpty {
                prewarmFuzzyBundleIfNeeded(unitId: requestedUnit, sourceGroups: decodedGroups)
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
            setCentralPoints([])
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
        let pendingGroupName = groups.first { $0.id == requestedGroup }?.name ?? ""
        if switchingGroup {
            if Self.isFuzzyControlGroupName(pendingGroupName) {
                if let memHit = DiskSWRCache.shared.peekMemory(FuzzyBundle.self, namespace: ns, key: "scada_fuzzy_v2|\(cacheKey)", freshTTL: 30) {
                    centralFuzzyBundle = memHit.value
                    setCentralPoints(memHit.value.points.map(\.reading))
                    loadedCentralGroupKey = memHit.value.isEmpty ? "" : cacheKey
                } else if let diskHit = await DiskSWRCache.shared.load(FuzzyBundle.self, namespace: ns, key: "scada_fuzzy_v2|\(cacheKey)", freshTTL: 30) {
                    guard centralReqID == reqID, requestedGroup == group, requestedUnit == app.unit else { return }
                    centralFuzzyBundle = diskHit.value
                    setCentralPoints(diskHit.value.points.map(\.reading))
                    loadedCentralGroupKey = diskHit.value.isEmpty ? "" : cacheKey
                } else {
                    centralFuzzyBundle = .empty
                    setCentralPoints([])
                    loadedCentralGroupKey = ""
                }
                centralEquipment = []
                guard !Task.isCancelled, centralReqID == reqID, requestedGroup == group, requestedUnit == app.unit else { return }
                centralError = nil
            } else {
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
                var cachedEm = centralEquipmentCache[cacheKey] ?? []
                if cachedEm.isEmpty,
                   let memEm = DiskSWRCache.shared.peekMemory([ScadaEquipmentStatusItem].self, namespace: ns, key: "scada_central_em|\(cacheKey)", freshTTL: 30) {
                    cachedEm = memEm.value
                    centralEquipmentCache[cacheKey] = cachedEm
                } else if cachedEm.isEmpty,
                   let diskEm = await DiskSWRCache.shared.load([ScadaEquipmentStatusItem].self, namespace: ns, key: "scada_central_em|\(cacheKey)", freshTTL: 30) {
                    guard centralReqID == reqID, requestedGroup == group, requestedUnit == app.unit else { return }
                    cachedEm = diskEm.value
                    centralEquipmentCache[cacheKey] = cachedEm
                }
                guard !Task.isCancelled, centralReqID == reqID, requestedGroup == group, requestedUnit == app.unit else { return }
                setCentralPoints(cached)
                centralEquipment = cachedEm
                if requestedGroup == primaryScadaGroup?.id {
                    livePlantEquipment = cachedEm
                    livePlantPoints = cached
                }
                loadedCentralGroupKey = (cached.isEmpty && cachedEm.isEmpty) ? "" : cacheKey
                centralError = nil
            }
        }
        let showSpinner = !quiet && centralPoints.isEmpty && centralEquipment.isEmpty
        let suppressError = silentError && (!centralPoints.isEmpty || !centralEquipment.isEmpty)
        if showSpinner { centralLoading = true }
        if !silentError { centralError = nil }
        do {
            let groupName = groups.first { $0.id == requestedGroup }?.name ?? ""
            let primaryGroup = primaryScadaGroup
            let decoded: [Reading]
            var decodedEquipment: [ScadaEquipmentStatusItem] = []
            if Self.isFuzzyControlGroupName(groupName) {
                let freshBundle = try await FuzzyControlService.fetchBundle(
                    unitId: requestedUnit,
                    pid: requestedGroup,
                    groupName: groupName
                )
                try Task.checkCancellation()
                guard centralReqID == reqID, requestedGroup == group, requestedUnit == app.unit else { return }
                if centralFuzzyBundle != freshBundle {
                    centralFuzzyBundle = freshBundle
                }
                if !freshBundle.isEmpty {
                    DiskSWRCache.shared.save(freshBundle, namespace: ns, key: "scada_fuzzy_v2|\(cacheKey)")
                }
                if let primary = primaryGroup {
                    refreshPrimaryPlantLiveStatusInBackground(unitId: requestedUnit, primaryGroup: primary, force: !quiet)
                }
                decoded = freshBundle.points.map(\.reading)
            } else {
                async let mpReq = Net.shared.query(
                    "SIPAIIS_DataCenter/work/scadaPic/getMPointList.do",
                    ["companyId": requestedUnit, "pid": requestedGroup])
                async let emReq: Any? = try? await Net.shared.query(
                    "SIPAIIS_DataCenter/work/scadaPic/getEMList.do",
                    ["pid": requestedGroup])
                let response = try await mpReq
                let emResp = await emReq
                try Task.checkCancellation()
                guard centralReqID == reqID, requestedGroup == group, requestedUnit == app.unit else { return }
                let (parsedPoints, parsedEm) = try await Task.detached(priority: .userInitiated) { () throws -> ([Reading], [ScadaEquipmentStatusItem]) in
                    guard let rows = Net.objectRows(response) else {
                        throw APIError.message(Net.message(response, fallback: "测点加载失败"))
                    }
                    var seen = Set<String>()
                    let pts = rows.compactMap { item -> Reading? in
                        guard let reading = Self.makeReading(Net.dict(item["mPoint"]), sectionName: groupName), seen.insert(reading.id).inserted else { return nil }
                        return reading
                    }
                    let ems = emResp.map { ScadaEquipmentStatusItem.parseRows($0) } ?? []
                    return (pts, ems)
                }.value
                decoded = parsedPoints
                decodedEquipment = parsedEm
            }
            try Task.checkCancellation()
            guard centralReqID == reqID, requestedGroup == group, requestedUnit == app.unit else { return }
            let changed = centralPoints != decoded
            if changed {
                setCentralPoints(decoded)
            }
            if !Self.isFuzzyControlGroupName(groupName) {
                let emChanged = centralEquipment != decodedEquipment
                if emChanged {
                    centralEquipment = decodedEquipment
                }
                if emChanged || centralEquipmentCache[cacheKey] == nil {
                    centralEquipmentCache[cacheKey] = decodedEquipment
                    if !decodedEquipment.isEmpty {
                        DiskSWRCache.shared.save(decodedEquipment, namespace: ns, key: "scada_central_em|\(cacheKey)")
                    }
                }
                if requestedGroup == primaryGroup?.id {
                    livePlantEquipment = decodedEquipment
                    livePlantPoints = decoded
                    livePlantLoadedKey = cacheKey
                    livePlantLoadedAt = Date()
                }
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

    fileprivate nonisolated static func makeReading(_ row: [String: Any], sectionName: String = "") -> Reading? {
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
                setAllPoints([])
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
                setAllPoints(hit.value.points)
                more = hit.value.more
                page = hit.value.points.isEmpty ? 0 : 1
                hydratedFromCache = !hit.value.points.isEmpty
            } else {
                guard !Task.isCancelled, requestNumber == request, filter == current else { return }
                setAllPoints([])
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
                if points != merged { setAllPoints(merged) }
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
            if points != nextPoints { setAllPoints(nextPoints) }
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
            setAllPoints([])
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

// MARK: - 模糊化自动控制（getEMList + getMPointList + 授权校验 + 授权写入）

struct FuzzySwitchItem: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let equipID: String
    let title: String
    let signalType: String
    let posX: Double
    let posY: Double
    let runDiID: String
    let runDiName: String
    let runValue: String
    let faultValue: String
    let startDoID: String
    let startDoName: String
    let startDoBizType: String
    let startDoRate: String
    let startDoDirectType: String
    let stopDoID: String

    var isOn: Bool? {
        FuzzyControlLayoutModel.lampState(from: runValue)
    }

    var isFault: Bool {
        FuzzyControlLayoutModel.lampState(from: faultValue) == true
    }

    var isControllable: Bool {
        !startDoID.isEmpty
    }
}

struct FuzzyNumericItem: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let name: String
    let rawValue: String
    let unit: String
    let signalType: String
    let bizType: String
    let rate: String
    let directType: String
    let posX: Double
    let posY: Double
    let reading: ProductionMonitoringScreen.Reading

    var isWritableAO: Bool {
        signalType.uppercased() == "AO" && !id.isEmpty
    }
}

struct FuzzyBundle: Codable, Equatable, Sendable {
    let switches: [FuzzySwitchItem]
    let points: [FuzzyNumericItem]

    static let empty = FuzzyBundle(switches: [], points: [])
    var isEmpty: Bool { switches.isEmpty && points.isEmpty }
}

enum FuzzyControlAuthState: Equatable {
    case checking
    case authorized
    case unauthorized(String)

    var isAuthorized: Bool {
        if case .authorized = self { return true }
        return false
    }
}

enum FuzzyControlService {
    private static let deviceIDKey = "com.patrol.checkin.scada.deviceId.v1"

    @MainActor
    static func stableDeviceID() -> String {
        if let saved = UserDefaults.standard.string(forKey: deviceIDKey), !saved.isEmpty {
            let normalized = saved.replacingOccurrences(of: "-", with: "").lowercased()
            if normalized != saved {
                UserDefaults.standard.set(normalized, forKey: deviceIDKey)
            }
            return normalized
        }
        let raw = UIDevice.current.identifierForVendor?.uuidString ?? UUID().uuidString
        let normalized = raw.replacingOccurrences(of: "-", with: "").lowercased()
        UserDefaults.standard.set(normalized, forKey: deviceIDKey)
        return normalized
    }

    @MainActor
    static func checkControlAuth(unitId: String) async -> FuzzyControlAuthState {
        guard !unitId.isEmpty else { return .unauthorized("未选择厂区") }
        do {
            let resp = try await Net.shared.postWithQueryItems(
                "SIPAIIS_Base/user/mobileManagement/checkMobileManagement.do",
                ["deviceId": stableDeviceID(), "unitId": unitId],
                readOnly: true
            )
            if Net.isOK(resp) {
                return .authorized
            }
            return .unauthorized(Net.message(resp, fallback: "未查询到控制方案"))
        } catch {
            return .unauthorized("未查询到控制方案")
        }
    }

    nonisolated static func decodeNestedDict(_ raw: Any?) -> [String: Any] {
        guard let raw, !(raw is NSNull) else { return [:] }
        if let dict = raw as? [String: Any] { return dict }
        if let str = raw as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let data = trimmed.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return [:]
            }
            return obj
        }
        return [:]
    }

    nonisolated static func numericText(_ dict: [String: Any], _ key: String) -> String {
        guard let raw = dict[key], !(raw is NSNull) else { return "" }
        if let s = raw as? String {
            return PlantReadingValue.clean(s)
        }
        if let num = raw as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return num.boolValue ? "1" : "0"
            }
            return PlantReadingValue.clean(num.stringValue)
        }
        return PlantReadingValue.clean(String(describing: raw))
    }

    nonisolated static func doubleValue(_ dict: [String: Any], _ key: String) -> Double {
        guard let raw = dict[key], !(raw is NSNull) else { return 0 }
        if let num = raw as? NSNumber { return num.doubleValue }
        return Double(String(describing: raw)) ?? 0
    }

    static func fetchBundle(unitId: String, pid: String, groupName: String, background: Bool = false) async throws -> FuzzyBundle {
        async let emReq = Net.shared.query(
            "SIPAIIS_DataCenter/work/scadaPic/getEMList.do",
            ["pid": pid],
            background: background
        )
        async let mpReq = Net.shared.query(
            "SIPAIIS_DataCenter/work/scadaPic/getMPointList.do",
            ["companyId": unitId, "pid": pid],
            background: background
        )
        let emRaw = try await emReq
        let mpRaw = try await mpReq
        try Task.checkCancellation()

        return try await Task.detached(priority: .userInitiated) { () throws -> FuzzyBundle in
            let emRows = Net.objectRows(emRaw) ?? []
            var seenSwitchIDs = Set<String>()
            let switches: [FuzzySwitchItem] = emRows.compactMap { row in
                let id = Net.str(row, "id").trimmingCharacters(in: .whitespacesAndNewlines)
                let txt = Net.str(row, "txt").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !id.isEmpty, !txt.isEmpty, seenSwitchIDs.insert(id).inserted else { return nil }
                let sort = Net.dict(row["equMpointSort"])
                let di = Net.dict(sort["DI"])
                let doo = Net.dict(sort["DO"])
                let runDi = decodeNestedDict(di["runDiJson"])
                let faultDi = decodeNestedDict(di["faultDiJson"])
                let startDo = decodeNestedDict(doo["startDoJson"])
                let stopDo = decodeNestedDict(doo["stopDoJson"])
                return FuzzySwitchItem(
                    id: id,
                    equipID: Net.str(row, "equipid"),
                    title: txt,
                    signalType: Net.str(row, "signaltype").isEmpty ? "isolated" : Net.str(row, "signaltype"),
                    posX: doubleValue(row, "posx"),
                    posY: doubleValue(row, "posy"),
                    runDiID: Net.str(runDi, "id"),
                    runDiName: Net.str(runDi, "parmname").isEmpty ? txt : Net.str(runDi, "parmname"),
                    runValue: numericText(runDi, "parmvalue"),
                    faultValue: numericText(faultDi, "parmvalue"),
                    startDoID: Net.str(startDo, "id"),
                    startDoName: Net.str(startDo, "parmname").isEmpty ? txt : Net.str(startDo, "parmname"),
                    startDoBizType: Net.str(startDo, "biztype"),
                    startDoRate: numericText(startDo, "rate").isEmpty ? "1" : numericText(startDo, "rate"),
                    startDoDirectType: Net.str(startDo, "directtype"),
                    stopDoID: Net.str(stopDo, "id")
                )
            }

            guard let mpRows = Net.objectRows(mpRaw) else {
                throw APIError.message(Net.message(mpRaw, fallback: "模糊控制参数加载失败"))
            }
            var seenPointIDs = Set<String>()
            let points: [FuzzyNumericItem] = mpRows.compactMap { item in
                let mp = Net.dict(item["mPoint"])
                guard let reading = ProductionMonitoringScreen.makeReading(mp, sectionName: groupName),
                      seenPointIDs.insert(reading.id).inserted else { return nil }
                let rawTxt = Net.str(item, "txt").trimmingCharacters(in: .whitespacesAndNewlines)
                let normalizedName = (rawTxt.isEmpty ? reading.name : rawTxt)
                    .replacingOccurrences(of: "评率", with: "频率")
                let normalizedReading = ProductionMonitoringScreen.Reading(
                    id: reading.id,
                    name: normalizedName,
                    value: reading.value,
                    unit: reading.unit,
                    digital: reading.digital
                )
                let rawVal = numericText(mp, "parmvalue")
                let signalType = Net.str(mp, "signaltype").uppercased()
                let rateStr = numericText(mp, "rate")
                return FuzzyNumericItem(
                    id: normalizedReading.id,
                    name: normalizedName,
                    rawValue: rawVal,
                    unit: normalizedReading.unit,
                    signalType: signalType,
                    bizType: Net.str(mp, "biztype"),
                    rate: rateStr.isEmpty ? "1" : rateStr,
                    directType: Net.str(mp, "directtype"),
                    posX: doubleValue(item, "posx"),
                    posY: doubleValue(item, "posy"),
                    reading: normalizedReading
                )
            }

            return FuzzyBundle(switches: switches, points: points)
        }.value
    }

    @MainActor
    static func publishControl(
        unitId: String,
        mpid: String,
        bizType: String,
        rate: String,
        directType: String,
        oldValue: String,
        newValue: String
    ) async throws {
        guard !mpid.isEmpty else { throw APIError.message("缺少控制测点编号") }
        let effectiveBizType = bizType.isEmpty ? "\(unitId)_01" : bizType
        let publishResp = try await Net.shared.post(
            "handle/doPublish4Vue.do",
            [
                "userId": Net.shared.userid,
                "mpid": mpid,
                "bizType": effectiveBizType,
                "rate": rate.isEmpty ? "1" : rate,
                "directtype": directType,
                "value": newValue
            ]
        )
        guard Net.isOK(publishResp) else {
            throw APIError.message(Net.message(publishResp, fallback: "控制指令下发失败"))
        }
        // 记录操作审计日志（主控指令已成功，日志失败不阻断用户反馈）
        _ = try? await Net.shared.post(
            "SIPAIIS_DataCenter/work/mpointeditrecord/save.do",
            [
                "mpointId": mpid,
                "unitId": unitId,
                "oldValue": oldValue,
                "newValue": newValue
            ]
        )
    }
}

private struct FuzzyControlParamGroup: Identifiable {
    let id: String
    let title: String
    let subtitle: String?
    let switchItem: FuzzySwitchItem?
    let params: [FuzzyNumericItem]
}

private struct FuzzyControlLayoutModel {
    let mainGroups: [FuzzyControlParamGroup]
    let blowerMaster: FuzzySwitchItem?
    let blowerModes: [FuzzyControlParamGroup]
    let timeModeSwitches: [FuzzySwitchItem]
    let extraSwitches: [FuzzySwitchItem]
    let others: [FuzzyNumericItem]

    let fuzzyAutoOnCount: Int
    let fuzzyAutoTotalCount: Int
    let timeModeOnCount: Int
    let timeModeTotalCount: Int

    nonisolated static func lampState(from raw: String) -> Bool? {
        let cleaned = PlantReadingValue.clean(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        let low = cleaned.lowercased()
        if ["1", "true", "on", "yes", "开启", "投入", "运行", "启动", "已投入", "启用", "自动", "正常投入"].contains(low) {
            return true
        }
        if ["0", "false", "off", "no", "关闭", "取消", "停止", "未投入", "禁用", "退出", "手动"].contains(low) {
            return false
        }
        if let num = SCADALimitStore.parseNumericValue(cleaned), num.isFinite {
            return num > 0.5
        }
        return nil
    }

    nonisolated static func build(from bundle: FuzzyBundle) -> FuzzyControlLayoutModel {
        var usedSwitchIDs = Set<String>()
        var usedPointIDs = Set<String>()

        func markSwitch(_ s: FuzzySwitchItem) { usedSwitchIDs.insert(s.id) }
        func markPoint(_ p: FuzzyNumericItem) { usedPointIDs.insert(p.id) }

        func byPos(_ lhs: FuzzyNumericItem, _ rhs: FuzzyNumericItem) -> Bool {
            if abs(lhs.posY - rhs.posY) > 12 { return lhs.posY < rhs.posY }
            return lhs.posX < rhs.posX
        }

        // 1. 分类开关圆灯（getEMList.do）
        var timeSwitches: [FuzzySwitchItem] = []
        for sw in bundle.switches {
            let n = sw.title.replacingOccurrences(of: " ", with: "")
            if n.contains("时间模式") || n.contains("定时模式") || n.contains("时间控制") {
                timeSwitches.append(sw)
                markSwitch(sw)
            }
        }
        timeSwitches.sort { lhs, rhs in
            if abs(lhs.posX - rhs.posX) > 40 { return lhs.posX < rhs.posX }
            return lhs.posY < rhs.posY
        }

        let blowerMaster = bundle.switches.first { sw in
            guard !usedSwitchIDs.contains(sw.id) else { return false }
            let n = sw.title.replacingOccurrences(of: " ", with: "")
            return (n.contains("鼓风机模糊") || n.contains("风机模糊")) && !n.contains("方式")
        }
        if let blowerMaster { markSwitch(blowerMaster) }

        func findModeSwitch(_ d: String, _ cn: String) -> FuzzySwitchItem? {
            let hit = bundle.switches.first { sw in
                guard !usedSwitchIDs.contains(sw.id) else { return false }
                let n = sw.title.replacingOccurrences(of: " ", with: "")
                return n.contains("方式\(d)") || n.contains("方式\(cn)")
            }
            if let hit { markSwitch(hit) }
            return hit
        }

        let mode1Switch = findModeSwitch("1", "一")
        let mode2Switch = findModeSwitch("2", "二")
        let mode3Switch = findModeSwitch("3", "三")

        func findMainSwitch(_ keywords: [String]) -> FuzzySwitchItem? {
            let hit = bundle.switches.first { sw in
                guard !usedSwitchIDs.contains(sw.id) else { return false }
                let n = sw.title.replacingOccurrences(of: " ", with: "")
                return keywords.allSatisfy { n.contains($0) }
            }
            if let hit { markSwitch(hit) }
            return hit
        }

        let sumpSwitch = findMainSwitch(["集水池", "模糊"]) ?? findMainSwitch(["集水", "模糊"])
        let eqSwitch = findMainSwitch(["调节池", "模糊"]) ?? findMainSwitch(["调节", "模糊"])
        let recycleSwitch = findMainSwitch(["回流", "模糊"])
        let dosingSwitch = findMainSwitch(["加药", "模糊"])

        let extraSwitches = bundle.switches.filter { !usedSwitchIDs.contains($0.id) }

        // 2. 分类数值参数（getMPointList.do）
        var sumpParams: [FuzzyNumericItem] = []
        var eqParams: [FuzzyNumericItem] = []
        var recycleParams: [FuzzyNumericItem] = []
        var dosingParams: [FuzzyNumericItem] = []
        var mode1Params: [FuzzyNumericItem] = []
        var mode2Params: [FuzzyNumericItem] = []
        var mode3Params: [FuzzyNumericItem] = []
        var ambiguousLevels: [FuzzyNumericItem] = []

        for pt in bundle.points {
            let n = pt.name.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "评率", with: "频率")
            let low = n.lowercased()

            // 1. 显式池体/设备前缀优先归属，防止被鼓风机模式关键词误抢
            if n.contains("集水池") || n.contains("集水") {
                sumpParams.append(pt); markPoint(pt); continue
            }
            if n.contains("调节池") || n.contains("调节") {
                eqParams.append(pt); markPoint(pt); continue
            }
            if n.contains("总氮") || ProductionMonitoringScreen.containsASCIIWord(low, "tn") || n.contains("回流") || n.contains("减氨") {
                recycleParams.append(pt); markPoint(pt); continue
            }
            if n.contains("总磷") || ProductionMonitoringScreen.containsASCIIWord(low, "tp") || n.contains("加药") || ProductionMonitoringScreen.containsASCIIWord(low, "pac") {
                dosingParams.append(pt); markPoint(pt); continue
            }
            // 2. 鼓风机方式 3 必须在方式 2 之前匹配（避免「输出频率」被宽泛「频率」拦截）
            if n.contains("需氧") || n.contains("输出频率")
                || n.contains("每小时累计") || n.contains("开启风机") || n.contains("风机数量") {
                mode3Params.append(pt); markPoint(pt); continue
            }
            // 3. 鼓风机方式 1
            if n.contains("延时") || ProductionMonitoringScreen.containsASCIIWord(low, "t0") || ProductionMonitoringScreen.containsASCIIWord(low, "t1")
                || n.contains("枯水") || n.contains("运行时间设置") || n.contains("停止时间设置")
                || n == "运行时间" || n == "停止时间" {
                mode1Params.append(pt); markPoint(pt); continue
            }
            // 4. 鼓风机方式 2
            if ProductionMonitoringScreen.containsASCIIWord(low, "do") || low.contains("do_") || n.contains("溶氧") || n.contains("溶解氧")
                || n.contains("风机最高") || n.contains("风机最低") || n.contains("风机初始")
                || n.contains("频率每次") || n.contains("调整幅度") || n.contains("开停间隔") || n.contains("最低切换")
                || (n.contains("风机") && n.contains("频率")) {
                mode2Params.append(pt); markPoint(pt); continue
            }
            if n == "高液位" || n == "中液位" || n == "低液位" || n.hasSuffix("液位") {
                ambiguousLevels.append(pt); markPoint(pt); continue
            }
        }

        // 使用严格 >0 的 posY 与集水池/调节池基准行距离精准归属重名「高/中/低液位」
        let sumpAnchorY = sumpParams.first(where: { $0.posY > 0 })?.posY ?? ((sumpSwitch?.posY ?? 0) > 0 ? sumpSwitch?.posY : nil)
        let eqAnchorY = eqParams.first(where: { $0.posY > 0 })?.posY ?? ((eqSwitch?.posY ?? 0) > 0 ? eqSwitch?.posY : nil)
        var unmatchedByOrdinal: [FuzzyNumericItem] = []

        for lv in ambiguousLevels.sorted(by: byPos) {
            if let sy = sumpAnchorY, let ey = eqAnchorY, lv.posY > 0 {
                if abs(lv.posY - sy) <= abs(lv.posY - ey) {
                    sumpParams.append(lv)
                } else {
                    eqParams.append(lv)
                }
            } else if sumpAnchorY != nil && eqAnchorY == nil {
                sumpParams.append(lv)
            } else if eqAnchorY != nil && sumpAnchorY == nil {
                eqParams.append(lv)
            } else {
                unmatchedByOrdinal.append(lv)
            }
        }

        if !unmatchedByOrdinal.isEmpty {
            let highs = unmatchedByOrdinal.filter { $0.name.contains("高") }
            let mids = unmatchedByOrdinal.filter { $0.name.contains("中") }
            let lows = unmatchedByOrdinal.filter { $0.name.contains("低") }
            let rest = unmatchedByOrdinal.filter { !$0.name.contains("高") && !$0.name.contains("中") && !$0.name.contains("低") }
            for group in [highs, mids, lows] {
                if let first = group.first { sumpParams.append(first) }
                if group.count > 1 { eqParams.append(group[1]) }
                for extra in group.dropFirst(2) { usedPointIDs.remove(extra.id) }
            }
            for extra in rest { usedPointIDs.remove(extra.id) }
        }

        func mode2SortRank(_ pt: FuzzyNumericItem) -> Int {
            let n = pt.name.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "评率", with: "频率")
            let low = n.lowercased()
            if low.contains("do_") && n.contains("最高") { return 0 }
            if low.contains("do_") && n.contains("最低") { return 1 }
            if n.contains("风机最高") { return 2 }
            if n.contains("风机最低") { return 3 }
            if n.contains("风机初始") { return 4 }
            if n.contains("调整幅度") { return 5 }
            if n.contains("间隔调整") { return 6 }
            if n.contains("最低切换") { return 7 }
            return 20
        }

        let sortedMode2 = mode2Params.sorted { lhs, rhs in
            let lr = mode2SortRank(lhs)
            let rr = mode2SortRank(rhs)
            if lr != rr { return lr < rr }
            return byPos(lhs, rhs)
        }

        let mainGroups: [FuzzyControlParamGroup] = [
            FuzzyControlParamGroup(id: "sump", title: "集水池模糊化自动控制", subtitle: nil, switchItem: sumpSwitch, params: sumpParams.sorted(by: byPos)),
            FuzzyControlParamGroup(id: "eq", title: "调节池模糊化自动控制", subtitle: nil, switchItem: eqSwitch, params: eqParams.sorted(by: byPos)),
            FuzzyControlParamGroup(id: "recycle", title: "内回流模糊化自动控制", subtitle: nil, switchItem: recycleSwitch, params: recycleParams.sorted(by: byPos)),
            FuzzyControlParamGroup(id: "dosing", title: "加药模糊化自动控制", subtitle: nil, switchItem: dosingSwitch, params: dosingParams.sorted(by: byPos))
        ].filter { $0.switchItem != nil || !$0.params.isEmpty }

        let blowerModes: [FuzzyControlParamGroup] = [
            FuzzyControlParamGroup(id: "mode1", title: "鼓风机方式 1", subtitle: "进水氨氮与出水氨氮差值控制方式", switchItem: mode1Switch, params: mode1Params.sorted(by: byPos)),
            FuzzyControlParamGroup(id: "mode2", title: "鼓风机方式 2", subtitle: "根据好氧 DO 控制方式", switchItem: mode2Switch, params: sortedMode2),
            FuzzyControlParamGroup(id: "mode3", title: "鼓风机方式 3", subtitle: "鼓风机启动工作计时与提升运行时间关联", switchItem: mode3Switch, params: mode3Params.sorted(by: byPos))
        ].filter { $0.switchItem != nil || !$0.params.isEmpty }

        let others = bundle.points.filter { !usedPointIDs.contains($0.id) }.sorted(by: byPos)

        let fuzzySwitches = ([sumpSwitch, eqSwitch, recycleSwitch, dosingSwitch, blowerMaster, mode1Switch, mode2Switch, mode3Switch]).compactMap { $0 }
        let fuzzyOn = fuzzySwitches.filter { $0.isOn == true }.count
        let timeOn = timeSwitches.filter { $0.isOn == true }.count

        return FuzzyControlLayoutModel(
            mainGroups: mainGroups,
            blowerMaster: blowerMaster,
            blowerModes: blowerModes,
            timeModeSwitches: timeSwitches,
            extraSwitches: extraSwitches,
            others: others,
            fuzzyAutoOnCount: fuzzyOn,
            fuzzyAutoTotalCount: fuzzySwitches.count,
            timeModeOnCount: timeOn,
            timeModeTotalCount: timeSwitches.count
        )
    }
}

struct ScadaEquipmentStatusItem: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let equipID: String
    let name: String
    let posX: Double
    let posY: Double
    let runDiID: String
    let runDiName: String
    let runValue: String
    let faultValue: String
    let openValue: String
    let closeValue: String
    let autoValue: String
    let autoDoValue: String
    let manDoValue: String
    let rmtValue: String

    var isFault: Bool {
        FuzzyControlLayoutModel.lampState(from: faultValue) == true
    }

    var isRunning: Bool? {
        if let run = FuzzyControlLayoutModel.lampState(from: runValue) {
            return run
        }
        if FuzzyControlLayoutModel.lampState(from: openValue) == true {
            return true
        }
        if FuzzyControlLayoutModel.lampState(from: closeValue) == true {
            return false
        }
        return nil
    }

    var isValveMode: Bool {
        FuzzyControlLayoutModel.lampState(from: runValue) == nil
            && (FuzzyControlLayoutModel.lampState(from: openValue) != nil
                || FuzzyControlLayoutModel.lampState(from: closeValue) != nil)
    }

    var statusText: String {
        if isFault { return "故障" }
        if let on = isRunning {
            return isValveMode ? (on ? "已开" : "已关") : (on ? "运行中" : "已停止")
        }
        return "无状态"
    }

    var autoModeLabel: String? {
        if let a = FuzzyControlLayoutModel.lampState(from: autoValue) {
            return a ? "自动" : "手动"
        }
        if FuzzyControlLayoutModel.lampState(from: autoDoValue) == true {
            return "自动"
        }
        if FuzzyControlLayoutModel.lampState(from: manDoValue) == true {
            return "手动"
        }
        return nil
    }

    var remoteModeLabel: String? {
        FuzzyControlLayoutModel.lampState(from: rmtValue).map { $0 ? "远程" : "就地" }
    }

    var historyPointID: String { runDiID }
    var historyPointName: String { runDiName.isEmpty ? name : runDiName }

    nonisolated static func parseRows(_ raw: Any) -> [ScadaEquipmentStatusItem] {
        guard let rows = Net.objectRows(raw) else { return [] }
        var seenIDs = Set<String>()
        let items: [ScadaEquipmentStatusItem] = rows.compactMap { row in
            let id = Net.str(row, "id").trimmingCharacters(in: .whitespacesAndNewlines)
            let name = Net.str(row, "txt").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, !name.isEmpty, FormOption.showsProcessItem(name),
                  seenIDs.insert(id).inserted else { return nil }
            let sort = Net.dict(row["equMpointSort"])
            let di = Net.dict(sort["DI"])
            let doo = Net.dict(sort["DO"])
            let runDi = FuzzyControlService.decodeNestedDict(di["runDiJson"])
            let faultDi = FuzzyControlService.decodeNestedDict(di["faultDiJson"])
            let openDi = FuzzyControlService.decodeNestedDict(di["openpDiJson"])
            let closeDi = FuzzyControlService.decodeNestedDict(di["closepDiJson"])
            let autoDi = FuzzyControlService.decodeNestedDict(di["autoDiJson"])
            let rmtDi = FuzzyControlService.decodeNestedDict(di["rmtDiJson"])
            let autoDo = FuzzyControlService.decodeNestedDict(doo["autoDoJson"])
            let manDo = FuzzyControlService.decodeNestedDict(doo["manDoJson"])
            return ScadaEquipmentStatusItem(
                id: id,
                equipID: Net.str(row, "equipid"),
                name: name,
                posX: FuzzyControlService.doubleValue(row, "posx"),
                posY: FuzzyControlService.doubleValue(row, "posy"),
                runDiID: Net.str(runDi, "id"),
                runDiName: Net.str(runDi, "parmname").isEmpty ? name : Net.str(runDi, "parmname"),
                runValue: FuzzyControlService.numericText(runDi, "parmvalue"),
                faultValue: FuzzyControlService.numericText(faultDi, "parmvalue"),
                openValue: FuzzyControlService.numericText(openDi, "parmvalue"),
                closeValue: FuzzyControlService.numericText(closeDi, "parmvalue"),
                autoValue: FuzzyControlService.numericText(autoDi, "parmvalue"),
                autoDoValue: FuzzyControlService.numericText(autoDo, "parmvalue"),
                manDoValue: FuzzyControlService.numericText(manDo, "parmvalue"),
                rmtValue: FuzzyControlService.numericText(rmtDi, "parmvalue")
            )
        }
        func sortRank(_ item: ScadaEquipmentStatusItem) -> Int {
            if item.isFault { return 0 }
            if item.isRunning == true { return 1 }
            if item.isRunning == false { return 2 }
            return 3
        }
        return items.sorted { lhs, rhs in
            let lr = sortRank(lhs)
            let rr = sortRank(rhs)
            if lr != rr { return lr < rr }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }
}

struct LiveBlowerStatus: Identifiable, Equatable, Sendable {
    let id: String
    let equipment: ScadaEquipmentStatusItem
    let frequencyText: String?

    nonisolated static func extractUnitNumber(_ name: String) -> String? {
        var digits = ""
        for ch in name {
            if ch.isASCII && ch.isNumber {
                digits.append(ch)
            } else if !digits.isEmpty {
                break
            }
        }
        return digits.isEmpty ? nil : digits
    }

    nonisolated static func match(
        equipment: [ScadaEquipmentStatusItem],
        points: [ProductionMonitoringScreen.Reading]
    ) -> [LiveBlowerStatus] {
        let excludedFreqTokens = ["最高", "最低", "初始", "调整", "间隔", "输出", "设置", "限值"]
        let blowers = equipment.filter { item in
            let n = item.name.replacingOccurrences(of: " ", with: "")
            return n.contains("风机")
                && !n.contains("模糊")
                && !n.contains("方式")
                && !n.contains("时间模式")
                && !n.contains("定时模式")
        }.sorted { lhs, rhs in
            lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        return blowers.map { blower in
            let unitNo = extractUnitNumber(blower.name)
            let freqPoint = points.first { pt in
                let pn = pt.name.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "评率", with: "频率")
                guard pn.contains("风机"), pn.contains("频率") else { return false }
                guard !excludedFreqTokens.contains(where: { pn.contains($0) }) else { return false }
                if let unitNo {
                    guard extractUnitNumber(pn) == unitNo else { return false }
                }
                let val = PlantReadingValue.clean(pt.value)
                return !val.isEmpty && val != "—"
            }
            let freqText: String? = freqPoint.map { PlantReadingValue.clean($0.value) }
            return LiveBlowerStatus(
                id: blower.id,
                equipment: blower,
                frequencyText: freqText
            )
        }
    }
}

private struct ScadaStatusLedDot: View {
    @Environment(\.colorScheme) private var colorScheme
    let isOn: Bool?
    let isFault: Bool
    let size: CGFloat

    var body: some View {
        let fill: Color = {
            if isFault { return C.warnOrange }
            if isOn == true { return C.okGreen }
            if isOn == false { return C.dangerRed }
            return Color(uiColor: .systemGray3)
        }()
        let border = colorScheme == .dark ? Color.white.opacity(0.65) : Color.black.opacity(0.14)
        ZStack {
            if isOn != nil || isFault {
                Circle()
                    .fill(fill.opacity(colorScheme == .dark ? 0.28 : 0.20))
                    .frame(width: size + 4, height: size + 4)
            }
            Circle()
                .fill(fill)
                .frame(width: size, height: size)
            Circle()
                .strokeBorder(border, lineWidth: max(0.8, size * 0.08))
                .frame(width: size, height: size)
        }
    }
}

struct FuzzyControlDashboardView: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let bundle: FuzzyBundle
    let authState: FuzzyControlAuthState
    let unitId: String
    let liveEquipment: [ScadaEquipmentStatusItem]
    let livePoints: [ProductionMonitoringScreen.Reading]
    let onTapHistory: (String, String, String, Bool) -> Void
    let onRefreshAfterWrite: () async -> Void
    let onRecheckAuth: (() async -> Void)?

    private let layoutModel: FuzzyControlLayoutModel
    private let liveBlowers: [LiveBlowerStatus]
    private let sortedMainGroups: [FuzzyControlParamGroup]

    init(
        bundle: FuzzyBundle,
        authState: FuzzyControlAuthState,
        unitId: String,
        liveEquipment: [ScadaEquipmentStatusItem] = [],
        livePoints: [ProductionMonitoringScreen.Reading] = [],
        onTapHistory: @escaping (String, String, String, Bool) -> Void,
        onRefreshAfterWrite: @escaping () async -> Void,
        onRecheckAuth: (() async -> Void)? = nil
    ) {
        self.bundle = bundle
        self.authState = authState
        self.unitId = unitId
        self.liveEquipment = liveEquipment
        self.livePoints = livePoints
        self.onTapHistory = onTapHistory
        self.onRefreshAfterWrite = onRefreshAfterWrite
        self.onRecheckAuth = onRecheckAuth
        let built = FuzzyControlLayoutModel.build(from: bundle)
        self.layoutModel = built
        self.liveBlowers = LiveBlowerStatus.match(equipment: liveEquipment, points: livePoints)
        self.sortedMainGroups = built.mainGroups.enumerated().sorted { lhs, rhs in
            let lo = (lhs.element.switchItem?.isOn == true) ? 0 : 1
            let ro = (rhs.element.switchItem?.isOn == true) ? 0 : 1
            if lo != ro { return lo < ro }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    private enum ActiveControlAlert: Identifiable {
        case switchToggle(FuzzySwitchItem)
        case numericEdit(FuzzyNumericItem, String)

        var id: String {
            switch self {
            case .switchToggle(let sw): return "sw-\(sw.id)"
            case .numericEdit(let pt, let val): return "num-\(pt.id)-\(val)"
            }
        }
    }

    @State private var activeControlAlert: ActiveControlAlert?
    @State private var pendingWrite = false
    @State private var expandedBlowerModeIDs: Set<String> = []
    @State private var showAllTimeModes = false
    @State private var showDeviceAuthInfo = false

    private var gridColumns: [GridItem] {
        if dynamicTypeSize.isAccessibilitySize || dynamicTypeSize >= .xxLarge {
            return [GridItem(.flexible(), spacing: 8)]
        }
        return [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
    }

    var body: some View {
        let data = layoutModel
        VStack(spacing: 12) {
            overviewCard(data)

            if !sortedMainGroups.isEmpty {
                sectionCard(title: "主要设备模糊化自动控制参数", icon: "slider.horizontal.3", accent: C.barAccent) {
                    VStack(spacing: 10) {
                        ForEach(sortedMainGroups) { group in
                            controlGroupSubCard(group, highlightWhenOn: true, collapsibleWhenOff: true)
                        }
                    }
                }
            }

            if data.blowerMaster != nil || !data.blowerModes.isEmpty {
                let activeModeTitle = data.blowerModes.first(where: { $0.switchItem?.isOn == true })?.title
                sectionCard(
                    title: "好氧池鼓风机模糊化自动控制参数",
                    icon: "wind",
                    accent: C.infoTeal,
                    trailingBadge: activeModeTitle
                ) {
                    VStack(spacing: 10) {
                        if !liveBlowers.isEmpty {
                            liveBlowersSubCard(liveBlowers)
                        }
                        if let master = data.blowerMaster {
                            switchHeaderButton(
                                title: master.title,
                                subtitle: "在以下 3 种方式中选择 1 项投入",
                                sw: master,
                                prominent: true
                            )
                        }
                        ForEach(data.blowerModes) { mode in
                            controlGroupSubCard(mode, highlightWhenOn: true, collapsibleWhenOff: true)
                        }
                    }
                }
            }

            if !data.timeModeSwitches.isEmpty {
                let activeTimeSwitches = data.timeModeSwitches.filter { $0.isOn == true || $0.isFault }
                let inactiveTimeSwitches = data.timeModeSwitches.filter { $0.isOn != true && !$0.isFault }
                sectionCard(
                    title: "时间控制模式",
                    icon: "clock",
                    accent: C.warnOrange,
                    trailingBadge: "\(data.timeModeOnCount)/\(data.timeModeTotalCount)"
                ) {
                    VStack(spacing: 8) {
                        if !activeTimeSwitches.isEmpty {
                            LazyVGrid(columns: gridColumns, spacing: 8) {
                                ForEach(activeTimeSwitches) { sw in
                                    timeModeTile(sw)
                                }
                            }
                        }
                        if !inactiveTimeSwitches.isEmpty {
                            Button {
                                Haptics.selection()
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    showAllTimeModes.toggle()
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(C.dangerRed.opacity(0.75))
                                        .frame(width: 6, height: 6)
                                    Text(activeTimeSwitches.isEmpty
                                         ? "全部 \(inactiveTimeSwitches.count) 项定时未投入，点击展开"
                                         : "其余 \(inactiveTimeSwitches.count) 项定时未投入")
                                        .font(.caption.weight(.medium))
                                        .foregroundColor(C.sub)
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                    Text(showAllTimeModes ? "收起" : "展开")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundColor(C.barAccent)
                                    Image(systemName: showAllTimeModes ? "chevron.up" : "chevron.down")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundColor(C.barAccent)
                                }
                                .padding(.horizontal, 10)
                                .frame(maxWidth: .infinity, minHeight: 36)
                                .background(C.cardBg, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .strokeBorder(C.cardHairline, lineWidth: 0.6)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            if showAllTimeModes {
                                LazyVGrid(columns: gridColumns, spacing: 8) {
                                    ForEach(inactiveTimeSwitches) { sw in
                                        timeModeTile(sw)
                                    }
                                }
                            }
                        }
                    }
                }
            }

            if !data.extraSwitches.isEmpty {
                sectionCard(
                    title: "其他控制开关",
                    icon: "switch.2",
                    accent: C.sub,
                    trailingBadge: "\(data.extraSwitches.count) 项"
                ) {
                    LazyVGrid(columns: gridColumns, spacing: 8) {
                        ForEach(data.extraSwitches) { sw in
                            timeModeTile(sw)
                        }
                    }
                }
            }

            if !data.others.isEmpty {
                sectionCard(
                    title: "其他控制参数",
                    icon: "list.bullet.rectangle",
                    accent: C.sub,
                    trailingBadge: "\(data.others.count) 项"
                ) {
                    LazyVGrid(columns: gridColumns, spacing: 8) {
                        ForEach(data.others) { pt in
                            paramTile(pt)
                        }
                    }
                }
            }
        }
        .alert(
            {
                switch activeControlAlert {
                case .switchToggle: return "确认切换控制状态"
                case .numericEdit: return "二次确认参数下发"
                case .none: return ""
                }
            }(),
            isPresented: Binding(
                get: { activeControlAlert != nil },
                set: { if !$0 { activeControlAlert = nil } }
            ),
            presenting: activeControlAlert
        ) { alert in
            Button("取消", role: .cancel) {}
            switch alert {
            case .switchToggle(let sw):
                Button(sw.isOn == true ? "取消投入" : "确认投入") {
                    Task { await toggleSwitch(sw) }
                }
            case .numericEdit(let pt, let newValue):
                Button("确认下发") {
                    Task { await updateNumericPoint(pt, newValue: newValue) }
                }
            }
        } message: { alert in
            switch alert {
            case .switchToggle(let sw):
                let nextAction = sw.isOn == true ? "取消自动控制 (0)" : "投入自动控制 (1)"
                Text("确认对「\(sw.title)」执行：\(nextAction)？此操作将直接下发至现场 PLC 设备。")
            case .numericEdit(let pt, let newValue):
                Text("确认将「\(pt.name)」由 \(pt.rawValue.isEmpty ? "—" : pt.rawValue) 修改为 \(newValue) \(pt.unit)？此操作将直接下发至现场 PLC 设备。")
            }
        }
    }

    private func overviewCard(_ data: FuzzyControlLayoutModel) -> some View {
        let authText: String
        let authColor: Color
        let authIcon: String
        switch authState {
        case .checking:
            authText = "校验中…"
            authColor = C.sub
            authIcon = "lock.circle"
        case .authorized:
            authText = "已授权控制"
            authColor = C.okGreen
            authIcon = "checkmark.shield.fill"
        case .unauthorized:
            authText = "只读监视 · 设备码"
            authColor = C.sub
            authIcon = "eye.fill"
        }

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("模糊控制总览")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(C.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 4)
                Button {
                    Haptics.selection()
                    showDeviceAuthInfo = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: authIcon)
                            .font(.caption2)
                        Text(authText)
                            .font(.caption2.weight(.semibold))
                            .lineLimit(1)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundColor(authColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(authColor.opacity(colorScheme == .dark ? 0.22 : 0.11), in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("查看本机控制授权码")
            }

            HStack(spacing: 8) {
                summaryMetric(
                    label: "模糊自控投入",
                    value: "\(data.fuzzyAutoOnCount) / \(data.fuzzyAutoTotalCount)",
                    accent: data.fuzzyAutoOnCount > 0 ? C.okGreen : C.sub
                )
                summaryMetric(
                    label: "时间模式投入",
                    value: "\(data.timeModeOnCount) / \(data.timeModeTotalCount)",
                    accent: data.timeModeOnCount > 0 ? C.okGreen : C.sub
                )
            }

            Text(authState.isAuthorized
                 ? "已获服务端控制授权 · 点开关/参数二次确认下发，长按查曲线"
                 : "点开关或参数查历史曲线 · 点右上角可复制本机设备码")
                .font(.caption2)
                .foregroundColor(C.sub)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .padding(12)
        .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
        .alert("本机控制授权信息", isPresented: $showDeviceAuthInfo) {
            Button("复制设备码") {
                UIPasteboard.general.string = FuzzyControlService.stableDeviceID()
                app.show("已复制本机设备码")
            }
            if let onRecheckAuth {
                Button("重新校验授权") {
                    Task { await onRecheckAuth() }
                }
            }
            Button("关闭", role: .cancel) {}
        } message: {
            let statusDesc = authState.isAuthorized ? "已授权控制" : "只读监视（未在后台登记）"
            Text("""
            当前状态：\(statusDesc)
            本机设备码：\(FuzzyControlService.stableDeviceID())
            当前厂区：\(unitId)

            如需在手机端远程控制，请复制本机设备码发给平台管理员，在后台「移动终端控制管理」中绑定对应厂区，完成后点击「重新校验授权」或下拉刷新即可生效。
            """)
        }
    }

    private func summaryMetric(label: String, value: String, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Circle()
                    .fill(accent)
                    .frame(width: 6, height: 6)
                Text(label)
                    .font(.caption2.weight(.medium))
                    .foregroundColor(C.sub)
                    .lineLimit(1)
            }
            Text(value)
                .font(.system(size: 17, weight: .bold).monospacedDigit())
                .foregroundColor(accent)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(
            LinearGradient(
                colors: [accent.opacity(colorScheme == .dark ? 0.14 : 0.08), C.cardBg],
                startPoint: .top,
                endPoint: .bottom
            ),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(C.cardHairline, lineWidth: 0.6)
        )
    }

    private func sectionCard<Content: View>(
        title: String,
        icon: String,
        accent: Color,
        trailingBadge: String? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.caption.weight(.bold))
                    .foregroundColor(accent)
                    .frame(width: 24, height: 24)
                    .background(accent.opacity(colorScheme == .dark ? 0.22 : 0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(C.text)
                    .lineLimit(2)
                Spacer(minLength: 4)
                if let trailingBadge, !trailingBadge.isEmpty {
                    Text(trailingBadge)
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundColor(accent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(accent.opacity(colorScheme == .dark ? 0.22 : 0.11), in: Capsule())
                }
            }
            content()
        }
        .padding(12)
        .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
    }

    private func liveBlowersSubCard(_ blowers: [LiveBlowerStatus]) -> some View {
        let onCount = blowers.filter { $0.equipment.isRunning == true && !$0.equipment.isFault }.count
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "fanblades.fill")
                    .font(.caption2.weight(.bold))
                    .foregroundColor(C.infoTeal)
                Text("现场鼓风机实时运行状态")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(C.text)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("运行 \(onCount)/\(blowers.count)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundColor(onCount > 0 ? C.okGreen : C.sub)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background((onCount > 0 ? C.okGreen : C.sub).opacity(colorScheme == .dark ? 0.22 : 0.11), in: Capsule())
            }
            LazyVGrid(columns: gridColumns, spacing: 7) {
                ForEach(blowers) { item in
                    let eq = item.equipment
                    let statusColor: Color = eq.isFault
                        ? C.warnOrange
                        : (eq.isRunning == true ? C.okGreen : (eq.isRunning == false ? C.dangerRed : C.sub))
                    let fill: Color = eq.isFault
                        ? C.warnOrange.opacity(colorScheme == .dark ? 0.10 : 0.06)
                        : (eq.isRunning == true ? C.okGreen.opacity(colorScheme == .dark ? 0.09 : 0.05) : C.surface)
                    let border: Color = eq.isFault
                        ? C.warnOrange.opacity(0.45)
                        : (eq.isRunning == true ? C.okGreen.opacity(0.45) : (colorScheme == .dark ? C.cardHairline : C.controlBorder.opacity(0.75)))
                    let canOpenHistory = !eq.historyPointID.isEmpty

                    Button {
                        guard canOpenHistory else { return }
                        Haptics.selection()
                        onTapHistory(eq.historyPointID, eq.historyPointName, "", true)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                ScadaStatusLedDot(isOn: eq.isRunning, isFault: eq.isFault, size: 11)
                                Text(eq.name)
                                    .font(.caption.weight(.medium))
                                    .foregroundColor(C.text)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                                Spacer(minLength: 0)
                            }
                            Spacer(minLength: 0)
                            HStack(alignment: .firstTextBaseline, spacing: 5) {
                                Text(eq.statusText)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundColor(statusColor)
                                    .lineLimit(1)
                                if let freq = item.frequencyText {
                                    Text(freq)
                                        .font(.system(size: 12, weight: .bold).monospacedDigit())
                                        .foregroundColor(C.barAccent)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.8)
                                }
                                Spacer(minLength: 0)
                                if let mode = eq.autoModeLabel {
                                    Text(mode)
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .foregroundColor(C.barAccent)
                                        .padding(.horizontal, 4.5)
                                        .padding(.vertical, 1)
                                        .background(C.barAccent.opacity(colorScheme == .dark ? 0.22 : 0.10), in: Capsule())
                                        .lineLimit(1)
                                }
                            }
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, minHeight: 52, maxHeight: .infinity, alignment: .topLeading)
                        .background(fill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(border, lineWidth: (eq.isRunning == true || eq.isFault) ? 1.0 : 0.7)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.98))
                    .disabled(!canOpenHistory)
                }
            }
        }
        .padding(10)
        .background(C.cardBg.opacity(colorScheme == .dark ? 0.65 : 0.72), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(C.cardHairline, lineWidth: 0.6)
        )
    }

    private func controlGroupSubCard(_ group: FuzzyControlParamGroup, highlightWhenOn: Bool = true, collapsibleWhenOff: Bool = false) -> some View {
        let isOn = group.switchItem?.isOn
        let isActiveMode = (isOn == true)
        let canCollapse = collapsibleWhenOff && !isActiveMode && !group.params.isEmpty
        let isExpanded = !canCollapse || expandedBlowerModeIDs.contains(group.id)
        let borderColor: Color = (highlightWhenOn && isActiveMode)
            ? C.okGreen.opacity(colorScheme == .dark ? 0.55 : 0.45)
            : C.cardHairline
        let fillColor: Color = (highlightWhenOn && isActiveMode)
            ? C.okGreen.opacity(colorScheme == .dark ? 0.08 : 0.045)
            : C.cardBg.opacity(colorScheme == .dark ? 0.65 : 0.72)

        return VStack(alignment: .leading, spacing: 8) {
            if let sw = group.switchItem {
                switchHeaderButton(title: group.title, subtitle: group.subtitle, sw: sw, prominent: false)
            } else {
                HStack(spacing: 6) {
                    Text(group.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(C.text)
                    if let subtitle = group.subtitle {
                        Text(subtitle).font(.caption2).foregroundColor(C.sub).lineLimit(1)
                    }
                    Spacer()
                }
            }

            if canCollapse {
                Button {
                    Haptics.selection()
                    withAnimation(.easeInOut(duration: 0.2)) {
                        if expandedBlowerModeIDs.contains(group.id) {
                            expandedBlowerModeIDs.remove(group.id)
                        } else {
                            expandedBlowerModeIDs.insert(group.id)
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text("\(isExpanded ? "收起" : "展开") \(group.params.count) 项设定参数")
                            .font(.caption2.weight(.medium))
                            .foregroundColor(C.sub)
                        Spacer(minLength: 4)
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(C.barAccent)
                    }
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, minHeight: 32)
                    .background(C.surface.opacity(colorScheme == .dark ? 0.55 : 0.8), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(C.cardHairline, lineWidth: 0.5)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            if !group.params.isEmpty && isExpanded {
                let prefix: String? = {
                    switch group.id {
                    case "sump": return "集水池"
                    case "eq": return "调节池"
                    case "recycle": return "内回流"
                    case "dosing": return "加药"
                    default: return nil
                    }
                }()
                LazyVGrid(columns: gridColumns, spacing: 7) {
                    ForEach(group.params) { pt in
                        paramTile(pt, groupPrefix: prefix)
                    }
                }
            }
        }
        .padding(10)
        .background(fillColor, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(borderColor, lineWidth: (highlightWhenOn && isActiveMode) ? 1.1 : 0.6)
        )
    }

    private func switchHeaderButton(title: String, subtitle: String?, sw: FuzzySwitchItem, prominent: Bool) -> some View {
        let isOn = sw.isOn
        let canInteract = (authState.isAuthorized && sw.isControllable) || !sw.runDiID.isEmpty
        let statusText = sw.isFault ? "故障" : (isOn == true ? "已投入" : (isOn == false ? "未投入" : "无状态"))
        let statusColor: Color = sw.isFault ? C.warnOrange : (isOn == true ? C.okGreen : (isOn == false ? C.dangerRed : C.sub))

        return Button {
            Haptics.selection()
            handleSwitchTap(sw)
        } label: {
            HStack(spacing: 9) {
                ledDot(isOn: isOn, isFault: sw.isFault, size: prominent ? 16 : 14)
                VStack(alignment: .leading, spacing: 1.5) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(C.text)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundColor(C.sub)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                }
                Spacer(minLength: 6)
                Text(statusText)
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundColor(statusColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(statusColor.opacity(colorScheme == .dark ? 0.22 : 0.11), in: Capsule())
                if canInteract {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, prominent ? 10 : 2)
            .padding(.vertical, prominent ? 8 : 4)
            .frame(minHeight: prominent ? 48 : 40)
            .background {
                if prominent {
                    RoundedRectangle(cornerRadius: 11, style: .continuous).fill(C.cardBg)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
        .disabled(pendingWrite || !canInteract)
        .contextMenu {
            if !sw.runDiID.isEmpty {
                Button {
                    onTapHistory(sw.runDiID, sw.runDiName, "", true)
                } label: {
                    Label("查看历史曲线", systemImage: ProductionMonitoringScreen.chartCurveSymbol)
                }
            }
        }
    }

    private func historyTitle(for pt: FuzzyNumericItem, groupPrefix: String?) -> String {
        guard let prefix = groupPrefix, !prefix.isEmpty else { return pt.name }
        let trimmed = pt.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if ["高液位", "中液位", "低液位"].contains(trimmed) && !trimmed.contains(prefix) {
            return "\(prefix) · \(trimmed)"
        }
        return pt.name
    }

    private func isControlSetpoint(_ pt: FuzzyNumericItem) -> Bool {
        if pt.isWritableAO { return true }
        let keywords = [
            "设置", "限值", "高液位", "中液位", "低液位",
            "最高", "最低", "初始", "延时", "枯水",
            "停止时间", "运行时间", "间隔", "幅度",
            "总磷高", "总磷低", "开启风机"
        ]
        return keywords.contains { pt.name.contains($0) }
    }

    private func paramTile(_ pt: FuzzyNumericItem, groupPrefix: String? = nil) -> some View {
        let cleanedRaw = PlantReadingValue.clean(pt.rawValue)
        let cleanedFallback = PlantReadingValue.clean(pt.reading.value)
        let numberText = cleanedRaw.isEmpty ? (cleanedFallback.isEmpty ? "—" : PlantReadingValue.displayValue(cleanedFallback)) : PlantReadingValue.displayValue(cleanedRaw)
        let unitText = cleanedRaw.isEmpty ? "" : pt.unit.trimmingCharacters(in: .whitespacesAndNewlines)
        let copyText = unitText.isEmpty ? numberText : "\(numberText) \(unitText)"
        let resolvedTitle = historyTitle(for: pt, groupPrefix: groupPrefix)

        return Button {
            Haptics.selection()
            handleParamTap(pt, historyTitle: resolvedTitle)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(pt.name)
                    .font(.caption2)
                    .foregroundColor(C.sub)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Spacer(minLength: 0)
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Text(numberText)
                        .font(.system(size: 15, weight: .bold).monospacedDigit())
                        .foregroundColor(C.barAccent)
                        .lineLimit(1)
                        .minimumScaleFactor(0.78)
                    if !unitText.isEmpty {
                        Text(unitText)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(C.sub)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if authState.isAuthorized && pt.isWritableAO {
                        Image(systemName: "pencil")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundColor(C.barAccent.opacity(0.75))
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 58, maxHeight: .infinity, alignment: .topLeading)
            .background(C.surface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(colorScheme == .dark ? C.cardHairline : C.controlBorder.opacity(0.75), lineWidth: 0.7)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.98))
        .disabled(pendingWrite)
        .contextMenu {
            Button {
                UIPasteboard.general.string = "\(resolvedTitle)：\(copyText)"
                app.show("已复制读数")
            } label: {
                Label("复制当前读数", systemImage: "doc.on.doc")
            }
            Button {
                onTapHistory(pt.id, resolvedTitle, pt.unit, isControlSetpoint(pt))
            } label: {
                Label("查看历史曲线", systemImage: ProductionMonitoringScreen.chartCurveSymbol)
            }
        }
    }

    private func timeModeTile(_ sw: FuzzySwitchItem) -> some View {
        let isOn = sw.isOn
        let canInteract = (authState.isAuthorized && sw.isControllable) || !sw.runDiID.isEmpty
        let statusColor: Color = sw.isFault ? C.warnOrange : (isOn == true ? C.okGreen : (isOn == false ? C.dangerRed : C.sub))
        let cleanTitle = sw.title
            .replacingOccurrences(of: "时间模式", with: "")
            .replacingOccurrences(of: "定时模式", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return Button {
            Haptics.selection()
            handleSwitchTap(sw)
        } label: {
            HStack(spacing: 7) {
                ledDot(isOn: isOn, isFault: sw.isFault, size: 12)
                VStack(alignment: .leading, spacing: 1) {
                    Text(cleanTitle.isEmpty ? sw.title : cleanTitle)
                        .font(.caption.weight(.medium))
                        .foregroundColor(C.text)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Text(sw.isFault ? "故障" : (isOn == true ? "定时已投入" : (isOn == false ? "定时未投入" : "无状态")))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(statusColor)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 48, maxHeight: .infinity, alignment: .leading)
            .background(C.cardBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(isOn == true ? C.okGreen.opacity(0.45) : (colorScheme == .dark ? C.cardHairline : C.controlBorder.opacity(0.65)), lineWidth: isOn == true ? 1.0 : 0.65)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.98))
        .disabled(pendingWrite || !canInteract)
        .contextMenu {
            if !sw.runDiID.isEmpty {
                Button {
                    onTapHistory(sw.runDiID, sw.runDiName, "", true)
                } label: {
                    Label("查看历史曲线", systemImage: ProductionMonitoringScreen.chartCurveSymbol)
                }
            }
        }
    }

    private func ledDot(isOn: Bool?, isFault: Bool, size: CGFloat) -> some View {
        ScadaStatusLedDot(isOn: isOn, isFault: isFault, size: size)
    }

    private func handleSwitchTap(_ sw: FuzzySwitchItem) {
        if authState.isAuthorized && sw.isControllable {
            activeControlAlert = .switchToggle(sw)
        } else if !sw.runDiID.isEmpty {
            onTapHistory(sw.runDiID, sw.runDiName, "", true)
        } else {
            app.show("当前设备无控制权限", style: .warning)
        }
    }

    private func handleParamTap(_ pt: FuzzyNumericItem, historyTitle: String) {
        if authState.isAuthorized && pt.isWritableAO {
            presentNumericInputAlert(for: pt)
        } else {
            onTapHistory(pt.id, historyTitle, pt.unit, isControlSetpoint(pt))
        }
    }

    @MainActor
    private func presentNumericInputAlert(for pt: FuzzyNumericItem) {
        let activeScenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
        let candidateWindow = activeScenes
            .flatMap(\.windows)
            .first { $0.isKeyWindow && $0.windowLevel == .normal && $0.rootViewController != nil }
            ?? activeScenes
                .flatMap(\.windows)
                .first { $0.windowLevel == .normal && !$0.isHidden && $0.rootViewController != nil }
        guard var top = candidateWindow?.rootViewController else {
            return
        }
        while let presented = top.presentedViewController {
            top = presented
        }
        let unitSuffix = pt.unit.isEmpty ? "" : " \(pt.unit)"
        let alert = UIAlertController(
            title: "修改「\(pt.name)」",
            message: "当前值：\(pt.rawValue.isEmpty ? "—" : pt.rawValue)\(unitSuffix)",
            preferredStyle: .alert
        )
        alert.addTextField { tf in
            tf.placeholder = "输入新数值"
            tf.text = pt.rawValue
            tf.keyboardType = .decimalPad
            tf.clearButtonMode = .whileEditing
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "下一步", style: .default) { _ in
            let raw = alert.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !raw.isEmpty, let num = SCADALimitStore.parseNumericValue(raw), num.isFinite else {
                app.show("请输入有效数值", style: .warning)
                return
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 180_000_000)
                activeControlAlert = .numericEdit(pt, raw)
            }
        })
        top.present(alert, animated: true)
    }

    private func toggleSwitch(_ sw: FuzzySwitchItem) async {
        pendingWrite = true
        defer { pendingWrite = false }
        let oldVal = sw.isOn == true ? "1" : "0"
        let newVal = sw.isOn == true ? "0" : "1"
        do {
            try await FuzzyControlService.publishControl(
                unitId: unitId,
                mpid: sw.startDoID,
                bizType: sw.startDoBizType,
                rate: sw.startDoRate,
                directType: sw.startDoDirectType,
                oldValue: oldVal,
                newValue: newVal
            )
            Haptics.success()
            app.show("已下发指令：\(sw.title)")
            await onRefreshAfterWrite()
        } catch {
            app.show(error.localizedDescription, style: .error)
        }
    }

    private func updateNumericPoint(_ pt: FuzzyNumericItem, newValue: String) async {
        pendingWrite = true
        defer { pendingWrite = false }
        do {
            try await FuzzyControlService.publishControl(
                unitId: unitId,
                mpid: pt.id,
                bizType: pt.bizType,
                rate: pt.rate,
                directType: pt.directType,
                oldValue: pt.rawValue,
                newValue: newValue
            )
            Haptics.success()
            app.show("已修改「\(pt.name)」为 \(newValue) \(pt.unit)")
            await onRefreshAfterWrite()
        } catch {
            app.show(error.localizedDescription, style: .error)
        }
    }
}
