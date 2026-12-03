import AudioToolbox
import SwiftUI

// MARK: - 报警列表（严格照 res/layout/item_alarm.xml 还原）

@MainActor
final class AlarmStore: ObservableObject {
    @Published var rows: [[String: Any]] = []
    @Published var loading = false
    @Published var error: String?
    @Published private(set) var hasMore = false
    @Published private(set) var updatedAt: Date?
    private var page = 0
    private var filters: [String: String] = [:]
    private var knownAlarmKeys: Set<String> = []
    private var seeded = false
    private let pageSize = 50

    private static let dateTimeFormatter: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "Asia/Shanghai")
        format.dateFormat = "yyyy-MM-dd HH:mm"
        return format
    }()

    func load(unit: String, start: Date, end: Date, query: String, level: String, category: String) async {
        guard !loading else { return }
        guard DateRangeBar.calendar.compare(start, to: end, toGranularity: .minute) != .orderedDescending else {
            error = "开始时间应早于结束时间"
            return
        }
        let format = Self.dateTimeFormatter
        let nextFilters = ["unitId": unit, "rows": String(pageSize), "sort": "insdt", "order": "desc",
                           "stdt": format.string(from: start) + ":00", "eddt": format.string(from: end) + ":59",
                           "alarmLevel": level, "alarmType": category, "subscription": "",
                           "describe": query.trimmingCharacters(in: .whitespacesAndNewlines)]
        if filters != nextFilters {
            filters = nextFilters
            page = 0
            rows = []
            hasMore = false
            knownAlarmKeys = []
            seeded = false
        }
        await loadPage(1)
    }

    func loadMore() async {
        guard hasMore else { return }
        await loadPage(page + 1)
    }

    private func loadPage(_ nextPage: Int) async {
        guard !loading else { return }
        var parameters = filters
        parameters["page"] = String(nextPage)
        loading = true
        error = nil
        defer { loading = false }
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_DataCenter/work/scadaAlarm/getAlarmListByCache.do", parameters)
            try Task.checkCancellation()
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
                    let key = k.isEmpty ? "row-\(idx)-\(Net.str(item, "alarmTime"))" : k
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
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func notifyIfNewAlarms(_ received: [[String: Any]]) {
        let keys = Set(received.compactMap { row -> String? in
            let id = Net.str(row, "id")
            if !id.isEmpty { return id }
            let fallback = Net.str(row, "alarmTime") + "|" + Net.str(row, "describe")
            return fallback == "|" ? nil : fallback
        })
        defer {
            knownAlarmKeys.formUnion(keys)
            seeded = true
        }
        guard seeded else { return }
        let hasNewUnconfirmed = received.contains { row in
            guard Net.str(row, "status") == "0" else { return false }
            let id = Net.str(row, "id")
            let key = id.isEmpty ? (Net.str(row, "alarmTime") + "|" + Net.str(row, "describe")) : id
            return !key.isEmpty && !knownAlarmKeys.contains(key)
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
    @StateObject private var store = AlarmStore()
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var level = ""
    @State private var category = Category.all
    @State private var start = Calendar.current.date(byAdding: .day, value: -7, to: Date()) ?? Date()
    @State private var end = Date()
    @State private var alarmToConfirm: String?
    @State private var showConfirmation = false
    @State private var confirmingID: String?
    @State private var confirmationError: String?

    private func categoryName(_ row: [String: Any]) -> String {
        let levelOne = Net.str(row, "alarmTypeLv1")
        let code = levelOne.isEmpty ? Net.str(row, "alarmType") : levelOne
        return Category(rawValue: code)?.title ?? code
    }

    private func reload() async {
        await store.load(unit: app.unit, start: start, end: end, query: query, level: level,
                         category: category.rawValue)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button { dismiss() } label: {
                    Image(systemName: "arrow.left").foregroundColor(.white)
                }
                .accessibilityLabel("返回")
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundColor(C.sub)
                        .accessibilityHidden(true)
                    TextField("按测点或报警内容搜索", text: $query)
                        .font(.subheadline)
                        .submitLabel(.search)
                        .onSubmit { Task { await reload() } }
                }
                    .padding(7)
                    .background(Color.white)
                    .clipShape(Capsule())
                Button("搜索") { Task { await reload() } }.foregroundColor(.white).disabled(store.loading)
            }
            .padding(.horizontal, 14)
            .frame(height: 50)
            .background(C.bar, ignoresSafeAreaEdges: .top)
            DateRangeBar(start: $start, end: $end, includesTime: true)
            HStack(spacing: 16) {
                Picker("报警类别", selection: $category) {
                    ForEach(Category.allCases) { item in Text(item.title).tag(item) }
                }
                Picker("报警级别", selection: $level) {
                    Text("全部级别").tag("")
                    ForEach(1...4, id: \.self) { index in
                        Text(levelName(String(index))).tag(String(index))
                    }
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .onChange(of: level) { _ in Task { await reload() } }
            .onChange(of: category) { _ in Task { await reload() } }
            .disabled(store.loading)
            if let error = store.error, !store.rows.isEmpty {
                Text(error).font(.footnote).foregroundColor(.red)
            }
            if let confirmationError {
                Text(confirmationError).font(.footnote).foregroundStyle(.red).padding(.horizontal)
            }
            PullRefreshScrollView(updatedAt: store.updatedAt,
                                  centerShortContent: store.rows.isEmpty,
                                  refresh: { await reload() }) {
                if store.loading && store.rows.isEmpty {
                    ProgressView()
                } else if store.rows.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "bell.slash").font(.largeTitle)
                            .foregroundColor(C.grayText.opacity(0.6))
                        Text(store.error ?? "暂无报警记录").font(.system(size: 14))
                            .foregroundColor(C.grayText)
                        if store.error != nil {
                            Button("重试") { Task { await reload() } }
                        }
                    }
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(store.rows.indices, id: \.self) { idx in
                            let d = store.rows[idx]
                            alarmRow(d)
                                .id(Net.str(d, "id").isEmpty ? "alarm-\(idx)-\(Net.str(d, "alarmTime"))" : Net.str(d, "id"))
                        }
                        if store.loading {
                            ProgressView().padding()
                        } else if store.hasMore {
                            Button("加载更多") { Task { await store.loadMore() } }.padding()
                        }
                    }
                }
            }
        }
        .background(C.bg)
        .navigationBarHidden(true)
        .keyboardDoneToolbar()
        .dismissKeyboardOnDrag()
        .task(id: [app.unit, String(app.foregroundRefresh)]) { await reload() }
        .onChange(of: start) { _ in Task { await reload() } }
        .onChange(of: end) { _ in Task { await reload() } }
        .confirmationDialog("确认这条报警？", isPresented: $showConfirmation, titleVisibility: .visible) {
            Button("确认报警") {
                if let id = alarmToConfirm { Task { await confirmAlarm(id) } }
            }
            Button("取消", role: .cancel) {}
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
            await reload()
        } catch {
            confirmationError = error.localizedDescription
        }
    }

    /// 严格照 item_alarm.xml：白底圆角 3、外边距 8/3/8/2、图标 50dp
    private func alarmRow(_ d: [String: Any]) -> some View {
        HStack(alignment: .center, spacing: 0) {
            Image("moudle_alarm_logo")
                .resizable().scaledToFit()
                .padding(8)
                .frame(width: 50)

            VStack(alignment: .leading, spacing: 0) {
                // 时间 + 状态
                HStack(spacing: 0) {
                    Text(String(Net.str(d, "insdt").replacingOccurrences(of: "T", with: " ").prefix(16)))
                        .font(.system(size: 13))
                        .foregroundColor(C.grayText)
                        .padding(.leading, 8).padding(.trailing, 8)
                        .padding(.top, 8).padding(.bottom, 3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    let state = Net.str(d, "status")
                    Text(["0": "报警", "1": "确认", "2": "恢复"][state] ?? state)
                        .font(.system(size: 13))
                        .foregroundColor(state == "0" ? Color(hex: 0xE0796C) : C.blue)
                        .padding(.leading, 8).padding(.trailing, 8)
                        .padding(.top, 8).padding(.bottom, 3)
                }

                // 级别 + 类型
                HStack(spacing: 0) {
                    Text(levelName(Net.str(d, "alarmLevel")))
                        .font(.system(size: 13))
                        .foregroundColor(Color(hex: 0xE0796C))
                        .padding(.leading, 8).padding(.trailing, 8)
                        .padding(.top, 3).padding(.bottom, 3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(categoryName(d))
                        .font(.system(size: 13))
                        .foregroundColor(Color(hex: 0x67686C))
                        .padding(.leading, 8).padding(.trailing, 8)
                        .padding(.top, 3).padding(.bottom, 3)
                }

                // 内容
                Text(Net.str(d, "describe").isEmpty
                     ? Net.str(d, "content") : Net.str(d, "describe"))
                    .font(.system(size: 14))
                    .foregroundColor(Color(hex: 0x67686C))
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                let id = Net.str(d, "id")
                if Net.str(d, "status") == "0", !id.isEmpty {
                    Button {
                        guard confirmingID == nil else { return }
                        alarmToConfirm = id
                        showConfirmation = true
                    } label: {
                        HStack(spacing: 6) {
                            Text(confirmingID == id ? "正在确认…" : "确认报警")
                            if confirmingID == id { ProgressView().scaleEffect(0.8) }
                        }
                    }
                    .buttonStyle(.bordered)
                    .padding([.horizontal, .bottom], 8)
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 3).fill(Color.white)
        )
        .padding(.leading, 8).padding(.trailing, 8)
        .padding(.top, 3).padding(.bottom, 2)
    }
    private func levelName(_ value: String) -> String {
        ["1": "一级报警", "2": "二级报警", "3": "三级报警", "4": "四级报警"][value] ?? value
    }
}
