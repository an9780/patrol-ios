import SwiftUI
import UIKit

// MARK: - 故障上报

@MainActor
final class FaultReportSectionCache {
    static let shared = FaultReportSectionCache()
    private struct Entry {
        let sections: [FormOption]
        let savedAt: Date
    }
    private var sectionsByKey: [String: Entry] = [:]

    private func cacheKey(for unit: String) -> String {
        "\(Net.server)|\(Net.shared.userid)|\(unit)"
    }

    func sectionsEntry(for unit: String) -> (items: [FormOption], isFresh: Bool)? {
        guard !unit.isEmpty else { return nil }
        if let local = sectionsByKey[cacheKey(for: unit)], !local.sections.isEmpty {
            let fresh = Date().timeIntervalSince(local.savedAt) <= 300
            return (local.sections, fresh)
        }
        if let shared = ProcessSectionStore.shared.peekCached(unitId: unit) {
            let mapped = shared.value.compactMap { item -> FormOption? in
                guard !item.id.isEmpty, !item.name.isEmpty, FormOption.showsProcessItem(item.name) else { return nil }
                return item.optionByID
            }
            if !mapped.isEmpty { return (mapped, shared.isFresh) }
        }
        return nil
    }

    func sections(for unit: String) -> [FormOption]? {
        sectionsEntry(for: unit)?.items
    }

    func store(_ sections: [FormOption], for unit: String) {
        guard !unit.isEmpty, !sections.isEmpty else { return }
        sectionsByKey[cacheKey(for: unit)] = Entry(sections: sections, savedAt: Date())
    }

    func clear() {
        sectionsByKey.removeAll()
    }
}

