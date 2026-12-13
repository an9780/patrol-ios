import Photos
import PhotosUI
import SwiftUI
import UIKit

// MARK: - 人员选择（PersonSelectorActivity）

struct UserPickerScreen: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss

    let multiple: Bool
    let onPick: ([FormOption]) -> Void
    private let preselected: [FormOption]

    @State private var keyword = ""
    @State private var users: [FormOption] = []
    @State private var selected: Set<String> = []
    @State private var loading = false
    @State private var error: String?

    init(multiple: Bool, preselected: [FormOption] = [], onPick: @escaping ([FormOption]) -> Void) {
        self.multiple = multiple
        self.preselected = preselected
        self.onPick = onPick
        _users = State(initialValue: preselected)
        _selected = State(initialValue: Set(preselected.map(\.id)))
    }

    var body: some View {
        StackNavigation {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundColor(C.sub)
                    TextField("姓名", text: $keyword)
                        .font(.system(size: 15))
                        .submitLabel(.search)
                        .disableAutocorrection(true)
                    if !keyword.isEmpty {
                        Button {
                            keyword = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(C.sub)
                                .frame(width: 32, height: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清除搜索")
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .adaptiveSearchField()
                .padding(12)

                if loading && users.isEmpty {
                    ProgressView().padding(.top, 50); Spacer()
                } else if filtered.isEmpty {
                    VStack(spacing: 10) {
                        if !users.isEmpty {
                            EmptyHint(text: "未找到匹配人员")
                            Button("清除筛选") { keyword = "" }
                                .buttonStyle(.bordered)
                        } else {
                            EmptyHint(text: error ?? "没有人员")
                            if error != nil {
                                Button("重试") { Task { await load() } }
                                    .buttonStyle(.bordered)
                            }
                        }
                    }
                    Spacer()
                } else {
                    List {
                        if let error {
                            HStack {
                                Text(error).font(.footnote).foregroundColor(C.dangerRed)
                                Spacer()
                                Button("重试") { Task { await load() } }.font(.footnote)
                            }
                            .listRowBackground(Color.clear)
                        }
                        ForEach(filtered) { u in
                            Button {
                                if multiple {
                                    if selected.contains(u.id) { selected.remove(u.id) }
                                    else { selected.insert(u.id) }
                                } else {
                                    onPick([u])
                                    dismiss()
                                }
                            } label: {
                                SelectableGreenRow(title: u.name,
                                                   checked: selected.contains(u.id))
                            }
                            .buttonStyle(.plain)
                            .listRowInsets(EdgeInsets())
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                        }
                        if loading {
                            HStack {
                                Spacer()
                                ProgressView("正在加载全部人员…")
                                    .font(.footnote)
                                Spacer()
                            }
                            .padding(.vertical, 12)
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                        }
                    }
                    .listStyle(.plain)
                    .hideScrollBackground()
                    .background(C.bg)
                    .softScrollEdges(.vertical)
                    .dismissKeyboardOnDrag()
                }

                if multiple {
                    Button {
                        onPick(users.filter { selected.contains($0.id) })
                        dismiss()
                    } label: {
                        Text("确定（\(selected.count)）")
                            .font(.body.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 34)
                    }
                    .adaptiveGlassButton(prominent: true, tint: C.bar)
                    .controlSize(.large)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(C.bg, ignoresSafeAreaEdges: .bottom)
                }
            }
            .background(C.bg)
            .navigationTitle("选择人员")
            .navigationBarTitleDisplayMode(.inline)
            .keyboardDoneToolbar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .task { await load() }
        }
    }

    private var filtered: [FormOption] {
        let q = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        return q.isEmpty ? users : users.filter { $0.name.localizedCaseInsensitiveContains(q) }
    }

    private func load() async {
        guard !loading else { return }
        loading = true
        error = nil
        defer { loading = false }
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_Base/user/getUsers.do", ["unitId": app.unit])
            try Task.checkCancellation()
            let root = Net.dict(raw)
            let resolved: [[String: Any]]? = {
                if let a = Net.objectRows(raw) { return a }
                for k in ["rows", "result", "data", "list"] {
                    if let a = Net.objectRows(root[k]) { return a }
                    if let sub = root[k] as? [String: Any], let a = Net.objectRows(sub["rows"]) { return a }
                }
                return nil
            }()
            guard let arr = resolved else {
                throw APIError.message(Net.message(raw, fallback: "后台未返回人员列表"))
            }
            let directory: [FormOption] = arr.compactMap {
                let id = Net.str($0, "id")
                let cap = Net.str($0, "caption")
                let name = Net.str($0, "name")
                guard !id.isEmpty else { return nil }
                let display = cap.isEmpty ? name : cap
                UserDirectoryCache.shared.learn(id: id, name: display)
                return FormOption(id: id, name: display)
            }
            let selectedIDs = Set(preselected.map(\.id))
            users = preselected + directory.filter { !selectedIDs.contains($0.id) }
        } catch {
            if !Task.isCancelled && !(error is CancellationError) {
                self.error = error.localizedDescription
            }
        }
    }
}

