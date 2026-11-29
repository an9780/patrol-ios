import SwiftUI
import UIKit

// MARK: - 通用详情渲染
// 各模块详情接口返回的字段名差异很大，这里统一按「字段名 → 值」渲染，
// 再叠加模块自己的操作按钮。

struct DetailField: Identifiable {
    let key: String
    let label: String
    let value: String
    var id: String { key }
}

/// 把 JSON 字典转成可读行：已知字段翻译成中文，其余原样显示
func makeDetailFields(_ d: [String: Any], order: [String: String] = [:]) -> [DetailField] {
    let labels: [String: String] = order.merging([
        "id": "编号",
        "name": "名称",
        "contents": "内容",
        "content": "内容",
        "describe": "描述",
        "abnormityDescription": "异常描述",
        "problemcontent": "问题内容",
        "problemresult": "处理结果",
        "remark": "备注",
        "status": "状态",
        "type": "类型",
        "typeName": "类型",
        "insdt": "创建时间",
        "insuserName": "创建人",
        "stdt": "开始时间",
        "eddt": "结束时间",
        "finishDt": "完成时间",
        "maintenanceMan": "维保人",
        "equipmentName": "设备",
        "pSectionName": "工艺段",
        "processSectionName": "工艺段",
        "alarmLevel": "报警级别",
        "alarmType": "报警类型",
        "mpointName": "测点",
        "unitName": "单位",
        "work_evaluate": "工作评价",
        "auditopinion": "审核意见",
        "passstatus": "审核结果",
    ]) { a, _ in a }

    var out: [DetailField] = []
    var used = Set<String>()

    // 先按顺序输出已知字段
    for (k, label) in labels {
        guard !used.contains(k), let v = d[k] else { continue }
        let s = stringify(v)
        if s.isEmpty || s == "null" || s == "<null>" { continue }
        out.append(DetailField(key: k, label: label, value: s))
        used.insert(k)
    }
    // 其余标量字段
    for (k, v) in d.sorted(by: { $0.key < $1.key }) {
        if used.contains(k) { continue }
        if v is [String: Any] || v is [[String: Any]] { continue }
        let s = stringify(v)
        if s.isEmpty || s == "null" || s == "<null>" || s == "0" || s == "false" { continue }
        if k.hasPrefix("_") { continue }
        out.append(DetailField(key: k, label: k, value: s))
    }
    return out
}

func stringify(_ v: Any) -> String {
    if let s = v as? String { return s }
    if let b = v as? Bool { return b ? "是" : "否" }
    if let n = v as? NSNumber { return n.stringValue }
    return String(describing: v)
}

struct DetailFieldList: View {
    let fields: [DetailField]
    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(fields.enumerated()), id: \.element.id) { idx, f in
                HStack(alignment: .top, spacing: 10) {
                    Text(f.label)
                        .font(.system(size: 13)).foregroundColor(C.sub)
                        .frame(width: 84, alignment: .leading)
                    Text(f.value)
                        .font(.system(size: 14)).foregroundColor(C.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 9)
                if idx < fields.count - 1 {
                    Divider().opacity(0.4)
                }
            }
        }
        .padding(14).background(Color.white).cornerRadius(10)
    }
}

// MARK: - 通用详情加载器

@MainActor
final class DetailStore: ObservableObject {
    @Published var raw: [String: Any] = [:]
    @Published var fields: [DetailField] = []
    @Published var loading = false
    @Published var error: String?
    @Published var acting = false
    @Published var actMessage: String?

    func load(path: String, params: [String: String], labelOrder: [String: String] = [:]) async {
        loading = true
        error = nil
        do {
            let any = try await Net.shared.post(path, params)
            var d = Net.dict(any)
            // 常见包裹：result / data
            if let row = Net.array(d, key: "result").first { d = row }
            else if let r = d["result"] as? [String: Any] { d = r }
            else if let r = d["data"] as? [String: Any] { d = r }
            raw = d
            fields = makeDetailFields(d, order: labelOrder)
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }

    func rawString(_ key: String) -> String {
        guard let v = raw[key] else { return "" }
        return stringify(v)
    }

    func act(path: String, params: [String: String], json: Bool = false) async -> Bool {
        acting = true
        actMessage = nil
        defer { acting = false }
        do {
            let any = json ? try await Net.shared.postJSON(path, params)
                            : try await Net.shared.post(path, params)
            let d = Net.dict(any)
            let ok = Net.isOK(any)
            if !ok {
                let m = Net.str(d, "msg")
                actMessage = m.isEmpty ? String(describing: any).prefix(160).description : m
            }
            return ok
        } catch {
            actMessage = error.localizedDescription
            return false
        }
    }
}

// MARK: - 维保详情

// MaintainDetailScreen is in WorkOrderScreens.swift.

// MARK: - 排班详情 / 审核

// MARK: - 历史任务详情

struct HistoryDetailScreen: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var app: AppState
    let record: [String: Any]
    let abnormal: Bool
    @State private var detail: [String: Any] = [:]
    @State private var loading = true
    @State private var error: String?

