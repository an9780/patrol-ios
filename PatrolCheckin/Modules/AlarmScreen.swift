import AudioToolbox
import SwiftUI
import UIKit

// MARK: - 报警列表（严格照 res/layout/item_alarm.xml 还原）

struct AlarmParsedRecord: Sendable {
    let key: String
    let id: String
    let status: String
    let alarmLevel: String
    let categoryName: String
    let displayTime: String
    let sectionName: String
    let desc: String
    let pointID: String
    let pointName: String
    let recoverTime: String
    let confirmUserRaw: String
    let plantHint: String
    let unitIDHints: [String]

    nonisolated static func parse(_ d: [String: Any]) -> AlarmParsedRecord {
        let key = AlarmStore.alarmKey(d)
        let id = Net.str(d, "id")
        let status = Net.str(d, "status")
        let alarmLevel = Net.str(d, "alarmLevel")
        let categoryName = AlarmStore.categoryDisplayName(d)
        let displayTime = AlarmStore.displayTime(d)
        let sectionName = AlarmStore.resolveSectionName(d)
        let desc = Net.str(d, "describe").isEmpty ? Net.str(d, "content") : Net.str(d, "describe")
        let pointID: String = {
            for k in ["mpointId", "mPointId", "pointId", "measurePointId"] {
                let v = Net.str(d, k).trimmingCharacters(in: .whitespacesAndNewlines)
                if !v.isEmpty && v.lowercased() != "null" { return v }
            }
            let mp = Net.dict(d["mPoint"])
            let nested = Net.str(mp, "id").trimmingCharacters(in: .whitespacesAndNewlines)
            return nested.lowercased() == "null" ? "" : nested
        }()
        let pointName: String = {
            var rawName = ""
            for k in ["mpointName", "mPointName", "parmname", "pointName"] {
                let v = Net.str(d, k).trimmingCharacters(in: .whitespacesAndNewlines)
                if !v.isEmpty && v.lowercased() != "null" {
                    rawName = v
                    break
                }
            }
            if rawName.isEmpty {
                let mp = Net.dict(d["mPoint"])
                rawName = Net.str(mp, "parmname").trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let normalized = rawName.replacingOccurrences(of: "入水", with: "进水")
            if normalized.isEmpty { return "报警测点" }
            let secNorm = sectionName.replacingOccurrences(of: "入水", with: "进水")
            let inflowTokens = ["进水", "原水", "进厂", "粗格栅", "细格栅", "调节池", "提升泵"]
            let outflowTokens = ["出水", "排口", "排放", "总排", "尾水", "外排"]
            let nameHasDir = inflowTokens.contains { normalized.contains($0) } || outflowTokens.contains { normalized.contains($0) }
            if !nameHasDir && !secNorm.isEmpty {
                let secIn = inflowTokens.contains { secNorm.contains($0) }
                let secOut = outflowTokens.contains { secNorm.contains($0) }
                if secIn && !secOut { return "进水" + normalized }
                if secOut && !secIn { return "出水" + normalized }
            }
            return normalized
        }()
        let recoverTime: String = {
            for k in ["recoverTime", "recoveryTime", "endTime", "cancelTime"] {
                let v = Net.str(d, k).replacingOccurrences(of: "T", with: " ")
                if !v.isEmpty && !v.hasPrefix("1900-") { return String(v.prefix(16)) }
            }
            return ""
        }()
        let confirmUserRaw: String = {
            for k in ["confirmUserName", "confirmUser", "dealUserName"] {
                let raw = Net.str(d, k)
                if !raw.isEmpty { return raw }
            }
            return ""
        }()
        let directPlant = AlarmStore.resolvePlantName(
            d,
            orgUnits: [],
            fallbackPlantName: "",
            isAggregateUnit: true,
            unitNamesByID: nil
        )
        var unitIDs: [String] = []
        for dictKey in ["unit", "company"] {
            let nested = Net.dict(d[dictKey])
            let nid = PlantReadingValue.clean(Net.str(nested, "id"))
            if !nid.isEmpty { unitIDs.append(nid) }
        }
        let mp = Net.dict(d["mPoint"])
        if !mp.isEmpty {
            for k in ["unitId", "companyId", "bizId", "bizid", "unit_id", "company_id"] {
                let v = PlantReadingValue.clean(Net.str(mp, k))
                if !v.isEmpty { unitIDs.append(v) }
            }
        }
        if Net.dict(d["unit"]).isEmpty {
            let rawU = PlantReadingValue.clean(Net.str(d, "unit"))
            if !rawU.isEmpty { unitIDs.append(rawU) }
        }
        for k in ["unitId", "unit_id", "companyId", "company_id", "orgId", "bizId", "bizid"] {
            let v = PlantReadingValue.clean(Net.str(d, k))
            if !v.isEmpty { unitIDs.append(v) }
        }
        return AlarmParsedRecord(
            key: key,
            id: id,
            status: status,
            alarmLevel: alarmLevel,
            categoryName: categoryName,
            displayTime: displayTime,
            sectionName: sectionName,
            desc: desc,
            pointID: pointID,
            pointName: pointName,
            recoverTime: recoverTime,
            confirmUserRaw: confirmUserRaw,
            plantHint: directPlant,
            unitIDHints: unitIDs
        )
    }

    nonisolated func resolvedPlant(unitLookup: [String: String], fallbackPlantName: String, isAggregateUnit: Bool) -> String {
        if !plantHint.isEmpty { return plantHint }
        for uid in unitIDHints {
            if let hit = unitLookup[uid], !hit.isEmpty { return hit }
        }
        if !isAggregateUnit {
            let clean = fallbackPlantName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty && clean != "正在加载…" { return clean }
        }
        return ""
    }
}

@MainActor
final class AlarmStore: ObservableObject {
    @Published var rows: [[String: Any]] = []
    @Published private(set) var parsedRecords: [AlarmParsedRecord] = []
    @Published var loading = false
    @Published private(set) var isRefreshing = false
    @Published private(set) var loadingMore = false
    @Published var error: String?
    @Published private(set) var lastFailedWasNextPage = false
    @Published private(set) var hasMore = false
    @Published private(set) var updatedAt: Date?
    private var page = 0
    private var requestNumber = 0
    private var filters: [String: String] = [:]
    private var coreFilters: [String: String] = [:]
    private var lastEndTime: String = ""
    private var knownAlarmKeys: Set<String> = []
    private var loadedRowKeys: Set<String> = []
    private var seeded = false
    private let pageSize = 30
    private var currentUnit = ""
    private var currentDefaultCacheKey = ""
    private var isDefaultQuery = false

    var loadedPageCount: Int { page }

