import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct FaultDetailScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    let report: GenericRow
    let onChanged: () -> Void

    private enum ActiveSheet: String, Identifiable {
        case solver, fault
        var id: String { rawValue }
    }

    @State private var handling = 0
    @State private var due = Date()
    @State private var cost = ""
    @State private var chosenSolver: FormOption?
    @State private var fault: FormOption?
    @State private var activeSheet: ActiveSheet?
    @State private var busy = false
    @State private var message: String?

    private let methods = ["内部处理", "外包处理", "联合处理"]
    private var solver: FormOption? { chosenSolver ?? app.currentUserOption }
    private var mayDeleteAttachments: Bool {
        let userID = Net.shared.userid
        let authorID = Net.str(report.raw, "insuser")
        let owner = authorID.isEmpty ? Net.str(report.raw, "submitUser") : authorID
        let status = Net.str(report.raw, "status")
        return !busy && !userID.isEmpty && owner == userID && (status.isEmpty || status == "2")
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "异常详情", back: { if !busy { dismiss() } })
            Form {
                Section("上报信息") {
                    workOrderValue("所属厂区", Net.str(report.raw, "companyName"))
                    workOrderValue("工艺段", Net.str(report.raw, "processSectionName"))
                    workOrderValue("上报人", Net.str(report.raw, "insuserName"))
                    workOrderValue("上报时间", Net.str(report.raw, "insdt"))
                    workOrderValue("故障设备", Net.str(report.raw, "equipmentName"))
                    Text(report.title).textSelection(.enabled)
                    let remark = Net.str(report.raw, "remark")
                    if !remark.isEmpty { workOrderValue("备注", remark) }
                }
                WorkOrderAttachments(masterID: report.id, abnormal: true, mayDelete: mayDeleteAttachments)
                Section("生成缺陷") {
                    Button { activeSheet = .fault } label: {
                        workOrderValue("故障库", fault?.name ?? "选填")
                    }
                    if fault != nil {
                        Button("清除故障条目", role: .destructive) { fault = nil }
                    }
                    Picker("处理方式", selection: $handling) {
                        ForEach(methods.indices, id: \.self) { Text(methods[$0]).tag($0) }
                    }
                    LabeledContentRow("计划完成日期") {
                        BusinessDateButton(title: "计划完成日期", date: due) { due = $0 }
                    }
                    TextField("计划费用", text: $cost).keyboardType(.decimalPad)
                    Button(solver?.name ?? "选择接收人") { activeSheet = .solver }
                    Button("选本人") { chosenSolver = nil }
                        .disabled(app.currentUserOption == nil)
                }
                .disabled(busy)
                if let message { Text(message).font(.footnote).foregroundStyle(.red) }
            }
            .hideScrollBackground()
        .background(C.bg)
        .softScrollEdges(.bottom)
            .dismissKeyboardOnDrag()
            .safeAreaInset(edge: .bottom, spacing: 0) {
                workOrderSubmit("生成缺陷", busy: busy) { Task { await createDefect() } }
                    .disabled(solver == nil || busy)
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .navigationBarHidden(true)
        .keyboardDoneToolbar()
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .solver:
                UserPickerScreen(multiple: false, preselected: solver.map { [$0] } ?? []) { chosenSolver = $0.first }
            case .fault:
                FaultLibraryPicker(selectedID: fault?.id) { fault = $0 }
            }
        }
    }

    private func createDefect() async {
        guard !busy, let solver, !solver.id.isEmpty else { return }
        let amount = cost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard amount.isEmpty || (Decimal(string: amount, locale: Locale(identifier: "zh_CN")) ?? -1) >= 0 else {
            message = "请输入有效的计划费用"
            return
        }
        busy = true
        message = nil
        defer { busy = false }
        let company = Net.shared.bizid.isEmpty ? app.unit : Net.shared.bizid
        do {
            let raw = try await Net.shared.post(
                "SIPAIIS_DataCenter/maintenance/abnormity/doCreateDefectByAbnormal.do",
                ["maintenanceWay": String(handling), "plannedenddt": Self.dateFormat.string(from: due),
                 "solver": solver.id, "solverName": solver.name, "planMoney": amount.isEmpty ? "0" : amount,
                 "equipmentIds": Net.str(report.raw, "equipmentIds"), "equipmentNames": "", "problemcontent": "",
                 "companyid": company, "ids": report.id, "faultLibraryId": fault?.id ?? ""])
            guard Net.isOK(raw) || [1, 2].contains(raw as? Int ?? 0) || ["1", "2"].contains(raw as? String ?? "") else {
                throw APIError.message(Net.message(raw, fallback: "生成缺陷失败"))
            }
            Haptics.success()
            app.show("缺陷已生成")
            onChanged()
            dismiss()
        } catch {
            message = error.localizedDescription
        }
    }

    private static let dateFormat: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "Asia/Shanghai")
        format.dateFormat = "yyyy-MM-dd"
        return format
    }()
}

enum WorkOrderNode: String {
    case handle, audit
    case commonHandle = "common_handle"
    case commonAudit = "common_audit"
    case workEvaluate = "work_evaluate"

    var isAudit: Bool { self == .audit || self == .commonAudit }
    var supportsHandoff: Bool { self == .commonHandle || self == .commonAudit }
    var supportsClaim: Bool { self != .commonAudit && self != .workEvaluate }

    static func fromStatus(_ raw: String) -> Self? {
        let status = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return status.contains(Self.workEvaluate.rawValue) ? .workEvaluate : Self(rawValue: status)
    }

    static func detailParameters(taskID: String, order: [String: Any], node: Self?) -> [String: String] {
        let task = Net.dict(order["task"])
        let processIDs = [Net.str(order, "processInstanceId"),
                          Net.str(Net.dict(order["processInstance"]), "id"),
                          Net.str(task, "processInstanceId")]
        let processID = processIDs.first { !$0.isEmpty } ?? ""
        var params = ["taskId": taskID, "processInstanceId": processID]
        if let node, node.isAudit { params["unitId"] = node.rawValue }
        return params
    }

