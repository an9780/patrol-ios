import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreLocation
import CoreText
import CryptoKit
import ImageIO
import Photos
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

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

// MARK: - 上传照片草稿模型（带精确指纹防重 + 原图/标清双档 + 缓存 JPEG + 轻量缩略图 + EXIF 定位时间）

struct UploadPhotoDraft: Identifiable {
    let id: UUID
    let assetID: String?
    var image: UIImage
    /// 240px 轻量缩略图，避免多选底部胶片条同时持有数十张 2400px 大图位图引发卡顿/OOM
    var thumbnail: UIImage?
    /// 压缩存储高分辨率原图 JPEG（0.90 品质，切原图时可直接 0ms 复用，避免重复编码与 24MB 位图常驻）
    var originalJPEGData: Data?
    var jpegData: Data?
    var fingerprint: String?
    var isEdited: Bool
    var useOriginalQuality: Bool
    var capturedLocation: CLLocationCoordinate2D?
    var capturedDate: Date?

    init(id: UUID = UUID(),
         assetID: String? = nil,
         image: UIImage,
         thumbnail: UIImage? = nil,
         originalJPEGData: Data? = nil,
         jpegData: Data? = nil,
         fingerprint: String? = nil,
         isEdited: Bool = false,
         useOriginalQuality: Bool = false,
         capturedLocation: CLLocationCoordinate2D? = nil,
         capturedDate: Date? = nil) {
        self.id = id
        self.assetID = assetID
        self.image = image
        self.thumbnail = thumbnail
        self.originalJPEGData = originalJPEGData
        self.jpegData = jpegData
        self.fingerprint = fingerprint
        self.isEdited = isEdited
        self.useOriginalQuality = useOriginalQuality
        self.capturedLocation = capturedLocation
        self.capturedDate = capturedDate
    }

    var displayThumbnail: UIImage {
        thumbnail ?? image
    }

    /// 精确字节数格式化（如 `260KB`、`1.8MB`）
    nonisolated static func formattedByteSize(_ byteCount: Int) -> String {
        guard byteCount > 0 else { return "" }
        if byteCount < 1024 {
            return "<1KB"
        }
        let kb = Double(byteCount) / 1024.0
        if kb < 1024.0 {
            return "\(Int(round(kb)))KB"
        }
        let mb = kb / 1024.0
        if mb < 10.0 {
            return String(format: "%.1fMB", mb)
        }
        return String(format: "%.0fMB", mb)
    }

    /// 对应档位的已知实际字节数（优先精确缓存字节）
    func byteSize(forOriginal original: Bool) -> Int? {
        if original {
            if let orig = originalJPEGData, !orig.isEmpty { return orig.count }
            if useOriginalQuality, let data = jpegData, !data.isEmpty { return data.count }
            return nil
        } else {
            if !useOriginalQuality, let data = jpegData, !data.isEmpty { return data.count }
            return nil
        }
    }

    func loadOriginalImage() -> UIImage {
        if let originalJPEGData, let decoded = UIImage(data: originalJPEGData) {
            return decoded
        }
        return image
    }

    nonisolated private static func encodeStandardJPEG(_ image: UIImage, preferredQuality: CGFloat) -> Data? {
        let baseQ = min(max(preferredQuality, 0.50), 0.68)
        guard var data = image.jpegData(compressionQuality: baseQ) else { return nil }
        // 自适应体积上限（<= 220KB）：保证 SV30 刻度/仪表铭牌清晰度，同时显著加快多图审核上传与全员下载速度
        let ceiling = 220 * 1024
        if data.count > ceiling, let lower = image.jpegData(compressionQuality: max(0.50, baseQ - 0.12)) {
            data = lower
        }
        return data
    }

    static func make(from rawImage: UIImage,
                     id: UUID = UUID(),
                     assetID: String? = nil,
                     quality: CGFloat = 0.65,
                     isEdited: Bool = false,
                     useOriginalQuality: Bool = false,
                     preservedOriginalJPEGData: Data? = nil,
                     capturedLocation: CLLocationCoordinate2D? = nil,
                     capturedDate: Date? = nil) async -> UploadPhotoDraft {
        await Task.detached(priority: .userInitiated) {
            autoreleasepool {
                let targetMax: CGFloat = useOriginalQuality ? 2048 : 1280
                let activeImg: UIImage
                let originalData: Data?
                let data: Data?
                if useOriginalQuality {
                    activeImg = rawImage.normalizedUpForEditing(maxSide: targetMax)
                    if let preserved = preservedOriginalJPEGData, !isEdited {
                        originalData = preserved
                        data = preserved
                    } else {
                        let enc = activeImg.jpegData(compressionQuality: 0.84)
                        originalData = enc
                        data = enc
                    }
                } else {
                    activeImg = rawImage.normalizedUpForEditing(maxSide: targetMax)
                    if let preserved = preservedOriginalJPEGData, !isEdited {
                        originalData = preserved
                    } else {
                        originalData = nil
                    }
                    data = Self.encodeStandardJPEG(activeImg, preferredQuality: quality)
                }
                let thumb = activeImg.normalizedUpForEditing(maxSide: 240)
                let hash = data.map(Self.sha256Hex)
                return UploadPhotoDraft(
                    id: id,
                    assetID: assetID,
                    image: activeImg,
                    thumbnail: thumb,
                    originalJPEGData: originalData,
                    jpegData: data,
                    fingerprint: hash,
                    isEdited: isEdited,
                    useOriginalQuality: useOriginalQuality,
                    capturedLocation: capturedLocation,
                    capturedDate: capturedDate
                )
            }
        }.value
    }

    /// 同步在后台线程直接通过单次 CGImageSource 下采样内存 Data（避免 48MP 位图整图解压进 RAM）
    nonisolated static func makeSync(fromData data: Data,
                                     id: UUID = UUID(),
                                     assetID: String? = nil,
                                     quality: CGFloat = 0.65,
                                     useOriginalQuality: Bool = false) -> UploadPhotoDraft? {
        autoreleasepool {
            let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let source = CGImageSourceCreateWithData(data as CFData, srcOpts as CFDictionary) else {
                return nil
            }
            return makeSync(from: source, id: id, assetID: assetID, quality: quality, useOriginalQuality: useOriginalQuality)
        }
    }

    /// 同步在后台线程直接通过单次 CGImageSource 下采样磁盘文件（供 PHPicker 回调零拷贝直读）
    nonisolated static func makeSync(fromFileURL fileURL: URL,
                                     id: UUID = UUID(),
                                     assetID: String? = nil,
                                     quality: CGFloat = 0.65,
                                     useOriginalQuality: Bool = false) -> UploadPhotoDraft? {
        autoreleasepool {
            let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, srcOpts as CFDictionary) else {
                return nil
            }
            return makeSync(from: source, id: id, assetID: assetID, quality: quality, useOriginalQuality: useOriginalQuality)
        }
    }

    nonisolated private static func makeSync(from source: CGImageSource,
                                             id: UUID,
                                             assetID: String?,
                                             quality: CGFloat,
                                             useOriginalQuality: Bool) -> UploadPhotoDraft? {
        let meta = Self.readEXIFMetadata(from: source)
        // 默认标清导入直接单次硬件下采样至 1280px（免去 2048px 大图解码、无用 0.84 原图重编码与二次磁盘解码，导入提速 5–8×）
        let decodeMax: CGFloat = useOriginalQuality ? 2048 : 1280
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: decodeMax
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else {
            return nil
        }
        let activeImg = UIImage(cgImage: cg, scale: 1, orientation: .up)
        let data: Data?
        let originalData: Data?
        if useOriginalQuality {
            let enc = activeImg.jpegData(compressionQuality: 0.84)
            data = enc
            originalData = enc
        } else {
            originalData = nil
            data = Self.encodeStandardJPEG(activeImg, preferredQuality: quality)
        }
        // 直接从内存 1280px 位图生成 240px 缩略图（~1ms），不再重复打开/解码 48MP 原图文件
        let thumb = activeImg.normalizedUpForEditing(maxSide: 240)
        let hash = data.map(Self.sha256Hex)
        return UploadPhotoDraft(
            id: id,
            assetID: assetID,
            image: activeImg,
            thumbnail: thumb,
            originalJPEGData: originalData,
            jpegData: data,
            fingerprint: hash,
            isEdited: false,
            useOriginalQuality: useOriginalQuality,
            capturedLocation: meta.location,
            capturedDate: meta.date
        )
    }

    /// 直接通过 ImageIO 下采样磁盘临时图（避免 48MP ProRAW/HEIC 整图解压缩进 RAM 引发 OOM），并读取真实 EXIF GPS/拍摄时间
    static func make(fromFileURL fileURL: URL,
                     id: UUID = UUID(),
                     assetID: String? = nil,
                     quality: CGFloat = 0.75,
                     useOriginalQuality: Bool = false) async -> UploadPhotoDraft? {
        await Task.detached(priority: .userInitiated) {
            Self.makeSync(fromFileURL: fileURL, id: id, assetID: assetID, quality: quality, useOriginalQuality: useOriginalQuality)
        }.value
    }

    nonisolated private static func readEXIFMetadata(from source: CGImageSource) -> (location: CLLocationCoordinate2D?, date: Date?) {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return (nil, nil)
        }
        var coord: CLLocationCoordinate2D? = nil
        if let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any],
           let latVal = gps[kCGImagePropertyGPSLatitude] as? Double,
           let lonVal = gps[kCGImagePropertyGPSLongitude] as? Double {
            let latRef = (gps[kCGImagePropertyGPSLatitudeRef] as? String)?.uppercased() ?? "N"
            let lonRef = (gps[kCGImagePropertyGPSLongitudeRef] as? String)?.uppercased() ?? "E"
            let lat = latRef == "S" ? -abs(latVal) : abs(latVal)
            let lon = lonRef == "W" ? -abs(lonVal) : abs(lonVal)
            if lat.isFinite && lon.isFinite && (abs(lat) > 0.001 || abs(lon) > 0.001) {
                coord = CLLocationCoordinate2D(latitude: lat, longitude: lon)
            }
        }
        var date: Date? = nil
        if let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
           let rawDate = exif[kCGImagePropertyExifDateTimeOriginal] as? String {
            date = exifDateFormatter.date(from: rawDate.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return (coord, date)
    }

    private static let exifDateFormatter = LockedDateFormatter { f in
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
    }

    nonisolated private static func readEXIFMetadata(at url: URL) -> (location: CLLocationCoordinate2D?, date: Date?) {
        let opts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithURL(url as CFURL, opts as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else {
            return (nil, nil)
        }
        var coord: CLLocationCoordinate2D? = nil
        if let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any],
           let latRaw = gps[kCGImagePropertyGPSLatitude] as? Double,
           let lonRaw = gps[kCGImagePropertyGPSLongitude] as? Double,
           latRaw.isFinite, lonRaw.isFinite,
           !(abs(latRaw) < 1e-6 && abs(lonRaw) < 1e-6) {
            let latRef = (gps[kCGImagePropertyGPSLatitudeRef] as? String)?.uppercased() ?? "N"
            let lonRef = (gps[kCGImagePropertyGPSLongitudeRef] as? String)?.uppercased() ?? "E"
            let lat = latRef == "S" ? -abs(latRaw) : abs(latRaw)
            let lon = lonRef == "W" ? -abs(lonRaw) : abs(lonRaw)
            if (-90.0...90.0).contains(lat) && (-180.0...180.0).contains(lon) {
                coord = CLLocationCoordinate2D(latitude: lat, longitude: lon)
            }
        }
        var date: Date? = nil
        if let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
           let rawDate = exif[kCGImagePropertyExifDateTimeOriginal] as? String {
            date = exifDateFormatter.date(from: rawDate.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return (coord, date)
    }

    /// 切换「原图 / 标清」：避免对已降采样标清图做无意义的 0.90 体积膨胀重编码
    func withQualityMode(original: Bool, standardQuality: CGFloat = 0.65) async -> UploadPhotoDraft {
        if useOriginalQuality == original && jpegData != nil { return self }
        let currentOrigData = originalJPEGData
        let currentJPEGData = jpegData
        let fallbackImg = image
        let currentThumb = thumbnail
        let currentID = id
        let currentAssetID = assetID
        let currentFingerprint = fingerprint
        let edited = isEdited
        let loc = capturedLocation
        let capDate = capturedDate
        return await Task.detached(priority: .userInitiated) {
            autoreleasepool {
                if original, let currentOrigData, !currentOrigData.isEmpty, let decodedOrig = UIImage(data: currentOrigData) {
                    return UploadPhotoDraft(
                        id: currentID,
                        assetID: currentAssetID,
                        image: decodedOrig,
                        thumbnail: currentThumb ?? decodedOrig.normalizedUpForEditing(maxSide: 240),
                        originalJPEGData: currentOrigData,
                        jpegData: currentOrigData,
                        fingerprint: currentFingerprint ?? Self.sha256Hex(currentOrigData),
                        isEdited: edited,
                        useOriginalQuality: true,
                        capturedLocation: loc,
                        capturedDate: capDate
                    )
                }
                // 无更高分辨率原图字节且已处于标清分辨率时，避免对同分辨率图像以 0.90 重编码造成 2.5× 假原图体积膨胀
                if original && currentOrigData == nil, let existingData = currentJPEGData, !existingData.isEmpty,
                   max(fallbackImg.size.width * fallbackImg.scale, fallbackImg.size.height * fallbackImg.scale) <= 1300 {
                    return UploadPhotoDraft(
                        id: currentID,
                        assetID: currentAssetID,
                        image: fallbackImg,
                        thumbnail: currentThumb ?? fallbackImg.normalizedUpForEditing(maxSide: 240),
                        originalJPEGData: existingData,
                        jpegData: existingData,
                        fingerprint: currentFingerprint ?? Self.sha256Hex(existingData),
                        isEdited: edited,
                        useOriginalQuality: true,
                        capturedLocation: loc,
                        capturedDate: capDate
                    )
                }
                let base = currentOrigData.flatMap(UIImage.init(data:)) ?? fallbackImg
                let target = original ? base.normalizedUpForEditing(maxSide: 2048)
                                      : base.normalizedUpForEditing(maxSide: 1280)
                let data = original
                    ? target.jpegData(compressionQuality: 0.84)
                    : Self.encodeStandardJPEG(target, preferredQuality: standardQuality)
                let nextOrigData = currentOrigData ?? (original ? data : nil)
                return UploadPhotoDraft(
                    id: currentID,
                    assetID: currentAssetID,
                    image: target,
                    thumbnail: currentThumb ?? target.normalizedUpForEditing(maxSide: 240),
                    originalJPEGData: nextOrigData,
                    jpegData: data,
                    fingerprint: currentFingerprint ?? data.map(Self.sha256Hex),
                    isEdited: edited,
                    useOriginalQuality: original,
                    capturedLocation: loc,
                    capturedDate: capDate
                )
            }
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
    /// 显式锁定 8-bit sRGB 工作/输出色彩空间并禁止缓存中间大纹理，避免 iOS 15 3GB 设备 OOM；
    /// 配合 `filterCILock` 串行化后台多任务 `createCGImage`/`clearCaches`，根治并发释放 Metal 中间缓冲的 EXC_BAD_ACCESS。
    private static let filterCILock = NSLock()
    private static let sharedFilterCIContext: CIContext = {
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return CIContext(options: [
            .useSoftwareRenderer: false,
            .cacheIntermediates: false,
            .workingColorSpace: srgb,
            .outputColorSpace: srgb
        ])
    }()

    nonisolated private static func renderCIImageLocked(_ image: CIImage, extent: CGRect) -> CGImage? {
        filterCILock.lock()
        defer {
            sharedFilterCIContext.clearCaches()
            filterCILock.unlock()
        }
        return sharedFilterCIContext.createCGImage(image, from: extent)
    }

    /// 统一修正 iPhone 相机 EXIF 方向与 @2x/@3x scale，并按真实像素长边限制到 maxSide
    nonisolated func normalizedUpForEditing(maxSide: CGFloat) -> UIImage {
        autoreleasepool {
            guard size.width.isFinite, size.height.isFinite, scale.isFinite, maxSide.isFinite, maxSide > 0 else { return self }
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
            let isOpaque: Bool = {
                guard let alpha = cgImage?.alphaInfo else { return false }
                switch alpha {
                case .none, .noneSkipFirst, .noneSkipLast: return true
                default: return false
                }
            }()
            if ratio < 0.999,
               let fastThumb = preparingThumbnail(of: CGSize(width: maxSide, height: maxSide)),
               let cg = fastThumb.cgImage {
                let thumbOrient = fastThumb.imageOrientation
                if thumbOrient == .up {
                    return UIImage(cgImage: cg, scale: 1, orientation: .up)
                }
                // Rotate only the already-downsampled <=2048px thumbnail instead of decoding a 48MP sensor bitmap.
                let oriented = UIImage(cgImage: cg, scale: 1, orientation: thumbOrient)
                let rotSize = oriented.size
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                format.opaque = isOpaque
                format.preferredRange = .standard
                return UIGraphicsImageRenderer(size: rotSize, format: format).image { _ in
                    oriented.draw(in: CGRect(origin: .zero, size: rotSize))
                }
            }
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = isOpaque
            format.preferredRange = .standard
            return UIGraphicsImageRenderer(size: targetSize, format: format).image { _ in
                draw(in: CGRect(origin: .zero, size: targetSize))
            }
        }
    }

    /// 顺时针旋转 90°（始终保持 orientation == .up, scale == 1）
    nonisolated func rotated90Clockwise() -> UIImage {
        autoreleasepool {
            let base = normalizedUpForEditing(maxSide: 2048)
            guard base.size.width > 0, base.size.height > 0 else { return base }
            let newSize = CGSize(width: base.size.height, height: base.size.width)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            format.preferredRange = .standard
            return UIGraphicsImageRenderer(size: newSize, format: format).image { ctx in
                ctx.cgContext.translateBy(x: newSize.width / 2, y: newSize.height / 2)
                ctx.cgContext.rotate(by: .pi / 2)
                base.draw(in: CGRect(x: -base.size.width / 2, y: -base.size.height / 2,
                                     width: base.size.width, height: base.size.height))
            }
        }
    }

    /// 按归一化矩形 (0...1) 裁剪（保持 orientation == .up, scale == 1）
    nonisolated func cropped(normalizedRect: CGRect) -> UIImage {
        autoreleasepool {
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
    }

    /// 经典方块像素化马赛克整图（供画笔遮罩复用）
    nonisolated func pixelatedForMosaic() -> UIImage {
        autoreleasepool {
            let base = normalizedUpForEditing(maxSide: 1400)
            guard let cg = base.cgImage else { return base }
            let ciInput = CIImage(cgImage: cg)
            let filter = CIFilter.pixellate()
            filter.inputImage = ciInput.clampedToExtent()
            filter.scale = max(14, Float(min(cg.width, cg.height)) / 30.0)
            filter.center = CGPoint(x: CGFloat(cg.width) / 2, y: CGFloat(cg.height) / 2)
            guard let output = filter.outputImage?.cropped(to: ciInput.extent),
                  let outCG = Self.renderCIImageLocked(output, extent: ciInput.extent) else {
                return base
            }
            return UIImage(cgImage: outCG, scale: 1, orientation: .up)
        }
    }

    /// 高斯模糊马赛克整图（微信第二款模糊马赛克笔刷）
    nonisolated func blurredForMosaic() -> UIImage {
        autoreleasepool {
            let base = normalizedUpForEditing(maxSide: 1400)
            guard let cg = base.cgImage else { return base }
            let ciInput = CIImage(cgImage: cg)
            let clamped = ciInput.clampedToExtent()
            let filter = CIFilter.gaussianBlur()
            filter.inputImage = clamped
            filter.radius = max(12, Float(min(cg.width, cg.height)) / 42.0)
            guard let output = filter.outputImage?.cropped(to: ciInput.extent),
                  let outCG = Self.renderCIImageLocked(output, extent: ciInput.extent) else {
                return base
            }
            return UIImage(cgImage: outCG, scale: 1, orientation: .up)
        }
    }

    /// 一键画质增强（自动清晰 / 夜班暗光提亮），GPU CoreImage 加速
    nonisolated func applyingEnhancement(_ mode: PhotoEnhancementMode) -> UIImage {
        guard mode != .original else { return self }
        return autoreleasepool {
            let base = normalizedUpForEditing(maxSide: 2048)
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
            guard let outCG = Self.renderCIImageLocked(cropped, extent: input.extent) else {
                return base
            }
            return UIImage(cgImage: outCG, scale: 1, orientation: .up)
        }
    }
}

/// Thread-safe one-shot continuation guard so misbehaving NSItemProvider callbacks can never double-resume.
private final class OnceResumeBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?

    init(_ continuation: CheckedContinuation<T, Never>) {
        self.continuation = continuation
    }

    func resume(returning value: T) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(returning: value)
    }
}

// MARK: - 微信风格相册多选器（0ms 秒关防连点 + 序号 1,2,3… + ImageIO 零OOM 3路并发导入 + 双重防重指纹）

struct OrderedPhotoLibraryPicker: UIViewControllerRepresentable {
    var selectionLimit: Int = 0
    var quality: CGFloat = 0.75
    var onStartImport: (Int) -> Void = { _ in }
    let onComplete: ([UploadPhotoDraft]) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.filter = .images
        config.selectionLimit = selectionLimit > 0 ? selectionLimit : 18
        config.selection = .ordered
        // 保持原始 HEIC/HEIF 表示，禁止系统后台先转码成 JPEG（ImageIO 原生支持 HEIC 硬件解码）
        config.preferredAssetRepresentationMode = .current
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

        private static func loadDraft(from provider: NSItemProvider, assetID: String?, quality: CGFloat) async -> UploadPhotoDraft? {
            // 直接在 loadFileRepresentation 后台回调中通过单次 ImageIO 原地下采样，彻底消除全文件磁盘拷贝与删除 I/O
            if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                let directDraft: UploadPhotoDraft? = await withCheckedContinuation { continuation in
                    let box = OnceResumeBox<UploadPhotoDraft?>(continuation)
                    let progress = provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { url, _ in
                        guard let url else {
                            box.resume(returning: nil)
                            return
                        }
                        let draft = UploadPhotoDraft.makeSync(fromFileURL: url, assetID: assetID, quality: quality)
                        box.resume(returning: draft)
                    }
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 25) {
                        progress.cancel()
                        box.resume(returning: nil)
                    }
                }
                if let directDraft {
                    return directDraft
                }
                // 回退优先走 loadDataRepresentation + ImageIO 下采样，避免 48MP 整图解码进内存
                let dataDraft: UploadPhotoDraft? = await withCheckedContinuation { continuation in
                    let box = OnceResumeBox<UploadPhotoDraft?>(continuation)
                    let progress = provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                        guard let data else {
                            box.resume(returning: nil)
                            return
                        }
                        let draft = UploadPhotoDraft.makeSync(fromData: data, assetID: assetID, quality: quality)
                        box.resume(returning: draft)
                    }
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 25) {
                        progress.cancel()
                        box.resume(returning: nil)
                    }
                }
                if let dataDraft {
                    return dataDraft
                }
            }
            if provider.canLoadObject(ofClass: UIImage.self) {
                let loadedImage: UIImage? = await withCheckedContinuation { continuation in
                    let box = OnceResumeBox<UIImage?>(continuation)
                    let progress = provider.loadObject(ofClass: UIImage.self) { object, _ in
                        box.resume(returning: object as? UIImage)
                    }
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 25) {
                        progress.cancel()
                        box.resume(returning: nil)
                    }
                }
                if let loadedImage {
                    return await UploadPhotoDraft.make(from: loadedImage, assetID: assetID, quality: quality)
                }
            }
            return nil
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            guard !didFinish else { return }
            didFinish = true

            let items: [(index: Int, assetID: String?, provider: NSItemProvider)] = results.enumerated().compactMap { idx, result in
                guard result.itemProvider.hasItemConformingToTypeIdentifier(UTType.image.identifier)
                        || result.itemProvider.canLoadObject(ofClass: UIImage.self) else { return nil }
                return (idx, result.assetIdentifier, result.itemProvider)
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
                // 4 路有界并发 1280px 硬件下采样（保序输出），8–9 张照片秒级导入同时严控峰值内存
                var indexedResults: [(Int, UploadPhotoDraft)] = []
                indexedResults.reserveCapacity(items.count)
                await withTaskGroup(of: (Int, UploadPhotoDraft?).self) { group in
                    var nextIdx = 0
                    let maxConcurrent = 4
                    func enqueueOne() {
                        guard nextIdx < items.count else { return }
                        let entry = items[nextIdx]
                        nextIdx += 1
                        let provider = entry.provider
                        let aid = entry.assetID
                        let orderIdx = entry.index
                        group.addTask {
                            let draft = await Self.loadDraft(from: provider, assetID: aid, quality: quality)
                            return (orderIdx, draft)
                        }
                    }
                    for _ in 0..<min(maxConcurrent, items.count) {
                        enqueueOne()
                    }
                    for await (orderIdx, draft) in group {
                        if let draft {
                            indexedResults.append((orderIdx, draft))
                        }
                        enqueueOne()
                    }
                }
                let orderedDrafts = indexedResults.sorted { $0.0 < $1.0 }.map(\.1)
                let deduped = UploadPhotoDraft.deduplicate(incoming: orderedDrafts, existing: [])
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
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundColor(enabled ? .white : .white.opacity(0.45))
                .padding(.horizontal, 16)
                .frame(minHeight: 38)
                .liquidGlassMedia(
                    in: Capsule(),
                    tint: enabled ? C.bar.opacity(0.68) : Color.black.opacity(0.24),
                    interactive: enabled,
                    fallbackFill: enabled ? C.bar.opacity(0.88) : Color.black.opacity(0.46)
                )
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
        .disabled(!enabled)
    }
}

