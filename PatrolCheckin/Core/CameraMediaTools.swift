import AVFoundation
import AVKit
import AudioToolbox
import CoreGraphics
import CoreVideo
import CryptoKit
import Foundation
import Network
import Photos
import SwiftUI
import UIKit

// MARK: - 0. 全局音视频会话协调器（静音混音不打断音乐 / 拔耳机自动静音 / 来电中断暂停与禁鸣警）

extension Notification.Name {
    static let cameraAudioInterruptionBegan = Notification.Name("com.patrol.checkin.cameraAudioInterruptionBegan")
    static let cameraAudioInterruptionEnded = Notification.Name("com.patrol.checkin.cameraAudioInterruptionEnded")
    static let cameraAudioRouteDisconnected = Notification.Name("com.patrol.checkin.cameraAudioRouteDisconnected")
}

final class CameraBackgroundTaskGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var taskID: UIBackgroundTaskIdentifier = .invalid

    @MainActor
    init(name: String) {
        let id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            self?.end()
        }
        lock.lock()
        taskID = id
        lock.unlock()
    }

    nonisolated func end() {
        lock.lock()
        let id = taskID
        taskID = .invalid
        lock.unlock()
        guard id != .invalid else { return }
        // Avoid `MainActor.assumeIsolated` which triggers SIGTRAP on iOS 15–16 UIKit/GCD callbacks.
        if Thread.isMainThread {
            Task { @MainActor in
                UIApplication.shared.endBackgroundTask(id)
            }
        } else {
            DispatchQueue.main.async {
                UIApplication.shared.endBackgroundTask(id)
            }
        }
    }
}

private enum CameraAudioSessionMode: Equatable, Sendable {
    case inactive
    case ambientMix
    case audiblePlayback
}

private final class CameraAudioSessionWorker: @unchecked Sendable {
    private let queue = DispatchQueue(
        label: "com.patrol.checkin.camera.audioSession",
        qos: .userInitiated
    )
    private let lock = NSLock()
    private var latestGeneration: UInt64 = 0

    func schedule(mode: CameraAudioSessionMode, previousMode: CameraAudioSessionMode = .inactive) {
        lock.lock()
        latestGeneration &+= 1
        let generation = latestGeneration
        lock.unlock()

        func isStillCurrent() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return generation == latestGeneration
        }

        func deactivateWithRetry(attempt: Int) {
            guard isStillCurrent() else { return }
            let session = AVAudioSession.sharedInstance()
            do {
                try session.setActive(false, options: .notifyOthersOnDeactivation)
            } catch let nsErr as NSError where nsErr.code == AVAudioSession.ErrorCode.isBusy.rawValue && attempt < 6 {
                queue.asyncAfter(deadline: .now() + .milliseconds(200)) { [weak self] in
                    guard self != nil else { return }
                    deactivateWithRetry(attempt: attempt + 1)
                }
            } catch {
                // Best-effort deactivation
            }
        }

        queue.async { [weak self] in
            guard self != nil, isStillCurrent() else { return }
            let session = AVAudioSession.sharedInstance()
            switch mode {
            case .inactive:
                deactivateWithRetry(attempt: 0)
            case .ambientMix:
                if previousMode == .audiblePlayback {
                    try? session.setActive(false, options: .notifyOthersOnDeactivation)
                }
                try? session.setCategory(.ambient, mode: .default, options: [])
                try? session.setActive(true, options: [])
            case .audiblePlayback:
                try? session.setCategory(.playback, mode: .moviePlayback, options: [])
                try? session.setActive(true, options: [])
            }
        }
    }
}

@MainActor
final class CameraAudioSessionCoordinator {
    static let shared = CameraAudioSessionCoordinator()

    private var activeTokens: [UUID: Bool] = [:] // token -> wantsAudiblePlayback
    private var mountedVideoSessions: Set<UUID> = []
    private(set) var isInterrupted: Bool = false
    private var currentMode: CameraAudioSessionMode = .inactive
    private var observersInstalled = false
    private let worker = CameraAudioSessionWorker()

    var shouldSuppressAlertChime: Bool {
        isInterrupted
    }

    var hasActivePlayback: Bool {
        !activeTokens.isEmpty || !mountedVideoSessions.isEmpty
    }

    func beginVideoSession(token: UUID) {
        mountedVideoSessions.insert(token)
    }

    func endVideoSession(token: UUID) {
        mountedVideoSessions.remove(token)
    }

    private init() {
        installObserversIfNeeded()
    }

    private func installObserversIfNeeded() {
        guard !observersInstalled else { return }
        observersInstalled = true
        let nc = NotificationCenter.default
        nc.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] note in
            let typeRaw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let optionsRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self, let typeRaw, let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
                switch type {
                case .began:
                    self.isInterrupted = true
                    NotificationCenter.default.post(name: .cameraAudioInterruptionBegan, object: nil)
                case .ended:
                    self.isInterrupted = false
                    let shouldResume = optionsRaw.map { AVAudioSession.InterruptionOptions(rawValue: $0).contains(.shouldResume) } ?? false
                    self.reconcileSession(force: true)
                    NotificationCenter.default.post(
                        name: .cameraAudioInterruptionEnded,
                        object: nil,
                        userInfo: ["shouldResume": shouldResume]
                    )
                @unknown default:
                    break
                }
            }
        }
        nc.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { note in
            let reasonRaw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor in
                guard let reasonRaw, let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw) else { return }
                if reason == .oldDeviceUnavailable {
                    NotificationCenter.default.post(name: .cameraAudioRouteDisconnected, object: nil)
                }
            }
        }
    }

    func register(token: UUID, wantsAudio: Bool) {
        activeTokens[token] = wantsAudio
        reconcileSession(force: false)
    }

    func unregister(token: UUID) {
        guard activeTokens.removeValue(forKey: token) != nil else { return }
        reconcileSession(force: false)
    }

    private func reconcileSession(force: Bool) {
        let target: CameraAudioSessionMode
        if activeTokens.isEmpty {
            target = .inactive
        } else if activeTokens.values.contains(true) {
            target = .audiblePlayback
        } else {
            target = .ambientMix
        }
        guard force || target != currentMode else { return }
        // Do not invoke setActive(false) mid-interruption (e.g. incoming call/Siri);
        // iOS manages deactivation and `.ended` will reconcile with `force: true`.
        if isInterrupted && target == .inactive {
            currentMode = .inactive
            return
        }
        let prevMode = currentMode
        currentMode = target
        worker.schedule(mode: target, previousMode: prevMode)
    }
}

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
/// - Subtracts median global luminance shift (O(N) 511-bin histogram) so auto-exposure / IR flicker
///   does NOT false-alarm while large close-range foreground objects/vehicles still trigger reliably.
final class CameraMotionDetector: @unchecked Sendable {
    static let sampleWidth = 160
    static let sampleHeight = 90
    private static let gridCols = 8
    private static let gridRows = 5
    private static let grayColorSpace = CGColorSpaceCreateDeviceGray()

    private let lock = NSLock()
    private var previousLuma: [UInt8]?

    func reset() {
        lock.lock()
        previousLuma = nil
        lock.unlock()
    }

