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
        filters = ["targetCompanyId": unit, "rows": String(pageSize), "sort": "insdt", "order": "desc",
                   "searchName": keyword.trimmingCharacters(in: .whitespacesAndNewlines)]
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

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "调度单", trailing: AnyView(
                Button("新增") { creating = true }.foregroundColor(.white)
            ), back: { dismiss() })

            // 搜索框 36dp（bg_white_all 圆角 6）
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 6).fill(Color.white)
                HStack(spacing: 0) {
                    Image("moudle_search")
                        .resizable().scaledToFit()
                        .padding(8).frame(width: 36, height: 36)
                    TextField("搜索调度单", text: $keyword)
                        .font(.system(size: 14))
                        .padding(.leading, 9).padding(.trailing, 8)
                        .submitLabel(.search)
                        .onSubmit { Task { await store.load(unit: app.unit, keyword: keyword) } }
                    Button("搜索") { Task { await store.load(unit: app.unit, keyword: keyword) } }
                        .font(.subheadline)
                        .padding(.trailing, 12)
                        .disabled(store.loading)
                }
            }
            .frame(height: 36)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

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
                            } label: {
                                card(d)
                            }
                            .buttonStyle(.plain)
                            .id(Net.str(d, "id").isEmpty ? "sched-\(index)" : Net.str(d, "id"))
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
        .navigationBarHidden(true)
        .keyboardDoneToolbar()
        .dismissKeyboardOnDrag()
        .push(isPresented: $creating) {
            ScheduleCreateScreen().environmentObject(app)
        }
        .onChange(of: creating) { showing in
            if !showing { Task { await store.load(unit: app.unit, keyword: keyword) } }
        }
        .task(id: [app.unit, String(app.foregroundRefresh)]) {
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
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Image("moudle_flow")
                    .resizable().scaledToFit()
                    .padding(.leading, 10).padding(.vertical, 6)
                    .frame(width: 28, height: 28)
                Text([Net.str(d, "typeName"), Net.str(d, "adjustmentLevel").isEmpty ? "" : Net.str(d, "adjustmentLevel") + "级"].filter { !$0.isEmpty }.joined(separator: " | "))
                    .font(.system(size: 14)).foregroundColor(.black)
                    .padding(.leading, 8).padding(.trailing, 8)
                    .padding(.vertical, 5)
                    .frame(height: 30, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !status.isEmpty {
                    StatusPill(text: status, color: status == "已完成" ? .green : C.bar)
                        .padding(.leading, 10).padding(.trailing, 8).padding(.vertical, 5)
                }
            }
            Text("调度厂区： " + (companyName.isEmpty ? Net.str(company, "sname") : companyName))
                .font(.system(size: 14)).foregroundColor(.black)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("工单内容： " + Net.str(d, "contents"))
                .font(.system(size: 16)).foregroundColor(.black)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            if !candidates.isEmpty {
                Text(candidates)
                    .font(.system(size: 14)).foregroundColor(C.sub)
                    .padding(.horizontal, 10).padding(.vertical, 5)
            }
            Text("发起时间： " + String(Net.str(d, "stdt").prefix(10)))
                .font(.system(size: 14)).foregroundColor(.black)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(5)
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.white))
        .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color(hex: 0x2E59F7), lineWidth: 0.5))
        .padding(.horizontal, 5).padding(.vertical, 3)
    }

    private func status(for order: [String: Any]) -> String {
        guard let tasks = Net.objectRows(order["tasks"]) else { return "" }
        guard let task = tasks.first else { return "已完成" }
        let name = Net.str(task, "name")
        return name.isEmpty ? "处理中" : name
    }
}
