import SwiftUI
import UIKit

// MARK: - 巡检任务列表（照 activity_pro_patrol_task_list.xml + item_pro_patrol_task_list.xml）

struct Shift: Identifiable, Codable {
    let id: String
    let name: String
    let start: String
    let end: String
    let resultId: String
    var serverStatus = ""
    var isTemporary = false
    var content = ""
    var patrolType = "P"
    var workResult = ""
    var issuer: String? = nil
    var issuerID: String? = nil
    var issuedAt: String? = nil
    var points: [Point] = [] {
        didSet { _doneCount = points.reduce(0) { $0 + ($1.isDone ? 1 : 0) } }
    }

    private let cachedStartDate: Date?
    private let cachedEndDate: Date?
    private var _doneCount: Int

    enum CodingKeys: String, CodingKey {
        case id, name, start, end, resultId, serverStatus, isTemporary, content
        case patrolType, workResult, issuer, issuerID, issuedAt, points
    }

    init(id: String, name: String, start: String, end: String, resultId: String,
         serverStatus: String = "", isTemporary: Bool = false, content: String = "",
         patrolType: String = "P", workResult: String = "",
         issuer: String? = nil, issuerID: String? = nil, issuedAt: String? = nil,
         points: [Point] = []) {
        self.id = id
        self.name = name
        self.start = start
        self.end = end
        self.resultId = resultId
        self.serverStatus = serverStatus
        self.isTemporary = isTemporary
        self.content = content
        self.patrolType = patrolType
        self.workResult = workResult
        self.issuer = issuer
        self.issuerID = issuerID
        self.issuedAt = issuedAt
        self.points = points
        self._doneCount = points.reduce(0) { $0 + ($1.isDone ? 1 : 0) }
        let parsedStart = Self.parseTime(start)
        self.cachedStartDate = parsedStart
        self.cachedEndDate = Self.resolveEndDate(start: parsedStart, endText: end)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decode(String.self, forKey: .id)
        let name = try c.decode(String.self, forKey: .name)
        let start = try c.decode(String.self, forKey: .start)
        let end = try c.decode(String.self, forKey: .end)
        let resultId = try c.decode(String.self, forKey: .resultId)
        let serverStatus = try c.decodeIfPresent(String.self, forKey: .serverStatus) ?? ""
        let isTemporary = try c.decodeIfPresent(Bool.self, forKey: .isTemporary) ?? false
        let content = try c.decodeIfPresent(String.self, forKey: .content) ?? ""
        let patrolType = try c.decodeIfPresent(String.self, forKey: .patrolType) ?? "P"
        let workResult = try c.decodeIfPresent(String.self, forKey: .workResult) ?? ""
        let issuer = try c.decodeIfPresent(String.self, forKey: .issuer)
        let issuerID = try c.decodeIfPresent(String.self, forKey: .issuerID)
        let issuedAt = try c.decodeIfPresent(String.self, forKey: .issuedAt)
        let points = try c.decodeIfPresent([Point].self, forKey: .points) ?? []
        self.init(id: id, name: name, start: start, end: end, resultId: resultId,
                  serverStatus: serverStatus, isTemporary: isTemporary, content: content,
                  patrolType: patrolType, workResult: workResult,
                  issuer: issuer, issuerID: issuerID, issuedAt: issuedAt, points: points)
    }

    var rangeText: String {
        let s = start.count >= 16 ? String(start.dropFirst(5).prefix(11)) : start
        let e = end.count >= 16 ? String(end.dropFirst(5).prefix(11)) : end
        return "\(s) — \(e)"
    }
    var isSubmitted: Bool { serverStatus == "3" || serverStatus == "4" }
    var allPointsDone: Bool { !points.isEmpty && _doneCount == points.count }
    var doneCount: Int { _doneCount }

    enum Phase: String {
        case upcoming = "任务未开始"
        case active = "执行中"
        case expired = "任务已过期"
        case done = "已完成"
        case partial = "部分巡检"
        case unavailable = "无法巡检"
        case unknown = "状态待确认"
    }

    private static let clock = LockedDateFormatter { formatter in
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
    }

    private static let isoLock = NSLock()
    private static let isoClock: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    private static let isoFractionalClock: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    nonisolated static func parseTime(_ value: String) -> Date? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("1900-01-01"),
              !trimmed.hasPrefix("1970-01-01") else { return nil }
        if trimmed.contains("T") {
            let hasZone = trimmed.hasSuffix("Z") || trimmed.hasSuffix("z")
                || trimmed.range(of: #"[+-]\d{2}:?\d{2}$"#, options: .regularExpression) != nil
            if hasZone {
                isoLock.lock()
                let parsed = isoFractionalClock.date(from: trimmed) ?? isoClock.date(from: trimmed)
                isoLock.unlock()
                if let parsed { return parsed }
            }
        }
        var normalized = trimmed
            .replacingOccurrences(of: "T", with: " ")
            .replacingOccurrences(of: "/", with: "-")
        // 处理 "yyyy-MM-dd 24:00" / "yyyy-MM-dd 24:00:00" 跨零点结束时间
        if normalized.count >= 16 {
            let dayPart = String(normalized.prefix(10))
            let timePart = String(normalized.dropFirst(11))
            if timePart == "24:00" || timePart.hasPrefix("24:00:00") {
                if let midnight = clock.date(from: dayPart + " 00:00:00") {
                    return midnight.addingTimeInterval(86_400)
                }
            }
        }
        if normalized.count > 19 {
            normalized = String(normalized.prefix(19))
        }
        return clock.date(from: normalized.count == 16 ? normalized + ":00" : normalized)
    }

    private nonisolated static func resolveEndDate(start: Date?, endText: String) -> Date? {
        guard let rawEnd = parseTime(endText) else { return nil }
        if let start, rawEnd <= start {
            return rawEnd.addingTimeInterval(86_400)
        }
        return rawEnd
    }

    var startDate: Date? { cachedStartDate }
    var endDate: Date? { cachedEndDate }

    func canAutomaticallySubmit(at now: Date) -> Bool {
        guard let beginning = startDate, let ending = endDate else { return false }
        return allPointsDone && beginning <= now && now < ending && phase(at: now) == .active
    }

    func phase(at now: Date) -> Phase {
        if serverStatus == "3" { return .done }
        if serverStatus == "4" { return .partial }
        if serverStatus == "5" { return .unavailable }
        if let ending = endDate, now >= ending { return .expired }
        if let startDate { return now < startDate ? .upcoming : .active }
        return serverStatus == "2" || doneCount > 0 ? .active : .unknown
    }

    /// 对齐原版安卓逻辑：进行中与已过期班次均允许补打卡与直接提交（由服务端最终判定已完成/部分巡检）；
    /// 仅已提交、未开始与不可用状态禁止打卡和提交。
    func checkInRestriction(at now: Date) -> String? {
        let phase = phase(at: now)
        switch phase {
        case .active, .expired: return nil
        case .done, .partial: return "任务已提交"
        default: return phase.rawValue
        }
    }

    func submissionRestriction(at now: Date) -> String? {
        checkInRestriction(at: now)
    }
}

struct Point: Identifiable, Codable {
    let id: String
    let recordId: String
    let name: String
    let area: String
    var status: String
    var worker: String
    var finish: String
    var kind: String? = nil

    var isDone: Bool {
        let s = status.trimmingCharacters(in: .whitespacesAndNewlines)
        return s == "3" || s == "已巡检" || s == "已完成"
    }
    var supportsTapCheckIn: Bool {
        kind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "point" && !recordId.isEmpty
    }
    var isEquipmentPoint: Bool {
        kind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "equipment"
    }
    var timeText: String {
        let f = finish.trimmingCharacters(in: .whitespacesAndNewlines)
        guard f.count >= 16,
              !f.hasPrefix("1900-01-01"),
              !f.hasPrefix("1970-01-01") else { return "" }
        let normalized = f.replacingOccurrences(of: "T", with: " ")
        return String(normalized.dropFirst(11).prefix(5))
    }
    /// 已完成显示「时间 姓名」，未完成显示「暂未巡检」
    var dateLine: String {
        if isDone {
            let t = timeText
            if t.isEmpty { return worker.isEmpty ? "已巡检" : worker }
            return worker.isEmpty ? t : "\(t)  \(worker)"
        }
        return "暂未巡检"
    }
}

@MainActor
final class PatrolStore: ObservableObject {
    @Published var shifts: [Shift] = []
    @Published var loading = false
    @Published var error: String?
    @Published private(set) var updatedAt: Date?
    @Published private(set) var checkingInRecords = Set<String>()
    @Published private(set) var submittingShiftID: String?
    @Published private(set) var locatingForSubmission = false
    nonisolated(unsafe) private var pointRefreshes: [String: Task<Void, Never>] = [:]

    let demonstration: Bool
    private var loadedUnit = ""
    private var loadedDate = ""
    private var loadRequestID = UUID()

    private static var sharedShiftsCache: [String: (shifts: [Shift], savedAt: Date)] = [:]

    static func clearCache() {
        sharedShiftsCache.removeAll()
    }

    private static func cacheKey(unit: String, date: String) -> String {
        "\(Net.server)|\(Net.shared.userid)|\(unit)|\(date)"
    }

    private static func diskCacheKey(unit: String, date: String) -> String {
        "patrol_shifts_v1|\(unit)|\(date)"
    }

    private static func pointsDiskKey(shiftID: String) -> String {
        "patrol_points_v1|\(shiftID)"
    }

    private static func savePointsToDisk(_ points: [Point], shiftID: String) {
        guard !shiftID.isEmpty, !points.isEmpty else { return }
        DiskSWRCache.shared.save(points, namespace: DiskSWRCache.currentNamespace(), key: pointsDiskKey(shiftID: shiftID))
    }

