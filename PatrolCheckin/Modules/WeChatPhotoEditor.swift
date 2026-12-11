import CoreImage
import CoreImage.CIFilterBuiltins
import CryptoKit
import Photos
import PhotosUI
import SwiftUI
import UIKit

// MARK: - 上传照片草稿模型（带精确指纹防重 + 原图/标清双档 + 缓存 JPEG）

struct UploadPhotoDraft: Identifiable {
    let id: UUID
    let assetID: String?
    var image: UIImage
    var originalImage: UIImage?
    var jpegData: Data?
    var fingerprint: String?
    var isEdited: Bool
    var useOriginalQuality: Bool

    init(id: UUID = UUID(),
         assetID: String? = nil,
         image: UIImage,
         originalImage: UIImage? = nil,
         jpegData: Data? = nil,
         fingerprint: String? = nil,
         isEdited: Bool = false,
         useOriginalQuality: Bool = false) {
        self.id = id
        self.assetID = assetID
        self.image = image
        self.originalImage = originalImage
        self.jpegData = jpegData
        self.fingerprint = fingerprint
        self.isEdited = isEdited
        self.useOriginalQuality = useOriginalQuality
    }

    static func make(from rawImage: UIImage,
                     id: UUID = UUID(),
                     assetID: String? = nil,
                     quality: CGFloat = 0.75,
                     isEdited: Bool = false,
                     useOriginalQuality: Bool = false) async -> UploadPhotoDraft {
        await Task.detached(priority: .userInitiated) {
            let hiRes = rawImage.normalizedUpForEditing(maxSide: 2800)
            let standard = hiRes.normalizedUpForEditing(maxSide: 1600)
            let activeImg = useOriginalQuality ? hiRes : standard
            let encQuality: CGFloat = useOriginalQuality ? 0.92 : quality
            let data = activeImg.jpegData(compressionQuality: encQuality)
            let hashData = standard.jpegData(compressionQuality: 0.75) ?? data
            let hash = hashData.map(Self.sha256Hex)
            return UploadPhotoDraft(
                id: id,
                assetID: assetID,
                image: activeImg,
                originalImage: hiRes,
                jpegData: data,
                fingerprint: hash,
                isEdited: isEdited,
                useOriginalQuality: useOriginalQuality
            )
        }.value
    }

    /// 切换「原图 / 标清」时按当前清晰度重新编码 JPEG（保持原有指纹和编辑状态）
    func withQualityMode(original: Bool, standardQuality: CGFloat = 0.75) async -> UploadPhotoDraft {
        if useOriginalQuality == original && jpegData != nil { return self }
        let base = originalImage ?? image
        let currentID = id
        let currentAssetID = assetID
        let currentFingerprint = fingerprint
        let edited = isEdited
        return await Task.detached(priority: .userInitiated) {
            let target = original ? base.normalizedUpForEditing(maxSide: 2800)
                                  : base.normalizedUpForEditing(maxSide: 1600)
            let data = target.jpegData(compressionQuality: original ? 0.92 : standardQuality)
            return UploadPhotoDraft(
                id: currentID,
                assetID: currentAssetID,
                image: target,
                originalImage: base,
                jpegData: data,
                fingerprint: currentFingerprint ?? data.map(Self.sha256Hex),
                isEdited: edited,
                useOriginalQuality: original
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
    private static let sharedFilterCIContext = CIContext(options: [.useSoftwareRenderer: false])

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
        let base = normalizedUpForEditing(maxSide: 2800)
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
        let base = normalizedUpForEditing(maxSide: 2800)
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

    /// 经典方块像素化马赛克整图（供画笔遮罩复用）
    nonisolated func pixelatedForMosaic() -> UIImage {
        let base = normalizedUpForEditing(maxSide: 1600)
        guard let cg = base.cgImage else { return base }
        let ciInput = CIImage(cgImage: cg)
        let filter = CIFilter.pixellate()
        filter.inputImage = ciInput
        filter.scale = max(14, Float(min(cg.width, cg.height)) / 30.0)
        filter.center = CGPoint(x: CGFloat(cg.width) / 2, y: CGFloat(cg.height) / 2)
        guard let output = filter.outputImage?.cropped(to: ciInput.extent),
              let outCG = Self.sharedFilterCIContext.createCGImage(output, from: ciInput.extent) else {
            return base
        }
        return UIImage(cgImage: outCG, scale: 1, orientation: .up)
    }

    /// 高斯模糊马赛克整图（微信第二款模糊马赛克笔刷）
    nonisolated func blurredForMosaic() -> UIImage {
        let base = normalizedUpForEditing(maxSide: 1600)
        guard let cg = base.cgImage else { return base }
        let ciInput = CIImage(cgImage: cg)
        let clamped = ciInput.clampedToExtent()
        let filter = CIFilter.gaussianBlur()
        filter.inputImage = clamped
        filter.radius = max(12, Float(min(cg.width, cg.height)) / 42.0)
        guard let output = filter.outputImage?.cropped(to: ciInput.extent),
              let outCG = Self.sharedFilterCIContext.createCGImage(output, from: ciInput.extent) else {
            return base
        }
        return UIImage(cgImage: outCG, scale: 1, orientation: .up)
    }
}

// MARK: - 微信风格相册多选器（0ms 秒关防连点 + 序号 1,2,3… + 双重防重指纹）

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
            guard !didFinish else { return }
            didFinish = true

            let items: [(assetID: String?, provider: NSItemProvider)] = results.compactMap { result in
                guard result.itemProvider.canLoadObject(ofClass: UIImage.self) else { return nil }
                return (result.assetIdentifier, result.itemProvider)
            }
            let quality = parent.quality
            let onStart = parent.onStartImport
            let onComplete = parent.onComplete

            // 0ms 秒关相册，杜绝卡顿和连点「添加」引发重复追加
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
                let deduped = UploadPhotoDraft.deduplicate(incoming: drafts, existing: [])
                onComplete(deduped.accepted)
            }
        }
    }
}

// MARK: - 微信风格单张相机拍摄器（0ms 秒关防连点 + 规范方向 + 指纹）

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

// MARK: - 双代原生玻璃按钮组件（iOS 26/27 纯净液态玻璃 + iOS 15–25 经典暗色磨砂玻璃）

private struct EditorConfirmGlassCapsule: View {
    let title: String
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            if #available(iOS 26.0, *) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(enabled ? .white : .white.opacity(0.45))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 9)
                    .liquidGlassMedia(
                        in: Capsule(),
                        tint: enabled ? Color.white.opacity(0.20) : Color.black.opacity(0.20),
                        interactive: enabled,
                        fallbackFill: Color.white.opacity(0.24)
                    )
            } else {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(enabled ? .white : .white.opacity(0.45))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 9)
                    .background {
                        ZStack {
                            Capsule()
                                .fill(.ultraThinMaterial)
                                .environment(\.colorScheme, .dark)
                            Capsule()
                                .fill(Color.white.opacity(enabled ? 0.22 : 0.08))
                        }
                    }
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.white.opacity(enabled ? 0.42 : 0.16), lineWidth: 0.75)
                    )
            }
        }
        .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
        .disabled(!enabled)
    }
}

private struct OriginalQualityTogglePill: View {
    @Binding var isOriginal: Bool

    var body: some View {
        Button {
            Haptics.selection()
            isOriginal.toggle()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: isOriginal ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(isOriginal ? C.bar : .white.opacity(0.85))
                Text("原图")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(.white)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .liquidGlassMedia(
                in: Capsule(),
                tint: isOriginal ? C.bar.opacity(0.24) : Color.black.opacity(0.26),
                interactive: true,
                fallbackFill: Color.black.opacity(0.48)
            )
        }
        .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
        .accessibilityLabel(isOriginal ? "已开启原图上传" : "开启原图上传")
    }
}

// MARK: - 选图预览页（全屏左右滑 + 左下「编辑」 + 中间「原图」 + 右下液态玻璃「使用/上传/完成」）

struct WeChatPhotoReviewSheet: View {
    enum Mode {
        /// 刚选完照片：点右下角「使用/上传」后加入/提交，点左上角取消丢弃
        case confirmBatch
        /// 已加入表单的照片预览：实时编辑写回，点右下角「完成」关闭
        case browseExisting
    }