// MARK: - 巡检照片直传 & 多选相册选择器

enum PatrolPhotoUploader {
    struct BatchResult {
        let uploadedDrafts: [UploadPhotoDraft]
        let remaining: [UploadPhotoDraft]
        let error: Error?
    }

    @MainActor
    static func upload(_ photos: [UIImage], recordId: String) async throws {
        guard !recordId.isEmpty, !photos.isEmpty else { return }
        var drafts: [UploadPhotoDraft] = []
        for img in photos {
            drafts.append(await UploadPhotoDraft.make(from: img, quality: 0.72))
        }
        let result = await uploadDrafts(drafts, recordId: recordId)
        if let error = result.error { throw error }
    }

    /// 逐张断点续传巡检照片：每确认一张即推进，弱网/超时仅保留未上传的剩余照片，绝不重复上传
    @MainActor
    static func uploadDrafts(
        _ drafts: [UploadPhotoDraft],
        recordId: String,
        onProgress: ((Int, Int) -> Void)? = nil
    ) async -> BatchResult {
        guard !recordId.isEmpty, !drafts.isEmpty else {
            return BatchResult(uploadedDrafts: [], remaining: [], error: nil)
        }
        var succeeded: [UploadPhotoDraft] = []
        let total = drafts.count
        for (index, draft) in drafts.enumerated() {
            onProgress?(index + 1, total)
            do {
                let jpeg: Data
                if let cached = draft.jpegData {
                    jpeg = cached
                } else {
                    let encoded = try await UIImage.uploadJPEGs([draft.image], quality: 0.72)
                    guard let first = encoded.first else {
                        throw APIError.message("第 \(index + 1) 张照片无法读取")
                    }
                    jpeg = first
                }
                let file = Net.UploadFile(
                    field: "filelist",
                    filename: "IMG_\(draft.id.uuidString.prefix(12)).jpg",
                    mime: "image/jpeg",
                    data: jpeg
                )
                let raw = try await Net.shared.upload(
                    "SIPAIIS_Base/base/updateFile.do",
                    fields: ["masterId": recordId, "tbName": "TB_TimeEfficiency_PatrolRecord_file",
                             "nameSpace": "patrolrecordfile"],
                    files: [file],
                    acceptsPlainSuccess: true)
                let dict = Net.dict(raw)
                let ok = Net.isOK(raw) || (raw as? String) == "suc" || Net.str(dict, "suc") == "1"
                guard ok else {
                    throw APIError.message("上传未获确认：" + Net.message(raw, fallback: "请稍后重试"))
                }
                succeeded.append(draft)
            } catch {
                return BatchResult(
                    uploadedDrafts: succeeded,
                    remaining: Array(drafts[index...]),
                    error: error
                )
            }
        }
        return BatchResult(uploadedDrafts: succeeded, remaining: [], error: nil)
    }
}

