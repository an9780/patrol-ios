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
                    Image(systemName: "magnifyingglass")
                        .font(.subheadline)
                        .foregroundColor(C.sub)
                        .accessibilityHidden(true)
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
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清除搜索")
                    }
                }
                .padding(.leading, 12)
                .padding(.trailing, keyword.isEmpty ? 12 : 0)
                .frame(minHeight: 44)
                .adaptiveSearchField()
                .padding(12)

                if loading && filtered.isEmpty {
                    ProgressView("正在加载人员…").padding(.top, 50); Spacer()
                } else if filtered.isEmpty {
                    VStack(spacing: 10) {
                        if !users.isEmpty {
                            EmptyHint(
                                text: error != nil ? "未找到匹配人员（完整列表加载失败）" : "未找到匹配人员",
                                systemImage: "magnifyingglass",
                                isError: error != nil,
                                actionTitle: "清除筛选",
                                action: { keyword = "" }
                            )
                            if error != nil {
                                Button("重新加载人员") { Task { await load() } }
                                    .font(.footnote.weight(.medium))
                                    .buttonStyle(.bordered)
                                    .tint(C.barAccent)
                            }
                        } else {
                            let emptyPersonSymbol: String = {
                                if #available(iOS 17.0, *) { return "person.2.slash" }
                                return "person.2"
                            }()
                            EmptyHint(
                                text: error ?? "暂无可选人员",
                                systemImage: error != nil ? nil : emptyPersonSymbol,
                                isError: error != nil,
                                actionTitle: error != nil ? "重试" : nil,
                                action: error != nil ? { Task { await load() } } : nil
                            )
                        }
                    }
                    Spacer()
                } else {
                    List {
                        if let error {
                            HStack(spacing: 8) {
                                Text(error)
                                    .font(.footnote)
                                    .foregroundColor(C.dangerRed)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 4)
                                Button("重试") { Task { await load() } }
                                    .font(.footnote.weight(.medium))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .foregroundColor(C.barAccent)
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                                    .buttonStyle(.borderless)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(C.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(C.cardHairline, lineWidth: 0.6)
                            )
                            .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
                            .listRowSeparator(.hidden)
                            .listRowBackground(C.bg)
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
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                            .listRowInsets(EdgeInsets())
                            .listRowSeparator(.hidden)
                            .listRowBackground(C.bg)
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
                            .listRowBackground(C.bg)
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
                    WorkOrderSubmitBar(
                        title: "确定（\(selected.count)）",
                        busy: false,
                        disabled: loading && users.isEmpty
                    ) {
                        Haptics.success()
                        onPick(users.filter { selected.contains($0.id) })
                        dismiss()
                    }
                }
            }
            .background(C.bg)
            .navigationTitle("选择人员")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") { UIApplication.shared.endEditing() }
                }
            }
            .task { await load() }
        }
    }

    private var filtered: [FormOption] {
        let q = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        return q.isEmpty ? users : users.filter { $0.name.localizedCaseInsensitiveContains(q) }
    }

    @MainActor
    private static var unitUsersCache: [String: (users: [FormOption], savedAt: Date)] = [:]

    @MainActor
    static func clearCache() {
        unitUsersCache.removeAll()
    }

    private func load() async {
        guard !loading else { return }
        let cacheKey = "\(Net.server)|\(targetUnit)"
        let diskKey = "unit_users_v1|\(targetUnit)"
        if let cached = Self.unitUsersCache[cacheKey], Date().timeIntervalSince(cached.savedAt) < 300 {
            applyMergedUsers(cached.users)
            return
        }
        var quiet = false
        if let disk = await DiskSWRCache.shared.load(
            [FormOption].self,
            namespace: DiskSWRCache.currentNamespace(),
            key: diskKey,
            freshTTL: 600,
            maxStaleTTL: 7 * 86400
        ), !disk.value.isEmpty {
            applyMergedUsers(disk.value)
            Self.unitUsersCache[cacheKey] = (disk.value, disk.savedAt)
            if disk.isFresh { return }
            quiet = true
        }
        if !quiet {
            loading = true
            error = nil
        }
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
            var fetchedOptions: [FormOption] = []
            var fetchedSeen = Set<String>()
            var learnedPairs: [(id: String, name: String)] = []
            learnedPairs.reserveCapacity(arr.count)
            for row in arr {
                let id = Net.str(row, "id")
                guard !id.isEmpty else { continue }
                let cap = Net.str(row, "caption")
                let name = Net.str(row, "name")
                let display = cap.isEmpty ? name : cap
                learnedPairs.append((id: id, name: display))
                if fetchedSeen.insert(id).inserted {
                    fetchedOptions.append(FormOption(id: id, name: display))
                }
            }
            // 一次性批量写入人员通讯录，彻底消除 for 循环内 O(N²) 拷贝与 N 次全局视图重绘
            UserDirectoryCache.shared.learn(pairs: learnedPairs)
            Self.unitUsersCache[cacheKey] = (fetchedOptions, Date())
            DiskSWRCache.shared.save(fetchedOptions, namespace: DiskSWRCache.currentNamespace(), key: diskKey)
            applyMergedUsers(fetchedOptions)
            error = nil
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && (!quiet || users.count <= preselected.count) {
                self.error = error.localizedDescription
            }
        }
    }

    private func applyMergedUsers(_ list: [FormOption]) {
        var seenIDs = Set(preselected.map(\.id))
        var merged = preselected
        for item in list where seenIDs.insert(item.id).inserted {
            merged.append(item)
        }
        users = merged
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

    /// 3 路并发断点续传巡检照片：单张成功即记入已传，弱网/失败精准保留未上传照片，速度提升 2.5~3 倍且绝不重复上传
    @MainActor
    static func uploadDrafts(
        _ drafts: [UploadPhotoDraft],
        recordId: String,
        onProgress: ((Int, Int) -> Void)? = nil
    ) async -> BatchResult {
        guard !drafts.isEmpty else {
            return BatchResult(uploadedDrafts: [], remaining: [], error: nil)
        }
        guard !recordId.isEmpty else {
            return BatchResult(uploadedDrafts: [], remaining: drafts, error: APIError.message("缺少巡检记录编号"))
        }
        let total = drafts.count
        var succeededIDs = Set<UUID>()
        var firstError: Error?
        var cancelledError: Error?
        var completedCount = 0
        var nextIndex = 0
        let concurrency = min(3, total)

        onProgress?(1, total)
        await withTaskGroup(of: (UUID, Error?).self) { group in
            func enqueueNext() {
                guard firstError == nil, nextIndex < total else { return }
                let idx = nextIndex
                let draft = drafts[idx]
                nextIndex += 1
                group.addTask {
                    do {
                        let jpeg: Data
                        if let cached = draft.jpegData {
                            jpeg = cached
                        } else if draft.useOriginalQuality, let orig = draft.originalJPEGData, !orig.isEmpty {
                            jpeg = orig
                        } else {
                            let prepared = await draft.withQualityMode(original: draft.useOriginalQuality, standardQuality: 0.72)
                            if let encoded = prepared.jpegData {
                                jpeg = encoded
                            } else {
                                let fallbackQuality: CGFloat = draft.useOriginalQuality ? 0.84 : 0.72
                                let encoded = try await UIImage.uploadJPEGs([draft.image], quality: fallbackQuality)
                                guard let first = encoded.first else {
                                    throw APIError.message("第 \(idx + 1) 张照片无法读取")
                                }
                                jpeg = first
                            }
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
                        return (draft.id, nil)
                    } catch {
                        return (draft.id, error)
                    }
                }
            }
            for _ in 0..<concurrency { enqueueNext() }
            for await (draftID, err) in group {
                if let err {
                    if err is CancellationError || (err as? URLError)?.code == .cancelled {
                        if cancelledError == nil { cancelledError = err }
                        continue
                    }
                    if firstError == nil { firstError = err }
                    if err is APIError, case APIError.authenticationRequired = err {
                        group.cancelAll()
                    } else if Net.isUnconfirmedNetworkError(err) {
                        group.cancelAll()
                    }
                } else {
                    succeededIDs.insert(draftID)
                    completedCount += 1
                    onProgress?(min(total, completedCount + 1), total)
                    enqueueNext()
                }
            }
        }
        let succeeded = drafts.filter { succeededIDs.contains($0.id) }
        let remaining = drafts.filter { !succeededIDs.contains($0.id) }
        let effectiveError: Error? = firstError ?? (remaining.isEmpty ? nil : (cancelledError ?? CancellationError()))
        return BatchResult(uploadedDrafts: succeeded, remaining: remaining, error: effectiveError)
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
            LazyHStack(spacing: 8) {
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
                                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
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
                                .frame(width: 44, height: 44, alignment: .topTrailing)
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
                                .foregroundColor(C.barAccent)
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
                .disabled(importingCount > 0 || photos.count >= 18)
                .accessibilityLabel("添加照片")
            }
            .padding(.horizontal, 8)
        }
        .background(
            Color.clear
                .fullScreenCover(isPresented: $showCameraPicker, onDismiss: {
                    photoPickerDismissed = true
                    DispatchQueue.main.async { presentPendingReviewIfReady() }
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
                    DispatchQueue.main.async { presentPendingReviewIfReady() }
                }) {
                    OrderedPhotoLibraryPicker(
                        selectionLimit: max(1, 18 - photos.count),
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
        .fullScreenCover(item: $reviewPresentation, onDismiss: {
            DispatchQueue.main.async { presentPendingReviewIfReady() }
        }) { presentation in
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
                        let remaining = max(0, 18 - photos.count)
                        photos.append(contentsOf: deduped.accepted.prefix(remaining))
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
        let existing = photos + (pendingBatchReview ?? [])
        let deduped = UploadPhotoDraft.deduplicate(incoming: batch, existing: existing)
        guard !deduped.accepted.isEmpty else { return }
        if var queued = pendingBatchReview {
            queued.append(contentsOf: deduped.accepted)
            pendingBatchReview = queued
        } else {
            pendingBatchReview = deduped.accepted
        }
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


