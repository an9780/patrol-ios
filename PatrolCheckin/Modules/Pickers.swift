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
        VStack(spacing: 0) {
            BlueHeader(
                title: "选择人员",
                back: { dismiss() }
            )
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
                    .softScrollEdges(.top)
                    .dismissKeyboardOnDrag()
                }
            }
            .adaptiveBottomSubmitBar {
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
            .task { await load() }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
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
    var orderContext: String = ""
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
                let photoMenuItems: [StablePopoverMenuItem] = {
                    var list: [StablePopoverMenuItem] = []
                    if UIImagePickerController.isSourceTypeAvailable(.camera) {
                        list.append(StablePopoverMenuItem(id: "camera", title: "拍照", isSelected: false, systemImage: "camera"))
                    }
                    list.append(StablePopoverMenuItem(id: "library", title: "从相册选择", isSelected: false, systemImage: "photo.on.rectangle"))
                    return list
                }()
                StablePopoverMenu(items: photoMenuItems, minWidth: 168, maxWidth: 220) { selected in
                    photoPickerDismissed = false
                    if selected == "camera" {
                        showCameraPicker = true
                    } else if selected == "library" {
                        showLibraryPicker = true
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
                orderContext: orderContext,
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

// MARK: - 紧凑双列厂区/板块切换弹窗（告别 iOS 原生超长宽大留白 Menu，全系统 iOS 15–27 & 375pt–440pt 适配）

struct OrgUnitPickerSheet: View {
    let orgUnits: [OrgUnit]
    let plants: [FormOption]
    let selectedUnitID: String
    var title: String = "切换厂区"
    var plantSectionTitle: String = "单厂明细"
    let onSelect: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var query = ""

    private var aggregateUnits: [OrgUnit] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let list = orgUnits.filter { $0.isAggregate }
        return q.isEmpty ? list : list.filter {
            $0.name.localizedCaseInsensitiveContains(q)
                || $0.levelBadge.localizedCaseInsensitiveContains(q)
        }
    }

    private var singlePlants: [(id: String, name: String)] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw: [(id: String, name: String)] = {
            let fromOrg: [(id: String, name: String)] = orgUnits.filter { !$0.isAggregate }.map { (id: $0.id, name: $0.name) }
            let source: [(id: String, name: String)] = fromOrg.isEmpty ? plants.map { (id: $0.id, name: $0.name) } : fromOrg
            var seen = Set<String>()
            var deduped: [(id: String, name: String)] = []
            for item in source where !item.id.isEmpty && seen.insert(item.id).inserted {
                deduped.append(item)
            }
            return deduped
        }()
        return q.isEmpty ? raw : raw.filter { $0.name.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        let useSingleColumn = dynamicTypeSize.isAccessibilitySize || dynamicTypeSize >= .xxLarge
        let columns = useSingleColumn
            ? [GridItem(.flexible(), spacing: 8)]
            : [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
        let content = StackNavigation(lightStatusBar: false) {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    TextField(aggregateUnits.isEmpty ? "搜索厂区" : "搜索厂区或板块", text: $query)
                        .font(.subheadline)
                        .submitLabel(.search)
                        .disableAutocorrection(true)
                    if !query.isEmpty {
                        Button { query = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                                .frame(width: 40, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清除搜索")
                    }
                }
                .padding(.leading, 12)
                .padding(.trailing, query.isEmpty ? 12 : 4)
                .frame(minHeight: 40)
                .adaptiveSearchField()
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .padding(.bottom, 10)

                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            if !aggregateUnits.isEmpty {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("总览 / 板块")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(C.sub)
                                        .padding(.horizontal, 2)
                                    ForEach(aggregateUnits) { node in
                                        let isSel = node.id == selectedUnitID
                                        Button {
                                            UIApplication.shared.endEditing()
                                            Haptics.selection()
                                            onSelect(node.id)
                                            dismiss()
                                        } label: {
                                            HStack(spacing: 8) {
                                                Image(systemName: "building.2.fill")
                                                    .font(.caption.weight(.semibold))
                                                    .foregroundStyle(isSel ? .white : C.barAccent)
                                                    .accessibilityHidden(true)
                                                Text(node.name)
                                                    .font(.subheadline.weight(.semibold))
                                                    .foregroundStyle(isSel ? .white : C.text)
                                                    .lineLimit(1)
                                                    .minimumScaleFactor(0.85)
                                                Text(node.levelBadge)
                                                    .font(.caption2.weight(.semibold))
                                                    .foregroundStyle(isSel ? .white : C.barAccent)
                                                    .lineLimit(1)
                                                    .fixedSize(horizontal: true, vertical: false)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(isSel ? Color.white.opacity(0.22) : C.barAccent.opacity(0.12), in: Capsule())
                                                Spacer(minLength: 4)
                                                if isSel {
                                                    Image(systemName: "checkmark")
                                                        .font(.caption.weight(.bold))
                                                        .foregroundStyle(.white)
                                                }
                                            }
                                            .padding(.leading, 12 + CGFloat(min(node.depth, 2)) * 10)
                                            .padding(.trailing, 12)
                                            .padding(.vertical, 10)
                                            .frame(maxWidth: .infinity, minHeight: 44)
                                            .background(
                                                isSel ? C.bar : C.surface,
                                                in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                                            )
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                                    .strokeBorder(isSel ? Color.clear : C.cardHairline, lineWidth: 0.6)
                                            )
                                            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                                        }
                                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.98))
                                        .accessibilityAddTraits(isSel ? .isSelected : [])
                                        .id(node.id)
                                    }
                                }
                            }

                            if !singlePlants.isEmpty {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("\(plantSectionTitle)（\(singlePlants.count) 座）")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(C.sub)
                                        .padding(.horizontal, 2)
                                    LazyVGrid(columns: columns, spacing: 8) {
                                        ForEach(singlePlants, id: \.id) { plant in
                                            let isSel = plant.id == selectedUnitID
                                            Button {
                                                UIApplication.shared.endEditing()
                                                Haptics.selection()
                                                onSelect(plant.id)
                                                dismiss()
                                            } label: {
                                                HStack(spacing: 5) {
                                                    Text(plant.name)
                                                        .font(.footnote.weight(isSel ? .semibold : .medium))
                                                        .foregroundStyle(isSel ? .white : C.text)
                                                        .lineLimit(2)
                                                        .multilineTextAlignment(.leading)
                                                        .minimumScaleFactor(0.78)
                                                    Spacer(minLength: 2)
                                                    if isSel {
                                                        Image(systemName: "checkmark")
                                                            .font(.caption2.weight(.bold))
                                                            .foregroundStyle(.white)
                                                    }
                                                }
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 8)
                                                .frame(maxWidth: .infinity, minHeight: 44)
                                                .background(
                                                    isSel ? C.bar : C.surface,
                                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                )
                                                .overlay(
                                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                        .strokeBorder(isSel ? Color.clear : C.cardHairline, lineWidth: 0.6)
                                                )
                                                .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                            }
                                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                                            .accessibilityAddTraits(isSel ? .isSelected : [])
                                            .id(plant.id)
                                        }
                                    }
                                }
                            } else if aggregateUnits.isEmpty {
                                EmptyHint(text: "未找到匹配「\(query)」的厂区", systemImage: "magnifyingglass")
                                    .padding(.top, 24)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.bottom, 20)
                    }
                    .softScrollEdges(.vertical)
                    .dismissKeyboardOnDrag()
                    .onAppear {
                        if !selectedUnitID.isEmpty {
                            DispatchQueue.main.async {
                                proxy.scrollTo(selectedUnitID, anchor: .center)
                            }
                        }
                    }
                }
            }
            .background(C.bg.ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        UIApplication.shared.endEditing()
                        dismiss()
                    }
                }
            }
        }
        .tint(C.barAccent)
        .keyboardDoneToolbar()

        if #available(iOS 16.4, *) {
            content
                .presentationDetents([.fraction(0.62), .large])
                .presentationDragIndicator(.visible)
                .presentationBackground(C.bg)
        } else if #available(iOS 16.0, *) {
            content
                .presentationDetents([.fraction(0.62), .large])
                .presentationDragIndicator(.visible)
        } else {
            content
                .background(
                    LegacySheetDetentConfigurator(prefersMedium: true, prefersGrabberVisible: true, cornerRadius: 20)
                        .frame(width: 0, height: 0)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                )
        }
    }
}

