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

struct FormOption: Identifiable, Hashable {
    static func showsProcessItem(_ name: String) -> Bool {
        !name.contains("变压器") && !name.contains("變壓器")
    }
    let id: String
    let name: String

    static func treeOptions(from data: Any, users: Bool) -> [FormOption] {
        let roots = Net.array(data, key: "result")
        var found = Set<String>()
        func walk(_ nodes: [[String: Any]]) -> [FormOption] {
            nodes.flatMap { node -> [FormOption] in
                let children = Net.array(node, key: "children")
                let id = Net.str(node, "id")
                let name = Net.str(node, "label")
                let selectable = users ? Net.str(node, "type") == "U" : children.isEmpty
                if selectable && !id.isEmpty && !name.isEmpty && found.insert(id).inserted {
                    return [FormOption(id: id, name: name)]
                }
                return walk(children)
            }
        }
        return walk(roots.isEmpty ? Net.array(data) : roots)
    }
}

/// 完整组织架构节点（保留集团/公司 C、板块 B、区域中心 CE 与单厂 W），用于高权限多厂区排版与切换。
struct OrgUnit: Identifiable, Hashable, Codable {
    let id: String
    let name: String
    let type: String
    let depth: Int
    let hasChildren: Bool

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
}

@MainActor
final class FormStore: ObservableObject {
    @Published var values: [String: String] = [:]
    @Published var photos: [UIImage] = []
    @Published var options: [String: [FormOption]] = [:]
    @Published var loading = false
    @Published var submitting = false
    @Published var error: String?
    @Published var done = false

    /// 加载某个 picker 字段的选项
    func loadOptions(field: String, path: String, params: [String: String],
                     idKey: String = "id", nameKey: String = "name") async {
        do {
            let raw = try await Net.shared.query(path, params)
            try Task.checkCancellation()
            var arr: [[String: Any]] = []
            if let d = raw as? [String: Any] {
                for k in ["rows", "result", "content1", "list", "data"] {
                    if let a = d[k] as? [[String: Any]] { arr = a; break }
                    if let sub = d[k] as? [String: Any], let a = sub["rows"] as? [[String: Any]] {
                        arr = a; break
                    }
                }
            }
            options[field] = arr.compactMap { d in
                let id = Net.str(d, idKey)
                let name = Net.str(d, nameKey)
                guard !id.isEmpty else { return nil }
                return FormOption(id: id, name: name.isEmpty ? id : name)
            }
        } catch {
            if !Task.isCancelled && !(error is CancellationError) {
                self.error = error.localizedDescription
            }
        }
    }

    func value(_ k: String) -> String { values[k] ?? "" }
    func set(_ k: String, _ v: String) { values[k] = v }

    func validate(_ fields: [FormField]) -> Bool {
        for f in fields where f.required {
            if value(f.key).trimmingCharacters(in: .whitespaces).isEmpty {
                error = "请填写「\(f.label)」"
                return false
            }
        }
        return true
    }
}

struct FormView: View {
    let fields: [FormField]
    @ObservedObject var store: FormStore
    var submitTitle: String = "提交"
    var allowPhotos: Bool = true
    var onSubmit: () async -> Bool

    private enum PhotoSource: Identifiable {
        case camera, library
        var id: Self { self }
    }

    private struct PhotoReviewPresentation: Identifiable {
        let id = UUID()
        let mode: WeChatPhotoReviewSheet.Mode
        let drafts: [UploadPhotoDraft]
        let initialIndex: Int
    }

    @State private var photoSource: PhotoSource?
    @State private var pendingBatchReview: [UploadPhotoDraft]?
    @State private var reviewPresentation: PhotoReviewPresentation?

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                ForEach(fields) { f in
                    fieldView(f)
                }

                if allowPhotos {
                    photoBlock
                }

                VStack(spacing: 8) {
                    Button {
                        Task {
                            guard store.validate(fields) else { return }
                            store.submitting = true
                            let ok = await onSubmit()
                            store.submitting = false
                            if ok {
                                Haptics.success()
                                store.done = true
                            }
                        }
                    } label: {
                        HStack(spacing: 8) {
                            if store.submitting { ProgressView().tint(.white) }
                            Text(store.submitting ? "提交中…" : submitTitle)
                                .font(.body.weight(.semibold))
                        }
                        .frame(maxWidth: .infinity, minHeight: 34)
                    }
                    .adaptiveGlassButton(prominent: true, tint: C.bar)
                    .controlSize(.large)
                    .disabled(store.submitting)

                    if let e = store.error {
                        Text(e).font(.caption).foregroundColor(.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(12)
                .background(C.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(C.cardHairline, lineWidth: 0.6)
                )
            }
            .padding(12)
        }
        .softScrollEdges(.vertical)
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .keyboardDoneToolbar()
        .sheet(item: $photoSource, onDismiss: {
            presentPendingReviewIfReady()
        }) { source in
            if source == .camera {
                SingleCameraDraftPicker(quality: 0.75) { draft in
                    if let draft { queueReview([draft]) }
                }
            } else {
                OrderedPhotoLibraryPicker(selectionLimit: 0, quality: 0.75) { imported in
                    if !imported.isEmpty { queueReview(imported) }
                }
            }
        }
        .fullScreenCover(item: $reviewPresentation) { presentation in
            WeChatPhotoReviewSheet(
                mode: presentation.mode,
                drafts: presentation.drafts,
                initialIndex: presentation.initialIndex,
                confirmTitle: presentation.mode == .confirmBatch ? "使用" : "完成",
                onUpdate: { updated in
                    if presentation.mode == .browseExisting {
                        store.photos = updated.map(\.image)
                    }
                },
                onConfirm: { finalDrafts in
                    if presentation.mode == .confirmBatch {
                        store.photos.append(contentsOf: finalDrafts.map(\.image))
                    } else {
                        store.photos = finalDrafts.map(\.image)
                    }
                    reviewPresentation = nil
                },
                onCancel: {
                    reviewPresentation = nil
                }
            )
        }
    }

