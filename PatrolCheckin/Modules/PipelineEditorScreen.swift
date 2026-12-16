import SwiftUI
import UIKit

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

    static let coordinateKeys: Set<String> = ["SP_LGTD", "SP_LTTD", "EP_LGTD", "EP_LTTD", "LGTD", "LTTD"]

    let kind: Kind
    let table: String
    let objectID: String
    let attributes: [String: Any]
    let id: String
    let code: String
    let road: String
    let name: String
    let summaryLine: String
    let highlightPairs: [(label: String, value: String)]
    let searchIndex: String

    init(kind: Kind, table: String, objectID: String, attributes: [String: Any]) {
        self.kind = kind
        self.table = table
        self.objectID = objectID
        self.attributes = attributes
        self.id = "\(kind.rawValue)/\(table)/\(objectID)"
        let resolvedCode = Net.str(attributes, kind == .line ? "PIPE_CODE" : "POINT_CODE")
        let resolvedRoad = Net.str(attributes, "ROAD_NAME")
        let rawName = Net.str(attributes, kind == .line ? "PIPE_NAME" : "POINT_NAME")
        let resolvedName = rawName.isEmpty ? (resolvedCode.isEmpty ? objectID : resolvedCode) : rawName
        self.code = resolvedCode
        self.road = resolvedRoad
        self.name = resolvedName

        let summaryKeys = kind == .line
            ? ["PIPE_METE", "PIPE_MATER", "PIPELENGTH", "ROAD_NAME"]
            : ["POINT_XZ", "ATTACHMENT", "DEPTH", "ROAD_NAME"]
        let summaryParts = summaryKeys.compactMap { key -> String? in
            let v = PlantReadingValue.clean(Net.str(attributes, key))
            guard !v.isEmpty else { return nil }
            switch key {
            case "PIPE_METE": return "管径 " + v
            case "PIPELENGTH": return "长 " + v
            case "DEPTH": return "埋深 " + v
            default: return v
            }
        }
        self.summaryLine = summaryParts.joined(separator: " · ")

        let pairKeys: [(String, String)] = kind == .line
            ? [("PIPE_CODE", "编号"), ("PIPE_METE", "管径"), ("PIPE_MATER", "材质"),
               ("PIPELENGTH", "管长"), ("FLOWDIREC", "流向"), ("ROAD_NAME", "路名"),
               ("DMA_NAME", "分区"), ("BURIED_WAY", "埋设方式")]
            : [("POINT_CODE", "编号"), ("POINT_XZ", "性质"), ("ATTACHMENT", "附属物"),
               ("DEPTH", "埋深"), ("POINT_GG", "规格"), ("ROAD_NAME", "路名"),
               ("DMA", "分区"), ("DMGC", "地面高程")]
        self.highlightPairs = pairKeys.compactMap { key, label in
            let v = PlantReadingValue.clean(Net.str(attributes, key))
            return v.isEmpty ? nil : (label, v)
        }
        self.searchIndex = "\(resolvedName)\u{0001}\(resolvedCode)\u{0001}\(resolvedRoad)".lowercased()
    }

    func withUpdatedAttributes(_ merged: [String: Any]) -> PipelineEditableAsset {
        PipelineEditableAsset(kind: kind, table: table, objectID: objectID, attributes: merged)
    }
}

