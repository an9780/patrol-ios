import SwiftUI

// MARK: - 排班列表（照 activity_schedule_sheet_list.xml + item_schedule_sheet.xml）

@MainActor
final class ScheduleListStore: ObservableObject {
    @Published var rows: [[String: Any]] = []
    @Published var loading = false
    @Published private(set) var loadingMore = false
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
            page = 0
            hasMore = false
            updatedAt = nil
        }
        filters = nextFilters
        await loadPage(requestedPage: 1)
    }

    func loadMore() async {
        guard page > 0, hasMore, !loading else { return }
        await loadPage(requestedPage: page + 1)
    }

    func removeRow(id: String) {
        rows.removeAll { Net.str($0, "id") == id }
    }

    private func loadPage(requestedPage: Int) async {
        requestNumber += 1
        let request = requestNumber
        loading = true
        if requestedPage > 1 { loadingMore = true }
        error = nil
        defer {
            if requestNumber == request {
                loading = false
                loadingMore = false
            }
        }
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
            UserDirectoryCache.shared.learn(from: incoming)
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
    @ObservedObject private var userDirectory = UserDirectoryCache.shared
    @State private var keyword = ""
    @Environment(\.dismiss) private var dismiss
    @State private var creating = false
    @State private var lastLoadedKey = ""
    @State private var selectedRow: SelectedScheduleRow?
    @State private var pendingDelete: PendingDeleteRow?
    @State private var deletingID: String?
    @State private var deleteError: String?

    private struct IndexedScheduleRow: Identifiable {
        let id: String
        let index: Int
        let raw: [String: Any]
    }

    private struct SelectedScheduleRow: Identifiable {
        let id: String
        let raw: [String: Any]
        let status: String
    }

    private struct PendingDeleteRow: Identifiable {
        let id: String
        let contents: String
    }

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
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除搜索")
                }
                Button("搜索") {
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    Task { await store.load(unit: app.unit, keyword: keyword) }
                }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(C.bar)
                    .disabled(store.loading)
            }
            .padding(.horizontal, 14)
            .frame(height: 38)
            .adaptiveSearchField()
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            let showInitialLoading = store.loading && store.updatedAt == nil && store.rows.isEmpty
            PullRefreshScrollView(updatedAt: store.updatedAt,
                                  centerShortContent: !showInitialLoading && store.rows.isEmpty,
                                  refresh: { await store.load(unit: app.unit, keyword: keyword) }) {
                if showInitialLoading {
                    WorkOrderSkeletonList()
                } else if store.rows.isEmpty {
                    VStack {
                        EmptyHint(text: store.error ?? "暂无调度单")
                        if store.error != nil {
                            Button("重试") { Task { await store.load(unit: app.unit, keyword: keyword) } }
                        }
                    }
                } else {
                    LazyVStack(spacing: 0) {
                        let indexedRows = store.rows.enumerated().map { idx, raw -> IndexedScheduleRow in
                            let id = Net.str(raw, "id")
                            return IndexedScheduleRow(id: id.isEmpty ? "sched-\(idx)" : id, index: idx, raw: raw)
                        }
                        ForEach(indexedRows) { entry in
                            let d = entry.raw
                            let rowID = Net.str(d, "id")
                            let rowStatus = status(for: d)
                            card(d, rowID: rowID, rowStatus: rowStatus)
                                .onAppear {
                                    if store.hasMore && !store.loading && entry.index >= store.rows.count - 3 {
                                        Task { await store.loadMore() }
                                    }
                                }
                        }
                        if store.loadingMore {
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
            ScheduleCreateScreen(onCreated: {
                Task { await store.load(unit: app.unit, keyword: keyword) }
            }).environmentObject(app)
        }
        .push(item: $selectedRow) { item in
            DispatchDetailScreen(
                orderId: item.id,
                previewContents: Net.str(item.raw, "contents"),
                previewOrder: item.raw,
                previewStatus: item.status,
                onDeleted: {
                    withAnimation(.easeOut(duration: 0.2)) {
                        store.removeRow(id: item.id)
                    }
                }
            )
            .environmentObject(app)
            .hideTabBar()
        }
        .alert("确认删除调度单", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        )) {
            Button("取消", role: .cancel) { pendingDelete = nil }
            Button("确认删除", role: .destructive) {
                if let target = pendingDelete {
                    pendingDelete = nil
                    Task { await performDelete(target) }
                }
            }
        } message: {
            let text = pendingDelete?.contents ?? ""
            let snippet = text.isEmpty ? "该条调度单" : "「\(text.prefix(40))」"
            Text("确定要删除\(snippet)吗？删除后网页端与手机端将同步删除，不可恢复。")
        }
        .alert("删除失败", isPresented: Binding(
            get: { deleteError != nil },
            set: { if !$0 { deleteError = nil } }
        )) {
            Button("知道了", role: .cancel) { deleteError = nil }
        } message: {
            Text(deleteError ?? "")
        }
        .task(id: [app.unit, String(app.foregroundRefresh)]) {
            Task { await userDirectory.ensureLoaded() }
            let key = "\(app.unit)|\(app.foregroundRefresh)"
            if store.updatedAt != nil && store.error == nil && lastLoadedKey == key { return }
            lastLoadedKey = key
            await store.load(unit: app.unit, keyword: keyword)
            userDirectory.learn(from: store.rows)
        }
    }

    /// item_schedule_sheet.xml
    private func card(_ d: [String: Any], rowID: String, rowStatus: String) -> some View {
        let task = Net.array(d, key: "tasks").first ?? [:]
        let candidates = Net.array(task, key: "candidates").map { Net.str($0, "caption") }
            .filter { !$0.isEmpty }.joined(separator: "|")
        let company = Net.dict(d["targetCompany"])
        let companyName = Net.str(company, "name")
        let contents = Net.str(d, "contents")
        let isDeleting = !rowID.isEmpty && deletingID == rowID
        let issuerInfo = WorkOrderIssuerInfo.resolve(
            dicts: [d, task],
            userDirectory: userDirectory.namesByID
        )
        return VStack(alignment: .leading, spacing: 7) {
            Button {
                guard !rowID.isEmpty else { return }
                selectedRow = SelectedScheduleRow(id: rowID, raw: d, status: rowStatus)
            } label: {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 8) {
                        Image("moudle_flow")
                            .resizable().scaledToFit()
                            .frame(width: 18, height: 18)
                        Text([Net.str(d, "typeName"), Net.str(d, "adjustmentLevel").isEmpty ? "" : Net.str(d, "adjustmentLevel") + "级"].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if !rowStatus.isEmpty {
                            StatusPill(text: rowStatus, color: rowStatus == "已完成" ? C.okGreen : C.bar)
                        }
                    }
                    Text(contents)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)

                    if !issuerInfo.isEmpty {
                        WorkOrderIssuerLine(label: "下发", info: issuerInfo)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Divider()

            HStack(spacing: 8) {
                Text(companyName.isEmpty ? Net.str(company, "sname") : companyName)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(C.bar)
                    .lineLimit(1)
                if !candidates.isEmpty {
                    Text("待办：" + candidates)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                let startDate = String(Net.str(d, "stdt").prefix(10))
                if !startDate.isEmpty {
                    Text(startDate)
                        .font(.caption)
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(.secondary)
                }
                if !rowID.isEmpty {
                    Button {
                        Haptics.selection()
                        pendingDelete = PendingDeleteRow(id: rowID, contents: contents)
                    } label: {
                        HStack(spacing: 3) {
                            if isDeleting {
                                ProgressView().scaleEffect(0.65)
                            } else {
                                Image(systemName: "trash")
                                    .font(.caption2.weight(.semibold))
                            }
                            Text(isDeleting ? "删除中" : "删除")
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(C.dangerRed)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(C.dangerRed.opacity(0.11), in: Capsule())
                        .frame(minHeight: 30)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(deletingID != nil)
                    .accessibilityLabel("删除调度单")
                }
            }
        }
        .padding(12)
        .elevatedCard(cornerRadius: 12)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .contextMenu {
            if !rowID.isEmpty {
                Button(role: .destructive) {
                    Haptics.selection()
                    pendingDelete = PendingDeleteRow(id: rowID, contents: contents)
                } label: {
                    Label("删除调度单", systemImage: "trash")
                }
            }
        }
    }

    private func performDelete(_ target: PendingDeleteRow) async {
        guard deletingID == nil else { return }
        deletingID = target.id
        defer { deletingID = nil }
        do {
            try await DispatchStore.deleteOrder(id: target.id)
            Haptics.success()
            withAnimation(.easeOut(duration: 0.2)) {
                store.removeRow(id: target.id)
            }
            app.show("调度单已同步删除")
        } catch {
            deleteError = error.localizedDescription
        }
    }

    private func status(for order: [String: Any]) -> String {
        guard let tasks = Net.objectRows(order["tasks"]) else { return "" }
        guard let task = tasks.first else { return "已完成" }
        let name = Net.str(task, "name")
        return name.isEmpty ? "处理中" : name
    }
}
