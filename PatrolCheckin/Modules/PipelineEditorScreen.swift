import SwiftUI

struct PipelineEditableAsset: Identifiable {
    enum Kind: String, CaseIterable, Identifiable {
        case line = "管线", point = "管点"
        var id: Self { self }
        var endpoint: String {
            self == .line ? "LTGWService/GwLine/UpdateGwLine" : "LTGWService/GwPoint/UpdateGwPoint"
        }
        var fields: [(key: String, label: String)] {
            switch self {
            case .line:
                return [("PIPE_NAME", "管线名称"), ("PIPE_CODE", "管线编号"), ("PIPE_METE", "管径"),
                        ("PIPE_MATER", "材质"), ("FLOWDIREC", "流向"), ("PRESSURE", "压力"),
                        ("NUMBEROFCA", "电缆根数"), ("NUMBEROFHO", "孔数"), ("CASINGSIZE", "套管尺寸"),
                        ("ROAD_NAME", "路名"), ("CITY_TOWNS", "城区或乡镇"), ("DMA_NAME", "所属分区"),
                        ("PIPELENGTH", "管长"), ("SP_NAME", "起点名称"), ("EP_NAME", "终点名称"),
                        ("SDEPTH", "起点埋深"), ("SP_LGTD", "起点经度"), ("SP_LTTD", "起点纬度"),
                        ("SPH", "起点地面高程"), ("EDEPTH", "终点埋深"), ("EP_LGTD", "终点经度"),
                        ("EP_LTTD", "终点纬度"), ("EH", "终点地面高程"), ("BURIED_WAY", "管线埋设方式"),
                        ("PIPE_BASE", "管道基础"), ("PIPE_NDBG", "管线内底标高")]
            case .point:
                return [("POINT_NAME", "管点名称"), ("POINT_CODE", "管点编号"), ("PIPE_CODE", "管线编号"),
                        ("PIPE_NAME", "管线名称"), ("DEPTH", "埋深"), ("POINT_XZ", "管点性质"),
                        ("ATTACHMENT", "附属物"), ("H", "井底高程"), ("LGTD", "经度"), ("LTTD", "纬度"),
                        ("ROAD_NAME", "路名"), ("CITY_TOWNS", "城区或乡镇"), ("DMA", "所属分区"),
                        ("EXPLORER", "探测人员"), ("ANGLE", "角度"), ("POINT_GG", "规格"), ("DMGC", "地面高程")]
            }
        }
    }

    let kind: Kind
    let table: String
    let objectID: String
    let attributes: [String: Any]
    var id: String { "\(kind.rawValue)/\(table)/\(objectID)" }
    var code: String { Net.str(attributes, kind == .line ? "PIPE_CODE" : "POINT_CODE") }
    var name: String {
        let name = Net.str(attributes, kind == .line ? "PIPE_NAME" : "POINT_NAME")
        return name.isEmpty ? (code.isEmpty ? objectID : code) : name
    }
}

struct PipelineEditorScreen: View {
    let plant: String
    let assets: [PipelineEditableAsset]
    let onSaved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var kind = PipelineEditableAsset.Kind.line
    @State private var query = ""
    @State private var saved = Set<String>()

    private var matches: [PipelineEditableAsset] {
        assets.filter {
            $0.kind == kind && !saved.contains($0.id) && (query.isEmpty
                || $0.name.localizedCaseInsensitiveContains(query) || $0.code.localizedCaseInsensitiveContains(query))
        }
    }

    var body: some View {
        StackNavigation {
            VStack(spacing: 0) {
                Picker("要编辑的设施", selection: $kind) {
                    ForEach(PipelineEditableAsset.Kind.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .padding()
                List {
                    if matches.isEmpty { Text("暂无符合条件的\(kind.rawValue)").foregroundStyle(.secondary) }
                    ForEach(matches) { asset in
                        NavigationLink {
                            PipelineAssetForm(plant: plant, asset: asset) {
                                saved.insert(asset.id)
                                onSaved()
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(asset.name)
                                if !asset.code.isEmpty { Text(asset.code).font(.caption).foregroundStyle(.secondary) }
                            }
                        }
                    }
                }
                .softScrollEdges(.vertical)
                .dismissKeyboardOnDrag()
                .searchable(text: $query, prompt: "搜索名称或编号")
            }
            .navigationTitle("编辑管网")
            .navigationBarTitleDisplayMode(.inline)
            .keyboardDoneToolbar()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
        .onAppear {
            if !assets.contains(where: { $0.kind == .line }) { kind = .point }
        }
    }
}

private struct PipelineAssetForm: View {
    let plant: String
    let asset: PipelineEditableAsset
    let onSaved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var edits: [String: String] = [:]
    @State private var saving = false
    @State private var confirming = false
    @State private var error: String?

    var body: some View {
        Form {
            Section("所属厂区") { Text(plant) }
            Section(asset.kind.rawValue + "资料") {
                ForEach(asset.kind.fields.indices, id: \.self) { index in
                    let field = asset.kind.fields[index]
                    TextField(field.label, text: Binding(
                        get: { edits[field.key] ?? Net.str(asset.attributes, field.key) },
                        set: { value in
                            edits[field.key] = value == Net.str(asset.attributes, field.key) ? nil : value
                        }))
                    .accessibilityLabel(field.label)
                }
            }
            if let error { Text(error).foregroundStyle(.secondary) }
        }
        .disabled(saving)
        .navigationTitle(asset.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(saving ? "保存中…" : "保存") { confirming = true }
                    .disabled(edits.isEmpty || saving)
            }
        }
        .alert("保存修改", isPresented: $confirming) {
            Button("取消", role: .cancel) {}
            Button("确认保存") { Task { await save() } }
        } message: {
            Text("确认保存对「\(asset.name)」的修改？")
        }
    }

    private func save() async {
        guard !saving, !edits.isEmpty, !Net.shared.token.isEmpty else { return }
        let fields = asset.kind.fields.map(\.key)
        var payload = asset.attributes.filter { fields.contains($0.key) }
        for (key, value) in edits { payload[key] = value }
        payload["TABLE_NAME"] = asset.table
        payload["OBJECTID"] = asset.attributes["OBJECTID"]
        saving = true
        error = nil
        defer { saving = false }
        do {
            let result = try await Net.shared.postJSON(asset.kind.endpoint, payload)
            guard ["true", "1"].contains(Net.str(Net.dict(result), "IsSuccess").lowercased()) else {
                throw APIError.message(Net.message(result, fallback: "后台未确认保存管网资料"))
            }
            dismiss()
            onSaved()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
