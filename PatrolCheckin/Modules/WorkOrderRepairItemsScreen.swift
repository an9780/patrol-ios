import SwiftUI

struct WorkOrderRepairItemsScreen: View {
    let recordID: String
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var devices: [Device] = []
    @State private var selectedID = ""
    @State private var faults: [Fault] = []
    @State private var parts: [Part] = []
    @State private var taskDescription = ""
    @State private var loading = true
    @State private var saving = false
    @State private var loadedDeviceID = ""
    @State private var message: String?
    @State private var messageIsError = true
    private enum RepairAlert: Identifiable {
        case discardBack
        case switchDevice(String)
        var id: String {
            switch self {
            case .discardBack: return "discard-back"
            case .switchDevice(let next): return "switch-\(next)"
            }
        }
    }

    @State private var initialSnapshot: DraftSnapshot?
    @State private var cachedCatalogParts: [String: [EquipmentPartOption]] = [:]
    @State private var activeAlert: RepairAlert?

    private struct DraftSnapshot: Equatable {
        let taskDescription: String
        let faults: [Fault]
        let parts: [Part]
    }

    private var currentDraftSnapshot: DraftSnapshot {
        DraftSnapshot(taskDescription: taskDescription, faults: faults, parts: parts)
    }

    private var hasUnsavedChanges: Bool {
        guard !loadedDeviceID.isEmpty, let initialSnapshot else { return false }
        return currentDraftSnapshot != initialSnapshot
    }

    private struct Device: Identifiable {
        let id: String
        let name: String
        let recordID: String
        let taskDescription: String
    }

    private struct Fault: Identifiable, Equatable {
        let id: String
        let name: String
        var selected: Bool
        var remark: String
    }

