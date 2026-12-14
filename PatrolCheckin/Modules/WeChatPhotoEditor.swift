import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import CryptoKit
import Photos
import PhotosUI
import SwiftUI
import UIKit

// MARK: - 暗光画质增强模式（夜班巡检 / SV30 刻度清晰化）

enum PhotoEnhancementMode: Int, CaseIterable, Equatable {
    case original = 0
    case auto = 1
    case nightBoost = 2

    var label: String {
        switch self {
        case .original: return "关闭"
        case .auto: return "自动清晰"
        case .nightBoost: return "夜班提亮"
        }
    }

    var iconName: String {
        switch self {
        case .original: return "photo"
        case .auto: return "wand.and.stars"
        case .nightBoost: return "sun.max.fill"
        }
    }
}

// MARK: - 上传照片草稿模型（带精确指纹防重 + 原图/标清双档 + 缓存 JPEG）

struct UploadPhotoDraft: Identifiable {
    let id: UUID
    let assetID: String?
    var image: UIImage
    /// 压缩存储高分辨率原图 JPEG（~300–500 KB），避免每张照片常驻 24 MB 未压缩 RGBA 位图引发 OOM
    var originalJPEGData: Data?
    var jpegData: Data?
    var fingerprint: String?
    var isEdited: Bool
    var useOriginalQuality: Bool

    init(id: UUID = UUID(),
         assetID: String? = nil,
         image: UIImage,
         originalJPEGData: Data? = nil,
         jpegData: Data? = nil,
         fingerprint: String? = nil,
         isEdited: Bool = false,
         useOriginalQuality: Bool = false) {
        self.id = id
        self.assetID = assetID
        self.image = image
        self.originalJPEGData = originalJPEGData
        self.jpegData = jpegData
        self.fingerprint = fingerprint
        self.isEdited = isEdited
        self.useOriginalQuality = useOriginalQuality
    }

    func loadOriginalImage() -> UIImage {
        if let originalJPEGData, let decoded = UIImage(data: originalJPEGData) {
            return decoded
        }
        return image
    }

    static func make(from rawImage: UIImage,
                     id: UUID = UUID(),
                     assetID: String? = nil,
                     quality: CGFloat = 0.75,
                     isEdited: Bool = false,
                     useOriginalQuality: Bool = false,
                     preservedOriginalJPEGData: Data? = nil) async -> UploadPhotoDraft {
        await Task.detached(priority: .userInitiated) {
            let hiRes = rawImage.normalizedUpForEditing(maxSide: 2400)
            let standard = hiRes.normalizedUpForEditing(maxSide: 1600)
            let activeImg = useOriginalQuality ? hiRes : standard
            let encQuality: CGFloat = useOriginalQuality ? 0.92 : quality
            let data = activeImg.jpegData(compressionQuality: encQuality)
            let originalData = preservedOriginalJPEGData ?? (useOriginalQuality ? data : hiRes.jpegData(compressionQuality: 0.88))
            // 标清且压缩比同为 0.75 时直接复用编码字节计算指纹，避免重复 JPEG 编码
            let hashData: Data? = (!useOriginalQuality && abs(quality - 0.75) < 0.01)
                ? data
                : (standard.jpegData(compressionQuality: 0.75) ?? data)
            let hash = hashData.map(Self.sha256Hex)
            return UploadPhotoDraft(
                id: id,
                assetID: assetID,
                image: activeImg,
                originalJPEGData: originalData,
                jpegData: data,
                fingerprint: hash,
                isEdited: isEdited,
                useOriginalQuality: useOriginalQuality
            )
        }.value
    }

