import AVFoundation
import AVKit
import AudioToolbox
import CoreGraphics
import CoreVideo
import Foundation
import Photos
import SwiftUI
import UIKit

// MARK: - 1. 本地零误报分块帧差动检引擎（自动屏蔽海康时间水印与全局曝光闪烁）

enum MotionSensitivity: String, CaseIterable, Identifiable, Codable {
    case low
    case medium
    case high

    var id: String { rawValue }

    var title: String {
        switch self {
        case .low: return "低"
        case .medium: return "中"
        case .high: return "高"
        }
    }

    var pixelDeltaThreshold: Int {
        switch self {
        case .low: return 34
        case .medium: return 24
        case .high: return 17
        }
    }

    var blockRatioThreshold: Double {
        switch self {
        case .low: return 0.14
        case .medium: return 0.085
        case .high: return 0.055
        }
    }

    var requiredActiveBlocks: Int {
        switch self {
        case .low: return 3
        case .medium: return 2
        case .high: return 2
        }
    }

    var scoreTriggerThreshold: Double {
        switch self {
        case .low: return 0.09
        case .medium: return 0.05
        case .high: return 0.028
        }
    }
}

struct MotionAnalysisResult: Equatable, Sendable {
    /// 0.0 ~ 1.0 normalized activity score (for live activity bar)
    let score: Double
    /// Number of 8x5 spatial grid blocks with significant localized motion
    let activeBlocks: Int
    /// Whether this frame crossed the configured alarm threshold
    let triggered: Bool
}

/// Pure, allocation-light grayscale block-grid frame differencing detector.
/// - Masks out top 15% (Hikvision ticking timestamp OSD) and bottom 10% (camera name OSD).
/// - Subtracts global luminance shift so auto-exposure / IR night-vision flicker does NOT false-alarm.
final class CameraMotionDetector: @unchecked Sendable {
    static let sampleWidth = 160
    static let sampleHeight = 90
    private static let gridCols = 8
    private static let gridRows = 5

    private var previousLuma: [UInt8]?

    func reset() {
        previousLuma = nil
    }

    func analyze(image: UIImage, sensitivity: MotionSensitivity) -> MotionAnalysisResult {
        guard let current = Self.extractLuma(from: image) else {
            return MotionAnalysisResult(score: 0, activeBlocks: 0, triggered: false)
        }
        defer { previousLuma = current }
        guard let prev = previousLuma, prev.count == current.count else {
            return MotionAnalysisResult(score: 0, activeBlocks: 0, triggered: false)
        }
        return Self.compareLuma(previous: prev, current: current, sensitivity: sensitivity)
    }

    /// Exposed as pure function for deterministic unit testing.
    static func extractLuma(from image: UIImage) -> [UInt8]? {
        guard let cgImage = image.cgImage else { return nil }
        let w = sampleWidth
        let h = sampleHeight
        var buffer = [UInt8](repeating: 0, count: w * h)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        let ok = buffer.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: w,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? buffer : nil
    }

