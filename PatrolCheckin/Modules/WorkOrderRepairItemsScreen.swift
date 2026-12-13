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

    private struct Device: Identifiable {
        let id: String
        let name: String
        let recordID: String
        let taskDescription: String
    }

    private struct Fault: Identifiable {
        let id: String
        let name: String
        var selected: Bool
        var remark: String
    }

    private struct Part: Identifiable {
        let id: String
        let name: String
        var quantity: String
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "故障部件登记", back: { if !saving { dismiss() } })
            Form {
                if !devices.isEmpty {
                    Picker("设备", selection: $selectedID) {
                        ForEach(devices) { Text($0.name).tag($0.id) }
                    }
                    .disabled(saving)
                }
                if loading { ProgressView("正在读取登记内容") }
                if let message { Text(message).foregroundStyle(.secondary) }
                if !loading && loadedDeviceID.isEmpty {
                    Button("重新读取") {
                        Task {
                            if devices.isEmpty { await loadDevices() }
                            else { await loadDetails(selectedID) }
                        }
                    }
                }
                if !loadedDeviceID.isEmpty && loadedDeviceID == selectedID {
                    Section("任务描述") {
                        TextField("填写任务描述", text: $taskDescription)
                    }
                    Section("故障项目") {
                        ForEach($faults) { $fault in
                            Toggle(fault.name, isOn: $fault.selected)
                            if fault.selected {
                                TextField("备注", text: $fault.remark)
                            }
                        }
                        if faults.isEmpty { Text("暂无故障项目").foregroundStyle(.secondary) }
                    }
                    Section("更换备件") {
                        ForEach($parts) { $part in
                            HStack(spacing: 10) {
                                Text(part.name)
                                    .foregroundStyle(.primary)
                                Spacer(minLength: 8)
                                TextField("数量", text: $part.quantity)
                                    .keyboardType(.numberPad)
                                    .multilineTextAlignment(.trailing)
                                    .frame(width: 72)
                            }
                        }
                        if parts.isEmpty { Text("暂无可选备件").foregroundStyle(.secondary) }
                    }
                }
            }
            .hideScrollBackground()
            .background(C.bg)
            .softScrollEdges(.bottom)
            .disabled(saving)
            .dismissKeyboardOnDrag()
            .safeAreaInset(edge: .bottom, spacing: 0) {
                workOrderSubmit("保存登记", busy: saving) { Task { await save() } }
                    .disabled(saving || loading || loadedDeviceID.isEmpty || loadedDeviceID != selectedID)
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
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
                throw APIError.message(Net.message(raw, fallback: "后台未返回工单设备"))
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
                selectedID = first
                await loadDetails(first)
            } else {
                selectedID = ""
                loading = false
                message = "此工单暂无可登记的设备"
            }
        } catch {
            loading = false
            if !Task.isCancelled { message = error.localizedDescription }
        }
    }

    private func loadDetails(_ id: String, quiet: Bool = false) async {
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
            async let faultReply = Net.shared.getQuery(
                "SIPAIIS_Equipment/maintenancePlanRecordEquipment/getRecordEmAndFaultBlockList.do",
                ["equipmentId": id, "recordId": recordID])
            async let partReply = Net.shared.getQuery(
                "SIPAIIS_Equipment/equipment/equipmentParts/selectEquipmentById.do", ["id": id])
            let (faultRaw, partRaw) = try await (faultReply, partReply)
            try Task.checkCancellation()
            guard id == selectedID else { return }
            let faultResult = Net.dict(Net.dict(faultRaw)["result"])
            let partResult = Net.dict(Net.dict(partRaw)["result"])
            guard let faultRows = Net.objectRows(faultResult["faults"]),
                  let partRows = Net.objectRows(partResult["equipmentPartsList"]) else {
                throw APIError.message("后台未返回故障项目或备件列表")
            }
            let savedRecord = Net.dict(faultResult["record"])
            let savedParts = Net.array(savedRecord, key: "changePartsList")
            var quantities: [String: String] = [:]
            for row in savedParts { quantities[Net.str(row, "id")] = Net.str(row, "num") }
            var faultIDs = Set<String>()
            faults = faultRows.compactMap {
                let key = Net.str($0, "id")
                guard !key.isEmpty, faultIDs.insert(key).inserted else { return nil }
                let name = Net.str($0, "maintenanceContent")
                return Fault(id: key, name: name.isEmpty ? key : name, selected: Net.str($0, "status") == "1",
                             remark: PlantReadingValue.clean(Net.str($0, "remark")))
            }
            var partIDs = Set<String>()
            parts = partRows.compactMap {
                let key = Net.str($0, "partsId")
                guard !key.isEmpty, partIDs.insert(key).inserted else { return nil }
                let name = Net.str($0, "partsName")
                return Part(id: key, name: name.isEmpty ? key : name, quantity: quantities[key] ?? "")
            }
            for (key, quantity) in quantities.sorted(by: { $0.key < $1.key }) where !key.isEmpty && !partIDs.contains(key) {
                parts.append(Part(id: key, name: key, quantity: quantity))
            }
            taskDescription = savedRecord["taskDesc"] == nil ? device.taskDescription
                : PlantReadingValue.clean(Net.str(savedRecord, "taskDesc"))
            loadedDeviceID = id
        } catch {
            if !Task.isCancelled, id == selectedID { message = error.localizedDescription }
        }
    }

    private func save() async {
        guard !saving, !loading, loadedDeviceID == selectedID,
              let device = devices.first(where: { $0.id == selectedID }) else { return }
        let usedParts = parts.filter { !$0.quantity.trimmingCharacters(in: .whitespaces).isEmpty }
        guard usedParts.allSatisfy({ Int($0.quantity.trimmingCharacters(in: .whitespaces)).map { $0 > 0 } == true }) else {
            let err = "备件数量必须为正整数。留空表示未更换。"
            message = err
            app.show(err)
            return
        }
        let payload: [String: Any] = [
            "recordId": device.recordID, "equipmentId": device.id,
            "taskDesc": taskDescription.trimmingCharacters(in: .whitespacesAndNewlines),
            "dataList": faults.filter(\.selected).map { ["id": $0.id, "status": "1", "remark": $0.remark] },
            "changePartsList": usedParts.map { ["id": $0.id, "num": $0.quantity.trimmingCharacters(in: .whitespaces)] }
        ]
        saving = true
        message = nil
        defer { saving = false }
        do {
            let raw = try await Net.shared.postJSONArray(
                "SIPAIIS_Equipment/maintenancePlanRecordEquipment/updateRecordEmFaultBlock.do", [payload])
            guard Net.str(Net.dict(raw), "code") == "1" else {
                throw APIError.message(Net.message(raw, fallback: "后台未确认保存"))
            }
            await loadDetails(device.id, quiet: true)
            if message == nil {
                Haptics.success()
                message = "登记已保存"
                app.show("故障部件登记已保存")
            }
        } catch {
            message = error.localizedDescription
            app.show(error.localizedDescription)
        }
    }
}
