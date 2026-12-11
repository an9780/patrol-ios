import SwiftUI

// MARK: - 排班列表（照 activity_schedule_sheet_list.xml + item_schedule_sheet.xml）

@MainActor
final class ScheduleListStore: ObservableObject {
    @Published var rows: [[String: Any]] = []
    @Published var loading = false
    @Published var error: String?
    @Published private(set) var hasMore = false
    @Published private(set) var updatedAt: Date?
    private var page = 0
    private var requestNumber = 0
    private var filters: [String: String] = [:]
    private let pageSize = 50

    func load(unit: String, keyword: String) async {
        let nextFilters = ["targetCompanyId": unit, "rows": String(pageSize), "sort": "insdt", "order": "desc",
                           "searchName": keyword.trimmingCharacters(in: .whitespacesAndNewlines)]
        if filters != nextFilters {
            rows = []
            hasMore = false
        }
        filters = nextFilters
        page = 0
        await loadPage(requestedPage: 1)
    }

    func loadMore() async {
        guard page > 0, hasMore, !loading else { return }
        await loadPage(requestedPage: page + 1)
    }

    private func loadPage(requestedPage: Int) async {
        requestNumber += 1
        let request = requestNumber
        loading = true
        error = nil
        defer { if requestNumber == request { loading = false } }
        var parameters = filters
        parameters["page"] = String(requestedPage)
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_DataCenter/work/processAdjustment/getlist.do", parameters)
            try Task.checkCancellation()
            guard requestNumber == request else { return }
            let root = Net.dict(raw)
            let result = Net.dict(root["result"])
            let payload: Any = root["rows"] ?? result["rows"] ?? result["list"] ?? raw
            guard let incoming = Net.objectRows(payload) else {
                throw APIError.message("后台未返回调度单列表")
            }
            var existing = requestedPage == 1 ? [] : rows
            var seen = Set(existing.map { Net.str($0, "id") })
            existing.append(contentsOf: incoming.filter {
                let id = Net.str($0, "id")
                return !id.isEmpty && seen.insert(id).inserted
            })
            rows = existing
            page = requestedPage
            if requestedPage == 1 { updatedAt = Date() }
            let total = max(Net.int(root, "total"), Net.int(result, "total"))
            hasMore = !incoming.isEmpty && (total > 0 ? page * pageSize < total : incoming.count == pageSize)
        } catch {
            if !Task.isCancelled && requestNumber == request { self.error = error.localizedDescription }
        }
    }
}

struct ScheduleListScreen: View {
    @EnvironmentObject var app: AppState
    @StateObject private var store = ScheduleListStore()
    @State private var keyword = ""
    @Environment(\.dismiss) private var dismiss
    @State private var creating = false
    @State private var lastLoadedKey = ""

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "调度单", trailing: AnyView(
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
                            HeaderGlassPill(subtlePillOnLegacy: true) {
                                HStack(spacing: 3) {
                                    Text(app.unitName)
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 9, weight: .semibold))
                                }
                                .foregroundColor(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                            }
                            .frame(maxWidth: 86, minHeight: 44)
                        }
                    }
                    Button {
                        creating = true
                    } label: {
                        HeaderGlassPill {
                            Text("新增")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                        }
                        .frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                }
            ), back: { dismiss() })

            // 液态玻璃搜索胶囊
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                TextField("搜索调度单", text: $keyword)
                    .font(.system(size: 14))
                    .submitLabel(.search)
                    .onSubmit { Task { await store.load(unit: app.unit, keyword: keyword) } }
                if !keyword.isEmpty {
                    Button {
                        keyword = ""
                        Task { await store.load(unit: app.unit, keyword: "") }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除搜索")
                }
                Button("搜索") { Task { await store.load(unit: app.unit, keyword: keyword) } }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(C.bar)
                    .disabled(store.loading)
            }
            .padding(.horizontal, 14)
            .frame(height: 38)
            .adaptiveSearchField()
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            PullRefreshScrollView(updatedAt: store.updatedAt,
                                  centerShortContent: store.rows.isEmpty,
                                  refresh: { await store.load(unit: app.unit, keyword: keyword) }) {
                if store.loading && store.rows.isEmpty {
                    ProgressView()
                } else if store.rows.isEmpty {
                    VStack {
                        EmptyHint(text: store.error ?? "暂无调度单")
                        if store.error != nil {
                            Button("重试") { Task { await store.load(unit: app.unit, keyword: keyword) } }
                        }
                    }
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(store.rows.indices, id: \.self) { index in
                            let d = store.rows[index]
                            NavigationLink {
                                DispatchDetailScreen(
                                    orderId: Net.str(d, "id"),
                                    previewContents: Net.str(d, "contents"),
                                    previewOrder: d,
                                    previewStatus: status(for: d)
                                )
                                    .environmentObject(app)
                                    .hideTabBar()
                            } label: {
                                card(d)
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                            .id(Net.str(d, "id").isEmpty ? "sched-\(index)" : Net.str(d, "id"))
                            .onAppear {
                                if store.hasMore && !store.loading && index >= store.rows.count - 3 {
                                    Task { await store.loadMore() }
                                }
                            }
                        }
                        if store.loading {
                            ProgressView().padding()
                        } else if let error = store.error {
                            Text(error).font(.footnote).foregroundColor(.red).padding(6)
                            Button("重试") { Task { await store.load(unit: app.unit, keyword: keyword) } }.padding(8)
                        } else if store.hasMore {
                            Button("加载更多") { Task { await store.loadMore() } }.padding()
                        }
                    }
                }
            }
            .background(C.bg)
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .dismissKeyboardOnDrag()
        .push(isPresented: $creating) {
            ScheduleCreateScreen().environmentObject(app)
        }
        .onChange(of: creating) { showing in
            if !showing { Task { await store.load(unit: app.unit, keyword: keyword) } }
        }
        .task(id: [app.unit, String(app.foregroundRefresh)]) {
            let key = "\(app.unit)|\(app.foregroundRefresh)"
            if !store.rows.isEmpty && lastLoadedKey == key { return }
            lastLoadedKey = key
            await store.load(unit: app.unit, keyword: keyword)
        }
    }

    /// item_schedule_sheet.xml
    private func card(_ d: [String: Any]) -> some View {
        let task = Net.array(d, key: "tasks").first ?? [:]
        let status = status(for: d)
        let candidates = Net.array(task, key: "candidates").map { Net.str($0, "caption") }
            .filter { !$0.isEmpty }.joined(separator: "|")
        let company = Net.dict(d["targetCompany"])
        let companyName = Net.str(company, "name")
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Image("moudle_flow")
                    .resizable().scaledToFit()
                    .frame(width: 18, height: 18)
                Text([Net.str(d, "typeName"), Net.str(d, "adjustmentLevel").isEmpty ? "" : Net.str(d, "adjustmentLevel") + "级"].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !status.isEmpty {
                    StatusPill(text: status, color: status == "已完成" ? C.okGreen : C.bar)
                }
            }
            Text(Net.str(d, "contents"))
                .font(.subheadline)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack(spacing: 8) {
                Text(companyName.isEmpty ? Net.str(company, "sname") : companyName)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(C.bar)
                    .lineLimit(1)
                if !candidates.isEmpty {
                    Text(candidates)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Text(String(Net.str(d, "stdt").prefix(10)))
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .elevatedCard(cornerRadius: 12)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }

    private func status(for order: [String: Any]) -> String {
        guard let tasks = Net.objectRows(order["tasks"]) else { return "" }
        guard let task = tasks.first else { return "已完成" }
        let name = Net.str(task, "name")
        return name.isEmpty ? "处理中" : name
    }
}
