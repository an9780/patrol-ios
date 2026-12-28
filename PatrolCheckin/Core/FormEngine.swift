import SwiftUI
import UIKit

// MARK: - 通用表单引擎
// 用声明式字段描述生成表单，避免每个模块手写一遍布局。

enum FieldKind {
    case text              // 单行
    case multiline         // 多行
    case picker            // 单选（从接口拉选项）
    case date              // 日期
}

struct FormField: Identifiable {
    let key: String
    let label: String
    let kind: FieldKind
    var placeholder: String = ""
    var required: Bool = false
    var options: [FormOption] = []

    var id: String { key }
}

struct FormOption: Identifiable, Hashable, Codable, Sendable {
    static func showsProcessItem(_ name: String) -> Bool {
        !name.contains("变压器") && !name.contains("變壓器")
    }
    let id: String
    let name: String

    static func treeOptions(from data: Any, users: Bool) -> [FormOption] {
        let roots = Net.array(data, key: "result")
        var found = Set<String>()
        var result: [FormOption] = []
        result.reserveCapacity(64)
        func walk(_ nodes: [[String: Any]], depth: Int) {
            guard depth < 32 else { return }
            for node in nodes {
                let children = Net.array(node, key: "children")
                let id = Net.str(node, "id")
                let name = Net.str(node, "label")
                let selectable = users ? Net.str(node, "type") == "U" : children.isEmpty
                if selectable && !id.isEmpty && !name.isEmpty && found.insert(id).inserted {
                    result.append(FormOption(id: id, name: name))
                    continue
                }
                if !children.isEmpty {
                    walk(children, depth: depth + 1)
                }
            }
        }
        walk(roots.isEmpty ? Net.array(data) : roots, depth: 0)
        return result
    }
}

/// 完整组织架构节点（保留集团/公司 C、板块 B、区域中心 CE 与单厂 W），用于高权限多厂区排版与切换。
struct OrgUnit: Identifiable, Hashable, Codable {
    let id: String
    let name: String
    let type: String
    let depth: Int
    let hasChildren: Bool

    init(id: String, name: String, type: String, depth: Int, hasChildren: Bool = false) {
        self.id = id
        self.name = name
        self.type = type
        self.depth = depth
        self.hasChildren = hasChildren
    }

    var normalizedType: String {
        type.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }

    var isPlant: Bool {
        if normalizedType == "W" { return true }
        if normalizedType.isEmpty { return !hasChildren }
        return false
    }

    var isAggregate: Bool { !isPlant }

    var showsRunOverview: Bool {
        normalizedType == "C" || normalizedType == "B" || isGroupCompany
    }

    var isGroupCompany: Bool {
        name.contains("集团") && (normalizedType == "C" || hasChildren)
    }

    var levelBadge: String {
        if isGroupCompany { return "集团" }
        switch normalizedType {
        case "C": return "公司"
        case "B": return "板块"
        case let value where value.contains("CE"): return "片区"
        case "W": return "厂区"
        default: return hasChildren ? "汇总" : "厂区"
        }
    }

    static func parseTree(from data: Any) -> [OrgUnit] {
        let roots = Net.array(data, key: "result")
        let source = roots.isEmpty ? Net.array(data) : roots
        var seen = Set<String>()
        var result: [OrgUnit] = []

        func walk(_ nodes: [[String: Any]], depth: Int) {
            guard depth < 32 else { return }
            for node in nodes {
                let children = Net.array(node, key: "children")
                let id = Net.str(node, "id").trimmingCharacters(in: .whitespacesAndNewlines)
                let label = Net.str(node, "label").trimmingCharacters(in: .whitespacesAndNewlines)
                let name = label.isEmpty ? Net.str(node, "name").trimmingCharacters(in: .whitespacesAndNewlines) : label
                var type = Net.str(node, "type").trimmingCharacters(in: .whitespacesAndNewlines)
                if type.isEmpty && name.contains("集团") && !children.isEmpty {
                    type = "C"
                }
                if !id.isEmpty && !name.isEmpty && seen.insert(id).inserted {
                    result.append(OrgUnit(id: id, name: name, type: type, depth: depth, hasChildren: !children.isEmpty))
                }
                if !children.isEmpty {
                    walk(children, depth: depth + 1)
                }
            }
        }

        walk(source, depth: 0)
        return result
    }

    static func defaultUnit(in units: [OrgUnit], bizid: String) -> OrgUnit? {
        if !bizid.isEmpty, let matched = units.first(where: { $0.id == bizid }) {
            return matched
        }
        return units.first
    }