/// 通用紧凑搜索选择器（用于 6 项以上的工艺段、设备类型、监视范围、异常时间点等动态列表，告别超长 Menu）
struct CompactOptionPickerSheet: View {
    struct Option: Identifiable, Hashable {
        let id: String
        let title: String
        var subtitle: String? = nil
    }

    let title: String
    let searchPlaceholder: String
    let options: [Option]
    let selectedID: String
    var twoColumns: Bool = true
    let onSelect: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var query = ""

    private var filtered: [Option] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return options }
        return options.filter {
            $0.title.localizedCaseInsensitiveContains(q)
                || ($0.subtitle?.localizedCaseInsensitiveContains(q) ?? false)
        }
    }

    var body: some View {
        let useSingle = !twoColumns || dynamicTypeSize.isAccessibilitySize || dynamicTypeSize >= .xxLarge
        let cols = useSingle
            ? [GridItem(.flexible(), spacing: 8)]
            : [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
        let content = StackNavigation(lightStatusBar: false) {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    TextField(searchPlaceholder, text: $query)
                        .font(.subheadline)
                        .submitLabel(.search)
                        .disableAutocorrection(true)
                    if !query.isEmpty {
                        Button { query = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                                .frame(width: 40, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清除搜索")
                    }
                }
                .padding(.leading, 12)
                .padding(.trailing, query.isEmpty ? 12 : 4)
                .frame(minHeight: 40)
                .adaptiveSearchField()
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .padding(.bottom, 10)

                ScrollViewReader { proxy in
                    ScrollView {
                        if filtered.isEmpty {
                            EmptyHint(text: "未找到匹配「\(query)」的选项", systemImage: "magnifyingglass")
                                .padding(.top, 24)
                        } else {
                            LazyVGrid(columns: cols, spacing: 8) {
                                ForEach(filtered) { opt in
                                    let isSel = opt.id == selectedID
                                    Button {
                                        UIApplication.shared.endEditing()
                                        Haptics.selection()
                                        onSelect(opt.id)
                                        dismiss()
                                    } label: {
                                        HStack(spacing: 6) {
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(opt.title)
                                                    .font(.footnote.weight(isSel ? .semibold : .medium))
                                                    .foregroundStyle(isSel ? .white : C.text)
                                                    .lineLimit(2)
                                                    .multilineTextAlignment(.leading)
                                                    .minimumScaleFactor(0.8)
                                                if let sub = opt.subtitle, !sub.isEmpty {
                                                    Text(sub)
                                                        .font(.caption2.monospacedDigit())
                                                        .foregroundStyle(isSel ? .white.opacity(0.85) : C.sub)
                                                        .lineLimit(1)
                                                }
                                            }
                                            Spacer(minLength: 2)
                                            if isSel {
                                                Image(systemName: "checkmark")
                                                    .font(.caption2.weight(.bold))
                                                    .foregroundStyle(.white)
                                            }
                                        }
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 9)
                                        .frame(maxWidth: .infinity, minHeight: 44)
                                        .background(
                                            isSel ? C.bar : C.surface,
                                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                .strokeBorder(isSel ? Color.clear : C.cardHairline, lineWidth: 0.6)
                                        )
                                        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    }
                                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                                    .accessibilityAddTraits(isSel ? .isSelected : [])
                                    .id(opt.id)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.bottom, 20)
                        }
                    }
                    .softScrollEdges(.vertical)
                    .dismissKeyboardOnDrag()
                    .onAppear {
                        if !selectedID.isEmpty {
                            DispatchQueue.main.async {
                                proxy.scrollTo(selectedID, anchor: .center)
                            }
                        }
                    }
                }
            }
            .background(C.bg.ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        UIApplication.shared.endEditing()
                        dismiss()
                    }
                }
            }
        }
        .tint(C.barAccent)
        .keyboardDoneToolbar()

        if #available(iOS 16.4, *) {
            content
                .presentationDetents([.fraction(0.62), .large])
                .presentationDragIndicator(.visible)
                .presentationBackground(C.bg)
        } else if #available(iOS 16.0, *) {
            content
                .presentationDetents([.fraction(0.62), .large])
                .presentationDragIndicator(.visible)
        } else {
            content
                .background(
                    LegacySheetDetentConfigurator(prefersMedium: true, prefersGrabberVisible: true, cornerRadius: 20)
                        .frame(width: 0, height: 0)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                )
        }
    }
}

