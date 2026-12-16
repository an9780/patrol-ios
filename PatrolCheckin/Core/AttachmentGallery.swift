import Combine
import CryptoKit
import ImageIO
import Photos
import QuickLook
import SwiftUI
import UIKit

// MARK: - 统一远程附件来源与模型

enum RemoteAttachmentSource: Hashable, Sendable {
    case taskMaterial(path: String)
    case workOrder(path: String, namespace: String)
    case knowledge(path: String)

    var rawPath: String {
        switch self {
        case .taskMaterial(let path): return path
        case .workOrder(let path, _): return path
        case .knowledge(let path): return path
        }
    }

    var cacheIdentity: String {
        switch self {
        case .taskMaterial(let path):
            let clean = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return "\(Net.server)|taskmaterial|\(clean)"
        case .workOrder(let path, let namespace):
            let clean = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if namespace.lowercased() == "taskmaterial" {
                return "\(Net.server)|taskmaterial|\(clean)"
            }
            return "\(Net.server)|workorder|\(namespace)|\(clean)"
        case .knowledge(let path):
            let clean = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return "\(Net.server)|knowledge|\(clean)"
        }
    }
}

struct RemoteAttachmentItem: Identifiable, Hashable, Sendable {
    let id: String
    let source: RemoteAttachmentSource
    let filename: String
    let subtitle: String
    let cacheKey: String

    private static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "bmp", "tif", "tiff"
    ]

    init(source: RemoteAttachmentSource, filename: String, subtitle: String = "", id: String? = nil) {
        self.source = source
        self.filename = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        self.subtitle = subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = Self.sha256Hex(source.cacheIdentity)
        self.cacheKey = key
        self.id = id ?? key
    }

    var fileExtension: String {
        Self.resolvedExtension(filename: filename, path: source.rawPath)
    }

    var isImage: Bool {
        Self.imageExtensions.contains(fileExtension)
    }

    var displayFilename: String {
        if !filename.isEmpty { return filename }
        let pathLeaf = (source.rawPath as NSString).lastPathComponent
        if !pathLeaf.isEmpty && pathLeaf != "/" { return pathLeaf }
        return fileExtension.isEmpty ? "附件" : "附件.\(fileExtension)"
    }

    var safeDiskFilename: String {
        let base = displayFilename
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let ext = fileExtension
        let cleaned = (base.isEmpty || base == "." || base == "..") ? "file" : base
        let existingExt = (cleaned as NSString).pathExtension.lowercased()
        let withExt = (existingExt.isEmpty && !ext.isEmpty) ? "\(cleaned).\(ext)" : cleaned
        if withExt.count <= 80 { return withExt }
        let suffix = ext.isEmpty ? "" : ".\(ext)"
        let prefixLen = max(12, 80 - suffix.count)
        return String(withExt.prefix(prefixLen)) + suffix
    }

    static func resolvedExtension(filename: String, path: String) -> String {
        let stripQuery: (String) -> String = { raw in
            let cut = raw.split(separator: "?", maxSplits: 1).first.map(String.init) ?? raw
            return cut.split(separator: "#", maxSplits: 1).first.map(String.init) ?? cut
        }
        let rawPrimary = (stripQuery(filename) as NSString).pathExtension.lowercased()
        let rawFallback = (stripQuery(path) as NSString).pathExtension.lowercased()
        let chosen = rawPrimary.isEmpty ? rawFallback : rawPrimary
        let sanitized = chosen.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        return sanitized.count <= 8 ? sanitized : ""
    }

    static func isImageFile(filename: String, path: String) -> Bool {
        imageExtensions.contains(resolvedExtension(filename: filename, path: path))
    }

    /// 跨步骤/列表去重图片附件（保持原始展示顺序），避免同一张图在左右滑动时重复出现
    static func deduplicatedImages(from items: [RemoteAttachmentItem]) -> [RemoteAttachmentItem] {
        var seen = Set<String>()
        var out: [RemoteAttachmentItem] = []
        out.reserveCapacity(items.count)
        for item in items where item.isImage {
            if seen.insert(item.cacheKey).inserted {
                out.append(item)
            }
        }
        return out
    }

    nonisolated static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

struct AttachmentGallerySession: Identifiable {
    let id = UUID()
    let items: [RemoteAttachmentItem]
    let initialIndex: Int

    static func make(items: [RemoteAttachmentItem], tapped: RemoteAttachmentItem) -> AttachmentGallerySession? {
        let unique = RemoteAttachmentItem.deduplicatedImages(from: items)
        guard !unique.isEmpty else { return nil }
        let index = unique.firstIndex(where: { $0.cacheKey == tapped.cacheKey }) ?? 0
        return AttachmentGallerySession(items: unique, initialIndex: index)
    }
}

struct AttachmentPhotoMetadata: Equatable, Sendable {
    let filename: String
    let pixelWidth: Int?
    let pixelHeight: Int?
    let byteSize: Int?
    let isCachedLocally: Bool
    let formatLabel: String
    let captureDateText: String?

    var resolutionText: String? {
        guard let w = pixelWidth, let h = pixelHeight, w > 0, h > 0 else { return nil }
        return "\(w)×\(h)"
    }

    var byteSizeText: String? {
        guard let byteSize, byteSize > 0 else { return nil }
        return UploadPhotoDraft.formattedByteSize(byteSize)
    }

    var compactSummary: String {
        var parts: [String] = []
        if let res = resolutionText { parts.append(res) }
        if let sz = byteSizeText { parts.append(sz) }
        parts.append(isCachedLocally ? "已缓存" : "云端加载")
        return parts.joined(separator: " · ")
    }
}

// MARK: - 全局双层附件缓存 + 并发预加载调度器（内存 NSCache + 持久化磁盘 LRU）

private final class DownloadWaiterReleaseFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var released = false

    func claimOnce() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if released { return false }
        released = true
        return true
    }
}

private final class URLTaskRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [String: (token: UUID, task: URLSessionTask)] = [:]

    func set(_ task: URLSessionTask, forKey key: String, token: UUID) {
        lock.lock()
        tasks[key] = (token: token, task: task)
        lock.unlock()
    }

    func get(forKey key: String) -> URLSessionTask? {
        lock.lock()
        let task = tasks[key]?.task
        lock.unlock()
        return task
    }

    func remove(forKey key: String, token: UUID? = nil) -> URLSessionTask? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = tasks[key] else { return nil }
        if let token, entry.token != token { return nil }
        tasks.removeValue(forKey: key)
        return entry.task
    }

    func removeAll() -> [URLSessionTask] {
        lock.lock()
        let all = tasks.values.map(\.task)
        tasks.removeAll()
        lock.unlock()
        return all
    }
}

@MainActor
final class AttachmentMediaCache: ObservableObject {
    static let shared = AttachmentMediaCache()
    nonisolated static let diskFolderName = "PatrolAttachmentCache"
    nonisolated private static let thumbSubdirName = "_thumbs"

    /// 按 key 精准推送的下载进度流，彻底避免全局 @Published 字典每 4% 触发全屏无关列表重绘
    let progressDidChange = PassthroughSubject<(key: String, ratio: Double?), Never>()
    /// 流式渐进解码（EXIF 首包 64KB 缩略图 / Progressive JPEG 扫描帧）按 key 精准推送
    let progressivePreviewDidChange = PassthroughSubject<(key: String, image: UIImage), Never>()
    /// 最终缩略图就绪按 key 广播，确保同图多处渲染瓦片即时清除渐进预览转圈
    let thumbnailDidLoad = PassthroughSubject<(key: String, image: UIImage), Never>()
    private(set) var progressByKey: [String: Double] = [:]

    private final class InFlightDownloadEntry {
        let token: UUID
        let task: Task<URL, Error>
        var waiters: [UUID: (priority: Float, continuation: CheckedContinuation<URL, Error>)] = [:]
        var isFinished = false

        init(token: UUID, task: Task<URL, Error>) {
            self.token = token
            self.task = task
        }
    }

    private struct QueuedDownloadWaiter {
        let id: UUID
        let key: String
        var priority: Float
        /// 返回值：true 表示正常占用了后台并发槽，false 表示已被高优提权直通（释放时绝不扣减 activeBackgroundDownloads）
        let continuation: CheckedContinuation<Bool, Error>
    }

    private let cacheDirectory: URL
    private let thumbDirectory: URL
    private let maxDiskBytes: Int64
    private let thumbCache = NSCache<NSString, UIImage>()
    private let previewCache = NSCache<NSString, UIImage>()
    private let fullCache = NSCache<NSString, UIImage>()