    static func assignee(taskID: String, listed: [String: Any], detail: [String: Any]) -> String {
        let authoritative = Net.str(detail, "id") == taskID && detail["assignee"] != nil ? detail : listed
        let value = Net.str(authoritative, "assignee").trimmingCharacters(in: .whitespacesAndNewlines)
        return ["null", "<null>"].contains(value.lowercased()) ? "" : value
    }

    static func isAssigned(to currentUser: String, assignee: String, claimedBy: String) -> Bool {
        !currentUser.isEmpty && (assignee.isEmpty ? claimedBy == currentUser : assignee == currentUser)
    }

    static func submitSucceeded(_ response: Any) -> Bool {
        let body = Net.dict(response)
        if body["res"] != nil { return ["1", "2"].contains(Net.str(body, "res")) }
        return Net.isOK(response)
    }
}

struct FaultAuditScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    let order: GenericRow
    let title: String
    let onChanged: () -> Void

    @State private var detail: [String: Any] = [:]
    @State private var loading = true
    @State private var busy = false
    @State private var claimedBy = ""
    @State private var loadError: String?
    @State private var actionError: String?
    @State private var transfer: FormOption?
    @State private var routeOptions: [[String: Any]] = []
    @State private var selectedRoute = ""
    @State private var routeError: String?
    @State private var readingRoutes = false
    @State private var routeRequestID = UUID()
    @State private var routeDecision: Bool?
    @State private var passed = true
    @State private var outcome = ""
    @State private var materials = ""
    @State private var serviceDate = Date()
    @State private var opinion = ""
    @State private var evaluationOpinion = ""
    @State private var staffRating = 0
    @State private var resultRating = 0
    @State private var evaluationSaved = false
    @State private var actualCost = ""
    @State private var fieldValues: [Int: String] = [:]
    @State private var selectedHandler: FormOption?
    @State private var activeSheet: ActiveSheet?
    @State private var importingAttachments = false
    @State private var attachments: [PendingAttachment] = []
    @State private var photos: [PendingPhoto] = []
    @State private var photoPreview: PendingPhoto?
    @State private var uploadedCount = 0
    @State private var choosingParts = false
    @State private var flow: [WorkOrderFlowEntry] = []
    @State private var flowError: String?

    private struct PendingAttachment: Identifiable {
        let id = UUID()
        let url: URL
    }

    private struct PendingPhoto: Identifiable {
        let id = UUID()
        let image: UIImage
    }

    private enum ActiveSheet: String, Identifiable {
        case transfer, handler, camera, library
        var id: Self { self }
    }

    private var selectedImages: Binding<[UIImage]> {
        Binding(get: { photos.map(\.image) }, set: { images in
            photos.append(contentsOf: images.dropFirst(photos.count).map { PendingPhoto(image: $0) })
        })
    }

    private var task: [String: Any] { Net.dict(order.raw["task"]) }
    private var node: WorkOrderNode? {
        WorkOrderNode.fromStatus(Net.str(task, "status"))
    }
    private var audit: Bool { node?.isAudit == true }
    private var supportsHandoff: Bool { node?.supportsHandoff == true }
    private var supportsWorkflow: Bool { node != nil }
    private var assignment: String {
        WorkOrderNode.assignee(taskID: order.id, listed: task, detail: Net.dict(detail["task"]))
    }
    private var isUnassigned: Bool { assignment.isEmpty }
    private var isMine: Bool { WorkOrderNode.isAssigned(to: Net.shared.userid, assignee: assignment, claimedBy: claimedBy) }
    private var canClaim: Bool { node?.supportsClaim == true && isUnassigned && !isMine && !Net.shared.userid.isEmpty }
    private var showsForm: Bool { !loading && loadError == nil && supportsWorkflow && !workflow.isEmpty }
    private var mayEdit: Bool { isMine || canClaim }
    private var routeRequest: Bool? { showsForm && mayEdit ? passed : nil }
    private var workflow: [String: Any] { Net.dict(detail[audit ? "businessUnitAudit" : "businessUnitHandle"]) }
    private var recordID: String { Net.str(Net.dict(detail["maintenanceDetail"]), "id") }
    private var workflowFields: [[String: Any]] { Net.array(workflow, key: "details") }
    private var handler: FormOption? { selectedHandler ?? app.currentUserOption }
    private var availableRoutes: [[String: Any]] {
        routeOptions.filter { route in
            guard audit, route["passFlag"] != nil else { return true }
            let flag = Net.str(route, "passFlag").lowercased()
            return ["1", "true"].contains(flag) == passed
        }
    }
    private var destination: [String: Any]? {
        guard !audit || routeDecision == passed else { return nil }
        return availableRoutes.first { Net.str($0, "routeNum") == selectedRoute }
    }
    private var requiresHandler: Bool { destination.map { !routeName($0).hasPrefix("结束") } ?? false }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: title, back: { if !busy { dismiss() } })
            Form {
                summary
                if loading { ProgressView("正在读取工单…") }
                if let loadError {
                    Section {
                        Text(loadError).foregroundStyle(.secondary)
                        Button("重试") { Task { await load() } }
                    }
                }
                WorkOrderAttachments(masterID: order.id, abnormal: false)
                if showsForm {
                    workflowForm.disabled(busy || !mayEdit)
                    if isMine && node == .commonHandle {
                        Button { choosingParts = true } label: { Label("设备备件", systemImage: "wrench.and.screwdriver") }
                            .disabled(busy)
                    }
                    if isMine && node == .commonHandle && !recordID.isEmpty {
                        NavigationLink {
                            WorkOrderRepairItemsScreen(recordID: recordID)
                        } label: {
                            Label("故障部件登记", systemImage: "checklist")
                        }
                        .disabled(busy)
                    }
                }
                workOrderActions
                handledHistory
                if !flow.isEmpty { WorkOrderFlowSection(flow: flow) }
                if let flowError {
                    Section("流程记录") {
                        Text(flowError).foregroundStyle(.secondary)
                        Button("重试") { Task { await loadFlow() } }
                    }
                }
            }
            .hideScrollBackground()
        .background(C.bg)
        .softScrollEdges(.bottom)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if showsForm { workflowSubmitBar }
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .navigationBarHidden(true)
        .keyboardDoneToolbar()
        .dismissKeyboardOnDrag()
        .task(id: order.id) { await load() }
        .task(id: routeRequest) { if routeRequest != nil { await readRoutes() } }
        .task(id: recordID) {
            if node == .audit, flow.isEmpty { await loadFlow() }
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .transfer:
                UserPickerScreen(multiple: false) { transfer = $0.first }
            case .handler:
                UserPickerScreen(multiple: false, preselected: handler.map { [$0] } ?? []) {
                    selectedHandler = $0.first
                }
            case .camera:
                CameraPicker(images: selectedImages, useCamera: true)
            case .library:
                CameraPicker(images: selectedImages, useCamera: false)
            }
        }
        .fullScreenCover(item: $photoPreview) { photo in
            ZoomableImageViewer(image: photo.image) { photoPreview = nil }
        }
        .push(isPresented: $choosingParts) {
            WorkOrderPartsScreen()
        }
        .fileImporter(isPresented: $importingAttachments, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let files):
                for file in files where !attachments.contains(where: { $0.url == file }) {
                    attachments.append(PendingAttachment(url: file))
                }
            case .failure(let error): actionError = error.localizedDescription
            }
        }
        .alert(item: $transfer) { person in
            Alert(title: Text("转派工单"), message: Text("将工单转派给\(person.name)"),
                  primaryButton: .default(Text("确认转派")) { Task { await act(receiver: person) } },
                  secondaryButton: .cancel())
        }
    }

    private var workflowSubmitBar: some View {
        VStack(spacing: 4) {
            if let hint = workflowSubmitHint {
                Text(hint)
                    .font(.footnote).foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
            }
            workOrderSubmit(canClaim ? "领取工单" : submitTitle, busy: busy) {
                Task {
                    if canClaim { await act(receiver: nil) }
                    else { await submitWorkflow() }
                }
            }
            .disabled(busy || (!canClaim && (!isMine || readingRoutes || destination == nil || (requiresHandler && handler == nil))))
            .accessibilityIdentifier("work-order-submit")
        }
    }

    private var submitTitle: String {
        if node == .workEvaluate { return evaluationSaved ? "继续提交流程" : "提交评价" }
        return audit ? "提交审核" : "提交处理结果"
    }

    private var workflowSubmitHint: String? {
        if busy { return nil }
        if canClaim { return "可先填写。领取成功后即可提交。" }
        if !isMine {
            return isUnassigned ? "后台尚未确认此工单由当前账号审核。" : "该工单由其他人员办理。"
        }
        if readingRoutes { return "正在读取下一节点…" }
        if destination == nil { return "暂未取得可提交的下一节点。" }
        return nil
    }

    @ViewBuilder
    private var workOrderActions: some View {
        if !loading, loadError == nil, supportsWorkflow {
            let canTransfer = supportsHandoff && isMine && !Net.str(workflow, "taskid").isEmpty
            if canTransfer || (!showsForm && (canClaim || !isMine || workflow.isEmpty)) || actionError != nil {
                Section("工单操作") {
                    if canTransfer {
                        Button { activeSheet = .transfer } label: { Label("转派工单", systemImage: "person.2") }
                    } else if !showsForm && canClaim {
                        Button { Task { await act(receiver: nil) } } label: {
                            Label("领取工单", systemImage: "tray.and.arrow.down")
                        }
                    } else if !showsForm && !isMine {
                        Text(isUnassigned ? "等待工单分配" : "该工单由其他人员办理").foregroundStyle(.secondary)
                    } else if !showsForm && workflow.isEmpty {
                        Text("后台未返回此节点的办理表单").foregroundStyle(.secondary)
                    }
                    if let actionError { Text(actionError).font(.footnote).foregroundStyle(.red) }
                }
                .disabled(busy)
            }
        }
    }

    @ViewBuilder
    private var handledHistory: some View {
        let entries = Net.array(detail, key: "businessUnitHandleDetails")
        let history = entries.isEmpty ? Net.array(detail, key: "businessUnitHandleDetailsList") : entries
        if !history.isEmpty {
            Section("处理记录") {
                ForEach(history.indices, id: \.self) { index in
                    let entry = history[index]
                    let text = Net.str(entry, "handledetail")
                    let note = Net.str(entry, "detailsupplement")
                    let metadata = [Net.str(entry, "insuserName"), Net.str(entry, "handledt")]
                        .filter { !$0.isEmpty }.joined(separator: "  ")
                    VStack(alignment: .leading, spacing: 5) {
                        if !text.isEmpty { Text(text) }
                        if !note.isEmpty { Text(note).foregroundStyle(.secondary) }
                        if !metadata.isEmpty { Text(metadata).font(.footnote).foregroundStyle(.secondary) }
                    }
                }
            }
        }
    }

    private var workflowForm: some View {
        Section(node == .workEvaluate ? "维修评价" : (audit ? "审核工单" : "填写处理结果")) {
            if node == .workEvaluate {
                Group {
                    Picker("维修人员评分", selection: $staffRating) {
                        Text("未评分").tag(0)
                        ForEach(1...5, id: \.self) { Text("\($0) 星").tag($0) }
                    }
                    Picker("维修结果评分", selection: $resultRating) {
                        Text("未评分").tag(0)
                        ForEach(1...5, id: \.self) { Text("\($0) 星").tag($0) }
                    }
                    TextField("评价意见", text: $evaluationOpinion)
                }
                .disabled(evaluationSaved)
            } else if audit {
                Picker("审核结果", selection: $passed) {
                    Text("通过").tag(true)
                    Text("驳回").tag(false)
                }
                if !passed { TextField("驳回意见", text: $opinion) }
            } else {
                LabeledContentRow("维修内容") { TextField("填写维修内容", text: $outcome) }
                LabeledContentRow("使用材料") { TextField("填写使用材料", text: $materials) }
                LabeledContentRow("实际费用（元）") {
                    TextField("0", text: $actualCost).keyboardType(.decimalPad)
                }
                LabeledContentRow("维修日期") {
                    BusinessDateButton(title: "维修日期", date: serviceDate) { serviceDate = $0 }
                }
            }
            ForEach(workflowFields.indices, id: \.self) { index in
                let row = workflowFields[index]
                let title = Net.str(row, "formDesc")
                if !title.isEmpty {
                    TextField(title, text: Binding(get: { fieldValues[index] ?? Net.str(row, "formValue") },
                                                  set: { fieldValues[index] = $0 }))
                }
            }
            if readingRoutes { ProgressView("正在读取下一节点…") }
            if let routeError {
                Text(routeError).font(.footnote).foregroundStyle(.secondary)
                Button("重新读取下一节点") { Task { await readRoutes() } }
            }
            Picker("下一节点", selection: $selectedRoute) {
                if availableRoutes.isEmpty { Text("暂无可选节点").tag("") }
                ForEach(availableRoutes.indices, id: \.self) { index in
                    let route = availableRoutes[index]
                    Text(routeName(route)).tag(Net.str(route, "routeNum"))
                }
            }
            if requiresHandler {
                Button { activeSheet = .handler } label: { workOrderValue("接收人", handler?.name ?? "选择人员") }
                if selectedHandler != nil, app.currentUserOption != nil {
                    Button("选本人") { selectedHandler = nil }
                }
            }
            ForEach(attachments) { item in
                HStack {
                    Label(item.url.lastPathComponent, systemImage: "paperclip")
                    Spacer()
                    Button("移除", role: .destructive) { attachments.removeAll { $0.id == item.id } }
                        .buttonStyle(.borderless)
                }
            }
            ForEach(photos) { photo in
                HStack {
                    Button { photoPreview = photo } label: {
                        HStack {
                            Image(uiImage: photo.image).resizable().scaledToFill()
                                .frame(width: 38, height: 38)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            Text("查看照片")
                        }
                    }
                    .buttonStyle(.borderless)
                    Spacer()
                    Button("移除", role: .destructive) { photos.removeAll { $0.id == photo.id } }
                        .buttonStyle(.borderless)
                }
            }
            if uploadedCount > 0 { Text("已上传 \(uploadedCount) 个附件").foregroundStyle(.secondary) }
            Menu {
                Button { activeSheet = .library } label: { Label("从相册选择", systemImage: "photo.on.rectangle") }
                Button { activeSheet = .camera } label: { Label("拍照", systemImage: "camera") }
                    .disabled(!UIImagePickerController.isSourceTypeAvailable(.camera))
                Button { importingAttachments = true } label: { Label("从文件选择", systemImage: "folder") }
            } label: {
                Label("添加附件", systemImage: "plus.circle")
            }
        }
    }

    private func routeName(_ route: [String: Any]) -> String {
        let title = Net.str(route, "text")
        return title.isEmpty ? Net.str(route, "name") : title
    }

    private var summary: some View {
        let record = Net.dict(detail["maintenanceDetail"])
        let contents = Net.str(record, "problemcontent")
        return Section("工单详情") {
            workOrderValue("当前节点", Net.str(detail, "taskName").isEmpty ? order.status : Net.str(detail, "taskName"))
            workOrderValue("所属工艺段", Net.str(Net.dict(record["processSection"]), "name"))
            workOrderValue("设备名称", Net.str(record, "equipmentNames"))
            workOrderValue("计划完成时间", Net.str(record, "plannedenddt"))
            workOrderValue("处理人", Net.str(detail, "targetUsersName"))
            let plan = Net.str(record, "planMoney")
            if !plan.isEmpty { workOrderValue("计划费用", "\(plan) 元") }
            Text(contents.isEmpty ? order.title : contents).textSelection(.enabled)
        }
    }

    private func load() async {
        loading = true
        loadError = nil
        defer { loading = false }
        let params = WorkOrderNode.detailParameters(taskID: order.id, order: order.raw, node: node)
        do {
            let action = audit ? "showAuditDetail" : "showHandleDetail"
            let raw = try await Net.shared.query("SIPAIIS_Equipment/maintenance/\(action).do", params)
            let root = Net.dict(raw)
            let result = Net.dict(root["result"])
            let loaded = result.isEmpty ? root : result
            guard !Net.dict(loaded["maintenanceDetail"]).isEmpty else {
                throw APIError.message(Net.message(raw, fallback: "后台未返回工单详情"))
            }
            try Task.checkCancellation()
            detail = loaded
            flow = WorkOrderFlowEntry.decode(loaded)
            flowError = nil
        } catch {
            if !Task.isCancelled { loadError = error.localizedDescription }
        }
    }

    private func loadFlow() async {
        let id = recordID
        guard !id.isEmpty else { return }
        flowError = nil
        do {
            let raw = try await Net.shared.query("SIPAIIS_Equipment/maintenance/showMaintenanceDetailView.do", ["id": id])
            try Task.checkCancellation()
            guard recordID == id else { return }
            flow = WorkOrderFlowEntry.decode(HistoryDetailScreen.detailResponse(raw))
        } catch {
            if !Task.isCancelled { flowError = error.localizedDescription }
        }
    }

    private func readRoutes() async {
        guard mayEdit, supportsWorkflow, !workflow.isEmpty else { return }
        let decision = passed
        let requestID = UUID()
        routeRequestID = requestID
        routeDecision = decision
        routeError = nil
        let next = Net.array(workflow, key: "workTasks")
        routeOptions = (next.isEmpty ? Net.array(detail, key: "workTasks") : next).filter {
            !Net.str($0, "routeNum").isEmpty && !routeName($0).isEmpty
        }
        selectedRoute = availableRoutes.first.map { Net.str($0, "routeNum") } ?? ""
        readingRoutes = availableRoutes.isEmpty
        guard readingRoutes else { return }
        defer { if requestID == routeRequestID { readingRoutes = false } }
        do {
            let response = try await Net.shared.query("SIPAIIS_Base/activiti/workflow/getRoutesForSelect2.do",
                ["taskId": order.id, "passFlag": audit && !decision ? "false" : "true"])
            try Task.checkCancellation()
            guard requestID == routeRequestID, passed == decision else { return }
            let rows = Net.objectRows(response) ?? Net.objectRows(Net.dict(response)["result"])
            guard let rows else { throw APIError.message(Net.message(response, fallback: "后台未返回下一节点")) }
            routeOptions = rows.compactMap { row in
                guard !routeName(row).isEmpty else { return nil }
                var route = row
                if Net.str(row, "routeNum").isEmpty { route["routeNum"] = Net.str(row, "id") }
                guard !Net.str(route, "routeNum").isEmpty else { return nil }
                route.removeValue(forKey: "passFlag")
                return route
            }
            selectedRoute = availableRoutes.first.map { Net.str($0, "routeNum") } ?? ""
        } catch {
            if !Task.isCancelled, requestID == routeRequestID, passed == decision { routeError = error.localizedDescription }
        }
    }

    private func submitWorkflow() async {
        guard !busy, !readingRoutes, isMine, supportsWorkflow, let destination else { return }
        guard !requiresHandler || handler != nil else { return }
        let recordID = Net.str(Net.dict(detail["maintenanceDetail"]), "id")
        let taskID = Net.str(workflow, "taskid")
        let processID = Net.str(workflow, "processid")
        let businessID = Net.str(workflow, "businessid")
        let taskKey = Net.str(workflow, "taskdefinitionkey")
        guard ![recordID, taskID, processID, businessID, taskKey].contains("") else {
            actionError = "后台缺少这张工单的流程信息。"
            return
        }
        let result = outcome.trimmingCharacters(in: .whitespacesAndNewlines)
        let reason = opinion.trimmingCharacters(in: .whitespacesAndNewlines)
        let cost = actualCost.trimmingCharacters(in: .whitespacesAndNewlines)
        let evaluating = node == .workEvaluate
        let evaluation = evaluationOpinion.trimmingCharacters(in: .whitespacesAndNewlines)
        let missingText = evaluating ? evaluation.isEmpty : (audit ? !passed && reason.isEmpty : result.isEmpty)
        guard !missingText else {
            actionError = evaluating ? "请填写评价意见。" : (audit ? "请填写驳回意见。" : "请填写处理结果。")
            return
        }
        guard let amount = Decimal(string: cost.isEmpty ? "0" : cost, locale: Locale(identifier: "en_US_POSIX")),
              amount >= 0 else { actionError = "请输入有效的实际费用。"; return }
        busy = true
        actionError = nil
        defer { busy = false }
        do {
            while let attachment = attachments.first {
                try await Net.shared.uploadWorkOrderAttachment(attachment.url, identifier: attachment.id, taskID: taskID)
                attachments.removeFirst()
                uploadedCount += 1
            }
            while let photo = photos.first {
                try await uploadPhoto(photo, taskID: taskID)
                photos.removeFirst()
                uploadedCount += 1
            }
            let extra = workflowFields.enumerated().map { index, row in
                ["fieldName": Net.str(row, "fieldName"), "formKey": Net.str(row, "formKey"),
                 "formId": Net.str(row, "formId"), "formDesc": Net.str(row, "formDesc"),
                 "fieldValue": fieldValues[index] ?? Net.str(row, "formValue"), "valueType": Net.str(row, "extId")]
            }
            var fields = ["id": recordID, "taskid": taskID, "processid": processID, "businessid": businessID,
                          "taskdefinitionkey": taskKey, "routeNum": selectedRoute, "type": Net.str(detail, "type"),
                          "targetusers": requiresHandler ? handler?.id ?? "" : "", "taskCopyUserIds": "",
                          "multiInstance": Net.str(destination, "multiInstance"), "fieldList": try jsonString(extra)]
            if audit {
                fields["unitid"] = Net.str(workflow, "unitid")
                fields["passstatus"] = passed ? "true" : "false"
                if !passed { fields["auditopinion"] = reason }
            } else {
                fields["actualMoney"] = NSDecimalNumber(decimal: amount).stringValue
                fields["fieldName"] = node == .handle ? "" : "maintenanceMan"
                fields["fieldValue"] = ""
                fields["details"] = try jsonString([["id": "", "handledetail": result,
                    "detailsupplement": materials.trimmingCharacters(in: .whitespacesAndNewlines),
                    "handledt": WorkOrderTimestamp.formatter.string(from: serviceDate)]])
            }
            let endpoint = audit ? "SIPAIIS_Equipment/maintenance/doAuditDetail.do"
                : "SIPAIIS_Equipment/maintenance/doHandleDetail.do"
            if evaluating && !evaluationSaved {
                let raw = try await Net.shared.post("SIPAIIS_Equipment/maintenance/updateDetail.do",
                    ["id": businessID, "baseOpinion": evaluation,
                     "judgemaintainerstaff": String(staffRating), "judgeresult": String(resultRating)])
                guard ["1", "2"].contains(Net.str(Net.dict(raw), "res")) else {
                    throw APIError.message(Net.message(raw, fallback: "后台未确认保存评价"))
                }
                evaluationSaved = true
            }
            let raw = try await Net.shared.post(endpoint, fields)
            guard WorkOrderNode.submitSucceeded(raw) else {
                throw APIError.message(Net.message(raw, fallback: "后台未确认提交"))
            }
            Haptics.success()
            app.show(evaluating ? "维修评价已提交" : (audit ? "工单审核已提交" : "工单处理结果已提交"))
            onChanged()
            dismiss()
        } catch {
            actionError = evaluating && evaluationSaved
                ? "评价已保存，工单流程提交失败。\(error.localizedDescription)"
                : error.localizedDescription
        }
    }

    private func jsonString(_ value: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
    }

    private func uploadPhoto(_ photo: PendingPhoto, taskID: String) async throws {
        let data = try await UIImage.uploadJPEGs([photo.image], quality: 0.75)
        guard let image = data.first else { throw APIError.message("无法读取所选照片") }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("工单照片-\(photo.id.uuidString).jpg")
        try image.write(to: url, options: .atomic)
        defer { try? FileManager.default.removeItem(at: url) }
        try await Net.shared.uploadWorkOrderAttachment(url, identifier: photo.id, taskID: taskID)
    }

    private func act(receiver: FormOption?) async {
        guard !busy else { return }
        let action: String
        let fields: [String: String]
        if let receiver {
            let taskID = Net.str(workflow, "taskid")
            guard supportsHandoff, isMine, !taskID.isEmpty else { return }
            action = "changeUser"
            fields = ["taskId": taskID, "userId": receiver.id]
        } else {
            guard canClaim else { return }
            action = "claim"
            fields = ["taskId": order.id]
        }
        let requestingUser = Net.shared.userid
        busy = true
        actionError = nil
        defer { busy = false }
        do {
            let raw = try await Net.shared.post("SIPAIIS_Base/activiti/workflow/task/\(action).do", fields)
            guard Net.isOK(raw) || raw as? Int == 1 || raw as? String == "1" else {
                throw APIError.message(Net.message(raw, fallback: "后台未确认工单操作"))
            }
            if receiver == nil {
                guard Net.shared.userid == requestingUser else { return }
                claimedBy = requestingUser
                Haptics.success()
                app.show("工单已领取")
                await load()
            } else {
                Haptics.success()
                app.show("工单已转派")
            }
            onChanged()
            if receiver != nil { dismiss() }
        } catch {
            actionError = error.localizedDescription
        }
    }
}

