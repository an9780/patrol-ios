import QuickLook
import SwiftUI
import UIKit

// MARK: - 全局人员通讯录缓存与统一工单下发人/时间解析

/// 全局人员通讯录缓存（userid -> 真实姓名）：首次进入工单模块时静默拉取并本地缓存，
/// 结合流程记录持续补充，确保任意工单在后台仅返回 userID 时也能精确展示到具体下发人。
@MainActor
final class UserDirectoryCache: ObservableObject {
    static let shared = UserDirectoryCache()

    @Published private(set) var namesByID: [String: String] = [:]
    private(set) var cachedTreeUsers: [FormOption] = []
    private(set) var cachedTreeRows: [[String: Any]] = []

    private var loadedNamespace = ""
    private var inFlightTreeTask: Task<TreeParseResult, Error>?
    private var lastFailureAt: Date?
    private var sessionGeneration = 0
    private var pendingSaveTask: Task<Void, Never>?
    private let defaults: UserDefaults
    private let storagePrefix: String

    init(defaults: UserDefaults = .standard, storagePrefix: String = "com.patrol.checkin.userDirectory.v1.") {
        self.defaults = defaults
        self.storagePrefix = storagePrefix
        seedCurrentUser()
        // 优先从 L1 内存零阻塞读取已缓存的人名映射，避免主线程读 UserDefaults 大 plist
        let ns = DiskSWRCache.currentNamespace()
        if let hit = DiskSWRCache.shared.peekMemory([String: String].self, namespace: ns, key: "user_names_map", freshTTL: 12 * 3600, maxStaleTTL: 7 * 86400) {
            mergeNames(hit.value)
        }
    }

    func cacheTreeSnapshot(users: [FormOption], rows: [[String: Any]]) {
        if !users.isEmpty { cachedTreeUsers = users }
        if !rows.isEmpty { cachedTreeRows = rows }
        persistTreeToDisk(rows: rows)
    }

    private func persistTreeToDisk(rows: [[String: Any]]) {
        guard !rows.isEmpty else { return }
        let ns = DiskSWRCache.currentNamespace()
        let box = RawPayloadBox(value: rows)
        Task.detached(priority: .utility) {
            guard JSONSerialization.isValidJSONObject(box.value),
                  let data = try? JSONSerialization.data(withJSONObject: box.value) else { return }
            DiskSWRCache.shared.saveRawData(data, namespace: ns, key: "user_tree_rows")
        }
    }

    /// 统一单飞（Single-Flight）+ DiskSWRCache 人员组织树加载器：供所有选人器与 ensureLoaded 共用，彻底消除双发与 UserDefaults 阻塞
    func loadTreeIfNeeded(forceRefresh: Bool = false, background: Bool = false) async throws -> (users: [FormOption], rows: [[String: Any]]) {
        let ns = DiskSWRCache.currentNamespace()
        if !forceRefresh && !cachedTreeUsers.isEmpty && !cachedTreeRows.isEmpty && loadedNamespace == ns {
            return (cachedTreeUsers, cachedTreeRows)
        }
        let generation = sessionGeneration
        if !forceRefresh,
           let hit = await DiskSWRCache.shared.loadRawData(
               namespace: ns,
               key: "user_tree_rows",
               freshTTL: 12 * 3600,
               maxStaleTTL: 7 * 86400
           ) {
            try Task.checkCancellation()
            guard sessionGeneration == generation else { throw CancellationError() }
            let parsed = await Task.detached(priority: background ? .utility : .userInitiated) { () -> TreeParseResult in
                let decoded = (try? JSONSerialization.jsonObject(with: hit.value)) ?? []
                let rows = Net.objectRows(decoded) ?? []
                let opts = FormOption.treeOptions(from: rows, users: true)
                return TreeParseResult(options: opts, treeRows: rows)
            }.value
            try Task.checkCancellation()
            guard sessionGeneration == generation else { throw CancellationError() }
            if !parsed.options.isEmpty && !parsed.treeRows.isEmpty {
                cachedTreeUsers = parsed.options
                cachedTreeRows = parsed.treeRows
                mergeOptionsIntoNames(parsed.options, persist: false)
                if hit.isFresh {
                    loadedNamespace = ns
                    return (parsed.options, parsed.treeRows)
                }
                // 陈旧缓存先秒出，同时低优后台静默刷新一次
                if !background && inFlightTreeTask == nil {
                    Task { @MainActor [weak self] in
                        _ = try? await self?.loadTreeIfNeeded(forceRefresh: true, background: true)
                    }
                }
                return (parsed.options, parsed.treeRows)
            }
        }
        if let existing = inFlightTreeTask {
            let res = try await existing.value
            return (res.options, res.treeRows)
        }
        let task = Task<TreeParseResult, Error> {
            let raw = try await Net.shared.query("SIPAIIS_Base/user/getUnitForTree_User.do", background: background)
            try Task.checkCancellation()
            let rawBox = RawPayloadBox(value: raw)
            return await Task.detached(priority: background ? .utility : .userInitiated) { () -> TreeParseResult in
                let opts = FormOption.treeOptions(from: rawBox.value, users: true)
                let rows = Net.objectRows(Net.dict(rawBox.value)["result"]) ?? Net.array(rawBox.value)
                return TreeParseResult(options: opts, treeRows: rows)
            }.value
        }
        inFlightTreeTask = task
        defer {
            if sessionGeneration == generation {
                inFlightTreeTask = nil
            }
        }
        let res = try await task.value
        if sessionGeneration == generation {
            if !res.options.isEmpty { cachedTreeUsers = res.options }
            if !res.treeRows.isEmpty {
                cachedTreeRows = res.treeRows
                persistTreeToDisk(rows: res.treeRows)
            }
            mergeOptionsIntoNames(res.options, persist: true)
            if !res.options.isEmpty || !namesByID.isEmpty {
                loadedNamespace = ns
                lastFailureAt = nil
            }
        }
        return (res.options, res.treeRows)
    }

    private struct TreeParseResult: @unchecked Sendable {
        let options: [FormOption]
        let treeRows: [[String: Any]]
    }

    private struct RawPayloadBox: @unchecked Sendable {
        let value: Any
    }

