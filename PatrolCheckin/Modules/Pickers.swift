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
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .adaptiveSearchField()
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
                    .softScrollEdges(.vertical)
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
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .adaptiveSearchField()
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
                    .softScrollEdges(.vertical)
                    .dismissKeyboardOnDrag()
                }

                if multiple {
                    Button {
                        onPick(users.filter { selected.contains($0.id) })
                        dismiss()
                    } label: {
                        Text("确定（\(selected.count)）")
                            .font(.body.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 34)
                    }
                    .adaptiveGlassButton(prominent: true, tint: C.bar)
                    .controlSize(.large)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color(uiColor: .systemGroupedBackground), ignoresSafeAreaEdges: .bottom)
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
        .background(C.bg.ignoresSafeArea(edges: .bottom))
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

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("点击下方添加或拍摄现场巡检照片", systemImage: "photo.on.rectangle.angled")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.secondary)

                        PhotoGrid(photos: $photos)
                            .frame(minHeight: 120)
                            .disabled(busy)
                    }
                    .padding(14)
                    .elevatedCard(cornerRadius: 16)

                    if let error = uploadError {
                        Text(error)
                            .font(.footnote)
                            .foregroundColor(.red)
                            .padding(.horizontal, 4)
                    }

                    Button {
                        Task { await submit() }
                    } label: {
                        HStack(spacing: 8) {
                            if busy { ProgressView().tint(.white) }
                            Text(busy ? "上传中…" : "提交照片")
                                .font(.body.weight(.semibold))
                        }
                        .frame(maxWidth: .infinity, minHeight: 34)
                    }
                    .adaptiveGlassButton(prominent: true, tint: C.bar)
                    .controlSize(.large)
                    .disabled(busy || photos.isEmpty)
                }
                .padding(14)
            }
            .softScrollEdges(.vertical)
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea(edges: .bottom))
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
            Haptics.success()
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
                            .frame(width: 100, height: 100)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        Button { photos.remove(at: idx) } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(.white)
                                .background(Circle().fill(Color.black.opacity(0.55)))
                                .padding(4)
                        }
                        .buttonStyle(.plain)
                    }
                }
                Button { chooseSource = true } label: {
                    Image(systemName: "camera.fill")
                        .font(.system(size: 24)).foregroundColor(C.blue)
                        .frame(width: 100, height: 100)
                        .background(
                            Color(uiColor: .secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(C.cardBorder, style: StrokeStyle(lineWidth: 1, dash: [4]))
                        )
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


