import SwiftUI

struct PatrolEquDetailScreen: View {
    @Environment(\.dismiss) private var dismiss
    let point: Point
    let shift: Shift
    let unit: String
    let refreshPoint: () async -> Void

    @State private var inspections: [Inspection] = []
    @State private var readings: [Reading] = []
    @State private var loading = false
    @State private var loaded = false
    @State private var submitting = false
    @State private var submitted = false
    @State private var error: String?

    private struct Inspection: Identifiable {
        let id: String
        let title: String
        let detail: String
        var checked: Bool

        var payload: [String: String] {
            ["id": id, "contents": title, "contentsDetail": detail, "status": checked ? "3" : "1"]
        }
    }

    private struct Reading: Identifiable {
        let id: String
        var data: [String: String]
        var value: String {
            get { data["parmvalue"] ?? "" }
            set { data["parmvalue"] = newValue }
        }
    }

    // 安卓的设备类型点位从任务卡片进入时，所属设备由巡检点编号定位。
    private var identity: [String: String] {
        ["equipmentId": "", "patrolPointId": point.id, "patrolRecordId": shift.id]
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: point.name, back: { if !submitting { dismiss() } })
            List {
                if loading {
                    ProgressView("读取设备检查项")
                }
                if let error {
                    Text(error).foregroundColor(.red)
                    if !loaded && !loading { Button("重新加载") { Task { await load() } } }
                }
                if loaded && inspections.isEmpty && readings.isEmpty {
                    Text("此点位没有配置检查项或抄录项")
                        .foregroundColor(.secondary)
                }
                if !inspections.isEmpty {
                    Section("巡检内容") {
                        ForEach($inspections) { $item in
                            Toggle(isOn: $item.checked) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.title)
                                    if !item.detail.isEmpty {
                                        Text(item.detail).font(.footnote).foregroundColor(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
                if !readings.isEmpty {
                    Section("测点抄录") {
                        ForEach($readings) { $item in
                            TextField(item.data["parmname"] ?? "测点", text: $item.value)
                                .accessibilityLabel(item.data["parmname"] ?? "测点")
                        }
                    }
                }
                if submitted { Label("设备巡检已提交", systemImage: "checkmark.circle.fill").foregroundColor(.green) }
            }
            .listStyle(.insetGrouped)
            .disabled(submitting || submitted || point.isDone)
            Button {
                Task { await submit() }
            } label: {
                HStack {
                    if submitting { ProgressView().tint(.white) }
                    Text(submitted || point.isDone ? "已完成" : submitting ? "正在提交…" : "完成设备巡检")
                }
                .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!loaded || submitting || submitted || point.isDone)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .navigationBarHidden(true)
        .interactiveDismissDisabled(submitting)
        .task { await load() }
    }

    private func load() async {
        guard !loading else { return }
        loading = true
        error = nil
        defer { loading = false }
        do {
            var fields = identity
            fields["type"] = shift.patrolType
            let rawContents = try await Net.shared.query(
                "SIPAIIS_Patrol/timeEfficiency/patrolContentsRecord/getPatrolContents4APP.do", fields)
            fields["unitId"] = unit
            let rawReadings = try await Net.shared.query(
                "SIPAIIS_Patrol/timeEfficiency/patrolMeasurePointRecord/getPatrolMeasurePoint4APP.do", fields)
            let contents = try records(rawContents)
            let meters = try records(rawReadings)
            inspections = try contents.map { row in
                let id = Net.str(row, "id")
                guard !id.isEmpty else { throw APIError.message("后台未返回检查项编号") }
                return Inspection(id: id, title: Net.str(row, "contents"), detail: Net.str(row, "contentsDetail"),
                                  checked: Net.str(row, "status") == "3")
            }
            readings = try meters.map { row in
                let id = Net.str(row, "id")
                let node = row["mPoint"]
                let meta = Net.dict(node is String
                    ? (try? JSONSerialization.jsonObject(with: Data(Net.str(row, "mPoint").utf8))) : node)
                guard !id.isEmpty, !meta.isEmpty else { throw APIError.message("后台未返回抄录项编号或测点资料") }
                var values = ["id": id, "pid": id, "parmvalue": Net.str(row, "mpvalue")]
                for key in ["alarmmax", "alarmmin", "biztype", "measuredt", "mpointcode", "parmname",
                            "unit", "sql", "where", "valuemeaning"] {
                    values[key] = Net.str(meta, key)
                }
                values["signalType"] = Net.str(meta, "signaltype")
                return Reading(id: id, data: values)
            }
            loaded = true
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func records(_ raw: Any) throws -> [[String: Any]] {
        guard let records = Net.objectRows(Net.dict(raw)["result"]) else {
            throw APIError.message(Net.message(raw, fallback: "后台未返回设备巡检清单"))
        }
        return records
    }

    private func submit() async {
        guard loaded, !submitting, !submitted else { return }
        if let restriction = shift.checkInRestriction(at: Date()) { error = restriction; return }
        guard inspections.allSatisfy(\.checked) else {
            error = "请检查并勾选所有检查项后再提交"
            return
        }
        guard readings.allSatisfy({ !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            error = "请填写测点的实测值"
            return
        }
        submitting = true
        error = nil
        defer { submitting = false }
        do {
            if !readings.isEmpty {
                let rows = readings.map { $0.data }
                let payload: [[String: Any]] = rows.map { row in
                    var result: [String: Any] = row
                    result["sel"] = 0
                    return result
                }
                try await saveItems(payload, path: "patrolMeasurePointRecord/updatePatrolMeasurePoint.do")
            }
            if !inspections.isEmpty {
                try await saveItems(inspections.map { $0.payload },
                                    path: "patrolContentsRecord/updatePatrolContents.do")
            }
            let response = try await Net.shared.post(
                "SIPAIIS_Patrol/timeEfficiency/patrolRecord/subEquipment4APP.do", identity)
            try verify(response, fallback: "后台未确认设备巡检提交")
            submitted = true
            await refreshPoint()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func saveItems(_ rows: [[String: Any]], path: String) async throws {
        let serialized = try JSONSerialization.data(withJSONObject: ["re1": rows])
        let response = try await Net.shared.post("SIPAIIS_Patrol/timeEfficiency/" + path,
            ["patrolPointId": point.id, "patrolRecordId": shift.id,
             "json": String(decoding: serialized, as: UTF8.self)])
        try verify(response, fallback: "后台未确认检查项保存")
    }

    private func verify(_ response: Any, fallback: String) throws {
        guard Net.str(Net.dict(response), "code") == "1" else {
            throw APIError.message(Net.message(response, fallback: fallback))
        }
    }
}