    static func compareLuma(previous: [UInt8], current: [UInt8], sensitivity: MotionSensitivity) -> MotionAnalysisResult {
        let w = sampleWidth
        let h = sampleHeight
        guard previous.count == w * h, current.count == w * h else {
            return MotionAnalysisResult(score: 0, activeBlocks: 0, triggered: false)
        }

        // Ignore top 15% (OSD ticking clock) and bottom 10% (camera label watermark)
        let yStart = Int(Double(h) * 0.15)
        let yEnd = Int(Double(h) * 0.90)
        let activeHeight = max(1, yEnd - yStart)

        // Compute global luminance shift across active region to cancel IR / auto-exposure jumps
        var sumDiff = 0
        var totalSamples = 0
        for y in yStart..<yEnd {
            let row = y * w
            for x in 0..<w {
                sumDiff += Int(current[row + x]) - Int(previous[row + x])
                totalSamples += 1
            }
        }
        let globalShift = totalSamples > 0 ? (sumDiff / totalSamples) : 0

        // Reject massive uniform full-screen IR switch/blackout frames (>48 luma uniform jump)
        if abs(globalShift) > 48 {
            return MotionAnalysisResult(score: 0, activeBlocks: 0, triggered: false)
        }

        let blockW = max(1, w / gridCols)
        let blockH = max(1, activeHeight / gridRows)
        let pixelThresh = sensitivity.pixelDeltaThreshold
        let blockRatioThresh = sensitivity.blockRatioThreshold

        var activeBlocks = 0
        var totalChangedPixels = 0

        for br in 0..<gridRows {
            let by0 = yStart + br * blockH
            let by1 = (br == gridRows - 1) ? yEnd : min(yEnd, by0 + blockH)
            for bc in 0..<gridCols {
                let bx0 = bc * blockW
                let bx1 = (bc == gridCols - 1) ? w : min(w, bx0 + blockW)
                var changed = 0
                var count = 0
                for y in by0..<by1 {
                    let row = y * w
                    for x in bx0..<bx1 {
                        let delta = abs((Int(current[row + x]) - Int(previous[row + x])) - globalShift)
                        if delta >= pixelThresh {
                            changed += 1
                        }
                        count += 1
                    }
                }
                totalChangedPixels += changed
                if count > 0, Double(changed) / Double(count) >= blockRatioThresh {
                    activeBlocks += 1
                }
            }
        }

        // Reject >88% screen explosion (stream corruption / codec reset / IR cut transition)
        let overallRatio = totalSamples > 0 ? (Double(totalChangedPixels) / Double(totalSamples)) : 0
        if overallRatio > 0.88 {
            return MotionAnalysisResult(score: 0, activeBlocks: 0, triggered: false)
        }

        let normalizedScore = min(1.0, overallRatio * 4.2)
        let triggered = activeBlocks >= sensitivity.requiredActiveBlocks
            && overallRatio >= sensitivity.scoreTriggerThreshold
        return MotionAnalysisResult(score: normalizedScore, activeBlocks: activeBlocks, triggered: triggered)
    }
}

// MARK: - 2. 动检报警持久化事件轴存储（支持缩略图 + 自动录制的 MP4 片段）

struct CameraMotionEvent: Identifiable, Codable, Equatable {
    let id: String
    let cameraKey: String
    let cameraTitle: String
    let timestamp: Date
    let intensityPercent: Int
    let imageFileName: String
    var clipFileName: String?
    var clipDurationSeconds: Int?
    var unread: Bool
}

@MainActor
final class CameraMotionEventStore: ObservableObject {
    static let shared = CameraMotionEventStore()

    @Published private(set) var events: [CameraMotionEvent] = []

    private let baseDir: URL?
    private let indexURL: URL?
    private let maxEvents = 120
    private let thumbCache = NSCache<NSString, UIImage>()

    private init() {
        thumbCache.countLimit = 80
        if let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let dir = caches.appendingPathComponent("PatrolMotionEvents", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            baseDir = dir
            indexURL = dir.appendingPathComponent("events.json")
        } else {
            baseDir = nil
            indexURL = nil
        }
        loadIndex()
    }

    func events(for cameraKey: String) -> [CameraMotionEvent] {
        events.filter { $0.cameraKey == cameraKey }
    }

    func unreadCount(for cameraKey: String) -> Int {
        events.reduce(0) { $0 + ($1.cameraKey == cameraKey && $1.unread ? 1 : 0) }
    }

    func markAllRead(for cameraKey: String) {
        var changed = false
        for i in events.indices where events[i].cameraKey == cameraKey && events[i].unread {
            events[i].unread = false
            changed = true
        }
        if changed { saveIndex() }
    }

    @discardableResult
    func recordEvent(cameraKey: String, cameraTitle: String, image: UIImage, score: Double) -> CameraMotionEvent {
        let id = UUID().uuidString
        let fileName = "evt_\(id).jpg"
        if let dir = baseDir, let jpeg = image.jpegData(compressionQuality: 0.80) {
            let target = dir.appendingPathComponent(fileName)
            try? jpeg.write(to: target, options: .atomic)
            thumbCache.setObject(image, forKey: fileName as NSString)
        }
        let intensity = min(99, max(8, Int(round(score * 100))))
        let event = CameraMotionEvent(
            id: id,
            cameraKey: cameraKey,
            cameraTitle: cameraTitle,
            timestamp: Date(),
            intensityPercent: intensity,
            imageFileName: fileName,
            clipFileName: nil,
            clipDurationSeconds: nil,
            unread: true
        )
        events.insert(event, at: 0)
        pruneIfNeeded()
        saveIndex()
        return event
    }

