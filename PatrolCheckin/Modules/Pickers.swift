import SwiftUI
import UIKit

// MARK: - 备件选择（GoodsSelActivity）

struct GoodsPickerScreen: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss

    let onPick: (FormOption) -> Void

    @State private var keyword = ""
    @State private var rows: [FormOption] = []
    @State private var loading = false
    @State private var error: String?

    var body: some View {
        StackNavigation {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundColor(C.sub)
                    TextField("备件名称", text: $keyword)
                        .font(.system(size: 15))
                        .submitLabel(.search)
                        .onSubmit { Task { await search() } }
                    Button("搜索") { Task { await search() } }
                        .font(.system(size: 13)).foregroundColor(C.blue)
                }
                .padding(10).background(Color.white).cornerRadius(8)
                .padding(12)

                if loading {
                    ProgressView().padding(.top, 50); Spacer()
                } else if rows.isEmpty {
                    EmptyHint(text: error ?? "输入备件名搜索")
                } else {
                    List(rows) { o in
                        Button {
                            onPick(o)
                            dismiss()
                        } label: {
                            SelectableGreenRow(title: o.name, checked: false)
                        }
                        .buttonStyle(.plain)
                        .listRowInsets(EdgeInsets())
                        .listRowSeparator(.hidden)
                    }
                    .listStyle(.plain)
                    .dismissKeyboardOnDrag()
                }
            }
            .background(C.bg)
            .navigationTitle("选择备件")
            .navigationBarTitleDisplayMode(.inline)
            .keyboardDoneToolbar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .task { await search() }
        }
    }

    private func search() async {
        loading = true
        error = nil
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_Equipment/sparepart/goodsClass/search.do",
                ["unit_id": app.unit, "name": keyword, "page": "1", "rows": "100"])
            var arr: [[String: Any]] = []
            if let d = raw as? [String: Any] {
                if let a = d["rows"] as? [[String: Any]] { arr = a }
                else if let sub = d["result"] as? [String: Any],
                        let a = sub["rows"] as? [[String: Any]] { arr = a }
            }
            rows = arr.compactMap {
                let id = Net.str($0, "id")
                let name = Net.str($0, "name")
                guard !id.isEmpty else { return nil }
                return FormOption(id: id, name: name.isEmpty ? id : name)
            }
        } catch {
            if !Task.isCancelled && !(error is CancellationError) {
                self.error = error.localizedDescription
            }
        }
        loading = false
    }
}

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
                    if !keyword.isEmpty {
                        Button {
                            keyword = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill").foregroundColor(C.sub)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(10).background(Color.white).cornerRadius(8)
                .padding(12)

                if loading {
                    ProgressView().padding(.top, 50); Spacer()
                } else if filtered.isEmpty {
                    EmptyHint(text: error ?? "没有人员")
                } else {
                    List {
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
                        }
                    }
                    .listStyle(.plain)
                    .dismissKeyboardOnDrag()
                }

                if multiple {
                    Button {
                        onPick(users.filter { selected.contains($0.id) })
                        dismiss()
                    } label: {
                        Text("确定（\(selected.count)）")
                            .frame(maxWidth: .infinity).padding(.vertical, 14)
                            .background(C.blue).foregroundColor(.white)
                    }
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
        keyword.isEmpty ? users : users.filter { $0.name.contains(keyword) }
    }

    private func load() async {
        loading = true
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_Base/user/getUsers.do", ["unitId": app.unit])
            var arr: [[String: Any]] = []
            if let a = raw as? [[String: Any]] {
                arr = a
            } else if let d = raw as? [String: Any] {
                for k in ["rows", "result", "data", "list"] {
                    if let a = d[k] as? [[String: Any]] { arr = a; break }
                    if let sub = d[k] as? [String: Any],
                       let a = sub["rows"] as? [[String: Any]] { arr = a; break }
                }
            }
            let directory: [FormOption] = arr.compactMap {
                let id = Net.str($0, "id")
                let cap = Net.str($0, "caption")
                let name = Net.str($0, "name")
                guard !id.isEmpty else { return nil }
                return FormOption(id: id, name: cap.isEmpty ? name : cap)
            }
            let selectedIDs = Set(preselected.map(\.id))
            users = preselected + directory.filter { !selectedIDs.contains($0.id) }
        } catch {
            if !Task.isCancelled && !(error is CancellationError) {
                self.error = error.localizedDescription
            }
        }
        loading = false
    }
}

// MARK: - 工艺段树（NodesActivity）

struct SectionTreeScreen: View {
    @EnvironmentObject var app: AppState

    @State private var sections: [FormOption] = []
    @State private var loading = false
    @State private var error: String?

    var body: some View {
        Group {
            if loading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if sections.isEmpty {
                EmptyHint(text: error ?? "暂无工艺段")
            } else {
                List(sections) { s in
                    NavigationLink {
                        PointListBySection(sectionId: s.id, sectionName: s.name)
                    } label: {
                        TreeRow(title: s.name)
                    }
                    .listRowInsets(EdgeInsets())
                }
                .listStyle(.plain)
            }
        }
        .background(C.bg)
        .navigationTitle("工艺段")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private func load() async {
        loading = true
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_DataCenter/work/processSection/getlist.do",
                ["unitId": app.unit, "page": "1", "rows": "200"])
            let arr = Net.array(raw, key: "rows")
            sections = arr.compactMap {
                let id = Net.str($0, "id")
                let name = Net.str($0, "name")
                guard !id.isEmpty, FormOption.showsProcessItem(name) else { return nil }
                return FormOption(id: id, name: name.isEmpty ? id : name)
            }
        } catch {
            if !Task.isCancelled && !(error is CancellationError) {
                self.error = error.localizedDescription
            }
        }
        loading = false
    }
}