    /// 有界并发解码队列，防止 9~20 张热缓存同屏解码打满 Swift 全局协作线程池
    nonisolated private static let decodeQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.patrol.checkin.imageDecode"
        q.maxConcurrentOperationCount = 4
        q.qualityOfService = .userInitiated
        return q
    }()

    private var cacheGeneration: UInt64 = 0
    private var inFlightEntries: [String: InFlightDownloadEntry] = [:]
    private var desiredPriorityByKey: [String: Float] = [:]
    private var lastPublishedProgress: [String: Double] = [:]
    private var lastTouchByKey: [String: Date] = [:]
    private var pinnedFolderRefCounts: [String: Int] = [:]
    private static let pinnedFoldersDefaultsKey = "com.patrol.checkin.attachmentPinnedFolders.v1"
    private let persistsPinnedFolders: Bool
    private var cachedFileSizes: [String: Int64] = [:]
    private var prewarmTasks: [String: (id: UUID, task: Task<Void, Never>)] = [:]

    /// 跨线程同步保护的 URLSessionTask 映射（零 @MainActor 竞态，同时兼容 DownloadTask 与流式 DataTask）
    nonisolated private let urlTasks = URLTaskRegistry()

    /// 并发解码去重（避免缩略图宫格与预加载对同一张图重复 ImageIO 解码）
    private var inFlightThumbDecodes: [String: Task<UIImage?, Never>] = [:]
    private var inFlightFullDecodes: [String: Task<UIImage, Error>] = [:]

    /// 分级并发下载闸门：高优大图直通不阻塞；可见九宫格最高 6 路（与 6 连接池对齐，高优活跃时仍保留 4 路绝不饿死/死锁）；离屏低优预取最多 2 路
    private let maxConcurrentVisibleDownloads = 6
    private let maxConcurrentLowPrefetchDownloads = 2
    private var activeBackgroundDownloads = 0
    private var activeHighPriorityDownloads = 0
    private var backgroundDownloadWaiters: [QueuedDownloadWaiter] = []
    private var graceCancelTasks: [String: Task<Void, Never>] = [:]
    private var pendingProgressiveDataByKey: [String: Data] = [:]
    private var progressiveDecodeRunningTokens: [String: UUID] = [:]
    nonisolated(unsafe) private var memoryWarningObserver: NSObjectProtocol?

    /// 供后台巡检判断是否正在下载用户可见照片（避免后台曲线巡检与图片下载争抢连接与带宽）
    var hasActiveUserDownload: Bool {
        activeHighPriorityDownloads > 0 || activeBackgroundDownloads > 0
    }

    private struct RunningPrefetchEntry {
        let id: UUID
        let decodeFull: Bool
        let task: Task<Void, Never>
    }

    private var prefetchQueue: [(item: RemoteAttachmentItem, priority: Float, decodeFull: Bool)] = []
    private var queuedPrefetchKeys: Set<String> = []
    private var runningPrefetchTasks: [String: RunningPrefetchEntry] = [:]
    private let maxConcurrentPrefetches = 2
    private var nonRetryableFailedKeys: Set<String> = []
    private var pendingTrimTask: Task<Void, Never>?
    private var pendingClearTask: Task<Void, Never>?
    private var lastDiskTrimUptime: TimeInterval = 0

    init(cacheDirectory: URL? = nil, maxDiskBytes: Int64 = 180 * 1024 * 1024) {
        self.persistsPinnedFolders = (cacheDirectory == nil)
        if let cacheDirectory {
            self.cacheDirectory = cacheDirectory
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.cacheDirectory = caches.appendingPathComponent(Self.diskFolderName, isDirectory: true)
        }
        self.thumbDirectory = self.cacheDirectory.appendingPathComponent(Self.thumbSubdirName, isDirectory: true)
        self.maxDiskBytes = maxDiskBytes
        // 按设备物理内存自适应缩放 L1 缓存配额，防止 2–3GB iOS 15 旧机画廊大图 OOM 闪退
        let physicalGB = Double(ProcessInfo.processInfo.physicalMemory) / Double(1024 * 1024 * 1024)
        if physicalGB <= 3.2 {
            thumbCache.countLimit = 110
            thumbCache.totalCostLimit = 16 * 1024 * 1024
            previewCache.countLimit = 18
            previewCache.totalCostLimit = 4 * 1024 * 1024
            fullCache.countLimit = 4
            fullCache.totalCostLimit = 22 * 1024 * 1024
        } else if physicalGB <= 4.5 {
            thumbCache.countLimit = 180
            thumbCache.totalCostLimit = 24 * 1024 * 1024
            previewCache.countLimit = 32
            previewCache.totalCostLimit = 6 * 1024 * 1024
            fullCache.countLimit = 8
            fullCache.totalCostLimit = 46 * 1024 * 1024
        } else {
            thumbCache.countLimit = 260
            thumbCache.totalCostLimit = 36 * 1024 * 1024
            previewCache.countLimit = 48
            previewCache.totalCostLimit = 10 * 1024 * 1024
            fullCache.countLimit = 14
            fullCache.totalCostLimit = 84 * 1024 * 1024
        }
        if persistsPinnedFolders,
           let saved = UserDefaults.standard.stringArray(forKey: Self.pinnedFoldersDefaultsKey) {
            for prefix in saved where !prefix.isEmpty {
                pinnedFolderRefCounts[prefix] = max(1, pinnedFolderRefCounts[prefix] ?? 0)
            }
        }
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleMemoryPressure(isBackground: false)
            }
        }
    }

    deinit {
        if let obs = memoryWarningObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    /// 内存警告或退后台时立即释放大体积原图/渐进预览位图缓存，避免被 iOS Jetsam 杀进程
    func handleMemoryPressure(isBackground: Bool) {
        fullCache.removeAllObjects()
        previewCache.removeAllObjects()
        pendingProgressiveDataByKey.removeAll()
        if !isBackground {
            thumbCache.removeAllObjects()
        }
    }

    func diskFileURL(for item: RemoteAttachmentItem) -> URL {
        cacheDirectory
            .appendingPathComponent(String(item.cacheKey.prefix(24)), isDirectory: true)
            .appendingPathComponent(item.safeDiskFilename)
    }

    private func diskThumbURL(for item: RemoteAttachmentItem) -> URL {
        thumbDirectory.appendingPathComponent("\(String(item.cacheKey.prefix(24))).jpg")
    }

    func cachedFileURL(for item: RemoteAttachmentItem, touchAccess: Bool = false) -> URL? {
        let url = diskFileURL(for: item)
        guard FileManager.default.fileExists(atPath: url.path) else {
            cachedFileSizes.removeValue(forKey: item.cacheKey)
            return nil
        }
        if let knownSize = cachedFileSizes[item.cacheKey], knownSize > 0 {
            if touchAccess {
                touchAccessDateIfNeeded(of: url, forKey: item.cacheKey)
            }
            return url
        }
        let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        guard size > 0 else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        cachedFileSizes[item.cacheKey] = size
        if touchAccess {
            touchAccessDateIfNeeded(of: url, forKey: item.cacheKey)
        }
        return url
    }

    /// 零重复 stat() 获取已缓存文件字节数（供知识库文档行渲染使用）
    func cachedFileByteSize(for item: RemoteAttachmentItem) -> Int64? {
        if let cached = cachedFileSizes[item.cacheKey], cached > 0 {
            return cached
        }
        guard cachedFileURL(for: item) != nil else { return nil }
        return cachedFileSizes[item.cacheKey]
    }

    private func getURLTask(forKey key: String) -> URLSessionTask? {
        urlTasks.get(forKey: key)
    }

    private func removeURLTask(forKey key: String, token: UUID? = nil) -> URLSessionTask? {
        urlTasks.remove(forKey: key, token: token)
    }

    private func allowedBackgroundConcurrency(for priority: Float) -> Int {
        let isVisible = priority >= URLSessionTask.defaultPriority
        if isVisible {
            // 高优大图活跃时将缩略图宫格让渡至 1 路，确保 6 连接池主力全力服务用户当前点开的大图
            return activeHighPriorityDownloads > 0
                ? 1
                : maxConcurrentVisibleDownloads
        }
        // 低优离屏预取在高优大图活跃时彻底让路，其余时刻最多占 2 路
        return activeHighPriorityDownloads > 0 ? 0 : maxConcurrentLowPrefetchDownloads
    }

    private func acquireBackgroundDownloadSlot(forKey key: String, priority: Float) async throws -> Bool {
        if activeBackgroundDownloads < allowedBackgroundConcurrency(for: priority) {
            activeBackgroundDownloads += 1
            return true
        }
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Bool, Error>) in
                if Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                    return
                }
                if activeBackgroundDownloads < allowedBackgroundConcurrency(for: priority) {
                    activeBackgroundDownloads += 1
                    cont.resume(returning: true)
                    return
                }
                let entry = QueuedDownloadWaiter(id: waiterID, key: key, priority: priority, continuation: cont)
                if let insertIdx = backgroundDownloadWaiters.firstIndex(where: { $0.priority < priority }) {
                    backgroundDownloadWaiters.insert(entry, at: insertIdx)
                } else {
                    backgroundDownloadWaiters.append(entry)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let idx = self.backgroundDownloadWaiters.firstIndex(where: { $0.id == waiterID }) {
                    let removed = self.backgroundDownloadWaiters.remove(at: idx)
                    removed.continuation.resume(throwing: CancellationError())
                }
            }
        }
    }

    /// 彻底根除优先级反转死锁：
    /// 1) 高优请求（>=1.0）命中排队中的同 key 任务时，原位提权直通，不占后台槽；
    /// 2) 可见缩略图（如 0.88）命中先前 0.0 低优预取排队的同 key 任务时，立刻提升其排队优先级、前移队列并触发调度唤醒！
    private func promoteQueuedBackgroundWaiter(forKey key: String, to priority: Float = URLSessionTask.highPriority) {
        guard let idx = backgroundDownloadWaiters.firstIndex(where: { $0.key == key }) else { return }
        if priority >= URLSessionTask.highPriority {
            let promoted = backgroundDownloadWaiters.remove(at: idx)
            promoted.continuation.resume(returning: false)
            return
        }
        if priority > backgroundDownloadWaiters[idx].priority {
            var updated = backgroundDownloadWaiters.remove(at: idx)
            updated.priority = priority
            if let insertIdx = backgroundDownloadWaiters.firstIndex(where: { $0.priority < priority }) {
                backgroundDownloadWaiters.insert(updated, at: insertIdx)
            } else {
                backgroundDownloadWaiters.append(updated)
            }
            pumpBackgroundDownloadWaiters()
        }
    }

    private func releaseBackgroundDownloadSlot() {
        activeBackgroundDownloads = max(0, activeBackgroundDownloads - 1)
        pumpBackgroundDownloadWaiters()
    }

    private func pumpBackgroundDownloadWaiters() {
        var idx = 0
        while idx < backgroundDownloadWaiters.count {
            let candidate = backgroundDownloadWaiters[idx]
            let limit = allowedBackgroundConcurrency(for: candidate.priority)
            if activeBackgroundDownloads < limit {
                backgroundDownloadWaiters.remove(at: idx)
                activeBackgroundDownloads += 1
                candidate.continuation.resume(returning: true)
            } else {
                idx += 1
            }
        }
    }

    /// 点图瞬间抢跑预热大图（可追踪、可取消、15 秒自动超时保护，绝不产生永久泄漏高优计数的孤儿任务）
    func prewarmFullImage(for item: RemoteAttachmentItem) {
        let key = item.cacheKey
        if fullCache.object(forKey: key as NSString) != nil { return }
        if prewarmTasks[key] != nil { return }
        let prewarmID = UUID()
        let task = Task(priority: .userInitiated) { [weak self] in
            defer {
                if let self, self.prewarmTasks[key]?.id == prewarmID {
                    self.prewarmTasks.removeValue(forKey: key)
                }
            }
            guard let self else { return }
            _ = try? await self.loadFullImage(for: item, priority: URLSessionTask.highPriority)
        }
        prewarmTasks[key] = (id: prewarmID, task: task)
        // 15 秒安全超时，防止极端场景下预热任务长期占用高优计数
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard let self, self.prewarmTasks[key]?.id == prewarmID else { return }
            self.prewarmTasks.removeValue(forKey: key)?.task.cancel()
        }
    }

    func cancelPrewarm(forKey key: String) {
        if let entry = prewarmTasks.removeValue(forKey: key) {
            entry.task.cancel()
        }
    }

    func cachedProgressivePreview(for item: RemoteAttachmentItem) -> UIImage? {
        previewCache.object(forKey: item.cacheKey as NSString)
    }

    func cachedThumbnail(for item: RemoteAttachmentItem) -> UIImage? {
        if let thumb = thumbCache.object(forKey: item.cacheKey as NSString) {
            return thumb
        }
        return fullCache.object(forKey: item.cacheKey as NSString)
    }

    /// 严格仅读缩略图/渐进预览缓存，绝不回退全分辨率 fullCache，防止离屏页与胶片条锁死 15~30MB 全图位图
    func cachedThumbnailOnly(for item: RemoteAttachmentItem) -> UIImage? {
        thumbCache.object(forKey: item.cacheKey as NSString) ?? previewCache.object(forKey: item.cacheKey as NSString)
    }

    /// 供全屏画廊同步零等待读取缩略图占位（优先 L1，其次已收到的流式渐进预览，不再黑屏等待）
    func cachedPlaceholderImage(for item: RemoteAttachmentItem) -> UIImage? {
        cachedThumbnail(for: item) ?? previewCache.object(forKey: item.cacheKey as NSString)
    }

    func isNonRetryableFailure(for item: RemoteAttachmentItem) -> Bool {
        nonRetryableFailedKeys.contains(item.cacheKey)
    }

    func clearNonRetryableFailure(for item: RemoteAttachmentItem) {
        nonRetryableFailedKeys.remove(item.cacheKey)
    }

    func cachedFullImage(for item: RemoteAttachmentItem) -> UIImage? {
        fullCache.object(forKey: item.cacheKey as NSString)
    }

    func pinKey(_ cacheKey: String) {
        let prefix = String(cacheKey.prefix(24))
        let wasAbsent = pinnedFolderRefCounts[prefix] == nil
        pinnedFolderRefCounts[prefix, default: 0] += 1
        if wasAbsent && persistsPinnedFolders {
            persistPinnedFolders()
        }
    }

    func unpinKey(_ cacheKey: String) {
        let prefix = String(cacheKey.prefix(24))
        guard let count = pinnedFolderRefCounts[prefix] else { return }
        if count <= 1 {
            pinnedFolderRefCounts.removeValue(forKey: prefix)
            if persistsPinnedFolders { persistPinnedFolders() }
        } else {
            pinnedFolderRefCounts[prefix] = count - 1
        }
    }

    private func persistPinnedFolders() {
        let keys = Array(pinnedFolderRefCounts.keys).sorted()
        let defaultsKey = Self.pinnedFoldersDefaultsKey
        DefaultsCacheIO.queue.async {
            if keys.isEmpty {
                UserDefaults.standard.removeObject(forKey: defaultsKey)
            } else {
                UserDefaults.standard.set(keys, forKey: defaultsKey)
            }
        }
    }

    private var currentPinnedFolderNames: Set<String> {
        Set(pinnedFolderRefCounts.keys)
    }

    /// 零解码快速读取照片元信息（分辨率、文件大小、格式、EXIF 拍摄时间与本地缓存状态）
    func readPhotoMetadata(for item: RemoteAttachmentItem) async -> AttachmentPhotoMetadata {
        let fileURL = cachedFileURL(for: item)
        let fallbackSize = cachedFullImage(for: item)?.size
        let filename = item.displayFilename
        let ext = item.fileExtension.uppercased()
        let formatLabel = ext.isEmpty ? "图片" : ext
        guard let fileURL else {
            let w = fallbackSize.map { Int(round($0.width)) }
            let h = fallbackSize.map { Int(round($0.height)) }
            return AttachmentPhotoMetadata(
                filename: filename,
                pixelWidth: (w ?? 0) > 0 ? w : nil,
                pixelHeight: (h ?? 0) > 0 ? h : nil,
                byteSize: nil,
                isCachedLocally: false,
                formatLabel: formatLabel,
                captureDateText: nil
            )
        }
        return await Task.detached(priority: .utility) {
            let byteSize = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
            let opts: [CFString: Any] = [kCGImageSourceShouldCache: false]
            var pixelW: Int? = nil
            var pixelH: Int? = nil
            var captureText: String? = nil
            if let src = CGImageSourceCreateWithURL(fileURL as CFURL, opts as CFDictionary),
               let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
                let rawW = props[kCGImagePropertyPixelWidth] as? Int
                let rawH = props[kCGImagePropertyPixelHeight] as? Int
                let orient = props[kCGImagePropertyOrientation] as? Int ?? 1
                // Orientations 5...8 swap width & height visually
                if (5...8).contains(orient) {
                    pixelW = rawH
                    pixelH = rawW
                } else {
                    pixelW = rawW
                    pixelH = rawH
                }
                if let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
                   let dt = exif[kCGImagePropertyExifDateTimeOriginal] as? String {
                    let clean = dt.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.isEmpty {
                        // Convert "2026:12:14 10:20:30" -> "2026-12-14 10:20:30"
                        let parts = clean.split(separator: " ", maxSplits: 1)
                        if parts.count == 2 {
                            captureText = parts[0].replacingOccurrences(of: ":", with: "-") + " " + parts[1]
                        } else {
                            captureText = clean
                        }
                    }
                }
            }
            return AttachmentPhotoMetadata(
                filename: filename,
                pixelWidth: pixelW,
                pixelHeight: pixelH,
                byteSize: byteSize,
                isCachedLocally: true,
                formatLabel: formatLabel,
                captureDateText: captureText
            )
        }.value
    }

    /// 拷贝缓存文件到临时分享目录（避免分享弹窗期间 LRU 淘汰影响已传给系统的文件句柄）
    func stageTemporaryShareCopy(for item: RemoteAttachmentItem) async throws -> URL {
        pinKey(item.cacheKey)
        defer { unpinKey(item.cacheKey) }
        let sourceURL = try await fetchFile(for: item, priority: URLSessionTask.highPriority)
        let safeName = item.safeDiskFilename
        return try await Task.detached(priority: .userInitiated) {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("att-share-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let dest = dir.appendingPathComponent(safeName)
            try FileManager.default.copyItem(at: sourceURL, to: dest)
            return dest
        }.value
    }

    /// 供单元测试或外部写入后同步登记磁盘缓存
    func storeThumbnail(_ image: UIImage, forKey key: String) {
        thumbCache.setObject(image, forKey: key as NSString, cost: Self.imageMemoryCost(image))
        previewCache.removeObject(forKey: key as NSString)
        thumbnailDidLoad.send((key: key, image: image))
    }

    /// 下载或读取缓存文件（同路径请求合并 + 高优原位提权无死锁 + 6 路分级并发 + 流式图片渐进预览 + 宽限期复用避免重复 0% 重下）
    func fetchFile(
        for item: RemoteAttachmentItem,
        priority: Float = URLSessionTask.highPriority
    ) async throws -> URL {
        try Task.checkCancellation()
        if let cached = cachedFileURL(for: item, touchAccess: true) {
            return cached
        }
        let key = item.cacheKey
        // 若有待宽限取消的同 key 任务，立刻取消倒计时并无损接管已下载进度！
        if let pendingGrace = graceCancelTasks.removeValue(forKey: key) {
            pendingGrace.cancel()
        }
        let isHighPriority = priority >= URLSessionTask.highPriority
        let currentDesired = max(desiredPriorityByKey[key] ?? 0, priority)
        desiredPriorityByKey[key] = currentDesired

        let startGen = cacheGeneration
        if isHighPriority {
            activeHighPriorityDownloads += 1
        }
        let highReleaseFlag = DownloadWaiterReleaseFlag()
        let releaseHighPriority: @MainActor () -> Void = { [weak self] in
            guard isHighPriority, highReleaseFlag.claimOnce(), let self, self.cacheGeneration == startGen else { return }
            self.activeHighPriorityDownloads = max(0, self.activeHighPriorityDownloads - 1)
            self.pumpBackgroundDownloadWaiters()
        }
        defer { releaseHighPriority() }

        let entry: InFlightDownloadEntry
        if let existing = inFlightEntries[key], !existing.isFinished {
            // 无论高优大图（1.0）还是可见缩略图（0.88）命中低优排队中的同 key 任务，均原位提权并唤醒，彻底消除优先级反转
            promoteQueuedBackgroundWaiter(forKey: key, to: currentDesired)
            if let urlTask = getURLTask(forKey: key), currentDesired > urlTask.priority {
                urlTask.priority = currentDesired
            }
            entry = existing
        } else {
            let destination = diskFileURL(for: item)
            let token = UUID()
            let gen = cacheGeneration
            let enableStreamingPreview = item.isImage
            let createdTask = Task<URL, Error> { [weak self] in
                guard let self else { throw CancellationError() }
                return try await self.performAttachmentDownload(
                    item: item,
                    key: key,
                    destination: destination,
                    token: token,
                    gen: gen,
                    priority: priority,
                    isHighPriority: isHighPriority,
                    enableStreamingPreview: enableStreamingPreview
                )
            }
            let createdEntry = InFlightDownloadEntry(token: token, task: createdTask)
            inFlightEntries[key] = createdEntry
            recordProgress(0.02, forKey: key, token: token)
            Task { @MainActor [weak self] in
                do {
                    let url = try await createdTask.value
                    self?.resolveInFlightEntry(createdEntry, forKey: key, result: .success(url))
                } catch {
                    self?.resolveInFlightEntry(createdEntry, forKey: key, result: .failure(error))
                }
            }
            entry = createdEntry
        }

        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                if Task.isCancelled || entry.isFinished {
                    continuation.resume(throwing: CancellationError())
                    if !entry.isFinished {
                        self.reconcileAfterWaiterCancelled(entry: entry, key: key)
                    }
                    return
                }
                entry.waiters[waiterID] = (priority: priority, continuation: continuation)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                releaseHighPriority()
                guard let self else { return }
                guard let removed = entry.waiters.removeValue(forKey: waiterID) else { return }
                removed.continuation.resume(throwing: CancellationError())
                self.reconcileAfterWaiterCancelled(entry: entry, key: key)
            }
        }
    }

    private func scheduleCoalescedProgressiveDecode(
        key: String,
        token: UUID,
        gen: UInt64,
        data: Data
    ) {
        guard cacheGeneration == gen,
              inFlightEntries[key]?.token == token,
              thumbCache.object(forKey: key as NSString) == nil else { return }
        // 缩略图场景已成功拿到首包预览图时，不再重复做 1/4 全量扫描解码以免抢占 decodeQueue 槽位
        let isHighViewer = (desiredPriorityByKey[key] ?? 0) >= URLSessionTask.highPriority
        if !isHighViewer && previewCache.object(forKey: key as NSString) != nil {
            return
        }
        pendingProgressiveDataByKey[key] = data
        guard progressiveDecodeRunningTokens[key] != token else { return }
        progressiveDecodeRunningTokens[key] = token
        runNextProgressiveDecode(key: key, token: token, gen: gen)
    }

    private func runNextProgressiveDecode(key: String, token: UUID, gen: UInt64) {
        guard cacheGeneration == gen,
              inFlightEntries[key]?.token == token,
              progressiveDecodeRunningTokens[key] == token,
              thumbCache.object(forKey: key as NSString) == nil,
              let latestData = pendingProgressiveDataByKey.removeValue(forKey: key) else {
            if progressiveDecodeRunningTokens[key] == token {
                progressiveDecodeRunningTokens.removeValue(forKey: key)
            }
            if inFlightEntries[key]?.token == token {
                pendingProgressiveDataByKey.removeValue(forKey: key)
            }
            return
        }
        Self.decodeQueue.addOperation { [weak self] in
            let preview = autoreleasepool {
                Self.decodeProgressivePreview(from: latestData, maxPixelSize: 360)
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let preview,
                   self.cacheGeneration == gen,
                   self.inFlightEntries[key]?.token == token,
                   self.thumbCache.object(forKey: key as NSString) == nil {
                    self.previewCache.setObject(preview, forKey: key as NSString, cost: Self.imageMemoryCost(preview))
                    self.progressivePreviewDidChange.send((key: key, image: preview))
                }
                if self.progressiveDecodeRunningTokens[key] == token,
                   self.pendingProgressiveDataByKey[key] != nil {
                    self.runNextProgressiveDecode(key: key, token: token, gen: gen)
                } else if self.progressiveDecodeRunningTokens[key] == token {
                    self.progressiveDecodeRunningTokens.removeValue(forKey: key)
                }
            }
        }
    }

    private func performAttachmentDownload(
        item: RemoteAttachmentItem,
        key: String,
        destination: URL,
        token: UUID,
        gen: UInt64,
        priority: Float,
        isHighPriority: Bool,
        enableStreamingPreview: Bool
    ) async throws -> URL {
        let startPriority = max(priority, desiredPriorityByKey[key] ?? priority)
        let effectiveHighPriority = isHighPriority || startPriority >= URLSessionTask.highPriority
        var acquiredBgSlot = false
        if !effectiveHighPriority {
            acquiredBgSlot = try await acquireBackgroundDownloadSlot(forKey: key, priority: startPriority)
        }
        defer {
            if acquiredBgSlot && cacheGeneration == gen {
                releaseBackgroundDownloadSlot()
            }
        }
        try Task.checkCancellation()
        if let cachedNow = cachedFileURL(for: item, touchAccess: true) {
            finishDownload(forKey: key, token: token, succeeded: true)
            return cachedNow
        }
        let effectivePriority = desiredPriorityByKey[key] ?? priority
        let registry = urlTasks
        let progressiveCallback: (@Sendable (Data) -> Void)?
        if enableStreamingPreview {
            progressiveCallback = { [weak self] partialData in
                guard let owner = self else { return }
                Task { @MainActor in
                    owner.scheduleCoalescedProgressiveDecode(key: key, token: token, gen: gen, data: partialData)
                }
            }
        } else {
            progressiveCallback = nil
        }
        do {
            let url = try await Net.shared.downloadAttachmentToFile(
                source: item.source,
                destinationURL: destination,
                priority: effectivePriority,
                timeoutInterval: effectiveHighPriority ? 35 : 28,
                streamingPreview: enableStreamingPreview,
                onTaskCreated: { downloadTask in
                    registry.set(downloadTask, forKey: key, token: token)
                },
                onProgress: { [weak self] ratio in
                    guard let owner = self else { return }
                    Task { @MainActor in
                        guard owner.cacheGeneration == gen else { return }
                        owner.recordProgress(ratio, forKey: key, token: token)
                    }
                },
                onProgressiveData: progressiveCallback
            )
            if cacheGeneration == gen {
                nonRetryableFailedKeys.remove(key)
                finishDownload(forKey: key, token: token, succeeded: true)
            }
            return url
        } catch {
            if cacheGeneration == gen {
                if Self.isNonRetryableDownloadError(error) {
                    nonRetryableFailedKeys.insert(key)
                }
                finishDownload(forKey: key, token: token, succeeded: false)
            }
            throw error
        }
    }

    nonisolated private static func isNonRetryableDownloadError(_ error: Error) -> Bool {
        if case let APIError.network(.serverError(code)) = error {
            return code == 400 || code == 403 || code == 404 || code == 410
        }
        if case let APIError.message(msg) = error {
            return msg.contains("不存在") || msg.contains("404") || msg.contains("无权限") || msg.contains("附件地址无效")
        }
        return false
    }

    private func resolveInFlightEntry(_ entry: InFlightDownloadEntry, forKey key: String, result: Result<URL, Error>) {
        guard !entry.isFinished else { return }
        entry.isFinished = true
        graceCancelTasks.removeValue(forKey: key)?.cancel()
        pendingProgressiveDataByKey.removeValue(forKey: key)
        if inFlightEntries[key]?.token == entry.token {
            inFlightEntries.removeValue(forKey: key)
        }
        let waiters = entry.waiters
        entry.waiters.removeAll()
        for (_, waiter) in waiters {
            waiter.continuation.resume(with: result)
        }
    }

    private func reconcileAfterWaiterCancelled(entry: InFlightDownloadEntry, key: String) {
        guard !entry.isFinished, inFlightEntries[key]?.token == entry.token else { return }
        if entry.waiters.isEmpty {
            let progress = lastPublishedProgress[key] ?? 0
            desiredPriorityByKey[key] = URLSessionTask.lowPriority
            if let urlTask = getURLTask(forKey: key), urlTask.priority > URLSessionTask.lowPriority {
                urlTask.priority = URLSessionTask.lowPriority
            }
            // 若仍在排队等待槽位且已无任何调用方，立刻移除排队避免占位浪费
            if let queuedIdx = backgroundDownloadWaiters.firstIndex(where: { $0.key == key }) {
                let removed = backgroundDownloadWaiters.remove(at: queuedIdx)
                removed.continuation.resume(throwing: CancellationError())
            }
            // 零/极低进度（<=5%）的离屏下载立刻取消，瞬时释放并发槽位给当前屏幕可见照片！
            if progress <= 0.05 {
                cancelOrphanEntryNow(entry: entry, key: key)
                return
            }
            // 已超过 70% 即将落盘的保留续下入缓存；其余仅在池空闲时短宽限 1.2s（池忙时 0.35s 迅速让位）
            guard progress < 0.70 else { return }
            graceCancelTasks[key]?.cancel()
            let entryToken = entry.token
            let hasPressure = activeHighPriorityDownloads > 0 || !backgroundDownloadWaiters.isEmpty
            let graceNs: UInt64 = hasPressure ? 350_000_000 : 1_200_000_000
            graceCancelTasks[key] = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: graceNs)
                guard !Task.isCancelled, let self else { return }
                self.graceCancelTasks.removeValue(forKey: key)
                guard !entry.isFinished,
                      self.inFlightEntries[key]?.token == entryToken,
                      entry.waiters.isEmpty else { return }
                let latestProgress = self.lastPublishedProgress[key] ?? 0
                guard latestProgress < 0.70 else { return }
                self.cancelOrphanEntryNow(entry: entry, key: key)
            }
        } else {
            graceCancelTasks.removeValue(forKey: key)?.cancel()
            // 按剩余等待者动态重算任务优先级，避免旧页滑走后仍以 1.0 占满连接池
            let maxRemaining = entry.waiters.values.map(\.priority).max() ?? URLSessionTask.lowPriority
            desiredPriorityByKey[key] = maxRemaining
            if let urlTask = getURLTask(forKey: key) {
                urlTask.priority = maxRemaining
            }
        }
    }

    private func cancelOrphanEntryNow(entry: InFlightDownloadEntry, key: String) {
        let entryToken = entry.token
        graceCancelTasks.removeValue(forKey: key)?.cancel()
        if let urlTask = removeURLTask(forKey: key, token: entryToken) {
            urlTask.cancel()
        }
        entry.isFinished = true
        if inFlightEntries[key]?.token == entryToken {
            inFlightEntries.removeValue(forKey: key)
        }
        entry.task.cancel()
        desiredPriorityByKey.removeValue(forKey: key)
        lastPublishedProgress.removeValue(forKey: key)
        pendingProgressiveDataByKey.removeValue(forKey: key)
        if progressByKey.removeValue(forKey: key) != nil {
            progressDidChange.send((key: key, ratio: nil))
        }
    }

    nonisolated private static func runOnDecodeQueue<T>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            decodeQueue.addOperation {
                let result = autoreleasepool { work() }
                continuation.resume(returning: result)
            }
        }
    }

    /// 极速加载缩略图（L1 内存 -> 非阻塞磁盘存在性检查 -> L2 轻量缩略图盘缓存 2ms -> L3 原图盘缓存 ImageIO -> 6 路并发流式下载 + 异步写盘）
    func loadThumbnail(
        for item: RemoteAttachmentItem,
        maxPixelSize: CGFloat = 360,
        priority: Float = URLSessionTask.defaultPriority
    ) async -> UIImage? {
        let shouldPersistThumb = maxPixelSize >= 300
        if shouldPersistThumb {
            if let hit = cachedThumbnail(for: item) { return hit }
        } else {
            if let hit = thumbCache.object(forKey: item.cacheKey as NSString) { return hit }
        }
        let key = item.cacheKey
        let gen = cacheGeneration
        let thumbURL = diskThumbURL(for: item)

        if shouldPersistThumb, let existing = inFlightThumbDecodes[key] {
            return await existing.value
        }
        // 先脱离 decodeQueue 做微秒级 fileExists 探测：冷未命中时 0ms 直发 HTTP 下载，绝不被 4 槽解码队列队头阻塞！
        let thumbExistsOnDisk: Bool = await Task.detached(priority: .userInitiated) {
            FileManager.default.fileExists(atPath: thumbURL.path)
        }.value
        if Task.isCancelled { return nil }
        if thumbExistsOnDisk {
            let diskThumbHit: UIImage? = await Self.runOnDecodeQueue {
                if let decoded = Self.downsampleImage(at: thumbURL, maxPixelSize: maxPixelSize) {
                    return decoded
                }
                try? FileManager.default.removeItem(at: thumbURL)
                return nil
            }
            if let diskThumbHit, cacheGeneration == gen {
                touchAccessDateIfNeeded(of: thumbURL, forKey: "thumb|\(key)")
                if shouldPersistThumb {
                    thumbCache.setObject(diskThumbHit, forKey: key as NSString, cost: Self.imageMemoryCost(diskThumbHit))
                    previewCache.removeObject(forKey: key as NSString)
                    thumbnailDidLoad.send((key: key, image: diskThumbHit))
                }
                return diskThumbHit
            }
        }

        do {
            let fileURL = try await fetchFile(for: item, priority: priority)
            try Task.checkCancellation()
            if shouldPersistThumb, let hit = cachedThumbnail(for: item) { return hit }
            if !shouldPersistThumb, let hit = thumbCache.object(forKey: key as NSString) { return hit }
            if shouldPersistThumb, let existing = inFlightThumbDecodes[key] {
                return await existing.value
            }
            let decodeTask = Task<UIImage?, Never> {
                await Self.runOnDecodeQueue {
                    Self.downsampleImage(at: fileURL, maxPixelSize: maxPixelSize)
                }
            }
            if shouldPersistThumb {
                inFlightThumbDecodes[key] = decodeTask
            }
            defer {
                if shouldPersistThumb && inFlightThumbDecodes[key] == decodeTask {
                    inFlightThumbDecodes.removeValue(forKey: key)
                }
            }
            let decoded = await decodeTask.value
            if let decoded, cacheGeneration == gen {
                if shouldPersistThumb {
                    thumbCache.setObject(decoded, forKey: key as NSString, cost: Self.imageMemoryCost(decoded))
                    previewCache.removeObject(forKey: key as NSString)
                    thumbnailDidLoad.send((key: key, image: decoded))
                    // 异步持久化 360px 缩略图至磁盘，绝不阻塞 UI 关键路径出图（且避免 180px 胶片条污染 360px 缓存）
                    Task.detached(priority: .utility) {
                        Self.persistThumbnailToDisk(decoded, to: thumbURL)
                    }
                }
            } else if decoded == nil, cacheGeneration == gen {
                // 清理损坏的磁盘原图，确保下次重试可自愈
                Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: fileURL) }
                cachedFileSizes.removeValue(forKey: key)
            }
            return decoded
        } catch {
            return nil
        }
    }

    /// 极速加载全屏高清大图（L1 内存 -> L2 磁盘去重解码 -> 高优直通下载，1800px 兼顾 3x 锐利度与 2x 内存容量）
    func loadFullImage(
        for item: RemoteAttachmentItem,
        maxPixelSize: CGFloat = 1800,
        priority: Float = URLSessionTask.highPriority
    ) async throws -> UIImage {
        let key = item.cacheKey
        if let hit = fullCache.object(forKey: key as NSString) {
            return hit
        }
        let gen = cacheGeneration
        let fileURL = try await fetchFile(for: item, priority: priority)
        try Task.checkCancellation()
        if let hit = fullCache.object(forKey: key as NSString) {
            return hit
        }
        if let existing = inFlightFullDecodes[key] {
            return try await existing.value
        }
        let thumbURL = diskThumbURL(for: item)
        let decodeTask = Task<UIImage, Error> {
            let decoded = await Self.runOnDecodeQueue {
                autoreleasepool {
                    Self.downsampleImage(at: fileURL, maxPixelSize: maxPixelSize)
                        ?? Self.downsampleImage(at: fileURL, maxPixelSize: min(1200, maxPixelSize))
                }
            }
            guard let decoded else {
                Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: fileURL) }
                throw APIError.message("图片解码失败，请重试")
            }
            return decoded
        }
        inFlightFullDecodes[key] = decodeTask
        defer {
            if inFlightFullDecodes[key] == decodeTask {
                inFlightFullDecodes.removeValue(forKey: key)
            }
        }
        let decoded: UIImage
        do {
            decoded = try await decodeTask.value
        } catch {
            if cacheGeneration == gen {
                cachedFileSizes.removeValue(forKey: key)
            }
            throw error
        }
        if cacheGeneration == gen {
            fullCache.setObject(decoded, forKey: key as NSString, cost: Self.imageMemoryCost(decoded))
            previewCache.removeObject(forKey: key as NSString)
            if thumbCache.object(forKey: key as NSString) == nil {
                Task(priority: .utility) { [weak self] in
                    let small = await Self.runOnDecodeQueue {
                        let s = Self.downsampleImage(at: fileURL, maxPixelSize: 360)
                        if let s { Self.persistThumbnailToDisk(s, to: thumbURL) }
                        return s
                    }
                    guard let self, self.cacheGeneration == gen, let small else { return }
                    if self.thumbCache.object(forKey: key as NSString) == nil {
                        self.thumbCache.setObject(small, forKey: key as NSString, cost: Self.imageMemoryCost(small))
                        self.thumbnailDidLoad.send((key: key, image: small))
                    }
                }
            }
        }
        return decoded
    }

    /// 详情页打开后轻量并发预加载（不与可视首图抢带宽；已有磁盘缩略图或内存图直接跳过）
    func prefetchImages(_ items: [RemoteAttachmentItem], limit: Int = 12) {
        let images = RemoteAttachmentItem.deduplicatedImages(from: items).prefix(limit)
        for item in images {
            if cachedThumbnail(for: item) != nil { continue }
            enqueuePrefetch(item: item, priority: URLSessionTask.lowPriority, decodeFull: false, front: false)
        }
        drainPrefetchQueue()
    }

    /// 大图画廊滑动时智能预加载邻近图片：先清理窗口外陈旧任务，再按 [+1, -1, +2, -2, +3] 优先解码相邻页
    func prefetchGalleryWindow(items: [RemoteAttachmentItem], around index: Int) {
        guard !items.isEmpty else { return }
        let orderedOffsets = [1, -1, 2, -2, 3]
        var windowKeys = Set<String>()
        if items.indices.contains(index) {
            windowKeys.insert(items[index].cacheKey)
        }
        var targets: [(item: RemoteAttachmentItem, isImmediate: Bool)] = []
        for offset in orderedOffsets {
            let target = index + offset
            guard items.indices.contains(target) else { continue }
            let item = items[target]
            windowKeys.insert(item.cacheKey)
            targets.append((item, abs(offset) == 1))
        }
        // 清理窗口外陈旧预取，绝不让历史详情页缩略图饿死左右邻图
        prefetchQueue.removeAll { !windowKeys.contains($0.item.cacheKey) }
        queuedPrefetchKeys = Set(prefetchQueue.map(\.item.cacheKey))
        for (runningKey, entry) in runningPrefetchTasks where !windowKeys.contains(runningKey) {
            entry.task.cancel()
            runningPrefetchTasks.removeValue(forKey: runningKey)
        }

        // 相邻 [+1, -1] 页走有界预取优先级（0.78 / 0.45），绝不冒充 1.0 高优绕过并发闸门挤占当前页 6 连接池
        let currentReady = items.indices.contains(index) && (
            fullCache.object(forKey: items[index].cacheKey as NSString) != nil
            || cachedFileURL(for: items[index]) != nil
        )
        let neighborPriority: Float = currentReady ? 0.78 : 0.45

        for entry in targets.reversed() {
            let item = entry.item
            if entry.isImmediate && fullCache.object(forKey: item.cacheKey as NSString) != nil {
                continue
            }
            if !entry.isImmediate && cachedFileURL(for: item) != nil {
                continue
            }
            enqueuePrefetch(
                item: item,
                priority: entry.isImmediate ? neighborPriority : URLSessionTask.lowPriority,
                decodeFull: entry.isImmediate,
                front: entry.isImmediate
            )
        }
        drainPrefetchQueue()
    }

    /// 关闭画廊或离开详情页时取消尚未完成的预取与预热任务，立即释放网络与 CPU 带宽
    func cancelGalleryPrefetches(for items: [RemoteAttachmentItem]) {
        let keys = Set(items.map(\.cacheKey))
        guard !keys.isEmpty else { return }
        prefetchQueue.removeAll { keys.contains($0.item.cacheKey) }
        queuedPrefetchKeys.subtract(keys)
        for key in keys {
            if let running = runningPrefetchTasks.removeValue(forKey: key) {
                running.task.cancel()
            }
            if let pt = prewarmTasks.removeValue(forKey: key) {
                pt.task.cancel()
            }
        }
    }

    /// 会话过期时仅清空内存与在途任务、保留 180MB 磁盘照片缓存；仅主动登出或清缓存时删除磁盘目录
    func resetForNewSession(clearDisk: Bool) {
        if clearDisk {
            clearAllCache()
        } else {
            cancelAllWorkAndClearMemory()
        }
    }

    func clearMemoryCache() {
        thumbCache.removeAllObjects()
        previewCache.removeAllObjects()
        fullCache.removeAllObjects()
    }

    func clearAllCache() {
        cancelAllWorkAndClearMemory()
        let dir = cacheDirectory
        let expectedGen = cacheGeneration
        pendingClearTask?.cancel()
        pendingClearTask = Task.detached(priority: .utility) { [weak self] in
            guard !Task.isCancelled else { return }
            try? FileManager.default.removeItem(at: dir)
            Task { @MainActor [weak self] in
                guard let self, self.cacheGeneration == expectedGen else { return }
                self.pendingClearTask = nil
            }
        }
    }

    func clearAllCacheAndWait(preservePinned: Bool = false) async {
        cancelAllWorkAndClearMemory()
        pendingClearTask?.cancel()
        pendingClearTask = nil
        let dir = cacheDirectory
        let pinnedNames = preservePinned ? currentPinnedFolderNames : []
        if !preservePinned {
            pinnedFolderRefCounts.removeAll()
            if persistsPinnedFolders {
                persistPinnedFolders()
            }
        }
        await Task.detached(priority: .utility) {
            let fm = FileManager.default
            if !preservePinned || pinnedNames.isEmpty {
                try? fm.removeItem(at: dir)
                return
            }
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return }
            for item in items where !pinnedNames.contains(item.lastPathComponent) {
                try? fm.removeItem(at: item)
            }
        }.value
    }

    private func cancelAllWorkAndClearMemory() {
        cacheGeneration &+= 1
        pendingTrimTask?.cancel()
        pendingTrimTask = nil
        pendingClearTask?.cancel()
        pendingClearTask = nil
        let entries = inFlightEntries
        inFlightEntries.removeAll()
        for (_, entry) in entries {
            entry.isFinished = true
            entry.task.cancel()
            let waiters = entry.waiters
            entry.waiters.removeAll()
            for (_, w) in waiters {
                w.continuation.resume(throwing: CancellationError())
            }
        }
        for (_, pt) in prewarmTasks { pt.task.cancel() }
        prewarmTasks.removeAll()
        desiredPriorityByKey.removeAll()
        let activeTasks = urlTasks.removeAll()
        for urlTask in activeTasks {
            urlTask.cancel()
        }
        let queued = backgroundDownloadWaiters
        backgroundDownloadWaiters.removeAll()
        for waiter in queued {
            waiter.continuation.resume(throwing: CancellationError())
        }
        activeBackgroundDownloads = 0
        activeHighPriorityDownloads = 0
        for task in inFlightThumbDecodes.values { task.cancel() }
        inFlightThumbDecodes.removeAll()
        for task in inFlightFullDecodes.values { task.cancel() }
        inFlightFullDecodes.removeAll()
        for (_, g) in graceCancelTasks { g.cancel() }
        graceCancelTasks.removeAll()
        pendingProgressiveDataByKey.removeAll()
        progressiveDecodeRunningTokens.removeAll()
        for entry in runningPrefetchTasks.values {
            entry.task.cancel()
        }
        runningPrefetchTasks.removeAll()
        prefetchQueue.removeAll()
        queuedPrefetchKeys.removeAll()
        lastTouchByKey.removeAll()
        progressByKey.removeAll()
        lastPublishedProgress.removeAll()
        cachedFileSizes.removeAll()
        nonRetryableFailedKeys.removeAll()
        clearMemoryCache()
    }

    // MARK: - 内部调度与工具

    private func enqueuePrefetch(item: RemoteAttachmentItem, priority: Float, decodeFull: Bool, front: Bool) {
        let key = item.cacheKey
        if let running = runningPrefetchTasks[key] {
            if priority > (desiredPriorityByKey[key] ?? 0) {
                desiredPriorityByKey[key] = priority
                promoteQueuedBackgroundWaiter(forKey: key, to: priority)
                if let urlTask = getURLTask(forKey: key), priority > urlTask.priority {
                    urlTask.priority = priority
                }
            }
            // 若原先仅在跑缩略图预取而画廊需要升级为全高清预加载，立刻原位升级而非直接丢弃！
            if decodeFull && !running.decodeFull {
                running.task.cancel()
                runningPrefetchTasks.removeValue(forKey: key)
            } else {
                return
            }
        }
        if queuedPrefetchKeys.contains(key) {
            if let idx = prefetchQueue.firstIndex(where: { $0.item.cacheKey == key }) {
                let entry = prefetchQueue.remove(at: idx)
                let merged = (entry.item, max(entry.priority, priority), entry.decodeFull || decodeFull)
                if front {
                    prefetchQueue.insert(merged, at: 0)
                } else {
                    prefetchQueue.insert(merged, at: min(idx, prefetchQueue.count))
                }
            }
            return
        }
        queuedPrefetchKeys.insert(key)
        if front {
            prefetchQueue.insert((item, priority, decodeFull), at: 0)
        } else {
            prefetchQueue.append((item, priority, decodeFull))
        }
    }

    private func drainPrefetchQueue() {
        while runningPrefetchTasks.count < maxConcurrentPrefetches, !prefetchQueue.isEmpty {
            let next = prefetchQueue.removeFirst()
            let key = next.item.cacheKey
            queuedPrefetchKeys.remove(key)
            if runningPrefetchTasks[key] != nil { continue }
            let runID = UUID()
            let task = Task(priority: next.decodeFull ? .userInitiated : .utility) { [weak self] in
                defer {
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if self.runningPrefetchTasks[key]?.id == runID {
                            self.runningPrefetchTasks.removeValue(forKey: key)
                        }
                        self.drainPrefetchQueue()
                    }
                }
                guard let self, !Task.isCancelled else { return }
                if next.decodeFull {
                    _ = try? await self.loadFullImage(for: next.item, priority: next.priority)
                } else {
                    _ = await self.loadThumbnail(for: next.item, priority: next.priority)
                }
            }
            runningPrefetchTasks[key] = RunningPrefetchEntry(id: runID, decodeFull: next.decodeFull, task: task)
        }
    }

    private func recordProgress(_ ratio: Double, forKey key: String, token: UUID) {
        guard inFlightEntries[key]?.token == token else { return }
        let clamped = min(1.0, max(0.0, ratio))
        let prev = lastPublishedProgress[key] ?? -1
        if clamped < prev { return }
        if clamped < 1.0 && abs(clamped - prev) < 0.04 { return }
        lastPublishedProgress[key] = clamped
        progressByKey[key] = clamped
        progressDidChange.send((key: key, ratio: clamped))
    }

    private func finishDownload(forKey key: String, token: UUID, succeeded: Bool) {
        guard inFlightEntries[key]?.token == token else { return }
        desiredPriorityByKey.removeValue(forKey: key)
        _ = removeURLTask(forKey: key, token: token)
        lastPublishedProgress.removeValue(forKey: key)
        progressByKey.removeValue(forKey: key)
        progressDidChange.send((key: key, ratio: nil))
        if succeeded {
            scheduleDiskTrim()
        }
    }

    private func touchAccessDateIfNeeded(of fileURL: URL, forKey key: String) {
        let now = Date()
        if let prev = lastTouchByKey[key], now.timeIntervalSince(prev) < 60 { return }
        lastTouchByKey[key] = now
        Task.detached(priority: .background) {
            try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: fileURL.path)
        }
    }

    private func scheduleDiskTrim() {
        let nowUp = ProcessInfo.processInfo.systemUptime
        guard nowUp - lastDiskTrimUptime > 20 else { return }
        pendingTrimTask?.cancel()
        let dir = cacheDirectory
        let limit = maxDiskBytes
        pendingTrimTask = Task.detached(priority: .background) { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            let pinned: Set<String> = await MainActor.run { [weak self] in
                self?.lastDiskTrimUptime = ProcessInfo.processInfo.systemUptime
                return self?.currentPinnedFolderNames ?? []
            }
            guard !Task.isCancelled else { return }
            Self.trimDiskCache(at: dir, maxBytes: limit, pinnedFolderNames: pinned)
        }
    }

    /// 流式渐进解码：前 32~64KB 优先零整解码提取 EXIF APP1 嵌入式缩略图，否则用增量 CGImageSource 降采样渲染
    nonisolated private static func decodeProgressivePreview(from partialData: Data, maxPixelSize: CGFloat) -> UIImage? {
        guard partialData.count >= 24 * 1024 else { return nil }
        // 校验常见图片头魔数（JPEG / PNG / HEIF-ISOBMFF），避免把非图像/截断头喂给 ImageIO 增量解码器
        let b0 = partialData[partialData.startIndex]
        let b1 = partialData[partialData.index(after: partialData.startIndex)]
        let isJPEG = (b0 == 0xFF && b1 == 0xD8)
        let isPNG = (b0 == 0x89 && b1 == 0x50)
        let isHEIF: Bool = {
            guard partialData.count >= 12 else { return false }
            let ftypRange = partialData.index(partialData.startIndex, offsetBy: 4)..<partialData.index(partialData.startIndex, offsetBy: 8)
            return partialData[ftypRange].elementsEqual([0x66, 0x74, 0x79, 0x70])
        }()
        guard isJPEG || isPNG || isHEIF else { return nil }
        let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        // 1. 优先极速抽取手机相册原图内置的 EXIF APP1 缩略图（仅需前 32~64KB 即可秒出全画面预览）
        if let directSrc = CGImageSourceCreateWithData(partialData as CFData, srcOpts as CFDictionary) {
            let exifThumbOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
                kCGImageSourceCreateThumbnailFromImageAlways: false,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(64, maxPixelSize)
            ]
            if let cg = CGImageSourceCreateThumbnailAtIndex(directSrc, 0, exifThumbOpts as CFDictionary),
               cg.width >= 60, cg.height >= 60 {
                return UIImage(cgImage: cg)
            }
        }
        // 2. 无 EXIF 缩略图时，仅对 JPEG 执行按分辨率自适应降采样并保留 EXIF 方向（避免竖拍横显及 12MP 位图暴涨）
        guard isJPEG else { return nil }
        let incSrc = CGImageSourceCreateIncremental(srcOpts as CFDictionary)
        CGImageSourceUpdateData(incSrc, partialData as CFData, false)
        let status = CGImageSourceGetStatusAtIndex(incSrc, 0)
        guard status == .statusIncomplete || status == .statusComplete else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(incSrc, 0, nil) as? [CFString: Any]
        let rawW = (props?[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let rawH = (props?[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let maxDim = max(rawW, rawH)
        let subsample = maxDim > 2400 ? 8 : 4
        let exifOrient = (props?[kCGImagePropertyOrientation] as? Int) ?? 1
        let decOpts: [CFString: Any] = [
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceSubsampleFactor: subsample
        ]
        guard let cg = CGImageSourceCreateImageAtIndex(incSrc, 0, decOpts as CFDictionary),
              cg.width >= 40, cg.height >= 40 else { return nil }
        return UIImage(cgImage: cg, scale: 1.0, orientation: Self.uiImageOrientation(fromEXIF: exifOrient))
    }

    nonisolated private static func uiImageOrientation(fromEXIF raw: Int) -> UIImage.Orientation {
        switch raw {
        case 2: return .upMirrored
        case 3: return .down
        case 4: return .downMirrored
        case 5: return .leftMirrored
        case 6: return .right
        case 7: return .rightMirrored
        case 8: return .left
        default: return .up
        }
    }

    nonisolated private static func persistThumbnailToDisk(_ image: UIImage, to url: URL) {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) { return }
        guard let data = image.jpegData(compressionQuality: 0.78), !data.isEmpty else { return }
        let dir = url.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    nonisolated static func downsampleImage(at url: URL, maxPixelSize: CGFloat) -> UIImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
            return nil
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(64, maxPixelSize)
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
            return nil
        }
        // ShouldCacheImmediately 已在后台完成光栅化，无需再调用 preparingForDisplay() 分配双倍位图内存
        return UIImage(cgImage: cgImage)
    }

    nonisolated private static func imageMemoryCost(_ image: UIImage) -> Int {
        if let cg = image.cgImage {
            return max(1, cg.bytesPerRow * cg.height)
        }
        let w = image.size.width * image.scale
        let h = image.size.height * image.scale
        guard w.isFinite, h.isFinite, w > 0, h > 0 else { return 1 }
        let product = (w * h).rounded()
        guard product.isFinite, product > 0, product < Double(Int.max / 4) else { return 1 }
        return max(1, Int(product) * 4)
    }

    /// 磁盘 LRU 容量裁剪（非锁定附件独立配额，避免收藏大 PDF 挤占导致刚下载照片被误删）
    nonisolated static func trimDiskCache(at directory: URL, maxBytes: Int64, pinnedFolderNames: Set<String> = []) {
        let fm = FileManager.default
        guard maxBytes > 0,
              let folders = try? fm.contentsOfDirectory(
                  at: directory,
                  includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
                  options: [.skipsHiddenFiles]
              ) else { return }

        struct Entry {
            let url: URL
            let bytes: Int64
            let modified: Date
            let isPinned: Bool
        }

        var entries: [Entry] = []
        var unpinnedTotal: Int64 = 0
        for item in folders {
            if Task.isCancelled { return }
            if item.lastPathComponent == thumbSubdirName { continue }
            var size: Int64 = 0
            var newest = (try? item.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if let enumerator = fm.enumerator(
                at: item,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) {
                for case let file as URL in enumerator {
                    let vals = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                    size += Int64(vals?.fileSize ?? 0)
                    if let d = vals?.contentModificationDate, d > newest { newest = d }
                }
            } else {
                let vals = try? item.resourceValues(forKeys: [.fileSizeKey])
                size = Int64(vals?.fileSize ?? 0)
            }
            let pinned = pinnedFolderNames.contains(item.lastPathComponent)
            if !pinned { unpinnedTotal += size }
            entries.append(Entry(url: item, bytes: size, modified: newest, isPinned: pinned))
        }

        if unpinnedTotal > maxBytes {
            let target = Int64(Double(maxBytes) * 0.80)
            for entry in entries.sorted(by: { $0.modified < $1.modified }) where !entry.isPinned {
                if Task.isCancelled { return }
                guard unpinnedTotal > target else { break }
                try? fm.removeItem(at: entry.url)
                unpinnedTotal -= entry.bytes
            }
        }

        // 独立裁剪轻量缩略图目录（上限 16MB，约可存 600~800 张缩略图）
        let thumbDir = directory.appendingPathComponent(thumbSubdirName, isDirectory: true)
        if let thumbFiles = try? fm.contentsOfDirectory(
            at: thumbDir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            let thumbLimit: Int64 = 16 * 1024 * 1024
            var thumbEntries: [(url: URL, bytes: Int64, modified: Date)] = []
            var thumbTotal: Int64 = 0
            for file in thumbFiles {
                let vals = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                let sz = Int64(vals?.fileSize ?? 0)
                thumbTotal += sz
                thumbEntries.append((file, sz, vals?.contentModificationDate ?? .distantPast))
            }
            if thumbTotal > thumbLimit {
                let target = Int64(Double(thumbLimit) * 0.80)
                for entry in thumbEntries.sorted(by: { $0.modified < $1.modified }) {
                    guard thumbTotal > target else { break }
                    try? fm.removeItem(at: entry.url)
                    thumbTotal -= entry.bytes
                }
            }
        }
    }
}

// MARK: - 微信风格附件缩略图宫格（进页自动并发预加载 + 点击 0ms 秒开画廊）

struct AttachmentThumbnailGrid: View {
    let items: [RemoteAttachmentItem]
    let onTap: (RemoteAttachmentItem) -> Void
    var onDelete: ((RemoteAttachmentItem) -> Void)? = nil
    var canDelete: ((RemoteAttachmentItem) -> Bool)? = nil
    var deleteDisabled: Bool = false
    var showSwipeHint: Bool = true

    private var displayItems: [RemoteAttachmentItem] {
        var seen = Set<String>()
        return items.filter { seen.insert($0.id).inserted }
    }

    private var prefetchKey: String {
        displayItems.map(\.cacheKey).joined(separator: ",")
    }

    private func deleteAction(for item: RemoteAttachmentItem) -> (() -> Void)? {
        guard let onDelete, (canDelete?(item) ?? true) else { return nil }
        return { onDelete(item) }
    }

    var body: some View {
        let shown = displayItems
        if !shown.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                if shown.count == 1, let single = shown.first {
                    RemotePhotoThumbnailTile(
                        item: single,
                        cornerRadius: 10,
                        tilePriority: 0.90,
                        onTap: { onTap(single) },
                        onDelete: deleteAction(for: single),
                        deleteDisabled: deleteDisabled
                    )
                    .id(single.id)
                    .frame(width: 196, height: 148)
                } else if shown.count <= 12 {
                    // 2~12 张常见九宫格使用非懒加载行列布局：杜绝详情页上方异步撑开或轻微滚动触发 LazyVGrid 回收并斩断在途下载，同时按序阶梯赋权优先渲染首排
                    let colCount = (shown.count == 2 || shown.count == 4) ? 2 : 3
                    let rowCount = (shown.count + colCount - 1) / colCount
                    VStack(spacing: 6) {
                        ForEach(0..<rowCount, id: \.self) { row in
                            HStack(spacing: 6) {
                                ForEach(0..<colCount, id: \.self) { col in
                                    let idx = row * colCount + col
                                    if idx < shown.count {
                                        let item = shown[idx]
                                        let prio = max(URLSessionTask.defaultPriority, 0.88 - Float(idx) * 0.04)
                                        RemotePhotoThumbnailTile(
                                            item: item,
                                            cornerRadius: 9,
                                            tilePriority: prio,
                                            onTap: { onTap(item) },
                                            onDelete: deleteAction(for: item),
                                            deleteDisabled: deleteDisabled
                                        )
                                        .id(item.id)
                                        .aspectRatio(1, contentMode: .fit)
                                    } else {
                                        Color.clear
                                            .aspectRatio(1, contentMode: .fit)
                                    }
                                }
                            }
                        }
                    }
                    .frame(maxWidth: colCount == 2 ? 236 : 360, alignment: .leading)
                } else {
                    let cols = Array(repeating: GridItem(.flexible(), spacing: 6), count: 3)
                    LazyVGrid(columns: cols, spacing: 6) {
                        ForEach(Array(shown.enumerated()), id: \.element.id) { idx, item in
                            let prio = max(URLSessionTask.defaultPriority, 0.88 - Float(min(idx, 9)) * 0.04)
                            RemotePhotoThumbnailTile(
                                item: item,
                                cornerRadius: 9,
                                tilePriority: prio,
                                onTap: { onTap(item) },
                                onDelete: deleteAction(for: item),
                                deleteDisabled: deleteDisabled
                            )
                            .aspectRatio(1, contentMode: .fit)
                        }
                    }
                    .frame(maxWidth: 360, alignment: .leading)
                }
            }
        }
    }
}

