import AudioToolbox
import SwiftUI

// MARK: - 报警列表（严格照 res/layout/item_alarm.xml 还原）

@MainActor
final class AlarmStore: ObservableObject {
    @Published var rows: [[String: Any]] = []
    @Published var loading = false
    @Published private(set) var loadingMore = false
    @Published var error: String?
    @Published private(set) var hasMore = false
    @Published private(set) var updatedAt: Date?
    private var page = 0
    private var requestNumber = 0
    private var filters: [String: String] = [:]
    private var coreFilters: [String: String] = [:]
    private var lastEndTime: String = ""
    private var knownAlarmKeys: Set<String> = []
    private var seeded = false
    private let pageSize = 50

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
            error = "开始时间应早于结束时间"
            return
        }
        let format = Self.dateTimeFormatter
        let nextEddt = format.string(from: end) + ":59"
        let nextCore = ["unitId": unit, "rows": String(pageSize), "sort": "insdt", "order": "desc",
                        "stdt": format.string(from: start) + ":00",
                        "alarmLevel": level, "alarmType": category, "subscription": "",
                        "describe": query.trimmingCharacters(in: .whitespacesAndNewlines)]
        var nextFilters = nextCore
        nextFilters["eddt"] = nextEddt
        let isForwardSlideOnly = (coreFilters == nextCore && !lastEndTime.isEmpty && nextEddt >= lastEndTime)
        if filters != nextFilters {
            filters = nextFilters
            coreFilters = nextCore
            lastEndTime = nextEddt
            if !isForwardSlideOnly {
                page = 0
                rows = []
                hasMore = false
                updatedAt = nil
                knownAlarmKeys = []
                seeded = false
            }
        }
        requestNumber += 1
        await loadPage(1, request: requestNumber)
    }

    func loadMore() async {
        guard hasMore, !loading else { return }
        requestNumber += 1
        await loadPage(page + 1, request: requestNumber)
    }

    private func loadPage(_ nextPage: Int, request: Int) async {
        var parameters = filters
        parameters["page"] = String(nextPage)
        loading = true
        if nextPage > 1 { loadingMore = true }
        error = nil
        defer {
            if requestNumber == request {
                loading = false
                loadingMore = false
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
                throw APIError.message("未获取到报警记录列表")
            }
            if nextPage == 1 {
                var seen = Set<String>()
                rows = received.enumerated().compactMap { idx, item in
                    let k = Net.str(item, "id")
                    let key = k.isEmpty ? "row-\(idx)-\(Self.displayTime(item))" : k
                    return seen.insert(key).inserted ? item : nil
                }
                updatedAt = Date()
                notifyIfNewAlarms(rows)
            } else {
                var seen = Set(rows.map(Self.alarmKey).filter { !$0.isEmpty && $0 != "|" })
                rows.append(contentsOf: received.filter { item in
                    let k = Self.alarmKey(item)
                    return k.isEmpty || k == "|" || seen.insert(k).inserted
                })
            }
            page = nextPage
            let total = result["total"] ?? root["total"]
            let count = total.flatMap { Int(String(describing: $0)) }
            hasMore = !received.isEmpty && (count.map { nextPage * pageSize < $0 } ?? (received.count == pageSize))
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && requestNumber == request {
                self.error = error.localizedDescription
            }
        }
    }

    private func notifyIfNewAlarms(_ received: [[String: Any]]) {
        let keys = Set(received.map(Self.alarmKey).filter { !$0.isEmpty && $0 != "|" })
        defer {
            knownAlarmKeys.formUnion(keys)
            seeded = true
        }
        guard seeded else { return }
        AlarmHiddenStore.shared.syncNamespaceIfNeeded()
        let hasNewUnconfirmed = received.contains { row in
            guard Net.str(row, "status") == "0" else { return false }
            let key = Self.alarmKey(row)
            guard !key.isEmpty && key != "|" else { return false }
            return !knownAlarmKeys.contains(key) && !AlarmHiddenStore.shared.isHidden(key)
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
    private let namespaceProvider: () -> String
    private let maxEntries = 500
    private var loadedNamespace: String = ""

    init(
        defaults: UserDefaults = .standard,
        namespaceProvider: @escaping () -> String = {
            "com.patrol.checkin.hiddenAlarms.\(Net.server).\(Net.shared.userid)"
        }
    ) {
        self.defaults = defaults
        self.namespaceProvider = namespaceProvider
        syncNamespaceIfNeeded()
    }

    var hiddenCount: Int {
        hiddenKeys.count
    }

    func syncNamespaceIfNeeded() {
        let ns = namespaceProvider()
        guard ns != loadedNamespace else { return }
        loadedNamespace = ns
        hiddenKeys = defaults.stringArray(forKey: ns) ?? []
    }

    func isHidden(_ key: String) -> Bool {
        syncNamespaceIfNeeded()
        guard !key.isEmpty else { return false }
        return hiddenSet.contains(key)
    }

    func hide(_ key: String) {
        hideMany([key])
    }

    func hideMany(_ keys: [String]) {
        syncNamespaceIfNeeded()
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
        guard !hiddenKeys.isEmpty else { return }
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
    @StateObject private var store = AlarmStore()
    @ObservedObject private var hiddenStore = AlarmHiddenStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var draftQuery = ""
    @State private var appliedQuery = ""
    @State private var level = ""
    @State private var category = Category.all
    @State private var statusFilter = ""
    @State private var start = DateRangeBar.calendar.date(byAdding: .day, value: -7, to: Date()) ?? Date()
    @State private var end = Date()
    @State private var pendingAlert: AlarmAlert?
    @State private var confirmingID: String?
    @State private var confirmationError: String?
    @State private var lastLoadedKey = ""
    @State private var selectedPoint: AlarmPointTarget?

    private struct AlarmPointTarget: Identifiable {
        let id = UUID()
        let pointID: String
        let name: String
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
        let row: [String: Any]
    }

    private struct AlarmSnapshot {
        let items: [AlarmRowItem]
        let unconfirmedCount: Int
        let resolvedKeys: [String]
        let hiddenInLoadedKeys: [String]
        var hiddenInLoadedCount: Int { hiddenInLoadedKeys.count }
    }

    private func computeSnapshot() -> AlarmSnapshot {
        let hidden = hiddenStore.hiddenSet
        var items: [AlarmRowItem] = []
        var unconfirmed = 0
        var resolvedKeys: [String] = []
        var hiddenInLoadedKeys: [String] = []
        var seen = Set<String>()
        for row in store.rows {
            let key = AlarmStore.alarmKey(row)
            if !key.isEmpty && hidden.contains(key) {
                hiddenInLoadedKeys.append(key)
                continue
            }
            let status = Net.str(row, "status")
            if status == "0" { unconfirmed += 1 }
            if status == "2" && !key.isEmpty && key != "|" { resolvedKeys.append(key) }
            if statusFilter.isEmpty || status == statusFilter {
                let rawID = Net.str(row, "id")
                let idx = items.count
                let base = rawID.isEmpty ? "alarm-\(AlarmStore.displayTime(row))-\(idx)" : rawID
                let uniqueID = seen.insert(base).inserted ? base : "\(base)-\(idx)"
                items.append(AlarmRowItem(id: uniqueID, index: idx, key: key, row: row))
            }
        }
        return AlarmSnapshot(
            items: items,
            unconfirmedCount: unconfirmed,
            resolvedKeys: resolvedKeys,
            hiddenInLoadedKeys: hiddenInLoadedKeys
        )
    }

    private func reload() async {
        confirmationError = nil
        let effectiveEnd = DateRangeBar.calendar.isDateInToday(end) ? max(end, Date()) : end
        await store.load(unit: app.unit, start: start, end: effectiveEnd, query: appliedQuery, level: level,
                         category: category.rawValue)
    }

    var body: some View {
        let snapshot = computeSnapshot()
        let unitLookup = Dictionary(app.orgUnits.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        return VStack(spacing: 0) {
            SearchBlueHeader(
                placeholder: "按测点或报警内容搜索",
                text: $draftQuery,
                onBack: { dismiss() },
                onSubmit: {
                    appliedQuery = draftQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                    Task { await reload() }
                },
                onClear: {
                    appliedQuery = ""
                    Task { await reload() }
                }
            )
            DateRangeBar(start: $start, end: $end, includesTime: true)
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
                        HStack(spacing: 3) {
                            Text(app.unitName)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .foregroundStyle(C.bar)
                        .padding(.horizontal, 9)
                        .frame(maxWidth: 100, minHeight: 36)
                        .adaptiveInputControl(in: Capsule(), legacyCornerRadius: 10)
                    }
                }

                Picker("报警类别", selection: $category) {
                    ForEach(Category.allCases) { item in Text(item.title).tag(item) }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(maxWidth: .infinity, minHeight: 36)
                .adaptiveInputControl(in: Capsule(), legacyCornerRadius: 10)

                Picker("报警级别", selection: $level) {
                    Text("全部级别").tag("")
                    ForEach(1...4, id: \.self) { index in
                        Text(levelName(String(index))).tag(String(index))
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(maxWidth: .infinity, minHeight: 36)
                .adaptiveInputControl(in: Capsule(), legacyCornerRadius: 10)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
            Picker("报警状态", selection: $statusFilter) {
                Text("全部").tag("")
                Text(snapshot.unconfirmedCount > 99 ? "报警中 99+" : (snapshot.unconfirmedCount > 0 ? "报警中 \(snapshot.unconfirmedCount)" : "报警中")).tag("0")
                Text("已确认").tag("1")
                Text("已恢复").tag("2")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
            .onChange(of: statusFilter) { _ in Haptics.selection() }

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
                                withAnimation(.easeOut(duration: 0.18)) {
                                    if !snapshot.hiddenInLoadedKeys.isEmpty {
                                        hiddenStore.restore(snapshot.hiddenInLoadedKeys)
                                    } else {
                                        hiddenStore.restoreAll()
                                    }
                                }
                                app.show(snapshot.hiddenInLoadedKeys.isEmpty ? "已恢复全部已删报警记录" : "已恢复本页删除的报警记录")
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(C.bar)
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
                                .padding(.vertical, 5)
                                .background(Color(uiColor: .secondarySystemFill), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 4)
            }
            if let error = store.error, !store.rows.isEmpty {
                Text(error).font(.footnote).foregroundColor(C.dangerRed).padding(.horizontal, 12)
            }
            if let confirmationError {
                Text(confirmationError).font(.footnote).foregroundStyle(C.dangerRed).padding(.horizontal, 12)
            }
            PullRefreshScrollView(updatedAt: store.updatedAt,
                                  centerShortContent: !showInitialLoading && items.isEmpty,
                                  refresh: { await reload() }) {
                if showInitialLoading {
                    WorkOrderSkeletonList()
                } else if items.isEmpty {
                    let emptyMessage: String = {
                        if let err = store.error { return err }
                        if !store.rows.isEmpty && snapshot.hiddenInLoadedCount > 0 && statusFilter.isEmpty {
                            return store.hasMore ? "当前已加载的报警记录均已清理，可继续加载更多" : "当前查询结果已全部清理"
                        }
                        if statusFilter.isEmpty { return "暂无报警记录" }
                        return store.hasMore ? "当前已加载记录中暂无该状态报警" : "当前状态下暂无报警记录"
                    }()
                    VStack(spacing: 12) {
                        EmptyHint(
                            text: emptyMessage,
                            systemImage: store.error != nil ? "exclamationmark.triangle" : "bell.slash",
                            isError: store.error != nil,
                            actionTitle: store.error != nil ? "重试" : nil,
                            action: store.error != nil ? { Task { await reload() } } : nil
                        )
                        if store.error == nil {
                            HStack(spacing: 10) {
                                if store.hasMore {
                                    Button(store.loading ? "加载中…" : "继续加载更多") {
                                        Task { await store.loadMore() }
                                    }
                                    .buttonStyle(.bordered)
                                    .tint(C.bar)
                                    .disabled(store.loading)
                                }
                                if snapshot.hiddenInLoadedCount > 0 || hiddenTotal > 0 {
                                    Button("恢复已删") {
                                        Haptics.selection()
                                        withAnimation(.easeOut(duration: 0.18)) {
                                            if !snapshot.hiddenInLoadedKeys.isEmpty {
                                                hiddenStore.restore(snapshot.hiddenInLoadedKeys)
                                            } else {
                                                hiddenStore.restoreAll()
                                            }
                                        }
                                        app.show(snapshot.hiddenInLoadedKeys.isEmpty ? "已恢复全部已删报警记录" : "已恢复本页删除的报警记录")
                                    }
                                    .buttonStyle(.bordered)
                                    .tint(C.bar)
                                }
                            }
                        }
                    }
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(items) { item in
                            alarmRow(item.row, key: item.key, unitLookup: unitLookup)
                                .onAppear {
                                    if store.hasMore && !store.loading && item.index >= items.count - 3 {
                                        Task { await store.loadMore() }
                                    }
                                }
                        }
                        ListPaginationFooter(
                            loadingMore: store.loadingMore,
                            hasMore: store.hasMore,
                            error: store.rows.isEmpty ? nil : store.error,
                            count: items.count,
                            itemUnit: "条报警",
                            onLoadMore: { Task { await store.loadMore() } }
                        )
                    }
                }
            }
            .softScrollEdges(.bottom)
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .dismissKeyboardOnDrag()
        .push(item: $selectedPoint) { target in
            PointHistoryScreen(pointId: target.pointID, pointName: target.name)
                .environmentObject(app)
                .hideTabBar()
        }
        .onAppear {
            hiddenStore.syncNamespaceIfNeeded()
        }
        .task(id: "\(app.unit)|\(Int(start.timeIntervalSince1970))|\(Int(end.timeIntervalSince1970))|\(level)|\(category.rawValue)|\(app.foregroundRefresh)") {
            let key = "\(app.unit)|\(Int(start.timeIntervalSince1970))|\(Int(end.timeIntervalSince1970))|\(level)|\(category.rawValue)|\(app.foregroundRefresh)"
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
                    withAnimation(.easeOut(duration: 0.18)) {
                        hiddenStore.hide(key)
                    }
                    app.show("已删除该条报警记录")
                }
            case .clearResolved(let keys):
                Button("清理 \(keys.count) 条", role: .destructive) {
                    pendingAlert = nil
                    Haptics.light()
                    withAnimation(.easeOut(duration: 0.18)) {
                        hiddenStore.hideMany(keys)
                    }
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

    private func confirmAlarm(_ id: String) async {
        guard confirmingID == nil, !id.isEmpty else { return }
        confirmingID = id
        confirmationError = nil
        defer { confirmingID = nil }
        do {
            let raw = try await Net.shared.getQuery("SIPAIIS_DataCenter/work/scadaAlarm/confirm.do", ["alarmId": id])
            guard Net.isOK(raw) || Net.str(Net.dict(raw), "code") == "1" else {
                throw APIError.message(Net.message(raw, fallback: "报警确认未完成，请重试"))
            }
            if let index = store.rows.firstIndex(where: { Net.str($0, "id") == id && Net.str($0, "status") == "0" }) {
                store.rows[index]["status"] = "1"
            }
            Haptics.success()
            app.show("报警已确认")
            if store.loadedPageCount <= 1 {
                await reload()
            }
        } catch {
            Haptics.error()
            confirmationError = error.localizedDescription
        }
    }

    /// 报警记录现代卡片（14pt 连续圆角 + 厂区/工艺段标识 + 状态胶囊 + 测点曲线跳转 + 删除清理）
    private func alarmRow(_ d: [String: Any], key: String, unitLookup: [String: String]) -> some View {
        let state = Net.str(d, "status")
        let stateText = ["0": "报警中", "1": "已确认", "2": "已恢复"][state] ?? state
        let stateColor: Color = state == "0" ? C.dangerRed : (state == "2" ? C.okGreen : PlantReadingIcon.PaletteToken.ocean.color)
        let id = Net.str(d, "id")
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
            for k in ["mpointName", "mPointName", "parmname", "pointName"] {
                let v = Net.str(d, k).trimmingCharacters(in: .whitespacesAndNewlines)
                if !v.isEmpty && v.lowercased() != "null" { return v }
            }
            let mp = Net.dict(d["mPoint"])
            let nested = Net.str(mp, "parmname").trimmingCharacters(in: .whitespacesAndNewlines)
            return nested.isEmpty ? "报警测点" : nested
        }()
        let plantTitle = AlarmStore.resolvePlantName(
            d,
            orgUnits: app.orgUnits,
            fallbackPlantName: app.unitName,
            isAggregateUnit: app.isAggregateUnit,
            unitNamesByID: unitLookup
        )
        let sectionTitle = AlarmStore.resolveSectionName(d)
        let desc = Net.str(d, "describe").isEmpty ? Net.str(d, "content") : Net.str(d, "describe")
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
                    let levelText = levelName(Net.str(d, "alarmLevel"))
                    if !levelText.isEmpty {
                        Text(levelText)
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundColor(state == "0" ? C.dangerRed : C.text)
                            .lineLimit(1)
                    }
                    let cat = categoryName(d)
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
                    .foregroundStyle(C.bar)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2.5)
                    .background(C.bar.opacity(0.10), in: Capsule())
                }

                Text(desc)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(C.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)

                let timeLabel = Text(String(AlarmStore.displayTime(d).prefix(16)))
                    .font(.caption)
                    .monospacedDigit()
                    .lineLimit(1)
                    .foregroundStyle(.secondary)

                if hasMultipleActions {
                    VStack(alignment: .leading, spacing: 6) {
                        timeLabel
                        HStack(spacing: 8) {
                            alarmRowActions(state: state, id: id, key: key, pointID: pointID, pointName: pointName)
                            Spacer(minLength: 0)
                        }
                    }
                } else {
                    HStack(spacing: 6) {
                        timeLabel
                        Spacer(minLength: 4)
                        alarmRowActions(state: state, id: id, key: key, pointID: pointID, pointName: pointName)
                    }
                }
            }
        }
        .padding(12)
        .elevatedCard(
            cornerRadius: 14,
            borderColor: state == "0" ? C.dangerRed.opacity(0.32) : C.cardHairline,
            borderWidth: 0.7
        )
        .accessibilityElement(children: .contain)
        .contextMenu {
            Button {
                UIPasteboard.general.string = [plantTitle, desc, AlarmStore.displayTime(d)]
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                app.show("已复制报警内容")
            } label: {
                Label("复制报警内容", systemImage: "doc.on.doc")
            }
            if state == "0", !id.isEmpty {
                Button {
                    pendingAlert = .confirm(id: id)
                } label: {
                    Label("确认报警", systemImage: "checkmark.circle")
                }
            }
            if !key.isEmpty && key != "|" {
                Button(role: .destructive) {
                    pendingAlert = .deleteSingle(key: key)
                } label: {
                    Label("删除记录", systemImage: "trash")
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
    }

    @ViewBuilder
    private func alarmRowActions(state: String, id: String, key: String, pointID: String, pointName: String) -> some View {
        if !pointID.isEmpty {
            Button {
                Haptics.selection()
                selectedPoint = AlarmPointTarget(pointID: pointID, name: pointName)
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "chart.xyaxis.line")
                        .font(.system(size: 11, weight: .semibold))
                    Text("曲线")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(C.bar)
                .padding(.horizontal, 10)
                .frame(minHeight: 32)
                .background(C.bar.opacity(colorScheme == .dark ? 0.18 : 0.11), in: Capsule())
                .contentShape(Rectangle())
            }
            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.95))
            .accessibilityLabel("查看\(pointName)历史曲线")
        }
        if state == "0", !id.isEmpty {
            Button {
                guard confirmingID == nil else { return }
                pendingAlert = .confirm(id: id)
            } label: {
                HStack(spacing: 4) {
                    if confirmingID == id {
                        ProgressView()
                            .tint(.white)
                            .scaleEffect(0.72)
                    }
                    Text(confirmingID == id ? "确认中…" : "确认报警")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(.white)
                .padding(.horizontal, 11)
                .frame(minHeight: 32)
                .background(C.bar, in: Capsule())
                .contentShape(Rectangle())
            }
            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.95))
            .disabled(confirmingID != nil)
        }
        if !key.isEmpty && key != "|" {
            Button {
                Haptics.selection()
                pendingAlert = .deleteSingle(key: key)
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 36, height: 32)
                    .background(Color(uiColor: .secondarySystemFill).opacity(0.85), in: Capsule())
                    .contentShape(Rectangle())
            }
            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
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