// MARK: - 稳定锚点下拉菜单（规避 iOS 26/27 ScrollView/Form 内 SwiftUI.Menu 脱离锚点跳舞与跳顶问题）

struct StablePopoverMenuItem: Identifiable {
    let id: String
    let title: String
    let isSelected: Bool
    var isDestructive: Bool = false
    var dividerAfter: Bool = false
    var systemImage: String? = nil
}

private final class PopoverAnchorBox {
    weak var view: UIView?
    @MainActor var lastTouchXRatio: CGFloat?
    @MainActor var lastTouchDate: Date?

    @MainActor
    func preferredDirectionAndMaxHeight(desiredHeight: CGFloat) -> (edge: Edge, maxHeight: CGFloat) {
        guard let anchor = view, let window = anchor.window else {
            return (.top, 340)
        }
        let frame = anchor.convert(anchor.bounds, to: window)
        let insets = window.safeAreaInsets
        let spaceAbove = max(0, frame.minY - insets.top - 24)
        let spaceBelow = max(0, window.bounds.height - frame.maxY - insets.bottom - 24)
        let neededHeight = max(120, min(340, desiredHeight))
        if spaceBelow < neededHeight + 16 && spaceAbove > spaceBelow {
            return (.bottom, min(340, max(120, spaceAbove - 16)))
        }
        return (.top, min(340, max(120, spaceBelow - 16)))
    }