private struct RemotePhotoThumbnailTile: View {
    let item: RemoteAttachmentItem
    var cornerRadius: CGFloat = 9
    var tilePriority: Float = URLSessionTask.defaultPriority
    let onTap: () -> Void
    var onDelete: (() -> Void)? = nil
    var deleteDisabled: Bool = false

    @State private var image: UIImage?
    @State private var previewImage: UIImage?
    @State private var downloadProgress: Double?
    @State private var isLoading = false
    @State private var failed = false
    @State private var reloadToken = 0
    @State private var cancelledWithoutImage = false

    var body: some View {
        let finalImage = image ?? AttachmentMediaCache.shared.cachedThumbnail(for: item)
        let activePreview = finalImage == nil ? (previewImage ?? AttachmentMediaCache.shared.cachedProgressivePreview(for: item)) : nil
        ZStack(alignment: .topTrailing) {
            Button {
                if failed && finalImage == nil {
                    Haptics.selection()
                    AttachmentMediaCache.shared.clearNonRetryableFailure(for: item)
                    failed = false
                    previewImage = nil
                    reloadToken += 1
                    return
                }
                if finalImage == nil && !isLoading {
                    reloadToken += 1
                }
                Haptics.selection()
                AttachmentMediaCache.shared.prewarmFullImage(for: item)
                onTap()
            } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(C.cardBg)

                    if let finalImage {
                        Color.clear
                            .overlay {
                                Image(uiImage: finalImage)
                                    .resizable()
                                    .scaledToFill()
                                    .transition(.opacity.animation(.easeOut(duration: 0.14)))
                            }
                            .clipped()
                    } else if let activePreview {
                        Color.clear
                            .overlay {
                                Image(uiImage: activePreview)
                                    .resizable()
                                    .scaledToFill()
                                    .transition(.opacity.animation(.easeOut(duration: 0.12)))
                            }
                            .clipped()
                            .overlay(alignment: .bottomTrailing) {
                                // 仅在真实下载进行中才显示角落小转圈；任务取消/结束/其他瓦片已就绪时绝不常驻转圈
                                if isLoading && !failed {
                                    ProgressView()
                                        .scaleEffect(0.55)
                                        .tint(.white)
                                        .padding(4)
                                        .background(Color.black.opacity(0.45), in: Circle())
                                        .padding(5)
                                }
                            }
                    } else if failed {
                        VStack(spacing: 4) {
                            Image(systemName: "arrow.clockwise.circle")
                                .font(.system(size: 20, weight: .medium))
                                .foregroundColor(C.sub)
                            Text("点图重试")
                                .font(.system(size: 10.5))
                                .foregroundColor(C.sub)
                        }
                    } else {
                        VStack(spacing: 4) {
                            ProgressView()
                                .scaleEffect(0.75)
                                .tint(C.sub)
                            if let pct = downloadProgress, pct >= 0.05 && pct < 0.99 {
                                Text("\(Int(round(pct * 100)))%")
                                    .font(.system(size: 9.5, weight: .medium, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundColor(C.sub)
                            }
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(C.cardHairline, lineWidth: 0.6)
                )
                .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("查看照片 \(item.displayFilename)")

            if let onDelete {
                Button {
                    Haptics.impact(.light)
                    onDelete()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 22, height: 22)
                        .background(Color.black.opacity(0.70), in: Circle())
                        .overlay(Circle().strokeBorder(Color.white.opacity(0.52), lineWidth: 0.9))
                        .frame(width: 40, height: 40, alignment: .topTrailing)
                        .padding(4)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .opacity(deleteDisabled ? 0.45 : 1.0)
                .disabled(deleteDisabled)
                .accessibilityLabel("删除附件 \(item.displayFilename)")
            }
        }
        .onReceive(AttachmentMediaCache.shared.progressivePreviewDidChange) { event in
            guard event.key == item.cacheKey, image == nil else { return }
            previewImage = event.image
        }
        .onReceive(AttachmentMediaCache.shared.thumbnailDidLoad) { event in
            guard event.key == item.cacheKey else { return }
            image = event.image
            previewImage = nil
            downloadProgress = nil
            failed = false
            isLoading = false
            cancelledWithoutImage = false
        }
        .onReceive(AttachmentMediaCache.shared.progressDidChange) { event in
            guard event.key == item.cacheKey, image == nil else { return }
            downloadProgress = event.ratio
        }
        .onAppear {
            if image == nil, let hit = AttachmentMediaCache.shared.cachedThumbnail(for: item) {
                image = hit
                previewImage = nil
                downloadProgress = nil
                failed = false
                isLoading = false
                cancelledWithoutImage = false
                return
            }
            // 仅当上次 .task 真正被取消且未出图时才自愈重拉，杜绝首次挂载瞬间自杀重启 .task
            if cancelledWithoutImage && image == nil && !isLoading && !failed
                && AttachmentMediaCache.shared.cachedThumbnail(for: item) == nil {
                cancelledWithoutImage = false
                reloadToken += 1
            }
        }
        .task(id: "\(item.cacheKey)|\(reloadToken)") {
            cancelledWithoutImage = false
            if let hit = AttachmentMediaCache.shared.cachedThumbnail(for: item) {
                image = hit
                previewImage = nil
                downloadProgress = nil
                failed = false
                isLoading = false
                return
            }
            isLoading = true
            failed = false
            defer { isLoading = false }
            // 首次失败对可恢复网络抖动轻退避重试 1 次；404/403/非法地址等确定性错误跳过无效等待直接暴露重试入口
            for attempt in 0..<2 {
                if Task.isCancelled {
                    if image == nil { cancelledWithoutImage = true }
                    return
                }
                if let loaded = await AttachmentMediaCache.shared.loadThumbnail(for: item, priority: tilePriority) {
                    image = loaded
                    previewImage = nil
                    downloadProgress = nil
                    failed = false
                    cancelledWithoutImage = false
                    return
                }
                if Task.isCancelled {
                    if image == nil { cancelledWithoutImage = true }
                    return
                }
                if AttachmentMediaCache.shared.isNonRetryableFailure(for: item) {
                    break
                }
                if attempt == 0 {
                    try? await Task.sleep(nanoseconds: 550_000_000)
                }
            }
            if !Task.isCancelled {
                downloadProgress = nil
                previewImage = nil
                failed = true
            } else if image == nil {
                cancelledWithoutImage = true
            }
        }
    }
}

/// Transparent hosting background helper so pull-to-dismiss fades smoothly into the underlying page.
struct ClearFullScreenBackgroundView: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = ClearBackgroundBridgeView()
        view.backgroundColor = .clear
        return view
    }
    func updateUIView(_ uiView: UIView, context: Context) {}

    private final class ClearBackgroundBridgeView: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            clearHostingHierarchy()
        }
        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            clearHostingHierarchy()
        }
        private func clearHostingHierarchy() {
            var cur: UIView? = superview
            var depth = 0
            while let v = cur, depth < 4 {
                if v.backgroundColor != .clear {
                    v.backgroundColor = .clear
                }
                cur = v.superview
                depth += 1
            }
        }
    }
}