struct WorkOrderAttachments: View {
    let masterID: String
    let abnormal: Bool
    var mayDelete = false
    @State private var files: [Attachment] = []
    @State private var loading = true
    @State private var loadError: String?
    @State private var downloadError: String?
    @State private var opening: String?
    @State private var downloadedCache: [String: URL] = [:]
    @State private var preview: URL?
    @State private var pendingDeletion: Attachment?
    @State private var deleting = false

    private struct Attachment: Identifiable {
        let file: FlowFileItem
        let serverKey: String?
        var id: String { file.id }
    }

    private var namespace: String { abnormal ? "maintenanceproblemfile" : "taskmaterial" }

    var body: some View {
        Section("附件") {
            if loading {
                ProgressView("正在读取附件")
            } else if let loadError {
                Text(loadError).font(.footnote).foregroundStyle(.secondary)
                Button("重新读取") { Task { await load() } }
            } else if files.isEmpty {
                Text("暂无附件").foregroundStyle(.secondary)
            }
            ForEach(files) { attachment in
                let file = attachment.file
                Button { Task { await open(file) } } label: {
                    HStack {
                        Label(file.filename, systemImage: "paperclip")
                        Spacer()
                        if opening == file.id { ProgressView() }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .swipeActions(allowsFullSwipe: false) {
                    if abnormal && mayDelete && attachment.serverKey != nil {
                        Button(role: .destructive) { pendingDeletion = attachment } label: {
                            Label("删除", systemImage: "trash")
                        }
                        .disabled(opening != nil || deleting)
                    }
                }
            }
            if let downloadError { Text(downloadError).font(.footnote).foregroundStyle(.red) }
        }
        .task(id: masterID) { await load() }
        .quickLookPreview($preview)
        .alert(item: $pendingDeletion) { attachment in
            Alert(title: Text("删除已上传附件？"), message: Text(attachment.file.filename),
                  primaryButton: .destructive(Text("删除")) { Task { await remove(attachment) } },
                  secondaryButton: .cancel())
        }
    }

    private func load() async {
        loading = true
        loadError = nil
        defer { loading = false }
        do {
            var fields = ["masterId": masterID, "nameSpace": namespace]
            if !abnormal { fields["tbName"] = "tb_common_file" }
            let path = abnormal ? "SIPAIIS_DataCenter/maintenance/abnormity/getAbnormityFileList.do"
                                : "SIPAIIS_Base/base/getFileList.do"
            let raw = try await Net.shared.query(path, fields)
            guard let rows = Net.objectRows(Net.dict(raw)["result"]) ?? Net.objectRows(raw) else {
                throw APIError.message(Net.message(raw, fallback: "后台未返回附件列表"))
            }
            try Task.checkCancellation()
            var seen: Set<String> = []
            files = rows.compactMap { row in
                let path = Net.str(row, "filepath")
                guard !path.isEmpty, seen.insert(path).inserted else { return nil }
                let name = Net.str(row, "fileName")
                let file = FlowFileItem(id: path,
                    filename: name.isEmpty ? String(path.split(separator: "/").last ?? "附件") : name, filepath: path)
                let key = Net.str(row, "id").trimmingCharacters(in: .whitespacesAndNewlines)
                return Attachment(file: file, serverKey: key.isEmpty || key.lowercased() == "null" ? nil : key)
            }
        } catch {
            if !Task.isCancelled { loadError = error.localizedDescription }
        }
    }

    private func open(_ file: FlowFileItem) async {
        if let cached = downloadedCache[file.filepath], FileManager.default.fileExists(atPath: cached.path) {
            preview = cached
            return
        }
        guard opening == nil, !deleting else { return }
        opening = file.id
        downloadError = nil
        defer { opening = nil }
        do {
            let url = try await Net.shared.downloadWorkOrderFile(path: file.filepath, namespace: namespace,
                                                                 displayName: file.filename)
            downloadedCache[file.filepath] = url
            preview = url
        } catch {
            downloadError = error.localizedDescription
        }
    }

    private func remove(_ attachment: Attachment) async {
        guard abnormal, mayDelete, !deleting, opening == nil,
              files.contains(where: { $0.id == attachment.id && $0.serverKey == attachment.serverKey }),
              let key = attachment.serverKey else { return }
        deleting = true
        downloadError = nil
        defer { deleting = false }
        do {
            let raw = try await Net.shared.post("SIPAIIS_Base/base/deleteInputFile.do",
                ["key": key, "nameSpace": namespace, "tbName": "tb_maintenance_problem_fille"])
            guard Net.dict(raw)["suc"] as? Bool == true else {
                throw APIError.message(Net.message(raw, fallback: "后台未确认删除附件"))
            }
            files.removeAll { $0.id == attachment.id }
        } catch {
            downloadError = error.localizedDescription
        }
    }
}

struct MaintainDetailScreen: View {
    @Environment(\.dismiss) private var dismiss
    let order: GenericRow
    @State private var entries: [GenericRow] = []
    @State private var loading = true
    @State private var error: String?
    @State private var showEntryForm = false
    @State private var editingEntry: GenericRow?

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "保养工单详情", back: { dismiss() })
            Form {
                Section("工单信息") {
                    workOrderValue("工单编号", order.id)
                    workOrderValue("厂区", order.title)
                    workOrderValue("月份", Net.str(order.raw, "month"))
                }
                Section("保养明细") {
                    if loading { ProgressView("正在读取…") }
                    if let error {
                        Text(error).foregroundStyle(.secondary)
                        Button("重试") { Task { await load() } }
                    } else if !loading && entries.isEmpty {
                        Text("暂无保养明细").foregroundStyle(.secondary)
                    }
                    ForEach(entries) { entry in
                        VStack(alignment: .leading, spacing: 6) {
                            let device = Net.str(entry.raw, "equipmentNames")
                            let content = Net.str(entry.raw, "problemcontent")
                            let resolution = Net.str(entry.raw, "problemresult")
                            let finished = Net.str(entry.raw, "solvetime")
                            Text(device.isEmpty ? entry.title : device).font(.headline)
                            if !content.isEmpty { Text(content) }
                            if !resolution.isEmpty { Text(resolution).foregroundStyle(.secondary) }
                            if !finished.isEmpty { Text(finished).font(.footnote).foregroundStyle(.secondary) }
                            if Net.str(entry.raw, "status") == "0", !Net.str(entry.raw, "id").isEmpty {
                                Button("填写保养结果") { editingEntry = entry }.buttonStyle(.borderless)
                            }
                        }
                        .padding(.vertical, 5)
                    }
                    Button { showEntryForm = true } label: {
                        Label("新增保养明细", systemImage: "plus.circle")
                    }
                }
            }
            .hideScrollBackground()
        .background(C.bg)
        .softScrollEdges(.vertical)
            .refreshable { await load() }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .navigationBarHidden(true)
        .task(id: order.id) { await load() }
        .push(isPresented: $showEntryForm) {
            MaintainFillScreen(maintenanceId: order.id) { Task { await load() } }
        }
        .push(item: $editingEntry) { entry in
            MaintainResultScreen(maintenanceID: order.id, entryID: entry.id) { Task { await load() } }
        }
    }