    nonisolated static func decodeShifts(
        from taskRows: [[String: Any]],
        existingPointsByShiftID: [String: [Point]] = [:],
        userMap: [String: String] = [:]
    ) -> [Shift] {
        var out: [Shift] = []
        out.reserveCapacity(taskRows.count)
        var seenShiftIDs = Set<String>()
        for t in taskRows {
            let rid = Net.str(t, "id")
            guard !rid.isEmpty, seenShiftIDs.insert(rid).inserted else { continue }
            var s = Shift(id: rid,
                          name: Net.str(t, "name"),
                          start: Net.str(t, "startTime"),
                          end: Net.str(t, "endTime"),
                          resultId: Net.str(t, "resultId"))
            s.serverStatus = Net.str(t, "status")
            s.isTemporary = Net.str(t, "patrolModelId") == "temp"
            s.content = Net.str(t, "content")
            let type = Net.str(t, "type")
            if !type.isEmpty { s.patrolType = type }
            let result = Net.str(t, "workResult").trimmingCharacters(in: .whitespacesAndNewlines)
            s.workResult = result.lowercased() == "null" ? "" : result
            let resolvedIssuer = WorkOrderIssuerInfo.resolve(dicts: [t], userDirectory: userMap)
            if !resolvedIssuer.person.isEmpty { s.issuer = resolvedIssuer.person }
            let rawIssuerID = ["insuser", "insUser", "createUserId", "createBy", "submitUser", "startUserId"]
                .lazy
                .map { PlantReadingValue.clean(Net.str(t, $0)) }
                .first { !$0.isEmpty }
            if let rawIssuerID { s.issuerID = rawIssuerID }
            if !resolvedIssuer.time.isEmpty { s.issuedAt = resolvedIssuer.time }
            s.points = existingPointsByShiftID[rid] ?? []
            out.append(s)
        }
        return out
    }

    /// 首页加载 `getPatrolRecord4APP.do` 后直接把当日班次写入巡检共享缓存，点进「巡检任务」0ms 秒开免重复请求。
    static func seedFromHome(rows taskRows: [[String: Any]], unit: String, date: String) {
        guard !unit.isEmpty, !date.isEmpty else { return }
        let ckey = cacheKey(unit: unit, date: date)
        let existingPoints: [String: [Point]] = Dictionary(
            uniqueKeysWithValues: (sharedShiftsCache[ckey]?.shifts ?? []).map { ($0.id, $0.points) }
        )
        UserDirectoryCache.shared.learn(from: taskRows)
        let decoded = decodeShifts(from: taskRows, existingPointsByShiftID: existingPoints, userMap: UserDirectoryCache.shared.namesByID)
        let now = Date()
        sharedShiftsCache[ckey] = (shifts: decoded, savedAt: now)
        if sharedShiftsCache.count > 12 {
            if let oldest = sharedShiftsCache.min(by: { $0.value.savedAt < $1.value.savedAt })?.key,
               oldest != ckey {
                sharedShiftsCache.removeValue(forKey: oldest)
            }
        }
        // 点位单独持久化于 patrol_points_v1|<shiftId>，避免首页班次摘要覆盖已缓存点位
        DiskSWRCache.shared.save(decoded, namespace: DiskSWRCache.currentNamespace(), key: diskCacheKey(unit: unit, date: date))
    }

    private func syncCurrentShiftsToCache(savingPointsFor shiftID: String? = nil) {
        guard !demonstration, !loadedUnit.isEmpty, !loadedDate.isEmpty else { return }
        let ckey = Self.cacheKey(unit: loadedUnit, date: loadedDate)
        Self.sharedShiftsCache[ckey] = (shifts: shifts, savedAt: updatedAt ?? Date())
        DiskSWRCache.shared.save(shifts, namespace: DiskSWRCache.currentNamespace(), key: Self.diskCacheKey(unit: loadedUnit, date: loadedDate))
        if let shiftID, let matched = shifts.first(where: { $0.id == shiftID }), !matched.points.isEmpty {
            Self.savePointsToDisk(matched.points, shiftID: shiftID)
        }
    }

    /// 优先从独立点位 SWR 缓存（内存/磁盘）立即回填点位，返回缓存是否仍在新鲜期内
    func hydrateCachedPoints(for shiftID: String) async -> Bool {
        guard !demonstration, !shiftID.isEmpty else { return false }
        let ns = DiskSWRCache.currentNamespace()
        let key = Self.pointsDiskKey(shiftID: shiftID)
        if let hit = await DiskSWRCache.shared.load([Point].self, namespace: ns, key: key, freshTTL: 20, maxStaleTTL: 24 * 3600),
           !hit.value.isEmpty {
            if let idx = shifts.firstIndex(where: { $0.id == shiftID }) {
                if shifts[idx].points.isEmpty {
                    shifts[idx].points = hit.value
                }
            }
            return hit.isFresh
        }
        return false
    }

    init(demonstration: Bool) {
        self.demonstration = demonstration
    }

    deinit {
        for task in pointRefreshes.values {
            task.cancel()
        }
    }