    nonisolated static func displayTime(_ row: [String: Any]) -> String {
        let primary = Net.str(row, "alarmTime")
        let raw = primary.isEmpty ? Net.str(row, "insdt") : primary
        return raw.replacingOccurrences(of: "T", with: " ")
    }

    nonisolated static func alarmKey(_ row: [String: Any]) -> String {
        let id = Net.str(row, "id").trimmingCharacters(in: .whitespacesAndNewlines)
        if !id.isEmpty { return id }
        let time = displayTime(row)
        let desc = Net.str(row, "describe").isEmpty ? Net.str(row, "content") : Net.str(row, "describe")
        return "\(time)|\(desc)"
    }

    nonisolated private static func looksLikeOpaqueID(_ value: String) -> Bool {
        let stripped = value.replacingOccurrences(of: "-", with: "")
        guard !stripped.isEmpty else { return true }
        if stripped.unicodeScalars.allSatisfy({ $0.isASCII && $0.value >= 48 && $0.value <= 57 }) {
            return true
        }
        guard stripped.count >= 24 else { return false }
        return stripped.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (
                (scalar.value >= 48 && scalar.value <= 57) ||
                (scalar.value >= 65 && scalar.value <= 90) ||
                (scalar.value >= 97 && scalar.value <= 122)
            )
        }
    }

    nonisolated static func resolvePlantName(
        _ row: [String: Any],
        orgUnits: [OrgUnit],
        fallbackPlantName: String,
        isAggregateUnit: Bool,
        unitNamesByID: [String: String]? = nil
    ) -> String {
        func clean(_ value: String) -> String {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            let low = trimmed.lowercased()
            return (low == "null" || low == "<null>") ? "" : trimmed
        }
        func lookupUnit(_ uid: String) -> String? {
            guard !uid.isEmpty else { return nil }
            if let dict = unitNamesByID, let hit = dict[uid] { return hit }
            return orgUnits.first(where: { $0.id == uid })?.name
        }
        for key in ["unitName", "companyName", "bizName", "plantName"] {
            let v = clean(Net.str(row, key))
            if !v.isEmpty && !looksLikeOpaqueID(v) { return v }
        }
        for dictKey in ["unit", "company"] {
            let nested = Net.dict(row[dictKey])
            if !nested.isEmpty {
                for key in ["name", "unitName", "companyName", "sname", "label", "title"] {
                    let v = clean(Net.str(nested, key))
                    if !v.isEmpty && !looksLikeOpaqueID(v) { return v }
                }
                if let matched = lookupUnit(clean(Net.str(nested, "id"))) {
                    return matched
                }
            }
        }
        let mPointDict = Net.dict(row["mPoint"])
        if !mPointDict.isEmpty {
            for key in ["unitName", "companyName", "bizName"] {
                let v = clean(Net.str(mPointDict, key))
                if !v.isEmpty && !looksLikeOpaqueID(v) { return v }
            }
            for key in ["unitId", "companyId", "bizId", "bizid", "unit_id", "company_id"] {
                if let matched = lookupUnit(clean(Net.str(mPointDict, key))) {
                    return matched
                }
            }
        }
        if Net.dict(row["unit"]).isEmpty {
            let rawUnit = clean(Net.str(row, "unit"))
            if !rawUnit.isEmpty {
                if let matched = lookupUnit(rawUnit) {
                    return matched
                }
                if !looksLikeOpaqueID(rawUnit) {
                    return rawUnit
                }
            }
        }
        for key in ["unitId", "unit_id", "companyId", "company_id", "orgId", "bizId", "bizid"] {
            if let matched = lookupUnit(clean(Net.str(row, key))) {
                return matched
            }
        }
        if !isAggregateUnit {
            let fallback = clean(fallbackPlantName)
            if !fallback.isEmpty && fallback != "正在加载…" {
                return fallback
            }
        }
        return ""
    }

    nonisolated static func resolveSectionName(_ row: [String: Any]) -> String {
        func clean(_ value: String) -> String {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            let low = trimmed.lowercased()
            return (low == "null" || low == "<null>") ? "" : trimmed
        }
        let secDict = Net.dict(row["processSection"])
        if !secDict.isEmpty {
            for key in ["name", "sname", "label", "title"] {
                let v = clean(Net.str(secDict, key))
                if !v.isEmpty { return v }
            }
        }
        for key in ["processSectionName", "pSectionName", "sectionName", "processSection"] {
            if row[key] is [String: Any] { continue }
            let v = clean(Net.str(row, key))
            if !v.isEmpty { return v }
        }
        return ""
    }

    nonisolated static func categoryDisplayName(_ row: [String: Any]) -> String {
        func clean(_ value: String) -> String {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            let low = trimmed.lowercased()
            return (low == "null" || low == "<null>") ? "" : trimmed
        }
        let levelOne = clean(Net.str(row, "alarmTypeLv1"))
        let code = levelOne.isEmpty ? clean(Net.str(row, "alarmType")) : levelOne
        switch code.lowercased() {
        case "": return ""
        case "pro": return "水质水量"
        case "change": return "关键设备"
        case "unchange": return "断流/数据不变"
        case "camera": return "安防"
        case "commu": return "通讯"
        case "offline": return "离线报警"
        default: return code
        }
    }