    private func mergeNames(_ saved: [String: String]) {
        guard !saved.isEmpty else { return }
        var merged = saved
        for (id, name) in namesByID where !id.isEmpty && WorkOrderIssuerInfo.isReadableHumanName(name) {
            merged[id] = name
        }
        let uid = PlantReadingValue.clean(Net.shared.userid)
        let cap = PlantReadingValue.clean(Net.shared.caption)
        if !uid.isEmpty && WorkOrderIssuerInfo.isReadableHumanName(cap) {
            merged[uid] = cap
        }
        if merged != namesByID {
            namesByID = merged
        }
    }

    private func mergeOptionsIntoNames(_ options: [FormOption], persist: Bool) {
        var merged = namesByID
        for opt in options {
            let id = PlantReadingValue.clean(opt.id)
            let name = PlantReadingValue.clean(opt.name)
            if !id.isEmpty && WorkOrderIssuerInfo.isReadableHumanName(name) {
                merged[id] = name
            }
        }
        let uid = PlantReadingValue.clean(Net.shared.userid)
        let cap = PlantReadingValue.clean(Net.shared.caption)
        if !uid.isEmpty && WorkOrderIssuerInfo.isReadableHumanName(cap) {
            merged[uid] = cap
        }
        if merged != namesByID {
            namesByID = merged
            if persist {
                saveToDisk(merged, server: Net.server)
            }
        }
    }

    func ensureLoaded() async {
        seedCurrentUser()
        guard !Net.shared.token.isEmpty else { return }
        let ns = DiskSWRCache.currentNamespace()
        if loadedNamespace == ns && !namesByID.isEmpty { return }
        let generation = sessionGeneration
        if let hit = await DiskSWRCache.shared.load([String: String].self, namespace: ns, key: "user_names_map", freshTTL: 12 * 3600, maxStaleTTL: 7 * 86400) {
            guard !Task.isCancelled, sessionGeneration == generation else { return }
            mergeNames(hit.value)
            if hit.isFresh && !namesByID.isEmpty {
                loadedNamespace = ns
                return
            }
        }
        // 失败后冷却 60 秒，避免弱网时每个页面反复重撞人员树接口
        if let lastFail = lastFailureAt, Date().timeIntervalSince(lastFail) < 60 { return }
        do {
            _ = try await loadTreeIfNeeded(forceRefresh: false, background: true)
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && sessionGeneration == generation {
                lastFailureAt = Date()
            }
        }
    }

    func learn(id: String, name: String) {
        learn(pairs: [(id: id, name: name)])
    }

    func learn(pairs: [(id: String, name: String)]) {
        guard !pairs.isEmpty else { return }
        var updated = namesByID
        var changed = false
        for pair in pairs {
            let cleanID = PlantReadingValue.clean(pair.id)
            let cleanName = PlantReadingValue.clean(pair.name)
            guard !cleanID.isEmpty, WorkOrderIssuerInfo.isReadableHumanName(cleanName) else { continue }
            if updated[cleanID] != cleanName {
                updated[cleanID] = cleanName
                changed = true
            }
        }
        if changed {
            namesByID = updated
            saveToDisk(updated, server: Net.server)
        }
    }

    func resetForNewSession() {
        sessionGeneration &+= 1
        inFlightTreeTask?.cancel()
        inFlightTreeTask = nil
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        loadedNamespace = ""
        lastFailureAt = nil
        cachedTreeUsers = []
        cachedTreeRows = []
        namesByID = [:]
    }

    func learn(from dicts: [[String: Any]]) {
        var updated = namesByID
        var changed = false
        let nestedKeys = [
            "user", "insertUser", "createUser", "submitUser", "sumitMan", "submitMan", "startUser",
            "applyUser", "sendUser", "issueUser", "initiator", "creatorUser"
        ]
        for dict in dicts {
            for key in nestedKeys {
                let sub = Net.dict(dict[key])
                guard !sub.isEmpty else { continue }
                let id = PlantReadingValue.clean(Net.str(sub, "id"))
                let name = WorkOrderIssuerInfo.firstReadableName(in: sub)
                if !id.isEmpty, !name.isEmpty, updated[id] != name {
                    updated[id] = name
                    changed = true
                }
            }
            for cand in Net.array(dict, key: "candidates") {
                let id = PlantReadingValue.clean(Net.str(cand, "id"))
                let name = WorkOrderIssuerInfo.firstReadableName(in: cand)
                if !id.isEmpty, !name.isEmpty, updated[id] != name {
                    updated[id] = name
                    changed = true
                }
            }
        }
        if changed {
            namesByID = updated
            saveToDisk(updated, server: Net.server)
        }
    }

    private func seedCurrentUser() {
        let uid = PlantReadingValue.clean(Net.shared.userid)
        let cap = PlantReadingValue.clean(Net.shared.caption)
        if !uid.isEmpty && WorkOrderIssuerInfo.isReadableHumanName(cap) && namesByID[uid] != cap {
            namesByID[uid] = cap
        }
    }

    private func saveToDisk(_ map: [String: String], server: String) {
        guard !map.isEmpty else { return }
        let ns = DiskSWRCache.currentNamespace()
        let snapshot = map
        pendingSaveTask?.cancel()
        pendingSaveTask = Task(priority: .utility) {
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            DiskSWRCache.shared.save(snapshot, namespace: ns, key: "user_names_map")
        }
    }
}

/// 统一工单「下发人/发起人/上报人」与「精确时间」解析器
struct WorkOrderIssuerInfo: Equatable {
    let person: String
    let time: String

    var isEmpty: Bool { person.isEmpty && time.isEmpty }