struct PipelineEditorScreen: View {
    let plant: String
    let assets: [PipelineEditableAsset]
    let onSaved: () -> Void
    var onAssetPatched: ((_ assetID: String, _ merged: [String: Any], _ geometryChanged: Bool) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var kind: PipelineEditableAsset.Kind
    @State private var lineAssets: [PipelineEditableAsset]
    @State private var pointAssets: [PipelineEditableAsset]
    @State private var matches: [PipelineEditableAsset]
    @State private var query = ""
    @State private var saved = Set<String>()
    @State private var editingAsset: PipelineEditableAsset?
    @State private var filterTask: Task<Void, Never>?

    init(
        plant: String,
        assets: [PipelineEditableAsset],
        onSaved: @escaping () -> Void,
        onAssetPatched: ((_ assetID: String, _ merged: [String: Any], _ geometryChanged: Bool) -> Void)? = nil
    ) {
        self.plant = plant
        self.assets = assets
        self.onSaved = onSaved
        self.onAssetPatched = onAssetPatched
        var lines: [PipelineEditableAsset] = []
        var points: [PipelineEditableAsset] = []
        lines.reserveCapacity(assets.count / 2)
        points.reserveCapacity(assets.count / 2)
        for item in assets {
            if item.kind == .line { lines.append(item) }
            else { points.append(item) }
        }
        let initialKind: PipelineEditableAsset.Kind = (lines.isEmpty && !points.isEmpty) ? .point : .line
        _kind = State(initialValue: initialKind)
        _lineAssets = State(initialValue: lines)
        _pointAssets = State(initialValue: points)
        _matches = State(initialValue: initialKind == .line ? lines : points)
    }

    private var activePool: [PipelineEditableAsset] {
        kind == .line ? lineAssets : pointAssets
    }

    private func scheduleFilter(immediate: Bool) {
        filterTask?.cancel()
        let pool = activePool
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty {
            matches = pool
            return
        }
        if immediate || pool.count <= 120 {
            matches = pool.filter { $0.searchIndex.contains(q) }
            return
        }
        let searchKeys = pool.map(\.searchIndex)
        filterTask = Task {
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            let matchedIndices: [Int] = await Task.detached(priority: .userInitiated) {
                var out: [Int] = []
                out.reserveCapacity(min(64, searchKeys.count))
                for i in searchKeys.indices {
                    if searchKeys[i].contains(q) {
                        out.append(i)
                    }
                }
                return out
            }.value
            guard !Task.isCancelled else { return }
            let latestPool = activePool
            matches = matchedIndices.compactMap { latestPool.indices.contains($0) ? latestPool[$0] : nil }
        }
    }

    var body: some View {
        let lineCount = lineAssets.count
        let pointCount = pointAssets.count
        VStack(spacing: 0) {
            BlueHeader(title: "管网设施编辑", back: { dismiss() })

            VStack(spacing: 8) {
                Picker("要编辑的设施", selection: $kind) {
                    Text("管线 (\(lineCount))").tag(PipelineEditableAsset.Kind.line)
                    Text("管点 (\(pointCount))").tag(PipelineEditableAsset.Kind.point)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .onChange(of: kind) { _ in
                    Haptics.selection()
                    scheduleFilter(immediate: true)
                }

                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.footnote)
                        .foregroundColor(C.sub)
                    TextField("搜索名称、编号或路名", text: $query)
                        .font(.system(size: 14.5))
                        .submitLabel(.search)
                        .disableAutocorrection(true)
                        .onChange(of: query) { _ in scheduleFilter(immediate: false) }
                    if !query.isEmpty {
                        Button { query = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(C.sub)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清除搜索")
                    }
                }
                .padding(.leading, 12)
                .padding(.trailing, query.isEmpty ? 12 : 0)
                .frame(minHeight: 44)
                .adaptiveSearchField()
                if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    HStack {
                        Text("找到 \(matches.count) 条匹配")
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 4)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            ScrollView {
                LazyVStack(spacing: 8) {
                    if matches.isEmpty {
                        EmptyHint(
                            text: query.isEmpty ? "暂无可编辑的\(kind.rawValue)" : "未找到匹配「\(query)」的\(kind.rawValue)",
                            systemImage: "map",
                            actionTitle: query.isEmpty ? nil : "清除搜索",
                            action: query.isEmpty ? nil : { query = "" }
                        )
                        .padding(.vertical, 24)
                    } else {
                        ForEach(matches) { asset in
                            Button {
                                Haptics.selection()
                                editingAsset = asset
                            } label: {
                                HStack(spacing: 10) {
                                    AdaptiveIconBadge(
                                        content: .symbol(asset.kind == .line ? "point.topleft.down.curvedto.point.bottomright.up" : "mappin.circle.fill"),
                                        accent: saved.contains(asset.id) ? C.okGreen : C.barAccent,
                                        size: 34,
                                        cornerRatio: 0.28
                                    )
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 6) {
                                            Text(asset.name)
                                                .font(.system(size: 15, weight: .medium))
                                                .foregroundColor(C.text)
                                                .lineLimit(1)
                                            if saved.contains(asset.id) {
                                                StatusPill(text: "已更新", color: C.okGreen)
                                            }
                                        }
                                        let codePart = (asset.code.isEmpty || asset.code == asset.name) ? "" : asset.code
                                        let sub = [codePart, asset.summaryLine].filter { !$0.isEmpty }.joined(separator: " · ")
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
                                .elevatedCard(cornerRadius: 14, shadowRadius: 4)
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
        .onDisappear {
            filterTask?.cancel()
            filterTask = nil
        }
        .push(item: $editingAsset) { asset in
            PipelineAssetForm(plant: plant, asset: asset, onSaved: {
                saved.insert(asset.id)
                if onAssetPatched == nil {
                    onSaved()
                }
            }, onAttributesSaved: { merged, geometryChanged in
                let updated = asset.withUpdatedAttributes(merged)
                if asset.kind == .line {
                    if let idx = lineAssets.firstIndex(where: { $0.id == asset.id }) {
                        lineAssets[idx] = updated
                    }
                } else {
                    if let idx = pointAssets.firstIndex(where: { $0.id == asset.id }) {
                        pointAssets[idx] = updated
                    }
                }
                scheduleFilter(immediate: true)
                onAssetPatched?(asset.id, merged, geometryChanged)
            })
        }
    }
}

struct PipelineAssetForm: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let plant: String
    let asset: PipelineEditableAsset
    let onSaved: () -> Void
    var onAttributesSaved: ((_ merged: [String: Any], _ geometryChanged: Bool) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var drafts: [String: String] = [:]
    @State private var saving = false
    @State private var activeAlert: ActiveAlert?
    @State private var error: String?
    @FocusState private var focusedFieldKey: String?

    private enum ActiveAlert: Identifiable {
        case confirmSave
        case confirmDiscard
        var id: Int { self == .confirmSave ? 0 : 1 }
    }

    private enum FieldInputKind {
        case text
        case nonNegativeDecimal
        case signedDecimal
        case nonNegativeInteger
    }

    private static func inputKind(for key: String) -> FieldInputKind {
        switch key {
        case "NUMBEROFCA", "NUMBEROFHO":
            return .nonNegativeInteger
        case "PIPELENGTH", "PRESSURE", "SDEPTH", "EDEPTH", "DEPTH", "ANGLE":
            return .nonNegativeDecimal
        case "PIPE_NDBG", "SPH", "EH", "H", "DMGC", "SP_LGTD", "SP_LTTD", "EP_LGTD", "EP_LTTD", "LGTD", "LTTD":
            return .signedDecimal
        default:
            return .text
        }
    }

    private static func keyboardType(for kind: FieldInputKind) -> UIKeyboardType {
        switch kind {
        case .nonNegativeInteger: return .numberPad
        case .nonNegativeDecimal: return .decimalPad
        case .signedDecimal:      return .numbersAndPunctuation
        case .text:               return .default
        }
    }

    private var allFieldKeys: [String] {
        asset.kind.fields.map(\.key)
    }

    private func stepFocus(delta: Int) {
        let keys = allFieldKeys
        guard let current = focusedFieldKey, let idx = keys.firstIndex(of: current) else { return }
        let next = idx + delta
        if keys.indices.contains(next) {
            focusedFieldKey = keys[next]
        }
    }

    private var dirtyEdits: [String: String] {
        var out: [String: String] = [:]
        for field in asset.kind.fields {
            guard let raw = drafts[field.key] else { continue }
            let original = PlantReadingValue.clean(Net.str(asset.attributes, field.key))
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed != original {
                out[field.key] = trimmed
            }
        }
        return out
    }

    var body: some View {
        let currentEdits = dirtyEdits
        VStack(spacing: 0) {
            BlueHeader(title: asset.name, back: {
                guard !saving else { return }
                focusedFieldKey = nil
                UIApplication.shared.endEditing()
                if currentEdits.isEmpty { dismiss() }
                else { activeAlert = .confirmDiscard }
            })
            ScrollViewReader { scrollProxy in
                Form {
                    Section("归属信息") {
                        workOrderValue("所属厂区", plant)
                        workOrderValue("设施类型", asset.kind.rawValue)
                    }
                    .listRowBackground(C.surface)

                    let lastKey = allFieldKeys.last
                    ForEach(asset.kind.fieldGroups) { group in
                        Section(group.title) {
                            ForEach(group.fields.indices, id: \.self) { index in
                                let field = group.fields[index]
                                let original = PlantReadingValue.clean(Net.str(asset.attributes, field.key))
                                let changed = currentEdits[field.key] != nil
                                let kind = Self.inputKind(for: field.key)
                                let isLastField = field.key == lastKey
                                let textField = TextField("未填写", text: Binding(
                                    get: { drafts[field.key] ?? original },
                                    set: { value in
                                        drafts[field.key] = value
                                        if error != nil { error = nil }
                                    }))
                                    .font(.body)
                                    .foregroundColor(C.text)
                                    .keyboardType(Self.keyboardType(for: kind))
                                    .focused($focusedFieldKey, equals: field.key)
                                    .multilineTextAlignment(dynamicTypeSize >= .xxLarge ? .leading : .trailing)
                                    .submitLabel(isLastField ? .done : .next)
                                    .onSubmit {
                                        if isLastField { focusedFieldKey = nil }
                                        else { stepFocus(delta: 1) }
                                    }
                                    .accessibilityLabel(field.label)

                                Group {
                                    if dynamicTypeSize >= .xxLarge {
                                        VStack(alignment: .leading, spacing: 6) {
                                            HStack(spacing: changed ? 6 : 0) {
                                                Text(field.label)
                                                    .font(.body.weight(changed ? .semibold : .regular))
                                                    .foregroundColor(changed ? C.barAccent : C.text)
                                                if changed {
                                                    changedTag(for: field.key, visible: true)
                                                }
                                            }
                                            textField
                                        }
                                    } else {
                                        HStack(spacing: 8) {
                                            HStack(spacing: changed ? 4 : 0) {
                                                Text(field.label)
                                                    .font(.body.weight(changed ? .semibold : .regular))
                                                    .foregroundColor(changed ? C.barAccent : C.text)
                                                    .fixedSize(horizontal: true, vertical: false)
                                                if changed {
                                                    changedTag(for: field.key, visible: true)
                                                }
                                            }
                                            .frame(minWidth: 84, alignment: .leading)
                                            textField
                                        }
                                    }
                                }
                                .id(field.key)
                            }
                        }
                        .listRowBackground(C.surface)
                    }
                }
                .hideScrollBackground()
                .background(C.bg)
                .compactFormTopPadding(8)
                .softScrollEdges(.bottom)
                .dismissKeyboardOnDrag()
                .disabled(saving)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    WorkOrderSubmitBar(
                        title: currentEdits.isEmpty ? "暂无修改" : "保存修改（\(currentEdits.count) 项）",
                        busy: saving,
                        busyTitle: "保存中…",
                        disabled: currentEdits.isEmpty || saving,
                        notice: error,
                        noticeIsError: true
                    ) {
                        focusedFieldKey = nil
                        UIApplication.shared.endEditing()
                        if validate(currentEdits) {
                            activeAlert = .confirmSave
                        }
                    }
                }
                .onChange(of: focusedFieldKey) { nextKey in
                    guard let nextKey else { return }
                    DispatchQueue.main.async {
                        if reduceMotion {
                            scrollProxy.scrollTo(nextKey, anchor: .center)
                        } else {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                scrollProxy.scrollTo(nextKey, anchor: .center)
                            }
                        }
                    }
                }
                .toolbar {
                    ToolbarItemGroup(placement: .keyboard) {
                        Button {
                            stepFocus(delta: -1)
                        } label: {
                            Image(systemName: "chevron.up")
                        }
                        .accessibilityLabel("上一项")

                        Button {
                            stepFocus(delta: 1)
                        } label: {
                            Image(systemName: "chevron.down")
                        }
                        .accessibilityLabel("下一项")

                        Spacer()
                        Button("完成") {
                            focusedFieldKey = nil
                        }
                        .font(.body.weight(.semibold))
                        .tint(C.barAccent)
                    }
                }
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .navigationPopGuard(disableEdgePop: saving || !currentEdits.isEmpty)
        .alert(item: $activeAlert) { alert in
            switch alert {
            case .confirmSave:
                return Alert(
                    title: Text("保存修改"),
                    message: Text("确认保存对「\(asset.name)」的 \(currentEdits.count) 项管网资料修改？"),
                    primaryButton: .default(Text("确认保存")) { Task { await save() } },
                    secondaryButton: .cancel()
                )
            case .confirmDiscard:
                return Alert(
                    title: Text("放弃未保存的修改？"),
                    message: Text("当前有 \(currentEdits.count) 项管网资料修改尚未保存，返回将丢失这些更改。"),
                    primaryButton: .destructive(Text("放弃")) {
                        UIApplication.shared.endEditing()
                        dismiss()
                    },
                    secondaryButton: .cancel(Text("继续编辑"))
                )
            }
        }
    }

    private func changedTag(for key: String, visible: Bool) -> some View {
        Button {
            Haptics.selection()
            drafts.removeValue(forKey: key)
            error = nil
        } label: {
            HStack(spacing: 2) {
                Text("已改")
                    .font(.system(size: 10, weight: .semibold))
                Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: 9, weight: .bold))
            }
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .foregroundColor(C.barAccent)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(C.barAccent.opacity(0.16), in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .frame(width: visible ? nil : 0, height: visible ? nil : 0)
        .clipped()
        .opacity(visible ? 1 : 0)
        .allowsHitTesting(visible)
        .accessibilityHidden(!visible)
        .accessibilityLabel("撤销此项修改")
    }

    private func validate(_ edits: [String: String]) -> Bool {
        let labelByKey = Dictionary(asset.kind.fields.map { ($0.key, $0.label) }, uniquingKeysWith: { first, _ in first })
        let longitudeKeys: Set<String> = ["LGTD", "SP_LGTD", "EP_LGTD"]
        let latitudeKeys: Set<String> = ["LTTD", "SP_LTTD", "EP_LTTD"]
        for (key, value) in edits {
            guard !value.isEmpty else { continue }
            let kind = Self.inputKind(for: key)
            let label = labelByKey[key] ?? key
            switch kind {
            case .text:
                continue
            case .nonNegativeInteger:
                guard NumericInputParser.parseNonNegativeInt(value) != nil else {
                    Haptics.warning()
                    error = "「\(label)」请输入有效的非负整数"
                    focusedFieldKey = key
                    return false
                }
            case .nonNegativeDecimal:
                guard NumericInputParser.parseNonNegativeCurrency(value) != nil else {
                    Haptics.warning()
                    error = "「\(label)」请输入有效的非负数字"
                    focusedFieldKey = key
                    return false
                }
            case .signedDecimal:
                guard let parsed = NumericInputParser.parseSignedBound(value), parsed.isFinite else {
                    Haptics.warning()
                    error = "「\(label)」请输入有效的数字"
                    focusedFieldKey = key
                    return false
                }
                if longitudeKeys.contains(key), !(-180.0...180.0).contains(parsed) {
                    Haptics.warning()
                    error = "「\(label)」经度需在 -180° 至 180° 之间"
                    focusedFieldKey = key
                    return false
                }
                if latitudeKeys.contains(key), !(-90.0...90.0).contains(parsed) {
                    Haptics.warning()
                    error = "「\(label)」纬度需在 -90° 至 90° 之间（请检查是否与经度填反）"
                    focusedFieldKey = key
                    return false
                }
            }
        }
        // 成对校验经纬度：拦截 (0, 0) 及中国区常见经纬度填反
        let coordinatePairs: [(lonKey: String, latKey: String, prefix: String)] = asset.kind == .line
            ? [("SP_LGTD", "SP_LTTD", "起点"), ("EP_LGTD", "EP_LTTD", "终点")]
            : [("LGTD", "LTTD", "")]
        for pair in coordinatePairs {
            guard edits[pair.lonKey] != nil || edits[pair.latKey] != nil else { continue }
            let lonText = edits[pair.lonKey] ?? PlantReadingValue.clean(Net.str(asset.attributes, pair.lonKey))
            let latText = edits[pair.latKey] ?? PlantReadingValue.clean(Net.str(asset.attributes, pair.latKey))
            guard !lonText.isEmpty, !latText.isEmpty,
                  let lon = NumericInputParser.parseSignedBound(lonText),
                  let lat = NumericInputParser.parseSignedBound(latText) else { continue }
            if abs(lon) < 1e-6 && abs(lat) < 1e-6 {
                Haptics.warning()
                error = "\(pair.prefix)经纬度不能同时为 0"
                focusedFieldKey = pair.lonKey
                return false
            }
            if (3.0...55.0).contains(lon) && (72.0...138.0).contains(lat) {
                Haptics.warning()
                error = "\(pair.prefix)经度与纬度可能填反（经度约 72°–138°，纬度约 3°–55°）"
                focusedFieldKey = pair.lonKey
                return false
            }
        }
        error = nil
        return true
    }

    private func save() async {
        focusedFieldKey = nil
        let pendingEdits = dirtyEdits
        guard !saving, !pendingEdits.isEmpty, validate(pendingEdits) else { return }
        guard !Net.shared.token.isEmpty else {
            Haptics.error()
            error = "登录状态已失效，请重新登录"
            return
        }
        let fields = asset.kind.fields.map(\.key)
        var payload = asset.attributes.filter { fields.contains($0.key) }
        var normalizedEdits: [String: String] = [:]
        for (key, value) in pendingEdits {
            let finalValue: String
            switch Self.inputKind(for: key) {
            case .text:
                finalValue = value
            case .nonNegativeInteger, .nonNegativeDecimal, .signedDecimal:
                finalValue = value.isEmpty ? "" : NumericInputParser.normalize(value)
            }
            payload[key] = finalValue
            normalizedEdits[key] = finalValue
        }
        payload["TABLE_NAME"] = asset.table
        payload["OBJECTID"] = asset.attributes["OBJECTID"]
        saving = true
        error = nil
        defer { saving = false }
        do {
            let result = try await Net.shared.postJSON(asset.kind.endpoint, payload)
            guard ["true", "1"].contains(Net.str(Net.dict(result), "IsSuccess").lowercased()) else {
                throw APIError.message(Net.message(result, fallback: "管网资料保存未完成，请重试"))
            }
            Haptics.success()
            app.show("管网资料已保存", style: .success)
            var merged = asset.attributes
            for (key, value) in normalizedEdits {
                merged[key] = value
            }
            let geometryChanged = normalizedEdits.keys.contains { PipelineEditableAsset.coordinateKeys.contains($0) }
            onAttributesSaved?(merged, geometryChanged)
            dismiss()
            onSaved()
        } catch {
            Haptics.error()
            self.error = error.localizedDescription
        }
    }
}