    func analyze(image: UIImage, sensitivity: MotionSensitivity) -> MotionAnalysisResult {
        guard let current = Self.extractLuma(from: image) else {
            return MotionAnalysisResult(score: 0, activeBlocks: 0, triggered: false)
        }
        lock.lock()
        let prev = previousLuma
        previousLuma = current
        lock.unlock()
        guard let prev, prev.count == current.count else {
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
        let ok = buffer.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: w,
                    space: grayColorSpace,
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

        // Compute O(N) exact median luminance shift via a 511-bucket histogram (-255...255).
        // When >= 35% of the active ROI stays stationary (|diff| <= 12), the background exposure
        // is stable and a large close-range vehicle/person covering 35–65% of the ROI must NOT
        // shift `globalShift` into the IR-cut rejection zone — anchor to the stationary cluster median.
        // Otherwise (< 35% stationary), compute the full-frame median to cancel true global exposure / IR jumps.
        var hist = [Int](repeating: 0, count: 511)
        var totalSamples = 0
        for y in yStart..<yEnd {
            let row = y * w
            for x in 0..<w {
                let diff = Int(current[row + x]) - Int(previous[row + x])
                hist[diff + 255] += 1
                totalSamples += 1
            }
        }

        let stationaryLow = 255 - 12
        let stationaryHigh = 255 + 12
        var stationarySamples = 0
        for bin in stationaryLow...stationaryHigh {
            stationarySamples += hist[bin]
        }

        var globalShift = 0
        if totalSamples > 0, stationarySamples * 100 >= totalSamples * 35 {
            let halfStationary = stationarySamples / 2
            var accum = 0
            for bin in stationaryLow...stationaryHigh {
                accum += hist[bin]
                if accum > halfStationary {
                    globalShift = bin - 255
                    break
                }
            }
        } else {
            let halfTarget = totalSamples / 2
            var accum = 0
            for bin in 0..<511 {
                accum += hist[bin]
                if accum > halfTarget {
                    globalShift = bin - 255
                    break
                }
            }
        }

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

/// High-frequency live motion activity score isolated from `CameraDetail` & `CameraMotionEventsPanel`
/// so 1Hz meter updates never trigger full view rebuilds or collapse open SwiftUI menus.
@MainActor
final class CameraMotionLiveMeter: ObservableObject {
    @Published var score: Double = 0
}

@MainActor
final class CameraMotionEventStore: ObservableObject {
    static let shared = CameraMotionEventStore()

    @Published private(set) var events: [CameraMotionEvent] = []
    @Published private(set) var thumbnailRevision: Int = 0

    private let baseDir: URL?
    private let indexURL: URL?
    private let maxEvents = 120
    private let maxDiskBytes: Int64 = 120 * 1024 * 1024
    private let thumbCache = NSCache<NSString, UIImage>()
    private var loadingThumbs: Set<String> = []
    private var inFlightClipNames: Set<String> = []
    private var sessionEpoch: UInt64 = 0
    private let ioQueue = DispatchQueue(label: "com.patrol.checkin.motion-events.io", qos: .utility)

    private init() {
        thumbCache.countLimit = 60
        thumbCache.totalCostLimit = 24 * 1024 * 1024
        if let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let dir = caches.appendingPathComponent("PatrolMotionEvents", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            baseDir = dir
            indexURL = dir.appendingPathComponent("events.json")
        } else {
            baseDir = nil
            indexURL = nil
        }
        loadIndexAsync()
    }

    private static func imageCost(_ img: UIImage) -> Int {
        max(1, Int(img.size.width * img.size.height * img.scale * img.scale * 4))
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

    func markRead(eventID: String) {
        guard let idx = events.firstIndex(where: { $0.id == eventID }), events[idx].unread else { return }
        events[idx].unread = false
        saveIndex()
    }

    private static func downsampledThumbnail(_ image: UIImage, maxPixel: CGFloat = 320) -> UIImage {
        let size = image.size
        let longest = max(size.width * image.scale, size.height * image.scale)
        guard longest > maxPixel, longest.isFinite else { return image }
        let ratio = maxPixel / longest
        let target = CGSize(width: max(1, (size.width * image.scale * ratio).rounded()),
                            height: max(1, (size.height * image.scale * ratio).rounded()))
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1.0
        fmt.opaque = true
        return UIGraphicsImageRenderer(size: target, format: fmt).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }

    @discardableResult
    func recordEvent(cameraKey: String, cameraTitle: String, image: UIImage, score: Double) -> CameraMotionEvent {
        let id = UUID().uuidString
        let fileName = "evt_\(id).jpg"
        let thumb = Self.downsampledThumbnail(image, maxPixel: 320)
        thumbCache.setObject(thumb, forKey: fileName as NSString, cost: Self.imageCost(thumb))
        if let dir = baseDir {
            let target = dir.appendingPathComponent(fileName)
            ioQueue.async {
                autoreleasepool {
                    if let jpeg = image.jpegData(compressionQuality: 0.80) {
                        try? jpeg.write(to: target, options: .atomic)
                    }
                }
            }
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

    func clearMemoryCache() {
        thumbCache.removeAllObjects()
    }

    func resetForNewSession(clearDisk: Bool) {
        sessionEpoch &+= 1
        events = []
        thumbCache.removeAllObjects()
        loadingThumbs.removeAll()
        inFlightClipNames.removeAll()
        guard clearDisk, let dir = baseDir else { return }
        ioQueue.async {
            if let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) {
                for name in names {
                    try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
                }
            }
        }
    }

    func clearAllAndWait() async {
        sessionEpoch &+= 1
        events = []
        thumbCache.removeAllObjects()
        loadingThumbs.removeAll()
        inFlightClipNames.removeAll()
        guard let dir = baseDir else { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            ioQueue.async {
                if let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) {
                    for name in names {
                        try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
                    }
                }
                cont.resume()
            }
        }
    }

    func attachClip(eventID: String, sourceURL: URL, durationSeconds: Int, removeSource: Bool = false) {
        guard events.contains(where: { $0.id == eventID }), let dir = baseDir else {
            if removeSource { try? FileManager.default.removeItem(at: sourceURL) }
            return
        }
        let clipName = "clip_\(eventID).mp4"
        let dest = dir.appendingPathComponent(clipName)
        let safeDuration = max(1, durationSeconds)
        let expectedEpoch = sessionEpoch
        inFlightClipNames.insert(clipName)
        ioQueue.async { [weak self] in
            var copied = false
            do {
                if FileManager.default.fileExists(atPath: dest.path) {
                    try? FileManager.default.removeItem(at: dest)
                }
                if removeSource {
                    do {
                        try FileManager.default.moveItem(at: sourceURL, to: dest)
                        copied = true
                    } catch {
                        try FileManager.default.copyItem(at: sourceURL, to: dest)
                        try? FileManager.default.removeItem(at: sourceURL)
                        copied = true
                    }
                } else {
                    try FileManager.default.copyItem(at: sourceURL, to: dest)
                    copied = true
                }
            } catch {
                if removeSource { try? FileManager.default.removeItem(at: sourceURL) }
            }
            Task { @MainActor [weak self] in
                guard let self else {
                    if copied { try? FileManager.default.removeItem(at: dest) }
                    return
                }
                self.inFlightClipNames.remove(clipName)
                guard copied,
                      self.sessionEpoch == expectedEpoch,
                      let idx = self.events.firstIndex(where: { $0.id == eventID }) else {
                    if copied { try? FileManager.default.removeItem(at: dest) }
                    return
                }
                self.events[idx].clipFileName = clipName
                self.events[idx].clipDurationSeconds = safeDuration
                self.enforceDiskBudget()
                self.saveIndex()
            }
        }
    }

    /// Non-blocking cache read for 120Hz SwiftUI rows; triggers off-main-thread decode on cache miss.
    func image(for event: CameraMotionEvent) -> UIImage? {
        _ = thumbnailRevision
        let key = event.imageFileName as NSString
        if let hit = thumbCache.object(forKey: key) {
            return hit
        }
        guard let dir = baseDir, !loadingThumbs.contains(event.imageFileName) else { return nil }
        let fileName = event.imageFileName
        let url = dir.appendingPathComponent(fileName)
        let expectedEpoch = sessionEpoch
        loadingThumbs.insert(fileName)
        ioQueue.async { [weak self] in
            let decoded: UIImage? = autoreleasepool {
                AttachmentMediaCache.downsampleImage(at: url, maxPixelSize: 320)
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.loadingThumbs.remove(fileName)
                guard self.sessionEpoch == expectedEpoch else { return }
                if let decoded {
                    self.thumbCache.setObject(decoded, forKey: fileName as NSString, cost: Self.imageCost(decoded))
                    self.thumbnailRevision &+= 1
                }
            }
        }
        return nil
    }

    /// Synchronous read ONLY for explicit user actions (share/report) if thumbnail wasn't warm yet.
    /// Always downsamples to 320px via ImageIO instead of decoding full-resolution bitmaps into `thumbCache`.
    func imageSync(for event: CameraMotionEvent) -> UIImage? {
        let key = event.imageFileName as NSString
        if let hit = thumbCache.object(forKey: key) { return hit }
        guard let dir = baseDir else { return nil }
        let url = dir.appendingPathComponent(event.imageFileName)
        let img: UIImage? = autoreleasepool {
            AttachmentMediaCache.downsampleImage(at: url, maxPixelSize: 320)
        }
        if let img {
            thumbCache.setObject(img, forKey: key, cost: Self.imageCost(img))
            return img
        }
        return nil
    }

    func imageFileURL(for event: CameraMotionEvent) -> URL? {
        baseDir?.appendingPathComponent(event.imageFileName)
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
        let imgURL = dir.appendingPathComponent(event.imageFileName)
        let clipURL = event.clipFileName.map { dir.appendingPathComponent($0) }
        ioQueue.async {
            try? FileManager.default.removeItem(at: imgURL)
            if let clipURL { try? FileManager.default.removeItem(at: clipURL) }
        }
    }

    private func pruneIfNeeded() {
        if events.count > maxEvents {
            let overflow = events.suffix(from: maxEvents)
            for old in overflow { removeFiles(for: old) }
            events = Array(events.prefix(maxEvents))
        }
        enforceDiskBudget()
    }

    private func enforceDiskBudget() {
        guard let dir = baseDir else { return }
        let snapshot = events
        let budget = maxDiskBytes
        let expectedEpoch = sessionEpoch
        ioQueue.async { [weak self] in
            let fm = FileManager.default
            var totalBytes: Int64 = 0
            var perEventBytes: [(id: String, bytes: Int64)] = []
            for evt in snapshot {
                var sz: Int64 = 0
                if let attrs = try? fm.attributesOfItem(atPath: dir.appendingPathComponent(evt.imageFileName).path),
                   let n = attrs[.size] as? NSNumber {
                    sz += n.int64Value
                }
                if let clip = evt.clipFileName,
                   let attrs = try? fm.attributesOfItem(atPath: dir.appendingPathComponent(clip).path),
                   let n = attrs[.size] as? NSNumber {
                    sz += n.int64Value
                }
                totalBytes += sz
                perEventBytes.append((evt.id, sz))
            }
            guard totalBytes > budget else { return }
            var evictedIDs: Set<String> = []
            for item in perEventBytes.reversed() {
                guard totalBytes > budget else { break }
                evictedIDs.insert(item.id)
                totalBytes -= item.bytes
            }
            guard !evictedIDs.isEmpty else { return }
            Task { @MainActor [weak self] in
                guard let self, self.sessionEpoch == expectedEpoch else { return }
                let doomed = self.events.filter { evictedIDs.contains($0.id) }
                guard !doomed.isEmpty else { return }
                self.events.removeAll { evictedIDs.contains($0.id) }
                for old in doomed { self.removeFiles(for: old) }
                self.saveIndex()
            }
        }
    }

    private func loadIndexAsync() {
        guard let url = indexURL else { return }
        let dir = baseDir
        let expectedEpoch = sessionEpoch
        ioQueue.async { [weak self] in
            guard let data = try? Data(contentsOf: url),
                  var decoded = try? JSONDecoder().decode([CameraMotionEvent].self, from: data) else {
                Task { @MainActor [weak self] in
                    guard let self, self.sessionEpoch == expectedEpoch else { return }
                    self.reconcileOrphanFiles(keeping: self.events)
                }
                return
            }
            var changed = false
            if let dir {
                for i in decoded.indices {
                    if let clip = decoded[i].clipFileName,
                       !FileManager.default.fileExists(atPath: dir.appendingPathComponent(clip).path) {
                        decoded[i].clipFileName = nil
                        decoded[i].clipDurationSeconds = nil
                        changed = true
                    }
                }
            }
            let sorted = decoded.sorted { $0.timestamp > $1.timestamp }
            Task { @MainActor [weak self] in
                guard let self, self.sessionEpoch == expectedEpoch else { return }
                if self.events.isEmpty {
                    self.events = sorted
                } else {
                    let existingIDs = Set(self.events.map(\.id))
                    let merged = self.events + sorted.filter { !existingIDs.contains($0.id) }
                    self.events = merged.sorted { $0.timestamp > $1.timestamp }
                }
                if changed { self.saveIndex() }
                self.reconcileOrphanFiles(keeping: self.events)
                self.enforceDiskBudget()
            }
        }
    }

    private func reconcileOrphanFiles(keeping activeEvents: [CameraMotionEvent]) {
        guard let dir = baseDir else { return }
        var validNames: Set<String> = ["events.json"]
        validNames.formUnion(inFlightClipNames)
        for evt in activeEvents {
            validNames.insert(evt.imageFileName)
            if let clip = evt.clipFileName { validNames.insert(clip) }
        }
        ioQueue.async {
            guard let files = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
            for name in files where !validNames.contains(name) {
                if name.hasPrefix("evt_") || name.hasPrefix("clip_") {
                    try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
                }
            }
        }
    }

    private func saveIndex() {
        guard let url = indexURL else { return }
        let snapshot = events
        ioQueue.async {
            if let encoded = try? JSONEncoder().encode(snapshot) {
                try? encoded.write(to: url, options: .atomic)
            }
        }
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
final class CameraMP4Recorder: @unchecked Sendable {
    enum PhotoSaveResult: Equatable {
        case saved
        case permissionDenied
        case failed(String)
    }

    private static let rgbColorSpace = CGColorSpaceCreateDeviceRGB()
    private let writerQueue = DispatchQueue(label: "com.patrol.checkin.mp4-recorder", qos: .userInitiated)
    private let lock = NSLock()
    var onEncoderFailure: (@MainActor @Sendable (Error) -> Void)?

    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var outputURL: URL?
    private var outputSize: CGSize = CGSize(width: 960, height: 540)
    private var startHostTime: CFTimeInterval = 0
    private var sessionStarted = false
    private var lastPTS: CMTime = .invalid
    private var frameCount = 0
    private var inFlightFrames = 0
    private var firstThumbnail: UIImage?
    private var lastHostTime: CFTimeInterval = 0
    private var isStopping = false
    private var active = false

    deinit {
        lock.lock()
        let abandonedWriter = writer
        let abandonedURL = outputURL
        writer = nil
        input = nil
        adaptor = nil
        outputURL = nil
        active = false
        lock.unlock()
        if let abandonedWriter, abandonedWriter.status == .writing {
            abandonedWriter.cancelWriting()
        }
        if let abandonedURL {
            try? FileManager.default.removeItem(at: abandonedURL)
        }
    }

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

    var canAcceptFrame: Bool {
        lock.lock()
        defer { lock.unlock() }
        return active && !isStopping && inFlightFrames < 2
    }

    func startAsync(videoSize: CGSize) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            writerQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                do {
                    let url = try self.start(videoSize: videoSize)
                    continuation.resume(returning: url)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Starts a new H.264 MP4 recording session with even dimensions preserving camera aspect ratio.
    func start(videoSize: CGSize) throws -> URL {
        lock.lock()
        defer { lock.unlock() }
        guard !active && !isStopping else {
            throw APIError.message("当前正在录制或导出上一条录像，请稍候")
        }
        let tmpDir = FileManager.default.temporaryDirectory
        // 使用轻量 statfs 容量键（避免 .volumeAvailableCapacityForImportantUsageKey 触发 APFS/CacheDelete 50~300ms 主线程 IPC 阻塞）
        if let values = try? tmpDir.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
           let avail = values.volumeAvailableCapacity,
           Int64(avail) < 80 * 1024 * 1024 {
            throw APIError.message("设备剩余存储空间不足（需至少 80 MB），无法开始录像")
        }
        let validPair = videoSize.width.isFinite && videoSize.height.isFinite
            && videoSize.width > 64 && videoSize.height > 64
        let vw = validPair ? videoSize.width : 1280
        let vh = validPair ? videoSize.height : 720
        let maxLongEdge: CGFloat = 960
        let longEdge = max(vw, vh)
        let scale = longEdge > maxLongEdge ? (maxLongEdge / longEdge) : 1.0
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
        // Defer `startSession(atSourceTime: .zero)` to the first actual frame so there is 0ms black lead-in gap.
        self.writer = assetWriter
        self.input = writerInput
        self.adaptor = pbAdaptor
        self.outputURL = url
        self.outputSize = size
        self.startHostTime = 0
        self.lastHostTime = 0
        self.sessionStarted = false
        self.lastPTS = .invalid
        self.frameCount = 0
        self.inFlightFrames = 0
        self.firstThumbnail = nil
        self.isStopping = false
        self.active = true
        return url
    }

    /// Appends a captured video frame asynchronously on the encoder queue (bounded backpressure <= 3 frames).
    func append(image: UIImage, capturedAt: CFTimeInterval = CACurrentMediaTime()) {
        lock.lock()
        guard active, !isStopping, inFlightFrames < 3 else {
            lock.unlock()
            return
        }
        inFlightFrames += 1
        lock.unlock()

        writerQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.lock.lock()
                self.inFlightFrames = max(0, self.inFlightFrames - 1)
                self.lock.unlock()
            }
            self.encodeFrame(image: image, capturedAt: capturedAt)
        }
    }

    private func encodeFrame(image: UIImage, capturedAt: CFTimeInterval) {
        lock.lock()
        guard active, !isStopping,
              let writer,
              let input, let adaptor else {
            lock.unlock()
            return
        }
        let size = outputSize
        let started = sessionStarted
        let startT = startHostTime
        let prevHostT = lastHostTime
        let prevPTS = lastPTS
        let captureThumb = (firstThumbnail == nil)
        lock.unlock()

        if writer.status == .failed {
            handleEncoderFailure(writer.error ?? APIError.message("视频编码写入异常"))
            return
        }
        guard writer.status == .writing, input.isReadyForMoreMediaData, let cgImage = image.cgImage else { return }
        var effectiveStartT = startT
        let isFirstFrame = !started
        if isFirstFrame {
            effectiveStartT = capturedAt
        } else if prevHostT > 0 {
            // Collapse multi-second pauses (e.g. playback paused during recording) so MP4 has no frozen gap
            let gap = capturedAt - prevHostT
            if gap > 1.2 {
                effectiveStartT += (gap - 0.12)
            }
        }
        let elapsed = max(0, capturedAt - effectiveStartT)
        var pts = CMTime(seconds: elapsed, preferredTimescale: 600)
        if prevPTS.isValid && pts <= prevPTS {
            pts = CMTimeAdd(prevPTS, CMTime(value: 10, timescale: 600))
        }

        autoreleasepool {
            // `startSession(atSourceTime:)` MUST be called before reading `adaptor.pixelBufferPool` (which is nil until session starts)
            // and must NEVER be called a second time if frame append fails.
            if isFirstFrame {
                writer.startSession(atSourceTime: .zero)
                pts = .zero
                lock.lock()
                sessionStarted = true
                startHostTime = effectiveStartT
                lock.unlock()
            }
            guard let pool = adaptor.pixelBufferPool else {
                if isFirstFrame {
                    handleEncoderFailure(writer.error ?? APIError.message("视频像素缓冲池初始化失败"))
                }
                return
            }
            var pixelBufferOut: CVPixelBuffer?
            let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBufferOut)
            guard status == kCVReturnSuccess, let pb = pixelBufferOut else {
                if isFirstFrame {
                    handleEncoderFailure(APIError.message("视频帧缓冲创建失败"))
                }
                return
            }

            CVPixelBufferLockBaseAddress(pb, [])
            defer { CVPixelBufferUnlockBaseAddress(pb, []) }

            guard let base = CVPixelBufferGetBaseAddress(pb) else { return }
            let width = Int(size.width)
            let height = Int(size.height)
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
            let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
            guard let ctx = CGContext(
                data: base,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: Self.rgbColorSpace,
                bitmapInfo: bitmapInfo
            ) else { return }

            ctx.interpolationQuality = .medium
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

            if adaptor.append(pb, withPresentationTime: pts) {
                lock.lock()
                startHostTime = effectiveStartT
                lastPTS = pts
                lastHostTime = capturedAt
                frameCount += 1
                if captureThumb { firstThumbnail = image }
                lock.unlock()
            } else if writer.status == .failed || isFirstFrame {
                let err = writer.error ?? APIError.message("录像写入失败，请检查存储空间")
                handleEncoderFailure(err)
            }
        }
    }

    private func handleEncoderFailure(_ error: Error) {
        lock.lock()
        guard active, !isStopping else {
            lock.unlock()
            return
        }
        let failedWriter = writer
        let failedURL = outputURL
        let callback = onEncoderFailure
        writer = nil
        input = nil
        adaptor = nil
        outputURL = nil
        active = false
        isStopping = false
        sessionStarted = false
        lock.unlock()
        if let failedWriter, failedWriter.status == .writing {
            failedWriter.cancelWriting()
        }
        if let failedURL {
            try? FileManager.default.removeItem(at: failedURL)
        }
        if let callback {
            Task { @MainActor in callback(error) }
        }
    }

    /// Finalizes the MP4 file cleanly (capturing `self` strongly and requesting iOS background time)
    /// and invokes completion on the main thread.
    @MainActor
    func finish(completion: @escaping @MainActor (Result<(url: URL, duration: Int, thumbnail: UIImage?), Error>) -> Void) {
        lock.lock()
        guard active, !isStopping else {
            lock.unlock()
            completion(.failure(APIError.message("当前未在录制")))
            return
        }
        isStopping = true
        lock.unlock()

        final class BackgroundTaskToken: @unchecked Sendable {
            private let lock = NSLock()
            var id: UIBackgroundTaskIdentifier = .invalid
            func take() -> UIBackgroundTaskIdentifier {
                lock.lock()
                defer { lock.unlock() }
                let current = id
                id = .invalid
                return current
            }
            func set(_ newID: UIBackgroundTaskIdentifier) {
                lock.lock()
                id = newID
                lock.unlock()
            }
        }
        let bgToken = BackgroundTaskToken()
        let endBgTaskSync: @Sendable () -> Void = {
            let id = bgToken.take()
            guard id != .invalid else { return }
            // Avoid `MainActor.assumeIsolated` which triggers SIGTRAP on iOS 15–16 expiration callbacks.
            Task { @MainActor in
                UIApplication.shared.endBackgroundTask(id)
            }
        }
        let endBgTask: @MainActor () -> Void = {
            let id = bgToken.take()
            if id != .invalid {
                UIApplication.shared.endBackgroundTask(id)
            }
        }
        bgToken.set(UIApplication.shared.beginBackgroundTask(withName: "PatrolFinishMP4") {
            endBgTaskSync()
        })

        // Strongly capture `self` for the one-shot finalization so caller clearing `activeRecorder = nil`
        // NEVER deallocates the recorder before `finishWriting` flushes and fires `completion`.
        writerQueue.async {
            self.lock.lock()
            let writer = self.writer
            let input = self.input
            let url = self.outputURL
            let frames = self.frameCount
            let thumb = self.firstThumbnail
            let finalPTS = self.lastPTS
            let rawSeconds = (finalPTS.isValid && finalPTS.isNumeric) ? finalPTS.seconds : 0
            let ptsSeconds = rawSeconds.isFinite ? rawSeconds : 0
            let elapsed = max(1, Int(round(ptsSeconds > 0 ? ptsSeconds : 1)))
            let started = self.sessionStarted
            self.writer = nil
            self.input = nil
            self.adaptor = nil
            self.outputURL = nil
            self.active = false
            self.isStopping = false
            self.sessionStarted = false
            self.lock.unlock()

            guard let writer, let input, let url else {
                Task { @MainActor in
                    completion(.failure(APIError.message("录制器未就绪")))
                    endBgTask()
                }
                return
            }
            guard writer.status == .writing, started, frames >= 2 else {
                let err = writer.error ?? APIError.message(frames < 2 ? "录制时间过短，未采集到足够画面" : "视频写入异常，请检查存储空间")
                if writer.status == .writing { writer.cancelWriting() }
                try? FileManager.default.removeItem(at: url)
                Task { @MainActor in
                    completion(.failure(err))
                    endBgTask()
                }
                return
            }

            // Re-verify immediately before and after markAsFinished to avoid NSInternalInconsistencyException
            // if the hardware H.264 encoder failed asynchronously (e.g. background transition on iOS 15–17).
            guard writer.status == .writing else {
                let err = writer.error ?? APIError.message("录制已被系统中断")
                try? FileManager.default.removeItem(at: url)
                Task { @MainActor in
                    completion(.failure(err))
                    endBgTask()
                }
                return
            }
            input.markAsFinished()
            guard writer.status == .writing else {
                let err = writer.error ?? APIError.message("录制已被系统中断")
                try? FileManager.default.removeItem(at: url)
                Task { @MainActor in
                    completion(.failure(err))
                    endBgTask()
                }
                return
            }
            writer.finishWriting {
                if writer.status == .completed {
                    Task { @MainActor in
                        completion(.success((url: url, duration: elapsed, thumbnail: thumb)))
                        endBgTask()
                    }
                } else {
                    let err = writer.error ?? APIError.message("导出视频失败")
                    try? FileManager.default.removeItem(at: url)
                    Task { @MainActor in
                        completion(.failure(err))
                        endBgTask()
                    }
                }
            }
        }
    }

    /// Sweeps abandoned temporary MP4s, VLC snapshots, attachment staging & QuickLook temp files older than `olderThanSeconds`.
    static func cleanupStaleTempFiles(olderThanSeconds: TimeInterval = 1800) {
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            let tmp = fm.temporaryDirectory
            guard let names = try? fm.contentsOfDirectory(atPath: tmp.path) else { return }
            let cutoff = Date().addingTimeInterval(-olderThanSeconds)
            let pngPrefixes = ["vlc-frame-", "camera-snap-", "camera-thumb-", "quad-thumb-"]
            let managedDirs = ["PatrolVLCSnaps", "PatrolQuickLookTemp"]
            for name in names {
                let url = tmp.appendingPathComponent(name)
                if managedDirs.contains(name) {
                    if let subNames = try? fm.contentsOfDirectory(atPath: url.path) {
                        for sub in subNames {
                            let subURL = url.appendingPathComponent(sub)
                            if let attrs = try? fm.attributesOfItem(atPath: subURL.path),
                               let mod = attrs[.modificationDate] as? Date, mod < cutoff {
                                try? fm.removeItem(at: subURL)
                            }
                        }
                    }
                    continue
                }
                let isStaleMP4 = name.hasPrefix("patrol_rec_") && name.hasSuffix(".mp4")
                let isStalePNG = name.hasSuffix(".png") && pngPrefixes.contains { name.hasPrefix($0) }
                let isStaleStage = name.hasPrefix("att-stage-")
                    || name.hasPrefix("att-share-")
                    || name.hasPrefix("pick-")
                    || name.hasPrefix("工单照片-")
                guard isStaleMP4 || isStalePNG || isStaleStage else { continue }
                if let attrs = try? fm.attributesOfItem(atPath: url.path),
                   let mod = attrs[.modificationDate] as? Date, mod < cutoff {
                    try? fm.removeItem(at: url)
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

    static func saveMP4ToPhotoLibraryDetailed(_ fileURL: URL, completion: @escaping @MainActor (PhotoSaveResult) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                Task { @MainActor in completion(.permissionDenied) }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fileURL)
            }) { success, error in
                Task { @MainActor in
                    if success {
                        completion(.saved)
                    } else {
                        completion(.failed(error?.localizedDescription ?? "写入相册失败"))
                    }
                }
            }
        }
    }

    static func saveMP4ToPhotoLibrary(_ fileURL: URL, completion: @escaping @MainActor (Bool) -> Void) {
        saveMP4ToPhotoLibraryDetailed(fileURL) { result in
            completion(result == .saved)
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

    final class Coordinator: @unchecked Sendable {
        var loadedURL: URL?
        let audioToken = UUID()
        var muteObservation: NSKeyValueObservation?
        var isDismantled = false

        /// Registered from a `nonisolated` method so Swift 6.2 never injects a `@MainActor` thunk
        /// onto the KVO closure (which would SIGTRAP when AVPlayer mutates `isMuted` off-main on iOS 15–17).
        nonisolated static func observeMute(
            on player: AVPlayer,
            token: UUID,
            coordinator: Coordinator
        ) -> NSKeyValueObservation {
            player.observe(\.isMuted, options: [.new]) { [weak coordinator] observed, _ in
                let wantsAudio = !observed.isMuted
                Task { @MainActor [weak coordinator] in
                    guard let coordinator, !coordinator.isDismantled else { return }
                    CameraAudioSessionCoordinator.shared.register(token: token, wantsAudio: wantsAudio)
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = AVPlayerViewController()
        let player = AVPlayer(url: url)
        player.isMuted = true
        let coordinator = context.coordinator
        coordinator.loadedURL = url
        coordinator.isDismantled = false
        let token = coordinator.audioToken
        CameraAudioSessionCoordinator.shared.register(token: token, wantsAudio: false)
        coordinator.muteObservation = Coordinator.observeMute(on: player, token: token, coordinator: coordinator)
        vc.player = player
        vc.showsPlaybackControls = true
        vc.allowsPictureInPicturePlayback = false
        vc.view.backgroundColor = .black
        vc.overrideUserInterfaceStyle = .dark
        player.play()
        return vc
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {
        if context.coordinator.loadedURL != url {
            context.coordinator.loadedURL = url
            uiViewController.player?.replaceCurrentItem(with: AVPlayerItem(url: url))
            uiViewController.player?.play()
        }
    }

    static func dismantleUIViewController(_ uiViewController: AVPlayerViewController, coordinator: Coordinator) {
        coordinator.isDismantled = true
        coordinator.muteObservation?.invalidate()
        coordinator.muteObservation = nil
        uiViewController.player?.pause()
        uiViewController.player?.replaceCurrentItem(with: nil)
        uiViewController.player = nil
        CameraAudioSessionCoordinator.shared.unregister(token: coordinator.audioToken)
    }
}

struct CameraFileShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let popover = controller.popoverPresentationController {
            popover.permittedArrowDirections = []
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let activeWindow = scenes
                .flatMap(\.windows)
                .first(where: \.isKeyWindow) ?? scenes.first?.windows.first
            let anchorView = activeWindow?.rootViewController?.view ?? controller.view
            popover.sourceView = anchorView
            popover.sourceRect = CGRect(
                x: anchorView?.bounds.midX ?? 0,
                y: anchorView?.bounds.midY ?? 0,
                width: 1,
                height: 1
            )
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// MARK: - 5. 萤石云同款「动检报警事件时间轴」+ 事件详情弹窗

private struct MotionLiveMeterBar: View {
    @ObservedObject var meter: CameraMotionLiveMeter

    var body: some View {
        let score = min(1, max(0, meter.score))
        let pct = Int(round(score * 100))
        let level: (text: String, color: Color) = score > 0.35
            ? ("高", C.dangerRed)
            : (score > 0.16 ? ("中", C.partialText) : ("低", C.okGreen))
        HStack(spacing: 8) {
            Text("实时变动")
                .font(.caption)
                .foregroundStyle(C.sub)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(C.trackBg)
                    Capsule()
                        .fill(level.color)
                        .frame(width: max(4, geo.size.width * CGFloat(score)))
                        .animation(.easeOut(duration: 0.2), value: score)
                }
            }
            .frame(height: 6)
            Text("\(pct)% \(level.text)")
                .font(.caption2.weight(.semibold).monospacedDigit())
                .foregroundStyle(level.color)
                .frame(minWidth: 44, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("实时变动")
        .accessibilityValue("\(pct)%，\(level.text)")
    }
}

struct CameraMotionEventsPanel: View {
    let cameraKey: String
    let cameraTitle: String
    let isLivePlaying: Bool
    @Binding var guardEnabled: Bool
    @Binding var sensitivity: MotionSensitivity
    @Binding var alertSoundEnabled: Bool
    @Binding var autoRecordClip: Bool
    @ObservedObject var liveMeter: CameraMotionLiveMeter
    let onToggleGuard: (Bool) -> Void
    let onSelectEvent: (CameraMotionEvent) -> Void

    @ObservedObject private var store = CameraMotionEventStore.shared
    @State private var dayFilter: DayFilter = .today
    @State private var unreadSnapshot: Set<String> = []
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
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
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
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            if groupedByHour.isEmpty {
                let hasAnyForCamera = !store.events(for: cameraKey).isEmpty
                VStack(spacing: 10) {
                    Image(systemName: guardEnabled ? "checkmark.shield.fill" : Self.motionSymbol)
                        .font(.system(size: 32))
                        .foregroundStyle(guardEnabled ? C.okGreen : C.sub.opacity(0.65))
                    Text(hasAnyForCamera && dayFilter != .all
                         ? "\(dayFilter.rawValue)暂无动检记录"
                         : (guardEnabled ? "哨兵动检正在值守中…" : "暂无动检报警记录"))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(C.text)
                    Text(hasAnyForCamera && dayFilter != .all
                         ? "其他日期共有 \(store.events(for: cameraKey).count) 条历史记录"
                         : (guardEnabled
                            ? "画面一旦检测到人/车闯入或剧烈异动，将自动鸣警抓拍并生成事件轴"
                            : "打开上方「哨兵动检」开关即可实时监测本路画面，有人闯入自动报警、抓拍并录下回放"))
                        .font(.caption)
                        .foregroundStyle(C.sub)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                    if hasAnyForCamera && dayFilter != .all {
                        Button {
                            Haptics.selection()
                            dayFilter = .all
                        } label: {
                            Text("查看全部记录")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                                .background(C.bar, in: Capsule())
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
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
            unreadSnapshot = Set(store.events(for: cameraKey).filter(\.unread).map(\.id))
            store.markAllRead(for: cameraKey)
        }
        .onChange(of: cameraKey) { nextKey in
            unreadSnapshot = Set(store.events(for: nextKey).filter(\.unread).map(\.id))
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
    }

    private var guardConfigCard: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill((guardEnabled ? C.warnOrange : C.barAccent).opacity(0.14))
                        .frame(width: 36, height: 36)
                    Image(systemName: guardEnabled ? "bell.badge.fill" : Self.motionSymbol)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(guardEnabled ? C.warnOrange : C.barAccent)
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("本机哨兵动检报警")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(C.text)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                        if guardEnabled {
                            StatusPill(text: "值守中", color: C.okGreen)
                        }
                    }
                    Text(guardEnabled
                         ? "自动忽略时钟跳动与光线闪烁，有人/异动立刻抓拍报警"
                         : (isLivePlaying ? "开启后实时监测画面变动，自动留存证据" : "开启后自动开始监测实时画面"))
                        .font(.caption)
                        .foregroundStyle(C.sub)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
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
                VStack(spacing: 9) {
                    MotionLiveMeterBar(meter: liveMeter)

                    HStack(spacing: 8) {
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
                    }

                    HStack(spacing: 8) {
                        Button {
                            Haptics.selection()
                            alertSoundEnabled.toggle()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: alertSoundEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill")
                                    .font(.caption)
                                Text(alertSoundEnabled ? "报警鸣音已开" : "报警鸣音已关")
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.84)
                            }
                            .foregroundStyle(alertSoundEnabled ? .white : C.sub)
                            .frame(maxWidth: .infinity, minHeight: 38)
                            .background(alertSoundEnabled ? C.bar : C.cardBg, in: Capsule())
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                        .accessibilityAddTraits(alertSoundEnabled ? .isSelected : [])

                        Button {
                            Haptics.selection()
                            autoRecordClip.toggle()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: autoRecordClip ? "video.fill" : "video.slash")
                                    .font(.caption)
                                Text(autoRecordClip ? "自动录10s已开" : "自动录10s已关")
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.84)
                            }
                            .foregroundStyle(autoRecordClip ? .white : C.sub)
                            .frame(maxWidth: .infinity, minHeight: 38)
                            .background(autoRecordClip ? C.dangerRedSolid : C.cardBg, in: Capsule())
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                        .accessibilityAddTraits(autoRecordClip ? .isSelected : [])
                    }
                }
            }
        }
        .padding(12)
        .elevatedCard(cornerRadius: 14, shadowRadius: 4)
    }

    private func eventTimelineRow(_ event: CameraMotionEvent, isLast: Bool) -> some View {
        let showUnreadDot = event.unread || unreadSnapshot.contains(event.id)
        let hasClipFile = event.clipFileName != nil
        return Button {
            Haptics.selection()
            unreadSnapshot.remove(event.id)
            store.markRead(eventID: event.id)
            onSelectEvent(event)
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
                        if showUnreadDot {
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
                            if showUnreadDot {
                                Text("新")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(C.dangerRedSolid, in: Capsule())
                            }
                            if hasClipFile, let secs = event.clipDurationSeconds {
                                HStack(spacing: 2) {
                                    Image(systemName: "video.fill")
                                        .font(.system(size: 8.5))
                                    Text("\(secs)s")
                                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                }
                                .foregroundStyle(C.barAccent)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(C.barAccent.opacity(0.14), in: Capsule())
                            }
                        }
                        HStack(spacing: 8) {
                            Text(Self.timeFormatter.string(from: event.timestamp))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(C.sub)
                            Text("变动 \(event.intensityPercent)%")
                                .font(.caption2.weight(.medium).monospacedDigit())
                                .foregroundStyle(C.partialText)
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
                            if hasClipFile {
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

struct CameraMotionEventDetailSheet: View {
    let event: CameraMotionEvent
    let onJumpReplay: (Date) -> Void
    let onReportEvent: (UIImage, Date) -> Void
    let onDelete: () -> Void

    private enum DetailModal: Identifiable {
        case playClip(URL)
        case share([Any])
        var id: String {
            switch self {
            case .playClip(let u): return "clip-\(u.lastPathComponent)"
            case .share: return "share"
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @ObservedObject private var store = CameraMotionEventStore.shared
    @State private var activeModal: DetailModal? = nil
    @State private var toast: (text: String, isError: Bool)? = nil
    @State private var toastTask: Task<Void, Never>? = nil
    @State private var confirmDelete = false
    @State private var loadedImage: UIImage? = nil
    @State private var imageLoadCompleted = false
    @State private var savingClip = false

    private static let fullTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = DateRangeBar.zone
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    private func showToast(_ text: String, isError: Bool) {
        toastTask?.cancel()
        withAnimation(.easeInOut(duration: 0.18)) {
            toast = (text, isError)
        }
        toastTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 2_600_000_000) } catch { return }
            withAnimation(.easeOut(duration: 0.2)) { toast = nil }
        }
    }

    var body: some View {
        let liveEvent = store.events.first(where: { $0.id == event.id }) ?? event
        let image = loadedImage ?? store.image(for: liveEvent)
        let clipURL = store.clipURL(for: liveEvent)

        return StackNavigation(lightStatusBar: false) {
            ScrollView {
                Group {
                    if verticalSizeClass == .compact {
                        HStack(alignment: .top, spacing: 14) {
                            eventPreviewImage(image)
                                .frame(maxWidth: .infinity)
                            VStack(spacing: 12) {
                                eventMetaCard(liveEvent: liveEvent, clipURL: clipURL)
                                eventActionStack(liveEvent: liveEvent, image: image, clipURL: clipURL)
                            }
                            .frame(maxWidth: .infinity)
                        }
                    } else {
                        VStack(spacing: 14) {
                            eventPreviewImage(image)
                            eventMetaCard(liveEvent: liveEvent, clipURL: clipURL)
                            eventActionStack(liveEvent: liveEvent, image: image, clipURL: clipURL)
                        }
                    }
                }
                .padding(14)
                .padding(.bottom, toast != nil ? 44 : 0)
            }
            .background(C.bg)
            .overlay(alignment: .bottom) {
                if let toast {
                    HStack(spacing: 6) {
                        Image(systemName: toast.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(toast.isError ? C.warnOrange : C.okGreen)
                        Text(toast.text)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Color.black.opacity(0.84), in: Capsule())
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .navigationTitle("动检报警详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(role: .destructive) {
                        Haptics.selection()
                        confirmDelete = true
                    } label: {
                        Image(systemName: "trash")
                            .foregroundStyle(.red)
                    }
                    .accessibilityLabel("删除该条动检记录")
                }
            }
            .task(id: liveEvent.id) {
                imageLoadCompleted = false
                if let cached = store.image(for: liveEvent) {
                    // 先用 320px 缩略图 0ms 占位，同时后台升级为磁盘全分辨率原图，确保详情预览、分享与异常上报均为高清原图
                    loadedImage = cached
                }
                if let fileURL = store.imageFileURL(for: liveEvent) {
                    let fullImg = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                        guard let data = try? Data(contentsOf: fileURL) else { return nil }
                        return UIImage(data: data)
                    }.value
                    if !Task.isCancelled {
                        if let fullImg {
                            loadedImage = fullImg
                        }
                        imageLoadCompleted = true
                    }
                } else {
                    imageLoadCompleted = true
                }
            }
            .background {
                Color.clear.alert("删除这条动检记录？", isPresented: $confirmDelete) {
                    Button("取消", role: .cancel) {}
                    Button("删除", role: .destructive) {
                        onDelete()
                        dismiss()
                    }
                } message: {
                    Text("将同时移除本机保存的抓拍图片与自动录像片段。")
                }
            }
            .background {
                Color.clear.sheet(item: $activeModal) { modal in
                    switch modal {
                    case .playClip(let url):
                        CameraClipPlayerSheet(url: url)
                            .background(Color.black.ignoresSafeArea())
                            .ignoresSafeArea()
                            .preferredColorScheme(.dark)
                    case .share(let items):
                        CameraFileShareSheet(items: items)
                    }
                }
            }
            .onDisappear {
                toastTask?.cancel()
            }
        }
    }

    @ViewBuilder
    private func eventPreviewImage(_ image: UIImage?) -> some View {
        if let image {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(C.cardHairline, lineWidth: 0.7)
                )
        } else if !imageLoadCompleted {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(C.surface)
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .overlay {
                    ProgressView()
                }
        } else {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(C.surface)
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .overlay {
                    VStack(spacing: 6) {
                        Image(systemName: "photo")
                            .font(.title2)
                            .foregroundStyle(C.sub)
                        Text("抓拍图片暂不可用")
                            .font(.caption)
                            .foregroundStyle(C.sub)
                    }
                }
        }
    }

    private func eventMetaCard(liveEvent: CameraMotionEvent, clipURL: URL?) -> some View {
        VStack(spacing: 0) {
            detailRow("报警点位", liveEvent.cameraTitle)
            Divider().padding(.leading, 12)
            detailRow("触发时间", Self.fullTimeFormatter.string(from: liveEvent.timestamp))
            Divider().padding(.leading, 12)
            detailRow("画面变动", "\(liveEvent.intensityPercent)%")
            if clipURL != nil, let secs = liveEvent.clipDurationSeconds {
                Divider().padding(.leading, 12)
                detailRow("自动录像", "已录 \(secs) 秒（MP4 原画）")
            }
        }
        .elevatedCard(cornerRadius: 14, shadowRadius: 4)
    }

    private func eventActionStack(liveEvent: CameraMotionEvent, image: UIImage?, clipURL: URL?) -> some View {
        VStack(spacing: 10) {
            if let clipURL {
                Button {
                    Haptics.selection()
                    activeModal = .playClip(clipURL)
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
                    .foregroundStyle(clipURL == nil ? .white : C.barAccent)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(
                        clipURL == nil ? C.bar : C.barAccent.opacity(0.14),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
            }
            .buttonStyle(TactilePressButtonStyle())

            if clipURL != nil || image != nil {
                HStack(spacing: 10) {
                    Button {
                        Haptics.selection()
                        if let clipURL {
                            activeModal = .share([clipURL])
                        } else if let image {
                            activeModal = .share([image])
                        }
                    } label: {
                        Label(clipURL != nil ? "分享录像" : "分享图片", systemImage: "square.and.arrow.up")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(C.text)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .elevatedCard(cornerRadius: 12, shadowRadius: 3)
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.97))

                    if let image {
                        Button {
                            Haptics.selection()
                            onReportEvent(image, liveEvent.timestamp)
                        } label: {
                            Label("带图报异常", systemImage: "exclamationmark.triangle.fill")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(C.partialText)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 11)
                                .elevatedCard(cornerRadius: 12, shadowRadius: 3)
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.97))
                    }
                }
            }

            if let clipURL {
                Button {
                    guard !savingClip else { return }
                    savingClip = true
                    Haptics.selection()
                    CameraMP4Recorder.saveMP4ToPhotoLibraryDetailed(clipURL) { result in
                        savingClip = false
                        switch result {
                        case .saved:
                            Haptics.success()
                            showToast("录像已保存到手机相册", isError: false)
                        case .permissionDenied:
                            Haptics.warning()
                            showToast("无相册权限，请点上方「分享录像」保存", isError: true)
                        case .failed(let msg):
                            Haptics.error()
                            showToast("保存失败：\(msg)", isError: true)
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        if savingClip { ProgressView().scaleEffect(0.75) }
                        else { Image(systemName: "square.and.arrow.down") }
                        Text(savingClip ? "正在保存…" : "保存该段录像到相册")
                    }
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(C.sub)
                    .frame(minHeight: 40)
                }
                .buttonStyle(.plain)
                .disabled(savingClip)
            }
        }
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(C.sub)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 6)
            Text(value)
                .font(.subheadline.weight(.medium).monospacedDigit())
                .foregroundStyle(C.text)
                .multilineTextAlignment(.trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
}

// MARK: - 6. 轻量原生 RTSP 实流可播探测引擎（DESCRIBE → SETUP → PLAY → 首包视频 RTP → TEARDOWN）

enum RTSPProbeOutcome: Equatable {
    /// Confirmed live video stream delivering real RTP video packets over TCP.
    case online
    /// Server rejected stream (404/410/454/500/502/503/504), refused connection, or sent 0 video packets.
    case offline
    /// Transient busy (453/429), local network unavailable, auth required without credentials, or cancelled.
    case inconclusive
}

/// Zero-decoder lightweight RTSP prober using `Network.framework` (`NWConnection`).
/// Verifies real camera playability instead of trusting Hikvision ISC's `getCameraPreview.do` URL generation
/// (which returns signed `rtsp://.../openUrl/...` URLs even for physically powered-off / disconnected cameras).
enum RTSPStreamProber {
    struct ParsedResponse: Equatable {
        let statusCode: Int
        let headers: [String: String]
        let body: String
    }

    private enum ProbeIOError: Error {
        case timeout
        case refused
        case localNetworkBlocked
        case eof
        case closed
        case bufferOverflow
        case failed
    }

    /// Lightweight zero-video-bandwidth RTSP `DESCRIBE` probe (no `SETUP`/`PLAY` stream opened so plant NVRs
    /// and 4G uplinks are never saturated, and live camera playback stays instant).
    /// Returns `.online` on 200 OK with media SDP, `.offline` on explicit server offline codes or TCP RST refused,
    /// and `.inconclusive` on transient network/timeout/privacy-denied responses.
    static func probe(url: URL, overallTimeout: TimeInterval = 3.8) async -> RTSPProbeOutcome {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "rtsp" || scheme == "rtsps",
              let host = url.host, !host.isEmpty else {
            return .offline
        }
        let overallDeadline = Date().addingTimeInterval(overallTimeout)
        var currentURL = url
        let originalUser = url.user
        let originalPassword = url.password

        for _ in 0...1 {
            if Task.isCancelled { return .inconclusive }
            if Date() >= overallDeadline { return .inconclusive }
            switch await probeSingleHop(
                url: currentURL,
                fallbackUser: originalUser,
                fallbackPassword: originalPassword,
                overallDeadline: overallDeadline
            ) {
            case .outcome(let result):
                return result
            case .redirect(let nextURL):
                currentURL = nextURL
                continue
            }
        }
        return .inconclusive
    }

    private enum HopResult {
        case outcome(RTSPProbeOutcome)
        case redirect(URL)
    }

    private static func probeSingleHop(
        url: URL,
        fallbackUser: String?,
        fallbackPassword: String?,
        overallDeadline: Date
    ) async -> HopResult {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "rtsp" || scheme == "rtsps",
              let rawHost = url.host, !rawHost.isEmpty else {
            return .outcome(.offline)
        }
        // Strip IPv6 bracket notation ("[::1]" -> "::1") for NWEndpoint.Host
        let host: String = {
            if rawHost.hasPrefix("[") && rawHost.hasSuffix("]") && rawHost.count > 2 {
                return String(rawHost.dropFirst().dropLast())
            }
            return rawHost
        }()
        let isTLS = (scheme == "rtsps")
        let portNum = url.port ?? (isTLS ? 322 : 554)
        guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: portNum)) else {
            return .outcome(.offline)
        }
        let user = url.user ?? fallbackUser
        let password = url.password ?? fallbackPassword
        let cleanURI = cleanRequestURI(from: url)

        let client = AsyncTCPClient(host: host, port: port, isTLS: isTLS)
        var cseq = 1
        var lastWWWAuth: String? = nil
        var digestNC = 0

        func nextAuthHeader(method: String, uri: String, www: String? = nil) -> String? {
            let challenge = www ?? lastWWWAuth
            guard let challenge, let user, !user.isEmpty else { return nil }
            if www != nil {
                lastWWWAuth = www
                digestNC = 0
            }
            digestNC += 1
            return buildAuthorizationHeader(
                wwwAuthenticate: challenge,
                method: method,
                uri: uri,
                user: user,
                password: password ?? "",
                nonceCount: digestNC
            )
        }

        func finish(_ outcome: RTSPProbeOutcome) -> HopResult {
            client.cancel()
            return .outcome(outcome)
        }

        do {
            // 1. TCP/TLS connect (收紧至 <= 2.0s 且绝不越界 overallDeadline)
            let remainingForConnect = overallDeadline.timeIntervalSinceNow
            guard remainingForConnect > 0.15 else { return finish(.inconclusive) }
            let connectTimeout = min(2.0, remainingForConnect)
            try await client.connect(timeout: connectTimeout)

            // 2. DESCRIBE only (with optional 301/302 redirect & 401 Basic/Digest auth retry).
            // Never sends SETUP/PLAY so zero video stream bandwidth or NVR session slots are consumed.
            var describeResp: ParsedResponse?
            var authHeader: String? = nil
            for attempt in 0..<2 {
                let req = buildRequest(
                    method: "DESCRIBE",
                    uri: cleanURI,
                    cseq: cseq,
                    extraHeaders: ["Accept": "application/sdp"],
                    authorization: authHeader
                )
                cseq += 1
                try await client.send(Data(req.utf8), deadline: min(overallDeadline, Date().addingTimeInterval(1.2)))
                let (resp, _) = try await readRTSPResponse(
                    client: client,
                    deadline: min(overallDeadline, Date().addingTimeInterval(2.2)),
                    videoRTPChannel: nil
                )
                if resp.statusCode == 301 || resp.statusCode == 302 {
                    if let loc = resp.headers["location"],
                       let next = URL(string: loc, relativeTo: url)?.absoluteURL {
                        client.cancel()
                        return .redirect(next)
                    }
                    return finish(.inconclusive)
                }
                if resp.statusCode == 401 && attempt == 0,
                   let www = resp.headers["www-authenticate"],
                   let built = nextAuthHeader(method: "DESCRIBE", uri: cleanURI, www: www) {
                    authHeader = built
                    continue
                }
                describeResp = resp
                break
            }

            guard let describeResp else { return finish(.inconclusive) }
            if describeResp.statusCode == 200 {
                let sdpLow = describeResp.body.lowercased()
                let hasMedia = sdpLow.contains("m=video") || sdpLow.contains("m=")
                return finish(hasMedia ? .online : .inconclusive)
            }
            // 仅在明确的通道/设备不可达状态码（404/410/454/462）判定离线；
            // 500/502/503/504 多为海康 ISC/NVR 并发过载抖动，归为 .inconclusive 避免误标 24h 离线！
            if [404, 410, 454, 462].contains(describeResp.statusCode) {
                return finish(.offline)
            }
            return finish(.inconclusive)
        } catch ProbeIOError.refused {
            return finish(.offline)
        } catch {
            return finish(.inconclusive)
        }
    }

    // MARK: Pure RFC 2326 / SDP / Digest Helpers (Unit-Tested)

    static func cleanRequestURI(from url: URL) -> String {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        comps.user = nil
        comps.password = nil
        return comps.string ?? url.absoluteString
    }

    private static func buildRequest(
        method: String,
        uri: String,
        cseq: Int,
        extraHeaders: [String: String],
        authorization: String?
    ) -> String {
        var req = "\(method) \(uri) RTSP/1.0\r\nCSeq: \(cseq)\r\nUser-Agent: LibVLC/3.0.21 (LIVE555 Streaming Media v2016.11.28)\r\n"
        for (k, v) in extraHeaders {
            req += "\(k): \(v)\r\n"
        }
        if let authorization, !authorization.isEmpty {
            req += "Authorization: \(authorization)\r\n"
        }
        req += "\r\n"
        return req
    }

    static func consumeNextResponse(
        from buffer: inout Data,
        videoRTPChannel: UInt8? = nil
    ) -> (response: ParsedResponse, sawVideoRTP: Bool)? {
        var sawVideoRTP = false
        guard let parsed = consumeNextResponseTrackingRTP(
            from: &buffer,
            videoRTPChannel: videoRTPChannel,
            sawVideoRTP: &sawVideoRTP
        ) else {
            return nil
        }
        return (parsed, sawVideoRTP)
    }

    private static func consumeNextResponseTrackingRTP(
        from buffer: inout Data,
        videoRTPChannel: UInt8?,
        sawVideoRTP: inout Bool
    ) -> ParsedResponse? {
        while true {
            // Skip any interleaved RTP/RTCP binary frames preceding the RTSP response text
            while !buffer.isEmpty, buffer[buffer.startIndex] == 0x24 {
                guard buffer.count >= 4 else { return nil }
                let channel = buffer[buffer.startIndex + 1]
                let len = (Int(buffer[buffer.startIndex + 2]) << 8) | Int(buffer[buffer.startIndex + 3])
                guard buffer.count >= 4 + len else { return nil }
                if let expected = videoRTPChannel, channel == expected, len >= 12 {
                    sawVideoRTP = true
                }
                buffer.removeFirst(4 + len)
            }
            guard !buffer.isEmpty else { return nil }

            let crlfSep = Data([0x0D, 0x0A, 0x0D, 0x0A])
            let lfSep = Data([0x0A, 0x0A])
            let crlfRange = buffer.range(of: crlfSep)
            let lfRange = buffer.range(of: lfSep)
            let headerEndRange: Range<Data.Index>
            switch (crlfRange, lfRange) {
            case let (r1?, r2?):
                headerEndRange = r1.lowerBound <= r2.lowerBound ? r1 : r2
            case let (r1?, nil):
                headerEndRange = r1
            case let (nil, r2?):
                headerEndRange = r2
            case (nil, nil):
                return nil
            }

            let headerData = buffer[buffer.startIndex..<headerEndRange.lowerBound]
            guard let headerString = String(data: headerData, encoding: .utf8)
                ?? String(data: headerData, encoding: .isoLatin1) else {
                return nil
            }
            let lines = headerString
                .replacingOccurrences(of: "\r\n", with: "\n")
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map(String.init)
            guard let statusLine = lines.first else { return nil }

            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                if let colon = line.firstIndex(of: ":") {
                    let key = line[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !key.isEmpty {
                        // Prefer Digest over Basic when camera sends multiple WWW-Authenticate headers
                        if key == "www-authenticate", let existing = headers[key],
                           existing.lowercased().hasPrefix("digest "),
                           !val.lowercased().hasPrefix("digest ") {
                            continue
                        }
                        headers[key] = val
                    }
                }
            }
            let rawContentLength = Int(headers["content-length"] ?? "") ?? 0
            // 防恶意/异常超大 Content-Length 导致 Int 加法溢出崩溃
            guard rawContentLength >= 0, rawContentLength <= 1_048_576 else {
                buffer.removeAll(keepingCapacity: false)
                return nil
            }
            let contentLength = rawContentLength
            let bodyStart = headerEndRange.upperBound
            let headerBytes = buffer.distance(from: buffer.startIndex, to: bodyStart)
            let totalNeeded = headerBytes + contentLength
            guard buffer.count >= totalNeeded else { return nil }

            let statusParts = statusLine.split(separator: " ")
            guard statusParts.count >= 2,
                  statusParts[0].uppercased().hasPrefix("RTSP/"),
                  let statusCode = Int(statusParts[1]) else {
                // Skip non-RTSP prefix or server-initiated async request (including its Content-Length body)
                buffer.removeFirst(totalNeeded)
                continue
            }

            let body: String
            if contentLength > 0 {
                let bodyEnd = buffer.index(bodyStart, offsetBy: contentLength)
                let bodyData = buffer[bodyStart..<bodyEnd]
                body = String(data: bodyData, encoding: .utf8)
                    ?? String(data: bodyData, encoding: .isoLatin1) ?? ""
            } else {
                body = ""
            }
            buffer.removeFirst(totalNeeded)
            return ParsedResponse(statusCode: statusCode, headers: headers, body: body)
        }
    }

    private static let rtspPrefix = Data("RTSP/".utf8)

    static func consumeInterleavedPacket(from buffer: inout Data) -> (channel: UInt8, payloadLength: Int)? {
        while !buffer.isEmpty {
            let first = buffer[buffer.startIndex]
            if first == 0x24 {
                guard buffer.count >= 4 else { return nil }
                let channel = buffer[buffer.startIndex + 1]
                let len = (Int(buffer[buffer.startIndex + 2]) << 8) | Int(buffer[buffer.startIndex + 3])
                guard buffer.count >= 4 + len else { return nil }
                buffer.removeFirst(4 + len)
                return (channel, len)
            }
            // Server may send an asynchronous RTSP response/message; require actual "RTSP/" prefix so stray 'R' bytes never stall
            if buffer.count >= 5, buffer.prefix(5) == rtspPrefix {
                if consumeNextResponse(from: &buffer) != nil { continue }
                return nil
            }
            // Skip stray non-frame byte until next '$' (0x24)
            if let dollarIdx = buffer.firstIndex(of: 0x24) {
                buffer.removeSubrange(buffer.startIndex..<dollarIdx)
            } else {
                buffer.removeAll(keepingCapacity: true)
                return nil
            }
        }
        return nil
    }

    static func extractVideoTrackControl(fromSDP sdp: String, baseURL: URL) -> (hasVideo: Bool, trackURL: URL) {
        let lines = sdp
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        var hasVideo = false
        var inVideoSection = false
        var sawAnyMedia = false
        var videoControl: String? = nil
        var sessionControl: String? = nil

        for line in lines {
            let low = line.lowercased()
            if low.hasPrefix("m=") {
                sawAnyMedia = true
                inVideoSection = low.hasPrefix("m=video")
                if inVideoSection { hasVideo = true }
            } else if low.hasPrefix("a=control:") {
                let ctrl = String(line.dropFirst("a=control:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if inVideoSection && videoControl == nil {
                    videoControl = ctrl
                } else if !sawAnyMedia && sessionControl == nil {
                    sessionControl = ctrl
                }
            }
        }
        let chosen = videoControl ?? sessionControl ?? ""
        return (hasVideo, resolveControlURL(chosen, baseURL: baseURL))
    }

    private static func resolveControlURL(_ control: String, baseURL: URL) -> URL {
        let trimmed = control.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "*" else { return baseURL }
        let low = trimmed.lowercased()
        if low.hasPrefix("rtsp://") || low.hasPrefix("rtsps://") {
            return URL(string: trimmed) ?? baseURL
        }
        let parts = trimmed.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let pathPart = String(parts[0])
        let queryPart = parts.count > 1 ? String(parts[1]) : nil
        if pathPart.hasPrefix("/") {
            var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
            comps?.path = pathPart
            comps?.percentEncodedQuery = queryPart
            return comps?.url ?? baseURL
        }
        guard var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return baseURL
        }
        var path = comps.path
        if !path.hasSuffix("/") { path += "/" }
        comps.path = path + pathPart
        if let queryPart { comps.percentEncodedQuery = queryPart }
        return comps.url ?? baseURL
    }

    static func parseSessionID(from header: String?) -> String? {
        guard let header else { return nil }
        let id = header.split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return id.isEmpty ? nil : id
    }

    private static let interleavedChannelRegex = try? NSRegularExpression(
        pattern: #"interleaved\s*=\s*(\d+)"#,
        options: .caseInsensitive
    )

    static func parseInterleavedRTPChannel(from transportHeader: String?) -> UInt8 {
        guard let transportHeader else { return 0 }
        if let regex = interleavedChannelRegex,
           let match = regex.firstMatch(in: transportHeader, range: NSRange(transportHeader.startIndex..., in: transportHeader)),
           let range = Range(match.range(at: 1), in: transportHeader),
           let num = UInt8(transportHeader[range]) {
            return num
        }
        return 0
    }

    private static let digestRealmRegex = try? NSRegularExpression(
        pattern: #"(?:^|[,\s])realm\s*=\s*(?:"([^"]*)"|([^,\s]+))"#, options: .caseInsensitive
    )
    private static let digestNonceRegex = try? NSRegularExpression(
        pattern: #"(?:^|[,\s])nonce\s*=\s*(?:"([^"]*)"|([^,\s]+))"#, options: .caseInsensitive
    )
    private static let digestQopRegex = try? NSRegularExpression(
        pattern: #"(?:^|[,\s])qop\s*=\s*(?:"([^"]*)"|([^,\s]+))"#, options: .caseInsensitive
    )
    private static let digestOpaqueRegex = try? NSRegularExpression(
        pattern: #"(?:^|[,\s])opaque\s*=\s*(?:"([^"]*)"|([^,\s]+))"#, options: .caseInsensitive
    )

    static func buildAuthorizationHeader(
        wwwAuthenticate: String,
        method: String,
        uri: String,
        user: String,
        password: String,
        nonceCount: Int = 1
    ) -> String? {
        let trimmed = wwwAuthenticate.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("digest ") {
            func matchRegex(_ regex: NSRegularExpression?) -> String? {
                guard let regex,
                      let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)) else {
                    return nil
                }
                for idx in 1...2 {
                    if let r = Range(match.range(at: idx), in: trimmed) {
                        return String(trimmed[r])
                    }
                }
                return nil
            }
            guard let realm = matchRegex(digestRealmRegex), let nonce = matchRegex(digestNonceRegex) else { return nil }
            let ha1 = md5Hex("\(user):\(realm):\(password)")
            let ha2 = md5Hex("\(method):\(uri)")
            let opaquePart = matchRegex(digestOpaqueRegex).map { #", opaque="\#($0)""# } ?? ""
            let qopTokens = (matchRegex(digestQopRegex) ?? "")
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            if qopTokens.contains("auth") {
                let nc = String(format: "%08x", max(1, nonceCount))
                let cnonce = String(UUID().uuidString.prefix(12)).lowercased()
                let resp = md5Hex("\(ha1):\(nonce):\(nc):\(cnonce):auth:\(ha2)")
                return #"Digest username="\#(user)", realm="\#(realm)", nonce="\#(nonce)", uri="\#(uri)", qop=auth, nc=\#(nc), cnonce="\#(cnonce)", response="\#(resp)""# + opaquePart
            } else {
                let resp = md5Hex("\(ha1):\(nonce):\(ha2)")
                return #"Digest username="\#(user)", realm="\#(realm)", nonce="\#(nonce)", uri="\#(uri)", response="\#(resp)""# + opaquePart
            }
        }
        if trimmed.lowercased().hasPrefix("basic") {
            let token = Data("\(user):\(password)".utf8).base64EncodedString()
            return "Basic \(token)"
        }
        return nil
    }

    private static func md5Hex(_ text: String) -> String {
        let digest = Insecure.MD5.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func readRTSPResponse(
        client: AsyncTCPClient,
        deadline: Date,
        videoRTPChannel: UInt8?
    ) async throws -> (response: ParsedResponse, sawVideoRTP: Bool) {
        var sawAnyVideo = false
        while true {
            if let parsed = consumeNextResponseTrackingRTP(
                from: &client.buffer,
                videoRTPChannel: videoRTPChannel,
                sawVideoRTP: &sawAnyVideo
            ) {
                return (parsed, sawAnyVideo)
            }
            if client.buffer.count > 256 * 1024 {
                throw ProbeIOError.bufferOverflow
            }
            try await client.receiveMore(deadline: deadline)
        }
    }

    private final class AsyncTCPClient: @unchecked Sendable {
        /// 共享高优探测串行队列（避免每路建队列 + 杜绝 .utility 定时器合并延迟与取消优先级反转）
        private static let sharedQueue = DispatchQueue(label: "com.patrol.checkin.rtsp-probe", qos: .userInitiated)
        private let connection: NWConnection
        private var closed = false
        private var activeCancelHook: ((Error) -> Void)?
        var buffer = Data()

        init(host: String, port: NWEndpoint.Port, isTLS: Bool) {
            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.noDelay = true
            tcpOptions.connectionTimeout = 2
            tcpOptions.connectionDropTime = 3
            let params = NWParameters(tls: isTLS ? NWProtocolTLS.Options() : nil, tcp: tcpOptions)
            params.preferNoProxies = true
            params.expiredDNSBehavior = .allow
            params.serviceClass = .responsiveData
            self.connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: params)
        }

        private final class OnceFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func tryFire() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                guard !done else { return false }
                done = true
                return true
            }
        }

        private static func classify(_ error: NWError) -> Error {
            switch error {
            case .posix(let code):
                if code == .ECONNREFUSED { return ProbeIOError.refused }
                if code == .ENETDOWN || code == .EPERM {
                    return ProbeIOError.localNetworkBlocked
                }
            case .dns(let dnsErr):
                if dnsErr == -65570 { // kDNSServiceErr_PolicyDenied (iOS Local Network privacy denial)
                    return ProbeIOError.localNetworkBlocked
                }
            default:
                break
            }
            return ProbeIOError.failed
        }

        func connect(timeout: TimeInterval) async throws {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    Self.sharedQueue.async { [weak self] in
                        guard let self, !self.closed else {
                            cont.resume(throwing: ProbeIOError.closed)
                            return
                        }
                        let once = OnceFlag()
                        let timer = DispatchWorkItem { [weak self] in
                            guard once.tryFire() else { return }
                            self?.activeCancelHook = nil
                            self?.closeInternal()
                            cont.resume(throwing: ProbeIOError.timeout)
                        }
                        let finish: (Result<Void, Error>) -> Void = { [weak self] result in
                            guard once.tryFire() else { return }
                            timer.cancel()
                            self?.activeCancelHook = nil
                            switch result {
                            case .success:
                                // 建连成功后持续监测链路断流/失活，避免读写期 Wi-Fi↔5G 切换傻等超时
                                self?.installPostConnectMonitors()
                                cont.resume()
                            case .failure(let err):
                                self?.closeInternal()
                                cont.resume(throwing: err)
                            }
                        }
                        self.activeCancelHook = { err in
                            finish(.failure(err))
                        }
                        self.connection.stateUpdateHandler = { state in
                            switch state {
                            case .ready:
                                finish(.success(()))
                            case .failed(let nwErr):
                                finish(.failure(Self.classify(nwErr)))
                            case .waiting(let nwErr):
                                // 探测无需等待系统切换网络接口，任意 waiting 错误（EHOSTDOWN/ETIMEDOUT/DNS/TLS 等）立即快速失败
                                finish(.failure(Self.classify(nwErr)))
                            case .cancelled:
                                finish(.failure(CancellationError()))
                            default:
                                break
                            }
                        }
                        Self.sharedQueue.asyncAfter(deadline: .now() + max(0.2, timeout), execute: timer)
                        self.connection.start(queue: Self.sharedQueue)
                    }
                }
            } onCancel: {
                self.cancel()
            }
        }

        private func installPostConnectMonitors() {
            connection.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .failed(let nwErr), .waiting(let nwErr):
                    let hook = self.activeCancelHook
                    self.activeCancelHook = nil
                    self.closeInternal()
                    hook?(Self.classify(nwErr))
                case .cancelled:
                    let hook = self.activeCancelHook
                    self.activeCancelHook = nil
                    self.closeInternal()
                    hook?(CancellationError())
                default:
                    break
                }
            }
            connection.viabilityUpdateHandler = { [weak self] viable in
                guard let self, !viable else { return }
                let hook = self.activeCancelHook
                self.activeCancelHook = nil
                self.closeInternal()
                hook?(ProbeIOError.failed)
            }
        }

        func send(_ data: Data, deadline: Date) async throws {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { throw ProbeIOError.timeout }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    Self.sharedQueue.async { [weak self] in
                        guard let self, !self.closed else {
                            cont.resume(throwing: ProbeIOError.closed)
                            return
                        }
                        let once = OnceFlag()
                        let timer = DispatchWorkItem { [weak self] in
                            guard once.tryFire() else { return }
                            self?.activeCancelHook = nil
                            self?.closeInternal()
                            cont.resume(throwing: ProbeIOError.timeout)
                        }
                        let finish: (Result<Void, Error>) -> Void = { [weak self] result in
                            guard once.tryFire() else { return }
                            timer.cancel()
                            self?.activeCancelHook = nil
                            switch result {
                            case .success: cont.resume()
                            case .failure(let err):
                                self?.closeInternal()
                                cont.resume(throwing: err)
                            }
                        }
                        self.activeCancelHook = { err in finish(.failure(err)) }
                        Self.sharedQueue.asyncAfter(deadline: .now() + remaining, execute: timer)
                        self.connection.send(content: data, completion: .contentProcessed { error in
                            if let error {
                                finish(.failure(Self.classify(error)))
                            } else {
                                finish(.success(()))
                            }
                        })
                    }
                }
            } onCancel: {
                self.cancel()
            }
        }

        func receiveMore(deadline: Date) async throws {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { throw ProbeIOError.timeout }
            let chunk: Data = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
                    Self.sharedQueue.async { [weak self] in
                        guard let self, !self.closed else {
                            cont.resume(throwing: ProbeIOError.closed)
                            return
                        }
                        let once = OnceFlag()
                        let timer = DispatchWorkItem { [weak self] in
                            guard once.tryFire() else { return }
                            self?.activeCancelHook = nil
                            self?.closeInternal()
                            cont.resume(throwing: ProbeIOError.timeout)
                        }
                        let finish: (Result<Data, Error>) -> Void = { [weak self] result in
                            guard once.tryFire() else { return }
                            timer.cancel()
                            self?.activeCancelHook = nil
                            switch result {
                            case .success(let data): cont.resume(returning: data)
                            case .failure(let err):
                                self?.closeInternal()
                                cont.resume(throwing: err)
                            }
                        }
                        self.activeCancelHook = { err in finish(.failure(err)) }
                        Self.sharedQueue.asyncAfter(deadline: .now() + remaining, execute: timer)
                        self.connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, isComplete, error in
                            if let data, !data.isEmpty {
                                finish(.success(data))
                            } else if let error {
                                finish(.failure(Self.classify(error)))
                            } else if isComplete {
                                finish(.failure(ProbeIOError.eof))
                            } else {
                                finish(.failure(ProbeIOError.eof))
                            }
                        }
                    }
                }
            } onCancel: {
                self.cancel()
            }
            buffer.append(chunk)
        }

        private func closeInternal() {
            guard !closed else { return }
            closed = true
            connection.stateUpdateHandler = nil
            connection.viabilityUpdateHandler = nil
            connection.forceCancel()
        }

        func cancel() {
            // 同步发 RST 立即中断底层 socket，不等待 FIN/ACK 或排队延迟
            connection.forceCancel()
            Self.sharedQueue.async {
                let hook = self.activeCancelHook
                self.activeCancelHook = nil
                self.closeInternal()
                hook?(CancellationError())
            }
        }

        deinit {
            connection.stateUpdateHandler = nil
            connection.viabilityUpdateHandler = nil
            connection.forceCancel()
        }
    }
}