    func load(unit: String, date: String, isAggregate: Bool = false, forceRefresh: Bool = false) async {
        if demonstration {
            if shifts.isEmpty { shifts = Self.sampleShifts(date: date) }
            updatedAt = Date()
            return
        }
        guard !unit.isEmpty else { return }
        let reqID = UUID()
        loadRequestID = reqID
        let ckey = Self.cacheKey(unit: unit, date: date)
        Task { await UserDirectoryCache.shared.ensureLoaded() }
        var freshlySeeded = false
        if loadedUnit != unit || loadedDate != date || shifts.isEmpty {
            if let cached = Self.sharedShiftsCache[ckey] {
                shifts = cached.shifts
                updatedAt = cached.savedAt
                freshlySeeded = !forceRefresh && Date().timeIntervalSince(cached.savedAt) < 45
            } else if let disk = await DiskSWRCache.shared.load(
                [Shift].self,
                namespace: DiskSWRCache.currentNamespace(),
                key: Self.diskCacheKey(unit: unit, date: date),
                freshTTL: 45,
                maxStaleTTL: 24 * 3600
            ) {
                guard !Task.isCancelled, loadRequestID == reqID else { return }
                shifts = disk.value
                updatedAt = disk.savedAt
                Self.sharedShiftsCache[ckey] = (shifts: disk.value, savedAt: disk.savedAt)
                freshlySeeded = !forceRefresh && disk.isFresh
            } else {
                guard !Task.isCancelled, loadRequestID == reqID else { return }
                if loadedUnit != unit || loadedDate != date {
                    shifts = []
                    updatedAt = nil
                }
            }
            guard !Task.isCancelled, loadRequestID == reqID else { return }
            loadedUnit = unit
            loadedDate = date
        }
        if freshlySeeded {
            loading = false
            error = nil
            return
        }
        let hasCached = !shifts.isEmpty
        if !hasCached { loading = true }
        error = nil
        defer { if loadRequestID == reqID { loading = false } }
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_Patrol/timeEfficiency/patrolRecord/getPatrolRecord4APP.do",
                ["unitId": unit, "userid": Net.shared.userid, "type": "P",
                 "patrolDate": date, "page": "1", "rows": "100"])
            try Task.checkCancellation()
            guard loadRequestID == reqID else { return }
            let rawTasks = Net.dict(raw)["content1"]
            let taskRows: [[String: Any]]
            if let rawTasks, !(rawTasks is NSNull) {
                taskRows = Net.array(rawTasks)
            } else if isAggregate {
                taskRows = []
            } else {
                throw APIError.message("服务未返回任务列表")
            }
            UserDirectoryCache.shared.learn(from: taskRows)
            let userMap = UserDirectoryCache.shared.namesByID
            let existingPoints = Dictionary(uniqueKeysWithValues: shifts.map { ($0.id, $0.points) })
            let out = Self.decodeShifts(from: taskRows, existingPointsByShiftID: existingPoints, userMap: userMap)
            shifts = out
            let now = Date()
            updatedAt = now
            Self.sharedShiftsCache[ckey] = (shifts: out, savedAt: now)
            if Self.sharedShiftsCache.count > 12 {
                if let oldest = Self.sharedShiftsCache.min(by: { $0.value.savedAt < $1.value.savedAt })?.key,
                   oldest != ckey {
                    Self.sharedShiftsCache.removeValue(forKey: oldest)
                }
            }
            DiskSWRCache.shared.save(out, namespace: DiskSWRCache.currentNamespace(), key: Self.diskCacheKey(unit: unit, date: date))
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && loadRequestID == reqID {
                self.error = error.localizedDescription
            }
        }
    }

    func loadPoints(recordId: String) async throws -> [Point] {
        let raw = try await Net.shared.query(
            "SIPAIIS_Patrol/timeEfficiency/patrolPoint/getPatrolPointForRecord4APP.do",
            ["patrolRecordId": recordId, "type": "P"])
        guard let records = Net.objectRows(Net.dict(raw)["result"]) else {
            throw APIError.message("服务未返回点位列表")
        }
        UserDirectoryCache.shared.learn(from: records)
        let userMap = UserDirectoryCache.shared.namesByID
        var seenPointIDs = Set<String>()
        return records.compactMap { d -> Point? in
            let pid = Net.str(d, "id")
            guard !pid.isEmpty, seenPointIDs.insert(pid).inserted else { return nil }
            let section = Net.str(d, "processSectionName")
            let record = Net.str(d, "recordId").trimmingCharacters(in: .whitespacesAndNewlines)
            let rawWorkerName = PlantReadingValue.clean(Net.str(d, "workerName"))
            let rawWorkerCaption = PlantReadingValue.clean(Net.str(d, "workerCaption"))
            let rawWorkerID = PlantReadingValue.clean(Net.str(d, "workerId"))
            let resolvedWorker: String = {
                if !rawWorkerName.isEmpty { return rawWorkerName }
                if !rawWorkerCaption.isEmpty { return rawWorkerCaption }
                if let mapped = userMap[rawWorkerID], !mapped.isEmpty { return mapped }
                if rawWorkerID == Net.shared.userid, !Net.shared.caption.isEmpty { return Net.shared.caption }
                // 避免原始 32 位 UUID 直接裸露在点位卡片上
                let stripped = rawWorkerID.replacingOccurrences(of: "-", with: "")
                if stripped.count >= 24 && stripped.allSatisfy({ $0.isHexDigit }) { return "" }
                return rawWorkerID
            }()
            return Point(id: pid,
                         recordId: ["null", "<null>"].contains(record.lowercased()) ? "" : record,
                         name: Net.str(d, "name"),
                         area: section.isEmpty ? Net.str(Net.dict(d["processSection"]), "name") : section,
                         status: Net.str(d, "status"),
                         worker: resolvedWorker,
                         finish: Net.str(d, "finishDt"), kind: Net.str(d, "type"))
        }
    }

    func loadDetail(_ id: String, preserveLocalDone: Bool = false) async throws {
        guard !demonstration else { return }
        let fetched = try await loadPoints(recordId: id)
        try Task.checkCancellation()
        if let index = shifts.firstIndex(where: { $0.id == id }) {
            var merged = fetched
            if preserveLocalDone {
                let localDone = Dictionary(
                    shifts[index].points.filter(\.isDone).map { ("\($0.id)|\($0.recordId)", $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                for i in merged.indices where !merged[i].isDone {
                    let key = "\(merged[i].id)|\(merged[i].recordId)"
                    if let confirmed = localDone[key] {
                        merged[i] = confirmed
                    }
                }
            }
            shifts[index].points = merged
            syncCurrentShiftsToCache(savingPointsFor: id)
        } else {
            Self.savePointsToDisk(fetched, shiftID: id)
        }
    }

    func checkIn(_ point: Point, shiftID: String) async throws {
        guard !demonstration, !Net.shared.token.isEmpty else {
            throw APIError.message("请先登录正式巡检账号")
        }
        guard submittingShiftID == nil else { throw APIError.message("任务正在提交") }
        guard let shift = shifts.first(where: { $0.id == shiftID }),
              var current = shift.points.first(where: { $0.recordId == point.recordId && $0.id == point.id }) else {
            throw APIError.message("未找到该点位，请刷新后重试")
        }
        if let restriction = shift.checkInRestriction(at: Date()) { throw APIError.message(restriction) }
        guard current.supportsTapCheckIn else { throw APIError.message("此点位无法直接打卡，请按点位要求核验") }
        guard !current.isDone else { throw APIError.message("此点位已打卡") }
        guard checkingInRecords.insert(current.recordId).inserted else { throw APIError.message("该点位正在打卡") }
        defer { checkingInRecords.remove(current.recordId) }

        do {
            let raw = try await Net.shared.post(
                "SIPAIIS_Patrol/timeEfficiency/patrolRecord/updatePatrolPointByAPP.do",
                ["id": current.recordId])
            guard Net.str(Net.dict(raw), "code") == "1" else {
                throw APIError.message(Net.message(raw, fallback: "打卡未完成，请重试"))
            }
            current.status = "3"
        } catch where Net.isUnconfirmedNetworkError(error) {
            // 连接中断或超时时只查询服务端记录，避免自动重复提交。
            guard let points = try? await loadPoints(recordId: shiftID),
                  let confirmed = points.first(where: { $0.id == point.id && $0.recordId == point.recordId && $0.isDone })
            else { throw APIError.message("打卡结果未确认，请刷新点位后再试") }
            current = confirmed
        }
        if let i = shifts.firstIndex(where: { $0.id == shiftID }),
           let j = shifts[i].points.firstIndex(where: { $0.recordId == current.recordId && $0.id == point.id }) {
            shifts[i].points[j] = current
            syncCurrentShiftsToCache(savingPointsFor: shiftID)
        }
        if current.finish.isEmpty || current.worker.isEmpty {
            refreshPointDetails(afterCheckInFor: shiftID)
        }
    }

    private func refreshPointDetails(afterCheckInFor shiftID: String) {
        pointRefreshes[shiftID]?.cancel()
        pointRefreshes[shiftID] = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 350_000_000)
                guard let self else { return }
                let records = try await self.loadPoints(recordId: shiftID)
                try Task.checkCancellation()
                self.mergeConfirmedPointDetails(records, shiftID: shiftID)
            } catch { }
            if !Task.isCancelled { self?.pointRefreshes[shiftID] = nil }
        }
    }

    private func mergeConfirmedPointDetails(_ records: [Point], shiftID: String) {
        guard let index = shifts.firstIndex(where: { $0.id == shiftID }) else { return }
        var points = shifts[index].points
        for position in points.indices where points[position].isDone {
            let point = points[position]
            guard let record = records.first(where: { $0.isDone && $0.id == point.id && $0.recordId == point.recordId })
            else { continue }
            if !record.worker.isEmpty { points[position].worker = record.worker }
            if !record.finish.isEmpty { points[position].finish = record.finish }
        }
        shifts[index].points = points
        syncCurrentShiftsToCache(savingPointsFor: shiftID)
    }

    func refreshEquipmentPoint(_ point: Point, shiftID: String) async {
        for delay in [0, 400_000_000, 800_000_000] {
            if delay > 0 {
                do { try await Task.sleep(nanoseconds: UInt64(delay)) }
                catch { return }
            }
            guard let records = try? await loadPoints(recordId: shiftID),
                  let confirmed = records.first(where: { $0.id == point.id && $0.isDone }),
                  let i = shifts.firstIndex(where: { $0.id == shiftID }),
                  let j = shifts[i].points.firstIndex(where: { $0.id == point.id && $0.isEquipmentPoint })
            else { continue }
            shifts[i].points[j] = confirmed
            syncCurrentShiftsToCache(savingPointsFor: shiftID)
            return
        }
    }

    func submit(shiftID: String, remarks: String, location: PatrolSubmissionLocation,
                automatic: Bool = false) async throws {
        guard !demonstration, !Net.shared.token.isEmpty, !Net.shared.userid.isEmpty else {
            throw APIError.authenticationRequired
        }
        guard submittingShiftID == nil, checkingInRecords.isEmpty else {
            throw APIError.message("请等当前打卡结束后再提交")
        }
        guard let shift = shifts.first(where: { $0.id == shiftID }) else {
            throw APIError.message("任务列表已刷新，请先返回刷新")
        }
        if let restriction = shift.submissionRestriction(at: Date()) { throw APIError.message(restriction) }
        try checkAutomaticSubmission(shiftID, enabled: automatic)

        submittingShiftID = shiftID
        locatingForSubmission = true
        defer {
            locatingForSubmission = false
            submittingShiftID = nil
        }
        let workerID = Net.shared.userid
        let fix = try await location.read(timeoutSeconds: automatic ? 6 : 15)
        locatingForSubmission = false
        guard Net.shared.userid == workerID else { throw APIError.authenticationRequired }
        guard let liveShift = shifts.first(where: { $0.id == shiftID }) else {
            throw APIError.message("任务列表已刷新，请返回重新进入后再提交")
        }
        if let restriction = liveShift.submissionRestriction(at: Date()) { throw APIError.message(restriction) }
        try checkAutomaticSubmission(shiftID, enabled: automatic)
        let result = try await Net.shared.postJSONArray(
            "SIPAIIS_Patrol/timeEfficiency/workerPosition/saveBatch.do",
            [fix.payload(for: shiftID, workerID: workerID)])
        guard Net.str(Net.dict(result), "code") == "1" else {
            throw APIError.message(Net.message(result, fallback: "现场位置上传失败"))
        }
        guard Net.shared.userid == workerID else { throw APIError.authenticationRequired }
        if let latestShift = shifts.first(where: { $0.id == shiftID }),
           let restriction = latestShift.submissionRestriction(at: Date()) {
            throw APIError.message(restriction)
        }
        try checkAutomaticSubmission(shiftID, enabled: automatic)
        let response: Any
        do {
            response = try await Net.shared.post(
                "SIPAIIS_Patrol/timeEfficiency/patrolRecord/updatePatrolRecordByAPP.do",
                ["id": shiftID, "workResult": remarks, "workerId": workerID])
        } catch where Net.isUnconfirmedNetworkError(error) {
            throw APIError.message("提交结果未确认，请返回任务列表刷新查看")
        }
        guard Net.str(Net.dict(response), "code") == "1" else {
            throw APIError.message(Net.message(response, fallback: "任务提交未完成，请重试"))
        }
        if let index = shifts.firstIndex(where: { $0.id == shiftID }) {
            shifts[index].serverStatus = shifts[index].allPointsDone ? "3" : "4"
            shifts[index].workResult = remarks
            syncCurrentShiftsToCache()
        }
    }

    private func checkAutomaticSubmission(_ shiftID: String, enabled: Bool) throws {
        guard enabled else { return }
        try Task.checkCancellation()
        guard UIApplication.shared.applicationState != .background else {
            throw APIError.message("请返回巡检页面后提交")
        }
        guard shifts.first(where: { $0.id == shiftID })?.canAutomaticallySubmit(at: Date()) == true else {
            throw APIError.message("自动提交条件已变化，请刷新任务后重试")
        }
    }

    private static let sampleFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    func markSample(_ point: Point, shiftID: String) {
        guard demonstration, let i = shifts.firstIndex(where: { $0.id == shiftID }),
              let j = shifts[i].points.firstIndex(where: { $0.id == point.id }),
              !shifts[i].points[j].isDone else { return }
        shifts[i].points[j].status = "3"
        shifts[i].points[j].worker = "演示员"
        shifts[i].points[j].finish = Self.sampleFormatter.string(from: Date())
    }

    private static func sampleShifts(date: String) -> [Shift] {
        func make(_ id: String, _ name: String, _ temporary: Bool, _ names: [String]) -> Shift {
            var shift = Shift(id: id, name: name, start: date + " 08:00",
                              end: date + " 17:00", resultId: "")
            shift.isTemporary = temporary
            shift.content = "巡检流程演示"
            shift.points = names.enumerated().map { index, name in
                Point(id: "\(id)-\(index)", recordId: id, name: name,
                      area: "示例区域", status: "1", worker: "", finish: "")
            }
            return shift
        }
        return [make("daily", "日常巡检（演示）", false, ["进水泵房", "配电间"]),
                make("daily-next", "第二班巡检（演示）", false, ["出水池"]),
                make("temp", "临时巡检（演示）", true, ["仪表间"])]
    }
}

