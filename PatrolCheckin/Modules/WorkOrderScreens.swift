import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct FaultDetailScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var userDirectory = UserDirectoryCache.shared
    @StateObject private var mediaPresenter = WorkOrderMediaPresenter()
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
    @State private var confirmDiscard = false
    @State private var busy = false
    @State private var message: String?

    private var hasDraftInput: Bool {
        !cost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || fault != nil
    }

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
            BlueHeader(title: "异常详情", back: {
                guard !busy else { return }
                if hasDraftInput { confirmDiscard = true } else { dismiss() }
            })
            Form {
                Section("上报信息") {
                    workOrderValue("所属厂区", unitText)
                    workOrderValue("工艺段", sectionText)
                    workOrderValue("上报人", issuerInfo.person)
                    workOrderValue("上报时间", issuerInfo.time)
                    let elapsed = WorkOrderIssuerInfo.elapsedDurationText(from: issuerInfo.time)
                    if !elapsed.isEmpty { workOrderValue("已等待时长", elapsed) }
                    workOrderValue("故障设备", deviceText)
                    Text(report.title).textSelection(.enabled)
                    let remark = PlantReadingValue.clean(Net.str(report.raw, "remark"))
                    if !remark.isEmpty { workOrderValue("备注", remark) }
                }
                .listRowBackground(C.surface)
                WorkOrderAttachments(masterID: report.id, abnormal: true, mayDelete: mayDeleteAttachments)
                Section("生成缺陷") {
                    Button { activeSheet = .fault } label: {
                        HStack(spacing: 6) {
                            Text("故障库")
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                            Spacer(minLength: 4)
                            Text(fault?.name ?? "选填")
                                .foregroundColor(fault != nil ? C.text : C.sub)
                                .lineLimit(1)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    if fault != nil {
                        Button("清除故障条目", role: .destructive) { fault = nil }
                    }
                    StableFormPickerRow(
                        title: "处理方式",
                        valueText: methods.indices.contains(handling) ? methods[handling] : "请选择",
                        items: methods.indices.map { idx in
                            StablePopoverMenuItem(id: String(idx), title: methods[idx], isSelected: idx == handling)
                        }
                    ) { raw in
                        if let idx = Int(raw), methods.indices.contains(idx) {
                            handling = idx
                        }
                    }
                    LabeledContentRow("计划完成日期") {
                        BusinessDateButton(title: "计划完成日期", date: due) { due = $0 }
                    }
                    LabeledContentRow("计划费用（元）") {
                        TextField("0", text: $cost).keyboardType(.decimalPad)
                    }
                    Button { activeSheet = .solver } label: {
                        HStack(spacing: 6) {
                            Text("接收人")
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                            Spacer(minLength: 4)
                            Text(solver?.name ?? "选择接收人")
                                .foregroundColor(solver != nil ? C.text : C.sub)
                                .lineLimit(1)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    if chosenSolver != nil, app.currentUserOption != nil {
                        Button("选本人") { chosenSolver = nil }
                    }
                }
                .listRowBackground(C.surface)
                .disabled(busy)
            }
            .hideScrollBackground()
            .background(C.bg)
            .compactFormTopPadding(8)
            .dismissKeyboardOnDrag()
            .adaptiveBottomSubmitBar {
                WorkOrderSubmitBar(
                    title: "生成缺陷",
                    busy: busy,
                    busyTitle: "生成中…",
                    disabled: solver == nil || busy,
                    notice: message,
                    noticeIsError: true
                ) {
                    UIApplication.shared.endEditing()
                    Task { await createDefect() }
                }
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .workOrderMediaHost(mediaPresenter)
        .navigationPopGuard(disableEdgePop: busy || hasDraftInput)
        .task {
            userDirectory.learn(from: [report.raw])
            await userDirectory.ensureLoaded()
        }
        .push(item: $activeSheet) { sheet in
            switch sheet {
            case .solver:
                UserPickerScreen(multiple: false, preselected: solver.map { [$0] } ?? [], unitOverride: reportUnitID) { chosenSolver = $0.first }
            case .fault:
                FaultLibraryPicker(selectedID: fault?.id) { fault = $0 }
            }
        }
        .background {
            Color.clear.alert("放弃未保存内容？", isPresented: $confirmDiscard) {
                Button("继续编辑", role: .cancel) {}
                Button("放弃", role: .destructive) { dismiss() }
            } message: {
                Text("当前已填写的缺陷生成信息尚未提交，返回将丢失这些内容。")
            }
        }
    }

    private var reportUnitID: String {
        firstValue(
            Net.str(Net.dict(report.raw["unit"]), "id"),
            Net.str(Net.dict(report.raw["company"]), "id"),
            Net.str(report.raw, "unitId"),
            Net.str(report.raw, "companyid"),
            app.unit,
            Net.shared.bizid
        )
    }

    private func createDefect() async {
        guard !busy, let solver, !solver.id.isEmpty else { return }
        let amount = cost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsedAmount = parseNonNegativeDecimal(amount) else {
            Haptics.warning()
            message = "请输入有效的计划费用"
            return
        }
        let normalizedPlanMoney = amount.isEmpty ? "0" : NSDecimalNumber(decimal: parsedAmount).stringValue
        busy = true
        message = nil
        defer { busy = false }
        let company = reportUnitID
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
            FaultStore.invalidateDiskCache(tabs: [.abnormity, .repairTask, .maintainTask, .dispose], unit: company)
            app.faultListRevision += 1
            app.show("缺陷已生成")
            onChanged()
            dismiss()
        } catch {
            Haptics.error()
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

@MainActor
final class FaultAuditDetailCache {
    static let shared = FaultAuditDetailCache()
    private struct Entry {
        var detail: [String: Any]
        var flow: [WorkOrderFlowEntry]
        var routesByDecision: [Bool: [[String: Any]]]
        var fetchedAt: Date
    }
    private struct RawBox: @unchecked Sendable { let value: Any }
    private var entries: [String: Entry] = [:]
    private let ttl: TimeInterval = 60
    private let diskTTL: TimeInterval = 24 * 3600

    private func key(orderID: String, audit: Bool) -> String {
        "\(Net.server)|\(Net.shared.userid)|\(audit ? "a" : "h")|\(orderID)"
    }

    private func diskKey(orderID: String, audit: Bool) -> String {
        "fault_audit_detail_v1|\(audit ? "a" : "h")|\(orderID)"
    }

    func get(orderID: String, audit: Bool) -> (detail: [String: Any], flow: [WorkOrderFlowEntry], routesByDecision: [Bool: [[String: Any]]], isFresh: Bool)? {
        guard !orderID.isEmpty, let entry = entries[key(orderID: orderID, audit: audit)] else { return nil }
        let age = Date().timeIntervalSince(entry.fetchedAt)
        guard age < 600 else {
            entries.removeValue(forKey: key(orderID: orderID, audit: audit))
            return nil
        }
        return (entry.detail, entry.flow, entry.routesByDecision, age < ttl)
    }

    func loadFromDisk(orderID: String, audit: Bool) async -> (detail: [String: Any], flow: [WorkOrderFlowEntry], isFresh: Bool)? {
        guard !orderID.isEmpty else { return nil }
        let ns = DiskSWRCache.currentNamespace()
        guard let hit = await DiskSWRCache.shared.loadRawData(
            namespace: ns,
            key: diskKey(orderID: orderID, audit: audit),
            freshTTL: ttl,
            maxStaleTTL: diskTTL
        ) else { return nil }
        let parsed: RawBox? = await Task.detached(priority: .userInitiated) {
            guard let obj = try? JSONSerialization.jsonObject(with: hit.value) as? [String: Any],
                  !Net.dict(obj["maintenanceDetail"]).isEmpty else { return nil }
            return RawBox(value: obj)
        }.value
        guard let dict = parsed?.value as? [String: Any] else { return nil }
        let flow = WorkOrderFlowEntry.decode(dict)
        return (dict, flow, hit.isFresh)
    }

    func set(detail: [String: Any], flow: [WorkOrderFlowEntry], routesByDecision: [Bool: [[String: Any]]] = [:], orderID: String, audit: Bool) {
        guard !orderID.isEmpty, !detail.isEmpty else { return }
        let k = key(orderID: orderID, audit: audit)
        let mergedRoutes = entries[k]?.routesByDecision.merging(routesByDecision) { _, new in new } ?? routesByDecision
        if entries.count >= 16, let oldest = entries.min(by: { $0.value.fetchedAt < $1.value.fetchedAt })?.key {
            entries.removeValue(forKey: oldest)
        }
        entries[k] = Entry(detail: detail, flow: flow, routesByDecision: mergedRoutes, fetchedAt: Date())
        let ns = DiskSWRCache.currentNamespace()
        let dk = diskKey(orderID: orderID, audit: audit)
        let box = RawBox(value: detail)
        Task.detached(priority: .utility) {
            guard JSONSerialization.isValidJSONObject(box.value),
                  let data = try? JSONSerialization.data(withJSONObject: box.value) else { return }
            DiskSWRCache.shared.saveRawData(data, namespace: ns, key: dk)
        }
    }

    func updateFlow(_ flow: [WorkOrderFlowEntry], orderID: String, audit: Bool) {
        guard !orderID.isEmpty, !flow.isEmpty else { return }
        let k = key(orderID: orderID, audit: audit)
        if var existing = entries[k] {
            existing.flow = flow
            entries[k] = existing
        }
    }

    func updateRoutes(_ routes: [[String: Any]], decision: Bool, orderID: String, audit: Bool) {
        guard !orderID.isEmpty, !routes.isEmpty else { return }
        let k = key(orderID: orderID, audit: audit)
        if var existing = entries[k] {
            existing.routesByDecision[decision] = routes
            entries[k] = existing
        }
    }

    func invalidate(orderID: String) {
        guard !orderID.isEmpty else { return }
        let ns = DiskSWRCache.currentNamespace()
        entries.removeValue(forKey: key(orderID: orderID, audit: true))
        entries.removeValue(forKey: key(orderID: orderID, audit: false))
        DiskSWRCache.shared.remove(namespace: ns, key: diskKey(orderID: orderID, audit: true))
        DiskSWRCache.shared.remove(namespace: ns, key: diskKey(orderID: orderID, audit: false))
    }

    func clear() {
        entries.removeAll()
    }
}

@MainActor
final class WorkOrderAttachmentListCache {
    static let shared = WorkOrderAttachmentListCache()
    struct StoredAttachment: Codable {
        let id: String
        let filename: String
        let filepath: String
        let serverKey: String?

        init(file: FlowFileItem, serverKey: String?) {
            self.id = file.id
            self.filename = file.filename
            self.filepath = file.filepath
            self.serverKey = serverKey
        }

        var file: FlowFileItem {
            FlowFileItem(id: id, filename: filename, filepath: filepath)
        }
    }
    private struct Entry {
        let items: [StoredAttachment]
        let fetchedAt: Date
    }
    private var entries: [String: Entry] = [:]
    private let ttl: TimeInterval = 45
    private let diskTTL: TimeInterval = 24 * 3600

    private func key(masterID: String, namespace: String) -> String {
        "\(Net.server)|\(Net.shared.userid)|\(namespace)|\(masterID)"
    }

    private func diskKey(masterID: String, namespace: String) -> String {
        "wo_files_v1|\(namespace)|\(masterID)"
    }

    func get(masterID: String, namespace: String) -> (items: [StoredAttachment], isFresh: Bool)? {
        guard !masterID.isEmpty, let entry = entries[key(masterID: masterID, namespace: namespace)] else { return nil }
        let age = Date().timeIntervalSince(entry.fetchedAt)
        guard age < 600 else {
            entries.removeValue(forKey: key(masterID: masterID, namespace: namespace))
            return nil
        }
        return (entry.items, age < ttl)
    }

    func loadFromDisk(masterID: String, namespace: String) async -> (items: [StoredAttachment], isFresh: Bool)? {
        guard !masterID.isEmpty else { return nil }
        let ns = DiskSWRCache.currentNamespace()
        guard let hit = await DiskSWRCache.shared.load(
            [StoredAttachment].self,
            namespace: ns,
            key: diskKey(masterID: masterID, namespace: namespace),
            freshTTL: ttl,
            maxStaleTTL: diskTTL
        ) else { return nil }
        return (hit.value, hit.isFresh)
    }

    func set(_ items: [StoredAttachment], masterID: String, namespace: String) {
        guard !masterID.isEmpty else { return }
        if entries.count >= 32, let oldest = entries.min(by: { $0.value.fetchedAt < $1.value.fetchedAt })?.key {
            entries.removeValue(forKey: oldest)
        }
        entries[key(masterID: masterID, namespace: namespace)] = Entry(items: items, fetchedAt: Date())
        DiskSWRCache.shared.save(items, namespace: DiskSWRCache.currentNamespace(), key: diskKey(masterID: masterID, namespace: namespace))
    }

    func invalidate(masterID: String, namespace: String) {
        entries.removeValue(forKey: key(masterID: masterID, namespace: namespace))
        DiskSWRCache.shared.remove(namespace: DiskSWRCache.currentNamespace(), key: diskKey(masterID: masterID, namespace: namespace))
    }

    func clear() {
        entries.removeAll()
    }
}

struct FaultAuditScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var userDirectory = UserDirectoryCache.shared
    @StateObject private var mediaPresenter = WorkOrderMediaPresenter()
    let order: GenericRow
    let title: String
    let onChanged: () -> Void
    var onClaimed: (() -> Void)? = nil

    @State private var detail: [String: Any] = [:]
    @State private var loading = true
    @State private var loadRequestID = UUID()
    @State private var inFlightRoutePrefetch: (decision: Bool, task: Task<[[String: Any]]?, Never>)? = nil
    @State private var busy = false
    @State private var confirmDiscard = false
    @State private var claimedBy = ""
    @State private var loadError: String?
    @State private var actionError: String?
    @State private var pendingTransfer: FormOption?
    @State private var transfer: FormOption?
    @State private var routeOptions: [[String: Any]] = []
    @State private var cachedRoutesByDecision: [Bool: [[String: Any]]] = [:]
    @State private var lastLoadedRouteKey = ""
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
    @State private var activeUserPicker: UserPickerTarget?
    @State private var showPhotoLibrary = false
    @State private var showCamera = false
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
    private enum HandleRoute: String, Identifiable {
        case parts, repairItems
        var id: Self { self }
    }

    @State private var activeHandleRoute: HandleRoute?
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

    private enum UserPickerTarget: String, Identifiable {
        case transfer, handler
        var id: Self { self }
    }

    private var hasDraftInput: Bool {
        !outcome.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !materials.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !opinion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !evaluationOpinion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !actualCost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !attachments.isEmpty
            || !photos.isEmpty
            || staffRating > 0
            || resultRating > 0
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
    private var routeRequest: String? { showsForm && mayEdit ? "\(passed)|\(isMine)" : nil }
    private var workflow: [String: Any] { Net.dict(detail[audit ? "businessUnitAudit" : "businessUnitHandle"]) }
    private var recordID: String {
        let fromDetail = Net.str(Net.dict(detail["maintenanceDetail"]), "id")
        if !fromDetail.isEmpty { return fromDetail }
        let fromEntity = Net.str(Net.dict(order.raw["businessEntity"]), "id")
        if !fromEntity.isEmpty { return fromEntity }
        return Net.str(order.raw, "businessId")
    }
    private var orderUnitID: String {
        let record = Net.dict(detail["maintenanceDetail"])
        let entity = Net.dict(order.raw["businessEntity"])
        let candidates = [
            Net.str(Net.dict(record["unit"]), "id"), Net.str(Net.dict(record["company"]), "id"),
            Net.str(record, "unitId"), Net.str(record, "companyid"), Net.str(record, "companyId"),
            Net.str(Net.dict(entity["unit"]), "id"), Net.str(Net.dict(entity["company"]), "id"),
            Net.str(entity, "unitId"), Net.str(entity, "companyid"), Net.str(entity, "companyId"),
            app.unit
        ]
        return candidates.first { !PlantReadingValue.clean($0).isEmpty } ?? app.unit
    }
    private var linkedAbnormalID: String {
        let record = Net.dict(detail["maintenanceDetail"])
        let entity = Net.dict(order.raw["businessEntity"])
        let nestedAbnormal = Net.dict(record["abnormity"]).isEmpty
            ? (Net.dict(detail["abnormity"]).isEmpty ? Net.dict(entity["abnormity"]) : Net.dict(detail["abnormity"]))
            : Net.dict(record["abnormity"])
        let candidates = [
            Net.str(record, "abnormityId"), Net.str(record, "abnormalId"),
            Net.str(detail, "abnormityId"), Net.str(detail, "abnormalId"),
            Net.str(entity, "abnormityId"), Net.str(entity, "abnormalId"),
            Net.str(nestedAbnormal, "id")
        ]
        return candidates.first { !PlantReadingValue.clean($0).isEmpty } ?? ""
    }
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
            BlueHeader(title: title, back: {
                guard !busy else { return }
                if hasDraftInput { confirmDiscard = true } else { dismiss() }
            })
            Form {
                summary
                if loading {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("正在读取工单…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 6)
                    }
                    .listRowBackground(C.surface)
                }
                if let loadError {
                    Section {
                        Text(loadError).foregroundStyle(.secondary)
                        Button("重试") { Task { await load() } }
                    }
                    .listRowBackground(C.surface)
                }
                WorkOrderAttachments(masterID: order.id, abnormal: false, title: "当前工单附件")
                if !linkedAbnormalID.isEmpty {
                    WorkOrderAttachments(masterID: linkedAbnormalID, abnormal: true, title: "原异常上报附件")
                }
                if showsForm && mayEdit {
                    workflowForm.disabled(busy)
                    if isMine && node == .commonHandle {
                        Section("关联登记") {
                            Button { activeHandleRoute = .parts } label: {
                                HStack {
                                    Label("设备备件", systemImage: "wrench.and.screwdriver")
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            if !recordID.isEmpty {
                                Button { activeHandleRoute = .repairItems } label: {
                                    HStack {
                                        let repairItemIcon: String = {
                                        if #available(iOS 16.0, *) { return "checklist" }
                                        return "list.bullet.rectangle"
                                    }()
                                    Label("故障部件登记", systemImage: repairItemIcon)
                                            .foregroundStyle(.primary)
                                        Spacer()
                                        Image(systemName: "chevron.right")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                            }
                        }
                        .listRowBackground(C.surface)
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
                    .listRowBackground(C.surface)
                }
            }
            .hideScrollBackground()
            .background(C.bg)
            .compactFormTopPadding(8)
            .adaptiveBottomSubmitBar {
                if showsForm && mayEdit { workflowSubmitBar }
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .dismissKeyboardOnDrag()
        .workOrderMediaHost(mediaPresenter)
        .navigationPopGuard(disableEdgePop: busy || hasDraftInput)
        .task(id: order.id) {
            Task { await userDirectory.ensureLoaded() }
            if loadedOrderID == order.id && !detail.isEmpty { return }
            loadedOrderID = order.id
            await load()
        }
        .task(id: routeRequest) {
            guard let reqKey = routeRequest else { return }
            if lastLoadedRouteKey == reqKey && !routeOptions.isEmpty && routeError == nil { return }
            await readRoutes()
            if !Task.isCancelled && routeError == nil && !routeOptions.isEmpty {
                lastLoadedRouteKey = reqKey
            }
        }
        .task(id: "\(recordID)|\(loading)") {
            guard !recordID.isEmpty, flow.isEmpty else { return }
            // 非审核节点先等主详情（已携带 businessUnitRecords）返回后再按需补查，杜绝冗余双发 showMaintenanceDetailView.do
            if !audit && loading { return }
            await loadFlow()
        }
        .push(item: $activeUserPicker) { target in
            switch target {
            case .transfer:
                UserPickerScreen(multiple: false, unitOverride: orderUnitID) { pendingTransfer = $0.first }
            case .handler:
                UserPickerScreen(multiple: false, preselected: handler.map { [$0] } ?? [], unitOverride: orderUnitID) {
                    selectedHandler = $0.first
                }
            }
        }
        .onChange(of: activeUserPicker == nil) { isNil in
            if isNil, let chosen = pendingTransfer {
                pendingTransfer = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) {
                    transfer = chosen
                }
            }
        }
        .background {
            Color.clear.sheet(isPresented: $showPhotoLibrary, onDismiss: {
                photoSheetDismissed = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                    presentPendingReviewIfReady()
                }
            }) {
                OrderedPhotoLibraryPicker(
                    selectionLimit: 18,
                    quality: 0.75,
                    onStartImport: { count in importingPhotoCount = count },
                    onComplete: { imported in
                        importingPhotoCount = 0
                        handleImportedBatch(imported)
                    }
                )
            }
        }
        .background {
            Color.clear.fullScreenCover(isPresented: $showCamera, onDismiss: {
                photoSheetDismissed = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                    presentPendingReviewIfReady()
                }
            }) {
                SingleCameraDraftPicker(
                    quality: 0.75,
                    onStartImport: { importingPhotoCount = 1 },
                    onComplete: { draft in
                        importingPhotoCount = 0
                        if let draft { handleImportedBatch([draft]) }
                    }
                )
                .ignoresSafeArea()
            }
        }
        .background {
            Color.clear.fullScreenCover(item: $reviewPresentation, onDismiss: {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                    presentPendingReviewIfReady()
                }
            }) { presentation in
                let detailRecord = Net.dict(detail["maintenanceDetail"])
                let entityRecord = Net.dict(order.raw["businessEntity"])
                let sectionDict = Net.dict(detailRecord["processSection"]).isEmpty
                    ? Net.dict(entityRecord["processSection"])
                    : Net.dict(detailRecord["processSection"])
                var seenWorkOrderCtx = Set<String>()
                let workOrderCtx = [
                    order.title,
                    Net.str(detailRecord, "equipmentNames"),
                    Net.str(detailRecord, "equipmentName"),
                    Net.str(entityRecord, "equipmentNames"),
                    Net.str(sectionDict, "sname"),
                    Net.str(sectionDict, "name"),
                    Net.str(detailRecord, "problemcontent"),
                    Net.str(detailRecord, "contents"),
                    Net.str(detailRecord, "content"),
                    Net.str(entityRecord, "problemcontent"),
                    Net.str(entityRecord, "contents"),
                    title
                ].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                 .filter { !$0.isEmpty && seenWorkOrderCtx.insert($0).inserted }
                 .joined(separator: " ")
                WeChatPhotoReviewSheet(
                    mode: presentation.mode,
                    drafts: presentation.drafts,
                    initialIndex: presentation.initialIndex,
                    lockedIDs: uploadedPhotoIDs,
                    confirmTitle: presentation.mode == .confirmBatch ? "使用" : "完成",
                    orderContext: workOrderCtx,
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
        }
        .push(item: $activeHandleRoute) { route in
            switch route {
            case .parts:
                WorkOrderPartsScreen(unitOverride: orderUnitID)
            case .repairItems:
                WorkOrderRepairItemsScreen(recordID: recordID)
            }
        }
        .background {
            Color.clear.fileImporter(isPresented: $importingAttachments, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                switch result {
                case .success(let files):
                    for file in files where !attachments.contains(where: { $0.url == file }) {
                        attachments.append(PendingAttachment(url: file))
                    }
                case .failure(let error): actionError = error.localizedDescription
                }
            }
        }
        .background {
            Color.clear.alert(item: $transfer) { person in
                Alert(title: Text("转派工单"), message: Text("将工单转派给\(person.name)"),
                      primaryButton: .default(Text("确认转派")) { Task { await act(receiver: person) } },
                      secondaryButton: .cancel())
            }
        }
        .background {
            Color.clear.alert("放弃未提交的工单内容？", isPresented: $confirmDiscard) {
                Button("继续编辑", role: .cancel) {}
                Button("放弃", role: .destructive) { dismiss() }
            } message: {
                Text("当前已填写的处理意见、照片或附件尚未提交，返回将丢失这些内容。")
            }
        }
    }

    private var workflowSubmitBar: some View {
        let barTitle = uploadProgressText
            ?? (importingPhotoCount > 0 ? "正在导入照片…" : (canClaim ? "领取工单" : submitTitle))
        let isDisabled = busy || importingPhotoCount > 0 || (!canClaim && (!isMine || readingRoutes || destination == nil || (requiresHandler && handler == nil)))
        return WorkOrderSubmitBar(
            title: barTitle,
            busy: busy || importingPhotoCount > 0,
            busyTitle: uploadProgressText ?? (importingPhotoCount > 0 ? "正在导入照片…" : (canClaim ? "领取中…" : "提交中…")),
            disabled: isDisabled,
            notice: actionError,
            noticeIsError: true
        ) {
            UIApplication.shared.endEditing()
            Task {
                if canClaim { await act(receiver: nil) }
                else { await submitWorkflow() }
            }
        }
        .accessibilityIdentifier("work-order-submit")
    }

    private var submitTitle: String {
        if node == .workEvaluate { return evaluationSaved ? "继续提交流程" : "提交评价" }
        return audit ? "提交审核" : "提交处理结果"
    }

    @ViewBuilder
    private var workOrderActions: some View {
        if !loading, loadError == nil, supportsWorkflow {
            let showingEditableForm = showsForm && mayEdit
            let canTransfer = supportsHandoff && isMine && !Net.str(workflow, "taskid").isEmpty
            if canTransfer || (!showingEditableForm && (canClaim || !isMine || workflow.isEmpty || actionError != nil)) {
                Section("工单操作") {
                    if canTransfer {
                        Button { activeUserPicker = .transfer } label: { Label("转派工单", systemImage: "person.2") }
                    } else if !showingEditableForm && canClaim {
                        Button { Task { await act(receiver: nil) } } label: {
                            Label("领取工单", systemImage: "tray.and.arrow.down")
                        }
                    } else if !showingEditableForm && !isMine {
                        Text(isUnassigned ? "等待工单分配" : "该工单由其他人员办理").foregroundStyle(.secondary)
                    } else if !showingEditableForm && workflow.isEmpty {
                        Text("该节点暂无可填写表单").foregroundStyle(.secondary)
                    }
                    if !showingEditableForm, let actionError { Text(actionError).font(.footnote).foregroundStyle(C.dangerRed) }
                }
                .listRowBackground(C.surface)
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
                ForEach(Array(history.enumerated()), id: \.offset) { _, entry in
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
            .listRowBackground(C.surface)
        }
    }

    private var workflowForm: some View {
        Section(node == .workEvaluate ? "维修评价" : (audit ? "审核工单" : "填写处理结果")) {
            if node == .workEvaluate {
                Group {
                    starRatingRow("维修人员评分", rating: $staffRating)
                    starRatingRow("维修结果评分", rating: $resultRating)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("评价意见")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        ZStack(alignment: .topLeading) {
                            TextEditor(text: $evaluationOpinion)
                                .font(.body)
                                .frame(height: 88)
                                .hideScrollBackground()
                                .accessibilityLabel("评价意见")
                            if evaluationOpinion.isEmpty {
                                Text("请填写维修评价意见…")
                                    .font(.body)
                                    .foregroundStyle(C.sub)
                                    .padding(.top, 8)
                                    .padding(.leading, 5)
                                    .allowsHitTesting(false)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
                .disabled(evaluationSaved)
            } else if audit {
                MonitoringTabs(
                    titles: ["通过", "驳回"],
                    selection: Binding(get: { passed ? 0 : 1 }, set: { passed = ($0 == 0) }),
                    horizontalPadding: 0,
                    verticalPadding: 2,
                    accessibilityTitle: "审核结果",
                    backgroundColor: .clear
                )
                if !passed {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("驳回意见")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        ZStack(alignment: .topLeading) {
                            TextEditor(text: $opinion)
                                .font(.body)
                                .frame(height: 88)
                                .hideScrollBackground()
                                .accessibilityLabel("驳回意见")
                            if opinion.isEmpty {
                                Text("请填写驳回原因或整改说明…")
                                    .font(.body)
                                    .foregroundStyle(C.sub)
                                    .padding(.top, 8)
                                    .padding(.leading, 5)
                                    .allowsHitTesting(false)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("维修内容")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    ZStack(alignment: .topLeading) {
                        TextEditor(text: $outcome)
                            .font(.body)
                            .frame(height: 92)
                            .hideScrollBackground()
                            .accessibilityLabel("维修内容")
                        if outcome.isEmpty {
                            Text("请填写具体维修处理情况…")
                                .font(.body)
                                .foregroundStyle(C.sub)
                                .padding(.top, 8)
                                .padding(.leading, 5)
                                .allowsHitTesting(false)
                        }
                    }
                }
                .padding(.vertical, 2)
                LabeledContentRow("使用材料") { TextField("填写使用材料", text: $materials) }
                LabeledContentRow("实际费用（元）") {
                    TextField("0", text: $actualCost).keyboardType(.decimalPad)
                }
                LabeledContentRow("维修日期") {
                    BusinessDateButton(title: "维修日期", date: serviceDate) { serviceDate = $0 }
                }
            }
            ForEach(Array(workflowFields.enumerated()), id: \.offset) { index, row in
                let title = Net.str(row, "formDesc")
                if !title.isEmpty {
                    LabeledContentRow(title) {
                        TextField("请输入\(title)", text: Binding(get: { fieldValues[index] ?? Net.str(row, "formValue") },
                                                              set: { fieldValues[index] = $0 }))
                    }
                }
            }
            if readingRoutes {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在读取下一节点…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            if let routeError {
                Text(routeError).font(.footnote).foregroundStyle(C.dangerRed)
                Button("重新读取下一节点") { Task { await readRoutes() } }
            } else if !readingRoutes && availableRoutes.isEmpty {
                Button("重新读取下一节点") { Task { await readRoutes() } }
            }
            let uniqueRoutes: [(id: String, name: String)] = {
                var seen = Set<String>()
                return availableRoutes.compactMap { row in
                    let id = Net.str(row, "routeNum")
                    let name = routeName(row)
                    guard !id.isEmpty, seen.insert(id).inserted else { return nil }
                    return (id: id, name: name)
                }
            }()
            StableFormPickerRow(
                title: "下一节点",
                valueText: uniqueRoutes.first(where: { $0.id == selectedRoute })?.name ?? (readingRoutes ? "加载中…" : "暂无可选节点"),
                items: uniqueRoutes.map { StablePopoverMenuItem(id: $0.id, title: $0.name, isSelected: $0.id == selectedRoute) }
            ) { nextID in
                selectedRoute = nextID
            }
            if requiresHandler {
                Button { activeUserPicker = .handler } label: {
                    HStack(spacing: 6) {
                        Text("接收人")
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 4)
                        Text(handler?.name ?? "选择人员")
                            .foregroundColor(handler != nil ? C.text : C.sub)
                            .lineLimit(1)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                if selectedHandler != nil, app.currentUserOption != nil {
                    Button("选本人") { selectedHandler = nil }
                }
            }
            ForEach(attachments) { item in
                HStack(spacing: 8) {
                    Label(item.url.lastPathComponent, systemImage: "paperclip")
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Button("移除", role: .destructive) { attachments.removeAll { $0.id == item.id } }
                        .buttonStyle(.borderless)
                        .fixedSize(horizontal: true, vertical: false)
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
                HStack(spacing: 8) {
                    Button {
                        reviewPresentation = PhotoReviewPresentation(
                            mode: .browseExisting,
                            drafts: photos,
                            initialIndex: index
                        )
                    } label: {
                        HStack(spacing: 8) {
                            Image(uiImage: photo.displayThumbnail).resizable().scaledToFill()
                                .frame(width: 38, height: 38)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            Text(isUploaded ? "已上传照片" : (photo.isEdited ? "查看 / 编辑照片（已编辑）" : "查看 / 编辑照片"))
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(.borderless)
                    Spacer(minLength: 6)
                    if isUploaded {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(C.okGreen)
                    } else {
                        Button("移除", role: .destructive) { photos.removeAll { $0.id == photo.id } }
                            .buttonStyle(.borderless)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }
            if uploadedCount > 0 { Text("已上传 \(uploadedCount) 个附件").foregroundStyle(.secondary) }
            let attachmentItems: [StablePopoverMenuItem] = {
                var list = [StablePopoverMenuItem(id: "library", title: "从相册选择", isSelected: false, systemImage: "photo.on.rectangle")]
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    list.append(StablePopoverMenuItem(id: "camera", title: "拍照", isSelected: false, systemImage: "camera"))
                }
                list.append(StablePopoverMenuItem(id: "file", title: "从文件选择", isSelected: false, systemImage: "folder"))
                return list
            }()
            StablePopoverMenu(
                items: attachmentItems,
                disabled: importingPhotoCount > 0,
                minWidth: 168,
                maxWidth: 220
            ) { selected in
                switch selected {
                case "library":
                    photoSheetDismissed = false
                    showPhotoLibrary = true
                case "camera":
                    photoSheetDismissed = false
                    showCamera = true
                case "file":
                    importingAttachments = true
                default:
                    break
                }
            } label: {
                Label("添加附件", systemImage: "plus.circle")
                    .foregroundStyle(C.barAccent)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
        }
        .listRowBackground(C.surface)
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
        let plannedDue = WorkOrderIssuerInfo.cleanTimestamp(Net.str(record, "plannedenddt"))
        let taskCreatedAt = PlantReadingValue.clean(Net.str(task, "createTime"))
        let elapsed = WorkOrderIssuerInfo.elapsedDurationText(from: taskCreatedAt.isEmpty ? issuerInfo.time : taskCreatedAt)
        return Section("工单详情") {
            workOrderValue("当前节点", Net.str(detail, "taskName").isEmpty ? order.status : Net.str(detail, "taskName"))
            if !elapsed.isEmpty { workOrderValue("已耗时 / 待办", elapsed) }
            workOrderValue("下发 / 发起人", issuerInfo.person)
            workOrderValue("下发 / 发起时间", issuerInfo.time)
            workOrderValue("所属工艺段", Net.str(Net.dict(record["processSection"]), "name"))
            workOrderValue("设备名称", Net.str(record, "equipmentNames"))
            workOrderValue("计划完成时间", plannedDue)
            workOrderValue("处理人", Net.str(detail, "targetUsersName"))
            let plan = Net.str(record, "planMoney")
            if !plan.isEmpty { workOrderValue("计划费用", "\(plan) 元") }
            Text(contents.isEmpty ? order.title : contents).textSelection(.enabled)
        }
        .listRowBackground(C.surface)
    }

    private func load(quiet: Bool = false) async {
        let reqID = UUID()
        loadRequestID = reqID
        var effectiveQuiet = quiet
        if !quiet, detail.isEmpty {
            if let cached = FaultAuditDetailCache.shared.get(orderID: order.id, audit: audit) {
                detail = cached.detail
                if !cached.flow.isEmpty { flow = cached.flow }
                if !cached.routesByDecision.isEmpty {
                    cachedRoutesByDecision.merge(cached.routesByDecision) { _, new in new }
                }
                loading = false
                loadError = nil
                // 60 秒内重进同一工单详情直接秒出，避免重复打 showAuditDetail / showHandleDetail
                if cached.isFresh { return }
                effectiveQuiet = true
            } else if let diskCached = await FaultAuditDetailCache.shared.loadFromDisk(orderID: order.id, audit: audit) {
                guard !Task.isCancelled, loadRequestID == reqID else { return }
                detail = diskCached.detail
                if !diskCached.flow.isEmpty { flow = diskCached.flow }
                loading = false
                loadError = nil
                if diskCached.isFresh { return }
                effectiveQuiet = true
            }
        }
        if !effectiveQuiet {
            loading = true
            loadError = nil
        }
        defer { if !effectiveQuiet && loadRequestID == reqID { loading = false } }
        let params = WorkOrderNode.detailParameters(taskID: order.id, order: order.raw, node: node)
        let shouldPrefetchRoutes = !effectiveQuiet && mayEdit && supportsWorkflow && cachedRoutesByDecision[passed] == nil
        let initialPassDecision = passed
        let initialOrderID = order.id
        let isAuditNode = audit
        do {
            let action = isAuditNode ? "showAuditDetail" : "showHandleDetail"
            async let detailTask = Net.shared.query("SIPAIIS_Equipment/maintenance/\(action).do", params)
            let prefetchedRoutesTask: Task<[[String: Any]]?, Never>? = shouldPrefetchRoutes ? Task {
                do {
                    let response = try await Net.shared.query(
                        "SIPAIIS_Base/activiti/workflow/getRoutesForSelect2.do",
                        ["taskId": initialOrderID, "passFlag": isAuditNode && !initialPassDecision ? "false" : "true"]
                    )
                    guard let rows = Net.objectRows(response) ?? Net.objectRows(Net.dict(response)["result"]) else { return nil }
                    return rows.compactMap { row -> [String: Any]? in
                        let title = Net.str(row, "text")
                        let name = title.isEmpty ? Net.str(row, "name") : title
                        guard !name.isEmpty else { return nil }
                        var route = row
                        if Net.str(route, "routeNum").isEmpty { route["routeNum"] = Net.str(row, "id") }
                        guard !Net.str(route, "routeNum").isEmpty else { return nil }
                        route.removeValue(forKey: "passFlag")
                        return route
                    }
                } catch {
                    return nil
                }
            } : nil
            if let prefetchedRoutesTask {
                inFlightRoutePrefetch?.task.cancel()
                inFlightRoutePrefetch = (initialPassDecision, prefetchedRoutesTask)
            }
            let raw = try await detailTask
            let root = Net.dict(raw)
            let result = Net.dict(root["result"])
            let loaded = result.isEmpty ? root : result
            guard !Net.dict(loaded["maintenanceDetail"]).isEmpty else {
                prefetchedRoutesTask?.cancel()
                if inFlightRoutePrefetch?.task == prefetchedRoutesTask { inFlightRoutePrefetch = nil }
                throw APIError.message(Net.message(raw, fallback: "未获取到工单详情"))
            }
            try Task.checkCancellation()
            guard loadRequestID == reqID else {
                prefetchedRoutesTask?.cancel()
                return
            }
            detail = loaded
            let decodedFlow = WorkOrderFlowEntry.decode(loaded)
            if !decodedFlow.isEmpty || flow.isEmpty {
                flow = decodedFlow
            }
            FaultAuditDetailCache.shared.set(detail: loaded, flow: flow, routesByDecision: cachedRoutesByDecision, orderID: order.id, audit: audit)
            userDirectory.learn(from: [loaded, Net.dict(loaded["maintenanceDetail"]), order.raw] + Net.array(loaded, key: "businessUnitRecords"))
            flowError = nil
            // 详情主数据到位后立即隐藏骨架转圈；inFlightRoutePrefetch 已登记，readRoutes() 将直接复用绝不重复发请求！
            loading = false
            if let prefetchedRoutesTask {
                if let prefetched = await prefetchedRoutesTask.value, !prefetched.isEmpty {
                    cachedRoutesByDecision[initialPassDecision] = prefetched
                    FaultAuditDetailCache.shared.updateRoutes(prefetched, decision: initialPassDecision, orderID: order.id, audit: audit)
                }
                if inFlightRoutePrefetch?.task == prefetchedRoutesTask {
                    inFlightRoutePrefetch = nil
                }
            }
        } catch {
            if loadRequestID == reqID && !Task.isCancelled && !(error is CancellationError) {
                if effectiveQuiet {
                    if detail.isEmpty { loadError = error.localizedDescription }
                    else if quiet { actionError = error.localizedDescription }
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
            let decoded = WorkOrderFlowEntry.decode(resolved)
            flow = decoded
            FaultAuditDetailCache.shared.updateFlow(decoded, orderID: order.id, audit: audit)
            userDirectory.learn(from: [resolved, Net.dict(resolved["maintenanceDetail"])] + Net.array(resolved, key: "businessUnitRecords"))
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && node == .audit { flowError = error.localizedDescription }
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
        if availableRoutes.isEmpty, let cached = cachedRoutesByDecision[decision], !cached.isEmpty {
            routeOptions = cached
        }
        if !availableRoutes.contains(where: { Net.str($0, "routeNum") == selectedRoute }) {
            selectedRoute = availableRoutes.first.map { Net.str($0, "routeNum") } ?? ""
        }
        readingRoutes = availableRoutes.isEmpty
        guard readingRoutes else { return }
        defer { if requestID == routeRequestID { readingRoutes = false } }
        // 若 load() 并发发起的路线预取正在途且判定一致，直接复用结果避免重复打 getRoutesForSelect2.do
        if let pending = inFlightRoutePrefetch, pending.decision == decision {
            if let prefetched = await pending.task.value, !prefetched.isEmpty {
                guard !Task.isCancelled, requestID == routeRequestID, passed == decision else { return }
                routeOptions = prefetched
                cachedRoutesByDecision[decision] = prefetched
                FaultAuditDetailCache.shared.updateRoutes(prefetched, decision: decision, orderID: order.id, audit: audit)
                if !availableRoutes.contains(where: { Net.str($0, "routeNum") == selectedRoute }) {
                    selectedRoute = availableRoutes.first.map { Net.str($0, "routeNum") } ?? ""
                }
                return
            }
            guard !Task.isCancelled, requestID == routeRequestID, passed == decision else { return }
        }
        do {
            let response = try await Net.shared.query("SIPAIIS_Base/activiti/workflow/getRoutesForSelect2.do",
                ["taskId": order.id, "passFlag": audit && !decision ? "false" : "true"])
            try Task.checkCancellation()
            guard requestID == routeRequestID, passed == decision else { return }
            let rows = Net.objectRows(response) ?? Net.objectRows(Net.dict(response)["result"])
            guard let rows else { throw APIError.message(Net.message(response, fallback: "未获取到下一节点")) }
            let mapped: [[String: Any]] = rows.compactMap { row in
                guard !routeName(row).isEmpty else { return nil }
                var route = row
                if Net.str(row, "routeNum").isEmpty { route["routeNum"] = Net.str(row, "id") }
                guard !Net.str(route, "routeNum").isEmpty else { return nil }
                route.removeValue(forKey: "passFlag")
                return route
            }
            routeOptions = mapped
            cachedRoutesByDecision[decision] = mapped
            FaultAuditDetailCache.shared.updateRoutes(mapped, decision: decision, orderID: order.id, audit: audit)
            if !availableRoutes.contains(where: { Net.str($0, "routeNum") == selectedRoute }) {
                selectedRoute = availableRoutes.first.map { Net.str($0, "routeNum") } ?? ""
            }
        } catch {
            if !Task.isCancelled && !(error is CancellationError), requestID == routeRequestID, passed == decision { routeError = error.localizedDescription }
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
            Haptics.warning()
            actionError = "工单流程信息不完整，请返回重试。"
            return
        }
        let result = outcome.trimmingCharacters(in: .whitespacesAndNewlines)
        let reason = opinion.trimmingCharacters(in: .whitespacesAndNewlines)
        let cost = actualCost.trimmingCharacters(in: .whitespacesAndNewlines)
        let evaluating = node == .workEvaluate
        let evaluation = evaluationOpinion.trimmingCharacters(in: .whitespacesAndNewlines)
        if evaluating && !evaluationSaved && (staffRating < 1 || resultRating < 1) {
            Haptics.warning()
            actionError = "请先为维修人员和维修结果打分（1–5 星）。"
            return
        }
        let missingText = evaluating ? evaluation.isEmpty : (audit ? !passed && reason.isEmpty : result.isEmpty)
        guard !missingText else {
            Haptics.warning()
            actionError = evaluating ? "请填写评价意见。" : (audit ? "请填写驳回意见。" : "请填写维修内容。")
            return
        }
        guard let amount = parseNonNegativeDecimal(cost) else {
            Haptics.warning()
            actionError = "请输入有效的实际费用。"
            return
        }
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
                attachments.removeAll { $0.id == attachment.id }
                uploadedCount += 1
            }
            let pendingPhotos = photos.filter { !uploadedPhotoIDs.contains($0.id) }
            let totalPhotos = photos.count
            if !pendingPhotos.isEmpty {
                var firstPhotoError: Error?
                var nextIdx = 0
                let concurrency = min(3, pendingPhotos.count)
                uploadProgressText = "正在上传照片 \(uploadedPhotoIDs.count + 1)/\(totalPhotos)…"
                await withTaskGroup(of: (UUID, Error?).self) { group in
                    func enqueueNext() {
                        guard firstPhotoError == nil, nextIdx < pendingPhotos.count else { return }
                        let photo = pendingPhotos[nextIdx]
                        nextIdx += 1
                        group.addTask {
                            do {
                                try Task.checkCancellation()
                                let image: Data
                                if let cached = photo.jpegData {
                                    image = cached
                                } else {
                                    let data = try await UIImage.uploadJPEGs([photo.image], quality: 0.75)
                                    guard let first = data.first else { throw APIError.message("无法读取所选照片") }
                                    image = first
                                }
                                try await Net.shared.uploadWorkOrderAttachmentData(
                                    image,
                                    filename: "工单照片-\(photo.id.uuidString).jpg",
                                    identifier: photo.id,
                                    taskID: taskID
                                )
                                return (photo.id, nil)
                            } catch {
                                return (photo.id, error)
                            }
                        }
                    }
                    for _ in 0..<concurrency { enqueueNext() }
                    for await (photoID, err) in group {
                        if let err {
                            if firstPhotoError == nil { firstPhotoError = err }
                            if err is APIError, case APIError.authenticationRequired = err {
                                group.cancelAll()
                            } else if Net.isUnconfirmedNetworkError(err) {
                                group.cancelAll()
                            }
                        } else {
                            uploadedPhotoIDs.insert(photoID)
                            uploadedCount += 1
                            uploadProgressText = "正在上传照片 \(min(totalPhotos, uploadedPhotoIDs.count + 1))/\(totalPhotos)…"
                            enqueueNext()
                        }
                    }
                }
                if let firstPhotoError {
                    throw firstPhotoError
                }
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
                    throw APIError.message(Net.message(raw, fallback: "评价保存未完成，请重试"))
                }
                evaluationSaved = true
            }
            let raw = try await Net.shared.post(endpoint, fields)
            guard WorkOrderNode.submitSucceeded(raw) else {
                throw APIError.message(Net.message(raw, fallback: "提交未完成，请重试"))
            }
            FaultAuditDetailCache.shared.invalidate(orderID: order.id)
            Haptics.success()
            FaultStore.invalidateDiskCache(tabs: [.abnormity, .repairTask, .maintainTask, .dispose], unit: app.unit)
            app.faultListRevision += 1
            app.show(evaluating ? "维修评价已提交" : (audit ? "工单审核已提交" : "工单处理结果已提交"))
            onChanged()
            dismiss()
        } catch {
            Haptics.error()
            actionError = evaluating && evaluationSaved
                ? "评价已保存，工单流程提交失败。\(error.localizedDescription)"
                : error.localizedDescription
        }
    }

    private func jsonString(_ value: Any) throws -> String {
        guard JSONSerialization.isValidJSONObject(value) else {
            throw APIError.message("工单表单数据格式异常，请检查后重试")
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
    }

    private func handleImportedBatch(_ imported: [UploadPhotoDraft]) {
        guard !imported.isEmpty else { return }
        let deduped = UploadPhotoDraft.deduplicate(incoming: imported, existing: photos)
        if deduped.skipped > 0 {
            app.show("已自动跳过 \(deduped.skipped) 张重复照片")
        }
        guard !deduped.accepted.isEmpty else { return }
        pendingBatchReview = deduped.accepted
        if !showPhotoLibrary && !showCamera && photoSheetDismissed {
            presentPendingReviewIfReady()
        }
    }

    private func presentPendingReviewIfReady() {
        guard !showPhotoLibrary, !showCamera, photoSheetDismissed, reviewPresentation == nil,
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
        try await Net.shared.uploadWorkOrderAttachmentData(
            image,
            filename: "工单照片-\(photo.id.uuidString).jpg",
            identifier: photo.id,
            taskID: taskID
        )
    }

    private func act(receiver: FormOption?) async {
        guard !busy else { return }
        let action: String
        let fields: [String: String]
        if let receiver {
            let taskID = Net.str(workflow, "taskid")
            guard supportsHandoff, isMine, !taskID.isEmpty else { return }
            if receiver.id == Net.shared.userid {
                Haptics.warning()
                actionError = "不能将工单转派给自己，请选择其他处理人。"
                return
            }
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
                throw APIError.message(Net.message(raw, fallback: "工单操作未完成，请重试"))
            }
            if receiver == nil {
                guard Net.shared.userid == requestingUser else { return }
                FaultAuditDetailCache.shared.invalidate(orderID: order.id)
                claimedBy = requestingUser
                Haptics.success()
                app.show("工单已领取")
                await load(quiet: true)
                onClaimed?()
            } else {
                FaultAuditDetailCache.shared.invalidate(orderID: order.id)
                Haptics.success()
                app.faultListRevision += 1
                app.show("工单已转派")
                onChanged()
                dismiss()
            }
        } catch {
            Haptics.error()
            actionError = error.localizedDescription
        }
    }
}

struct WorkOrderAttachments: View {
    let masterID: String
    let abnormal: Bool
    var mayDelete = false
    var title: String = "附件"
    @EnvironmentObject private var mediaPresenter: WorkOrderMediaPresenter
    @State private var files: [Attachment] = []
    @State private var cachedImageAttachments: [Attachment] = []
    @State private var cachedImageItems: [RemoteAttachmentItem] = []
    @State private var cachedDocAttachments: [Attachment] = []
    @State private var cachedDeletableKeys: Set<String> = []
    @State private var loading = true
    @State private var hasLoaded = false
    @State private var loadedMasterID = ""
    @State private var loadError: String?
    @State private var downloadError: String?
    @State private var opening: String?
    @State private var deleting = false

    private struct Attachment: Identifiable {
        let file: FlowFileItem
        let serverKey: String?
        var id: String { file.id }
    }

    private var namespace: String { abnormal ? "maintenanceproblemfile" : "taskmaterial" }

    private func remoteItem(for file: FlowFileItem) -> RemoteAttachmentItem {
        RemoteAttachmentItem(
            source: .workOrder(path: file.filepath, namespace: namespace),
            filename: file.filename,
            subtitle: abnormal ? "异常附件" : "工单附件"
        )
    }

    private func rebuildCachedItems() {
        let imgs = files.filter { RemoteAttachmentItem.isImageFile(filename: $0.file.filename, path: $0.file.filepath) }
        cachedImageAttachments = imgs
        cachedImageItems = imgs.map { remoteItem(for: $0.file) }
        cachedDocAttachments = files.filter { !RemoteAttachmentItem.isImageFile(filename: $0.file.filename, path: $0.file.filepath) }
        cachedDeletableKeys = Set(
            imgs.filter { abnormal && mayDelete && $0.serverKey != nil }
                .map { remoteItem(for: $0.file).cacheKey }
        )
    }

    private func requestDelete(_ attachment: Attachment) {
        guard !deleting, opening == nil else { return }
        mediaPresenter.pendingDeletion = WorkOrderPendingDeletion(
            title: "删除已上传附件？",
            message: attachment.file.filename
        ) {
            Task { await remove(attachment) }
        }
    }

    var body: some View {
        let imageAttachments = cachedImageAttachments
        let imageItems = cachedImageItems
        let docAttachments = cachedDocAttachments
        let canDeleteAny = abnormal && mayDelete && !cachedDeletableKeys.isEmpty
        let sectionTitle = files.isEmpty ? title : "\(title)（\(files.count)）"

        Section(sectionTitle) {
            VStack(alignment: .leading, spacing: 8) {
                if loading {
                    ProgressView("正在读取附件")
                } else if let loadError {
                    Text(loadError).font(.footnote).foregroundStyle(.secondary)
                    Button("重新读取") { Task { await load(forceRefresh: true) } }
                        .buttonStyle(.borderless)
                        .frame(minHeight: 40, alignment: .leading)
                } else if files.isEmpty {
                    Text("暂无附件").foregroundStyle(.secondary)
                }
                if deleting {
                    HStack(spacing: 8) {
                        ProgressView().scaleEffect(0.85)
                        Text("正在删除附件…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                if !imageItems.isEmpty {
                    AttachmentThumbnailGrid(
                        items: imageItems,
                        onTap: { tapped in
                            guard !deleting else { return }
                            AttachmentMediaCache.shared.prewarmFullImage(for: tapped)
                            mediaPresenter.gallerySession = AttachmentGallerySession.make(items: imageItems, tapped: tapped)
                                ?? AttachmentGallerySession(items: [tapped], initialIndex: 0)
                        },
                        onDelete: canDeleteAny ? { target in
                            guard !deleting, opening == nil else { return }
                            if let idx = imageItems.firstIndex(where: { $0.cacheKey == target.cacheKey }),
                               idx < imageAttachments.count,
                               imageAttachments[idx].serverKey != nil {
                                requestDelete(imageAttachments[idx])
                            }
                        } : nil,
                        canDelete: { cachedDeletableKeys.contains($0.cacheKey) },
                        deleteDisabled: opening != nil || deleting
                    )
                    .padding(.vertical, 4)
                }
                ForEach(Array(docAttachments.enumerated()), id: \.element.id) { idx, attachment in
                    if idx > 0 || !imageItems.isEmpty {
                        Divider()
                    }
                    let file = attachment.file
                    HStack(spacing: 8) {
                        Button { Task { await open(file) } } label: {
                            HStack {
                                Label(file.filename, systemImage: "paperclip")
                                    .foregroundStyle(.primary)
                                    .lineLimit(2)
                                Spacer()
                                if opening == file.id {
                                    ProgressView()
                                } else {
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .disabled(opening != nil || deleting)

                        if abnormal && mayDelete && attachment.serverKey != nil {
                            Button(role: .destructive) {
                                requestDelete(attachment)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.subheadline)
                                    .foregroundStyle(C.dangerRed)
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .disabled(opening != nil || deleting)
                            .accessibilityLabel("删除附件 \(file.filename)")
                        }
                    }
                }
                if let downloadError { Text(downloadError).font(.footnote).foregroundColor(C.dangerRed) }
            }
            .listRowBackground(C.surface)
            .task(id: masterID) {
                if hasLoaded && loadedMasterID == masterID && loadError == nil { return }
                await load()
            }
            .onChange(of: mayDelete) { _ in rebuildCachedItems() }
        }
    }

    private func load(forceRefresh: Bool = false) async {
        var quiet = false
        if !forceRefresh {
            if let cached = WorkOrderAttachmentListCache.shared.get(masterID: masterID, namespace: namespace) {
                files = cached.items.map { Attachment(file: $0.file, serverKey: $0.serverKey) }
                rebuildCachedItems()
                hasLoaded = true
                loadedMasterID = masterID
                loading = false
                loadError = nil
                if cached.isFresh { return }
                quiet = true
            } else if let diskCached = await WorkOrderAttachmentListCache.shared.loadFromDisk(masterID: masterID, namespace: namespace) {
                guard !Task.isCancelled else { return }
                files = diskCached.items.map { Attachment(file: $0.file, serverKey: $0.serverKey) }
                rebuildCachedItems()
                hasLoaded = true
                loadedMasterID = masterID
                loading = false
                loadError = nil
                if diskCached.isFresh { return }
                quiet = true
            }
        }
        if !quiet {
            loading = true
            loadError = nil
        }
        defer { loading = false }
        do {
            var fields = ["masterId": masterID, "nameSpace": namespace]
            if !abnormal { fields["tbName"] = "tb_common_file" }
            let path = abnormal ? "SIPAIIS_DataCenter/maintenance/abnormity/getAbnormityFileList.do"
                                : "SIPAIIS_Base/base/getFileList.do"
            let raw = try await Net.shared.query(path, fields)
            guard let rows = Net.objectRows(Net.dict(raw)["result"]) ?? Net.objectRows(raw) else {
                throw APIError.message(Net.message(raw, fallback: "未获取到附件列表"))
            }
            try Task.checkCancellation()
            var seen: Set<String> = []
            files = rows.compactMap { row in
                let rawPath = Net.str(row, "filepath")
                let path = rawPath.isEmpty ? Net.str(row, "filePath") : rawPath
                guard !path.isEmpty, seen.insert(path).inserted else { return nil }
                let camel = Net.str(row, "fileName")
                let name = camel.isEmpty ? Net.str(row, "filename") : camel
                let file = FlowFileItem(id: path,
                    filename: name.isEmpty ? String(path.split(separator: "/").last ?? "附件") : name, filepath: path)
                let key = Net.str(row, "id").trimmingCharacters(in: .whitespacesAndNewlines)
                return Attachment(file: file, serverKey: key.isEmpty || key.lowercased() == "null" ? nil : key)
            }
            WorkOrderAttachmentListCache.shared.set(
                files.map { WorkOrderAttachmentListCache.StoredAttachment(file: $0.file, serverKey: $0.serverKey) },
                masterID: masterID,
                namespace: namespace
            )
            rebuildCachedItems()
            hasLoaded = true
            loadedMasterID = masterID
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && (!quiet || files.isEmpty) {
                loadError = error.localizedDescription
            }
        }
    }

    private func open(_ file: FlowFileItem) async {
        guard !deleting else { return }
        let item = remoteItem(for: file)
        if item.isImage {
            AttachmentMediaCache.shared.prewarmFullImage(for: item)
            let allImages = files.map { remoteItem(for: $0.file) }.filter(\.isImage)
            mediaPresenter.gallerySession = AttachmentGallerySession.make(items: allImages, tapped: item)
                ?? AttachmentGallerySession(items: [item], initialIndex: 0)
            return
        }
        if let cached = AttachmentMediaCache.shared.cachedFileURL(for: item) {
            guard QLPreviewController.canPreview(cached as NSURL) else {
                downloadError = "当前设备暂不支持直接预览该格式附件"
                return
            }
            mediaPresenter.previewDoc = WorkOrderPreviewDoc(url: cached)
            return
        }
        guard opening == nil, !deleting else { return }
        opening = file.id
        downloadError = nil
        defer { opening = nil }
        do {
            let url = try await AttachmentMediaCache.shared.fetchFile(for: item, priority: URLSessionTask.highPriority)
            guard QLPreviewController.canPreview(url as NSURL) else {
                downloadError = "当前设备暂不支持直接预览该格式附件"
                return
            }
            mediaPresenter.previewDoc = WorkOrderPreviewDoc(url: url)
        } catch {
            if !Task.isCancelled && !(error is CancellationError) {
                downloadError = error.localizedDescription
            }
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
                throw APIError.message(Net.message(raw, fallback: "删除附件未完成，请重试"))
            }
            files.removeAll { $0.id == attachment.id }
            WorkOrderAttachmentListCache.shared.invalidate(masterID: masterID, namespace: namespace)
            rebuildCachedItems()
            Haptics.success()
        } catch {
            Haptics.error()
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

@MainActor
final class MaintainDetailCache {
    static let shared = MaintainDetailCache()
    private struct MemoryEntry {
        let rows: [[String: Any]]
        let savedAt: Date
    }
    private struct RowsBox: @unchecked Sendable { let rows: [[String: Any]] }
    private var memory: [String: MemoryEntry] = [:]
    private var inFlightPrefetch: Set<String> = []
    private let freshTTL: TimeInterval = 60
    private let maxStaleTTL: TimeInterval = 24 * 3600

    private static func key(for orderID: String) -> String {
        "maintain_detail_v1|\(orderID)"
    }

    private static func memKey(for orderID: String) -> String {
        "\(Net.server)|\(Net.shared.userid)|\(orderID)"
    }

    func peek(orderID: String) -> (rows: [[String: Any]], isFresh: Bool)? {
        guard !orderID.isEmpty, let entry = memory[Self.memKey(for: orderID)] else { return nil }
        let age = Date().timeIntervalSince(entry.savedAt)
        guard age < 600 else {
            memory.removeValue(forKey: Self.memKey(for: orderID))
            return nil
        }
        return (entry.rows, age < freshTTL)
    }

    func load(orderID: String) async -> (rows: [[String: Any]], isFresh: Bool)? {
        if let mem = peek(orderID: orderID) { return mem }
        guard !orderID.isEmpty,
              let hit = await DiskSWRCache.shared.loadRawData(
                namespace: DiskSWRCache.currentNamespace(),
                key: Self.key(for: orderID),
                freshTTL: freshTTL,
                maxStaleTTL: maxStaleTTL
              ) else { return nil }
        let rows: [[String: Any]]? = await Task.detached(priority: .userInitiated) {
            guard let obj = try? JSONSerialization.jsonObject(with: hit.value) else { return nil }
            return Net.objectRows(obj)
        }.value
        guard let rows else { return nil }
        memory[Self.memKey(for: orderID)] = MemoryEntry(rows: rows, savedAt: hit.savedAt)
        return (rows, hit.isFresh)
    }

    func save(rows: [[String: Any]], orderID: String) {
        guard !orderID.isEmpty else { return }
        if memory.count >= 16, let oldest = memory.min(by: { $0.value.savedAt < $1.value.savedAt })?.key {
            memory.removeValue(forKey: oldest)
        }
        memory[Self.memKey(for: orderID)] = MemoryEntry(rows: rows, savedAt: Date())
        let ns = DiskSWRCache.currentNamespace()
        let key = Self.key(for: orderID)
        let box = RowsBox(rows: rows)
        Task.detached(priority: .utility) {
            guard JSONSerialization.isValidJSONObject(box.rows),
                  let data = try? JSONSerialization.data(withJSONObject: box.rows) else { return }
            DiskSWRCache.shared.saveRawData(data, namespace: ns, key: key)
        }
    }

    func invalidate(orderID: String) {
        guard !orderID.isEmpty else { return }
        memory.removeValue(forKey: Self.memKey(for: orderID))
        DiskSWRCache.shared.remove(
            namespace: DiskSWRCache.currentNamespace(),
            key: Self.key(for: orderID)
        )
    }

    func clear() {
        memory.removeAll()
        inFlightPrefetch.removeAll()
    }

    /// 列表加载后低优先级静默预取待办工单明细，消除进入详情页时的长时间骨架屏等待，
    /// 同时提前从明细行学习下发人姓名，避免「系统维保计划下发」跳变。
    func prefetch(orderIDs: [String]) {
        let targets = orderIDs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .prefix(3)
        for orderID in targets {
            if let mem = peek(orderID: orderID), mem.isFresh { continue }
            let flightKey = Self.memKey(for: orderID)
            guard inFlightPrefetch.insert(flightKey).inserted else { continue }
            Task(priority: .utility) { [weak self] in
                defer {
                    self?.inFlightPrefetch.remove(flightKey)
                }
                if let cached = await self?.load(orderID: orderID), cached.isFresh {
                    UserDirectoryCache.shared.learn(from: cached.rows)
                    return
                }
                guard let raw = try? await Net.shared.query(
                    "SIPAIIS_Equipment/maintenance/getListMaintenanceDetail.do",
                    ["maintenanceId": orderID, "page": "1", "rows": "200", "sort": "insdt", "order": "desc"]
                ) else { return }
                let payload = Net.dict(raw)
                guard let rows = Net.objectRows(payload["rows"] ?? Net.dict(payload["result"])["rows"]) else { return }
                guard let self, Self.memKey(for: orderID) == flightKey else { return }
                self.save(rows: rows, orderID: orderID)
                UserDirectoryCache.shared.learn(from: rows)
            }
        }
    }
}

struct MaintainDetailScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var userDirectory = UserDirectoryCache.shared
    let order: GenericRow
    @State private var entries: [GenericRow] = []
    @State private var snapshots: [EntrySnapshot] = []
    @State private var loading = true
    @State private var hasLoaded = false
    @State private var error: String?
    private enum MaintainRoute: Identifiable {
        case fill
        case result(EntrySnapshot)
        var id: String {
            switch self {
            case .fill: return "fill"
            case .result(let snap): return "result-\(snap.id)"
            }
        }
    }

    @State private var activeRoute: MaintainRoute?
    @State private var statusFilter = 0 // 0 全部, 1 待保养, 2 已完成
    @State private var searchText = ""
    @State private var loadedOrderID = ""
    @State private var loadGeneration = 0

    private struct EntrySnapshot: Identifiable {
        let row: GenericRow
        let id: String
        let device: String
        let isPending: Bool
        let requirements: [String]
        let result: [String]
        let sectionName: String
        let equipmentCode: String
        let worker: String
        let issued: String
        let due: String
        let finished: String
        let planMoney: String
        let actualMoney: String
        let materialOpinion: String
        let hasValidPlanMoney: Bool
        let hasValidActualMoney: Bool
        let canEdit: Bool
        let searchBlob: String
    }

    private static func buildSnapshot(_ entry: GenericRow) -> EntrySnapshot {
        let st = PlantReadingValue.clean(Net.str(entry.raw, "status"))
        let isDone = st == "1" || st == "2" || st == "3" || st.contains("完成")
        let isPending = !isDone
        let device = MaintainOrderMeta.firstClean([
            Net.str(entry.raw, "equipmentNames"),
            Net.str(entry.raw, "equipmentName"),
            Net.str(Net.dict(entry.raw["equipment"]), "equipmentname"),
            entry.title.hasPrefix("记录 ") ? "" : entry.title
        ])
        let contentItems = MaintainOrderMeta.parseChecklist(
            MaintainOrderMeta.firstClean([
                Net.str(entry.raw, "problemcontent"),
                Net.str(entry.raw, "maintenanceContent"),
                Net.str(entry.raw, "taskContent"),
                Net.str(entry.raw, "content"),
                Net.str(entry.raw, "contents"),
                Net.str(entry.raw, "detailsupplement"),
                Net.str(entry.raw, "problem"),
                Net.str(entry.raw, "describe"),
                Net.str(entry.raw, "description"),
                Net.str(entry.raw, "remark")
            ])
        )
        let resultItems = MaintainOrderMeta.parseChecklist(Net.str(entry.raw, "problemresult"))
        let requirements: [String]
        let result: [String]
        if isPending && contentItems.isEmpty {
            requirements = resultItems
            result = []
        } else {
            requirements = contentItems
            result = resultItems
        }
        let sectionName = MaintainOrderMeta.firstClean([
            Net.str(entry.raw, "processSectionName"),
            Net.str(entry.raw, "pSectionName")
        ])
        let equipmentCode = MaintainOrderMeta.firstClean([
            Net.str(entry.raw, "equipmentCode"),
            Net.str(Net.dict(entry.raw["equipment"]), "equipmentcardid")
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
        let actualMoney = PlantReadingValue.clean(Net.str(entry.raw, "actualMoney"))
        let materialOpinion = PlantReadingValue.clean(Net.str(entry.raw, "materialOpinion"))
        let hasValidPlanMoney = !planMoney.isEmpty && (Double(planMoney) ?? 0) > 0
        let hasValidActualMoney = !actualMoney.isEmpty && (Double(actualMoney) ?? 0) > 0
        let blob = [device, equipmentCode, Net.str(entry.raw, "problemcontent"), Net.str(entry.raw, "problemresult")].joined(separator: " ").lowercased()
        return EntrySnapshot(
            row: entry,
            id: entry.id,
            device: device,
            isPending: isPending,
            requirements: requirements,
            result: result,
            sectionName: sectionName,
            equipmentCode: equipmentCode,
            worker: worker,
            issued: issued,
            due: due,
            finished: finished,
            planMoney: planMoney,
            actualMoney: actualMoney,
            materialOpinion: materialOpinion,
            hasValidPlanMoney: hasValidPlanMoney,
            hasValidActualMoney: hasValidActualMoney,
            canEdit: isPending && !Net.str(entry.raw, "id").isEmpty,
            searchBlob: blob
        )
    }

    private var meta: MaintainOrderMeta {
        MaintainOrderMeta(order: order, fallbackPlant: app.unitName, entries: entries, userDirectory: userDirectory.namesByID)
    }

    private var doneCount: Int {
        snapshots.reduce(into: 0) { if !$1.isPending { $0 += 1 } }
    }

    private var pendingCount: Int {
        snapshots.count - doneCount
    }

    private var filteredSnapshots: [EntrySnapshot] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return snapshots.filter { snap in
            if statusFilter == 1 && !snap.isPending { return false }
            if statusFilter == 2 && snap.isPending { return false }
            guard !q.isEmpty else { return true }
            return snap.searchBlob.contains(q)
        }
    }

    private func statusColor(_ code: String) -> Color {
        switch code {
        case "1": return C.barAccent
        case "2": return C.warnOrange
        case "3": return C.doneText
        default:  return C.sub
        }
    }

    var body: some View {
        let m = meta
        VStack(spacing: 0) {
            BlueHeader(
                title: "保养工单详情",
                trailing: AnyView(
                    Button {
                        Haptics.selection()
                        UIApplication.shared.endEditing()
                        activeRoute = .fill
                    } label: {
                        HeaderGlassPill(subtlePillOnLegacy: true) {
                            HStack(spacing: 4) {
                                Image(systemName: "plus")
                                    .font(.system(size: 11.5, weight: .bold))
                                Text("新增")
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                        }
                        .frame(minHeight: 44)
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
                    .accessibilityLabel("新增保养明细")
                ),
                back: { dismiss() }
            )
            PullRefreshScrollView(refresh: { await load(forceRefresh: true) }) {
                VStack(alignment: .leading, spacing: 12) {
                    // ── 工单总览卡片 ──
                    let effectiveStatus: (text: String, color: Color) = {
                        if !entries.isEmpty && pendingCount == 0 {
                            return ("已完成", C.doneText)
                        }
                        if !entries.isEmpty && doneCount > 0 && pendingCount > 0 {
                            return ("处理中", C.warnOrange)
                        }
                        return (m.statusText, statusColor(m.statusCode))
                    }()
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .top, spacing: 8) {
                            Text(m.plantName)
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundColor(C.text)
                            Spacer(minLength: 6)
                            StatusPill(text: effectiveStatus.text, color: effectiveStatus.color)
                        }

                        if !entries.isEmpty {
                            let ratio = Double(doneCount) / Double(max(1, entries.count))
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(spacing: 6) {
                                    Text("保养进度")
                                        .font(.caption.weight(.medium))
                                        .foregroundColor(C.sub)
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                    Spacer(minLength: 4)
                                    Text(pendingCount == 0 ? "全部 \(entries.count) 项已完成" : "已完成 \(doneCount) / \(entries.count) 项 · 待保养 \(pendingCount) 项")
                                        .font(.caption.weight(.semibold))
                                        .monospacedDigit()
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.84)
                                        .foregroundColor(pendingCount == 0 ? C.okGreen : C.barAccent)
                                }
                                GeometryReader { barGeo in
                                    ZStack(alignment: .leading) {
                                        Capsule().fill(C.trackBg)
                                        Capsule()
                                            .fill(pendingCount == 0 ? C.okGreen : C.barAccent)
                                            .frame(width: max(ratio > 0 ? 5 : 0, barGeo.size.width * CGFloat(max(0, min(1, ratio)))))
                                    }
                                }
                                .frame(height: 5)
                                .accessibilityLabel("保养进度")
                                .accessibilityValue("\(Int((ratio * 100).rounded()))%")
                            }
                            .padding(.vertical, 2)
                        } else if loading && !hasLoaded {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(spacing: 6) {
                                    Text("保养进度")
                                        .font(.caption.weight(.medium))
                                        .foregroundColor(C.sub)
                                    Spacer(minLength: 4)
                                    Text("加载中…")
                                        .font(.caption.weight(.medium))
                                        .foregroundColor(C.sub)
                                }
                                Capsule()
                                    .fill(C.trackBg)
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
                            let isEffectivelyDone = m.statusCode == "3" || (!entries.isEmpty && pendingCount == 0)
                            if !isEffectivelyDone {
                                let elapsed = WorkOrderIssuerInfo.elapsedDurationText(from: m.issuedAt)
                                if !elapsed.isEmpty {
                                    infoRow("待办时长", elapsed)
                                }
                            }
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
                                Text(entries.count > 1 ? "保养明细" : "保养明细（\(entries.count) 项）")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundColor(C.text)
                                Spacer()
                            }
                            if entries.count > 1 {
                                MonitoringTabs(
                                    titles: ["全部(\(entries.count))", "待保养(\(pendingCount))", "已完成(\(doneCount))"],
                                    selection: $statusFilter,
                                    horizontalPadding: 0,
                                    verticalPadding: 0,
                                    accessibilityTitle: "明细状态",
                                    backgroundColor: .clear
                                )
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
                                                .frame(minWidth: 44, minHeight: 44)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel("清除搜索")
                                    }
                                }
                                .padding(.leading, 12)
                                .padding(.trailing, searchText.isEmpty ? 12 : 0)
                                .frame(minHeight: 44)
                                .adaptiveSearchField()
                            }
                        }
                    }

                    // ── 保养设备明细卡片 ──
                    if loading && !hasLoaded && entries.isEmpty {
                        WorkOrderSkeletonList(count: 3, horizontalPadding: 0, topPadding: 0)
                    } else if let error, entries.isEmpty {
                        EmptyHint(
                            text: error,
                            isError: true,
                            actionTitle: "重试",
                            action: { Task { await load(forceRefresh: true) } }
                        )
                        .elevatedCard(cornerRadius: 14, shadowRadius: 5)
                    } else if filteredSnapshots.isEmpty {
                        EmptyHint(text: entries.isEmpty ? "暂无保养明细" : "当前筛选条件下暂无保养项")
                    } else {
                        if let error {
                            Text(error).font(.footnote).foregroundColor(C.dangerRed)
                        }
                        LazyVStack(spacing: 10) {
                            ForEach(filteredSnapshots) { snap in
                                maintainEntryCard(snap)
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
            }
            .dismissKeyboardOnDrag()
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .onAppear {
            if entries.isEmpty, let mem = MaintainDetailCache.shared.peek(orderID: order.id) {
                applyRows(mem.rows)
                loading = false
                error = nil
                if mem.isFresh {
                    loadedOrderID = order.id
                }
            }
        }
        .task(id: order.id) {
            Task { await userDirectory.ensureLoaded() }
            if hasLoaded && loadedOrderID == order.id && error == nil { return }
            loadedOrderID = order.id
            await load()
        }
        .push(item: $activeRoute) { route in
            switch route {
            case .fill:
                MaintainFillScreen(maintenanceId: order.id) {
                    MaintainDetailCache.shared.invalidate(orderID: order.id)
                    MaintainStore.invalidateUnitCache(app.unit)
                    app.maintainRevision += 1
                    Task { await load(forceRefresh: true) }
                }
            case .result(let snap):
                MaintainResultScreen(
                    maintenanceID: order.id,
                    entryID: snap.id,
                    equipmentName: snap.device,
                    checklist: snap.requirements
                ) {
                    MaintainDetailCache.shared.invalidate(orderID: order.id)
                    MaintainStore.invalidateUnitCache(app.unit)
                    app.maintainRevision += 1
                    Task { await load(forceRefresh: true) }
                }
            }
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
                .lineLimit(copyable ? 1 : nil)
                .minimumScaleFactor(copyable ? 0.74 : 1.0)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: !copyable)
            if copyable && !value.isEmpty {
                Button {
                    UIPasteboard.general.string = value
                    Haptics.light()
                    app.show("工单编号已复制")
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.caption)
                        .foregroundColor(C.barAccent)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.vertical, -10)
                .padding(.trailing, -8)
                .accessibilityLabel("复制工单编号")
            }
        }
    }

    private func maintainEntryCard(_ snap: EntrySnapshot) -> some View {
        let device = snap.device
        let isPending = snap.isPending
        let sectionName = snap.sectionName
        let equipmentCode = snap.equipmentCode
        let worker = snap.worker
        let issued = snap.issued
        let due = snap.due
        let finished = snap.finished
        let planMoney = snap.planMoney
        let actualMoney = snap.actualMoney
        let materialOpinion = snap.materialOpinion
        let hasValidPlanMoney = snap.hasValidPlanMoney
        let hasValidActualMoney = snap.hasValidActualMoney

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(device.isEmpty ? "设备保养项" : device)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(C.text)
                    if !equipmentCode.isEmpty {
                        Text("编号：\(equipmentCode)")
                            .font(.caption2.monospacedDigit())
                            .foregroundColor(C.sub)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                StatusPill(
                    text: isPending ? "待保养" : "已完成",
                    color: isPending ? C.warnOrange : C.doneText
                )
            }

            if !sectionName.isEmpty || !worker.isEmpty || !issued.isEmpty || !due.isEmpty || hasValidPlanMoney || hasValidActualMoney || !materialOpinion.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    if !sectionName.isEmpty || !worker.isEmpty {
                        HStack(spacing: 12) {
                            if !sectionName.isEmpty {
                                Label(sectionName, systemImage: "mappin.and.ellipse")
                                    .lineLimit(1)
                            }
                            if !worker.isEmpty {
                                Label("保养人 " + worker, systemImage: "person")
                                    .lineLimit(1)
                            }
                        }
                    }
                    if !issued.isEmpty || !due.isEmpty {
                        VStack(alignment: .leading, spacing: 3) {
                            if !issued.isEmpty {
                                let wait = isPending ? WorkOrderIssuerInfo.elapsedDurationText(from: issued) : ""
                                Label(wait.isEmpty ? "下发 \(issued)" : "下发 \(issued) · 已等 \(wait)", systemImage: "clock")
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                            }
                            if !due.isEmpty {
                                Label("截止 " + String(due.prefix(10)), systemImage: "calendar")
                                    .monospacedDigit()
                                    .foregroundColor(C.sub)
                                    .lineLimit(1)
                            }
                        }
                    }
                    if hasValidPlanMoney || hasValidActualMoney {
                        HStack(spacing: 10) {
                            if hasValidPlanMoney {
                                Label("计划 ¥" + planMoney, systemImage: "yensign.circle")
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                            }
                            if hasValidActualMoney {
                                Label("实际 ¥" + actualMoney, systemImage: "yensign.circle.fill")
                                    .foregroundColor(C.barAccent)
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                            }
                        }
                    }
                    if !materialOpinion.isEmpty {
                        Label("领料说明：" + materialOpinion, systemImage: "shippingbox")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .font(.caption)
                .foregroundColor(C.sub)
            }

            if !snap.requirements.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("保养内容")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(C.sub)
                    ForEach(Array(snap.requirements.enumerated()), id: \.offset) { idx, item in
                        HStack(alignment: .top, spacing: 7) {
                            Text("\(idx + 1)")
                                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                .foregroundColor(C.barAccent)
                                .frame(width: 18, height: 18)
                                .background(C.barAccent.opacity(0.14), in: Circle())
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

            if !snap.result.isEmpty {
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
                    Text(snap.result.joined(separator: "\n"))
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

            if snap.canEdit {
                HStack {
                    Spacer()
                    Button {
                        activeRoute = .result(snap)
                    } label: {
                        Label("填写保养结果", systemImage: "square.and.pencil")
                            .font(.system(size: 13.5, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 36)
                            .background(C.bar, in: Capsule())
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                }
                .padding(.top, 2)
            }
        }
        .padding(13)
        .elevatedCard(cornerRadius: 14, shadowRadius: 5)
    }

    private func applyRows(_ rows: [[String: Any]]) {
        var seen = Set<String>()
        let built = rows.enumerated().map { GenericRow.from($0.element, index: $0.offset) }
            .filter { seen.insert($0.id).inserted }
        entries = built
        snapshots = built.map { Self.buildSnapshot($0) }
        hasLoaded = true
        userDirectory.learn(from: [order.raw] + rows)
    }

    private func load(forceRefresh: Bool = false) async {
        loadGeneration += 1
        let gen = loadGeneration
        var quiet = false
        if !forceRefresh, let cached = await MaintainDetailCache.shared.load(orderID: order.id) {
            guard loadGeneration == gen else { return }
            if entries.isEmpty {
                applyRows(cached.rows)
            }
            loading = false
            error = nil
            if cached.isFresh { return }
            quiet = true
        }
        if !quiet {
            loading = true
            error = nil
        }
        defer { if loadGeneration == gen { loading = false } }
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_Equipment/maintenance/getListMaintenanceDetail.do",
                ["maintenanceId": order.id, "page": "1", "rows": "200", "sort": "insdt", "order": "desc"])
            let payload = Net.dict(raw)
            guard let rows = Net.objectRows(payload["rows"] ?? Net.dict(payload["result"])["rows"]) else {
                throw APIError.message(Net.message(raw, fallback: "未获取到保养明细"))
            }
            try Task.checkCancellation()
            guard loadGeneration == gen else { return }
            applyRows(rows)
            MaintainDetailCache.shared.save(rows: rows, orderID: order.id)
        } catch {
            if loadGeneration == gen && !Task.isCancelled && !(error is CancellationError) && (!quiet || entries.isEmpty) {
                self.error = error.localizedDescription
            }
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
    @State private var confirmDiscard = false
    @State private var error: String?

    private var hasDraftInput: Bool {
        !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private let quickTemplates: [(label: String, text: String)] = [
        ("标准保养正常", "已按保养标准完成全部检查与维护，设备运行正常。"),
        ("清洁紧固正常", "已完成清洁除尘、接线紧固及绝缘检测，无异常。"),
        ("润滑机封正常", "已完成润滑与机封检查，设备运行平稳无渗漏。")
    ]

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "填写保养结果", back: {
                guard !busy else { return }
                if hasDraftInput { confirmDiscard = true } else { dismiss() }
            })
            Form {
                if !equipmentName.isEmpty || !checklist.isEmpty {
                    Section(checklist.isEmpty ? "保养设备" : "保养设备与标准") {
                        if !equipmentName.isEmpty {
                            workOrderValue("设备名称", equipmentName)
                        }
                        ForEach(Array(checklist.enumerated()), id: \.offset) { idx, item in
                            HStack(alignment: .top, spacing: 6) {
                                Text("\(idx + 1).")
                                    .font(.footnote.weight(.semibold).monospacedDigit())
                                    .foregroundColor(C.barAccent)
                                Text(item)
                                    .font(.footnote)
                                    .foregroundColor(C.bodyText)
                            }
                        }
                    }
                    .listRowBackground(C.surface)
                }
                Section("完成情况") {
                    LabeledContentRow("完成时间") {
                        BusinessDateButton(title: "完成时间", date: completed, includesTime: true,
                                           invalidMessage: "完成时间不能晚于现在",
                                           isValid: { DateRangeBar.calendar.compare($0, to: Date(), toGranularity: .minute) != .orderedDescending }) { completed = $0 }
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            let trimmedResult = result.trimmingCharacters(in: .whitespacesAndNewlines)
                            let isExactTemplate = quickTemplates.contains { $0.text == trimmedResult }
                            ForEach(quickTemplates, id: \.label) { tpl in
                                let isSelected = (trimmedResult == tpl.text)
                                Button {
                                    Haptics.selection()
                                    if trimmedResult.isEmpty || isExactTemplate {
                                        result = tpl.text
                                    } else if !trimmedResult.contains(tpl.text) {
                                        result = trimmedResult + "；" + tpl.text
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: isSelected ? "checkmark" : "plus")
                                            .font(.system(size: 10, weight: .bold))
                                        Text(tpl.label)
                                            .font(.caption.weight(.medium))
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                    }
                                    .foregroundColor(isSelected ? .white : C.barAccent)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(isSelected ? C.barAccent : C.barAccent.opacity(0.14), in: Capsule())
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 2)
                    }
                    .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                    ZStack(alignment: .topLeading) {
                        TextEditor(text: $result)
                            .font(.body)
                            .frame(height: 104)
                            .hideScrollBackground()
                            .accessibilityLabel("保养结果")
                        if result.isEmpty {
                            Text("请填写本次保养实施情况、检测数据或更换耗材说明…")
                                .font(.body)
                                .foregroundStyle(C.sub)
                                .padding(.top, 8)
                                .padding(.leading, 5)
                                .allowsHitTesting(false)
                        }
                    }
                }
                .listRowBackground(C.surface)
            }
            .hideScrollBackground()
            .background(C.bg)
            .compactFormTopPadding(8)
            .environment(\.locale, Locale(identifier: "zh_CN"))
            .disabled(busy)
            .adaptiveBottomSubmitBar {
                let emptyResult = result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                WorkOrderSubmitBar(
                    title: "提交保养结果",
                    busy: busy,
                    disabled: busy || emptyResult,
                    notice: error,
                    noticeIsError: true
                ) {
                    UIApplication.shared.endEditing()
                    Task { await submit() }
                }
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .dismissKeyboardOnDrag()
        .navigationPopGuard(disableEdgePop: busy || hasDraftInput)
        .alert("放弃未提交的保养结果？", isPresented: $confirmDiscard) {
            Button("继续编辑", role: .cancel) {}
            Button("放弃", role: .destructive) { dismiss() }
        } message: {
            Text("当前填写的保养结果尚未提交，返回将丢失这些内容。")
        }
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
            guard Net.isOK(raw) else { throw APIError.message(Net.message(raw, fallback: "保养结果提交未完成，请重试")) }
            Haptics.success()
            app.show("保养结果已提交")
            onSaved()
            dismiss()
        } catch {
            Haptics.error()
            self.error = error.localizedDescription
        }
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
    @State private var confirmDiscard = false
    @State private var error: String?

    private var hasDraftInput: Bool {
        equipment != nil
            || !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !cost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var staff: [FormOption] {
        selectedStaff ?? app.currentUserOption.map { [$0] } ?? []
    }

    private var ready: Bool {
        equipment != nil && !staff.isEmpty && start <= end && !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "保养填报", back: {
                guard !busy else { return }
                if hasDraftInput { confirmDiscard = true } else { dismiss() }
            })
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
                            Text("保养设备")
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                            Spacer(minLength: 4)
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
                            Text("保养人员")
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                            Spacer(minLength: 4)
                            Text(staff.isEmpty ? "请选择" : staff.map(\.name).joined(separator: "、"))
                                .foregroundColor(staff.isEmpty ? C.sub : C.text)
                                .lineLimit(1)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    LabeledContentRow("计划费用（元）") {
                        TextField("0", text: $cost).keyboardType(.decimalPad)
                    }
                }
                .listRowBackground(C.surface)
                Section("工作要求") {
                    ZStack(alignment: .topLeading) {
                        TextEditor(text: $instructions)
                            .font(.body)
                            .frame(height: 100)
                            .hideScrollBackground()
                            .accessibilityLabel("工作要求")
                        if instructions.isEmpty {
                            Text("请填写具体保养工作要求")
                                .font(.body)
                                .foregroundStyle(C.sub)
                                .padding(.top, 8)
                                .padding(.leading, 5)
                                .allowsHitTesting(false)
                        }
                    }
                }
                .listRowBackground(C.surface)
            }
            .hideScrollBackground()
            .background(C.bg)
            .compactFormTopPadding(8)
            .environment(\.locale, Locale(identifier: "zh_CN"))
            .disabled(busy)
            .adaptiveBottomSubmitBar {
                WorkOrderSubmitBar(
                    title: "提交保养明细",
                    busy: busy,
                    disabled: busy || !ready,
                    notice: error,
                    noticeIsError: true
                ) {
                    UIApplication.shared.endEditing()
                    Task { await submit() }
                }
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .dismissKeyboardOnDrag()
        .navigationPopGuard(disableEdgePop: busy || hasDraftInput)
        .onChange(of: start) { value in if end < value { end = value } }
        .alert("放弃未提交的保养填报？", isPresented: $confirmDiscard) {
            Button("继续编辑", role: .cancel) {}
            Button("放弃", role: .destructive) { dismiss() }
        } message: {
            Text("当前已填写的保养明细尚未提交，返回将丢失这些内容。")
        }
        .push(isPresented: $chooseEquipment) {
            EquipmentSearchScreen(onSelect: { row in
                let id = Net.str(row, "id")
                if !id.isEmpty { equipment = FormOption(id: id, name: Net.str(row, "equipmentname")) }
            })
        }
        .push(isPresented: $chooseStaff) {
            UserPickerScreen(multiple: true, preselected: staff) { selectedStaff = $0 }
        }
    }

    private func submit() async {
        guard !busy, ready, let equipment else { return }
        let amount = cost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsedAmount = parseNonNegativeDecimal(amount) else {
            Haptics.warning()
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
            guard Net.isOK(raw) else { throw APIError.message(Net.message(raw, fallback: "保养明细提交未完成，请重试")) }
            Haptics.success()
            app.show("保养明细已提交")
            onSaved()
            dismiss()
        } catch {
            Haptics.error()
            self.error = error.localizedDescription
        }
    }
}

private struct LabeledContentRow<Content: View>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let title: String
    let content: () -> Content

    init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    var body: some View {
        if dynamicTypeSize >= .xxLarge {
            VStack(alignment: .leading, spacing: 6) {
                Text(title).foregroundStyle(.secondary)
                content().multilineTextAlignment(.leading)
            }
        } else {
            HStack(spacing: 8) {
                Text(title)
                    .fixedSize(horizontal: true, vertical: false)
                    .lineLimit(2)
                content()
                    .multilineTextAlignment(.trailing)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)
            }
        }
    }
}

private struct WorkOrderValueRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let name: String
    let value: String

    var body: some View {
        Group {
            if dynamicTypeSize >= .xxLarge {
                VStack(alignment: .leading, spacing: 4) {
                    Text(name)
                    Text(value.isEmpty ? "—" : value)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(name)
                        .layoutPriority(1)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Text(value.isEmpty ? "—" : value)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                }
            }
        }
        .listRowSeparatorTint(Color(uiColor: .separator))
    }
}

func workOrderValue(_ name: String, _ value: String) -> some View {
    WorkOrderValueRow(name: name, value: value)
}

private struct StarRatingRowView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let title: String
    @Binding var rating: Int

    var body: some View {
        if dynamicTypeSize >= .xLarge {
            VStack(alignment: .leading, spacing: 8) {
                Text(title)
                starsView(size: 38, height: 44, spacing: 4)
            }
            .padding(.vertical, 2)
        } else {
            HStack(spacing: 8) {
                Text(title)
                    .layoutPriority(1)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 4)
                starsView(size: 32, height: 36, spacing: 2)
            }
        }
    }

    private func starsView(size: CGFloat, height: CGFloat, spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            ForEach(1...5, id: \.self) { star in
                Button {
                    Haptics.selection()
                    rating = star
                } label: {
                    Image(systemName: star <= rating ? "star.fill" : "star")
                        .font(.system(size: 19))
                        .foregroundStyle(star <= rating ? C.warnOrange : C.sub.opacity(0.45))
                        .frame(width: size, height: height)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("\(title) \(star) 星")
                .accessibilityAddTraits(star <= rating ? .isSelected : [])
            }
        }
    }
}

private func starRatingRow(_ title: String, rating: Binding<Int>) -> some View {
    StarRatingRowView(title: title, rating: rating)
}

private func parseNonNegativeDecimal(_ raw: String) -> Decimal? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return Decimal(0) }
    guard NumericInputParser.parseNonNegativeCurrency(trimmed) != nil else { return nil }
    let normalized = NumericInputParser.normalize(trimmed)
    let stripped = normalized.hasPrefix("+") ? String(normalized.dropFirst()) : normalized
    guard let parsed = Decimal(string: stripped, locale: Locale(identifier: "en_US_POSIX")),
          !parsed.isNaN, parsed >= 0 else {
        return nil
    }
    return parsed
}

func workOrderSubmit(_ title: String, busy: Bool, action: @escaping () -> Void) -> some View {
    WorkOrderSubmitBar(title: title, busy: busy, action: action)
}
