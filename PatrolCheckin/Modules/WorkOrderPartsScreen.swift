import SwiftUI

struct WorkOrderPartsScreen: View {
    var unitOverride: String = ""
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var equipment: FormOption?
    @State private var choosingEquipment = false
    @State private var parts: [[String: Any]] = []
    @State private var name = ""
    @State private var code = ""
    @State private var specification = ""
    @State private var loading = false
    @State private var hasLoaded = false
    @State private var saving = false
    @State private var loadedEquipmentID = ""
    @State private var error: String?
    @State private var confirmSave = false
    private enum Field: Hashable { case name, code, specification }
    @FocusState private var focusedField: Field?

    private var targetUnit: String {
        unitOverride.isEmpty ? app.unit : unitOverride
    }

    private var canSave: Bool {
        equipment != nil && !saving
            && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var hasDraftInput: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !specification.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "设备备件", back: { if !saving { dismiss() } })
            Form {
                Section("设备") {
                    Button(equipment?.name ?? "选择设备") { choosingEquipment = true }.disabled(saving)
                }
                .listRowBackground(C.surface)
                if equipment != nil {
                    Section("已登记备件") {
                        if loading && !hasLoaded && parts.isEmpty { ProgressView("正在读取备件") }
                        if parts.isEmpty && !loading && error == nil { Text("暂无备件").foregroundStyle(.secondary) }
                        ForEach(parts.enumerated().map { idx, part in
                            let pid = Net.str(part, "partsId")
                            let pname = Net.str(part, "partsName")
                            let spec = Net.str(part, "partsSpecification")
                            return (id: pid.isEmpty ? "part-\(idx)-\(pname)" : "\(pid)-\(idx)", name: pname, detail: [spec, pid].filter { !$0.isEmpty }.joined(separator: " · "))
                        }, id: \.id) { row in
                            workOrderValue(row.name, row.detail)
                        }
                    }
                    .listRowBackground(C.surface)
                    Section("新增备件") {
                        TextField("备件名称", text: $name)
                            .submitLabel(.next)
                            .focused($focusedField, equals: .name)
                            .onSubmit { focusedField = .code }
                        TextField("备件编号", text: $code)
                            .submitLabel(.next)
                            .focused($focusedField, equals: .code)
                            .onSubmit { focusedField = .specification }
                        TextField("规格型号", text: $specification)
                            .submitLabel(.done)
                            .focused($focusedField, equals: .specification)
                            .onSubmit { focusedField = nil }
                    }
                    .disabled(saving)
                    .listRowBackground(C.surface)
                }
            }
            .hideScrollBackground()
            .background(C.bg)
            .softScrollEdges(.bottom)
            .refreshable { if let equipment { await load(equipment.id, quiet: true) } }
            .dismissKeyboardOnDrag()
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let equipment {
                    let missingHint: String? = (!canSave && !saving && error == nil && hasLoaded)
                        ? "请填写备件名称与编号"
                        : nil
                    WorkOrderSubmitBar(
                        title: saving ? "正在保存…" : "保存备件",
                        busy: saving,
                        busyTitle: "正在保存…",
                        disabled: !canSave,
                        notice: error ?? missingHint,
                        noticeIsError: error != nil,
                        noticeActionTitle: (!hasLoaded && error != nil && !loading) ? "重新读取" : nil,
                        noticeAction: (!hasLoaded && error != nil && !loading) ? { Task { await load(equipment.id) } } : nil
                    ) {
                        focusedField = nil
                        confirmSave = true
                    }
                }
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .navigationPopGuard(disableEdgePop: saving || hasDraftInput)
        .alert("登记备件", isPresented: $confirmSave) {
            Button("取消", role: .cancel) {}
            Button("确认保存") {
                if let equipment { Task { await save(for: equipment) } }
            }
        } message: {
            Text("确认将备件登记到「\(equipment?.name ?? "")」？")
        }
        .push(isPresented: $choosingEquipment) {
            EquipmentSearchScreen(unitOverride: targetUnit, onSelect: { row in
                let id = Net.str(row, "id")
                guard !id.isEmpty else { return }
                let changed = equipment?.id != id
                equipment = FormOption(id: id, name: Net.str(row, "equipmentname"))
                if changed || error != nil {
                    parts = []
                    hasLoaded = false
                    loadedEquipmentID = ""
                }
                error = nil
                name = ""
                code = ""
                specification = ""
            })
        }
        .task(id: equipment?.id) {
            if let equipment, (loadedEquipmentID != equipment.id || !hasLoaded || error != nil) {
                await load(equipment.id)
            }
        }
    }

    private func load(_ id: String, quiet: Bool = false) async {
        if !quiet { loading = true }
        defer { if equipment?.id == id { loading = false } }
        do {
            let raw = try await Net.shared.getQuery("SIPAIIS_Equipment/equipment/equipmentParts/getList.do", [
                "equipmentId": id, "unit_id": targetUnit, "partsId": "", "search_name": "",
                "rows": "50", "page": "1", "order": "asc", "sort": ""
            ])
            try Task.checkCancellation()
            guard equipment?.id == id else { return }
            let root = Net.dict(raw)
            let result = Net.dict(root["result"])
            guard let rows = Net.objectRows(root["rows"] ?? result["rows"] ?? root["result"] ?? raw) else {
                throw APIError.message(Net.message(raw, fallback: "未获取到设备备件列表"))
            }
            parts = rows
            hasLoaded = true
            loadedEquipmentID = id
            error = nil
        } catch {
            if !Task.isCancelled && !(error is CancellationError), equipment?.id == id { self.error = error.localizedDescription }
        }
    }

    private func save(for selected: FormOption) async {
        let partName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let partCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !saving, equipment?.id == selected.id, !targetUnit.isEmpty, !partName.isEmpty, !partCode.isEmpty else { return }
        saving = true
        error = nil
        do {
            let raw = try await Net.shared.post("SIPAIIS_Equipment/equipment/equipmentParts/save.do", [
                "equipmentId": selected.id, "unitId": targetUnit, "partsName": partName,
                "partsId": partCode, "partsSpecification": specification.trimmingCharacters(in: .whitespacesAndNewlines)
            ])
            guard Net.isOK(raw) else { throw APIError.message(Net.message(raw, fallback: "备件保存未完成，请重试")) }
            name = ""
            code = ""
            specification = ""
            saving = false
            Haptics.success()
            app.show("备件已保存")
            await load(selected.id, quiet: true)
        } catch {
            saving = false
            if !(error is CancellationError) { self.error = error.localizedDescription }
        }
    }
}
