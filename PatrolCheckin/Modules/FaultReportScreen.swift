import SwiftUI
import UIKit

// MARK: - 故障上报

struct FaultReportScreen: View {
    let patrolRecordID: String
    let unitOverride: String
    let unitNameOverride: String
    let initialSectionName: String
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss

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

    private struct PreviewItem: Identifiable {
        let id = UUID()
        let image: UIImage
    }

    @State private var previewItem: PreviewItem?
    @State private var photoSource: PhotoSource?
    @State private var sectionsError: String?
    @State private var loadingSections = true
    @State private var loadedSectionsUnit = ""
    @State private var description: String
    @State private var photos: [UIImage]
    @State private var busy = false
    @State private var message: String?
    @State private var showSectionPicker = false
    @State private var showEquPicker = false
    @State private var aiContext: AICopilotContext? = nil
    @State private var hudScanImage: UIImage? = nil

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
        _sectionId = State(initialValue: initialSectionId)
        _equipmentId = State(initialValue: initialEquipmentId)
        _equipmentName = State(initialValue: initialEquipmentName)
        _equipmentCode = State(initialValue: initialEquipmentCode)
        _description = State(initialValue: initialDescription)
        _photos = State(initialValue: initialPhotos)
    }

    private var targetUnit: String {
        unitOverride.isEmpty ? app.unit : unitOverride
    }

    private var targetUnitName: String {
        unitNameOverride.isEmpty ? app.unitName : unitNameOverride
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "异常上报", back: {
                if !busy { dismiss() }
            })

            reportForm
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .dismissKeyboardOnDrag()
        .interactiveDismissDisabled(busy)
        .push(isPresented: $showSectionPicker) {
            OptionPicker(title: "选择工艺段", options: sections, selectedID: sectionId) { o in
                guard sectionId != o.id else { return }
                sectionId = o.id
                clearEquipment()
            }
        }
        .push(isPresented: $showEquPicker) {
            EquipmentSearchScreen(
                sectionId: sectionId,
                sectionName: sections.first { $0.id == sectionId }?.name ?? "",
                onSelect: { row in
                    equipmentId = Net.str(row, "id")
                    equipmentName = Net.str(row, "equipmentname")
                    equipmentCode = Net.str(row, "equipmentcardid")
                }
            )
            .environmentObject(app)
        }
        .sheet(item: $photoSource) { source in
            CameraPicker(images: $photos, useCamera: source == .camera)
        }
        .fullScreenCover(item: $previewItem) { item in
            ZoomableImageViewer(image: item.image) { previewItem = nil }
        }
        .sheet(item: $aiContext) { ctx in
            AICopilotSheet(context: ctx)
        }
        .fullScreenCover(isPresented: Binding(get: { hudScanImage != nil }, set: { if !$0 { hudScanImage = nil } })) {
            if let img = hudScanImage {
                IronManHUDScanView(
                    image: img,
                    unitId: targetUnit,
                    plantName: targetUnitName,
                    sourceTitle: equipmentName.isEmpty ? (sections.first { $0.id == sectionId }?.name ?? "异常现场") : equipmentName,
                    contextHint: description.isEmpty ? "异常上报现场拍照识别" : description,
                    onApplyFaultReport: { text, _ in
                        description = text
                    }
                )
            }
        }
        .task(id: targetUnit) {
            if loadedSectionsUnit == targetUnit && !sections.isEmpty { return }
            loadedSectionsUnit = targetUnit
            await loadSections()
        }
    }

    private var reportForm: some View {
        Form {
            Section("上报信息") {
                workOrderValue("所属厂区", targetUnitName)
                workOrderValue("上报人", app.caption)
                Button { showSectionPicker = true } label: {
                    let chosenName = sections.first { $0.id == sectionId }?.name
                    HStack(spacing: 6) {
                        Text("工艺段").foregroundStyle(.primary)
                        Spacer()
                        Text(chosenName ?? (initialSectionName.isEmpty ? "请选择" : initialSectionName))
                            .foregroundColor(chosenName != nil || !initialSectionName.isEmpty ? C.text : C.sub)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .disabled(loadingSections || sections.isEmpty)
                if loadingSections { ProgressView("正在读取工艺段") }
                if let sectionsError {
                    Text(sectionsError).font(.footnote).foregroundStyle(.red)
                    Button("重新读取") { Task { await loadSections() } }
                }
            }
            Section("异常描述") {
                ZStack(alignment: .topLeading) {
                    TextEditor(text: $description)
                        .frame(minHeight: 100)
                        .hideScrollBackground()
                        .accessibilityLabel("异常描述")
                    if description.isEmpty {
                        Text("填写异常描述").foregroundStyle(.secondary)
                            .padding(.top, 8).padding(.leading, 5).allowsHitTesting(false)
                    }
                }
                HStack(spacing: 8) {
                    Button {
                        Haptics.selection()
                        openFaultAICopilot()
                    } label: {
                        Label("AI 诊断生成描述", systemImage: "sparkles")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                LinearGradient(colors: [Color(hex: 0x3B82F6), Color(hex: 0x4F46E5)], startPoint: .leading, endPoint: .trailing),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.borderless)

                    if let firstPhoto = photos.first {
                        Button {
                            Haptics.selection()
                            hudScanImage = firstPhoto
                        } label: {
                            Label("极光扫描首图", systemImage: "scope")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color(hex: 0x0EA5E9))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color(hex: 0x0EA5E9).opacity(0.12), in: Capsule())
                        }
                        .buttonStyle(.borderless)
                    }
                    Spacer()
                }
            }
            Section("故障设备") {
                Button { showEquPicker = true } label: {
                    Label(equipmentId.isEmpty ? "选择故障设备" : "更换故障设备",
                          systemImage: "wrench.and.screwdriver")
                }
                .disabled(sectionId.isEmpty)
                if !equipmentId.isEmpty {
                    workOrderValue("设备名称", equipmentName)
                    workOrderValue("设备编号", equipmentCode)
                }
            }
            Section("附件") {
                if !photos.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(photos.indices, id: \.self) { index in
                                ZStack(alignment: .topTrailing) {
                                    Button {
                                        previewItem = PreviewItem(image: photos[index])
                                    } label: {
                                        Image(uiImage: photos[index]).resizable().scaledToFill()
                                            .frame(width: 68, height: 68)
                                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    }
                                    .buttonStyle(.borderless)
                                    .accessibilityLabel("查看附件 \(index + 1)")
                                    .contextMenu {
                                        if !saved {
                                            Button("删除附件", role: .destructive) {
                                                if photos.indices.contains(index) { photos.remove(at: index) }
                                            }
                                        }
                                    }
                                    if !saved {
                                        Button {
                                            Haptics.selection()
                                            if photos.indices.contains(index) { photos.remove(at: index) }
                                        } label: {
                                            Image(systemName: "xmark.circle.fill")
                                                .font(.system(size: 18))
                                                .symbolRenderingMode(.palette)
                                                .foregroundStyle(.white, Color.black.opacity(0.68))
                                                .background(Circle().fill(Color.black.opacity(0.25)).padding(2))
                                        }
                                        .buttonStyle(.borderless)
                                        .offset(x: 5, y: -5)
                                        .accessibilityLabel("删除附件 \(index + 1)")
                                    }
                                }
                                .padding(.top, 5)
                                .padding(.trailing, 5)
                            }
                        }
                    }
                }
                Menu {
                    Button { photoSource = .library } label: {
                        Label("从相册选择", systemImage: "photo.on.rectangle")
                    }
                    if UIImagePickerController.isSourceTypeAvailable(.camera) {
                        Button { photoSource = .camera } label: { Label("拍照", systemImage: "camera") }
                    }
                } label: {
                    Label("添加附件", systemImage: "plus.circle")
                        .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                }
            }
            if let message { Text(message).font(.footnote).foregroundStyle(.red) }
        }
        .hideScrollBackground()
        .background(C.bg)
        .softScrollEdges(.bottom)
        .disabled(busy || saved)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            workOrderSubmit(saved ? "重试上传附件" : "提交上报", busy: busy) { Task { await submit() } }
                .disabled(busy || (!saved && (description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                               || sectionId.isEmpty)))
        }
    }

    private func loadSections() async {
        loadingSections = true
        sectionsError = nil
        defer { loadingSections = false }
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_DataCenter/work/processSection/getlist.do",
                ["unitId": targetUnit, "page": "1", "rows": "1000"])
            try Task.checkCancellation()
            let root = Net.dict(raw)
            let result = Net.dict(root["result"])
            let entries: Any = root["rows"] ?? result["rows"] ?? result["list"] ?? raw
            guard let records = Net.objectRows(entries) else {
                throw APIError.message("后台未返回工艺段列表")
            }
            sections = records.compactMap {
                let id = Net.str($0, "id"), name = Net.str($0, "name")
                guard !id.isEmpty, !name.isEmpty, FormOption.showsProcessItem(name) else { return nil }
                return FormOption(id: id, name: name)
            }
            if !sections.contains(where: { $0.id == sectionId }) {
                if !initialSectionName.isEmpty,
                   let byName = sections.first(where: { $0.name == initialSectionName }) {
                    sectionId = byName.id
                } else {
                    sectionId = sections.first?.id ?? ""
                    if equipmentId.isEmpty { clearEquipment() }
                }
            }
            if sections.isEmpty { sectionsError = "当前厂区暂无可选工艺段" }
        } catch {
            if !Task.isCancelled { sectionsError = error.localizedDescription }
        }
    }

    private func clearEquipment() {
        equipmentId = ""
        equipmentName = ""
        equipmentCode = ""
    }

    private func submit() async {
        guard !busy else { return }
        busy = true
        message = nil
        defer { busy = false }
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
            if !photos.isEmpty {
                let images = try await UIImage.uploadJPEGs(photos, quality: 0.72)
                let files = images.enumerated().map { index, data in
                    Net.UploadFile(field: "filelist", filename: "\(reportId)_\(index + 1).jpg",
                                   mime: "image/jpeg", data: data)
                }
                let response = try await Net.shared.upload(
                    "SIPAIIS_DataCenter/base/updateFile.do",
                    fields: ["masterId": reportId, "nameSpace": "maintenanceproblemfile"],
                    files: files, acceptsPlainSuccess: true)
                let result = Net.dict(response)
                guard Net.isOK(response) || Net.str(result, "suc") == "1" || (response as? String) == "suc" else {
                    throw APIError.message(Net.message(response))
                }
            }
            Haptics.success()
            let secName = sections.first { $0.id == sectionId }?.name ?? initialSectionName
            AIFaultMemoryStore.shared.recordCase(
                id: reportId,
                unitId: targetUnit,
                plantName: targetUnitName,
                sectionName: secName,
                equipmentName: equipmentName,
                symptom: description.trimmingCharacters(in: .whitespacesAndNewlines),
                resolution: "",
                recordedAt: app.date
            )
            app.show("异常上报成功")
            dismiss()
        } catch {
            message = saved ? "工单已保存，附件上传失败。\(error.localizedDescription)" : error.localizedDescription
        }
    }

    private func openFaultAICopilot() {
        let secName = sections.first { $0.id == sectionId }?.name ?? initialSectionName
        var ctxLines = ["厂区：\(targetUnitName)"]
        if !secName.isEmpty { ctxLines.append("工艺段：\(secName)") }
        if !equipmentName.isEmpty { ctxLines.append("故障设备：\(equipmentName)（编号：\(equipmentCode)）") }
        if !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ctxLines.append("已填文字描述：\(description)")
        }
        if !photos.isEmpty { ctxLines.append("已附现场照片：\(photos.count) 张") }

        aiContext = AICopilotContext(
            unitId: targetUnit,
            plantName: targetUnitName,
            sceneTitle: "AI 异常诊断 & 自动填单",
            structuredData: ctxLines.joined(separator: "\n"),
            initialImages: photos,
            quickActions: [
                AIQuickAction(title: "拍图自动写规范描述", icon: "text.badge.star", prompt: "请结合现场照片和当前工艺段/设备信息，直接输出一段规范、简明（60~120字）的异常上报工单描述，包含现象、疑似原因和紧急程度，方便我一键填入工单。", prefersCameraPhoto: photos.isEmpty),
                AIQuickAction(title: "泡沫/污泥工艺诊断", icon: "aqi.medium", prompt: "请重点诊断照片中的泡沫颜色/粘稠度或活性污泥状态，判断是丝状菌膨胀、进水表面活性剂冲击还是污泥老化，并给出现场处置建议。", prefersCameraPhoto: photos.isEmpty),
                AIQuickAction(title: "机电渗漏/异响排查", icon: "wrench.and.screwdriver.fill", prompt: "请判断设备外观是否存在渗漏、锈蚀、过热或机械异常，列出优先排查步骤和需准备的备件。", prefersCameraPhoto: photos.isEmpty)
            ],
            autoRunActionIndex: photos.isEmpty ? nil : 0,
            applyButtonTitle: "一键填入异常描述",
            onApplyResult: { answer in
                description = answer
            }
        )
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
            List {
                ForEach(options) { option in
                    Button {
                        onPick(option)
                        dismiss()
                    } label: {
                        HStack {
                            Text(option.name).foregroundColor(C.text)
                            Spacer()
                            if option.id == selectedID {
                                Image(systemName: "checkmark").foregroundColor(C.bar)
                            }
                        }
                        .frame(minHeight: 38)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(option.id == selectedID ? .isSelected : [])
                }
            }
            .listStyle(.plain)
            .hideScrollBackground()
            .background(C.bg)
            .softScrollEdges(.vertical)
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
    }
}