// MARK: - 微信/相册级全屏可滑动缩放图片浏览器（一键全部保存 + 照片信息 + 透明下拉渐隐 + 弹簧双击缩放）

private struct GalleryTopBarHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 66
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 { value = next }
    }
}

struct AttachmentGalleryViewer: View {
    let items: [RemoteAttachmentItem]
    let initialIndex: Int

    @Environment(\.dismiss) private var dismiss
    @Environment(\.transparentCoverDismiss) private var transparentCoverDismiss
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var currentIndex: Int
    @State private var topBarHeight: CGFloat = 66
    @State private var showChrome = true
    @State private var showInfoCard = false
    @State private var dismissDragProgress: CGFloat = 0
    @State private var chromeWasVisibleBeforeDrag: Bool?
    @State private var currentMetadata: AttachmentPhotoMetadata?
    @State private var savingPhoto = false
    @State private var savingAllProgress: (done: Int, total: Int)?
    @State private var sharingPhoto = false
    @State private var toastText: String?
    @State private var toastTask: Task<Void, Never>?
    @State private var saveTask: Task<Void, Never>?
    @State private var saveAllTask: Task<Void, Never>?
    @State private var shareTask: Task<Void, Never>?

    init(items: [RemoteAttachmentItem], initialIndex: Int) {
        self.items = items
        let safeIndex = items.isEmpty ? 0 : max(0, min(items.count - 1, initialIndex))
        self.initialIndex = safeIndex
        _currentIndex = State(initialValue: safeIndex)
    }