    private func queueReview(_ batch: [UploadPhotoDraft]) {
        pendingBatchReview = batch
        if photoSource == nil {
            presentPendingReviewIfReady()
        }
    }

    private func presentPendingReviewIfReady() {
        guard photoSource == nil, reviewPresentation == nil,
              let batch = pendingBatchReview, !batch.isEmpty else { return }
        pendingBatchReview = nil
        reviewPresentation = PhotoReviewPresentation(mode: .confirmBatch, drafts: batch, initialIndex: 0)
    }

    @ViewBuilder
    private func fieldView(_ f: FormField) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 3) {
                Text(f.label).font(.system(size: 12)).foregroundColor(C.sub)
                if f.required { Text("*").font(.system(size: 12)).foregroundColor(.red) }
            }

            switch f.kind {
            case .text:
                TextField(f.placeholder.isEmpty ? f.label : f.placeholder,
                          text: Binding(get: { store.value(f.key) },
                                        set: { store.set(f.key, $0) }))
                    .font(.system(size: 15))
                    .padding(.horizontal, 12).padding(.vertical, 11)
                    .background(
                        C.cardBg,
                        in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(C.cardHairline, lineWidth: 0.6)
                    )

            case .multiline:
                ZStack(alignment: .topLeading) {
                    TextEditor(text: Binding(get: { store.value(f.key) },
                                             set: { store.set(f.key, $0) }))
                        .font(.system(size: 15)).frame(minHeight: 92)
                        .padding(8)
                    if store.value(f.key).isEmpty {
                        Text(f.placeholder).font(.system(size: 15))
                            .foregroundColor(C.sub.opacity(0.6))
                            .padding(.horizontal, 14).padding(.vertical, 14)
                            .allowsHitTesting(false)
                    }
                }
                .background(
                    C.cardBg,
                    in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(C.cardHairline, lineWidth: 0.6)
                )

            case .picker:
                let opts = store.options[f.key] ?? []
                Menu {
                    ForEach(opts) { o in
                        Button(o.name) { store.set(f.key, o.id); store.set(f.key + "_name", o.name) }
                    }
                } label: {
                    HStack {
                        Text(store.value(f.key + "_name").isEmpty
                             ? (opts.isEmpty ? "加载中…" : "请选择")
                             : store.value(f.key + "_name"))
                            .font(.system(size: 15))
                            .foregroundColor(store.value(f.key + "_name").isEmpty ? C.sub : C.text)
                        Spacer()
                        Image(systemName: "chevron.down").font(.system(size: 12)).foregroundColor(C.sub)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 11)
                    .background(
                        C.cardBg,
                        in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(C.cardHairline, lineWidth: 0.6)
                    )
                }

            case .date:
                BusinessDateButton(title: f.label, date: store.value(f.key).isEmpty ? nil : FormView.parseDate(store.value(f.key))) {
                    store.set(f.key, FormView.formatDate($0))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(C.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(C.cardHairline, lineWidth: 0.6)
        )
    }

    private var photoBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("现场照片").font(.system(size: 12)).foregroundColor(C.sub)
            if store.photos.isEmpty {
                HStack(spacing: 10) {
                    Button { photoSource = .camera } label: {
                        VStack(spacing: 4) {
                            Image(systemName: "camera.fill").font(.system(size: 20))
                            Text("拍照").font(.system(size: 11))
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 18)
                        .background(C.cardBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(C.cardBorder, style: StrokeStyle(lineWidth: 1, dash: [4]))
                        )
                    }
                    .buttonStyle(.plain)

                    Button { photoSource = .library } label: {
                        VStack(spacing: 4) {
                            Image(systemName: "photo.on.rectangle").font(.system(size: 20))
                            Text("相册").font(.system(size: 11))
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 18)
                        .background(C.cardBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(C.cardBorder, style: StrokeStyle(lineWidth: 1, dash: [4]))
                        )
                    }
                    .buttonStyle(.plain)
                }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(store.photos.enumerated()), id: \.offset) { idx, img in
                            ZStack(alignment: .topTrailing) {
                                Button {
                                    let drafts = store.photos.map { UploadPhotoDraft(image: $0) }
                                    reviewPresentation = PhotoReviewPresentation(
                                        mode: .browseExisting,
                                        drafts: drafts,
                                        initialIndex: idx
                                    )
                                } label: {
                                    Image(uiImage: img).resizable().scaledToFill()
                                        .frame(width: 84, height: 84)
                                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("预览并编辑第 \(idx + 1) 张照片")

                                Button {
                                    if store.photos.indices.contains(idx) { store.photos.remove(at: idx) }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundColor(.white)
                                        .background(Circle().fill(Color.black.opacity(0.55)))
                                        .padding(4)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        Menu {
                            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                                Button { photoSource = .camera } label: { Label("拍照", systemImage: "camera") }
                            }
                            Button { photoSource = .library } label: { Label("从相册选择", systemImage: "photo.on.rectangle") }
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 22, weight: .semibold)).foregroundColor(C.blue)
                                .frame(width: 84, height: 84)
                                .background(C.cardBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(C.cardBorder, lineWidth: 0.8)
                                )
                        }
                    }
                }
                Text("共 \(store.photos.count) 张（点图可编辑）").font(.system(size: 11)).foregroundColor(C.sub)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(C.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(C.cardHairline, lineWidth: 0.6)
        )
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
