import QuickLook
import SwiftUI

struct FaultDetailScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    let report: GenericRow
    let onChanged: () -> Void

    @State private var handling = 0
    @State private var due = Date()
    @State private var cost = ""
    @State private var solver: FormOption?
    @State private var choosingSolver = false
    @State private var busy = false
    @State private var message: String?

    private let methods = ["内部处理", "外包处理", "联合处理"]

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
                WorkOrderAttachments(masterID: report.id, abnormal: true)
                Section("生成缺陷") {
                    Picker("处理方式", selection: $handling) {
                        ForEach(methods.indices, id: \.self) { Text(methods[$0]).tag($0) }
                    }
                    DatePicker("计划完成日期", selection: $due, displayedComponents: .date)
                        .environment(\.locale, Locale(identifier: "zh_CN"))
                    TextField("计划费用", text: $cost).keyboardType(.decimalPad)
                    Button(solver?.name ?? "选择接收人") { choosingSolver = true }
                    Button("选本人") {
                        solver = FormOption(id: Net.shared.userid, name: app.caption.isEmpty ? app.user : app.caption)
                    }
                    .disabled(Net.shared.userid.isEmpty)
                }
                .disabled(busy)
                if let message { Text(message).font(.footnote).foregroundStyle(.red) }
            }
            workOrderSubmit("生成缺陷", busy: busy) { Task { await createDefect() } }
                .disabled(solver == nil || busy)
        }
        .navigationBarHidden(true)
        .sheet(isPresented: $choosingSolver) {
            UserPickerScreen(multiple: false) { solver = $0.first }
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
                 "companyid": company, "ids": report.id, "faultLibraryId": ""])
            guard Net.isOK(raw) || [1, 2].contains(raw as? Int ?? 0) || ["1", "2"].contains(raw as? String ?? "") else {
                throw APIError.message(Net.message(raw, fallback: "生成缺陷失败"))
            }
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

struct FaultAuditScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    let order: GenericRow
    let title: String
    let onChanged: () -> Void

    @State private var detail: [String: Any] = [:]
    @State private var loading = true
    @State private var busy = false
    @State private var claimed = false
    @State private var loadError: String?
    @State private var actionError: String?
    @State private var chooseTransfer = false
    @State private var transfer: FormOption?

    private var task: [String: Any] { Net.dict(order.raw["task"]) }
    private var state: String { Net.str(task, "status") }
    private var audit: Bool { ["audit", "common_audit"].contains(state) }
    private var supportsHandoff: Bool { ["common_handle", "common_audit"].contains(state) }
    private var assignment: String { Net.str(task, "assignee") }
    private var isUnassigned: Bool { assignment.isEmpty || assignment.lowercased() == "null" }
    private var isMine: Bool { claimed || (!Net.shared.userid.isEmpty && assignment == Net.shared.userid) }
    private var workflow: [String: Any] { Net.dict(detail[audit ? "businessUnitAudit" : "businessUnitHandle"]) }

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
                if !loading && loadError == nil && supportsHandoff {
                    Section("工单操作") {
                        if isMine && !Net.str(workflow, "taskid").isEmpty {
                            Button { chooseTransfer = true } label: {
                                Label("转派工单", systemImage: "person.2")
                            }
                        } else if isUnassigned && !claimed && state == "common_handle" {
                            Button { Task { await act(receiver: nil) } } label: {
                                Label("领取工单", systemImage: "tray.and.arrow.down")
                            }
                        }
                        if busy { ProgressView("正在提交…") }
                        if let actionError { Text(actionError).font(.footnote).foregroundStyle(.red) }
                    }
                    .disabled(busy)
                }
            }
        }
        .navigationBarHidden(true)
        .task(id: order.id) { await load() }
        .sheet(isPresented: $chooseTransfer) {
            UserPickerScreen(multiple: false) { transfer = $0.first }
        }
        .alert(item: $transfer) { person in
            Alert(title: Text("转派工单"), message: Text("将工单转派给\(person.name)"),
                  primaryButton: .default(Text("确认转派")) { Task { await act(receiver: person) } },
                  secondaryButton: .cancel())
        }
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
            Text(contents.isEmpty ? order.title : contents).textSelection(.enabled)
        }
    }

    private func load() async {
        loading = true
        loadError = nil
        defer { loading = false }
        let process = Net.str(Net.dict(order.raw["processInstance"]), "id")
        let unit = Net.str(Net.dict(order.raw["businessEntity"]), "unitId")
        let resolvedProcess = process.isEmpty ? Net.str(task, "processInstanceId") : process
        var params = ["taskId": order.id, "processInstanceId": resolvedProcess]
        if audit { params["unitId"] = unit.isEmpty ? app.unit : unit }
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
        } catch {
            if !Task.isCancelled { loadError = error.localizedDescription }
        }
    }

    private func act(receiver: FormOption?) async {
        guard !busy, supportsHandoff else { return }
        let action: String
        let fields: [String: String]
        if let receiver {
            let taskID = Net.str(workflow, "taskid")
            guard isMine, !taskID.isEmpty else { return }
            action = "changeUser"
            fields = ["taskId": taskID, "userId": receiver.id]
        } else {
            guard state == "common_handle", isUnassigned, !isMine else { return }
            action = "claim"
            fields = ["taskId": order.id]
        }
        busy = true
        actionError = nil
        defer { busy = false }
        do {
            let raw = try await Net.shared.post("SIPAIIS_Base/activiti/workflow/task/\(action).do", fields)
            guard Net.isOK(raw) || raw as? Int == 1 || raw as? String == "1" else {
                throw APIError.message(Net.message(raw, fallback: "后台未确认工单操作"))
            }
            if receiver == nil {
                claimed = true
                app.show("工单已领取")
                await load()
            } else {
                app.show("工单已转派")
            }
            onChanged()
            if receiver != nil { dismiss() }
        } catch {
            actionError = error.localizedDescription
        }
    }
}

