import SwiftUI
import UIKit
import PhotosUI

struct ScheduleAuditScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    let taskId: String
    let businessId: String
    var previewContents = ""
    var previewOrder: [String: Any] = [:]
    var onSubmitted: () -> Void = {}
    var previewOnly = false

    @State private var order: [String: Any] = [:]
    @State private var task: [String: Any] = [:]
    @State private var workTasks: [[String: Any]] = []
    @State private var users: [FormOption] = []
    @State private var typeNames: [String: String] = [:]
    @State private var organization: [OrganizationNode] = []

    private struct OrganizationNode: Identifiable {
        let id: String
        let name: String
        let user: FormOption?
        let children: [OrganizationNode]?

        static func decode(_ rows: [[String: Any]], parent: String = "") -> [Self] {
            rows.enumerated().compactMap { index, row in
                let path = "\(parent)/\(index)"
                let id = Net.str(row, "id")
                let label = Net.str(row, "label")
                let name = label.isEmpty ? Net.str(row, "text") : label
                let children = decode(Net.array(row, key: "children"), parent: path)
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
    @State private var photos: [UIImage] = []
    @State private var uploaded = false
    @State private var loading = true
    @State private var busy = false
    @State private var loadError: String?
    @State private var submitError: String?
    @State private var confirmDelete = false
    @State private var deleting = false
    private enum PhotoSource: Identifiable {
        case library, camera
        var id: Self { self }
    }

    @State private var photoSource: PhotoSource?
    @State private var selecting: UserSelection?
    @State private var preview: AttachmentPreview?

    private enum UserSelection: String, Identifiable {
        case recipients = "接收人"
        case copies = "抄送人"
        var id: Self { self }
    }

    private struct AttachmentPreview: Identifiable {
        let id = UUID()
        let image: UIImage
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

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(
                title: "调度审核",
                trailing: (!previewOnly && !businessId.isEmpty) ? AnyView(
                    Button {
                        Haptics.selection()
                        confirmDelete = true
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
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                        }
                        .frame(minHeight: 44)
                    }
                    .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
                    .disabled(busy || deleting)
                    .accessibilityLabel("删除调度单")
                ) : nil,
                back: { if !busy && !deleting { dismiss() } }
            )
            Form {
                details
                if loading {
                    ProgressView("正在加载审核信息")
                } else if let error = loadError {
                    Section {
                        Text(error).foregroundStyle(.secondary)
                        Button("重试") { Task { await load() } }
                    }
                } else {
                    approval.disabled(busy)
                    attachments.disabled(busy)
                    if let error = submitError {
                        Text(error).font(.footnote).foregroundColor(.red)
                    }
                }
            }
            .hideScrollBackground()
            .background(C.bg)
            .softScrollEdges(.bottom)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !loading && loadError == nil { submitBar }
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .dismissKeyboardOnDrag()
        .interactiveDismissDisabled(busy)
        .task {
            if previewOnly {
                loading = false
            } else if task.isEmpty {
                await load()
            }
        }
        .task(id: app.unit) {
            if !previewOnly && typeNames.isEmpty { await loadTypeNames() }
        }
        .sheet(item: $photoSource) { source in
            if source == .library { DispatchPhotoLibrary(images: $photos) }
            else { CameraPicker(images: $photos, useCamera: true) }
        }
        .fullScreenCover(item: $preview) { item in
            ZoomableImageViewer(image: item.image) { preview = nil }
        }
        .push(item: $selecting) { selection in
            userPicker(selection, selected: selection == .recipients ? recipientSelection : $copies)
        }
        .alert("确认删除调度单", isPresented: $confirmDelete) {
            Button("取消", role: .cancel) {}
            Button("确认删除", role: .destructive) {
                Task { await deleteOrder() }
            }
        } message: {
            let text = Net.str(order, "contents").isEmpty ? previewContents : Net.str(order, "contents")
            let snippet = text.isEmpty ? "该条调度单" : "「\(text.prefix(40))」"
            Text("确定要删除\(snippet)吗？删除后网页端与手机端将同步删除，不可恢复。")
        }
    }

    private func deleteOrder() async {
        guard !deleting, !busy, !businessId.isEmpty else { return }
        deleting = true
        submitError = nil
        defer { deleting = false }
        do {
            try await DispatchStore.deleteOrder(id: businessId)
            Haptics.success()
            app.show("调度单已同步删除")
            onSubmitted()
            dismiss()
        } catch {
            submitError = error.localizedDescription
        }
    }

    private var submitBar: some View {
        workOrderSubmit("提交审核", busy: busy) {
            Task { await submit() }
        }
        .disabled(busy || previewOnly)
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
        return Section("调度详情") {
            detailRow("调度厂区", companyName.isEmpty ? Net.str(company, "sname") : companyName)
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
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
            Spacer(minLength: 4)
            Text(value.isEmpty ? "—" : value)
                .multilineTextAlignment(.trailing)
                .foregroundStyle(.secondary)
        }
    }

    private var approval: some View {
        Section("审核") {
            Picker("审核结果", selection: $pass) {
                Text("通过").tag(true)
                Text("驳回").tag(false)
            }
            .pickerStyle(.segmented)
            Picker("下一节点", selection: $route) {
                if routes.isEmpty { Text("无").tag("") }
                ForEach(routes) { Text($0.name).tag($0.id) }
            }
            .pickerStyle(.menu)
            if needsRecipient {
                HStack {
                    personRow("接收人", .recipients, recipients)
                    Button("选本人") { selectedRecipients = nil }
                        .buttonStyle(.borderless)
                        .disabled(ownRecipient.isEmpty)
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
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(C.cardHairline, lineWidth: 0.6))
                    if opinion.isEmpty {
                        Text(pass ? "无照片时可在此打字说明处理情况…" : "请输入驳回原因…")
                            .font(.body)
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 12)
                            .allowsHitTesting(false)
                    }
                }
            }
            .padding(.vertical, 4)
        }
        .listRowSeparatorTint(Color(uiColor: .separator))
        .onChange(of: pass) { _ in route = routes.first?.id ?? "" }
    }

    private var attachments: some View {
        Section("附件") {
            if !photos.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(photos.indices, id: \.self) { index in
                            Button { preview = AttachmentPreview(image: photos[index]) } label: {
                                Image(uiImage: photos[index]).resizable().scaledToFill()
                                    .frame(width: 64, height: 64)
                                    .clipShape(RoundedRectangle(cornerRadius: 9))
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("预览第 \(index + 1) 张附件")
                            .contextMenu {
                                if !uploaded {
                                    Button("删除附件", role: .destructive) {
                                        if photos.indices.contains(index) { photos.remove(at: index) }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            if uploaded {
                Label("附件已上传", systemImage: "checkmark.circle").foregroundStyle(.secondary)
            } else {
                Menu {
                    Button { photoSource = .library } label: { Label("从相册选择", systemImage: "photo.on.rectangle") }
                    if UIImagePickerController.isSourceTypeAvailable(.camera) {
                        Button { photoSource = .camera } label: { Label("拍照", systemImage: "camera") }
                    }
                } label: {
                    Label("添加附件", systemImage: "plus.circle")
                        .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                }
            }
        }
        .listRowSeparatorTint(Color(uiColor: .separator))
    }

    private func personRow(_ title: String, _ selection: UserSelection, _ ids: Set<String>) -> some View {
        let names = ids.sorted().map { id in
            id == app.currentUserOption?.id ? app.currentUserName : users.first { $0.id == id }?.name ?? id
        }
        return HStack {
            Text(title)
            Button(names.isEmpty ? "点击选择" + selection.rawValue : names.joined(separator: "、")) {
                userQuery = ""
                selecting = selection
            }
            .buttonStyle(.borderless)
            Spacer(minLength: 0)
        }
        .frame(minHeight: 30)
    }

    private func userPicker(_ selection: UserSelection, selected: Binding<Set<String>>) -> some View {
        let query = userQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = query.isEmpty ? users : users.filter { $0.name.localizedCaseInsensitiveContains(query) }
        return VStack(spacing: 0) {
            BlueHeader(title: "选择" + selection.rawValue, back: { selecting = nil })
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundColor(C.sub).accessibilityHidden(true)
                TextField("搜索姓名", text: $userQuery)
                    .accessibilityLabel("搜索姓名")
                if !userQuery.isEmpty {
                    Button { userQuery = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundColor(C.sub)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清空搜索")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .adaptiveSearchField()
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            List {
                if loadingUsers {
                    ProgressView("正在读取人员")
                } else if let error = usersError {
                    Text(error).foregroundColor(C.sub)
                    Button("重试") { Task { await loadUsers() } }
                } else if visible.isEmpty {
                    Text(query.isEmpty ? "暂无可选人员" : "未找到匹配姓名").foregroundColor(C.sub)
                }
                if query.isEmpty && !organization.isEmpty {
                    OutlineGroup(organization, children: \.children) { node in
                        if let user = node.user { userOption(user, selected: selected) }
                        else { Label(node.name, systemImage: "building.2") }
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
            Button { selecting = nil } label: {
                Text("完成（\(selected.wrappedValue.count)）")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 34)
            }
            .adaptiveGlassButton(prominent: true, tint: C.bar)
            .controlSize(.large)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(C.bg, ignoresSafeAreaEdges: .bottom)
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .task { if users.isEmpty { await loadUsers() } }
    }

    private func userOption(_ user: FormOption, selected: Binding<Set<String>>) -> some View {
        Button {
            if selected.wrappedValue.contains(user.id) { selected.wrappedValue.remove(user.id) }
            else { selected.wrappedValue.insert(user.id) }
        } label: {
            HStack {
                Text(user.name)
                Spacer()
                if selected.wrappedValue.contains(user.id) { Image(systemName: "checkmark") }
            }
        }
        .accessibilityAddTraits(selected.wrappedValue.contains(user.id) ? .isSelected : [])
    }

    private func load() async {
        loading = true
        loadError = nil
        defer { loading = false }
        do {
            let raw = try await Net.shared.getQuery(
                "SIPAIIS_DataCenter/work/processAdjustment/showActCommDetail.do", ["taskId": taskId])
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
                throw APIError.message("后台未返回这张调度单的可办理审核信息。")
            }
            task = metadata
            order = entity
            workTasks = Net.array(result, key: "workTasks")
            route = routes.first?.id ?? ""
        } catch {
            if !Task.isCancelled && !(error is CancellationError) {
                loadError = error.localizedDescription
            }
        }
    }

    private func loadUsers() async {
        guard !loadingUsers else { return }
        loadingUsers = true
        usersError = nil
        defer { loadingUsers = false }
        do {
            let raw = try await Net.shared.query("SIPAIIS_Base/user/getUnitForTree_User.do")
            try Task.checkCancellation()
            users = FormOption.treeOptions(from: raw, users: true)
            organization = OrganizationNode.decode(Net.objectRows(Net.dict(raw)["result"]) ?? Net.array(raw))
        } catch {
            if !Task.isCancelled { usersError = error.localizedDescription }
        }
    }

    private func loadTypeNames() async {
        do {
            let raw = try await Net.shared.query("SIPAIIS_Base/base/dict/data.do",
                ["dictType": "Business_ProcessAdjustment", "unitId": app.unit])
            for row in Net.array(raw, key: "result") {
                let value = Net.str(row, "value")
                let name = Net.str(row, "label")
                if !value.isEmpty && !name.isEmpty { typeNames[value] = name }
            }
        } catch {
            // The work order's own type name remains available.
        }
    }

    private func submit() async {
        guard !busy, !previewOnly else { return }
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
        defer { busy = false }
        do {
            if !uploaded && !photos.isEmpty {
                let images = try await UIImage.uploadJPEGs(photos, quality: 0.75)
                let files = images.map { data in
                    Net.UploadFile(field: "filelist", filename: "\(UUID().uuidString).jpg",
                                   mime: "image/jpeg", data: data)
                }
                let response = try await Net.shared.upload(
                    "SIPAIIS_Base/base/updateFile.do",
                    fields: ["masterId": taskId, "tbName": "tb_common_file", "nameSpace": "taskmaterial"],
                    files: files, acceptsPlainSuccess: true)
                guard Net.isOK(response) || Net.str(Net.dict(response), "suc") == "1"
                        || (response as? String) == "suc" else {
                    throw APIError.message("附件上传失败。\(Net.message(response))")
                }
                uploaded = true
            }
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
            app.show("调度审核已提交")
            onSubmitted()
            dismiss()
        } catch {
            submitError = uploaded ? "附件已上传，审核未提交。\(error.localizedDescription)" : error.localizedDescription
        }
    }
}

private struct DispatchPhotoLibrary: UIViewControllerRepresentable {
    @Binding var images: [UIImage]
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = 0
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: PHPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let parent: DispatchPhotoLibrary
        init(parent: DispatchPhotoLibrary) { self.parent = parent }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            Task { @MainActor in
                for item in results where item.itemProvider.canLoadObject(ofClass: UIImage.self) {
                    let image: UIImage? = await withCheckedContinuation { continuation in
                        _ = item.itemProvider.loadObject(ofClass: UIImage.self) { object, _ in
                            continuation.resume(returning: object as? UIImage)
                        }
                    }
                    if let image = image {
                        let resized = await Task.detached(priority: .userInitiated) {
                            image.resized(maxSide: 1600)
                        }.value
                        parent.images.append(resized)
                    }
                }
                parent.dismiss()
            }
        }
    }
}
