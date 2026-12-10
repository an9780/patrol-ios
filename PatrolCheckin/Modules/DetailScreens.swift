import QuickLook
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

/// 把 JSON 字典转成可读行：按固定语义顺序翻译已知字段，过滤内部技术列，避免泄露英文数据库列名
func makeDetailFields(_ d: [String: Any], order: [String: String] = [:]) -> [DetailField] {
    let defaultOrder: [(String, String)] = [
        ("name", "名称"),
        ("unitName", "单位"),
        ("pSectionName", "工艺段"),
        ("processSectionName", "工艺段"),
        ("equipmentName", "设备"),
        ("mpointName", "测点"),
        ("typeName", "类型"),
        ("type", "类型"),
        ("status", "状态"),
        ("alarmLevel", "报警级别"),
        ("alarmType", "报警类型"),
        ("contents", "内容"),
        ("content", "内容"),
        ("describe", "描述"),
        ("abnormityDescription", "异常描述"),
        ("problemcontent", "问题内容"),
        ("problemresult", "处理结果"),
        ("remark", "备注"),
        ("maintenanceMan", "维保人"),
        ("insuserName", "创建人"),
        ("insdt", "创建时间"),
        ("stdt", "开始时间"),
        ("eddt", "结束时间"),
        ("finishDt", "完成时间"),
        ("passstatus", "审核结果"),
        ("auditopinion", "审核意见"),
        ("work_evaluate", "工作评价"),
        ("id", "编号"),
    ]

    var out: [DetailField] = []
    var used = Set<String>()

    func appendField(_ k: String, label: String) {
        guard !used.contains(k), let v = d[k] else { return }
        let s = stringify(v).trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty || s == "null" || s == "<null>" { return }
        out.append(DetailField(key: k, label: label, value: s))
        used.insert(k)
    }

    // 1) 调用方显式传入的字段优先（按 key 稳定排序）
    for k in order.keys.sorted() {
        if let label = order[k] { appendField(k, label: label) }
    }
    // 2) 默认固定中文顺序字段
    for (k, label) in defaultOrder {
        appendField(k, label: label)
    }
    // 3) 兜底：若完全没有任何已知字段，再展示可读标量（过滤常见内部 ID/技术列）
    if out.isEmpty {
        let ignored = Set(["delFlag", "delflag", "version", "tenantId", "companyId", "companyid",
                           "unitId", "unitid", "createUserId", "updateUserId", "processInstanceId", "taskId"])
        for (k, v) in d.sorted(by: { $0.key < $1.key }) {
            if used.contains(k) || ignored.contains(k) || k.hasPrefix("_") || k.lowercased().hasSuffix("id") { continue }
            if v is [String: Any] || v is [[String: Any]] { continue }
            let s = stringify(v).trimmingCharacters(in: .whitespacesAndNewlines)
            if s.isEmpty || s == "null" || s == "<null>" || s == "0" || s == "false" { continue }
            out.append(DetailField(key: k, label: k, value: s))
        }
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
        .padding(14)
        .elevatedCard(cornerRadius: 16)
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
            let any = try await Net.shared.query(path, params)
            var d = Net.dict(any)
            // 常见包裹：result / data
            if let row = Net.array(d, key: "result").first { d = row }
            else if let r = d["result"] as? [String: Any] { d = r }
            else if let r = d["data"] as? [String: Any] { d = r }
            raw = d
            fields = makeDetailFields(d, order: labelOrder)
        } catch {
            if !Task.isCancelled && !(error is CancellationError) {
                self.error = error.localizedDescription
            }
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

struct WorkOrderFlowEntry: Identifiable {
    let id: Int
    let node: String
    let record: String
    let user: String
    let time: String
    let files: [FlowFileItem]

    static func decode(_ response: [String: Any]) -> [Self] {
        Net.array(response, key: "businessUnitRecords").enumerated().map { index, row in
            var paths = Set<String>()
            let files = Net.array(row, key: "files").compactMap { file -> FlowFileItem? in
                let path = Net.str(file, "filepath")
                guard !path.isEmpty, paths.insert(path).inserted else { return nil }
                let name = Net.str(file, "filename")
                return FlowFileItem(id: path, filename: name.isEmpty ? String(path.split(separator: "/").last ?? "附件") : name,
                                    filepath: path)
            }
            return Self(id: index, node: Net.str(row, "taskName"), record: Net.str(row, "record"),
                        user: Net.str(Net.dict(row["user"]), "caption"), time: Net.str(row, "insdt"), files: files)
        }
    }
}

struct WorkOrderFlowSection: View {
    let flow: [WorkOrderFlowEntry]
    @State private var openingFile: String?
    @State private var downloadedCache: [String: URL] = [:]
    @State private var previewFile: URL?
    @State private var attachmentError: String?

    var body: some View {
        Section("流程记录") {
            if flow.isEmpty {
                Text("暂无流程记录").foregroundStyle(.secondary)
            }
            ForEach(flow) { entry in
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "circle.fill").font(.system(size: 8))
                        .foregroundStyle(C.bar).padding(.top, 6).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(entry.node.isEmpty ? "流程节点" : entry.node).font(.subheadline.weight(.semibold))
                        if !entry.record.isEmpty { Text(entry.record).font(.subheadline).textSelection(.enabled) }
                        let metadata = [entry.user, String(entry.time.replacingOccurrences(of: "T", with: " ").prefix(16))].filter { !$0.isEmpty }.joined(separator: "  ")
                        if !metadata.isEmpty { Text(metadata).font(.footnote).foregroundStyle(.secondary) }
                        ForEach(entry.files) { file in
                            Button { Task { await openFlowFile(file) } } label: {
                                HStack(spacing: 6) {
                                    Label(file.filename, systemImage: "paperclip")
                                    if openingFile == file.id { ProgressView().scaleEffect(0.8) }
                                }
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            if let attachmentError { Text(attachmentError).font(.footnote).foregroundStyle(.red) }
        }
        .quickLookPreview($previewFile)
    }

    private func openFlowFile(_ file: FlowFileItem) async {
        if let cached = downloadedCache[file.filepath], FileManager.default.fileExists(atPath: cached.path) {
            previewFile = cached
            return
        }
        guard openingFile == nil else { return }
        openingFile = file.id
        attachmentError = nil
        defer { openingFile = nil }
        do {
            let url = try await Net.shared.downloadTaskAttachment(path: file.filepath, displayName: file.filename)
            downloadedCache[file.filepath] = url
            previewFile = url
        } catch {
            attachmentError = error.localizedDescription
        }
    }
}

struct HistoryDetailScreen: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var app: AppState
    let record: [String: Any]
    let abnormal: Bool
    @State private var detail: [String: Any] = [:]
    @State private var loading = true
    @State private var error: String?
    @State private var flow: [WorkOrderFlowEntry] = []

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
                    let materials = first(Net.str(detail, "materialOpinion"), Net.str(record, "materialOpinion"))
                    if !materials.isEmpty { workOrderValue("材料使用", materials) }
                }
                if abnormal && !recordID.isEmpty { WorkOrderAttachments(masterID: recordID, abnormal: true) }
                if (!abnormal && !loading && error == nil) || !flow.isEmpty { WorkOrderFlowSection(flow: flow) }
            }
            .softScrollEdges(.vertical)
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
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
            try Task.checkCancellation()
            let resolved = Self.detailResponse(raw)
            let maintenance = Net.dict(resolved["maintenanceDetail"])
            detail = maintenance.isEmpty ? resolved : maintenance
            flow = WorkOrderFlowEntry.decode(resolved)
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    nonisolated static func detailResponse(_ raw: Any) -> [String: Any] {
        let root = Net.dict(raw)
        if let rows = Net.objectRows(root["result"]) ?? Net.objectRows(raw) { return rows.first ?? [:] }
        let result = Net.dict(root["result"])
        let data = Net.dict(root["data"])
        return !result.isEmpty ? result : (!data.isEmpty ? data : root)
    }
}