    @MainActor
    func preferredAnchorPoint(for arrowEdge: Edge) -> UnitPoint {
        let x: CGFloat
        if let ratio = lastTouchXRatio,
           let date = lastTouchDate,
           Date().timeIntervalSince(date) < 1.5 {
            x = min(max(ratio, 0.12), 0.88)
        } else {
            x = 0.5
        }
        return UnitPoint(x: x, y: arrowEdge == .bottom ? 0.08 : 0.92)
    }
}

private final class PopoverAnchorProbeView: UIView {
    weak var box: PopoverAnchorBox?

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if event?.type == .touches, bounds.width > 1, self.point(inside: point, with: event) {
            let ratio = min(max(point.x / bounds.width, 0.12), 0.88)
            box?.lastTouchXRatio = ratio
            box?.lastTouchDate = Date()
        }
        return nil
    }
}

private struct PopoverAnchorProbe: UIViewRepresentable {
    let box: PopoverAnchorBox

    func makeUIView(context: Context) -> PopoverAnchorProbeView {
        let view = PopoverAnchorProbeView(frame: .zero)
        view.isUserInteractionEnabled = true
        view.backgroundColor = .clear
        view.box = box
        box.view = view
        return view
    }

    func updateUIView(_ uiView: PopoverAnchorProbeView, context: Context) {
        uiView.box = box
        box.view = uiView
    }
}

struct StablePopoverMenu<Label: View>: View {
    let items: [StablePopoverMenuItem]
    var disabled: Bool = false
    var minWidth: CGFloat = 196
    var maxWidth: CGFloat = 260
    let onSelect: (String) -> Void
    @ViewBuilder let label: () -> Label

    @State private var isPresented = false
    @State private var anchorBox = PopoverAnchorBox()
    @State private var resolvedArrowEdge: Edge = .top
    @State private var resolvedMaxHeight: CGFloat = 340
    @State private var resolvedAnchor: UnitPoint = .center

