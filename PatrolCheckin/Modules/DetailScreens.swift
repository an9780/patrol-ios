import QuickLook
import SwiftUI
import UIKit

// MARK: - 工单流程与历史详情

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
        let detailStatus = Net.str(detail, "status").trimmingCharacters(in: .whitespacesAndNewlines)
        let recordStatus = Net.str(record, "status").trimmingCharacters(in: .whitespacesAndNewlines)
        let status = abnormal ? recordStatus : (detailStatus.isEmpty || detailStatus.lowercased() == "null" ? recordStatus : detailStatus)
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
            .hideScrollBackground()
            .background(C.bg)
            .softScrollEdges(.vertical)
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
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
            let root = Net.dict(raw)
            let code = Net.str(root, "code")
            if !code.isEmpty && code != "1" && !Net.isOK(raw) {
                throw APIError.message(Net.message(raw, fallback: "读取处理结果失败"))
            }
            let resolved = Self.detailResponse(raw)
            let maintenance = Net.dict(resolved["maintenanceDetail"])
            detail = maintenance.isEmpty ? resolved : maintenance
            flow = WorkOrderFlowEntry.decode(resolved)
            let symptom = first(Net.str(record, "abnormityDescription"), Net.str(record, "problemcontent"), Net.str(detail, "problemcontent"))
            let resolution = first(Net.str(detail, "problemresult"), Net.str(record, "problemresult"))
            if !symptom.isEmpty {
                AIFaultMemoryStore.shared.recordCase(
                    id: recordID,
                    unitId: app.unit,
                    plantName: app.unitName,
                    sectionName: first(Net.str(Net.dict(record["processSection"]), "name"), Net.str(record, "processSectionName")),
                    equipmentName: first(Net.str(record, "equipmentNames"), Net.str(record, "equipmentName"), Net.str(detail, "equipmentNames")),
                    symptom: symptom,
                    resolution: resolution,
                    recordedAt: String(Net.str(record, "insdt").prefix(10))
                )
            }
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