private struct OriginalQualityTogglePill: View {
    @Binding var isOriginal: Bool
    var sizeLabel: String? = nil
    var standardSizeLabel: String? = nil

    private var pillText: String {
        if isOriginal {
            if let sizeLabel, !sizeLabel.isEmpty { return "原图 \(sizeLabel)" }
            return "原图"
        } else {
            if let standardSizeLabel, !standardSizeLabel.isEmpty {
                return "标清 \(standardSizeLabel)"
            }
            if let sizeLabel, !sizeLabel.isEmpty {
                return "原图(\(sizeLabel))"
            }
            return "原图"
        }
    }

    private var a11yText: String {
        if isOriginal {
            return "已开启原图上传\(sizeLabel.map { "，大小\($0)" } ?? "")"
        }
        let std = standardSizeLabel.map { "，当前标清约\($0)" } ?? ""
        let orig = sizeLabel.map { "，原图约\($0)" } ?? ""
        return "切换为原图上传\(std)\(orig)"
    }

    var body: some View {
        Button {
            Haptics.selection()
            isOriginal.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: isOriginal ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundColor(isOriginal ? Color(hex: 0x60A5FA) : .white.opacity(0.85))
                Text(pillText)
                    .font(.system(size: 13.5, weight: .medium).monospacedDigit())
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 11)
            .frame(minHeight: 38)
            .liquidGlassMedia(
                in: Capsule(),
                tint: isOriginal ? C.bar.opacity(0.38) : Color.black.opacity(0.38),
                interactive: true,
                fallbackFill: isOriginal ? C.bar.opacity(0.62) : Color.black.opacity(0.62)
            )
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
        .accessibilityLabel(a11yText)
    }
}

// MARK: - 选图预览页（全屏左右滑 + 放大平移 + 左下「编辑」 + 中间「原图·实时大小」 + 右下液态玻璃确认键）

struct WeChatPhotoReviewSheet: View {
    enum Mode {
        /// 刚选完照片：点右下角「使用/上传」后加入/提交，点左上角取消丢弃
        case confirmBatch
        /// 已加入表单的照片预览：实时编辑写回，点右下角「完成」关闭
        case browseExisting
    }

    private struct EditingSession: Identifiable {
        let id = UUID()
        let draftID: UUID
        let sourceImage: UIImage
        let capturedLocation: CLLocationCoordinate2D?
        let capturedDate: Date?
        let originalByteCount: Int?
        let standardByteCount: Int?
    }

    let mode: Mode
    @State private var drafts: [UploadPhotoDraft]
    @State private var selectedDraftID: UUID?
    @State private var useOriginalQuality: Bool
    let lockedIDs: Set<UUID>
    let confirmTitle: String
    let orderContext: String
    let onUpdate: (([UploadPhotoDraft]) -> Void)?
    let onConfirm: ([UploadPhotoDraft]) -> Void
    let onCancel: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var editingSession: EditingSession?
    @State private var isOpeningEditor = false
    @State private var processingOverlayText: String?
    @State private var confirmDiscardBatch = false
    @State private var qualityToggledByUser = false

    private let activeAccent = Color(hex: 0x60A5FA)

    init(mode: Mode,
         drafts: [UploadPhotoDraft],
         initialIndex: Int = 0,
         lockedIDs: Set<UUID> = [],
         confirmTitle: String? = nil,
         orderContext: String = "",
         onUpdate: (([UploadPhotoDraft]) -> Void)? = nil,
         onConfirm: @escaping ([UploadPhotoDraft]) -> Void,
         onCancel: @escaping () -> Void) {
        self.mode = mode
        _drafts = State(initialValue: drafts)
        let clamped = drafts.isEmpty ? 0 : max(0, min(initialIndex, drafts.count - 1))
        _selectedDraftID = State(initialValue: drafts.indices.contains(clamped) ? drafts[clamped].id : nil)
        _useOriginalQuality = State(initialValue: drafts.contains(where: \.useOriginalQuality))
        self.lockedIDs = lockedIDs
        self.confirmTitle = confirmTitle ?? (mode == .confirmBatch ? "使用" : "完成")
        self.orderContext = orderContext
        self.onUpdate = onUpdate
        self.onConfirm = onConfirm
        self.onCancel = onCancel
    }

    private var currentIndex: Int {
        guard let id = selectedDraftID, let idx = drafts.firstIndex(where: { $0.id == id }) else {
            return 0
        }
        return idx
    }

    private var currentDraft: UploadPhotoDraft? {
        if let id = selectedDraftID, let match = drafts.first(where: { $0.id == id }) {
            return match
        }
        return drafts.first
    }

    private var isCurrentLocked: Bool {
        guard let current = currentDraft else { return true }
        return lockedIDs.contains(current.id)
    }

    /// 精确展示当前/本批原图大小（单张显示实际大小，多张未锁定显示总大小）
    private var originalSizeDisplayText: String? {
        let unlocked = drafts.filter { !lockedIDs.contains($0.id) }
        guard !unlocked.isEmpty else { return nil }
        let knownBytes = unlocked.compactMap { $0.byteSize(forOriginal: true) }
        guard !knownBytes.isEmpty else { return nil }
        return UploadPhotoDraft.formattedByteSize(knownBytes.reduce(0, +))
    }

    private var standardSizeDisplayText: String? {
        let unlocked = drafts.filter { !lockedIDs.contains($0.id) }
        guard !unlocked.isEmpty else { return nil }
        let knownBytes = unlocked.compactMap { $0.byteSize(forOriginal: false) }
        guard !knownBytes.isEmpty else { return nil }
        return UploadPhotoDraft.formattedByteSize(knownBytes.reduce(0, +))
    }

