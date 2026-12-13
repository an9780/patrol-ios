import SwiftUI
import UIKit
import QuickLook

// MARK: - 调度单（上方下发 → 拍照 → 上传 → 完成）
//
// 接口链路（实测）：
//   getlist.do             拉本单位的调度单（服务端不认 targetuser 过滤，需客户端筛）
//   showView.do            拉详情：contents + businessUnitRecords（含 files 附件）
//   base/updateFile.do     multipart 上传照片
//                            masterId  = 当前待办步骤的 taskid
//                            tbName    = tb_common_file
//                            nameSpace = taskmaterial
//                            filelist  = 图片
//   processAdjustment/doAuditDetail.do   JSON 提交
//                            taskid / taskdefinitionkey / processid /
//                            businessid / passstatus=true / auditopinion

struct DispatchOrder: Identifiable {
    let id: String
    let businessId: String
    let taskId: String
    let contents: String
    let statusText: String
    let company: String
    let insdt: String
    let previewOrder: [String: Any]
    let rawRow: [String: Any]

    init?(_ row: [String: Any]) {
        let task = Net.dict(row["task"])
        let business = Net.dict(row["businessEntity"])
        let company = Net.dict(business["targetCompany"])
        previewOrder = business
        rawRow = row
        let businessId = Net.str(row, "businessId")
        let entityId = Net.str(business, "id")
        self.businessId = businessId.isEmpty ? entityId : businessId
        guard !self.businessId.isEmpty else { return nil }
        taskId = Net.str(task, "id")
        id = taskId.isEmpty ? self.businessId : taskId
        contents = Net.str(business, "contents")
        let taskName = Net.str(task, "name")
        statusText = taskName.isEmpty ? Net.str(row, "name") : taskName
        let companyName = Net.str(company, "name")
        self.company = companyName.isEmpty ? Net.str(company, "sname") : companyName
        let entityTime = Net.str(business, "insdt")
        insdt = entityTime.isEmpty ? Net.str(task, "createTime") : entityTime
    }

    func issuerInfo(userDirectory: [String: String]) -> WorkOrderIssuerInfo {
        let task = Net.dict(rawRow["task"])
        let resolved = WorkOrderIssuerInfo.resolve(
            dicts: [previewOrder, rawRow, task],
            userDirectory: userDirectory
        )
        let fallbackTime = WorkOrderIssuerInfo.cleanTimestamp(insdt)
        return WorkOrderIssuerInfo(
            person: resolved.person,
            time: resolved.time.isEmpty ? fallbackTime : resolved.time
        )
    }
}

struct FlowFileItem: Identifiable {
    let id: String
    let filename: String
    let filepath: String
}

struct FlowStep: Identifiable {
    let id: String
    let taskName: String
    let record: String
    let userName: String
    let time: String
    let processid: String
    let taskid: String
    let taskdefinitionkey: String
    let type: String
    var files: [FlowFileItem] = []

    var isActionable: Bool {
        !taskid.isEmpty && taskid != "null" && taskid != "<null>"
    }
}

@MainActor
final class DispatchStore: ObservableObject {
    @Published var orders: [DispatchOrder] = []
    @Published var loading = false
    @Published private(set) var loadingMore = false
    @Published var listError: String?
    @Published private(set) var hasMore = false
    @Published private(set) var updatedAt: Date?
    private var listPage = 0
    private let pageSize = 20

    func resetForUnitChange() {
        orders = []
        listPage = 0
        hasMore = false
        updatedAt = nil
        listError = nil
    }

    @Published var contents = ""
    @Published var status = ""
    @Published var loadedEntity: [String: Any] = [:]
    @Published var detailRows: [(String, String)] = []
    @Published var steps: [FlowStep] = []
    @Published var detailError: String?