struct MultiPhotoLibraryPicker: UIViewControllerRepresentable {
    var selectionLimit: Int = 0
    let onPick: ([UIImage]) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.filter = .images
        config.selectionLimit = selectionLimit
        config.selection = .ordered
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: PHPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let parent: MultiPhotoLibraryPicker
        private var didFinish = false
        init(parent: MultiPhotoLibraryPicker) { self.parent = parent }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            guard !didFinish else { return }
            didFinish = true
            let entries: [(assetID: String?, provider: NSItemProvider)] = results.compactMap { result in
                guard result.itemProvider.canLoadObject(ofClass: UIImage.self) else { return nil }
                return (result.assetIdentifier, result.itemProvider)
            }
            let onPick = parent.onPick
            parent.dismiss()
            guard !entries.isEmpty else { return }
            Task { @MainActor in
                var drafts: [UploadPhotoDraft] = []
                for entry in entries {
                    let image: UIImage? = await withCheckedContinuation { continuation in
                        _ = entry.provider.loadObject(ofClass: UIImage.self) { object, _ in
                            continuation.resume(returning: object as? UIImage)
                        }
                    }
                    if let image {
                        let draft = await UploadPhotoDraft.make(from: image, assetID: entry.assetID, quality: 0.72)
                        drafts.append(draft)
                    }
                }
                let deduped = UploadPhotoDraft.deduplicate(incoming: drafts, existing: [])
                if !deduped.accepted.isEmpty {
                    onPick(deduped.accepted.map(\.image))
                }
            }
        }
    }
}

/// 120dp 高的图片网格（对应 GridView，支持微信风格选图预览与编辑）
struct PhotoGrid: View {
    private enum Source: String, Identifiable {
        case camera, library
        var id: String { rawValue }
    }

    private struct ReviewPresentation: Identifiable {
        let id = UUID()
        let mode: WeChatPhotoReviewSheet.Mode
        let drafts: [UploadPhotoDraft]
        let initialIndex: Int
    }

    @Binding var photos: [UIImage]
    @State private var photoSource: Source?
    @State private var photoSheetDismissed = true
    @State private var pendingBatchReview: [UploadPhotoDraft]?
    @State private var reviewPresentation: ReviewPresentation?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(photos.enumerated()), id: \.offset) { idx, img in
                    ZStack(alignment: .topTrailing) {
                        Button {
                            let existingDrafts = photos.map { UploadPhotoDraft(image: $0) }
                            reviewPresentation = ReviewPresentation(
                                mode: .browseExisting,
                                drafts: existingDrafts,
                                initialIndex: idx
                            )
                        } label: {
                            Image(uiImage: img).resizable().scaledToFill()
                                .frame(width: 100, height: 100)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("预览并编辑第 \(idx + 1) 张照片")

                        Button {
                            if photos.indices.contains(idx) { photos.remove(at: idx) }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(.white)
                                .background(Circle().fill(Color.black.opacity(0.55)))
                                .frame(width: 28, height: 28)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("删除第 \(idx + 1) 张照片")
                    }
                }
                Menu {
                    if UIImagePickerController.isSourceTypeAvailable(.camera) {
                        Button {
                            photoSheetDismissed = false
                            photoSource = .camera
                        } label: {
                            Label("拍照", systemImage: "camera")
                        }
                    }
                    Button {
                        photoSheetDismissed = false
                        photoSource = .library
                    } label: {
                        Label("从相册选择", systemImage: "photo.on.rectangle")
                    }
                } label: {
                    Image(systemName: "camera.fill")
                        .font(.system(size: 24)).foregroundColor(C.blue)
                        .frame(width: 100, height: 100)
                        .background(
                            C.surface,
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(C.cardBorder, style: StrokeStyle(lineWidth: 1, dash: [4]))
                        )
                }
            }
            .padding(.horizontal, 8)
        }
        .sheet(item: $photoSource, onDismiss: {
            photoSheetDismissed = true
            presentPendingReviewIfReady()
        }) { source in
            if source == .camera {
                SingleCameraDraftPicker(quality: 0.72) { draft in
                    if let draft { queueReview([draft]) }
                }
            } else {
                OrderedPhotoLibraryPicker(selectionLimit: 0, quality: 0.72) { imported in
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
                        photos = updated.map(\.image)
                    }
                },
                onConfirm: { finalDrafts in
                    if presentation.mode == .confirmBatch {
                        photos.append(contentsOf: finalDrafts.map(\.image))
                    } else {
                        photos = finalDrafts.map(\.image)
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
        if photoSource == nil && photoSheetDismissed {
            presentPendingReviewIfReady()
        }
    }

    private func presentPendingReviewIfReady() {
        guard photoSource == nil, photoSheetDismissed, reviewPresentation == nil,
              let batch = pendingBatchReview, !batch.isEmpty else { return }
        pendingBatchReview = nil
        reviewPresentation = ReviewPresentation(mode: .confirmBatch, drafts: batch, initialIndex: 0)
    }
}


