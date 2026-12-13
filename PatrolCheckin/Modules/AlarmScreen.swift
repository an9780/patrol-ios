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

    private static func alarmKey(_ row: [String: Any]) -> String? {
        let id = Net.str(row, "id")
        if !id.isEmpty { return id }
        let time = displayTime(row)
        let desc = Net.str(row, "describe").isEmpty ? Net.str(row, "content") : Net.str(row, "describe")
        guard !time.isEmpty || !desc.isEmpty else { return nil }
        return "\(time)|\(desc)"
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
                throw APIError.message("后台未返回报警记录列表")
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
                var seen = Set(rows.map { Net.str($0, "id") }.filter { !$0.isEmpty })
                rows.append(contentsOf: received.filter {
                    let k = Net.str($0, "id")
                    return k.isEmpty || seen.insert(k).inserted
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
        let keys = Set(received.compactMap(Self.alarmKey))
        defer {
            knownAlarmKeys.formUnion(keys)
            seeded = true
        }
        guard seeded else { return }
        let hasNewUnconfirmed = received.contains { row in
            guard Net.str(row, "status") == "0", let key = Self.alarmKey(row) else { return false }
            return !knownAlarmKeys.contains(key)
        }
        let soundEnabled = UserDefaults.standard.object(forKey: "alarmSoundEnabled") as? Bool ?? true
        if hasNewUnconfirmed && soundEnabled {
            AudioServicesPlaySystemSound(1007)
        }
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
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var level = ""
    @State private var category = Category.all
    @State private var statusFilter = ""
    @State private var start = DateRangeBar.calendar.date(byAdding: .day, value: -7, to: Date()) ?? Date()
    @State private var end = Date()
    @State private var alarmToConfirm: String?
    @State private var showConfirmation = false
    @State private var confirmingID: String?
    @State private var confirmationError: String?
    @State private var lastLoadedKey = ""

    private func categoryName(_ row: [String: Any]) -> String {
        let levelOne = Net.str(row, "alarmTypeLv1")
        let code = levelOne.isEmpty ? Net.str(row, "alarmType") : levelOne
        return Category(rawValue: code)?.title ?? code
    }

    private var unconfirmedCount: Int {
        store.rows.reduce(0) { $0 + (Net.str($1, "status") == "0" ? 1 : 0) }
    }

    private var filteredRows: [[String: Any]] {
        guard !statusFilter.isEmpty else { return store.rows }
        return store.rows.filter { Net.str($0, "status") == statusFilter }
    }

    private struct AlarmRowItem: Identifiable {
        let id: String
        let index: Int
        let row: [String: Any]
    }

    private var filteredRowItems: [AlarmRowItem] {
        var seen = Set<String>()
        return filteredRows.enumerated().map { idx, row in
            let rawID = Net.str(row, "id")
            let base = rawID.isEmpty ? "alarm-\(AlarmStore.displayTime(row))-\(idx)" : rawID
            let uniqueID = seen.insert(base).inserted ? base : "\(base)-\(idx)"
            return AlarmRowItem(id: uniqueID, index: idx, row: row)
        }
    }

    private func reload() async {
        confirmationError = nil
        let effectiveEnd = DateRangeBar.calendar.isDateInToday(end) ? max(end, Date()) : end
        await store.load(unit: app.unit, start: start, end: effectiveEnd, query: query, level: level,
                         category: category.rawValue)
    }

    var body: some View {
        VStack(spacing: 0) {
            AdaptiveGlassContainer(spacing: 8) {
                HStack(spacing: 8) {
                    HeaderGlassCircleButton(systemName: "chevron.left", accessibilityLabel: "返回", fontSize: 16) {
                        dismiss()
                    }
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.white.opacity(0.82))
                            .accessibilityHidden(true)
                        TextField("按测点或报警内容搜索", text: $query)
                            .font(.subheadline)
                            .foregroundStyle(.white)
                            .tint(.white)
                            .submitLabel(.search)
                            .onSubmit { Task { await reload() } }
                        if !query.isEmpty {
                            Button {
                                query = ""
                                Task { await reload() }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.white.opacity(0.75))
                                    .frame(width: 28, height: 28)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("清除搜索")
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .liquidGlassVividHeader(in: Capsule(), interactive: true, fillOpacity: 0.16)
                    .environment(\.colorScheme, .dark)
                    Button {
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                        Task { await reload() }
                    } label: {
                        HeaderGlassPill {
                            Text("搜索")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.leading, 6)
            .padding(.trailing, 12)
            .frame(height: BlueHeader.standardHeight)
            .background(
                C.headerGradient,
                ignoresSafeAreaEdges: .top
            )
            .overlay(alignment: .bottom) {
                if colorScheme == .dark {
                    Rectangle().fill(Color.white.opacity(0.08)).frame(height: 0.5)
                }
            }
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
                Text(unconfirmedCount > 99 ? "报警中 99+" : (unconfirmedCount > 0 ? "报警中 \(unconfirmedCount)" : "报警中")).tag("0")
                Text("已确认").tag("1")
                Text("已恢复").tag("2")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
            .onChange(of: statusFilter) { _ in Haptics.selection() }
            if let error = store.error, !store.rows.isEmpty {
                Text(error).font(.footnote).foregroundColor(C.dangerRed).padding(.horizontal, 12)
            }
            if let confirmationError {
                Text(confirmationError).font(.footnote).foregroundStyle(C.dangerRed).padding(.horizontal, 12)
            }
            let showInitialLoading = store.loading && store.updatedAt == nil && store.rows.isEmpty
            let items = filteredRowItems
            PullRefreshScrollView(updatedAt: store.updatedAt,
                                  centerShortContent: !showInitialLoading && items.isEmpty,
                                  refresh: { await reload() }) {
                if showInitialLoading {
                    WorkOrderSkeletonList()
                } else if items.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "bell.slash").font(.largeTitle)
                            .foregroundColor(C.grayText.opacity(0.6))
                        Text(store.error ?? (statusFilter.isEmpty
                             ? "暂无报警记录"
                             : (store.hasMore ? "当前已加载记录中暂无该状态报警" : "当前状态下暂无报警记录")))
                            .font(.system(size: 14))
                            .foregroundColor(C.grayText)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16)
                        if store.error != nil {
                            Button("重试") { Task { await reload() } }
                                .buttonStyle(.bordered)
                        } else if store.hasMore && !statusFilter.isEmpty {
                            Button(store.loading ? "加载中…" : "继续加载更多") {
                                Task { await store.loadMore() }
                            }
                            .buttonStyle(.bordered)
                            .disabled(store.loading)
                        }
                    }
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(items) { item in
                            alarmRow(item.row)
                                .onAppear {
                                    if statusFilter.isEmpty && store.hasMore && !store.loading && item.index >= items.count - 3 {
                                        Task { await store.loadMore() }
                                    }
                                }
                        }
                        if store.loadingMore {
                            ProgressView().padding()
                        } else if store.hasMore {
                            Button("加载更多") { Task { await store.loadMore() } }.padding()
                        }
                    }
                }
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .dismissKeyboardOnDrag()
        .task(id: "\(app.unit)|\(Int(start.timeIntervalSince1970))|\(Int(end.timeIntervalSince1970))|\(level)|\(category.rawValue)|\(app.foregroundRefresh)") {
            let key = "\(app.unit)|\(Int(start.timeIntervalSince1970))|\(Int(end.timeIntervalSince1970))|\(level)|\(category.rawValue)|\(app.foregroundRefresh)"
            if store.updatedAt != nil && store.error == nil && lastLoadedKey == key { return }
            lastLoadedKey = key
            await reload()
        }
        .alert("确认报警", isPresented: $showConfirmation) {
            Button("取消", role: .cancel) {}
            Button("确认报警") {
                if let id = alarmToConfirm { Task { await confirmAlarm(id) } }
            }
        } message: {
            Text("确认将这条报警标记为已确认？")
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
                throw APIError.message(Net.message(raw, fallback: "后台未确认报警操作"))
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
            confirmationError = error.localizedDescription
        }
    }

    /// 报警记录现代卡片（14pt 连续圆角 + 状态胶囊 + 柔和阴影）
    private func alarmRow(_ d: [String: Any]) -> some View {
        let state = Net.str(d, "status")
        let stateText = ["0": "报警中", "1": "已确认", "2": "已恢复"][state] ?? state
        let stateColor: Color = state == "0" ? C.dangerRed : (state == "2" ? C.okGreen : C.bar)
        let id = Net.str(d, "id")
        return HStack(alignment: .top, spacing: 10) {
            Image("moudle_alarm_logo")
                .resizable().scaledToFit()
                .padding(6)
                .frame(width: 40, height: 40)
                .background(stateColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    let levelText = levelName(Net.str(d, "alarmLevel"))
                    if !levelText.isEmpty {
                        Text(levelText)
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundColor(state == "0" ? C.dangerRed : C.text)
                    }
                    let cat = categoryName(d)
                    if !cat.isEmpty {
                        Text(cat)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !stateText.isEmpty {
                        StatusPill(text: stateText, color: stateColor)
                    }
                }

                Text(Net.str(d, "describe").isEmpty
                     ? Net.str(d, "content") : Net.str(d, "describe"))
                    .font(.system(size: 15.5))
                    .foregroundStyle(C.text)
                    .frame(maxWidth: .infinity, alignment: .leading)

                HStack {
                    Text(String(AlarmStore.displayTime(d).prefix(16)))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Spacer()
                    if state == "0", !id.isEmpty {
                        Button {
                            guard confirmingID == nil else { return }
                            alarmToConfirm = id
                            showConfirmation = true
                        } label: {
                            HStack(spacing: 5) {
                                if confirmingID == id { ProgressView().scaleEffect(0.75) }
                                Text(confirmingID == id ? "正在确认…" : "确认报警")
                                    .font(.caption.weight(.semibold))
                            }
                        }
                        .adaptiveGlassButton(prominent: false, tint: C.bar)
                        .controlSize(.small)
                        .disabled(confirmingID != nil)
                    }
                }
            }
        }
        .padding(11)
        .elevatedCard(
            cornerRadius: 12,
            borderColor: state == "0" ? C.dangerRed.opacity(0.32) : C.cardHairline,
            borderWidth: 0.7
        )
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
    }
    private func levelName(_ value: String) -> String {
        ["1": "一级报警", "2": "二级报警", "3": "三级报警", "4": "四级报警"][value] ?? value
    }
}