    func attachClip(eventID: String, sourceURL: URL, durationSeconds: Int) {
        guard let idx = events.firstIndex(where: { $0.id == eventID }), let dir = baseDir else { return }
        let clipName = "clip_\(eventID).mp4"
        let dest = dir.appendingPathComponent(clipName)
        do {
            if FileManager.default.fileExists(atPath: dest.path) {
                try? FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.copyItem(at: sourceURL, to: dest)
            events[idx].clipFileName = clipName
            events[idx].clipDurationSeconds = max(1, durationSeconds)
            saveIndex()
        } catch {
            // Keep event snapshot intact even if local clip copy failed
        }
    }

    func image(for event: CameraMotionEvent) -> UIImage? {
        if let hit = thumbCache.object(forKey: event.imageFileName as NSString) {
            return hit
        }
        guard let dir = baseDir else { return nil }
        let url = dir.appendingPathComponent(event.imageFileName)
        if let data = try? Data(contentsOf: url), let img = UIImage(data: data) {
            thumbCache.setObject(img, forKey: event.imageFileName as NSString)
            return img
        }
        return nil
    }

    func clipURL(for event: CameraMotionEvent) -> URL? {
        guard let name = event.clipFileName, let dir = baseDir else { return nil }
        let url = dir.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func deleteEvent(_ event: CameraMotionEvent) {
        events.removeAll { $0.id == event.id }
        removeFiles(for: event)
        saveIndex()
    }

    func clearEvents(for cameraKey: String) {
        let doomed = events.filter { $0.cameraKey == cameraKey }
        events.removeAll { $0.cameraKey == cameraKey }
        for e in doomed { removeFiles(for: e) }
        saveIndex()
    }

    private func removeFiles(for event: CameraMotionEvent) {
        guard let dir = baseDir else { return }
        thumbCache.removeObject(forKey: event.imageFileName as NSString)
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(event.imageFileName))
        if let clip = event.clipFileName {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(clip))
        }
    }

    private func pruneIfNeeded() {
        guard events.count > maxEvents else { return }
        let overflow = events.suffix(from: maxEvents)
        for old in overflow { removeFiles(for: old) }
        events = Array(events.prefix(maxEvents))
    }

    private func loadIndex() {
        guard let url = indexURL,
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([CameraMotionEvent].self, from: data) else { return }
        events = decoded.sorted { $0.timestamp > $1.timestamp }
    }

    private func saveIndex() {
        guard let url = indexURL,
              let encoded = try? JSONEncoder().encode(events) else { return }
        try? encoded.write(to: url, options: .atomic)
    }
}

// MARK: - 3. 纯净无水印监控视频 MP4 录制引擎（实时 + 回放 + 动检自动录均复用）

struct RecordedCameraClip: Identifiable {
    let id = UUID()
    let fileURL: URL
    let thumbnail: UIImage?
    let durationSeconds: Int
    let cameraTitle: String
    let savedToPhotos: Bool
}

