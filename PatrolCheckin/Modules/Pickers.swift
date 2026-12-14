import Photos
import PhotosUI
import SwiftUI
import UIKit

// MARK: - 人员选择（PersonSelectorActivity）

struct UserPickerScreen: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss

    let multiple: Bool
    let unitOverride: String
    let onPick: ([FormOption]) -> Void
    private let preselected: [FormOption]

    @State private var keyword = ""
    @State private var users: [FormOption] = []
    @State private var selected: Set<String> = []
    @State private var loading = false
    @State private var error: String?

    init(multiple: Bool, preselected: [FormOption] = [], unitOverride: String = "", onPick: @escaping ([FormOption]) -> Void) {
        self.multiple = multiple
        self.preselected = preselected
        self.unitOverride = unitOverride
        self.onPick = onPick
        _users = State(initialValue: preselected)
        _selected = State(initialValue: Set(preselected.map(\.id)))
    }

    private var targetUnit: String {
        unitOverride.isEmpty ? app.unit : unitOverride
    }

    var body: some View {
        StackNavigation(lightStatusBar: false) {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundColor(C.sub)
                    TextField("搜索姓名", text: $keyword)
                        .font(.system(size: 15))
                        .submitLabel(.search)
                        .disableAutocorrection(true)
                    if !keyword.isEmpty {
                        Button {
                            keyword = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(C.sub)
                                .frame(width: 34, height: 34)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清除搜索")
                    }
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 38)
                .adaptiveSearchField()
                .padding(12)

                if loading && users.isEmpty {
                    ProgressView().padding(.top, 50); Spacer()
                } else if filtered.isEmpty {
                    VStack(spacing: 10) {
                        if !users.isEmpty {
                            EmptyHint(text: error != nil ? "未找到匹配人员（完整列表加载失败）" : "未找到匹配人员")
                            HStack(spacing: 10) {
                                Button("清除筛选") { keyword = "" }
                                    .buttonStyle(.bordered)
                                if error != nil {
                                    Button("重试") { Task { await load() } }
                                        .buttonStyle(.bordered)
                                }
                            }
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
                                Haptics.selection()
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
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if multiple {
                    workOrderSubmit("确定（\(selected.count)）", busy: false) {
                        Haptics.success()
                        onPick(users.filter { selected.contains($0.id) })
                        dismiss()
                    }
                }
            }
            .background(C.bg)
            .navigationTitle("选择人员")
            .navigationBarTitleDisplayMode(.inline)
            .keyboardDoneToolbar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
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
                "SIPAIIS_Base/user/getUsers.do", ["unitId": targetUnit])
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
            var seenIDs = Set(preselected.map(\.id))
            var merged = preselected
            for row in arr {
                let id = Net.str(row, "id")
                guard !id.isEmpty else { continue }
                let cap = Net.str(row, "caption")
                let name = Net.str(row, "name")
                let display = cap.isEmpty ? name : cap
                UserDirectoryCache.shared.learn(id: id, name: display)
                if seenIDs.insert(id).inserted {
                    merged.append(FormOption(id: id, name: display))
                }
            }
            users = merged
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
        let encoded = try await UIImage.uploadJPEGs(photos, quality: 0.72)
        let drafts = zip(photos, encoded).map { img, data in
            UploadPhotoDraft(image: img, jpegData: data)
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

/// 120dp 高的图片网格（对应 GridView，支持微信风格选图预览、编辑、去重与稳定 ID）
struct PhotoGrid: View {
    private struct ReviewPresentation: Identifiable {
        let id = UUID()
        let mode: WeChatPhotoReviewSheet.Mode
        let drafts: [UploadPhotoDraft]
        let initialIndex: Int
    }

    @Binding var photos: [UploadPhotoDraft]
    @State private var showCameraPicker = false
    @State private var showLibraryPicker = false
    @State private var importingCount = 0
    @State private var activeLibraryBatchCount = 0
    @State private var photoPickerDismissed = true
    @State private var pendingBatchReview: [UploadPhotoDraft]?
    @State private var reviewPresentation: ReviewPresentation?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(photos.enumerated()), id: \.element.id) { idx, draft in
                    ZStack(alignment: .topTrailing) {
                        Button {
                            reviewPresentation = ReviewPresentation(
                                mode: .browseExisting,
                                drafts: photos,
                                initialIndex: idx
                            )
                        } label: {
                            Image(uiImage: draft.displayThumbnail).resizable().scaledToFill()
                                .frame(width: 100, height: 100)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(C.cardHairline, lineWidth: 0.6)
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("预览并编辑第 \(idx + 1) 张照片")

                        Button {
                            Haptics.light()
                            photos.removeAll { $0.id == draft.id }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundColor(.white)
                                .frame(width: 22, height: 22)
                                .background(Color.black.opacity(0.72), in: Circle())
                                .overlay(Circle().strokeBorder(Color.white.opacity(0.55), lineWidth: 0.9))
                                .frame(width: 40, height: 40, alignment: .topTrailing)
                                .padding(4)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("删除第 \(idx + 1) 张照片")
                    }
                }
                Menu {
                    if UIImagePickerController.isSourceTypeAvailable(.camera) {
                        Button {
                            photoPickerDismissed = false
                            showCameraPicker = true
                        } label: {
                            Label("拍照", systemImage: "camera")
                        }
                    }
                    Button {
                        photoPickerDismissed = false
                        showLibraryPicker = true
                    } label: {
                        Label("从相册选择", systemImage: "photo.on.rectangle")
                    }
                } label: {
                    VStack(spacing: 6) {
                        if importingCount > 0 {
                            ProgressView().scaleEffect(0.85)
                            Text("导入中…")
                                .font(.caption2.weight(.medium))
                                .foregroundColor(C.sub)
                        } else {
                            Image(systemName: "camera.fill")
                                .font(.system(size: 22, weight: .medium))
                                .foregroundColor(C.blue)
                            Text("添加照片")
                                .font(.caption2.weight(.medium))
                                .foregroundColor(C.sub)
                        }
                    }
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
                .disabled(importingCount > 0)
                .accessibilityLabel("添加照片")
            }
            .padding(.horizontal, 8)
        }
        .background(
            Color.clear
                .fullScreenCover(isPresented: $showCameraPicker, onDismiss: {
                    photoPickerDismissed = true
                    presentPendingReviewIfReady()
                }) {
                    SingleCameraDraftPicker(
                        quality: 0.72,
                        onStartImport: { importingCount += 1 },
                        onComplete: { draft in
                            importingCount = max(0, importingCount - 1)
                            if let draft { queueReview([draft]) }
                        }
                    )
                    .ignoresSafeArea()
                }
        )
        .background(
            Color.clear
                .sheet(isPresented: $showLibraryPicker, onDismiss: {
                    photoPickerDismissed = true
                    presentPendingReviewIfReady()
                }) {
                    OrderedPhotoLibraryPicker(
                        selectionLimit: 18,
                        quality: 0.72,
                        onStartImport: { count in
                            activeLibraryBatchCount += count
                            importingCount += count
                        },
                        onComplete: { imported in
                            importingCount = max(0, importingCount - activeLibraryBatchCount)
                            activeLibraryBatchCount = 0
                            if !imported.isEmpty { queueReview(imported) }
                        }
                    )
                }
        )
        .fullScreenCover(item: $reviewPresentation) { presentation in
            WeChatPhotoReviewSheet(
                mode: presentation.mode,
                drafts: presentation.drafts,
                initialIndex: presentation.initialIndex,
                confirmTitle: presentation.mode == .confirmBatch ? "使用" : "完成",
                onUpdate: { updated in
                    if presentation.mode == .browseExisting {
                        photos = updated
                    }
                },
                onConfirm: { finalDrafts in
                    if presentation.mode == .confirmBatch {
                        let deduped = UploadPhotoDraft.deduplicate(incoming: finalDrafts, existing: photos)
                        photos.append(contentsOf: deduped.accepted)
                    } else {
                        photos = finalDrafts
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
        let deduped = UploadPhotoDraft.deduplicate(incoming: batch, existing: photos)
        guard !deduped.accepted.isEmpty else { return }
        pendingBatchReview = deduped.accepted
        if !showCameraPicker && !showLibraryPicker && photoPickerDismissed {
            presentPendingReviewIfReady()
        }
    }

    private func presentPendingReviewIfReady() {
        guard !showCameraPicker, !showLibraryPicker, photoPickerDismissed, reviewPresentation == nil,
              let batch = pendingBatchReview, !batch.isEmpty else { return }
        pendingBatchReview = nil
        reviewPresentation = ReviewPresentation(mode: .confirmBatch, drafts: batch, initialIndex: 0)
    }
}