    // MARK: 列表
    /// 照 j5/a.smali：调度单页签走 processAdjustment/getTaskList.do
    /// 参数 page / rows / sort / order / taskIds
    func loadList(nextPage: Bool = false) async {
        guard !loading, !nextPage || hasMore else { return }
        let page = nextPage ? listPage + 1 : 1
        loading = true
        if nextPage { loadingMore = true }
        listError = nil
        defer {
            loading = false
            loadingMore = false
        }
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_DataCenter/work/processAdjustment/getTaskList.do",
                ["page": String(page), "rows": String(pageSize), "sort": "insdt",
                 "order": "desc", "taskIds": ""])
            try Task.checkCancellation()
            let root = Net.dict(raw)
            let result = Net.dict(root["result"])
            guard let records = Net.objectRows(result["rows"]) ?? Net.objectRows(root["rows"]) else {
                throw APIError.message(Net.message(raw, fallback: "调度单加载失败"))
            }
            let pageOrders = records.compactMap(DispatchOrder.init)
            guard records.isEmpty || !pageOrders.isEmpty else {
                throw APIError.message("后台返回的调度单数据无法读取")
            }
            UserDirectoryCache.shared.learn(from: records.flatMap { [$0, Net.dict($0["businessEntity"]), Net.dict($0["task"])] })
            var identifiers = Set(nextPage ? orders.map(\.id) : [])
            let newOrders = pageOrders.filter { identifiers.insert($0.id).inserted }
            orders = nextPage ? orders + newOrders : newOrders
            listPage = page
            let total = Net.str(result, "total").isEmpty ? Net.str(root, "total") : Net.str(result, "total")
            hasMore = !newOrders.isEmpty && (Int(total).map { page * pageSize < $0 } ?? (records.count == pageSize))
            if !nextPage { updatedAt = Date() }
        } catch {
            if !Task.isCancelled { listError = error.localizedDescription }
        }
    }

    nonisolated static func fields(
        for order: [String: Any],
        steps: [FlowStep] = [],
        userDirectory: [String: String] = [:]
    ) -> [(String, String)] {
        let company = Net.dict(order["targetCompany"])
        let companyName = Net.str(company, "name")
        let dates = [Net.str(order, "stdt"), Net.str(order, "eddt")]
            .map { String($0.prefix(10)) }.filter { !$0.isEmpty }
        let range = dates.first == dates.last ? dates.first ?? "" : dates.joined(separator: " 至 ")
        let level = Net.str(order, "adjustmentLevel")
        let issuer = WorkOrderIssuerInfo.resolve(
            dicts: [order],
            flowEntries: steps.map { ($0.taskName, $0.userName, $0.time) },
            userDirectory: userDirectory
        )
        return [
            ("调度厂区", companyName.isEmpty ? Net.str(company, "sname") : companyName),
            ("下发人", issuer.person),
            ("下发时间", issuer.time),
            ("调度类型", Net.str(order, "typeName")),
            ("调度等级", ["1": "一级", "2": "二级", "3": "三级"][level] ?? level),
            ("调度日期", range)
        ]
    }

    // MARK: 详情
    func loadDetail(_ id: String) async {
        guard !loading else { return }
        loading = true
        detailError = nil
        defer { loading = false }
        do {
            let raw = try await Net.shared.getQuery(
                "SIPAIIS_DataCenter/work/processAdjustment/showView.do", ["id": id])
            try Task.checkCancellation()
            let res = Net.dict(Net.dict(raw)["result"])
            let be = Net.dict(res["businessEntity"])
            guard !be.isEmpty else { throw APIError.message(Net.message(raw)) }
            loadedEntity = be
            contents = Net.str(be, "contents")
            status = Net.str(be, "status")

            let recordRows = Net.array(res["businessUnitRecords"])
            UserDirectoryCache.shared.learn(from: [be] + recordRows)
            var out: [FlowStep] = []
            for r in recordRows {
                let u = Net.dict(r["user"])
                var s = FlowStep(
                    id: Net.str(r, "id"),
                    taskName: Net.str(r, "taskName"),
                    record: Net.str(r, "record"),
                    userName: Net.str(u, "caption"),
                    time: Net.str(r, "insdt"),
                    processid: Net.str(r, "processid"),
                    taskid: Net.str(r, "taskid"),
                    taskdefinitionkey: Net.str(r, "taskdefinitionkey"),
                    type: Net.str(r, "type"))
                s.files = Net.array(r, key: "files").map {
                    FlowFileItem(id: Net.str($0, "id"),
                                 filename: Net.str($0, "filename"),
                                 filepath: Net.str($0, "filepath"))
                }
                out.append(s)
            }
            steps = out
            detailRows = Self.fields(for: be, steps: out, userDirectory: UserDirectoryCache.shared.namesByID)
        } catch {
            if !Task.isCancelled { detailError = error.localizedDescription }
        }
    }

    // MARK: 删除调度单（与网页端 omp.gdgyep.com 完全同一接口，手机端删除后网站实时同步删除）
    /// POST SIPAIIS_DataCenter/work/processAdjustment/delete.do  form: id=<businessId>
    static func deleteOrder(id: String) async throws {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw APIError.message("缺少调度单编号，无法删除")
        }
        let raw = try await Net.shared.post(
            "SIPAIIS_DataCenter/work/processAdjustment/delete.do",
            ["id": trimmed]
        )
        guard Net.isOK(raw) else {
            throw APIError.message(Net.message(raw, fallback: "删除调度单失败"))
        }
    }

    func removeOrder(businessId: String) {
        orders.removeAll { $0.businessId == businessId }
    }

}