struct PointListBySection: View {
    @EnvironmentObject var app: AppState
    let sectionId: String
    let sectionName: String

    @State private var rows: [GenericRow] = []
    @State private var loading = false
    @State private var error: String?

    var body: some View {
        Group {
            if loading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if rows.isEmpty {
                EmptyHint(text: error ?? "该工艺段下暂无测点")
            } else {
                LoadableList(items: rows, empty: "暂无测点") { r in
                    NavigationLink {
                        PointHistoryScreen(pointId: r.id, pointName: r.title)
                    } label: {
                        MeasurePointRow(name: r.title, value: r.subtitle)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .background(C.bg)
        .navigationTitle(sectionName)
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private func load() async {
        loading = true
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_DataCenter/work/processSection/getMPointByProcessSection4APP.do",
                ["pSectionId": sectionId])
            var arr: [[String: Any]] = []
            if let a = raw as? [[String: Any]] {
                arr = a
            } else if let d = raw as? [String: Any] {
                for k in ["result", "rows", "data"] {
                    if let a = d[k] as? [[String: Any]] { arr = a; break }
                    if let sub = d[k] as? [String: Any],
                       let a = sub["rows"] as? [[String: Any]] { arr = a; break }
                }
            }
            rows = arr.enumerated().map { GenericRow.from($0.element, index: $0.offset) }
        } catch {
            if !Task.isCancelled && !(error is CancellationError) {
                self.error = error.localizedDescription
            }
        }
        loading = false
    }
}

// MARK: - 图片补充（AddRemarkImageActivity）

struct RemarkImageScreen: View {
    @EnvironmentObject var app: AppState
    let recordId: String
    @State private var uploadError: String?

    @State private var photos: [UIImage] = []
    @State private var busy = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "补充图片", back: {
                if !busy { dismiss() }
            })

            // 「点击图片」提示条（#E9E9E9 描边，padding 6）
            Text("点击图片")
                .font(.system(size: 14))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
                .overlay(Rectangle().stroke(Color(hex: 0xE9E9E9), lineWidth: 1))

            // 图片网格区 120dp
            PhotoGrid(photos: $photos)
                .frame(height: 120)
                .disabled(busy)

            if let error = uploadError { Text(error).font(.footnote).foregroundColor(.red).padding(.horizontal) }

            // 提交按钮 16sp 白，高 30
            Button {
                Task { await submit() }
            } label: {
                HStack(spacing: 6) {
                    if busy { ProgressView().tint(.white).scaleEffect(0.7) }
                    Text(busy ? "提交中…" : "提交")
                        .font(.system(size: 16)).foregroundColor(.white)
                }
                .frame(maxWidth: .infinity).frame(height: 30)
                .background(C.blue).cornerRadius(3)
            }
            .disabled(busy || photos.isEmpty)
            .padding(10)

            Spacer()
        }
        .background(C.bg)
        .navigationBarHidden(true)
    }

    private func submit() async {
        guard !busy, !recordId.isEmpty, !photos.isEmpty else { return }
        busy = true
        defer { busy = false }
        uploadError = nil
        do {
            let selected = photos
            let images = try await UIImage.uploadJPEGs(selected, quality: 0.72)
            let timestamp = Int(Date().timeIntervalSince1970)
            let files = images.enumerated().map { index, data in
                Net.UploadFile(field: "filelist", filename: "IMG_\(timestamp)_\(index).jpg",
                               mime: "image/jpeg", data: data)
            }
            let raw = try await Net.shared.upload(
                "SIPAIIS_Base/base/updateFile.do",
                fields: ["masterId": recordId, "tbName": "TB_TimeEfficiency_PatrolRecord_file",
                         "nameSpace": "patrolrecordfile"],
                files: files)
            guard Net.isOK(raw) else {
                uploadError = "上传未获确认：" + Net.message(raw)
                return
            }
            app.show("图片已补充 ✓")
            dismiss()
        } catch {
            uploadError = error.localizedDescription
        }
    }
}

/// 120dp 高的图片网格（对应 GridView）
struct PhotoGrid: View {
    private enum Source: String, Identifiable {
        case camera, library
        var id: String { rawValue }
    }

    @Binding var photos: [UIImage]
    @State private var chooseSource = false
    @State private var photoSource: Source?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(photos.enumerated()), id: \.offset) { idx, img in
                    ZStack(alignment: .topTrailing) {
                        Image(uiImage: img).resizable().scaledToFill()
                            .frame(width: 100, height: 100).clipped().cornerRadius(4)
                        Button { photos.remove(at: idx) } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(.white)
                                .background(Circle().fill(Color.black.opacity(0.5)))
                        }
                        .buttonStyle(.plain)
                        .offset(x: 3, y: -3)
                    }
                }
                Button { chooseSource = true } label: {
                    Image(systemName: "camera.fill")
                        .font(.system(size: 24)).foregroundColor(C.blue)
                        .frame(width: 100, height: 100)
                        .background(Color.white).cornerRadius(4)
                        .overlay(RoundedRectangle(cornerRadius: 4)
                            .stroke(Color(hex: 0xE9E9E9), lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 8)
        }
        .confirmationDialog("添加图片", isPresented: $chooseSource) {
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button("拍照") { photoSource = .camera }
            }
            Button("从相册选择") { photoSource = .library }
        }
        .sheet(item: $photoSource) { source in
            CameraPicker(images: $photos, useCamera: source == .camera)
        }
    }
}


