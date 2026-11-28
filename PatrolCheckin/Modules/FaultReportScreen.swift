import SwiftUI
import UIKit

// MARK: - 故障上报

struct FaultReportScreen: View {
    var patrolRecordID = ""
    @EnvironmentObject var app: AppState
    @Environment(\.presentationMode) private var presentation

    @State private var sections: [FormOption] = []
    @State private var sectionId = ""
    @State private var equipmentId = ""
    @State private var equipmentName = ""
    @State private var equipmentCode = ""
    @State private var reportId = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16))
    @State private var saved = false
    @State private var preview: UIImage?
    @State private var showPreview = false
    @State private var showPhotoLibrary = false
    @State private var sectionsError: String?
    @State private var loadingSections = true
    @State private var description = ""
    @State private var photos: [UIImage] = []
    @State private var busy = false
    @State private var message: String?
    @State private var showSectionPicker = false
    @State private var showEquPicker = false

    private let blue = Color(hex: 0x419DE4)

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "异常上报", back: {
                if !busy { presentation.wrappedValue.dismiss() }
            })

            ScrollView {
                VStack(spacing: 0) {
                    // 表单卡
                    VStack(alignment: .leading, spacing: 0) {
                        formField("* 所属厂区", value: app.unitName)
                        divider
                        formField("* 上报人", value: app.caption)
                        divider

                        // *工艺段：
                        Button {
                            showSectionPicker = true
                        } label: {
                            HStack(spacing: 0) {
                                Text("*工艺段：")
                                    .font(.system(size: 16))
                                    .padding(.leading, 10)
                                    .frame(width: 110, height: 40, alignment: .leading)
                                Text(sections.first { $0.id == sectionId }?.name ?? "请选择")
                                    .font(.system(size: 16))
                                    .foregroundColor(sectionId.isEmpty ? C.sub : .black)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Image("iv_down")
                                    .resizable().scaledToFit()
                                    .padding(8)
                                    .frame(width: 30, height: 40)
                                    .padding(.trailing, 30)
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(loadingSections || sections.isEmpty)

                        divider
                        if loadingSections {
                            ProgressView("正在读取工艺段").padding(10)
                        } else if let error = sectionsError {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(error).font(.footnote).foregroundColor(.red)
                                Button("重试") { Task { await loadSections() } }.font(.subheadline)
                            }
                            .padding(10)
                        }

                        // 异常描述（高 135，输入框 100）
                        VStack(alignment: .leading, spacing: 0) {
                            Text("* 异常描述")
                                .font(.system(size: 16))
                                .padding(.leading, 10).padding(.trailing, 10)
                                .frame(height: 35, alignment: .center)
                            ZStack(alignment: .topLeading) {
                                TextEditor(text: $description)
                                    .font(.system(size: 16))
                                    .padding(.leading, 4)
                                    .frame(height: 100)
                                    .accessibilityLabel("异常描述")
                                if description.isEmpty {
                                    Text("填写异常描述")
                                        .font(.system(size: 16))
                                        .foregroundColor(C.sub)
                                        .padding(.leading, 10).padding(.top, 8)
                                        .allowsHitTesting(false)
                                }
                            }
                        }
                        .frame(height: 135, alignment: .top)

                        divider

                        // 附件提示
                        Text("点击查看附件，长按删除")
                            .font(.system(size: 14))
                            .padding(6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .overlay(Rectangle().stroke(Color(hex: 0xE9E9E9), lineWidth: 1))
                            .padding(.horizontal, 5)

                        // 附件区（高 105）
                        HStack(alignment: .center, spacing: 0) {
                            Button { showPhotoLibrary = true } label: {
                                Image(systemName: "plus")
                                    .font(.system(size: 25, weight: .light))
                                    .foregroundColor(C.bar)
                                    .frame(width: 55, height: 55)
                                    .background(RoundedRectangle(cornerRadius: 8).fill(C.doingBg))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("从相册选择附件")
                            .padding(.leading, 10)

                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(Array(photos.enumerated()), id: \.offset) { idx, img in
                                        ZStack(alignment: .topTrailing) {
                                            Button {
                                                preview = img
                                                showPreview = true
                                            } label: {
                                                Image(uiImage: img)
                                                    .resizable().scaledToFill()
                                                    .frame(width: 80, height: 100).clipped()
                                                    .cornerRadius(4)
                                            }
                                            .buttonStyle(.plain)
                                            .contextMenu {
                                                Button("删除附件", role: .destructive) {
                                                    if photos.indices.contains(idx) { photos.remove(at: idx) }
                                                }
                                            }
                                            .accessibilityLabel("查看附件 \(idx + 1)")
                                            Button { photos.remove(at: idx) } label: {
                                                Image(systemName: "xmark.circle.fill")
                                                    .foregroundColor(.white)
                                                    .background(Circle().fill(Color.black.opacity(0.5)))
                                            }
                                            .offset(x: 3, y: -3)
                                        }
                                    }
                                }
                                .padding(.leading, 5)
                            }
                            .frame(height: 100)
                        }
                        .frame(height: 105)

                        // 拍照按钮 65×30
                        HStack(spacing: 0) {
                            Button { showCameraPicker() } label: {
                                Text("拍照")
                                    .font(.system(size: 16)).foregroundColor(.white)
                                    .frame(width: 65, height: 30)
                                    .background(blue).cornerRadius(3)
                            }
                            .buttonStyle(.plain)
                            .padding(.leading, 10).padding(.trailing, 10)
                            .padding(.vertical, 5)
                            Spacer()
                        }

                        divider

                        Button {
                            showEquPicker = true
                        } label: {
                            HStack {
                                Label(equipmentId.isEmpty ? "选择故障设备" : "更换故障设备",
                                      systemImage: "wrench.and.screwdriver")
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption)
                            }
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(C.bar)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(sectionId.isEmpty)

                        formField("设备名称", value: equipmentName)
                        formField("设备编号", value: equipmentCode)
                    }
                    .disabled(busy || saved)
                    .padding(6)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.white))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(C.line, lineWidth: 1))
                    .padding(.horizontal, 12)
                    .padding(.top, 10)

                    // 提交 19sp 高 40
                    Button {
                        Task { await submit() }
                    } label: {
                        HStack(spacing: 8) {
                            if busy { ProgressView().tint(.white) }
                            Text(busy ? "提交中…" : saved ? "重试上传附件" : "提 交")
                                .font(.system(size: 19)).foregroundColor(.white)
                        }
                        .frame(maxWidth: .infinity).frame(height: 40)
                        .background(blue).cornerRadius(3)
                    }
                    .disabled(busy || (!saved && (description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || sectionId.isEmpty)))
                    .padding(20).padding(.top, 10)

                    if let m = message {
                        Text(m).font(.system(size: 12)).foregroundColor(.red)
                            .padding(.horizontal, 20).padding(.bottom, 20)
                    }
                }
            }
            .background(C.bg)
        }
        .navigationBarHidden(true)
        .interactiveDismissDisabled(busy)
        .fullScreenCover(isPresented: $showSectionPicker) {
            OptionPicker(title: "选择工艺段", options: sections, selectedID: sectionId) { o in
                guard sectionId != o.id else { return }
                sectionId = o.id
                clearEquipment()
            }
        }
        .fullScreenCover(isPresented: $showEquPicker) {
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
        .sheet(isPresented: $showPickerCamera) {
            CameraPicker(images: $photos, useCamera: true)
        }
        .sheet(isPresented: $showPhotoLibrary) {
            CameraPicker(images: $photos, useCamera: false)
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

    @State private var showPickerCamera = false

    private func showCameraPicker() { showPickerCamera = true }

    private var divider: some View {
        Rectangle().fill(blue).frame(height: 0.3)
    }

    // MARK: 数据

    private func loadSections() async {
        loadingSections = true
        sectionsError = nil
        defer { loadingSections = false }
        do {
            let raw = try await Net.shared.post(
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

    private func formField(_ label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).foregroundColor(C.sub).frame(width: 80, alignment: .leading)
            Text(value.isEmpty ? "—" : value)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.subheadline)
        .padding(.horizontal, 12)
        .frame(minHeight: 38)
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
                var files: [Net.UploadFile] = []
                for (index, photo) in photos.enumerated() {
                    guard let data = photo.jpegData(compressionQuality: 0.72) else {
                        throw APIError.message("第 \(index + 1) 张照片无法读取")
                    }
                    files.append(Net.UploadFile(field: "filelist",
                                                filename: "\(reportId)_\(index + 1).jpg",
                                                mime: "image/jpeg", data: data))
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
            app.show("异常上报成功")
            presentation.wrappedValue.dismiss()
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