    nonisolated static func isReadableHumanName(_ raw: String) -> Bool {
        let t = PlantReadingValue.clean(raw)
        guard !t.isEmpty else { return false }
        let low = t.lowercased()
        if ["null", "<null>", "undefined", "none", "n/a", "-", "--"].contains(low) { return false }
        if t.allSatisfy(\.isNumber) { return false }
        if t.count >= 16 && t.allSatisfy({ $0.isHexDigit || $0 == "-" || $0 == "_" }) { return false }
        if t.count >= 20 && t.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) {
            return false
        }
        return true
    }

    nonisolated static func firstReadableName(in userDict: [String: Any], userDirectory: [String: String] = [:]) -> String {
        for key in ["caption", "realName", "trueName", "userName", "username", "name", "nickName", "label", "text"] {
            let v = PlantReadingValue.clean(Net.str(userDict, key))
            if !v.isEmpty {
                if let mapped = userDirectory[v], isReadableHumanName(mapped) { return mapped }
                if isReadableHumanName(v) { return v }
            }
        }
        let id = PlantReadingValue.clean(Net.str(userDict, "id"))
        if !id.isEmpty, let mapped = userDirectory[id], isReadableHumanName(mapped) {
            return mapped
        }
        return ""
    }

    nonisolated static func cleanTimestamp(_ raw: String) -> String {
        let t = PlantReadingValue.clean(raw)
            .replacingOccurrences(of: "T", with: " ")
            .replacingOccurrences(of: "/", with: "-")
        guard !t.isEmpty, !t.hasPrefix("1900-01-01"), !t.hasPrefix("0000-") else { return "" }
        if t.count >= 16 { return String(t.prefix(16)) }
        return t
    }

    nonisolated static func resolve(
        dicts: [[String: Any]],
        flowEntries: [(node: String, user: String, time: String)] = [],
        userDirectory: [String: String] = [:],
        fallbackPerson: String = ""
    ) -> WorkOrderIssuerInfo {
        var resolvedPerson = ""

        // 1. Nested user objects across priority-ordered dictionaries
        let nestedUserKeys = [
            "insertUser", "createUser", "submitUser", "sumitMan", "submitMan", "startUser", "applyUser",
            "sendUser", "issueUser", "initiator", "creatorUser", "ownerUser", "user"
        ]
        for dict in dicts where !dict.isEmpty {
            for key in nestedUserKeys {
                let sub = Net.dict(dict[key])
                guard !sub.isEmpty else { continue }
                let candidate = firstReadableName(in: sub, userDirectory: userDirectory)
                if !candidate.isEmpty {
                    resolvedPerson = candidate
                    break
                }
            }
            if !resolvedPerson.isEmpty { break }
        }

        // 2. Direct string name or userID fields across priority-ordered dictionaries
        if resolvedPerson.isEmpty {
            let directKeys = [
                "insuserName", "insUserName", "insertUserName", "createUserName", "createByName",
                "creatorName", "submitUserName", "sumitManName", "submitManName", "startUserName", "applyUserName", "sendUserName",
                "issuerName", "issueUserName", "assignerName", "dispatchUserName", "reportUserName",
                "reporterName", "initiatorName", "operatorName", "userName", "creator", "createBy",
                "applyUser", "insuser", "insUser", "insuserid", "insUserId", "insertUserId",
                "createUserId", "creatorId", "submitUserId", "sumitMan", "submitMan", "startUserId", "applyUserId",
                "sendUserId", "issuerId", "submitUser", "startUser", "sendUser", "issuer", "owner"
            ]
            for dict in dicts where !dict.isEmpty {
                for key in directKeys {
                    if dict[key] is [String: Any] { continue }
                    let rawVal = PlantReadingValue.clean(Net.str(dict, key))
                    guard !rawVal.isEmpty else { continue }
                    if let mapped = userDirectory[rawVal], isReadableHumanName(mapped) {
                        resolvedPerson = mapped
                        break
                    }
                    if isReadableHumanName(rawVal) {
                        resolvedPerson = rawVal
                        break
                    }
                }
                if !resolvedPerson.isEmpty { break }
            }
        }

        // 3. Initiating workflow record (from `businessUnitRecords` / `steps`)
        var flowTime = ""
        if !flowEntries.isEmpty {
            let initKeywords = ["发起", "新增", "申请", "上报", "创建", "起草", "下发", "派发", "提交", "开始"]
            let normalized = flowEntries.map { entry -> (node: String, person: String, time: String) in
                let rawUser = PlantReadingValue.clean(entry.user)
                let person: String
                if let mapped = userDirectory[rawUser], isReadableHumanName(mapped) {
                    person = mapped
                } else if isReadableHumanName(rawUser) {
                    person = rawUser
                } else {
                    person = ""
                }
                return (entry.node, person, cleanTimestamp(entry.time))
            }
            let preferred = normalized.first { entry in
                !entry.person.isEmpty && initKeywords.contains { entry.node.contains($0) }
            }
            let earliestWithPerson: (node: String, person: String, time: String)? = {
                let withPerson = normalized.filter { !$0.person.isEmpty }
                let timed = withPerson.filter { !$0.time.isEmpty }.sorted { $0.time < $1.time }
                return timed.first ?? withPerson.first
            }()
            if let chosen = preferred ?? earliestWithPerson {
                if resolvedPerson.isEmpty { resolvedPerson = chosen.person }
                flowTime = chosen.time
            } else if let firstTimed = normalized.filter({ !$0.time.isEmpty }).sorted(by: { $0.time < $1.time }).first {
                flowTime = firstTimed.time
            }
        }

        if resolvedPerson.isEmpty {
            resolvedPerson = fallbackPerson
        }

        // 4. Timestamp resolution
        var resolvedTime = ""
        let timeKeys = [
            "insdt", "createTime", "createDate", "submitTime", "startTime",
            "sendTime", "issueTime", "reportTime", "applyTime", "createdAt", "startDate"
        ]
        for dict in dicts where !dict.isEmpty {
            for key in timeKeys {
                let stamp = cleanTimestamp(Net.str(dict, key))
                if !stamp.isEmpty {
                    resolvedTime = stamp
                    break
                }
            }
            if !resolvedTime.isEmpty { break }
        }
        if resolvedTime.isEmpty {
            resolvedTime = flowTime
        }

        return WorkOrderIssuerInfo(person: resolvedPerson, time: resolvedTime)
    }

    private static let shanghaiCalendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        return cal
    }()

    /// 计算两个时间字符串之间的人类可读耗时（如 `2时15分` / `3天4时`）
    nonisolated static func elapsedDurationText(from startRaw: String, to endRaw: String = "", now: Date = Date()) -> String {
        guard let startDate = parseFlexibleDate(startRaw) else { return "" }
        let endDate = endRaw.isEmpty ? now : (parseFlexibleDate(endRaw) ?? now)
        let seconds = endDate.timeIntervalSince(startDate)
        guard seconds >= 0 else { return "" }
        let totalMinutes = Int(seconds / 60)
        if totalMinutes < 1 { return "刚刚" }
        if totalMinutes < 60 { return "\(totalMinutes)分钟" }
        let hours = totalMinutes / 60
        let mins = totalMinutes % 60
        if hours < 24 {
            return mins > 0 ? "\(hours)时\(mins)分" : "\(hours)小时"
        }
        let days = hours / 24
        let remHours = hours % 24
        return remHours > 0 ? "\(days)天\(remHours)时" : "\(days)天"
    }

    /// 计算计划截止日期相对目标时间是否逾期，返回逾期天数（>0 表示已超期，0 表示当天/按期）
    nonisolated static func overdueDays(deadlineRaw: String, comparedTo refDate: Date = Date()) -> Int? {
        guard let deadline = parseFlexibleDate(deadlineRaw) else { return nil }
        let cal = shanghaiCalendar
        let dueDay = cal.startOfDay(for: deadline)
        let refDay = cal.startOfDay(for: refDate)
        let diff = cal.dateComponents([.day], from: dueDay, to: refDay).day ?? 0
        return diff
    }

    private static let flexDateTimeFmt = LockedDateFormatter { f in
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    }
    private static let flexMinuteFmt = LockedDateFormatter { f in
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "yyyy-MM-dd HH:mm"
    }
    private static let flexDayFmt = LockedDateFormatter { f in
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "yyyy-MM-dd"
    }

    nonisolated static func parseFlexibleDate(_ raw: String) -> Date? {
        let t = PlantReadingValue.clean(raw)
            .replacingOccurrences(of: "T", with: " ")
            .replacingOccurrences(of: "/", with: "-")
        guard !t.isEmpty, !t.hasPrefix("1900-"), !t.hasPrefix("0000-") else { return nil }
        if t.count >= 19, let d = flexDateTimeFmt.date(from: String(t.prefix(19))) { return d }
        if t.count >= 16, let d = flexMinuteFmt.date(from: String(t.prefix(16))) { return d }
        if t.count >= 10, let d = flexDayFmt.date(from: String(t.prefix(10))) { return d }
        return nil
    }
}