    private static let dateTimeFormatter: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "Asia/Shanghai")
        format.dateFormat = "yyyy-MM-dd HH:mm"
        return format
    }()

    func load(unit: String, start: Date, end: Date, query: String, level: String, category: String) async {
        guard DateRangeBar.calendar.compare(start, to: end, toGranularity: .minute) != .orderedDescending else {
            requestNumber += 1
            loading = false
            loadingMore = false
            lastFailedWasNextPage = false
            error = "开始时间应早于结束时间"
            return
        }
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let format = Self.dateTimeFormatter
        let nextEddt = format.string(from: end) + ":59"
        let nextCore = ["unitId": unit, "rows": String(pageSize), "sort": "insdt", "order": "desc",
                        "stdt": format.string(from: start) + ":00",
                        "alarmLevel": level, "alarmType": category, "subscription": "",
                        "describe": trimmedQuery]
        var nextFilters = nextCore
        nextFilters["eddt"] = nextEddt
        let defaultScope = trimmedQuery.isEmpty && level.isEmpty && category.isEmpty
        let startDay = String(nextCore["stdt"]?.prefix(10) ?? "")
        let endDay = String(nextEddt.prefix(10))
        let cacheKey = defaultScope && !unit.isEmpty ? "alarm_p1_v2|\(unit)|\(startDay)|\(endDay)" : ""
        currentUnit = unit
        isDefaultQuery = defaultScope
        currentDefaultCacheKey = cacheKey
        let isForwardSlideOnly = (coreFilters == nextCore && !lastEndTime.isEmpty && nextEddt >= lastEndTime)
        if filters != nextFilters {
            filters = nextFilters
            coreFilters = nextCore
            lastEndTime = nextEddt
            if !isForwardSlideOnly {
                page = 0
                rows = []
                parsedRecords = []
                loadedRowKeys = []
                hasMore = false
                updatedAt = nil
                knownAlarmKeys = []
                seeded = false
            }
        }
        requestNumber += 1
        let req = requestNumber
        if !cacheKey.isEmpty && rows.isEmpty {
            await hydrateDefaultPage1FromDisk(cacheKey: cacheKey, request: req)
        }
        guard !Task.isCancelled, requestNumber == req else { return }
        await loadPage(1, request: req)
    }

    private func hydrateDefaultPage1FromDisk(cacheKey: String, request: Int) async {
        guard let hit = await DiskSWRCache.shared.loadRawData(
            namespace: DiskSWRCache.currentNamespace(),
            key: cacheKey,
            freshTTL: 30,
            maxStaleTTL: 24 * 3600
        ) else { return }
        guard !Task.isCancelled, requestNumber == request, rows.isEmpty else { return }
        let parsed: ([[String: Any]], [AlarmParsedRecord], Set<String>)? = await Task.detached(priority: .userInitiated) {
            guard let obj = try? JSONSerialization.jsonObject(with: hit.value),
                  let rawRows = Net.objectRows(obj) else { return nil }
            var seen = Set<String>()
            var kept: [[String: Any]] = []
            var recs: [AlarmParsedRecord] = []
            kept.reserveCapacity(rawRows.count)
            recs.reserveCapacity(rawRows.count)
            for item in rawRows {
                let rec = AlarmParsedRecord.parse(item)
                if rec.key.isEmpty || rec.key == "|" || seen.insert(rec.key).inserted {
                    kept.append(item)
                    recs.append(rec)
                }
            }
            return (kept, recs, seen)
        }.value
        guard !Task.isCancelled, let (kept, recs, seen) = parsed, requestNumber == request, rows.isEmpty else { return }
        rows = kept
        parsedRecords = recs
        loadedRowKeys = seen
        knownAlarmKeys.formUnion(seen)
        updatedAt = hit.savedAt
    }

    func markConfirmed(id: String) {
        if let index = rows.firstIndex(where: { Net.str($0, "id") == id && Net.str($0, "status") == "0" }) {
            rows[index]["status"] = "1"
            if index < parsedRecords.count {
                parsedRecords[index] = AlarmParsedRecord.parse(rows[index])
            }
            if isDefaultQuery && !currentDefaultCacheKey.isEmpty {
                let page1Rows = Array(rows.prefix(pageSize))
                if JSONSerialization.isValidJSONObject(page1Rows),
                   let data = try? JSONSerialization.data(withJSONObject: page1Rows) {
                    DiskSWRCache.shared.saveRawData(
                        data,
                        namespace: DiskSWRCache.currentNamespace(),
                        key: currentDefaultCacheKey
                    )
                }
            }
        }
    }

    func loadMore() async {
        guard hasMore, !loading, !loadingMore else { return }
        requestNumber += 1
        await loadPage(page + 1, request: requestNumber)
    }

    private func loadPage(_ nextPage: Int, request: Int) async {
        guard !Task.isCancelled, requestNumber == request else { return }
        var parameters = filters
        parameters["page"] = String(nextPage)
        let quietHydrated = (nextPage == 1 && !rows.isEmpty)
        if quietHydrated {
            isRefreshing = true
        } else {
            loading = true
        }
        if nextPage > 1 { loadingMore = true }
        error = nil
        lastFailedWasNextPage = false
        defer {
            if requestNumber == request {
                loading = false
                loadingMore = false
                isRefreshing = false
            }
        }
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_DataCenter/work/scadaAlarm/getAlarmListByCache.do", parameters)
            try Task.checkCancellation()
            guard requestNumber == request else { return }
            let root = Net.dict(raw)
            let result = Net.dict(root["result"])
            let payload: Any = result["list"] ?? result["rows"] ?? root["rows"] ?? root["list"] ?? raw
            guard let received = Net.objectRows(payload) else {
                throw APIError.message(Net.message(raw, fallback: "未获取到报警记录列表"))
            }
            let existingKeys = nextPage == 1 ? Set<String>() : loadedRowKeys
            let count = Net.optionalInt(result, "total") ?? Net.optionalInt(root, "total")
            let (filteredRows, filteredRecs, nextKeys): ([[String: Any]], [AlarmParsedRecord], Set<String>) = await Task.detached(priority: .userInitiated) {
                var seen = existingKeys
                var outRows: [[String: Any]] = []
                var outRecs: [AlarmParsedRecord] = []
                outRows.reserveCapacity(received.count)
                outRecs.reserveCapacity(received.count)
                for item in received {
                    let rec = AlarmParsedRecord.parse(item)
                    if rec.key.isEmpty || rec.key == "|" || seen.insert(rec.key).inserted {
                        outRows.append(item)
                        outRecs.append(rec)
                    }
                }
                return (outRows, outRecs, seen)
            }.value
            try Task.checkCancellation()
            guard requestNumber == request else { return }
            if nextPage == 1 {
                rows = filteredRows
                parsedRecords = filteredRecs
                loadedRowKeys = nextKeys
                updatedAt = Date()
                notifyIfNewAlarms(filteredRecs)
                if isDefaultQuery && !currentDefaultCacheKey.isEmpty,
                   JSONSerialization.isValidJSONObject(filteredRows),
                   let data = try? JSONSerialization.data(withJSONObject: filteredRows) {
                    DiskSWRCache.shared.saveRawData(
                        data,
                        namespace: DiskSWRCache.currentNamespace(),
                        key: currentDefaultCacheKey
                    )
                }
            } else {
                rows.append(contentsOf: filteredRows)
                parsedRecords.append(contentsOf: filteredRecs)
                loadedRowKeys = nextKeys
            }
            page = nextPage
            if let count, count > 0 {
                hasMore = !received.isEmpty && nextPage * pageSize < count
            } else {
                hasMore = received.count == pageSize
            }
            lastFailedWasNextPage = false
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && requestNumber == request {
                self.error = error.localizedDescription
                self.lastFailedWasNextPage = nextPage > 1
            }
        }
    }

    private func notifyIfNewAlarms(_ received: [AlarmParsedRecord]) {
        let keys = Set(received.map(\.key).filter { !$0.isEmpty && $0 != "|" })
        defer {
            knownAlarmKeys.formUnion(keys)
            seeded = true
        }
        guard seeded else { return }
        AlarmHiddenStore.shared.syncNamespaceIfNeeded()
        let hasNewUnconfirmed = received.contains { rec in
            guard rec.status == "0" else { return false }
            guard !rec.key.isEmpty && rec.key != "|" else { return false }
            return !knownAlarmKeys.contains(rec.key) && !AlarmHiddenStore.shared.isHidden(rec.key)
        }
        let soundEnabled = UserDefaults.standard.object(forKey: "alarmSoundEnabled") as? Bool ?? true
        if hasNewUnconfirmed && soundEnabled {
            AudioServicesPlaySystemSound(1007)
        }
    }
}