/// Captures pure decoded CCTV frames directly off VLC's vout buffer into a standard H.264 `.mp4`
/// using `AVAssetWriter` on a background queue:
/// - 0% HUD buttons / status bar / notifications in the recorded video
/// - 0% black frames (validates complete PNG IEND chunk before encoding)
/// - 0% main-thread stutter (100% offloaded to background serial queue)
final class CameraMP4Recorder {
    private let writerQueue = DispatchQueue(label: "com.patrol.checkin.mp4-recorder", qos: .userInitiated)
    private let lock = NSLock()

    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var outputURL: URL?
    private var outputSize: CGSize = CGSize(width: 960, height: 540)
    private var startHostTime: CFTimeInterval = 0
    private var lastPTS: CMTime = .invalid
    private var frameCount = 0
    private var firstThumbnail: UIImage?
    private var isStopping = false
    private var active = false

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return active && !isStopping
    }

    var targetSize: CGSize {
        lock.lock()
        defer { lock.unlock() }
        return outputSize
    }

    /// Starts a new H.264 MP4 recording session with even dimensions preserving camera aspect ratio.
    func start(videoSize: CGSize) throws -> URL {
        lock.lock()
        defer { lock.unlock() }
        let vw = videoSize.width > 64 ? videoSize.width : 1280
        let vh = videoSize.height > 64 ? videoSize.height : 720
        let maxW: CGFloat = 960
        let scale = vw > maxW ? (maxW / vw) : 1.0
        let evenW = max(320, Int((vw * scale) / 2.0) * 2)
        let evenH = max(180, Int((vh * scale) / 2.0) * 2)
        let size = CGSize(width: evenW, height: evenH)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("patrol_rec_\(UUID().uuidString).mp4")
        try? FileManager.default.removeItem(at: url)

        let assetWriter = try AVAssetWriter(outputURL: url, fileType: .mp4)
        assetWriter.shouldOptimizeForNetworkUse = true

        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: evenW,
            AVVideoHeightKey: evenH,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 2_200_000,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoMaxKeyFrameIntervalKey: 30
            ]
        ]
        let writerInput = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        writerInput.expectsMediaDataInRealTime = true

        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: evenW,
            kCVPixelBufferHeightKey as String: evenH,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ]
        let pbAdaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: writerInput,
            sourcePixelBufferAttributes: attrs
        )

        guard assetWriter.canAdd(writerInput) else {
            throw APIError.message("无法初始化视频录制器")
        }
        assetWriter.add(writerInput)
        guard assetWriter.startWriting() else {
            throw assetWriter.error ?? APIError.message("视频录制启动失败")
        }
        assetWriter.startSession(atSourceTime: .zero)

        self.writer = assetWriter
        self.input = writerInput
        self.adaptor = pbAdaptor
        self.outputURL = url
        self.outputSize = size
        self.startHostTime = CACurrentMediaTime()
        self.lastPTS = .invalid
        self.frameCount = 0
        self.firstThumbnail = nil
        self.isStopping = false
        self.active = true
        return url
    }

    /// Appends a captured video frame asynchronously on the encoder queue.
    func append(image: UIImage, capturedAt: CFTimeInterval = CACurrentMediaTime()) {
        guard isActive else { return }
        writerQueue.async { [weak self] in
            guard let self else { return }
            self.encodeFrame(image: image, capturedAt: capturedAt)
        }
    }

    private func encodeFrame(image: UIImage, capturedAt: CFTimeInterval) {
        lock.lock()
        guard active, !isStopping,
              let writer, writer.status == .writing,
              let input, let adaptor else {
            lock.unlock()
            return
        }
        let size = outputSize
        let startT = startHostTime
        let prevPTS = lastPTS
        let captureThumb = (firstThumbnail == nil)
        lock.unlock()

        guard input.isReadyForMoreMediaData, let cgImage = image.cgImage else { return }
        let elapsed = max(0, capturedAt - startT)
        var pts = CMTime(seconds: elapsed, preferredTimescale: 600)
        if prevPTS.isValid && pts <= prevPTS {
            pts = CMTimeAdd(prevPTS, CMTime(value: 10, timescale: 600))
        }

        autoreleasepool {
            guard let pool = adaptor.pixelBufferPool else { return }
            var pixelBufferOut: CVPixelBuffer?
            let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBufferOut)
            guard status == kCVReturnSuccess, let pb = pixelBufferOut else { return }

            CVPixelBufferLockBaseAddress(pb, [])
            defer { CVPixelBufferUnlockBaseAddress(pb, []) }

            guard let base = CVPixelBufferGetBaseAddress(pb) else { return }
            let width = Int(size.width)
            let height = Int(size.height)
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            guard let ctx = CGContext(
                data: base,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else { return }

            ctx.setFillColor(UIColor.black.cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.interpolationQuality = .medium
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

            if adaptor.append(pb, withPresentationTime: pts) {
                lock.lock()
                lastPTS = pts
                frameCount += 1
                if captureThumb { firstThumbnail = image }
                lock.unlock()
            }
        }
    }

    /// Finalizes the MP4 file cleanly and invokes completion on the main thread.
    func finish(completion: @escaping @MainActor (Result<(url: URL, duration: Int, thumbnail: UIImage?), Error>) -> Void) {
        lock.lock()
        guard active, !isStopping else {
            lock.unlock()
            Task { @MainActor in completion(.failure(APIError.message("当前未在录制"))) }
            return
        }
        isStopping = true
        lock.unlock()

        writerQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let writer = self.writer
            let input = self.input
            let url = self.outputURL
            let frames = self.frameCount
            let thumb = self.firstThumbnail
            let elapsed = max(1, Int(round(CACurrentMediaTime() - self.startHostTime)))
            self.writer = nil
            self.input = nil
            self.adaptor = nil
            self.outputURL = nil
            self.active = false
            self.isStopping = false
            self.lock.unlock()

            guard let writer, let input, let url else {
                Task { @MainActor in completion(.failure(APIError.message("录制器未就绪"))) }
                return
            }
            guard writer.status == .writing, frames >= 2 else {
                let err = writer.error ?? APIError.message(frames < 2 ? "录制时间过短，未采集到足够画面" : "视频写入异常，请检查存储空间")
                if writer.status == .writing { writer.cancelWriting() }
                try? FileManager.default.removeItem(at: url)
                Task { @MainActor in completion(.failure(err)) }
                return
            }

            input.markAsFinished()
            writer.finishWriting {
                if writer.status == .completed {
                    Task { @MainActor in
                        completion(.success((url: url, duration: elapsed, thumbnail: thumb)))
                    }
                } else {
                    let err = writer.error ?? APIError.message("导出视频失败")
                    try? FileManager.default.removeItem(at: url)
                    Task { @MainActor in completion(.failure(err)) }
                }
            }
        }
    }

    /// Checks whether a VLC snapshot PNG file has finished flushing its IEND trailer.
    static func isCompletePNG(_ data: Data) -> Bool {
        guard data.count > 24 else { return false }
        let suffix = data.suffix(12)
        // Standard PNG IEND chunk: length(0) + "IEND" + CRC(AE 42 60 82)
        let iend: [UInt8] = [0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82]
        return suffix.elementsEqual(iend)
    }

    static func saveMP4ToPhotoLibrary(_ fileURL: URL, completion: @escaping @MainActor (Bool) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                Task { @MainActor in completion(false) }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fileURL)
            }) { success, _ in
                Task { @MainActor in completion(success) }
            }
        }
    }

    static func formatDuration(_ seconds: Int) -> String {
        let s = max(0, seconds)
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}