struct PatrolScreen: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var store: PatrolStore
    init(demonstration: Bool = false) {
        _store = StateObject(wrappedValue: PatrolStore(demonstration: demonstration))
    }
    private var visibleShifts: [Shift] {
        store.shifts.filter { $0.isTemporary == (tabIndex == 1) }
    }
    @State private var tabIndex = 0        // 0=日常 1=临时
    @GestureState private var tabDragOffset: CGFloat = 0
    @State private var listVisible = false
    @State private var didPullToRefresh = false
    @State private var selectedShiftID: String?
    @State private var lastLoadedKey = ""
    @State private var pendingReloadKey: String?

    var body: some View {
        Group {
            if store.demonstration {
                StackNavigation { taskList }
            } else {
                taskList
            }
        }
        .task(id: "\(app.unit)|\(app.date)") {
            let key = "\(app.unit)|\(app.date)"
            if store.updatedAt != nil && store.error == nil && lastLoadedKey == key { return }
            if !listVisible && !store.shifts.isEmpty && selectedShiftID != nil {
                pendingReloadKey = key
                return
            }
            pendingReloadKey = nil
            await loadForCurrentKey(key)
        }
        .onChange(of: app.foregroundRefresh) { _ in
            guard listVisible else { return }
            let key = "\(app.unit)|\(app.date)"
            Task { await loadForCurrentKey(key, forceRefresh: true) }
        }
    }

    private func loadForCurrentKey(_ key: String, forceRefresh: Bool = false) async {
        await store.load(unit: app.unit, date: app.date, isAggregate: app.isAggregateUnit, forceRefresh: forceRefresh)
        if store.error == nil && "\(app.unit)|\(app.date)" == key {
            lastLoadedKey = key
        }
    }

    private var taskList: some View {
        content
            .hideSystemNavBar()
            .push(item: $selectedShiftID) { id in
                PatrolDetailScreen(store: store, shiftId: id)
                    .id(id)
            }
            .onAppear {
                listVisible = true
                if let pending = pendingReloadKey {
                    pendingReloadKey = nil
                    let currentKey = "\(app.unit)|\(app.date)"
                    if pending == currentKey && lastLoadedKey != currentKey {
                        Task { await loadForCurrentKey(currentKey) }
                    }
                }
            }
            .onDisappear { listVisible = false }
    }

    private var content: some View {
        VStack(spacing: 0) {
            // 标题栏
            BlueHeader(title: store.demonstration ? "本地演示 · 今日巡检任务" : "今日巡检任务",
                       trailing: AnyView(
                           HStack(spacing: 4) {
                               if !store.demonstration && app.orgUnits.count > 1 {
                                   let unitPill = HeaderGlassPill(subtlePillOnLegacy: true) {
                                       HStack(spacing: 2) {
                                           Text(app.unitName)
                                               .font(.caption.weight(.medium))
                                               .lineLimit(1)
                                               .frame(maxWidth: 64, alignment: .trailing)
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
                               if store.loading {
                                   ProgressView()
                                       .tint(.white)
                                       .scaleEffect(0.85)
                                       .frame(width: 44, height: 44)
                                       .accessibilityLabel("正在刷新任务")
                               } else {
                                   HeaderGlassCircleButton(systemName: "arrow.clockwise", accessibilityLabel: "刷新任务", fontSize: 14, hitWidth: 44) {
                                       Task { await refreshTasks() }
                                   }
                               }
                           }
                       ),
                       back: store.demonstration ? nil : { dismiss() })

            // 日常 / 临时 分段切换（轻薄精巧比例，与下方立体卡片协调对齐）
            patrolSegmentedBar
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 4)
                .background(C.bg)

            // 列表（采用 PullRefreshScrollView + LazyVStack，消除 iOS 15 List + TimelineView 刷新跳动）
            PullRefreshScrollView(
                updatedAt: store.updatedAt,
                centerShortContent: visibleShifts.isEmpty && !(store.updatedAt == nil && store.shifts.isEmpty && store.error == nil),
                softEdges: .bottom,
                refresh: { await refreshTasks() }
            ) {
                if store.updatedAt == nil && store.shifts.isEmpty && store.error == nil {
                    WorkOrderSkeletonList(horizontalPadding: 12, topPadding: 6)
                } else if visibleShifts.isEmpty {
                    let emptySymbol: String = {
                        if store.error != nil { return "exclamationmark.triangle" }
                        if #available(iOS 16.0, *) { return "checklist" }
                        return "list.bullet.rectangle"
                    }()
                    EmptyHint(
                        text: store.error ?? "暂无任务",
                        systemImage: emptySymbol,
                        isError: store.error != nil,
                        actionTitle: store.error != nil ? "重试" : nil,
                        action: store.error != nil ? {
                            Task { await loadForCurrentKey("\(app.unit)|\(app.date)", forceRefresh: true) }
                        } : nil
                    )
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                } else {
                    LazyVStack(spacing: 12) {
                        if let error = store.error {
                            HStack(spacing: 8) {
                                Text(error).font(.footnote).foregroundColor(C.errorText)
                                Spacer(minLength: 4)
                                Button("重试") {
                                    Task { await loadForCurrentKey("\(app.unit)|\(app.date)", forceRefresh: true) }
                                }
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .buttonStyle(.bordered)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(C.dangerRed.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        } else if didPullToRefresh, let updatedAt = store.updatedAt {
                            HStack {
                                Text("上次更新 " + updatedAt.formatted(.dateTime.hour().minute()))
                                    .font(.footnote).foregroundColor(C.sub)
                                    .monospacedDigit()
                                    .accessibilityIdentifier("patrol-last-refresh")
                                Spacer()
                            }
                            .padding(.horizontal, 2)
                        }
                        TimelineView(.everyMinute) { clock in
                            LazyVStack(spacing: 12) {
                                ForEach(visibleShifts) { shift in
                                    Button { selectedShiftID = shift.id } label: {
                                        shiftCard(shift, phase: shift.phase(at: clock.date))
                                            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                    }
                                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                                    .accessibilityIdentifier("shift-" + shift.id)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
                    .padding(.bottom, 16)
                }
            }
            .accessibilityIdentifier("patrol-task-list")
            .background(C.bg)
        }
        .background(C.bg, ignoresSafeAreaEdges: .bottom)
    }

    private var shiftListRowBackground: Color {
        if #available(iOS 16.0, *) {
            return .clear
        } else {
            return C.bg
        }
    }

    @ViewBuilder
    private var patrolSegmentedBar: some View {
        let isDark = colorScheme == .dark
        GeometryReader { geo in
            let inset: CGFloat = 3
            let halfWidth = max(1, (geo.size.width - inset * 2) / 2)
            let baseOffset: CGFloat = tabIndex == 0 ? 0 : halfWidth
            let clampedOffset = min(max(baseOffset + tabDragOffset, 0), halfWidth)
            let visualActiveIndex = clampedOffset >= halfWidth * 0.5 ? 1 : 0
            let dragSwitch = DragGesture(minimumDistance: 12)
                .updating($tabDragOffset) { value, state, _ in
                    guard abs(value.translation.width) > abs(value.translation.height) else { return }
                    state = value.translation.width
                }
                .onEnded { value in
                    guard abs(value.translation.width) >= 12,
                          abs(value.translation.width) > abs(value.translation.height) else { return }
                    let projected = baseOffset + value.predictedEndTranslation.width * 0.45
                    let next = projected >= halfWidth * 0.5 ? 1 : 0
                    if reduceMotion {
                        if tabIndex != next {
                            Haptics.selection()
                            tabIndex = next
                        }
                    } else {
                        withAnimation(.interactiveSpring(response: 0.24, dampingFraction: 0.86)) {
                            if tabIndex != next {
                                Haptics.selection()
                                tabIndex = next
                            }
                        }
                    }
                }

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(isDark ? Color(hex: 0x16181F) : C.surface)
                    .shadow(color: Color.black.opacity(isDark ? 0.32 : 0.045), radius: 3, x: 0, y: 1.5)
                    .overlay(
                        Capsule().strokeBorder(
                            LinearGradient(
                                colors: isDark
                                    ? [Color.black.opacity(0.45), Color.white.opacity(0.10)]
                                    : [Color.black.opacity(0.08), Color.white.opacity(0.85)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.85
                        )
                    )

                // 实心品牌蓝立体滑块（轻薄 32pt，与下方 3D 卡片同源光影）
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [
                                isDark ? Color(hex: 0x4876FF) : Color(hex: 0x426CFF),
                                C.bar,
                                isDark ? Color(hex: 0x1E3CE0) : Color(hex: 0x1E3BE0)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .overlay(
                        Capsule().strokeBorder(
                            LinearGradient(
                                colors: [Color.white.opacity(isDark ? 0.34 : 0.44), Color.clear, Color.black.opacity(0.18)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.85
                        )
                    )
                    .shadow(color: C.bar.opacity(isDark ? 0.42 : 0.30), radius: 5, x: 0, y: 2)
                    .frame(width: halfWidth, height: 32)
                    .padding(.leading, inset)
                    .offset(x: clampedOffset)
                    .allowsHitTesting(false)

                HStack(spacing: 0) {
                    patrolTabButton(title: "日常", index: 0, visualActive: visualActiveIndex == 0, id: "dailyTab")
                    patrolTabButton(title: "临时", index: 1, visualActive: visualActiveIndex == 1, id: "temporaryTab")
                }
                .padding(inset)
            }
            .highPriorityGesture(dragSwitch)
            .animation(reduceMotion ? nil : .interactiveSpring(response: 0.24, dampingFraction: 0.86), value: tabIndex)
            .animation(reduceMotion ? nil : .interactiveSpring(response: 0.24, dampingFraction: 0.86), value: tabDragOffset == 0)
        }
        .frame(height: 38)
    }

    private func patrolTabButton(title: String, index: Int, visualActive: Bool, id: String) -> some View {
        let selected = tabIndex == index
        return Button {
            guard tabIndex != index else { return }
            Haptics.selection()
            tabIndex = index
        } label: {
            Text(title)
                .tracking(1.5)
                .font(.system(size: 14, weight: visualActive ? .semibold : .medium))
                .foregroundColor(visualActive ? .white : C.bodyText)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func refreshTasks() async {
        let previous = store.updatedAt
        await loadForCurrentKey("\(app.unit)|\(app.date)", forceRefresh: true)
        if store.updatedAt != previous { didPullToRefresh = true }
    }

    /// 照 item_pro_patrol_task_list.xml（原尺寸与间距 + 真实浮雕 3D 立体质感）
    private func shiftCard(_ s: Shift, phase: Shift.Phase) -> some View {
        let isDark = colorScheme == .dark
        let accent = statusColor(phase)
        let cardShape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let surfaceColors: [Color] = isDark
            ? [Color(hex: 0x2B2F3A), Color(hex: 0x1D2028), Color(hex: 0x15171E)]
            : [Color(hex: 0xFFFFFF), Color(hex: 0xF9FBFE), Color(hex: 0xECF1F8)]
        let bevelColors: [Color] = isDark
            ? [Color.white.opacity(0.32), Color.white.opacity(0.10), Color.black.opacity(0.65)]
            : [Color.white, Color.black.opacity(0.05), Color.black.opacity(0.16)]
        let baseSlabColor: Color = isDark ? Color(hex: 0x090A0E) : Color(hex: 0xC9D3E4)
        let bandLeading = statusBand(phase, trailing: false)
        let bandTrailing = statusBand(phase, trailing: true)

        return VStack(spacing: 0) {
            // 顶部 6pt 立体倒角状态色带（上亮下暗 + 细微折痕）
            ZStack(alignment: .top) {
                HStack(spacing: 0) {
                    Rectangle().fill(bandLeading)
                        .frame(height: 6)
                    Rectangle().fill(bandTrailing)
                        .frame(height: 6)
                }
                LinearGradient(
                    colors: [Color.white.opacity(isDark ? 0.36 : 0.46), .clear, Color.black.opacity(isDark ? 0.25 : 0.10)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 6)
                .allowsHitTesting(false)
            }

            ZStack(alignment: .top) {
                // 状态色带向下投射的微弱环境反光
                HStack(spacing: 0) {
                    LinearGradient(colors: [bandLeading.opacity(isDark ? 0.14 : 0.07), .clear], startPoint: .top, endPoint: .bottom)
                    LinearGradient(colors: [bandTrailing.opacity(isDark ? 0.14 : 0.07), .clear], startPoint: .top, endPoint: .bottom)
                }
                .frame(height: 22)
                .allowsHitTesting(false)

                VStack(alignment: .leading, spacing: 7) {
                    HStack(alignment: .top, spacing: 8) {
                        Text(s.name)
                            .font(.system(size: 16.5, weight: .semibold))
                            .foregroundColor(C.text)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        StatusPill(text: phase.rawValue, color: accent)
                    }

                    Text("任务时间：" + s.rangeText)
                        .font(.system(size: 13).monospacedDigit())
                        .foregroundColor(C.sub)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Text(s.content.isEmpty ? "生产巡检" : s.content)
                        .font(.system(size: 14.5))
                        .foregroundColor(C.bodyText)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 15)
            }
        }
        .background(LinearGradient(colors: surfaceColors, startPoint: .top, endPoint: .bottom))
        .clipShape(cardShape)
        // 顶部受光内高光 + 四周斜切 3D 倒角边
        .overlay(
            cardShape.strokeBorder(
                LinearGradient(colors: bevelColors, startPoint: .top, endPoint: .bottom),
                lineWidth: 1.15
            )
        )
        .overlay(
            cardShape
                .strokeBorder(
                    LinearGradient(
                        colors: [Color.white.opacity(isDark ? 0.18 : 0.70), .clear, .clear],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1.0
                )
                .padding(1)
                .allowsHitTesting(false)
        )
        // 底部 3D 物理厚度底座 + 深层悬空投影（贴合卡片真实尺寸，零撑高风险）
        .background {
            cardShape
                .fill(baseSlabColor)
                .overlay(
                    cardShape.strokeBorder(
                        Color.white.opacity(isDark ? 0.06 : 0.35),
                        lineWidth: 0.6
                    )
                )
                .offset(y: 3)
                .shadow(color: Color.black.opacity(isDark ? 0.62 : 0.14), radius: isDark ? 8 : 10, x: 0, y: 6)
                .shadow(color: Color.black.opacity(isDark ? 0.45 : 0.07), radius: 2, x: 0, y: 2)
        }
        .padding(.bottom, 3)
    }

    private func statusBand(_ phase: Shift.Phase, trailing: Bool) -> Color {
        switch phase {
        case .done:
            return C.doneBand
        case .partial:
            return trailing ? C.expiredBand : C.bar
        case .active:
            return C.bar
        case .expired:
            return C.expiredBand
        default:
            return Color(uiColor: .systemGray3)
        }
    }

    private func statusColor(_ phase: Shift.Phase) -> Color {
        switch phase {
        case .done: return C.doneText
        case .partial: return C.warnOrange
        case .expired: return C.dangerRed
        case .active: return C.barAccent
        default: return C.sub
        }
    }
}

// MARK: - 任务详情（照 activity_patrol_detail.xml + item_pro_point.xml）

struct PatrolDetailScreen: View {
    @EnvironmentObject var app: AppState
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var store: PatrolStore
    let shiftId: String
    @Environment(\.dismiss) private var dismiss
    private enum DetailRoute: Identifiable {
        case report
        case equipment(EquipmentSelection)
        var id: String {
            switch self {
            case .report: return "report"
            case .equipment(let sel): return "equ-\(sel.id)"
            }
        }
    }

    @State private var activeRoute: DetailRoute?
    @State private var detailsError: String?
    @State private var loadingDetails = false
    @State private var confirmLeaveWithFailedPhotos = false

    private struct PhotoReviewBatch: Identifiable {
        let id = UUID()
        let drafts: [UploadPhotoDraft]
    }

    @State private var showRemarks = false
    @State private var showCamera = false
    @State private var showLibrary = false
    @State private var photoSheetDismissed = true
    @State private var pendingPhotoReview: [UploadPhotoDraft]?
    @State private var activePhotoReview: PhotoReviewBatch?
    @State private var uploadedAssetIDs: Set<String> = []
    @State private var uploadedFingerprints: Set<String> = []
    @State private var importingPhotoCount = 0
    @State private var uploadingPhotos = false
    @State private var uploadingPhotoStep = 0
    @State private var uploadingPhotoCount = 0
    @State private var uploadedPhotoCount = 0
    @State private var failedUploadPhotos: [UploadPhotoDraft] = []
    @State private var photoUploadError: String?
    @State private var confirmClearFailedPhotos = false
    private struct EquipmentSelection: Identifiable {
        var id: String { point.id }
        let point: Point
        let shift: Shift
    }

    @State private var confirmSubmission = false
    @State private var pendingRemarks = ""
    @State private var submissionMessage: String?
    @State private var pointErrors: [String: String] = [:]
    @State private var isVisible = false
    @State private var draftRemarksPreview = ""
    @State private var showUncheckedOnly = false

    private var shift: Shift? { store.shifts.first { $0.id == shiftId } }
    private var submittingShift: Bool { store.submittingShiftID == shiftId }
    private let cols = [GridItem(.adaptive(minimum: 158), spacing: 10)]

    private func phaseColor(_ phase: Shift.Phase) -> Color {
        switch phase {
        case .done: return C.doneText
        case .partial: return C.warnOrange
        case .expired: return C.dangerRed
        case .active: return C.barAccent
        default: return C.sub
        }
    }

    var body: some View {
        patrolDetailWithPresentations
    }

    private var patrolDetailWithPresentations: some View {
        patrolDetailWithAlerts
            .push(item: $activeRoute) { route in
                switch route {
                case .report:
                    FaultReportScreen(patrolRecordID: shiftId).environmentObject(app)
                case .equipment(let selection):
                    PatrolEquDetailScreen(point: selection.point, shift: selection.shift, unit: app.unit) {
                        await store.refreshEquipmentPoint(selection.point, shiftID: shiftId)
                        app.patrolRevision += 1
                        let stillOnThisEquipment: Bool = {
                            if case .equipment(let cur) = activeRoute {
                                return cur.id == selection.point.id
                            }
                            return false
                        }()
                        if isVisible || stillOnThisEquipment {
                            await submitWhenComplete()
                        }
                    }
                }
            }
            .background {
                Color.clear.fullScreenCover(isPresented: $showCamera, onDismiss: {
                    photoSheetDismissed = true
                    DispatchQueue.main.async {
                        presentPendingPhotoReviewIfReady()
                    }
                }) {
                    SingleCameraDraftPicker(
                        quality: 0.72,
                        onStartImport: { importingPhotoCount = 1 },
                        onComplete: { draft in
                            importingPhotoCount = 0
                            if let draft { handlePickedSupplementPhotos([draft]) }
                        }
                    )
                    .ignoresSafeArea()
                }
            }
            .background {
                Color.clear.sheet(isPresented: $showLibrary, onDismiss: {
                    photoSheetDismissed = true
                    DispatchQueue.main.async {
                        presentPendingPhotoReviewIfReady()
                    }
                }) {
                    OrderedPhotoLibraryPicker(
                        selectionLimit: 18,
                        quality: 0.72,
                        onStartImport: { count in importingPhotoCount = count },
                        onComplete: { picked in
                            importingPhotoCount = 0
                            handlePickedSupplementPhotos(picked)
                        }
                    )
                }
            }
            .background {
                Color.clear.fullScreenCover(item: $activePhotoReview, onDismiss: {
                    DispatchQueue.main.async {
                        presentPendingPhotoReviewIfReady()
                    }
                }) { batch in
                    WeChatPhotoReviewSheet(
                        mode: .confirmBatch,
                        drafts: batch.drafts,
                        initialIndex: 0,
                        confirmTitle: "上传",
                        orderContext: [shift?.name ?? "", "巡检"].filter { !$0.isEmpty }.joined(separator: " "),
                        onConfirm: { confirmed in
                            activePhotoReview = nil
                            guard !confirmed.isEmpty else { return }
                            Task { await uploadSupplementPhotos(confirmed) }
                        },
                        onCancel: {
                            activePhotoReview = nil
                        }
                    )
                }
            }
            .overlay {
                if showRemarks {
                    TaskRemarksDialog(recordId: shiftId, isPresented: $showRemarks) {
                        draftRemarksPreview = currentRemarks
                        submissionMessage = nil
                    }
                    .environmentObject(app)
                    .transition(.opacity)
                }
            }
    }

    private var patrolDetailWithAlerts: some View {
        patrolDetailLifecycle
            .background {
                Color.clear.alert("仍有未上传的现场照片", isPresented: $confirmLeaveWithFailedPhotos) {
                    Button("留在此页", role: .cancel) { }
                    Button("仍要返回", role: .destructive) {
                        failedUploadPhotos = []
                        photoUploadError = nil
                        dismiss()
                    }
                } message: {
                    Text("当前还有 \(failedUploadPhotos.count) 张照片等待续传，现在返回将丢弃这些待传照片。")
                }
            }
            .background {
                Color.clear.alert("是否确认提交任务？", isPresented: $confirmSubmission) {
                    Button("取消", role: .cancel) { }
                    Button("确定") { Task { await submit(remarks: pendingRemarks) } }
                } message: {
                    Text(submissionConfirmMessage)
                }
            }
            .background {
                Color.clear.alert("丢弃待续传照片？", isPresented: $confirmClearFailedPhotos) {
                    Button("取消", role: .cancel) { }
                    Button("丢弃", role: .destructive) {
                        failedUploadPhotos = []
                        photoUploadError = nil
                    }
                } message: {
                    Text("当前还有 \(failedUploadPhotos.count) 张现场照片未上传成功，丢弃后将无法直接续传。")
                }
            }
    }

    private var patrolDetailLifecycle: some View {
        patrolDetailScaffold
            .background(C.bg, ignoresSafeAreaEdges: .bottom)
            .hideSystemNavBar()
            .navigationPopGuard(disableEdgePop: submittingShift || uploadingPhotos || importingPhotoCount > 0 || showRemarks || !failedUploadPhotos.isEmpty)
            .onAppear {
                isVisible = true
                draftRemarksPreview = currentRemarks
                if !store.demonstration && shift?.isSubmitted != true {
                    PatrolSubmissionLocation.warmUpIfAuthorized()
                }
            }
            .onDisappear { isVisible = false }
            .onChange(of: app.foregroundRefresh) { _ in
                guard isVisible, !store.demonstration else { return }
                Task { await loadDetails(quiet: !(shift?.points.isEmpty ?? true), preserveLocalDone: true) }
            }
            .task(id: shiftId) {
                draftRemarksPreview = currentRemarks
                let cachedFresh = await store.hydrateCachedPoints(for: shiftId)
                if shift?.points.isEmpty != false {
                    await loadDetails(quiet: false)
                } else {
                    loadingDetails = false
                    if !cachedFresh && !store.demonstration {
                        await loadDetails(quiet: true, preserveLocalDone: true)
                    }
                }
            }
            .onChange(of: shift?.allPointsDone ?? false) { allDone in
                if allDone && showUncheckedOnly { showUncheckedOnly = false }
            }
    }

    private func effectiveDisplayedRemarks(for s: Shift?) -> String {
        if s?.isSubmitted == true, let server = s?.workResult, !server.isEmpty {
            return server
        }
        if !draftRemarksPreview.isEmpty {
            return draftRemarksPreview
        }
        return s?.workResult ?? ""
    }

    private var patrolDetailScaffold: some View {
        let s = shift
        let displayedRemarks = effectiveDisplayedRemarks(for: s)
        let isLandscapeCompact = verticalSizeClass == .compact
        return VStack(spacing: 0) {
            // 蓝色渐变头部（横屏时将任务详情摘要移入滚动区，保证点位网格拥有充足可视高度）
            VStack(alignment: .leading, spacing: 0) {
                AdaptiveGlassContainer(spacing: 8) {
                    HStack(spacing: 0) {
                        HeaderGlassCircleButton(systemName: "chevron.left", accessibilityLabel: "返回任务列表", fontSize: 16) {
                            if !failedUploadPhotos.isEmpty {
                                confirmLeaveWithFailedPhotos = true
                            } else {
                                dismiss()
                            }
                        }
                        .padding(.leading, 6)
                        .disabled(submittingShift || uploadingPhotos || importingPhotoCount > 0)
                        Spacer()
                        Text(isLandscapeCompact ? (s?.name ?? "任务详情") : "任务详情")
                            .font(.system(size: 17.5, weight: .semibold)).foregroundColor(.white)
                            .lineLimit(1)
                            .frame(minHeight: BlueHeader.standardHeight)
                            .accessibilityAddTraits(.isHeader)
                        Spacer()
                        Color.clear.frame(width: 50, height: 44)
                    }
                }

                if !isLandscapeCompact {
                    shiftHeaderMetadata(shift: s, displayedRemarks: displayedRemarks)
                } else {
                    Spacer(minLength: 0).frame(height: 24)
                }
            }
            .background(
                C.headerGradient,
                ignoresSafeAreaEdges: [.top, .horizontal]
            )

            // 点位区（顶部圆角 14，深色/浅色自适应）
            PullRefreshScrollView(softEdges: [], refresh: { await loadDetails(quiet: !(s?.points.isEmpty ?? true)) }) {
                if isLandscapeCompact, let s {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            TimelineView(.everyMinute) { clock in
                                let phase = s.phase(at: clock.date)
                                StatusPill(text: phase.rawValue, color: phaseColor(phase))
                            }
                            Text("任务时间：" + s.rangeText)
                                .font(.caption.monospacedDigit())
                                .foregroundColor(C.sub)
                                .lineLimit(1)
                        }
                        if !displayedRemarks.isEmpty {
                            Text("备注：" + displayedRemarks)
                                .font(.caption)
                                .foregroundColor(C.bodyText)
                                .lineLimit(2)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
                }
                if let s, !s.points.isEmpty {
                    let doneCount = s.doneCount
                    let remaining = max(0, s.points.count - doneCount)
                    let ratio = Double(doneCount) / Double(max(1, s.points.count))
                    VStack(spacing: 6) {
                        HStack(spacing: 8) {
                            Text(remaining == 0 ? "全部 \(s.points.count) 个点位已巡检完成" : "已完成 \(doneCount)/\(s.points.count) · 待检 \(remaining) 个")
                                .font(.caption.weight(.medium))
                                .monospacedDigit()
                                .foregroundStyle(remaining == 0 ? C.okGreen : C.sub)
                            Spacer()
                            if (remaining > 0 && doneCount > 0) || showUncheckedOnly {
                                Button {
                                    Haptics.selection()
                                    showUncheckedOnly.toggle()
                                } label: {
                                    Text(showUncheckedOnly ? "显示全部" : "仅看未检")
                                        .font(.caption.weight(.semibold))
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .foregroundStyle(showUncheckedOnly ? .white : C.barAccent)
                                        .padding(.horizontal, 10)
                                        .frame(minHeight: 32)
                                        .liquidGlassChip(selected: showUncheckedOnly)
                                        .frame(minHeight: 44)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                            }
                        }
                        GeometryReader { barGeo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(C.trackBg)
                                Capsule()
                                    .fill(remaining == 0 ? C.okGreen : C.barAccent)
                                    .frame(width: max(ratio > 0 ? 6 : 0, barGeo.size.width * CGFloat(max(0, min(1, ratio)))))
                            }
                        }
                        .frame(height: 4)
                        .accessibilityLabel("巡检进度")
                        .accessibilityValue("\(Int((ratio * 100).rounded()))%")
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
                    .padding(.bottom, 2)
                }
                if loadingDetails && (s?.points.isEmpty != false) {
                    ProgressView("正在读取巡检点…")
                        .font(.footnote)
                        .foregroundColor(C.sub)
                        .padding(.vertical, 28)
                } else if let error = detailsError {
                    EmptyHint(
                        text: "点位加载失败：\(error)",
                        systemImage: "exclamationmark.triangle",
                        isError: true,
                        actionTitle: "重试",
                        action: { Task { await loadDetails() } }
                    )
                    .padding(.vertical, 24)
                } else if s?.points.isEmpty != false {
                    EmptyHint(text: "暂无巡检点", systemImage: "mappin.slash")
                        .padding(.vertical, 24)
                }
                let allPoints = s?.points ?? []
                let filteredPoints = showUncheckedOnly ? allPoints.filter { !$0.isDone } : allPoints
                let displayedPoints = filteredPoints.isEmpty ? allPoints : filteredPoints
                LazyVGrid(columns: cols, spacing: 10) {
                    ForEach(displayedPoints) { p in
                        pointCard(p)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 12)
            }
            .softScrollEdges(.bottom)
            .background(
                RoundCorners(corners: [.topLeft, .topRight], radius: 14)
                    .fill(C.bg)
            )
            .clipShape(RoundCorners(corners: [.topLeft, .topRight], radius: 14))
            .overlay(alignment: .top) {
                if colorScheme == .dark {
                    RoundCorners(corners: [.topLeft, .topRight], radius: 14)
                        .stroke(Color.white.opacity(0.08), lineWidth: 0.6)
                        .frame(height: 28)
                        .mask(
                            LinearGradient(
                                colors: [.white, .clear],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .allowsHitTesting(false)
                }
            }
            .padding(.top, -15)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                patrolBottomBar(shift: s)
            }
        }
    }

    @ViewBuilder
    private func shiftHeaderMetadata(shift s: Shift?, displayedRemarks: String) -> some View {
        if let s {
            Text(s.name)
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(.white)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 20)
                .frame(minHeight: 26, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text("任务时间：" + s.rangeText)
                .font(.system(size: 13).monospacedDigit())
                .foregroundColor(.white.opacity(0.84))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 20)
                .frame(minHeight: 20, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 3)

            Text("内容：" + (s.content.isEmpty ? "生产巡检" : s.content))
                .font(.system(size: 14))
                .foregroundColor(.white.opacity(0.95))
                .padding(.horizontal, 20)
                .padding(.top, 2)
                .padding(.bottom, 6)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 10) {
                TimelineView(.everyMinute) { clock in
                    Text(s.phase(at: clock.date).rawValue)
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .liquidGlassVividHeader(in: Capsule(), interactive: false, fillOpacity: 0.18)
                }
                if !s.points.isEmpty {
                    Text("已完成 \(s.doneCount) / \(s.points.count) 点位")
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                        .foregroundColor(.white.opacity(0.92))
                }
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 6)

            if !displayedRemarks.isEmpty {
                Text("备注：" + displayedRemarks)
                    .font(.footnote)
                    .foregroundColor(.white.opacity(0.92))
                    .lineLimit(2)
                    .padding(.horizontal, 20)
            }
            Spacer(minLength: 0).frame(height: 22)
        } else {
            Text("正在同步任务信息…")
                .font(.subheadline)
                .foregroundColor(.white.opacity(0.85))
                .padding(.horizontal, 20)
                .padding(.bottom, 22)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func loadDetails(quiet: Bool = false, preserveLocalDone: Bool = false) async {
        if !quiet || shift?.points.isEmpty != false {
            loadingDetails = true
        }
        detailsError = nil
        pointErrors = [:]
        defer { loadingDetails = false }
        do { try await store.loadDetail(shiftId, preserveLocalDone: preserveLocalDone) }
        catch {
            if !Task.isCancelled && !(error is CancellationError) && (!quiet || shift?.points.isEmpty != false) {
                detailsError = error.localizedDescription
            }
        }
    }

    private func prepareSubmission() {
        submissionMessage = nil
        guard let shift else {
            submissionMessage = "任务未加载，请返回任务列表刷新"
            return
        }
        if store.demonstration {
            app.show(shift.allPointsDone ? "本地演示已完成" : "请先点选所有示例点位")
            return
        }
        if let restriction = shift.submissionRestriction(at: Date()) {
            submissionMessage = restriction
            return
        }
        guard !uploadingPhotos, importingPhotoCount == 0 else {
            submissionMessage = "现场照片正在处理中，请等待上传完成后再提交"
            return
        }
        guard failedUploadPhotos.isEmpty else {
            submissionMessage = "尚有 \(failedUploadPhotos.count) 张现场照片上传失败，请先重试或处理后再提交"
            return
        }
        guard !loadingDetails else {
            submissionMessage = "点位正在加载，请稍后重试"
            return
        }
        guard store.checkingInRecords.isEmpty else {
            submissionMessage = "请等当前点位打卡结束后再提交"
            return
        }
        pendingRemarks = currentRemarks
        PatrolSubmissionLocation.warmUpIfAuthorized()
        confirmSubmission = true
    }

    private var submissionConfirmMessage: String {
        let isExpired = shift?.phase(at: Date()) == .expired
        let remaining = max(0, (shift?.points.count ?? 0) - (shift?.doneCount ?? 0))
        if shift?.allPointsDone == true {
            return "提交时将上传本次现场定位。"
        }
        if isExpired {
            return "当前任务已过期，确认直接提交吗？提交后将记为「部分巡检」，同时上传本次现场定位。"
        }
        if remaining > 0 {
            return "还有 \(remaining) 个点位未巡检，确认直接提交吗？提交后将记为「部分巡检」，同时上传备注和本次现场定位。"
        }
        return "提交时将上传备注和本次现场定位。"
    }

    private var currentRemarks: String {
        TaskRemarksScreen.draft(userID: Net.shared.userid, unit: app.unit, recordID: shiftId)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func submitWhenComplete() async {
        guard scenePhase == .active, !store.demonstration, !loadingDetails, !uploadingPhotos, importingPhotoCount == 0,
              failedUploadPhotos.isEmpty,
              PatrolSubmissionLocation.isAuthorizedForAutomaticSubmit,
              store.checkingInRecords.isEmpty, store.submittingShiftID == nil, !confirmSubmission,
              shift?.points.isEmpty == false,
              shift?.canAutomaticallySubmit(at: Date()) == true else { return }
        await submit(remarks: currentRemarks, automatic: true)
    }

    private func submit(remarks: String, automatic: Bool = false) async {
        submissionMessage = nil
        do {
            try await store.submit(shiftID: shiftId, remarks: remarks, location: PatrolSubmissionLocation(),
                                   automatic: automatic)
            TaskRemarksScreen.clearDraft(userID: Net.shared.userid, unit: app.unit, recordID: shiftId)
            draftRemarksPreview = ""
            Haptics.success()
            app.patrolRevision += 1
            submissionMessage = "巡检任务提交成功"
        } catch {
            Haptics.error()
            submissionMessage = automatic ? "自动提交未完成：\(error.localizedDescription)" : error.localizedDescription
        }
    }

    /// 照 item_pro_point.xml
    private func pointCard(_ p: Point) -> some View {
        let canCheckIn = store.demonstration || p.supportsTapCheckIn
        let submitting = store.checkingInRecords.contains(p.recordId)
        let pointStatus = p.isDone ? "已完成" : canCheckIn ? "待巡检" : p.isEquipmentPoint ? "设备检查" : "不可直接打卡"
        return Button {
            if store.demonstration {
                Haptics.success()
                store.markSample(p, shiftID: shiftId)
            } else if p.isEquipmentPoint {
                if let s = shift {
                    if let restriction = s.checkInRestriction(at: Date()) { pointErrors[p.id] = restriction }
                    else { pointErrors[p.id] = nil; activeRoute = .equipment(EquipmentSelection(point: p, shift: s)) }
                }
            } else {
                pointErrors[p.id] = nil
                PatrolSubmissionLocation.warmUpIfAuthorized()
                Task {
                    do {
                        try await store.checkIn(p, shiftID: shiftId)
                        submissionMessage = nil
                        Haptics.success()
                        app.patrolRevision += 1
                        if isVisible { await submitWhenComplete() }
                    } catch {
                        Haptics.error()
                        pointErrors[p.id] = error.localizedDescription
                    }
                }
            }
        } label: {
            VStack(spacing: 4) {
                HStack(spacing: 4) {
                    if p.isDone {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(C.barAccent)
                    } else if p.isEquipmentPoint {
                        Image(systemName: "wrench.and.screwdriver")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(C.infoTeal)
                    }
                    Text(p.name)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(C.text)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                .padding(.top, 6)
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity)

                let areaText = p.area.isEmpty ? "—" : p.area
                let metaLine = (p.isDone && !p.worker.isEmpty) ? "\(areaText) · \(p.worker)" : areaText
                Text(metaLine)
                    .font(.system(size: 12))
                    .foregroundColor(C.pointArea)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 18)
                    .padding(.horizontal, 4)

                HStack(spacing: 5) {
                    if submitting { ProgressView().scaleEffect(0.65) }
                    let doneFooter = p.timeText.isEmpty ? "已巡检" : p.timeText
                    Text(submitting ? "正在打卡…" : (p.isDone ? doneFooter : (canCheckIn ? "待巡检" : pointStatus)))
                        .font(.system(size: 12, weight: p.isDone ? .medium : .regular))
                        .monospacedDigit()
                        .foregroundColor(p.isDone ? C.barAccent : (p.isEquipmentPoint ? C.infoTeal : C.pointArea))
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, minHeight: 22)
                .padding(.bottom, 4)

                if let reason = pointErrors[p.id] {
                    Text(reason)
                        .font(.system(size: 12))
                        .foregroundColor(C.errorText)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 4)
                        .padding(.bottom, 4)
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .elevatedCard(
                fill: p.isDone ? C.pointCom : submitting ? C.doingBg : C.surface,
                cornerRadius: 14,
                borderColor: p.isDone ? C.barAccent.opacity(0.35) : C.cardHairline,
                borderWidth: 0.75,
                shadowOpacity: 0.04,
                shadowRadius: 5
            )
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
        .disabled(loadingDetails || p.isDone || submitting || submittingShift || shift?.isSubmitted == true)
        .accessibilityIdentifier("point-" + p.id)
        .accessibilityValue(submitting ? "正在打卡" : pointStatus)
    }

    @ViewBuilder
    private var photoUploadStatusBanner: some View {
        if importingPhotoCount > 0 {
            HStack(spacing: 8) {
                ProgressView().scaleEffect(0.8)
                Text("正在导入 \(importingPhotoCount) 张现场照片…")
                    .font(.footnote.weight(.medium))
                    .foregroundColor(C.text)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(C.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(C.cardHairline, lineWidth: 0.6))
            .padding(.horizontal, 12)
        } else if uploadingPhotos {
            HStack(spacing: 8) {
                ProgressView().scaleEffect(0.8)
                Text("正在上传第 \(max(1, uploadingPhotoStep))/\(max(1, uploadingPhotoCount)) 张现场照片…")
                    .font(.footnote.weight(.medium))
                    .foregroundColor(C.text)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(C.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(C.cardHairline, lineWidth: 0.6))
            .padding(.horizontal, 12)
        } else if !failedUploadPhotos.isEmpty {
            HStack(spacing: 10) {
                if let thumb = failedUploadPhotos.first {
                    Image(uiImage: thumb.image)
                        .resizable().scaledToFill()
                        .frame(width: 34, height: 34)
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(failedUploadPhotos.count) 张照片上传失败")
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(C.errorText)
                    if let photoUploadError {
                        Text(photoUploadError)
                            .font(.caption2)
                            .foregroundColor(C.sub)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                Button("重试") {
                    let retryBatch = failedUploadPhotos
                    Task { await uploadSupplementPhotos(retryBatch) }
                }
                .font(.footnote.weight(.semibold))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundColor(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(C.bar, in: Capsule())
                Button {
                    confirmClearFailedPhotos = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(C.sub)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("丢弃待传照片")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(C.surface, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(C.dangerRed.opacity(0.35), lineWidth: 0.7))
            .padding(.horizontal, 12)
        }
    }

    private func handlePickedSupplementPhotos(_ incoming: [UploadPhotoDraft]) {
        guard !incoming.isEmpty else { return }
        var knownAssets = uploadedAssetIDs
        var knownFingerprints = uploadedFingerprints
        for item in failedUploadPhotos {
            if let aid = item.assetID, !aid.isEmpty { knownAssets.insert(aid) }
            if let fp = item.fingerprint, !fp.isEmpty { knownFingerprints.insert(fp) }
        }
        let deduped = UploadPhotoDraft.deduplicate(
            incoming: incoming,
            existingAssetIDs: knownAssets,
            existingFingerprints: knownFingerprints
        )
        if deduped.skipped > 0 {
            app.show("已自动跳过 \(deduped.skipped) 张重复照片")
        }
        guard !deduped.accepted.isEmpty else { return }
        pendingPhotoReview = deduped.accepted
        if !showCamera && !showLibrary && photoSheetDismissed {
            presentPendingPhotoReviewIfReady()
        }
    }

    private func presentPendingPhotoReviewIfReady() {
        guard !showCamera, !showLibrary, photoSheetDismissed, activePhotoReview == nil,
              let batch = pendingPhotoReview, !batch.isEmpty else { return }
        pendingPhotoReview = nil
        activePhotoReview = PhotoReviewBatch(drafts: batch)
    }

    private func uploadSupplementPhotos(_ batch: [UploadPhotoDraft]) async {
        guard !uploadingPhotos, !batch.isEmpty, !shiftId.isEmpty else { return }
        uploadingPhotos = true
        uploadingPhotoStep = 1
        uploadingPhotoCount = batch.count
        let previousUploadError = photoUploadError
        photoUploadError = nil
        defer { uploadingPhotos = false }

        let result = await PatrolPhotoUploader.uploadDrafts(batch, recordId: shiftId) { step, total in
            uploadingPhotoStep = step
            uploadingPhotoCount = total
        }
        if !result.uploadedDrafts.isEmpty {
            for draft in result.uploadedDrafts {
                if let aid = draft.assetID, !aid.isEmpty { uploadedAssetIDs.insert(aid) }
                if let fp = draft.fingerprint, !fp.isEmpty { uploadedFingerprints.insert(fp) }
            }
            uploadedPhotoCount += result.uploadedDrafts.count
        }
        let uploadedIDs = Set(result.uploadedDrafts.map(\.id))
        var mergedFailed = failedUploadPhotos.filter { !uploadedIDs.contains($0.id) }
        var existingFailedIDs = Set(mergedFailed.map(\.id))
        let newRemaining = result.remaining.filter { existingFailedIDs.insert($0.id).inserted }
        if !newRemaining.isEmpty {
            let compacted = await Task.detached(priority: .utility) {
                newRemaining.map { $0.compactedForRetryQueue() }
            }.value
            mergedFailed.append(contentsOf: compacted)
        }
        failedUploadPhotos = mergedFailed

        if let error = result.error {
            photoUploadError = error.localizedDescription
            let doneCount = result.uploadedDrafts.count
            if doneCount > 0 {
                app.show("已上传 \(doneCount) 张，剩余 \(mergedFailed.count) 张可一键续传")
            } else {
                app.show("照片上传失败，可一键重试", style: .error)
            }
        } else {
            photoUploadError = mergedFailed.isEmpty ? nil : previousUploadError
            Haptics.success()
            app.show("已补充 \(result.uploadedDrafts.count) 张现场照片", style: .success)
        }
    }

    @ViewBuilder
    private func submissionMessageContent(_ message: String, shift s: Shift?) -> some View {
        let needsLocationSettings = (s?.isSubmitted != true) && (message.contains("定位") || message.contains("权限"))
        HStack(spacing: 8) {
            Text(message)
                .font(.footnote)
                .foregroundColor(s?.isSubmitted == true ? C.text : C.errorText)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if needsLocationSettings, let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                Button("去设置") {
                    UIApplication.shared.open(settingsURL)
                }
                .font(.caption.weight(.semibold))
                .foregroundColor(C.barAccent)
                .frame(minHeight: 36)
                .contentShape(Rectangle())
            }
            Button {
                submissionMessage = nil
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 36, minHeight: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭提示")
        }
    }

    @ViewBuilder
    private func patrolBottomBar(shift s: Shift?) -> some View {
        let submitDisabled = submittingShift || uploadingPhotos || importingPhotoCount > 0 || s?.isSubmitted == true
        if #available(iOS 26.0, *), AppDesignSystem.usesLiquidGlass {
            // iOS 26 / 27: 分体式悬浮双胶囊液态玻璃工具栏（统一容器合并玻璃采样）
            VStack(spacing: 6) {
                photoUploadStatusBanner
                AdaptiveGlassContainer(spacing: 10) {
                    VStack(spacing: 6) {
                        if let submissionMessage {
                            submissionMessageContent(submissionMessage, shift: s)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 6)
                                .liquidGlassChrome(in: RoundedRectangle(cornerRadius: 14, style: .continuous), interactive: false, shadowOpacity: 0.06)
                        }
                        HStack(spacing: 10) {
                            HStack(spacing: 2) {
                                patrolActionTools
                            }
                            .padding(.horizontal, 6)
                            .frame(maxWidth: .infinity, minHeight: 46)
                            .liquidGlassChrome(in: Capsule(), interactive: false, shadowOpacity: 0.12)

                            AdaptiveSubmitButton(
                                title: s?.isSubmitted == true ? "已提交" : "完成",
                                busy: submittingShift,
                                busyTitle: store.locatingForSubmission ? "定位中…" : "提交中…",
                                disabled: submitDisabled,
                                height: 46,
                                font: .system(size: 14.5, weight: .semibold),
                                fullWidth: false,
                                minWidth: 88,
                                horizontalPadding: 14
                            ) {
                                prepareSubmission()
                            }
                            .accessibilityIdentifier("submit-patrol")
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 4)
                .padding(.bottom, 6)
            }
            .floatingBottomFadeScrim()
        } else {
            // iOS 15–25: 经典全宽贴底磨砂工具栏（仅底部工具栏铺磨砂背景，不蔓延到上方悬浮上传进度条）
            VStack(spacing: 6) {
                photoUploadStatusBanner
                VStack(spacing: 0) {
                    Rectangle()
                        .fill(C.line)
                        .frame(height: 0.5)
                    if let submissionMessage {
                        submissionMessageContent(submissionMessage, shift: s)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                    }
                    HStack(spacing: 8) {
                        HStack(spacing: 2) {
                            patrolActionTools
                        }
                        .frame(maxWidth: .infinity)

                        AdaptiveSubmitButton(
                            title: s?.isSubmitted == true ? "已提交" : "完成",
                            busy: submittingShift,
                            busyTitle: store.locatingForSubmission ? "定位中…" : "提交中…",
                            disabled: submitDisabled,
                            height: 44,
                            legacyHeight: 42,
                            font: .system(size: 15, weight: .semibold),
                            fullWidth: false,
                            minWidth: 108,
                            horizontalPadding: 14,
                            legacyCornerRadius: 11
                        ) {
                            prepareSubmission()
                        }
                        .accessibilityIdentifier("submit-patrol")
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .frame(minHeight: 58)
                }
                .background {
                    Color.clear
                        .legacyFrostedChromeSurface(in: Rectangle(), tintOpacity: colorScheme == .dark ? 0.34 : 0.26)
                        .ignoresSafeArea(edges: .bottom)
                }
            }
        }
    }

    @ViewBuilder
    private var patrolActionTools: some View {
        Button { activeRoute = .report } label: {
            bottomItem("异常上报", systemName: "exclamationmark.triangle")
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
        .disabled(store.demonstration)
        .opacity(store.demonstration ? 0.38 : 1)
        let photoToolDisabled = store.demonstration || uploadingPhotos || importingPhotoCount > 0
        Menu {
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button {
                    photoSheetDismissed = false
                    showCamera = true
                } label: {
                    Label("拍照并预览编辑", systemImage: "camera")
                }
            }
            Button {
                photoSheetDismissed = false
                showLibrary = true
            } label: {
                Label("从相册选择并编辑", systemImage: "photo.on.rectangle.angled")
            }
            if !failedUploadPhotos.isEmpty {
                Divider()
                Button {
                    let retryBatch = failedUploadPhotos
                    Task { await uploadSupplementPhotos(retryBatch) }
                } label: {
                    Label("重试失败的 \(failedUploadPhotos.count) 张照片", systemImage: "arrow.clockwise")
                }
            }
        } label: {
            if importingPhotoCount > 0 || uploadingPhotos {
                VStack(spacing: 2) {
                    ProgressView().scaleEffect(0.75).frame(height: 20)
                    Text(importingPhotoCount > 0 ? "导入中…" : "上传中…")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(C.barAccent)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Capsule())
            } else if !failedUploadPhotos.isEmpty {
                bottomItem(
                    "待续传\(failedUploadPhotos.count)",
                    systemName: "arrow.clockwise.circle.fill",
                    accentColor: C.warnOrange
                )
            } else {
                bottomItem(
                    uploadedPhotoCount > 0 ? "已传\(uploadedPhotoCount)张" : "图片补充",
                    systemName: uploadedPhotoCount > 0 ? "photo.on.rectangle.angled" : "camera",
                    highlight: uploadedPhotoCount > 0
                )
            }
        }
        .disabled(photoToolDisabled)
        .opacity(store.demonstration ? 0.38 : 1)
        let remarksSaved = !effectiveDisplayedRemarks(for: shift)
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let shiftSubmitted = shift?.isSubmitted == true
        let remarksDisabled = store.demonstration || shiftSubmitted
        Button {
            if reduceMotion { showRemarks = true }
            else { withAnimation(.easeInOut(duration: 0.18)) { showRemarks = true } }
        } label: {
            bottomItem(
                remarksSaved ? "已有备注" : "填写备注",
                systemName: remarksSaved ? "checkmark.square" : "square.and.pencil",
                highlight: remarksSaved
            )
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
        .disabled(remarksDisabled)
        .opacity(remarksDisabled ? 0.38 : 1)
    }

    private func bottomItem(_ title: String, systemName: String, highlight: Bool = false, accentColor: Color? = nil) -> some View {
        let iconColor = accentColor ?? (highlight ? C.barAccent : C.bodyText)
        let textColor = accentColor ?? (highlight ? C.barAccent : C.sub)
        return VStack(spacing: 2) {
            Image(systemName: systemName)
                .font(.system(size: 16.5, weight: (highlight || accentColor != nil) ? .semibold : .medium))
                .foregroundColor(iconColor)
                .frame(height: 20)
            Text(title)
                .font(.system(size: 11, weight: (highlight || accentColor != nil) ? .semibold : .medium))
                .foregroundColor(textColor)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity, minHeight: 44)
        .contentShape(Capsule())
    }
}

extension UploadPhotoDraft {
    /// 失败重试队列仅需已编码 JPEG 与轻量化缩略图，释放高分辨率原图与完整位图内存。
    func compactedForRetryQueue() -> UploadPhotoDraft {
        guard let encoded = jpegData, !encoded.isEmpty else { return self }
        let thumb = image.normalizedUpForEditing(maxSide: 160)
        return UploadPhotoDraft(
            id: id,
            assetID: assetID,
            image: thumb,
            originalJPEGData: nil,
            jpegData: encoded,
            fingerprint: fingerprint,
            isEdited: isEdited,
            useOriginalQuality: useOriginalQuality
        )
    }
}