struct DispatchScreen: View {
    @EnvironmentObject var app: AppState
    @StateObject private var store = DispatchStore()
    @ObservedObject private var userDirectory = UserDirectoryCache.shared
    @State private var lastLoadedUnit = ""
    @State private var pendingDeleteOrder: DispatchOrder?
    @State private var deletingOrderID: String?
    @State private var deleteErrorMessage: String?
    let keyword: String
    var refreshTrigger: Int = 0

    private var visibleOrders: [DispatchOrder] {
        let query = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        return store.orders.filter { order in
            let issuer = order.issuerInfo(userDirectory: userDirectory.namesByID).person
            return query.isEmpty || [order.statusText, order.contents, order.company, issuer].contains {
                $0.localizedCaseInsensitiveContains(query)
            }
        }
    }

    var body: some View {
        let showInitialLoading = store.loading && store.updatedAt == nil && store.orders.isEmpty
        return PullRefreshScrollView(updatedAt: store.updatedAt,
                                     centerShortContent: !showInitialLoading && visibleOrders.isEmpty,
                                     refresh: { await store.loadList() }) {
            if showInitialLoading {
                WorkOrderSkeletonList(topPadding: 10)
            } else if let error = store.listError, store.orders.isEmpty {
                VStack(spacing: 0) {
                    EmptyHint(text: error)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                    retryButton
                }
                .frame(maxWidth: .infinity, minHeight: 360)
            } else {
                LazyVStack(spacing: 10) {
                    if visibleOrders.isEmpty {
                        EmptyHint(text: store.orders.isEmpty ? "暂无工单" : "暂无匹配工单")
                    }
                    ForEach(visibleOrders) { order in
                        Button {
                            app.pushRootView {
                                if order.taskId.isEmpty {
                                    DispatchDetailScreen(orderId: order.businessId, previewContents: order.contents,
                                                         previewOrder: order.previewOrder,
                                                         previewStatus: order.statusText,
                                                         onDeleted: {
                                        store.removeOrder(businessId: order.businessId)
                                    })
                                } else {
                                    ScheduleAuditScreen(taskId: order.taskId, businessId: order.businessId,
                                                        previewContents: order.contents, previewOrder: order.previewOrder,
                                                        onSubmitted: {
                                        Task { await store.loadList() }
                                    })
                                }
                            }
                        } label: {
                            card(order)
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                        .contextMenu {
                            Button(role: .destructive) {
                                Haptics.selection()
                                pendingDeleteOrder = order
                            } label: {
                                Label("删除调度单", systemImage: "trash")
                            }
                        }
                        .onAppear {
                            if store.hasMore && !store.loading && order.id == visibleOrders.last?.id {
                                Task { await store.loadList(nextPage: true) }
                            }
                        }
                    }
                    if store.loadingMore {
                        ProgressView().padding()
                    } else if let error = store.listError {
                        Text(error).font(.footnote).foregroundColor(C.sub)
                        retryButton
                    } else if store.hasMore {
                        Button("加载更多") { Task { await store.loadList(nextPage: true) } }
                            .frame(minHeight: 44)
                            .disabled(store.loading)
                    }
                }
                .padding(12)
            }
        }
        .background(C.bg)
        .task(id: app.unit) {
            Task { await userDirectory.ensureLoaded() }
            if store.updatedAt != nil && store.listError == nil && lastLoadedUnit == app.unit { return }
            if !lastLoadedUnit.isEmpty && lastLoadedUnit != app.unit {
                store.resetForUnitChange()
            }
            lastLoadedUnit = app.unit
            await store.loadList()
        }
        .onChange(of: app.foregroundRefresh) { _ in
            Task { await store.loadList() }
        }
        .onChange(of: refreshTrigger) { _ in
            Task { await store.loadList() }
        }
        .alert("确认删除调度单", isPresented: Binding(
            get: { pendingDeleteOrder != nil },
            set: { if !$0 { pendingDeleteOrder = nil } }
        )) {
            Button("取消", role: .cancel) { pendingDeleteOrder = nil }
            Button("删除", role: .destructive) {
                if let target = pendingDeleteOrder {
                    pendingDeleteOrder = nil
                    Task { await performDelete(target) }
                }
            }
        } message: {
            let preview = pendingDeleteOrder?.contents.prefix(36) ?? ""
            Text("确定要删除「\(preview)」这条调度单吗？删除后网页端与手机端将同步删除，不可恢复。")
        }
        .alert("删除失败", isPresented: Binding(
            get: { deleteErrorMessage != nil },
            set: { if !$0 { deleteErrorMessage = nil } }
        )) {
            Button("知道了", role: .cancel) { deleteErrorMessage = nil }
        } message: {
            Text(deleteErrorMessage ?? "")
        }
    }

    private func performDelete(_ order: DispatchOrder) async {
        guard deletingOrderID == nil else { return }
        deletingOrderID = order.businessId
        defer { deletingOrderID = nil }
        do {
            try await DispatchStore.deleteOrder(id: order.businessId)
            Haptics.success()
            withAnimation(.easeOut(duration: 0.2)) {
                store.removeOrder(businessId: order.businessId)
            }
            app.show("调度单已同步删除")
        } catch {
            deleteErrorMessage = error.localizedDescription
        }
    }

    private var retryButton: some View {
        Button("重新加载") { Task { await store.loadList() } }
            .font(.system(size: 15, weight: .semibold))
            .foregroundColor(C.bar)
            .frame(minHeight: 44)
            .disabled(store.loading)
    }

    private func card(_ order: DispatchOrder) -> some View {
        let issuer = order.issuerInfo(userDirectory: userDirectory.namesByID)
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Image("moudle_flow").resizable().scaledToFit().frame(width: 17, height: 17)
                Text(order.statusText)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if !order.company.isEmpty {
                    Text(order.company)
                        .font(.caption.weight(.medium))
                        .foregroundColor(C.bar)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2.5)
                        .background(C.bar.opacity(0.10), in: Capsule())
                }
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            Text(order.contents)
                .font(.subheadline)
                .foregroundStyle(.primary)
                .lineLimit(3)
                .multilineTextAlignment(.leading)
            Divider()
            WorkOrderIssuerLine(label: "下发", info: issuer)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .elevatedCard(cornerRadius: 12)
    }
}