/// 统一的工单卡片「下发人 / 精确时间」元信息行
struct WorkOrderIssuerLine: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let label: String
    let info: WorkOrderIssuerInfo
    var trailingText: String = ""
    var trailingColor: Color = C.barAccent

    var body: some View {
        if !info.isEmpty || !trailingText.isEmpty {
            Group {
                if dynamicTypeSize >= .xLarge {
                    VStack(alignment: .leading, spacing: 4) {
                        personItem
                        timeItem
                        trailingItem
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    HStack(spacing: 6) {
                        personItem
                        if !info.person.isEmpty && trailingText.isEmpty && !info.time.isEmpty {
                            Spacer(minLength: 4)
                        }
                        timeItem
                        if !trailingText.isEmpty || info.person.isEmpty {
                            Spacer(minLength: 4)
                        }
                        trailingItem
                    }
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder
    private var personItem: some View {
        if !info.person.isEmpty {
            HStack(spacing: 3.5) {
                Image(systemName: "person.fill")
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(C.barAccent)
                    .accessibilityHidden(true)
                Text("\(label)：\(info.person)")
                    .font(.caption.weight(.medium))
                    .foregroundColor(C.bodyText)
                    .lineLimit(1)
            }
            .layoutPriority(1)
        }
    }

    @ViewBuilder
    private var timeItem: some View {
        if !info.time.isEmpty {
            HStack(spacing: 3) {
                Image(systemName: "clock")
                    .font(.caption2)
                    .accessibilityHidden(true)
                Text(info.time)
                    .font(.caption.monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.84)
            }
            .foregroundColor(C.sub)
            .layoutPriority(0.8)
        }
    }

    @ViewBuilder
    private var trailingItem: some View {
        if !trailingText.isEmpty {
            Text(trailingText)
                .font(.caption.weight(.medium))
                .foregroundColor(trailingColor)
                .lineLimit(1)
        }
    }
}

/// 轻量工单卡片骨架占位视图：仅在首次冷加载（尚无任何缓存/历史结果）时展示，
/// 顶部对齐并贴合真实工单卡片比例，彻底替代空白页中央孤立的菊花转圈。
struct WorkOrderSkeletonList: View {
    var count: Int = 3
    var horizontalPadding: CGFloat = 12
    var topPadding: CGFloat = 6
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulsing = false

    private var barFill: Color {
        let isDark = colorScheme == .dark
        return Color.primary.opacity(pulsing ? (isDark ? 0.08 : 0.05) : (isDark ? 0.16 : 0.11))
    }

    var body: some View {
        VStack(spacing: 10) {
            ForEach(0..<max(1, count), id: \.self) { index in
                VStack(alignment: .leading, spacing: 9) {
                    HStack(spacing: 10) {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(barFill)
                            .frame(width: index % 2 == 0 ? 156 : 132, height: 15)
                        Spacer(minLength: 8)
                        Capsule()
                            .fill(barFill)
                            .frame(width: 54, height: 20)
                    }
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(barFill)
                        .frame(maxWidth: .infinity)
                        .frame(height: 12)
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(barFill)
                        .frame(width: index % 2 == 0 ? 196 : 164, height: 12)
                    Divider().opacity(0.45)
                    HStack {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(barFill)
                            .frame(width: 82, height: 11)
                        Spacer(minLength: 8)
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(barFill)
                            .frame(width: 96, height: 11)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .elevatedCard(cornerRadius: 14)
            }
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.top, topPadding)
        .padding(.bottom, 16)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("正在加载列表")
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 0.95).repeatForever(autoreverses: true)) {
                pulsing = true
            }
        }
        .onDisappear {
            pulsing = false
        }
    }
}

// MARK: - 工单流程与历史详情

struct WorkOrderFlowEntry: Identifiable {
    let id: Int
    let node: String
    let record: String
    let user: String
    let time: String
    let files: [FlowFileItem]
    let imageItems: [RemoteAttachmentItem]
    let docFiles: [FlowFileItem]

    static func decode(_ response: [String: Any]) -> [Self] {
        var entries: [Self] = []
        var indexBySignature: [String: Int] = [:]
        for row in Net.array(response, key: "businessUnitRecords") {
            var paths = Set<String>()
            let files = Net.array(row, key: "files").compactMap { file -> FlowFileItem? in
                let rawPath = Net.str(file, "filepath")
                let path = (rawPath.isEmpty ? Net.str(file, "filePath") : rawPath).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !path.isEmpty, paths.insert(path).inserted else { return nil }
                let rawName = Net.str(file, "filename")
                let name = rawName.isEmpty ? Net.str(file, "fileName") : rawName
                return FlowFileItem(id: path, filename: name.isEmpty ? String(path.split(separator: "/").last ?? "附件") : name,
                                    filepath: path)
            }
            let nodeName = Net.str(row, "taskName")
            let recordText = Net.str(row, "record")
            let timeText = Net.str(row, "insdt")
            let stepTitle = nodeName.isEmpty ? "流程附件" : nodeName
            let userObj = Net.dict(row["user"])
            let userName: String = {
                let caption = PlantReadingValue.clean(Net.str(userObj, "caption"))
                if !caption.isEmpty { return caption }
                let nested = WorkOrderIssuerInfo.firstReadableName(in: userObj)
                if !nested.isEmpty { return nested }
                let fromRow = WorkOrderIssuerInfo.resolve(dicts: [row]).person
                if !fromRow.isEmpty { return fromRow }
                return PlantReadingValue.clean(Net.str(userObj, "id"))
            }()
            let sig = [
                nodeName.trimmingCharacters(in: .whitespacesAndNewlines),
                recordText.trimmingCharacters(in: .whitespacesAndNewlines),
                userName.trimmingCharacters(in: .whitespacesAndNewlines),
                WorkOrderIssuerInfo.cleanTimestamp(timeText)
            ].joined(separator: "|")
            if !sig.replacingOccurrences(of: "|", with: "").isEmpty,
               let existingIdx = indexBySignature[sig] {
                var mergedFiles = entries[existingIdx].files
                var existingPaths = Set(mergedFiles.map(\.filepath))
                var addedAny = false
                for f in files where existingPaths.insert(f.filepath).inserted {
                    mergedFiles.append(f)
                    addedAny = true
                }
                if addedAny {
                    var imgs: [RemoteAttachmentItem] = []
                    var docs: [FlowFileItem] = []
                    for file in mergedFiles {
                        let item = RemoteAttachmentItem(
                            source: .workOrder(path: file.filepath, namespace: "taskmaterial"),
                            filename: file.filename,
                            subtitle: stepTitle
                        )
                        if item.isImage { imgs.append(item) } else { docs.append(file) }
                    }
                    let old = entries[existingIdx]
                    entries[existingIdx] = Self(id: old.id, node: old.node, record: old.record,
                                                user: old.user, time: old.time, files: mergedFiles,
                                                imageItems: imgs, docFiles: docs)
                }
                continue
            }
            var imgs: [RemoteAttachmentItem] = []
            var docs: [FlowFileItem] = []
            for file in files {
                if !file.filepath.isEmpty {
                    let item = RemoteAttachmentItem(
                        source: .workOrder(path: file.filepath, namespace: "taskmaterial"),
                        filename: file.filename,
                        subtitle: stepTitle
                    )
                    if item.isImage {
                        imgs.append(item)
                        continue
                    }
                }
                docs.append(file)
            }
            if !sig.replacingOccurrences(of: "|", with: "").isEmpty {
                indexBySignature[sig] = entries.count
            }
            entries.append(Self(id: entries.count, node: nodeName, record: recordText,
                                user: userName, time: timeText, files: files,
                                imageItems: imgs, docFiles: docs))
        }
        return entries
    }
}

struct WorkOrderPreviewDoc: Identifiable {
    let id = UUID()
    let url: URL
}

struct WorkOrderPendingDeletion: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let onConfirm: () -> Void
}

/// 挂载在 Form 外层的共享弹窗宿主状态，彻底避免 iOS 15 将 Section 上的 .sheet/.fullScreenCover/.alert 复制到每个 UITableViewCell。
@MainActor
final class WorkOrderMediaPresenter: ObservableObject {
    @Published var previewDoc: WorkOrderPreviewDoc?
    @Published var gallerySession: AttachmentGallerySession?
    @Published var pendingDeletion: WorkOrderPendingDeletion?

    var isPresentingMedia: Bool {
        previewDoc != nil || gallerySession != nil
    }
}

private struct WorkOrderMediaHostModifier: ViewModifier {
    @ObservedObject var presenter: WorkOrderMediaPresenter

    func body(content: Content) -> some View {
        content
            .environmentObject(presenter)
            .background {
                Color.clear.sheet(item: $presenter.previewDoc) { doc in
                    DarkAdaptedQuickLookSheet(url: doc.url)
                        .ignoresSafeArea()
                }
            }
            .background {
                Color.clear.transparentFullScreenCover(item: $presenter.gallerySession) { session in
                    AttachmentGalleryViewer(items: session.items, initialIndex: session.initialIndex)
                }
            }
            .background {
                Color.clear.alert(item: $presenter.pendingDeletion) { item in
                    Alert(
                        title: Text(item.title),
                        message: Text(item.message),
                        primaryButton: .destructive(Text("删除"), action: item.onConfirm),
                        secondaryButton: .cancel()
                    )
                }
            }
    }
}

extension View {
    func workOrderMediaHost(_ presenter: WorkOrderMediaPresenter) -> some View {
        modifier(WorkOrderMediaHostModifier(presenter: presenter))
    }
}

struct WorkOrderFlowSection: View {
    let flow: [WorkOrderFlowEntry]
    @EnvironmentObject private var mediaPresenter: WorkOrderMediaPresenter
    @ObservedObject private var userDirectory = UserDirectoryCache.shared
    @State private var openingFile: String?
    @State private var attachmentError: String?

    private var allFlowImages: [RemoteAttachmentItem] {
        RemoteAttachmentItem.deduplicatedImages(from: flow.flatMap(\.imageItems))
    }

    var body: some View {
        let allImages = allFlowImages
        Section {
            VStack(alignment: .leading, spacing: 8) {
                if flow.isEmpty {
                    Text("暂无流程记录").foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(flow.enumerated()), id: \.element.id) { index, entry in
                            let isLatest = index == flow.count - 1
                            let stepImages = entry.imageItems
                            let docFiles = entry.docFiles
                            HStack(alignment: .top, spacing: 10) {
                                VStack(spacing: 0) {
                                    Image(systemName: isLatest ? "circle.inset.filled" : "circle.fill")
                                        .font(.system(size: isLatest ? 11 : 8))
                                        .foregroundStyle(isLatest ? C.barAccent : C.sub.opacity(0.65))
                                        .frame(width: 12, height: 18)
                                        .accessibilityHidden(true)
                                    if !isLatest {
                                        Rectangle()
                                            .fill(C.line)
                                            .frame(width: 1.5)
                                            .frame(maxHeight: .infinity)
                                    }
                                }
                                .frame(width: 12)
                                VStack(alignment: .leading, spacing: 6) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(entry.node.isEmpty ? "流程节点" : entry.node)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(C.text)
                                        if !entry.record.isEmpty {
                                            Text(entry.record)
                                                .font(.subheadline)
                                                .foregroundStyle(C.bodyText)
                                                .fixedSize(horizontal: false, vertical: true)
                                                .textSelection(.enabled)
                                        }
                                        let resolvedUser = userDirectory.namesByID[entry.user] ?? (WorkOrderIssuerInfo.isReadableHumanName(entry.user) ? entry.user : "")
                                        let metadata = [resolvedUser, WorkOrderIssuerInfo.cleanTimestamp(entry.time)].filter { !$0.isEmpty }.joined(separator: "  ")
                                        if !metadata.isEmpty {
                                            Text(metadata)
                                                .font(.footnote.monospacedDigit())
                                                .foregroundStyle(C.sub)
                                        }
                                    }
                                    .accessibilityElement(children: .combine)
                                    if !stepImages.isEmpty {
                                        AttachmentThumbnailGrid(
                                            items: stepImages,
                                            onTap: { tapped in
                                                AttachmentMediaCache.shared.prewarmFullImage(for: tapped)
                                                mediaPresenter.gallerySession = AttachmentGallerySession.make(items: allImages, tapped: tapped)
                                                    ?? AttachmentGallerySession(items: [tapped], initialIndex: 0)
                                            }
                                        )
                                        .padding(.top, 2)
                                    }
                                    ForEach(docFiles) { file in
                                        Button { Task { await openFlowFile(file) } } label: {
                                            HStack(spacing: 6) {
                                                Label(file.filename, systemImage: "paperclip")
                                                    .font(.footnote.weight(.medium))
                                                    .foregroundStyle(C.barAccent)
                                                if openingFile == file.id { ProgressView().scaleEffect(0.8) }
                                            }
                                            .frame(minHeight: 44, alignment: .leading)
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.borderless)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.bottom, isLatest ? 2 : 12)
                            }
                            if !isLatest {
                                Divider().padding(.leading, 22).padding(.bottom, 10)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
                if let attachmentError {
                    Text(attachmentError).font(.footnote).foregroundColor(C.dangerRed)
                }
            }
            .listRowBackground(C.surface)
        } header: {
            HStack {
                Text("流程记录")
                Spacer()
                if allImages.count >= 2 {
                    Button {
                        Haptics.selection()
                        if let first = allImages.first {
                            AttachmentMediaCache.shared.prewarmFullImage(for: first)
                        }
                        mediaPresenter.gallerySession = AttachmentGallerySession(items: allImages, initialIndex: 0)
                    } label: {
                        Text("共 \(allImages.count) 张图")
                            .font(.caption.weight(.medium))
                            .foregroundColor(C.barAccent)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(C.barAccent.opacity(0.12), in: Capsule())
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .textCase(nil)
                }
            }
        }
    }

    private func openFlowFile(_ file: FlowFileItem) async {
        let item = RemoteAttachmentItem(source: .taskMaterial(path: file.filepath), filename: file.filename)
        if item.isImage {
            AttachmentMediaCache.shared.prewarmFullImage(for: item)
            mediaPresenter.gallerySession = AttachmentGallerySession.make(items: allFlowImages, tapped: item)
                ?? AttachmentGallerySession(items: [item], initialIndex: 0)
            return
        }
        if let cached = AttachmentMediaCache.shared.cachedFileURL(for: item) {
            attachmentError = nil
            guard QLPreviewController.canPreview(cached as NSURL) else {
                attachmentError = "当前设备暂不支持直接预览该格式附件"
                return
            }
            mediaPresenter.previewDoc = WorkOrderPreviewDoc(url: cached)
            return
        }
        guard openingFile == nil else { return }
        openingFile = file.id
        attachmentError = nil
        defer { openingFile = nil }
        do {
            let url = try await AttachmentMediaCache.shared.fetchFile(for: item, priority: URLSessionTask.highPriority)
            if Task.isCancelled { return }
            guard QLPreviewController.canPreview(url as NSURL) else {
                attachmentError = "当前设备暂不支持直接预览该格式附件"
                return
            }
            mediaPresenter.previewDoc = WorkOrderPreviewDoc(url: url)
        } catch {
            if !Task.isCancelled && !(error is CancellationError) {
                attachmentError = error.localizedDescription
            }
        }
    }
}

struct HistoryDetailScreen: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @EnvironmentObject private var app: AppState
    @ObservedObject private var userDirectory = UserDirectoryCache.shared
    @StateObject private var mediaPresenter = WorkOrderMediaPresenter()
    let record: [String: Any]
    let abnormal: Bool
    @State private var detail: [String: Any] = [:]
    @State private var loading = true
    @State private var hasLoaded = false
    @State private var loadedRecordID = ""
    @State private var loadRequestID = UUID()
    @State private var error: String?
    @State private var flow: [WorkOrderFlowEntry] = []

    private var recordID: String { Net.str(record, "id") }

    private func first(_ values: String...) -> String {
        for raw in values {
            let cleaned = PlantReadingValue.clean(raw)
            if !cleaned.isEmpty { return cleaned }
        }
        return ""
    }

    private func stamp(_ value: String) -> String {
        WorkOrderIssuerInfo.cleanTimestamp(value)
    }

    private func ratingRow(_ title: String, score: Int) -> some View {
        let clamped = max(0, min(5, score))
        let stars = HStack(spacing: 2.5) {
            ForEach(1...5, id: \.self) { star in
                Image(systemName: star <= clamped ? "star.fill" : "star")
                    .font(.caption)
                    .foregroundStyle(star <= clamped ? C.warnOrange : C.sub.opacity(0.35))
                    .accessibilityHidden(true)
            }
            Text("\(score)分")
                .font(.caption.weight(.medium).monospacedDigit())
                .foregroundStyle(C.sub)
                .padding(.leading, 3)
        }
        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .fixedSize(horizontal: false, vertical: true)
                    stars
                }
            } else {
                HStack(spacing: 8) {
                    Text(title)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 6)
                    stars
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title) \(score) 分")
    }

    var body: some View {
        let unit = first(Net.str(Net.dict(record["unit"]), "name"),
                         Net.str(Net.dict(record["company"]), "name"),
                         Net.str(Net.dict(detail["unit"]), "name"),
                         Net.str(Net.dict(detail["company"]), "name"),
                         app.unitName)
        let section = Net.dict(record["processSection"])
        let detailSection = Net.dict(detail["processSection"])
        let issuerInfo = WorkOrderIssuerInfo.resolve(
            dicts: [record, detail],
            flowEntries: flow.map { ($0.node, $0.user, $0.time) },
            userDirectory: userDirectory.namesByID
        )
        let description = first(Net.str(record, "abnormityDescription"), Net.str(record, "problemcontent"),
                                Net.str(detail, "problemcontent"), Net.str(record, "contents"), Net.str(detail, "contents"))
        let result = first(Net.str(detail, "problemresult"), Net.str(record, "problemresult"))
        let detailStatus = PlantReadingValue.clean(Net.str(detail, "status"))
        let recordStatus = PlantReadingValue.clean(Net.str(record, "status"))
        let status = abnormal ? recordStatus : (detailStatus.isEmpty ? recordStatus : detailStatus)
        let statusName = ["0": "工单处理中", "1": "已完成", "2": "待处理", "3": "已关闭", "4": "已退回"][status]
        let wayRaw = first(Net.str(detail, "maintenanceWay"), Net.str(record, "maintenanceWay"))
        let wayName: String = ["0": "内部处理", "1": "外包处理", "2": "联合处理"][wayRaw] ?? wayRaw
        let plannedDue = stamp(first(Net.str(detail, "plannedenddt"), Net.str(record, "plannedenddt")))
        let finish = stamp(first(Net.str(detail, "actualFinishDate"), Net.str(detail, "solvetime"),
                                 Net.str(record, "actualFinishDate"), Net.str(record, "solvetime")))
        let durationText = finish.isEmpty ? "" : WorkOrderIssuerInfo.elapsedDurationText(from: issuerInfo.time, to: finish)
        let scheduleTag: (text: String, color: Color)? = {
            guard !plannedDue.isEmpty, !finish.isEmpty else { return nil }
            let refDate = WorkOrderIssuerInfo.parseFlexibleDate(finish) ?? Date()
            guard let diff = WorkOrderIssuerInfo.overdueDays(deadlineRaw: plannedDue, comparedTo: refDate), diff <= 0 else { return nil }
            return ("按期完成", C.okGreen)
        }()
        let planMoney = first(Net.str(detail, "planMoney"), Net.str(record, "planMoney"))
        let actualMoney = first(Net.str(detail, "actualMoney"), Net.str(record, "actualMoney"))
        let staffScore = Net.optionalInt(detail, "judgemaintainerstaff") ?? Net.optionalInt(record, "judgemaintainerstaff") ?? 0
        let resultScore = Net.optionalInt(detail, "judgeresult") ?? Net.optionalInt(record, "judgeresult") ?? 0
        let baseOpinion = first(Net.str(detail, "baseOpinion"), Net.str(record, "baseOpinion"))
        let linkedAbnormalID = first(
            Net.str(detail, "abnormityId"), Net.str(detail, "abnormalId"),
            Net.str(Net.dict(detail["abnormity"]), "id"), Net.str(record, "abnormityId"), Net.str(record, "abnormalId")
        )
        let eqCode = first(Net.str(detail, "equipmentCode"), Net.str(record, "equipmentCode"),
                           Net.str(Net.dict(detail["equipment"]), "equipmentcardid"))
        VStack(spacing: 0) {
            BlueHeader(title: abnormal ? "异常记录详情" : "缺陷记录详情", back: { dismiss() })
            Form {
                Section("问题描述") {
                    Text(description.isEmpty ? "暂无描述" : description).textSelection(.enabled)
                    if let statusName {
                        HStack {
                            Text("状态")
                            Spacer()
                            if let scheduleTag {
                                StatusPill(text: scheduleTag.text, color: scheduleTag.color)
                            }
                            StatusPill(
                                text: statusName,
                                color: (status == "1" || status == "3") ? C.doneText
                                    : (status == "4" ? C.dangerRed : (status == "2" ? C.warnOrange : C.barAccent))
                            )
                        }
                    }
                }
                .listRowBackground(C.surface)
                Section("上报信息") {
                    workOrderValue("所属厂区", unit)
                    workOrderValue("工艺段", first(Net.str(section, "sname"), Net.str(section, "name"),
                                                  Net.str(record, "processSectionName"),
                                                  Net.str(detailSection, "sname"), Net.str(detailSection, "name"),
                                                  Net.str(detail, "processSectionName")))
                    let equipmentDisplay = first(Net.str(record, "equipmentNames"),
                                                 Net.str(record, "equipmentName"), Net.str(detail, "equipmentNames"),
                                                 Net.str(detail, "equipmentName"))
                    if !equipmentDisplay.isEmpty {
                        workOrderValue("涉及设备", equipmentDisplay)
                    }
                    if !eqCode.isEmpty { workOrderValue("设备编号", eqCode) }
                    workOrderValue(abnormal ? "上报人" : "下发 / 发起人", issuerInfo.person)
                    workOrderValue(abnormal ? "上报时间" : "下发 / 发起时间", issuerInfo.time)
                    let number = first(Net.str(detail, "detailNumber"), Net.str(record, "detailNumber"))
                    if !number.isEmpty {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("工单编号")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 6)
                            Text(number)
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(C.bodyText)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                            Button {
                                UIPasteboard.general.string = number
                                Haptics.light()
                                app.show("工单编号已复制")
                            } label: {
                                Image(systemName: "doc.on.doc")
                                    .font(.caption)
                                    .foregroundStyle(C.barAccent)
                                    .frame(minWidth: 32, minHeight: 32)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("复制工单编号")
                        }
                    }
                    if !wayName.isEmpty { workOrderValue("处理方式", wayName) }
                    if !plannedDue.isEmpty { workOrderValue("计划完成", String(plannedDue.prefix(10))) }
                }
                .listRowBackground(C.surface)
                Section("处理结果与费用") {
                    if loading {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("正在读取处理结果")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let error {
                        Text(error).foregroundColor(C.dangerRed)
                        Button("重试") { Task { await load() } }
                    }
                    if !result.isEmpty {
                        Text(result).textSelection(.enabled)
                    } else if !loading && error == nil {
                        Text("暂无处理结果").foregroundStyle(.secondary)
                    }
                    if !finish.isEmpty { workOrderValue("实际完成", finish) }
                    if !durationText.isEmpty { workOrderValue("处理耗时", durationText) }
                    let hasValidPlanMoney = !planMoney.isEmpty && (Double(planMoney) ?? 0) > 0
                    let hasValidActualMoney = !actualMoney.isEmpty && (Double(actualMoney) ?? 0) > 0
                    if hasValidPlanMoney || hasValidActualMoney {
                        if hasValidPlanMoney && hasValidActualMoney {
                            workOrderValue("费用对比", "计划 ¥\(planMoney) / 实际 ¥\(actualMoney)")
                        } else if hasValidActualMoney {
                            workOrderValue("实际费用", "¥\(actualMoney)")
                        } else {
                            workOrderValue("计划费用", "¥\(planMoney)")
                        }
                    }
                    let remark = first(Net.str(detail, "remark"), Net.str(record, "remark"))
                    if !remark.isEmpty { workOrderValue("备注", remark) }
                    let materials = first(Net.str(detail, "materialOpinion"), Net.str(record, "materialOpinion"))
                    if !materials.isEmpty { workOrderValue("材料使用", materials) }
                }
                .listRowBackground(C.surface)
                if staffScore > 0 || resultScore > 0 || !baseOpinion.isEmpty {
                    Section("维修评价") {
                        if staffScore > 0 {
                            ratingRow("维修人员评分", score: staffScore)
                        }
                        if resultScore > 0 {
                            ratingRow("维修结果评分", score: resultScore)
                        }
                        if !baseOpinion.isEmpty {
                            Text(baseOpinion).textSelection(.enabled)
                        }
                    }
                    .listRowBackground(C.surface)
                }
                if abnormal && !recordID.isEmpty {
                    WorkOrderAttachments(masterID: recordID, abnormal: true, title: "原异常上报附件")
                } else if !abnormal && !linkedAbnormalID.isEmpty {
                    WorkOrderAttachments(masterID: linkedAbnormalID, abnormal: true, title: "原异常上报附件")
                }
                if (!abnormal && !loading && error == nil) || !flow.isEmpty { WorkOrderFlowSection(flow: flow) }
            }
            .hideScrollBackground()
            .background(C.bg)
            .compactFormTopPadding(8)
            .softScrollEdges(.vertical)
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .workOrderMediaHost(mediaPresenter)
        .task(id: recordID) {
            Task { await userDirectory.ensureLoaded() }
            if hasLoaded && loadedRecordID == recordID && error == nil { return }
            if loadedRecordID != recordID {
                detail = [:]
                flow = []
                hasLoaded = false
                error = nil
            }
            await load()
        }
    }

    private func load() async {
        let reqID = UUID()
        loadRequestID = reqID
        loading = true
        error = nil
        defer { if loadRequestID == reqID { loading = false } }
        guard !recordID.isEmpty else {
            hasLoaded = true
            loadedRecordID = recordID
            return
        }
        do {
            let path = abnormal ? "getMaintenanceDetailsByAbnormal" : "showMaintenanceDetailView"
            let raw = try await Net.shared.query("SIPAIIS_Equipment/maintenance/\(path).do",
                [abnormal ? "abnormalId" : "id": recordID])
            try Task.checkCancellation()
            guard loadRequestID == reqID else { return }
            let root = Net.dict(raw)
            let code = Net.str(root, "code")
            if !code.isEmpty && code != "1" && !Net.isOK(raw) {
                throw APIError.message(Net.message(raw, fallback: "读取处理结果失败"))
            }
            let resolved = Self.detailResponse(raw)
            let maintenance = Net.dict(resolved["maintenanceDetail"])
            let loadedDetail = maintenance.isEmpty ? resolved : maintenance
            let loadedFlow = WorkOrderFlowEntry.decode(resolved)
            // 第一跳结果立刻上屏并结束转圈，不再把整个详情页卡死在第二跳 showMaintenanceDetailView.do 后
            detail = loadedDetail
            flow = loadedFlow
            hasLoaded = true
            loadedRecordID = recordID
            loading = false
            userDirectory.learn(from: [record, loadedDetail] + Net.array(resolved, key: "businessUnitRecords"))

            // 若异常记录关联了维保工单且首跳未带流程，静默补充流程与评价，不阻塞主信息阅读
            let linkedDetailID = Net.str(loadedDetail, "id")
            if abnormal && !linkedDetailID.isEmpty && loadedFlow.isEmpty {
                if let viewRaw = try? await Net.shared.query("SIPAIIS_Equipment/maintenance/showMaintenanceDetailView.do", ["id": linkedDetailID]),
                   !Task.isCancelled, loadRequestID == reqID {
                    let viewResolved = Self.detailResponse(viewRaw)
                    let viewMaint = Net.dict(viewResolved["maintenanceDetail"])
                    if !viewMaint.isEmpty {
                        detail = detail.merging(viewMaint) { current, incoming in
                            if incoming is NSNull || (incoming as? String)?.isEmpty == true { return current }
                            return incoming
                        }
                    }
                    let viewFlow = WorkOrderFlowEntry.decode(viewResolved)
                    if !viewFlow.isEmpty { flow = viewFlow }
                    userDirectory.learn(from: Net.array(viewResolved, key: "businessUnitRecords"))
                }
            }
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && loadRequestID == reqID {
                self.error = error.localizedDescription
            }
        }
    }

    nonisolated static func detailResponse(_ raw: Any) -> [String: Any] {
        let root = Net.dict(raw)
        if let rows = Net.objectRows(root["result"]) ?? Net.objectRows(raw) { return rows.first ?? [:] }
        let result = Net.dict(root["result"])
        let data = Net.dict(root["data"])
        return !result.isEmpty ? result : (!data.isEmpty ? data : root)
    }
}