    let mode: Mode
    @State private var drafts: [UploadPhotoDraft]
    @State private var currentIndex: Int
    @State private var useOriginalQuality: Bool
    let lockedIDs: Set<UUID>
    let confirmTitle: String
    let onUpdate: (([UploadPhotoDraft]) -> Void)?
    let onConfirm: ([UploadPhotoDraft]) -> Void
    let onCancel: () -> Void

    @State private var editingIndex: Int?
    @State private var processingOverlayText: String?

    private let activeAccent = C.bar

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
        _useOriginalQuality = State(initialValue: drafts.contains(where: \.useOriginalQuality))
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
                        .liquidGlassMedia(in: Capsule(), interactive: true)
                        .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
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

            if let text = processingOverlayText {
                Color.black.opacity(0.32).ignoresSafeArea()
                HStack(spacing: 10) {
                    ProgressView().tint(.white)
                    Text(text)
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(.white)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .liquidGlassMedia(
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous),
                    tint: Color.black.opacity(0.42),
                    interactive: false,
                    fallbackFill: Color.black.opacity(0.75)
                )
            }
        }
        .statusBarHidden(false)
        .fullScreenCover(isPresented: Binding(
            get: { editingIndex != nil },
            set: { if !$0 { editingIndex = nil } }
        )) {
            if let idx = editingIndex, drafts.indices.contains(idx) {
                let target = drafts[idx]
                WeChatPhotoEditorView(
                    sourceImage: useOriginalQuality ? (target.originalImage ?? target.image) : target.image,
                    useOriginalQuality: $useOriginalQuality,
                    onCancel: { editingIndex = nil },
                    onFinish: { editedImage in
                        editingIndex = nil
                        Task {
                            processingOverlayText = "正在保存编辑…"
                            let updated = await UploadPhotoDraft.make(
                                from: editedImage,
                                id: target.id,
                                assetID: target.assetID,
                                isEdited: true,
                                useOriginalQuality: useOriginalQuality
                            )
                            if drafts.indices.contains(idx) {
                                drafts[idx] = updated
                            }
                            processingOverlayText = nil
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
        AdaptiveGlassContainer(spacing: 10) {
            HStack {
                Button {
                    Haptics.selection()
                    if mode == .browseExisting {
                        confirmAndClose()
                    } else {
                        onCancel()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 16, weight: .semibold))
                        if mode == .confirmBatch {
                            Text("取消")
                                .font(.system(size: 15, weight: .medium))
                        }
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, mode == .confirmBatch ? 13 : 0)
                    .frame(minWidth: 38, minHeight: 38)
                    .liquidGlassMedia(
                        in: Capsule(),
                        tint: Color.black.opacity(0.28),
                        interactive: true,
                        fallbackFill: Color.black.opacity(0.46)
                    )
                }
                .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.92))
                .accessibilityLabel(mode == .confirmBatch ? "取消选图" : "返回")

                Spacer()

                if !drafts.isEmpty {
                    Text("\(currentIndex + 1) / \(drafts.count)")
                        .font(.system(size: 14, weight: .semibold))
                        .monospacedDigit()
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .liquidGlassMedia(
                            in: Capsule(),
                            tint: Color.black.opacity(0.26),
                            interactive: false,
                            fallbackFill: Color.black.opacity(0.46)
                        )
                }

                Spacer()

                if let current = currentDraft, !lockedIDs.contains(current.id) {
                    Button {
                        Haptics.selection()
                        removeCurrentPhoto()
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(.white.opacity(0.95))
                            .frame(width: 38, height: 38)
                            .liquidGlassMedia(
                                in: Circle(),
                                tint: Color.black.opacity(0.28),
                                interactive: true,
                                fallbackFill: Color.black.opacity(0.46)
                            )
                    }
                    .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.92))
                    .accessibilityLabel("移除这张照片")
                } else {
                    Color.clear.frame(width: 38, height: 38)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(
            LinearGradient(
                colors: [Color.black.opacity(0.62), Color.black.opacity(0.0)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .top)
        )
    }

    private var bottomBar: some View {
        VStack(spacing: 12) {
            if drafts.count > 1 {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(Array(drafts.enumerated()), id: \.element.id) { idx, item in
                                Button {
                                    Haptics.selection()
                                    withAnimation(.easeInOut(duration: 0.18)) {
                                        currentIndex = idx
                                    }
                                } label: {
                                    ZStack(alignment: .bottomTrailing) {
                                        Image(uiImage: item.image)
                                            .resizable()
                                            .scaledToFill()
                                            .frame(width: 48, height: 48)
                                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                    .stroke(idx == currentIndex ? Color.white : Color.white.opacity(0.22),
                                                            lineWidth: idx == currentIndex ? 2.2 : 0.8)
                                            )
                                        if item.isEdited {
                                            Image(systemName: "pencil.circle.fill")
                                                .font(.system(size: 13))
                                                .foregroundColor(activeAccent)
                                                .background(Circle().fill(Color.black.opacity(0.8)))
                                                .padding(2)
                                        }
                                    }
                                }
                                .buttonStyle(.plain)
                                .id(item.id)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                    }
                    .liquidGlassMedia(
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous),
                        tint: Color.black.opacity(0.32),
                        interactive: false,
                        fallbackFill: Color.black.opacity(0.54)
                    )
                    .padding(.horizontal, 14)
                    .onChange(of: currentIndex) { newIdx in
                        if drafts.indices.contains(newIdx) {
                            withAnimation(.easeOut(duration: 0.2)) {
                                proxy.scrollTo(drafts[newIdx].id, anchor: .center)
                            }
                        }
                    }
                }
            }

            AdaptiveGlassContainer(spacing: 10) {
                HStack(spacing: 10) {
                    // 左下角：微信同款「编辑」液态玻璃胶囊
                    if !drafts.isEmpty && !isCurrentLocked {
                        Button {
                            Haptics.selection()
                            editingIndex = currentIndex
                        } label: {
                            HStack(spacing: 5) {
                                Text("编辑")
                                    .font(.system(size: 15, weight: .medium))
                                if currentDraft?.isEdited == true {
                                    Circle()
                                        .fill(activeAccent)
                                        .frame(width: 6, height: 6)
                                }
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 17)
                            .padding(.vertical, 9)
                            .liquidGlassMedia(
                                in: Capsule(),
                                tint: Color.black.opacity(0.28),
                                interactive: true,
                                fallbackFill: Color.black.opacity(0.48)
                            )
                        }
                        .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
                        .accessibilityLabel("编辑照片")
                    } else if isCurrentLocked {
                        Label("已上传", systemImage: "checkmark.seal.fill")
                            .font(.caption.weight(.medium))
                            .foregroundColor(.white.opacity(0.85))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .liquidGlassMedia(in: Capsule(), interactive: false)
                    }

                    Spacer(minLength: 4)

                    // 中间：微信同款「原图」开关胶囊（真实控制标清 1600px / 原图 2800px 上传清晰度）
                    if !drafts.isEmpty && !isCurrentLocked {
                        OriginalQualityTogglePill(isOriginal: $useOriginalQuality)
                    }

                    Spacer(minLength: 4)

                    // 右下角：液态玻璃确认胶囊
                    let countLabel = mode == .confirmBatch && !drafts.isEmpty
                        ? "\(confirmTitle)(\(drafts.count))"
                        : confirmTitle
                    EditorConfirmGlassCapsule(
                        title: countLabel,
                        enabled: !(drafts.isEmpty && mode == .confirmBatch) && processingOverlayText == nil
                    ) {
                        Haptics.success()
                        confirmAndClose()
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 10)
        }
        .padding(.top, 12)
        .background(
            LinearGradient(
                colors: [Color.black.opacity(0.0), Color.black.opacity(0.78)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .bottom)
        )
    }

    private func confirmAndClose() {
        let needsReencode = drafts.contains { !lockedIDs.contains($0.id) && $0.useOriginalQuality != useOriginalQuality }
        if !needsReencode {
            onConfirm(drafts)
            return
        }
        Task {
            processingOverlayText = useOriginalQuality ? "正在准备原图…" : "正在优化画质…"
            var updated: [UploadPhotoDraft] = []
            updated.reserveCapacity(drafts.count)
            for item in drafts {
                if lockedIDs.contains(item.id) {
                    updated.append(item)
                } else {
                    updated.append(await item.withQualityMode(original: useOriginalQuality))
                }
            }
            drafts = updated
            processingOverlayText = nil
            onConfirm(updated)
        }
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

// MARK: - 微信全套图片编辑器（双代液态玻璃 + 橡皮擦 + 10色画笔 + 贴纸表情 + 箭头标框 + 三风格旋转文字 + 裁剪比例旋转 + 双模式马赛克 + 原图）

struct WeChatPhotoEditorView: View {
    enum Tool: Equatable {
        case none
        case brush
        case sticker
        case text
        case crop
        case mosaic
        case shape
    }

    enum ShapeKind: String, CaseIterable {
        case arrow = "箭头"
        case rect = "方框"
    }

    enum MosaicStyle: String, CaseIterable {
        case pixel = "方块"
        case blur = "模糊"
    }

    enum TextStyle: Int, CaseIterable {
        case plain = 0       // 无底色纯色粗字（微信默认效果，带清晰暗影）
        case solidPill = 1   // 实心色块胶囊底色
        case softPill = 2    // 半透明色块胶囊底色

        var next: TextStyle {
            TextStyle(rawValue: (rawValue + 1) % Self.allCases.count) ?? .plain
        }

        var iconName: String {
            switch self {
            case .plain: return "a.square"
            case .solidPill: return "a.square.fill"
            case .softPill: return "textformat.alt"
            }
        }

        var label: String {
            switch self {
            case .plain: return "纯字"
            case .solidPill: return "实底"
            case .softPill: return "柔底"
            }
        }
    }

    enum CropAspect: String, CaseIterable {
        case free = "自由"
        case square = "1:1"
        case fourThree = "4:3"
        case sixteenNine = "16:9"

        var ratio: CGFloat? {
            switch self {
            case .free: return nil
            case .square: return 1.0
            case .fourThree: return 4.0 / 3.0
            case .sixteenNine: return 16.0 / 9.0
            }
        }
    }

    private struct BrushStroke: Identifiable {
        let id = UUID()
        var points: [CGPoint] // 归一化 0...1
        var color: UIColor
        var widthRatio: CGFloat
        var mosaicStyle: MosaicStyle?
    }

    private struct ShapeItem: Identifiable {
        let id = UUID()
        var kind: ShapeKind
        var start: CGPoint
        var end: CGPoint
        var color: UIColor
        var widthRatio: CGFloat
    }

    private struct TextItem: Identifiable {
        let id = UUID()
        var text: String
        var position: CGPoint // 归一化 0...1
        var scale: CGFloat = 1.0
        var rotationDegrees: Double = 0
        var color: UIColor
        var style: TextStyle
    }

    private struct StickerItem: Identifiable {
        let id = UUID()
        var content: String
        var isBadgeStamp: Bool
        var position: CGPoint
        var scale: CGFloat = 1.0
        var rotationDegrees: Double = 0
    }

    private struct EditorSnapshot {
        var baseImage: UIImage
        var strokes: [BrushStroke]
        var shapes: [ShapeItem]
        var texts: [TextItem]
        var stickers: [StickerItem]
    }

    let sourceImage: UIImage
    @Binding var useOriginalQuality: Bool
    let onCancel: () -> Void
    let onFinish: (UIImage) -> Void

    private let activeAccent = C.bar
    /// 严格对齐微信 10 色色板：白/黑/红/橙/黄/浅绿/微信绿/天蓝/深蓝/紫
    private let palette: [UIColor] = [
        .white,
        UIColor(red: 0.11, green: 0.11, blue: 0.12, alpha: 1),
        UIColor(red: 0.98, green: 0.32, blue: 0.32, alpha: 1),   // 微信红
        UIColor(red: 0.99, green: 0.62, blue: 0.18, alpha: 1),   // 橙
        UIColor(red: 1.00, green: 0.80, blue: 0.02, alpha: 1),   // 黄
        UIColor(red: 0.56, green: 0.85, blue: 0.16, alpha: 1),   // 浅绿
        UIColor(red: 0.03, green: 0.76, blue: 0.38, alpha: 1),   // 微信绿
        UIColor(red: 0.11, green: 0.67, blue: 0.98, alpha: 1),   // 天蓝
        UIColor(red: 0.16, green: 0.44, blue: 0.95, alpha: 1),   // 深蓝
        UIColor(red: 0.65, green: 0.34, blue: 0.92, alpha: 1)    // 紫
    ]
    private let quickWaterChips = [
        "1分钟", "2分钟", "3分钟", "4分钟", "5分钟",
        "10分钟", "15分钟", "30分钟", "SV120", "药剂投加", "正常", "异常"
    ]
    private let waterStamps = [
        "✅ 达标", "⚠️ 异常", "🔧 故障", "📍 点位",
        "💧 水质", "🧪 SV30", "📏 刻度", "🔥 紧急",
        "👍 正常", "⭕ 重点", "➡️ 指向", "⬇️ 这里"
    ]
    private let emojiStickers = [
        "😀", "😂", "🤣", "😍", "😎", "🤔",
        "😱", "😭", "👍", "👎", "👌", "🙏",
        "💪", "🎉", "❤️", "🔥", "⭐", "⚡",
        "💯", "✔️", "❌", "⚠️", "📌", "🔍"
    ]

    @State private var baseImage: UIImage
    @State private var pixelMosaicImage: UIImage?
    @State private var blurMosaicImage: UIImage?
    @State private var strokes: [BrushStroke] = []
    @State private var shapes: [ShapeItem] = []
    @State private var texts: [TextItem] = []
    @State private var stickers: [StickerItem] = []

    @State private var undoStack: [EditorSnapshot] = []
    @State private var redoStack: [EditorSnapshot] = []

    @State private var activeTool: Tool = .brush
    @State private var selectedColorIndex: Int = 2 // 默认微信红
    @State private var brushSizeLevel: Int = 1     // 0 细, 1 中, 2 粗
    @State private var brushEraserActive = false
    @State private var mosaicEraserActive = false
    @State private var mosaicStyle: MosaicStyle = .pixel
    @State private var shapeKind: ShapeKind = .arrow
    @State private var stickerTab = 0              // 0 水务印章, 1 常用表情

    // 绘制中临时态
    @State private var activeStroke: BrushStroke?
    @State private var activeShape: ShapeItem?
    @State private var eraserPushedUndoInCurrentDrag = false

    // 文字 / 贴纸交互态（含拖拽至底部红色垃圾桶删除）
    @State private var selectedTextID: UUID?
    @State private var selectedStickerID: UUID?
    @State private var dragStartPos: CGPoint?
    @State private var pinchStartScale: CGFloat?
    @State private var rotateStartDeg: Double?
    @State private var draggingOverlayToTrash = false
    @State private var hoveringTrashZone = false

    // 文字输入浮层态
    @State private var showTextInput = false
    @State private var editingTextID: UUID?
    @State private var draftText = ""
    @State private var draftTextColorIndex = 2
    @State private var draftTextStyle: TextStyle = .plain
    @FocusState private var textFieldFocused: Bool

    // 裁剪旋转态
    @State private var cropWorkingImage: UIImage?
    @State private var cropRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    @State private var cropAspect: CropAspect = .free
    @State private var cropDragStartRect: CGRect?
    @State private var activeCropHandle: CropHandle?

    @State private var exporting = false

    private enum CropHandle {
        case topLeft, topRight, bottomLeft, bottomRight
        case top, bottom, left, right
        case move
    }

    init(sourceImage: UIImage,
         useOriginalQuality: Binding<Bool> = .constant(false),
         onCancel: @escaping () -> Void,
         onFinish: @escaping (UIImage) -> Void) {
        self.sourceImage = sourceImage
        _useOriginalQuality = useOriginalQuality
        self.onCancel = onCancel
        self.onFinish = onFinish
        let maxSide: CGFloat = useOriginalQuality.wrappedValue ? 2400 : 1600
        _baseImage = State(initialValue: sourceImage.normalizedUpForEditing(maxSide: maxSide))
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
        !undoStack.isEmpty || !strokes.isEmpty || !shapes.isEmpty || !texts.isEmpty || !stickers.isEmpty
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

            // 拖拽文字/贴纸时的微信同款底部红色删除区
            if draggingOverlayToTrash {
                VStack {
                    Spacer()
                    VStack(spacing: 5) {
                        Image(systemName: hoveringTrashZone ? "trash.fill" : "trash")
                            .font(.system(size: 20, weight: .semibold))
                        Text(hoveringTrashZone ? "松手即可删除" : "拖到此处删除")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 12)
                    .liquidGlassMedia(
                        in: Capsule(),
                        tint: hoveringTrashZone ? Color.red.opacity(0.82) : Color.red.opacity(0.45),
                        interactive: false,
                        fallbackFill: hoveringTrashZone ? Color.red.opacity(0.92) : Color.red.opacity(0.68)
                    )
                    .scaleEffect(hoveringTrashZone ? 1.08 : 1.0)
                    .animation(.spring(response: 0.22, dampingFraction: 0.78), value: hoveringTrashZone)
                    .padding(.bottom, 18)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            if showTextInput {
                textInputOverlay
                    .transition(.opacity)
            }

            if exporting {
                Color.black.opacity(0.38).ignoresSafeArea()
                HStack(spacing: 10) {
                    ProgressView().tint(.white)
                    Text("正在生成图片…")
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(.white)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .liquidGlassMedia(
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous),
                    tint: Color.black.opacity(0.42),
                    interactive: false,
                    fallbackFill: Color.black.opacity(0.8)
                )
            }
        }
        .task(id: ObjectIdentifier(baseImage)) {
            let current = baseImage
            let pair = await Task.detached(priority: .userInitiated) {
                (current.pixelatedForMosaic(), current.blurredForMosaic())
            }.value
            pixelMosaicImage = pair.0
            blurMosaicImage = pair.1
        }
    }

    // MARK: - 顶部栏（液态玻璃 取消 + 共享胶囊 撤销/重做）

    private var editorTopBar: some View {
        AdaptiveGlassContainer(spacing: 10) {
            HStack {
                Button {
                    Haptics.selection()
                    onCancel()
                } label: {
                    Text("取消")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 15)
                        .padding(.vertical, 8)
                        .liquidGlassMedia(
                            in: Capsule(),
                            tint: Color.black.opacity(0.28),
                            interactive: true,
                            fallbackFill: Color.black.opacity(0.48)
                        )
                }
                .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.92))

                Spacer()

                HStack(spacing: 2) {
                    Button {
                        Haptics.selection()
                        undo()
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundColor(undoStack.isEmpty ? .white.opacity(0.30) : .white)
                            .frame(width: 40, height: 36)
                    }
                    .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.90))
                    .disabled(undoStack.isEmpty)
                    .accessibilityLabel("撤销")

                    Rectangle()
                        .fill(Color.white.opacity(0.18))
                        .frame(width: 0.7, height: 16)

                    Button {
                        Haptics.selection()
                        redo()
                    } label: {
                        Image(systemName: "arrow.uturn.forward")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundColor(redoStack.isEmpty ? .white.opacity(0.30) : .white)
                            .frame(width: 40, height: 36)
                    }
                    .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.90))
                    .disabled(redoStack.isEmpty)
                    .accessibilityLabel("重做")
                }
                .padding(.horizontal, 4)
                .liquidGlassMedia(
                    in: Capsule(),
                    tint: Color.black.opacity(0.28),
                    interactive: true,
                    fallbackFill: Color.black.opacity(0.48)
                )
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 4)
    }

    // MARK: - 中央主画布（双模式马赛克 + 画笔 + 箭头标框 + 贴纸表情 + 旋转缩放文字）

    private var editorCanvas: some View {
        GeometryReader { geo in
            let frame = aspectFitRect(imageSize: baseImage.size, in: geo.size, inset: 8)
            ZStack(alignment: .topLeading) {
                Image(uiImage: baseImage)
                    .resizable()
                    .frame(width: frame.width, height: frame.height)
                    .position(x: frame.midX, y: frame.midY)

                Canvas { context, _ in
                    let minSide = min(frame.width, frame.height)
                    let allStrokes = strokes + (activeStroke.map { [$0] } ?? [])
                    let pixelStrokes = allStrokes.filter { $0.mosaicStyle == .pixel }
                    let blurStrokes = allStrokes.filter { $0.mosaicStyle == .blur }
                    let paintStrokes = allStrokes.filter { $0.mosaicStyle == nil }

                    // 1) 方块马赛克层
                    if !pixelStrokes.isEmpty, let mosaicImg = pixelMosaicImage {
                        drawMosaicLayer(strokes: pixelStrokes, source: mosaicImg, in: frame, minSide: minSide, context: &context)
                    }
                    // 2) 高斯模糊马赛克层
                    if !blurStrokes.isEmpty, let blurImg = blurMosaicImage {
                        drawMosaicLayer(strokes: blurStrokes, source: blurImg, in: frame, minSide: minSide, context: &context)
                    }
                    // 3) 画笔涂鸦层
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
                    // 4) 箭头 / 方框标注层
                    let allShapes = shapes + (activeShape.map { [$0] } ?? [])
                    for shape in allShapes {
                        drawShape(shape, in: frame, minSide: minSide, context: &context)
                    }
                }
                .allowsHitTesting(false)

                // 5) 贴纸 / 印章层（可拖拽 / 缩放 / 旋转 / 拖到底部删除）
                ForEach(stickers) { item in
                    stickerOverlayView(item, in: frame, canvasSize: geo.size)
                }

                // 6) 文字标注层（可拖拽 / 缩放 / 旋转 / 点按重编 / 拖到底部删除）
                ForEach(texts) { item in
                    textAnnotationView(item, in: frame, canvasSize: geo.size)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .contentShape(Rectangle())
            .gesture(canvasGesture(in: frame))
            .onTapGesture {
                selectedTextID = nil
                selectedStickerID = nil
            }
        }
        .clipped()
    }

    private func drawMosaicLayer(strokes: [BrushStroke],
                                 source: UIImage,
                                 in frame: CGRect,
                                 minSide: CGFloat,
                                 context: inout GraphicsContext) {
        let resolved = context.resolve(Image(uiImage: source))
        context.drawLayer { layer in
            for stroke in strokes {
                let path = smoothedPath(points: stroke.points, in: frame)
                let width = max(12, stroke.widthRatio * minSide * 2.3)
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

    private func canvasGesture(in frame: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                guard activeTool == .brush || activeTool == .mosaic || activeTool == .shape else { return }
                let norm = normalize(value.location, in: frame)
                switch activeTool {
                case .brush:
                    if brushEraserActive {
                        eraseHitStrokesAndShapes(at: norm, mosaicOnly: false)
                    } else {
                        appendFreehandPoint(norm, mosaicStyle: nil)
                    }
                case .mosaic:
                    if mosaicEraserActive {
                        eraseHitStrokesAndShapes(at: norm, mosaicOnly: true)
                    } else {
                        appendFreehandPoint(norm, mosaicStyle: mosaicStyle)
                    }
                case .shape:
                    if activeShape == nil {
                        selectedTextID = nil
                        selectedStickerID = nil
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
                eraserPushedUndoInCurrentDrag = false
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

    private func appendFreehandPoint(_ norm: CGPoint, mosaicStyle: MosaicStyle?) {
        if activeStroke == nil {
            selectedTextID = nil
            selectedStickerID = nil
            activeStroke = BrushStroke(
                points: [norm],
                color: selectedColor,
                widthRatio: currentBrushWidthRatio,
                mosaicStyle: mosaicStyle
            )
        } else if let last = activeStroke?.points.last {
            let dx = norm.x - last.x
            let dy = norm.y - last.y
            if dx * dx + dy * dy >= 0.000004 {
                activeStroke?.points.append(norm)
            }
        }
    }

    /// 橡皮擦命中检测：擦除手指划过的涂鸦笔画 / 标注（或马赛克笔画），单次滑动合并为 1 步撤销
    private func eraseHitStrokesAndShapes(at norm: CGPoint, mosaicOnly: Bool) {
        let hitRadius: CGFloat = 0.042
        let hitStrokeIDs = Set(strokes.compactMap { stroke -> UUID? in
            let isMosaic = stroke.mosaicStyle != nil
            guard isMosaic == mosaicOnly else { return nil }
            let hit = stroke.points.contains { hypot($0.x - norm.x, $0.y - norm.y) <= hitRadius }
            return hit ? stroke.id : nil
        })
        let hitShapeIDs: Set<UUID> = mosaicOnly ? [] : Set(shapes.compactMap { shape -> UUID? in
            let dist = pointToSegmentDistance(p: norm, a: shape.start, b: shape.end)
            let boxHit: Bool
            if shape.kind == .rect {
                let r = CGRect(x: min(shape.start.x, shape.end.x), y: min(shape.start.y, shape.end.y),
                               width: abs(shape.end.x - shape.start.x), height: abs(shape.end.y - shape.start.y))
                let nearH = (abs(norm.y - r.minY) <= hitRadius || abs(norm.y - r.maxY) <= hitRadius)
                    && norm.x >= r.minX - hitRadius && norm.x <= r.maxX + hitRadius
                let nearV = (abs(norm.x - r.minX) <= hitRadius || abs(norm.x - r.maxX) <= hitRadius)
                    && norm.y >= r.minY - hitRadius && norm.y <= r.maxY + hitRadius
                boxHit = nearH || nearV
            } else {
                boxHit = false
            }
            return (dist <= hitRadius || boxHit) ? shape.id : nil
        })
        guard !hitStrokeIDs.isEmpty || !hitShapeIDs.isEmpty else { return }
        if !eraserPushedUndoInCurrentDrag {
            pushUndoSnapshot()
            eraserPushedUndoInCurrentDrag = true
        }
        strokes.removeAll { hitStrokeIDs.contains($0.id) }
        shapes.removeAll { hitShapeIDs.contains($0.id) }
        Haptics.selection()
    }

    @ViewBuilder
    private func stickerOverlayView(_ item: StickerItem, in frame: CGRect, canvasSize: CGSize) -> some View {
        let minSide = min(frame.width, frame.height)
        let pos = denormalize(item.position, in: frame)
        let isSelected = selectedStickerID == item.id

        ZStack(alignment: .topTrailing) {
            Group {
                if item.isBadgeStamp {
                    Text(item.content)
                        .font(.system(size: max(14, minSide * 0.044 * item.scale), weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, max(10, minSide * 0.028 * item.scale))
                        .padding(.vertical, max(5, minSide * 0.015 * item.scale))
                        .background(Color.black.opacity(0.68), in: Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(0.85), lineWidth: 1.3))
                } else {
                    Text(item.content)
                        .font(.system(size: max(30, minSide * 0.13 * item.scale)))
                        .shadow(color: Color.black.opacity(0.35), radius: 3, x: 0, y: 1)
                }
            }
            .padding(6)
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Color.white.opacity(isSelected ? 0.92 : 0),
                            style: StrokeStyle(lineWidth: 1.3, dash: [5, 3]))
            )

            if isSelected {
                Button {
                    Haptics.selection()
                    pushUndoSnapshot()
                    stickers.removeAll { $0.id == item.id }
                    selectedStickerID = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 20))
                        .foregroundColor(.white)
                        .background(Circle().fill(Color.red))
                }
                .buttonStyle(.plain)
                .offset(x: 8, y: -8)
            }
        }
        .rotationEffect(.degrees(item.rotationDegrees))
        .position(pos)
        .onTapGesture {
            selectedTextID = nil
            selectedStickerID = item.id
        }
        .gesture(
            DragGesture()
                .onChanged { value in
                    selectedTextID = nil
                    selectedStickerID = item.id
                    if dragStartPos == nil {
                        pushUndoSnapshot()
                        dragStartPos = item.position
                    }
                    draggingOverlayToTrash = true
                    hoveringTrashZone = value.location.y > canvasSize.height - 62
                    guard let origin = dragStartPos,
                          let idx = stickers.firstIndex(where: { $0.id == item.id }) else { return }
                    let nx = origin.x + value.translation.width / max(1, frame.width)
                    let ny = origin.y + value.translation.height / max(1, frame.height)
                    stickers[idx].position = CGPoint(x: max(0.04, min(0.96, nx)),
                                                     y: max(0.04, min(0.96, ny)))
                }
                .onEnded { _ in
                    if hoveringTrashZone {
                        Haptics.selection()
                        stickers.removeAll { $0.id == item.id }
                        selectedStickerID = nil
                    }
                    dragStartPos = nil
                    draggingOverlayToTrash = false
                    hoveringTrashZone = false
                }
        )
        .simultaneousGesture(
            MagnificationGesture()
                .onChanged { value in
                    selectedStickerID = item.id
                    if pinchStartScale == nil {
                        pushUndoSnapshot()
                        pinchStartScale = item.scale
                    }
                    guard let base = pinchStartScale,
                          let idx = stickers.firstIndex(where: { $0.id == item.id }) else { return }
                    stickers[idx].scale = max(0.5, min(2.8, base * value))
                }
                .onEnded { _ in pinchStartScale = nil }
        )
        .simultaneousGesture(
            RotationGesture()
                .onChanged { angle in
                    selectedStickerID = item.id
                    if rotateStartDeg == nil {
                        pushUndoSnapshot()
                        rotateStartDeg = item.rotationDegrees
                    }
                    guard let base = rotateStartDeg,
                          let idx = stickers.firstIndex(where: { $0.id == item.id }) else { return }
                    stickers[idx].rotationDegrees = base + angle.degrees
                }
                .onEnded { _ in rotateStartDeg = nil }
        )
    }

    @ViewBuilder
    private func textAnnotationView(_ item: TextItem, in frame: CGRect, canvasSize: CGSize) -> some View {
        let minSide = min(frame.width, frame.height)
        let fontSize = max(16, minSide * 0.056 * item.scale)
        let pos = denormalize(item.position, in: frame)
        let isSelected = selectedTextID == item.id
        let isDarkText = isLightColor(item.color) && item.style == .solidPill

        ZStack(alignment: .topTrailing) {
            Text(item.text)
                .font(.system(size: fontSize, weight: .bold))
                .foregroundColor(
                    item.style == .plain
                        ? Color(uiColor: item.color)
                        : (isDarkText ? .black : .white)
                )
                .multilineTextAlignment(.center)
                .padding(.horizontal, item.style == .plain ? 6 : max(10, fontSize * 0.45))
                .padding(.vertical, item.style == .plain ? 4 : max(5, fontSize * 0.24))
                .background {
                    if item.style == .solidPill {
                        RoundedRectangle(cornerRadius: max(6, fontSize * 0.28), style: .continuous)
                            .fill(Color(uiColor: item.color))
                    } else if item.style == .softPill {
                        RoundedRectangle(cornerRadius: max(6, fontSize * 0.28), style: .continuous)
                            .fill(Color(uiColor: item.color).opacity(0.62))
                    }
                }
                .shadow(color: item.style == .plain ? Color.black.opacity(0.82) : .clear, radius: 2.8, x: 0, y: 1.2)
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
        .rotationEffect(.degrees(item.rotationDegrees))
        .position(pos)
        .onTapGesture {
            selectedStickerID = nil
            if selectedTextID == item.id {
                openTextEditor(for: item)
            } else {
                selectedTextID = item.id
            }
        }
        .gesture(
            DragGesture()
                .onChanged { value in
                    selectedStickerID = nil
                    selectedTextID = item.id
                    if dragStartPos == nil {
                        pushUndoSnapshot()
                        dragStartPos = item.position
                    }
                    draggingOverlayToTrash = true
                    hoveringTrashZone = value.location.y > canvasSize.height - 62
                    guard let origin = dragStartPos,
                          let idx = texts.firstIndex(where: { $0.id == item.id }) else { return }
                    let nx = origin.x + value.translation.width / max(1, frame.width)
                    let ny = origin.y + value.translation.height / max(1, frame.height)
                    texts[idx].position = CGPoint(x: max(0.04, min(0.96, nx)),
                                                  y: max(0.04, min(0.96, ny)))
                }
                .onEnded { _ in
                    if hoveringTrashZone {
                        Haptics.selection()
                        texts.removeAll { $0.id == item.id }
                        selectedTextID = nil
                    }
                    dragStartPos = nil
                    draggingOverlayToTrash = false
                    hoveringTrashZone = false
                }
        )
        .simultaneousGesture(
            MagnificationGesture()
                .onChanged { value in
                    selectedTextID = item.id
                    if pinchStartScale == nil {
                        pushUndoSnapshot()
                        pinchStartScale = item.scale
                    }
                    guard let base = pinchStartScale,
                          let idx = texts.firstIndex(where: { $0.id == item.id }) else { return }
                    texts[idx].scale = max(0.55, min(2.8, base * value))
                }
                .onEnded { _ in pinchStartScale = nil }
        )
        .simultaneousGesture(
            RotationGesture()
                .onChanged { angle in
                    selectedTextID = item.id
                    if rotateStartDeg == nil {
                        pushUndoSnapshot()
                        rotateStartDeg = item.rotationDegrees
                    }
                    guard let base = rotateStartDeg,
                          let idx = texts.firstIndex(where: { $0.id == item.id }) else { return }
                    texts[idx].rotationDegrees = base + angle.degrees
                }
                .onEnded { _ in rotateStartDeg = nil }
        )
    }

    // MARK: - 底部自适应双代工具栏（iOS 26/27 液态玻璃浮动岛 / iOS 15–25 经典暗色磨砂栏）

    private var editorBottomPanel: some View {
        VStack(spacing: 10) {
            // 1) 二级参数浮层（画笔橡皮擦+10色板 / 贴纸面板 / 马赛克橡皮擦+双模式 / 箭头方框）
            if activeTool == .brush || activeTool == .shape {
                brushAndShapeParameterBar
            } else if activeTool == .mosaic {
                mosaicParameterBar
            } else if activeTool == .sticker {
                stickerTrayPanel
            }

            // 2) 主工具栏（完整保留微信 5 图标 + 水务箭头标框）
            HStack(spacing: 0) {
                toolIconButton(tool: .brush, icon: "pencil.tip", label: "画笔") {
                    activeTool = activeTool == .brush ? .none : .brush
                }
                toolIconButton(tool: .sticker, icon: "face.smiling", label: "贴纸") {
                    activeTool = activeTool == .sticker ? .none : .sticker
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
                toolIconButton(tool: .shape, icon: "arrow.up.right.square", label: "标注") {
                    activeTool = activeTool == .shape ? .none : .shape
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .liquidGlassMedia(
                in: Capsule(),
                tint: Color.black.opacity(0.32),
                interactive: true,
                fallbackFill: Color.black.opacity(0.56)
            )
            .padding(.horizontal, 12)

            // 3) 底部确认行：还原原图 | 原图开关 | 微信绿「完成」
            AdaptiveGlassContainer(spacing: 10) {
                HStack(spacing: 10) {
                    Button {
                        Haptics.selection()
                        resetAllEdits()
                    } label: {
                        Text("还原")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundColor(hasAnyEdits ? .white : .white.opacity(0.35))
                            .padding(.horizontal, 15)
                            .padding(.vertical, 8)
                            .liquidGlassMedia(
                                in: Capsule(),
                                tint: Color.black.opacity(0.28),
                                interactive: hasAnyEdits,
                                fallbackFill: Color.black.opacity(0.48)
                            )
                    }
                    .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
                    .disabled(!hasAnyEdits)

                    Spacer(minLength: 4)

                    OriginalQualityTogglePill(isOriginal: $useOriginalQuality)

                    Spacer(minLength: 4)

                    EditorConfirmGlassCapsule(title: "完成", enabled: !exporting) {
                        Haptics.success()
                        exportAndFinish()
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 8)
        }
        .padding(.top, 8)
        .background(
            editorBottomBackdrop
                .ignoresSafeArea(edges: .bottom)
        )
    }

    @ViewBuilder
    private var editorBottomBackdrop: some View {
        if #available(iOS 26.0, *) {
            LinearGradient(
                colors: [Color.black.opacity(0.0), Color.black.opacity(0.76)],
                startPoint: .top,
                endPoint: .bottom
            )
        } else {
            ZStack(alignment: .top) {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .environment(\.colorScheme, .dark)
                Color.black.opacity(0.45)
                Rectangle()
                    .fill(Color.white.opacity(0.14))
                    .frame(height: 0.55)
            }
        }
    }

    private var eraserSymbolName: String {
        if #available(iOS 16.0, *) { return "eraser.line.dashed" }
        return "delete.left"
    }

    private var brushAndShapeParameterBar: some View {
        HStack(spacing: 8) {
            if activeTool == .brush {
                // 微信同款左侧橡皮擦 + 竖分隔线
                Button {
                    Haptics.selection()
                    brushEraserActive.toggle()
                } label: {
                    Image(systemName: eraserSymbolName)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(brushEraserActive ? .black : .white)
                        .frame(width: 30, height: 30)
                        .background(brushEraserActive ? Color.white : Color.white.opacity(0.14), in: Circle())
                }
                .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.90))
                .accessibilityLabel(brushEraserActive ? "关闭橡皮擦" : "橡皮擦")

                Rectangle()
                    .fill(Color.white.opacity(0.24))
                    .frame(width: 1, height: 18)
            } else if activeTool == .shape {
                HStack(spacing: 4) {
                    ForEach(ShapeKind.allCases, id: \.self) { kind in
                        Button {
                            Haptics.selection()
                            shapeKind = kind
                        } label: {
                            Text(kind.rawValue)
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(shapeKind == kind ? .black : .white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(shapeKind == kind ? Color.white : Color.white.opacity(0.14), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(Array(palette.enumerated()), id: \.offset) { idx, col in
                        let isActive = idx == selectedColorIndex && !(activeTool == .brush && brushEraserActive)
                        Button {
                            Haptics.selection()
                            brushEraserActive = false
                            selectedColorIndex = idx
                        } label: {
                            Circle()
                                .fill(Color(uiColor: col))
                                .frame(width: isActive ? 24 : 19, height: isActive ? 24 : 19)
                                .overlay(
                                    Circle().stroke(Color.white, lineWidth: isActive ? 2.6 : 1.1)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 2)
                .padding(.horizontal, 2)
            }

            thicknessToggleButton
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .liquidGlassMedia(
            in: Capsule(),
            tint: Color.black.opacity(0.30),
            interactive: false,
            fallbackFill: Color.black.opacity(0.54)
        )
        .padding(.horizontal, 12)
    }

    private var mosaicParameterBar: some View {
        HStack(spacing: 8) {
            Button {
                Haptics.selection()
                mosaicEraserActive.toggle()
            } label: {
                Image(systemName: eraserSymbolName)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(mosaicEraserActive ? .black : .white)
                    .frame(width: 30, height: 30)
                    .background(mosaicEraserActive ? Color.white : Color.white.opacity(0.14), in: Circle())
            }
            .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.90))
            .accessibilityLabel("马赛克橡皮擦")

            Rectangle()
                .fill(Color.white.opacity(0.24))
                .frame(width: 1, height: 18)

            ForEach(MosaicStyle.allCases, id: \.self) { style in
                let active = mosaicStyle == style && !mosaicEraserActive
                Button {
                    Haptics.selection()
                    mosaicEraserActive = false
                    mosaicStyle = style
                } label: {
                    Text(style.rawValue)
                        .font(.caption.weight(.semibold))
                        .foregroundColor(active ? .black : .white)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .background(active ? Color.white : Color.white.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: 4)

            ForEach([(0, "小"), (1, "中"), (2, "大")], id: \.0) { level, title in
                Button {
                    Haptics.selection()
                    brushSizeLevel = level
                } label: {
                    Text(title)
                        .font(.caption.weight(.semibold))
                        .foregroundColor(brushSizeLevel == level ? .black : .white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(brushSizeLevel == level ? Color.white : Color.white.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .liquidGlassMedia(
            in: Capsule(),
            tint: Color.black.opacity(0.30),
            interactive: false,
            fallbackFill: Color.black.opacity(0.54)
        )
        .padding(.horizontal, 12)
    }

    private var stickerTrayPanel: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                ForEach([(0, "水务印章"), (1, "常用表情")], id: \.0) { idx, title in
                    Button {
                        Haptics.selection()
                        stickerTab = idx
                    } label: {
                        Text(title)
                            .font(.caption.weight(.semibold))
                            .foregroundColor(stickerTab == idx ? .black : .white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(stickerTab == idx ? Color.white : Color.white.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
                Text("点选添加，双指缩放旋转")
                    .font(.caption2)
                    .foregroundColor(.white.opacity(0.62))
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if stickerTab == 0 {
                        ForEach(waterStamps, id: \.self) { stamp in
                            Button {
                                Haptics.selection()
                                addSticker(content: stamp, isBadgeStamp: true)
                            } label: {
                                Text(stamp)
                                    .font(.caption.weight(.semibold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 7)
                                    .background(Color.white.opacity(0.16), in: Capsule())
                                    .overlay(Capsule().stroke(Color.white.opacity(0.24), lineWidth: 0.6))
                            }
                            .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.92))
                        }
                    } else {
                        ForEach(emojiStickers, id: \.self) { emoji in
                            Button {
                                Haptics.selection()
                                addSticker(content: emoji, isBadgeStamp: false)
                            } label: {
                                Text(emoji)
                                    .font(.system(size: 27))
                                    .frame(width: 40, height: 40)
                                    .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.90))
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .liquidGlassMedia(
            in: RoundedRectangle(cornerRadius: 18, style: .continuous),
            tint: Color.black.opacity(0.36),
            interactive: false,
            fallbackFill: Color.black.opacity(0.62)
        )
        .padding(.horizontal, 12)
    }

    private func addSticker(content: String, isBadgeStamp: Bool) {
        pushUndoSnapshot()
        let jitterX = CGFloat.random(in: -0.04...0.04)
        let jitterY = CGFloat.random(in: -0.04...0.04)
        let item = StickerItem(
            content: content,
            isBadgeStamp: isBadgeStamp,
            position: CGPoint(x: 0.5 + jitterX, y: 0.46 + jitterY)
        )
        stickers.append(item)
        selectedTextID = nil
        selectedStickerID = item.id
        activeTool = .none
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
            VStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 19, weight: .medium))
                Text(label)
                    .font(.system(size: 10, weight: .medium))
            }
            .foregroundColor(isActive ? activeAccent : .white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 5)
            .background(
                Capsule().fill(isActive ? activeAccent.opacity(0.22) : Color.clear)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - 裁剪 & 90° 旋转模式（含自由 / 1:1 / 4:3 / 16:9 比例预设 + 液态玻璃底栏）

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

                Path { path in
                    path.addRect(frame)
                    path.addRect(box)
                }
                .fill(Color.black.opacity(0.58), style: FillStyle(eoFill: true))
                .allowsHitTesting(false)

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
                        if handle != .move { cropAspect = .free }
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
        p.move(to: CGPoint(x: box.minX, y: box.minY + len))
        p.addLine(to: CGPoint(x: box.minX, y: box.minY))
        p.addLine(to: CGPoint(x: box.minX + len, y: box.minY))
        p.move(to: CGPoint(x: box.maxX - len, y: box.minY))
        p.addLine(to: CGPoint(x: box.maxX, y: box.minY))
        p.addLine(to: CGPoint(x: box.maxX, y: box.minY + len))
        p.move(to: CGPoint(x: box.minX, y: box.maxY - len))
        p.addLine(to: CGPoint(x: box.minX, y: box.maxY))
        p.addLine(to: CGPoint(x: box.minX + len, y: box.maxY))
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

    private func applyCropAspect(_ aspect: CropAspect) {
        cropAspect = aspect
        guard let targetRatio = aspect.ratio, let working = cropWorkingImage else {
            cropRect = CGRect(x: 0, y: 0, width: 1, height: 1)
            return
        }
        let imgRatio = working.size.width / max(1, working.size.height)
        if imgRatio > targetRatio {
            let normW = targetRatio / imgRatio
            cropRect = CGRect(x: (1 - normW) / 2, y: 0, width: normW, height: 1)
        } else {
            let normH = imgRatio / targetRatio
            cropRect = CGRect(x: 0, y: (1 - normH) / 2, width: 1, height: normH)
        }
    }

    private var cropBottomBar: some View {
        VStack(spacing: 12) {
            // 比例预设 + 旋转90° + 重置
            HStack(spacing: 8) {
                ForEach(CropAspect.allCases, id: \.self) { aspect in
                    Button {
                        Haptics.selection()
                        applyCropAspect(aspect)
                    } label: {
                        Text(aspect.rawValue)
                            .font(.caption.weight(.semibold))
                            .foregroundColor(cropAspect == aspect ? .black : .white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(cropAspect == aspect ? Color.white : Color.white.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                Spacer(minLength: 4)
                Button {
                    Haptics.selection()
                    if let working = cropWorkingImage {
                        cropWorkingImage = working.rotated90Clockwise()
                        cropRect = CGRect(x: 0, y: 0, width: 1, height: 1)
                        cropAspect = .free
                    }
                } label: {
                    Image(systemName: "rotate.right")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 34, height: 30)
                        .background(Color.white.opacity(0.14), in: Capsule())
                }
                .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.90))
                .accessibilityLabel("顺时针旋转90度")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .liquidGlassMedia(
                in: Capsule(),
                tint: Color.black.opacity(0.32),
                interactive: false,
                fallbackFill: Color.black.opacity(0.56)
            )
            .padding(.horizontal, 12)

            AdaptiveGlassContainer(spacing: 12) {
                HStack {
                    Button {
                        Haptics.selection()
                        cropWorkingImage = nil
                        activeTool = .brush
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 44, height: 38)
                            .liquidGlassMedia(in: Capsule(), interactive: true)
                    }
                    .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.92))

                    Spacer()

                    Button {
                        Haptics.selection()
                        cropWorkingImage = renderCompositeImage()
                        cropRect = CGRect(x: 0, y: 0, width: 1, height: 1)
                        cropAspect = .free
                    } label: {
                        Text("还原裁剪")
                            .font(.caption.weight(.medium))
                            .foregroundColor(.white.opacity(0.88))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .liquidGlassMedia(in: Capsule(), interactive: true)
                    }
                    .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))

                    Spacer()

                    EditorConfirmGlassCapsule(title: "确认裁剪", enabled: true) {
                        Haptics.success()
                        commitCrop()
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 8)
        }
        .padding(.top, 10)
        .background(editorBottomBackdrop.ignoresSafeArea(edges: .bottom))
    }

    private func enterCropMode() {
        selectedTextID = nil
        selectedStickerID = nil
        cropWorkingImage = renderCompositeImage()
        cropRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        cropAspect = .free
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
        stickers = []
        selectedTextID = nil
        selectedStickerID = nil
        cropWorkingImage = nil
        activeTool = .brush
    }

    // MARK: - 微信同款文字输入浮层（默认纯色无底字 + 实底/柔底三切换 + 10色 + 水务快捷标签）

    private var textInputOverlay: some View {
        let chosenColor = palette.indices.contains(draftTextColorIndex) ? palette[draftTextColorIndex] : .systemRed
        let darkFg = isLightColor(chosenColor) && draftTextStyle == .solidPill
        return ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)
                .environment(\.colorScheme, .dark)
                .ignoresSafeArea()
            Color.black.opacity(0.56).ignoresSafeArea()

            VStack(spacing: 0) {
                AdaptiveGlassContainer(spacing: 10) {
                    HStack {
                        Button {
                            textFieldFocused = false
                            showTextInput = false
                        } label: {
                            Text("取消")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundColor(.white)
                                .padding(.horizontal, 15)
                                .padding(.vertical, 8)
                                .liquidGlassMedia(in: Capsule(), interactive: true)
                        }
                        .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.92))

                        Spacer()

                        EditorConfirmGlassCapsule(title: "完成", enabled: true) {
                            commitTextInput()
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                Spacer()

                TextField("输入文字（或点下方快捷标签）", text: $draftText)
                    .font(.system(size: 26, weight: .bold))
                    .multilineTextAlignment(.center)
                    .foregroundColor(
                        draftTextStyle == .plain
                            ? Color(uiColor: chosenColor)
                            : (darkFg ? .black : .white)
                    )
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background {
                        if draftTextStyle == .solidPill {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color(uiColor: chosenColor))
                        } else if draftTextStyle == .softPill {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color(uiColor: chosenColor).opacity(0.62))
                        }
                    }
                    .shadow(color: draftTextStyle == .plain ? Color.black.opacity(0.75) : .clear, radius: 3, x: 0, y: 1)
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
                                    .liquidGlassMedia(in: Capsule(), interactive: true)
                            }
                            .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.92))
                        }
                    }
                    .padding(.horizontal, 14)
                }
                .padding(.bottom, 10)

                // 文字风格切换（纯字 / 实底 / 柔底）+ 10 色色板
                HStack(spacing: 10) {
                    Button {
                        Haptics.selection()
                        draftTextStyle = draftTextStyle.next
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: draftTextStyle.iconName)
                                .font(.system(size: 16, weight: .semibold))
                            Text(draftTextStyle.label)
                                .font(.caption2.weight(.semibold))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.16), in: Capsule())
                    }
                    .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.92))
                    .accessibilityLabel("切换文字样式")

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 11) {
                            ForEach(Array(palette.enumerated()), id: \.offset) { idx, col in
                                Button {
                                    Haptics.selection()
                                    draftTextColorIndex = idx
                                } label: {
                                    Circle()
                                        .fill(Color(uiColor: col))
                                        .frame(width: idx == draftTextColorIndex ? 25 : 20,
                                               height: idx == draftTextColorIndex ? 25 : 20)
                                        .overlay(
                                            Circle().stroke(Color.white, lineWidth: idx == draftTextColorIndex ? 2.5 : 1)
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .liquidGlassMedia(
                    in: Capsule(),
                    tint: Color.black.opacity(0.32),
                    interactive: false,
                    fallbackFill: Color.black.opacity(0.56)
                )
                .padding(.horizontal, 14)
                .padding(.bottom, 14)
            }
        }
    }

    private func openNewTextEditor() {
        editingTextID = nil
        draftText = ""
        draftTextColorIndex = selectedColorIndex
        draftTextStyle = .plain
        withAnimation(.easeInOut(duration: 0.16)) { showTextInput = true }
    }

    private func openTextEditor(for item: TextItem) {
        editingTextID = item.id
        draftText = item.text
        draftTextStyle = item.style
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
            texts[idx].style = draftTextStyle
            selectedTextID = id
        } else {
            let newItem = TextItem(
                text: clean,
                position: CGPoint(x: 0.5, y: 0.48),
                scale: 1.0,
                rotationDegrees: 0,
                color: color,
                style: draftTextStyle
            )
            texts.append(newItem)
            selectedTextID = newItem.id
        }
        selectedStickerID = nil
        activeTool = .none
    }

    // MARK: - 撤销 / 重做 / 还原

    private func pushUndoSnapshot() {
        let snap = EditorSnapshot(
            baseImage: baseImage,
            strokes: strokes,
            shapes: shapes,
            texts: texts,
            stickers: stickers
        )
        undoStack.append(snap)
        if undoStack.count > 30 { undoStack.removeFirst() }
        redoStack.removeAll()
    }

    private func undo() {
        guard let prev = undoStack.popLast() else { return }
        redoStack.append(EditorSnapshot(
            baseImage: baseImage, strokes: strokes, shapes: shapes, texts: texts, stickers: stickers
        ))
        baseImage = prev.baseImage
        strokes = prev.strokes
        shapes = prev.shapes
        texts = prev.texts
        stickers = prev.stickers
        selectedTextID = nil
        selectedStickerID = nil
    }

    private func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(EditorSnapshot(
            baseImage: baseImage, strokes: strokes, shapes: shapes, texts: texts, stickers: stickers
        ))
        baseImage = next.baseImage
        strokes = next.strokes
        shapes = next.shapes
        texts = next.texts
        stickers = next.stickers
        selectedTextID = nil
        selectedStickerID = nil
    }

    private func resetAllEdits() {
        pushUndoSnapshot()
        let maxSide: CGFloat = useOriginalQuality ? 2400 : 1600
        baseImage = sourceImage.normalizedUpForEditing(maxSide: maxSide)
        strokes = []
        shapes = []
        texts = []
        stickers = []
        selectedTextID = nil
        selectedStickerID = nil
    }

    // MARK: - 高清合成导出（与实时预览像素级一致，含双模式马赛克 / 贴纸 / 旋转文字）

    private func exportAndFinish() {
        guard !exporting else { return }
        selectedTextID = nil
        selectedStickerID = nil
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

        let pixelStrokes = strokes.filter { $0.mosaicStyle == .pixel }
        let blurStrokes = strokes.filter { $0.mosaicStyle == .blur }
        let pixelImg = pixelStrokes.isEmpty ? nil : (pixelMosaicImage ?? img.pixelatedForMosaic())
        let blurImg = blurStrokes.isEmpty ? nil : (blurMosaicImage ?? img.blurredForMosaic())

        return UIGraphicsImageRenderer(size: size, format: format).image { rendererCtx in
            let cg = rendererCtx.cgContext
            img.draw(in: fullRect)

            // 1) 方块 & 模糊马赛克
            for (group, sourceImg) in [(pixelStrokes, pixelImg), (blurStrokes, blurImg)] {
                guard let sourceImg else { continue }
                for stroke in group {
                    let width = max(12, stroke.widthRatio * minSide * 2.3)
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
                    sourceImg.draw(in: fullRect)
                    cg.restoreGState()
                }
            }

            // 2) 画笔涂鸦
            for stroke in strokes where stroke.mosaicStyle == nil {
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

            // 4) 贴纸 / 印章（支持缩放与旋转）
            for item in stickers {
                let center = CGPoint(x: item.position.x * size.width, y: item.position.y * size.height)
                cg.saveGState()
                cg.translateBy(x: center.x, y: center.y)
                cg.rotate(by: CGFloat(item.rotationDegrees) * .pi / 180.0)
                if item.isBadgeStamp {
                    let fontSize = max(18, minSide * 0.044 * item.scale)
                    let font = UIFont.systemFont(ofSize: fontSize, weight: .bold)
                    let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.white]
                    let ns = NSString(string: item.content)
                    let measured = ns.size(withAttributes: attrs)
                    let padH = max(14, minSide * 0.028 * item.scale)
                    let padV = max(7, minSide * 0.015 * item.scale)
                    let pillRect = CGRect(
                        x: -measured.width / 2 - padH,
                        y: -measured.height / 2 - padV,
                        width: measured.width + padH * 2,
                        height: measured.height + padV * 2
                    )
                    let pill = UIBezierPath(roundedRect: pillRect, cornerRadius: pillRect.height / 2)
                    cg.setFillColor(UIColor.black.withAlphaComponent(0.68).cgColor)
                    cg.addPath(pill.cgPath)
                    cg.fillPath()
                    cg.setStrokeColor(UIColor.white.withAlphaComponent(0.85).cgColor)
                    cg.setLineWidth(max(2, fontSize * 0.06))
                    cg.addPath(pill.cgPath)
                    cg.strokePath()
                    ns.draw(in: CGRect(x: -measured.width / 2, y: -measured.height / 2,
                                       width: measured.width, height: measured.height), withAttributes: attrs)
                } else {
                    let fontSize = max(40, minSide * 0.13 * item.scale)
                    let font = UIFont.systemFont(ofSize: fontSize)
                    let attrs: [NSAttributedString.Key: Any] = [.font: font]
                    let ns = NSString(string: item.content)
                    let measured = ns.size(withAttributes: attrs)
                    ns.draw(in: CGRect(x: -measured.width / 2, y: -measured.height / 2,
                                       width: measured.width, height: measured.height), withAttributes: attrs)
                }
                cg.restoreGState()
            }

            // 5) 文字标注（支持纯字 / 实底 / 柔底 + 缩放 + 旋转）
            for item in texts {
                let fontSize = max(20, minSide * 0.056 * item.scale)
                let font = UIFont.systemFont(ofSize: fontSize, weight: .bold)
                let darkFg = isLightColor(item.color) && item.style == .solidPill
                let textColor: UIColor = item.style == .plain ? item.color : (darkFg ? .black : .white)
                let para = NSMutableParagraphStyle()
                para.alignment = .center
                var attrs: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: textColor,
                    .paragraphStyle: para
                ]
                if item.style == .plain {
                    let shadow = NSShadow()
                    shadow.shadowColor = UIColor.black.withAlphaComponent(0.82)
                    shadow.shadowBlurRadius = max(3, fontSize * 0.14)
                    shadow.shadowOffset = CGSize(width: 0, height: max(1.5, fontSize * 0.05))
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
                cg.saveGState()
                cg.translateBy(x: center.x, y: center.y)
                cg.rotate(by: CGFloat(item.rotationDegrees) * .pi / 180.0)
                if item.style != .plain {
                    let padH: CGFloat = max(12, fontSize * 0.45)
                    let padV: CGFloat = max(6, fontSize * 0.24)
                    let bgRect = CGRect(
                        x: -measured.width / 2 - padH,
                        y: -measured.height / 2 - padV,
                        width: measured.width + padH * 2,
                        height: measured.height + padV * 2
                    )
                    let fillColor = item.style == .solidPill ? item.color : item.color.withAlphaComponent(0.62)
                    cg.setFillColor(fillColor.cgColor)
                    let pill = UIBezierPath(roundedRect: bgRect, cornerRadius: max(8, fontSize * 0.28))
                    cg.addPath(pill.cgPath)
                    cg.fillPath()
                }
                let textRect = CGRect(
                    x: -measured.width / 2,
                    y: -measured.height / 2,
                    width: measured.width,
                    height: measured.height
                )
                ns.draw(in: textRect, withAttributes: attrs)
                cg.restoreGState()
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

    private func pointToSegmentDistance(p: CGPoint, a: CGPoint, b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let lenSq = dx * dx + dy * dy
        guard lenSq > 1e-8 else { return hypot(p.x - a.x, p.y - a.y) }
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lenSq))
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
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
