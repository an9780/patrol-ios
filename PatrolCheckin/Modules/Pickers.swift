import PhotosUI
import SwiftUI
import UIKit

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
                    VStack(spacing: 10) {
                        EmptyHint(text: error ?? "没有人员")
                        if error != nil {
                            Button("重试") { Task { await load() } }
                                .buttonStyle(.bordered)
                        }
                    }
                    Spacer()
                } else {
                    List {
                        if let error {
                            HStack {
                                Text(error).font(.footnote).foregroundColor(.red)
                                Spacer()
                                Button("重试") { Task { await load() } }.font(.footnote)
                            }
                            .listRowBackground(Color.clear)
                        }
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
                            .listRowBackground(Color.clear)
                        }
                    }
                    .listStyle(.plain)
                    .hideScrollBackground()
                    .background(C.bg)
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
                    .background(C.bg, ignoresSafeAreaEdges: .bottom)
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
        let q = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        return q.isEmpty ? users : users.filter { $0.name.localizedCaseInsensitiveContains(q) }
    }

    private func load() async {
        loading = true
        error = nil
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_Base/user/getUsers.do", ["unitId": app.unit])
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

// MARK: - 巡检照片直传 & 多选相册选择器

enum PatrolPhotoUploader {
    @MainActor
    static func upload(_ photos: [UIImage], recordId: String) async throws {
        guard !recordId.isEmpty, !photos.isEmpty else { return }
        let images = try await UIImage.uploadJPEGs(photos, quality: 0.72)
        let timestamp = Int(Date().timeIntervalSince1970)
        let files = images.enumerated().map { index, data in
            Net.UploadFile(field: "filelist", filename: "IMG_\(timestamp)_\(index).jpg",
                           mime: "image/jpeg", data: data)
        }
        let raw = try await Net.shared.upload(
            "SIPAIIS_Base/base/updateFile.do",
            fields: ["masterId": recordId, "tbName": "TB_TimeEfficiency_PatrolRecord_file",
                     "nameSpace": "patrolrecordfile"],
            files: files,
            acceptsPlainSuccess: true)
        let dict = Net.dict(raw)
        let ok = Net.isOK(raw) || (raw as? String) == "suc" || Net.str(dict, "suc") == "1"
        guard ok else {
            throw APIError.message("上传未获确认：" + Net.message(raw, fallback: "请稍后重试"))
        }
    }
}

struct MultiPhotoLibraryPicker: UIViewControllerRepresentable {
    var selectionLimit: Int = 0
    let onPick: ([UIImage]) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = selectionLimit
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: PHPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let parent: MultiPhotoLibraryPicker
        init(parent: MultiPhotoLibraryPicker) { self.parent = parent }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            let providers = results.map(\.itemProvider).filter { $0.canLoadObject(ofClass: UIImage.self) }
            let onPick = parent.onPick
            parent.dismiss()
            guard !providers.isEmpty else { return }
            Task { @MainActor in
                var loaded: [UIImage] = []
                for provider in providers {
                    let image: UIImage? = await withCheckedContinuation { continuation in
                        _ = provider.loadObject(ofClass: UIImage.self) { object, _ in
                            continuation.resume(returning: object as? UIImage)
                        }
                    }
                    if let image {
                        let resized = await Task.detached(priority: .userInitiated) {
                            image.resized(maxSide: 1600)
                        }.value
                        loaded.append(resized)
                    }
                }
                if !loaded.isEmpty {
                    onPick(loaded)
                }
            }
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
    @State private var photoSource: Source?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(photos.enumerated()), id: \.offset) { idx, img in
                    ZStack(alignment: .topTrailing) {
                        Image(uiImage: img).resizable().scaledToFill()
                            .frame(width: 100, height: 100)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        Button {
                            if photos.indices.contains(idx) { photos.remove(at: idx) }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(.white)
                                .background(Circle().fill(Color.black.opacity(0.55)))
                                .padding(4)
                        }
                        .buttonStyle(.plain)
                    }
                }
                Menu {
                    if UIImagePickerController.isSourceTypeAvailable(.camera) {
                        Button {
                            photoSource = .camera
                        } label: {
                            Label("拍照", systemImage: "camera")
                        }
                    }
                    Button {
                        photoSource = .library
                    } label: {
                        Label("从相册选择", systemImage: "photo.on.rectangle")
                    }
                } label: {
                    Image(systemName: "camera.fill")
                        .font(.system(size: 24)).foregroundColor(C.blue)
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
            }
            .padding(.horizontal, 8)
        }
        .sheet(item: $photoSource) { source in
            if source == .camera {
                CameraPicker(images: $photos, useCamera: true)
            } else {
                MultiPhotoLibraryPicker { picked in
                    photos.append(contentsOf: picked)
                }
            }
        }
    }
}