/// Persists locally deleted/hidden SCADA alarm records per server & account across app restarts
/// (backend `scadaAlarm` is a compliance audit log with no server-side delete endpoint).
@MainActor
final class AlarmHiddenStore: ObservableObject {
    static let shared = AlarmHiddenStore()

    @Published private(set) var hiddenKeys: [String] = [] {
        didSet { hiddenSet = Set(hiddenKeys) }
    }
    private(set) var hiddenSet: Set<String> = []

    private let defaults: UserDefaults
    private let namespaceProvider: @MainActor () -> String
    private let maxEntries = 500
    private var loadedNamespace: String = ""

    init(
        defaults: UserDefaults = .standard,
        namespaceProvider: (@MainActor () -> String)? = nil
    ) {
        self.defaults = defaults
        self.namespaceProvider = namespaceProvider ?? {
            "com.patrol.checkin.hiddenAlarms.\(Net.server).\(Net.shared.userid)"
        }
        syncNamespaceIfNeeded()
    }

    var hiddenCount: Int {
        hiddenKeys.count
    }

    private var hasValidNamespace: Bool {
        !loadedNamespace.isEmpty && !loadedNamespace.hasSuffix(".")
    }

    func syncNamespaceIfNeeded() {
        let ns = namespaceProvider()
        guard ns != loadedNamespace else { return }
        loadedNamespace = ns
        guard hasValidNamespace else {
            hiddenKeys = []
            return
        }
        hiddenKeys = defaults.stringArray(forKey: ns) ?? []
    }

    func isHidden(_ key: String) -> Bool {
        syncNamespaceIfNeeded()
        guard hasValidNamespace, !key.isEmpty else { return false }
        return hiddenSet.contains(key)
    }

    func hide(_ key: String) {
        hideMany([key])
    }

    func hideMany(_ keys: [String]) {
        syncNamespaceIfNeeded()
        guard hasValidNamespace else { return }
        var existing = hiddenSet
        var added = false
        for key in keys where !key.isEmpty {
            if existing.insert(key).inserted {
                hiddenKeys.append(key)
                added = true
            }
        }
        guard added else { return }
        if hiddenKeys.count > maxEntries {
            hiddenKeys.removeFirst(hiddenKeys.count - maxEntries)
        }
        defaults.set(hiddenKeys, forKey: loadedNamespace)
    }

    func restore(_ keys: [String]) {
        syncNamespaceIfNeeded()
        guard hasValidNamespace else { return }
        let removeSet = Set(keys.filter { !$0.isEmpty })
        guard !removeSet.isEmpty else { return }
        let next = hiddenKeys.filter { !removeSet.contains($0) }
        guard next.count != hiddenKeys.count else { return }
        hiddenKeys = next
        if hiddenKeys.isEmpty {
            defaults.removeObject(forKey: loadedNamespace)
        } else {
            defaults.set(hiddenKeys, forKey: loadedNamespace)
        }
    }

    func restoreAll() {
        syncNamespaceIfNeeded()
        guard hasValidNamespace, !hiddenKeys.isEmpty else { return }
        hiddenKeys = []
        defaults.removeObject(forKey: loadedNamespace)
    }
}

struct AlarmScreen: View {
    private enum Category: String, CaseIterable, Identifiable {
        case all = "", water = "pro", equipment = "change", security = "camera", communication = "COMMU"
        var id: Self { self }
        var title: String {
            switch self {
            case .all: return "全部类别"
            case .water: return "水质水量"
            case .equipment: return "关键设备"
            case .security: return "安防"
            case .communication: return "通讯"
            }
        }
    }
    @EnvironmentObject var app: AppState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var store = AlarmStore()
    @ObservedObject private var hiddenStore = AlarmHiddenStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var draftQuery: String
    @State private var appliedQuery: String
    @State private var level = ""
    @State private var category = Category.all
    @State private var statusFilter = ""
    @State private var plantFilter = ""
    @State private var start = DateRangeBar.calendar.date(byAdding: .day, value: -7, to: Date()) ?? Date()
    @State private var end = Date()
    @State private var pendingAlert: AlarmAlert?
    @State private var confirmingIDs: Set<String> = []
    @State private var postConfirmReloadTask: Task<Void, Never>?
    @State private var confirmationError: String?
    @State private var lastFailedConfirmID: String?
    @State private var lastLoadedKey = ""
    @State private var selectedPoint: AlarmPointTarget?
    @State private var isScreenVisible = false
    @State private var pendingForegroundReload = false

    private static var chartCurveSymbol: String {
        if #available(iOS 16.0, *) { return "chart.xyaxis.line" }
        return "chart.line.uptrend.xyaxis"
    }

    init(initialQuery: String = "") {
        let trimmed = initialQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        _draftQuery = State(initialValue: trimmed)
        _appliedQuery = State(initialValue: trimmed)
    }

    private struct AlarmPointTarget: Identifiable {
        let id = UUID()
        let pointID: String
        let name: String
        let plantID: String?
        let plantName: String?
    }

    private enum AlarmAlert {
        case confirm(id: String)
        case deleteSingle(key: String)
        case clearResolved(keys: [String])
    }

    private func categoryName(_ row: [String: Any]) -> String {
        AlarmStore.categoryDisplayName(row)
    }

    private struct AlarmRowItem: Identifiable {
        let id: String
        let index: Int
        let key: String
        let plantName: String
        let record: AlarmParsedRecord
    }

    private struct AlarmSnapshot {
        let items: [AlarmRowItem]
        let totalVisibleCount: Int
        let unconfirmedCount: Int
        let confirmedCount: Int
        let resolvedCount: Int
        let plantCounts: [(name: String, count: Int)]
        let resolvedKeys: [String]
        let hiddenInLoadedKeys: [String]
        var hiddenInLoadedCount: Int { hiddenInLoadedKeys.count }
    }