    private func load() async {
        loading = true
        error = nil
        defer { loading = false }
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_Equipment/maintenance/getListMaintenanceDetail.do",
                ["maintenanceId": order.id, "page": "1", "rows": "50", "sort": "insdt", "order": "desc"])
            let payload = Net.dict(raw)
            guard let rows = Net.objectRows(payload["rows"] ?? Net.dict(payload["result"])["rows"]) else {
                throw APIError.message(Net.message(raw, fallback: "后台未返回保养明细"))
            }
            try Task.checkCancellation()
            entries = rows.enumerated().map { GenericRow.from($0.element, index: $0.offset) }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}

private struct MaintainResultScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    let maintenanceID: String
    let entryID: String
    let onSaved: () -> Void
    @State private var result = ""
    @State private var completed = Date()
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "保养结果", back: { if !busy { dismiss() } })
            Form {
                Section("完成情况") {
                    LabeledContentRow("完成时间") {
                        BusinessDateButton(title: "完成时间", date: completed, includesTime: true,
                                           invalidMessage: "完成时间不能晚于现在", isValid: { $0 <= Date() }) { completed = $0 }
                    }
                    TextEditor(text: $result).frame(minHeight: 94).accessibilityLabel("保养结果")
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .hideScrollBackground()
        .background(C.bg)
        .softScrollEdges(.bottom)
            .environment(\.locale, Locale(identifier: "zh_CN"))
            .disabled(busy)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                workOrderSubmit("提交保养结果", busy: busy) { Task { await submit() } }
                    .disabled(busy || result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .navigationBarHidden(true)
        .keyboardDoneToolbar()
        .dismissKeyboardOnDrag()
    }

    private func submit() async {
        let outcome = result.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !busy, !outcome.isEmpty, !maintenanceID.isEmpty, !entryID.isEmpty else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            let raw = try await Net.shared.postJSON("SIPAIIS_Equipment/maintenance/updateDetailNoFlow.do", [
                "id": entryID, "maintenanceid": maintenanceID, "status": "1",
                "problemresult": outcome, "solvetime": WorkOrderTimestamp.formatter.string(from: completed)
            ])
            guard Net.isOK(raw) else { throw APIError.message(Net.message(raw, fallback: "后台未确认保养结果")) }
            Haptics.success()
            app.show("保养结果已提交")
            onSaved()
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

private enum WorkOrderTimestamp {
    static let formatter: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "Asia/Shanghai")
        format.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return format
    }()
}

struct MaintainFillScreen: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var app: AppState
    let maintenanceId: String
    let onSaved: () -> Void
    @State private var start = Date()
    @State private var end = Date().addingTimeInterval(3600)
    @State private var instructions = ""
    @State private var cost = ""
    @State private var equipment: FormOption?
    @State private var selectedStaff: [FormOption]?
    @State private var chooseEquipment = false
    @State private var chooseStaff = false
    @State private var busy = false
    @State private var error: String?

    private var staff: [FormOption] {
        selectedStaff ?? app.currentUserOption.map { [$0] } ?? []
    }

    private var ready: Bool {
        equipment != nil && !staff.isEmpty && start <= end && !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "保养填报", back: { if !busy { dismiss() } })
            Form {
                Section("保养安排") {
                    LabeledContentRow("开始时间") {
                        BusinessDateButton(title: "开始时间", date: start, includesTime: true,
                                           invalidMessage: "开始时间不能晚于预计完成时间", isValid: { $0 <= end }) { start = $0 }
                    }
                    LabeledContentRow("预计完成") {
                        BusinessDateButton(title: "预计完成时间", date: end, includesTime: true,
                                           invalidMessage: "预计完成时间不能早于开始时间", isValid: { $0 >= start }) { end = $0 }
                    }
                    Button(equipment?.name ?? "选择设备") { chooseEquipment = true }
                    Button(staff.isEmpty ? "选择保养人员" : staff.map(\.name).joined(separator: "、")) {
                        chooseStaff = true
                    }
                    TextField("计划费用（元）", text: $cost).keyboardType(.decimalPad)
                }
                Section("工作要求") {
                    TextEditor(text: $instructions).frame(minHeight: 96).accessibilityLabel("工作要求")
                }
                if let error { Text(error).font(.footnote).foregroundStyle(.red) }
            }
            .hideScrollBackground()
        .background(C.bg)
        .softScrollEdges(.bottom)
            .environment(\.locale, Locale(identifier: "zh_CN"))
            .disabled(busy)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                workOrderSubmit("提交保养明细", busy: busy) { Task { await submit() } }
                    .disabled(busy || !ready)
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .navigationBarHidden(true)
        .keyboardDoneToolbar()
        .dismissKeyboardOnDrag()
        .onChange(of: start) { value in if end < value { end = value } }
        .push(isPresented: $chooseEquipment) {
            EquipmentSearchScreen(onSelect: { row in
                let id = Net.str(row, "id")
                if !id.isEmpty { equipment = FormOption(id: id, name: Net.str(row, "equipmentname")) }
            })
        }
        .sheet(isPresented: $chooseStaff) {
            UserPickerScreen(multiple: true, preselected: staff) { selectedStaff = $0 }
        }
    }

    private func submit() async {
        guard !busy, ready, let equipment else { return }
        let amount = cost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard amount.isEmpty || (Decimal(string: amount, locale: Locale(identifier: "zh_CN")) ?? -1) >= 0 else {
            error = "请输入有效的计划费用"
            return
        }
        busy = true
        error = nil
        defer { busy = false }
        do {
            let raw = try await Net.shared.postJSON(
                "SIPAIIS_Equipment/maintenance/insetMaintenanceDetailNoFlow.do",
                ["maintenanceId": "", "maintenanceid": maintenanceId, "equipmentId": equipment.id,
                 "maintenanceMan": staff.map(\.id).joined(separator: ","),
                 "startDate": WorkOrderTimestamp.formatter.string(from: start),
                 "plannedenddt": WorkOrderTimestamp.formatter.string(from: end),
                 "planMoney": amount, "problemcontent": instructions.trimmingCharacters(in: .whitespacesAndNewlines)])
            guard Net.isOK(raw) else { throw APIError.message(Net.message(raw, fallback: "后台未确认保养明细")) }
            Haptics.success()
            app.show("保养明细已提交")
            onSaved()
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct LabeledContentRow<Content: View>: View {
    let title: String
    let content: () -> Content

    init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            content().multilineTextAlignment(.trailing)
        }
    }
}

func workOrderValue(_ name: String, _ value: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
        Text(name)
        Spacer(minLength: 4)
        Text(value.isEmpty ? "—" : value).foregroundStyle(.secondary)
            .multilineTextAlignment(.trailing)
    }
    .listRowSeparatorTint(Color(uiColor: .separator))
}

@ViewBuilder
func workOrderSubmit(_ title: String, busy: Bool, action: @escaping () -> Void) -> some View {
    let button = Button(action: action) {
        HStack(spacing: 8) {
            if busy { ProgressView().tint(.white) }
            Text(busy ? "提交中…" : title)
                .font(.body.weight(.semibold))
        }
        .frame(maxWidth: .infinity, minHeight: 34)
    }
    .adaptiveGlassButton(prominent: true, tint: C.bar)
    .controlSize(.large)
    .padding(.horizontal, 16)
    .padding(.vertical, 8)

    if #available(iOS 26.0, *) {
        button
    } else {
        VStack(spacing: 0) {
            Divider()
            button
        }
        .background(.ultraThinMaterial, ignoresSafeAreaEdges: .bottom)
    }
}