// MARK: - 4. 系统原生视频播放器弹窗 & MP4 分享弹窗

struct CameraClipPlayerSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = AVPlayerViewController()
        let player = AVPlayer(url: url)
        vc.player = player
        vc.showsPlaybackControls = true
        player.play()
        return vc
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {}

    static func dismantleUIViewController(_ uiViewController: AVPlayerViewController, coordinator: ()) {
        uiViewController.player?.pause()
        uiViewController.player = nil
    }
}

struct CameraFileShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let popover = controller.popoverPresentationController {
            popover.permittedArrowDirections = []
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// MARK: - 5. 萤石云同款「动检报警事件时间轴」+ 事件详情弹窗

struct CameraMotionEventsPanel: View {
    let cameraKey: String
    let cameraTitle: String
    let isLivePlaying: Bool
    @Binding var guardEnabled: Bool
    @Binding var sensitivity: MotionSensitivity
    @Binding var alertSoundEnabled: Bool
    @Binding var autoRecordClip: Bool
    let liveMotionScore: Double
    let onToggleGuard: (Bool) -> Void
    let onJumpReplay: (Date) -> Void
    let onReportEvent: (UIImage, Date) -> Void

    @ObservedObject private var store = CameraMotionEventStore.shared
    @State private var dayFilter: DayFilter = .today
    @State private var selectedEvent: CameraMotionEvent? = nil
    @State private var confirmClear = false

    private static var motionSymbol: String {
        if #available(iOS 17.0, *) { return "figure.walk.motion" }
        return "figure.walk"
    }

    private enum DayFilter: String, CaseIterable, Identifiable {
        case today = "今日"
        case yesterday = "昨日"
        case all = "全部"
        var id: Self { self }
    }

    private static let hourFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = DateRangeBar.zone
        f.dateFormat = "HH:00"
        return f
    }()