    /// 板块/片区分组（按组织架构 DFS 深度自动提取 `[板块]` / `[片区]` 及其下辖全部单厂 ID）
    struct SectorGroup: Identifiable, Hashable, Sendable {
        let id: String
        let name: String
        let shortName: String
        let plantIDs: Set<String>
        let plants: [FormOption]
    }

    /// 提炼适合胶囊/表格显示的板块简称（如「电白广业环境」→「电白」、「高州环保科技」→「高州」）
    nonisolated static func shortSectorName(for rawName: String) -> String {
        let cleaned = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return "" }
        let suffixes = [
            "广业环境有限公司", "环保科技有限公司", "环境科技有限公司", "水务有限公司", "有限公司",
            "广业环境", "环保科技", "环境科技", "水务集团", "环保集团", "区域中心", "分公司", "板块", "片区"
        ]
        var result = cleaned
        for s in suffixes where result.hasSuffix(s) && result.count > s.count {
            result = String(result.dropLast(s.count))
            break
        }
        return result.isEmpty ? cleaned : result
    }

    /// 从扁平 DFS 组织树中提取所有「板块 / 片区」及其下辖单厂（过滤仅保留允许访问的 `allowedPlantIDs`）。
    /// - 优先识别 `type == "B"`（板块）或含 `CE`（片区）的非根节点；
    /// - 若部分单厂未挂在任何板块下且存在其他板块，则归入「其他厂区」以保证统计不漏厂。
    nonisolated static func extractSectors(
        from units: [OrgUnit],
        allowedPlantIDs: Set<String>? = nil
    ) -> [SectorGroup] {
        guard !units.isEmpty else { return [] }
        var sectors: [SectorGroup] = []
        var assignedPlantIDs = Set<String>()

        func collectDescendantPlants(startingAt idx: Int) -> [FormOption] {
            let parentDepth = units[idx].depth
            var out: [FormOption] = []
            var seen = Set<String>()
            var j = idx + 1
            while j < units.count && units[j].depth > parentDepth {
                let child = units[j]
                if child.isPlant && !child.id.isEmpty {
                    let allowed = allowedPlantIDs == nil || allowedPlantIDs?.contains(child.id) == true
                    if allowed && seen.insert(child.id).inserted {
                        out.append(FormOption(id: child.id, name: child.name))
                    }
                }
                j += 1
            }
            return out
        }

        // 第一轮：标准「板块(B)」节点
        let hasExplicitSectorNodes = units.contains { $0.normalizedType == "B" }
        for idx in units.indices {
            let u = units[idx]
            let isSectorCandidate: Bool = {
                if hasExplicitSectorNodes {
                    return u.normalizedType == "B"
                }
                return u.isAggregate && u.depth > 0 && !u.isGroupCompany
            }()
            guard isSectorCandidate else { continue }
            let plants = collectDescendantPlants(startingAt: idx)
            guard !plants.isEmpty else { continue }
            let ids = Set(plants.map(\.id))
            assignedPlantIDs.formUnion(ids)
            sectors.append(SectorGroup(
                id: u.id,
                name: u.name,
                shortName: shortSectorName(for: u.name),
                plantIDs: ids,
                plants: plants
            ))
        }

        // 若已有明确板块，将未归属任何板块的游离单厂汇总为「其他厂区」避免遗漏
        if !sectors.isEmpty {
            var remaining: [FormOption] = []
            var seen = Set<String>()
            for u in units where u.isPlant && !u.id.isEmpty && !assignedPlantIDs.contains(u.id) {
                let allowed = allowedPlantIDs == nil || allowedPlantIDs?.contains(u.id) == true
                if allowed && seen.insert(u.id).inserted {
                    remaining.append(FormOption(id: u.id, name: u.name))
                }
            }
            if !remaining.isEmpty {
                sectors.append(SectorGroup(
                    id: "__other_sector__",
                    name: "其他厂区",
                    shortName: "其他",
                    plantIDs: Set(remaining.map(\.id)),
                    plants: remaining
                ))
            }
        }
        return sectors
    }
}

@MainActor
final class FormStore: ObservableObject {
    @Published var values: [String: String] = [:]
    @Published var photos: [UploadPhotoDraft] = []
    @Published var options: [String: [FormOption]] = [:]
    @Published var loadedOptionFields: Set<String> = []
    @Published var failedOptionFields: Set<String> = []
    @Published var loading = false
    @Published var submitting = false
    @Published var error: String?
    @Published var done = false

