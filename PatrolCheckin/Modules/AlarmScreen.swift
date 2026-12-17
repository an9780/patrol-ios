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

    private struct MemoryCacheEntry {
        let rows: [[String: Any]]
        let parsed: [AlarmParsedRecord]
        let keys: Set<String>
        let total: Int?
        let hasMore: Bool
        let savedAt: Date
    }

    private static var memoryPage1Cache: [String: MemoryCacheEntry] = [:]

    static func clearMemoryCache() {
        memoryPage1Cache.removeAll()
    }

    private static func memoryKey(for diskKey: String) -> String {
        "\(DiskSWRCache.currentNamespace())|\(diskKey)"
    }

    func prepareInitialLoad(unit: String, start: Date, end: Date, presetTag: String, query: String, level: String, category: String) {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedQuery.isEmpty && level.isEmpty && category.isEmpty && !unit.isEmpty else { return }
        let cacheKey = Self.buildCacheKey(unit: unit, start: start, end: end, presetTag: presetTag)
        if let mem = Self.memoryPage1Cache[Self.memoryKey(for: cacheKey)] {
            rows = mem.rows
            parsedRecords = mem.parsed
            loadedRowKeys = mem.keys
            knownAlarmKeys.formUnion(mem.keys)
            updatedAt = mem.savedAt
            page = mem.rows.isEmpty ? 0 : 1
            hasMore = mem.hasMore
            loading = false
            currentDefaultCacheKey = cacheKey
        } else if rows.isEmpty && updatedAt == nil {
            loading = true
        }
    }

    private static func buildCacheKey(unit: String, start: Date, end: Date, presetTag: String) -> String {
        let format = Self.dateTimeFormatter
        let s = format.string(from: start)
        let e = format.string(from: end)
        if presetTag == "custom" || presetTag == "自定义" {
            return "alarm_p1_v3|\(unit)|custom|\(s)|\(e)"
        }
        return "alarm_p1_v3|\(unit)|\(presetTag)|\(String(s.prefix(10)))|\(String(e.prefix(10)))"
    }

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

    func load(unit: String, start: Date, end: Date, query: String, level: String, category: String, presetTag: String = "custom", force: Bool = false) async {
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
        let cacheKey = defaultScope && !unit.isEmpty ? Self.buildCacheKey(unit: unit, start: start, end: end, presetTag: presetTag) : ""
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
            let hydratedFresh = await hydrateDefaultPage1FromCache(cacheKey: cacheKey, request: req)
            if !force && hydratedFresh {
                loading = false
                error = nil
                return
            }
        }
        guard !Task.isCancelled, requestNumber == req else { return }
        await loadPage(1, request: req)
    }

    private func hydrateDefaultPage1FromCache(cacheKey: String, request: Int) async -> Bool {
        let memKey = Self.memoryKey(for: cacheKey)
        if let mem = Self.memoryPage1Cache[memKey] {
            rows = mem.rows
            parsedRecords = mem.parsed
            loadedRowKeys = mem.keys
            knownAlarmKeys.formUnion(mem.keys)
            updatedAt = mem.savedAt
            page = mem.rows.isEmpty ? 0 : 1
            hasMore = mem.hasMore
            return Date().timeIntervalSince(mem.savedAt) <= 30
        }
        guard let hit = await DiskSWRCache.shared.loadRawData(
            namespace: DiskSWRCache.currentNamespace(),
            key: cacheKey,
            freshTTL: 30,
            maxStaleTTL: 24 * 3600
        ) else { return false }
        guard !Task.isCancelled, requestNumber == request, rows.isEmpty else { return false }
        let pageSize = self.pageSize
        let parsed: ([[String: Any]], [AlarmParsedRecord], Set<String>, Int?, Bool)? = await Task.detached(priority: .userInitiated) {
            guard let obj = try? JSONSerialization.jsonObject(with: hit.value) else { return nil }
            let rawRows: [[String: Any]]
            let savedTotal: Int?
            let savedMore: Bool
            if let dict = obj as? [String: Any], let arr = Net.objectRows(dict["rows"]) {
                rawRows = arr
                savedTotal = Net.optionalInt(dict, "total")
                if let explicitMore = dict["hasMore"] as? Bool {
                    savedMore = explicitMore
                } else if let t = savedTotal, t > 0 {
                    savedMore = !arr.isEmpty && pageSize < t
                } else {
                    savedMore = arr.count == pageSize
                }
            } else if let arr = Net.objectRows(obj) {
                rawRows = arr
                savedTotal = nil
                savedMore = arr.count == pageSize
            } else {
                return nil
            }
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
            return (kept, recs, seen, savedTotal, savedMore)
        }.value
        guard !Task.isCancelled, let (kept, recs, seen, savedTotal, savedMore) = parsed,
              requestNumber == request, rows.isEmpty else { return false }
        rows = kept
        parsedRecords = recs
        loadedRowKeys = seen
        knownAlarmKeys.formUnion(seen)
        updatedAt = hit.savedAt
        page = kept.isEmpty ? 0 : 1
        hasMore = savedMore
        Self.memoryPage1Cache[memKey] = MemoryCacheEntry(
            rows: kept, parsed: recs, keys: seen, total: savedTotal, hasMore: savedMore, savedAt: hit.savedAt
        )
        return hit.isFresh
    }

    func markConfirmed(id: String) {
        if let index = rows.firstIndex(where: { Net.str($0, "id") == id && Net.str($0, "status") == "0" }) {
            rows[index]["status"] = "1"
            if index < parsedRecords.count {
                parsedRecords[index] = AlarmParsedRecord.parse(rows[index])
            }
            if isDefaultQuery && !currentDefaultCacheKey.isEmpty {
                let page1Rows = Array(rows.prefix(pageSize))
                let page1Recs = Array(parsedRecords.prefix(pageSize))
                let memKey = Self.memoryKey(for: currentDefaultCacheKey)
                let savedTotal = Self.memoryPage1Cache[memKey]?.total
                let savedHasMore = self.hasMore || rows.count > pageSize
                Self.memoryPage1Cache[memKey] = MemoryCacheEntry(
                    rows: page1Rows,
                    parsed: page1Recs,
                    keys: Set(page1Recs.map(\.key)),
                    total: savedTotal,
                    hasMore: savedHasMore,
                    savedAt: updatedAt ?? Date()
                )
                let ns = DiskSWRCache.currentNamespace()
                let diskKey = currentDefaultCacheKey
                var wrapped: [String: Any] = ["rows": page1Rows, "hasMore": savedHasMore]
                if let savedTotal { wrapped["total"] = savedTotal }
                let payload = wrapped
                Task.detached(priority: .utility) {
                    if JSONSerialization.isValidJSONObject(payload),
                       let data = try? JSONSerialization.data(withJSONObject: payload) {
                        DiskSWRCache.shared.saveRawData(data, namespace: ns, key: diskKey)
                    }
                }
            }
        }
    }

    func loadMore() async {
        guard hasMore, !loading, !loadingMore, !isRefreshing else { return }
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
            let nextHasMore: Bool
            if let count, count > 0 {
                nextHasMore = !received.isEmpty && nextPage * pageSize < count
            } else {
                nextHasMore = received.count == pageSize
            }
            if nextPage == 1 {
                let now = Date()
                rows = filteredRows
                parsedRecords = filteredRecs
                loadedRowKeys = nextKeys
                updatedAt = now
                notifyIfNewAlarms(filteredRecs)
                if isDefaultQuery && !currentDefaultCacheKey.isEmpty {
                    let memKey = Self.memoryKey(for: currentDefaultCacheKey)
                    Self.memoryPage1Cache[memKey] = MemoryCacheEntry(
                        rows: filteredRows,
                        parsed: filteredRecs,
                        keys: nextKeys,
                        total: count,
                        hasMore: nextHasMore,
                        savedAt: now
                    )
                    if Self.memoryPage1Cache.count > 12,
                       let oldest = Self.memoryPage1Cache.min(by: { $0.value.savedAt < $1.value.savedAt })?.key,
                       oldest != memKey {
                        Self.memoryPage1Cache.removeValue(forKey: oldest)
                    }
                    let ns = DiskSWRCache.currentNamespace()
                    let diskKey = currentDefaultCacheKey
                    var wrapped: [String: Any] = ["rows": filteredRows, "hasMore": nextHasMore]
                    if let count { wrapped["total"] = count }
                    let payload = wrapped
                    Task.detached(priority: .utility) {
                        if JSONSerialization.isValidJSONObject(payload),
                           let data = try? JSONSerialization.data(withJSONObject: payload) {
                            DiskSWRCache.shared.saveRawData(data, namespace: ns, key: diskKey)
                        }
                    }
                }
            } else {
                rows.append(contentsOf: filteredRows)
                parsedRecords.append(contentsOf: filteredRecs)
                loadedRowKeys = nextKeys
            }
            page = nextPage
            hasMore = nextHasMore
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
    private enum DatePreset: String, CaseIterable, Identifiable {
        case today = "今日"
        case days3 = "近3天"
        case days7 = "近7天"
        case thisMonth = "本月"
        case custom = "自定义"
        var id: Self { self }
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
    @Namespace private var datePresetPillNS
    @State private var datePreset: DatePreset = .days7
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
    @State private var showUnitPicker = false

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
        let interval: DateInterval?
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

    private func applyDatePreset(_ preset: DatePreset) {
        Haptics.selection()
        let update = {
            datePreset = preset
            let now = Date()
            let cal = DateRangeBar.calendar
            switch preset {
            case .today:
                start = cal.startOfDay(for: now)
                end = now
            case .days3:
                start = cal.date(byAdding: .day, value: -3, to: now) ?? now.addingTimeInterval(-3 * 86_400)
                end = now
            case .days7:
                start = cal.date(byAdding: .day, value: -7, to: now) ?? now.addingTimeInterval(-7 * 86_400)
                end = now
            case .thisMonth:
                start = cal.date(from: cal.dateComponents([.year, .month], from: now)) ?? now.addingTimeInterval(-7 * 86_400)
                end = now
            case .custom:
                break
            }
        }
        if reduceMotion { update() } else { withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) { update() } }
    }

    private var hasActiveFilters: Bool {
        !level.isEmpty || category != .all || !statusFilter.isEmpty || !plantFilter.isEmpty || !appliedQuery.isEmpty
    }

    private func resetAllFilters() {
        Haptics.selection()
        level = ""
        category = .all
        statusFilter = ""
        plantFilter = ""
        draftQuery = ""
        appliedQuery = ""
    }

    private func reload(force: Bool = false) async {
        confirmationError = nil
        lastFailedConfirmID = nil
        let effectiveEnd = DateRangeBar.calendar.isDateInToday(end) ? max(end, Date()) : end
        await store.load(unit: app.unit, start: start, end: effectiveEnd, query: appliedQuery, level: level,
                         category: category.rawValue, presetTag: datePreset.rawValue, force: force)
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

            // 1. 快捷时间胶囊（今日 / 近3天 / 近7天 / 本月 / 自定义），默认收起冗长日期栏以释放列表视野
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(DatePreset.allCases) { preset in
                        let selected = datePreset == preset
                        Button {
                            applyDatePreset(preset)
                        } label: {
                            HStack(spacing: 3) {
                                if preset == .custom {
                                    Image(systemName: "calendar")
                                        .font(.system(size: 10.5, weight: .semibold))
                                }
                                Text(preset.rawValue)
                                    .font(.caption.weight(selected ? .semibold : .medium))
                                    .lineLimit(1)
                            }
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(selected ? Color.white : C.bodyText)
                            .padding(.horizontal, 11)
                            .frame(minHeight: 30)
                            .background {
                                if selected {
                                    if #available(iOS 16.0, *) {
                                        Capsule()
                                            .fill(C.bar)
                                            .matchedGeometryEffect(id: "alarmDatePresetPill", in: datePresetPillNS)
                                    } else {
                                        Capsule()
                                            .fill(C.bar)
                                    }
                                } else {
                                    Capsule()
                                        .fill(C.surface)
                                        .overlay(
                                            Capsule().strokeBorder(C.cardHairline, lineWidth: 0.7)
                                        )
                                }
                            }
                            .frame(minHeight: 36)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                        .accessibilityAddTraits(selected ? [.isSelected] : [])
                    }
                }
                .padding(.horizontal, 12)
            }
            .padding(.top, 5)
            .padding(.bottom, datePreset == .custom ? 0 : 2)

            if datePreset == .custom {
                DateRangeBar(start: $start, end: $end, includesTime: true)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            // 2. 紧凑条件筛选条（厂区 / 类别 / 级别 / 一键重置）
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    if app.orgUnits.count > 1 {
                        plantMenuButton(fullWidth: compactHeaderFilters)
                    }
                    categoryPicker
                    levelPicker
                    if hasActiveFilters {
                        Button {
                            resetAllFilters()
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "arrow.counterclockwise")
                                    .font(.system(size: 10, weight: .semibold))
                                Text("重置")
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                            }
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(C.barAccent)
                            .padding(.horizontal, 10)
                            .frame(minHeight: 30)
                            .background(C.barAccent.opacity(colorScheme == .dark ? 0.18 : 0.10), in: Capsule())
                            .frame(minHeight: 36)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.95))
                        .accessibilityLabel("重置全部筛选条件")
                    }
                }
                .padding(.horizontal, 12)
            }
            .padding(.bottom, 2)

            // Live KPI status summary & clickable quick-filter strip
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    statusKpiChip(title: "全部", count: snapshot.totalVisibleCount, tag: "", tint: C.barAccent)
                    statusKpiChip(title: "报警中", count: snapshot.unconfirmedCount, tag: "0", tint: C.dangerRed)
                    statusKpiChip(title: "已确认", count: snapshot.confirmedCount, tag: "1", tint: C.barAccent)
                    statusKpiChip(title: "已恢复", count: snapshot.resolvedCount, tag: "2", tint: C.okGreen)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 1)
            }
            .padding(.bottom, 4)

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

            let hiddenTotal = hiddenStore.hiddenCount
            let showInitialLoading = (store.loading || (store.updatedAt == nil && store.error == nil)) && store.rows.isEmpty
            let items = snapshot.items
            if !items.isEmpty && hiddenTotal > 0 {
                HStack(spacing: 8) {
                    HStack(spacing: 4) {
                        Text(snapshot.hiddenInLoadedCount > 0 ? "本页已删 \(snapshot.hiddenInLoadedCount) 条" : "本机已删 \(hiddenTotal) 条")
                            .font(.caption2)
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
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(C.barAccent)
                        .frame(minHeight: 32)
                        .contentShape(Rectangle())
                    }
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 2)
            }
            if let error = store.error, !store.rows.isEmpty, !store.lastFailedWasNextPage {
                HStack(spacing: 8) {
                    Text(error).font(.footnote).foregroundColor(C.dangerRed).lineLimit(2)
                    Spacer(minLength: 4)
                    Button("重新加载") { Task { await reload() } }
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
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
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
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
                                  refresh: { await reload(force: true) }) {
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
                            action: store.error != nil ? {
                                Task {
                                    if store.lastFailedWasNextPage && !store.rows.isEmpty {
                                        await store.loadMore()
                                    } else {
                                        await reload(force: true)
                                    }
                                }
                            } : (!plantFilter.isEmpty ? { plantFilter = "" } : nil)
                        )
                        if store.error == nil {
                            HStack(spacing: 10) {
                                if store.hasMore {
                                    Button((store.loading || store.loadingMore || store.isRefreshing) ? "加载中…" : "继续加载更多") {
                                        Task { await store.loadMore() }
                                    }
                                    .buttonStyle(.bordered)
                                    .tint(C.barAccent)
                                    .disabled(store.loading || store.loadingMore || store.isRefreshing)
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
                                    if store.hasMore && !store.loading && !store.isRefreshing && !store.loadingMore && store.error == nil && item.index >= items.count - 3 {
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
        .sheet(isPresented: $showUnitPicker) {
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
        .push(item: $selectedPoint) { target in
            PointHistoryScreen(
                pointId: target.pointID,
                pointName: target.name,
                initialInterval: target.interval,
                plantId: target.plantID,
                plantName: target.plantName
            )
            .environmentObject(app)
            .hideTabBar()
        }
        .onAppear {
            isScreenVisible = true
            hiddenStore.syncNamespaceIfNeeded()
            if store.rows.isEmpty && store.updatedAt == nil {
                store.prepareInitialLoad(
                    unit: app.unit,
                    start: start,
                    end: end,
                    presetTag: datePreset.rawValue,
                    query: appliedQuery,
                    level: level,
                    category: category.rawValue
                )
            }
            if pendingForegroundReload {
                pendingForegroundReload = false
                Task { await reload(force: true) }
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
                Task { await reload(force: true) }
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

    @ViewBuilder
    private func plantMenuButton(fullWidth: Bool) -> some View {
        let label = HStack(spacing: 4) {
            Image(systemName: "building.2")
                .font(.system(size: 10.5, weight: .semibold))
            Text(app.unitName)
                .font(.caption.weight(.medium))
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 9, weight: .semibold))
                .fixedSize()
        }
        .foregroundStyle(C.barAccent)
        .padding(.horizontal, 10)
        .frame(maxWidth: fullWidth ? 180 : 128, minHeight: 32)
        .background(C.surface, in: Capsule())
        .overlay(Capsule().strokeBorder(C.cardHairline, lineWidth: 0.7))
        .frame(minHeight: 38)
        .contentShape(Rectangle())

        if app.orgUnits.count > 6 || app.plants.count > 6 {
            Button {
                UIApplication.shared.endEditing()
                Haptics.selection()
                showUnitPicker = true
            } label: {
                label
            }
            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
            .accessibilityLabel("切换厂区")
            .accessibilityValue(app.unitName)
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
                        let itemLabel = "\(indent)\(prefix)\(node.name)"
                        if app.unit == node.id { Label(itemLabel, systemImage: "checkmark") }
                        else { Text(itemLabel) }
                    }
                }
            } label: {
                label
            }
            .accessibilityLabel("切换厂区")
            .accessibilityValue(app.unitName)
        }
    }

    private var categoryPicker: some View {
        let isFiltered = category != .all
        return Menu {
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
                    .font(.caption.weight(isFiltered ? .semibold : .medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .accessibilityHidden(true)
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(isFiltered ? C.barAccent : C.bodyText)
            .padding(.horizontal, 11)
            .frame(minHeight: 32)
            .background(
                isFiltered ? C.barAccent.opacity(colorScheme == .dark ? 0.20 : 0.12) : C.surface,
                in: Capsule()
            )
            .overlay(
                Capsule().strokeBorder(isFiltered ? C.barAccent.opacity(0.35) : C.cardHairline, lineWidth: 0.7)
            )
            .frame(minHeight: 38)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("报警类别")
        .accessibilityValue(category.title)
    }

    private var levelPicker: some View {
        let levelTitle = level.isEmpty ? "全部级别" : levelName(level)
        let isFiltered = !level.isEmpty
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
                    .font(.caption.weight(isFiltered ? .semibold : .medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .accessibilityHidden(true)
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(isFiltered ? levelAccent(level) : C.bodyText)
            .padding(.horizontal, 11)
            .frame(minHeight: 32)
            .background(
                isFiltered ? levelAccent(level).opacity(colorScheme == .dark ? 0.20 : 0.12) : C.surface,
                in: Capsule()
            )
            .overlay(
                Capsule().strokeBorder(isFiltered ? levelAccent(level).opacity(0.35) : C.cardHairline, lineWidth: 0.7)
            )
            .frame(minHeight: 38)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("报警级别")
        .accessibilityValue(levelTitle)
    }

    private func statusKpiChip(title: String, count: Int, tag: String, tint: Color) -> some View {
        let selected = statusFilter == tag
        let countText = count > 999 ? "999+" : String(count)
        return Button {
            Haptics.selection()
            let nextTag = (selected && !tag.isEmpty) ? "" : tag
            if reduceMotion {
                statusFilter = nextTag
            } else {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                    statusFilter = nextTag
                }
            }
        } label: {
            HStack(spacing: 5) {
                Text(title)
                    .font(.caption.weight(selected ? .semibold : .medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Text(countText)
                    .font(.caption.weight(.bold).monospacedDigit())
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .adaptiveNumericTransition()
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 1.5)
                    .background(
                        selected ? Color.black.opacity(0.18) : tint.opacity(0.14),
                        in: Capsule()
                    )
            }
            .fixedSize(horizontal: true, vertical: false)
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
                    .lineLimit(1)
                    .opacity(selected ? 0.92 : 0.85)
            }
            .fixedSize(horizontal: true, vertical: false)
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

    /// 构造历史报警对应的曲线定位窗口（以报警时刻为中心前后各留 2 小时，便于直接定位超限/突刺点）
    private func curveWindow(for rec: AlarmParsedRecord) -> DateInterval? {
        guard let startTime = WorkOrderIssuerInfo.parseFlexibleDate(rec.displayTime) else { return nil }
        let now = Date()
        let endBase = WorkOrderIssuerInfo.parseFlexibleDate(rec.recoverTime) ?? startTime
        let pad: TimeInterval = 2 * 3600
        let winStart = startTime.addingTimeInterval(-pad)
        let winEnd = min(now, max(endBase.addingTimeInterval(pad), startTime.addingTimeInterval(pad)))
        return DateInterval(start: winStart, end: max(winStart.addingTimeInterval(3600), winEnd))
    }

    private func shortAlarmClock(_ raw: String) -> String {
        let s = String(raw.prefix(16))
        guard s.count >= 16 else { return s }
        // 截掉当前年份前缀（如 "2026-12-15 22:00" -> "12-15 22:00"），跨年保留完整年份
        let currentYearPrefix = String(DateRangeBar.calendar.component(.year, from: Date())) + "-"
        return s.hasPrefix(currentYearPrefix) ? String(s.dropFirst(5)) : s
    }

    private func levelAccent(_ value: String) -> Color {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "1": return C.dangerRed
        case "2": return C.warnOrange
        case "3": return C.barAccent
        default: return C.sub
        }
    }

    private func shortLevelName(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let low = trimmed.lowercased()
        if trimmed.isEmpty || low == "null" || low == "<null>" { return "" }
        return ["1": "一级", "2": "二级", "3": "三级", "4": "四级"][trimmed] ?? trimmed
    }

    /// 报警记录现代卡片（左侧语义色条 + 测点主标题 + 发生/恢复时长条 + 精确定位曲线跳转）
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
        let levelShort = shortLevelName(rec.alarmLevel)
        let headlineTitle: String = {
            if !pointName.isEmpty && pointName != "报警测点" { return pointName }
            let lvl = levelName(rec.alarmLevel)
            if !lvl.isEmpty { return lvl }
            return rec.categoryName.isEmpty ? "报警记录" : rec.categoryName
        }()
        let metaSummary: String = {
            var parts: [String] = []
            if app.isAggregateUnit && !plantTitle.isEmpty {
                parts.append(plantTitle)
            }
            if !sectionTitle.isEmpty && !parts.contains(where: { $0.contains(sectionTitle) }) {
                parts.append(sectionTitle)
            }
            if !rec.categoryName.isEmpty && rec.categoryName != headlineTitle {
                parts.append(rec.categoryName)
            }
            return parts.joined(separator: " · ")
        }()
        let durationText: String = {
            guard !recoverTime.isEmpty,
                  let startDt = WorkOrderIssuerInfo.parseFlexibleDate(rec.displayTime),
                  let endDt = WorkOrderIssuerInfo.parseFlexibleDate(recoverTime),
                  endDt > startDt else { return "" }
            let mins = max(1, Int((endDt.timeIntervalSince(startDt) / 60.0).rounded()))
            return DataAnomalyRecord.formatDuration(minutes: mins)
        }()
        let startDisplay = shortAlarmClock(rec.displayTime)
        let recoverDisplay: String = {
            guard !recoverTime.isEmpty else { return "" }
            let shortRec = shortAlarmClock(recoverTime)
            if startDisplay.count >= 5 && shortRec.count >= 11 && startDisplay.prefix(5) == shortRec.prefix(5) {
                return String(shortRec.dropFirst(6))
            }
            return shortRec
        }()
        let targetPlantID = rec.unitIDHints.first { !$0.isEmpty } ?? (app.isAggregateUnit ? nil : app.unit)
        let hasActions = !pointID.isEmpty || (state == "0" && !id.isEmpty)

        return VStack(alignment: .leading, spacing: 7) {
            // 1. 测点主标题 + 报警级别 + 状态胶囊
            HStack(alignment: .center, spacing: 6) {
                Text(headlineTitle)
                    .font(.system(size: 15.5, weight: .semibold))
                    .foregroundStyle(C.text)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                if !levelShort.isEmpty && levelName(rec.alarmLevel) != headlineTitle {
                    StatusPill(text: levelShort, color: levelAccent(rec.alarmLevel))
                }
                Spacer(minLength: 4)
                if !stateText.isEmpty {
                    StatusPill(text: stateText, color: stateColor)
                }
            }

            // 2. 厂区 / 工艺段 / 报警分类轻上下文行
            if !metaSummary.isEmpty {
                HStack(spacing: 4) {
                    if (app.isAggregateUnit && !plantTitle.isEmpty) || !sectionTitle.isEmpty {
                        Image(systemName: "building.2.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(C.barAccent)
                    }
                    Text(metaSummary)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(C.sub)
                        .lineLimit(1)
                }
            }

            // 3. 报警详情内容（舒展行距 + 全宽阅读）
            if !desc.isEmpty {
                Text(desc)
                    .font(.system(size: 14))
                    .foregroundStyle(C.bodyText)
                    .lineSpacing(2.5)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            // 4. 发生 / 恢复时间线与右侧独立时长徽章（清爽对称收口 + 375pt / 大字号自适应防截断）
            Group {
                if (dynamicTypeSize >= .xLarge && (!confirmUser.isEmpty || !durationText.isEmpty))
                    || (!recoverDisplay.isEmpty && !confirmUser.isEmpty) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .center, spacing: 6) {
                            Image(systemName: recoverTime.isEmpty ? "clock.fill" : "checkmark.circle.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(recoverTime.isEmpty ? stateColor : C.okGreen)
                            Text(!recoverDisplay.isEmpty ? "\(startDisplay) → 恢复 \(recoverDisplay)" : "触发 \(startDisplay)")
                                .font(.caption.weight(.medium).monospacedDigit())
                                .foregroundStyle(C.text)
                                .lineLimit(1)
                                .minimumScaleFactor(0.78)
                        }
                        HStack(spacing: 6) {
                            if !confirmUser.isEmpty {
                                Text("确认 \(confirmUser)")
                                    .font(.caption2)
                                    .foregroundStyle(C.sub)
                                    .lineLimit(1)
                            }
                            if !durationText.isEmpty {
                                Text(durationText)
                                    .font(.caption2.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(C.okGreen)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(C.okGreen.opacity(colorScheme == .dark ? 0.18 : 0.11), in: Capsule())
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                        }
                    }
                } else {
                    HStack(alignment: .center, spacing: 6) {
                        Image(systemName: recoverTime.isEmpty ? "clock.fill" : "checkmark.circle.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(recoverTime.isEmpty ? stateColor : C.okGreen)
                        if !recoverDisplay.isEmpty {
                            Text("\(startDisplay) → 恢复 \(recoverDisplay)")
                                .font(.caption.weight(.medium).monospacedDigit())
                                .foregroundStyle(C.text)
                                .lineLimit(1)
                                .minimumScaleFactor(0.78)
                        } else {
                            Text("触发 \(startDisplay)")
                                .font(.caption.weight(.medium).monospacedDigit())
                                .foregroundStyle(C.text)
                                .lineLimit(1)
                                .minimumScaleFactor(0.82)
                        }
                        Spacer(minLength: 4)
                        if !confirmUser.isEmpty {
                            Text("确认 \(confirmUser)")
                                .font(.caption2)
                                .foregroundStyle(C.sub)
                                .lineLimit(1)
                                .minimumScaleFactor(0.82)
                        }
                        if !durationText.isEmpty {
                            Text(durationText)
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .foregroundStyle(C.okGreen)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(C.okGreen.opacity(colorScheme == .dark ? 0.18 : 0.11), in: Capsule())
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .minimumScaleFactor(0.85)
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(C.cardBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            // 5. 底部快捷操作（仅当可看曲线或待确认报警时显示）
            if hasActions {
                Divider()
                HStack(spacing: 8) {
                    alarmRowActions(
                        rec: rec,
                        state: state,
                        id: id,
                        pointID: pointID,
                        pointName: pointName,
                        plantID: targetPlantID,
                        plantName: plantTitle
                    )
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 12)
        .padding(.bottom, hasActions ? 8 : 12)
        .padding(.trailing, 13)
        .padding(.leading, 16)
        .overlay(alignment: .leading) {
            Capsule()
                .fill(stateColor.opacity(0.90))
                .frame(width: 3.5)
                .padding(.vertical, 12)
                .padding(.leading, 5)
        }
        .elevatedCard(
            cornerRadius: 15,
            borderColor: state == "0" ? C.dangerRed.opacity(0.34) : C.cardHairline,
            borderWidth: 0.75
        )
        .accessibilityElement(children: .contain)
        .contextMenu {
            Button {
                UIPasteboard.general.string = [plantTitle, headlineTitle, desc, rec.displayTime]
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
    private func alarmRowActions(rec: AlarmParsedRecord, state: String, id: String, pointID: String, pointName: String, plantID: String?, plantName: String) -> some View {
        if !pointID.isEmpty {
            Button {
                Haptics.selection()
                selectedPoint = AlarmPointTarget(
                    pointID: pointID,
                    name: pointName,
                    plantID: plantID,
                    plantName: plantName.isEmpty ? nil : plantName,
                    interval: curveWindow(for: rec)
                )
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: Self.chartCurveSymbol)
                        .font(.system(size: 11, weight: .semibold))
                    Text("看曲线")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(C.barAccent)
                .padding(.horizontal, 11)
                .frame(minHeight: 34)
                .background(C.barAccent.opacity(colorScheme == .dark ? 0.18 : 0.12), in: Capsule())
                .frame(minHeight: 42)
                .contentShape(Rectangle())
            }
            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.95))
            .accessibilityLabel("查看\(pointName)报警时段历史曲线")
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
                .padding(.horizontal, 12)
                .frame(minHeight: 34)
                .background(C.bar, in: Capsule())
                .frame(minHeight: 42)
                .contentShape(Rectangle())
            }
            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.95))
            .disabled(isConfirming)
        }
        Spacer(minLength: 4)
    }
    private func levelName(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let low = trimmed.lowercased()
        if trimmed.isEmpty || low == "null" || low == "<null>" { return "" }
        return ["1": "一级报警", "2": "二级报警", "3": "三级报警", "4": "四级报警"][trimmed] ?? trimmed
    }
}
