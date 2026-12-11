import CoreImage
import CoreImage.CIFilterBuiltins
import CryptoKit
import Photos
import PhotosUI
import SwiftUI
import UIKit

// MARK: - 上传照片草稿模型（带精确指纹防重 & 缓存 JPEG）

struct UploadPhotoDraft: Identifiable {
    let id: UUID
    let assetID: String?
    var image: UIImage
    var jpegData: Data?
    var fingerprint: String?
    var isEdited: Bool

    init(id: UUID = UUID(),
         assetID: String? = nil,
         image: UIImage,
         jpegData: Data? = nil,
         fingerprint: String? = nil,
         isEdited: Bool = false) {
        self.id = id
        self.assetID = assetID
        self.image = image
        self.jpegData = jpegData
        self.fingerprint = fingerprint
        self.isEdited = isEdited
    }

    static func make(from rawImage: UIImage,
                     id: UUID = UUID(),
                     assetID: String? = nil,
                     quality: CGFloat = 0.75,
                     isEdited: Bool = false) async -> UploadPhotoDraft {
        await Task.detached(priority: .userInitiated) {
            let normalized = rawImage.normalizedUpForEditing(maxSide: 1600)
            let data = normalized.jpegData(compressionQuality: quality)
            let hash = data.map(Self.sha256Hex)
            return UploadPhotoDraft(
                id: id,
                assetID: assetID,
                image: normalized,
                jpegData: data,
                fingerprint: hash,
                isEdited: isEdited
            )
        }.value
    }

    nonisolated static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// 按 assetID + 精确字节指纹双重去重，返回 (去重后新增项, 跳过重复数)
    static func deduplicate(incoming: [UploadPhotoDraft],
                            existing: [UploadPhotoDraft]) -> (accepted: [UploadPhotoDraft], skipped: Int) {
        var seenAssets = Set(existing.compactMap(\.assetID).filter { !$0.isEmpty })
        var seenHashes = Set(existing.compactMap(\.fingerprint).filter { !$0.isEmpty })
        var accepted: [UploadPhotoDraft] = []
        var skipped = 0
        for item in incoming {
            if let aid = item.assetID, !aid.isEmpty {
                if seenAssets.contains(aid) {
                    skipped += 1
                    continue
                }
            }
            if let fp = item.fingerprint, !fp.isEmpty {
                if seenHashes.contains(fp) {
                    skipped += 1
                    continue
                }
            }
            if let aid = item.assetID, !aid.isEmpty { seenAssets.insert(aid) }
            if let fp = item.fingerprint, !fp.isEmpty { seenHashes.insert(fp) }
            accepted.append(item)
        }
        return (accepted, skipped)
    }
}

extension UIImage {
    /// 统一修正 iPhone 相机 EXIF 方向与 @2x/@3x scale，并按真实像素长边限制到 maxSide
    nonisolated func normalizedUpForEditing(maxSide: CGFloat) -> UIImage {
        let pixelW = size.width * scale
        let pixelH = size.height * scale
        guard pixelW > 0, pixelH > 0 else { return self }
        let longest = max(pixelW, pixelH)
        let ratio = longest > maxSide ? (maxSide / longest) : 1.0
        let targetSize = CGSize(width: max(1, (pixelW * ratio).rounded()),
                                height: max(1, (pixelH * ratio).rounded()))
        if imageOrientation == .up, scale == 1, ratio >= 0.999 {
            return self
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: targetSize, format: format).image { _ in
            draw(in: CGRect(origin: .zero, size: targetSize))
        }
    }

    /// 顺时针旋转 90°（始终保持 orientation == .up, scale == 1）
    nonisolated func rotated90Clockwise() -> UIImage {
        let base = normalizedUpForEditing(maxSide: 2048)
        let newSize = CGSize(width: base.size.height, height: base.size.width)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: newSize, format: format).image { ctx in
            ctx.cgContext.translateBy(x: newSize.width / 2, y: newSize.height / 2)
            ctx.cgContext.rotate(by: .pi / 2)
            base.draw(in: CGRect(x: -base.size.width / 2, y: -base.size.height / 2,
                                 width: base.size.width, height: base.size.height))
        }
    }

    /// 按归一化矩形 (0...1) 裁剪（保持 orientation == .up, scale == 1）
    nonisolated func cropped(normalizedRect: CGRect) -> UIImage {
        let base = normalizedUpForEditing(maxSide: 2048)
        guard let cg = base.cgImage else { return base }
        let w = CGFloat(cg.width)
        let h = CGFloat(cg.height)
        let clampedX = max(0, min(0.95, normalizedRect.minX))
        let clampedY = max(0, min(0.95, normalizedRect.minY))
        let clampedW = max(0.05, min(1.0 - clampedX, normalizedRect.width))
        let clampedH = max(0.05, min(1.0 - clampedY, normalizedRect.height))
        let pixelRect = CGRect(
            x: (clampedX * w).rounded(),
            y: (clampedY * h).rounded(),
            width: max(1, (clampedW * w).rounded()),
            height: max(1, (clampedH * h).rounded())
        )
        guard let croppedCG = cg.cropping(to: pixelRect) else { return base }
        return UIImage(cgImage: croppedCG, scale: 1, orientation: .up)
    }

    private static let sharedMosaicCIContext = CIContext(options: [.useSoftwareRenderer: false])

    /// 生成马赛克像素化整图（供画笔遮罩复用）
    nonisolated func pixelatedForMosaic() -> UIImage {
        let base = normalizedUpForEditing(maxSide: 1600)
        guard let cg = base.cgImage else { return base }
        let ciInput = CIImage(cgImage: cg)
        let filter = CIFilter.pixellate()
        filter.inputImage = ciInput
        let blockSize = max(14, Float(min(cg.width, cg.height)) / 32.0)
        filter.scale = blockSize
        filter.center = CGPoint(x: CGFloat(cg.width) / 2, y: CGFloat(cg.height) / 2)
        guard let output = filter.outputImage?.cropped(to: ciInput.extent) else { return base }
        guard let outCG = Self.sharedMosaicCIContext.createCGImage(output, from: ciInput.extent) else { return base }
        return UIImage(cgImage: outCG, scale: 1, orientation: .up)
    }
}

// MARK: - 微信风格相册多选器（秒关防连点 + 按点选顺序编号 1,2,3… + 防重指纹）

struct OrderedPhotoLibraryPicker: UIViewControllerRepresentable {
    var selectionLimit: Int = 0
    var quality: CGFloat = 0.75
    var onStartImport: (Int) -> Void = { _ in }
    let onComplete: ([UploadPhotoDraft]) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.filter = .images
        config.selectionLimit = selectionLimit
        config.selection = .ordered
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: PHPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let parent: OrderedPhotoLibraryPicker
        private var didFinish = false

        init(parent: OrderedPhotoLibraryPicker) { self.parent = parent }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            // 一次性防重锁：绝对杜绝连点「添加」导致同一批照片被回调多次并重复追加
            guard !didFinish else { return }
            didFinish = true

            let items: [(assetID: String?, provider: NSItemProvider)] = results.compactMap { result in
                guard result.itemProvider.canLoadObject(ofClass: UIImage.self) else { return nil }
                return (result.assetIdentifier, result.itemProvider)
            }
            let quality = parent.quality
            let onStart = parent.onStartImport
            let onComplete = parent.onComplete

            // 第一时间关闭相册面板，手感与微信一致，零卡顿、无法连点
            parent.dismiss()

            guard !items.isEmpty else {
                Task { @MainActor in onComplete([]) }
                return
            }