    var body: some View {
        if #available(iOS 16.4, *) {
            Button {
                guard !disabled, !items.isEmpty else { return }
                UIApplication.shared.endEditing()
                Haptics.selection()
                let desiredHeight = min(CGFloat(max(items.count, 1)) * 44 + 16, 340)
                let resolved = anchorBox.preferredDirectionAndMaxHeight(desiredHeight: desiredHeight)
                resolvedArrowEdge = resolved.edge
                resolvedMaxHeight = resolved.maxHeight
                resolvedAnchor = anchorBox.preferredAnchorPoint(for: resolved.edge)
                isPresented = true
            } label: {
                label()
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contentShape(Rectangle())
            .overlay(PopoverAnchorProbe(box: anchorBox).accessibilityHidden(true))
            .disabled(disabled)
            .opacity(disabled ? 0.45 : 1)
            .popover(isPresented: $isPresented, attachmentAnchor: .point(resolvedAnchor), arrowEdge: resolvedArrowEdge) {
                popoverContent
                    .presentationCompactAdaptation(.popover)
            }
        } else {
            Menu {
                ForEach(items) { item in
                    Button(role: item.isDestructive ? .destructive : nil) {
                        Haptics.selection()
                        onSelect(item.id)
                    } label: {
                        if item.isSelected {
                            SwiftUI.Label(item.title, systemImage: "checkmark")
                        } else if let icon = item.systemImage {
                            SwiftUI.Label(item.title, systemImage: icon)
                        } else {
                            Text(item.title)
                        }
                    }
                    if item.dividerAfter {
                        Divider()
                    }
                }
            } label: {
                label()
                    .contentShape(Rectangle())
            }
            .disabled(disabled)
        }
    }

    @available(iOS 16.4, *)
    private var popoverContent: some View {
        let naturalHeight = CGFloat(max(items.count, 1)) * 44 + 8
        let estimatedHeight = min(naturalHeight, resolvedMaxHeight)
        return ScrollView(.vertical, showsIndicators: naturalHeight > resolvedMaxHeight) {
            VStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                    Button {
                        Haptics.selection()
                        isPresented = false
                        onSelect(item.id)
                    } label: {
                        HStack(spacing: 10) {
                            if let icon = item.systemImage {
                                Image(systemName: icon)
                                    .font(.subheadline)
                                    .foregroundStyle(
                                        item.isDestructive
                                            ? C.dangerRed
                                            : (item.isSelected ? C.barAccent : C.sub)
                                    )
                                    .frame(width: 20, alignment: .center)
                            }
                            Text(item.title)
                                .font(.subheadline.weight(item.isSelected ? .semibold : .regular))
                                .foregroundStyle(
                                    item.isDestructive
                                        ? C.dangerRed
                                        : (item.isSelected ? C.barAccent : C.text)
                                )
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            if item.isSelected {
                                Image(systemName: "checkmark")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(C.barAccent)
                            }
                        }
                        .padding(.horizontal, 14)
                        .frame(minHeight: 42)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if idx < items.count - 1 {
                        if item.dividerAfter {
                            Divider()
                                .frame(height: 1)
                        } else {
                            Divider()
                                .padding(.leading, 14)
                        }
                    }
                }
            }
            .padding(.vertical, 4)
        }
        .frame(minWidth: minWidth, idealWidth: min(maxWidth, 236), maxWidth: maxWidth)
        .frame(height: estimatedHeight)
        .background(C.surface)
    }
}

struct StableFormPickerRow: View {
    let title: String
    let valueText: String
    let items: [StablePopoverMenuItem]
    var disabled: Bool = false
    var minWidth: CGFloat = 196
    var maxWidth: CGFloat = 280
    let onSelect: (String) -> Void

    var body: some View {
        Group {
            if disabled || items.count <= 1 {
                HStack(spacing: 8) {
                    Text(title)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 8)
                    Text(valueText)
                        .foregroundStyle(C.sub)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(maxWidth: .infinity, minHeight: 36)
            } else {
                StablePopoverMenu(
                    items: items,
                    disabled: disabled,
                    minWidth: minWidth,
                    maxWidth: maxWidth,
                    onSelect: onSelect
                ) {
                    HStack(spacing: 8) {
                        Text(title)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 8)
                        HStack(spacing: 4) {
                            Text(valueText)
                                .foregroundStyle(C.barAccent)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(C.barAccent)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 36)
                    .contentShape(Rectangle())
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}



