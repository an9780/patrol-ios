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

struct MaintainDetailScreen: View {
    @EnvironmentObject var app: AppState
    let maintenanceId: String

    @StateObject private var store = DetailStore()
    @State private var showFill = false
    @State private var maintenanceRows: [GenericRow] = []
    @State private var entriesError: String?

    private let gray08 = Color(hex: 0x646363)
    private let grayT = Color(hex: 0xE5E5E5)

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                C.bar
                Text("维保详情").font(.system(size: 15)).foregroundColor(.white)
            }
            .frame(height: 50)
            .background(C.bar, ignoresSafeAreaEdges: .top)

            ScrollView {
                VStack(spacing: 0) {
                    // 维保单号
                    HStack(spacing: 0) {
                        Text("维保单号：")
                            .font(.system(size: 15)).foregroundColor(.black)
                            .frame(height: 50, alignment: .center)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(store.rawString("id"))
                            .font(.system(size: 15)).foregroundColor(gray08)
                            .frame(height: 50, alignment: .center)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .layoutPriority(3)
                    }
                    .padding(.horizontal, 10)
                    .background(Color.white)

                    // 维保厂商 / 月份
                    VStack(spacing: 0) {
                        HStack(spacing: 0) {
                            Text("维保厂商：")
                                .font(.system(size: 15)).foregroundColor(.black)
                                .frame(height: 40, alignment: .center)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text(store.rawString("companyName"))
                                .font(.system(size: 15)).foregroundColor(gray08)
                                .frame(height: 40, alignment: .center)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .layoutPriority(3)
                        }
                        Rectangle().fill(grayT).frame(height: 0.3)
                        HStack(spacing: 0) {
                            Text("月份：")
                                .font(.system(size: 15)).foregroundColor(.black)
                                .frame(height: 40, alignment: .center)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text(store.rawString("month"))
                                .font(.system(size: 15)).foregroundColor(gray08)
                                .frame(height: 40, alignment: .center)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .layoutPriority(3)
                        }
                        Rectangle().fill(grayT).frame(height: 0.3)
                    }
                    .padding(.horizontal, 10)
                    .background(Color.white)
                    .padding(.top, 8)

                    // 子单列表
                    HStack(spacing: 0) {
                        Text("子单列表")
                            .font(.system(size: 15)).foregroundColor(.black)
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)

                    if store.fields.isEmpty {
                        EmptyHint(text: store.error ?? "暂无子单")
                            .frame(height: 200)
                    } else {
                        DetailFieldList(fields: store.fields)
                            .padding(.horizontal, 10)
                    }

                    // 填报入口
                    Button {
                        showFill = true
                    } label: {
                        Label("填报维保内容", systemImage: "square.and.pencil")
                            .font(.system(size: 15)).foregroundColor(.white)
                            .frame(maxWidth: .infinity).frame(height: 40)
                            .background(C.blue).cornerRadius(3)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 14)

                    if let entriesError = entriesError {
                        Text(entriesError).foregroundColor(.red).padding()
                    }
                    ForEach(maintenanceRows) { row in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(Net.str(row.raw, "equipmentNames")).font(.headline)
                            Text(row.title)
                            Text(Net.str(row.raw, "problemresult")).foregroundColor(C.sub)
                            Text(Net.str(row.raw, "solvetime")).font(.caption)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(Color.white)
                    }
                    Spacer(minLength: 0)
                }
            }
            .background(Color(hex: 0xF9F9F9))
        }
        .navigationBarHidden(true)
        .sheet(isPresented: $showFill) {
            NavigationView {
                MaintainFillScreen(maintenanceId: maintenanceId).environmentObject(app)
            }
        }
        .task {
            await loadEntries()
            await store.load(
                path: "SIPAIIS_Equipment/maintenance/showMaintenanceDetailView.do",
                params: ["id": maintenanceId, "unitId": app.unit,
                         "taskId": maintenanceId, "processInstanceId": ""])
        }
    }
    private func loadEntries() async {
        do {
            let raw = try await Net.shared.post(
                "SIPAIIS_Equipment/maintenance/getListMaintenanceDetail.do",
                ["maintenanceId": maintenanceId, "page": "1", "rows": "50",
                 "sort": "insdt", "order": "desc"])
            let payload = Net.dict(raw)
            let envelope = Net.dict(payload["result"])
            guard payload["rows"] != nil || envelope["rows"] != nil else {
                throw APIError.message("服务未返回维保明细")
            }
            let rows = Net.array(payload["rows"] ?? envelope["rows"])
            maintenanceRows = rows.enumerated().map { GenericRow.from($0.element, index: $0.offset) }
        } catch {
            entriesError = error.localizedDescription
        }
    }
}



// MARK: - 排班详情 / 审核

// MARK: - 历史任务详情

struct HistoryDetailScreen: View {
    let recordId: String
    var abnormal = false
    @StateObject private var store = DetailStore()

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                if store.loading {
                    ProgressView().padding(.top, 60)
                } else if !store.fields.isEmpty {
                    DetailFieldList(fields: store.fields)
                } else {
                    EmptyHint(text: store.error ?? "没有详情数据")
                }
            }
            .padding(12)
        }
        .background(C.bg)
        .navigationTitle("详情")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await store.load(
                path: abnormal ? "SIPAIIS_Equipment/maintenance/getMaintenanceDetailsByAbnormal.do"
                    : "SIPAIIS_Equipment/maintenance/showMaintenanceDetailView.do",
                params: [abnormal ? "abnormalId" : "id": recordId])
        }
    }
}