    private func closeViewer() {
        Haptics.selection()
        if let transparentCoverDismiss {
            transparentCoverDismiss()
        } else {
            dismiss()
        }
    }

    private var currentItem: RemoteAttachmentItem? {
        items.indices.contains(currentIndex) ? items[currentIndex] : nil
    }

    var body: some View {
        ZStack {
            Color.black
                .opacity(max(0.0, 1.0 - dismissDragProgress * 0.92))
                .ignoresSafeArea()

            if !items.isEmpty {
                GalleryPagerRepresentable(
                    items: items,
                    currentIndex: $currentIndex,
                    onToggleChrome: {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                            if showInfoCard {
                                showInfoCard = false
                            } else {
                                showChrome.toggle()
                            }
                        }
                    },
                    onDragDismissProgress: { progress in
                        let clamped = max(0, min(1, progress))
                        dismissDragProgress = clamped
                        if clamped > 0.04 {
                            if showInfoCard { showInfoCard = false }
                            if chromeWasVisibleBeforeDrag == nil {
                                chromeWasVisibleBeforeDrag = showChrome
                            }
                            if showChrome { showChrome = false }
                        } else if clamped <= 0.001, let restore = chromeWasVisibleBeforeDrag {
                            chromeWasVisibleBeforeDrag = nil
                            if showChrome != restore {
                                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                                    showChrome = restore
                                }
                            }
                        }
                    },
                    onDismiss: {
                        closeViewer()
                    }
                )
                .ignoresSafeArea()
            }