    private func computeSnapshot(unitLookup: [String: String]) -> AlarmSnapshot {
        let hidden = hiddenStore.hiddenSet
        var items: [AlarmRowItem] = []
        var totalVisible = 0
        var unconfirmed = 0
        var confirmed = 0
        var resolved = 0
        var plantBuckets: [String: Int] = [:]
        var plantOrder: [String] = []
        var resolvedKeys: [String] = []
        var hiddenInLoadedKeys: [String] = []
        var seen = Set<String>()
        for rec in store.parsedRecords {
            let key = rec.key
            if !key.isEmpty && hidden.contains(key) {
                hiddenInLoadedKeys.append(key)
                continue
            }
            let plantTitle = rec.resolvedPlant(
                unitLookup: unitLookup,
                fallbackPlantName: app.unitName,
                isAggregateUnit: app.isAggregateUnit
            )
            if !plantTitle.isEmpty {
                if plantBuckets[plantTitle] == nil { plantOrder.append(plantTitle) }
                plantBuckets[plantTitle, default: 0] += 1
            }
            if !plantFilter.isEmpty && plantTitle != plantFilter {
                continue
            }
            totalVisible += 1
            let status = rec.status
            if status == "0" { unconfirmed += 1 }
            else if status == "1" { confirmed += 1 }
            else if status == "2" {
                resolved += 1
                if !key.isEmpty && key != "|" { resolvedKeys.append(key) }
            }
            if statusFilter.isEmpty || status == statusFilter {
                let idx = items.count
                let base = rec.id.isEmpty ? "alarm-\(rec.displayTime)-\(idx)" : rec.id
                let uniqueID = seen.insert(base).inserted ? base : "\(base)-\(idx)"
                items.append(AlarmRowItem(id: uniqueID, index: idx, key: key, plantName: plantTitle, record: rec))
            }
        }
        let plantCounts = plantOrder.map { ($0, plantBuckets[$0] ?? 0) }
        return AlarmSnapshot(
            items: items,
            totalVisibleCount: totalVisible,
            unconfirmedCount: unconfirmed,
            confirmedCount: confirmed,
            resolvedCount: resolved,
            plantCounts: plantCounts,
            resolvedKeys: resolvedKeys,
            hiddenInLoadedKeys: hiddenInLoadedKeys
        )
    }

    private func reload() async {
        confirmationError = nil
        lastFailedConfirmID = nil
        let effectiveEnd = DateRangeBar.calendar.isDateInToday(end) ? max(end, Date()) : end
        await store.load(unit: app.unit, start: start, end: effectiveEnd, query: appliedQuery, level: level,
                         category: category.rawValue)
    }