    private struct OptionLoadSpec {
        let path: String
        let params: [String: String]
        let idKey: String
        let nameKey: String
    }

    private var optionLoadSpecs: [String: OptionLoadSpec] = [:]

    /// 加载某个 picker 字段的选项（兼容 NSArray/NSDictionary 与自动去重）
    func loadOptions(field: String, path: String, params: [String: String],
                     idKey: String = "id", nameKey: String = "name") async {
        optionLoadSpecs[field] = OptionLoadSpec(path: path, params: params, idKey: idKey, nameKey: nameKey)
        failedOptionFields.remove(field)
        do {
            let raw = try await Net.shared.query(path, params)
            try Task.checkCancellation()
            var arr: [[String: Any]] = []
            if let direct = Net.objectRows(raw) {
                arr = direct
            } else {
                let d = Net.dict(raw)
                for k in ["rows", "result", "content1", "list", "data"] {
                    if let a = Net.objectRows(d[k]) { arr = a; break }
                    if let sub = d[k] as? [String: Any], let a = Net.objectRows(sub["rows"]) {
                        arr = a; break
                    }
                }
            }
            var seenIDs = Set<String>()
            var parsed: [FormOption] = []
            parsed.reserveCapacity(arr.count)
            for d in arr {
                let id = Net.str(d, idKey)
                let name = Net.str(d, nameKey)
                guard !id.isEmpty, seenIDs.insert(id).inserted else { continue }
                parsed.append(FormOption(id: id, name: name.isEmpty ? id : name))
            }
            options[field] = parsed
            loadedOptionFields.insert(field)
        } catch {
            if !Task.isCancelled && !(error is CancellationError) {
                failedOptionFields.insert(field)
                self.error = error.localizedDescription
            }
        }
    }

    func retryLoadOptions(field: String) async {
        guard let spec = optionLoadSpecs[field] else { return }
        error = nil
        await loadOptions(field: field, path: spec.path, params: spec.params, idKey: spec.idKey, nameKey: spec.nameKey)
    }

    func value(_ k: String) -> String { values[k] ?? "" }
    func set(_ k: String, _ v: String) {
        values[k] = v
        if error != nil { error = nil }
    }

    func validate(_ fields: [FormField]) -> Bool {
        for f in fields where f.required {
            if value(f.key).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let verb = (f.kind == .picker || f.kind == .date) ? "请选择" : "请填写"
                error = "\(verb)「\(f.label)」"
                return false
            }
        }
        error = nil
        return true
    }
}

struct FormView: View {
    let fields: [FormField]
    @ObservedObject var store: FormStore
    var submitTitle: String = "提交"
    var allowPhotos: Bool = true
    var onSubmit: () async -> Bool

    private struct PhotoReviewPresentation: Identifiable {
        let id = UUID()
        let mode: WeChatPhotoReviewSheet.Mode
        let drafts: [UploadPhotoDraft]
        let initialIndex: Int
    }

    @Environment(\.colorScheme) private var colorScheme
    @State private var showCamera = false
    @State private var showLibrary = false
    @State private var importingPhotoCount = 0
    @State private var activeLibraryBatchCount = 0
    @State private var photoPickerDismissed = true
    @State private var pendingBatchReview: [UploadPhotoDraft]?
    @State private var reviewPresentation: PhotoReviewPresentation?

    private var inputFieldBackground: Color {
        colorScheme == .dark ? C.bg : C.cardBg
    }

