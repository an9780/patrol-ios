import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct FaultDetailScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var userDirectory = UserDirectoryCache.shared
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
    private func firstValue(_ values: String...) -> String {
        for v in values {
            let cleaned = PlantReadingValue.clean(v)
            if !cleaned.isEmpty { return cleaned }
        }
        return ""
    }

    private var mayDeleteAttachments: Bool {
        let userID = Net.shared.userid
        let owner = firstValue(
            Net.str(report.raw, "insuser"),
            Net.str(report.raw, "sumitMan"),
            Net.str(report.raw, "submitMan"),
            Net.str(Net.dict(report.raw["insertUser"]), "id"),
            Net.str(Net.dict(report.raw["submitUser"]), "id"),
            Net.str(Net.dict(report.raw["sumitMan"]), "id"),
            Net.str(Net.dict(report.raw["submitMan"]), "id"),
            Net.str(report.raw, "submitUser")
        )
        let status = Net.str(report.raw, "status")
        return !busy && !userID.isEmpty && owner == userID && (status.isEmpty || status == "2")
    }

    var body: some View {
        let unitText = firstValue(
            Net.str(Net.dict(report.raw["unit"]), "name"),
            Net.str(Net.dict(report.raw["company"]), "name"),
            Net.str(report.raw, "companyName"),
            Net.str(report.raw, "unitName"),
            app.unitName
        )
        let sectionDict = Net.dict(report.raw["processSection"])
        let sectionText = firstValue(
            Net.str(sectionDict, "sname"),
            Net.str(sectionDict, "name"),
            Net.str(report.raw, "processSectionName")
        )
        let issuerInfo = WorkOrderIssuerInfo.resolve(
            dicts: [report.raw],
            userDirectory: userDirectory.namesByID
        )
        let deviceText = firstValue(
            Net.str(report.raw, "equipmentNames"),
            Net.str(report.raw, "equipmentName")
        )
        VStack(spacing: 0) {
            BlueHeader(title: "异常详情", back: { if !busy { dismiss() } })
            Form {
                Section("上报信息") {
                    workOrderValue("所属厂区", unitText)
                    workOrderValue("工艺段", sectionText)
                    workOrderValue("上报人", issuerInfo.person)
                    workOrderValue("上报时间", issuerInfo.time)
                    workOrderValue("故障设备", deviceText)
                    Text(report.title).textSelection(.enabled)
                    let remark = PlantReadingValue.clean(Net.str(report.raw, "remark"))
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
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .task {
            userDirectory.learn(from: [report.raw])
            await userDirectory.ensureLoaded()
        }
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
        guard let parsedAmount = Decimal(string: amount.isEmpty ? "0" : amount, locale: Locale(identifier: "en_US_POSIX")),
              parsedAmount >= 0 else {
            message = "请输入有效的计划费用"
            return
        }
        let normalizedPlanMoney = amount.isEmpty ? "0" : NSDecimalNumber(decimal: parsedAmount).stringValue
        busy = true
        message = nil
        defer { busy = false }
        let company = firstValue(
            Net.str(Net.dict(report.raw["unit"]), "id"),
            Net.str(Net.dict(report.raw["company"]), "id"),
            Net.str(report.raw, "unitId"),
            Net.str(report.raw, "companyid"),
            app.unit,
            Net.shared.bizid
        )
        do {
            let raw = try await Net.shared.post(
                "SIPAIIS_DataCenter/maintenance/abnormity/doCreateDefectByAbnormal.do",
                ["maintenanceWay": String(handling), "plannedenddt": Self.dateFormat.string(from: due),
                 "solver": solver.id, "solverName": solver.name, "planMoney": normalizedPlanMoney,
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
    @ObservedObject private var userDirectory = UserDirectoryCache.shared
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
    @State private var photoSheetDismissed = true
    @State private var importingAttachments = false
    @State private var importingPhotoCount = 0
    @State private var attachments: [PendingAttachment] = []
    @State private var photos: [UploadPhotoDraft] = []
    @State private var uploadedPhotoIDs: Set<UUID> = []
    @State private var uploadProgressText: String?
    @State private var pendingBatchReview: [UploadPhotoDraft]?
    @State private var reviewPresentation: PhotoReviewPresentation?
    @State private var uploadedCount = 0
    @State private var choosingParts = false
    @State private var flow: [WorkOrderFlowEntry] = []
    @State private var flowError: String?
    @State private var loadedOrderID = ""

    private struct PendingAttachment: Identifiable {
        let id = UUID()
        let url: URL
    }

    private struct PhotoReviewPresentation: Identifiable {
        let id = UUID()
        let mode: WeChatPhotoReviewSheet.Mode
        let drafts: [UploadPhotoDraft]
        let initialIndex: Int
    }

    private enum ActiveSheet: String, Identifiable {
        case transfer, handler, camera, library
        var id: Self { self }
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
                                .environmentObject(app)
                                .hideTabBar()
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
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .dismissKeyboardOnDrag()
        .task(id: order.id) {
            Task { await userDirectory.ensureLoaded() }
            if loadedOrderID == order.id && !detail.isEmpty { return }
            loadedOrderID = order.id
            await load()
        }
        .task(id: routeRequest) { if routeRequest != nil { await readRoutes() } }
        .task(id: recordID) {
            if !recordID.isEmpty, flow.isEmpty { await loadFlow() }
        }
        .sheet(item: $activeSheet, onDismiss: {
            photoSheetDismissed = true
            presentPendingReviewIfReady()
        }) { sheet in
            switch sheet {
            case .transfer:
                UserPickerScreen(multiple: false) { transfer = $0.first }
            case .handler:
                UserPickerScreen(multiple: false, preselected: handler.map { [$0] } ?? []) {
                    selectedHandler = $0.first
                }
            case .camera:
                SingleCameraDraftPicker(
                    quality: 0.75,
                    onStartImport: { importingPhotoCount = 1 },
                    onComplete: { draft in
                        importingPhotoCount = 0
                        if let draft { handleImportedBatch([draft]) }
                    }
                )
            case .library:
                OrderedPhotoLibraryPicker(
                    selectionLimit: 0,
                    quality: 0.75,
                    onStartImport: { count in importingPhotoCount = count },
                    onComplete: { imported in
                        importingPhotoCount = 0
                        handleImportedBatch(imported)
                    }
                )
            }
        }
        .fullScreenCover(item: $reviewPresentation) { presentation in
            WeChatPhotoReviewSheet(
                mode: presentation.mode,
                drafts: presentation.drafts,
                initialIndex: presentation.initialIndex,
                lockedIDs: uploadedPhotoIDs,
                confirmTitle: presentation.mode == .confirmBatch ? "使用" : "完成",
                onUpdate: { updated in
                    if presentation.mode == .browseExisting {
                        photos = updated
                    }
                },
                onConfirm: { finalDrafts in
                    if presentation.mode == .confirmBatch {
                        let deduped = UploadPhotoDraft.deduplicate(incoming: finalDrafts, existing: photos)
                        if deduped.skipped > 0 {
                            app.show("已自动跳过 \(deduped.skipped) 张重复照片")
                        }
                        photos.append(contentsOf: deduped.accepted)
                    } else {
                        photos = finalDrafts
                    }
                    reviewPresentation = nil
                },
                onCancel: {
                    reviewPresentation = nil
                }
            )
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
            if let actionError {
                Text(actionError)
                    .font(.footnote)
                    .foregroundStyle(C.dangerRed)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
            } else if let hint = workflowSubmitHint {
                Text(hint)
                    .font(.footnote).foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
            }
            let barTitle = uploadProgressText
                ?? (importingPhotoCount > 0 ? "正在导入照片…" : (canClaim ? "领取工单" : submitTitle))
            workOrderSubmit(barTitle, busy: busy) {
                Task {
                    if canClaim { await act(receiver: nil) }
                    else { await submitWorkflow() }
                }
            }
            .disabled(busy || importingPhotoCount > 0 || (!canClaim && (!isMine || readingRoutes || destination == nil || (requiresHandler && handler == nil))))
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
            if importingPhotoCount > 0 {
                HStack(spacing: 8) {
                    ProgressView().scaleEffect(0.85)
                    Text("正在导入 \(importingPhotoCount) 张照片…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(Array(photos.enumerated()), id: \.element.id) { index, photo in
                let isUploaded = uploadedPhotoIDs.contains(photo.id)
                HStack {
                    Button {
                        reviewPresentation = PhotoReviewPresentation(
                            mode: .browseExisting,
                            drafts: photos,
                            initialIndex: index
                        )
                    } label: {
                        HStack {
                            Image(uiImage: photo.image).resizable().scaledToFill()
                                .frame(width: 38, height: 38)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            Text(isUploaded ? "已上传照片" : (photo.isEdited ? "查看 / 编辑照片（已编辑）" : "查看 / 编辑照片"))
                        }
                    }
                    .buttonStyle(.borderless)
                    Spacer()
                    if isUploaded {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(C.okGreen)
                    } else {
                        Button("移除", role: .destructive) { photos.removeAll { $0.id == photo.id } }
                            .buttonStyle(.borderless)
                    }
                }
            }
            if uploadedCount > 0 { Text("已上传 \(uploadedCount) 个附件").foregroundStyle(.secondary) }
            Menu {
                Button {
                    photoSheetDismissed = false
                    activeSheet = .library
                } label: { Label("从相册选择", systemImage: "photo.on.rectangle") }
                Button {
                    photoSheetDismissed = false
                    activeSheet = .camera
                } label: { Label("拍照", systemImage: "camera") }
                    .disabled(!UIImagePickerController.isSourceTypeAvailable(.camera))
                Button { importingAttachments = true } label: { Label("从文件选择", systemImage: "folder") }
            } label: {
                Label("添加附件", systemImage: "plus.circle")
                    .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
            }
            .disabled(importingPhotoCount > 0)
        }
    }

    private func routeName(_ route: [String: Any]) -> String {
        let title = Net.str(route, "text")
        return title.isEmpty ? Net.str(route, "name") : title
    }

    private var summary: some View {
        let record = Net.dict(detail["maintenanceDetail"])
        let contents = Net.str(record, "problemcontent")
        let entity = Net.dict(order.raw["businessEntity"])
        let nestedAbnormal = Net.dict(record["abnormity"]).isEmpty
            ? (Net.dict(detail["abnormity"]).isEmpty ? Net.dict(entity["abnormity"]) : Net.dict(detail["abnormity"]))
            : Net.dict(record["abnormity"])
        let issuerInfo = WorkOrderIssuerInfo.resolve(
            dicts: [record, detail, nestedAbnormal, entity, order.raw, task],
            flowEntries: flow.map { ($0.node, $0.user, $0.time) },
            userDirectory: userDirectory.namesByID
        )
        return Section("工单详情") {
            workOrderValue("当前节点", Net.str(detail, "taskName").isEmpty ? order.status : Net.str(detail, "taskName"))
            workOrderValue("下发 / 发起人", issuerInfo.person)
            workOrderValue("下发 / 发起时间", issuerInfo.time)
            workOrderValue("所属工艺段", Net.str(Net.dict(record["processSection"]), "name"))
            workOrderValue("设备名称", Net.str(record, "equipmentNames"))
            workOrderValue("计划完成时间", WorkOrderIssuerInfo.cleanTimestamp(Net.str(record, "plannedenddt")))
            workOrderValue("处理人", Net.str(detail, "targetUsersName"))
            let plan = Net.str(record, "planMoney")
            if !plan.isEmpty { workOrderValue("计划费用", "\(plan) 元") }
            Text(contents.isEmpty ? order.title : contents).textSelection(.enabled)
        }
    }

    private func load(quiet: Bool = false) async {
        if !quiet {
            loading = true
            loadError = nil
        }
        defer { if !quiet { loading = false } }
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
            userDirectory.learn(from: [loaded, Net.dict(loaded["maintenanceDetail"]), order.raw] + Net.array(loaded, key: "businessUnitRecords"))
            flowError = nil
        } catch {
            if !Task.isCancelled {
                if quiet {
                    actionError = error.localizedDescription
                } else {
                    loadError = error.localizedDescription
                }
            }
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
            let resolved = HistoryDetailScreen.detailResponse(raw)
            flow = WorkOrderFlowEntry.decode(resolved)
            userDirectory.learn(from: [resolved, Net.dict(resolved["maintenanceDetail"])] + Net.array(resolved, key: "businessUnitRecords"))
        } catch {
            if !Task.isCancelled && node == .audit { flowError = error.localizedDescription }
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
        uploadProgressText = nil
        defer {
            busy = false
            uploadProgressText = nil
        }
        do {
            while let attachment = attachments.first {
                try await Net.shared.uploadWorkOrderAttachment(attachment.url, identifier: attachment.id, taskID: taskID)
                attachments.removeFirst()
                uploadedCount += 1
            }
            let pendingPhotos = photos.filter { !uploadedPhotoIDs.contains($0.id) }
            let totalPhotos = photos.count
            for photo in pendingPhotos {
                try Task.checkCancellation()
                let step = uploadedPhotoIDs.count + 1
                uploadProgressText = "正在上传照片 \(step)/\(totalPhotos)…"
                try await uploadPhoto(photo, taskID: taskID)
                uploadedPhotoIDs.insert(photo.id)
                uploadedCount += 1
            }
            uploadProgressText = nil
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

    private func handleImportedBatch(_ imported: [UploadPhotoDraft]) {
        guard !imported.isEmpty else { return }
        let deduped = UploadPhotoDraft.deduplicate(incoming: imported, existing: photos)
        if deduped.skipped > 0 {
            app.show("已自动跳过 \(deduped.skipped) 张重复照片")
        }
        guard !deduped.accepted.isEmpty else { return }
        pendingBatchReview = deduped.accepted
        if activeSheet == nil && photoSheetDismissed {
            presentPendingReviewIfReady()
        }
    }

    private func presentPendingReviewIfReady() {
        guard activeSheet == nil, photoSheetDismissed, reviewPresentation == nil,
              let batch = pendingBatchReview, !batch.isEmpty else { return }
        pendingBatchReview = nil
        reviewPresentation = PhotoReviewPresentation(mode: .confirmBatch, drafts: batch, initialIndex: 0)
    }

    private func uploadPhoto(_ photo: UploadPhotoDraft, taskID: String) async throws {
        let image: Data
        if let cached = photo.jpegData {
            image = cached
        } else {
            let data = try await UIImage.uploadJPEGs([photo.image], quality: 0.75)
            guard let first = data.first else { throw APIError.message("无法读取所选照片") }
            image = first
        }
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
                await load(quiet: true)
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
    @State private var hasLoaded = false
    @State private var loadedMasterID = ""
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
        .task(id: masterID) {
            if hasLoaded && loadedMasterID == masterID && loadError == nil { return }
            await load()
        }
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
                let camel = Net.str(row, "fileName")
                let name = camel.isEmpty ? Net.str(row, "filename") : camel
                let file = FlowFileItem(id: path,
                    filename: name.isEmpty ? String(path.split(separator: "/").last ?? "附件") : name, filepath: path)
                let key = Net.str(row, "id").trimmingCharacters(in: .whitespacesAndNewlines)
                return Attachment(file: file, serverKey: key.isEmpty || key.lowercased() == "null" ? nil : key)
            }
            hasLoaded = true
            loadedMasterID = masterID
        } catch {
            if !Task.isCancelled { loadError = error.localizedDescription }
        }
    }

    private func open(_ file: FlowFileItem) async {
        if let cached = downloadedCache[file.filepath], FileManager.default.fileExists(atPath: cached.path) {
            guard QLPreviewController.canPreview(cached as NSURL) else {
                downloadError = "当前设备暂不支持直接预览该格式附件"
                return
            }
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
            guard QLPreviewController.canPreview(url as NSURL) else {
                downloadError = "当前设备暂不支持直接预览该格式附件"
                return
            }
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

struct MaintainOrderMeta {
    let orderNo: String
    let plantName: String
    let orderTitle: String
    let statusCode: String
    let statusText: String
    let issuedAt: String
    let monthText: String
    let issuer: String
    let assignee: String
    let planWindow: String
    let finishedAt: String
    let remark: String

    init(order: GenericRow, fallbackPlant: String = "", entries: [GenericRow] = [], userDirectory: [String: String] = [:]) {
        let raw = order.raw
        let company = Net.dict(raw["company"])
        self.orderNo = order.id

        let resolvedPlant = Self.firstClean([
            Net.str(company, "name"),
            Net.str(raw, "companyName"),
            Net.str(raw, "unitName"),
            Net.str(raw, "bizName"),
            fallbackPlant,
            order.title.hasPrefix("记录 ") ? "" : order.title
        ])
        self.plantName = resolvedPlant.isEmpty ? "当前厂区" : resolvedPlant

        let rawTitle = Self.firstClean([
            Net.str(raw, "name"),
            Net.str(raw, "planName"),
            Net.str(raw, "maintenanceName"),
            Net.str(raw, "title"),
            Net.str(raw, "typeName"),
            Net.str(raw, "maintenanceTypeName")
        ])
        self.orderTitle = rawTitle

        let st = Self.firstClean([Net.str(raw, "status"), order.status])
        self.statusCode = st
        switch st {
        case "0": self.statusText = "待开始"
        case "1": self.statusText = "已开始"
        case "2": self.statusText = "处理中"
        case "3": self.statusText = "已完成"
        default:  self.statusText = (st.isEmpty || st.allSatisfy(\.isNumber)) ? "待确认" : st
        }

        let entryEarliest = entries
            .compactMap { Self.cleanStamp(Self.firstClean([Net.str($0.raw, "insdt"), Net.str($0.raw, "createTime"), Net.str($0.raw, "startDate")])) }
            .min() ?? ""
        let rawIssued = Self.cleanStamp(Self.firstClean([
            Net.str(raw, "insdt"),
            Net.str(raw, "createTime"),
            Net.str(raw, "createDt"),
            Net.str(raw, "createdDate"),
            Net.str(raw, "sendTime"),
            Net.str(raw, "issueTime"),
            Net.str(raw, "startDate"),
            Net.str(raw, "beginTime"),
            Net.str(raw, "begin_time")
        ])) ?? ""
        self.issuedAt = !rawIssued.isEmpty ? rawIssued : (!entryEarliest.isEmpty ? entryEarliest : (Self.dateFromOrderID(order.id) ?? ""))

        let rawMonth = Self.firstClean([
            Net.str(raw, "month"),
            Net.str(raw, "planMonth"),
            Net.str(raw, "yearMonth"),
            Net.str(raw, "maintenanceMonth")
        ])
        if !rawMonth.isEmpty {
            self.monthText = Self.formatMonth(rawMonth)
        } else if let derived = Self.deriveMonth(from: self.issuedAt) {
            self.monthText = derived
        } else {
            self.monthText = ""
        }

        let resolvedIssuer = WorkOrderIssuerInfo.resolve(
            dicts: [raw] + entries.map(\.raw),
            userDirectory: userDirectory,
            fallbackPerson: order.id.uppercased().hasPrefix("MM_") ? "系统维保计划下发" : ""
        )
        self.issuer = resolvedIssuer.person

        self.assignee = Self.firstClean([
            Net.str(raw, "maintenanceManName"),
            Net.str(raw, "solverName"),
            Net.str(raw, "handlerName"),
            Net.str(raw, "workerName"),
            Net.str(raw, "dutyUserName")
        ])

        let start = Self.cleanStamp(Self.firstClean([Net.str(raw, "startDate"), Net.str(raw, "beginTime")])) ?? ""
        let end = Self.cleanStamp(Self.firstClean([Net.str(raw, "plannedenddt"), Net.str(raw, "endDate"), Net.str(raw, "endTime")])) ?? ""
        if !start.isEmpty && !end.isEmpty {
            self.planWindow = "\(String(start.prefix(10))) 至 \(String(end.prefix(10)))"
        } else if !end.isEmpty {
            self.planWindow = "截止 " + end
        } else {
            self.planWindow = ""
        }

        self.finishedAt = Self.cleanStamp(Self.firstClean([
            Net.str(raw, "solvetime"),
            Net.str(raw, "actualFinishDate"),
            Net.str(raw, "finishTime")
        ])) ?? ""

        self.remark = Self.parseChecklist(Self.firstClean([
            Net.str(raw, "remark"),
            Net.str(raw, "remarks"),
            Net.str(raw, "describe"),
            Net.str(raw, "description"),
            Net.str(raw, "memo")
        ])).joined(separator: "；")
    }

    static func firstClean(_ values: [String]) -> String {
        for v in values {
            let cleaned = PlantReadingValue.clean(v)
            if !cleaned.isEmpty { return cleaned }
        }
        return ""
    }

    static func cleanStamp(_ raw: String) -> String? {
        let t = PlantReadingValue.clean(raw).replacingOccurrences(of: "T", with: " ")
        guard !t.isEmpty else { return nil }
        return t.count >= 16 ? String(t.prefix(16)) : t
    }

    private static let orderDateRegex = try? NSRegularExpression(
        pattern: #"(?:^|[-_])(20[2-9][0-9])(0[1-9]|1[0-2])(0[1-9]|[12][0-9]|3[01])(?:$|[-_])"#
    )

    private static func dateFromOrderID(_ id: String) -> String? {
        guard let regex = orderDateRegex,
              let match = regex.firstMatch(in: id, range: NSRange(id.startIndex..., in: id)),
              let yRange = Range(match.range(at: 1), in: id),
              let mRange = Range(match.range(at: 2), in: id),
              let dRange = Range(match.range(at: 3), in: id) else {
            return nil
        }
        return "\(id[yRange])-\(id[mRange])-\(id[dRange])"
    }

    private static func formatMonth(_ raw: String) -> String {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.contains("月") { return t }
        if let m = Int(t), (1...12).contains(m) { return "\(m)月" }
        let parts = t.split(separator: "-")
        if parts.count >= 2, let y = Int(parts[0]), let m = Int(parts[1]), (1...12).contains(m) {
            return "\(y)年\(m)月"
        }
        return t
    }

    private static func deriveMonth(from stamp: String) -> String? {
        let parts = stamp.prefix(10).split(separator: "-")
        guard parts.count >= 2, let y = Int(parts[0]), let m = Int(parts[1]), (1...12).contains(m) else {
            return nil
        }
        return "\(y)年\(m)月"
    }

    /// Splits backend comma/newline-concatenated maintenance standards cleanly and strips empty `,,,` artifacts.
    static func parseChecklist(_ raw: String) -> [String] {
        let trimmed = PlantReadingValue.clean(raw)
        guard !trimmed.isEmpty else { return [] }
        let junkChars = CharacterSet(charactersIn: ",，;；。、 \t\r\n")
        guard !trimmed.trimmingCharacters(in: junkChars).isEmpty else { return [] }

        var items: [String] = []
        var seen = Set<String>()
        for line in trimmed.components(separatedBy: .newlines) {
            for piece in line.components(separatedBy: ",") {
                let cleaned = piece.trimmingCharacters(in: CharacterSet(charactersIn: ", \t\r\n"))
                guard !cleaned.isEmpty,
                      !cleaned.trimmingCharacters(in: junkChars).isEmpty,
                      !["null", "<null>", "-", "--"].contains(cleaned.lowercased()) else {
                    continue
                }
                if seen.insert(cleaned).inserted {
                    items.append(cleaned)
                }
            }
        }
        return items
    }
}

struct MaintainDetailScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var userDirectory = UserDirectoryCache.shared
    let order: GenericRow
    @State private var entries: [GenericRow] = []
    @State private var loading = true
    @State private var hasLoaded = false
    @State private var error: String?
    @State private var showEntryForm = false
    @State private var editingEntry: GenericRow?
    @State private var statusFilter = 0 // 0 全部, 1 待保养, 2 已完成
    @State private var searchText = ""
    @State private var loadedOrderID = ""

    private var meta: MaintainOrderMeta {
        MaintainOrderMeta(order: order, fallbackPlant: app.unitName, entries: entries, userDirectory: userDirectory.namesByID)
    }

    private var doneCount: Int {
        entries.filter { Net.str($0.raw, "status") != "0" }.count
    }

    private var pendingCount: Int {
        entries.filter { Net.str($0.raw, "status") == "0" }.count
    }

    private var filteredEntries: [GenericRow] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return entries.filter { entry in
            let isPending = Net.str(entry.raw, "status") == "0"
            if statusFilter == 1 && !isPending { return false }
            if statusFilter == 2 && isPending { return false }
            guard !q.isEmpty else { return true }
            let device = entryDeviceName(entry)
            let content = Net.str(entry.raw, "problemcontent") + " " + Net.str(entry.raw, "problemresult")
            return device.localizedCaseInsensitiveContains(q) || content.localizedCaseInsensitiveContains(q)
        }
    }

    private func entryDeviceName(_ entry: GenericRow) -> String {
        MaintainOrderMeta.firstClean([
            Net.str(entry.raw, "equipmentNames"),
            Net.str(entry.raw, "equipmentName"),
            Net.str(Net.dict(entry.raw["equipment"]), "equipmentname"),
            entry.title.hasPrefix("记录 ") ? "" : entry.title
        ])
    }

    private func entryChecklist(_ entry: GenericRow) -> (requirements: [String], result: [String]) {
        let isPending = Net.str(entry.raw, "status") == "0"
        let contentItems = MaintainOrderMeta.parseChecklist(
            MaintainOrderMeta.firstClean([
                Net.str(entry.raw, "problemcontent"),
                Net.str(entry.raw, "maintenanceContent"),
                Net.str(entry.raw, "taskContent"),
                Net.str(entry.raw, "content")
            ])
        )
        let resultItems = MaintainOrderMeta.parseChecklist(Net.str(entry.raw, "problemresult"))
        if isPending {
            if !contentItems.isEmpty {
                return (contentItems, resultItems)
            }
            // Monthly schedule templates store maintenance checklist items inside `problemresult` while `problemcontent` is `,,,`.
            return (resultItems, [])
        }
        return (contentItems, resultItems)
    }

    private func statusColor(_ code: String) -> Color {
        switch code {
        case "1": return C.bar
        case "2": return C.warnOrange
        case "3": return C.okGreen
        default:  return C.sub
        }
    }

    var body: some View {
        let m = meta
        VStack(spacing: 0) {
            BlueHeader(title: "保养工单详情", back: { dismiss() })
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    // ── 工单总览卡片 ──
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            Text(m.plantName)
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundColor(C.text)
                            Spacer(minLength: 6)
                            StatusPill(text: m.statusText, color: statusColor(m.statusCode))
                        }

                        if !entries.isEmpty {
                            let ratio = Double(doneCount) / Double(max(1, entries.count))
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text("保养进度")
                                        .font(.caption.weight(.medium))
                                        .foregroundColor(C.sub)
                                    Spacer()
                                    Text(pendingCount == 0 ? "全部 \(entries.count) 项已完成" : "已完成 \(doneCount) / \(entries.count) 项 · 待保养 \(pendingCount) 项")
                                        .font(.caption.weight(.semibold))
                                        .monospacedDigit()
                                        .foregroundColor(pendingCount == 0 ? C.okGreen : C.bar)
                                }
                                GeometryReader { geo in
                                    ZStack(alignment: .leading) {
                                        Capsule().fill(Color(uiColor: .systemGray5))
                                        Capsule()
                                            .fill(pendingCount == 0 ? C.okGreen : C.bar)
                                            .frame(width: max(ratio > 0 ? 6 : 0, geo.size.width * CGFloat(ratio)))
                                    }
                                }
                                .frame(height: 5)
                            }
                            .padding(.vertical, 2)
                        }

                        Divider()

                        VStack(spacing: 8) {
                            infoRow("工单编号", m.orderNo, copyable: true)
                            if !m.orderTitle.isEmpty && m.orderTitle != m.plantName {
                                infoRow("工单名称", m.orderTitle)
                            }
                            infoRow("下发人", m.issuer.isEmpty ? "系统下发" : m.issuer)
                            infoRow("下发时间", m.issuedAt.isEmpty ? "—" : m.issuedAt)
                            if !m.monthText.isEmpty {
                                infoRow("保养月份", m.monthText)
                            }
                            if !m.planWindow.isEmpty {
                                infoRow("计划周期", m.planWindow)
                            }
                            if !m.assignee.isEmpty {
                                infoRow("责任人员", m.assignee)
                            }
                            if !m.finishedAt.isEmpty {
                                infoRow("完成时间", m.finishedAt)
                            }
                            if !m.remark.isEmpty {
                                infoRow("工单备注", m.remark)
                            }
                        }
                    }
                    .padding(14)
                    .elevatedCard(cornerRadius: 14, shadowRadius: 5)

                    // ── 明细筛选与搜索 ──
                    if !entries.isEmpty {
                        VStack(spacing: 8) {
                            HStack {
                                Text("保养明细（\(entries.count) 项）")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundColor(C.text)
                                Spacer()
                            }
                            if entries.count > 1 {
                                Picker("明细状态", selection: $statusFilter) {
                                    Text("全部(\(entries.count))").tag(0)
                                    Text("待保养(\(pendingCount))").tag(1)
                                    Text("已完成(\(doneCount))").tag(2)
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                                .onChange(of: statusFilter) { _ in Haptics.selection() }
                            }
                            if entries.count >= 4 {
                                HStack(spacing: 8) {
                                    Image(systemName: "magnifyingglass")
                                        .font(.footnote)
                                        .foregroundColor(C.sub)
                                    TextField("搜索保养设备或内容", text: $searchText)
                                        .font(.system(size: 14.5))
                                        .submitLabel(.search)
                                    if !searchText.isEmpty {
                                        Button { searchText = "" } label: {
                                            Image(systemName: "xmark.circle.fill")
                                                .foregroundColor(C.sub)
                                                .frame(width: 32, height: 32)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel("清除搜索")
                                    }
                                }
                                .padding(.leading, 12)
                                .padding(.trailing, searchText.isEmpty ? 12 : 4)
                                .frame(height: 36)
                                .adaptiveSearchField()
                            }
                        }
                    }

                    // ── 保养设备明细卡片 ──
                    if loading && !hasLoaded && entries.isEmpty {
                        WorkOrderSkeletonList(count: 3, horizontalPadding: 0, topPadding: 0)
                    } else if let error, entries.isEmpty {
                        VStack(spacing: 8) {
                            Text(error).font(.footnote).foregroundColor(C.sub).multilineTextAlignment(.center)
                            Button("重试") { Task { await load() } }
                                .buttonStyle(.bordered)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                    } else if filteredEntries.isEmpty {
                        EmptyHint(text: entries.isEmpty ? "暂无保养明细" : "当前筛选条件下暂无保养项")
                    } else {
                        if let error {
                            Text(error).font(.footnote).foregroundColor(C.dangerRed)
                        }
                        LazyVStack(spacing: 10) {
                            ForEach(filteredEntries) { entry in
                                maintainEntryCard(entry)
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
            }
            .softScrollEdges(.vertical)
            .dismissKeyboardOnDrag()
            .refreshable { await load() }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                workOrderSubmit("新增保养明细", busy: false) {
                    showEntryForm = true
                }
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .task(id: order.id) {
            Task { await userDirectory.ensureLoaded() }
            if hasLoaded && loadedOrderID == order.id && error == nil { return }
            loadedOrderID = order.id
            await load()
        }
        .push(isPresented: $showEntryForm) {
            MaintainFillScreen(maintenanceId: order.id) { Task { await load() } }
        }
        .push(item: $editingEntry) { entry in
            let parsed = entryChecklist(entry)
            MaintainResultScreen(
                maintenanceID: order.id,
                entryID: entry.id,
                equipmentName: entryDeviceName(entry),
                checklist: parsed.requirements
            ) { Task { await load() } }
        }
    }

    private func infoRow(_ label: String, _ value: String, copyable: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .font(.system(size: 13.5))
                .foregroundColor(C.sub)
                .frame(width: 68, alignment: .leading)
            Text(value.isEmpty ? "—" : value)
                .font(.system(size: 14).monospacedDigit())
                .foregroundColor(C.bodyText)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            if copyable && !value.isEmpty {
                Button {
                    UIPasteboard.general.string = value
                    Haptics.light()
                    app.show("工单编号已复制")
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.caption)
                        .foregroundColor(C.sub)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("复制工单编号")
            }
        }
    }

    private func maintainEntryCard(_ entry: GenericRow) -> some View {
        let device = entryDeviceName(entry)
        let isPending = Net.str(entry.raw, "status") == "0"
        let parsed = entryChecklist(entry)
        let sectionName = MaintainOrderMeta.firstClean([
            Net.str(entry.raw, "processSectionName"),
            Net.str(entry.raw, "pSectionName"),
            Net.str(entry.raw, "equipmentCode")
        ])
        let worker = MaintainOrderMeta.firstClean([
            Net.str(entry.raw, "maintenanceManName"),
            Net.str(entry.raw, "solverName"),
            Net.str(Net.dict(entry.raw["user"]), "caption")
        ])
        let issued = MaintainOrderMeta.cleanStamp(MaintainOrderMeta.firstClean([
            Net.str(entry.raw, "insdt"),
            Net.str(entry.raw, "startDate")
        ])) ?? ""
        let due = MaintainOrderMeta.cleanStamp(Net.str(entry.raw, "plannedenddt")) ?? ""
        let finished = MaintainOrderMeta.cleanStamp(MaintainOrderMeta.firstClean([
            Net.str(entry.raw, "solvetime"),
            Net.str(entry.raw, "actualFinishDate")
        ])) ?? ""
        let planMoney = PlantReadingValue.clean(Net.str(entry.raw, "planMoney"))

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(device.isEmpty ? "设备保养项" : device)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(C.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                StatusPill(
                    text: isPending ? "待保养" : "已完成",
                    color: isPending ? C.warnOrange : C.okGreen
                )
            }

            if !sectionName.isEmpty || !worker.isEmpty || !issued.isEmpty || !due.isEmpty || (!planMoney.isEmpty && planMoney != "0") {
                VStack(alignment: .leading, spacing: 4) {
                    if !sectionName.isEmpty || !worker.isEmpty {
                        HStack(spacing: 12) {
                            if !sectionName.isEmpty {
                                Label(sectionName, systemImage: "mappin.and.ellipse")
                            }
                            if !worker.isEmpty {
                                Label("保养人 " + worker, systemImage: "person")
                            }
                        }
                    }
                    if !issued.isEmpty || !due.isEmpty {
                        HStack(spacing: 12) {
                            if !issued.isEmpty {
                                Label("下发 " + issued, systemImage: "clock")
                                    .monospacedDigit()
                            }
                            if !due.isEmpty {
                                Label("截止 " + String(due.prefix(10)), systemImage: "calendar")
                                    .monospacedDigit()
                            }
                        }
                    }
                    if !planMoney.isEmpty && planMoney != "0" {
                        Label("计划费用 ¥" + planMoney, systemImage: "yensign.circle")
                            .monospacedDigit()
                    }
                }
                .font(.caption)
                .foregroundColor(C.sub)
            }

            if !parsed.requirements.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("保养内容")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(C.sub)
                    ForEach(Array(parsed.requirements.enumerated()), id: \.offset) { idx, item in
                        HStack(alignment: .top, spacing: 7) {
                            Text("\(idx + 1)")
                                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                .foregroundColor(C.bar)
                                .frame(width: 18, height: 18)
                                .background(C.bar.opacity(0.12), in: Circle())
                                .padding(.top, 1)
                            Text(item)
                                .font(.system(size: 14))
                                .foregroundColor(C.bodyText)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(10)
                .background(C.cardBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            if !parsed.result.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Image(systemName: isPending ? "info.circle" : "checkmark.seal.fill")
                            .font(.caption)
                            .foregroundColor(isPending ? C.sub : C.okGreen)
                        Text(isPending ? "参考说明" : "保养结果")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(isPending ? C.sub : C.okGreen)
                        Spacer()
                        if !finished.isEmpty {
                            Text(finished)
                                .font(.caption2.monospacedDigit())
                                .foregroundColor(C.sub)
                        }
                    }
                    Text(parsed.result.joined(separator: "\n"))
                        .font(.system(size: 14))
                        .foregroundColor(C.bodyText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .background((isPending ? C.cardBg : C.okGreen.opacity(0.10)),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else if !finished.isEmpty {
                Label("完成时间：" + finished, systemImage: "checkmark.circle")
                    .font(.caption.monospacedDigit())
                    .foregroundColor(C.okGreen)
            }

            if isPending, !Net.str(entry.raw, "id").isEmpty {
                HStack {
                    Spacer()
                    Button {
                        editingEntry = entry
                    } label: {
                        Label("填写保养结果", systemImage: "square.and.pencil")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(C.bar, in: Capsule())
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                }
                .padding(.top, 2)
            }
        }
        .padding(13)
        .elevatedCard(cornerRadius: 14, shadowRadius: 5)
    }

    private func load() async {
        loading = true
        error = nil
        defer { loading = false }
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_Equipment/maintenance/getListMaintenanceDetail.do",
                ["maintenanceId": order.id, "page": "1", "rows": "100", "sort": "insdt", "order": "desc"])
            let payload = Net.dict(raw)
            guard let rows = Net.objectRows(payload["rows"] ?? Net.dict(payload["result"])["rows"]) else {
                throw APIError.message(Net.message(raw, fallback: "后台未返回保养明细"))
            }
            try Task.checkCancellation()
            entries = rows.enumerated().map { GenericRow.from($0.element, index: $0.offset) }
            hasLoaded = true
            userDirectory.learn(from: [order.raw] + rows)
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
    var equipmentName: String = ""
    var checklist: [String] = []
    let onSaved: () -> Void
    @State private var result = ""
    @State private var completed = Date()
    @State private var busy = false
    @State private var error: String?

    private let quickTemplates = [
        "已按保养标准完成全部检查与维护，设备运行正常。",
        "已完成清洁除尘、接线紧固及绝缘检测，无异常。",
        "已完成润滑与机封检查，设备运行平稳无渗漏。"
    ]

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "填写保养结果", back: { if !busy { dismiss() } })
            Form {
                if !equipmentName.isEmpty || !checklist.isEmpty {
                    Section("保养设备与标准") {
                        if !equipmentName.isEmpty {
                            workOrderValue("设备名称", equipmentName)
                        }
                        ForEach(Array(checklist.enumerated()), id: \.offset) { idx, item in
                            HStack(alignment: .top, spacing: 6) {
                                Text("\(idx + 1).")
                                    .font(.footnote.weight(.semibold).monospacedDigit())
                                    .foregroundColor(C.bar)
                                Text(item)
                                    .font(.footnote)
                                    .foregroundColor(C.bodyText)
                            }
                        }
                    }
                }
                Section("完成情况") {
                    LabeledContentRow("完成时间") {
                        BusinessDateButton(title: "完成时间", date: completed, includesTime: true,
                                           invalidMessage: "完成时间不能晚于现在", isValid: { $0 <= Date() }) { completed = $0 }
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(quickTemplates, id: \.self) { tpl in
                                Button {
                                    Haptics.selection()
                                    result = tpl
                                } label: {
                                    Text("\(tpl.prefix(12))…")
                                        .font(.caption.weight(.medium))
                                        .foregroundColor(C.bar)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(C.bar.opacity(0.10), in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    ZStack(alignment: .topLeading) {
                        TextEditor(text: $result)
                            .frame(minHeight: 100)
                            .hideScrollBackground()
                            .accessibilityLabel("保养结果")
                        if result.isEmpty {
                            Text("请填写本次保养实施情况、检测数据或更换耗材说明…")
                                .font(.subheadline)
                                .foregroundStyle(.tertiary)
                                .padding(.top, 8)
                                .padding(.leading, 5)
                                .allowsHitTesting(false)
                        }
                    }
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
        .hideSystemNavBar()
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
                        BusinessDateButton(title: "开始时间", date: start, includesTime: true) { start = $0 }
                    }
                    LabeledContentRow("预计完成") {
                        BusinessDateButton(title: "预计完成时间", date: end, includesTime: true,
                                           invalidMessage: "预计完成时间不能早于开始时间", isValid: { $0 >= start }) { end = $0 }
                    }
                    Button { chooseEquipment = true } label: {
                        HStack(spacing: 6) {
                            Text("保养设备").foregroundStyle(.primary)
                            Spacer()
                            Text(equipment?.name ?? "请选择")
                                .foregroundColor(equipment != nil ? C.text : C.sub)
                                .lineLimit(1)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    Button { chooseStaff = true } label: {
                        HStack(spacing: 6) {
                            Text("保养人员").foregroundStyle(.primary)
                            Spacer()
                            Text(staff.isEmpty ? "请选择" : staff.map(\.name).joined(separator: "、"))
                                .foregroundColor(staff.isEmpty ? C.sub : C.text)
                                .lineLimit(1)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    TextField("计划费用（元）", text: $cost).keyboardType(.decimalPad)
                }
                Section("工作要求") {
                    ZStack(alignment: .topLeading) {
                        TextEditor(text: $instructions)
                            .frame(minHeight: 96)
                            .hideScrollBackground()
                            .accessibilityLabel("工作要求")
                        if instructions.isEmpty {
                            Text("请填写具体保养工作要求")
                                .foregroundStyle(.secondary)
                                .padding(.top, 8)
                                .padding(.leading, 5)
                                .allowsHitTesting(false)
                        }
                    }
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
        .hideSystemNavBar()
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
        guard let parsedAmount = Decimal(string: amount.isEmpty ? "0" : amount, locale: Locale(identifier: "en_US_POSIX")),
              parsedAmount >= 0 else {
            error = "请输入有效的计划费用"
            return
        }
        let normalizedAmount = amount.isEmpty ? "" : NSDecimalNumber(decimal: parsedAmount).stringValue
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
                 "planMoney": normalizedAmount, "problemcontent": instructions.trimmingCharacters(in: .whitespacesAndNewlines)])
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