    var body: some View {
        let unitLookup = Dictionary(app.orgUnits.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let snapshot = computeSnapshot(unitLookup: unitLookup)
        let compactHeaderFilters = dynamicTypeSize >= .xLarge
        return VStack(spacing: 0) {
            SearchBlueHeader(
                placeholder: "按测点或报警内容搜索",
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
            DateRangeBar(start: $start, end: $end, includesTime: true)

            Group {
                if compactHeaderFilters {
                    VStack(spacing: 6) {
                        if app.orgUnits.count > 1 {
                            plantMenuButton(fullWidth: true)
                        }
                        HStack(spacing: 6) {
                            categoryPicker
                            levelPicker
                        }
                    }
                } else {
                    HStack(spacing: 6) {
                        if app.orgUnits.count > 1 {
                            plantMenuButton(fullWidth: false)
                        }
                        categoryPicker
                        levelPicker
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 6)

            // Live KPI status summary & clickable quick-filter strip (replaces cramped 4-segment overflow on 375pt)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    statusKpiChip(title: "全部", count: snapshot.totalVisibleCount, tag: "", tint: C.barAccent)
                    statusKpiChip(title: "报警中", count: snapshot.unconfirmedCount, tag: "0", tint: C.dangerRed)
                    statusKpiChip(title: "已确认", count: snapshot.confirmedCount, tag: "1", tint: C.barAccent)
                    statusKpiChip(title: "已恢复", count: snapshot.resolvedCount, tag: "2", tint: C.okGreen)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 2)
            }
            .padding(.bottom, 5)

            // Multi-plant quick filter bar when viewing aggregate org with alarms from >= 2 plants
            if app.isAggregateUnit && snapshot.plantCounts.count >= 2 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        plantFilterChip(title: "全部厂区", count: snapshot.plantCounts.reduce(0) { $0 + $1.count }, selected: plantFilter.isEmpty) {
                            plantFilter = ""
                        }
                        ForEach(snapshot.plantCounts, id: \.name) { item in
                            plantFilterChip(title: item.name, count: item.count, selected: plantFilter == item.name) {
                                plantFilter = (plantFilter == item.name) ? "" : item.name
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 2)
                }
                .padding(.bottom, 5)
            }

            let resolvedKeys = snapshot.resolvedKeys
            let hiddenTotal = hiddenStore.hiddenCount
            let showInitialLoading = store.loading && store.updatedAt == nil && store.rows.isEmpty
            let items = snapshot.items
            if !items.isEmpty && (!resolvedKeys.isEmpty || hiddenTotal > 0) {
                HStack(spacing: 8) {
                    if hiddenTotal > 0 {
                        HStack(spacing: 4) {
                            Text(snapshot.hiddenInLoadedCount > 0 ? "本页已删 \(snapshot.hiddenInLoadedCount) 条" : "本机已删 \(hiddenTotal) 条")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                            Button("恢复") {
                                Haptics.selection()
                                let restoreAction = {
                                    if !snapshot.hiddenInLoadedKeys.isEmpty {
                                        hiddenStore.restore(snapshot.hiddenInLoadedKeys)
                                    } else {
                                        hiddenStore.restoreAll()
                                    }
                                }
                                if reduceMotion { restoreAction() } else { withAnimation(.easeOut(duration: 0.18)) { restoreAction() } }
                                app.show(snapshot.hiddenInLoadedKeys.isEmpty ? "已恢复全部已删报警记录" : "已恢复本页删除的报警记录")
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(C.barAccent)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                    }
                    Spacer()
                    if !resolvedKeys.isEmpty {
                        Button {
                            Haptics.selection()
                            pendingAlert = .clearResolved(keys: resolvedKeys)
                        } label: {
                            Label("清理已恢复 (\(resolvedKeys.count))", systemImage: "trash")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color(uiColor: .secondarySystemFill), in: Capsule())
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 4)
            }
            if let error = store.error, !store.rows.isEmpty, !store.lastFailedWasNextPage {
                HStack(spacing: 8) {
                    Text(error).font(.footnote).foregroundColor(C.dangerRed).lineLimit(2)
                    Spacer(minLength: 4)
                    Button("重新加载") { Task { await reload() } }
                        .font(.caption.weight(.semibold))
                        .foregroundColor(C.barAccent)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 2)
            }
            if let confirmationError {
                HStack(spacing: 8) {
                    Text(confirmationError).font(.footnote).foregroundStyle(C.dangerRed).lineLimit(2)
                    Spacer(minLength: 4)
                    if let failedID = lastFailedConfirmID {
                        Button("重试") {
                            Task { await confirmAlarm(failedID) }
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundColor(C.barAccent)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    Button {
                        self.confirmationError = nil
                        self.lastFailedConfirmID = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭错误提示")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 2)
            }
            PullRefreshScrollView(updatedAt: store.updatedAt,
                                  centerShortContent: !showInitialLoading && items.isEmpty,
                                  refresh: { await reload() }) {
                if showInitialLoading {
                    WorkOrderSkeletonList()
                } else if items.isEmpty {
                    let emptyMessage: String = {
                        if let err = store.error { return err }
                        if !store.rows.isEmpty && snapshot.hiddenInLoadedCount > 0 && statusFilter.isEmpty && plantFilter.isEmpty {
                            return store.hasMore ? "当前已加载的报警记录均已清理，可继续加载更多" : "当前查询结果已全部清理"
                        }
                        if !plantFilter.isEmpty {
                            return "厂区「\(plantFilter)」当前筛选条件下暂无报警记录"
                        }
                        if statusFilter.isEmpty { return "暂无报警记录" }
                        return store.hasMore ? "当前已加载记录中暂无该状态报警" : "当前状态下暂无报警记录"
                    }()
                    VStack(spacing: 12) {
                        EmptyHint(
                            text: emptyMessage,
                            systemImage: store.error != nil ? "exclamationmark.triangle" : "bell.slash",
                            isError: store.error != nil,
                            actionTitle: store.error != nil ? "重试" : (!plantFilter.isEmpty ? "查看全部厂区" : nil),
                            action: store.error != nil ? { Task { await reload() } } : (!plantFilter.isEmpty ? { plantFilter = "" } : nil)
                        )
                        if store.error == nil {
                            HStack(spacing: 10) {
                                if store.hasMore {
                                    Button((store.loading || store.loadingMore) ? "加载中…" : "继续加载更多") {
                                        Task { await store.loadMore() }
                                    }
                                    .buttonStyle(.bordered)
                                    .tint(C.barAccent)
                                    .disabled(store.loading || store.loadingMore)
                                }
                                if snapshot.hiddenInLoadedCount > 0 || hiddenTotal > 0 {
                                    Button("恢复已删") {
                                        Haptics.selection()
                                        let restoreAction = {
                                            if !snapshot.hiddenInLoadedKeys.isEmpty {
                                                hiddenStore.restore(snapshot.hiddenInLoadedKeys)
                                            } else {
                                                hiddenStore.restoreAll()
                                            }
                                        }
                                        if reduceMotion { restoreAction() } else { withAnimation(.easeOut(duration: 0.18)) { restoreAction() } }
                                        app.show(snapshot.hiddenInLoadedKeys.isEmpty ? "已恢复全部已删报警记录" : "已恢复本页删除的报警记录")
                                    }
                                    .buttonStyle(.bordered)
                                    .tint(C.barAccent)
                                }
                            }
                        }
                    }
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(items) { item in
                            alarmRow(item.record, resolvedPlantName: item.plantName)
                                .onAppear {
                                    if store.hasMore && !store.loading && store.error == nil && item.index >= items.count - 3 {
                                        Task { await store.loadMore() }
                                    }
                                }
                        }
                        ListPaginationFooter(
                            loadingMore: store.loadingMore,
                            hasMore: store.hasMore,
                            error: (store.rows.isEmpty || !store.lastFailedWasNextPage) ? nil : store.error,
                            count: items.count,
                            itemUnit: "条报警",
                            onLoadMore: { Task { await store.loadMore() } }
                        )
                    }
                }
            }
            .softScrollEdges(.vertical)
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .dismissKeyboardOnDrag()
        .push(item: $selectedPoint) { target in
            PointHistoryScreen(
                pointId: target.pointID,
                pointName: target.name,
                plantId: target.plantID,
                plantName: target.plantName
            )
            .environmentObject(app)
            .hideTabBar()
        }
        .onAppear {
            isScreenVisible = true
            hiddenStore.syncNamespaceIfNeeded()
            if pendingForegroundReload {
                pendingForegroundReload = false
                Task { await reload() }
            }
        }
        .onDisappear {
            isScreenVisible = false
            postConfirmReloadTask?.cancel()
            postConfirmReloadTask = nil
        }
        .onChange(of: app.unit) { _ in
            plantFilter = ""
        }
        .onChange(of: app.foregroundRefresh) { _ in
            if isScreenVisible {
                Task { await reload() }
            } else {
                pendingForegroundReload = true
            }
        }
        .task(id: "\(app.unit)|\(Int(start.timeIntervalSince1970))|\(Int(end.timeIntervalSince1970))|\(level)|\(category.rawValue)|\(appliedQuery)") {
            let key = "\(app.unit)|\(Int(start.timeIntervalSince1970))|\(Int(end.timeIntervalSince1970))|\(level)|\(category.rawValue)|\(appliedQuery)"
            if store.updatedAt != nil && store.error == nil && lastLoadedKey == key { return }
            await reload()
            if !Task.isCancelled && store.error == nil {
                lastLoadedKey = key
            }
        }
        .alert(
            alertTitle,
            isPresented: Binding(
                get: { pendingAlert != nil },
                set: { if !$0 { pendingAlert = nil } }
            )
        ) {
            Button("取消", role: .cancel) { pendingAlert = nil }
            switch pendingAlert {
            case .confirm(let id):
                Button("确认报警") {
                    pendingAlert = nil
                    Task { await confirmAlarm(id) }
                }
            case .deleteSingle(let key):
                Button("删除记录", role: .destructive) {
                    pendingAlert = nil
                    Haptics.light()
                    if reduceMotion { hiddenStore.hide(key) }
                    else { withAnimation(.easeOut(duration: 0.18)) { hiddenStore.hide(key) } }
                    app.show("已删除该条报警记录")
                }
            case .clearResolved(let keys):
                Button("清理 \(keys.count) 条", role: .destructive) {
                    pendingAlert = nil
                    Haptics.light()
                    if reduceMotion { hiddenStore.hideMany(keys) }
                    else { withAnimation(.easeOut(duration: 0.18)) { hiddenStore.hideMany(keys) } }
                    app.show("已清理 \(keys.count) 条已恢复报警")
                }
            case nil:
                EmptyView()
            }
        } message: {
            Text(alertMessage)
        }
    }

    private var alertTitle: String {
        switch pendingAlert {
        case .confirm: return "确认报警"
        case .deleteSingle: return "删除报警记录？"
        case .clearResolved: return "清理已恢复报警？"
        case nil: return ""
        }
    }

    private var alertMessage: String {
        switch pendingAlert {
        case .confirm:
            return "确认将这条报警标记为已确认？"
        case .deleteSingle:
            return "将从本机报警列表中移除此记录（不影响后台监管台账，需要时可点击顶部「恢复」找回）。"
        case .clearResolved(let keys):
            return "将从本机列表中清理当前已加载的 \(keys.count) 条「已恢复」记录（不影响后台监管台账，可随时恢复）。"
        case nil:
            return ""
        }
    }

    private func plantMenuButton(fullWidth: Bool) -> some View {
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
            HStack(spacing: 4) {
                Image(systemName: "building.2")
                    .font(.system(size: 10.5, weight: .semibold))
                Text(app.unitName)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle(C.barAccent)
            .padding(.horizontal, 10)
            .frame(maxWidth: fullWidth ? .infinity : 114, minHeight: 44)
            .adaptiveInputControl(in: Capsule(), legacyCornerRadius: 10)
            .contentShape(Capsule())
        }
        .accessibilityLabel("切换厂区")
        .accessibilityValue(app.unitName)
    }

    private var categoryPicker: some View {
        Menu {
            ForEach(Category.allCases) { item in
                Button {
                    if category != item {
                        Haptics.selection()
                        category = item
                    }
                } label: {
                    if category == item { Label(item.title, systemImage: "checkmark") }
                    else { Text(item.title) }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(category.title)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .accessibilityHidden(true)
            }
            .foregroundStyle(C.barAccent)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 44)
            .adaptiveInputControl(in: Capsule(), legacyCornerRadius: 10)
            .contentShape(Capsule())
        }
        .accessibilityLabel("报警类别")
        .accessibilityValue(category.title)
    }

    private var levelPicker: some View {
        let levelTitle = level.isEmpty ? "全部级别" : levelName(level)
        return Menu {
            Button {
                if !level.isEmpty {
                    Haptics.selection()
                    level = ""
                }
            } label: {
                if level.isEmpty { Label("全部级别", systemImage: "checkmark") }
                else { Text("全部级别") }
            }
            ForEach(1...4, id: \.self) { index in
                let tag = String(index)
                Button {
                    if level != tag {
                        Haptics.selection()
                        level = tag
                    }
                } label: {
                    if level == tag { Label(levelName(tag), systemImage: "checkmark") }
                    else { Text(levelName(tag)) }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(levelTitle)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .accessibilityHidden(true)
            }
            .foregroundStyle(C.barAccent)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 44)
            .adaptiveInputControl(in: Capsule(), legacyCornerRadius: 10)
            .contentShape(Capsule())
        }
        .accessibilityLabel("报警级别")
        .accessibilityValue(levelTitle)
    }

    private func statusKpiChip(title: String, count: Int, tag: String, tint: Color) -> some View {
        let selected = statusFilter == tag
        let countText = count > 999 ? "999+" : String(count)
        return Button {
            Haptics.selection()
            statusFilter = (selected && !tag.isEmpty) ? "" : tag
        } label: {
            HStack(spacing: 5) {
                Text(title)
                    .font(.caption.weight(selected ? .semibold : .medium))
                Text(countText)
                    .font(.caption.weight(.bold).monospacedDigit())
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 1.5)
                    .background(
                        selected ? Color.white.opacity(0.24) : tint.opacity(0.14),
                        in: Capsule()
                    )
            }
            .foregroundStyle(selected ? Color.white : (count > 0 && tag == "0" ? C.dangerRed : C.text))
            .padding(.horizontal, 11)
            .frame(minHeight: 36)
            .background(
                selected ? (tag == "0" ? C.dangerRedSolid : (tag == "2" ? C.okGreenSolid : C.bar)) : C.surface,
                in: Capsule()
            )
            .overlay(
                Capsule().strokeBorder(
                    selected ? Color.clear : (count > 0 && tag == "0" ? C.dangerRed.opacity(0.35) : C.cardHairline),
                    lineWidth: 0.7
                )
            )
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
        .accessibilityLabel("\(title) \(count) 条")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func plantFilterChip(title: String, count: Int, selected: Bool, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.selection()
            action()
        } label: {
            HStack(spacing: 4) {
                Text(title)
                    .font(.caption2.weight(selected ? .semibold : .medium))
                    .lineLimit(1)
                Text("\(count)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .opacity(0.8)
            }
            .foregroundStyle(selected ? Color.white : C.barAccent)
            .padding(.horizontal, 9)
            .frame(minHeight: 30)
            .background(selected ? C.bar : C.barAccent.opacity(0.12), in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func confirmAlarm(_ id: String) async {
        guard !id.isEmpty, !confirmingIDs.contains(id) else { return }
        confirmingIDs.insert(id)
        confirmationError = nil
        lastFailedConfirmID = nil
        defer { confirmingIDs.remove(id) }
        do {
            let raw = try await Net.shared.get("SIPAIIS_DataCenter/work/scadaAlarm/confirm.do", ["alarmId": id])
            guard Net.isOK(raw) || Net.str(Net.dict(raw), "code") == "1" else {
                throw APIError.message(Net.message(raw, fallback: "报警确认未完成，请重试"))
            }
            store.markConfirmed(id: id)
            confirmingIDs.remove(id)
            Haptics.success()
            app.show("报警已确认")
            if store.loadedPageCount <= 1 {
                postConfirmReloadTask?.cancel()
                postConfirmReloadTask = Task {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    guard !Task.isCancelled else { return }
                    await reload()
                }
            }
        } catch {
            Haptics.error()
            lastFailedConfirmID = id
            confirmationError = error.localizedDescription
        }
    }

    /// 报警记录现代卡片（14pt 连续圆角 + 厂区/工艺段标识 + 状态胶囊 + 测点曲线跳转 + 删除清理）
    private func alarmRow(_ rec: AlarmParsedRecord, resolvedPlantName: String) -> some View {
        let state = rec.status
        let stateText = ["0": "报警中", "1": "已确认", "2": "已恢复"][state] ?? state
        let stateColor: Color = state == "0" ? C.dangerRed : (state == "2" ? C.okGreen : C.barAccent)
        let id = rec.id
        let key = rec.key
        let pointID = rec.pointID
        let pointName = rec.pointName
        let plantTitle = resolvedPlantName
        let sectionTitle = rec.sectionName
        let desc = rec.desc
        let recoverTime = rec.recoverTime
        let confirmUser: String = {
            guard !rec.confirmUserRaw.isEmpty else { return "" }
            let resolved = UserDirectoryCache.shared.namesByID[rec.confirmUserRaw] ?? rec.confirmUserRaw
            return resolved.count < 24 ? resolved : ""
        }()
        let stateSymbol: String = state == "0"
            ? "bell.badge.fill"
            : (state == "2" ? "checkmark.circle.fill" : "checkmark.shield.fill")
        let showLocationPill = (app.isAggregateUnit && !plantTitle.isEmpty) || !sectionTitle.isEmpty
        let hasMultipleActions = (!pointID.isEmpty ? 1 : 0) + (state == "0" && !id.isEmpty ? 1 : 0) + (!key.isEmpty && key != "|" ? 1 : 0) >= 3
        return HStack(alignment: .top, spacing: 10) {
            AdaptiveIconBadge(
                content: .symbol(stateSymbol),
                accent: stateColor,
                size: 38
            )

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    let levelText = levelName(rec.alarmLevel)
                    if !levelText.isEmpty {
                        Text(levelText)
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(state == "0" ? C.dangerRed : C.text)
                            .lineLimit(1)
                    }
                    let cat = rec.categoryName
                    if !cat.isEmpty {
                        Text(cat)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if !stateText.isEmpty {
                        StatusPill(text: stateText, color: stateColor)
                    }
                }

                if showLocationPill {
                    let locationText: String = {
                        if app.isAggregateUnit && !plantTitle.isEmpty && !sectionTitle.isEmpty && !plantTitle.contains(sectionTitle) {
                            return "\(plantTitle) · \(sectionTitle)"
                        }
                        if app.isAggregateUnit && !plantTitle.isEmpty { return plantTitle }
                        return sectionTitle
                    }()
                    HStack(spacing: 4) {
                        Image(systemName: "building.2.fill")
                            .font(.system(size: 10, weight: .semibold))
                        Text(locationText)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(C.barAccent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2.5)
                    .background(C.barAccent.opacity(0.12), in: Capsule())
                }

                Text(desc)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(C.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if !recoverTime.isEmpty || !confirmUser.isEmpty {
                    HStack(spacing: 10) {
                        if !recoverTime.isEmpty {
                            Text("恢复：\(recoverTime)")
                                .font(.caption2.monospacedDigit())
                                .foregroundColor(C.okGreen)
                        }
                        if !confirmUser.isEmpty {
                            Text("确认人：\(confirmUser)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                let timeLabel = Text(String(rec.displayTime.prefix(16)))
                    .font(.caption)
                    .monospacedDigit()
                    .lineLimit(1)
                    .foregroundStyle(.secondary)

                let targetPlantID = rec.unitIDHints.first { !$0.isEmpty } ?? (app.isAggregateUnit ? nil : app.unit)
                if hasMultipleActions || dynamicTypeSize >= .xLarge {
                    VStack(alignment: .leading, spacing: 6) {
                        timeLabel
                        HStack(spacing: 8) {
                            alarmRowActions(state: state, id: id, key: key, pointID: pointID, pointName: pointName, plantID: targetPlantID, plantName: plantTitle)
                            Spacer(minLength: 0)
                        }
                    }
                } else {
                    HStack(spacing: 6) {
                        timeLabel
                        Spacer(minLength: 4)
                        alarmRowActions(state: state, id: id, key: key, pointID: pointID, pointName: pointName, plantID: targetPlantID, plantName: plantTitle)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .elevatedCard(
            cornerRadius: 14,
            borderColor: state == "0" ? C.dangerRed.opacity(0.32) : C.cardHairline,
            borderWidth: 0.7
        )
        .accessibilityElement(children: .contain)
        .contextMenu {
            Button {
                UIPasteboard.general.string = [plantTitle, desc, rec.displayTime]
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                app.show("已复制报警内容")
            } label: {
                Label("复制报警内容", systemImage: "doc.on.doc")
            }
            if state == "0", !id.isEmpty {
                Button {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        pendingAlert = .confirm(id: id)
                    }
                } label: {
                    Label("确认报警", systemImage: "checkmark.circle")
                }
            }
            if !key.isEmpty && key != "|" {
                Button(role: .destructive) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        pendingAlert = .deleteSingle(key: key)
                    }
                } label: {
                    Label("删除记录", systemImage: "trash")
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
    }

    @ViewBuilder
    private func alarmRowActions(state: String, id: String, key: String, pointID: String, pointName: String, plantID: String?, plantName: String) -> some View {
        if !pointID.isEmpty {
            Button {
                Haptics.selection()
                selectedPoint = AlarmPointTarget(
                    pointID: pointID,
                    name: pointName,
                    plantID: plantID,
                    plantName: plantName.isEmpty ? nil : plantName
                )
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: Self.chartCurveSymbol)
                        .font(.system(size: 11, weight: .semibold))
                    Text("曲线")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(C.barAccent)
                .padding(.horizontal, 10)
                .frame(minHeight: 36)
                .background(C.barAccent.opacity(colorScheme == .dark ? 0.18 : 0.12), in: Capsule())
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.95))
            .accessibilityLabel("查看\(pointName)历史曲线")
        }
        if state == "0", !id.isEmpty {
            let isConfirming = confirmingIDs.contains(id)
            Button {
                guard !isConfirming else { return }
                pendingAlert = .confirm(id: id)
            } label: {
                HStack(spacing: 4) {
                    if isConfirming {
                        ProgressView()
                            .tint(.white)
                            .scaleEffect(0.72)
                    }
                    Text(isConfirming ? "确认中…" : "确认报警")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(.white)
                .padding(.horizontal, 11)
                .frame(minHeight: 36)
                .background(C.bar, in: Capsule())
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.95))
            .disabled(isConfirming)
        }
        if !key.isEmpty && key != "|" {
            Button {
                Haptics.selection()
                pendingAlert = .deleteSingle(key: key)
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 36, height: 36)
                    .background(Color(uiColor: .secondarySystemFill).opacity(0.85), in: Capsule())
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
            .padding(.trailing, -4)
            .accessibilityLabel("删除这条报警记录")
        }
    }
    private func levelName(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let low = trimmed.lowercased()
        if trimmed.isEmpty || low == "null" || low == "<null>" { return "" }
        return ["1": "一级报警", "2": "二级报警", "3": "三级报警", "4": "四级报警"][trimmed] ?? trimmed
    }
}