    private var hasDraftInput: Bool {
        !store.photos.isEmpty || store.values.values.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                ForEach(fields) { f in
                    fieldView(f)
                }

                if allowPhotos {
                    photoBlock
                }
            }
            .padding(12)
            .disabled(store.submitting)
        }
        .softScrollEdges(.vertical)
        .dismissKeyboardOnDrag()
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .navigationPopGuard(disableEdgePop: store.submitting || importingPhotoCount > 0 || hasDraftInput)
        .adaptiveBottomSubmitBar {
            WorkOrderSubmitBar(
                title: importingPhotoCount > 0 ? "照片导入中…" : submitTitle,
                busy: store.submitting,
                disabled: store.submitting || importingPhotoCount > 0,
                notice: store.error,
                noticeIsError: true
            ) {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                Task {
                    guard !store.submitting, importingPhotoCount == 0 else { return }
                    guard store.validate(fields) else {
                        Haptics.warning()
                        return
                    }
                    store.submitting = true
                    defer { store.submitting = false }
                    let ok = await onSubmit()
                    if ok {
                        Haptics.success()
                        store.done = true
                    } else {
                        Haptics.error()
                    }
                }
            }
        }
        .keyboardDoneToolbar()
        .background {
            Color.clear
                .fullScreenCover(isPresented: $showCamera, onDismiss: {
                    photoPickerDismissed = true
                    DispatchQueue.main.async { presentPendingReviewIfReady() }
                }) {
                    SingleCameraDraftPicker(
                        quality: 0.75,
                        onStartImport: { importingPhotoCount += 1 },
                        onComplete: { draft in
                            importingPhotoCount = max(0, importingPhotoCount - 1)
                            if let draft { queueReview([draft]) }
                        }
                    )
                    .ignoresSafeArea()
                }
        }
        .background {
            Color.clear
                .sheet(isPresented: $showLibrary, onDismiss: {
                    photoPickerDismissed = true
                    DispatchQueue.main.async { presentPendingReviewIfReady() }
                }) {
                    OrderedPhotoLibraryPicker(
                        selectionLimit: 18,
                        quality: 0.75,
                        onStartImport: { count in
                            activeLibraryBatchCount += count
                            importingPhotoCount += count
                        },
                        onComplete: { imported in
                            importingPhotoCount = max(0, importingPhotoCount - activeLibraryBatchCount)
                            activeLibraryBatchCount = 0
                            if !imported.isEmpty { queueReview(imported) }
                        }
                    )
                }
        }
        .background {
            Color.clear
                .fullScreenCover(item: $reviewPresentation, onDismiss: {
                    DispatchQueue.main.async { presentPendingReviewIfReady() }
                }) { presentation in
                    var seenCtx = Set<String>()
                    let formOrderCtx = fields.compactMap { field -> String? in
                        let rawVal = store.value(field.key).trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !rawVal.isEmpty else { return nil }
                        if field.kind == .picker {
                            let pool = store.options[field.key] ?? field.options
                            if let matched = pool.first(where: { $0.id == rawVal })?.name.trimmingCharacters(in: .whitespacesAndNewlines),
                               !matched.isEmpty {
                                return matched
                            }
                        }
                        return rawVal
                    }
                    .filter { !$0.isEmpty && seenCtx.insert($0).inserted }
                    .joined(separator: " ")
                    WeChatPhotoReviewSheet(
                        mode: presentation.mode,
                        drafts: presentation.drafts,
                        initialIndex: presentation.initialIndex,
                        confirmTitle: presentation.mode == .confirmBatch ? "使用" : "完成",
                        orderContext: formOrderCtx,
                        onUpdate: { updated in
                            if presentation.mode == .browseExisting {
                                store.photos = updated
                            }
                        },
                        onConfirm: { finalDrafts in
                            if presentation.mode == .confirmBatch {
                                let deduped = UploadPhotoDraft.deduplicate(incoming: finalDrafts, existing: store.photos)
                                store.photos.append(contentsOf: deduped.accepted)
                            } else {
                                store.photos = finalDrafts
                            }
                            reviewPresentation = nil
                        },
                        onCancel: {
                            reviewPresentation = nil
                        }
                    )
                }
        }
    }

    private func queueReview(_ batch: [UploadPhotoDraft]) {
        let existingAll = store.photos + (pendingBatchReview ?? [])
        let deduped = UploadPhotoDraft.deduplicate(incoming: batch, existing: existingAll)
        guard !deduped.accepted.isEmpty else { return }
        if var queued = pendingBatchReview {
            queued.append(contentsOf: deduped.accepted)
            pendingBatchReview = queued
        } else {
            pendingBatchReview = deduped.accepted
        }
        if !showCamera && !showLibrary && photoPickerDismissed {
            presentPendingReviewIfReady()
        }
    }

    private func presentPendingReviewIfReady() {
        guard !showCamera, !showLibrary, photoPickerDismissed, reviewPresentation == nil,
              let batch = pendingBatchReview, !batch.isEmpty else { return }
        pendingBatchReview = nil
        reviewPresentation = PhotoReviewPresentation(mode: .confirmBatch, drafts: batch, initialIndex: 0)
    }

    @ViewBuilder
    private func fieldView(_ f: FormField) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 3) {
                Text(f.label).font(.caption.weight(.medium)).foregroundColor(C.sub)
                if f.required {
                    Text("*").font(.caption.weight(.bold)).foregroundColor(C.dangerRed)
                        .accessibilityLabel("必填")
                }
            }

            switch f.kind {
            case .text:
                TextField(f.placeholder.isEmpty ? f.label : f.placeholder,
                          text: Binding(get: { store.value(f.key) },
                                        set: { store.set(f.key, $0) }))
                    .font(.system(size: 15))
                    .padding(.horizontal, 12).padding(.vertical, 10)
                    .frame(minHeight: 44)
                    .background(
                        inputFieldBackground,
                        in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(C.controlBorder, lineWidth: 0.65)
                    )

            case .multiline:
                ZStack(alignment: .topLeading) {
                    TextEditor(text: Binding(get: { store.value(f.key) },
                                             set: { store.set(f.key, $0) }))
                        .font(.system(size: 15)).frame(minHeight: 92)
                        .hideScrollBackground()
                        .padding(8)
                        .accessibilityLabel(f.label)
                    if store.value(f.key).isEmpty {
                        Text(f.placeholder).font(.system(size: 15))
                            .foregroundColor(C.sub.opacity(0.65))
                            .padding(.horizontal, 14).padding(.vertical, 14)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .background(
                    inputFieldBackground,
                    in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(C.controlBorder, lineWidth: 0.65)
                )

            case .picker:
                let opts = store.options[f.key] ?? f.options
                let selectedName = store.value(f.key + "_name")
                let optionFailed = store.failedOptionFields.contains(f.key)
                let emptyHint: String = {
                    if optionFailed { return "选项加载失败，点此重试" }
                    if store.loadedOptionFields.contains(f.key) || !f.options.isEmpty { return "暂无可选项" }
                    return "加载中…"
                }()
                if optionFailed && opts.isEmpty {
                    Button {
                        Haptics.selection()
                        Task { await store.retryLoadOptions(field: f.key) }
                    } label: {
                        HStack {
                            Image(systemName: "arrow.clockwise")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(C.dangerRed)
                            Text(emptyHint)
                                .font(.system(size: 15))
                                .foregroundColor(C.dangerRed)
                            Spacer()
                        }
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                        .background(
                            inputFieldBackground,
                            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(C.dangerRed.opacity(0.45), lineWidth: 0.8)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("重新加载\(f.label)选项")
                } else if opts.isEmpty {
                    HStack {
                        Text(emptyHint)
                            .font(.system(size: 15))
                            .foregroundColor(C.sub)
                            .multilineTextAlignment(.leading)
                        Spacer()
                        Image(systemName: "chevron.down")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(C.sub.opacity(0.55))
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(minHeight: 44)
                    .background(
                        inputFieldBackground,
                        in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(C.controlBorder, lineWidth: 0.65)
                    )
                    .accessibilityLabel(f.label)
                    .accessibilityValue("暂无可选项")
                } else {
                    let menuItems = opts.map { o in
                        StablePopoverMenuItem(
                            id: o.id,
                            title: o.name,
                            isSelected: store.value(f.key) == o.id
                        )
                    }
                    StablePopoverMenu(items: menuItems, minWidth: 200, maxWidth: 280) { selectedID in
                        if let o = opts.first(where: { $0.id == selectedID }) {
                            store.set(f.key, o.id)
                            store.set(f.key + "_name", o.name)
                        }
                    } label: {
                        HStack {
                            Text(selectedName.isEmpty ? "请选择" : selectedName)
                                .font(.system(size: 15))
                                .foregroundColor(selectedName.isEmpty ? C.sub : C.text)
                                .multilineTextAlignment(.leading)
                            Spacer()
                            Image(systemName: "chevron.down")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(C.sub)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .frame(minHeight: 44)
                        .background(
                            inputFieldBackground,
                            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(C.controlBorder, lineWidth: 0.65)
                        )
                    }
                    .accessibilityLabel(f.label)
                    .accessibilityValue(selectedName.isEmpty ? "未选择" : selectedName)
                }

            case .date:
                BusinessDateButton(title: f.label, date: store.value(f.key).isEmpty ? nil : FormView.parseDate(store.value(f.key))) {
                    store.set(f.key, FormView.formatDate($0))
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .padding(.horizontal, 12)
                .background(
                    inputFieldBackground,
                    in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(C.controlBorder, lineWidth: 0.65)
                )
                .contentShape(Rectangle())
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .elevatedCard(cornerRadius: 14)
    }

    private var photoBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("现场照片").font(.caption.weight(.medium)).foregroundColor(C.sub)
            if store.photos.isEmpty {
                if importingPhotoCount > 0 {
                    HStack(spacing: 10) {
                        ProgressView()
                            .tint(C.barAccent)
                        Text("正在导入 \(importingPhotoCount) 张照片…")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(C.bodyText)
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 16)
                    .background(C.cardBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(C.controlBorder, style: StrokeStyle(lineWidth: 1, dash: [4]))
                    )
                } else {
                    HStack(spacing: 10) {
                        if UIImagePickerController.isSourceTypeAvailable(.camera) {
                            Button {
                                photoPickerDismissed = false
                                showCamera = true
                            } label: {
                                VStack(spacing: 4) {
                                    Image(systemName: "camera.fill").font(.system(size: 20)).foregroundStyle(C.barAccent)
                                    Text("拍照").font(.caption.weight(.medium)).foregroundStyle(C.bodyText)
                                }
                                .frame(maxWidth: .infinity).padding(.vertical, 18)
                                .background(C.cardBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(C.controlBorder, style: StrokeStyle(lineWidth: 1, dash: [4]))
                                )
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.97))
                            .accessibilityLabel("拍摄现场照片")
                        }

                        Button {
                            photoPickerDismissed = false
                            showLibrary = true
                        } label: {
                            VStack(spacing: 4) {
                                Image(systemName: "photo.on.rectangle").font(.system(size: 20)).foregroundStyle(C.barAccent)
                                Text("相册").font(.caption.weight(.medium)).foregroundStyle(C.bodyText)
                            }
                            .frame(maxWidth: .infinity).padding(.vertical, 18)
                            .background(C.cardBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(C.controlBorder, style: StrokeStyle(lineWidth: 1, dash: [4]))
                            )
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.97))
                        .accessibilityLabel("从相册选择照片")
                    }
                }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(store.photos.enumerated()), id: \.element.id) { idx, draft in
                            ZStack(alignment: .topTrailing) {
                                Button {
                                    reviewPresentation = PhotoReviewPresentation(
                                        mode: .browseExisting,
                                        drafts: store.photos,
                                        initialIndex: idx
                                    )
                                } label: {
                                    Image(uiImage: draft.displayThumbnail).resizable().scaledToFill()
                                        .frame(width: 84, height: 84)
                                        .clipped()
                                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                .strokeBorder(C.controlBorder, lineWidth: 0.6)
                                        )
                                        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("预览并编辑第 \(idx + 1) 张照片")

                                Button {
                                    Haptics.light()
                                    store.photos.removeAll { $0.id == draft.id }
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundColor(.white)
                                        .frame(width: 22, height: 22)
                                        .background(Color.black.opacity(0.72), in: Circle())
                                        .overlay(Circle().strokeBorder(Color.white.opacity(0.55), lineWidth: 0.8))
                                        .frame(width: 28, height: 28)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .offset(x: 6, y: -6)
                                .accessibilityLabel("删除第 \(idx + 1) 张照片")
                            }
                            .padding(.top, 8)
                            .padding(.trailing, 6)
                        }
                        let photoItems: [StablePopoverMenuItem] = {
                            var list: [StablePopoverMenuItem] = []
                            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                                list.append(StablePopoverMenuItem(id: "camera", title: "拍照", isSelected: false, systemImage: "camera"))
                            }
                            list.append(StablePopoverMenuItem(id: "library", title: "从相册选择", isSelected: false, systemImage: "photo.on.rectangle"))
                            return list
                        }()
                        StablePopoverMenu(items: photoItems, disabled: importingPhotoCount > 0, minWidth: 168, maxWidth: 220) { selected in
                            photoPickerDismissed = false
                            if selected == "camera" {
                                showCamera = true
                            } else if selected == "library" {
                                showLibrary = true
                            }
                        } label: {
                            Group {
                                if importingPhotoCount > 0 {
                                    ProgressView()
                                } else {
                                    Image(systemName: "plus")
                                        .font(.system(size: 22, weight: .semibold)).foregroundColor(C.barAccent)
                                }
                            }
                            .frame(width: 84, height: 84)
                            .background(C.cardBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(C.controlBorder, lineWidth: 0.8)
                            )
                        }
                        .padding(.top, 8)
                        .accessibilityLabel("添加照片")
                    }
                }
                Text("共 \(store.photos.count) 张（点图可编辑）").font(.caption).foregroundColor(C.sub)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .elevatedCard(cornerRadius: 14)
    }

    private static let dateParser: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = DateRangeBar.zone
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static func parseDate(_ s: String) -> Date {
        dateParser.date(from: s) ?? Date()
    }
    static func formatDate(_ d: Date) -> String {
        DateRangeBar.display(d, includesTime: false)
    }
}
