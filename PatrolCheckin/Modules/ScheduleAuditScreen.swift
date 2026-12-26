import SwiftUI
import UIKit

struct ScheduleAuditScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject private var userDirectory = UserDirectoryCache.shared
    let taskId: String
    let businessId: String
    var previewContents = ""
    var previewOrder: [String: Any] = [:]
    var onSubmitted: () -> Void = {}
    var onDeleted: (() -> Void)? = nil
    var previewOnly = false

    @State private var order: [String: Any] = [:]
    @State private var task: [String: Any] = [:]
    @State private var workTasks: [[String: Any]] = []
    @State private var flow: [WorkOrderFlowEntry] = []
    @State private var users: [FormOption] = []
    @State private var typeNames: [String: String] = [:]
    @State private var organization: [OrganizationNode] = []

    private struct OrganizationNode: Identifiable {
        let id: String
        let name: String
        let user: FormOption?
        let children: [OrganizationNode]?

        static func decode(_ rows: [[String: Any]], parent: String = "", depth: Int = 0) -> [Self] {
            guard depth < 32 else { return [] }
            return rows.enumerated().compactMap { index, row in
                let path = "\(parent)/\(index)"
                let id = Net.str(row, "id")
                let label = Net.str(row, "label")
                let name = label.isEmpty ? Net.str(row, "text") : label
                let children = decode(Net.array(row, key: "children"), parent: path, depth: depth + 1)
                let user = Net.str(row, "type") == "U" && !id.isEmpty && !name.isEmpty
                    ? FormOption(id: id, name: name) : nil
                guard user != nil || !children.isEmpty else { return nil }
                return Self(id: path, name: name, user: user, children: children.isEmpty ? nil : children)
            }
        }
    }
    @State private var userQuery = ""
    @State private var loadingUsers = false
    @State private var usersError: String?
    @State private var selectedRecipients: Set<String>?
    @State private var copies: Set<String> = []
    @State private var pass = true
    @State private var opinion = ""
    @State private var route = ""
    @State private var photos: [UploadPhotoDraft] = []
    @State private var uploadedPhotoIDs: Set<UUID> = []
    @State private var importingPhotoCount = 0
    @State private var uploadProgressText: String?
    @State private var loading = true
    @State private var busy = false
    @State private var loadError: String?
    @State private var submitError: String?
    @State private var deleting = false
    @State private var activeAlert: AuditAlert?

    private enum AuditAlert: Identifiable {
        case confirmDelete
        case discardDraft
        case deleteError(String)
        var id: String {
            switch self {
            case .confirmDelete: return "confirm-delete"
            case .discardDraft: return "discard-draft"
            case .deleteError(let msg): return "delete-err-\(msg)"
            }
        }
    }

    private struct PhotoReviewPresentation: Identifiable {
        let id = UUID()
        let mode: WeChatPhotoReviewSheet.Mode
        let drafts: [UploadPhotoDraft]
        let initialIndex: Int
    }

    @State private var showCamera = false
    @State private var showLibrary = false
    @State private var photoPickerDismissed = true
    @State private var pendingBatchReview: [UploadPhotoDraft]?
    @State private var reviewPresentation: PhotoReviewPresentation?
    @State private var selecting: UserSelection?

    private enum UserSelection: String, Identifiable {
        case recipients = "接收人"
        case copies = "抄送人"
        var id: Self { self }
    }

    private var allPhotosUploaded: Bool {
        !photos.isEmpty && photos.allSatisfy { uploadedPhotoIDs.contains($0.id) }
    }

    private var hasUploadedAnyPhoto: Bool {
        !uploadedPhotoIDs.isEmpty
    }

    private var routes: [FormOption] {
        workTasks.enumerated().compactMap { index, item in
            let flag = Net.str(item, "passFlag").lowercased()
            if ["true", "1", "false", "0"].contains(flag), (flag == "true" || flag == "1") != pass {
                return nil
            }
            let title = Net.str(item, "text")
            let name = title.isEmpty ? Net.str(item, "name") : title
            guard !name.isEmpty else { return nil }
            return FormOption(id: String(index), name: name)
        }
    }

    private var needsRecipient: Bool {
        guard let selection = routes.first(where: { $0.id == route }) else { return false }
        return !selection.name.hasPrefix("结束")
    }

    private var ownRecipient: Set<String> {
        guard let account = app.currentUserOption else { return [] }
        return [account.id]
    }

    private var recipients: Set<String> { selectedRecipients ?? ownRecipient }

    private var recipientSelection: Binding<Set<String>> {
        Binding(get: { recipients }, set: { selectedRecipients = $0 })
    }

    private var hasDraftInput: Bool {
        !opinion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !photos.isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(
                title: "调度审核",
                trailing: headerTrailingView,
                back: {
                    guard !busy && !deleting else { return }
                    if !previewOnly && hasDraftInput {
                        activeAlert = .discardDraft
                    } else {
                        dismiss()
                    }
                }
            )
            Form {
                details
                if loading {
                    Section {
                        HStack {
                            Spacer()
                            ProgressView("正在加载审核信息")
                            Spacer()
                        }
                        .padding(.vertical, 8)
                    }
                    .listRowBackground(C.surface)
                } else if let error = loadError {
                    Section {
                        Text(error).foregroundStyle(C.dangerRed)
                        Button("重试") { Task { await load(forceRefresh: true) } }
                    }
                    .listRowBackground(C.surface)
                } else {
                    approval.disabled(busy || deleting)
                    attachments.disabled(busy || deleting)
                }
            }
            .hideScrollBackground()
            .background(C.bg)
            .compactFormTopPadding(8)
            .softScrollEdges(.bottom)
            .formRefreshable {
                if !previewOnly && !busy && !deleting { await load(forceRefresh: true) }
            }
            .adaptiveBottomSubmitBar {
                if !loading && loadError == nil {
                    submitBar
                }
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .dismissKeyboardOnDrag()
        .interactiveDismissDisabled(busy || deleting)
        .navigationPopGuard(disableEdgePop: busy || deleting || hasDraftInput)
        .task {
            if previewOnly {
                loading = false
            } else {
                Task { await userDirectory.ensureLoaded() }
                if task.isEmpty {
                    await load()
                }
            }
        }
        .task(id: app.unit) {
            let hasPreviewTypeName = !PlantReadingValue.clean(Net.str(previewOrder, "typeName")).isEmpty
            let hasOrderTypeName = !PlantReadingValue.clean(Net.str(order, "typeName")).isEmpty
            if !previewOnly && typeNames.isEmpty && !hasPreviewTypeName && !hasOrderTypeName {
                await loadTypeNames()
            }
        }
        .background {
            Color.clear
                .fullScreenCover(isPresented: $showCamera, onDismiss: {
                    photoPickerDismissed = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { presentPendingReviewIfReady() }
                }) {
                    SingleCameraDraftPicker(
                        quality: 0.75,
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
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { presentPendingReviewIfReady() }
                }) {
                    OrderedPhotoLibraryPicker(
                        selectionLimit: max(1, 18 - photos.count),
                        quality: 0.75,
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
                    var seenCtx = Set<String>()
                    let orderCtx = [
                        Net.str(order, "contents"),
                        Net.str(previewOrder, "contents"),
                        previewContents,
                        Net.str(order, "typeName"),
                        Net.str(previewOrder, "typeName"),
                        Net.str(task, "name")
                    ].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                     .filter { !$0.isEmpty && seenCtx.insert($0).inserted }
                     .joined(separator: " ")
                    WeChatPhotoReviewSheet(
                        mode: presentation.mode,
                        drafts: presentation.drafts,
                        initialIndex: presentation.initialIndex,
                        lockedIDs: uploadedPhotoIDs,
                        confirmTitle: presentation.mode == .confirmBatch ? "使用" : "完成",
                        orderContext: orderCtx,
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
        .push(item: $selecting) { selection in
            userPicker(selection, selected: selection == .recipients ? recipientSelection : $copies)
        }
        .alert(item: $activeAlert) { alert in
            switch alert {
            case .confirmDelete:
                let text = Net.str(order, "contents").isEmpty ? previewContents : Net.str(order, "contents")
                let snippet = text.isEmpty ? "该条调度单" : "「\(text.prefix(40))」"
                return Alert(
                    title: Text("确认删除调度单"),
                    message: Text("确定要删除\(snippet)吗？删除后网页端与手机端将同步删除，不可恢复。"),
                    primaryButton: .destructive(Text("确认删除")) {
                        Task { await deleteOrder() }
                    },
                    secondaryButton: .cancel(Text("取消"))
                )
            case .discardDraft:
                return Alert(
                    title: Text("放弃当前编辑？"),
                    message: Text("已填写的审核意见或照片尚未提交，返回后将不会保留。"),
                    primaryButton: .destructive(Text("放弃并返回")) {
                        dismiss()
                    },
                    secondaryButton: .cancel(Text("继续编辑"))
                )
            case .deleteError(let msg):
                return Alert(
                    title: Text("删除失败"),
                    message: Text(msg),
                    dismissButton: .cancel(Text("知道了"))
                )
            }
        }
    }

    private var orderCompanyUnitID: String {
        let loadedUnit = PlantReadingValue.clean(Net.str(Net.dict(order["targetCompany"]), "id"))
        if !loadedUnit.isEmpty { return loadedUnit }
        let previewUnit = PlantReadingValue.clean(Net.str(Net.dict(previewOrder["targetCompany"]), "id"))
        if !previewUnit.isEmpty { return previewUnit }
        return app.unit
    }

    private var headerTrailingView: AnyView? {
        let canDelete = !previewOnly && !businessId.isEmpty
        let needsLegacyRefresh: Bool = {
            if #available(iOS 16.0, *) { return false }
            return !previewOnly
        }()
        guard canDelete || needsLegacyRefresh else { return nil }
        return AnyView(
            HStack(spacing: 6) {
                if needsLegacyRefresh {
                    Button {
                        Haptics.selection()
                        Task { if !busy && !deleting { await load(forceRefresh: true) } }
                    } label: {
                        HeaderGlassPill(subtlePillOnLegacy: true) {
                            Image(systemName: "arrow.clockwise")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 6)
                        }
                        .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
                    .disabled(busy || deleting || loading)
                    .accessibilityLabel("刷新审核信息")
                }
                if canDelete {
                    Button {
                        Haptics.selection()
                        activeAlert = .confirmDelete
                    } label: {
                        HeaderGlassPill {
                            HStack(spacing: 4) {
                                if deleting {
                                    ProgressView().tint(.white).scaleEffect(0.75)
                                } else {
                                    Image(systemName: "trash")
                                        .font(.caption.weight(.semibold))
                                }
                                Text(deleting ? "删除中" : "删除")
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                        }
                        .frame(minHeight: 44)
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
                    .disabled(busy || deleting)
                    .accessibilityLabel("删除调度单")
                }
            }
        )
    }

    private func deleteOrder() async {
        guard !deleting, !busy, !businessId.isEmpty else { return }
        let startedAt = Date()
        deleting = true
        defer { deleting = false }
        do {
            try await DispatchStore.deleteOrder(id: businessId)
            let affectedUnits = Array(Set([app.unit, orderCompanyUnitID].filter { !$0.isEmpty }))
            Haptics.success()
            Self.auditDetailCache.removeValue(forKey: Self.detailCacheKey(taskId: taskId))
            DiskSWRCache.shared.remove(namespace: DiskSWRCache.currentNamespace(), key: "schedule_audit|\(taskId)")
            DispatchStore.invalidateAllCaches(businessId: businessId, unitIDs: affectedUnits)
            app.dispatchRevision += 1
            app.show("调度单已同步删除", style: .success)
            if let onDeleted {
                onDeleted()
            } else {
                onSubmitted()
            }
            dismiss()
        } catch {
            Haptics.error()
            let elapsed = Date().timeIntervalSince(startedAt)
            if elapsed < 0.28 {
                try? await Task.sleep(nanoseconds: UInt64((0.28 - elapsed) * 1_000_000_000))
            }
            activeAlert = .deleteError(error.localizedDescription)
        }
    }

    private func handleImportedBatch(_ imported: [UploadPhotoDraft]) {
        guard !imported.isEmpty else { return }
        let existingAll = photos + (pendingBatchReview ?? [])
        let deduped = UploadPhotoDraft.deduplicate(incoming: imported, existing: existingAll)
        if deduped.skipped > 0 {
            app.show("已自动跳过 \(deduped.skipped) 张重复照片")
        }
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
        reviewPresentation = PhotoReviewPresentation(
            mode: .confirmBatch,
            drafts: batch,
            initialIndex: 0
        )
    }

    private var submitBar: some View {
        WorkOrderSubmitBar(
            title: deleting ? "正在删除…" : (uploadProgressText ?? (importingPhotoCount > 0 ? "正在导入照片…" : "提交审核")),
            busy: busy || deleting || importingPhotoCount > 0,
            busyTitle: deleting ? "正在删除…" : (uploadProgressText ?? (importingPhotoCount > 0 ? "正在导入照片…" : "提交中…")),
            disabled: busy || deleting || importingPhotoCount > 0 || previewOnly,
            notice: submitError,
            noticeIsError: true
        ) {
            UIApplication.shared.endEditing()
            Task { await submit() }
        }
    }

    private var details: some View {
        let data = previewOrder.merging(order) { preview, loaded in
            if loaded is NSNull || (loaded as? String)?.isEmpty == true { return preview }
            return loaded
        }
        let company = Net.dict(data["targetCompany"])
        let companyName = Net.str(company, "name")
        let start = String(Net.str(data, "stdt").prefix(10))
        let end = String(Net.str(data, "eddt").prefix(10))
        let content = Net.str(data, "contents")
        let issuerInfo = WorkOrderIssuerInfo.resolve(
            dicts: [data, task],
            flowEntries: flow.map { ($0.node, $0.user, $0.time) },
            userDirectory: userDirectory.namesByID
        )
        let currentNode = PlantReadingValue.clean(Net.str(task, "name"))
        let taskCreatedAt = PlantReadingValue.clean(Net.str(task, "createTime"))
        let waitDuration = WorkOrderIssuerInfo.elapsedDurationText(from: taskCreatedAt.isEmpty ? issuerInfo.time : taskCreatedAt)
        return Section("调度详情") {
            if !currentNode.isEmpty { detailRow("当前节点", currentNode) }
            if !waitDuration.isEmpty { detailRow("待办时长", waitDuration) }
            detailRow("调度厂区", companyName.isEmpty ? Net.str(company, "sname") : companyName)
            detailRow("下发人", issuerInfo.person)
            detailRow("下发时间", issuerInfo.time)
            let typeName = Net.str(data, "typeName")
            detailRow("调度类型", typeName.isEmpty ? typeNames[Net.str(data, "type")] ?? "" : typeName)
            let rawLevel = Net.str(data, "adjustmentLevel")
            let levelLabel = ["1": "一级", "2": "二级", "3": "三级"][rawLevel] ?? (rawLevel.isEmpty ? "" : "\(rawLevel)级")
            detailRow("调度等级", levelLabel)
            detailRow("调度日期", start == end ? start : [start, end].filter { !$0.isEmpty }.joined(separator: " 至 "))
            VStack(alignment: .leading, spacing: 5) {
                Text("调度内容").font(.footnote).foregroundStyle(.secondary)
                Text(content.isEmpty ? previewContents : content)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(C.cardBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(C.cardHairline, lineWidth: 0.6))
            }
        }
        .listRowSeparatorTint(Color(uiColor: .separator))
        .listRowBackground(C.surface)
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 3) {
                    Text(label)
                    Text(value.isEmpty ? "—" : value)
                        .foregroundStyle(.secondary)
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(label)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 4)
                    Text(value.isEmpty ? "—" : value)
                        .multilineTextAlignment(.trailing)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var approval: some View {
        Section("审核") {
            MonitoringTabs(
                titles: ["通过", "驳回"],
                selection: Binding(get: { pass ? 0 : 1 }, set: { pass = ($0 == 0) }),
                horizontalPadding: 0,
                verticalPadding: 2,
                accessibilityTitle: "审核结果",
                backgroundColor: .clear
            )
            Picker("下一节点", selection: $route) {
                if routes.isEmpty { Text("无").tag("") }
                ForEach(routes) { Text($0.name).tag($0.id) }
            }
            .pickerStyle(.menu)
            if needsRecipient {
                let showSelectSelf = selectedRecipients != nil && recipients != ownRecipient && !ownRecipient.isEmpty
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 6) {
                        personRow("接收人", .recipients, recipients)
                        if showSelectSelf {
                            Button("选本人") { selectedRecipients = nil }
                                .buttonStyle(.borderless)
                                .foregroundStyle(C.barAccent)
                        }
                    }
                } else {
                    HStack(spacing: 8) {
                        personRow("接收人", .recipients, recipients)
                        if showSelectSelf {
                            Button("选本人") { selectedRecipients = nil }
                                .buttonStyle(.borderless)
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(C.barAccent)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                }
            } else if !route.isEmpty {
                detailRow("当前审核人", app.currentUserName)
            }
            personRow("抄送人", .copies, copies)
            VStack(alignment: .leading, spacing: 6) {
                Text(pass ? "处理备注（选填）" : "驳回意见（必填）")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                ZStack(alignment: .topLeading) {
                    TextEditor(text: $opinion)
                        .frame(minHeight: 72)
                        .hideScrollBackground()
                        .padding(4)
                        .background(C.cardBg,
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(C.controlBorder, lineWidth: 0.65))
                        .accessibilityLabel(pass ? "处理备注" : "驳回意见")
                    if opinion.isEmpty {
                        Text(pass ? "无照片时可在此输入处理说明…" : "请输入驳回原因…")
                            .font(.body)
                            .foregroundStyle(C.sub)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 12)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
            }
            .padding(.vertical, 4)
        }
        .listRowSeparatorTint(Color(uiColor: .separator))
        .listRowBackground(C.surface)
        .onChange(of: pass) { _ in
            route = routes.first?.id ?? ""
            submitError = nil
        }
        .onChange(of: route) { _ in
            if submitError != nil { submitError = nil }
        }
        .onChange(of: selectedRecipients) { _ in
            if submitError != nil { submitError = nil }
        }
        .onChange(of: opinion) { _ in
            if submitError != nil { submitError = nil }
        }
    }

    private var attachments: some View {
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
                                        Image(uiImage: draft.displayThumbnail)
                                            .resizable()
                                            .scaledToFill()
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
                                .accessibilityLabel("预览并编辑第 \(index + 1) 张附件")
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
                                    .accessibilityLabel("删除第 \(index + 1) 张附件")
                                }
                            }
                            .padding(.top, 10)
                            .padding(.bottom, 2)
                            .padding(.trailing, 10)
                        }
                    }
                }
            }
            if allPhotosUploaded {
                Label("已上传 \(photos.count) 张附件（可继续追加）", systemImage: "checkmark.circle.fill")
                    .font(.footnote)
                    .foregroundStyle(C.okGreen)
            } else if hasUploadedAnyPhoto {
                Text("已上传 \(uploadedPhotoIDs.count)/\(photos.count) 张，重试提交将自动续传剩余照片")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Menu {
                Button {
                    photoPickerDismissed = false
                    showLibrary = true
                } label: { Label("从相册选择", systemImage: "photo.on.rectangle") }
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    Button {
                        photoPickerDismissed = false
                        showCamera = true
                    } label: { Label("拍照", systemImage: "camera") }
                }
            } label: {
                Label(photos.count >= 18 ? "已达附件上限（18 张）" : (allPhotosUploaded ? "继续添加附件" : "添加附件"), systemImage: "plus.circle")
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
            .disabled(busy || deleting || importingPhotoCount > 0 || photos.count >= 18)
        }
        .listRowSeparatorTint(Color(uiColor: .separator))
        .listRowBackground(C.surface)
    }

    private func personRow(_ title: String, _ selection: UserSelection, _ ids: Set<String>) -> some View {
        let names = ids.sorted().map { id in
            id == app.currentUserOption?.id
                ? app.currentUserName
                : (users.first { $0.id == id }?.name ?? userDirectory.namesByID[id] ?? id)
        }
        return Button {
            UIApplication.shared.endEditing()
            userQuery = ""
            selecting = selection
        } label: {
            HStack(spacing: 8) {
                Text(title)
                    .foregroundStyle(C.text)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 8)
                Text(names.isEmpty ? "请选择" + selection.rawValue : names.joined(separator: "、"))
                    .foregroundStyle(names.isEmpty ? C.sub : C.barAccent)
                    .lineLimit(2)
                    .multilineTextAlignment(.trailing)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
    }

    private func userPicker(_ selection: UserSelection, selected: Binding<Set<String>>) -> some View {
        let query = userQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = query.isEmpty ? users : users.filter { $0.name.localizedCaseInsensitiveContains(query) }
        return VStack(spacing: 0) {
            BlueHeader(title: "选择" + selection.rawValue, back: { selecting = nil })
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundColor(C.sub).accessibilityHidden(true)
                TextField("搜索姓名", text: $userQuery)
                    .submitLabel(.search)
                    .accessibilityLabel("搜索姓名")
                if !userQuery.isEmpty {
                    Button { userQuery = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(C.sub)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清空搜索")
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, userQuery.isEmpty ? 12 : 0)
            .frame(minHeight: 44)
            .adaptiveSearchField()
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            List {
                if loadingUsers {
                    ProgressView("正在读取人员")
                        .listRowBackground(C.surface)
                } else if let error = usersError {
                    Text(error).foregroundColor(C.sub)
                        .listRowBackground(C.surface)
                    Button("重试") { Task { await loadUsers() } }
                        .listRowBackground(C.surface)
                } else if visible.isEmpty {
                    Text(query.isEmpty ? "暂无可选人员" : "未找到匹配姓名").foregroundColor(C.sub)
                        .listRowBackground(C.surface)
                }
                if query.isEmpty && !organization.isEmpty {
                    OutlineGroup(organization, children: \.children) { node in
                        if let user = node.user { userOption(user, selected: selected) }
                        else {
                            Label(node.name, systemImage: "building.2")
                                .listRowBackground(C.surface)
                        }
                    }
                } else {
                    ForEach(visible) { user in
                        userOption(user, selected: selected)
                    }
                }
            }
            .listStyle(.plain)
            .hideScrollBackground()
            .background(C.bg)
            .softScrollEdges(.vertical)
            .dismissKeyboardOnDrag()
            .adaptiveBottomSubmitBar {
                workOrderSubmit("完成（\(selected.wrappedValue.count)）", busy: false) {
                    UIApplication.shared.endEditing()
                    selecting = nil
                }
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .task { if users.isEmpty { await loadUsers() } }
    }

    private func userOption(_ user: FormOption, selected: Binding<Set<String>>) -> some View {
        let isSelected = selected.wrappedValue.contains(user.id)
        return Button {
            Haptics.selection()
            if isSelected { selected.wrappedValue.remove(user.id) }
            else { selected.wrappedValue.insert(user.id) }
        } label: {
            HStack {
                Text(user.name)
                    .foregroundStyle(.primary)
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(C.barAccent)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .listRowBackground(C.surface)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private struct CachedAuditEntry {
        let task: [String: Any]
        let order: [String: Any]
        let workTasks: [[String: Any]]
        let flow: [WorkOrderFlowEntry]
        let savedAt: Date
    }

    @MainActor private static var auditDetailCache: [String: CachedAuditEntry] = [:]

    @MainActor
    static func clearAuditDetailCache() {
        auditDetailCache.removeAll()
    }

    @MainActor
    private static func detailCacheKey(taskId: String) -> String {
        "\(Net.server)|\(Net.shared.userid)|\(taskId)"
    }

    private func loadViewRecordsQuietly() async -> Any? {
        guard !businessId.isEmpty else { return nil }
        return try? await Net.shared.getQuery(
            "SIPAIIS_DataCenter/work/processAdjustment/showView.do",
            ["id": businessId],
            background: true
        )
    }

    private func load(forceRefresh: Bool = false) async {
        let cacheKey = Self.detailCacheKey(taskId: taskId)
        let ns = DiskSWRCache.currentNamespace()
        let diskKey = "schedule_audit|\(taskId)"
        if !forceRefresh, let hit = Self.auditDetailCache[cacheKey], Date().timeIntervalSince(hit.savedAt) < 60 {
            task = hit.task
            order = hit.order
            workTasks = hit.workTasks
            flow = hit.flow
            if route.isEmpty { route = routes.first?.id ?? "" }
            loading = false
            loadError = nil
            return
        }
        if !forceRefresh && task.isEmpty {
            if let hit = await DiskSWRCache.shared.loadRawData(namespace: ns, key: diskKey, freshTTL: 45, maxStaleTTL: 12 * 3600) {
                let targetTaskId = taskId
                let targetBusinessId = businessId
                let rawData = hit.value
                let decoded: (task: [String: Any], order: [String: Any], workTasks: [[String: Any]])? = await Task.detached(priority: .userInitiated) {
                    guard let obj = try? JSONSerialization.jsonObject(with: rawData) else { return nil }
                    let root = Net.dict(obj)
                    let metadata = Net.dict(root["task"])
                    let entity = Net.dict(root["businessEntity"])
                    guard Net.str(metadata, "id") == targetTaskId, Net.str(entity, "id") == targetBusinessId,
                          !Net.str(metadata, "taskDefinitionKey").isEmpty else { return nil }
                    return (metadata, entity, Net.array(root, key: "workTasks"))
                }.value
                if let decoded, !Task.isCancelled {
                    task = decoded.task
                    order = decoded.order
                    workTasks = decoded.workTasks
                    if route.isEmpty { route = routes.first?.id ?? "" }
                    userDirectory.learn(from: [decoded.order, decoded.task])
                    Self.auditDetailCache[cacheKey] = CachedAuditEntry(
                        task: decoded.task, order: decoded.order, workTasks: decoded.workTasks, flow: flow, savedAt: hit.savedAt
                    )
                    loading = false
                    loadError = nil
                    hydrateIssuerInBackgroundIfNeeded(
                        entity: decoded.order,
                        metadata: decoded.task,
                        capturedWorkTasks: decoded.workTasks,
                        cacheKey: cacheKey
                    )
                    if hit.isFresh { return }
                }
            }
        }
        loading = task.isEmpty
        loadError = nil
        defer { loading = false }
        do {
            let raw = try await Net.shared.getQuery(
                "SIPAIIS_DataCenter/work/processAdjustment/showActCommDetail.do", ["taskId": taskId])
            try Task.checkCancellation()
            let envelope = Net.dict(raw)
            var result = Net.dict(envelope["result"])
            if result.isEmpty, let json = envelope["result"] as? String {
                result = Net.dict(try JSONSerialization.jsonObject(with: Data(json.utf8)))
            }
            if result.isEmpty { result = envelope }
            let metadata = Net.dict(result["task"])
            let entity = Net.dict(result["businessEntity"])
            guard Net.str(metadata, "id") == taskId, Net.str(entity, "id") == businessId,
                  !Net.str(metadata, "taskDefinitionKey").isEmpty,
                  !Net.str(metadata, "processInstanceId").isEmpty,
                  !Net.str(metadata, "processDefinitionId").isEmpty else {
                throw APIError.message("无法获取该调度单的可办理审核信息，请重试。")
            }
            task = metadata
            order = entity
            workTasks = Net.array(result, key: "workTasks")
            if route.isEmpty || !routes.contains(where: { $0.id == route }) {
                route = routes.first?.id ?? ""
            }
            userDirectory.learn(from: [entity, metadata])
            Self.auditDetailCache[cacheKey] = CachedAuditEntry(task: metadata, order: entity, workTasks: workTasks, flow: flow, savedAt: Date())
            if Self.auditDetailCache.count > 16,
               let oldest = Self.auditDetailCache.min(by: { $0.value.savedAt < $1.value.savedAt })?.key,
               oldest != cacheKey {
                Self.auditDetailCache.removeValue(forKey: oldest)
            }
            let payloadToSave: [String: Any] = ["task": metadata, "businessEntity": entity, "workTasks": workTasks]
            Task.detached(priority: .utility) {
                if JSONSerialization.isValidJSONObject(payloadToSave),
                   let data = try? JSONSerialization.data(withJSONObject: payloadToSave) {
                    DiskSWRCache.shared.saveRawData(data, namespace: ns, key: diskKey)
                }
            }
            loading = false

            // Only fetch showView.do asynchronously in background if issuer person/time is still unresolved
            hydrateIssuerInBackgroundIfNeeded(
                entity: entity,
                metadata: metadata,
                capturedWorkTasks: workTasks,
                cacheKey: cacheKey
            )
        } catch {
            if !Task.isCancelled && !(error is CancellationError) {
                if task.isEmpty {
                    loadError = error.localizedDescription
                } else {
                    submitError = error.localizedDescription
                }
            }
        }
    }

    private func loadUsers() async {
        guard !loadingUsers else { return }
        loadingUsers = true
        usersError = nil
        defer { loadingUsers = false }
        do {
            let tree = try await userDirectory.loadTreeIfNeeded()
            try Task.checkCancellation()
            users = tree.users
            let rawRows = tree.rows
            let decodedOrg = await Task.detached(priority: .userInitiated) {
                OrganizationNode.decode(rawRows)
            }.value
            try Task.checkCancellation()
            organization = decodedOrg
        } catch {
            if !Task.isCancelled && !(error is CancellationError) { usersError = error.localizedDescription }
        }
    }

    private func hydrateIssuerInBackgroundIfNeeded(
        entity: [String: Any],
        metadata: [String: Any],
        capturedWorkTasks: [[String: Any]],
        cacheKey: String
    ) {
        let mergedData = previewOrder.merging(entity) { p, l in
            if l is NSNull || (l as? String)?.isEmpty == true { return p }
            return l
        }
        let currentIssuer = WorkOrderIssuerInfo.resolve(dicts: [mergedData, metadata], userDirectory: userDirectory.namesByID)
        guard currentIssuer.person.isEmpty || currentIssuer.time.isEmpty else { return }
        Task {
            if let viewRaw = await loadViewRecordsQuietly(), !Task.isCancelled {
                let viewResult = Net.dict(Net.dict(viewRaw)["result"])
                let decodedFlow = WorkOrderFlowEntry.decode(viewResult)
                flow = decodedFlow
                Self.auditDetailCache[cacheKey] = CachedAuditEntry(
                    task: metadata, order: entity, workTasks: capturedWorkTasks, flow: decodedFlow, savedAt: Date()
                )
                let viewRecords = Net.array(viewResult, key: "businessUnitRecords")
                userDirectory.learn(from: [Net.dict(viewResult["businessEntity"])] + viewRecords)
            }
        }
    }

    private func loadTypeNames() async {
        let unitForDict = orderCompanyUnitID
        if let cachedTypes = ScheduleOptionsCache.shared.entry(for: unitForDict)?.types, !cachedTypes.isEmpty {
            for opt in cachedTypes where !opt.id.isEmpty && !opt.name.isEmpty {
                typeNames[opt.id] = opt.name
            }
            return
        }
        let ns = DiskSWRCache.currentNamespace()
        let dictKey = "dict|Business_ProcessAdjustment|\(unitForDict)"
        if let hit = await DiskSWRCache.shared.load([String: String].self, namespace: ns, key: dictKey, freshTTL: 12 * 3600) {
            typeNames = hit.value
            if hit.isFresh { return }
        }
        do {
            let raw = try await Net.shared.query("SIPAIIS_Base/base/dict/data.do",
                ["dictType": "Business_ProcessAdjustment", "unitId": unitForDict], background: true)
            var map: [String: String] = [:]
            for row in Net.array(raw, key: "result") {
                let value = Net.str(row, "value")
                let name = Net.str(row, "label")
                if !value.isEmpty && !name.isEmpty { map[value] = name }
            }
            if !map.isEmpty {
                typeNames = map
                DiskSWRCache.shared.save(map, namespace: ns, key: dictKey)
            }
        } catch {
            // The work order's own type name remains available.
        }
    }

    private func submit() async {
        guard !busy, !deleting, importingPhotoCount == 0, !previewOnly else { return }
        if !routes.isEmpty && route.isEmpty {
            submitError = "请选择下一节点。"
            return
        }
        if needsRecipient && recipients.isEmpty {
            submitError = "请选择接收人。"
            return
        }
        let reason = opinion.trimmingCharacters(in: .whitespacesAndNewlines)
        if !pass && reason.isEmpty {
            submitError = "请填写驳回意见。"
            return
        }
        busy = true
        submitError = nil
        uploadProgressText = nil
        defer {
            busy = false
            uploadProgressText = nil
        }
        do {
            // 4 路并发断点续传：搭配轻量化 1280px JPEG（<=220KB）大幅缩短 9 张 SV30 附件上传耗时
            let pending = photos.filter { !uploadedPhotoIDs.contains($0.id) }
            let totalCount = photos.count
            if !pending.isEmpty {
                let targetTaskID = taskId
                var firstUploadError: Error?
                var nextIdx = 0
                let concurrency = min(4, pending.count)
                uploadProgressText = "正在上传照片 \(uploadedPhotoIDs.count + 1)/\(totalCount)…"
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
                                    let encoded = try await UIImage.uploadJPEGs([draft.image], quality: 0.75)
                                    guard let first = encoded.first else {
                                        throw APIError.message("第 \(stepNo) 张照片无法读取")
                                    }
                                    jpeg = first
                                }
                                let file = Net.UploadFile(
                                    field: "filelist",
                                    filename: "\(draft.id.uuidString).jpg",
                                    mime: "image/jpeg",
                                    data: jpeg
                                )
                                let response = try await Net.shared.upload(
                                    "SIPAIIS_Base/base/updateFile.do",
                                    fields: ["masterId": targetTaskID, "tbName": "tb_common_file", "nameSpace": "taskmaterial"],
                                    files: [file], acceptsPlainSuccess: true)
                                guard Net.isOK(response) || Net.str(Net.dict(response), "suc") == "1"
                                        || (response as? String) == "suc" else {
                                    throw APIError.message("第 \(stepNo) 张附件上传失败。\(Net.message(response))")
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
                            uploadProgressText = "正在上传照片 \(min(totalCount, uploadedPhotoIDs.count + 1))/\(totalCount)…"
                            enqueueNext()
                        }
                    }
                }
                if let firstUploadError {
                    throw firstUploadError
                }
            }
            uploadProgressText = "正在提交审核…"
            var fields: [String: Any] = [
                "taskid": taskId, "taskdefinitionkey": Net.str(task, "taskDefinitionKey"),
                "taskCopyUserIds": copies.sorted().joined(separator: ","),
                "targetusers": needsRecipient ? recipients.sorted().joined(separator: ",") : "",
                "processid": Net.str(task, "processInstanceId"),
                "processDefId": Net.str(task, "processDefinitionId"),
                "passstatus": pass, "businessid": businessId,
                "fieldList": "[]", "fieldName": "", "fieldValue": ""
            ]
            if !reason.isEmpty { fields["auditopinion"] = reason }
            let response = try await Net.shared.postJSON(
                "SIPAIIS_DataCenter/work/processAdjustment/doAuditDetail.do",
                fields, acceptsPlainSuccess: true)
            guard Net.isOK(response) || Net.str(Net.dict(response), "suc") == "1"
                    || (response as? String) == "suc" else {
                throw APIError.message(Net.message(response))
            }
            Haptics.success()
            Self.auditDetailCache.removeValue(forKey: Self.detailCacheKey(taskId: taskId))
            DiskSWRCache.shared.remove(namespace: DiskSWRCache.currentNamespace(), key: "schedule_audit|\(taskId)")
            let affectedUnits = Array(Set([app.unit, orderCompanyUnitID].filter { !$0.isEmpty }))
            DispatchStore.invalidateAllCaches(businessId: businessId, unitIDs: affectedUnits)
            app.dispatchRevision += 1
            app.show("调度审核已提交")
            onSubmitted()
            dismiss()
        } catch {
            if Net.isUnconfirmedNetworkError(error) && (photos.isEmpty || allPhotosUploaded) {
                submitError = "审核结果未确认，请返回调度列表刷新查看，避免重复提交。"
            } else if allPhotosUploaded {
                submitError = "附件已全部上传，审核未提交，请重试。\(error.localizedDescription)"
            } else if hasUploadedAnyPhoto {
                submitError = "已上传 \(uploadedPhotoIDs.count)/\(photos.count) 张附件，重试将自动续传剩余照片（不会重复上传）。\(error.localizedDescription)"
            } else {
                submitError = error.localizedDescription
            }
        }
    }
}