    private static let dayHourFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.timeZone = DateRangeBar.zone
        f.dateFormat = "M月d日 HH:00"
        return f
    }()

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = DateRangeBar.zone
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private var cameraEvents: [CameraMotionEvent] {
        let all = store.events(for: cameraKey)
        let cal = DateRangeBar.calendar
        switch dayFilter {
        case .today:
            return all.filter { cal.isDateInToday($0.timestamp) }
        case .yesterday:
            return all.filter { cal.isDateInYesterday($0.timestamp) }
        case .all:
            return all
        }
    }

    private var groupedByHour: [(header: String, items: [CameraMotionEvent])] {
        var order: [String] = []
        var map: [String: [CameraMotionEvent]] = [:]
        let fmt = (dayFilter == .all) ? Self.dayHourFormatter : Self.hourFormatter
        for evt in cameraEvents {
            let key = fmt.string(from: evt.timestamp)
            if map[key] == nil { order.append(key) }
            map[key, default: []].append(evt)
        }
        return order.map { (header: $0, items: map[$0] ?? []) }
    }

    var body: some View {
        VStack(spacing: 12) {
            guardConfigCard

            // Day filter & clear bar
            HStack(spacing: 8) {
                ForEach(DayFilter.allCases) { f in
                    let active = dayFilter == f
                    Button {
                        Haptics.selection()
                        dayFilter = f
                    } label: {
                        Text(f.rawValue)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(active ? .white : C.text)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(active ? C.bar : C.surface, in: Capsule())
                            .overlay(
                                Capsule().strokeBorder(active ? Color.clear : C.cardHairline, lineWidth: 0.7)
                            )
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                if !store.events(for: cameraKey).isEmpty {
                    Button {
                        Haptics.selection()
                        confirmClear = true
                    } label: {
                        Label("清空", systemImage: "trash")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(C.sub)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.plain)
                }
            }

            if groupedByHour.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: guardEnabled ? "checkmark.shield.fill" : Self.motionSymbol)
                        .font(.system(size: 32))
                        .foregroundStyle(guardEnabled ? C.okGreen : C.sub.opacity(0.65))
                    Text(guardEnabled ? "哨兵动检正在值守中…" : "暂无动检报警记录")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(C.text)
                    Text(guardEnabled
                         ? "画面一旦检测到人/车闯入或剧烈异动，将自动鸣警抓拍并生成事件轴"
                         : "打开上方「哨兵动检」开关即可实时监测本路画面，有人闯入自动报警、抓拍并录下回放")
                        .font(.caption)
                        .foregroundStyle(C.sub)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 30)
                .elevatedCard(cornerRadius: 14, shadowRadius: 4)
            } else {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(groupedByHour, id: \.header) { group in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(group.header)
                                .font(.caption.weight(.bold).monospacedDigit())
                                .foregroundStyle(C.sub)
                                .padding(.leading, 4)

                            LazyVStack(spacing: 0) {
                                ForEach(Array(group.items.enumerated()), id: \.element.id) { idx, event in
                                    eventTimelineRow(event, isLast: idx == group.items.count - 1)
                                }
                            }
                            .elevatedCard(cornerRadius: 14, shadowRadius: 4)
                        }
                    }
                }
            }
        }
        .onAppear {
            store.markAllRead(for: cameraKey)
        }
        .onChange(of: cameraKey) { nextKey in
            store.markAllRead(for: nextKey)
        }
        .alert("清空本路动检记录？", isPresented: $confirmClear) {
            Button("取消", role: .cancel) {}
            Button("全部清空", role: .destructive) {
                store.clearEvents(for: cameraKey)
            }
        } message: {
            Text("将删除「\(cameraTitle)」本机保存的动检抓拍图片与自动录像片段。")
        }
        .sheet(item: $selectedEvent) { evt in
            CameraMotionEventDetailSheet(
                event: evt,
                onJumpReplay: { date in
                    selectedEvent = nil
                    onJumpReplay(date)
                },
                onReportEvent: { img, date in
                    selectedEvent = nil
                    onReportEvent(img, date)
                },
                onDelete: {
                    selectedEvent = nil
                    store.deleteEvent(evt)
                }
            )
        }
    }

    private var guardConfigCard: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill((guardEnabled ? C.warnOrange : C.bar).opacity(0.14))
                        .frame(width: 36, height: 36)
                    Image(systemName: guardEnabled ? "bell.badge.fill" : Self.motionSymbol)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(guardEnabled ? C.warnOrange : C.bar)
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("本机哨兵动检报警")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(C.text)
                        if guardEnabled {
                            Text("值守中")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(C.okGreen, in: Capsule())
                        }
                    }
                    Text(guardEnabled
                         ? "自动忽略时钟跳动与光线闪烁，有人/异动立刻抓拍报警"
                         : (isLivePlaying ? "开启后实时监测画面变动，自动留存证据" : "开启后自动开始监测实时画面"))
                        .font(.caption)
                        .foregroundStyle(C.sub)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Toggle("", isOn: Binding(
                    get: { guardEnabled },
                    set: { next in
                        Haptics.selection()
                        onToggleGuard(next)
                    }
                ))
                .labelsHidden()
                .tint(C.warnOrange)
            }

            if guardEnabled {
                Divider()
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        Text("实时变动")
                            .font(.caption)
                            .foregroundStyle(C.sub)
                        GeometryReader { g in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.primary.opacity(0.08))
                                Capsule()
                                    .fill(liveMotionScore > 0.35 ? C.dangerRed : (liveMotionScore > 0.16 ? C.warnOrange : C.okGreen))
                                    .frame(width: max(4, g.size.width * min(1, max(0, liveMotionScore))))
                                    .animation(.easeOut(duration: 0.2), value: liveMotionScore)
                            }
                        }
                        .frame(height: 6)
                        Text("\(Int(round(liveMotionScore * 100)))%")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(C.sub)
                            .frame(width: 30, alignment: .trailing)
                    }

                    HStack(spacing: 6) {
                        Text("灵敏度")
                            .font(.caption)
                            .foregroundStyle(C.sub)
                            .fixedSize(horizontal: true, vertical: false)
                        Picker("灵敏度", selection: $sensitivity) {
                            ForEach(MotionSensitivity.allCases) { level in
                                Text(level.title).tag(level)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 112)

                        Spacer(minLength: 2)

                        Button {
                            Haptics.selection()
                            alertSoundEnabled.toggle()
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: alertSoundEnabled ? "speaker.wave.2.fill" : "speaker.slash")
                                    .font(.caption2)
                                Text("鸣警")
                                    .font(.caption2.weight(.semibold))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(alertSoundEnabled ? .white : C.sub)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(alertSoundEnabled ? C.bar : Color.primary.opacity(0.08), in: Capsule())
                            .fixedSize(horizontal: true, vertical: false)
                        }
                        .buttonStyle(.plain)

                        Button {
                            Haptics.selection()
                            autoRecordClip.toggle()
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: autoRecordClip ? "video.fill" : "video.slash")
                                    .font(.caption2)
                                Text("自动录10s")
                                    .font(.caption2.weight(.semibold))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(autoRecordClip ? .white : C.sub)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(autoRecordClip ? C.dangerRed : Color.primary.opacity(0.08), in: Capsule())
                            .fixedSize(horizontal: true, vertical: false)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(12)
        .elevatedCard(cornerRadius: 14, shadowRadius: 4)
    }

    private func eventTimelineRow(_ event: CameraMotionEvent, isLast: Bool) -> some View {
        Button {
            Haptics.selection()
            selectedEvent = event
        } label: {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    // Ezviz-style orange motion badge with timeline line
                    ZStack(alignment: .topTrailing) {
                        Circle()
                            .fill(
                                LinearGradient(
                                    colors: [Color(hex: 0xFFB020), Color(hex: 0xF97316)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 30, height: 30)
                            .overlay {
                                Image(systemName: Self.motionSymbol)
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundStyle(.white)
                            }
                        if event.unread {
                            Circle()
                                .fill(Color(hex: 0xEF4444))
                                .frame(width: 8, height: 8)
                                .overlay(Circle().stroke(C.surface, lineWidth: 1.5))
                                .offset(x: 2, y: -1)
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text("动检报警")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(C.text)
                            if let secs = event.clipDurationSeconds {
                                HStack(spacing: 2) {
                                    Image(systemName: "video.fill")
                                        .font(.system(size: 8.5))
                                    Text("\(secs)s")
                                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                }
                                .foregroundStyle(C.bar)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(C.bar.opacity(0.12), in: Capsule())
                            }
                        }
                        HStack(spacing: 8) {
                            Text(Self.timeFormatter.string(from: event.timestamp))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(C.sub)
                            Text("变动 \(event.intensityPercent)%")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(C.warnOrange)
                        }
                    }

                    Spacer(minLength: 4)

                    if let thumb = store.image(for: event) {
                        ZStack(alignment: .bottomTrailing) {
                            Image(uiImage: thumb)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 96, height: 56)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.6)
                                )
                            if event.clipFileName != nil {
                                Image(systemName: "play.circle.fill")
                                    .font(.system(size: 16))
                                    .foregroundStyle(.white)
                                    .shadow(color: .black.opacity(0.5), radius: 2)
                                    .padding(4)
                            }
                        }
                    } else {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                            .frame(width: 96, height: 56)
                            .overlay {
                                Image(systemName: "photo")
                                    .foregroundStyle(C.sub)
                            }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .contentShape(Rectangle())

                if !isLast {
                    Divider().padding(.leading, 54)
                }
            }
        }
        .buttonStyle(.plain)
    }
}