            VStack(spacing: 0) {
                topOverlayBar
                Spacer(minLength: 0)
                bottomOverlayBar
            }
            .opacity(showChrome ? 1 : 0)
            .allowsHitTesting(showChrome)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: showChrome)

            if showInfoCard, let item = currentItem {
                photoInfoCardOverlay(item: item)
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .topTrailing)))
                    .zIndex(15)
            }

            if let toastText {
                VStack {
                    Text(toastText)
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .liquidGlassMedia(
                            in: Capsule(),
                            tint: Color.black.opacity(0.50),
                            interactive: false,
                            fallbackFill: Color.black.opacity(0.80)
                        )
                        .padding(.top, showChrome ? max(56, topBarHeight + 8) : 24)
                    Spacer()
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
                .allowsHitTesting(false)
                .zIndex(20)
            }
        }
        .background(ClearFullScreenBackgroundView())
        .preferredColorScheme(.dark)
        .statusBarHidden(!showChrome)
        .onAppear {
            AttachmentMediaCache.shared.prefetchGalleryWindow(items: items, around: currentIndex)
        }
        .onChange(of: currentIndex) { idx in
            showInfoCard = false
            AttachmentMediaCache.shared.prefetchGalleryWindow(items: items, around: idx)
        }
        .task(id: currentItem?.cacheKey ?? "") {
            await refreshCurrentMetadata()
        }
        .onReceive(AttachmentMediaCache.shared.progressDidChange) { update in
            guard let item = currentItem, update.key == item.cacheKey,
                  update.ratio == nil, currentMetadata?.isCachedLocally != true else { return }
            if AttachmentMediaCache.shared.cachedFileURL(for: item) != nil {
                Task { await refreshCurrentMetadata() }
            }
        }
        .onDisappear {
            toastTask?.cancel()
            saveTask?.cancel()
            saveAllTask?.cancel()
            shareTask?.cancel()
            AttachmentMediaCache.shared.cancelGalleryPrefetches(for: items)
        }
    }

    private func refreshCurrentMetadata() async {
        guard let item = currentItem else {
            currentMetadata = nil
            return
        }
        let meta = await AttachmentMediaCache.shared.readPhotoMetadata(for: item)
        if !Task.isCancelled && currentItem?.cacheKey == item.cacheKey {
            currentMetadata = meta
        }
    }

    private var topOverlayBar: some View {
        let subtitle = currentItem?.subtitle ?? ""
        let isLandscape = verticalSizeClass == .compact
        let glassTint = Color.black.opacity(reduceTransparency ? 0.88 : 0.68)
        let glassFallback = Color.black.opacity(0.76)
        return ZStack {
            HStack(spacing: 8) {
                Button {
                    closeViewer()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(.white)
                        .shadow(color: .black.opacity(0.65), radius: 2, y: 1)
                        .frame(width: 44, height: 44)
                        .liquidGlassMedia(
                            in: Circle(),
                            tint: glassTint,
                            interactive: true,
                            fallbackFill: glassFallback
                        )
                        .overlay(Circle().strokeBorder(Color.white.opacity(0.24), lineWidth: 0.75))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .zIndex(2)
                .accessibilityLabel("关闭图片预览")

                Spacer(minLength: 8)

                Button {
                    Haptics.selection()
                    Task { await refreshCurrentMetadata() }
                    withAnimation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.86)) {
                        showInfoCard.toggle()
                    }
                } label: {
                    Image(systemName: showInfoCard ? "info.circle.fill" : "info.circle")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(showInfoCard ? Color(hex: 0x60A5FA) : .white)
                        .shadow(color: .black.opacity(0.55), radius: 2, y: 1)
                        .frame(width: 44, height: 44)
                        .liquidGlassMedia(
                            in: Circle(),
                            tint: showInfoCard ? C.bar.opacity(0.56) : glassTint,
                            interactive: true,
                            fallbackFill: glassFallback
                        )
                        .overlay(Circle().strokeBorder(Color.white.opacity(0.20), lineWidth: 0.75))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(currentItem == nil)
                .accessibilityLabel("照片信息")

                Button {
                    shareTask?.cancel()
                    shareTask = Task { await shareCurrentPhoto() }
                } label: {
                    Group {
                        if sharingPhoto {
                            ProgressView().tint(.white).scaleEffect(0.8)
                        } else {
                            Image(systemName: "square.and.arrow.up")
                                .font(.system(size: 15.5, weight: .semibold))
                                .foregroundColor(.white)
                                .shadow(color: .black.opacity(0.55), radius: 2, y: 1)
                        }
                    }
                    .frame(width: 44, height: 44)
                    .liquidGlassMedia(
                        in: Circle(),
                        tint: glassTint,
                        interactive: true,
                        fallbackFill: glassFallback
                    )
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.20), lineWidth: 0.75))
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(sharingPhoto || currentItem == nil)
                .accessibilityLabel("分享照片")
            }

            VStack(spacing: 2) {
                Text("\(currentIndex + 1) / \(max(1, items.count))")
                    .font(.system(size: 15, weight: .semibold))
                    .monospacedDigit()
                    .foregroundColor(.white)
                    .shadow(color: .black.opacity(0.55), radius: 2, y: 1)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.white.opacity(0.90))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, subtitle.isEmpty ? 8 : 5)
            .liquidGlassMedia(
                in: Capsule(),
                tint: glassTint,
                interactive: false,
                fallbackFill: glassFallback
            )
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.7))
            .padding(.leading, 56)
            .padding(.trailing, 104)
            .allowsHitTesting(false)
        }
        .padding(.horizontal, 14)
        .padding(.top, isLandscape ? 6 : 10)
        .padding(.bottom, isLandscape ? 8 : 12)
        .background(
            GeometryReader { geo in
                Color.clear.preference(key: GalleryTopBarHeightKey.self, value: geo.size.height)
            }
        )
        .onPreferenceChange(GalleryTopBarHeightKey.self) { h in
            if abs(h - topBarHeight) > 0.5 { topBarHeight = h }
        }
        .background(
            LinearGradient(
                stops: [
                    .init(color: Color.black.opacity(0.80), location: 0.0),
                    .init(color: Color.black.opacity(0.56), location: 0.68),
                    .init(color: Color.black.opacity(0.0), location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: [.top, .horizontal])
            .allowsHitTesting(false)
        )
    }

    private func photoInfoCardOverlay(item: RemoteAttachmentItem) -> some View {
        let meta = currentMetadata
        return VStack(alignment: .trailing, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("照片详情", systemImage: "photo")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.white)
                    Spacer()
                    Button {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                            showInfoCard = false
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2.weight(.bold))
                            .foregroundColor(.white.opacity(0.8))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(-10)
                    .accessibilityLabel("关闭照片详情")
                }
                Divider().overlay(Color.white.opacity(0.14))
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 8) {
                        infoRow("文件名", item.displayFilename)
                        if !item.subtitle.isEmpty {
                            infoRow("所属环节", item.subtitle)
                        }
                        if let res = meta?.resolutionText {
                            infoRow("分辨率", res)
                        }
                        if let sz = meta?.byteSizeText {
                            infoRow("文件大小", sz)
                        }
                        infoRow("格式", meta?.formatLabel ?? (item.fileExtension.isEmpty ? "图片" : item.fileExtension.uppercased()))
                        infoRow("本地缓存", (meta?.isCachedLocally == true) ? "已落盘缓存（离线可看）" : "云端加载中")
                        if let capture = meta?.captureDateText {
                            infoRow("拍摄时间", capture)
                        }
                    }
                }
                .frame(maxHeight: verticalSizeClass == .compact ? 132 : 220)
            }
            .padding(14)
            .frame(maxWidth: 286, alignment: .leading)
            .liquidGlassMedia(
                in: RoundedRectangle(cornerRadius: 18, style: .continuous),
                tint: Color.black.opacity(reduceTransparency ? 0.88 : 0.56),
                interactive: false,
                fallbackFill: Color.black.opacity(0.86)
            )
            .padding(.top, max(54, topBarHeight + 6))
            .padding(.trailing, 14)

            Spacer()
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .font(.caption2)
                .foregroundColor(.white.opacity(0.62))
                .frame(width: 56, alignment: .leading)
            Text(value)
                .font(.caption2.weight(.medium).monospacedDigit())
                .foregroundColor(.white.opacity(0.94))
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var bottomOverlayBar: some View {
        let isLandscape = verticalSizeClass == .compact
        let filmTileSize: CGFloat = isLandscape ? 34 : 44
        let filmStripHeight: CGFloat = isLandscape ? 46 : 62
        let actionMinHeight: CGFloat = isLandscape ? 38 : 44
        let stackCaptionAbove = !isLandscape && items.count >= 2

        return VStack(spacing: isLandscape ? 6 : 8) {
            if items.count >= 2 {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: isLandscape ? 7 : 9) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                                let active = idx == currentIndex
                                GalleryFilmstripTile(item: item, index: idx, active: active, tileSize: filmTileSize) {
                                    guard idx != currentIndex else { return }
                                    Haptics.selection()
                                    currentIndex = idx
                                }
                                .id(idx)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, isLandscape ? 4 : 6)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: filmStripHeight)
                    .onAppear {
                        proxy.scrollTo(currentIndex, anchor: .center)
                    }
                    .onChange(of: currentIndex) { target in
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                            proxy.scrollTo(target, anchor: .center)
                        }
                    }
                }
            }

            if stackCaptionAbove, let item = currentItem {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.displayFilename)
                        .font(.caption.weight(.medium))
                        .foregroundColor(.white.opacity(0.94))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .shadow(color: .black.opacity(0.6), radius: 2, y: 1)
                    if let meta = currentMetadata {
                        Text(meta.compactSummary)
                            .font(.caption2.monospacedDigit())
                            .foregroundColor(.white.opacity(0.80))
                            .lineLimit(1)
                            .shadow(color: .black.opacity(0.6), radius: 2, y: 1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
            }

            HStack(spacing: 8) {
                if !stackCaptionAbove, let item = currentItem {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.displayFilename)
                            .font(.caption.weight(.medium))
                            .foregroundColor(.white.opacity(0.94))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .shadow(color: .black.opacity(0.6), radius: 2, y: 1)
                        if let meta = currentMetadata {
                            Text(meta.compactSummary)
                                .font(.caption2.monospacedDigit())
                                .foregroundColor(.white.opacity(0.78))
                                .lineLimit(1)
                                .shadow(color: .black.opacity(0.6), radius: 2, y: 1)
                        }
                    }
                }
                Spacer(minLength: 6)

                AdaptiveGlassContainer(spacing: 8) {
                    HStack(spacing: 8) {
                        if items.count >= 2 {
                            Button {
                                if savingAllProgress != nil {
                                    saveAllTask?.cancel()
                                } else {
                                    saveAllTask?.cancel()
                                    saveAllTask = Task { await saveAllPhotos() }
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    if let prog = savingAllProgress {
                                        ProgressView().tint(.white).scaleEffect(0.70)
                                        Text("\(prog.done)/\(prog.total) · 取消")
                                            .font(.caption.weight(.semibold).monospacedDigit())
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                    } else {
                                        Image(systemName: "square.and.arrow.down.on.square")
                                            .font(.system(size: 13, weight: .semibold))
                                        Text("全部保存")
                                            .font(.caption.weight(.semibold))
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                    }
                                }
                                .foregroundColor(.white)
                                .padding(.horizontal, 12)
                                .frame(minHeight: actionMinHeight)
                                .liquidGlassMedia(
                                    in: Capsule(),
                                    tint: savingAllProgress != nil ? C.bar.opacity(0.55) : Color.black.opacity(0.42),
                                    interactive: true,
                                    fallbackFill: savingAllProgress != nil ? C.bar.opacity(0.80) : Color.black.opacity(0.64)
                                )
                            }
                            .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
                            .disabled(savingPhoto)
                            .accessibilityLabel(savingAllProgress != nil ? "取消全部保存" : "保存全部 \(items.count) 张照片到相册")
                        }

                        Button {
                            saveTask?.cancel()
                            saveTask = Task { await saveCurrentPhoto() }
                        } label: {
                            HStack(spacing: 5) {
                                if savingPhoto {
                                    ProgressView().tint(.white).scaleEffect(0.72)
                                } else {
                                    Image(systemName: "square.and.arrow.down")
                                        .font(.system(size: 13, weight: .semibold))
                                }
                                Text(savingPhoto ? "保存中…" : (items.count >= 2 ? "保存" : "保存相册"))
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 13)
                            .frame(minHeight: actionMinHeight)
                            .liquidGlassMedia(
                                in: Capsule(),
                                tint: Color.black.opacity(0.42),
                                interactive: true,
                                fallbackFill: Color.black.opacity(0.64)
                            )
                        }
                        .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
                        .disabled(savingPhoto || savingAllProgress != nil || currentItem == nil)
                        .accessibilityLabel("保存当前照片到相册")
                    }
                }
            }
            .padding(.horizontal, 16)
        }
        .padding(.top, isLandscape ? 8 : 14)
        .padding(.bottom, isLandscape ? 8 : 14)
        .background(
            LinearGradient(
                colors: [Color.black.opacity(0.0), Color.black.opacity(0.50), Color.black.opacity(0.84)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: [.bottom, .horizontal])
            .allowsHitTesting(false)
        )
    }

    private func showToast(_ text: String) {
        toastTask?.cancel()
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
            toastText = text
        }
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeIn(duration: 0.2)) {
                toastText = nil
            }
        }
    }

    private func saveSingleItemToLibrary(_ item: RemoteAttachmentItem) async throws {
        AttachmentMediaCache.shared.pinKey(item.cacheKey)
        defer { AttachmentMediaCache.shared.unpinKey(item.cacheKey) }
        let fileURL = try await AttachmentMediaCache.shared.fetchFile(for: item, priority: URLSessionTask.highPriority)
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, fileURL: fileURL, options: nil)
            }
        } catch {
            let fallbackImage = try await AttachmentMediaCache.shared.loadFullImage(for: item, priority: URLSessionTask.highPriority)
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAsset(from: fallbackImage)
            }
        }
    }

    private func saveCurrentPhoto() async {
        guard !savingPhoto, let item = currentItem else { return }
        savingPhoto = true
        defer { savingPhoto = false }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            showToast("请在系统设置中允许访问相册")
            return
        }
        do {
            try await saveSingleItemToLibrary(item)
            Haptics.success()
            showToast("已保存到相册")
        } catch {
            if !(error is CancellationError) {
                showToast("保存失败：\(error.localizedDescription)")
            }
        }
    }

    private func saveAllPhotos() async {
        guard savingAllProgress == nil, !items.isEmpty else { return }
        let total = items.count
        savingAllProgress = (0, total)
        defer { savingAllProgress = nil }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            showToast("请在系统设置中允许访问相册")
            return
        }
        var savedCount = 0
        var failedCount = 0
        for (idx, item) in items.enumerated() {
            if Task.isCancelled {
                showToast(savedCount > 0 ? "已取消，已保存 \(savedCount) 张" : "已取消全部保存")
                return
            }
            savingAllProgress = (idx, total)
            do {
                try await saveSingleItemToLibrary(item)
                savedCount += 1
            } catch is CancellationError {
                showToast(savedCount > 0 ? "已取消，已保存 \(savedCount) 张" : "已取消全部保存")
                return
            } catch {
                if Task.isCancelled {
                    showToast(savedCount > 0 ? "已取消，已保存 \(savedCount) 张" : "已取消全部保存")
                    return
                }
                failedCount += 1
            }
            savingAllProgress = (idx + 1, total)
        }
        if Task.isCancelled {
            showToast(savedCount > 0 ? "已取消，已保存 \(savedCount) 张" : "已取消全部保存")
            return
        }
        if failedCount == 0 {
            Haptics.success()
            showToast("已全部保存 \(savedCount) 张到相册")
        } else if savedCount > 0 {
            Haptics.warning()
            showToast("已保存 \(savedCount)/\(total) 张，\(failedCount) 张失败")
        } else {
            Haptics.error()
            showToast("保存失败，请检查网络后重试")
        }
    }

    private func shareCurrentPhoto() async {
        guard !sharingPhoto, let item = currentItem else { return }
        sharingPhoto = true
        defer { sharingPhoto = false }
        do {
            let stagedURL = try await AttachmentMediaCache.shared.stageTemporaryShareCopy(for: item)
            if Task.isCancelled {
                try? FileManager.default.removeItem(at: stagedURL.deletingLastPathComponent())
                return
            }
            presentShareSheet(for: stagedURL)
        } catch {
            if !(error is CancellationError) {
                showToast("请等待照片加载完成后分享")
            }
        }
    }

    private func presentShareSheet(for stagedFileURL: URL) {
        let stagedDir = stagedFileURL.deletingLastPathComponent()
        guard let presenter = Self.topViewController(),
              presenter.presentedViewController == nil,
              !presenter.isBeingDismissed else {
            try? FileManager.default.removeItem(at: stagedDir)
            return
        }
        let activity = UIActivityViewController(activityItems: [stagedFileURL], applicationActivities: nil)
        activity.completionWithItemsHandler = { _, _, _, _ in
            try? FileManager.default.removeItem(at: stagedDir)
        }
        if let pop = activity.popoverPresentationController {
            pop.sourceView = presenter.view
            pop.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 1, height: 1)
            pop.permittedArrowDirections = []
        }
        presenter.present(activity, animated: true)
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let keyWindow = scenes
            .flatMap(\.windows)
            .first(where: \.isKeyWindow) ?? scenes.first?.windows.first
        var top = keyWindow?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
}