private struct WorkOrderAttachments: View {
    let masterID: String
    let abnormal: Bool
    @State private var files: [FlowFileItem] = []
    @State private var loading = true
    @State private var loadError: String?
    @State private var downloadError: String?
    @State private var opening: String?
    @State private var preview: URL?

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
            ForEach(files) { file in
                Button { Task { await open(file) } } label: {
                    HStack {
                        Label(file.filename, systemImage: "paperclip")
                        Spacer()
                        if opening == file.id { ProgressView() }
                    }
                }
                .disabled(opening != nil)
            }
            if let downloadError { Text(downloadError).font(.footnote).foregroundStyle(.red) }
        }
        .task(id: masterID) { await load() }
        .quickLookPreview($preview)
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
                return FlowFileItem(id: path, filename: name.isEmpty ? String(path.split(separator: "/").last ?? "附件") : name,
                                    filepath: path)
            }
        } catch {
            if !Task.isCancelled { loadError = error.localizedDescription }
        }
    }

    private func open(_ file: FlowFileItem) async {
        guard opening == nil else { return }
        opening = file.id
        downloadError = nil
        defer { opening = nil }
        do {
            preview = try await Net.shared.downloadWorkOrderFile(path: file.filepath, namespace: namespace,
                                                                 displayName: file.filename)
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
                        }
                        .padding(.vertical, 5)
                    }
                    Button { showEntryForm = true } label: {
                        Label("新增保养明细", systemImage: "plus.circle")
                    }
                }
            }
            .refreshable { await load() }
        }
        .navigationBarHidden(true)
        .task(id: order.id) { await load() }
        .fullScreenCover(isPresented: $showEntryForm) {
            MaintainFillScreen(maintenanceId: order.id) { Task { await load() } }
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
    @State private var staff: [FormOption] = []
    @State private var chooseEquipment = false
    @State private var chooseStaff = false
    @State private var busy = false
    @State private var error: String?

    private var ready: Bool {
        equipment != nil && !staff.isEmpty && start <= end && !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "保养填报", back: { if !busy { dismiss() } })
            Form {
                Section("保养安排") {
                    DatePicker("开始时间", selection: $start)
                    DatePicker("预计完成", selection: $end, in: start...)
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
            .environment(\.locale, Locale(identifier: "zh_CN"))
            .disabled(busy)
            workOrderSubmit("提交保养明细", busy: busy) { Task { await submit() } }
                .disabled(busy || !ready)
        }
        .navigationBarHidden(true)
        .onChange(of: start) { value in if end < value { end = value } }
        .fullScreenCover(isPresented: $chooseEquipment) {
            EquipmentSearchScreen(onSelect: { row in
                let id = Net.str(row, "id")
                if !id.isEmpty { equipment = FormOption(id: id, name: Net.str(row, "equipmentname")) }
            })
        }
        .sheet(isPresented: $chooseStaff) {
            UserPickerScreen(multiple: true) { staff = $0 }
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
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "Asia/Shanghai")
        format.dateFormat = "yyyy-MM-dd HH:mm:ss"
        do {
            let raw = try await Net.shared.postJSON(
                "SIPAIIS_Equipment/maintenance/insetMaintenanceDetailNoFlow.do",
                ["maintenanceId": "", "maintenanceid": maintenanceId, "equipmentId": equipment.id,
                 "maintenanceMan": staff.map(\.id).joined(separator: ","),
                 "startDate": format.string(from: start), "plannedenddt": format.string(from: end),
                 "planMoney": amount, "problemcontent": instructions.trimmingCharacters(in: .whitespacesAndNewlines)])
            guard Net.isOK(raw) else { throw APIError.message(Net.message(raw, fallback: "后台未确认保养明细")) }
            app.show("保养明细已提交")
            onSaved()
            dismiss()
        } catch {
            self.error = error.localizedDescription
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

func workOrderSubmit(_ title: String, busy: Bool, action: @escaping () -> Void) -> some View {
    Button(action: action) {
        HStack(spacing: 8) {
            if busy { ProgressView().tint(.white) }
            Text(busy ? "提交中…" : title).fontWeight(.semibold)
        }
        .frame(maxWidth: .infinity, minHeight: 30)
    }
    .buttonStyle(.borderedProminent)
    .controlSize(.large)
    .tint(C.bar)
    .padding(.horizontal, 16)
    .padding(.vertical, 9)
    .background(.bar)
}