    /// 切换「原图 / 标清」时按当前清晰度重新编码 JPEG（保持原有指纹、未编辑原图和编辑状态）
    func withQualityMode(original: Bool, standardQuality: CGFloat = 0.75) async -> UploadPhotoDraft {
        if useOriginalQuality == original && jpegData != nil { return self }
        let currentOrigData = originalJPEGData
        let fallbackImg = image
        let currentID = id
        let currentAssetID = assetID
        let currentFingerprint = fingerprint
        let edited = isEdited
        return await Task.detached(priority: .userInitiated) {
            let base = currentOrigData.flatMap(UIImage.init(data:)) ?? fallbackImg
            let target = original ? base.normalizedUpForEditing(maxSide: 2400)
                                  : base.normalizedUpForEditing(maxSide: 1600)
            let data = target.jpegData(compressionQuality: original ? 0.92 : standardQuality)
            return UploadPhotoDraft(
                id: currentID,
                assetID: currentAssetID,
                image: target,
                originalJPEGData: currentOrigData,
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
        let seenAssets = Set(existing.compactMap(\.assetID).filter { !$0.isEmpty })
        let seenHashes = Set(existing.compactMap(\.fingerprint).filter { !$0.isEmpty })
        return deduplicate(incoming: incoming, existingAssetIDs: seenAssets, existingFingerprints: seenHashes)
    }

    /// 轻量级去重重载：仅比对资产 ID 与 SHA-256 指纹集合，避免巡检长会话常驻历史照片位图内存
    static func deduplicate(incoming: [UploadPhotoDraft],
                            existingAssetIDs: Set<String>,
                            existingFingerprints: Set<String>) -> (accepted: [UploadPhotoDraft], skipped: Int) {
        var seenAssets = existingAssetIDs
        var seenHashes = existingFingerprints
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
        format.preferredRange = .standard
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
        format.preferredRange = .standard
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
        filter.inputImage = ciInput.clampedToExtent()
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

    /// 一键画质增强（自动清晰 / 夜班暗光提亮），GPU CoreImage 加速
    nonisolated func applyingEnhancement(_ mode: PhotoEnhancementMode) -> UIImage {
        guard mode != .original else { return self }
        let base = normalizedUpForEditing(maxSide: 2800)
        guard let cg = base.cgImage else { return base }
        let input = CIImage(cgImage: cg)
        var current = input

        switch mode {
        case .original:
            return base
        case .auto:
            let controls = CIFilter.colorControls()
            controls.inputImage = current
            controls.brightness = 0.03
            controls.contrast = 1.09
            controls.saturation = 1.08
            if let out = controls.outputImage { current = out }

            let sharpen = CIFilter.sharpenLuminance()
            sharpen.inputImage = current
            sharpen.sharpness = 0.45
            if let out = sharpen.outputImage { current = out }
        case .nightBoost:
            let exp = CIFilter.exposureAdjust()
            exp.inputImage = current
            exp.ev = 0.55
            if let out = exp.outputImage { current = out }

            if let hs = CIFilter(name: "CIHighlightShadowAdjust") {
                hs.setValue(current, forKey: kCIInputImageKey)
                hs.setValue(0.45, forKey: "inputShadowAmount")
                hs.setValue(0.95, forKey: "inputHighlightAmount")
                if let out = hs.outputImage { current = out }
            }

            let sharpen = CIFilter.sharpenLuminance()
            sharpen.inputImage = current
            sharpen.sharpness = 0.50
            if let out = sharpen.outputImage { current = out }
        }

        let cropped = current.cropped(to: input.extent)
        guard let outCG = Self.sharedFilterCIContext.createCGImage(cropped, from: input.extent) else {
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
        picker.view.backgroundColor = .systemBackground
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: PHPickerViewController, context: Context) {
        context.coordinator.parent = self
    }
    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        var parent: OrderedPhotoLibraryPicker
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

struct SingleCameraDraftPicker: View {
    var quality: CGFloat = 0.75
    var onStartImport: () -> Void = {}
    let onComplete: (UploadPhotoDraft?) -> Void
    @Environment(\.dismiss) private var dismiss

    private var isCameraDenied: Bool {
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else { return false }
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        return status == .denied || status == .restricted
    }

    var body: some View {
        if isCameraDenied {
            ZStack {
                Color.black.ignoresSafeArea()
                VStack(spacing: 16) {
                    Image(systemName: "camera.fill")
                        .font(.system(size: 36, weight: .semibold))
                        .foregroundColor(.white.opacity(0.9))
                        .frame(width: 72, height: 72)
                        .background(Color.white.opacity(0.12), in: Circle())
                    Text("未开启相机权限")
                        .font(.headline)
                        .foregroundColor(.white)
                    Text("请在「系统设置 → 运营管理 → 相机」中允许访问相机，以便现场拍照上传。")
                        .font(.subheadline)
                        .foregroundColor(.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                    HStack(spacing: 12) {
                        Button {
                            dismiss()
                            onComplete(nil)
                        } label: {
                            Text("返回")
                                .font(.subheadline.weight(.medium))
                                .foregroundColor(.white)
                                .padding(.horizontal, 22)
                                .padding(.vertical, 10)
                                .liquidGlassMedia(in: Capsule(), tint: Color.black.opacity(0.28), interactive: true, fallbackFill: Color.white.opacity(0.16))
                        }
                        .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))

                        Button {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        } label: {
                            Text("前往设置")
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 22)
                                .padding(.vertical, 10)
                                .background(C.bar, in: Capsule())
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
                    }
                    .padding(.top, 4)
                }
            }
            .preferredColorScheme(.dark)
        } else {
            CameraImagePickerRepresentable(
                quality: quality,
                onStartImport: onStartImport,
                onComplete: onComplete
            )
            .ignoresSafeArea()
            .background(Color.black.ignoresSafeArea())
        }
    }
}

private struct CameraImagePickerRepresentable: UIViewControllerRepresentable {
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

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {
        context.coordinator.parent = self
    }
    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        var parent: CameraImagePickerRepresentable
        private var didFinish = false

        init(parent: CameraImagePickerRepresentable) { self.parent = parent }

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

// MARK: - 双代原生玻璃按钮组件（iOS 26/27 纯净液态玻璃 + iOS 15–25 经典暗色磨砂玻璃，零微信绿）

private struct EditorConfirmGlassCapsule: View {
    let title: String
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(enabled ? .white : .white.opacity(0.45))
                .padding(.horizontal, 18)
                .padding(.vertical, 9)
                .liquidGlassMedia(
                    in: Capsule(),
                    tint: enabled ? Color.white.opacity(0.22) : Color.black.opacity(0.20),
                    interactive: enabled,
                    fallbackFill: enabled ? Color.white.opacity(0.26) : Color.black.opacity(0.42)
                )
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
                    .foregroundColor(isOriginal ? Color(hex: 0x60A5FA) : .white.opacity(0.85))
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

// MARK: - 选图预览页（全屏左右滑 + 放大平移 + 左下「编辑」 + 中间「原图」 + 右下液态玻璃确认键）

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
    @State private var confirmDiscardBatch = false
    @State private var qualityToggledByUser = false

    private let activeAccent = Color(hex: 0x60A5FA)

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
                    Button { onCancel() } label: {
                        Text("返回")
                            .foregroundColor(.white)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 10)
                            .liquidGlassMedia(
                                in: Capsule(),
                                tint: Color.black.opacity(0.28),
                                interactive: true,
                                fallbackFill: Color.black.opacity(0.48)
                            )
                    }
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
        .preferredColorScheme(.dark)
        .statusBarHidden(true)
        .alert("放弃当前编辑？", isPresented: $confirmDiscardBatch) {
            Button("继续编辑", role: .cancel) {}
            Button("放弃", role: .destructive) { onCancel() }
        } message: {
            Text("已标注或编辑的照片尚未保存，确定放弃吗？")
        }
        .fullScreenCover(isPresented: Binding(
            get: { editingIndex != nil },
            set: { if !$0 { editingIndex = nil } }
        )) {
            if let idx = editingIndex, drafts.indices.contains(idx) {
                let target = drafts[idx]
                WeChatPhotoEditorView(
                    sourceImage: target.loadOriginalImage(),
                    useOriginalQuality: Binding(
                        get: { useOriginalQuality },
                        set: { newVal in
                            if useOriginalQuality != newVal {
                                qualityToggledByUser = true
                                useOriginalQuality = newVal
                            }
                        }
                    ),
                    onCancel: { editingIndex = nil },
                    onFinish: { editedImage in
                        editingIndex = nil
                        processingOverlayText = "正在保存编辑…"
                        Task {
                            let updated = await UploadPhotoDraft.make(
                                from: editedImage,
                                id: target.id,
                                assetID: target.assetID,
                                isEdited: true,
                                useOriginalQuality: useOriginalQuality
                            )
                            if let writeIdx = drafts.firstIndex(where: { $0.id == target.id }) {
                                drafts[writeIdx] = updated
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
                    } else if drafts.contains(where: \.isEdited) {
                        confirmDiscardBatch = true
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
            .ignoresSafeArea(edges: [.top, .horizontal])
        )
    }

    private var bottomBar: some View {
        VStack(spacing: 12) {
            if drafts.count > 1 {
                ScrollViewReader { proxy in
                    HStack {
                        Spacer(minLength: 0)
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
                                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
                                    .accessibilityLabel("第 \(idx + 1) 张\(item.isEdited ? "，已编辑" : "")")
                                    .accessibilityAddTraits(idx == currentIndex ? .isSelected : [])
                                    .id(item.id)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                        }
                        .fixedSize(horizontal: drafts.count <= 5, vertical: false)
                        .liquidGlassMedia(
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous),
                            tint: Color.black.opacity(0.32),
                            interactive: false,
                            fallbackFill: Color.black.opacity(0.54)
                        )
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 14)
                    .onAppear {
                        if drafts.indices.contains(currentIndex) {
                            proxy.scrollTo(drafts[currentIndex].id, anchor: .center)
                        }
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

            AdaptiveGlassContainer(spacing: 10) {
                HStack(spacing: 10) {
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
                            .liquidGlassMedia(
                                in: Capsule(),
                                tint: Color.black.opacity(0.28),
                                interactive: false,
                                fallbackFill: Color.black.opacity(0.52)
                            )
                    }

                    Spacer(minLength: 4)

                    if !drafts.isEmpty && !isCurrentLocked {
                        OriginalQualityTogglePill(isOriginal: Binding(
                            get: { useOriginalQuality },
                            set: { newVal in
                                if useOriginalQuality != newVal {
                                    qualityToggledByUser = true
                                    useOriginalQuality = newVal
                                }
                            }
                        ))
                    }

                    Spacer(minLength: 4)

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
            .ignoresSafeArea(edges: [.bottom, .horizontal])
        )
    }

    private func confirmAndClose() {
        guard processingOverlayText == nil else { return }
        let needsReencode = qualityToggledByUser
            && drafts.contains { !lockedIDs.contains($0.id) && $0.useOriginalQuality != useOriginalQuality }
        if !needsReencode {
            onConfirm(drafts)
            return
        }
        processingOverlayText = useOriginalQuality ? "正在准备原图…" : "正在优化画质…"
        Task {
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
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    private func clampedOffset(_ raw: CGSize, in size: CGSize, scale: CGFloat) -> CGSize {
        guard scale > 1.02, image.size.width > 0, image.size.height > 0, size.width > 0, size.height > 0 else { return .zero }
        let fitRatio = min(size.width / image.size.width, size.height / image.size.height)
        let fittedW = image.size.width * fitRatio
        let fittedH = image.size.height * fitRatio
        let maxX = max(0, (fittedW * scale - size.width) * 0.5)
        let maxY = max(0, (fittedH * scale - size.height) * 0.5)
        return CGSize(
            width: max(-maxX, min(maxX, raw.width)),
            height: max(-maxY, min(maxY, raw.height))
        )
    }

    var body: some View {
        GeometryReader { geo in
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(width: geo.size.width, height: geo.size.height)
                .scaleEffect(scale)
                .offset(offset)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture()
                        .onChanged { value in
                            let raw = CGSize(
                                width: lastOffset.width + value.translation.width,
                                height: lastOffset.height + value.translation.height
                            )
                            offset = clampedOffset(raw, in: geo.size, scale: scale)
                        }
                        .onEnded { _ in
                            lastOffset = offset
                        },
                    including: scale > 1.02 ? .all : .none
                )
                .simultaneousGesture(
                    MagnificationGesture()
                        .onChanged { value in
                            let next = max(1.0, min(4.0, lastScale * value))
                            scale = next
                            offset = clampedOffset(lastOffset, in: geo.size, scale: next)
                        }
                        .onEnded { _ in
                            if scale <= 1.03 {
                                withAnimation(.spring(response: 0.24, dampingFraction: 0.85)) {
                                    scale = 1.0
                                    lastScale = 1.0
                                    offset = .zero
                                    lastOffset = .zero
                                }
                            } else {
                                lastScale = scale
                                lastOffset = offset
                            }
                        }
                )
                .onTapGesture(count: 2) {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                        if scale > 1.05 {
                            scale = 1.0
                            lastScale = 1.0
                            offset = .zero
                            lastOffset = .zero
                        } else {
                            scale = 2.5
                            lastScale = 2.5
                            offset = .zero
                            lastOffset = .zero
                        }
                    }
                }
        }
    }
}

// MARK: - 旗舰微信级双代液态玻璃图片编辑器
// 支持：画布全局双指缩放/旋转 + 单指角标手柄缩放旋转 + 实时大小滑块 + 4风格醒目大字 + 一键工程时间/SV30水印
//       + 箭头/方框/圆圈/序号①②③标注 + 橡皮擦 + 双模式马赛克 + 裁剪旋转 + 一键夜班提亮增强 + 30步撤销重做

struct WeChatPhotoEditorView: View {
    enum Tool: Equatable {
        case none
        case brush
        case text
        case shape
        case sticker
        case mosaic
        case crop
        case enhance
    }

    enum ShapeKind: String, CaseIterable {
        case arrow = "箭头"
        case rect = "方框"
        case ellipse = "圆圈"
        case numberBadge = "序号"

        var iconName: String {
            switch self {
            case .arrow: return "arrow.up.right"
            case .rect: return "rectangle"
            case .ellipse: return "circle"
            case .numberBadge: return "number.circle.fill"
            }
        }
    }

    enum MosaicStyle: String, CaseIterable {
        case pixel = "方块"
        case blur = "模糊"
    }

    enum TextStyle: Int, CaseIterable {
        case plain = 0       // 无底色粗字（微信默认，带清晰暗影）
        case outlined = 1    // 高对比醒目描边字（亮/暗背景都清晰）
        case solidPill = 2   // 实心色块胶囊底色
        case softPill = 3    // 半透明色块胶囊底色

        var next: TextStyle {
            TextStyle(rawValue: (rawValue + 1) % Self.allCases.count) ?? .plain
        }

        var iconName: String {
            switch self {
            case .plain: return "a.square"
            case .outlined: return "textformat"
            case .solidPill: return "a.square.fill"
            case .softPill: return "textformat.alt"
            }
        }

        var label: String {
            switch self {
            case .plain: return "纯字"
            case .outlined: return "描边"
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
        var number: Int = 1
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
        var enhancementMode: PhotoEnhancementMode
        var strokes: [BrushStroke]
        var shapes: [ShapeItem]
        var texts: [TextItem]
        var stickers: [StickerItem]
    }

    let sourceImage: UIImage
    @Binding var useOriginalQuality: Bool
    let onCancel: () -> Void
    let onFinish: (UIImage) -> Void

    private let activeAccent = Color(hex: 0x60A5FA)
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    private let paletteNames = ["白色", "黑色", "红色", "橙色", "黄色", "嫩绿色", "翠绿色", "天蓝色", "深蓝色", "紫色"]
    /// 10 色专业色板：白/黑/红/橙/黄/浅绿/翠绿/天蓝/深蓝/紫
    private let palette: [UIColor] = [
        .white,
        UIColor(red: 0.11, green: 0.11, blue: 0.12, alpha: 1),
        UIColor(red: 0.98, green: 0.30, blue: 0.30, alpha: 1),
        UIColor(red: 0.99, green: 0.60, blue: 0.16, alpha: 1),
        UIColor(red: 1.00, green: 0.80, blue: 0.02, alpha: 1),
        UIColor(red: 0.56, green: 0.85, blue: 0.16, alpha: 1),
        UIColor(red: 0.04, green: 0.76, blue: 0.42, alpha: 1),
        UIColor(red: 0.11, green: 0.67, blue: 0.98, alpha: 1),
        UIColor(red: 0.18, green: 0.44, blue: 0.96, alpha: 1),
        UIColor(red: 0.65, green: 0.34, blue: 0.92, alpha: 1)
    ]
    private let quickWaterChips = [
        "1分钟", "2分钟", "3分钟", "4分钟", "5分钟",
        "10分钟", "15分钟", "30分钟", "SV30", "SV120",
        "药剂投加", "进水口", "出水口", "曝气池", "正常", "异常", "待处理", "已整改"
    ]
    private let sv30QuickWatermarks = [
        "SV30 · 1分钟", "SV30 · 2分钟", "SV30 · 3分钟", "SV30 · 4分钟", "SV30 · 5分钟",
        "SV30 · 10分钟", "SV30 · 15分钟", "SV30 · 30分钟", "SV120"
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

    private static let minTextScale: CGFloat = 0.45
    private static let maxTextScale: CGFloat = 4.5
    private static let minStickerScale: CGFloat = 0.45
    private static let maxStickerScale: CGFloat = 4.0
    nonisolated private static let baseTextRatio: CGFloat = 0.078
    nonisolated private static let baseStampRatio: CGFloat = 0.052
    nonisolated private static let baseEmojiRatio: CGFloat = 0.15

    @State private var initialNormalizedImage: UIImage
    @State private var baseImage: UIImage
    @State private var baseImageRevision: Int = 0
    @State private var enhancementMode: PhotoEnhancementMode = .original
    @State private var enhancedBaseImage: UIImage?
    @State private var enhancedCacheTag: (revision: Int, mode: PhotoEnhancementMode)?
    @State private var pixelMosaicImage: UIImage?
    @State private var pixelCacheTag: (revision: Int, mode: PhotoEnhancementMode)?
    @State private var blurMosaicImage: UIImage?
    @State private var blurCacheTag: (revision: Int, mode: PhotoEnhancementMode)?
    @State private var strokes: [BrushStroke] = []
    @State private var shapes: [ShapeItem] = []
    @State private var texts: [TextItem] = []
    @State private var stickers: [StickerItem] = []

    @State private var undoStack: [EditorSnapshot] = []
    @State private var redoStack: [EditorSnapshot] = []

    @State private var activeTool: Tool = .brush
    @State private var selectedColorIndex: Int = 2 // 默认醒目红
    @State private var brushSizeLevel: Int = 1     // 0 细, 1 中, 2 粗
    @State private var brushEraserActive = false
    @State private var mosaicEraserActive = false
    @State private var mosaicStyle: MosaicStyle = .pixel
    @State private var shapeKind: ShapeKind = .arrow
    @State private var stickerTab = 0              // 0 快捷水印, 1 水务印章, 2 常用表情

    // 绘制中临时态
    @State private var activeStroke: BrushStroke?
    @State private var activeShape: ShapeItem?
    @State private var eraserPushedUndoInCurrentDrag = false

    // 文字 / 贴纸交互态（支持画布全局双指缩放旋转 + 单指角标手柄缩放旋转 + 拖拽至底部删除）
    @State private var selectedTextID: UUID?
    @State private var selectedStickerID: UUID?
    @State private var dragStartPos: CGPoint?
    @State private var pinchStartScale: CGFloat?
    @State private var rotateStartDeg: Double?
    @State private var handleStartDist: CGFloat?
    @State private var handleStartAngle: Double?
    @State private var handleStartScale: CGFloat?
    @State private var handleStartRot: Double?
    @State private var isSliderAdjusting = false
    @State private var draggingOverlayToTrash = false
    @State private var hoveringTrashZone = false

    // 文字输入浮层态
    @State private var showTextInput = false
    @State private var editingTextID: UUID?
    @State private var draftText = ""
    @State private var draftTextColorIndex = 2
    @State private var draftTextStyle: TextStyle = .plain
    @State private var draftTextScale: CGFloat = 1.0
    @FocusState private var textFieldFocused: Bool

    // 裁剪旋转态
    @State private var cropWorkingImage: UIImage?
    @State private var cropRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    @State private var cropAspect: CropAspect = .free
    @State private var cropDragStartRect: CGRect?
    @State private var activeCropHandle: CropHandle?

    @State private var exporting = false
    @State private var processingCrop = false
    @State private var rootHeight: CGFloat = 800
    @State private var confirmDiscardEdits = false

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
        let maxSide: CGFloat = 2400
        let normalized = sourceImage.normalizedUpForEditing(maxSide: maxSide)
        _initialNormalizedImage = State(initialValue: normalized)
        _baseImage = State(initialValue: normalized)
    }

    private var displayBaseImage: UIImage {
        enhancementMode == .original ? baseImage : (enhancedBaseImage ?? baseImage)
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

    private var nextBadgeNumber: Int {
        let maxNum = shapes.filter { $0.kind == .numberBadge }.map(\.number).max() ?? 0
        return maxNum + 1
    }

    private var hasSelectedOverlay: Bool {
        selectedTextID != nil || selectedStickerID != nil
    }

    private var selectedTextItem: TextItem? {
        guard let id = selectedTextID else { return nil }
        return texts.first { $0.id == id }
    }

    private var selectedStickerItem: StickerItem? {
        guard let id = selectedStickerID else { return nil }
        return stickers.first { $0.id == id }
    }

    private var hasAnyEdits: Bool {
        !undoStack.isEmpty || enhancementMode != .original
            || !strokes.isEmpty || !shapes.isEmpty || !texts.isEmpty || !stickers.isEmpty
    }

    private struct RenderCacheKey: Equatable {
        let baseRevision: Int
        let enhanceRaw: Int
        let needsPixelMosaic: Bool
        let needsBlurMosaic: Bool
    }

    private var needsPixelMosaic: Bool {
        (activeTool == .mosaic && mosaicStyle == .pixel)
            || strokes.contains { $0.mosaicStyle == .pixel }
    }

    private var needsBlurMosaic: Bool {
        (activeTool == .mosaic && mosaicStyle == .blur)
            || strokes.contains { $0.mosaicStyle == .blur }
    }

    var body: some View {
        GeometryReader { rootGeo in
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
                        .opacity(draggingOverlayToTrash ? 0.14 : 1.0)
                        .allowsHitTesting(!draggingOverlayToTrash)
                        .animation(.easeOut(duration: 0.16), value: draggingOverlayToTrash)
                }
            }

            // 拖拽文字/贴纸时的底部红色删除区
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

            if exporting || processingCrop {
                Color.black.opacity(0.38).ignoresSafeArea()
                HStack(spacing: 10) {
                    ProgressView().tint(.white)
                    Text(processingCrop ? "正在处理图片…" : "正在生成图片…")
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
        .coordinateSpace(name: "editorRootSpace")
        .onAppear { rootHeight = max(200, rootGeo.size.height) }
        .onChange(of: rootGeo.size.height) { h in rootHeight = max(200, h) }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(true)
        .alert("放弃当前编辑？", isPresented: $confirmDiscardEdits) {
            Button("继续编辑", role: .cancel) {}
            Button("放弃", role: .destructive) { onCancel() }
        } message: {
            Text("当前涂鸦、标注或裁剪尚未保存，确定放弃吗？")
        }
        .task(id: RenderCacheKey(
            baseRevision: baseImageRevision,
            enhanceRaw: enhancementMode.rawValue,
            needsPixelMosaic: needsPixelMosaic,
            needsBlurMosaic: needsBlurMosaic
        )) {
            let current = baseImage
            let rev = baseImageRevision
            let mode = enhancementMode
            let wantPixel = needsPixelMosaic
            let wantBlur = needsBlurMosaic
            let result = await Task.detached(priority: .userInitiated) { () -> (UIImage?, UIImage?, UIImage?) in
                let enhanced = mode == .original ? nil : current.applyingEnhancement(mode)
                let src = enhanced ?? current
                let pixel = wantPixel ? src.pixelatedForMosaic() : nil
                let blur = wantBlur ? src.blurredForMosaic() : nil
                return (enhanced, pixel, blur)
            }.value
            guard !Task.isCancelled else { return }
            enhancedBaseImage = result.0
            enhancedCacheTag = result.0 != nil ? (rev, mode) : nil
            if wantPixel {
                pixelMosaicImage = result.1
                pixelCacheTag = result.1 != nil ? (rev, mode) : nil
            } else {
                pixelMosaicImage = nil
                pixelCacheTag = nil
            }
            if wantBlur {
                blurMosaicImage = result.2
                blurCacheTag = result.2 != nil ? (rev, mode) : nil
            } else {
                blurMosaicImage = nil
                blurCacheTag = nil
            }
        }
    }

    // MARK: - 顶部栏（液态玻璃 取消 + 共享胶囊 撤销/重做）

    private var editorTopBar: some View {
        AdaptiveGlassContainer(spacing: 10) {
            HStack {
                Button {
                    Haptics.selection()
                    if hasAnyEdits {
                        confirmDiscardEdits = true
                    } else {
                        onCancel()
                    }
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

                if hasSelectedOverlay {
                    Text("双指捏合 / 拖右下角缩放")
                        .font(.caption2.weight(.medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                        .foregroundColor(.white.opacity(0.84))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .liquidGlassMedia(
                            in: Capsule(),
                            tint: Color.black.opacity(0.28),
                            interactive: false,
                            fallbackFill: Color.black.opacity(0.52)
                        )
                        .transition(.opacity)
                }

                Spacer()

                HStack(spacing: 2) {
                    Button {
                        Haptics.selection()
                        undo()
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundColor(undoStack.isEmpty ? .white.opacity(0.30) : .white)
                            .frame(width: 44, height: 40)
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.88))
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
                            .frame(width: 44, height: 40)
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.88))
                    .disabled(redoStack.isEmpty)
                    .accessibilityLabel("重做")
                }
                .padding(.horizontal, 4)
                .liquidGlassMedia(
                    in: Capsule(),
                    tint: Color.black.opacity(0.28),
                    interactive: false,
                    fallbackFill: Color.black.opacity(0.48)
                )
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 4)
    }

    // MARK: - 中央主画布（全局双指缩放/旋转选中文字或贴纸 + 单指角标手柄 + 涂鸦/标注/马赛克）

    private var editorCanvas: some View {
        GeometryReader { geo in
            let frame = aspectFitRect(imageSize: displayBaseImage.size, in: geo.size, inset: 8)
            ZStack(alignment: .topLeading) {
                Image(uiImage: displayBaseImage)
                    .resizable()
                    .frame(width: frame.width, height: frame.height)
                    .position(x: frame.midX, y: frame.midY)

                // 静态已落笔图层：仅在 strokes / shapes / 马赛克底图变化时重绘，避免拖动实时笔触时 120Hz 全量重合成
                Canvas { context, _ in
                    let minSide = min(frame.width, frame.height)
                    let pixelStrokes = strokes.filter { $0.mosaicStyle == .pixel }
                    let blurStrokes = strokes.filter { $0.mosaicStyle == .blur }
                    let paintStrokes = strokes.filter { $0.mosaicStyle == nil }

                    if !pixelStrokes.isEmpty, let mosaicImg = pixelMosaicImage {
                        drawMosaicLayer(strokes: pixelStrokes, source: mosaicImg, in: frame, minSide: minSide, context: &context)
                    }
                    if !blurStrokes.isEmpty, let blurImg = blurMosaicImage {
                        drawMosaicLayer(strokes: blurStrokes, source: blurImg, in: frame, minSide: minSide, context: &context)
                    }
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
                    for shape in shapes {
                        drawShape(shape, in: frame, minSide: minSide, context: &context)
                    }
                }
                .allowsHitTesting(false)

                // 实时手势叠加层：仅绘制当前正在拖动的一笔或一个图形（满帧 120Hz 零卡顿）
                if activeStroke != nil || activeShape != nil {
                    Canvas { context, _ in
                        let minSide = min(frame.width, frame.height)
                        if let stroke = activeStroke {
                            if stroke.mosaicStyle == .pixel, let mosaicImg = pixelMosaicImage {
                                drawMosaicLayer(strokes: [stroke], source: mosaicImg, in: frame, minSide: minSide, context: &context)
                            } else if stroke.mosaicStyle == .blur, let blurImg = blurMosaicImage {
                                drawMosaicLayer(strokes: [stroke], source: blurImg, in: frame, minSide: minSide, context: &context)
                            } else if stroke.mosaicStyle == nil {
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
                        }
                        if let shape = activeShape {
                            drawShape(shape, in: frame, minSide: minSide, context: &context)
                        }
                    }
                    .allowsHitTesting(false)
                }

                // 贴纸 / 印章层（绘图/标注/马赛克模式下关闭命中，防止误拖干扰下笔）
                let drawingActive = activeTool == .brush || activeTool == .mosaic || activeTool == .shape
                ForEach(stickers) { item in
                    stickerOverlayView(item, in: frame, canvasSize: geo.size)
                        .allowsHitTesting(!drawingActive)
                }

                // 文字 / 水印标注层
                ForEach(texts) { item in
                    textAnnotationView(item, in: frame, canvasSize: geo.size)
                        .allowsHitTesting(!drawingActive)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .coordinateSpace(name: "editorCanvasSpace")
            .contentShape(Rectangle())
            // 仅在激活绘制工具且未进行双指缩放时启用画布涂鸦/标注手势
            .gesture(
                canvasGesture(in: frame),
                including: (activeTool == .brush || activeTool == .mosaic || activeTool == .shape) ? .all : .none
            )
            // 画布全局双指缩放（选中文字/贴纸后在画布任意空白处都能丝滑捏合放大缩小，彻底解决小文字捏不到痛点！）
            .simultaneousGesture(
                MagnificationGesture()
                    .onChanged { value in
                        guard hasSelectedOverlay else { return }
                        activeStroke = nil
                        activeShape = nil
                        if draggingOverlayToTrash {
                            draggingOverlayToTrash = false
                            hoveringTrashZone = false
                            dragStartPos = nil
                        }
                        applyPinchScaleToSelectedOverlay(value)
                    }
                    .onEnded { _ in
                        pinchStartScale = nil
                    }
            )
            // 画布全局双指旋转（附带 0°/±90°/±180° 轻磁吸摆正）
            .simultaneousGesture(
                RotationGesture()
                    .onChanged { angle in
                        guard hasSelectedOverlay else { return }
                        activeStroke = nil
                        activeShape = nil
                        if draggingOverlayToTrash {
                            draggingOverlayToTrash = false
                            hoveringTrashZone = false
                            dragStartPos = nil
                        }
                        applyRotationToSelectedOverlay(angle.degrees)
                    }
                    .onEnded { _ in
                        rotateStartDeg = nil
                    }
            )
            .onTapGesture {
                selectedTextID = nil
                selectedStickerID = nil
            }
        }
        .clipped()
    }

    private func applyPinchScaleToSelectedOverlay(_ factor: CGFloat) {
        if let id = selectedTextID, let idx = texts.firstIndex(where: { $0.id == id }) {
            if pinchStartScale == nil {
                if rotateStartDeg == nil { pushUndoSnapshot() }
                pinchStartScale = texts[idx].scale
            }
            if let base = pinchStartScale {
                texts[idx].scale = max(Self.minTextScale, min(Self.maxTextScale, base * factor))
            }
        } else if let id = selectedStickerID, let idx = stickers.firstIndex(where: { $0.id == id }) {
            if pinchStartScale == nil {
                if rotateStartDeg == nil { pushUndoSnapshot() }
                pinchStartScale = stickers[idx].scale
            }
            if let base = pinchStartScale {
                stickers[idx].scale = max(Self.minStickerScale, min(Self.maxStickerScale, base * factor))
            }
        }
    }

    private func applyRotationToSelectedOverlay(_ deltaDegrees: Double) {
        if let id = selectedTextID, let idx = texts.firstIndex(where: { $0.id == id }) {
            if rotateStartDeg == nil {
                if pinchStartScale == nil { pushUndoSnapshot() }
                rotateStartDeg = texts[idx].rotationDegrees
            }
            if let base = rotateStartDeg {
                texts[idx].rotationDegrees = snappedAngle(base + deltaDegrees)
            }
        } else if let id = selectedStickerID, let idx = stickers.firstIndex(where: { $0.id == id }) {
            if rotateStartDeg == nil {
                if pinchStartScale == nil { pushUndoSnapshot() }
                rotateStartDeg = stickers[idx].rotationDegrees
            }
            if let base = rotateStartDeg {
                stickers[idx].rotationDegrees = snappedAngle(base + deltaDegrees)
            }
        }
    }

    private func snappedAngle(_ raw: Double) -> Double {
        let normalized = raw.truncatingRemainder(dividingBy: 360)
        for snap in [-360.0, -270.0, -180.0, -90.0, 0.0, 90.0, 180.0, 270.0, 360.0] {
            if abs(normalized - snap) <= 3.5 {
                return abs(snap) == 360.0 ? 0.0 : snap
            }
        }
        return raw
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
                guard pinchStartScale == nil && rotateStartDeg == nil else { return }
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
                    guard shapeKind != .numberBadge else { return }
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
            .onEnded { value in
                eraserPushedUndoInCurrentDrag = false
                if activeTool == .shape && shapeKind == .numberBadge && pinchStartScale == nil && rotateStartDeg == nil {
                    let norm = normalize(value.location, in: frame)
                    selectedTextID = nil
                    selectedStickerID = nil
                    pushUndoSnapshot()
                    shapes.append(ShapeItem(
                        kind: .numberBadge,
                        start: norm,
                        end: norm,
                        color: selectedColor,
                        widthRatio: currentBrushWidthRatio,
                        number: nextBadgeNumber
                    ))
                    Haptics.selection()
                    return
                }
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

    /// 橡皮擦命中检测：擦除手指划过的涂鸦笔画 / 标注（含圆圈与序号点）/ 马赛克笔画
    private func eraseHitStrokesAndShapes(at norm: CGPoint, mosaicOnly: Bool) {
        let hitRadius: CGFloat = 0.045
        let hitStrokeIDs = Set(strokes.compactMap { stroke -> UUID? in
            let isMosaic = stroke.mosaicStyle != nil
            guard isMosaic == mosaicOnly else { return nil }
            let pts = stroke.points
            guard !pts.isEmpty else { return nil }
            if pts.count == 1 {
                return hypot(pts[0].x - norm.x, pts[0].y - norm.y) <= hitRadius ? stroke.id : nil
            }
            for i in 1..<pts.count {
                if pointToSegmentDistance(p: norm, a: pts[i - 1], b: pts[i]) <= hitRadius {
                    return stroke.id
                }
            }
            return nil
        })
        let hitShapeIDs: Set<UUID> = mosaicOnly ? [] : Set(shapes.compactMap { shape -> UUID? in
            switch shape.kind {
            case .arrow:
                return pointToSegmentDistance(p: norm, a: shape.start, b: shape.end) <= hitRadius ? shape.id : nil
            case .rect:
                let r = CGRect(x: min(shape.start.x, shape.end.x), y: min(shape.start.y, shape.end.y),
                               width: abs(shape.end.x - shape.start.x), height: abs(shape.end.y - shape.start.y))
                let nearH = (abs(norm.y - r.minY) <= hitRadius || abs(norm.y - r.maxY) <= hitRadius)
                    && norm.x >= r.minX - hitRadius && norm.x <= r.maxX + hitRadius
                let nearV = (abs(norm.x - r.minX) <= hitRadius || abs(norm.x - r.maxX) <= hitRadius)
                    && norm.y >= r.minY - hitRadius && norm.y <= r.maxY + hitRadius
                return (nearH || nearV) ? shape.id : nil
            case .ellipse:
                let r = CGRect(x: min(shape.start.x, shape.end.x), y: min(shape.start.y, shape.end.y),
                               width: abs(shape.end.x - shape.start.x), height: abs(shape.end.y - shape.start.y))
                let rx = max(0.01, r.width / 2)
                let ry = max(0.01, r.height / 2)
                let nx = (norm.x - r.midX) / rx
                let ny = (norm.y - r.midY) / ry
                let dist = hypot(nx, ny)
                let radialTol = hitRadius / max(0.02, min(rx, ry))
                return abs(dist - 1.0) <= min(0.85, radialTol) ? shape.id : nil
            case .numberBadge:
                return hypot(norm.x - shape.start.x, norm.y - shape.start.y) <= hitRadius * 1.15 ? shape.id : nil
            }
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

    // MARK: - 贴纸 / 印章图层（带角标删除、复制、单指拖拽缩放旋转手柄）

    @ViewBuilder
    private func stickerOverlayView(_ item: StickerItem, in frame: CGRect, canvasSize: CGSize) -> some View {
        let minSide = min(frame.width, frame.height)
        let pos = denormalize(item.position, in: frame)
        let isSelected = selectedStickerID == item.id

        Group {
            if item.isBadgeStamp {
                Text(item.content)
                    .font(.system(size: max(15, minSide * Self.baseStampRatio * item.scale), weight: .bold))
                    .foregroundColor(.white)
                    .padding(.horizontal, max(11, minSide * 0.032 * item.scale))
                    .padding(.vertical, max(6, minSide * 0.017 * item.scale))
                    .background(Color.black.opacity(0.68), in: Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.88), lineWidth: 1.4))
            } else {
                Text(item.content)
                    .font(.system(size: max(32, minSide * Self.baseEmojiRatio * item.scale)))
                    .shadow(color: Color.black.opacity(0.35), radius: 3, x: 0, y: 1)
            }
        }
        .padding(8)
        .overlay {
            if isSelected {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Color.black.opacity(0.55), lineWidth: 2.4)
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Color.white.opacity(0.95), style: StrokeStyle(lineWidth: 1.4, dash: [5, 3]))
                }
                .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topLeading) {
            if isSelected {
                cornerDeleteHandle {
                    Haptics.selection()
                    pushUndoSnapshot()
                    stickers.removeAll { $0.id == item.id }
                    selectedStickerID = nil
                }
                .offset(x: -17, y: -17)
            }
        }
        .overlay(alignment: .bottomLeading) {
            if isSelected {
                cornerDuplicateHandle {
                    duplicateSticker(item)
                }
                .offset(x: -17, y: 17)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if isSelected {
                cornerScaleRotateHandle(
                    center: pos,
                    currentScale: item.scale,
                    currentRotation: item.rotationDegrees,
                    minScale: Self.minStickerScale,
                    maxScale: Self.maxStickerScale
                ) { nextScale, nextRot in
                    if let idx = stickers.firstIndex(where: { $0.id == item.id }) {
                        stickers[idx].scale = nextScale
                        stickers[idx].rotationDegrees = nextRot
                    }
                }
                .offset(x: 19, y: 19)
            }
        }
        .rotationEffect(.degrees(item.rotationDegrees))
        .position(pos)
        .onTapGesture {
            selectedTextID = nil
            selectedStickerID = item.id
            activeTool = .none
        }
        .gesture(
            DragGesture(coordinateSpace: .named("editorRootSpace"))
                .onChanged { value in
                    guard pinchStartScale == nil && rotateStartDeg == nil else { return }
                    selectedTextID = nil
                    selectedStickerID = item.id
                    if dragStartPos == nil {
                        pushUndoSnapshot()
                        dragStartPos = item.position
                    }
                    draggingOverlayToTrash = true
                    let inTrash = value.location.y > max(120, rootHeight - 108)
                    if inTrash != hoveringTrashZone {
                        hoveringTrashZone = inTrash
                        Haptics.selection()
                    }
                    guard let origin = dragStartPos,
                          let idx = stickers.firstIndex(where: { $0.id == item.id }) else { return }
                    let nx = origin.x + value.translation.width / max(1, frame.width)
                    let ny = origin.y + value.translation.height / max(1, frame.height)
                    stickers[idx].position = CGPoint(x: max(0.03, min(0.97, nx)),
                                                     y: max(0.03, min(0.97, ny)))
                }
                .onEnded { _ in
                    if hoveringTrashZone {
                        Haptics.light()
                        stickers.removeAll { $0.id == item.id }
                        selectedStickerID = nil
                    }
                    dragStartPos = nil
                    draggingOverlayToTrash = false
                    hoveringTrashZone = false
                }
        )
    }

    // MARK: - 文字 / 水印图层（大号清晰默认字体 + 4 风格 + 角标删除/复制/单指缩放旋转手柄）

    @ViewBuilder
    private func textAnnotationView(_ item: TextItem, in frame: CGRect, canvasSize: CGSize) -> some View {
        let minSide = min(frame.width, frame.height)
        let fontSize = max(18, minSide * Self.baseTextRatio * item.scale)
        let pos = denormalize(item.position, in: frame)
        let isSelected = selectedTextID == item.id
        let isDarkText = Self.isLightColor(item.color) && (item.style == .solidPill || item.style == .softPill)
        let strokeColor: Color = Self.isLightColor(item.color) ? Color.black.opacity(0.92) : Color.white.opacity(0.94)

        ZStack {
            if item.style == .outlined {
                // 4 向实描边（实时预览与导出完全一致，亮/暗照片都极度醒目）
                let d = max(1.2, fontSize * 0.055)
                ForEach(0..<4, id: \.self) { dir in
                    let dx: CGFloat = (dir == 0 ? d : (dir == 1 ? -d : 0))
                    let dy: CGFloat = (dir == 2 ? d : (dir == 3 ? -d : 0))
                    Text(item.text)
                        .font(.system(size: fontSize, weight: .bold))
                        .foregroundColor(strokeColor)
                        .multilineTextAlignment(.center)
                        .offset(x: dx, y: dy)
                        .accessibilityHidden(true)
                }
            }
            Text(item.text)
                .font(.system(size: fontSize, weight: .bold))
                .foregroundColor(
                    (item.style == .plain || item.style == .outlined)
                        ? Color(uiColor: item.color)
                        : (isDarkText ? .black : .white)
                )
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: max(120, frame.width * 0.90))
        .padding(.horizontal, (item.style == .plain || item.style == .outlined) ? 8 : max(12, fontSize * 0.44))
        .padding(.vertical, (item.style == .plain || item.style == .outlined) ? 6 : max(6, fontSize * 0.24))
        .background {
            if item.style == .solidPill {
                RoundedRectangle(cornerRadius: max(7, fontSize * 0.28), style: .continuous)
                    .fill(Color(uiColor: item.color))
            } else if item.style == .softPill {
                RoundedRectangle(cornerRadius: max(7, fontSize * 0.28), style: .continuous)
                    .fill(Color(uiColor: item.color).opacity(0.66))
            }
        }
        .shadow(color: item.style == .plain ? Color.black.opacity(0.85) : .clear, radius: 3.2, x: 0, y: 1.4)
        .overlay {
            if isSelected {
                ZStack {
                    RoundedRectangle(cornerRadius: max(8, fontSize * 0.3), style: .continuous)
                        .stroke(Color.black.opacity(0.55), lineWidth: 2.4)
                    RoundedRectangle(cornerRadius: max(8, fontSize * 0.3), style: .continuous)
                        .stroke(Color.white.opacity(0.95), style: StrokeStyle(lineWidth: 1.4, dash: [5, 3]))
                }
                .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topLeading) {
            if isSelected {
                cornerDeleteHandle {
                    Haptics.selection()
                    pushUndoSnapshot()
                    texts.removeAll { $0.id == item.id }
                    selectedTextID = nil
                }
                .offset(x: -17, y: -17)
            }
        }
        .overlay(alignment: .bottomLeading) {
            if isSelected {
                cornerDuplicateHandle {
                    duplicateText(item)
                }
                .offset(x: -17, y: 17)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if isSelected {
                cornerScaleRotateHandle(
                    center: pos,
                    currentScale: item.scale,
                    currentRotation: item.rotationDegrees,
                    minScale: Self.minTextScale,
                    maxScale: Self.maxTextScale
                ) { nextScale, nextRot in
                    if let idx = texts.firstIndex(where: { $0.id == item.id }) {
                        texts[idx].scale = nextScale
                        texts[idx].rotationDegrees = nextRot
                    }
                }
                .offset(x: 19, y: 19)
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
                activeTool = .none
            }
        }
        .gesture(
            DragGesture(coordinateSpace: .named("editorRootSpace"))
                .onChanged { value in
                    guard pinchStartScale == nil && rotateStartDeg == nil else { return }
                    selectedStickerID = nil
                    selectedTextID = item.id
                    if dragStartPos == nil {
                        pushUndoSnapshot()
                        dragStartPos = item.position
                    }
                    draggingOverlayToTrash = true
                    let inTrash = value.location.y > max(120, rootHeight - 108)
                    if inTrash != hoveringTrashZone {
                        hoveringTrashZone = inTrash
                        Haptics.selection()
                    }
                    guard let origin = dragStartPos,
                          let idx = texts.firstIndex(where: { $0.id == item.id }) else { return }
                    let nx = origin.x + value.translation.width / max(1, frame.width)
                    let ny = origin.y + value.translation.height / max(1, frame.height)
                    texts[idx].position = CGPoint(x: max(0.03, min(0.97, nx)),
                                                  y: max(0.03, min(0.97, ny)))
                }
                .onEnded { _ in
                    if hoveringTrashZone {
                        Haptics.light()
                        texts.removeAll { $0.id == item.id }
                        selectedTextID = nil
                    }
                    dragStartPos = nil
                    draggingOverlayToTrash = false
                    hoveringTrashZone = false
                }
        )
    }

    private func cornerDeleteHandle(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(.white)
                .frame(width: 24, height: 24)
                .background(Color.red, in: Circle())
                .overlay(Circle().stroke(Color.white, lineWidth: 1.4))
                .shadow(color: .black.opacity(0.4), radius: 3, y: 1)
                .padding(6)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("删除")
    }

    private func cornerDuplicateHandle(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "plus.square.on.square")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.white)
                .frame(width: 24, height: 24)
                .background(Color.black.opacity(0.75), in: Circle())
                .overlay(Circle().stroke(Color.white.opacity(0.9), lineWidth: 1.2))
                .shadow(color: .black.opacity(0.4), radius: 3, y: 1)
                .padding(6)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("复制一份")
    }

    private func cornerScaleRotateHandle(center: CGPoint,
                                         currentScale: CGFloat,
                                         currentRotation: Double,
                                         minScale: CGFloat,
                                         maxScale: CGFloat,
                                         onUpdate: @escaping (CGFloat, Double) -> Void) -> some View {
        Image(systemName: "arrow.up.left.and.arrow.down.right")
            .font(.system(size: 11, weight: .bold))
            .foregroundColor(.black)
            .frame(width: 26, height: 26)
            .background(Color.white, in: Circle())
            .overlay(Circle().stroke(Color.black.opacity(0.22), lineWidth: 1))
            .shadow(color: .black.opacity(0.45), radius: 3, y: 1)
            .padding(8)
            .contentShape(Circle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .named("editorCanvasSpace"))
                    .onChanged { value in
                        if handleStartDist == nil {
                            pushUndoSnapshot()
                            handleStartDist = max(20, hypot(value.startLocation.x - center.x, value.startLocation.y - center.y))
                            handleStartAngle = atan2(Double(value.startLocation.y - center.y), Double(value.startLocation.x - center.x))
                            handleStartScale = currentScale
                            handleStartRot = currentRotation
                        }
                        guard let startDist = handleStartDist,
                              let startAngle = handleStartAngle,
                              let startScale = handleStartScale,
                              let startRot = handleStartRot else { return }
                        let curDist = max(14, hypot(value.location.x - center.x, value.location.y - center.y))
                        let curAngle = atan2(Double(value.location.y - center.y), Double(value.location.x - center.x))
                        let nextScale = max(minScale, min(maxScale, startScale * (curDist / startDist)))
                        let deltaDeg = (curAngle - startAngle) * 180.0 / .pi
                        onUpdate(nextScale, snappedAngle(startRot + deltaDeg))
                    }
                    .onEnded { _ in
                        handleStartDist = nil
                        handleStartAngle = nil
                        handleStartScale = nil
                        handleStartRot = nil
                    }
            )
            .accessibilityLabel("拖拽缩放和旋转")
    }

    private func duplicateText(_ item: TextItem) {
        Haptics.selection()
        pushUndoSnapshot()
        let copy = TextItem(
            text: item.text,
            position: CGPoint(x: min(0.92, item.position.x + 0.04), y: min(0.92, item.position.y + 0.05)),
            scale: item.scale,
            rotationDegrees: item.rotationDegrees,
            color: item.color,
            style: item.style
        )
        texts.append(copy)
        selectedTextID = copy.id
        selectedStickerID = nil
    }

    private func duplicateSticker(_ item: StickerItem) {
        Haptics.selection()
        pushUndoSnapshot()
        let copy = StickerItem(
            content: item.content,
            isBadgeStamp: item.isBadgeStamp,
            position: CGPoint(x: min(0.92, item.position.x + 0.04), y: min(0.92, item.position.y + 0.05)),
            scale: item.scale,
            rotationDegrees: item.rotationDegrees
        )
        stickers.append(copy)
        selectedStickerID = copy.id
        selectedTextID = nil
    }

    // MARK: - 底部自适应双代工具栏（选中文字/贴纸实时大小滑块 + 7 大专业快捷工具）

    private var editorBottomPanel: some View {
        VStack(spacing: 9) {
            // 1) 上下文参数面板：选中文字/贴纸时优先显示实时缩放与样式条
            if let selText = selectedTextItem {
                selectedTextInspectorBar(selText)
            } else if let selSticker = selectedStickerItem {
                selectedStickerInspectorBar(selSticker)
            } else if activeTool == .brush || activeTool == .shape {
                brushAndShapeParameterBar
            } else if activeTool == .mosaic {
                mosaicParameterBar
            } else if activeTool == .sticker {
                stickerTrayPanel
            } else if activeTool == .enhance {
                enhanceParameterBar
            }

            // 2) 主工具栏（7 大高频实用工具：画笔 / 文字 / 标注 / 贴纸水印 / 马赛克 / 裁剪 / 增强）
            HStack(spacing: 0) {
                toolIconButton(tool: .brush, icon: "pencil.tip", label: "画笔") {
                    selectedTextID = nil
                    selectedStickerID = nil
                    activeTool = activeTool == .brush ? .none : .brush
                }
                toolIconButton(tool: .text, icon: "t.square", label: "文字") {
                    openNewTextEditor()
                }
                toolIconButton(tool: .shape, icon: "arrow.up.right.square", label: "标注") {
                    selectedTextID = nil
                    selectedStickerID = nil
                    activeTool = activeTool == .shape ? .none : .shape
                }
                toolIconButton(tool: .sticker, icon: "face.smiling", label: "贴纸") {
                    selectedTextID = nil
                    selectedStickerID = nil
                    activeTool = activeTool == .sticker ? .none : .sticker
                }
                toolIconButton(tool: .mosaic, icon: "checkerboard.rectangle", label: "马赛克") {
                    selectedTextID = nil
                    selectedStickerID = nil
                    activeTool = activeTool == .mosaic ? .none : .mosaic
                }
                toolIconButton(tool: .crop, icon: "crop.rotate", label: "裁剪") {
                    enterCropMode()
                }
                toolIconButton(tool: .enhance, icon: "wand.and.stars", label: "增强", highlighted: enhancementMode != .original) {
                    selectedTextID = nil
                    selectedStickerID = nil
                    activeTool = activeTool == .enhance ? .none : .enhance
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .liquidGlassMedia(
                in: Capsule(),
                tint: Color.black.opacity(0.32),
                interactive: false,
                fallbackFill: Color.black.opacity(0.56)
            )
            .padding(.horizontal, 10)

            // 3) 底部确认行：还原 | 原图开关 | 纯净液态玻璃「完成」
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
                .ignoresSafeArea(edges: [.bottom, .horizontal])
        )
    }

    // MARK: - 选中文字实时快捷编辑条（单手拇指滑块放大缩小 + 4 风格 + 10 色 + 改字/摆正/复制）

    private func selectedTextInspectorBar(_ item: TextItem) -> some View {
        let scaleBinding = Binding<Double>(
            get: { Double(item.scale) },
            set: { next in
                if let idx = texts.firstIndex(where: { $0.id == item.id }) {
                    texts[idx].scale = CGFloat(next)
                }
            }
        )
        return VStack(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    Haptics.selection()
                    pushUndoSnapshot()
                    if let idx = texts.firstIndex(where: { $0.id == item.id }) {
                        texts[idx].scale = max(Self.minTextScale, texts[idx].scale - 0.20)
                    }
                } label: {
                    Text("A-")
                        .font(.caption.weight(.bold))
                        .foregroundColor(.white)
                        .frame(width: 28, height: 26)
                        .background(Color.white.opacity(0.16), in: Capsule())
                }
                .buttonStyle(.plain)

                Slider(
                    value: scaleBinding,
                    in: Double(Self.minTextScale)...Double(Self.maxTextScale),
                    onEditingChanged: { editing in
                        if editing && !isSliderAdjusting {
                            pushUndoSnapshot()
                            isSliderAdjusting = true
                        } else if !editing {
                            isSliderAdjusting = false
                        }
                    }
                )
                .tint(.white)

                Button {
                    Haptics.selection()
                    pushUndoSnapshot()
                    if let idx = texts.firstIndex(where: { $0.id == item.id }) {
                        texts[idx].scale = min(Self.maxTextScale, texts[idx].scale + 0.20)
                    }
                } label: {
                    Text("A+")
                        .font(.caption.weight(.bold))
                        .foregroundColor(.white)
                        .frame(width: 28, height: 26)
                        .background(Color.white.opacity(0.16), in: Capsule())
                }
                .buttonStyle(.plain)

                Text("\(Int(round(item.scale * 100)))%")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundColor(.white.opacity(0.88))
                    .frame(width: 38, alignment: .trailing)
            }

            HStack(spacing: 7) {
                Button {
                    Haptics.selection()
                    openTextEditor(for: item)
                } label: {
                    Label("改字", systemImage: "pencil")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.16), in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    Haptics.selection()
                    pushUndoSnapshot()
                    if let idx = texts.firstIndex(where: { $0.id == item.id }) {
                        texts[idx].style = texts[idx].style.next
                    }
                } label: {
                    Text(item.style.label)
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(C.bar, in: Capsule())
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.92))

                if abs(item.rotationDegrees) > 1 {
                    Button {
                        Haptics.selection()
                        pushUndoSnapshot()
                        if let idx = texts.firstIndex(where: { $0.id == item.id }) {
                            texts[idx].rotationDegrees = 0
                        }
                    } label: {
                        Text("摆正")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color.white.opacity(0.16), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        ForEach(Array(palette.enumerated()), id: \.offset) { idx, col in
                            let isCur = col == item.color
                            Button {
                                Haptics.selection()
                                pushUndoSnapshot()
                                if let tIdx = texts.firstIndex(where: { $0.id == item.id }) {
                                    texts[tIdx].color = col
                                }
                            } label: {
                                Circle()
                                    .fill(Color(uiColor: col))
                                    .frame(width: isCur ? 22 : 18, height: isCur ? 22 : 18)
                                    .overlay(Circle().stroke(Color.black.opacity(0.35), lineWidth: 1))
                                    .overlay(Circle().stroke(Color.white, lineWidth: isCur ? 2.4 : 1))
                                    .frame(width: 32, height: 32)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(paletteNames.indices.contains(idx) ? paletteNames[idx] : "颜色 \(idx + 1)")
                            .accessibilityAddTraits(isCur ? .isSelected : [])
                        }
                    }
                    .padding(.vertical, 1)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .liquidGlassMedia(
            in: RoundedRectangle(cornerRadius: 18, style: .continuous),
            tint: Color.black.opacity(0.36),
            interactive: false,
            fallbackFill: Color.black.opacity(0.64)
        )
        .padding(.horizontal, 12)
    }

    private func selectedStickerInspectorBar(_ item: StickerItem) -> some View {
        let scaleBinding = Binding<Double>(
            get: { Double(item.scale) },
            set: { next in
                if let idx = stickers.firstIndex(where: { $0.id == item.id }) {
                    stickers[idx].scale = CGFloat(next)
                }
            }
        )
        return HStack(spacing: 8) {
            Text("大小")
                .font(.caption2.weight(.semibold))
                .foregroundColor(.white.opacity(0.85))
            Slider(
                value: scaleBinding,
                in: Double(Self.minStickerScale)...Double(Self.maxStickerScale),
                onEditingChanged: { editing in
                    if editing && !isSliderAdjusting {
                        pushUndoSnapshot()
                        isSliderAdjusting = true
                    } else if !editing {
                        isSliderAdjusting = false
                    }
                }
            )
            .tint(.white)

            Text("\(Int(round(item.scale * 100)))%")
                .font(.caption2.weight(.semibold).monospacedDigit())
                .foregroundColor(.white.opacity(0.88))
                .frame(width: 36, alignment: .trailing)

            if abs(item.rotationDegrees) > 1 {
                Button {
                    Haptics.selection()
                    pushUndoSnapshot()
                    if let idx = stickers.firstIndex(where: { $0.id == item.id }) {
                        stickers[idx].rotationDegrees = 0
                    }
                } label: {
                    Text("摆正")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.16), in: Capsule())
                }
                .buttonStyle(.plain)
            }

            Button {
                duplicateSticker(item)
            } label: {
                Text("复制")
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.16), in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .liquidGlassMedia(
            in: Capsule(),
            tint: Color.black.opacity(0.36),
            interactive: false,
            fallbackFill: Color.black.opacity(0.62)
        )
        .padding(.horizontal, 12)
    }

    private var editorBottomBackdrop: some View {
        LinearGradient(
            colors: [Color.black.opacity(0.0), Color.black.opacity(0.54), Color.black.opacity(0.82)],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private var eraserSymbolName: String {
        if #available(iOS 16.0, *) { return "eraser.line.dashed" }
        return "delete.left"
    }

    private var brushAndShapeParameterBar: some View {
        VStack(spacing: 7) {
            if activeTool == .shape {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(ShapeKind.allCases, id: \.self) { kind in
                            Button {
                                Haptics.selection()
                                shapeKind = kind
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: kind.iconName)
                                        .font(.system(size: 11, weight: .semibold))
                                    Text(kind.rawValue)
                                        .font(.caption2.weight(.semibold))
                                        .lineLimit(1)
                                }
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundColor(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(shapeKind == kind ? C.bar : Color.white.opacity(0.14), in: Capsule())
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.92))
                        }
                        if shapeKind == .numberBadge {
                            Text("轻点落号 \(nextBadgeNumber)")
                                .font(.caption2.monospacedDigit())
                                .foregroundColor(.white.opacity(0.76))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.leading, 4)
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                if activeTool == .brush {
                    Button {
                        Haptics.selection()
                        brushEraserActive.toggle()
                    } label: {
                        Image(systemName: eraserSymbolName)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 30, height: 30)
                            .background(brushEraserActive ? C.bar : Color.white.opacity(0.14), in: Circle())
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.90))
                    .accessibilityLabel(brushEraserActive ? "关闭橡皮擦" : "橡皮擦")

                    Rectangle()
                        .fill(Color.white.opacity(0.24))
                        .frame(width: 1, height: 18)
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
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
                                    .overlay(Circle().stroke(Color.black.opacity(0.35), lineWidth: 1))
                                    .overlay(
                                        Circle().stroke(Color.white, lineWidth: isActive ? 2.6 : 1.1)
                                    )
                                    .frame(width: 32, height: 32)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(paletteNames.indices.contains(idx) ? paletteNames[idx] : "颜色 \(idx + 1)")
                            .accessibilityAddTraits(isActive ? .isSelected : [])
                        }
                    }
                    .padding(.vertical, 1)
                }

                thicknessToggleButton
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .liquidGlassMedia(
            in: RoundedRectangle(cornerRadius: activeTool == .shape ? 18 : 24, style: .continuous),
            tint: Color.black.opacity(0.32),
            interactive: false,
            fallbackFill: Color.black.opacity(0.56)
        )
        .padding(.horizontal, 12)
    }

    private var enhanceParameterBar: some View {
        HStack(spacing: 8) {
            ForEach(PhotoEnhancementMode.allCases, id: \.self) { mode in
                let active = enhancementMode == mode
                Button {
                    guard enhancementMode != mode else { return }
                    Haptics.selection()
                    pushUndoSnapshot()
                    // 原子替换缓存：不预先清零，避免切换增强模式时画面短暂闪烁回原图与马赛克消失
                    enhancementMode = mode
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: mode.iconName)
                            .font(.system(size: 12, weight: .semibold))
                        Text(mode.label)
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(active ? C.bar : Color.white.opacity(0.14), in: Capsule())
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .liquidGlassMedia(
            in: Capsule(),
            tint: Color.black.opacity(0.32),
            interactive: false,
            fallbackFill: Color.black.opacity(0.56)
        )
        .padding(.horizontal, 12)
    }

    private var mosaicParameterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Button {
                    Haptics.selection()
                    mosaicEraserActive.toggle()
                } label: {
                    Image(systemName: eraserSymbolName)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 34, height: 34)
                        .background(mosaicEraserActive ? C.bar : Color.white.opacity(0.14), in: Circle())
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.90))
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
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundColor(.white)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(active ? C.bar : Color.white.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.92))
                }

                Rectangle()
                    .fill(Color.white.opacity(0.24))
                    .frame(width: 1, height: 18)

                ForEach([(0, "小"), (1, "中"), (2, "大")], id: \.0) { level, title in
                    Button {
                        Haptics.selection()
                        brushSizeLevel = level
                    } label: {
                        Text(title)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(brushSizeLevel == level ? C.bar : Color.white.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.92))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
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
            HStack(spacing: 6) {
                ForEach([(0, "快捷水印"), (1, "水务印章"), (2, "表情")], id: \.0) { idx, title in
                    Button {
                        Haptics.selection()
                        stickerTab = idx
                    } label: {
                        Text(title)
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 5)
                            .background(stickerTab == idx ? C.bar : Color.white.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.92))
                }
                Spacer()
                Text("添加后可拖缩放")
                    .font(.caption2)
                    .foregroundColor(.white.opacity(0.62))
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if stickerTab == 0 {
                        // 一键精确时间水印 + 一键厂区工程水印 + 一键 SV30 计时卡
                        Button {
                            Haptics.selection()
                            addQuickWatermarkText(Self.currentTimestampText(), position: CGPoint(x: 0.5, y: 0.80), style: .softPill, scale: 0.72)
                        } label: {
                            Label("当前时间", systemImage: "clock.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 7)
                                .background(C.bar.opacity(0.85), in: Capsule())
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.92))

                        Button {
                            Haptics.selection()
                            addQuickWatermarkText(Self.currentEngineeringWatermarkText(), position: CGPoint(x: 0.5, y: 0.80), style: .softPill, scale: 0.66)
                        } label: {
                            Label("厂区工程水印", systemImage: "checkmark.seal.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 7)
                                .background(C.bar.opacity(0.85), in: Capsule())
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.92))

                        ForEach(sv30QuickWatermarks, id: \.self) { label in
                            Button {
                                Haptics.selection()
                                addQuickWatermarkText(label, position: CGPoint(x: 0.5, y: 0.16), style: .outlined, scale: 1.05)
                            } label: {
                                Text(label)
                                    .font(.caption.weight(.semibold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 7)
                                    .background(Color.white.opacity(0.16), in: Capsule())
                                    .overlay(Capsule().stroke(Color.white.opacity(0.24), lineWidth: 0.6))
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.92))
                        }
                    } else if stickerTab == 1 {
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
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.92))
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
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.90))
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

    private static let watermarkFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    static func currentTimestampText(date: Date = Date()) -> String {
        watermarkFormatter.string(from: date)
    }

    @MainActor
    static func currentEngineeringWatermarkText(date: Date = Date()) -> String {
        let ts = currentTimestampText(date: date)
        let userCaption = Net.shared.caption.trimmingCharacters(in: .whitespacesAndNewlines)
        var plantName = ""
        let persisted = PersistedSession.load()
        let uid = persisted?.userid ?? Net.shared.userid
        let activeUnit = persisted?.unit ?? Net.shared.bizid
        if !uid.isEmpty,
           let data = UserDefaults.standard.data(forKey: "com.patrol.checkin.orgUnits.\(Net.server).\(uid)"),
           let units = try? JSONDecoder().decode([OrgUnit].self, from: data),
           let matched = units.first(where: { $0.id == activeUnit }) {
            plantName = matched.name
        }
        let headerParts = [plantName, userCaption].filter { !$0.isEmpty }
        if headerParts.isEmpty {
            return ts
        }
        return "\(headerParts.joined(separator: " · "))\n\(ts)"
    }

    private func addQuickWatermarkText(_ content: String, position: CGPoint, style: TextStyle, scale: CGFloat) {
        pushUndoSnapshot()
        let color: UIColor = (style == .softPill) ? UIColor(red: 0.11, green: 0.11, blue: 0.12, alpha: 1) : selectedColor
        let item = TextItem(
            text: content,
            position: position,
            scale: scale,
            rotationDegrees: 0,
            color: color,
            style: style
        )
        texts.append(item)
        selectedStickerID = nil
        selectedTextID = item.id
        activeTool = .none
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

    private func toolIconButton(tool: Tool, icon: String, label: String, highlighted: Bool = false, action: @escaping () -> Void) -> some View {
        let isActive = activeTool == tool
        return Button {
            Haptics.selection()
            action()
        } label: {
            VStack(spacing: 2.5) {
                Image(systemName: icon)
                    .font(.system(size: 17.5, weight: .medium))
                Text(label)
                    .font(.system(size: 9.5, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundColor(isActive ? activeAccent : (highlighted ? Color(hex: 0x60A5FA) : .white))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 5)
            .background(
                Capsule().fill(isActive ? activeAccent.opacity(0.22) : Color.clear)
            )
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.90))
    }

    // MARK: - 裁剪 & 90° 旋转模式

    private var cropModeCanvas: some View {
        GeometryReader { geo in
            let working = cropWorkingImage ?? displayBaseImage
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

                let gridPath = Path { path in
                    path.addRect(box)
                    for i in 1...2 {
                        let t = CGFloat(i) / 3.0
                        path.move(to: CGPoint(x: box.minX + box.width * t, y: box.minY))
                        path.addLine(to: CGPoint(x: box.minX + box.width * t, y: box.maxY))
                        path.move(to: CGPoint(x: box.minX, y: box.minY + box.height * t))
                        path.addLine(to: CGPoint(x: box.maxX, y: box.minY + box.height * t))
                    }
                }
                gridPath
                    .stroke(Color.black.opacity(0.45), lineWidth: 2.0)
                    .allowsHitTesting(false)
                gridPath
                    .stroke(Color.white.opacity(0.85), lineWidth: 0.9)
                    .allowsHitTesting(false)

                let brackets = cropCornerBrackets(box: box)
                brackets
                    .stroke(Color.black.opacity(0.55), style: StrokeStyle(lineWidth: 5.0, lineCap: .square))
                    .allowsHitTesting(false)
                brackets
                    .stroke(Color.white, style: StrokeStyle(lineWidth: 3.0, lineCap: .square))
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
                        let imgRatio = (cropWorkingImage?.size.width ?? frame.width) / max(1, cropWorkingImage?.size.height ?? frame.height)
                        cropRect = updatedCropRect(from: startRect, handle: handle, dx: dx, dy: dy,
                                                   lockedRatio: cropAspect.ratio, imageRatio: imgRatio)
                        if handle == .top || handle == .bottom || handle == .left || handle == .right {
                            cropAspect = .free
                        }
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

    private func updatedCropRect(from r: CGRect, handle: CropHandle, dx: CGFloat, dy: CGFloat,
                                 lockedRatio: CGFloat? = nil, imageRatio: CGFloat = 1) -> CGRect {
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
        if let targetRatio = lockedRatio,
           [.topLeft, .topRight, .bottomLeft, .bottomRight].contains(handle) {
            let normRatio = max(0.01, targetRatio / max(0.01, imageRatio))
            let anchorX = (handle == .topLeft || handle == .bottomLeft) ? r.maxX : r.minX
            let anchorY = (handle == .topLeft || handle == .topRight) ? r.maxY : r.minY
            let maxAvailW = (handle == .topLeft || handle == .bottomLeft) ? anchorX : (1 - anchorX)
            let maxAvailH = (handle == .topLeft || handle == .topRight) ? anchorY : (1 - anchorY)

            let rawW = maxX - minX
            let rawH = maxY - minY
            var w: CGFloat
            var h: CGFloat
            if abs(dy) > abs(dx) {
                h = rawH
                w = h * normRatio
            } else {
                w = rawW
                h = w / normRatio
            }
            if w > maxAvailW {
                w = maxAvailW
                h = w / normRatio
            }
            if h > maxAvailH {
                h = maxAvailH
                w = h * normRatio
            }
            if w < minSpan {
                w = min(maxAvailW, minSpan)
                h = w / normRatio
            }
            if h < minSpan {
                h = min(maxAvailH, minSpan)
                w = h * normRatio
            }
            if w > maxAvailW {
                w = maxAvailW
                h = w / normRatio
            }
            if h > maxAvailH {
                h = maxAvailH
                w = h * normRatio
            }

            if handle == .topLeft || handle == .bottomLeft {
                minX = max(0, anchorX - w)
                maxX = anchorX
            } else {
                minX = anchorX
                maxX = min(1, anchorX + w)
            }
            if handle == .topLeft || handle == .topRight {
                minY = max(0, anchorY - h)
                maxY = anchorY
            } else {
                minY = anchorY
                maxY = min(1, anchorY + h)
            }
            return CGRect(x: minX, y: minY, width: max(0.02, maxX - minX), height: max(0.02, maxY - minY))
        }
        return CGRect(x: minX, y: minY, width: max(minSpan, maxX - minX), height: max(minSpan, maxY - minY))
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
            HStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(CropAspect.allCases, id: \.self) { aspect in
                            Button {
                                Haptics.selection()
                                applyCropAspect(aspect)
                            } label: {
                                Text(aspect.rawValue)
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(cropAspect == aspect ? C.bar : Color.white.opacity(0.14), in: Capsule())
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.92))
                        }
                    }
                }
                Button {
                    guard !processingCrop, let working = cropWorkingImage else { return }
                    Haptics.selection()
                    processingCrop = true
                    Task {
                        let rotated = await Task.detached(priority: .userInitiated) {
                            working.rotated90Clockwise()
                        }.value
                        cropWorkingImage = rotated
                        cropRect = CGRect(x: 0, y: 0, width: 1, height: 1)
                        cropAspect = .free
                        processingCrop = false
                    }
                } label: {
                    Image(systemName: "rotate.right")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 38, height: 34)
                        .background(Color.white.opacity(0.14), in: Capsule())
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.90))
                .disabled(processingCrop)
                .accessibilityLabel("顺时针旋转90度")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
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
                            .liquidGlassMedia(
                                in: Capsule(),
                                tint: Color.black.opacity(0.28),
                                interactive: true,
                                fallbackFill: Color.black.opacity(0.48)
                            )
                    }
                    .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.92))
                    .accessibilityLabel("取消裁剪")

                    Spacer()

                    Button {
                        guard !processingCrop else { return }
                        Haptics.selection()
                        prepareCropWorkingImage()
                    } label: {
                        Text("还原裁剪")
                            .font(.caption.weight(.medium))
                            .foregroundColor(.white.opacity(0.88))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .liquidGlassMedia(
                                in: Capsule(),
                                tint: Color.black.opacity(0.28),
                                interactive: true,
                                fallbackFill: Color.black.opacity(0.48)
                            )
                    }
                    .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
                    .disabled(processingCrop)

                    Spacer()

                    EditorConfirmGlassCapsule(title: "确认裁剪", enabled: !processingCrop) {
                        Haptics.success()
                        commitCrop()
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 8)
        }
        .padding(.top, 10)
        .background(editorBottomBackdrop.ignoresSafeArea(edges: [.bottom, .horizontal]))
    }

    private func prepareCropWorkingImage(enterAfterLoad: Bool = false) {
        guard !processingCrop else { return }
        processingCrop = true
        let snapBase = baseImage
        let snapEnhance = enhancementMode
        let snapEnhanced = matchingEnhancedCache()
        let snapPixel = matchingPixelMosaicCache()
        let snapBlur = matchingBlurMosaicCache()
        let snapStrokes = strokes
        let snapShapes = shapes
        let snapTexts = texts
        let snapStickers = stickers
        Task {
            let rendered = await Task.detached(priority: .userInitiated) {
                Self.renderCompositeImage(
                    baseImage: snapBase,
                    enhancementMode: snapEnhance,
                    enhancedBaseImage: snapEnhanced,
                    pixelMosaicImage: snapPixel,
                    blurMosaicImage: snapBlur,
                    strokes: snapStrokes,
                    shapes: snapShapes,
                    texts: snapTexts,
                    stickers: snapStickers
                )
            }.value
            cropWorkingImage = rendered
            cropRect = CGRect(x: 0, y: 0, width: 1, height: 1)
            cropAspect = .free
            if enterAfterLoad {
                activeTool = .crop
            }
            processingCrop = false
        }
    }

    private func enterCropMode() {
        selectedTextID = nil
        selectedStickerID = nil
        prepareCropWorkingImage(enterAfterLoad: true)
    }

    private func commitCrop() {
        guard !processingCrop, let working = cropWorkingImage else {
            activeTool = .brush
            return
        }
        let targetRect = cropRect
        processingCrop = true
        Task {
            let cropped = await Task.detached(priority: .userInitiated) {
                working.cropped(normalizedRect: targetRect)
            }.value
            pushUndoSnapshot()
            baseImage = cropped
            baseImageRevision &+= 1
            enhancementMode = .original
            enhancedBaseImage = nil
            enhancedCacheTag = nil
            pixelMosaicImage = nil
            pixelCacheTag = nil
            blurMosaicImage = nil
            blurCacheTag = nil
            strokes = []
            shapes = []
            texts = []
            stickers = []
            selectedTextID = nil
            selectedStickerID = nil
            cropWorkingImage = nil
            activeTool = .brush
            processingCrop = false
        }
    }

    // MARK: - 升级版文字输入浮层（实时字号滑块 + 多行输入 + 4 风格 + 10 色 + 水务高频词 & 时间戳）

    @ViewBuilder
    private var adaptiveDraftTextField: some View {
        let previewFontSize = max(18, min(46, 28 * draftTextScale))
        if #available(iOS 16.0, *) {
            TextField("输入文字（或点下方快捷标签）", text: $draftText, axis: .vertical)
                .lineLimit(1...4)
                .font(.system(size: previewFontSize, weight: .bold))
                .multilineTextAlignment(.center)
        } else {
            TextField("输入文字（或点下方快捷标签）", text: $draftText)
                .font(.system(size: previewFontSize, weight: .bold))
                .multilineTextAlignment(.center)
        }
    }

    private var textInputOverlay: some View {
        let chosenColor = palette.indices.contains(draftTextColorIndex) ? palette[draftTextColorIndex] : .systemRed
        let darkFg = Self.isLightColor(chosenColor) && (draftTextStyle == .solidPill || draftTextStyle == .softPill)
        let compactHeight = verticalSizeClass == .compact
        return ZStack {
            Color.black.opacity(reduceTransparency ? 0.92 : 0.78).ignoresSafeArea()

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
                                .liquidGlassMedia(
                                    in: Capsule(),
                                    tint: Color.black.opacity(0.28),
                                    interactive: true,
                                    fallbackFill: Color.black.opacity(0.52)
                                )
                        }
                        .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.92))

                        Spacer()

                        if !draftText.isEmpty {
                            Button {
                                Haptics.selection()
                                draftText = ""
                            } label: {
                                Text("清空")
                                    .font(.caption.weight(.medium))
                                    .foregroundColor(.white.opacity(0.86))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .liquidGlassMedia(
                                        in: Capsule(),
                                        tint: Color.black.opacity(0.28),
                                        interactive: true,
                                        fallbackFill: Color.black.opacity(0.52)
                                    )
                            }
                            .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.92))
                        }

                        EditorConfirmGlassCapsule(title: "完成", enabled: true) {
                            commitTextInput()
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, compactHeight ? 6 : 10)

                ScrollView(.vertical, showsIndicators: false) {
                    VStack {
                        Spacer(minLength: compactHeight ? 4 : 12)
                        adaptiveDraftTextField
                            .foregroundColor(
                                (draftTextStyle == .plain || draftTextStyle == .outlined)
                                    ? Color(uiColor: chosenColor)
                                    : (darkFg ? .black : .white)
                            )
                            .padding(.horizontal, 16)
                            .padding(.vertical, compactHeight ? 6 : 10)
                            .background {
                                if draftTextStyle == .solidPill {
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(Color(uiColor: chosenColor))
                                } else if draftTextStyle == .softPill {
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(Color(uiColor: chosenColor).opacity(0.66))
                                } else if draftTextStyle == .outlined {
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(Color.white.opacity(0.06))
                                }
                            }
                            .overlay {
                                if draftTextStyle == .outlined {
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .stroke(
                                            Self.isLightColor(chosenColor) ? Color.black.opacity(0.85) : Color.white.opacity(0.82),
                                            lineWidth: 1.5
                                        )
                                }
                            }
                            .shadow(color: (draftTextStyle == .plain || draftTextStyle == .outlined) ? Color.black.opacity(0.85) : .clear, radius: 3, x: 0, y: 1.2)
                            .padding(.horizontal, 24)
                            .focused($textFieldFocused)
                            .submitLabel(.done)
                            .onSubmit { commitTextInput() }
                            .onAppear {
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                                    textFieldFocused = true
                                }
                            }
                        Spacer(minLength: compactHeight ? 4 : 12)
                    }
                    .frame(maxWidth: .infinity, minHeight: compactHeight ? 48 : 72)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                // 输入期实时字号滑块（落地即是你想要的字号！）
                HStack(spacing: 8) {
                    Text("小")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.white.opacity(0.8))
                    Slider(
                        value: Binding(
                            get: { Double(draftTextScale) },
                            set: { draftTextScale = CGFloat($0) }
                        ),
                        in: Double(Self.minTextScale)...Double(Self.maxTextScale)
                    )
                    .tint(.white)
                    Text("大")
                        .font(.caption.weight(.bold))
                        .foregroundColor(.white)
                    Text("\(Int(round(draftTextScale * 100)))%")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundColor(.white.opacity(0.85))
                        .frame(width: 38, alignment: .trailing)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, compactHeight ? 4 : 6)
                .liquidGlassMedia(
                    in: Capsule(),
                    tint: Color.black.opacity(0.30),
                    interactive: false,
                    fallbackFill: Color.black.opacity(0.54)
                )
                .clipShape(Capsule())
                .padding(.horizontal, 14)
                .padding(.bottom, compactHeight ? 5 : 8)

                // 水务高频快捷标签 + 一键时间戳
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        Button {
                            Haptics.selection()
                            let ts = Self.currentTimestampText()
                            draftText = draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? ts : "\(draftText)\n\(ts)"
                        } label: {
                            Label("插入时间", systemImage: "clock.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .background(C.bar.opacity(0.85), in: Capsule())
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.92))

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
                                    .overlay(Capsule().stroke(Color.white.opacity(0.24), lineWidth: 0.6))
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.92))
                        }
                    }
                    .padding(.horizontal, 14)
                }
                .padding(.bottom, compactHeight ? 5 : 9)

                // 文字风格切换（纯字 / 描边 / 实底 / 柔底）+ 10 色色板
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
                        .background(C.bar.opacity(0.85), in: Capsule())
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.92))
                    .accessibilityLabel("切换文字样式，当前\(draftTextStyle.label)")

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 2) {
                            ForEach(Array(palette.enumerated()), id: \.offset) { idx, col in
                                let isActive = idx == draftTextColorIndex
                                Button {
                                    Haptics.selection()
                                    draftTextColorIndex = idx
                                } label: {
                                    Circle()
                                        .fill(Color(uiColor: col))
                                        .frame(width: isActive ? 25 : 20, height: isActive ? 25 : 20)
                                        .overlay(Circle().stroke(Color.black.opacity(0.35), lineWidth: 1))
                                        .overlay(
                                            Circle().stroke(Color.white, lineWidth: isActive ? 2.5 : 1)
                                        )
                                        .frame(width: 32, height: 32)
                                        .contentShape(Circle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(paletteNames.indices.contains(idx) ? paletteNames[idx] : "颜色 \(idx + 1)")
                                .accessibilityAddTraits(isActive ? .isSelected : [])
                            }
                        }
                        .padding(.vertical, 1)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, compactHeight ? 5 : 8)
                .liquidGlassMedia(
                    in: Capsule(),
                    tint: Color.black.opacity(0.32),
                    interactive: false,
                    fallbackFill: Color.black.opacity(0.56)
                )
                .clipShape(Capsule())
                .padding(.horizontal, 14)
                .padding(.bottom, compactHeight ? 6 : 12)
            }
        }
    }

    private func openNewTextEditor() {
        editingTextID = nil
        draftText = ""
        draftTextColorIndex = selectedColorIndex
        draftTextStyle = .plain
        draftTextScale = 1.0
        withAnimation(.easeInOut(duration: 0.16)) { showTextInput = true }
    }

    private func openTextEditor(for item: TextItem) {
        editingTextID = item.id
        draftText = item.text
        draftTextStyle = item.style
        draftTextScale = item.scale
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
            texts[idx].scale = draftTextScale
            selectedTextID = id
        } else {
            let newItem = TextItem(
                text: clean,
                position: CGPoint(x: 0.5, y: 0.48),
                scale: draftTextScale,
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
            enhancementMode: enhancementMode,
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
            baseImage: baseImage, enhancementMode: enhancementMode,
            strokes: strokes, shapes: shapes, texts: texts, stickers: stickers
        ))
        let baseChanged = ObjectIdentifier(baseImage) != ObjectIdentifier(prev.baseImage)
            || enhancementMode != prev.enhancementMode
        baseImage = prev.baseImage
        enhancementMode = prev.enhancementMode
        if baseChanged {
            baseImageRevision &+= 1
            enhancedBaseImage = nil
            enhancedCacheTag = nil
            pixelMosaicImage = nil
            pixelCacheTag = nil
            blurMosaicImage = nil
            blurCacheTag = nil
        }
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
            baseImage: baseImage, enhancementMode: enhancementMode,
            strokes: strokes, shapes: shapes, texts: texts, stickers: stickers
        ))
        let baseChanged = ObjectIdentifier(baseImage) != ObjectIdentifier(next.baseImage)
            || enhancementMode != next.enhancementMode
        baseImage = next.baseImage
        enhancementMode = next.enhancementMode
        if baseChanged {
            baseImageRevision &+= 1
            enhancedBaseImage = nil
            enhancedCacheTag = nil
            pixelMosaicImage = nil
            pixelCacheTag = nil
            blurMosaicImage = nil
            blurCacheTag = nil
        }
        strokes = next.strokes
        shapes = next.shapes
        texts = next.texts
        stickers = next.stickers
        selectedTextID = nil
        selectedStickerID = nil
    }

    private func resetAllEdits() {
        pushUndoSnapshot()
        baseImage = initialNormalizedImage
        baseImageRevision &+= 1
        enhancementMode = .original
        enhancedBaseImage = nil
        enhancedCacheTag = nil
        pixelMosaicImage = nil
        pixelCacheTag = nil
        blurMosaicImage = nil
        blurCacheTag = nil
        strokes = []
        shapes = []
        texts = []
        stickers = []
        selectedTextID = nil
        selectedStickerID = nil
    }

    // MARK: - 高清合成导出（与实时预览像素级一致，含增强 / 双模式马赛克 / 4种标注 / 贴纸 / 4风格旋转缩放文字）

    private func matchingEnhancedCache() -> UIImage? {
        guard let tag = enhancedCacheTag, tag.revision == baseImageRevision, tag.mode == enhancementMode else {
            return nil
        }
        return enhancedBaseImage
    }

    private func matchingPixelMosaicCache() -> UIImage? {
        guard let tag = pixelCacheTag, tag.revision == baseImageRevision, tag.mode == enhancementMode else {
            return nil
        }
        return pixelMosaicImage
    }

    private func matchingBlurMosaicCache() -> UIImage? {
        guard let tag = blurCacheTag, tag.revision == baseImageRevision, tag.mode == enhancementMode else {
            return nil
        }
        return blurMosaicImage
    }

    private func exportAndFinish() {
        guard !exporting else { return }
        selectedTextID = nil
        selectedStickerID = nil
        exporting = true
        let snapBase = baseImage
        let snapEnhance = enhancementMode
        let snapEnhanced = matchingEnhancedCache()
        let snapPixel = matchingPixelMosaicCache()
        let snapBlur = matchingBlurMosaicCache()
        let snapStrokes = strokes
        let snapShapes = shapes
        let snapTexts = texts
        let snapStickers = stickers
        let finish = onFinish
        Task {
            let composite = await Task.detached(priority: .userInitiated) {
                Self.renderCompositeImage(
                    baseImage: snapBase,
                    enhancementMode: snapEnhance,
                    enhancedBaseImage: snapEnhanced,
                    pixelMosaicImage: snapPixel,
                    blurMosaicImage: snapBlur,
                    strokes: snapStrokes,
                    shapes: snapShapes,
                    texts: snapTexts,
                    stickers: snapStickers
                )
            }.value
            exporting = false
            finish(composite)
        }
    }

    private func renderCompositeImage() -> UIImage {
        Self.renderCompositeImage(
            baseImage: baseImage,
            enhancementMode: enhancementMode,
            enhancedBaseImage: matchingEnhancedCache(),
            pixelMosaicImage: matchingPixelMosaicCache(),
            blurMosaicImage: matchingBlurMosaicCache(),
            strokes: strokes,
            shapes: shapes,
            texts: texts,
            stickers: stickers
        )
    }

    nonisolated private static func renderCompositeImage(
        baseImage: UIImage,
        enhancementMode: PhotoEnhancementMode,
        enhancedBaseImage: UIImage?,
        pixelMosaicImage: UIImage?,
        blurMosaicImage: UIImage?,
        strokes: [BrushStroke],
        shapes: [ShapeItem],
        texts: [TextItem],
        stickers: [StickerItem]
    ) -> UIImage {
        let img = enhancementMode == .original ? baseImage : (enhancedBaseImage ?? baseImage.applyingEnhancement(enhancementMode))
        let size = img.size
        guard size.width > 0, size.height > 0 else { return img }
        let fullRect = CGRect(origin: .zero, size: size)
        let minSide = min(size.width, size.height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        format.preferredRange = .standard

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
                        let path = Self.smoothedPath(points: stroke.points, in: fullRect)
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
                    let path = Self.smoothedPath(points: stroke.points, in: fullRect)
                    cg.addPath(path.cgPath)
                    cg.strokePath()
                }
                cg.restoreGState()
            }

            // 3) 箭头 / 方框 / 圆圈 / 序号标注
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
                case .ellipse:
                    let box = CGRect(x: min(p1.x, p2.x), y: min(p1.y, p2.y),
                                     width: abs(p2.x - p1.x), height: abs(p2.y - p1.y))
                    cg.strokeEllipse(in: box)
                case .arrow:
                    let arrowPath = Self.buildArrowPath(from: p1, to: p2, lineWidth: width, minSide: minSide)
                    cg.addPath(arrowPath.cgPath)
                    cg.strokePath()
                case .numberBadge:
                    let radius = max(18, minSide * 0.036 * (0.82 + shape.widthRatio * 18))
                    let circleRect = CGRect(x: p1.x - radius, y: p1.y - radius, width: radius * 2, height: radius * 2)
                    cg.setFillColor(shape.color.cgColor)
                    cg.fillEllipse(in: circleRect)
                    cg.setStrokeColor(UIColor.white.cgColor)
                    cg.setLineWidth(max(2.5, radius * 0.14))
                    cg.strokeEllipse(in: circleRect)
                    let numText = NSString(string: "\(shape.number)")
                    let numFont = UIFont.systemFont(ofSize: radius * 1.18, weight: .heavy)
                    let numFg: UIColor = Self.isLightColor(shape.color) ? .black : .white
                    let numAttrs: [NSAttributedString.Key: Any] = [.font: numFont, .foregroundColor: numFg]
                    let measured = numText.size(withAttributes: numAttrs)
                    numText.draw(
                        in: CGRect(x: p1.x - measured.width / 2, y: p1.y - measured.height / 2,
                                   width: measured.width, height: measured.height),
                        withAttributes: numAttrs
                    )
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
                    let fontSize = max(20, minSide * Self.baseStampRatio * item.scale)
                    let font = UIFont.systemFont(ofSize: fontSize, weight: .bold)
                    let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.white]
                    let ns = NSString(string: item.content)
                    let measured = ns.size(withAttributes: attrs)
                    let padH = max(14, minSide * 0.032 * item.scale)
                    let padV = max(8, minSide * 0.017 * item.scale)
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
                    cg.setStrokeColor(UIColor.white.withAlphaComponent(0.88).cgColor)
                    cg.setLineWidth(max(2.2, fontSize * 0.06))
                    cg.addPath(pill.cgPath)
                    cg.strokePath()
                    ns.draw(in: CGRect(x: -measured.width / 2, y: -measured.height / 2,
                                       width: measured.width, height: measured.height), withAttributes: attrs)
                } else {
                    let fontSize = max(44, minSide * Self.baseEmojiRatio * item.scale)
                    let font = UIFont.systemFont(ofSize: fontSize)
                    let attrs: [NSAttributedString.Key: Any] = [.font: font]
                    let ns = NSString(string: item.content)
                    let measured = ns.size(withAttributes: attrs)
                    ns.draw(in: CGRect(x: -measured.width / 2, y: -measured.height / 2,
                                       width: measured.width, height: measured.height), withAttributes: attrs)
                }
                cg.restoreGState()
            }

            // 5) 文字 / 水印标注（支持纯字 / 描边 / 实底 / 柔底 + 大范围缩放 + 旋转）
            for item in texts {
                let fontSize = max(24, minSide * Self.baseTextRatio * item.scale)
                let font = UIFont.systemFont(ofSize: fontSize, weight: .bold)
                let darkFg = Self.isLightColor(item.color) && (item.style == .solidPill || item.style == .softPill)
                let textColor: UIColor = (item.style == .plain || item.style == .outlined) ? item.color : (darkFg ? .black : .white)
                let para = NSMutableParagraphStyle()
                para.alignment = .center
                var attrs: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: textColor,
                    .paragraphStyle: para
                ]
                if item.style == .plain {
                    let shadow = NSShadow()
                    shadow.shadowColor = UIColor.black.withAlphaComponent(0.85)
                    shadow.shadowBlurRadius = max(3.5, fontSize * 0.14)
                    shadow.shadowOffset = CGSize(width: 0, height: max(1.8, fontSize * 0.055))
                    attrs[.shadow] = shadow
                }
                let ns = NSString(string: item.text)
                let maxBoxW = size.width * 0.90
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
                if item.style == .solidPill || item.style == .softPill {
                    let padH: CGFloat = max(14, fontSize * 0.44)
                    let padV: CGFloat = max(7, fontSize * 0.24)
                    let bgRect = CGRect(
                        x: -measured.width / 2 - padH,
                        y: -measured.height / 2 - padV,
                        width: measured.width + padH * 2,
                        height: measured.height + padV * 2
                    )
                    let fillColor = item.style == .solidPill ? item.color : item.color.withAlphaComponent(0.66)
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
                if item.style == .outlined {
                    let strokeCol: UIColor = Self.isLightColor(item.color) ? .black : .white
                    var strokeAttrs = attrs
                    strokeAttrs[.strokeColor] = strokeCol
                    strokeAttrs[.strokeWidth] = NSNumber(value: 10.0)
                    cg.setLineJoin(.round)
                    cg.setLineCap(.round)
                    ns.draw(in: textRect, withAttributes: strokeAttrs)
                }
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
        Self.denormalize(norm, in: frame)
    }

    nonisolated private static func denormalize(_ norm: CGPoint, in frame: CGRect) -> CGPoint {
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
        Self.smoothedPath(points: points, in: frame)
    }

    nonisolated private static func smoothedPath(points: [CGPoint], in frame: CGRect) -> Path {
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

    private func buildArrowPath(from p1: CGPoint, to p2: CGPoint, lineWidth: CGFloat, minSide: CGFloat) -> Path {
        Self.buildArrowPath(from: p1, to: p2, lineWidth: lineWidth, minSide: minSide)
    }

    nonisolated private static func buildArrowPath(from p1: CGPoint, to p2: CGPoint, lineWidth: CGFloat, minSide: CGFloat) -> Path {
        var path = Path()
        path.move(to: p1)
        path.addLine(to: p2)
        let angle = atan2(p2.y - p1.y, p2.x - p1.x)
        let headLen = max(minSide * 0.036, lineWidth * 4.2)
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
        case .ellipse:
            let box = CGRect(x: min(p1.x, p2.x), y: min(p1.y, p2.y),
                             width: abs(p2.x - p1.x), height: abs(p2.y - p1.y))
            context.stroke(Path(ellipseIn: box), with: .color(col), style: style)
        case .arrow:
            context.stroke(buildArrowPath(from: p1, to: p2, lineWidth: width, minSide: minSide), with: .color(col), style: style)
        case .numberBadge:
            let radius = max(13, minSide * 0.036 * (0.82 + shape.widthRatio * 18))
            let circleRect = CGRect(x: p1.x - radius, y: p1.y - radius, width: radius * 2, height: radius * 2)
            context.fill(Path(ellipseIn: circleRect), with: .color(col))
            context.stroke(Path(ellipseIn: circleRect), with: .color(.white), lineWidth: max(1.8, radius * 0.14))
            let fg: Color = isLightColor(shape.color) ? .black : .white
            let resolved = context.resolve(
                Text("\(shape.number)")
                    .font(.system(size: radius * 1.18, weight: .heavy))
                    .foregroundColor(fg)
            )
            context.draw(resolved, at: p1, anchor: .center)
        }
    }

    private func isLightColor(_ color: UIColor) -> Bool {
        Self.isLightColor(color)
    }

    nonisolated private static func isLightColor(_ color: UIColor) -> Bool {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard color.getRed(&r, green: &g, blue: &b, alpha: &a) else { return false }
        let luminance = 0.299 * r + 0.587 * g + 0.114 * b
        return luminance > 0.72
    }
}