    private var recordID: String { Net.str(record, "id") }

    private func first(_ values: String...) -> String {
        values.first { !$0.isEmpty && $0 != "null" } ?? ""
    }

    private func stamp(_ value: String) -> String {
        guard !value.hasPrefix("1900-01-01"), !value.hasPrefix("0000-") else { return "" }
        return String(value.replacingOccurrences(of: "T", with: " ").prefix(16))
    }

    var body: some View {
        let unit = first(Net.str(Net.dict(record["unit"]), "name"),
                         Net.str(Net.dict(record["company"]), "name"), app.unitName)
        let section = Net.dict(record["processSection"])
        let reporter = first(Net.str(Net.dict(record["insertUser"]), "caption"),
                             Net.str(Net.dict(record["submitUser"]), "caption"), Net.str(record, "insuserName"))
        let description = first(Net.str(record, "abnormityDescription"), Net.str(record, "problemcontent"),
                                Net.str(detail, "problemcontent"))
        let result = first(Net.str(detail, "problemresult"), Net.str(record, "problemresult"))
        let status = Net.str(abnormal ? record : record.merging(detail) { _, new in new }, "status")
        let statusName = ["0": "工单处理中", "1": "已完成", "2": "待处理", "3": "已关闭", "4": "已退回"][status]
        VStack(spacing: 0) {
            BlueHeader(title: abnormal ? "异常记录详情" : "缺陷记录详情", back: { dismiss() })
            Form {
                Section("问题描述") {
                    Text(description.isEmpty ? "暂无描述" : description).textSelection(.enabled)
                    if let statusName { workOrderValue("状态", statusName) }
                }
                Section("上报信息") {
                    workOrderValue("所属厂区", unit)
                    workOrderValue("工艺段", first(Net.str(section, "sname"), Net.str(section, "name"),
                                                  Net.str(record, "processSectionName")))
                    workOrderValue("涉及设备", first(Net.str(record, "equipmentNames"),
                                                    Net.str(record, "equipmentName"), Net.str(detail, "equipmentNames")))
                    workOrderValue("上报人", reporter)
                    workOrderValue("上报时间", stamp(Net.str(record, "insdt")))
                    let number = first(Net.str(detail, "detailNumber"), Net.str(record, "detailNumber"))
                    if !number.isEmpty { workOrderValue("工单编号", number) }
                }
                Section("处理结果") {
                    if loading { ProgressView("正在读取处理结果") }
                    if let error {
                        Text(error).foregroundStyle(.secondary)
                        Button("重试") { Task { await load() } }
                    }
                    if !result.isEmpty {
                        Text(result).textSelection(.enabled)
                    } else if !loading && error == nil {
                        Text("暂无处理结果").foregroundStyle(.secondary)
                    }
                    let finish = stamp(first(Net.str(detail, "actualFinishDate"), Net.str(detail, "solvetime"),
                                             Net.str(record, "solvetime")))
                    if !finish.isEmpty { workOrderValue("完成时间", finish) }
                    let money = first(Net.str(detail, "actualMoney"), Net.str(record, "actualMoney"))
                    if !money.isEmpty { workOrderValue("实际费用", money + " 元") }
                    let remark = Net.str(record, "remark")
                    if !remark.isEmpty { workOrderValue("备注", remark) }
                }
                if abnormal && !recordID.isEmpty { WorkOrderAttachments(masterID: recordID, abnormal: true) }
            }
        }
        .background(C.bg)
        .navigationBarHidden(true)
        .task(id: recordID) { await load() }
    }

    private func load() async {
        loading = true
        error = nil
        defer { loading = false }
        guard !recordID.isEmpty else { return }
        do {
            let path = abnormal ? "getMaintenanceDetailsByAbnormal" : "showMaintenanceDetailView"
            let raw = try await Net.shared.query("SIPAIIS_Equipment/maintenance/\(path).do",
                [abnormal ? "abnormalId" : "id": recordID])
            let root = Net.dict(raw)
            if let rows = Net.objectRows(root["result"]) ?? Net.objectRows(raw) {
                detail = rows.first ?? [:]
            } else {
                let result = Net.dict(root["result"])
                let data = Net.dict(root["data"])
                let resolved = !result.isEmpty ? result : (!data.isEmpty ? data : root)
                let maintenance = Net.dict(resolved["maintenanceDetail"])
                detail = maintenance.isEmpty ? resolved : maintenance
            }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}