private struct GalleryFilmstripTile: View {
    let item: RemoteAttachmentItem
    let index: Int
    let active: Bool
    var tileSize: CGFloat = 44
    let onTap: () -> Void

    @State private var thumb: UIImage?
    @State private var failed = false

    var body: some View {
        let display = thumb ?? AttachmentMediaCache.shared.cachedThumbnailOnly(for: item)
        Button(action: onTap) {
            ZStack {
                Color.white.opacity(0.14)
                if let display {
                    Image(uiImage: display)
                        .resizable()
                        .scaledToFill()
                } else if failed {
                    Image(systemName: "photo")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(.white.opacity(0.55))
                } else {
                    ProgressView()
                        .tint(.white.opacity(0.75))
                        .scaleEffect(0.6)
                }
            }
            .frame(width: tileSize, height: tileSize)
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(active ? Color.black.opacity(0.48) : Color.clear, lineWidth: active ? 3.4 : 0)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(active ? Color.white : Color.white.opacity(0.30), lineWidth: active ? 2.0 : 0.7)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .scaleEffect(active ? 1.08 : 0.96)
            .opacity(active ? 1.0 : 0.72)
            .animation(.easeOut(duration: 0.16), value: active)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("第 \(index + 1) 张：\(item.displayFilename)")
        .accessibilityAddTraits(active ? .isSelected : [])
        .task(id: item.cacheKey) {
            thumb = AttachmentMediaCache.shared.cachedThumbnailOnly(for: item)
            if thumb != nil {
                failed = false
                return
            }
            failed = false
            // 底部 44pt 胶片条使用最低优先级 + 180px 尺寸，绝不抢占当前高清大图的下载与解码带宽
            if let loaded = await AttachmentMediaCache.shared.loadThumbnail(
                for: item,
                maxPixelSize: 180,
                priority: URLSessionTask.lowPriority
            ) {
                if !Task.isCancelled {
                    thumb = loaded
                    failed = false
                }
            } else if !Task.isCancelled {
                failed = true
            }
        }
    }
}

// MARK: - 原生 UIPageViewController 横滑翻页器 + 单页 UIScrollView 缩放控制器

private struct GalleryPagerRepresentable: UIViewControllerRepresentable {
    let items: [RemoteAttachmentItem]
    @Binding var currentIndex: Int
    let onToggleChrome: () -> Void
    let onDragDismissProgress: (CGFloat) -> Void
    let onDismiss: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let pager = UIPageViewController(
            transitionStyle: .scroll,
            navigationOrientation: .horizontal,
            options: [.interPageSpacing: 16]
        )
        pager.view.backgroundColor = .clear
        pager.dataSource = context.coordinator
        pager.delegate = context.coordinator

        let start = max(0, min(items.count - 1, currentIndex))
        context.coordinator.displayedIndex = start
        context.coordinator.itemsKeys = items.map(\.cacheKey)
        context.coordinator.pager = pager
        if let first = context.coordinator.makePage(at: start) {
            pager.setViewControllers([first], direction: .forward, animated: false)
        }
        return pager
    }

    func updateUIViewController(_ pager: UIPageViewController, context: Context) {
        let coord = context.coordinator
        coord.parent = self
        coord.pager = pager
        guard !items.isEmpty else { return }
        let newKeys = items.map(\.cacheKey)
        let itemsChanged = (newKeys != coord.itemsKeys)
        if itemsChanged {
            coord.itemsKeys = newKeys
            coord.purgeAllCachedPages()
        }
        let target = max(0, min(items.count - 1, currentIndex))
        guard itemsChanged || coord.displayedIndex != target else { return }
        coord.requestNavigation(to: target, on: pager, forceReload: itemsChanged)
    }

    static func dismantleUIViewController(_ pager: UIPageViewController, coordinator: Coordinator) {
        pager.dataSource = nil
        pager.delegate = nil
        coordinator.teardown()
    }

    @MainActor
    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
        var parent: GalleryPagerRepresentable
        weak var pager: UIPageViewController?
        var displayedIndex: Int = 0
        var itemsKeys: [String] = []
        private var isProgrammaticTransitioning = false
        private var programmaticTransitionGeneration: UInt64 = 0
        private var isUserTransitioning = false
        private var userTransitionGeneration: UInt64 = 0
        private var pendingReload: (index: Int, forceReload: Bool)?
        private var pageCache: [Int: ZoomableRemotePhotoViewController] = [:]
        nonisolated(unsafe) private var memoryObserver: NSObjectProtocol?

        init(parent: GalleryPagerRepresentable) {
            self.parent = parent
            super.init()
            memoryObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.evictOffscreenPages()
                }
            }
        }

        deinit {
            if let obs = memoryObserver {
                NotificationCenter.default.removeObserver(obs)
            }
        }

        func teardown() {
            if let obs = memoryObserver {
                NotificationCenter.default.removeObserver(obs)
                memoryObserver = nil
            }
            pendingReload = nil
            pageCache.removeAll()
        }

        func purgeAllCachedPages() {
            pageCache.removeAll()
        }

        private func evictOffscreenPages() {
            for key in Array(pageCache.keys) where key != displayedIndex {
                pageCache.removeValue(forKey: key)
            }
        }

        private func isPagerActivelyScrolling(_ pager: UIPageViewController) -> Bool {
            for sub in pager.view.subviews {
                if let scroll = sub as? UIScrollView, (scroll.isTracking || scroll.isDecelerating) {
                    return true
                }
            }
            return false
        }

        func requestNavigation(to rawTarget: Int, on pager: UIPageViewController, forceReload: Bool = false) {
            guard !parent.items.isEmpty else { return }
            let target = max(0, min(parent.items.count - 1, rawTarget))
            if isUserTransitioning && !isPagerActivelyScrolling(pager) {
                isUserTransitioning = false
            }
            if isProgrammaticTransitioning || isUserTransitioning {
                let mergedForce = (pendingReload?.forceReload ?? false) || forceReload
                pendingReload = (index: target, forceReload: mergedForce)
                return
            }
            guard forceReload || displayedIndex != target else { return }
            let prev = displayedIndex
            let direction: UIPageViewController.NavigationDirection = target >= prev ? .forward : .reverse
            let shouldAnimate = !forceReload && abs(target - prev) == 1
            guard let vc = makePage(at: target) else { return }
            displayedIndex = target
            if shouldAnimate {
                isProgrammaticTransitioning = true
                programmaticTransitionGeneration &+= 1
                let gen = programmaticTransitionGeneration
                // UIPageViewController 被手势打断时偶发漏掉 completion，增加 650ms 安全解锁防死锁
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { [weak self, weak pager] in
                    guard let self, self.isProgrammaticTransitioning,
                          self.programmaticTransitionGeneration == gen else { return }
                    self.isProgrammaticTransitioning = false
                    if let queued = self.pendingReload, let pager {
                        self.pendingReload = nil
                        self.requestNavigation(to: queued.index, on: pager, forceReload: queued.forceReload)
                    }
                }
                pager.setViewControllers([vc], direction: direction, animated: true) { [weak self, weak pager] _ in
                    guard let self else { return }
                    if self.programmaticTransitionGeneration == gen {
                        self.isProgrammaticTransitioning = false
                    }
                    self.prunePageCache(around: self.displayedIndex)
                    if let queued = self.pendingReload, let pager {
                        self.pendingReload = nil
                        self.requestNavigation(to: queued.index, on: pager, forceReload: queued.forceReload)
                    }
                }
            } else {
                isProgrammaticTransitioning = false
                pager.setViewControllers([vc], direction: direction, animated: false)
                prunePageCache(around: displayedIndex)
            }
        }

        private func prunePageCache(around center: Int) {
            for key in Array(pageCache.keys) where abs(key - center) > 1 {
                pageCache.removeValue(forKey: key)
            }
        }

        @MainActor
        func makePage(at index: Int) -> ZoomableRemotePhotoViewController? {
            guard parent.items.indices.contains(index) else { return nil }
            let targetItem = parent.items[index]
            if let cached = pageCache[index], cached.item.cacheKey == targetItem.cacheKey {
                return cached
            }
            let vc = ZoomableRemotePhotoViewController(
                index: index,
                item: targetItem,
                onToggleChrome: { [weak self] in self?.parent.onToggleChrome() },
                onDragDismissProgress: { [weak self] p in self?.parent.onDragDismissProgress(p) },
                onDismiss: { [weak self] in self?.parent.onDismiss() }
            )
            pageCache[index] = vc
            // 仅保留当前页与左右相邻 1 页（最多 3 页），杜绝 2–3GB iOS 15 机画廊 OOM 闪退
            for key in Array(pageCache.keys) where abs(key - displayedIndex) > 1 && key != index {
                pageCache.removeValue(forKey: key)
            }
            return vc
        }

        func pageViewController(_ pageViewController: UIPageViewController,
                                viewControllerBefore viewController: UIViewController) -> UIViewController? {
            guard let current = viewController as? ZoomableRemotePhotoViewController else { return nil }
            let prev = current.pageIndex - 1
            guard parent.items.indices.contains(prev) else { return nil }
            return makePage(at: prev)
        }

        func pageViewController(_ pageViewController: UIPageViewController,
                                viewControllerAfter viewController: UIViewController) -> UIViewController? {
            guard let current = viewController as? ZoomableRemotePhotoViewController else { return nil }
            let next = current.pageIndex + 1
            guard parent.items.indices.contains(next) else { return nil }
            return makePage(at: next)
        }

        func pageViewController(_ pageViewController: UIPageViewController,
                                willTransitionTo pendingViewControllers: [UIViewController]) {
            isProgrammaticTransitioning = false
            isUserTransitioning = true
            userTransitionGeneration &+= 1
            let gen = userTransitionGeneration
            // Guard against interrupted system gestures where UIPageViewController omits didFinishAnimating.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.80) { [weak self, weak pageViewController] in
                guard let self, self.isUserTransitioning, self.userTransitionGeneration == gen else { return }
                if let pager = pageViewController, self.isPagerActivelyScrolling(pager) { return }
                self.isUserTransitioning = false
                if let queued = self.pendingReload, let pager = pageViewController {
                    self.pendingReload = nil
                    self.requestNavigation(to: queued.index, on: pager, forceReload: queued.forceReload)
                }
            }
        }

        func pageViewController(_ pageViewController: UIPageViewController,
                                didFinishAnimating finished: Bool,
                                previousViewControllers: [UIViewController],
                                transitionCompleted completed: Bool) {
            isUserTransitioning = false
            if completed,
               let visible = pageViewController.viewControllers?.first as? ZoomableRemotePhotoViewController {
                if let prev = previousViewControllers.first as? ZoomableRemotePhotoViewController {
                    prev.resetZoomIfNeeded()
                }
                displayedIndex = visible.pageIndex
                prunePageCache(around: displayedIndex)
                if parent.currentIndex != visible.pageIndex {
                    Haptics.selection()
                    parent.currentIndex = visible.pageIndex
                }
            }
            if let queued = pendingReload {
                pendingReload = nil
                requestNavigation(to: queued.index, on: pageViewController, forceReload: queued.forceReload)
            }
        }
    }
}