struct FaultReportScreen: View {
    let patrolRecordID: String
    let unitOverride: String
    let unitNameOverride: String
    let initialSectionName: String
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var pendingInitialPhotos: [UIImage]
    @State private var sections: [FormOption] = []
    @State private var sectionId: String
    @State private var equipmentId: String
    @State private var equipmentName: String
    @State private var equipmentCode: String
    @State private var reportId = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16))
    @State private var saved = false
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

    @State private var reviewPresentation: PhotoReviewPresentation?
    @State private var pendingBatchReview: [UploadPhotoDraft]?
    @State private var showCamera = false
    @State private var showLibrary = false
    @State private var photoPickerDismissed = true
    @State private var importingPhotoCount = 0
    @State private var didImportInitialPhotos = false
    @State private var uploadedPhotoIDs: Set<UUID> = []
    @State private var uploadProgressText: String?
    private enum ReportAlert: Identifiable {
        case pendingPhotos
        case discardDraft
        var id: Self { self }
    }

    @State private var sectionLoadToken = UUID()
    @State private var sectionsError: String?
    @State private var loadingSections = false
    @State private var loadedSectionsUnit = ""
    @State private var description: String
    @State private var photos: [UploadPhotoDraft] = []
    @State private var busy = false
    @State private var message: String?
    private enum PickerRoute: Identifiable {
        case section
        case equipment
        var id: String {
            switch self {
            case .section: return "section"
            case .equipment: return "equipment"
            }
        }
    }

    @State private var activePickerRoute: PickerRoute?
    @State private var activeAlert: ReportAlert?
    @State private var hasBumpedListRevision = false

    init(
        patrolRecordID: String = "",
        initialDescription: String = "",
        initialPhotos: [UIImage] = [],
        unitOverride: String = "",
        unitNameOverride: String = "",
        initialSectionId: String = "",
        initialSectionName: String = "",
        initialEquipmentId: String = "",
        initialEquipmentName: String = "",
        initialEquipmentCode: String = ""
    ) {
        self.patrolRecordID = patrolRecordID
        self.unitOverride = unitOverride
        self.unitNameOverride = unitNameOverride
        self.initialSectionName = initialSectionName
        _pendingInitialPhotos = State(initialValue: initialPhotos)
        _sectionId = State(initialValue: initialSectionId)
        _equipmentId = State(initialValue: initialEquipmentId)
        _equipmentName = State(initialValue: initialEquipmentName)
        _equipmentCode = State(initialValue: initialEquipmentCode)
        _description = State(initialValue: initialDescription)
    }

    private var hasPendingUploadsAfterSave: Bool {
        saved && photos.contains { !uploadedPhotoIDs.contains($0.id) }
    }

    private var targetUnit: String {
        unitOverride.isEmpty ? app.unit : unitOverride
    }

    private var targetUnitName: String {
        unitNameOverride.isEmpty ? app.unitName : unitNameOverride
    }

    private var hasDraftInput: Bool {
        !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !photos.isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "异常上报", back: {
                guard !busy else { return }
                if hasPendingUploadsAfterSave {
                    activeAlert = .pendingPhotos
                } else if !saved && hasDraftInput {
                    activeAlert = .discardDraft
                } else {
                    bumpFaultListIfSaved()
                    dismiss()
                }
            })

            reportForm
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .dismissKeyboardOnDrag()
        .interactiveDismissDisabled(busy || hasPendingUploadsAfterSave)
        .navigationPopGuard(disableEdgePop: busy || hasDraftInput || hasPendingUploadsAfterSave)
        .alert(item: $activeAlert) { alert in
            switch alert {
            case .pendingPhotos:
                return Alert(
                    title: Text("尚有附件未上传"),
                    message: Text("异常工单已保存，但仍有未上传成功的附件。离开后将无法在本页续传这些照片。"),
                    primaryButton: .destructive(Text("直接离开")) {
                        bumpFaultListIfSaved()
                        dismiss()
                    },
                    secondaryButton: .cancel(Text("留在此页继续上传"))
                )
            case .discardDraft:
                return Alert(
                    title: Text("放弃当前编辑？"),
                    message: Text("已填写的异常描述或照片尚未提交，返回后将不会保留。"),
                    primaryButton: .destructive(Text("放弃并返回")) {
                        dismiss()
                    },
                    secondaryButton: .cancel(Text("继续编辑"))
                )
            }
        }
        .onDisappear {
            bumpFaultListIfSaved()
        }
        .push(item: $activePickerRoute) { route in
            switch route {
            case .section:
                OptionPicker(title: "选择工艺段", options: sections, selectedID: sectionId) { o in
                    guard sectionId != o.id else { return }
                    sectionId = o.id
                    clearEquipment()
                }
            case .equipment:
                EquipmentSearchScreen(
                    unitOverride: targetUnit,
                    sectionId: sectionId,
                    sectionName: sections.first { $0.id == sectionId }?.name ?? "",
                    onSelect: { row in
                        equipmentId = Net.str(row, "id")
                        equipmentName = Net.str(row, "equipmentname")
                        equipmentCode = Net.str(row, "equipmentcardid")
                        if sectionId.isEmpty {
                            let eqSecId = Net.str(Net.dict(row["processSection"]), "id")
                            let eqSecName = Net.str(Net.dict(row["processSection"]), "name")
                            if !eqSecId.isEmpty, sections.contains(where: { $0.id == eqSecId }) {
                                sectionId = eqSecId
                            } else if !eqSecName.isEmpty, let matched = sections.first(where: { $0.name == eqSecName }) {
                                sectionId = matched.id
                            }
                        }
                    }
                )
                .environmentObject(app)
            }
        }
        .background {
            Color.clear
                .fullScreenCover(isPresented: $showCamera, onDismiss: {
                    photoPickerDismissed = true
                    DispatchQueue.main.async { presentPendingReviewIfReady() }
                }) {
                    SingleCameraDraftPicker(
                        quality: 0.72,
                        onStartImport: { importingPhotoCount = 1 },
                        onComplete: { draft in
                            importingPhotoCount = 0
                            if let draft { handleImportedBatch([draft]) }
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
                        selectionLimit: max(1, 18 - photos.count),
                        quality: 0.72,
                        onStartImport: { count in importingPhotoCount = count },
                        onComplete: { imported in
                            importingPhotoCount = 0
                            handleImportedBatch(imported)
                        }
                    )
                }
        }
        .background {
            Color.clear
                .fullScreenCover(item: $reviewPresentation, onDismiss: {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { presentPendingReviewIfReady() }
                }) { presentation in
                    let sectionName = sections.first(where: { $0.id == sectionId })?.name ?? initialSectionName
                    let faultCtx = ["故障报障", sectionName, equipmentName, description]
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                        .joined(separator: " ")
                    WeChatPhotoReviewSheet(
                        mode: presentation.mode,
                        drafts: presentation.drafts,
                        initialIndex: presentation.initialIndex,
                        lockedIDs: uploadedPhotoIDs,
                        confirmTitle: presentation.mode == .confirmBatch ? "使用" : "完成",
                        orderContext: faultCtx,
                        onUpdate: { updated in
                            if presentation.mode == .browseExisting {
                                photos = updated
                            }
                        },
                        onConfirm: { finalDrafts in
                            if presentation.mode == .confirmBatch {
                                let deduped = UploadPhotoDraft.deduplicate(incoming: finalDrafts, existing: photos)
                                if deduped.skipped > 0 {
                                    app.show("已自动跳过 \(deduped.skipped) 张重复照片")
                                }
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
        .onAppear {
            if sections.isEmpty, let cached = FaultReportSectionCache.shared.sectionsEntry(for: targetUnit), !cached.items.isEmpty {
                sections = cached.items
                loadingSections = false
                reconcileSelectedSection()
                if cached.isFresh {
                    loadedSectionsUnit = targetUnit
                }
            }
        }
        .task {
            guard !didImportInitialPhotos, !pendingInitialPhotos.isEmpty else { return }
            didImportInitialPhotos = true
            let rawList = Array(pendingInitialPhotos.prefix(18))
            pendingInitialPhotos = []
            importingPhotoCount = rawList.count
            defer { importingPhotoCount = 0 }
            let normalized: [UploadPhotoDraft] = await Task.detached(priority: .userInitiated) {
                await withTaskGroup(of: (Int, UploadPhotoDraft).self) { group in
                    for (idx, img) in rawList.enumerated() {
                        group.addTask {
                            let draft = autoreleasepool {
                                UploadPhotoDraft(image: img.normalizedUpForEditing(maxSide: 1600))
                            }
                            return (idx, draft)
                        }
                    }
                    var ordered: [(Int, UploadPhotoDraft)] = []
                    ordered.reserveCapacity(rawList.count)
                    for await pair in group {
                        ordered.append(pair)
                    }
                    return ordered.sorted { $0.0 < $1.0 }.map(\.1)
                }
            }.value
            guard !Task.isCancelled else { return }
            if photos.isEmpty {
                photos = normalized
            } else {
                let deduped = UploadPhotoDraft.deduplicate(incoming: normalized, existing: photos)
                let remaining = max(0, 18 - photos.count)
                photos.insert(contentsOf: deduped.accepted.prefix(remaining), at: 0)
            }
        }
        .task(id: targetUnit) {
            if loadedSectionsUnit == targetUnit && !sections.isEmpty { return }
            if let cached = FaultReportSectionCache.shared.sectionsEntry(for: targetUnit), !cached.items.isEmpty {
                sections = cached.items
                loadedSectionsUnit = targetUnit
                loadingSections = false
                reconcileSelectedSection()
                if cached.isFresh { return }
                await loadSections(quiet: true)
                return
            }
            if let disk = await ProcessSectionStore.shared.loadCached(unitId: targetUnit) {
                let mapped = disk.value.compactMap { item -> FormOption? in
                    guard !item.id.isEmpty, !item.name.isEmpty, FormOption.showsProcessItem(item.name) else { return nil }
                    return item.optionByID
                }
                if !mapped.isEmpty {
                    sections = mapped
                    loadedSectionsUnit = targetUnit
                    loadingSections = false
                    FaultReportSectionCache.shared.store(mapped, for: targetUnit)
                    reconcileSelectedSection()
                    if disk.isFresh { return }
                    await loadSections(quiet: true)
                    return
                }
            }
            loadedSectionsUnit = targetUnit
            await loadSections(skipDiskLookup: true)
        }
    }

    private var reportForm: some View {
        Form {
            Section("上报信息") {
                workOrderValue("所属厂区", targetUnitName)
                workOrderValue("上报人", app.currentUserName)
                Button { activePickerRoute = .section } label: {
                    let chosenName = sections.first { $0.id == sectionId }?.name
                    HStack(spacing: 6) {
                        Text("工艺段")
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 8)
                        if loadingSections && sections.isEmpty {
                            ProgressView()
                                .scaleEffect(0.75)
                                .accessibilityLabel("正在读取工艺段")
                        } else {
                            let fallbackName = !sectionId.isEmpty && !initialSectionName.isEmpty ? initialSectionName : nil
                            Text(chosenName ?? fallbackName ?? "请选择")
                                .foregroundColor((chosenName != nil || fallbackName != nil) ? C.text : C.sub)
                                .lineLimit(1)
                                .multilineTextAlignment(.trailing)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                    }
                }
                .disabled(loadingSections || sections.isEmpty)
                if let sectionsError {
                    Text(sectionsError).font(.footnote).foregroundColor(C.dangerRed)
                    Button("重新读取") { Task { await loadSections() } }
                }
            }
            .disabled(busy || saved)
            .listRowBackground(C.surface)
            Section("异常描述") {
                ZStack(alignment: .topLeading) {
                    TextEditor(text: $description)
                        .frame(minHeight: 100)
                        .hideScrollBackground()
                        .accessibilityLabel("异常描述")
                    if description.isEmpty {
                        Text("填写异常描述").foregroundStyle(.secondary)
                            .padding(.top, 8).padding(.leading, 5).allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
            }
            .disabled(busy || saved)
            .listRowBackground(C.surface)
            Section("故障设备") {
                Button { activePickerRoute = .equipment } label: {
                    Label(equipmentId.isEmpty ? "选择故障设备" : "更换故障设备",
                          systemImage: "wrench.and.screwdriver")
                }
                if !equipmentId.isEmpty {
                    workOrderValue("设备名称", equipmentName)
                    workOrderValue("设备编号", equipmentCode)
                }
            }
            .disabled(busy || saved)
            .listRowBackground(C.surface)
            Section(photos.isEmpty ? "附件" : "附件（已选 \(photos.count) 张，点图可编辑）") {
                if importingPhotoCount > 0 {
                    HStack(spacing: 8) {
                        ProgressView().scaleEffect(0.85)
                        Text("正在导入 \(importingPhotoCount) 张照片…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                if !photos.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(Array(photos.enumerated()), id: \.element.id) { index, draft in
                                let isUploaded = uploadedPhotoIDs.contains(draft.id)
                                ZStack(alignment: .topTrailing) {
                                    Button {
                                        reviewPresentation = PhotoReviewPresentation(
                                            mode: .browseExisting,
                                            drafts: photos,
                                            initialIndex: index
                                        )
                                    } label: {
                                        ZStack(alignment: .bottomTrailing) {
                                            Image(uiImage: draft.displayThumbnail).resizable().scaledToFill()
                                                .frame(width: 68, height: 68)
                                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                                .overlay(
                                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                        .strokeBorder(C.cardHairline, lineWidth: 0.6)
                                                )
                                            if isUploaded {
                                                Image(systemName: "checkmark.circle.fill")
                                                    .font(.system(size: 16))
                                                    .symbolRenderingMode(.palette)
                                                    .foregroundStyle(.white, C.okGreenSolid)
                                                    .shadow(color: .black.opacity(0.30), radius: 2, y: 1)
                                                    .padding(3)
                                            } else if draft.isEdited {
                                                Image(systemName: "pencil.circle.fill")
                                                    .font(.system(size: 16))
                                                    .symbolRenderingMode(.palette)
                                                    .foregroundStyle(.white, C.bar)
                                                    .shadow(color: .black.opacity(0.30), radius: 2, y: 1)
                                                    .padding(3)
                                            }
                                        }
                                    }
                                    .buttonStyle(.borderless)
                                    .accessibilityLabel("查看并编辑附件 \(index + 1)")
                                    .contextMenu {
                                        if !isUploaded {
                                            Button {
                                                reviewPresentation = PhotoReviewPresentation(
                                                    mode: .browseExisting,
                                                    drafts: photos,
                                                    initialIndex: index
                                                )
                                            } label: {
                                                Label("预览 / 编辑", systemImage: "slider.horizontal.3")
                                            }
                                            Button("删除附件", role: .destructive) {
                                                photos.removeAll { $0.id == draft.id }
                                            }
                                        }
                                    }
                                    if !isUploaded && !busy {
                                        Button {
                                            Haptics.selection()
                                            photos.removeAll { $0.id == draft.id }
                                        } label: {
                                            Image(systemName: "xmark")
                                                .font(.system(size: 10, weight: .bold))
                                                .foregroundColor(.white)
                                                .frame(width: 20, height: 20)
                                                .background(Color.black.opacity(0.76), in: Circle())
                                                .overlay(Circle().strokeBorder(Color.white.opacity(0.55), lineWidth: 0.8))
                                                .frame(width: 36, height: 36, alignment: .center)
                                                .contentShape(Circle())
                                        }
                                        .buttonStyle(.borderless)
                                        .offset(x: 10, y: -10)
                                        .accessibilityLabel("删除附件 \(index + 1)")
                                    }
                                }
                                .padding(.top, 10)
                                .padding(.bottom, 2)
                                .padding(.trailing, 10)
                            }
                        }
                    }
                    .frame(height: 82)
                }
                Menu {
                    Button {
                        photoPickerDismissed = false
                        showLibrary = true
                    } label: {
                        Label("从相册选择", systemImage: "photo.on.rectangle")
                    }
                    if UIImagePickerController.isSourceTypeAvailable(.camera) {
                        Button {
                            photoPickerDismissed = false
                            showCamera = true
                        } label: { Label("拍照", systemImage: "camera") }
                    }
                } label: {
                    Label(photos.count >= 18 ? "已达附件上限（18 张）" : "添加附件", systemImage: "plus.circle")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
                .disabled(busy || importingPhotoCount > 0 || photos.count >= 18)
            }
            .listRowBackground(C.surface)
        }
        .hideScrollBackground()
        .background(C.bg)
        .compactFormTopPadding(8)
        .softScrollEdges(.bottom)
        .disabled(busy)
        .adaptiveBottomSubmitBar {
            let trimmedDesc = description.trimmingCharacters(in: .whitespacesAndNewlines)
            let buttonTitle: String = {
                if let uploadProgressText { return uploadProgressText }
                if importingPhotoCount > 0 { return "正在导入照片…" }
                if saved { return hasPendingUploadsAfterSave ? "重试上传附件" : "完成并返回" }
                return "提交上报"
            }()
            WorkOrderSubmitBar(
                title: buttonTitle,
                busy: busy || importingPhotoCount > 0,
                busyTitle: uploadProgressText ?? (importingPhotoCount > 0 ? "正在导入照片…" : "提交中…"),
                disabled: busy || importingPhotoCount > 0 || (!saved && (trimmedDesc.isEmpty || sectionId.isEmpty)),
                notice: message,
                noticeIsError: true
            ) {
                UIApplication.shared.endEditing()
                if saved && !hasPendingUploadsAfterSave {
                    bumpFaultListIfSaved()
                    dismiss()
                } else {
                    Task { await submit() }
                }
            }
        }
    }

    private func handleImportedBatch(_ imported: [UploadPhotoDraft]) {
        guard !imported.isEmpty else { return }
        let deduped = UploadPhotoDraft.deduplicate(incoming: imported, existing: photos)
        if deduped.skipped > 0 {
            app.show("已自动跳过 \(deduped.skipped) 张重复照片")
        }
        guard !deduped.accepted.isEmpty else { return }
        pendingBatchReview = deduped.accepted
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

    private func loadSections(quiet: Bool = false, skipDiskLookup: Bool = false) async {
        let token = UUID()
        let requestedUnit = targetUnit
        sectionLoadToken = token
        if !quiet {
            loadingSections = true
            sectionsError = nil
        }
        defer {
            if sectionLoadToken == token {
                loadingSections = false
            }
        }
        do {
            let items = try await ProcessSectionStore.shared.fetch(
                unitId: requestedUnit,
                forceRefresh: skipDiskLookup || (!quiet && !sections.isEmpty)
            )
            try Task.checkCancellation()
            guard sectionLoadToken == token, targetUnit == requestedUnit else { return }
            let mapped = items.compactMap { item -> FormOption? in
                guard !item.id.isEmpty, !item.name.isEmpty, FormOption.showsProcessItem(item.name) else { return nil }
                return item.optionByID
            }
            sections = mapped
            if !sections.isEmpty {
                FaultReportSectionCache.shared.store(sections, for: requestedUnit)
            }
            reconcileSelectedSection()
            if sections.isEmpty && !quiet { sectionsError = "当前厂区暂无可选工艺段" }
        } catch {
            if sectionLoadToken == token && !Task.isCancelled && !(error is CancellationError) && (!quiet || sections.isEmpty) {
                sectionsError = error.localizedDescription
            }
        }
    }

    private func reconcileSelectedSection() {
        guard !sections.isEmpty else { return }
        if !sections.contains(where: { $0.id == sectionId }) {
            if !initialSectionName.isEmpty,
               let byName = sections.first(where: { $0.name == initialSectionName }) {
                sectionId = byName.id
            } else {
                sectionId = ""
                if equipmentId.isEmpty { clearEquipment() }
            }
        }
    }

    private func clearEquipment() {
        equipmentId = ""
        equipmentName = ""
        equipmentCode = ""
    }

    private func bumpFaultListIfSaved() {
        guard saved, !hasBumpedListRevision else { return }
        hasBumpedListRevision = true
        FaultStore.invalidateDiskCache(tabs: [.abnormity], unit: targetUnit)
        app.faultListRevision += 1
    }

    private func submit() async {
        guard !busy, importingPhotoCount == 0 else { return }
        busy = true
        message = nil
        uploadProgressText = nil
        defer {
            busy = false
            uploadProgressText = nil
        }
        do {
            if !saved {
                let raw = try await Net.shared.post(
                    "SIPAIIS_DataCenter/maintenance/abnormity/dosave.do",
                    ["id": reportId, "status": "2", "unitId": targetUnit, "bizId": targetUnit,
                     "sumitMan": Net.shared.userid,
                     "abnormityDescription": description.trimmingCharacters(in: .whitespacesAndNewlines),
                     "equipmentIds": equipmentId, "patrolRecordId": patrolRecordID,
                     "patrolPointId": "", "processSectionId": sectionId, "remark": ""])
                let response = Net.dict(raw)
                guard Net.str(response, "res") == "1" || Net.isOK(raw) else {
                    throw APIError.message(Net.message(raw))
                }
                let returnedId = Net.str(response, "id")
                if !returnedId.isEmpty { reportId = returnedId }
                saved = true
            }
            let pending = photos.filter { !uploadedPhotoIDs.contains($0.id) }
            let total = photos.count
            if !pending.isEmpty {
                let targetReportID = reportId
                var firstUploadError: Error?
                var nextIdx = 0
                let concurrency = min(3, pending.count)
                uploadProgressText = "正在上传照片 \(uploadedPhotoIDs.count + 1)/\(total)…"
                await withTaskGroup(of: (UUID, Error?).self) { group in
                    func enqueueNext() {
                        guard firstUploadError == nil, nextIdx < pending.count else { return }
                        let draft = pending[nextIdx]
                        let stepNo = nextIdx + 1
                        nextIdx += 1
                        group.addTask {
                            do {
                                try Task.checkCancellation()
                                let jpeg: Data
                                if let cached = draft.jpegData {
                                    jpeg = cached
                                } else {
                                    let encoded = try await UIImage.uploadJPEGs([draft.image], quality: 0.72)
                                    guard let first = encoded.first else {
                                        throw APIError.message("第 \(stepNo) 张照片无法读取")
                                    }
                                    jpeg = first
                                }
                                let file = Net.UploadFile(
                                    field: "filelist",
                                    filename: "\(targetReportID)_\(draft.id.uuidString.prefix(8)).jpg",
                                    mime: "image/jpeg",
                                    data: jpeg
                                )
                                let response = try await Net.shared.upload(
                                    "SIPAIIS_DataCenter/base/updateFile.do",
                                    fields: ["masterId": targetReportID, "nameSpace": "maintenanceproblemfile"],
                                    files: [file], acceptsPlainSuccess: true)
                                let result = Net.dict(response)
                                guard Net.isOK(response) || Net.str(result, "suc") == "1" || (response as? String) == "suc" else {
                                    throw APIError.message(Net.message(response))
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
                            if firstUploadError == nil { firstUploadError = err }
                            if err is APIError, case APIError.authenticationRequired = err {
                                group.cancelAll()
                            } else if Net.isUnconfirmedNetworkError(err) {
                                group.cancelAll()
                            }
                        } else {
                            uploadedPhotoIDs.insert(draftID)
                            uploadProgressText = "正在上传照片 \(min(total, uploadedPhotoIDs.count + 1))/\(total)…"
                            enqueueNext()
                        }
                    }
                }
                if let firstUploadError {
                    throw firstUploadError
                }
            }
            uploadProgressText = nil
            // 照片全部上传完成后再触发工单列表刷新，避免上传期间后台重刷列表抢占上行/下行带宽
            bumpFaultListIfSaved()
            Haptics.success()
            app.show("异常已上报", style: .success)
            dismiss()
        } catch {
            Haptics.error()
            if !saved && Net.isUnconfirmedNetworkError(error) {
                message = "上报结果未确认，请返回异常列表刷新查看，避免重复上报"
            } else {
                message = saved ? "工单已保存，附件上传失败。\(error.localizedDescription)" : error.localizedDescription
            }
        }
    }
}

private struct OptionPicker: View {
    let title: String
    let options: [FormOption]
    let selectedID: String
    let onPick: (FormOption) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: title, back: { dismiss() })
            if options.isEmpty {
                EmptyHint(text: "暂无可选工艺段")
            } else {
                List {
                    ForEach(options) { option in
                        Button {
                            Haptics.selection()
                            onPick(option)
                            dismiss()
                        } label: {
                            HStack {
                                Text(option.name).foregroundColor(C.text)
                                Spacer()
                                if option.id == selectedID {
                                    Image(systemName: "checkmark").foregroundColor(C.barAccent)
                                }
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(C.surface)
                        .accessibilityAddTraits(option.id == selectedID ? .isSelected : [])
                    }
                }
                .listStyle(.plain)
                .hideScrollBackground()
                .background(C.bg)
                .softScrollEdges(.vertical)
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
    }
}