    private struct Part: Identifiable, Equatable {
        let id: String
        let name: String
        var detail: String = ""
        var quantity: String
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "故障部件登记", back: {
                guard !saving else { return }
                if hasUnsavedChanges { activeAlert = .discardBack } else { dismiss() }
            })
            Form {
                if !devices.isEmpty {
                    Picker("设备", selection: Binding(
                        get: { selectedID },
                        set: { nextID in
                            guard nextID != selectedID else { return }
                            if hasUnsavedChanges {
                                activeAlert = .switchDevice(nextID)
                            } else {
                                selectedID = nextID
                            }
                        }
                    )) {
                        ForEach(devices) { Text($0.name).tag($0.id) }
                    }
                    .pickerStyle(.menu)
                    .disabled(saving)
                    .listRowBackground(C.surface)
                }
                if loading {
                    ProgressView("正在读取登记内容")
                        .listRowBackground(C.surface)
                }
                if !loading && loadedDeviceID.isEmpty {
                    if devices.isEmpty && !messageIsError {
                        Text(message ?? "此工单暂无可登记的设备")
                            .foregroundStyle(.secondary)
                            .listRowBackground(C.surface)
                    }
                    Button("重新读取") {
                        Task {
                            if devices.isEmpty { await loadDevices() }
                            else { await loadDetails(selectedID) }
                        }
                    }
                    .foregroundStyle(C.barAccent)
                    .listRowBackground(C.surface)
                }
                if !loadedDeviceID.isEmpty && loadedDeviceID == selectedID {
                    Section("任务描述") {
                        TextField("填写任务描述", text: $taskDescription)
                    }
                    .listRowBackground(C.surface)
                    Section("故障项目") {
                        ForEach($faults) { $fault in
                            Toggle(fault.name, isOn: $fault.selected)
                                .tint(C.bar)
                            if fault.selected {
                                TextField("备注", text: $fault.remark)
                            }
                        }
                        if faults.isEmpty { Text("暂无故障项目").foregroundStyle(.secondary) }
                    }
                    .listRowBackground(C.surface)
                    Section("更换备件") {
                        ForEach($parts) { $part in
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(part.name)
                                        .foregroundStyle(C.text)
                                    if !part.detail.isEmpty {
                                        Text(part.detail)
                                            .font(.caption2)
                                            .foregroundStyle(C.sub)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 6)
                                let qty = NumericInputParser.parseNonNegativeInt(part.quantity) ?? 0
                                HStack(spacing: 2) {
                                    Button {
                                        Haptics.selection()
                                        let next = max(0, qty - 1)
                                        part.quantity = next == 0 ? "" : String(next)
                                    } label: {
                                        Image(systemName: "minus.circle.fill")
                                            .font(.system(size: 22))
                                            .foregroundStyle(qty > 0 ? C.barAccent : C.mutedIcon.opacity(0.45))
                                            .frame(width: 44, height: 44)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.borderless)
                                    .disabled(qty == 0)
                                    .accessibilityLabel("减少 \(part.name) 数量")

                                    TextField("0", text: $part.quantity)
                                        .keyboardType(.numberPad)
                                        .multilineTextAlignment(.center)
                                        .monospacedDigit()
                                        .frame(width: 44)
                                        .accessibilityLabel("\(part.name) 数量")

                                    Button {
                                        Haptics.selection()
                                        part.quantity = String(min(9999, qty + 1))
                                    } label: {
                                        Image(systemName: "plus.circle.fill")
                                            .font(.system(size: 22))
                                            .foregroundStyle(C.barAccent)
                                            .frame(width: 44, height: 44)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.borderless)
                                    .accessibilityLabel("增加 \(part.name) 数量")
                                }
                            }
                        }
                        if parts.isEmpty { Text("暂无可选备件").foregroundStyle(.secondary) }
                    }
                    .listRowBackground(C.surface)
                }
            }
            .hideScrollBackground()
            .background(C.bg)
            .softScrollEdges(.vertical)
            .disabled(saving)
            .dismissKeyboardOnDrag()
            .safeAreaInset(edge: .bottom, spacing: 0) {
                WorkOrderSubmitBar(
                    title: "保存登记",
                    busy: saving,
                    busyTitle: "保存中…",
                    disabled: saving || loading || loadedDeviceID.isEmpty || loadedDeviceID != selectedID,
                    notice: message,
                    noticeIsError: messageIsError
                ) {
                    UIApplication.shared.endEditing()
                    Task { await save() }
                }
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .navigationPopGuard(disableEdgePop: saving || hasUnsavedChanges)
        .alert(item: $activeAlert) { alert in
            switch alert {
            case .discardBack:
                return Alert(
                    title: Text("放弃未保存的修改？"),
                    message: Text("当前故障部件登记尚未保存，返回后未保存的修改将丢失。"),
                    primaryButton: .destructive(Text("放弃并返回")) { dismiss() },
                    secondaryButton: .cancel(Text("继续编辑"))
                )
            case .switchDevice(let next):
                return Alert(
                    title: Text("放弃未保存的修改？"),
                    message: Text("当前设备的故障部件登记尚未保存，切换设备后未保存的修改将丢失。"),
                    primaryButton: .destructive(Text("切换设备")) { selectedID = next },
                    secondaryButton: .cancel(Text("继续编辑"))
                )
            }
        }
        .task {
            if devices.isEmpty { await loadDevices() }
        }
        .task(id: selectedID) {
            if !selectedID.isEmpty, loadedDeviceID != selectedID { await loadDetails(selectedID) }
        }
    }

    private func loadDevices() async {
        loading = true
        message = nil
        do {
            let raw = try await Net.shared.getQuery(
                "SIPAIIS_Equipment/maintenancePlanRecordEquipment/getList", ["recordId": recordID])
            try Task.checkCancellation()
            guard let rows = Net.objectRows(Net.dict(raw)["result"]) else {
                throw APIError.message(Net.message(raw, fallback: "未获取到工单设备"))
            }
            var ids = Set<String>()
            devices = rows.compactMap {
                let id = Net.str($0, "equipmentId")
                let workRecord = Net.str($0, "recordId")
                guard !id.isEmpty, !workRecord.isEmpty, ids.insert(id).inserted else { return nil }
                let name = Net.str($0, "equipmentName")
                return Device(id: id, name: name.isEmpty ? id : name, recordID: workRecord,
                              taskDescription: PlantReadingValue.clean(Net.str($0, "taskDesc")))
            }
            if let first = devices.first?.id {
                // `.task(id: selectedID)` triggers `loadDetails(first)` cleanly without firing duplicate concurrent fetches.
                selectedID = first
            } else {
                selectedID = ""
                loading = false
                messageIsError = false
                message = "此工单暂无可登记的设备"
            }
        } catch {
            loading = false
            if !Task.isCancelled && !(error is CancellationError) {
                messageIsError = true
                message = error.localizedDescription
            }
        }
    }

    private func loadDetails(_ id: String, quiet: Bool = false, reuseParts: Bool = false) async {
        guard let device = devices.first(where: { $0.id == id }) else {
            loading = false
            return
        }
        if !quiet {
            loading = true
            loadedDeviceID = ""
            message = nil
        }
        defer { if id == selectedID && !Task.isCancelled { loading = false } }
        do {
            var knownParts: [EquipmentPartOption]? = reuseParts ? cachedCatalogParts[id] : nil
            if knownParts == nil, let cached = await EquipmentPartsCatalogCache.shared.load(equipmentId: id), cached.isFresh {
                knownParts = cached.value
                cachedCatalogParts[id] = cached.value
            }
            let faultRaw: Any
            let catalogParts: [EquipmentPartOption]
            if let knownParts {
                faultRaw = try await Net.shared.getQuery(
                    "SIPAIIS_Equipment/maintenancePlanRecordEquipment/getRecordEmAndFaultBlockList.do",
                    ["equipmentId": id, "recordId": recordID])
                catalogParts = knownParts
            } else {
                async let faultReply = Net.shared.getQuery(
                    "SIPAIIS_Equipment/maintenancePlanRecordEquipment/getRecordEmAndFaultBlockList.do",
                    ["equipmentId": id, "recordId": recordID])
                async let partReply = Net.shared.getQuery(
                    "SIPAIIS_Equipment/equipment/equipmentParts/selectEquipmentById.do", ["id": id])
                let (fetchedFault, partRaw) = try await (faultReply, partReply)
                faultRaw = fetchedFault
                let partResult = Net.dict(Net.dict(partRaw)["result"])
                guard let partRows = Net.objectRows(partResult["equipmentPartsList"]) else {
                    throw APIError.message("未获取到故障项目或备件列表")
                }
                let decodedParts = EquipmentPartOption.decodeRows(partRows)
                catalogParts = decodedParts
                cachedCatalogParts[id] = decodedParts
                EquipmentPartsCatalogCache.shared.save(decodedParts, equipmentId: id)
            }
            try Task.checkCancellation()
            guard id == selectedID else { return }
            let faultResult = Net.dict(Net.dict(faultRaw)["result"])
            guard let faultRows = Net.objectRows(faultResult["faults"]) else {
                throw APIError.message("未获取到故障项目或备件列表")
            }
            let savedRecord = Net.dict(faultResult["record"])
            let savedParts = Net.array(savedRecord, key: "changePartsList")
            var quantities: [String: String] = [:]
            for row in savedParts {
                let id = Net.str(row, "id")
                let rawNum = Net.str(row, "num").trimmingCharacters(in: .whitespacesAndNewlines)
                if let n = Int(rawNum), n > 0 {
                    quantities[id] = String(n)
                } else if let d = Double(rawNum), d.isFinite, d > 0 {
                    let rounded = Int(d.rounded())
                    if rounded > 0 { quantities[id] = String(rounded) }
                }
            }
            var faultIDs = Set<String>()
            faults = faultRows.compactMap {
                let key = Net.str($0, "id")
                guard !key.isEmpty, faultIDs.insert(key).inserted else { return nil }
                let name = Net.str($0, "maintenanceContent")
                return Fault(id: key, name: name.isEmpty ? key : name, selected: Net.str($0, "status") == "1",
                             remark: PlantReadingValue.clean(Net.str($0, "remark")))
            }
            var partIDs = Set<String>()
            parts = catalogParts.compactMap { option in
                let key = option.partsId
                guard !key.isEmpty, partIDs.insert(key).inserted else { return nil }
                let name = option.partsName
                return Part(id: key, name: name.isEmpty ? key : name, detail: option.detailText, quantity: quantities[key] ?? "")
            }
            for (key, quantity) in quantities.sorted(by: { $0.key < $1.key }) where !key.isEmpty && !partIDs.contains(key) {
                parts.append(Part(id: key, name: key, quantity: quantity))
            }
            taskDescription = savedRecord["taskDesc"] == nil ? device.taskDescription
                : PlantReadingValue.clean(Net.str(savedRecord, "taskDesc"))
            loadedDeviceID = id
            initialSnapshot = currentDraftSnapshot
        } catch {
            if !Task.isCancelled && !(error is CancellationError), id == selectedID {
                messageIsError = true
                message = error.localizedDescription
            }
        }
    }

    private func save() async {
        guard !saving, !loading, loadedDeviceID == selectedID,
              let device = devices.first(where: { $0.id == selectedID }) else { return }
        var normalizedParts: [(id: String, num: String)] = []
        for part in parts {
            let trimmed = part.quantity.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            guard let count = NumericInputParser.parseNonNegativeInt(trimmed) else {
                Haptics.warning()
                messageIsError = true
                message = "「\(part.name)」的数量请输入有效整数，留空或填 0 表示未更换。"
                return
            }
            if count > 0 {
                normalizedParts.append((id: part.id, num: String(count)))
            }
        }
        let payload: [String: Any] = [
            "recordId": device.recordID, "equipmentId": device.id,
            "taskDesc": taskDescription.trimmingCharacters(in: .whitespacesAndNewlines),
            "dataList": faults.filter(\.selected).map { ["id": $0.id, "status": "1", "remark": $0.remark] },
            "changePartsList": normalizedParts.map { ["id": $0.id, "num": $0.num] }
        ]
        saving = true
        message = nil
        messageIsError = true
        do {
            let raw = try await Net.shared.postJSONArray(
                "SIPAIIS_Equipment/maintenancePlanRecordEquipment/updateRecordEmFaultBlock.do", [payload])
            guard Net.str(Net.dict(raw), "code") == "1" else {
                throw APIError.message(Net.message(raw, fallback: "保存未完成，请重试"))
            }
            saving = false
            Haptics.success()
            messageIsError = false
            message = "登记已保存"
            app.show("故障部件登记已保存", style: .success)
            initialSnapshot = currentDraftSnapshot
            await loadDetails(device.id, quiet: true, reuseParts: true)
        } catch {
            saving = false
            if !(error is CancellationError) {
                Haptics.error()
                messageIsError = true
                message = error.localizedDescription
            }
        }
    }
}