            Task { @MainActor in
                onStart(items.count)
                var drafts: [UploadPhotoDraft] = []
                drafts.reserveCapacity(items.count)
                for entry in items {
                    let loadedImage: UIImage? = await withCheckedContinuation { continuation in
                        _ = entry.provider.loadObject(ofClass: UIImage.self) { object, _ in
                            continuation.resume(returning: object as? UIImage)
                        }
                    }
                    if let loadedImage {
                        let draft = await UploadPhotoDraft.make(
                            from: loadedImage,
                            assetID: entry.assetID,
                            quality: quality
                        )
                        drafts.append(draft)
                    }
                }
                // 批次内再次兜底去重
                let deduped = UploadPhotoDraft.deduplicate(incoming: drafts, existing: [])
                onComplete(deduped.accepted)
            }
        }
    }
}

// MARK: - 微信风格单张相机拍摄器（秒关防连点 + 规范方向 + 指纹）

struct SingleCameraDraftPicker: UIViewControllerRepresentable {
    var quality: CGFloat = 0.75
    var onStartImport: () -> Void = {}
    let onComplete: (UploadPhotoDraft?) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = UIImagePickerController.isSourceTypeAvailable(.camera) ? .camera : .photoLibrary
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: SingleCameraDraftPicker
        private var didFinish = false

        init(parent: SingleCameraDraftPicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            guard !didFinish else { return }
            didFinish = true
            let raw = info[.originalImage] as? UIImage
            let quality = parent.quality
            let onStart = parent.onStartImport
            let onComplete = parent.onComplete
            parent.dismiss()
            guard let raw else {
                Task { @MainActor in onComplete(nil) }
                return
            }
            Task { @MainActor in
                onStart()
                let draft = await UploadPhotoDraft.make(from: raw, assetID: nil, quality: quality)
                onComplete(draft)
            }
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            guard !didFinish else { return }
            didFinish = true
            let onComplete = parent.onComplete
            parent.dismiss()
            Task { @MainActor in onComplete(nil) }
        }
    }
}

// MARK: - 微信风格选图预览页（全屏左右滑 + 左下角「编辑」 + 右下角绿色「使用/完成」）

struct WeChatPhotoReviewSheet: View {
    enum Mode {
        /// 刚选完照片：点右下角「确定」后才加入表单，点左上角取消丢弃
        case confirmBatch
        /// 已加入表单的照片预览：实时编辑写回，点右下角「完成」关闭
        case browseExisting
    }

    let mode: Mode
    @State private var drafts: [UploadPhotoDraft]
    @State private var currentIndex: Int
    let lockedIDs: Set<UUID>
    let confirmTitle: String
    let onUpdate: (([UploadPhotoDraft]) -> Void)?
    let onConfirm: ([UploadPhotoDraft]) -> Void
    let onCancel: () -> Void

    @State private var editingIndex: Int?
    @State private var savingEdit = false

    private let wechatGreen = Color(red: 7 / 255, green: 193 / 255, blue: 96 / 255)

    init(mode: Mode,
         drafts: [UploadPhotoDraft],
         initialIndex: Int = 0,
         lockedIDs: Set<UUID> = [],
         confirmTitle: String? = nil,
         onUpdate: (([UploadPhotoDraft]) -> Void)? = nil,
         onConfirm: @escaping ([UploadPhotoDraft]) -> Void,
         onCancel: @escaping () -> Void) {
        self.mode = mode
        _drafts = State(initialValue: drafts)
        let clamped = drafts.isEmpty ? 0 : max(0, min(initialIndex, drafts.count - 1))
        _currentIndex = State(initialValue: clamped)
        self.lockedIDs = lockedIDs
        self.confirmTitle = confirmTitle ?? (mode == .confirmBatch ? "使用" : "完成")
        self.onUpdate = onUpdate
        self.onConfirm = onConfirm
        self.onCancel = onCancel
    }

    private var currentDraft: UploadPhotoDraft? {
        guard drafts.indices.contains(currentIndex) else { return nil }
        return drafts[currentIndex]
    }

