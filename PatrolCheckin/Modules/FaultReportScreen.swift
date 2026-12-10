import SwiftUI
import UIKit

// MARK: - 故障上报

struct FaultReportScreen: View {
    let patrolRecordID: String
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var sections: [FormOption] = []
    @State private var sectionId = ""
    @State private var equipmentId = ""
    @State private var equipmentName = ""
    @State private var equipmentCode = ""
    @State private var reportId = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16))
    @State private var saved = false
    private enum PhotoSource: Identifiable {
        case camera, library
        var id: Self { self }
    }

    @State private var preview: UIImage?
    @State private var showPreview = false
    @State private var photoSource: PhotoSource?
    @State private var sectionsError: String?
    @State private var loadingSections = true
    @State private var description: String
    @State private var photos: [UIImage]
    @State private var busy = false
    @State private var message: String?
    @State private var showSectionPicker = false
    @State private var showEquPicker = false

    init(patrolRecordID: String = "", initialDescription: String = "", initialPhotos: [UIImage] = []) {
        self.patrolRecordID = patrolRecordID
        _description = State(initialValue: initialDescription)
        _photos = State(initialValue: initialPhotos)
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "异常上报", back: {
                if !busy { dismiss() }
            })

            reportForm
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea(edges: .bottom))
        .navigationBarHidden(true)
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
        .fullScreenCover(isPresented: $showPreview) {
            VStack {
                BlueHeader(title: "附件预览", back: { showPreview = false })
                if let image = preview {
                    Image(uiImage: image).resizable().scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .task { await loadSections() }
    }

    private var reportForm: some View {
        VStack(spacing: 0) {
            Form {
                Section("上报信息") {
                    workOrderValue("所属厂区", app.unitName)
                    workOrderValue("上报人", app.caption)
                    Button { showSectionPicker = true } label: {
                        HStack {
                            Text("工艺段").foregroundStyle(.primary)
                            Spacer()
                            Text(sections.first { $0.id == sectionId }?.name ?? "请选择")
                            Image(systemName: "chevron.right").font(.footnote)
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
                        TextEditor(text: $description).frame(minHeight: 100)
                            .accessibilityLabel("异常描述")
                        if description.isEmpty {
                            Text("填写异常描述").foregroundStyle(.secondary)
                                .padding(.top, 8).padding(.leading, 5).allowsHitTesting(false)
                        }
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
                            HStack(spacing: 8) {
                                ForEach(photos.indices, id: \.self) { index in
                                    Button {
                                        preview = photos[index]
                                        showPreview = true
                                    } label: {
                                        Image(uiImage: photos[index]).resizable().scaledToFill()
                                            .frame(width: 64, height: 64)
                                            .clipShape(RoundedRectangle(cornerRadius: 9))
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
            .softScrollEdges(.bottom)
            .disabled(busy || saved)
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
                ["unitId": app.unit, "page": "1", "rows": "1000"])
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
                sectionId = sections.first?.id ?? ""
                clearEquipment()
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
                    ["id": reportId, "status": "2", "unitId": app.unit, "bizId": app.unit,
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
            app.show("异常上报成功")
            dismiss()
        } catch {
            message = saved ? "工单已保存，附件上传失败。\(error.localizedDescription)" : error.localizedDescription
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
        }
    }
}