private struct CameraMotionEventDetailSheet: View {
    let event: CameraMotionEvent
    let onJumpReplay: (Date) -> Void
    let onReportEvent: (UIImage, Date) -> Void
    let onDelete: () -> Void

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = CameraMotionEventStore.shared
    @State private var playClipURL: URL? = nil
    @State private var shareItems: [Any]? = nil
    @State private var toast: String? = nil

    private static let fullTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = DateRangeBar.zone
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    var body: some View {
        let liveEvent = store.events.first(where: { $0.id == event.id }) ?? event
        let image = store.image(for: liveEvent)
        let clipURL = store.clipURL(for: liveEvent)

        return StackNavigation {
            ScrollView {
                VStack(spacing: 14) {
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: .infinity)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.7)
                            )
                    }

                    VStack(spacing: 0) {
                        detailRow("报警点位", liveEvent.cameraTitle)
                        Divider().padding(.leading, 12)
                        detailRow("触发时间", Self.fullTimeFormatter.string(from: liveEvent.timestamp))
                        Divider().padding(.leading, 12)
                        detailRow("画面变动", "\(liveEvent.intensityPercent)%")
                        if let secs = liveEvent.clipDurationSeconds {
                            Divider().padding(.leading, 12)
                            detailRow("自动录像", "已录 \(secs) 秒（MP4 原画）")
                        }
                    }
                    .elevatedCard(cornerRadius: 13, shadowRadius: 4)