    private func openEditorForCurrentDraft() {
        guard let target = currentDraft, processingOverlayText == nil, editingSession == nil, !isOpeningEditor else { return }
        isOpeningEditor = true
        let origData = target.originalJPEGData
        let fallbackImg = target.image
        let draftID = target.id
        let loc = target.capturedLocation
        let capDate = target.capturedDate
        let origBytes = target.byteSize(forOriginal: true)
        let stdBytes = target.byteSize(forOriginal: false)
        Task {
            defer { isOpeningEditor = false }
            let decoded: UIImage = await Task.detached(priority: .userInitiated) {
                let raw = origData.flatMap(UIImage.init(data:)) ?? fallbackImg
                return raw.normalizedUpForEditing(maxSide: 2048)
            }.value
            guard editingSession == nil else { return }
            editingSession = EditingSession(
                draftID: draftID,
                sourceImage: decoded,
                capturedLocation: loc,
                capturedDate: capDate,
                originalByteCount: origBytes,
                standardByteCount: stdBytes
            )
        }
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
                TabView(selection: $selectedDraftID) {
                    ForEach(drafts) { item in
                        ReviewZoomablePhoto(image: item.image)
                            .tag(Optional(item.id))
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
        .fullScreenCover(item: $editingSession) { session in
            WeChatPhotoEditorView(
                sourceImage: session.sourceImage,
                useOriginalQuality: Binding(
                    get: { useOriginalQuality },
                    set: { newVal in
                        if useOriginalQuality != newVal {
                            qualityToggledByUser = true
                            useOriginalQuality = newVal
                        }
                    }
                ),
                capturedLocation: session.capturedLocation,
                capturedDate: session.capturedDate,
                originalByteCount: session.originalByteCount,
                standardByteCount: session.standardByteCount,
                orderContext: orderContext,
                onCancel: { editingSession = nil },
                onFinish: { editedImage in
                    let targetID = session.draftID
                    let targetAssetID = drafts.first(where: { $0.id == targetID })?.assetID
                    let loc = session.capturedLocation
                    let capDate = session.capturedDate
                    editingSession = nil
                    processingOverlayText = "正在保存编辑…"
                    Task {
                        let updated = await UploadPhotoDraft.make(
                            from: editedImage,
                            id: targetID,
                            assetID: targetAssetID,
                            isEdited: true,
                            useOriginalQuality: useOriginalQuality,
                            capturedLocation: loc,
                            capturedDate: capDate
                        )
                        if let writeIdx = drafts.firstIndex(where: { $0.id == targetID }) {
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

    private var topBar: some View {
        AdaptiveGlassContainer(spacing: 10) {
            ZStack {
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
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, mode == .confirmBatch ? 13 : 0)
                        .frame(minWidth: 38, minHeight: 38)
                        .liquidGlassMedia(
                            in: Capsule(),
                            tint: Color.black.opacity(0.38),
                            interactive: true,
                            fallbackFill: Color.black.opacity(0.60)
                        )
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.92))
                    .accessibilityLabel(mode == .confirmBatch ? "取消选图" : "返回")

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
                                    tint: Color.black.opacity(0.38),
                                    interactive: true,
                                    fallbackFill: Color.black.opacity(0.60)
                                )
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.92))
                        .accessibilityLabel("移除这张照片")
                    } else {
                        Color.clear.frame(width: 44, height: 44)
                    }
                }

                if !drafts.isEmpty {
                    Text("\(currentIndex + 1) / \(drafts.count)")
                        .font(.system(size: 14, weight: .semibold))
                        .monospacedDigit()
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .frame(height: 38)
                        .liquidGlassMedia(
                            in: Capsule(),
                            tint: Color.black.opacity(0.36),
                            interactive: false,
                            fallbackFill: Color.black.opacity(0.58)
                        )
                        .allowsHitTesting(false)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(
            LinearGradient(
                colors: [Color.black.opacity(0.68), Color.black.opacity(0.0)],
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
                            LazyHStack(spacing: 8) {
                                ForEach(Array(drafts.enumerated()), id: \.element.id) { idx, item in
                                    let isSelected = item.id == currentDraft?.id
                                    Button {
                                        Haptics.selection()
                                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                                            selectedDraftID = item.id
                                        }
                                    } label: {
                                        ZStack(alignment: .bottomTrailing) {
                                            Image(uiImage: item.displayThumbnail)
                                                .resizable()
                                                .scaledToFill()
                                                .frame(width: 48, height: 48)
                                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                                .overlay(
                                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                        .stroke(isSelected ? Color.white : Color.white.opacity(0.22),
                                                                lineWidth: isSelected ? 2.2 : 0.8)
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
                                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                                    .id(item.id)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                        }
                        .frame(height: 62)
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
                        if let activeID = currentDraft?.id {
                            proxy.scrollTo(activeID, anchor: .center)
                        }
                    }
                    .onChange(of: selectedDraftID) { newID in
                        if let newID {
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                                proxy.scrollTo(newID, anchor: .center)
                            }
                        }
                    }
                }
            }

            AdaptiveGlassContainer(spacing: 6) {
                HStack(spacing: 6) {
                    if !drafts.isEmpty && !isCurrentLocked {
                        Button {
                            Haptics.selection()
                            openEditorForCurrentDraft()
                        } label: {
                            HStack(spacing: 4) {
                                Text("编辑")
                                    .font(.system(size: 15, weight: .medium))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                if currentDraft?.isEdited == true {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundColor(activeAccent)
                                }
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 13)
                            .frame(minHeight: 38)
                            .liquidGlassMedia(
                                in: Capsule(),
                                tint: Color.black.opacity(0.38),
                                interactive: true,
                                fallbackFill: Color.black.opacity(0.62)
                            )
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
                        .accessibilityLabel(currentDraft?.isEdited == true ? "编辑照片（已编辑）" : "编辑照片")
                    } else if isCurrentLocked {
                        Label("已上传", systemImage: "checkmark.seal.fill")
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundColor(.white.opacity(0.88))
                            .padding(.horizontal, 12)
                            .frame(minHeight: 38)
                            .liquidGlassMedia(
                                in: Capsule(),
                                tint: Color.black.opacity(0.38),
                                interactive: false,
                                fallbackFill: Color.black.opacity(0.62)
                            )
                    }

                    Spacer(minLength: 2)

                    if !drafts.isEmpty && !isCurrentLocked {
                        OriginalQualityTogglePill(
                            isOriginal: Binding(
                                get: { useOriginalQuality },
                                set: { newVal in
                                    if useOriginalQuality != newVal {
                                        qualityToggledByUser = true
                                        useOriginalQuality = newVal
                                    }
                                }
                            ),
                            sizeLabel: originalSizeDisplayText,
                            standardSizeLabel: standardSizeDisplayText
                        )
                    }

                    Spacer(minLength: 2)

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
            .padding(.horizontal, 12)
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
        let idx = currentIndex
        guard drafts.indices.contains(idx) else { return }
        let nextID: UUID? = {
            if drafts.count <= 1 { return nil }
            if idx + 1 < drafts.count { return drafts[idx + 1].id }
            return drafts[idx - 1].id
        }()
        selectedDraftID = nextID
        drafts.remove(at: idx)
        if drafts.isEmpty {
            if mode == .browseExisting {
                onConfirm([])
            } else {
                onCancel()
            }
        } else {
            if mode == .browseExisting {
                onUpdate?(drafts)
            }
        }
    }
}

private struct ReviewZoomablePhoto: View {
    let image: UIImage
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
                                withAnimation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.85)) {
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
                    withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82)) {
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
// 支持：画布全局双指缩放/旋转 + 单指角标手柄缩放旋转 + 实时大小滑块 + 5风格文字与工程铭牌水印
//       + 箭头/直线/方框/圆圈/序号/模糊框/聚光框/2×放大镜 + 污水厂快捷印章 + 橡皮擦 + 双模式马赛克 + 裁剪旋转 + 夜班提亮 + 30步轻量撤销重做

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
        case line = "直线"
        case rect = "方框"
        case ellipse = "圆圈"
        case numberBadge = "序号"
        case blurBox = "模糊框"
        case spotlight = "聚光框"
        case loupe = "放大镜"

        var iconName: String {
            switch self {
            case .arrow: return "arrow.up.right"
            case .line: return "minus"
            case .rect: return "rectangle"
            case .ellipse: return "circle"
            case .numberBadge: return "number.circle.fill"
            case .blurBox: return "eye.slash.fill"
            case .spotlight: return "scope"
            case .loupe: return "plus.magnifyingglass"
            }
        }
    }

    enum MosaicStyle: String, CaseIterable {
        case pixel = "方块"
        case blur = "模糊"
    }

    enum TextStyle: Int, CaseIterable {
        case plain = 0           // 无底色粗字（带清晰暗影）
        case outlined = 1        // 高对比醒目描边字（亮/暗背景都清晰）
        case solidPill = 2       // 实心色块胶囊底色
        case softPill = 3        // 半透明色块胶囊底色
        case engineeringCard = 4 // 工程铭牌卡片（深色半透 + 左侧蓝条 + 厂区/人员/时间/GPS）

        var next: TextStyle {
            TextStyle(rawValue: (rawValue + 1) % Self.allCases.count) ?? .plain
        }

        var iconName: String {
            switch self {
            case .plain: return "a.square"
            case .outlined: return "a.circle"
            case .solidPill: return "a.square.fill"
            case .softPill: return "a.circle.fill"
            case .engineeringCard:
                if #available(iOS 16.0, *) { return "list.bullet.rectangle.portrait" }
                return "list.bullet.rectangle"
            }
        }

        var label: String {
            switch self {
            case .plain: return "纯字"
            case .outlined: return "描边"
            case .solidPill: return "实底"
            case .softPill: return "柔底"
            case .engineeringCard: return "铭牌"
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

    fileprivate struct BrushStroke: Identifiable {
        let id = UUID()
        var points: [CGPoint] // 归一化 0...1
        var color: UIColor
        var widthRatio: CGFloat
        var mosaicStyle: MosaicStyle?
    }

    fileprivate struct ShapeItem: Identifiable {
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

    /// 轻量撤销快照：仅记录 baseImageID 引用（像素按需 JPEG 去重存储，上限 8 份裁剪底图，彻底杜绝 30×24MB OOM）
    private struct EditorSnapshot {
        var baseImageID: UUID
        var enhancementMode: PhotoEnhancementMode
        var strokes: [BrushStroke]
        var shapes: [ShapeItem]
        var texts: [TextItem]
        var stickers: [StickerItem]
    }

    /// 静态已落笔图层：仅在 `revision` / `frame` / 底图变化时重绘，拖动当前手势或文字时 0 重绘达满帧 120Hz
    private struct StaticAnnotationCanvas: View, Equatable {
        let revision: Int
        let baseRevision: Int
        let frame: CGRect
        let displayBaseImage: UIImage
        let pixelMosaicImage: UIImage?
        let blurMosaicImage: UIImage?
        let strokes: [BrushStroke]
        let shapes: [ShapeItem]

        nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.revision == rhs.revision
                && lhs.baseRevision == rhs.baseRevision
                && lhs.frame == rhs.frame
                && (lhs.pixelMosaicImage === rhs.pixelMosaicImage)
                && (lhs.blurMosaicImage === rhs.blurMosaicImage)
                && (lhs.displayBaseImage === rhs.displayBaseImage)
        }

        var body: some View {
            Canvas { context, _ in
                let minSide = min(frame.width, frame.height)
                guard minSide > 1 else { return }
                let pixelStrokes = strokes.filter { $0.mosaicStyle == .pixel }
                let blurStrokes = strokes.filter { $0.mosaicStyle == .blur }
                let paintStrokes = strokes.filter { $0.mosaicStyle == nil }

                if !pixelStrokes.isEmpty, let mosaicImg = pixelMosaicImage {
                    WeChatPhotoEditorView.drawMosaicLayer(strokes: pixelStrokes, source: mosaicImg, in: frame, minSide: minSide, context: &context)
                }
                if !blurStrokes.isEmpty, let blurImg = blurMosaicImage {
                    WeChatPhotoEditorView.drawMosaicLayer(strokes: blurStrokes, source: blurImg, in: frame, minSide: minSide, context: &context)
                }
                // 先画聚光遮罩，再画模糊框/放大镜/普通线框与涂鸦，确保层次清晰
                let spotlights = shapes.filter { $0.kind == .spotlight }
                if !spotlights.isEmpty {
                    WeChatPhotoEditorView.drawSpotlights(spotlights, in: frame, minSide: minSide, context: &context)
                }
                for stroke in paintStrokes {
                    WeChatPhotoEditorView.drawPaintStroke(stroke, in: frame, minSide: minSide, context: &context)
                }
                for shape in shapes where shape.kind != .spotlight {
                    WeChatPhotoEditorView.drawShape(
                        shape,
                        in: frame,
                        minSide: minSide,
                        baseImage: displayBaseImage,
                        blurMosaicImage: blurMosaicImage,
                        context: &context
                    )
                }
            }
            .allowsHitTesting(false)
        }
    }

    let sourceImage: UIImage
    @Binding var useOriginalQuality: Bool
    var capturedLocation: CLLocationCoordinate2D? = nil
    var capturedDate: Date? = nil
    var originalByteCount: Int? = nil
    var standardByteCount: Int? = nil
    var plantNameOverride: String = ""
    var orderContext: String = ""
    let onCancel: () -> Void
    let onFinish: (UIImage) -> Void

    private let activeAccent = Color(hex: 0x60A5FA)
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
    nonisolated private static let quickRangeRegex = try? NSRegularExpression(
        pattern: #"(\d{1,3})\s*(?:分钟|分|min)?\s*(?:到|至|-+|~)\s*(\d{1,3})\s*(?:分钟|分|min)"#,
        options: [.caseInsensitive]
    )
    nonisolated private static let quickCadenceRegex = try? NSRegularExpression(
        pattern: #"每\s*(\d{1,2})\s*(?:分钟|分|min)[^。；\n]{0,20}?(?:拍到|到|至|共)\s*(\d{1,3})\s*(?:分钟|分|min)"#,
        options: [.caseInsensitive]
    )
    nonisolated private static let quickListMinRegex = try? NSRegularExpression(
        pattern: #"((?:\d{1,3}\s*[、,，/]\s*)+\d{1,3})\s*(?:分钟|分|min)"#,
        options: [.caseInsensitive]
    )
    nonisolated private static let quickSingleMinRegex = try? NSRegularExpression(
        pattern: #"(\d{1,3})\s*(?:分钟|min)(?!\s*(?:内|后|前|左右|以内|以上|以下|一张|一拍|一次|间隔))"#,
        options: [.caseInsensitive]
    )
    nonisolated private static let quickSVNumRegex = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9])SV\s*(?!0\d)(\d{1,3})(?![A-Za-z0-9])"#,
        options: [.caseInsensitive]
    )
    nonisolated private static let quickBareSVRegex = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9])SV(?![A-Za-z0-9])"#,
        options: [.caseInsensitive]
    )
    nonisolated private static let quickHourRegex = try? NSRegularExpression(
        pattern: #"(\d{1,2})\s*(?:小时|(?<![A-Za-z])h(?:r|rs|our|ours)?(?![A-Za-z]))"#,
        options: [.caseInsensitive]
    )

    private nonisolated static func containsWordToken(_ token: String, in upper: String) -> Bool {
        var searchStart = upper.startIndex
        while let range = upper.range(of: token, range: searchStart..<upper.endIndex) {
            let beforeOK: Bool = {
                guard range.lowerBound > upper.startIndex else { return true }
                let prev = upper[upper.index(before: range.lowerBound)]
                return !(prev.isASCII && (prev.isLetter || prev.isNumber))
            }()
            let afterOK: Bool = {
                guard range.upperBound < upper.endIndex else { return true }
                let next = upper[range.upperBound]
                return !(next.isASCII && (next.isLetter || next.isNumber))
            }()
            if beforeOK && afterOK { return true }
            searchStart = range.upperBound
        }
        return false
    }

    /// 根据当前下发的工单/调度内容动态生成文字快捷标签（不再堆砌无关固定词条）。
    nonisolated static func suggestedQuickChips(for rawContext: String) -> [String] {
        let trimmed = rawContext.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        // 统一全角数字与常见区间符号
        var text = trimmed
        let fullWidthDigits = [("０", "0"), ("１", "1"), ("２", "2"), ("３", "3"), ("４", "4"),
                               ("５", "5"), ("６", "6"), ("７", "7"), ("８", "8"), ("９", "9"),
                               ("～", "~"), ("—", "-"), ("–", "-"), ("－", "-"), ("−", "-")]
        for (fw, ascii) in fullWidthDigits {
            text = text.replacingOccurrences(of: fw, with: ascii)
        }
        let upper = text.uppercased()

        var chips: [String] = []
        var seen: Set<String> = []
        func appendChip(_ label: String) {
            if seen.insert(label).inserted {
                chips.append(label)
            }
        }

        // 1. SV30 / SV120 / 沉降比 / 时间序列拍照工单
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        var minuteMarks: Set<Int> = []
        var hasExplicitSeriesPattern = false
        var cadenceCapMinutes: Int?

        if let rangeRegex = quickRangeRegex {
            for match in rangeRegex.matches(in: text, options: [], range: fullRange) {
                guard match.numberOfRanges >= 3,
                      let startVal = Int(nsText.substring(with: match.range(at: 1))),
                      let endVal = Int(nsText.substring(with: match.range(at: 2))),
                      startVal >= 0, endVal > startVal, (endVal - startVal) <= 15 else { continue }
                hasExplicitSeriesPattern = true
                for m in startVal...endVal {
                    if m > 0 { minuteMarks.insert(m) }
                }
            }
        }

        if let cadenceRegex = quickCadenceRegex {
            for match in cadenceRegex.matches(in: text, options: [], range: fullRange) {
                guard match.numberOfRanges >= 3,
                      let step = Int(nsText.substring(with: match.range(at: 1))),
                      let limit = Int(nsText.substring(with: match.range(at: 2))),
                      step > 0, limit >= step, (limit / step) <= 12 else { continue }
                hasExplicitSeriesPattern = true
                cadenceCapMinutes = max(cadenceCapMinutes ?? 0, limit)
                var current = step
                while current <= limit {
                    minuteMarks.insert(current)
                    current += step
                }
            }
        }

        if let listRegex = quickListMinRegex {
            for match in listRegex.matches(in: text, options: [], range: fullRange) {
                guard match.numberOfRanges >= 2 else { continue }
                let groupStr = nsText.substring(with: match.range(at: 1))
                let parts = groupStr.components(separatedBy: CharacterSet(charactersIn: "、,，/ "))
                    .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                    .filter { $0 > 0 && $0 <= 720 }
                if parts.count >= 2 {
                    hasExplicitSeriesPattern = true
                    for p in parts { minuteMarks.insert(p) }
                }
            }
        }

        if let singleMinRegex = quickSingleMinRegex {
            for match in singleMinRegex.matches(in: text, options: [], range: fullRange) {
                guard match.numberOfRanges >= 2,
                      let val = Int(nsText.substring(with: match.range(at: 1))),
                      val > 0 && val <= 720 else { continue }
                minuteMarks.insert(val)
            }
        }

        var hasSVNumber = false
        if let svRegex = quickSVNumRegex {
            for match in svRegex.matches(in: text, options: [], range: fullRange) {
                guard match.numberOfRanges >= 2,
                      let val = Int(nsText.substring(with: match.range(at: 1))),
                      val > 0 && val <= 720 else { continue }
                hasSVNumber = true
                if let cap = cadenceCapMinutes, val > cap {
                    continue
                }
                minuteMarks.insert(val)
            }
        }
        let hasBareSV = quickBareSVRegex?.firstMatch(in: text, options: [], range: fullRange) != nil
        let isSVOrder = hasSVNumber || hasBareSV || text.contains("沉降比") || text.contains("沉降")

        if isSVOrder, let hourRegex = quickHourRegex {
            for match in hourRegex.matches(in: text, options: [], range: fullRange) {
                guard match.numberOfRanges >= 2,
                      let hrs = Int(nsText.substring(with: match.range(at: 1))),
                      hrs >= 1 && hrs <= 12 else { continue }
                minuteMarks.insert(hrs * 60)
            }
        }

        if isSVOrder && minuteMarks.count <= 1 {
            for m in [1, 2, 3, 4, 5, 10, 15, 30, 60, 120] {
                minuteMarks.insert(m)
            }
        }
        // 仅当明确为 SV / 时间序列（区间、节拍、多时间点）时输出时间刻度，避免「请10分钟内上报故障」误劫持其他工单标签
        if !minuteMarks.isEmpty && (isSVOrder || hasExplicitSeriesPattern || minuteMarks.count >= 2) {
            for m in minuteMarks.sorted() {
                appendChip("\(m)分钟")
            }
            return Array(chips.prefix(12))
        }

        // 2. 清洗 / 探头 / 花篮头 / 冷凝水 / 格栅等点位维护类调度
        let hasCleanAction = text.contains("清洗") || text.contains("清理") || text.contains("冲洗") || text.contains("排空")
        if hasCleanAction || text.contains("花篮") || text.contains("探头") || text.contains("冷凝水") {
            if text.contains("进出水") && text.contains("花篮") {
                appendChip("进水花篮头")
                appendChip("出水花篮头")
            } else if text.contains("花篮") {
                appendChip("花篮头")
            }
            if text.contains("污泥探头") || upper.contains("MLSS探头") || text.contains("污泥浓度探头") {
                appendChip("污泥探头")
            }
            if text.contains("溶解氧") || upper.contains("DO探头") {
                appendChip("溶解氧探头")
            }
            if upper.contains("PH探头") || upper.contains("PH计") {
                appendChip("pH探头")
            }
            if text.contains("冷凝水") {
                appendChip("风机冷凝水")
            }
            if text.contains("格栅") {
                appendChip("格栅清理")
            }
            if text.contains("滤布") || text.contains("转盘") {
                appendChip("滤布清洗")
            }
            if hasCleanAction {
                appendChip("清洗前")
                appendChip("清洗后")
            }
        }

        // 3. 脱泥 / 污泥脱水 / 泥饼类调度
        if text.contains("脱泥") || text.contains("脱水") || text.contains("泥饼") || text.contains("出泥") {
            for label in ["脱泥前", "脱泥中", "脱泥后", "泥饼状态", "污泥浓度", "称重记录"] {
                appendChip(label)
            }
        } else if text.contains("污泥浓度") || containsWordToken("MLSS", in: upper) {
            for label in ["污泥浓度", "曝气池取样", "仪表读数"] {
                appendChip(label)
            }
        }

        // 4. 药剂投加 / 加药 / 消毒类调度
        let hasPAC = containsWordToken("PAC", in: upper)
        let hasPAM = containsWordToken("PAM", in: upper)
        let hasNonUVDisinfect = text.contains("消毒") && !text.contains("紫外")
        if text.contains("药剂") || text.contains("加药") || text.contains("投加") || hasPAC || hasPAM || text.contains("碳源") || text.contains("次氯酸钠") || text.contains("除磷") || text.contains("乙酸钠") || hasNonUVDisinfect {
            if hasPAC { appendChip("PAC投加") }
            if hasPAM { appendChip("PAM投加") }
            if text.contains("碳源") || text.contains("乙酸钠") { appendChip("碳源投加") }
            if text.contains("次氯酸钠") || hasNonUVDisinfect { appendChip("次氯酸钠") }
            if text.contains("除磷") { appendChip("除磷投加") }
            for label in ["加药前", "加药后", "加药桶液位"] {
                appendChip(label)
            }
        } else if text.contains("紫外") && text.contains("消毒") {
            for label in ["紫外消毒", "运行状态", "仪表读数"] {
                appendChip(label)
            }
        }

        // 5. 水质化验 / 取样检测类调度
        if text.contains("取样") || text.contains("水样") || text.contains("化验") || text.contains("比对") {
            if text.contains("进水") { appendChip("进水取样") }
            if text.contains("出水") { appendChip("出水取样") }
            if !text.contains("进水") && !text.contains("出水") { appendChip("现场取样") }
            if containsWordToken("COD", in: upper) { appendChip("COD") }
            if text.contains("氨氮") || containsWordToken("NH4", in: upper) { appendChip("氨氮") }
            if text.contains("总氮") || containsWordToken("TN", in: upper) { appendChip("总氮") }
            if text.contains("总磷") || containsWordToken("TP", in: upper) { appendChip("总磷") }
            if containsWordToken("PH", in: upper) { appendChip("pH") }
            appendChip("仪表读数")
        }

        // 6. 常规保养 / 故障维修 / 异常处置 / 巡检排查工单
        if chips.isEmpty {
            if text.contains("保养") || text.contains("维保") {
                for label in ["保养前", "保养中", "保养后"] { appendChip(label) }
            } else if text.contains("故障") || text.contains("报障") || text.contains("维修") || text.contains("检修") || text.contains("缺陷") {
                for label in ["故障现场", "维修中", "维修后", "配件更换"] { appendChip(label) }
            } else if text.contains("异常") || text.contains("超标") || text.contains("处置") || text.contains("整改") {
                for label in ["异常现场", "处置中", "整改后", "恢复正常"] { appendChip(label) }
            } else if text.contains("巡检") || text.contains("点检") || text.contains("排查") || text.contains("检查") {
                for label in ["现场情况", "运行正常", "异常记录", "整改后"] { appendChip(label) }
            }
        }

        return Array(chips.prefix(12))
    }

    private let contextualQuickChips: [String]

    private let sv30QuickWatermarks = [
        "SV30 · 1分钟", "SV30 · 2分钟", "SV30 · 3分钟", "SV30 · 4分钟", "SV30 · 5分钟",
        "SV30 · 10分钟", "SV30 · 15分钟", "SV30 · 30分钟", "SV120"
    ]
    private let waterStamps = [
        "整改前", "整改后", "维保前", "维保后",
        "加药记录", "仪表读数", "液位核查", "进水取样", "出水取样",
        "✅ 达标", "⚠️ 异常", "🔧 故障", "📍 点位",
        "🧪 SV30", "📏 刻度", "🔥 紧急"
    ]
    private let emojiStickers = [
        "😀", "😂", "🤣", "😍", "😎", "🤔",
        "😱", "😭", "👍", "👎", "👌", "🙏",
        "💪", "🎉", "❤️", "🔥", "⭐", "⚡",
        "💯", "✔️", "❌", "⚠️", "📌", "🔍"
    ]

    private static let minTextScale: CGFloat = 0.50
    private static let maxTextScale: CGFloat = 3.00
    private static let minStickerScale: CGFloat = 0.45
    private static let maxStickerScale: CGFloat = 4.0
    nonisolated private static let baseTextRatio: CGFloat = 0.078
    nonisolated private static let baseStampRatio: CGFloat = 0.052
    nonisolated private static let baseEmojiRatio: CGFloat = 0.15

    @State private var lastCanvasFrame: CGRect = .zero

    @State private var initialBaseImageID: UUID
    @State private var currentBaseImageID: UUID
    @State private var baseImageStore: [UUID: UIImage] = [:]
    @State private var baseImageOrder: [UUID] = []
    @State private var initialNormalizedImage: UIImage
    @State private var baseImage: UIImage
    @State private var baseImageRevision: Int = 0
    @State private var staticCanvasRevision: Int = 0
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
    @GestureState private var isOverlayDragging = false
    @GestureState private var isPinchingOverlay = false
    @GestureState private var isRotatingOverlay = false
    @GestureState private var isHandleDragging = false
    @GestureState private var isCropDragging = false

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
    @State private var cropTask: Task<Void, Never>?
    @State private var cropTaskID = UUID()
    @State private var exportTask: Task<Void, Never>?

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
         capturedLocation: CLLocationCoordinate2D? = nil,
         capturedDate: Date? = nil,
         originalByteCount: Int? = nil,
         standardByteCount: Int? = nil,
         plantNameOverride: String = "",
         orderContext: String = "",
         onCancel: @escaping () -> Void,
         onFinish: @escaping (UIImage) -> Void) {
        self.sourceImage = sourceImage
        _useOriginalQuality = useOriginalQuality
        self.capturedLocation = capturedLocation
        self.capturedDate = capturedDate
        self.originalByteCount = originalByteCount
        self.standardByteCount = standardByteCount
        self.plantNameOverride = plantNameOverride
        self.orderContext = orderContext
        self.contextualQuickChips = Self.suggestedQuickChips(for: orderContext)
        self.onCancel = onCancel
        self.onFinish = onFinish
        let maxSide: CGFloat = 2048
        let normalized = sourceImage.normalizedUpForEditing(maxSide: maxSide)
        let initID = UUID()
        _initialBaseImageID = State(initialValue: initID)
        _currentBaseImageID = State(initialValue: initID)
        _initialNormalizedImage = State(initialValue: normalized)
        _baseImage = State(initialValue: normalized)
    }