@MainActor
private final class ZoomableRemotePhotoViewController: UIViewController, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    let pageIndex: Int
    let item: RemoteAttachmentItem
    private let onToggleChrome: () -> Void
    private let onDragDismissProgress: (CGFloat) -> Void
    private let onDismiss: () -> Void

    private let scrollView = UIScrollView()
    private let imageView = UIImageView()
    private let progressContainer = UIView()
    private let progressRingTrack = CAShapeLayer()
    private let progressRingFill = CAShapeLayer()
    private let progressLabel = UILabel()
    private let errorCard = UIView()
    private let errorStack = UIStackView()
    private let errorLabel = UILabel()
    private let retryButton = UIButton(type: .system)

    nonisolated(unsafe) private var loadTask: Task<Void, Never>?
    nonisolated(unsafe) private var progressCancellable: AnyCancellable?
    private var hasFullImage = false
    private var highestProgress: Double = 0.06
    private var lastLayoutSize: CGSize = .zero

    init(
        index: Int,
        item: RemoteAttachmentItem,
        onToggleChrome: @escaping () -> Void,
        onDragDismissProgress: @escaping (CGFloat) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.pageIndex = index
        self.item = item
        self.onToggleChrome = onToggleChrome
        self.onDragDismissProgress = onDragDismissProgress
        self.onDismiss = onDismiss
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        loadTask?.cancel()
        progressCancellable?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        setupScrollView()
        setupStatusOverlays()
        setupGestures()
        // 仅在 viewDidLoad 同步绑定 L1/流式占位图，避免 UIPageViewController 预创建的屏幕外邻页抢发高优网络下载
        bindCachedPlaceholderOnly()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if !hasFullImage && loadTask == nil && errorCard.isHidden {
            startLoading()
        }
    }

    private func bindCachedPlaceholderOnly() {
        if let full = AttachmentMediaCache.shared.cachedFullImage(for: item) {
            hasFullImage = true
            imageView.image = full
            progressContainer.isHidden = true
            layoutImageViewToFit()
        } else if let placeholder = AttachmentMediaCache.shared.cachedPlaceholderImage(for: item) {
            imageView.image = placeholder
            layoutImageViewToFit()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard view.bounds.width > 1, view.bounds.height > 1 else { return }
        guard scrollView.transform == .identity else { return }
        if scrollView.bounds.size != view.bounds.size {
            scrollView.zoomScale = 1.0
            scrollView.bounds = CGRect(origin: .zero, size: view.bounds.size)
            scrollView.center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
            lastLayoutSize = view.bounds.size
            layoutImageViewToFit()
        } else if lastLayoutSize != view.bounds.size {
            if scrollView.zoomScale > 1.01 {
                scrollView.zoomScale = 1.0
            }
            lastLayoutSize = view.bounds.size
            layoutImageViewToFit()
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if !hasFullImage {
            loadTask?.cancel()
            loadTask = nil
            progressCancellable?.cancel()
            progressCancellable = nil
        } else {
            // 离屏页严格降级回缩略图占位（绝不回退 fullCache），及时归还 15~30MB 全分辨率离屏位图内存
            imageView.image = AttachmentMediaCache.shared.cachedThumbnailOnly(for: item)
            hasFullImage = false
        }
        resetZoomIfNeeded()
    }

    func resetZoomIfNeeded() {
        if scrollView.zoomScale > 1.01 {
            scrollView.setZoomScale(1.0, animated: false)
            centerImageView()
        }
    }

    private func setupScrollView() {
        scrollView.frame = view.bounds
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrollView.delegate = self
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 5.0
        scrollView.bouncesZoom = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.backgroundColor = .clear
        view.addSubview(scrollView)

        imageView.contentMode = .scaleAspectFit
        imageView.backgroundColor = .clear
        imageView.clipsToBounds = true
        scrollView.addSubview(imageView)
    }

    private func setupStatusOverlays() {
        // 环形实时进度指示器
        progressContainer.translatesAutoresizingMaskIntoConstraints = false
        progressContainer.backgroundColor = UIColor.black.withAlphaComponent(0.72)
        progressContainer.layer.cornerRadius = 36
        progressContainer.layer.borderWidth = 0.8
        progressContainer.layer.borderColor = UIColor.white.withAlphaComponent(0.22).cgColor
        progressContainer.isHidden = true
        view.addSubview(progressContainer)
        NSLayoutConstraint.activate([
            progressContainer.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            progressContainer.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            progressContainer.widthAnchor.constraint(equalToConstant: 72),
            progressContainer.heightAnchor.constraint(equalToConstant: 72)
        ])

        let ringPath = UIBezierPath(
            arcCenter: CGPoint(x: 36, y: 36),
            radius: 26,
            startAngle: -.pi / 2,
            endAngle: .pi * 1.5,
            clockwise: true
        ).cgPath

        progressRingTrack.path = ringPath
        progressRingTrack.strokeColor = UIColor.white.withAlphaComponent(0.22).cgColor
        progressRingTrack.fillColor = UIColor.clear.cgColor
        progressRingTrack.lineWidth = 3.2
        progressContainer.layer.addSublayer(progressRingTrack)

        progressRingFill.path = ringPath
        progressRingFill.strokeColor = UIColor.white.cgColor
        progressRingFill.fillColor = UIColor.clear.cgColor
        progressRingFill.lineWidth = 3.2
        progressRingFill.lineCap = .round
        progressRingFill.strokeEnd = 0.08
        progressContainer.layer.addSublayer(progressRingFill)

        progressLabel.translatesAutoresizingMaskIntoConstraints = false
        progressLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        progressLabel.textColor = .white
        progressLabel.textAlignment = .center
        progressLabel.text = "…"
        progressContainer.addSubview(progressLabel)
        NSLayoutConstraint.activate([
            progressLabel.centerXAnchor.constraint(equalTo: progressContainer.centerXAnchor),
            progressLabel.centerYAnchor.constraint(equalTo: progressContainer.centerYAnchor)
        ])

        // 失败重试浮层（深色磨砂卡片，不影响左右滑看其他图片）
        errorCard.translatesAutoresizingMaskIntoConstraints = false
        errorCard.backgroundColor = UIColor.black.withAlphaComponent(0.78)
        errorCard.layer.cornerRadius = 18
        errorCard.layer.borderWidth = 0.8
        errorCard.layer.borderColor = UIColor.white.withAlphaComponent(0.18).cgColor
        errorCard.isHidden = true

        errorStack.axis = .vertical
        errorStack.alignment = .center
        errorStack.spacing = 12
        errorStack.translatesAutoresizingMaskIntoConstraints = false

        let icon = UIImageView(image: UIImage(systemName: "exclamationmark.triangle"))
        icon.tintColor = UIColor.white.withAlphaComponent(0.85)
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 32, weight: .medium)
        errorStack.addArrangedSubview(icon)

        errorLabel.font = .systemFont(ofSize: 14, weight: .regular)
        errorLabel.textColor = UIColor.white.withAlphaComponent(0.90)
        errorLabel.numberOfLines = 3
        errorLabel.textAlignment = .center
        errorStack.addArrangedSubview(errorLabel)

        var retryConfig = UIButton.Configuration.filled()
        retryConfig.title = "重新加载"
        retryConfig.baseBackgroundColor = UIColor(C.bar)
        retryConfig.baseForegroundColor = .white
        retryConfig.cornerStyle = .capsule
        retryConfig.contentInsets = NSDirectionalEdgeInsets(top: 9, leading: 20, bottom: 9, trailing: 20)
        retryButton.configuration = retryConfig
        retryButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        retryButton.addTarget(self, action: #selector(handleRetry), for: .touchUpInside)
        errorStack.addArrangedSubview(retryButton)

        errorCard.addSubview(errorStack)
        view.addSubview(errorCard)
        NSLayoutConstraint.activate([
            errorStack.topAnchor.constraint(equalTo: errorCard.topAnchor, constant: 20),
            errorStack.bottomAnchor.constraint(equalTo: errorCard.bottomAnchor, constant: -20),
            errorStack.leadingAnchor.constraint(equalTo: errorCard.leadingAnchor, constant: 22),
            errorStack.trailingAnchor.constraint(equalTo: errorCard.trailingAnchor, constant: -22),
            errorCard.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            errorCard.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            errorCard.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 32),
            errorCard.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -32)
        ])
    }

    private func setupGestures() {
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        scrollView.addGestureRecognizer(singleTap)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleDismissPan(_:)))
        pan.delegate = self
        view.addGestureRecognizer(pan)
    }

    private func startLoading() {
        loadTask?.cancel()
        progressCancellable?.cancel()
        progressCancellable = nil
        errorCard.isHidden = true
        highestProgress = 0.06

        // 1. L1 内存高清图命中 -> 0ms 秒出
        if let full = AttachmentMediaCache.shared.cachedFullImage(for: item) {
            hasFullImage = true
            imageView.image = full
            progressContainer.isHidden = true
            layoutImageViewToFit()
            return
        }

        // 2. 若缩略图或渐进预览已在内存，先立即垫底显示，杜绝黑屏等待
        if let thumb = AttachmentMediaCache.shared.cachedPlaceholderImage(for: item) {
            imageView.image = thumb
            layoutImageViewToFit()
        }

        // 3. 若磁盘无缓存，显示实时下载进度环（Combine 精准响应，0 空转轮询）；
        // 若已落盘但尚未有缩略图占位，短暂显示「解码」环避免纯黑空等
        let isCachedOnDisk = AttachmentMediaCache.shared.cachedFileURL(for: item) != nil
        if !isCachedOnDisk {
            progressContainer.isHidden = false
            updateProgressRing(AttachmentMediaCache.shared.progressByKey[item.cacheKey] ?? 0.06)
            startObservingProgress()
        } else if imageView.image == nil {
            progressContainer.isHidden = false
            updateProgressRing(1.0)
        } else {
            progressContainer.isHidden = true
        }

        let targetItem = item
        loadTask = Task { [weak self] in
            do {
                let decoded = try await AttachmentMediaCache.shared.loadFullImage(
                    for: targetItem,
                    priority: URLSessionTask.highPriority
                )
                guard !Task.isCancelled, let self else { return }
                self.hasFullImage = true
                self.loadTask = nil
                self.progressCancellable?.cancel()
                self.progressCancellable = nil
                self.progressContainer.isHidden = true
                self.errorCard.isHidden = true
                let wasZoomed = self.scrollView.zoomScale > 1.02
                let prevImageSize = self.imageView.image?.size ?? .zero
                let sameAspect: Bool = {
                    guard prevImageSize.width > 0, prevImageSize.height > 0,
                          decoded.size.width > 0, decoded.size.height > 0 else { return false }
                    let r1 = prevImageSize.width / prevImageSize.height
                    let r2 = decoded.size.width / decoded.size.height
                    return abs(r1 - r2) / max(0.001, r1) < 0.02
                }()
                let transitionDuration: TimeInterval = (isCachedOnDisk || UIAccessibility.isReduceMotionEnabled) ? 0.0 : 0.16
                UIView.transition(with: self.imageView, duration: transitionDuration, options: .transitionCrossDissolve) {
                    if wasZoomed && sameAspect {
                        self.imageView.image = decoded
                    } else if wasZoomed {
                        let savedScale = self.scrollView.zoomScale
                        let oldContent = self.scrollView.contentSize
                        let centerXFrac = oldContent.width > 0 ? (self.scrollView.contentOffset.x + self.scrollView.bounds.width * 0.5) / oldContent.width : 0.5
                        let centerYFrac = oldContent.height > 0 ? (self.scrollView.contentOffset.y + self.scrollView.bounds.height * 0.5) / oldContent.height : 0.5
                        self.scrollView.zoomScale = 1.0
                        self.imageView.image = decoded
                        self.layoutImageViewToFit()
                        self.scrollView.zoomScale = savedScale
                        self.centerImageView()
                        let newContent = self.scrollView.contentSize
                        let targetX = max(0, min(newContent.width - self.scrollView.bounds.width, centerXFrac * newContent.width - self.scrollView.bounds.width * 0.5))
                        let targetY = max(0, min(newContent.height - self.scrollView.bounds.height, centerYFrac * newContent.height - self.scrollView.bounds.height * 0.5))
                        self.scrollView.contentOffset = CGPoint(x: targetX, y: targetY)
                    } else {
                        self.imageView.image = decoded
                        self.layoutImageViewToFit()
                    }
                }
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.loadTask = nil
                self.progressCancellable?.cancel()
                self.progressCancellable = nil
                self.progressContainer.isHidden = true
                if !self.hasFullImage {
                    self.errorLabel.text = self.imageView.image == nil
                        ? error.localizedDescription
                        : "原图加载失败：\(error.localizedDescription)"
                    self.errorCard.isHidden = false
                }
            }
        }
    }

    private func startObservingProgress() {
        let key = item.cacheKey
        progressCancellable?.cancel()
        progressCancellable = AttachmentMediaCache.shared.progressDidChange
            .filter { $0.key == key }
            .sink { [weak self] update in
                guard let self, !self.progressContainer.isHidden else { return }
                if let ratio = update.ratio {
                    self.updateProgressRing(ratio)
                } else if self.highestProgress >= 0.90 {
                    // 下载已完成、正在解码：锁定在 100%「解码」态，绝不回跳到 8%
                    self.updateProgressRing(1.0)
                }
            }
    }

    private func updateProgressRing(_ ratio: Double) {
        let monotonic = max(highestProgress, min(1.0, ratio))
        highestProgress = monotonic
        progressRingFill.strokeEnd = CGFloat(monotonic)
        let pct = Int((monotonic * 100).rounded())
        progressLabel.text = pct >= 100 ? "解码" : "\(pct)%"
    }

    private func layoutImageViewToFit() {
        let boundsSize = scrollView.bounds.size
        guard boundsSize.width > 0, boundsSize.height > 0 else { return }
        guard let imgSize = imageView.image?.size, imgSize.width > 0, imgSize.height > 0 else {
            imageView.frame = CGRect(origin: .zero, size: boundsSize)
            scrollView.contentSize = boundsSize
            return
        }
        let scale = min(boundsSize.width / imgSize.width, boundsSize.height / imgSize.height)
        let fitted = CGSize(width: max(1, imgSize.width * scale), height: max(1, imgSize.height * scale))
        imageView.frame = CGRect(origin: .zero, size: fitted)
        scrollView.contentSize = fitted
        centerImageView()
    }

    private func centerImageView() {
        let boundsSize = scrollView.bounds.size
        var frame = imageView.frame
        frame.origin.x = frame.size.width < boundsSize.width ? (boundsSize.width - frame.size.width) / 2.0 : 0
        frame.origin.y = frame.size.height < boundsSize.height ? (boundsSize.height - frame.size.height) / 2.0 : 0
        imageView.frame = frame
    }

    // MARK: - UIScrollViewDelegate

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        imageView.image != nil ? imageView : nil
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerImageView()
    }

    // MARK: - Gestures

    @objc private func handleSingleTap() {
        onToggleChrome()
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        guard imageView.image != nil else { return }
        let animateSpring: (@escaping () -> Void) -> Void = { block in
            if UIAccessibility.isReduceMotionEnabled {
                block()
            } else {
                UIView.animate(
                    withDuration: 0.32,
                    delay: 0,
                    usingSpringWithDamping: 0.86,
                    initialSpringVelocity: 0.5,
                    options: [.allowUserInteraction, .beginFromCurrentState],
                    animations: block
                )
            }
        }
        if scrollView.zoomScale > 1.05 {
            animateSpring {
                self.scrollView.setZoomScale(1.0, animated: false)
                self.centerImageView()
            }
        } else {
            let point = gesture.location(in: imageView)
            // 自适应画面长宽比：横图竖屏双击自动刚好填满屏高，竖图则平滑放大至 2.4×
            let fillShortAxisScale: CGFloat = {
                guard imageView.bounds.width > 1, imageView.bounds.height > 1 else { return 2.5 }
                let sx = scrollView.bounds.width / imageView.bounds.width
                let sy = scrollView.bounds.height / imageView.bounds.height
                return max(sx, sy)
            }()
            let targetScale = max(2.2, min(3.4, max(2.4, fillShortAxisScale)))
            let w = scrollView.bounds.width / targetScale
            let h = scrollView.bounds.height / targetScale
            let maxX = max(0, imageView.bounds.width - w)
            let maxY = max(0, imageView.bounds.height - h)
            let clampedX = max(0, min(point.x - w / 2, maxX))
            let clampedY = max(0, min(point.y - h / 2, maxY))
            let zoomRect = CGRect(x: clampedX, y: clampedY, width: w, height: h)
            animateSpring {
                self.scrollView.zoom(to: zoomRect, animated: false)
                self.centerImageView()
            }
        }
    }

    @objc private func handleRetry() {
        Haptics.selection()
        startLoading()
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
        guard scrollView.zoomScale <= 1.02 else { return false }
        let v = pan.velocity(in: view)
        return v.y > 40 && abs(v.y) > abs(v.x) * 1.6
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        false
    }

    @objc private func handleDismissPan(_ pan: UIPanGestureRecognizer) {
        let t = pan.translation(in: view)
        let v = pan.velocity(in: view)
        switch pan.state {
        case .changed:
            let progress = max(0, min(1, t.y / max(220, view.bounds.height * 0.42)))
            let scale = max(0.55, 1.0 - progress * 0.36)
            scrollView.transform = CGAffineTransform(translationX: t.x * 0.65, y: max(0, t.y))
                .scaledBy(x: scale, y: scale)
            onDragDismissProgress(progress)
        case .ended:
            if t.y > 95 || v.y > 680 {
                onDismiss()
            } else {
                UIView.animate(
                    withDuration: 0.25,
                    delay: 0,
                    usingSpringWithDamping: 0.85,
                    initialSpringVelocity: 0.4,
                    options: [.allowUserInteraction]
                ) {
                    self.scrollView.transform = .identity
                }
                onDragDismissProgress(0)
            }
        case .cancelled, .failed:
            UIView.animate(
                withDuration: 0.22,
                delay: 0,
                usingSpringWithDamping: 0.88,
                initialSpringVelocity: 0.3,
                options: [.allowUserInteraction]
            ) {
                self.scrollView.transform = .identity
            }
            onDragDismissProgress(0)
        default:
            break
        }
    }
}