                    VStack(spacing: 10) {
                        if let clipURL {
                            Button {
                                Haptics.selection()
                                playClipURL = clipURL
                            } label: {
                                Label("播放现场自动录像（\(liveEvent.clipDurationSeconds ?? 10)s）", systemImage: "play.circle.fill")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                                    .background(C.bar, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                            .buttonStyle(TactilePressButtonStyle())
                        }

                        Button {
                            Haptics.selection()
                            onJumpReplay(liveEvent.timestamp)
                        } label: {
                            Label("跳转 NVR 录像回放（报警前 15 秒）", systemImage: "clock.arrow.circlepath")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(clipURL == nil ? .white : C.bar)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(
                                    clipURL == nil ? C.bar : C.bar.opacity(0.12),
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                )
                        }
                        .buttonStyle(TactilePressButtonStyle())

                        HStack(spacing: 10) {
                            if let image {
                                Button {
                                    Haptics.selection()
                                    if let clipURL {
                                        shareItems = [clipURL]
                                    } else {
                                        shareItems = [image]
                                    }
                                } label: {
                                    Label(clipURL != nil ? "分享录像" : "分享图片", systemImage: "square.and.arrow.up")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(C.text)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 11)
                                        .elevatedCard(cornerRadius: 11, shadowRadius: 3)
                                }
                                .buttonStyle(.plain)

                                Button {
                                    Haptics.selection()
                                    onReportEvent(image, liveEvent.timestamp)
                                } label: {
                                    Label("带图报异常", systemImage: "exclamationmark.triangle.fill")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(C.warnOrange)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 11)
                                        .elevatedCard(cornerRadius: 11, shadowRadius: 3)
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        if let clipURL {
                            Button {
                                Haptics.selection()
                                CameraMP4Recorder.saveMP4ToPhotoLibrary(clipURL) { ok in
                                    toast = ok ? "录像已保存到手机相册" : "无相册权限，请直接点上方「分享录像」"
                                }
                            } label: {
                                Label("保存该段录像到相册", systemImage: "square.and.arrow.down")
                                    .font(.footnote.weight(.medium))
                                    .foregroundStyle(C.sub)
                                    .padding(.vertical, 6)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    if let toast {
                        Text(toast)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(C.okGreen)
                    }
                }
                .padding(14)
            }
            .background(C.bg)
            .navigationTitle("动检报警详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .destructiveAction) {
                    Button(role: .destructive) {
                        onDelete()
                    } label: {
                        Image(systemName: "trash")
                    }
                }
            }
            .sheet(isPresented: Binding(get: { playClipURL != nil }, set: { if !$0 { playClipURL = nil } })) {
                if let url = playClipURL {
                    CameraClipPlayerSheet(url: url)
                        .ignoresSafeArea()
                }
            }
            .sheet(isPresented: Binding(get: { shareItems != nil }, set: { if !$0 { shareItems = nil } })) {
                if let items = shareItems {
                    CameraFileShareSheet(items: items)
                }
            }
        }
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).font(.subheadline).foregroundStyle(C.sub)
            Spacer()
            Text(value).font(.subheadline.weight(.medium).monospacedDigit()).foregroundStyle(C.text)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
}