    private var isCurrentLocked: Bool {
        guard let current = currentDraft else { return true }
        return lockedIDs.contains(current.id)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if drafts.isEmpty {
                VStack(spacing: 14) {
                    Text("没有待选照片")
                        .foregroundColor(.white.opacity(0.7))
                    Button("返回") { onCancel() }
                        .foregroundColor(.white)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                        .background(Color.white.opacity(0.16), in: Capsule())
                }
            } else {
                TabView(selection: $currentIndex) {
                    ForEach(Array(drafts.enumerated()), id: \.element.id) { index, item in
                        ReviewZoomablePhoto(image: item.image)
                            .tag(index)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .ignoresSafeArea()
            }

            VStack(spacing: 0) {
                topBar
                Spacer()
                bottomBar
            }

            if savingEdit {
                Color.black.opacity(0.35).ignoresSafeArea()
                ProgressView("正在保存编辑…")
                    .tint(.white)
                    .foregroundColor(.white)
                    .padding(18)
                    .background(Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
        .statusBarHidden(false)
        .fullScreenCover(isPresented: Binding(
            get: { editingIndex != nil },
            set: { if !$0 { editingIndex = nil } }
        )) {
            if let idx = editingIndex, drafts.indices.contains(idx) {
                WeChatPhotoEditorView(
                    sourceImage: drafts[idx].image,
                    onCancel: { editingIndex = nil },
                    onFinish: { editedImage in
                        editingIndex = nil
                        Task {
                            savingEdit = true
                            let original = drafts[idx]
                            let updated = await UploadPhotoDraft.make(
                                from: editedImage,
                                id: original.id,
                                assetID: original.assetID,
                                isEdited: true
                            )
                            if drafts.indices.contains(idx) {
                                drafts[idx] = updated
                            }
                            savingEdit = false
                            if mode == .browseExisting {
                                onUpdate?(drafts)
                            }
                        }
                    }
                )
            }
        }
    }

    private var topBar: some View {
        HStack {
            Button {
                Haptics.selection()
                if mode == .browseExisting {
                    onConfirm(drafts)
                } else {
                    onCancel()
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 17, weight: .semibold))
                    if mode == .confirmBatch {
                        Text("取消").font(.system(size: 16))
                    }
                }
                .foregroundColor(.white)
                .frame(minWidth: 44, minHeight: 44, alignment: .leading)
            }
            .buttonStyle(.plain)

            Spacer()

            if !drafts.isEmpty {
                Text("\(currentIndex + 1) / \(drafts.count)")
                    .font(.system(size: 16, weight: .semibold))
                    .monospacedDigit()
                    .foregroundColor(.white)
            }

            Spacer()

            if let current = currentDraft, !lockedIDs.contains(current.id) {
                Button {
                    Haptics.selection()
                    removeCurrentPhoto()
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundColor(.white.opacity(0.92))
                        .frame(width: 44, height: 44, alignment: .trailing)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("移除这张照片")
            } else {
                Color.clear.frame(width: 44, height: 44)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(
            LinearGradient(
                colors: [Color.black.opacity(0.72), Color.black.opacity(0.0)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .top)
        )
    }

    private var bottomBar: some View {
        VStack(spacing: 10) {
            if drafts.count > 1 {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(Array(drafts.enumerated()), id: \.element.id) { idx, item in
                                Button {
                                    withAnimation(.easeInOut(duration: 0.18)) {
                                        currentIndex = idx
                                    }
                                } label: {
                                    ZStack(alignment: .bottomTrailing) {
                                        Image(uiImage: item.image)
                                            .resizable()
                                            .scaledToFill()
                                            .frame(width: 48, height: 48)
                                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                                    .stroke(idx == currentIndex ? wechatGreen : Color.white.opacity(0.22),
                                                            lineWidth: idx == currentIndex ? 2.2 : 0.8)
                                            )
                                        if item.isEdited {
                                            Image(systemName: "pencil.circle.fill")
                                                .font(.system(size: 13))
                                                .foregroundColor(wechatGreen)
                                                .background(Circle().fill(Color.black.opacity(0.8)))
                                                .padding(2)
                                        }
                                    }
                                }
                                .buttonStyle(.plain)
                                .id(item.id)
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                    .onChange(of: currentIndex) { newIdx in
                        if drafts.indices.contains(newIdx) {
                            withAnimation(.easeOut(duration: 0.2)) {
                                proxy.scrollTo(drafts[newIdx].id, anchor: .center)
                            }
                        }
                    }
                }
            }

            HStack(spacing: 12) {
                // 左下角：微信风格「编辑」胶囊按钮
                if !drafts.isEmpty && !isCurrentLocked {
                    Button {
                        Haptics.selection()
                        editingIndex = currentIndex
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 13, weight: .semibold))
                            Text("编辑")
                                .font(.system(size: 15, weight: .medium))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(Color.white.opacity(0.18), in: Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(0.2), lineWidth: 0.7))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("编辑照片")
                } else if isCurrentLocked {
                    Label("已上传不可编辑", systemImage: "checkmark.seal.fill")
                        .font(.caption.weight(.medium))
                        .foregroundColor(.white.opacity(0.75))
                }

                Spacer()

                if let current = currentDraft, current.isEdited {
                    Text("已编辑")
                        .font(.caption.weight(.medium))
                        .foregroundColor(wechatGreen)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(wechatGreen.opacity(0.16), in: Capsule())
                }

                Spacer()

                // 右下角：微信绿确认按钮
                Button {
                    Haptics.success()
                    onConfirm(drafts)
                } label: {
                    let countLabel = mode == .confirmBatch && !drafts.isEmpty
                        ? "\(confirmTitle)(\(drafts.count))"
                        : confirmTitle
                    Text(countLabel)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 9)
                        .background(
                            (drafts.isEmpty && mode == .confirmBatch ? Color.gray : wechatGreen),
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)
                .disabled(drafts.isEmpty && mode == .confirmBatch)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
        }
        .padding(.top, 12)
        .background(
            LinearGradient(
                colors: [Color.black.opacity(0.0), Color.black.opacity(0.84)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .bottom)
        )
    }

    private func removeCurrentPhoto() {
        guard drafts.indices.contains(currentIndex) else { return }
        drafts.remove(at: currentIndex)
        if drafts.isEmpty {
            if mode == .browseExisting {
                onConfirm([])
            } else {
                onCancel()
            }
        } else {
            currentIndex = min(currentIndex, drafts.count - 1)
            if mode == .browseExisting {
                onUpdate?(drafts)
            }
        }
    }
}

private struct ReviewZoomablePhoto: View {
    let image: UIImage
    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0

    var body: some View {
        GeometryReader { geo in
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(width: geo.size.width, height: geo.size.height)
                .scaleEffect(scale)
                .gesture(
                    MagnificationGesture()
                        .onChanged { value in
                            scale = max(1.0, min(4.0, lastScale * value))
                        }
                        .onEnded { _ in
                            lastScale = scale
                        }
                )
                .onTapGesture(count: 2) {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                        if scale > 1.05 {
                            scale = 1.0
                            lastScale = 1.0
                        } else {
                            scale = 2.4
                            lastScale = 2.4
                        }
                    }
                }
        }
    }
}

// MARK: - 微信风格全功能图片编辑器（画笔 / 箭头标框 / 文字标签 / 裁剪旋转 / 马赛克 / 撤销重做）

struct WeChatPhotoEditorView: View {
    enum Tool: Equatable {
        case none
        case brush
        case shape
        case text
        case crop
        case mosaic
    }

    enum ShapeKind: String, CaseIterable {
        case arrow = "箭头"
        case rect = "方框"
    }

    private struct BrushStroke: Identifiable {
        let id = UUID()
        var points: [CGPoint] // 归一化 0...1
        var color: UIColor
        var widthRatio: CGFloat
        var isMosaic: Bool
    }

    private struct ShapeItem: Identifiable {
        let id = UUID()
        var kind: ShapeKind
        var start: CGPoint // 归一化 0...1
        var end: CGPoint
        var color: UIColor
        var widthRatio: CGFloat
    }

    private struct TextItem: Identifiable {
        let id = UUID()
        var text: String
        var position: CGPoint // 归一化 0...1
        var scale: CGFloat = 1.0
        var color: UIColor
        var hasBackground: Bool
    }

    private struct EditorSnapshot {
        var baseImage: UIImage
        var strokes: [BrushStroke]
        var shapes: [ShapeItem]
        var texts: [TextItem]
    }

    let sourceImage: UIImage
    let onCancel: () -> Void
    let onFinish: (UIImage) -> Void

    private let wechatGreen = Color(red: 7 / 255, green: 193 / 255, blue: 96 / 255)
    private let palette: [UIColor] = [
        .white,
        UIColor(red: 0.12, green: 0.12, blue: 0.13, alpha: 1),
        UIColor(red: 1.0, green: 0.23, blue: 0.19, alpha: 1),    // 红
        UIColor(red: 1.0, green: 0.80, blue: 0.0, alpha: 1),     // 黄
        UIColor(red: 0.03, green: 0.76, blue: 0.38, alpha: 1),   // 微信绿
        UIColor(red: 0.04, green: 0.52, blue: 1.0, alpha: 1),    // 蓝
        UIColor(red: 0.69, green: 0.32, blue: 0.87, alpha: 1)    // 紫
    ]
    private let quickWaterChips = [
        "1分钟", "2分钟", "3分钟", "4分钟", "5分钟",
        "10分钟", "15分钟", "30分钟", "SV120", "药剂投加", "正常", "异常"
    ]

    @State private var baseImage: UIImage
    @State private var mosaicBaseImage: UIImage?
    @State private var strokes: [BrushStroke] = []
    @State private var shapes: [ShapeItem] = []
    @State private var texts: [TextItem] = []

    @State private var undoStack: [EditorSnapshot] = []
    @State private var redoStack: [EditorSnapshot] = []

    @State private var activeTool: Tool = .brush
    @State private var selectedColorIndex: Int = 2 // 默认红色，标注最醒目
    @State private var brushSizeLevel: Int = 1     // 0 细, 1 中, 2 粗
    @State private var shapeKind: ShapeKind = .arrow

    // 绘制中临时态
    @State private var activeStroke: BrushStroke?
    @State private var activeShape: ShapeItem?

    // 文字标注态
    @State private var selectedTextID: UUID?
    @State private var textDragOrigin: CGPoint?
    @State private var textPinchBaseScale: CGFloat?
    @State private var showTextInput = false
    @State private var editingTextID: UUID?
    @State private var draftText = ""
    @State private var draftTextColorIndex = 2
    @State private var draftTextHasBg = true
    @FocusState private var textFieldFocused: Bool

    // 裁剪旋转态
    @State private var cropWorkingImage: UIImage?
    @State private var cropRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    @State private var cropDragStartRect: CGRect?
    @State private var activeCropHandle: CropHandle?

    @State private var exporting = false

    private enum CropHandle {
        case topLeft, topRight, bottomLeft, bottomRight
        case top, bottom, left, right
        case move
    }

    init(sourceImage: UIImage,
         onCancel: @escaping () -> Void,
         onFinish: @escaping (UIImage) -> Void) {
        self.sourceImage = sourceImage
        self.onCancel = onCancel
        self.onFinish = onFinish
        _baseImage = State(initialValue: sourceImage.normalizedUpForEditing(maxSide: 1600))
    }

    private var selectedColor: UIColor {
        palette.indices.contains(selectedColorIndex) ? palette[selectedColorIndex] : .systemRed
    }

    private var currentBrushWidthRatio: CGFloat {
        switch brushSizeLevel {
        case 0: return 0.007
        case 2: return 0.022
        default: return 0.013
        }
    }

    private var hasAnyEdits: Bool {
        !undoStack.isEmpty || !strokes.isEmpty || !shapes.isEmpty || !texts.isEmpty
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 0) {
                if activeTool == .crop {
                    cropModeCanvas
                    cropBottomBar
                } else {
                    editorTopBar
                    editorCanvas
                    editorBottomPanel
                }
            }

            if showTextInput {
                textInputOverlay
                    .transition(.opacity)
            }

            if exporting {
                Color.black.opacity(0.4).ignoresSafeArea()
                ProgressView("正在生成图片…")
                    .tint(.white)
                    .foregroundColor(.white)
                    .padding(18)
                    .background(Color.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
        .task(id: ObjectIdentifier(baseImage)) {
            let current = baseImage
            let pix = await Task.detached(priority: .userInitiated) {
                current.pixelatedForMosaic()
            }.value
            mosaicBaseImage = pix
        }
    }

    // MARK: - 顶部栏（取消 / 撤销 / 重做）

    private var editorTopBar: some View {
        HStack {
            Button {
                Haptics.selection()
                onCancel()
            } label: {
                Text("取消")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundColor(.white)
                    .frame(minWidth: 48, minHeight: 44, alignment: .leading)
            }
            .buttonStyle(.plain)

            Spacer()

            HStack(spacing: 18) {
                Button {
                    Haptics.selection()
                    undo()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundColor(undoStack.isEmpty ? .white.opacity(0.28) : .white)
                        .frame(width: 36, height: 44)
                }
                .buttonStyle(.plain)
                .disabled(undoStack.isEmpty)
                .accessibilityLabel("撤销")

                Button {
                    Haptics.selection()
                    redo()
                } label: {
                    Image(systemName: "arrow.uturn.forward")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundColor(redoStack.isEmpty ? .white.opacity(0.28) : .white)
                        .frame(width: 36, height: 44)
                }
                .buttonStyle(.plain)
                .disabled(redoStack.isEmpty)
                .accessibilityLabel("重做")
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
    }

    // MARK: - 中央主画布（涂鸦 + 马赛克 + 箭头/方框 + 文字标注）

    private var editorCanvas: some View {
        GeometryReader { geo in
            let frame = aspectFitRect(imageSize: baseImage.size, in: geo.size, inset: 8)
            ZStack(alignment: .topLeading) {
                // 1) 原图
                Image(uiImage: baseImage)
                    .resizable()
                    .frame(width: frame.width, height: frame.height)
                    .position(x: frame.midX, y: frame.midY)

                // 2) 实时马赛克 + 画笔 + 箭头/方框矢量层
                Canvas { context, _ in
                    let minSide = min(frame.width, frame.height)
                    let allStrokes = strokes + (activeStroke.map { [$0] } ?? [])
                    let mosaicStrokes = allStrokes.filter(\.isMosaic)
                    let paintStrokes = allStrokes.filter { !$0.isMosaic }

                    // 2a) 马赛克层（Metal 120fps sourceAtop 遮罩）
                    if !mosaicStrokes.isEmpty, let mosaicImg = mosaicBaseImage {
                        let resolved = context.resolve(Image(uiImage: mosaicImg))
                        context.drawLayer { layer in
                            for stroke in mosaicStrokes {
                                let path = smoothedPath(points: stroke.points, in: frame)
                                let width = max(10, stroke.widthRatio * minSide * 2.2)
                                if stroke.points.count <= 1, let first = stroke.points.first {
                                    let p = denormalize(first, in: frame)
                                    let dot = Path(ellipseIn: CGRect(x: p.x - width / 2, y: p.y - width / 2,
                                                                     width: width, height: width))
                                    layer.fill(dot, with: .color(.white))
                                } else {
                                    layer.stroke(path, with: .color(.white),
                                                 style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
                                }
                            }
                            layer.blendMode = .sourceAtop
                            layer.draw(resolved, in: frame)
                        }
                    }

                    // 2b) 画笔涂鸦层
                    for stroke in paintStrokes {
                        let path = smoothedPath(points: stroke.points, in: frame)
                        let width = max(2, stroke.widthRatio * minSide)
                        let col = Color(uiColor: stroke.color)
                        if stroke.points.count <= 1, let first = stroke.points.first {
                            let p = denormalize(first, in: frame)
                            let dot = Path(ellipseIn: CGRect(x: p.x - width / 2, y: p.y - width / 2,
                                                             width: width, height: width))
                            context.fill(dot, with: .color(col))
                        } else {
                            context.stroke(path, with: .color(col),
                                           style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
                        }
                    }

                    // 2c) 箭头 / 标框层
                    let allShapes = shapes + (activeShape.map { [$0] } ?? [])
                    for shape in allShapes {
                        drawShape(shape, in: frame, minSide: minSide, context: &context)
                    }
                }
                .allowsHitTesting(false)

                // 3) 可拖拽 / 缩放 / 再次编辑的文字标注层
                ForEach(texts) { item in
                    textAnnotationView(item, in: frame)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .contentShape(Rectangle())
            .gesture(canvasGesture(in: frame))
            .onTapGesture {
                if selectedTextID != nil {
                    selectedTextID = nil
                }
            }
        }
        .clipped()
    }

    private func canvasGesture(in frame: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                guard activeTool == .brush || activeTool == .mosaic || activeTool == .shape else { return }
                let norm = normalize(value.location, in: frame)
                switch activeTool {
                case .brush, .mosaic:
                    if activeStroke == nil {
                        selectedTextID = nil
                        activeStroke = BrushStroke(
                            points: [norm],
                            color: selectedColor,
                            widthRatio: currentBrushWidthRatio,
                            isMosaic: activeTool == .mosaic
                        )
                    } else if let last = activeStroke?.points.last {
                        let dx = norm.x - last.x
                        let dy = norm.y - last.y
                        if dx * dx + dy * dy >= 0.000004 {
                            activeStroke?.points.append(norm)
                        }
                    }
                case .shape:
                    if activeShape == nil {
                        selectedTextID = nil
                        activeShape = ShapeItem(
                            kind: shapeKind,
                            start: norm,
                            end: norm,
                            color: selectedColor,
                            widthRatio: currentBrushWidthRatio
                        )
                    } else {
                        activeShape?.end = norm
                    }
                default:
                    break
                }
            }
            .onEnded { _ in
                if let finished = activeStroke {
                    pushUndoSnapshot()
                    strokes.append(finished)
                    activeStroke = nil
                }
                if let finished = activeShape {
                    let dx = finished.end.x - finished.start.x
                    let dy = finished.end.y - finished.start.y
                    if hypot(dx, dy) > 0.015 {
                        pushUndoSnapshot()
                        shapes.append(finished)
                    }
                    activeShape = nil
                }
            }
    }

    @ViewBuilder
    private func textAnnotationView(_ item: TextItem, in frame: CGRect) -> some View {
        let minSide = min(frame.width, frame.height)
        let fontSize = max(14, minSide * 0.052 * item.scale)
        let pos = denormalize(item.position, in: frame)
        let isSelected = selectedTextID == item.id
        let isDarkText = isLightColor(item.color) && item.hasBackground

        ZStack(alignment: .topTrailing) {
            Text(item.text)
                .font(.system(size: fontSize, weight: .bold))
                .foregroundColor(item.hasBackground ? (isDarkText ? .black : .white) : Color(uiColor: item.color))
                .multilineTextAlignment(.center)
                .padding(.horizontal, item.hasBackground ? max(10, fontSize * 0.45) : 6)
                .padding(.vertical, item.hasBackground ? max(5, fontSize * 0.24) : 4)
                .background {
                    if item.hasBackground {
                        RoundedRectangle(cornerRadius: max(6, fontSize * 0.28), style: .continuous)
                            .fill(Color(uiColor: item.color))
                    }
                }
                .shadow(color: item.hasBackground ? .clear : Color.black.opacity(0.75), radius: 2.5, x: 0, y: 1)
                .overlay(
                    RoundedRectangle(cornerRadius: max(7, fontSize * 0.3), style: .continuous)
                        .stroke(Color.white.opacity(isSelected ? 0.95 : 0),
                                style: StrokeStyle(lineWidth: 1.4, dash: [5, 3]))
                )

            if isSelected {
                Button {
                    Haptics.selection()
                    pushUndoSnapshot()
                    texts.removeAll { $0.id == item.id }
                    selectedTextID = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 20))
                        .foregroundColor(.white)
                        .background(Circle().fill(Color.red))
                }
                .buttonStyle(.plain)
                .offset(x: 10, y: -10)
            }
        }
        .position(pos)
        .onTapGesture {
            if selectedTextID == item.id {
                openTextEditor(for: item)
            } else {
                selectedTextID = item.id
            }
        }
        .gesture(
            DragGesture()
                .onChanged { value in
                    selectedTextID = item.id
                    if textDragOrigin == nil {
                        pushUndoSnapshot()
                        textDragOrigin = item.position
                    }
                    guard let origin = textDragOrigin,
                          let idx = texts.firstIndex(where: { $0.id == item.id }) else { return }
                    let nx = origin.x + value.translation.width / max(1, frame.width)
                    let ny = origin.y + value.translation.height / max(1, frame.height)
                    texts[idx].position = CGPoint(x: max(0.05, min(0.95, nx)),
                                                  y: max(0.05, min(0.95, ny)))
                }
                .onEnded { _ in
                    textDragOrigin = nil
                }
        )
        .simultaneousGesture(
            MagnificationGesture()
                .onChanged { value in
                    selectedTextID = item.id
                    if textPinchBaseScale == nil {
                        pushUndoSnapshot()
                        textPinchBaseScale = item.scale
                    }
                    guard let base = textPinchBaseScale,
                          let idx = texts.firstIndex(where: { $0.id == item.id }) else { return }
                    texts[idx].scale = max(0.55, min(2.6, base * value))
                }
                .onEnded { _ in
                    textPinchBaseScale = nil
                }
        )
    }

    // MARK: - 底部工具栏（与微信图2一致：色板/粗细 + 5大工具图标 + 还原/完成）

    private var editorBottomPanel: some View {
        VStack(spacing: 12) {
            // 二级参数行（画笔/箭头方框：色板 + 粗细；马赛克：粗细）
            if activeTool == .brush || activeTool == .shape {
                HStack(spacing: 10) {
                    if activeTool == .shape {
                        HStack(spacing: 4) {
                            ForEach(ShapeKind.allCases, id: \.self) { kind in
                                Button {
                                    Haptics.selection()
                                    shapeKind = kind
                                } label: {
                                    Text(kind.rawValue)
                                        .font(.caption.weight(.semibold))
                                        .foregroundColor(shapeKind == kind ? .black : .white)
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 5)
                                        .background(shapeKind == kind ? Color.white : Color.white.opacity(0.16), in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 11) {
                            ForEach(Array(palette.enumerated()), id: \.offset) { idx, col in
                                Button {
                                    Haptics.selection()
                                    selectedColorIndex = idx
                                } label: {
                                    Circle()
                                        .fill(Color(uiColor: col))
                                        .frame(width: idx == selectedColorIndex ? 24 : 20,
                                               height: idx == selectedColorIndex ? 24 : 20)
                                        .overlay(
                                            Circle()
                                                .stroke(Color.white, lineWidth: idx == selectedColorIndex ? 2.5 : 1.0)
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 2)
                    }

                    thicknessToggleButton
                }
                .padding(.horizontal, 16)
            } else if activeTool == .mosaic {
                HStack(spacing: 14) {
                    Text("马赛克笔刷大小")
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.75))
                    Spacer()
                    ForEach([(0, "小"), (1, "中"), (2, "大")], id: \.0) { level, title in
                        Button {
                            Haptics.selection()
                            brushSizeLevel = level
                        } label: {
                            Text(title)
                                .font(.caption.weight(.semibold))
                                .foregroundColor(brushSizeLevel == level ? .black : .white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .background(brushSizeLevel == level ? Color.white : Color.white.opacity(0.16), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }

            // 5 个主工具图标（严格呼应微信编辑器底栏：画笔 / 箭头标框 / 文字T / 裁剪旋转 / 马赛克）
            HStack(spacing: 0) {
                toolIconButton(tool: .brush, icon: "pencil.tip", label: "画笔") {
                    activeTool = activeTool == .brush ? .none : .brush
                }
                toolIconButton(tool: .shape, icon: "arrow.up.right.square", label: "标注") {
                    activeTool = activeTool == .shape ? .none : .shape
                }
                toolIconButton(tool: .text, icon: "t.square", label: "文字") {
                    openNewTextEditor()
                }
                toolIconButton(tool: .crop, icon: "crop.rotate", label: "裁剪") {
                    enterCropMode()
                }
                toolIconButton(tool: .mosaic, icon: "checkerboard.rectangle", label: "马赛克") {
                    activeTool = activeTool == .mosaic ? .none : .mosaic
                }
            }
            .padding(.horizontal, 8)

            // 底行：左侧「还原原图」，右侧微信绿「完成」
            HStack {
                Button {
                    Haptics.selection()
                    resetAllEdits()
                } label: {
                    Text("还原原图")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(hasAnyEdits ? .white : .white.opacity(0.32))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color.white.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!hasAnyEdits)

                Spacer()

                Button {
                    Haptics.success()
                    exportAndFinish()
                } label: {
                    Text("完成")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 22)
                        .padding(.vertical, 9)
                        .background(wechatGreen, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(exporting)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
        }
        .padding(.top, 10)
        .background(Color.black.opacity(0.92).ignoresSafeArea(edges: .bottom))
    }

    private var thicknessToggleButton: some View {
        Button {
            Haptics.selection()
            brushSizeLevel = (brushSizeLevel + 1) % 3
        } label: {
            HStack(spacing: 4) {
                Circle()
                    .fill(Color.white)
                    .frame(width: CGFloat(5 + brushSizeLevel * 3), height: CGFloat(5 + brushSizeLevel * 3))
                Text(["细", "中", "粗"][brushSizeLevel])
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(.white)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Color.white.opacity(0.16), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func toolIconButton(tool: Tool, icon: String, label: String, action: @escaping () -> Void) -> some View {
        let isActive = activeTool == tool
        return Button {
            Haptics.selection()
            action()
        } label: {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 21, weight: .medium))
                Text(label)
                    .font(.system(size: 10, weight: .medium))
            }
            .foregroundColor(isActive ? wechatGreen : .white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
    }

    // MARK: - 裁剪 & 90° 旋转模式

    private var cropModeCanvas: some View {
        GeometryReader { geo in
            let working = cropWorkingImage ?? baseImage
            let frame = aspectFitRect(imageSize: working.size, in: geo.size, inset: 22)
            let box = CGRect(
                x: frame.minX + cropRect.minX * frame.width,
                y: frame.minY + cropRect.minY * frame.height,
                width: cropRect.width * frame.width,
                height: cropRect.height * frame.height
            )

            ZStack(alignment: .topLeading) {
                Image(uiImage: working)
                    .resizable()
                    .frame(width: frame.width, height: frame.height)
                    .position(x: frame.midX, y: frame.midY)

                // 裁剪框外暗色遮罩
                Path { path in
                    path.addRect(frame)
                    path.addRect(box)
                }
                .fill(Color.black.opacity(0.58), style: FillStyle(eoFill: true))
                .allowsHitTesting(false)

                // 九宫格参考线 + 白框 + 四角加粗 L 型手柄
                Path { path in
                    path.addRect(box)
                    for i in 1...2 {
                        let t = CGFloat(i) / 3.0
                        path.move(to: CGPoint(x: box.minX + box.width * t, y: box.minY))
                        path.addLine(to: CGPoint(x: box.minX + box.width * t, y: box.maxY))
                        path.move(to: CGPoint(x: box.minX, y: box.minY + box.height * t))
                        path.addLine(to: CGPoint(x: box.maxX, y: box.minY + box.height * t))
                    }
                }
                .stroke(Color.white.opacity(0.65), lineWidth: 0.9)
                .allowsHitTesting(false)

                cropCornerBrackets(box: box)
                    .stroke(Color.white, style: StrokeStyle(lineWidth: 3.2, lineCap: .square))
                    .allowsHitTesting(false)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if cropDragStartRect == nil {
                            cropDragStartRect = cropRect
                            activeCropHandle = detectCropHandle(at: value.startLocation, box: box)
                        }
                        guard let startRect = cropDragStartRect, let handle = activeCropHandle else { return }
                        let dx = value.translation.width / max(1, frame.width)
                        let dy = value.translation.height / max(1, frame.height)
                        cropRect = updatedCropRect(from: startRect, handle: handle, dx: dx, dy: dy)
                    }
                    .onEnded { _ in
                        cropDragStartRect = nil
                        activeCropHandle = nil
                    }
            )
        }
    }

    private func cropCornerBrackets(box: CGRect) -> Path {
        let len: CGFloat = min(22, min(box.width, box.height) * 0.35)
        var p = Path()
        // 左上
        p.move(to: CGPoint(x: box.minX, y: box.minY + len))
        p.addLine(to: CGPoint(x: box.minX, y: box.minY))
        p.addLine(to: CGPoint(x: box.minX + len, y: box.minY))
        // 右上
        p.move(to: CGPoint(x: box.maxX - len, y: box.minY))
        p.addLine(to: CGPoint(x: box.maxX, y: box.minY))
        p.addLine(to: CGPoint(x: box.maxX, y: box.minY + len))
        // 左下
        p.move(to: CGPoint(x: box.minX, y: box.maxY - len))
        p.addLine(to: CGPoint(x: box.minX, y: box.maxY))
        p.addLine(to: CGPoint(x: box.minX + len, y: box.maxY))
        // 右下
        p.move(to: CGPoint(x: box.maxX - len, y: box.maxY))
        p.addLine(to: CGPoint(x: box.maxX, y: box.maxY))
        p.addLine(to: CGPoint(x: box.maxX, y: box.maxY - len))
        return p
    }

    private func detectCropHandle(at point: CGPoint, box: CGRect) -> CropHandle {
        let cornerTol: CGFloat = 34
        let edgeTol: CGFloat = 24
        if hypot(point.x - box.minX, point.y - box.minY) <= cornerTol { return .topLeft }
        if hypot(point.x - box.maxX, point.y - box.minY) <= cornerTol { return .topRight }
        if hypot(point.x - box.minX, point.y - box.maxY) <= cornerTol { return .bottomLeft }
        if hypot(point.x - box.maxX, point.y - box.maxY) <= cornerTol { return .bottomRight }
        if abs(point.y - box.minY) <= edgeTol, point.x >= box.minX, point.x <= box.maxX { return .top }
        if abs(point.y - box.maxY) <= edgeTol, point.x >= box.minX, point.x <= box.maxX { return .bottom }
        if abs(point.x - box.minX) <= edgeTol, point.y >= box.minY, point.y <= box.maxY { return .left }
        if abs(point.x - box.maxX) <= edgeTol, point.y >= box.minY, point.y <= box.maxY { return .right }
        return .move
    }

    private func updatedCropRect(from r: CGRect, handle: CropHandle, dx: CGFloat, dy: CGFloat) -> CGRect {
        let minSpan: CGFloat = 0.14
        var minX = r.minX, minY = r.minY, maxX = r.maxX, maxY = r.maxY
        switch handle {
        case .topLeft:
            minX = max(0, min(maxX - minSpan, minX + dx))
            minY = max(0, min(maxY - minSpan, minY + dy))
        case .topRight:
            maxX = min(1, max(minX + minSpan, maxX + dx))
            minY = max(0, min(maxY - minSpan, minY + dy))
        case .bottomLeft:
            minX = max(0, min(maxX - minSpan, minX + dx))
            maxY = min(1, max(minY + minSpan, maxY + dy))
        case .bottomRight:
            maxX = min(1, max(minX + minSpan, maxX + dx))
            maxY = min(1, max(minY + minSpan, maxY + dy))
        case .top:
            minY = max(0, min(maxY - minSpan, minY + dy))
        case .bottom:
            maxY = min(1, max(minY + minSpan, maxY + dy))
        case .left:
            minX = max(0, min(maxX - minSpan, minX + dx))
        case .right:
            maxX = min(1, max(minX + minSpan, maxX + dx))
        case .move:
            let w = r.width, h = r.height
            let nx = max(0, min(1 - w, minX + dx))
            let ny = max(0, min(1 - h, minY + dy))
            return CGRect(x: nx, y: ny, width: w, height: h)
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private var cropBottomBar: some View {
        VStack(spacing: 14) {
            HStack(spacing: 28) {
                Button {
                    Haptics.selection()
                    if let working = cropWorkingImage {
                        cropWorkingImage = working.rotated90Clockwise()
                        cropRect = CGRect(x: 0, y: 0, width: 1, height: 1)
                    }
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: "rotate.right")
                            .font(.system(size: 20, weight: .medium))
                        Text("旋转90°")
                            .font(.caption2)
                    }
                    .foregroundColor(.white)
                }
                .buttonStyle(.plain)

                Button {
                    Haptics.selection()
                    cropWorkingImage = renderCompositeImage()
                    cropRect = CGRect(x: 0, y: 0, width: 1, height: 1)
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 20, weight: .medium))
                        Text("重置框")
                            .font(.caption2)
                    }
                    .foregroundColor(.white.opacity(0.85))
                }
                .buttonStyle(.plain)
            }

            HStack {
                Button {
                    Haptics.selection()
                    cropWorkingImage = nil
                    activeTool = .brush
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 48, height: 44)
                }
                .buttonStyle(.plain)

                Spacer()
                Text("拖动边角裁剪")
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.65))
                Spacer()

                Button {
                    Haptics.success()
                    commitCrop()
                } label: {
                    Image(systemName: "checkmark")
                        .font(.system(size: 19, weight: .bold))
                        .foregroundColor(wechatGreen)
                        .frame(width: 48, height: 44)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
        }
        .padding(.top, 12)
        .background(Color.black.opacity(0.95).ignoresSafeArea(edges: .bottom))
    }

    private func enterCropMode() {
        selectedTextID = nil
        cropWorkingImage = renderCompositeImage()
        cropRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        activeTool = .crop
    }

    private func commitCrop() {
        guard let working = cropWorkingImage else {
            activeTool = .brush
            return
        }
        pushUndoSnapshot()
        let cropped = working.cropped(normalizedRect: cropRect)
        baseImage = cropped
        strokes = []
        shapes = []
        texts = []
        selectedTextID = nil
        cropWorkingImage = nil
        activeTool = .brush
    }

    // MARK: - 微信风格文字输入浮层（含水务快捷标签一键填入）

    private var textInputOverlay: some View {
        let chosenColor = palette.indices.contains(draftTextColorIndex) ? palette[draftTextColorIndex] : .systemRed
        let darkFg = isLightColor(chosenColor) && draftTextHasBg
        return ZStack {
            Color.black.opacity(0.86).ignoresSafeArea()
            VStack(spacing: 0) {
                HStack {
                    Button("取消") {
                        textFieldFocused = false
                        showTextInput = false
                    }
                    .font(.system(size: 16))
                    .foregroundColor(.white)

                    Spacer()

                    Button {
                        commitTextInput()
                    } label: {
                        Text("完成")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 7)
                            .background(wechatGreen, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                Spacer()

                TextField("输入标注文字（可点下方快捷标签）", text: $draftText)
                    .font(.system(size: 24, weight: .bold))
                    .multilineTextAlignment(.center)
                    .foregroundColor(draftTextHasBg ? (darkFg ? .black : .white) : Color(uiColor: chosenColor))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background {
                        if draftTextHasBg {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color(uiColor: chosenColor))
                        }
                    }
                    .padding(.horizontal, 24)
                    .focused($textFieldFocused)
                    .submitLabel(.done)
                    .onSubmit { commitTextInput() }
                    .onAppear {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                            textFieldFocused = true
                        }
                    }

                Spacer()

                // 水务高频快捷标签（SV30 一键标注）
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(quickWaterChips, id: \.self) { chip in
                            Button {
                                Haptics.selection()
                                if draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    draftText = chip
                                } else {
                                    draftText += " " + chip
                                }
                            } label: {
                                Text(chip)
                                    .font(.caption.weight(.semibold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 6)
                                    .background(Color.white.opacity(0.16), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 16)
                }
                .padding(.bottom, 12)

                // 背景开关 + 颜色行
                HStack(spacing: 14) {
                    Button {
                        Haptics.selection()
                        draftTextHasBg.toggle()
                    } label: {
                        Image(systemName: draftTextHasBg ? "a.square.fill" : "a.square")
                            .font(.system(size: 24))
                            .foregroundColor(.white)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("切换文字底色")

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(Array(palette.enumerated()), id: \.offset) { idx, col in
                                Button {
                                    Haptics.selection()
                                    draftTextColorIndex = idx
                                } label: {
                                    Circle()
                                        .fill(Color(uiColor: col))
                                        .frame(width: idx == draftTextColorIndex ? 26 : 21,
                                               height: idx == draftTextColorIndex ? 26 : 21)
                                        .overlay(
                                            Circle().stroke(Color.white, lineWidth: idx == draftTextColorIndex ? 2.5 : 1)
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 18)
            }
        }
    }

    private func openNewTextEditor() {
        editingTextID = nil
        draftText = ""
        draftTextColorIndex = selectedColorIndex
        draftTextHasBg = true
        withAnimation(.easeInOut(duration: 0.16)) { showTextInput = true }
    }

    private func openTextEditor(for item: TextItem) {
        editingTextID = item.id
        draftText = item.text
        draftTextHasBg = item.hasBackground
        if let idx = palette.firstIndex(where: { $0 == item.color }) {
            draftTextColorIndex = idx
        }
        withAnimation(.easeInOut(duration: 0.16)) { showTextInput = true }
    }

    private func commitTextInput() {
        let clean = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        textFieldFocused = false
        showTextInput = false
        guard !clean.isEmpty else { return }
        let color = palette.indices.contains(draftTextColorIndex) ? palette[draftTextColorIndex] : .systemRed
        pushUndoSnapshot()
        if let id = editingTextID, let idx = texts.firstIndex(where: { $0.id == id }) {
            texts[idx].text = clean
            texts[idx].color = color
            texts[idx].hasBackground = draftTextHasBg
            selectedTextID = id
        } else {
            let newItem = TextItem(
                text: clean,
                position: CGPoint(x: 0.5, y: 0.48),
                scale: 1.0,
                color: color,
                hasBackground: draftTextHasBg
            )
            texts.append(newItem)
            selectedTextID = newItem.id
        }
        activeTool = .none
    }

    // MARK: - 撤销 / 重做 / 还原

    private func pushUndoSnapshot() {
        let snap = EditorSnapshot(baseImage: baseImage, strokes: strokes, shapes: shapes, texts: texts)
        undoStack.append(snap)
        if undoStack.count > 30 { undoStack.removeFirst() }
        redoStack.removeAll()
    }

    private func undo() {
        guard let prev = undoStack.popLast() else { return }
        redoStack.append(EditorSnapshot(baseImage: baseImage, strokes: strokes, shapes: shapes, texts: texts))
        baseImage = prev.baseImage
        strokes = prev.strokes
        shapes = prev.shapes
        texts = prev.texts
        selectedTextID = nil
    }

    private func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(EditorSnapshot(baseImage: baseImage, strokes: strokes, shapes: shapes, texts: texts))
        baseImage = next.baseImage
        strokes = next.strokes
        shapes = next.shapes
        texts = next.texts
        selectedTextID = nil
    }

    private func resetAllEdits() {
        pushUndoSnapshot()
        baseImage = sourceImage.normalizedUpForEditing(maxSide: 1600)
        strokes = []
        shapes = []
        texts = []
        selectedTextID = nil
    }

    // MARK: - 高清合成导出（与实时预览像素级一致）

    private func exportAndFinish() {
        guard !exporting else { return }
        selectedTextID = nil
        exporting = true
        let composite = renderCompositeImage()
        exporting = false
        onFinish(composite)
    }

    private func renderCompositeImage() -> UIImage {
        let img = baseImage
        let size = img.size
        guard size.width > 0, size.height > 0 else { return img }
        let fullRect = CGRect(origin: .zero, size: size)
        let minSide = min(size.width, size.height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false

        let mosaicStrokes = strokes.filter(\.isMosaic)
        let mosaicImg = mosaicStrokes.isEmpty ? nil : (mosaicBaseImage ?? img.pixelatedForMosaic())

        return UIGraphicsImageRenderer(size: size, format: format).image { rendererCtx in
            let cg = rendererCtx.cgContext
            img.draw(in: fullRect)

            // 1) 马赛克笔刷
            if let mosaicImg {
                for stroke in mosaicStrokes {
                    let width = max(12, stroke.widthRatio * minSide * 2.2)
                    cg.saveGState()
                    if stroke.points.count <= 1, let first = stroke.points.first {
                        let p = CGPoint(x: first.x * size.width, y: first.y * size.height)
                        cg.addEllipse(in: CGRect(x: p.x - width / 2, y: p.y - width / 2, width: width, height: width))
                        cg.clip()
                    } else {
                        let path = smoothedPath(points: stroke.points, in: fullRect)
                        cg.setLineCap(.round)
                        cg.setLineJoin(.round)
                        cg.setLineWidth(width)
                        cg.addPath(path.cgPath)
                        cg.replacePathWithStrokedPath()
                        cg.clip()
                    }
                    mosaicImg.draw(in: fullRect)
                    cg.restoreGState()
                }
            }

            // 2) 画笔涂鸦
            for stroke in strokes where !stroke.isMosaic {
                let width = max(3, stroke.widthRatio * minSide)
                cg.saveGState()
                cg.setStrokeColor(stroke.color.cgColor)
                cg.setFillColor(stroke.color.cgColor)
                cg.setLineCap(.round)
                cg.setLineJoin(.round)
                cg.setLineWidth(width)
                if stroke.points.count <= 1, let first = stroke.points.first {
                    let p = CGPoint(x: first.x * size.width, y: first.y * size.height)
                    cg.fillEllipse(in: CGRect(x: p.x - width / 2, y: p.y - width / 2, width: width, height: width))
                } else {
                    let path = smoothedPath(points: stroke.points, in: fullRect)
                    cg.addPath(path.cgPath)
                    cg.strokePath()
                }
                cg.restoreGState()
            }

            // 3) 箭头 / 方框标注
            for shape in shapes {
                let width = max(3, shape.widthRatio * minSide)
                let p1 = CGPoint(x: shape.start.x * size.width, y: shape.start.y * size.height)
                let p2 = CGPoint(x: shape.end.x * size.width, y: shape.end.y * size.height)
                cg.saveGState()
                cg.setStrokeColor(shape.color.cgColor)
                cg.setFillColor(shape.color.cgColor)
                cg.setLineCap(.round)
                cg.setLineJoin(.round)
                cg.setLineWidth(width)
                switch shape.kind {
                case .rect:
                    let box = CGRect(x: min(p1.x, p2.x), y: min(p1.y, p2.y),
                                     width: abs(p2.x - p1.x), height: abs(p2.y - p1.y))
                    let rounded = UIBezierPath(roundedRect: box, cornerRadius: max(4, width * 0.9))
                    cg.addPath(rounded.cgPath)
                    cg.strokePath()
                case .arrow:
                    let arrowPath = buildArrowPath(from: p1, to: p2, lineWidth: width)
                    cg.addPath(arrowPath.cgPath)
                    cg.strokePath()
                }
                cg.restoreGState()
            }

            // 4) 文字标注
            for item in texts {
                let fontSize = max(18, minSide * 0.052 * item.scale)
                let font = UIFont.systemFont(ofSize: fontSize, weight: .bold)
                let darkFg = isLightColor(item.color) && item.hasBackground
                let textColor: UIColor = item.hasBackground ? (darkFg ? .black : .white) : item.color
                let para = NSMutableParagraphStyle()
                para.alignment = .center
                var attrs: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: textColor,
                    .paragraphStyle: para
                ]
                if !item.hasBackground {
                    let shadow = NSShadow()
                    shadow.shadowColor = UIColor.black.withAlphaComponent(0.75)
                    shadow.shadowBlurRadius = max(3, fontSize * 0.14)
                    shadow.shadowOffset = CGSize(width: 0, height: max(1, fontSize * 0.05))
                    attrs[.shadow] = shadow
                }
                let ns = NSString(string: item.text)
                let maxBoxW = size.width * 0.88
                let measured = ns.boundingRect(
                    with: CGSize(width: maxBoxW, height: size.height),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    attributes: attrs,
                    context: nil
                ).integral
                let center = CGPoint(x: item.position.x * size.width, y: item.position.y * size.height)
                let padH: CGFloat = item.hasBackground ? max(12, fontSize * 0.45) : 6
                let padV: CGFloat = item.hasBackground ? max(6, fontSize * 0.24) : 4
                let bgRect = CGRect(
                    x: center.x - measured.width / 2 - padH,
                    y: center.y - measured.height / 2 - padV,
                    width: measured.width + padH * 2,
                    height: measured.height + padV * 2
                )
                if item.hasBackground {
                    cg.saveGState()
                    cg.setFillColor(item.color.cgColor)
                    let pill = UIBezierPath(roundedRect: bgRect, cornerRadius: max(8, fontSize * 0.28))
                    cg.addPath(pill.cgPath)
                    cg.fillPath()
                    cg.restoreGState()
                }
                let textRect = CGRect(
                    x: center.x - measured.width / 2,
                    y: center.y - measured.height / 2,
                    width: measured.width,
                    height: measured.height
                )
                ns.draw(in: textRect, withAttributes: attrs)
            }
        }
    }

    // MARK: - 几何与路径工具

    private func aspectFitRect(imageSize: CGSize, in container: CGSize, inset: CGFloat) -> CGRect {
        let availW = max(1, container.width - inset * 2)
        let availH = max(1, container.height - inset * 2)
        guard imageSize.width > 0, imageSize.height > 0 else {
            return CGRect(x: inset, y: inset, width: availW, height: availH)
        }
        let scale = min(availW / imageSize.width, availH / imageSize.height)
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        return CGRect(x: (container.width - w) / 2, y: (container.height - h) / 2, width: w, height: h)
    }

    private func normalize(_ pt: CGPoint, in frame: CGRect) -> CGPoint {
        let nx = (pt.x - frame.minX) / max(1, frame.width)
        let ny = (pt.y - frame.minY) / max(1, frame.height)
        return CGPoint(x: max(0, min(1, nx)), y: max(0, min(1, ny)))
    }

    private func denormalize(_ norm: CGPoint, in frame: CGRect) -> CGPoint {
        CGPoint(x: frame.minX + norm.x * frame.width, y: frame.minY + norm.y * frame.height)
    }

    private func smoothedPath(points: [CGPoint], in frame: CGRect) -> Path {
        var path = Path()
        guard let first = points.first else { return path }
        let p0 = denormalize(first, in: frame)
        path.move(to: p0)
        if points.count == 2 {
            path.addLine(to: denormalize(points[1], in: frame))
            return path
        }
        for i in 1..<points.count {
            let prev = denormalize(points[i - 1], in: frame)
            let curr = denormalize(points[i], in: frame)
            let mid = CGPoint(x: (prev.x + curr.x) / 2, y: (prev.y + curr.y) / 2)
            path.addQuadCurve(to: mid, control: prev)
        }
        if let last = points.last {
            path.addLine(to: denormalize(last, in: frame))
        }
        return path
    }

    private func buildArrowPath(from p1: CGPoint, to p2: CGPoint, lineWidth: CGFloat) -> Path {
        var path = Path()
        path.move(to: p1)
        path.addLine(to: p2)
        let angle = atan2(p2.y - p1.y, p2.x - p1.x)
        let headLen = max(14, lineWidth * 4.2)
        let spread: CGFloat = .pi / 6
        let left = CGPoint(x: p2.x - headLen * cos(angle - spread),
                           y: p2.y - headLen * sin(angle - spread))
        let right = CGPoint(x: p2.x - headLen * cos(angle + spread),
                            y: p2.y - headLen * sin(angle + spread))
        path.move(to: left)
        path.addLine(to: p2)
        path.addLine(to: right)
        return path
    }

    private func drawShape(_ shape: ShapeItem, in frame: CGRect, minSide: CGFloat, context: inout GraphicsContext) {
        let p1 = denormalize(shape.start, in: frame)
        let p2 = denormalize(shape.end, in: frame)
        let width = max(2.5, shape.widthRatio * minSide)
        let col = Color(uiColor: shape.color)
        let style = StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round)
        switch shape.kind {
        case .rect:
            let box = CGRect(x: min(p1.x, p2.x), y: min(p1.y, p2.y),
                             width: abs(p2.x - p1.x), height: abs(p2.y - p1.y))
            context.stroke(Path(roundedRect: box, cornerRadius: max(3, width * 0.9)), with: .color(col), style: style)
        case .arrow:
            context.stroke(buildArrowPath(from: p1, to: p2, lineWidth: width), with: .color(col), style: style)
        }
    }

    private func isLightColor(_ color: UIColor) -> Bool {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard color.getRed(&r, green: &g, blue: &b, alpha: &a) else { return false }
        let luminance = 0.299 * r + 0.587 * g + 0.114 * b
        return luminance > 0.72
    }
}
