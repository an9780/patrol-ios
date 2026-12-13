import SwiftUI

struct PipelineEditableAsset: Identifiable {
    enum Kind: String, CaseIterable, Identifiable {
        case line = "管线", point = "管点"
        var id: Self { self }
        var endpoint: String {
            self == .line ? "LTGWService/GwLine/UpdateGwLine" : "LTGWService/GwPoint/UpdateGwPoint"
        }

        struct FieldGroup: Identifiable {
            let id: String
            let title: String
            let fields: [(key: String, label: String)]
        }

        var fieldGroups: [FieldGroup] {
            switch self {
            case .line:
                return [
                    FieldGroup(id: "basic", title: "基本资料", fields: [
                        ("PIPE_NAME", "管线名称"), ("PIPE_CODE", "管线编号"),
                        ("ROAD_NAME", "所在路名"), ("CITY_TOWNS", "城区/乡镇"),
                        ("DMA_NAME", "所属分区")
                    ]),
                    FieldGroup(id: "spec", title: "管线参数", fields: [
                        ("PIPE_METE", "管径"), ("PIPE_MATER", "材质"),
                        ("PIPELENGTH", "管长"), ("FLOWDIREC", "流向"),
                        ("PRESSURE", "压力"), ("BURIED_WAY", "埋设方式"),
                        ("PIPE_BASE", "管道基础"), ("PIPE_NDBG", "内底标高"),
                        ("NUMBEROFCA", "电缆根数"), ("NUMBEROFHO", "孔数"),
                        ("CASINGSIZE", "套管尺寸")
                    ]),
                    FieldGroup(id: "geo", title: "起终点与坐标", fields: [
                        ("SP_NAME", "起点名称"), ("EP_NAME", "终点名称"),
                        ("SDEPTH", "起点埋深"), ("EDEPTH", "终点埋深"),
                        ("SPH", "起点高程"), ("EH", "终点高程"),
                        ("SP_LGTD", "起点经度"), ("SP_LTTD", "起点纬度"),
                        ("EP_LGTD", "终点经度"), ("EP_LTTD", "终点纬度")
                    ])
                ]
            case .point:
                return [
                    FieldGroup(id: "basic", title: "基本资料", fields: [
                        ("POINT_NAME", "管点名称"), ("POINT_CODE", "管点编号"),
                        ("PIPE_NAME", "所属管线"), ("PIPE_CODE", "管线编号"),
                        ("ROAD_NAME", "所在路名"), ("CITY_TOWNS", "城区/乡镇"),
                        ("DMA", "所属分区")
                    ]),
                    FieldGroup(id: "spec", title: "管点属性", fields: [
                        ("POINT_XZ", "管点性质"), ("ATTACHMENT", "附属物"),
                        ("POINT_GG", "规格"), ("ANGLE", "角度"),
                        ("EXPLORER", "探测人员")
                    ]),
                    FieldGroup(id: "geo", title: "位置与高程", fields: [
                        ("DEPTH", "埋深"), ("H", "井底高程"), ("DMGC", "地面高程"),
                        ("LGTD", "经度"), ("LTTD", "纬度")
                    ])
                ]
            }
        }

        var fields: [(key: String, label: String)] {
            fieldGroups.flatMap(\.fields)
        }
    }

    let kind: Kind
    let table: String
    let objectID: String
    let attributes: [String: Any]
    var id: String { "\(kind.rawValue)/\(table)/\(objectID)" }
    var code: String { Net.str(attributes, kind == .line ? "PIPE_CODE" : "POINT_CODE") }
    var road: String { Net.str(attributes, "ROAD_NAME") }
    var name: String {
        let name = Net.str(attributes, kind == .line ? "PIPE_NAME" : "POINT_NAME")
        return name.isEmpty ? (code.isEmpty ? objectID : code) : name
    }

    /// Compact 1-line summary for asset list & map callout cards.
    var summaryLine: String {
        let keys = kind == .line
            ? ["PIPE_METE", "PIPE_MATER", "PIPELENGTH", "ROAD_NAME"]
            : ["POINT_XZ", "ATTACHMENT", "DEPTH", "ROAD_NAME"]
        let parts = keys.compactMap { key -> String? in
            let v = PlantReadingValue.clean(Net.str(attributes, key))
            guard !v.isEmpty else { return nil }
            switch key {
            case "PIPE_METE": return "管径 " + v
            case "PIPELENGTH": return "长 " + v
            case "DEPTH": return "埋深 " + v
            default: return v
            }
        }
        return parts.joined(separator: " · ")
    }