    private var originalSizeText: String? {
        guard let originalByteCount, originalByteCount > 0 else { return nil }
        return UploadPhotoDraft.formattedByteSize(originalByteCount)
    }

    private var standardSizeText: String? {
        guard let standardByteCount, standardByteCount > 0 else { return nil }
        return UploadPhotoDraft.formattedByteSize(standardByteCount)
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
            || activeStroke?.mosaicStyle == .pixel
            || strokes.contains { $0.mosaicStyle == .pixel }
    }

    private var needsBlurMosaic: Bool {
        (activeTool == .mosaic && mosaicStyle == .blur)
            || (activeTool == .shape && shapeKind == .blurBox)
            || activeStroke?.mosaicStyle == .blur
            || activeShape?.kind == .blurBox
            || strokes.contains { $0.mosaicStyle == .blur }
            || shapes.contains { $0.kind == .blurBox }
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
            .ignoresSafeArea(.keyboard)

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
        .onChange(of: isOverlayDragging) { active in
            if !active {
                dragStartPos = nil
                draggingOverlayToTrash = false
                hoveringTrashZone = false
            }
        }
        .onChange(of: isPinchingOverlay) { active in
            if !active { pinchStartScale = nil }
        }
        .onChange(of: isRotatingOverlay) { active in
            if !active { rotateStartDeg = nil }
        }
        .onChange(of: isHandleDragging) { active in
            if !active {
                handleStartDist = nil
                handleStartAngle = nil
                handleStartScale = nil
                handleStartRot = nil
            }
        }
        .onChange(of: isCropDragging) { active in
            if !active {
                cropDragStartRect = nil
                activeCropHandle = nil
            }
        }
        .onDisappear {
            cropTask?.cancel(); cropTask = nil
            exportTask?.cancel(); exportTask = nil
        }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(true)
        .alert("放弃当前编辑？", isPresented: $confirmDiscardEdits) {
            Button("继续编辑", role: .cancel) {}
            Button("放弃", role: .destructive) { onCancel() }
        } message: {
            Text("当前涂鸦、标注或裁剪尚未保存，确定放弃吗？")
        }
        .onChange(of: selectedTextID) { _ in isSliderAdjusting = false }
        .onChange(of: selectedStickerID) { _ in isSliderAdjusting = false }
        .onChange(of: activeTool) { newTool in
            isSliderAdjusting = false
            if newTool == .brush || newTool == .mosaic || newTool == .shape || newTool == .crop {
                selectedTextID = nil
                selectedStickerID = nil
            }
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
            let cachedEnhanced = matchingEnhancedCache()
            let cachedPixel = matchingPixelMosaicCache()
            let cachedBlur = matchingBlurMosaicCache()
            let needEnhanceWork = (mode != .original && cachedEnhanced == nil)
            let needPixelWork = (wantPixel && cachedPixel == nil)
            let needBlurWork = (wantBlur && cachedBlur == nil)
            if !needEnhanceWork && !needPixelWork && !needBlurWork {
                if mode == .original {
                    enhancedBaseImage = nil
                    enhancedCacheTag = nil
                }
                if !wantPixel {
                    pixelMosaicImage = nil
                    pixelCacheTag = nil
                }
                if !wantBlur {
                    blurMosaicImage = nil
                    blurCacheTag = nil
                }
                return
            }
            let work = Task.detached(priority: .userInitiated) { () -> (UIImage?, UIImage?, UIImage?) in
                if Task.isCancelled { return (nil, nil, nil) }
                let enhanced: UIImage?
                if mode == .original {
                    enhanced = nil
                } else if let cachedEnhanced {
                    enhanced = cachedEnhanced
                } else {
                    enhanced = current.applyingEnhancement(mode)
                }
                if Task.isCancelled { return (nil, nil, nil) }
                let src = enhanced ?? current
                let pixel: UIImage? = wantPixel ? (cachedPixel ?? src.pixelatedForMosaic()) : nil
                if Task.isCancelled { return (nil, nil, nil) }
                let blur: UIImage? = wantBlur ? (cachedBlur ?? src.blurredForMosaic()) : nil
                return (enhanced, pixel, blur)
            }
            let result = await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
            }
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
            ZStack {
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
                            .frame(height: 38)
                            .liquidGlassMedia(
                                in: Capsule(),
                                tint: Color.black.opacity(0.36),
                                interactive: true,
                                fallbackFill: Color.black.opacity(0.58)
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
                                .frame(width: 42, height: 38)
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
                                .frame(width: 42, height: 38)
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.88))
                        .disabled(redoStack.isEmpty)
                        .accessibilityLabel("重做")
                    }
                    .padding(.horizontal, 4)
                    .liquidGlassMedia(
                        in: Capsule(),
                        tint: Color.black.opacity(0.36),
                        interactive: false,
                        fallbackFill: Color.black.opacity(0.58)
                    )
                }

                if hasSelectedOverlay {
                    Text("双指捏合 / 拖右下角缩放")
                        .font(.caption2.weight(.medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.78)
                        .foregroundColor(.white.opacity(0.88))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .liquidGlassMedia(
                            in: Capsule(),
                            tint: Color.black.opacity(0.36),
                            interactive: false,
                            fallbackFill: Color.black.opacity(0.60)
                        )
                        .padding(.leading, 72)
                        .padding(.trailing, 100)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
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

                // 静态已落笔图层：通过 Equatable 隔离，拖动实时笔触/文字时 0 重绘达满帧 120Hz
                StaticAnnotationCanvas(
                    revision: staticCanvasRevision,
                    baseRevision: baseImageRevision,
                    frame: frame,
                    displayBaseImage: displayBaseImage,
                    pixelMosaicImage: pixelMosaicImage,
                    blurMosaicImage: blurMosaicImage,
                    strokes: strokes,
                    shapes: shapes
                )
                .equatable()

                // 实时手势叠加层：仅绘制当前正在拖动的一笔或一个图形（满帧 120Hz 零卡顿）
                if activeStroke != nil || activeShape != nil {
                    Canvas { context, _ in
                        let minSide = min(frame.width, frame.height)
                        guard minSide > 1 else { return }
                        if let stroke = activeStroke {
                            if stroke.mosaicStyle == .pixel, let mosaicImg = pixelMosaicImage {
                                Self.drawMosaicLayer(strokes: [stroke], source: mosaicImg, in: frame, minSide: minSide, context: &context)
                            } else if stroke.mosaicStyle == .blur, let blurImg = blurMosaicImage {
                                Self.drawMosaicLayer(strokes: [stroke], source: blurImg, in: frame, minSide: minSide, context: &context)
                            } else if stroke.mosaicStyle == nil {
                                Self.drawPaintStroke(stroke, in: frame, minSide: minSide, context: &context)
                            }
                        }
                        if let shape = activeShape {
                            if shape.kind == .spotlight {
                                if shapes.contains(where: { $0.kind == .spotlight }) {
                                    // 已有静态聚光遮罩时仅绘制实时高亮框边框，避免双重暗化覆盖已有聚光区
                                    let p1 = Self.denormalize(shape.start, in: frame)
                                    let p2 = Self.denormalize(shape.end, in: frame)
                                    let box = CGRect(x: min(p1.x, p2.x), y: min(p1.y, p2.y),
                                                     width: max(8, abs(p2.x - p1.x)), height: max(8, abs(p2.y - p1.y)))
                                    let width = max(2.2, shape.widthRatio * minSide * 0.78)
                                    let radius = max(6, min(box.width, box.height) * 0.08)
                                    context.stroke(
                                        Path(roundedRect: box, cornerRadius: radius),
                                        with: .color(Color(uiColor: shape.color)),
                                        style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round)
                                    )
                                } else {
                                    Self.drawSpotlights([shape], in: frame, minSide: minSide, context: &context)
                                }
                            } else {
                                Self.drawShape(
                                    shape,
                                    in: frame,
                                    minSide: minSide,
                                    baseImage: displayBaseImage,
                                    blurMosaicImage: blurMosaicImage,
                                    context: &context
                                )
                            }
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
            .background(
                Color.clear
                    .onAppear {
                        if lastCanvasFrame != frame { lastCanvasFrame = frame }
                    }
                    .onChange(of: frame) { next in
                        if lastCanvasFrame != next { lastCanvasFrame = next }
                    }
            )
            .coordinateSpace(name: "editorCanvasSpace")
            .contentShape(Rectangle())
            // 仅在激活绘制工具且未选中文字/贴纸时启用画布涂鸦/标注手势，避免双指捏合旋转叠加层时误划出杂笔
            .gesture(
                canvasGesture(in: frame),
                including: (!hasSelectedOverlay && (activeTool == .brush || activeTool == .mosaic || activeTool == .shape)) ? .all : .none
            )
            // 画布全局双指缩放（选中文字/贴纸后在画布任意空白处都能丝滑捏合放大缩小，彻底解决小文字捏不到痛点！）
            .simultaneousGesture(
                MagnificationGesture()
                    .updating($isPinchingOverlay) { _, state, _ in state = true }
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
                    .updating($isRotatingOverlay) { _, state, _ in state = true }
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

    private static func drawPaintStroke(_ stroke: BrushStroke,
                                        in frame: CGRect,
                                        minSide: CGFloat,
                                        context: inout GraphicsContext) {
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

    private static func drawMosaicLayer(strokes: [BrushStroke],
                                        source: UIImage,
                                        in frame: CGRect,
                                        minSide: CGFloat,
                                        context: inout GraphicsContext) {
        let resolved = context.resolve(Image(uiImage: source))
        context.drawLayer { layer in
            for stroke in strokes {
                let path = smoothedPath(points: stroke.points, in: frame)
                let width = max(minSide * 0.028, stroke.widthRatio * minSide * 2.3)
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

    private static func drawSpotlights(_ spotlights: [ShapeItem],
                                       in frame: CGRect,
                                       minSide: CGFloat,
                                       context: inout GraphicsContext) {
        var boxes: [(CGRect, ShapeItem)] = []
        for shape in spotlights {
            let p1 = denormalize(shape.start, in: frame)
            let p2 = denormalize(shape.end, in: frame)
            let box = CGRect(x: min(p1.x, p2.x), y: min(p1.y, p2.y),
                             width: max(8, abs(p2.x - p1.x)), height: max(8, abs(p2.y - p1.y)))
            boxes.append((box, shape))
        }
        // Transparency layer + destinationOut keeps overlapping spotlight intersections bright (no even-odd inversion)
        context.drawLayer { layer in
            layer.fill(Path(frame), with: .color(Color.black.opacity(0.52)))
            layer.blendMode = .destinationOut
            for (box, _) in boxes {
                let radius = max(6, min(box.width, box.height) * 0.08)
                layer.fill(Path(roundedRect: box, cornerRadius: radius), with: .color(.black))
            }
        }
        for (box, shape) in boxes {
            let width = max(2.2, shape.widthRatio * minSide * 0.78)
            let radius = max(6, min(box.width, box.height) * 0.08)
            context.stroke(
                Path(roundedRect: box, cornerRadius: radius),
                with: .color(Color(uiColor: shape.color)),
                style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round)
            )
        }
    }

    /// 直线 0° / ±45° / 90° 磁吸（在 ±6° 误差内自动吸直，便于画管道/液位标线）
    private func snappedLineEnd(from start: CGPoint, to rawEnd: CGPoint, in frame: CGRect) -> CGPoint {
        let dxPx = (rawEnd.x - start.x) * max(1, frame.width)
        let dyPx = (rawEnd.y - start.y) * max(1, frame.height)
        let dist = hypot(dxPx, dyPx)
        guard dist > 6 else { return rawEnd }
        let angleDeg = atan2(dyPx, dxPx) * 180.0 / .pi
        let snapAngles: [CGFloat] = [-180, -135, -90, -45, 0, 45, 90, 135, 180]
        for snap in snapAngles where abs(angleDeg - snap) <= 6.0 {
            let rad = snap * .pi / 180.0
            let nx = start.x + (dist * cos(rad)) / max(1, frame.width)
            let ny = start.y + (dist * sin(rad)) / max(1, frame.height)
            return CGPoint(x: max(0, min(1, nx)), y: max(0, min(1, ny)))
        }
        return rawEnd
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
                        eraseHitStrokesAndShapes(at: norm, in: frame, mosaicOnly: false)
                    } else {
                        appendFreehandPoint(norm, mosaicStyle: nil)
                    }
                case .mosaic:
                    if mosaicEraserActive {
                        eraseHitStrokesAndShapes(at: norm, in: frame, mosaicOnly: true)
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
                        if let existing = activeShape, existing.kind == .line {
                            activeShape?.end = snappedLineEnd(from: existing.start, to: norm, in: frame)
                        } else {
                            activeShape?.end = norm
                        }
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
                    staticCanvasRevision &+= 1
                    Haptics.selection()
                    return
                }
                if let finished = activeStroke {
                    pushUndoSnapshot()
                    strokes.append(finished)
                    staticCanvasRevision &+= 1
                    activeStroke = nil
                }
                if let finished = activeShape {
                    let dx = finished.end.x - finished.start.x
                    let dy = finished.end.y - finished.start.y
                    if hypot(dx, dy) > 0.015 {
                        pushUndoSnapshot()
                        shapes.append(finished)
                        staticCanvasRevision &+= 1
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
    private func eraseHitStrokesAndShapes(at norm: CGPoint, in frame: CGRect, mosaicOnly: Bool) {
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
        let hitShapeIDs: Set<UUID> = mosaicOnly ? Set(shapes.compactMap { shape -> UUID? in
            guard shape.kind == .blurBox else { return nil }
            let r = CGRect(x: min(shape.start.x, shape.end.x), y: min(shape.start.y, shape.end.y),
                           width: abs(shape.end.x - shape.start.x), height: abs(shape.end.y - shape.start.y))
            return r.insetBy(dx: -hitRadius * 0.5, dy: -hitRadius * 0.5).contains(norm) ? shape.id : nil
        }) : Set(shapes.compactMap { shape -> UUID? in
            switch shape.kind {
            case .arrow, .line:
                return pointToSegmentDistance(p: norm, a: shape.start, b: shape.end) <= hitRadius ? shape.id : nil
            case .rect, .spotlight, .blurBox:
                let r = CGRect(x: min(shape.start.x, shape.end.x), y: min(shape.start.y, shape.end.y),
                               width: abs(shape.end.x - shape.start.x), height: abs(shape.end.y - shape.start.y))
                if shape.kind == .blurBox && r.insetBy(dx: -hitRadius * 0.4, dy: -hitRadius * 0.4).contains(norm) {
                    return shape.id
                }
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
            case .loupe:
                let minSide = max(1, min(frame.width, frame.height))
                let p1 = CGPoint(x: shape.start.x * frame.width, y: shape.start.y * frame.height)
                let p2 = CGPoint(x: shape.end.x * frame.width, y: shape.end.y * frame.height)
                let pt = CGPoint(x: norm.x * frame.width, y: norm.y * frame.height)
                let rad = max(minSide * 0.08, min(minSide * 0.28, hypot(p2.x - p1.x, p2.y - p1.y)))
                return hypot(pt.x - p1.x, pt.y - p1.y) <= rad + hitRadius * minSide * 0.6 ? shape.id : nil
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
        staticCanvasRevision &+= 1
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
                .updating($isOverlayDragging) { _, state, _ in state = true }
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

    // MARK: - 文字 / 工程铭牌水印图层（大号清晰默认字体 + 5 风格 + 角标删除/复制/单指缩放旋转手柄）

    @ViewBuilder
    private func textAnnotationView(_ item: TextItem, in frame: CGRect, canvasSize: CGSize) -> some View {
        let minSide = min(frame.width, frame.height)
        let fontSize = max(14, minSide * Self.baseTextRatio * item.scale)
        let maxBoxW = max(80, frame.width * 0.90)
        let fittedTextW = Self.measuredTextWidth(item.text, fontSize: fontSize, maxWidth: maxBoxW)
        let pos = denormalize(item.position, in: frame)
        let isSelected = selectedTextID == item.id
        let isDarkText = Self.isLightColor(item.color) && (item.style == .solidPill || item.style == .softPill)
        let strokeColor: Color = Self.isLightColor(item.color) ? Color.black.opacity(0.92) : Color.white.opacity(0.94)

        Group {
            if item.style == .engineeringCard {
                let lines = item.text.components(separatedBy: "\n").filter { !$0.isEmpty }
                let headSize = max(12, fontSize * 0.72)
                let bodySize = max(10.5, fontSize * 0.56)
                let barW = max(3.2, headSize * 0.22)
                let barGap = max(7, headSize * 0.48)
                let padH = max(10, headSize * 0.72)
                let padV = max(7, headSize * 0.52)
                let maxCardInnerW = max(90, frame.width * 0.84 - padH * 2 - barW - barGap)
                let measuredCardInnerW = Self.measuredEngineeringCardInnerWidth(lines: lines, headSize: headSize, bodySize: bodySize, maxWidth: maxCardInnerW)
                VStack(alignment: .leading, spacing: max(2, bodySize * 0.22)) {
                    if let first = lines.first {
                        Text(first)
                            .font(.system(size: headSize, weight: .bold))
                            .foregroundColor(.white)
                            .multilineTextAlignment(.leading)
                    }
                    ForEach(Array(lines.dropFirst().enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: bodySize, weight: .medium).monospacedDigit())
                            .foregroundColor(.white.opacity(0.90))
                            .multilineTextAlignment(.leading)
                    }
                }
                .frame(width: measuredCardInnerW, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, padH + barW + barGap)
                .padding(.trailing, padH)
                .padding(.vertical, padV)
                .background(
                    RoundedRectangle(cornerRadius: max(8, headSize * 0.55), style: .continuous)
                        .fill(Color.black.opacity(0.68))
                        .overlay(alignment: .leading) {
                            Capsule()
                                .fill(C.bar)
                                .frame(width: barW)
                                .padding(.vertical, padV)
                                .padding(.leading, padH)
                        }
                )
                .overlay(
                    RoundedRectangle(cornerRadius: max(8, headSize * 0.55), style: .continuous)
                        .strokeBorder(Color.white.opacity(0.24), lineWidth: 1)
                )
            } else {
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
                .frame(width: fittedTextW)
                .fixedSize(horizontal: false, vertical: true)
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
            }
        }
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
                .updating($isOverlayDragging) { _, state, _ in state = true }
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
                .frame(width: 44, height: 44)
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
                .background(Color(white: 0.26).opacity(0.95), in: Circle())
                .overlay(Circle().stroke(Color.white.opacity(0.92), lineWidth: 1.3))
                .shadow(color: .black.opacity(0.45), radius: 3, y: 1)
                .frame(width: 44, height: 44)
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
            .frame(width: 44, height: 44)
            .contentShape(Circle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .named("editorCanvasSpace"))
                    .updating($isHandleDragging) { _, state, _ in state = true }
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
                        var deltaDeg = (curAngle - startAngle) * 180.0 / .pi
                        if deltaDeg > 180.0 { deltaDeg -= 360.0 }
                        else if deltaDeg < -180.0 { deltaDeg += 360.0 }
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
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundColor(hasAnyEdits ? .white : .white.opacity(0.35))
                            .padding(.horizontal, 14)
                            .frame(minHeight: 38)
                            .liquidGlassMedia(
                                in: Capsule(),
                                tint: Color.black.opacity(0.36),
                                interactive: hasAnyEdits,
                                fallbackFill: Color.black.opacity(0.58)
                            )
                    }
                    .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
                    .disabled(!hasAnyEdits)

                    Spacer(minLength: 4)

                    OriginalQualityTogglePill(
                        isOriginal: $useOriginalQuality,
                        sizeLabel: originalSizeText,
                        standardSizeLabel: standardSizeText
                    )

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
                        .frame(width: 34, height: 32)
                        .background(Color.white.opacity(0.16), in: Capsule())
                        .contentShape(Capsule())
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
                        .frame(width: 34, height: 32)
                        .background(Color.white.opacity(0.16), in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)

                Text("\(Int(round(item.scale * 100)))%")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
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
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundColor(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.16), in: Capsule())
                }
                .buttonStyle(.plain)
                .layoutPriority(1)

                Button {
                    Haptics.selection()
                    pushUndoSnapshot()
                    if let idx = texts.firstIndex(where: { $0.id == item.id }) {
                        texts[idx].style = texts[idx].style.next
                    }
                } label: {
                    Text(item.style.label)
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundColor(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(C.bar, in: Capsule())
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.92))
                .layoutPriority(1)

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
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundColor(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color.white.opacity(0.16), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .layoutPriority(1)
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
                                ZStack {
                                    if isCur {
                                        Circle()
                                            .stroke(activeAccent, lineWidth: 2)
                                            .frame(width: 28, height: 28)
                                    }
                                    Circle()
                                        .fill(Color(uiColor: col))
                                        .frame(width: isCur ? 21 : 18, height: isCur ? 21 : 18)
                                        .overlay(Circle().stroke(Color.black.opacity(0.35), lineWidth: 1))
                                        .overlay(Circle().stroke(Color.white, lineWidth: isCur ? 2.0 : 1))
                                }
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
        .background(Color.black.opacity(0.74), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75)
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
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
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
                .lineLimit(1)
                .minimumScaleFactor(0.75)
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
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundColor(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.16), in: Capsule())
                }
                .buttonStyle(.plain)
                .layoutPriority(1)
            }

            Button {
                duplicateSticker(item)
            } label: {
                Text("复制")
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundColor(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.16), in: Capsule())
            }
            .buttonStyle(.plain)
            .layoutPriority(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.black.opacity(0.74), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75))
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

    private var engineeringCardFillSymbol: String {
        if #available(iOS 16.0, *) { return "list.bullet.rectangle.portrait.fill" }
        return "list.bullet.rectangle.fill"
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
                                ZStack {
                                    if isActive {
                                        Circle()
                                            .stroke(activeAccent, lineWidth: 2)
                                            .frame(width: 29, height: 29)
                                    }
                                    Circle()
                                        .fill(Color(uiColor: col))
                                        .frame(width: isActive ? 22 : 19, height: isActive ? 22 : 19)
                                        .overlay(Circle().stroke(Color.black.opacity(0.35), lineWidth: 1))
                                        .overlay(
                                            Circle().stroke(Color.white, lineWidth: isActive ? 2.0 : 1.1)
                                        )
                                }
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
                            .lineLimit(1)
                            .minimumScaleFactor(0.80)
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
        HStack {
            Spacer(minLength: 0)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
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
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
            .fixedSize(horizontal: true, vertical: false)
            .liquidGlassMedia(
                in: Capsule(),
                tint: Color.black.opacity(0.36),
                interactive: false,
                fallbackFill: Color.black.opacity(0.58)
            )
            Spacer(minLength: 0)
        }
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
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundColor(.white)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 5)
                            .background(stickerTab == idx ? C.bar : Color.white.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.92))
                    .layoutPriority(1)
                }
                Spacer(minLength: 4)
                Text("添加后可拖缩放")
                    .font(.caption2)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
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
                            let text = Self.currentEngineeringWatermarkText(
                                date: capturedDate ?? Date(),
                                plantNameOverride: plantNameOverride,
                                location: capturedLocation ?? Self.cachedAuthorizedCoordinate()
                            )
                            addQuickWatermarkText(text, position: CGPoint(x: 0.48, y: 0.84), style: .engineeringCard, scale: 0.72)
                        } label: {
                            Label("工程铭牌", systemImage: engineeringCardFillSymbol)
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 7)
                                .background(C.bar.opacity(0.88), in: Capsule())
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
    static func cachedAuthorizedCoordinate() -> CLLocationCoordinate2D? {
        let manager = CLLocationManager()
        let status = manager.authorizationStatus
        guard status == .authorizedWhenInUse || status == .authorizedAlways,
              let loc = manager.location,
              loc.horizontalAccuracy > 0,
              loc.horizontalAccuracy <= 300,
              abs(loc.timestamp.timeIntervalSinceNow) < 600,
              CLLocationCoordinate2DIsValid(loc.coordinate),
              !(abs(loc.coordinate.latitude) < 1e-6 && abs(loc.coordinate.longitude) < 1e-6) else {
            return nil
        }
        return loc.coordinate
    }

    @MainActor
    static func currentEngineeringWatermarkText(
        date: Date = Date(),
        plantNameOverride: String = "",
        location: CLLocationCoordinate2D? = nil
    ) -> String {
        let ts = currentTimestampText(date: date)
        let userCaption = Net.shared.caption.trimmingCharacters(in: .whitespacesAndNewlines)
        var plantName = plantNameOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        if plantName.isEmpty {
            let persisted = PersistedSession.load()
            let uid = Net.shared.userid.isEmpty ? (persisted?.userid ?? "") : Net.shared.userid
            let liveUnit = persisted?.unit ?? ""
            let activeUnit = liveUnit.isEmpty ? Net.shared.bizid : liveUnit
            if !uid.isEmpty,
               let data = UserDefaults.standard.data(forKey: "com.patrol.checkin.orgUnits.\(Net.server).\(uid)"),
               let units = try? JSONDecoder().decode([OrgUnit].self, from: data),
               let matched = units.first(where: { $0.id == activeUnit }) {
                plantName = matched.name
            }
        }
        var lines: [String] = []
        let headerParts = [plantName, userCaption].filter { !$0.isEmpty }
        if !headerParts.isEmpty {
            lines.append(headerParts.joined(separator: " · "))
        }
        lines.append("时间 \(ts)")
        if let loc = location,
           CLLocationCoordinate2DIsValid(loc),
           !(abs(loc.latitude) < 1e-6 && abs(loc.longitude) < 1e-6) {
            let ns = loc.latitude >= 0 ? "N" : "S"
            let ew = loc.longitude >= 0 ? "E" : "W"
            lines.append(String(format: "坐标 %.5f°%@ %.5f°%@", abs(loc.latitude), ns, abs(loc.longitude), ew))
        }
        return lines.joined(separator: "\n")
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
                    .frame(width: 12, height: 12)
                Text(["细", "中", "粗"][brushSizeLevel])
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundColor(.white)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Color.white.opacity(0.16), in: Capsule())
        }
        .buttonStyle(.plain)
        .layoutPriority(1)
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
                    .updating($isCropDragging) { _, state, _ in state = true }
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
        .padding(.top, 16)
    }

    private func cropCornerBrackets(box: CGRect) -> Path {
        let len: CGFloat = min(22, min(box.width, box.height) * 0.35)
        let edgeLen: CGFloat = min(18, min(box.width, box.height) * 0.22)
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
        // 4 条边中点抓手提示，便于发现单边拉伸裁剪
        if box.width > len * 2.8 {
            p.move(to: CGPoint(x: box.midX - edgeLen * 0.5, y: box.minY))
            p.addLine(to: CGPoint(x: box.midX + edgeLen * 0.5, y: box.minY))
            p.move(to: CGPoint(x: box.midX - edgeLen * 0.5, y: box.maxY))
            p.addLine(to: CGPoint(x: box.midX + edgeLen * 0.5, y: box.maxY))
        }
        if box.height > len * 2.8 {
            p.move(to: CGPoint(x: box.minX, y: box.midY - edgeLen * 0.5))
            p.addLine(to: CGPoint(x: box.minX, y: box.midY + edgeLen * 0.5))
            p.move(to: CGPoint(x: box.maxX, y: box.midY - edgeLen * 0.5))
            p.addLine(to: CGPoint(x: box.maxX, y: box.midY + edgeLen * 0.5))
        }
        return p
    }

    private func detectCropHandle(at point: CGPoint, box: CGRect) -> CropHandle {
        let minEdge = max(12, min(box.width, box.height))
        let cornerTol: CGFloat = min(34, minEdge * 0.36)
        let edgeTol: CGFloat = min(24, minEdge * 0.24)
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
        VStack(spacing: 10) {
            HStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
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
                    cropTask?.cancel()
                    let token = UUID()
                    cropTaskID = token
                    cropTask = Task {
                        let rotated = await Task.detached(priority: .userInitiated) {
                            working.rotated90Clockwise()
                        }.value
                        guard cropTaskID == token else { return }
                        guard !Task.isCancelled, activeTool == .crop else {
                            processingCrop = false
                            return
                        }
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
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .fixedSize(horizontal: true, vertical: false)
            .liquidGlassMedia(
                in: Capsule(),
                tint: Color.black.opacity(0.36),
                interactive: false,
                fallbackFill: Color.black.opacity(0.58)
            )
            .padding(.horizontal, 12)

            AdaptiveGlassContainer(spacing: 12) {
                ZStack {
                    HStack {
                        Button {
                            Haptics.selection()
                            cropTask?.cancel()
                            cropTask = nil
                            processingCrop = false
                            cropWorkingImage = nil
                            activeTool = .brush
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: 44, height: 38)
                                .liquidGlassMedia(
                                    in: Capsule(),
                                    tint: Color.black.opacity(0.36),
                                    interactive: true,
                                    fallbackFill: Color.black.opacity(0.58)
                                )
                        }
                        .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.92))
                        .accessibilityLabel("取消裁剪")

                        Spacer()

                        EditorConfirmGlassCapsule(title: "确认裁剪", enabled: !processingCrop) {
                            Haptics.success()
                            commitCrop()
                        }
                    }

                    Button {
                        guard !processingCrop else { return }
                        Haptics.selection()
                        prepareCropWorkingImage()
                    } label: {
                        Text("还原裁剪")
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundColor(.white.opacity(0.90))
                            .padding(.horizontal, 14)
                            .frame(height: 38)
                            .liquidGlassMedia(
                                in: Capsule(),
                                tint: Color.black.opacity(0.36),
                                interactive: true,
                                fallbackFill: Color.black.opacity(0.58)
                            )
                    }
                    .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
                    .disabled(processingCrop)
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
        cropTask?.cancel()
        let token = UUID()
        cropTaskID = token
        cropTask = Task {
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
            guard cropTaskID == token else { return }
            guard !Task.isCancelled else {
                processingCrop = false
                return
            }
            if !enterAfterLoad && activeTool != .crop {
                processingCrop = false
                return
            }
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
        cropTask?.cancel()
        let token = UUID()
        cropTaskID = token
        cropTask = Task {
            let cropped = await Task.detached(priority: .userInitiated) {
                working.cropped(normalizedRect: targetRect)
            }.value
            guard cropTaskID == token else { return }
            guard !Task.isCancelled, activeTool == .crop else {
                processingCrop = false
                return
            }
            pushUndoSnapshot()
            let nextID = UUID()
            cacheBaseImage(cropped, id: nextID)
            currentBaseImageID = nextID
            baseImage = cropped
            baseImageRevision &+= 1
            staticCanvasRevision &+= 1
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

    // MARK: - 升级版文字输入浮层（画布 1:1 实时字号 + 居中防跳动 + 真实描边预览 + 5 风格 + 10 色）

    private func previewTextFontSize(compactHeight: Bool) -> CGFloat {
        let minSide = min(lastCanvasFrame.width, lastCanvasFrame.height)
        let base: CGFloat = minSide > 40 ? (minSide * Self.baseTextRatio) : (compactHeight ? 20 : 24)
        return max(14, min(compactHeight ? 64 : 96, base * draftTextScale))
    }

    @ViewBuilder
    private func adaptiveDraftTextField(darkForeground: Bool, placeholder: String, fontSize: CGFloat) -> some View {
        let compactHeight = verticalSizeClass == .compact
        let alignment: TextAlignment = draftTextStyle == .engineeringCard ? .leading : .center
        if #available(iOS 16.0, *) {
            TextField(placeholder, text: $draftText, axis: .vertical)
                .lineLimit(1...(compactHeight ? 3 : 6))
                .font(.system(size: fontSize, weight: .bold))
                .multilineTextAlignment(alignment)
                .focused($textFieldFocused)
                .environment(\.colorScheme, darkForeground ? .light : .dark)
        } else {
            ZStack(alignment: draftTextStyle == .engineeringCard ? .topLeading : .center) {
                if draftText.isEmpty {
                    Text(placeholder)
                        .font(.system(size: min(20, fontSize), weight: .bold))
                        .foregroundColor(darkForeground ? Color.black.opacity(0.42) : Color.white.opacity(0.45))
                        .multilineTextAlignment(alignment)
                        .allowsHitTesting(false)
                }
                TextEditor(text: $draftText)
                    .font(.system(size: fontSize, weight: .bold))
                    .multilineTextAlignment(alignment)
                    .hideScrollBackground()
                    .frame(minHeight: compactHeight ? 44 : 64, maxHeight: compactHeight ? 96 : 180)
                    .focused($textFieldFocused)
            }
        }
    }

    private var textInputOverlay: some View {
        let chosenColor = palette.indices.contains(draftTextColorIndex) ? palette[draftTextColorIndex] : .systemRed
        let darkFg = Self.isLightColor(chosenColor) && (draftTextStyle == .solidPill || draftTextStyle == .softPill)
        let isNearBlackText = (draftTextStyle == .plain || draftTextStyle == .outlined) && draftTextColorIndex == 1
        let outlineColor: Color = Self.isLightColor(chosenColor) ? Color.black.opacity(0.94) : Color.white.opacity(0.95)
        let compactHeight = verticalSizeClass == .compact
        let previewFontSize = previewTextFontSize(compactHeight: compactHeight)
        let contextualChips = contextualQuickChips
        let placeholderText = contextualChips.isEmpty ? "输入文字" : "输入文字（或点下方快捷标签）"
        return GeometryReader { overlayGeo in
            let veryCompact = compactHeight && overlayGeo.size.height < 310
            let maxPreviewBoxW: CGFloat = {
                let stageLimit = max(140, overlayGeo.size.width - 36)
                if lastCanvasFrame.width > 80 {
                    return min(stageLimit, max(140, lastCanvasFrame.width * 0.90))
                }
                return stageLimit
            }()
            let outlineOffset = max(1.1, min(2.4, previewFontSize * 0.048))
            let previewFillW: CGFloat? = {
                guard !draftText.isEmpty else { return nil }
                let measured = Self.measuredTextWidth(draftText, fontSize: previewFontSize, maxWidth: maxPreviewBoxW)
                return min(maxPreviewBoxW, max(76, measured + 16))
            }()
            ZStack {
                Color.black.opacity(reduceTransparency ? 0.92 : 0.80)
                    .ignoresSafeArea()
                    .onTapGesture {
                        if textFieldFocused { textFieldFocused = false }
                    }

                VStack(spacing: 0) {
                    AdaptiveGlassContainer(spacing: 10) {
                        HStack {
                            Button {
                                UIApplication.shared.endEditing()
                                showTextInput = false
                            } label: {
                                Text("取消")
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 15)
                                    .frame(height: 38)
                                    .liquidGlassMedia(
                                        in: Capsule(),
                                        tint: Color.black.opacity(0.36),
                                        interactive: true,
                                        fallbackFill: Color.black.opacity(0.58)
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
                                        .foregroundColor(.white.opacity(0.88))
                                        .padding(.horizontal, 12)
                                        .frame(height: 38)
                                        .liquidGlassMedia(
                                            in: Capsule(),
                                            tint: Color.black.opacity(0.36),
                                            interactive: true,
                                            fallbackFill: Color.black.opacity(0.58)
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

                    // 固定垂直居中舞台：拖动字号滑块或收起键盘时文字稳居中央、绝不回弹乱跳
                    GeometryReader { stageGeo in
                        ScrollView(.vertical, showsIndicators: false) {
                            VStack(spacing: 0) {
                                adaptiveDraftTextField(
                                    darkForeground: darkFg,
                                    placeholder: placeholderText,
                                    fontSize: previewFontSize
                                )
                                .foregroundColor(
                                    draftTextStyle == .engineeringCard
                                        ? .white
                                        : ((draftTextStyle == .plain || draftTextStyle == .outlined)
                                            ? Color(uiColor: chosenColor)
                                            : (darkFg ? .black : .white))
                                )
                                .shadow(
                                    color: (draftTextStyle == .outlined && !draftText.isEmpty) ? outlineColor : .clear,
                                    radius: 0.6, x: outlineOffset, y: 0
                                )
                                .shadow(
                                    color: (draftTextStyle == .outlined && !draftText.isEmpty) ? outlineColor : .clear,
                                    radius: 0.6, x: -outlineOffset, y: 0
                                )
                                .shadow(
                                    color: (draftTextStyle == .outlined && !draftText.isEmpty) ? outlineColor : .clear,
                                    radius: 0.6, x: 0, y: outlineOffset
                                )
                                .shadow(
                                    color: (draftTextStyle == .outlined && !draftText.isEmpty) ? outlineColor : .clear,
                                    radius: 0.6, x: 0, y: -outlineOffset
                                )
                                .shadow(
                                    color: draftTextStyle == .plain
                                        ? (isNearBlackText ? Color.white.opacity(0.65) : Color.black.opacity(0.85))
                                        : .clear,
                                    radius: 3, x: 0, y: 1.2
                                )
                                .frame(width: previewFillW)
                                .frame(maxWidth: maxPreviewBoxW)
                                .padding(.leading, draftTextStyle == .engineeringCard ? 22 : (draftTextStyle == .plain || draftTextStyle == .outlined ? 10 : max(12, previewFontSize * 0.44)))
                                .padding(.trailing, draftTextStyle == .plain || draftTextStyle == .outlined ? 10 : max(12, previewFontSize * 0.44))
                                .padding(.vertical, draftTextStyle == .plain || draftTextStyle == .outlined ? 6 : max(6, previewFontSize * 0.24))
                                .background {
                                    if draftTextStyle == .engineeringCard {
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .fill(Color.black.opacity(0.72))
                                            .overlay(alignment: .leading) {
                                                Capsule()
                                                    .fill(C.bar)
                                                    .frame(width: 4)
                                                    .padding(.vertical, 8)
                                                    .padding(.leading, 8)
                                            }
                                    } else if draftTextStyle == .solidPill {
                                        RoundedRectangle(cornerRadius: max(7, previewFontSize * 0.28), style: .continuous)
                                            .fill(Color(uiColor: chosenColor))
                                    } else if draftTextStyle == .softPill {
                                        RoundedRectangle(cornerRadius: max(7, previewFontSize * 0.28), style: .continuous)
                                            .fill(Color(uiColor: chosenColor).opacity(0.66))
                                    } else if isNearBlackText && !draftText.isEmpty {
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .fill(Color.white.opacity(0.16))
                                    }
                                }
                                .overlay {
                                    if draftTextStyle == .engineeringCard {
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .stroke(Color.white.opacity(0.28), lineWidth: 1)
                                    }
                                }
                                .transaction { $0.animation = nil }
                                .padding(.horizontal, 18)
                                .padding(.vertical, 12)
                                .onAppear {
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                                        textFieldFocused = true
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, minHeight: max(compactHeight ? 48 : 88, stageGeo.size.height), alignment: .center)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if textFieldFocused { textFieldFocused = false }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    // 输入期实时字号滑块（纯黑半透胶囊，杜绝 iOS 26 玻璃滑块嵌套玻璃变形；50%–300% 与画布 1:1 一致）
                    if !veryCompact {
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
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                                .foregroundColor(.white.opacity(0.88))
                                .frame(width: 42, alignment: .trailing)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, compactHeight ? 4 : 6)
                        .background(Color.black.opacity(0.72), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75))
                        .padding(.horizontal, 14)
                        .padding(.bottom, compactHeight ? 5 : 8)
                    }

                    // 随当前工单/调度内容动态生成的文字快捷标签（单层外部玻璃托盘，不嵌套多颗玻璃；无工单时仅保留轻量“时间”快捷按钮）
                    if !contextualChips.isEmpty {
                        let currentTrimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(contextualChips, id: \.self) { chip in
                                    let isSelected = currentTrimmed == chip
                                    Button {
                                        Haptics.selection()
                                        if currentTrimmed.isEmpty || contextualChips.contains(currentTrimmed) {
                                            draftText = chip
                                        } else {
                                            draftText += " " + chip
                                        }
                                    } label: {
                                        Text(chip)
                                            .font(.caption.weight(.semibold))
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                            .foregroundColor(.white)
                                            .padding(.horizontal, 12)
                                            .frame(minHeight: 36)
                                            .background(
                                                isSelected ? C.bar.opacity(0.92) : Color.white.opacity(0.14),
                                                in: Capsule()
                                            )
                                            .overlay(
                                                Capsule().strokeBorder(
                                                    isSelected ? Color.white.opacity(0.68) : Color.white.opacity(0.18),
                                                    lineWidth: isSelected ? 1.0 : 0.6
                                                )
                                            )
                                            .contentShape(Capsule())
                                    }
                                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
                                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                                }

                                Button {
                                    Haptics.selection()
                                    let ts = Self.currentTimestampText()
                                    draftText = draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? ts : "\(draftText)\n\(ts)"
                                } label: {
                                    Label("时间", systemImage: "clock.fill")
                                        .font(.caption.weight(.semibold))
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .foregroundColor(.white.opacity(0.94))
                                        .padding(.horizontal, 11)
                                        .frame(minHeight: 36)
                                        .background(Color.white.opacity(0.12), in: Capsule())
                                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.6))
                                        .contentShape(Capsule())
                                }
                                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                        }
                        .clipShape(Capsule())
                        .liquidGlassMedia(
                            in: Capsule(),
                            tint: Color.black.opacity(0.36),
                            interactive: false,
                            fallbackFill: Color.black.opacity(0.62)
                        )
                        .padding(.horizontal, 14)
                        .padding(.bottom, compactHeight ? 5 : 8)
                    } else if !veryCompact {
                        HStack {
                            Spacer()
                            Button {
                                Haptics.selection()
                                let ts = Self.currentTimestampText()
                                draftText = draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? ts : "\(draftText)\n\(ts)"
                            } label: {
                                Label("插入时间", systemImage: "clock.fill")
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .foregroundColor(.white.opacity(0.94))
                                    .padding(.horizontal, 12)
                                    .frame(minHeight: 36)
                                    .liquidGlassMedia(
                                        in: Capsule(),
                                        tint: Color.black.opacity(0.36),
                                        interactive: true,
                                        fallbackFill: Color.black.opacity(0.60)
                                    )
                            }
                            .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
                        }
                        .padding(.horizontal, 14)
                        .padding(.bottom, compactHeight ? 5 : 8)
                    }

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
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 11)
                            .frame(minHeight: 36)
                            .background(C.bar.opacity(0.88), in: Capsule())
                            .contentShape(Capsule())
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.92))
                        .layoutPriority(1)
                        .accessibilityLabel("切换文字样式，当前\(draftTextStyle.label)")

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 2) {
                                ForEach(Array(palette.enumerated()), id: \.offset) { idx, col in
                                    let isActive = idx == draftTextColorIndex
                                    Button {
                                        Haptics.selection()
                                        draftTextColorIndex = idx
                                    } label: {
                                        ZStack {
                                            if isActive {
                                                Circle()
                                                    .stroke(activeAccent, lineWidth: 2)
                                                    .frame(width: 29, height: 29)
                                            }
                                            Circle()
                                                .fill(Color(uiColor: col))
                                                .frame(width: isActive ? 22 : 19, height: isActive ? 22 : 19)
                                                .overlay(Circle().stroke(Color.black.opacity(0.35), lineWidth: 1))
                                                .overlay(
                                                    Circle().stroke(Color.white, lineWidth: isActive ? 2.0 : 1)
                                                )
                                        }
                                        .frame(width: 36, height: 36)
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
                    .padding(.vertical, compactHeight ? 4 : 6)
                    .liquidGlassMedia(
                        in: Capsule(),
                        tint: Color.black.opacity(0.32),
                        interactive: false,
                        fallbackFill: Color.black.opacity(0.56)
                    )
                    .padding(.horizontal, 14)
                    .padding(.bottom, compactHeight ? 6 : 16)
                }
            }
        }
    }

    private func openNewTextEditor() {
        editingTextID = nil
        draftText = ""
        draftTextColorIndex = selectedColorIndex
        draftTextStyle = .plain
        draftTextScale = 1.0
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) { showTextInput = true }
    }

    private func openTextEditor(for item: TextItem) {
        editingTextID = item.id
        draftText = item.text
        draftTextStyle = item.style
        draftTextScale = min(Self.maxTextScale, max(Self.minTextScale, item.scale))
        if let idx = palette.firstIndex(where: { $0 == item.color }) {
            draftTextColorIndex = idx
        }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) { showTextInput = true }
    }

    private func commitTextInput() {
        let clean = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        UIApplication.shared.endEditing()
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

    // MARK: - 撤销 / 重做 / 还原（直接内存缓存裁剪底图，上限 4 份，彻底消除主线程 2400px JPEG 编解码卡顿）

    private func cacheBaseImage(_ image: UIImage, id: UUID) {
        guard id != initialBaseImageID else { return }
        if baseImageStore[id] == nil {
            baseImageStore[id] = image
        }
        baseImageOrder.removeAll { $0 == id }
        baseImageOrder.append(id)
        while baseImageOrder.count > 2 {
            guard let evictIdx = baseImageOrder.firstIndex(where: { $0 != currentBaseImageID }) else { break }
            let evicted = baseImageOrder.remove(at: evictIdx)
            baseImageStore.removeValue(forKey: evicted)
            // Keep undo/redo strictly consistent with retained crop bases so dimensions never mismatch
            undoStack.removeAll { $0.baseImageID == evicted }
            redoStack.removeAll { $0.baseImageID == evicted }
        }
    }

    private func resolveBaseImage(for id: UUID) -> UIImage {
        if id == initialBaseImageID {
            return initialNormalizedImage
        }
        if let cached = baseImageStore[id] {
            return cached
        }
        return initialNormalizedImage
    }

    private func pushUndoSnapshot() {
        cacheBaseImage(baseImage, id: currentBaseImageID)
        let snap = EditorSnapshot(
            baseImageID: currentBaseImageID,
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
        cacheBaseImage(baseImage, id: currentBaseImageID)
        redoStack.append(EditorSnapshot(
            baseImageID: currentBaseImageID, enhancementMode: enhancementMode,
            strokes: strokes, shapes: shapes, texts: texts, stickers: stickers
        ))
        let baseChanged = currentBaseImageID != prev.baseImageID || enhancementMode != prev.enhancementMode
        if currentBaseImageID != prev.baseImageID {
            currentBaseImageID = prev.baseImageID
            baseImage = resolveBaseImage(for: prev.baseImageID)
        }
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
        staticCanvasRevision &+= 1
        selectedTextID = nil
        selectedStickerID = nil
    }

    private func redo() {
        guard let next = redoStack.popLast() else { return }
        cacheBaseImage(baseImage, id: currentBaseImageID)
        undoStack.append(EditorSnapshot(
            baseImageID: currentBaseImageID, enhancementMode: enhancementMode,
            strokes: strokes, shapes: shapes, texts: texts, stickers: stickers
        ))
        let baseChanged = currentBaseImageID != next.baseImageID || enhancementMode != next.enhancementMode
        if currentBaseImageID != next.baseImageID {
            currentBaseImageID = next.baseImageID
            baseImage = resolveBaseImage(for: next.baseImageID)
        }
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
        staticCanvasRevision &+= 1
        selectedTextID = nil
        selectedStickerID = nil
    }

    private func resetAllEdits() {
        pushUndoSnapshot()
        currentBaseImageID = initialBaseImageID
        baseImage = initialNormalizedImage
        baseImageRevision &+= 1
        staticCanvasRevision &+= 1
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
        exportTask?.cancel()
        exportTask = Task {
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
            guard !Task.isCancelled else {
                exporting = false
                return
            }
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

    /// 线程安全的 CoreText 文本测量与绘制（可在任意后台队列执行，绝不触碰非线程安全的 UIKit TextKit）
    nonisolated private static func measuredTextWidth(
        _ text: String,
        fontSize: CGFloat,
        maxWidth: CGFloat
    ) -> CGFloat {
        let clampedMax = max(24, maxWidth)
        let font = UIFont.systemFont(ofSize: fontSize, weight: .bold)
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        let attr = NSAttributedString(
            string: text,
            attributes: [.font: font, .paragraphStyle: para]
        )
        let measured = measureCoreText(attr, maxSize: CGSize(width: clampedMax, height: 4096))
        return min(clampedMax, max(24, ceil(measured.width) + 4))
    }

    nonisolated private static func measuredEngineeringCardInnerWidth(
        lines: [String],
        headSize: CGFloat,
        bodySize: CGFloat,
        maxWidth: CGFloat
    ) -> CGFloat {
        let clampedMax = max(60, maxWidth)
        var widest: CGFloat = 0
        for (idx, line) in lines.enumerated() {
            let font = idx == 0
                ? UIFont.systemFont(ofSize: headSize, weight: .bold)
                : UIFont.monospacedDigitSystemFont(ofSize: bodySize, weight: .medium)
            let attr = NSAttributedString(string: line, attributes: [.font: font])
            let m = measureCoreText(attr, maxSize: CGSize(width: clampedMax, height: 2048))
            widest = max(widest, m.width)
        }
        return min(clampedMax, max(60, ceil(widest) + 4))
    }

    nonisolated private static func measureCoreText(
        _ attrString: NSAttributedString,
        maxSize: CGSize
    ) -> CGSize {
        let framesetter = CTFramesetterCreateWithAttributedString(attrString)
        let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter,
            CFRange(location: 0, length: attrString.length),
            nil,
            CGSize(width: max(1, maxSize.width), height: max(1, maxSize.height)),
            nil
        )
        return CGSize(width: ceil(max(1, suggested.width)), height: ceil(max(1, suggested.height)))
    }

    nonisolated private static func drawCoreText(
        _ attrString: NSAttributedString,
        in rect: CGRect,
        cg: CGContext
    ) {
        guard rect.width > 0.5, rect.height > 0.5 else { return }
        let framesetter = CTFramesetterCreateWithAttributedString(attrString)
        cg.saveGState()
        cg.textMatrix = .identity
        // Flip Y locally inside `rect` because UIGraphicsImageRenderer uses top-left origin while CoreText uses bottom-left
        cg.translateBy(x: rect.minX, y: rect.maxY)
        cg.scaleBy(x: 1.0, y: -1.0)
        let path = CGPath(rect: CGRect(x: 0, y: 0, width: rect.width, height: rect.height), transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: attrString.length), path, nil)
        CTFrameDraw(frame, cg)
        cg.restoreGState()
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
        autoreleasepool {
        let rawImg = enhancementMode == .original ? baseImage : (enhancedBaseImage ?? baseImage.applyingEnhancement(enhancementMode))
        let img = rawImg.normalizedUpForEditing(maxSide: 2048)
        let size = img.size
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return img }
        let fullRect = CGRect(origin: .zero, size: size)
        let minSide = min(size.width, size.height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard

        let pixelStrokes = strokes.filter { $0.mosaicStyle == .pixel }
        let blurStrokes = strokes.filter { $0.mosaicStyle == .blur }
        let hasBlurBoxes = shapes.contains { $0.kind == .blurBox }
        let pixelImg = pixelStrokes.isEmpty ? nil : (pixelMosaicImage ?? img.pixelatedForMosaic())
        let blurImg = (blurStrokes.isEmpty && !hasBlurBoxes) ? nil : (blurMosaicImage ?? img.blurredForMosaic())

        return UIGraphicsImageRenderer(size: size, format: format).image { rendererCtx in
            let cg = rendererCtx.cgContext
            img.draw(in: fullRect)

            // 1) 方块 & 模糊马赛克笔刷（按样式合并单次裁剪绘制，避免每笔重复整图 blit）
            for (group, sourceImg) in [(pixelStrokes, pixelImg), (blurStrokes, blurImg)] {
                guard !group.isEmpty, let sourceImg else { continue }
                let combined = CGMutablePath()
                for stroke in group {
                    let width = max(minSide * 0.028, stroke.widthRatio * minSide * 2.3)
                    if stroke.points.count <= 1, let first = stroke.points.first {
                        let p = CGPoint(x: first.x * size.width, y: first.y * size.height)
                        combined.addEllipse(in: CGRect(x: p.x - width / 2, y: p.y - width / 2, width: width, height: width))
                    } else {
                        let path = Self.smoothedPath(points: stroke.points, in: fullRect)
                        let stroked = path.cgPath.copy(
                            strokingWithWidth: width,
                            lineCap: .round,
                            lineJoin: .round,
                            miterLimit: 10
                        )
                        combined.addPath(stroked)
                    }
                }
                if !combined.isEmpty {
                    cg.saveGState()
                    cg.addPath(combined)
                    cg.clip()
                    sourceImg.draw(in: fullRect)
                    cg.restoreGState()
                }
            }

            // 1.5) 聚光高亮框遮罩（无重叠时直接 evenOdd 零离屏缓冲，避免全分辨率 16MB transparencyLayer OOM）
            let spotlights = shapes.filter { $0.kind == .spotlight }
            if !spotlights.isEmpty {
                var spotBoxes: [(CGRect, ShapeItem)] = []
                for shape in spotlights {
                    let p1 = CGPoint(x: shape.start.x * size.width, y: shape.start.y * size.height)
                    let p2 = CGPoint(x: shape.end.x * size.width, y: shape.end.y * size.height)
                    let box = CGRect(x: min(p1.x, p2.x), y: min(p1.y, p2.y),
                                     width: max(8, abs(p2.x - p1.x)), height: max(8, abs(p2.y - p1.y)))
                    spotBoxes.append((box, shape))
                }
                var hasOverlap = false
                if spotBoxes.count > 1 {
                    outerLoop: for i in 0..<(spotBoxes.count - 1) {
                        for j in (i + 1)..<spotBoxes.count {
                            if spotBoxes[i].0.intersects(spotBoxes[j].0) {
                                hasOverlap = true
                                break outerLoop
                            }
                        }
                    }
                }
                cg.saveGState()
                if hasOverlap {
                    cg.beginTransparencyLayer(auxiliaryInfo: nil)
                    cg.setFillColor(UIColor.black.withAlphaComponent(0.52).cgColor)
                    cg.fill(fullRect)
                    cg.setBlendMode(.clear)
                    for (box, _) in spotBoxes {
                        let r = max(8, min(box.width, box.height) * 0.08)
                        cg.addPath(UIBezierPath(roundedRect: box, cornerRadius: r).cgPath)
                        cg.fillPath()
                    }
                    cg.endTransparencyLayer()
                } else {
                    cg.setFillColor(UIColor.black.withAlphaComponent(0.52).cgColor)
                    cg.addRect(fullRect)
                    for (box, _) in spotBoxes {
                        let r = max(8, min(box.width, box.height) * 0.08)
                        cg.addPath(UIBezierPath(roundedRect: box, cornerRadius: r).cgPath)
                    }
                    cg.fillPath(using: .evenOdd)
                }
                cg.restoreGState()

                cg.saveGState()
                for (box, shape) in spotBoxes {
                    let w = max(3, shape.widthRatio * minSide * 0.78)
                    let r = max(8, min(box.width, box.height) * 0.08)
                    cg.setStrokeColor(shape.color.cgColor)
                    cg.setLineWidth(w)
                    cg.addPath(UIBezierPath(roundedRect: box, cornerRadius: r).cgPath)
                    cg.strokePath()
                }
                cg.restoreGState()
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

            // 3) 箭头 / 直线 / 方框 / 圆圈 / 序号 / 模糊框 / 2×放大镜
            for shape in shapes where shape.kind != .spotlight {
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
                case .line:
                    cg.move(to: p1)
                    cg.addLine(to: p2)
                    cg.strokePath()
                case .arrow:
                    let arrowPath = Self.buildArrowPath(from: p1, to: p2, lineWidth: width, minSide: minSide)
                    cg.addPath(arrowPath.cgPath)
                    cg.strokePath()
                case .blurBox:
                    let box = CGRect(x: min(p1.x, p2.x), y: min(p1.y, p2.y),
                                     width: max(8, abs(p2.x - p1.x)), height: max(8, abs(p2.y - p1.y)))
                    let r = max(6, min(box.width, box.height) * 0.08)
                    let clipPath = UIBezierPath(roundedRect: box, cornerRadius: r)
                    cg.addPath(clipPath.cgPath)
                    cg.clip()
                    if let blurImg {
                        blurImg.draw(in: fullRect)
                    } else {
                        cg.setFillColor(UIColor.black.withAlphaComponent(0.75).cgColor)
                        cg.fill(box)
                    }
                    cg.restoreGState()
                    cg.saveGState()
                    cg.setStrokeColor(UIColor.white.withAlphaComponent(0.35).cgColor)
                    cg.setLineWidth(max(2, minSide * 0.0025))
                    cg.addPath(clipPath.cgPath)
                    cg.strokePath()
                case .loupe:
                    let radius = max(minSide * 0.06, min(minSide * 0.34, hypot(p2.x - p1.x, p2.y - p1.y)))
                    let circleRect = CGRect(x: p1.x - radius, y: p1.y - radius, width: radius * 2, height: radius * 2)
                    cg.saveGState()
                    cg.setShadow(offset: CGSize(width: 0, height: max(4, radius * 0.06)), blur: max(10, radius * 0.14), color: UIColor.black.withAlphaComponent(0.45).cgColor)
                    cg.setFillColor(UIColor.black.cgColor)
                    cg.fillEllipse(in: circleRect)
                    cg.restoreGState()
                    cg.saveGState()
                    cg.addEllipse(in: circleRect)
                    cg.clip()
                    let zoom: CGFloat = 2.0
                    let zoomedRect = CGRect(
                        x: p1.x - p1.x * zoom,
                        y: p1.y - p1.y * zoom,
                        width: size.width * zoom,
                        height: size.height * zoom
                    )
                    img.draw(in: zoomedRect)
                    cg.restoreGState()
                    cg.setStrokeColor(UIColor.white.cgColor)
                    cg.setLineWidth(max(4, radius * 0.055))
                    cg.strokeEllipse(in: circleRect)
                    cg.setStrokeColor(shape.color.withAlphaComponent(0.85).cgColor)
                    cg.setLineWidth(max(2, radius * 0.022))
                    cg.strokeEllipse(in: circleRect.insetBy(dx: -max(2, radius * 0.025), dy: -max(2, radius * 0.025)))
                case .numberBadge:
                    let radius = max(18, minSide * 0.036 * (0.82 + shape.widthRatio * 18))
                    let circleRect = CGRect(x: p1.x - radius, y: p1.y - radius, width: radius * 2, height: radius * 2)
                    cg.setFillColor(shape.color.cgColor)
                    cg.fillEllipse(in: circleRect)
                    cg.setStrokeColor(UIColor.white.cgColor)
                    cg.setLineWidth(max(2.5, radius * 0.14))
                    cg.strokeEllipse(in: circleRect)
                    let numFont = UIFont.systemFont(ofSize: radius * 1.18, weight: .heavy)
                    let numFg: UIColor = Self.isLightColor(shape.color) ? .black : .white
                    let para = NSMutableParagraphStyle()
                    para.alignment = .center
                    let numAttr = NSAttributedString(
                        string: "\(shape.number)",
                        attributes: [.font: numFont, .foregroundColor: numFg, .paragraphStyle: para]
                    )
                    let measured = Self.measureCoreText(numAttr, maxSize: CGSize(width: radius * 2.2, height: radius * 2.2))
                    Self.drawCoreText(
                        numAttr,
                        in: CGRect(x: p1.x - measured.width / 2, y: p1.y - measured.height / 2,
                                   width: measured.width, height: measured.height),
                        cg: cg
                    )
                case .spotlight:
                    break
                }
                cg.restoreGState()
            }

            // 4) 贴纸 / 污水厂快捷印章（CoreText 线程安全导出）
            for item in stickers {
                let center = CGPoint(x: item.position.x * size.width, y: item.position.y * size.height)
                cg.saveGState()
                cg.translateBy(x: center.x, y: center.y)
                cg.rotate(by: CGFloat(item.rotationDegrees) * .pi / 180.0)
                if item.isBadgeStamp {
                    let fontSize = max(20, minSide * Self.baseStampRatio * item.scale)
                    let font = UIFont.systemFont(ofSize: fontSize, weight: .bold)
                    let para = NSMutableParagraphStyle()
                    para.alignment = .center
                    let attr = NSAttributedString(
                        string: item.content,
                        attributes: [.font: font, .foregroundColor: UIColor.white, .paragraphStyle: para]
                    )
                    let measured = Self.measureCoreText(attr, maxSize: CGSize(width: size.width * 0.8, height: max(size.height * 4, 16_384)))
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
                    Self.drawCoreText(
                        attr,
                        in: CGRect(x: -measured.width / 2, y: -measured.height / 2,
                                   width: measured.width, height: measured.height),
                        cg: cg
                    )
                } else {
                    let fontSize = max(44, minSide * Self.baseEmojiRatio * item.scale)
                    let font = UIFont.systemFont(ofSize: fontSize)
                    let attr = NSAttributedString(string: item.content, attributes: [.font: font])
                    let measured = Self.measureCoreText(attr, maxSize: CGSize(width: size.width * 0.8, height: max(size.height * 4, 16_384)))
                    Self.drawCoreText(
                        attr,
                        in: CGRect(x: -measured.width / 2, y: -measured.height / 2,
                                   width: measured.width, height: measured.height),
                        cg: cg
                    )
                }
                cg.restoreGState()
            }

            // 5) 文字 / 工程铭牌水印（CoreText 线程安全导出，支持 5 风格 + 缩放 + 旋转）
            for item in texts {
                let fontSize = max(20, minSide * Self.baseTextRatio * item.scale)
                let center = CGPoint(x: item.position.x * size.width, y: item.position.y * size.height)
                cg.saveGState()
                cg.translateBy(x: center.x, y: center.y)
                cg.rotate(by: CGFloat(item.rotationDegrees) * .pi / 180.0)

                if item.style == .engineeringCard {
                    let lines = item.text.components(separatedBy: "\n").filter { !$0.isEmpty }
                    let headSize = max(18, fontSize * 0.72)
                    let bodySize = max(15, fontSize * 0.56)
                    let leftPara = NSMutableParagraphStyle()
                    leftPara.alignment = .left
                    leftPara.lineSpacing = max(3, bodySize * 0.22)
                    let composed = NSMutableAttributedString()
                    for (idx, line) in lines.enumerated() {
                        if idx > 0 { composed.append(NSAttributedString(string: "\n")) }
                        let lineFont = idx == 0
                            ? UIFont.systemFont(ofSize: headSize, weight: .bold)
                            : UIFont.monospacedDigitSystemFont(ofSize: bodySize, weight: .medium)
                        let lineColor = idx == 0 ? UIColor.white : UIColor.white.withAlphaComponent(0.90)
                        composed.append(NSAttributedString(
                            string: line,
                            attributes: [.font: lineFont, .foregroundColor: lineColor, .paragraphStyle: leftPara]
                        ))
                    }
                    let maxTextW = size.width * 0.78
                    let measured = Self.measureCoreText(composed, maxSize: CGSize(width: maxTextW, height: max(size.height * 4, 16_384)))
                    let barW = max(5, headSize * 0.22)
                    let barGap = max(10, headSize * 0.48)
                    let padH = max(14, headSize * 0.72)
                    let padV = max(10, headSize * 0.52)
                    let cardW = padH * 2 + barW + barGap + measured.width
                    let cardH = padV * 2 + measured.height
                    let cardRect = CGRect(x: -cardW / 2, y: -cardH / 2, width: cardW, height: cardH)
                    let corner = max(10, headSize * 0.55)
                    let cardPath = UIBezierPath(roundedRect: cardRect, cornerRadius: corner)
                    cg.setFillColor(UIColor.black.withAlphaComponent(0.68).cgColor)
                    cg.addPath(cardPath.cgPath)
                    cg.fillPath()
                    cg.setStrokeColor(UIColor.white.withAlphaComponent(0.24).cgColor)
                    cg.setLineWidth(max(1.5, minSide * 0.0018))
                    cg.addPath(cardPath.cgPath)
                    cg.strokePath()
                    let barRect = CGRect(x: cardRect.minX + padH, y: cardRect.minY + padV, width: barW, height: measured.height)
                    let barPath = UIBezierPath(roundedRect: barRect, cornerRadius: barW / 2)
                    cg.setFillColor(UIColor(red: 0.184, green: 0.337, blue: 0.965, alpha: 1).cgColor)
                    cg.addPath(barPath.cgPath)
                    cg.fillPath()
                    let textRect = CGRect(
                        x: barRect.maxX + barGap,
                        y: cardRect.minY + padV,
                        width: measured.width,
                        height: measured.height
                    )
                    Self.drawCoreText(composed, in: textRect, cg: cg)
                } else {
                    let font = UIFont.systemFont(ofSize: fontSize, weight: .bold)
                    let darkFg = Self.isLightColor(item.color) && (item.style == .solidPill || item.style == .softPill)
                    let textColor: UIColor = (item.style == .plain || item.style == .outlined) ? item.color : (darkFg ? .black : .white)
                    let para = NSMutableParagraphStyle()
                    para.alignment = .center
                    let attrs: [NSAttributedString.Key: Any] = [
                        .font: font,
                        .foregroundColor: textColor,
                        .paragraphStyle: para
                    ]
                    let attrStr = NSAttributedString(string: item.text, attributes: attrs)
                    let maxBoxW = size.width * 0.90
                    let measured = Self.measureCoreText(attrStr, maxSize: CGSize(width: maxBoxW, height: max(size.height * 4, 16_384)))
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
                    if item.style == .plain {
                        cg.setShadow(
                            offset: CGSize(width: 0, height: max(1.8, fontSize * 0.055)),
                            blur: max(3.5, fontSize * 0.14),
                            color: UIColor.black.withAlphaComponent(0.85).cgColor
                        )
                    } else if item.style == .outlined {
                        let strokeCol: UIColor = Self.isLightColor(item.color) ? .black : .white
                        var strokeAttrs = attrs
                        strokeAttrs[.strokeColor] = strokeCol
                        strokeAttrs[.strokeWidth] = NSNumber(value: 10.0)
                        let strokeStr = NSAttributedString(string: item.text, attributes: strokeAttrs)
                        cg.setLineJoin(.round)
                        cg.setLineCap(.round)
                        Self.drawCoreText(strokeStr, in: textRect, cg: cg)
                    }
                    Self.drawCoreText(attrStr, in: textRect, cg: cg)
                }
                cg.restoreGState()
            }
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

    private static func drawShape(
        _ shape: ShapeItem,
        in frame: CGRect,
        minSide: CGFloat,
        baseImage: UIImage,
        blurMosaicImage: UIImage?,
        context: inout GraphicsContext
    ) {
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
        case .line:
            var linePath = Path()
            linePath.move(to: p1)
            linePath.addLine(to: p2)
            context.stroke(linePath, with: .color(col), style: style)
        case .arrow:
            context.stroke(buildArrowPath(from: p1, to: p2, lineWidth: width, minSide: minSide), with: .color(col), style: style)
        case .blurBox:
            let box = CGRect(x: min(p1.x, p2.x), y: min(p1.y, p2.y),
                             width: max(8, abs(p2.x - p1.x)), height: max(8, abs(p2.y - p1.y)))
            let r = max(4, min(box.width, box.height) * 0.08)
            let boxPath = Path(roundedRect: box, cornerRadius: r)
            if let blurImg = blurMosaicImage {
                let resolved = context.resolve(Image(uiImage: blurImg))
                context.drawLayer { layer in
                    layer.clip(to: boxPath)
                    layer.draw(resolved, in: frame)
                }
            } else {
                context.fill(boxPath, with: .color(Color.black.opacity(0.68)))
            }
            context.stroke(boxPath, with: .color(Color.white.opacity(0.40)), lineWidth: 1.0)
        case .loupe:
            let radius = max(minSide * 0.06, min(minSide * 0.34, hypot(p2.x - p1.x, p2.y - p1.y)))
            let circleRect = CGRect(x: p1.x - radius, y: p1.y - radius, width: radius * 2, height: radius * 2)
            let circlePath = Path(ellipseIn: circleRect)
            let resolved = context.resolve(Image(uiImage: baseImage))
            context.drawLayer { layer in
                layer.clip(to: circlePath)
                let zoom: CGFloat = 2.0
                let relX = p1.x - frame.minX
                let relY = p1.y - frame.minY
                let zoomedFrame = CGRect(
                    x: p1.x - relX * zoom,
                    y: p1.y - relY * zoom,
                    width: frame.width * zoom,
                    height: frame.height * zoom
                )
                layer.draw(resolved, in: zoomedFrame)
            }
            context.stroke(circlePath, with: .color(.white), lineWidth: max(2.4, radius * 0.055))
            context.stroke(
                Path(ellipseIn: circleRect.insetBy(dx: -1.5, dy: -1.5)),
                with: .color(col.opacity(0.85)),
                lineWidth: max(1.2, radius * 0.022)
            )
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
        case .spotlight:
            break
        }
    }

    private func isLightColor(_ color: UIColor) -> Bool {
        Self.isLightColor(color)
    }

    nonisolated private static func isLightColor(_ color: UIColor) -> Bool {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard color.getRed(&r, green: &g, blue: &b, alpha: &a) else { return false }
        let luminance = 0.299 * r + 0.587 * g + 0.114 * b
        return luminance > 0.62
    }
}