struct DispatchDetailScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var userDirectory = UserDirectoryCache.shared
    let orderId: String
    var previewContents = ""
    var previewOrder: [String: Any] = [:]
    var previewStatus = ""
    var onDeleted: (() -> Void)? = nil
    @StateObject private var store = DispatchStore()
    @State private var downloadingPath: String?
    @State private var downloadedCache: [String: URL] = [:]
    @State private var attachmentFailure: AttachmentFailure?
    @State private var attachmentPreview: URL?
    @State private var confirmDelete = false
    @State private var deleting = false
    @State private var deleteError: String?

    private struct AttachmentFailure: Identifiable {
        let id = UUID()
        let file: FlowFileItem
        let message: String
        var canRetry = true
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(
                title: "调度单详情",
                trailing: orderId.isEmpty ? nil : AnyView(
                    Button {
                        Haptics.selection()
                        confirmDelete = true
                    } label: {
                        HeaderGlassPill {
                            HStack(spacing: 4) {
                                if deleting {
                                    ProgressView().tint(.white).scaleEffect(0.75)
                                } else {
                                    Image(systemName: "trash")
                                        .font(.caption.weight(.semibold))
                                }
                                Text(deleting ? "删除中" : "删除")
                                    .font(.caption.weight(.semibold))
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                        }
                        .frame(minHeight: 44)
                    }
                    .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
                    .disabled(deleting)
                    .accessibilityLabel("删除调度单")
                ),
                back: { if !deleting { dismiss() } }
            )
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    orderCard
                    if store.loading && store.steps.isEmpty {
                        ProgressView("正在读取流程记录")
                            .frame(maxWidth: .infinity)
                            .padding()
                    } else if let error = store.detailError, store.steps.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(error).font(.footnote).foregroundColor(C.dangerRed)
                            Button("重新加载") { Task { await store.loadDetail(orderId) } }
                                .buttonStyle(.bordered)
                        }
                        .padding(14)
                    } else {
                        if let error = store.detailError {
                            Text(error).font(.footnote).foregroundColor(C.dangerRed)
                        }
                        timeline
                    }
                }
                .padding(14)
            }
            .softScrollEdges(.vertical)
            .refreshable { await store.loadDetail(orderId) }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .task(id: orderId) {
            Task { await userDirectory.ensureLoaded() }
            if store.steps.isEmpty && store.detailRows.isEmpty {
                await store.loadDetail(orderId)
            }
        }
        .quickLookPreview($attachmentPreview)
        .alert(item: $attachmentFailure) { failure in
            if failure.canRetry {
                return Alert(title: Text("附件无法打开"), message: Text(failure.message),
                             primaryButton: .default(Text("重试")) {
                                 Task { await openAttachment(failure.file) }
                             }, secondaryButton: .cancel())
            }
            return Alert(title: Text("附件无法打开"), message: Text(failure.message),
                         dismissButton: .default(Text("关闭")))
        }
        .alert("确认删除调度单", isPresented: $confirmDelete) {
            Button("取消", role: .cancel) {}
            Button("确认删除", role: .destructive) {
                Task { await deleteCurrentOrder() }
            }
        } message: {
            let text = store.contents.isEmpty ? previewContents : store.contents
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
    }

    private func deleteCurrentOrder() async {
        guard !deleting, !orderId.isEmpty else { return }
        deleting = true
        defer { deleting = false }
        do {
            try await DispatchStore.deleteOrder(id: orderId)
            Haptics.success()
            app.show("调度单已同步删除")
            onDeleted?()
            dismiss()
        } catch {
            deleteError = error.localizedDescription
        }
    }

    private var orderCard: some View {
        let mergedEntity = previewOrder.merging(store.loadedEntity) { preview, loaded in
            if loaded is NSNull || (loaded as? String)?.isEmpty == true { return preview }
            return loaded
        }
        let fields = DispatchStore.fields(
            for: mergedEntity,
            steps: store.steps,
            userDirectory: userDirectory.namesByID
        )
        let details = store.contents.isEmpty ? previewContents : store.contents
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("调度信息", systemImage: "doc.text")
                    .font(.headline).foregroundColor(C.text)
                Spacer()
                if !previewStatus.isEmpty {
                    StatusPill(text: previewStatus, color: previewStatus == "已完成" ? C.okGreen : C.bar)
                }
            }

            VStack(spacing: 0) {
                ForEach(fields.indices, id: \.self) { index in
                    let (label, value) = fields[index]
                    if !value.isEmpty {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(label)
                                .foregroundColor(C.sub)
                                .frame(width: 74, alignment: .leading)
                            Text(value)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .font(.subheadline)
                        .padding(.vertical, 9)
                        Divider()
                    }
                }
            }

            if !details.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("调度内容").font(.footnote).foregroundColor(C.sub)
                    Text(details).font(.body).textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 8).fill(C.doingBg))
            }
        }
        .padding(14)
        .elevatedCard(cornerRadius: 16)
    }

    private var timeline: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("流程记录", systemImage: "clock.arrow.circlepath")
                .font(.headline).foregroundColor(C.text)

            if store.steps.isEmpty {
                Text("暂无流程记录").font(.subheadline).foregroundColor(C.sub)
            }
            ForEach(Array(store.steps.enumerated()), id: \.offset) { index, step in
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: index == store.steps.count - 1 ? "circle.inset.filled" : "circle.fill")
                        .font(.system(size: 10)).foregroundColor(C.blue)
                        .padding(.top, 5).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(step.taskName.isEmpty ? "流程节点" : step.taskName)
                            .font(.subheadline.weight(.semibold))
                        if !step.record.isEmpty {
                            Text(step.record).font(.subheadline).foregroundColor(C.sub)
                        }
                        let time = WorkOrderIssuerInfo.cleanTimestamp(step.time)
                        let metadata = [step.userName, time].filter { !$0.isEmpty }.joined(separator: "  ")
                        if !metadata.isEmpty {
                            Text(metadata).font(.caption).foregroundColor(C.sub)
                        }
                        ForEach(Array(step.files.enumerated()), id: \.offset) { fileIndex, file in
                            attachmentRow(file, number: fileIndex + 1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if index < store.steps.count - 1 { Divider().padding(.leading, 20) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .elevatedCard(cornerRadius: 16)
    }

    private func attachmentRow(_ file: FlowFileItem, number: Int) -> some View {
        let hasPath = !file.filepath.isEmpty
        let downloading = downloadingPath == file.filepath
        let title = file.filename.isEmpty ? "附件 \(number)" : file.filename
        return Button {
            guard hasPath, downloadingPath == nil else { return }
            Task { await openAttachment(file) }
        } label: {
            HStack(spacing: 8) {
                Label(title, systemImage: "paperclip")
                Spacer(minLength: 8)
                if downloading {
                    ProgressView().accessibilityLabel("正在下载")
                } else if hasPath {
                    Image(systemName: "chevron.right").accessibilityHidden(true)
                } else {
                    Text("缺少文件地址")
                }
            }
            .font(.footnote)
            .foregroundColor(hasPath ? C.bar : C.sub)
            .padding(.horizontal, 10)
            .frame(minHeight: 44)
            .background(RoundedRectangle(cornerRadius: 6).fill(C.bg))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!hasPath)
    }

    private func openAttachment(_ file: FlowFileItem) async {
        if let cached = downloadedCache[file.filepath], FileManager.default.fileExists(atPath: cached.path) {
            attachmentPreview = cached
            return
        }
        guard downloadingPath == nil else { return }
        downloadingPath = file.filepath
        defer { if downloadingPath == file.filepath { downloadingPath = nil } }
        do {
            let url = try await Net.shared.downloadTaskAttachment(path: file.filepath, displayName: file.filename)
            if Task.isCancelled {
                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                return
            }
            guard QLPreviewController.canPreview(url as NSURL) else {
                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                attachmentFailure = AttachmentFailure(file: file, message: "iPhone 无法预览此文件格式", canRetry: false)
                return
            }
            downloadedCache[file.filepath] = url
            attachmentPreview = url
        } catch {
            if !Task.isCancelled {
                attachmentFailure = AttachmentFailure(file: file, message: error.localizedDescription)
            }
        }
    }
}

// MARK: - 相机 / 相册

struct CameraPicker: UIViewControllerRepresentable {
    @Binding var images: [UIImage]
    var useCamera: Bool
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let p = UIImagePickerController()
        if useCamera && UIImagePickerController.isSourceTypeAvailable(.camera) {
            p.sourceType = .camera
        } else {
            p.sourceType = .photoLibrary
        }
        p.delegate = context.coordinator
        return p
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPicker
        private var didFinish = false
        init(_ parent: CameraPicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            guard !didFinish else { return }
            didFinish = true
            let parent = self.parent
            let img = info[.originalImage] as? UIImage
            // 立即关闭拍摄/相册面板，杜绝连点「使用照片」造成重复追加
            parent.dismiss()
            guard let img else { return }
            Task { @MainActor in
                let resized = await Task.detached(priority: .userInitiated) {
                    img.normalizedUpForEditing(maxSide: 1600)
                }.value
                parent.images.append(resized)
            }
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            guard !didFinish else { return }
            didFinish = true
            parent.dismiss()
        }
    }
}

extension UIImage {
    nonisolated static func uploadJPEGs(_ images: [UIImage], quality: CGFloat) async throws -> [Data] {
        let encoding = Task.detached(priority: .userInitiated) {
            try images.enumerated().map { index, image in
                try Task.checkCancellation()
                guard let data = image.resized(maxSide: 1600).jpegData(compressionQuality: quality) else {
                    throw APIError.message("第 \(index + 1) 张照片无法读取")
                }
                return data
            }
        }
        return try await withTaskCancellationHandler {
            try await encoding.value
        } onCancel: {
            encoding.cancel()
        }
    }

    func resized(maxSide: CGFloat) -> UIImage {
        let w = size.width, h = size.height
        let m = max(w, h)
        guard m > maxSide else { return self }
        let scale = maxSide / m
        let newSize = CGSize(width: w * scale, height: h * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: newSize, format: format).image { _ in
            draw(in: CGRect(origin: .zero, size: newSize))
        }
    }
}