    /// Non-empty key-value pairs for the interactive map callout card.
    var highlightPairs: [(label: String, value: String)] {
        let keys: [(String, String)] = kind == .line
            ? [("PIPE_CODE", "编号"), ("PIPE_METE", "管径"), ("PIPE_MATER", "材质"),
               ("PIPELENGTH", "管长"), ("FLOWDIREC", "流向"), ("ROAD_NAME", "路名"),
               ("DMA_NAME", "分区"), ("BURIED_WAY", "埋设方式")]
            : [("POINT_CODE", "编号"), ("POINT_XZ", "性质"), ("ATTACHMENT", "附属物"),
               ("DEPTH", "埋深"), ("POINT_GG", "规格"), ("ROAD_NAME", "路名"),
               ("DMA", "分区"), ("DMGC", "地面高程")]
        return keys.compactMap { key, label in
            let v = PlantReadingValue.clean(Net.str(attributes, key))
            return v.isEmpty ? nil : (label, v)
        }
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
    @State private var updatedAttributes: [String: [String: Any]] = [:]

    private var effectiveAssets: [PipelineEditableAsset] {
        assets.map { item in
            guard let updated = updatedAttributes[item.id] else { return item }
            return PipelineEditableAsset(kind: item.kind, table: item.table, objectID: item.objectID, attributes: updated)
        }
    }

    private var lineCount: Int { effectiveAssets.filter { $0.kind == .line }.count }
    private var pointCount: Int { effectiveAssets.filter { $0.kind == .point }.count }

    private var matches: [PipelineEditableAsset] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return effectiveAssets.filter {
            $0.kind == kind && (q.isEmpty
                || $0.name.localizedCaseInsensitiveContains(q)
                || $0.code.localizedCaseInsensitiveContains(q)
                || $0.road.localizedCaseInsensitiveContains(q))
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "管网设施编辑", back: { dismiss() })

            VStack(spacing: 8) {
                Picker("要编辑的设施", selection: $kind) {
                    Text("管线 (\(lineCount))").tag(PipelineEditableAsset.Kind.line)
                    Text("管点 (\(pointCount))").tag(PipelineEditableAsset.Kind.point)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .onChange(of: kind) { _ in Haptics.selection() }

                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.footnote)
                        .foregroundColor(C.sub)
                    TextField("搜索名称、编号或路名", text: $query)
                        .font(.system(size: 14.5))
                        .submitLabel(.search)
                        .disableAutocorrection(true)
                    if !query.isEmpty {
                        Button { query = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(C.sub)
                                .frame(width: 32, height: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清除搜索")
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: 38)
                .adaptiveSearchField()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            ScrollView {
                LazyVStack(spacing: 8) {
                    if matches.isEmpty {
                        EmptyHint(text: query.isEmpty ? "暂无可编辑的\(kind.rawValue)" : "未找到匹配「\(query)」的\(kind.rawValue)")
                    } else {
                        ForEach(matches) { asset in
                            NavigationLink {
                                PipelineAssetForm(plant: plant, asset: asset, onSaved: {
                                    saved.insert(asset.id)
                                    onSaved()
                                }, onAttributesSaved: { merged in
                                    updatedAttributes[asset.id] = merged
                                })
                                .hideTabBar()
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: asset.kind == .line ? "point.topleft.down.curvedto.point.bottomright.up" : "mappin.circle.fill")
                                        .font(.system(size: 18))
                                        .foregroundColor(saved.contains(asset.id) ? C.okGreen : C.bar)
                                        .frame(width: 34, height: 34)
                                        .background((saved.contains(asset.id) ? C.okGreen : C.bar).opacity(0.11), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 6) {
                                            Text(asset.name)
                                                .font(.system(size: 15, weight: .medium))
                                                .foregroundColor(C.text)
                                                .lineLimit(1)
                                            if saved.contains(asset.id) {
                                                Text("已更新")
                                                    .font(.caption2.weight(.semibold))
                                                    .foregroundColor(C.okGreen)
                                                    .lineLimit(1)
                                                    .fixedSize(horizontal: true, vertical: false)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(C.okGreen.opacity(0.12), in: Capsule())
                                            }
                                        }
                                        let sub = [asset.code, asset.summaryLine].filter { !$0.isEmpty }.joined(separator: " · ")
                                        if !sub.isEmpty {
                                            Text(sub)
                                                .font(.caption)
                                                .foregroundColor(C.sub)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer(minLength: 4)
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(12)
                                .elevatedCard(cornerRadius: 13, shadowRadius: 4)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 16)
            }
            .softScrollEdges(.vertical)
            .dismissKeyboardOnDrag()
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .onAppear {
            if !assets.contains(where: { $0.kind == .line }) && assets.contains(where: { $0.kind == .point }) {
                kind = .point
            }
        }
    }
}

struct PipelineAssetForm: View {
    @EnvironmentObject private var app: AppState
    let plant: String
    let asset: PipelineEditableAsset
    let onSaved: () -> Void
    var onAttributesSaved: (([String: Any]) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var edits: [String: String] = [:]
    @State private var saving = false
    @State private var confirming = false
    @State private var confirmDiscard = false
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: asset.name, back: {
                guard !saving else { return }
                if edits.isEmpty { dismiss() }
                else { confirmDiscard = true }
            })
            Form {
                Section("归属信息") {
                    workOrderValue("所属厂区", plant)
                    workOrderValue("设施类型", asset.kind.rawValue)
                    workOrderValue("图层表名", asset.table)
                }
                ForEach(asset.kind.fieldGroups) { group in
                    Section(group.title) {
                        ForEach(group.fields.indices, id: \.self) { index in
                            let field = group.fields[index]
                            let original = PlantReadingValue.clean(Net.str(asset.attributes, field.key))
                            let changed = edits[field.key] != nil
                            HStack(spacing: 10) {
                                Text(field.label)
                                    .font(.system(size: 14))
                                    .foregroundColor(changed ? C.bar : C.sub)
                                    .frame(width: 84, alignment: .leading)
                                TextField("未填写", text: Binding(
                                    get: { edits[field.key] ?? original },
                                    set: { value in
                                        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                                        edits[field.key] = trimmed == original ? nil : value
                                    }))
                                    .font(.system(size: 14.5))
                                    .foregroundColor(C.text)
                                    .multilineTextAlignment(.trailing)
                                    .submitLabel(.done)
                                    .accessibilityLabel(field.label)
                            }
                        }
                    }
                }
            }
            .hideScrollBackground()
            .background(C.bg)
            .softScrollEdges(.bottom)
            .dismissKeyboardOnDrag()
            .disabled(saving)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    if let error {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(C.dangerRed)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(C.surface)
                    }
                    workOrderSubmit(
                        edits.isEmpty ? "暂无修改" : "保存修改（\(edits.count) 项）",
                        busy: saving
                    ) {
                        confirming = true
                    }
                    .disabled(edits.isEmpty || saving)
                }
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .alert("保存修改", isPresented: $confirming) {
            Button("取消", role: .cancel) {}
            Button("确认保存") { Task { await save() } }
        } message: {
            Text("确认保存对「\(asset.name)」的 \(edits.count) 项管网资料修改？")
        }
        .alert("放弃未保存的修改？", isPresented: $confirmDiscard) {
            Button("继续编辑", role: .cancel) {}
            Button("放弃", role: .destructive) { dismiss() }
        } message: {
            Text("当前有 \(edits.count) 项管网资料修改尚未保存，返回将丢失这些更改。")
        }
    }

    private func save() async {
        guard !saving, !edits.isEmpty else { return }
        guard !Net.shared.token.isEmpty else {
            error = "登录状态已失效，请重新登录"
            return
        }
        let fields = asset.kind.fields.map(\.key)
        var payload = asset.attributes.filter { fields.contains($0.key) }
        for (key, value) in edits {
            payload[key] = value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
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
            Haptics.success()
            app.show("管网资料已保存 ✓")
            var merged = asset.attributes
            for (key, value) in edits {
                merged[key] = value.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            onAttributesSaved?(merged)
            dismiss()
            onSaved()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
