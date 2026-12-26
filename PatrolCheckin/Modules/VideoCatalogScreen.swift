import AudioToolbox
@preconcurrency import MobileVLCKit
import Photos
import SwiftUI
import UIKit

@MainActor
final class CameraLiveURLPrefetcher {
    static let shared = CameraLiveURLPrefetcher()

    enum ConsumeResult {
        case hit(url: URL, at: Date, fromCache: Bool)
        case failed(Error, speculative: Bool)
        case miss
    }

    private struct InFlightEntry {
        let id: UUID
        let speculative: Bool
        let startedAt: Date
        let task: Task<Result<(url: URL, at: Date), Error>, Never>
    }

    private let cacheTTL: TimeInterval = 6.0
    private var generation: UInt64 = 0
    private var inFlight: [String: InFlightEntry] = [:]
    private var cached: [String: (url: URL, at: Date, speculative: Bool)] = [:]
    private var claimedInFlightIDs: Set<UUID> = []

    private func cacheKey(_ cameraID: String) -> String {
        "\(Net.server)|\(cameraID)"
    }

    func prefetch(camera: GenericRow, speculative: Bool = false) {
        let cameraID = Net.str(camera.raw, "cameraIndexCode")
        guard !cameraID.isEmpty else { return }
        let key = cacheKey(cameraID)
        if let hit = cached[key], Date().timeIntervalSince(hit.at) < cacheTTL { return }
        if let existing = inFlight[key] {
            // 前台显式取流命中仍在后台排队的低优推测预取时，立刻取消旧任务并升级为前台连接池（允许续签与断连重试）
            if !speculative && existing.speculative && !claimedInFlightIDs.contains(existing.id) {
                existing.task.cancel()
                inFlight.removeValue(forKey: key)
            } else {
                return
            }
        }
        let liveFallback = CameraStreamAddress.parse(Net.str(camera.raw, "url"))
        let taskID = UUID()
        let gen = generation
        let ttl = cacheTTL
        let startedAt = Date()
        let task = Task<Result<(url: URL, at: Date), Error>, Never> { [weak self] in
            defer {
                if self?.inFlight[key]?.id == taskID {
                    self?.inFlight.removeValue(forKey: key)
                }
                self?.claimedInFlightIDs.remove(taskID)
            }
            do {
                let response = try await Net.shared.queryJSON(
                    "SIPAIIS_Visual/work/camera/getCameraPreview.do",
                    ["indexCode": cameraID, "type": "hikvision", "previewType": "rtsp"],
                    background: speculative,
                    timeoutInterval: speculative ? 5.5 : 8.0,
                    allowSpeculativeRelogin: !speculative,
                    retryOnConnectionLost: !speculative
                )
                try Task.checkCancellation()
                let address = try CameraStreamAddress.fromResponse(response, liveFallback: liveFallback)
                guard CameraStreamAddress.isRTSP(address) else {
                    return .failure(APIError.message(CameraStreamAddress.incompatibleMessage(for: address)))
                }
                // Measure token freshness from request start so slow HTTP responses never stretch single-use TTL
                if let self, self.generation == gen, !self.claimedInFlightIDs.contains(taskID),
                   Date().timeIntervalSince(startedAt) < ttl {
                    self.cached[key] = (address, startedAt, speculative)
                }
                return .success((address, startedAt))
            } catch {
                return .failure(error)
            }
        }
        inFlight[key] = InFlightEntry(id: taskID, speculative: speculative, startedAt: startedAt, task: task)
    }

    func cancelSpeculativePrefetches(except cameraID: String? = nil) {
        let keepKey = cameraID.flatMap { $0.isEmpty ? nil : cacheKey($0) }
        for (key, entry) in inFlight where entry.speculative && key != keepKey && !claimedInFlightIDs.contains(entry.id) {
            entry.task.cancel()
            inFlight.removeValue(forKey: key)
        }
    }

    func consume(cameraID: String) async -> ConsumeResult {
        guard !cameraID.isEmpty else { return .miss }
        let key = cacheKey(cameraID)
        if let hit = cached.removeValue(forKey: key), Date().timeIntervalSince(hit.at) < cacheTTL {
            return .hit(url: hit.url, at: hit.at, fromCache: true)
        }
        // 保留 inFlight 条目直到完成（由 claimedInFlightIDs 阻止并发双消费），确保 clear() 可随时取消在途 HTTP 请求
        if let entry = inFlight[key], !claimedInFlightIDs.contains(entry.id) {
            claimedInFlightIDs.insert(entry.id)
            let gen = generation
            let result = await withTaskCancellationHandler {
                await entry.task.value
            } onCancel: {
                entry.task.cancel()
            }
            guard generation == gen else { return .miss }
            switch result {
            case .success(let hit):
                let age = Date().timeIntervalSince(hit.at)
                if age < cacheTTL {
                    cached.removeValue(forKey: key)
                    return .hit(url: hit.url, at: hit.at, fromCache: entry.speculative || age > 1.5)
                }
                return .miss
            case .failure(let error):
                if error is CancellationError { return .miss }
                return .failed(error, speculative: entry.speculative)
            }
        }
        return .miss
    }

    func clear() {
        generation &+= 1
        for entry in inFlight.values { entry.task.cancel() }
        inFlight.removeAll()
        cached.removeAll()
        claimedInFlightIDs.removeAll()
    }
}

@MainActor
enum CameraUserPreferences {
    private static let mutedKey = "com.patrol.checkin.camera.isMuted"
    private static let hwDecodeKey = "com.patrol.checkin.camera.preferHardwareDecode"
    private static let fillFullscreenKey = "com.patrol.checkin.camera.fillFullscreen"
    private static let motionSensitivityKey = "com.patrol.checkin.camera.motionSensitivity"
    private static let motionAlertSoundKey = "com.patrol.checkin.camera.motionAlertSound"
    private static let motionAutoRecordClipKey = "com.patrol.checkin.camera.motionAutoRecordClip"
    private static let softwareDecodeMapTTL: TimeInterval = 24 * 60 * 60

    private static var cachedFavStorageKey = ""
    private static var cachedFavKeys: Set<String> = []
    private static var cachedRecentStorageKey = ""
    private static var cachedRecentKeys: [String] = []
    private static var cachedSoftStorageKey = ""
    private static var cachedSoftDecodeMap: [String: TimeInterval] = [:]

    static var isMuted: Bool {
        get { UserDefaults.standard.bool(forKey: mutedKey) }
        set { UserDefaults.standard.set(newValue, forKey: mutedKey) }
    }

    static var preferHardwareDecode: Bool {
        get {
            if UserDefaults.standard.object(forKey: hwDecodeKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: hwDecodeKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: hwDecodeKey) }
    }

    static var fillFullscreen: Bool {
        get {
            if UserDefaults.standard.object(forKey: fillFullscreenKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: fillFullscreenKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: fillFullscreenKey) }
    }

    static var motionSensitivity: MotionSensitivity {
        get {
            guard let raw = UserDefaults.standard.string(forKey: motionSensitivityKey),
                  let parsed = MotionSensitivity(rawValue: raw) else { return .medium }
            return parsed
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: motionSensitivityKey) }
    }

    static var motionAlertSound: Bool {
        get {
            if UserDefaults.standard.object(forKey: motionAlertSoundKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: motionAlertSoundKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: motionAlertSoundKey) }
    }

    static var motionAutoRecordClip: Bool {
        get {
            if UserDefaults.standard.object(forKey: motionAutoRecordClipKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: motionAutoRecordClipKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: motionAutoRecordClipKey) }
    }

    static var favoriteStorageKey: String {
        "com.patrol.checkin.favoriteCameras.\(Net.server).\(Net.shared.userid)"
    }

    static var recentStorageKey: String {
        "com.patrol.checkin.recentCameras.\(Net.server).\(Net.shared.userid)"
    }

    private static var softwareDecodeStorageKey: String {
        "com.patrol.checkin.camera.softDecodeMap.\(Net.server).\(Net.shared.userid)"
    }

    private static var lastUnitStorageKey: String {
        "com.patrol.checkin.camera.lastUnit.\(Net.server).\(Net.shared.userid)"
    }

    static var lastSelectedUnitID: String? {
        get {
            let val = UserDefaults.standard.string(forKey: lastUnitStorageKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return val.isEmpty ? nil : val
        }
        set {
            let trimmed = newValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if trimmed.isEmpty {
                UserDefaults.standard.removeObject(forKey: lastUnitStorageKey)
            } else {
                UserDefaults.standard.set(trimmed, forKey: lastUnitStorageKey)
            }
        }
    }

    static func cameraKey(_ camera: GenericRow) -> String {
        let code = Net.str(camera.raw, "cameraIndexCode")
        return code.isEmpty ? camera.id : code
    }

    private static func loadSoftDecodeMap() -> [String: TimeInterval] {
        let sk = softwareDecodeStorageKey
        if cachedSoftStorageKey == sk { return cachedSoftDecodeMap }
        cachedSoftStorageKey = sk
        let raw = UserDefaults.standard.dictionary(forKey: sk) as? [String: TimeInterval] ?? [:]
        let cutoff = Date().timeIntervalSince1970 - softwareDecodeMapTTL
        cachedSoftDecodeMap = raw.filter { $0.value >= cutoff }
        return cachedSoftDecodeMap
    }

    /// Per-camera software-decode preference (24h TTL) so one H.265/problematic channel never poisons all other cameras.
    static func prefersSoftwareDecode(for camera: GenericRow) -> Bool {
        let key = cameraKey(camera)
        guard !key.isEmpty else { return false }
        let map = loadSoftDecodeMap()
        guard let savedAt = map[key] else { return false }
        return Date().timeIntervalSince1970 - savedAt < softwareDecodeMapTTL
    }

    static func setPrefersSoftwareDecode(_ enabled: Bool, for camera: GenericRow) {
        let key = cameraKey(camera)
        guard !key.isEmpty else { return }
        var map = loadSoftDecodeMap()
        let cutoff = Date().timeIntervalSince1970 - softwareDecodeMapTTL
        map = map.filter { $0.value >= cutoff }
        if enabled {
            map[key] = Date().timeIntervalSince1970
        } else {
            map.removeValue(forKey: key)
        }
        cachedSoftStorageKey = softwareDecodeStorageKey
        cachedSoftDecodeMap = map
        UserDefaults.standard.set(map, forKey: softwareDecodeStorageKey)
    }

    static func favoriteKeys() -> Set<String> {
        let sk = favoriteStorageKey
        if cachedFavStorageKey != sk {
            cachedFavStorageKey = sk
            cachedFavKeys = Set(UserDefaults.standard.stringArray(forKey: sk) ?? [])
        }
        return cachedFavKeys
    }

    static func isFavorite(_ camera: GenericRow) -> Bool {
        favoriteKeys().contains(cameraKey(camera))
    }

    @discardableResult
    static func toggleFavorite(_ camera: GenericRow) -> Bool {
        let key = cameraKey(camera)
        var set = favoriteKeys()
        let nowFavorite: Bool
        if set.contains(key) {
            set.remove(key)
            nowFavorite = false
        } else {
            set.insert(key)
            nowFavorite = true
        }
        cachedFavStorageKey = favoriteStorageKey
        cachedFavKeys = set
        UserDefaults.standard.set(Array(set), forKey: favoriteStorageKey)
        return nowFavorite
    }

    static func recentKeys() -> [String] {
        let sk = recentStorageKey
        if cachedRecentStorageKey != sk {
            cachedRecentStorageKey = sk
            cachedRecentKeys = UserDefaults.standard.stringArray(forKey: sk) ?? []
        }
        return cachedRecentKeys
    }

    static func recordRecent(_ camera: GenericRow) {
        let key = cameraKey(camera)
        guard !key.isEmpty else { return }
        var list = recentKeys().filter { $0 != key }
        list.insert(key, at: 0)
        if list.count > 6 { list = Array(list.prefix(6)) }
        cachedRecentStorageKey = recentStorageKey
        cachedRecentKeys = list
        UserDefaults.standard.set(list, forKey: recentStorageKey)
    }

    static func quadWallKeys(unit: String) -> [String] {
        let key = "com.patrol.checkin.quadWall.\(Net.server).\(Net.shared.userid).\(unit)"
        return UserDefaults.standard.stringArray(forKey: key) ?? []
    }

    static func saveQuadWallKeys(_ keys: [String], unit: String) {
        let key = "com.patrol.checkin.quadWall.\(Net.server).\(Net.shared.userid).\(unit)"
        UserDefaults.standard.set(Array(keys.prefix(4)), forKey: key)
    }
}

@MainActor
private final class CameraThumbnailCache: ObservableObject {
    static let shared = CameraThumbnailCache()
    @Published private(set) var revision = 0

    private let memory = NSCache<NSString, UIImage>()
    private var loadingKeys: Set<String> = []
    private var missingKeys: Set<String> = []
    private var cacheEpoch: UInt64 = 0
    private let diskDirectory: URL?
    private let ioQueue = DispatchQueue(label: "com.patrol.checkin.camera-thumbs.io", qos: .utility)
    private let maxDiskBytes: Int64 = 10 * 1024 * 1024
    private var lastBudgetEnforceUptime: TimeInterval = 0
    nonisolated(unsafe) private var memoryWarningObserver: NSObjectProtocol?

    private init() {
        memory.countLimit = 80
        memory.totalCostLimit = 12 * 1024 * 1024
        if let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let dir = caches.appendingPathComponent("PatrolCameraThumbs", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            diskDirectory = dir
        } else {
            diskDirectory = nil
        }
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.clearMemoryOnly()
            }
        }
    }

    deinit {
        if let obs = memoryWarningObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    private static func safeFileName(for key: String) -> String {
        var hash: UInt64 = 14695981039346656037
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        let cleaned = key.unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-" }
            .prefix(24)
        let prefix = String(String.UnicodeScalarView(cleaned))
        return "\(prefix)_\(String(hash, radix: 16)).jpg"
    }

    private func fileURL(for key: String) -> URL? {
        guard !key.isEmpty, let dir = diskDirectory else { return nil }
        return dir.appendingPathComponent(Self.safeFileName(for: key))
    }

    func cachedImage(for camera: GenericRow) -> UIImage? {
        let key = CameraUserPreferences.cameraKey(camera)
        guard !key.isEmpty else { return nil }
        return memory.object(forKey: key as NSString)
    }

    func preload(cameras: [GenericRow]) {
        guard diskDirectory != nil else { return }
        var pairs: [(String, URL)] = []
        for camera in cameras {
            let key = CameraUserPreferences.cameraKey(camera)
            guard !key.isEmpty,
                  memory.object(forKey: key as NSString) == nil,
                  !loadingKeys.contains(key),
                  !missingKeys.contains(key),
                  let url = fileURL(for: key) else { continue }
            loadingKeys.insert(key)
            pairs.append((key, url))
            if pairs.count >= 40 { break }
        }
        guard !pairs.isEmpty else { return }
        let expectedEpoch = cacheEpoch
        ioQueue.async { [weak self] in
            var decoded: [(String, UIImage)] = []
            var absent: [String] = []
            for (key, url) in pairs {
                if let data = try? Data(contentsOf: url), let raw = UIImage(data: data) {
                    let prepared = raw.preparingForDisplay() ?? raw
                    decoded.append((key, prepared))
                } else {
                    absent.append(key)
                }
            }
            let loaded = decoded
            let absentKeys = absent
            let finishedKeys = pairs.map(\.0)
            Task { @MainActor [weak self] in
                guard let self else { return }
                for key in finishedKeys { self.loadingKeys.remove(key) }
                guard self.cacheEpoch == expectedEpoch else { return }
                for k in absentKeys { self.missingKeys.insert(k) }
                guard !loaded.isEmpty else { return }
                for (key, img) in loaded {
                    self.missingKeys.remove(key)
                    let cost = Int(img.size.width * img.size.height * img.scale * img.scale * 4)
                    self.memory.setObject(img, forKey: key as NSString, cost: max(1, cost))
                }
                self.revision &+= 1
            }
        }
    }

    func store(_ image: UIImage, for camera: GenericRow) {
        let key = CameraUserPreferences.cameraKey(camera)
        guard !key.isEmpty else { return }
        missingKeys.remove(key)
        let targetURL = fileURL(for: key)
        let dir = diskDirectory
        let budget = maxDiskBytes
        let expectedEpoch = cacheEpoch
        let nowUp = ProcessInfo.processInfo.systemUptime
        let shouldEnforceBudget = (nowUp - lastBudgetEnforceUptime) >= 15.0
        if shouldEnforceBudget { lastBudgetEnforceUptime = nowUp }
        ioQueue.async { [weak self] in
            let maxWidth: CGFloat = 320
            let scaleRatio = image.size.width > maxWidth ? (maxWidth / max(1, image.size.width)) : 1.0
            let targetSize = CGSize(
                width: max(1, round(image.size.width * scaleRatio)),
                height: max(1, round(image.size.height * scaleRatio))
            )
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1.0
            format.opaque = true
            let resized = UIGraphicsImageRenderer(size: targetSize, format: format).image { _ in
                image.draw(in: CGRect(origin: .zero, size: targetSize))
            }
            let prepared = resized.preparingForDisplay() ?? resized
            if let targetURL, let jpeg = resized.jpegData(compressionQuality: 0.72) {
                try? FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? jpeg.write(to: targetURL, options: .atomic)
                if shouldEnforceBudget {
                    Self.enforceDiskBudget(in: dir, maxBytes: budget)
                }
            }
            Task { @MainActor [weak self] in
                guard let self, self.cacheEpoch == expectedEpoch else { return }
                let cost = Int(targetSize.width * targetSize.height * 4)
                self.memory.setObject(prepared, forKey: key as NSString, cost: max(1, cost))
                self.revision &+= 1
            }
        }
    }

    func clearMemoryOnly() {
        memory.removeAllObjects()
    }

    func clear() {
        cacheEpoch &+= 1
        memory.removeAllObjects()
        loadingKeys.removeAll()
        missingKeys.removeAll()
        revision &+= 1
        let dir = diskDirectory
        ioQueue.async {
            Self.clearDiskDirectory(dir)
        }
    }

    func clearDiskAndWait() async {
        cacheEpoch &+= 1
        memory.removeAllObjects()
        loadingKeys.removeAll()
        missingKeys.removeAll()
        revision &+= 1
        let dir = diskDirectory
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            ioQueue.async {
                Self.clearDiskDirectory(dir)
                cont.resume()
            }
        }
    }

    nonisolated private static func enforceDiskBudget(in dir: URL?, maxBytes: Int64) {
        guard let dir else { return }
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: .skipsHiddenFiles) else { return }
        var total: Int64 = 0
        var items: [(url: URL, size: Int64, date: Date)] = []
        for url in urls {
            let vals = try? url.resourceValues(forKeys: Set(keys))
            let size = Int64(vals?.fileSize ?? 0)
            let date = vals?.contentModificationDate ?? .distantPast
            total += size
            items.append((url, size, date))
        }
        guard total > maxBytes else { return }
        items.sort { $0.date < $1.date }
        let target = Int64(Double(maxBytes) * 0.78)
        for item in items {
            if total <= target { break }
            try? fm.removeItem(at: item.url)
            total -= item.size
        }
    }

    nonisolated private static func clearDiskDirectory(_ dir: URL?) {
        guard let dir else { return }
        let fm = FileManager.default
        if let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for url in entries { try? fm.removeItem(at: url) }
        } else {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }
}

/// Leaf thumbnail observer so thumbnail disk loads never rebuild the entire `VideoCatalogScreen` list.
private struct CameraRowThumbnail: View {
    let camera: GenericRow
    let isFavorite: Bool
    let onlineState: Bool?
    @ObservedObject private var thumbCache = CameraThumbnailCache.shared

    var body: some View {
        let _ = thumbCache.revision
        let thumb = thumbCache.cachedImage(for: camera)
        ZStack(alignment: .bottomTrailing) {
            if let thumb {
                Image(uiImage: thumb)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 106, height: 60)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.6)
                    )
                    .overlay(alignment: .topLeading) {
                        if isFavorite {
                            Image(systemName: "star.fill")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(3.5)
                                .background(C.warnOrangeSolid, in: Circle())
                                .padding(4)
                        }
                    }
                    .overlay(alignment: .center) {
                        if onlineState != false {
                            Image(systemName: "play.fill")
                                .font(.system(size: 10.5, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(5.5)
                                .background(Color.black.opacity(0.48), in: Circle())
                        }
                    }
                    .opacity(onlineState == false ? 0.65 : 1.0)
            } else {
                let accentColor: Color = onlineState == false ? C.sub : (isFavorite ? C.warnOrange : C.barAccent)
                VStack(spacing: 3) {
                    Image(systemName: onlineState == false ? "video.slash.fill" : (isFavorite ? "star.circle.fill" : "video.fill"))
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(accentColor)
                    Text(onlineState == false ? "暂不可用" : "点击预览")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(onlineState == false ? C.sub : accentColor)
                        .lineLimit(1)
                }
                .frame(width: 106, height: 60)
                .background(
                    accentColor.opacity(0.11),
                    in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(accentColor.opacity(0.18), lineWidth: 0.6)
                )
            }
            if let onlineState {
                Circle()
                    .fill(onlineState ? C.okGreen : C.mutedIcon)
                    .frame(width: 10, height: 10)
                    .overlay(Circle().stroke(C.surface, lineWidth: 1.8))
                    .offset(x: 2, y: 2)
            }
        }
    }
}

/// 匹配视频监控卡片真实比例的轻量骨架屏（左侧 106×60 16:9 缩略图 + 右侧标题/状态占位）
private struct CameraCatalogSkeletonList: View {
    let count: Int
    @State private var pulse = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 8) {
            ForEach(0..<count, id: \.self) { idx in
                HStack(spacing: 11) {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Color(uiColor: .tertiarySystemFill))
                        .frame(width: 106, height: 60)
                    VStack(alignment: .leading, spacing: 8) {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Color(uiColor: .tertiarySystemFill))
                            .frame(width: idx.isMultiple(of: 2) ? 148 : 122, height: 14)
                        Capsule()
                            .fill(Color(uiColor: .quaternarySystemFill))
                            .frame(width: 48, height: 18)
                    }
                    Spacer(minLength: 4)
                    Circle()
                        .fill(Color(uiColor: .quaternarySystemFill))
                        .frame(width: 18, height: 18)
                        .padding(.trailing, 10)
                }
                .padding(.leading, 10)
                .padding(.trailing, 6)
                .padding(.vertical, 9)
                .elevatedCard(cornerRadius: 13, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
            }
        }
        .opacity(pulse ? 0.55 : 1.0)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
        .accessibilityElement(children: .ignore)
    }
}

/// Real-time verified camera availability store (never trusts DB `active=1` as online).
/// Performs bounded lightweight JSON `getCameraPreview.do` probes (0 RTSP channels opened)
/// and records live playback success/failure so offline cameras are accurately flagged & sunk to bottom.
/// 高频探活计数隔离对象：每检测 1 路只刷新顶部单行标题栏，绝不触发整个 iOS 15 `UITableView` 60 次全表 diff 卡死
@MainActor
final class CameraReachabilityProgress: ObservableObject {
    @Published var isProbing = false
    @Published var probedCount = 0
    @Published var totalProbeCount = 0
}

@MainActor
final class CameraReachabilityStore: ObservableObject {
    static let shared = CameraReachabilityStore()

    private struct Entry: Codable {
        let isOnline: Bool
        let updatedAt: Date
    }

    @Published private(set) var revision = 0
    let progress = CameraReachabilityProgress()
    var isProbing: Bool { progress.isProbing }
    private(set) var probingKeys: Set<String> = []

    private var entries: [String: Entry] = [:]
    private var inconclusiveUntil: [String: Date] = [:]
    private var activeProbeTask: Task<Void, Never>?
    private var activeProbeToken = UUID()
    private var pendingExtraCameras: [GenericRow] = []
    private var loadedNamespace = ""
    private var hydrationTask: Task<Void, Never>?
    private var persistTask: Task<Void, Never>?
    private let onlineTTL: TimeInterval = 5 * 60
    private let offlineTTL: TimeInterval = 3 * 60
    private let swrDisplayTTL: TimeInterval = 24 * 60 * 60
    private let inconclusiveTTL: TimeInterval = 90

    private init() {}

    private func storageKey(for camera: GenericRow) -> String {
        let key = CameraUserPreferences.cameraKey(camera)
        guard !key.isEmpty else { return "" }
        return "\(Net.server)|\(key)"
    }

    func hydrateFromDiskIfNeeded() {
        let ns = DiskSWRCache.currentNamespace()
        guard loadedNamespace != ns else { return }
        loadedNamespace = ns
        hydrationTask?.cancel()
        hydrationTask = nil
        if let memHit = DiskSWRCache.shared.peekMemory([String: Entry].self, namespace: ns, key: "camera_reachability", freshTTL: swrDisplayTTL, maxStaleTTL: swrDisplayTTL) {
            mergeHydrated(memHit.value)
            return
        }
        hydrationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if let hit = await DiskSWRCache.shared.load([String: Entry].self, namespace: ns, key: "camera_reachability", freshTTL: self.swrDisplayTTL, maxStaleTTL: self.swrDisplayTTL),
               !Task.isCancelled,
               self.loadedNamespace == ns {
                self.mergeHydrated(hit.value)
            }
            if self.loadedNamespace == ns {
                self.hydrationTask = nil
            }
        }
    }

    private func mergeHydrated(_ persisted: [String: Entry]) {
        let now = Date()
        var changed = false
        for (k, v) in persisted where now.timeIntervalSince(v.updatedAt) < swrDisplayTTL {
            if let existing = entries[k], existing.updatedAt >= v.updatedAt { continue }
            entries[k] = v
            changed = true
        }
        if changed { revision &+= 1 }
    }

    private func schedulePersist() {
        persistTask?.cancel()
        let ns = DiskSWRCache.currentNamespace()
        let snapshot = entries
        persistTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 600_000_000) } catch { return }
            let cutoff = Date().addingTimeInterval(-swrDisplayTTL)
            let pruned = snapshot.filter { $0.value.updatedAt >= cutoff }
            DiskSWRCache.shared.save(pruned, namespace: ns, key: "camera_reachability")
        }
    }

    func isProbing(_ camera: GenericRow) -> Bool {
        guard isProbing else { return false }
        let skey = storageKey(for: camera)
        return !skey.isEmpty && probingKeys.contains(skey)
    }

    func effectiveOnlineState(for camera: GenericRow) -> Bool? {
        let staticState = VideoCatalogScreen.resolveOnlineState(camera)
        if staticState == false { return false }
        let skey = storageKey(for: camera)
        if !skey.isEmpty, let entry = entries[skey] {
            if Date().timeIntervalSince(entry.updatedAt) < swrDisplayTTL {
                return entry.isOnline
            }
        }
        return staticState
    }

    /// 供四分屏起播判定：仅在 offlineTTL（3分钟）内确认过离线才跳过直接拉流，绝不被 20 小时前的陈旧离线记录误拦截
    func isRecentlyConfirmedOffline(for camera: GenericRow) -> Bool {
        if VideoCatalogScreen.resolveOnlineState(camera) == false { return true }
        let skey = storageKey(for: camera)
        guard !skey.isEmpty, let entry = entries[skey], !entry.isOnline else { return false }
        return Date().timeIntervalSince(entry.updatedAt) < offlineTTL
    }

    @discardableResult
    func mark(_ camera: GenericRow, online: Bool, flushImmediately: Bool = true) -> Bool {
        let skey = storageKey(for: camera)
        guard !skey.isEmpty else { return false }
        let changed = entries[skey]?.isOnline != online
        entries[skey] = Entry(isOnline: online, updatedAt: Date())
        schedulePersist()
        if changed && flushImmediately {
            revision &+= 1
        }
        return changed
    }

    func pauseProbing() {
        activeProbeTask?.cancel()
        activeProbeTask = nil
        activeProbeToken = UUID()
        pendingExtraCameras.removeAll()
        let wasProbing = progress.isProbing
        if progress.isProbing { progress.isProbing = false }
        if !probingKeys.isEmpty { probingKeys.removeAll() }
        if progress.probedCount != 0 { progress.probedCount = 0 }
        if progress.totalProbeCount != 0 { progress.totalProbeCount = 0 }
        if wasProbing { revision &+= 1 }
    }

    func clear(clearDisk: Bool = true) {
        activeProbeTask?.cancel()
        activeProbeTask = nil
        activeProbeToken = UUID()
        hydrationTask?.cancel()
        hydrationTask = nil
        persistTask?.cancel()
        persistTask = nil
        pendingExtraCameras.removeAll()
        entries.removeAll()
        inconclusiveUntil.removeAll()
        loadedNamespace = ""
        if clearDisk {
            DiskSWRCache.shared.remove(namespace: DiskSWRCache.currentNamespace(), key: "camera_reachability")
        }
        if progress.isProbing { progress.isProbing = false }
        if !probingKeys.isEmpty { probingKeys.removeAll() }
        if progress.probedCount != 0 { progress.probedCount = 0 }
        if progress.totalProbeCount != 0 { progress.totalProbeCount = 0 }
        revision &+= 1
    }

    /// Used by pagination so appending page 2+ never cancels in-flight page 1 probes.
    func probeAdditionalCameras(_ cameras: [GenericRow]) {
        if isProbing {
            pendingExtraCameras = cameras
        } else {
            probeCameras(cameras, force: false)
        }
    }

    func probeCameras(_ cameras: [GenericRow], force: Bool = false) {
        guard !ProcessInfo.processInfo.arguments.contains("--camera-playback-test"),
              !ProcessInfo.processInfo.arguments.contains("--ui-visual-audit") else { return }
        hydrateFromDiskIfNeeded()
        // Never fight an actively playing/resolving/transitioning PiP or live video session for NVR slots
        if !force && (FloatingCameraPIPManager.shared.isTransitioningOrActive || CameraAudioSessionCoordinator.shared.hasActivePlayback) {
            pauseProbing()
            return
        }
        // Always cancel any stale probe from a previous unit/search even if the new list has 0 candidates
        activeProbeTask?.cancel()
        activeProbeTask = nil
        pendingExtraCameras.removeAll()
        let token = UUID()
        activeProbeToken = token

        // 若冷启动磁盘探活缓存尚未读完，先等待毫秒级磁盘回填再过滤 TTL，彻底杜绝冷启动白白重测全部摄像头
        let pendingHydration = hydrationTask
        activeProbeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if let pendingHydration {
                await pendingHydration.value
                guard !Task.isCancelled, self.activeProbeToken == token else { return }
            }

            let activePipCameraID = FloatingCameraPIPManager.shared.activeStream?.cameraID
            let favs = CameraUserPreferences.favoriteKeys()
            let recents = Set(CameraUserPreferences.recentKeys())
            var seenSKeys = Set<String>()
            let filtered = cameras.filter { cam in
                let staticState = VideoCatalogScreen.resolveOnlineState(cam)
                if staticState == false { return false }
                let skey = self.storageKey(for: cam)
                guard !skey.isEmpty, seenSKeys.insert(skey).inserted else { return false }
                // 若先前误标为离线（entries[skey]?.isOnline == false），绝不能因 staticState == true 永久跳过复测导致 24h 假离线！
                if !force && staticState == true && self.entries[skey]?.isOnline != false { return false }
                let camKey = CameraUserPreferences.cameraKey(cam)
                if let activePipCameraID, !activePipCameraID.isEmpty, camKey == activePipCameraID { return false }
                if !force, let entry = self.entries[skey] {
                    let ttl = entry.isOnline ? self.onlineTTL : self.offlineTTL
                    if Date().timeIntervalSince(entry.updatedAt) < ttl { return false }
                }
                if !force, let coolUntil = self.inconclusiveUntil[skey], Date() < coolUntil {
                    return false
                }
                return true
            }
            // Probe recently played / favorited / thumbnailed / previously-online cameras first so playable channels jump to top fast
            let prioritized = filtered.sorted { a, b in
                let ka = CameraUserPreferences.cameraKey(a)
                let kb = CameraUserPreferences.cameraKey(b)
                let sa = self.storageKey(for: a)
                let sb = self.storageKey(for: b)
                let pa = (favs.contains(ka) ? 8 : 0)
                    + (recents.contains(ka) ? 4 : 0)
                    + (self.entries[sa]?.isOnline == true ? 2 : 0)
                    + (CameraThumbnailCache.shared.cachedImage(for: a) != nil ? 1 : 0)
                let pb = (favs.contains(kb) ? 8 : 0)
                    + (recents.contains(kb) ? 4 : 0)
                    + (self.entries[sb]?.isOnline == true ? 2 : 0)
                    + (CameraThumbnailCache.shared.cachedImage(for: b) != nil ? 1 : 0)
                return pa > pb
            }
            let candidates: [GenericRow] = Array(prioritized.prefix(60))
            if prioritized.count > 60 {
                self.pendingExtraCameras = Array(prioritized.dropFirst(60))
            }
            guard !candidates.isEmpty else {
                if self.activeProbeToken == token {
                    self.progress.isProbing = false
                    self.probingKeys.removeAll()
                    self.progress.probedCount = 0
                    self.progress.totalProbeCount = 0
                }
                return
            }
            let tasks: [(index: Int, code: String, camKey: String, skey: String, fallback: URL?)] = candidates.enumerated().map { idx, cam in
                let code = Net.str(cam.raw, "cameraIndexCode").trimmingCharacters(in: .whitespacesAndNewlines)
                let fallback = CameraStreamAddress.parse(Net.str(cam.raw, "url"))
                return (idx, code, CameraUserPreferences.cameraKey(cam), self.storageKey(for: cam), fallback)
            }
            self.probingKeys = Set(tasks.map(\.skey))
            self.progress.isProbing = true
            self.progress.probedCount = 0
            self.progress.totalProbeCount = tasks.count
            self.revision &+= 1

            var pendingChanges = false
            var lastFlush = Date()
            var completed = 0
            defer {
                if self.activeProbeToken == token {
                    self.progress.isProbing = false
                    self.probingKeys.removeAll()
                    self.progress.probedCount = 0
                    self.progress.totalProbeCount = 0
                    self.revision &+= 1
                    let extra = self.pendingExtraCameras
                    self.pendingExtraCameras.removeAll()
                    if !extra.isEmpty {
                        self.probeCameras(extra, force: false)
                    }
                }
            }
            // 与 6 连接 backgroundSession 池对齐并预留 2 条通道给预取/模块预热，防止 10 路风暴引发 2.5s 队列假超时与 NVR 503
            let maxConcurrent = 4
            var nextIndex = 0
            await withTaskGroup(of: (Int, Bool?).self) { group in
                @MainActor func enqueueNext() {
                    if !force && (FloatingCameraPIPManager.shared.isTransitioningOrActive || CameraAudioSessionCoordinator.shared.hasActivePlayback) {
                        return
                    }
                    let activePipID = FloatingCameraPIPManager.shared.activeStream?.cameraID
                    while nextIndex < tasks.count {
                        let item = tasks[nextIndex]
                        nextIndex += 1
                        if let activePipID, activePipID == item.camKey {
                            completed += 1
                            self.probingKeys.remove(item.skey)
                            self.progress.probedCount = completed
                            continue
                        }
                        group.addTask {
                            // 若当前用户正在加载前台接口或工单照片，轻微退让避免抢占慢服务端并发
                            if !force {
                                for _ in 0..<4 {
                                    let busy = await MainActor.run {
                                        Net.shared.hasActiveForegroundTraffic || AttachmentMediaCache.shared.hasActiveUserDownload
                                    }
                                    if !busy || Task.isCancelled { break }
                                    try? await Task.sleep(nanoseconds: 180_000_000)
                                }
                            }
                            if Task.isCancelled { return (item.index, nil) }
                            let ok = await Self.probeSingle(code: item.code, liveFallback: item.fallback)
                            return (item.index, ok)
                        }
                        return
                    }
                }
                for _ in 0..<min(maxConcurrent, tasks.count) {
                    enqueueNext()
                }
                for await (idx, online) in group {
                    if Task.isCancelled || self.activeProbeToken != token { break }
                    completed += 1
                    if candidates.indices.contains(idx) {
                        let cam = candidates[idx]
                        let skey = self.storageKey(for: cam)
                        self.probingKeys.remove(skey)
                        if let online {
                            if !skey.isEmpty { self.inconclusiveUntil.removeValue(forKey: skey) }
                            if self.mark(cam, online: online, flushImmediately: false) {
                                pendingChanges = true
                            }
                        } else if !skey.isEmpty {
                            self.inconclusiveUntil[skey] = Date().addingTimeInterval(self.inconclusiveTTL)
                            // 结果不确定时及时清除过期离线态（或主动重测时清除已过期的旧态），避免死抱 24h 陈旧假离线
                            if let old = self.entries[skey] {
                                let shouldClear = (!old.isOnline && (force || Date().timeIntervalSince(old.updatedAt) >= self.offlineTTL))
                                    || (old.isOnline && force && Date().timeIntervalSince(old.updatedAt) >= self.onlineTTL)
                                if shouldClear {
                                    self.entries.removeValue(forKey: skey)
                                    self.schedulePersist()
                                    pendingChanges = true
                                }
                            }
                        }
                    }
                    // 严格 400ms 节流合并 revision，避免批量上线时每 100ms 触发整表 SwiftUI List diff 卡顿
                    self.progress.probedCount = completed
                    let now = Date()
                    if completed >= tasks.count || now.timeIntervalSince(lastFlush) >= 0.40 {
                        if pendingChanges {
                            self.revision &+= 1
                            pendingChanges = false
                        }
                        lastFlush = now
                    }
                    enqueueNext()
                }
            }
        }
    }

    nonisolated static func isExplicitOfflineMessage(_ message: String) -> Bool {
        let msg = message.lowercased()
        return ["离线", "不在线", "未启用", "已停用", "不存在", "禁用", "通道关闭", "未配置", "无此设备"]
            .contains(where: { msg.contains($0) })
    }

    nonisolated private static func probeSingle(code: String, liveFallback: URL?) async -> Bool? {
        let rtspURL: URL
        if code.isEmpty {
            guard let liveFallback, CameraStreamAddress.isRTSP(liveFallback) else { return false }
            rtspURL = liveFallback
        } else {
            do {
                let response = try await Net.shared.queryJSON(
                    "SIPAIIS_Visual/work/camera/getCameraPreview.do",
                    ["indexCode": code, "type": "hikvision", "previewType": "rtsp"],
                    background: true,
                    timeoutInterval: 4.0,
                    allowSpeculativeRelogin: false,
                    retryOnConnectionLost: false
                )
                try Task.checkCancellation()
                let address = try CameraStreamAddress.fromResponse(response, liveFallback: liveFallback)
                guard CameraStreamAddress.isRTSP(address) else { return false }
                rtspURL = address
            } catch is CancellationError {
                return nil
            } catch {
                if Net.isUnconfirmedNetworkError(error) {
                    return nil
                }
                return Self.isExplicitOfflineMessage(error.localizedDescription) ? false : nil
            }
        }
        // Lightweight DESCRIBE-only RTSP probe (zero video stream bandwidth / zero NVR session contention).
        // Do NOT cache the probed URL in CameraLiveURLPrefetcher so single-use openUrl tokens are never reused.
        switch await RTSPStreamProber.probe(url: rtspURL, overallTimeout: 2.0) {
        case .online:
            return true
        case .offline:
            return false
        case .inconclusive:
            return nil
        }
    }
}

struct VideoCatalogScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject private var reachability = CameraReachabilityStore.shared
    @State private var query = ""
    @State private var selectedUnitID: String?
    @State private var rows: [GenericRow] = []
    @State private var totalCount: Int?
    @State private var selectedCamera: GenericRow?
    @State private var selectedCameraList: [GenericRow] = []
    @State private var pendingQuadDetailCamera: GenericRow?
    @State private var page = 0
    @State private var hasMore = true
    @State private var busy = false
    @State private var error: String?
    @State private var lastFailedWasNextPage = false
    @State private var loadedQuery = ""
    @State private var loadedUnit: String? = nil
    @State private var loadID = UUID()
    @State private var favoriteKeys: Set<String> = []
    @State private var recentKeys: [String] = []
    @State private var catalogCache: [String: [GenericRow]] = [:]
    @State private var catalogCacheOrder: [String] = []
    @State private var totalCache: [String: Int] = [:]
    @State private var lastViewedCameraID: String?
    @State private var lastSessionUsedFullscreen = false
    @State private var showQuadWall = false
    @State private var didInitialAppear = false

    private var activeUnitID: String {
        if let selectedUnitID { return selectedUnitID }
        if let saved = CameraUserPreferences.lastSelectedUnitID,
           app.orgUnits.contains(where: { $0.id == saved }) {
            return saved
        }
        return app.unit
    }

    private var activeOrgUnit: OrgUnit? {
        app.orgUnits.first { $0.id == activeUnitID }
    }

    private func cameraKey(_ camera: GenericRow) -> String {
        CameraUserPreferences.cameraKey(camera)
    }

    private func isFavorite(_ camera: GenericRow) -> Bool {
        favoriteKeys.contains(cameraKey(camera))
    }

    /// Single-pass partition so `body` never runs multiple filter passes per render.
    /// Keeps online cameras first, then unknown, then offline at the bottom (with favorites pinned within each group).
    private func computeDisplayedSnapshot() -> (items: [GenericRow], onlineCount: Int, offlineCount: Int) {
        _ = reachability.revision
        var onlineFavs: [GenericRow] = []
        var onlineRest: [GenericRow] = []
        var unknownFavs: [GenericRow] = []
        var unknownRest: [GenericRow] = []
        var offlineFavs: [GenericRow] = []
        var offlineRest: [GenericRow] = []
        for cam in rows {
            let fav = isFavorite(cam)
            switch cameraOnlineState(cam) {
            case true?:
                if fav { onlineFavs.append(cam) } else { onlineRest.append(cam) }
            case nil:
                if fav { unknownFavs.append(cam) } else { unknownRest.append(cam) }
            case false?:
                if fav { offlineFavs.append(cam) } else { offlineRest.append(cam) }
            }
        }
        let onlineTotal = onlineFavs.count + onlineRest.count
        let offlineTotal = offlineFavs.count + offlineRest.count
        let ordered = onlineFavs + onlineRest + unknownFavs + unknownRest + offlineFavs + offlineRest
        return (ordered, onlineTotal, offlineTotal)
    }

    private var displayedRows: [GenericRow] {
        computeDisplayedSnapshot().items
    }

    private var recentCameras: [GenericRow] {
        _ = reachability.revision
        guard query.isEmpty else { return [] }
        let lookup = Dictionary(rows.map { (cameraKey($0), $0) }, uniquingKeysWith: { first, _ in first })
        let matched = recentKeys.compactMap { lookup[$0] }
        let online = matched.filter { cameraOnlineState($0) == true }
        let unknown = matched.filter { cameraOnlineState($0) == nil }
        let offline = matched.filter { cameraOnlineState($0) == false }
        return online + unknown + offline
    }

    private func loadLocalPrefs() {
        let nextFavs = CameraUserPreferences.favoriteKeys()
        let nextRecent = CameraUserPreferences.recentKeys()
        if favoriteKeys != nextFavs { favoriteKeys = nextFavs }
        if recentKeys != nextRecent { recentKeys = nextRecent }
    }

    static func prewarmPlayer() {
        CameraStreamPlayer.prewarm()
    }

    @MainActor
    static func clearThumbnailCache() {
        CameraThumbnailCache.shared.clear()
    }

    @MainActor
    static func clearThumbnailCacheAndWait() async {
        await CameraThumbnailCache.shared.clearDiskAndWait()
    }

    @MainActor
    static func clearMemoryCaches() {
        CameraThumbnailCache.shared.clearMemoryOnly()
    }

    @MainActor
    static func clearPrefetchedStreamURLs() {
        CameraLiveURLPrefetcher.shared.clear()
    }

    @MainActor
    private static var sharedCatalogCache: [String: (rows: [GenericRow], total: Int?, savedAt: Date)] = [:]

    @MainActor
    static func clearSessionCaches(clearDisk: Bool = true) {
        sharedCatalogCache.removeAll()
        CameraLiveURLPrefetcher.shared.clear()
        CameraReachabilityStore.shared.clear(clearDisk: clearDisk)
        if clearDisk {
            CameraThumbnailCache.shared.clear()
        } else {
            CameraThumbnailCache.shared.clearMemoryOnly()
        }
        CameraVLCLogStore.shared.reset(capture: false)
        CameraVLCLogStore.shared.setCapturing(false)
    }

    private func toggleFavorite(_ camera: GenericRow) {
        Haptics.selection()
        CameraUserPreferences.toggleFavorite(camera)
        favoriteKeys = CameraUserPreferences.favoriteKeys()
    }

    private func openCamera(_ camera: GenericRow) {
        FloatingCameraPIPManager.shared.dismiss()
        reachability.pauseProbing()
        let code = Net.str(camera.raw, "cameraIndexCode")
        CameraLiveURLPrefetcher.shared.cancelSpeculativePrefetches(except: code)
        CameraLiveURLPrefetcher.shared.prefetch(camera: camera, speculative: false)
        CameraUserPreferences.recordRecent(camera)
        lastViewedCameraID = camera.id
        lastSessionUsedFullscreen = false
        selectedCameraList = displayedRows
        selectedCamera = camera
    }

    private func cameraOnlineState(_ camera: GenericRow) -> Bool? {
        reachability.effectiveOnlineState(for: camera)
    }

    nonisolated static func resolveOnlineState(_ camera: GenericRow) -> Bool? {
        // Explicit real-time online status keys
        for key in ["online", "isOnline", "cameraStatus", "onlineStatus", "is_online", "statusName"] {
            let val = Net.str(camera.raw, key).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if val.isEmpty { continue }
            if ["1", "true", "y", "yes", "online", "在线", "正常"].contains(val) { return true }
            if ["0", "false", "n", "no", "offline", "离线", "断开", "不在线", "停用", "禁用"].contains(val) { return false }
        }
        // Database enable/record flags (e.g. `active=1` in getStatusList.do only means enabled in DB, NOT online!)
        for key in ["active", "status", "state"] {
            let val = Net.str(camera.raw, key).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if val.isEmpty { continue }
            if ["0", "false", "n", "no", "offline", "inactive", "离线", "断开", "不在线", "停用", "禁用"].contains(val) { return false }
        }
        // Camera without Hikvision indexCode whose direct URL is non-RTSP (e.g. broken HTTP placeholder) is unavailable
        let code = Net.str(camera.raw, "cameraIndexCode").trimmingCharacters(in: .whitespacesAndNewlines)
        if code.isEmpty {
            let rawURL = Net.str(camera.raw, "url").trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawURL.isEmpty, let parsed = CameraStreamAddress.parse(rawURL), !CameraStreamAddress.isRTSP(parsed) {
                return false
            }
        }
        return nil
    }

    var body: some View {
        let snapshot = computeDisplayedSnapshot()
        let visibleRows = snapshot.items
        let onlineCnt = snapshot.onlineCount
        let offlineCnt = snapshot.offlineCount
        return VStack(spacing: 0) {
            BlueHeader(
                title: "视频监控",
                trailing: visibleRows.count >= 2 ? AnyView(
                    Button {
                        Haptics.selection()
                        reachability.pauseProbing()
                        showQuadWall = true
                    } label: {
                        HeaderGlassPill(subtlePillOnLegacy: true) {
                            HStack(spacing: 4) {
                                Image(systemName: "square.grid.2x2")
                                    .font(.caption.weight(.semibold))
                                Text("四分屏")
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                        }
                        .frame(minHeight: 44)
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
                    .accessibilityLabel("四路监控同屏墙")
                ) : nil,
                back: { dismiss() }
            )
            searchBar
            if app.orgUnits.count > 1 {
                unitFilterBar
            }
            if !recentCameras.isEmpty {
                recentCamerasBar
            }
            if !rows.isEmpty {
                CameraProbeHeaderView(
                    progress: reachability.progress,
                    onlineCount: onlineCnt,
                    offlineCount: offlineCnt,
                    loadedCount: rows.count,
                    visibleCount: visibleRows.count,
                    totalCount: totalCount,
                    onRetest: {
                        Haptics.selection()
                        reachability.probeCameras(rows, force: true)
                    }
                )
                .padding(.horizontal, 16)
                .padding(.top, recentCameras.isEmpty ? 2 : 4)
                .padding(.bottom, 2)
                .background(C.bg)
            }
            ScrollViewReader { scrollProxy in
                PullRefreshScrollView(
                    centerShortContent: !busy && visibleRows.isEmpty,
                    softEdges: .vertical,
                    refresh: { await load(first: true, forceProbe: true) }
                ) {
                    if busy && rows.isEmpty {
                        CameraCatalogSkeletonList(count: 6)
                            .padding(.horizontal, 12)
                            .padding(.top, 6)
                            .accessibilityLabel("正在加载摄像头")
                    } else if let error, visibleRows.isEmpty {
                        EmptyHint(
                            text: error,
                            isError: true,
                            actionTitle: "重试",
                            action: { Task { await load(first: !lastFailedWasNextPage) } }
                        )
                    } else if visibleRows.isEmpty {
                        EmptyHint(
                            text: query.isEmpty ? "暂无摄像头" : "未找到匹配的摄像头",
                            systemImage: "video.slash"
                        )
                    } else {
                        LazyVStack(spacing: 8) {
                            ForEach(Array(visibleRows.enumerated()), id: \.element.id) { _, camera in
                                let fav = isFavorite(camera)
                                let onlineState = cameraOnlineState(camera)
                                HStack(spacing: 8) {
                                    Button {
                                        openCamera(camera)
                                    } label: {
                                        HStack(spacing: 11) {
                                            CameraRowThumbnail(camera: camera, isFavorite: fav, onlineState: onlineState)
                                            VStack(alignment: .leading, spacing: 5) {
                                                Text(camera.title)
                                                    .font(.subheadline.weight(.semibold))
                                                    .foregroundStyle(onlineState == false ? C.sub : C.text)
                                                    .lineLimit(2)
                                                    .multilineTextAlignment(.leading)
                                                    .fixedSize(horizontal: false, vertical: true)
                                                let plantLabel = (activeOrgUnit?.isAggregate == true) ? cameraPlantName(camera) : nil
                                                let statusBadge = Group {
                                                    if let onlineState {
                                                        HStack(spacing: 3) {
                                                            Image(systemName: onlineState ? "checkmark.circle.fill" : "wifi.slash")
                                                                .font(.system(size: 9.5, weight: .semibold))
                                                            Text(onlineState ? "在线" : "离线")
                                                                .font(.caption2.weight(.semibold))
                                                        }
                                                        .lineLimit(1)
                                                        .fixedSize(horizontal: true, vertical: false)
                                                        .foregroundStyle(onlineState ? C.okGreen : C.sub)
                                                        .padding(.horizontal, 7)
                                                        .padding(.vertical, 2.5)
                                                        .background((onlineState ? C.okGreen : C.sub).opacity(0.13), in: Capsule())
                                                    } else if reachability.isProbing(camera) {
                                                        Text("检测中")
                                                            .font(.caption2.weight(.medium))
                                                            .lineLimit(1)
                                                            .fixedSize(horizontal: true, vertical: false)
                                                            .foregroundStyle(C.sub)
                                                            .padding(.horizontal, 7)
                                                            .padding(.vertical, 2.5)
                                                            .background(C.sub.opacity(0.12), in: Capsule())
                                                    }
                                                }
                                                if dynamicTypeSize.isAccessibilitySize {
                                                    VStack(alignment: .leading, spacing: 4) {
                                                        statusBadge
                                                        if let plantLabel {
                                                            Text(plantLabel)
                                                                .font(.caption)
                                                                .foregroundStyle(C.sub)
                                                                .lineLimit(2)
                                                        }
                                                    }
                                                } else {
                                                    HStack(spacing: 6) {
                                                        statusBadge
                                                        if let plantLabel {
                                                            Text(plantLabel)
                                                                .font(.caption)
                                                                .foregroundStyle(C.sub)
                                                                .lineLimit(1)
                                                        }
                                                    }
                                                }
                                            }
                                            Spacer(minLength: 2)
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)

                                    Button {
                                        toggleFavorite(camera)
                                    } label: {
                                        Image(systemName: fav ? "star.fill" : "star")
                                            .font(.system(size: 17, weight: .medium))
                                            .foregroundStyle(fav ? C.warnOrange : C.mutedIcon)
                                            .frame(width: 44, height: 44)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.9))
                                    .accessibilityLabel(fav ? "取消收藏" : "收藏置顶")
                                }
                                .padding(.leading, 10)
                                .padding(.trailing, 6)
                                .padding(.vertical, 9)
                                .elevatedCard(cornerRadius: 13, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
                                .id(camera.id)
                                .onAppear {
                                    if hasMore && !busy && error == nil && camera.id == visibleRows.last?.id {
                                        Task { await load(first: false) }
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.top, 6)
                        .padding(.bottom, 10)

                        if busy {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 14)
                                .accessibilityLabel("正在加载更多摄像头")
                        } else if let error {
                            HStack(spacing: 8) {
                                Label(error, systemImage: "exclamationmark.circle")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("重试") { Task { await load(first: !lastFailedWasNextPage) } }
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(C.barAccent)
                            }
                            .padding(.horizontal, 18)
                            .padding(.vertical, 10)
                        } else if hasMore {
                            Button {
                                Task { await load(first: false) }
                            } label: {
                                Text("加载更多")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(C.barAccent)
                                    .frame(maxWidth: .infinity, minHeight: 44)
                            }
                            .buttonStyle(.plain)
                            .padding(.top, 6)
                        }
                        Spacer(minLength: 20)
                    }
                }
                .background(C.bg)
                .dismissKeyboardOnDrag()
                .onChange(of: selectedCamera == nil) { isClosed in
                    guard isClosed else { return }
                    loadLocalPrefs()
                    if !rows.isEmpty && scenePhase == .active && !showQuadWall {
                        reachability.probeCameras(rows, force: false)
                    }
                    guard lastSessionUsedFullscreen, let targetID = lastViewedCameraID else { return }
                    lastSessionUsedFullscreen = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                        scrollProxy.scrollTo(targetID, anchor: .center)
                    }
                }
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .push(item: $selectedCamera) { camera in
            CameraDetail(
                row: camera,
                cameras: selectedCameraList.isEmpty ? displayedRows : selectedCameraList,
                plantName: cameraPlantName(camera) ?? activeOrgUnit?.name ?? app.unitName,
                unitId: activeUnitID,
                onClose: {
                    selectedCamera = nil
                },
                onStateChanged: {
                    loadLocalPrefs()
                },
                onCameraContextChanged: { activeID, usedFullscreen in
                    lastViewedCameraID = activeID
                    if usedFullscreen { lastSessionUsedFullscreen = true }
                }
            )
        }
        .task(id: Search(unit: activeUnitID, query: query)) {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            // Returning from CameraDetail re-triggers `.task(id:)`; preserve loaded pages & scroll position (including empty)!
            if loadedUnit == activeUnitID && loadedQuery == trimmed && (!rows.isEmpty || error == nil) {
                return
            }
            if !trimmed.isEmpty {
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled else { return }
            }
            await load(first: true)
        }
        .onAppear {
            if !showQuadWall && selectedCamera == nil {
                AppOrientationDelegate.returnToPortrait()
            }
            reachability.hydrateFromDiskIfNeeded()
            if !didInitialAppear {
                didInitialAppear = true
                loadLocalPrefs()
                CameraStreamPlayer.prewarm()
            }
            let trimmedQ = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let alreadyLoadedEmpty = (loadedUnit == activeUnitID && loadedQuery == trimmedQ)
            if rows.isEmpty && error == nil && !alreadyLoadedEmpty {
                let ns = DiskSWRCache.currentNamespace()
                let initKey = "\(ns)|\(activeUnitID)|\(trimmedQ)"
                if let sharedHit = Self.sharedCatalogCache[initKey], !sharedHit.rows.isEmpty {
                    rows = sharedHit.rows
                    totalCount = sharedHit.total
                } else {
                    busy = true
                }
            }
            if !rows.isEmpty {
                CameraThumbnailCache.shared.preload(cameras: rows)
                if !reachability.isProbing && scenePhase == .active && selectedCamera == nil && !showQuadWall {
                    reachability.probeCameras(rows, force: false)
                }
            }
        }
        .onDisappear {
            reachability.pauseProbing()
        }
        .onChange(of: scenePhase) { phase in
            if phase != .active {
                reachability.pauseProbing()
            } else if !rows.isEmpty && !reachability.isProbing && selectedCamera == nil && !showQuadWall {
                reachability.probeCameras(rows, force: false)
            }
        }
        .fullScreenCover(isPresented: $showQuadWall, onDismiss: {
            if let pending = pendingQuadDetailCamera {
                pendingQuadDetailCamera = nil
                openCamera(pending)
            } else {
                // fullScreenCover 完全收起后再兜底锁回竖屏，彻底避免 iOS 26 退回监控列表后仍卡在横屏
                AppOrientationDelegate.returnToPortrait()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                    if !showQuadWall && selectedCamera == nil {
                        AppOrientationDelegate.returnToPortrait()
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                    if !rows.isEmpty && scenePhase == .active && selectedCamera == nil && !showQuadWall {
                        reachability.probeCameras(rows, force: false)
                    }
                }
            }
        }) {
            QuadCameraWallScreen(
                unitID: activeUnitID,
                cameras: rows.isEmpty ? displayedRows : rows,
                onOpenDetail: { camera in
                    pendingQuadDetailCamera = camera
                    showQuadWall = false
                },
                onClose: {
                    showQuadWall = false
                }
            )
        }
    }

    private var recentCamerasBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Text("最近")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(recentCameras) { camera in
                    let onlineState = cameraOnlineState(camera)
                    Button {
                        Haptics.selection()
                        openCamera(camera)
                    } label: {
                        HStack(spacing: 5) {
                            if let onlineState {
                                Image(systemName: onlineState ? "checkmark.circle.fill" : "wifi.slash")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(onlineState ? C.okGreen : C.sub)
                            } else {
                                Image(systemName: "clock.arrow.circlepath")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(C.barAccent)
                            }
                            Text(camera.title)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(onlineState == false ? .secondary : .primary)
                                .lineLimit(1)
                                .frame(maxWidth: 164, alignment: .leading)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5.5)
                        .liquidGlassChip(selected: false)
                        .frame(minHeight: 34)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 1)
        }
        .background(C.bg)
    }

    private var unitFilterBar: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(app.orgUnits) { node in
                        let isSelected = activeUnitID == node.id
                        Button {
                            guard activeUnitID != node.id else { return }
                            Haptics.selection()
                            selectedUnitID = node.id
                            CameraUserPreferences.lastSelectedUnitID = node.id
                        } label: {
                            HStack(spacing: 4) {
                                if node.isAggregate {
                                    Text("全部·")
                                        .font(.caption.weight(.semibold))
                                }
                                Text(node.name)
                                    .font(.caption.weight(isSelected ? .semibold : .regular))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(isSelected ? .white : .primary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .liquidGlassChip(selected: isSelected)
                            .frame(minHeight: 40)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                        .id(node.id)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 2)
            }
            .onAppear {
                proxy.scrollTo(activeUnitID, anchor: .center)
            }
            .onChange(of: activeUnitID) { next in
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo(next, anchor: .center)
                }
            }
        }
        .padding(.bottom, 2)
        .background(C.bg)
    }

    private func cameraPlantName(_ camera: GenericRow) -> String? {
        let direct = Net.str(camera.raw, "unitName")
        if !direct.isEmpty { return direct }
        let company = Net.str(camera.raw, "companyName")
        if !company.isEmpty { return company }
        let unitId = Net.str(camera.raw, "unitId")
        let fallbackUnitId = unitId.isEmpty ? Net.str(camera.raw, "unit_id") : unitId
        if !fallbackUnitId.isEmpty, let matched = app.orgUnits.first(where: { $0.id == fallbackUnitId }) {
            return matched.name
        }
        return nil
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            TextField("搜索摄像头", text: $query)
                .submitLabel(.search)
                .disableAutocorrection(true)
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: 40, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索")
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, query.isEmpty ? 12 : 4)
        .padding(.vertical, 6)
        .frame(minHeight: 38)
        .adaptiveSearchField()
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 6)
        .background(C.bg)
    }

    private struct Search: Equatable {
        let unit: String
        let query: String
    }

    private nonisolated static func decodeCatalogRows(from data: [[String: Any]], startOffset: Int, existing: [GenericRow]) -> [GenericRow] {
        var results = existing
        var idToIndex: [String: Int] = [:]
        var codeToIndex: [String: Int] = [:]
        for (i, r) in results.enumerated() {
            idToIndex[r.id] = i
            let c = Net.str(r.raw, "cameraIndexCode").trimmingCharacters(in: .whitespacesAndNewlines)
            if !c.isEmpty { codeToIndex[c] = i }
        }
        for (index, item) in data.enumerated() {
            let base = GenericRow.from(item, index: startOffset + index)
            let code = Net.str(item, "cameraIndexCode").trimmingCharacters(in: .whitespacesAndNewlines)
            let row = (base.id.hasPrefix("row-") && !code.isEmpty)
                ? GenericRow(id: code, title: base.title, subtitle: base.subtitle, status: base.status, raw: base.raw)
                : base
            // Collapse duplicate rows sharing the same cameraIndexCode, preferring an online/non-offline entry over stale active=0 duplicates
            if !code.isEmpty, let existingIdx = codeToIndex[code] {
                let existingState = VideoCatalogScreen.resolveOnlineState(results[existingIdx])
                let nextState = VideoCatalogScreen.resolveOnlineState(row)
                if existingState == false && nextState != false {
                    results[existingIdx] = row
                    idToIndex[row.id] = existingIdx
                }
                continue
            }
            if idToIndex[row.id] != nil { continue }
            let insertIdx = results.count
            results.append(row)
            idToIndex[row.id] = insertIdx
            if !code.isEmpty { codeToIndex[code] = insertIdx }
        }
        return results
    }

    private func load(first: Bool, forceProbe: Bool = false) async {
        guard first || !busy else { return }
        let id = UUID()
        loadID = id
        defer { if loadID == id { busy = false } }
        error = nil
        lastFailedWasNextPage = false
        let next = first ? 1 : page + 1
        let unit = activeUnitID
        let search = first ? query.trimmingCharacters(in: .whitespacesAndNewlines) : loadedQuery
        let diskNamespace = DiskSWRCache.currentNamespace()
        let cacheKey = "\(diskNamespace)|\(unit)|\(search)"
        let diskKey = "video_catalog|\(unit)|\(search)"
        var diskFresh = false
        if first && (unit != loadedUnit || search != loadedQuery) {
            // Invalidate loaded markers immediately so an interrupted A -> B -> A switch still refreshes properly
            loadedUnit = nil
            loadedQuery = ""
            reachability.pauseProbing()
            if let cached = catalogCache[cacheKey], !cached.isEmpty {
                rows = cached
                totalCount = totalCache[cacheKey]
            } else if let sharedHit = Self.sharedCatalogCache[cacheKey], !sharedHit.rows.isEmpty {
                rows = sharedHit.rows
                totalCount = sharedHit.total
                catalogCache[cacheKey] = sharedHit.rows
                if let total = sharedHit.total { totalCache[cacheKey] = total }
            } else if search.isEmpty {
                rows = []
                totalCount = nil
                busy = true
                if let rawHit = await DiskSWRCache.shared.loadRawData(namespace: diskNamespace, key: diskKey, maxStaleTTL: 24 * 60 * 60) {
                    let decoded: ([GenericRow], Int?)? = await Task.detached(priority: .userInitiated) {
                        guard let parsed = (try? JSONSerialization.jsonObject(with: rawHit.data)) as? [String: Any],
                              let rawRows = parsed["rows"] as? [[String: Any]], !rawRows.isEmpty else {
                            return nil
                        }
                        let hydrated = Self.decodeCatalogRows(from: rawRows, startOffset: 0, existing: [])
                        let savedTotal = parsed["total"] as? Int
                        return (hydrated, savedTotal)
                    }.value
                    guard !Task.isCancelled, loadID == id else { return }
                    if let (hydrated, savedTotal) = decoded {
                        rows = hydrated
                        totalCount = savedTotal
                        busy = false
                        catalogCache[cacheKey] = hydrated
                        if let savedTotal { totalCache[cacheKey] = savedTotal }
                        Self.sharedCatalogCache[cacheKey] = (rows: hydrated, total: savedTotal, savedAt: rawHit.savedAt)
                        diskFresh = Date().timeIntervalSince(rawHit.savedAt) < 300
                    }
                }
            } else {
                rows = []
                totalCount = nil
            }
            if rows.isEmpty {
                hasMore = false
            } else if let t = totalCount {
                hasMore = t > 0 && rows.count < t
            } else {
                hasMore = rows.count >= 30
            }
        }
        let hasInstantCache = first && (!rows.isEmpty || (loadedUnit == unit && loadedQuery == search && error == nil))
        if first && !forceProbe,
           let sharedHit = Self.sharedCatalogCache[cacheKey],
           !sharedHit.rows.isEmpty,
           (Date().timeIntervalSince(sharedHit.savedAt) < 300 || diskFresh) {
            loadedUnit = unit
            loadedQuery = search
            page = 1
            if let total = sharedHit.total {
                hasMore = total > 0 && 30 < total
            } else {
                hasMore = sharedHit.rows.count >= 30
            }
            CameraThumbnailCache.shared.preload(cameras: rows)
            if scenePhase == .active && selectedCamera == nil && !showQuadWall {
                reachability.probeCameras(rows, force: false)
            }
            return
        }
        if !hasInstantCache { busy = true }
        do {
            let raw = try await Net.shared.query("SIPAIIS_Visual/work/camera/getStatusList.do",
                ["unitId": unit, "page": String(next), "rows": "30",
                 "sort": "unit_id", "order": "asc", "search_name": search])
            try Task.checkCancellation()
            guard loadID == id else { return }
            let response = Net.dict(raw)
            guard response["rows"] != nil else { throw APIError.message("服务未返回摄像头列表") }
            let data = Net.array(response, key: "rows")
            let existingRows = first ? [] : rows
            let offset = (next - 1) * 30
            let results = await Task.detached(priority: .userInitiated) {
                Self.decodeCatalogRows(from: data, startOffset: offset, existing: existingRows)
            }.value
            try Task.checkCancellation()
            guard loadID == id else { return }
            rows = results
            CameraThumbnailCache.shared.preload(cameras: results)
            if scenePhase == .active && selectedCamera == nil && !showQuadWall {
                if first {
                    reachability.probeCameras(results, force: forceProbe)
                } else {
                    reachability.probeAdditionalCameras(results)
                }
            }
            loadedUnit = unit
            loadedQuery = search
            page = next
            let total: Int? = {
                guard let rawTotal = response["total"], !(rawTotal is NSNull) else { return nil }
                if let n = rawTotal as? NSNumber { return n.intValue }
                if let s = rawTotal as? String, let parsed = Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) { return parsed }
                return nil
            }()
            totalCount = total
            if first {
                Self.sharedCatalogCache[cacheKey] = (rows: results, total: total, savedAt: Date())
                if Self.sharedCatalogCache.count > 12 {
                    if let oldest = Self.sharedCatalogCache.min(by: { $0.value.savedAt < $1.value.savedAt })?.key,
                       oldest != cacheKey {
                        Self.sharedCatalogCache.removeValue(forKey: oldest)
                    }
                }
                if search.isEmpty && !results.isEmpty {
                    let rawPayloads = results.map(\.raw)
                    Task.detached(priority: .utility) {
                        var payload: [String: Any] = ["rows": rawPayloads]
                        if let total { payload["total"] = total }
                        if let encoded = try? JSONSerialization.data(withJSONObject: payload) {
                            DiskSWRCache.shared.saveRawData(encoded, namespace: diskNamespace, key: diskKey)
                        }
                    }
                }
                catalogCache[cacheKey] = results
                if let total { totalCache[cacheKey] = total }
                catalogCacheOrder.removeAll { $0 == cacheKey }
                catalogCacheOrder.append(cacheKey)
                while catalogCacheOrder.count > 8 {
                    let evicted = catalogCacheOrder.removeFirst()
                    catalogCache.removeValue(forKey: evicted)
                    totalCache.removeValue(forKey: evicted)
                }
            }
            if let total {
                hasMore = total > 0 && next * 30 < total
            } else {
                hasMore = data.count == 30
            }
        } catch {
            if !Task.isCancelled, loadID == id {
                if !hasInstantCache || rows.isEmpty {
                    self.lastFailedWasNextPage = !first
                    self.error = error.localizedDescription
                } else {
                    app.show("刷新失败：\(error.localizedDescription)", style: .warning)
                    if !rows.isEmpty && scenePhase == .active && selectedCamera == nil && !showQuadWall {
                        reachability.probeCameras(rows, force: false)
                    }
                }
            }
        }
    }
}

private enum StreamProfile: Equatable {
    case rtspTCPSoftware
    case rtspTCPHardware

    var label: String {
        switch self {
        case .rtspTCPSoftware: return "RTSP TCP · 软件解码"
        case .rtspTCPHardware: return "RTSP TCP · 自动解码"
        }
    }
}

private struct StreamSession: Equatable {
    let url: URL
    let profile: StreamProfile
    let isLive: Bool
    let allowFastDecodeFallback: Bool
    let revision: UUID
    var zeroByteTimeoutSeconds: TimeInterval = 4.5
}

private final class CameraVLCLogStore: NSObject, VLCLibraryLogReceiverProtocol {
    static let shared = CameraVLCLogStore()
    private static let vlcLogQueue = DispatchQueue(label: "com.patrol.checkin.vlc.logstore", qos: .userInitiated)
    private static let credRegex = try? NSRegularExpression(pattern: "(rtsps?://)([^/@\\s]+)@", options: [.caseInsensitive])
    private static let tokenRegex = try? NSRegularExpression(pattern: "(openUrl/)([A-Za-z0-9_\\-=%]+)", options: [.caseInsensitive])
    private let lock = NSLock()
    private var installStarted = false
    private var installed = false
    private var capturing = false
    private var lines: [String] = []

    func installIfNeeded() {
        lock.lock()
        let shouldInstall = !installStarted
        installStarted = true
        lock.unlock()
        guard shouldInstall else { return }
        Self.vlcLogQueue.async {
            let library = VLCLibrary.shared()
            self.lock.lock()
            let shouldCapture = self.capturing
            self.lock.unlock()
            library.debugLogging = shouldCapture
            library.debugLoggingLevel = 2
            library.debugLoggingTarget = self
            self.lock.lock()
            self.installed = true
            let latestCapture = self.capturing
            self.lock.unlock()
            if latestCapture != shouldCapture {
                library.debugLogging = latestCapture
            }
        }
    }

    func prewarmSynchronized() {
        installIfNeeded()
        Self.vlcLogQueue.async {
            _ = VLCLibrary.shared()
        }
    }

    func setCapturing(_ enabled: Bool) {
        lock.lock()
        let wasInstalled = installed
        capturing = enabled
        lock.unlock()
        if wasInstalled {
            Self.vlcLogQueue.async {
                VLCLibrary.shared().debugLogging = enabled
            }
        }
    }

    func reset(capture: Bool = false) {
        lock.lock()
        let wasInstalled = installed
        capturing = capture
        lines.removeAll(keepingCapacity: true)
        lock.unlock()
        if wasInstalled {
            Self.vlcLogQueue.async {
                VLCLibrary.shared().debugLogging = capture
            }
        }
    }

    func recentSummary(maxLines: Int = 10) -> String {
        lock.lock()
        let snapshot = lines
        lock.unlock()
        let interesting = snapshot.filter { line in
            let low = line.lowercased()
            return low.contains("live555") || low.contains("rtsp") || low.contains("avcodec")
                || low.contains("videotoolbox") || low.contains("vout") || low.contains("error")
                || low.contains("fail") || low.contains("cannot") || low.contains("unable")
                || low.contains("demux") || low.contains("tcp") || low.contains("udp")
        }
        let chosen = (interesting.isEmpty ? snapshot : interesting).suffix(maxLines)
        return chosen.joined(separator: "\n")
    }

    private static func redactSensitive(_ raw: String) -> String {
        guard raw.contains("://") || raw.contains("openUrl") || raw.contains("OPENURL") else {
            return raw
        }
        var result = raw
        if let credRegex {
            let range = NSRange(result.startIndex..., in: result)
            result = credRegex.stringByReplacingMatches(in: result, range: range, withTemplate: "$1***@")
        }
        if let tokenRegex {
            let range = NSRange(result.startIndex..., in: result)
            result = tokenRegex.stringByReplacingMatches(in: result, range: range, withTemplate: "$1***")
        }
        return result
    }

    func handleMessage(_ message: String, debugLevel level: Int32) {
        lock.lock()
        let shouldCapture = capturing || level >= 3
        lock.unlock()
        guard shouldCapture else { return }
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let sanitized = Self.redactSensitive(trimmed)
        lock.lock()
        lines.append("[\(level)] \(sanitized)")
        if lines.count > 120 { lines.removeFirst(lines.count - 120) }
        lock.unlock()
    }
}

/// High-frequency stream telemetry isolated from `CameraPlaybackController` so 2Hz replay ticks,
/// live bitrate refreshes, 1Hz recording timers, and auto-tour countdowns NEVER rebuild `CameraDetail` or flicker menus/HUDs.
@MainActor
private final class CameraStreamTelemetry: ObservableObject {
    @Published var replayElapsedSeconds: Double = 0
    @Published var videoResolutionText = ""
    @Published var bitrateText = ""
    @Published var tourCountdown: Int = 0
    @Published var recordingSeconds: Int = 0

    var metricsText: String {
        let parts = [videoResolutionText, bitrateText].filter { !$0.isEmpty }
        return parts.joined(separator: " · ")
    }

    func reset() {
        if replayElapsedSeconds != 0 { replayElapsedSeconds = 0 }
        if !videoResolutionText.isEmpty { videoResolutionText = "" }
        if !bitrateText.isEmpty { bitrateText = "" }
    }
}

@MainActor
private final class CameraPlaybackController: ObservableObject {
    @Published var isPaused = false
    @Published var isMuted = false
    @Published var rate: Float = 1.0
    @Published var zoomScale: CGFloat = 1.0
    @Published var surfaceMountCount = 0

    let telemetry = CameraStreamTelemetry()
    weak var coordinator: CameraStreamPlayer.Coordinator?

    func stopPlaybackImmediately() {
        coordinator?.stopActivePlayback()
    }

    func resetForNewStream() {
        isPaused = false
        rate = 1.0
        zoomScale = 1.0
        telemetry.reset()
        coordinator?.setZoomScale(1.0, animated: false)
    }

    func setZoomScale(_ scale: CGFloat, animated: Bool = true) {
        coordinator?.setZoomScale(scale, animated: animated)
    }

    func toggleDoubleTapZoom(at location: CGPoint?) {
        coordinator?.toggleDoubleTapZoom(at: location)
    }

    func togglePause() {
        let next = !isPaused
        isPaused = next
        coordinator?.setPaused(next)
    }

    func toggleMute() {
        let next = !isMuted
        isMuted = next
        coordinator?.setMuted(next)
    }

    func setRate(_ newRate: Float) {
        rate = newRate
        coordinator?.setRate(newRate)
    }

    func captureSnapshot(completion: @escaping @MainActor (Result<UIImage, Error>) -> Void) {
        guard let coordinator else {
            completion(.failure(APIError.message("当前未在播放画面")))
            return
        }
        coordinator.captureSnapshot(completion: completion)
    }

    func captureLightweightThumbnail(completion: @escaping @MainActor (UIImage?) -> Void) {
        coordinator?.captureLightweightThumbnail(completion: completion)
    }

    var currentVideoSize: CGSize {
        coordinator?.currentVideoSize ?? .zero
    }

    func captureFrameAsync(width: Int32, height: Int32) async -> UIImage? {
        guard let coordinator else { return nil }
        return await withCheckedContinuation { cont in
            coordinator.captureFrame(width: width, height: height) { img in
                cont.resume(returning: img)
            }
        }
    }
}

private struct CameraMetricsBadge: View {
    enum Style {
        case portraitGlass
        case fullscreenInline
        case portraitSecondary
    }
    @ObservedObject var telemetry: CameraStreamTelemetry
    let style: Style

    var body: some View {
        let text = telemetry.metricsText
        if !text.isEmpty {
            switch style {
            case .portraitGlass:
                Text(text)
                    .font(.caption2.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.95))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .liquidGlassMedia(
                        in: Capsule(),
                        tint: Color.black.opacity(0.38),
                        interactive: false,
                        fallbackFill: Color.black.opacity(0.62)
                    )
            case .fullscreenInline:
                Text(text)
                    .font(.caption2.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.84))
                    .lineLimit(1)
            case .portraitSecondary:
                Text(text)
                    .font(.caption2.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

private struct CameraTourCountdownLabel: View {
    @ObservedObject var telemetry: CameraStreamTelemetry
    let prefix: String
    let suffix: String

    var body: some View {
        Text("\(prefix)\(telemetry.tourCountdown)\(suffix)")
    }
}

private struct CameraRecordDurationLabel: View {
    @ObservedObject var telemetry: CameraStreamTelemetry
    var prefix: String = ""

    var body: some View {
        Text("\(prefix)\(CameraMP4Recorder.formatDuration(telemetry.recordingSeconds))")
    }
}

private struct MotionGuardLiveBadge: View {
    @ObservedObject var liveMeter: CameraMotionLiveMeter

    var body: some View {
        let alerting = liveMeter.score > 0.25
        HStack(spacing: 4) {
            Image(systemName: alerting ? "exclamationmark.triangle.fill" : "checkmark.shield.fill")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(alerting ? Color(hex: 0xF97316) : Color(hex: 0x34D399))
            Text(alerting ? "检测到异动" : "哨兵值守")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.black.opacity(0.60), in: Capsule())
        .allowsHitTesting(false)
    }
}

internal struct TimelineMotionMarker: Identifiable, Equatable {
    let id: String
    let timestamp: Date
    let fraction: Double
    let peakIntensityPercent: Int
    let count: Int
}

internal enum CameraReplayMotionMarkers {
    /// Coalesces motion events within `[start, end]` into timeline ticks so dense triggers remain crisp & tappable.
    static func computeMarkers(events: [CameraMotionEvent], start: Date, end: Date) -> [TimelineMotionMarker] {
        let span = end.timeIntervalSince(start)
        guard span > 0 else { return [] }
        let inRange = events
            .filter { $0.timestamp >= start && $0.timestamp <= end }
            .sorted { $0.timestamp < $1.timestamp }
        guard !inRange.isEmpty else { return [] }
        let mergeWindow = max(12.0, span * 0.015)
        var result: [TimelineMotionMarker] = []
        var clusterStart = inRange[0]
        var clusterPeak = inRange[0].intensityPercent
        var clusterCount = 1

        func flushCluster() {
            let frac = min(1.0, max(0.0, clusterStart.timestamp.timeIntervalSince(start) / span))
            result.append(TimelineMotionMarker(
                id: clusterStart.id,
                timestamp: clusterStart.timestamp,
                fraction: frac,
                peakIntensityPercent: clusterPeak,
                count: clusterCount
            ))
        }

        for evt in inRange.dropFirst() {
            if evt.timestamp.timeIntervalSince(clusterStart.timestamp) <= mergeWindow {
                clusterPeak = max(clusterPeak, evt.intensityPercent)
                clusterCount += 1
            } else {
                flushCluster()
                clusterStart = evt
                clusterPeak = evt.intensityPercent
                clusterCount = 1
            }
        }
        flushCluster()
        return result
    }
}

/// Isolated brightness gesture HUD state so 120Hz brightness drags never rebuild `CameraDetail`.
@MainActor
private final class CameraBrightnessHUDState: ObservableObject {
    @Published var value: CGFloat? = nil
}

private struct CameraFeedbackHUDOverlay: View {
    @ObservedObject var brightnessHUD: CameraBrightnessHUDState
    let isLongPressBoosting: Bool
    let boostLabel: String
    let isFullscreen: Bool
    var fullscreenTopY: CGFloat = 68
    let portraitTopY: CGFloat

    var body: some View {
        if brightnessHUD.value != nil || isLongPressBoosting {
            VStack {
                if let brightness = brightnessHUD.value {
                    HStack(spacing: 8) {
                        Image(systemName: brightness < 0.35 ? "sun.min.fill" : "sun.max.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                        GeometryReader { g in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.white.opacity(0.28))
                                Capsule().fill(Color.white)
                                    .frame(width: max(4, g.size.width * min(1, max(0, brightness))))
                            }
                        }
                        .frame(width: 96, height: 4)
                        Text("\(Int(round(brightness * 100)))%")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.92))
                            .frame(width: 32, alignment: .trailing)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .liquidGlassMedia(
                        in: Capsule(),
                        tint: Color.black.opacity(0.32),
                        interactive: false,
                        fallbackFill: Color.black.opacity(0.72)
                    )
                    .transition(.opacity)
                } else if isLongPressBoosting {
                    HStack(spacing: 6) {
                        Image(systemName: "forward.fill")
                            .font(.caption2.weight(.bold))
                        Text("\(boostLabel) 快进中")
                            .font(.caption.weight(.semibold).monospacedDigit())
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .liquidGlassMedia(
                        in: Capsule(),
                        tint: Color.black.opacity(0.32),
                        interactive: false,
                        fallbackFill: Color.black.opacity(0.72)
                    )
                    .transition(.opacity)
                }
                Spacer()
            }
            .padding(.top, isFullscreen ? fullscreenTopY : max(10, portraitTopY))
            .allowsHitTesting(false)
            .environment(\.colorScheme, .dark)
        }
    }
}

private struct CameraReplayTimelineBar: View {
    @ObservedObject var telemetry: CameraStreamTelemetry
    let start: Date
    let end: Date
    let replayAnchor: Date
    let pendingJumpTarget: Date?
    let motionMarkers: [TimelineMotionMarker]
    let darkBackground: Bool
    @Binding var isScrubbing: Bool
    let onBeginScrub: () -> Void
    let onCommitSeek: (Double) -> Void
    let onCancelScrub: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var isDraggingScrubber = false
    @State private var localScrubFraction: Double = 0
    @State private var dragRejected = false

    private static let clockFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = DateRangeBar.zone
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private var replaySpan: TimeInterval { max(1, end.timeIntervalSince(start)) }

    private var currentDate: Date {
        if isScrubbing {
            return start.addingTimeInterval(replaySpan * localScrubFraction)
        }
        if let pendingJumpTarget {
            return pendingJumpTarget
        }
        return min(end, max(start, replayAnchor.addingTimeInterval(telemetry.replayElapsedSeconds)))
    }

    private var fraction: Double {
        if isScrubbing { return min(max(localScrubFraction, 0), 1) }
        return min(1, max(0, currentDate.timeIntervalSince(start) / replaySpan))
    }

    private var nearbyMotionMarker: TimelineMotionMarker? {
        guard isScrubbing, !motionMarkers.isEmpty else { return nil }
        return motionMarkers.min(by: { abs($0.fraction - localScrubFraction) < abs($1.fraction - localScrubFraction) })
            .flatMap { abs($0.fraction - localScrubFraction) <= 0.025 ? $0 : nil }
    }

    var body: some View {
        let frac = fraction
        let trackHeight: CGFloat = isScrubbing ? 6 : 4
        let thumbSize: CGFloat = isScrubbing ? 15 : 12

        HStack(spacing: 10) {
            Text(Self.clockFormat.string(from: currentDate))
                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                .foregroundStyle(darkBackground ? .white : C.text)
                .shadow(color: darkBackground ? .black.opacity(0.75) : .clear, radius: 2, y: 1)

            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let filledWidth = width * CGFloat(frac)
                let thumbX = min(max(filledWidth, thumbSize * 0.5), width - thumbSize * 0.5)
                let midY = geo.size.height * 0.5

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(darkBackground ? Color.white.opacity(0.28) : Color(uiColor: .systemGray4))
                        .frame(height: trackHeight)

                    Capsule()
                        .fill(darkBackground ? Color.white : C.barAccent)
                        .frame(width: max(trackHeight, filledWidth), height: trackHeight)

                    // 动检异动橙色刻度（便于一眼定位录像中的异动片段）
                    ForEach(motionMarkers) { marker in
                        let tickX = min(max(2, width * CGFloat(marker.fraction)), max(2, width - 2))
                        Capsule()
                            .fill(Color(hex: 0xF97316))
                            .frame(width: 3, height: isScrubbing ? 11 : 8)
                            .position(x: tickX, y: midY)
                            .allowsHitTesting(false)
                    }

                    Circle()
                        .fill(darkBackground ? Color.white : C.barAccent)
                        .frame(width: thumbSize, height: thumbSize)
                        .shadow(color: Color.black.opacity(darkBackground ? 0.45 : 0.18), radius: 3, y: 1)
                        .position(x: thumbX, y: midY)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .highPriorityGesture(
                    DragGesture(minimumDistance: 0)
                        .updating($isDraggingScrubber) { _, state, _ in
                            state = true
                        }
                        .onChanged { value in
                            if !darkBackground && !isScrubbing {
                                if dragRejected { return }
                                let dx = abs(value.translation.width)
                                let dy = abs(value.translation.height)
                                if dy > 8 && dy > dx * 1.15 {
                                    dragRejected = true
                                    return
                                }
                                if dx < 6 && dy < 6 { return }
                            }
                            if !isScrubbing {
                                isScrubbing = true
                                onBeginScrub()
                            }
                            localScrubFraction = min(max(Double(value.location.x / width), 0), 1)
                        }
                        .onEnded { value in
                            defer { dragRejected = false }
                            if dragRejected { return }
                            let dx = abs(value.translation.width)
                            let dy = abs(value.translation.height)
                            if !darkBackground && !isScrubbing && dy > 10 && dy > dx * 1.15 {
                                return
                            }
                            let next = min(max(Double(value.location.x / width), 0), 1)
                            localScrubFraction = next
                            isScrubbing = false
                            onCommitSeek(next)
                        }
                )
            }
            .frame(height: 44)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isScrubbing)

            Text(Self.clockFormat.string(from: end))
                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                .foregroundStyle(darkBackground ? .white.opacity(0.80) : C.sub)
                .shadow(color: darkBackground ? .black.opacity(0.75) : .clear, radius: 2, y: 1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(motionMarkers.isEmpty ? "录像回放进度条" : "录像回放进度条，本段含\(motionMarkers.count)处动检异动")
        .accessibilityValue("\(Self.clockFormat.string(from: currentDate))，共至 \(Self.clockFormat.string(from: end))")
        .accessibilityAdjustableAction { direction in
            let step = max(0.02, min(0.10, 30.0 / replaySpan))
            let next: Double
            switch direction {
            case .increment:
                next = min(1, frac + step)
            case .decrement:
                next = max(0, frac - step)
            @unknown default:
                return
            }
            localScrubFraction = next
            onCommitSeek(next)
        }
        .overlay(alignment: .top) {
            if isScrubbing {
                HStack(spacing: 5) {
                    if nearbyMotionMarker != nil {
                        Circle()
                            .fill(Color(hex: 0xF97316))
                            .frame(width: 6, height: 6)
                    }
                    Text(
                        nearbyMotionMarker.map { marker in
                            marker.count > 1
                                ? "松手跳转至 \(Self.clockFormat.string(from: currentDate)) · \(marker.count)处异动"
                                : "松手跳转至 \(Self.clockFormat.string(from: currentDate)) · 动检异动"
                        } ?? ("松手跳转至 " + Self.clockFormat.string(from: currentDate))
                    )
                }
                .font(.caption2.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.black.opacity(0.80), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.6))
                .offset(y: darkBackground ? -30 : -20)
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isScrubbing)
        .onChange(of: isDraggingScrubber) { dragging in
            if !dragging {
                dragRejected = false
                if isScrubbing {
                    DispatchQueue.main.async {
                        if !isDraggingScrubber && isScrubbing {
                            isScrubbing = false
                            onCancelScrub()
                        }
                    }
                }
            }
        }
    }
}

/// Rock-solid fullscreen camera switcher drawer (zero flicker, never auto-closes on HUD timer).
private struct FullscreenCameraDrawer: View {
    let cameras: [GenericRow]
    let activeCameraID: String
    var leadingInset: CGFloat = 14
    var bottomInset: CGFloat = 12
    let onSelect: (GenericRow) -> Void
    let onClose: () -> Void

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ObservedObject private var reachability = CameraReachabilityStore.shared
    @State private var searchQuery = ""

    private var sortedCameras: [GenericRow] {
        _ = reachability.revision
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = q.isEmpty ? cameras : cameras.filter { $0.title.localizedCaseInsensitiveContains(q) }
        let online = base.filter { reachability.effectiveOnlineState(for: $0) == true }
        let unknown = base.filter { reachability.effectiveOnlineState(for: $0) == nil }
        let offline = base.filter { reachability.effectiveOnlineState(for: $0) == false }
        return online + unknown + offline
    }

    var body: some View {
        ZStack(alignment: .leading) {
            Color.black.opacity(0.42)
                .ignoresSafeArea()
                .onTapGesture { onClose() }

            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "video.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color(hex: 0x60A5FA))
                    Text("切换摄像头（\(cameras.count)）")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Spacer()
                    Button {
                        Haptics.selection()
                        onClose()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white.opacity(0.85))
                            .frame(width: 28, height: 28)
                            .background(Color.white.opacity(0.14), in: Circle())
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.90))
                    .accessibilityLabel("关闭摄像头列表")
                }
                .padding(.leading, 14)
                .padding(.trailing, 6)
                .padding(.vertical, 6)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(Color.white.opacity(0.10)).frame(height: 0.6)
                }

                if cameras.count >= 8 {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.62))
                        TextField("搜索摄像头", text: $searchQuery)
                            .font(.caption)
                            .foregroundStyle(.white)
                            .disableAutocorrection(true)
                        if !searchQuery.isEmpty {
                            Button { searchQuery = "" } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.65))
                                    .frame(width: 30, height: 30)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("清除搜索")
                        }
                    }
                    .padding(.leading, 10)
                    .padding(.trailing, searchQuery.isEmpty ? 10 : 2)
                    .frame(height: 32)
                    .background(Color.white.opacity(0.12), in: Capsule())
                    .padding(.horizontal, 10)
                    .padding(.top, 8)
                }

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(sortedCameras) { cam in
                                let isCurrent = cam.id == activeCameraID
                                let onlineState = reachability.effectiveOnlineState(for: cam)
                                let isFav = CameraUserPreferences.isFavorite(cam)
                                Button {
                                    Haptics.selection()
                                    onSelect(cam)
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: onlineState == true ? "checkmark.circle.fill" : (onlineState == false ? "wifi.slash" : "questionmark.circle"))
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(onlineState == true ? Color(hex: 0x34D399) : (onlineState == false ? Color.white.opacity(0.45) : Color.orange.opacity(0.88)))
                                        Text(cam.title)
                                            .font(.system(size: 13.5, weight: isCurrent ? .semibold : .regular))
                                            .foregroundStyle(onlineState == false ? .white.opacity(0.55) : .white)
                                            .lineLimit(1)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                        if isFav {
                                            Image(systemName: "star.fill")
                                                .font(.system(size: 10))
                                                .foregroundStyle(.orange)
                                        }
                                        if onlineState == false {
                                            Text("离线")
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundStyle(.white.opacity(0.6))
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 2)
                                                .background(Color.white.opacity(0.10), in: Capsule())
                                        }
                                        if isCurrent {
                                            Image(systemName: "checkmark")
                                                .font(.caption.weight(.bold))
                                                .foregroundStyle(Color(hex: 0x60A5FA))
                                        }
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 10)
                                    .background(
                                        isCurrent ? C.bar.opacity(0.32) : Color.white.opacity(0.05),
                                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .strokeBorder(isCurrent ? Color(hex: 0x60A5FA).opacity(0.65) : Color.clear, lineWidth: 0.9)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .id(cam.id)
                            }
                        }
                        .padding(10)
                    }
                    .dismissKeyboardOnDrag()
                    .onAppear {
                        proxy.scrollTo(activeCameraID, anchor: .center)
                    }
                }
            }
            .frame(maxWidth: 280)
            .frame(maxHeight: .infinity)
            .darkVideoDrawerSurface(cornerRadius: 18, tintColor: Color(hex: 0x0D1117), tintOpacity: 0.76, solidFallback: Color(hex: 0x11151D), showBorder: true)
            .accessibilityAddTraits(.isModal)
            .padding(.leading, max(14, leadingInset))
            .padding(.top, 12)
            .padding(.bottom, max(12, bottomInset))
        }
        .environment(\.colorScheme, .dark)
    }
}

private struct CapturedSnapshot: Identifiable {
    let id = UUID()
    let image: UIImage
    let cameraTitle: String
    let capturedAt: Date
    var savedToPhotos: Bool = true

    var defaultDescription: String {
        let timeText = Self.descFormatter.string(from: capturedAt)
        return "[视频监控] \(cameraTitle) \(timeText) 现场抓拍异常："
    }

    private static let descFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = DateRangeBar.zone
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()
}

struct CameraDetail: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let row: GenericRow
    var cameras: [GenericRow] = []
    var plantName: String = ""
    var unitId: String = ""
    var initialStreamURL: URL? = nil
    var startInFullscreen: Bool = false
    var onClose: (() -> Void)? = nil
    var onStateChanged: (() -> Void)? = nil
    var onCameraContextChanged: ((String, Bool) -> Void)? = nil

    @StateObject private var controller = CameraPlaybackController()
    @StateObject private var motionLiveMeter = CameraMotionLiveMeter()
    @StateObject private var brightnessHUD = CameraBrightnessHUDState()
    @ObservedObject private var motionStore = CameraMotionEventStore.shared
    @State private var audioToken = UUID()
    @State private var currentRow: GenericRow?
    @State private var preferredProfile: StreamProfile = .rtspTCPSoftware
    @State private var mode: Mode = .live
    @State private var previousMode: Mode = .live
    @State private var start = Date().addingTimeInterval(-3600)
    @State private var end = Date()
    @State private var replayAnchor = Date().addingTimeInterval(-3600)
    @State private var request: Request?
    @State private var session: StreamSession?
    @State private var lastStreamURL: URL?
    @State private var lastStreamURLFetchedAt: Date?
    @State private var prefetchedLiveURL: URL?
    @State private var prefetchedLiveAt: Date?
    @State private var currentRequestUsedPrefetch = false
    @State private var playing = false
    @State private var hasRenderedCurrentRequest = false
    @State private var replayEnded = false
    @State private var isSeekingReplay = false
    @State private var error: String?
    @State private var diagnostic: String?
    @State private var vlcLogs = ""
    @State private var copiedLogs = false

    @State private var isFullscreen = false
    @State private var fullscreenMounted = false
    @State private var isRotatingStage: Bool
    @State private var pendingInitialFullscreen: Bool
    @State private var pendingFullscreenTarget: Bool? = nil
    @State private var isDismissing = false
    @State private var isMinimizingToPIP = false
    @State private var fullscreenTransitionTask: Task<Void, Never>?
    @State private var portraitSlotRect: CGRect = .zero
    @State private var isFullscreenLocked = false
    @State private var showLockHint = false
    @State private var fillFullscreen = true
    @State private var portraitWidth: CGFloat = CameraDetail.initialPortraitWidth()
    @State private var showHUD = true
    @State private var hudHideTask: Task<Void, Never>?
    @State private var lockHintTask: Task<Void, Never>?
    @State private var bannerTask: Task<Void, Never>?
    @State private var snapshotHideTask: Task<Void, Never>?
    @State private var adjacentPrefetchTask: Task<Void, Never>?
    @State private var pendingJumpTask: Task<Void, Never>?
    @State private var thumbnailCaptureTask: Task<Void, Never>?
    @State private var brightnessHideTask: Task<Void, Never>?
    @State private var tourTask: Task<Void, Never>?
    @State private var liveReconnectTask: Task<Void, Never>?
    @State private var stablePlaybackTask: Task<Void, Never>?
    @State private var isScrubbing = false
    @State private var pendingJumpTarget: Date?
    @State private var pendingJumpAccumulated: Int = 0
    @State private var transitionPoster: UIImage?
    @State private var isLongPressBoosting = false
    @State private var rateBeforeLongPress: Float?
    @State private var tourIntervalSeconds: Int? = nil
    @State private var tourConsecutiveFailures: Int = 0
    @State private var showCameraDrawer = false
    @State private var showVLCLogs = false
    @State private var statusBanner: String?
    @State private var expectedPresetStart: Date?
    @State private var expectedPresetEnd: Date?
    @State private var selectedReplayChipID: String? = "recent-1h"
    @State private var userEditedReplayRange = false
    @State private var prefsInitialized = false
    @State private var isCurrentFavorite = false
    @State private var autoReconnectCount = 0
    @State private var initialZeroByteRetryCount = 0
    @State private var replayStallReconnectCount = 0
    @State private var resumeLiveOnForeground = false
    @State private var resumeReplayAnchor: Date?
    @State private var resumeLiveOnAppear = false
    @State private var pendingReplayRate: Float?
    @State private var recentSnapshot: CapturedSnapshot?
    @State private var reportSnapshot: CapturedSnapshot?
    @State private var activeModal: DetailModal? = nil
    @State private var deferredEventAction: DeferredEventAction? = nil
    @State private var presentedManualClipURL: URL? = nil

    // 纯净 MP4 录制状态
    @State private var isRecordingVideo = false
    @State private var isStartingRecording = false
    @State private var activeRecorder: CameraMP4Recorder? = nil
    @State private var recordingAttachEventID: String? = nil
    @State private var recordLoopTask: Task<Void, Never>? = nil
    @State private var recordTimerTask: Task<Void, Never>? = nil
    @State private var recentClip: RecordedCameraClip? = nil
    @State private var clipHideTask: Task<Void, Never>? = nil
    @State private var pausedForClipPreview = false
    @State private var deferredResumeReplayAnchorOnModalDismiss: Date? = nil

    // 本地哨兵动检报警状态
    @State private var motionGuardEnabled = false
    @State private var motionSensitivity: MotionSensitivity = .medium
    @State private var motionAlertSound = true
    @State private var motionAutoRecordClip = true
    @State private var motionGuardTask: Task<Void, Never>? = nil
    @State private var lastMotionTriggerDate: Date = .distantPast
    @State private var pendingEventReplayJump: Date? = nil
    @State private var deferredTransitionTask: Task<Void, Never>? = nil
    @State private var pendingDismissAction: (() -> Void)? = nil
    @State private var dismissFailsafeTask: Task<Void, Never>? = nil
    @State private var dismissSettleTask: Task<Void, Never>? = nil
    @State private var suppressTapUntilUptime: TimeInterval = 0

    init(
        row: GenericRow,
        cameras: [GenericRow] = [],
        plantName: String = "",
        unitId: String = "",
        initialStreamURL: URL? = nil,
        startInFullscreen: Bool = false,
        onClose: (() -> Void)? = nil,
        onStateChanged: (() -> Void)? = nil,
        onCameraContextChanged: ((String, Bool) -> Void)? = nil
    ) {
        self.row = row
        self.cameras = cameras
        self.plantName = plantName
        self.unitId = unitId
        self.initialStreamURL = initialStreamURL
        self.startInFullscreen = startInFullscreen
        self.onClose = onClose
        self.onStateChanged = onStateChanged
        self.onCameraContextChanged = onCameraContextChanged
        self._pendingInitialFullscreen = State(initialValue: startInFullscreen)
        self._isRotatingStage = State(initialValue: startInFullscreen)
    }

    private enum DetailModal: Identifiable {
        case shareSnapshot(CapturedSnapshot)
        case playClip(URL)
        case shareClip(URL)
        case motionEvent(CameraMotionEvent)

        var id: String {
            switch self {
            case .shareSnapshot(let snap): return "snap-\(snap.id.uuidString)"
            case .playClip(let url): return "clip-\(url.lastPathComponent)"
            case .shareClip(let url): return "share-\(url.lastPathComponent)"
            case .motionEvent(let event): return "evt-\(event.id)"
            }
        }

        var isClipPlayback: Bool {
            switch self {
            case .playClip, .motionEvent: return true
            case .shareSnapshot, .shareClip: return false
            }
        }
    }

    private enum DeferredEventAction {
        case jumpReplay(Date)
        case reportEvent(UIImage, Date)
    }

    private var activeRow: GenericRow { currentRow ?? row }

    private var activeUnitId: String {
        let rawUnit = Net.str(activeRow.raw, "unitId").trimmingCharacters(in: .whitespacesAndNewlines)
        return rawUnit.isEmpty ? unitId : rawUnit
    }

    private var activePlantName: String {
        let direct = Net.str(activeRow.raw, "unitName").trimmingCharacters(in: .whitespacesAndNewlines)
        if !direct.isEmpty { return direct }
        let company = Net.str(activeRow.raw, "companyName").trimmingCharacters(in: .whitespacesAndNewlines)
        if !company.isEmpty { return company }
        return plantName
    }

    private var activeCameraKey: String {
        CameraUserPreferences.cameraKey(activeRow)
    }

    private var isLiveMode: Bool {
        mode != .replay
    }

    private var currentCameraIndex: Int? {
        cameras.firstIndex { $0.id == activeRow.id }
    }

    private var canSwitchCameras: Bool { cameras.count > 1 && currentCameraIndex != nil }

    private static let speeds: [Float] = [0.5, 1.0, 1.5, 2.0, 4.0]
    private static var isCameraUITest: Bool {
        ProcessInfo.processInfo.arguments.contains("--camera-playback-test")
    }

    private enum Mode: String, Hashable {
        case live = "实时预览"
        case replay = "录像回放"
        case events = "动检事件"
    }

    private struct Request: Equatable {
        let mode: Mode
        let start: Date
        let end: Date
        let profile: StreamProfile
        let allowFallback: Bool
        var zeroByteTimeoutSeconds: TimeInterval = 4.5
        let revision = UUID()
    }

    private var replaySpan: TimeInterval {
        max(1, end.timeIntervalSince(start))
    }

    private var replayMaxSeekDate: Date {
        replaySpan > 6 ? end.addingTimeInterval(-3) : start
    }

    private func clampedReplayDate(_ date: Date) -> Date {
        min(replayMaxSeekDate, max(start, date))
    }

    private var currentReplayDate: Date {
        if let pendingJumpTarget {
            return pendingJumpTarget
        }
        return min(end, max(start, replayAnchor.addingTimeInterval(controller.telemetry.replayElapsedSeconds)))
    }

    private var replayResumeAnchor: Date? {
        guard mode == .replay else { return nil }
        if replayEnded { return start }
        let current = currentReplayDate
        if end.timeIntervalSince(current) <= 5 { return start }
        return current
    }

    private var currentReplayMotionMarkers: [TimelineMotionMarker] {
        guard mode == .replay, start < end else { return [] }
        return CameraReplayMotionMarkers.computeMarkers(
            events: motionStore.events(for: activeCameraKey),
            start: start,
            end: end
        )
    }

    private static func initialPortraitWidth() -> CGFloat {
        for scene in UIApplication.shared.connectedScenes {
            if let windowScene = scene as? UIWindowScene {
                let size = windowScene.screen.bounds.size
                let shortSide = min(size.width, size.height)
                if shortSide > 100 { return shortSide }
            }
        }
        return 393
    }

    private var portraitVideoWidth: CGFloat {
        min(max(1, portraitWidth), 640)
    }

    private var portraitVideoHeight: CGFloat {
        portraitVideoWidth * 9 / 16
    }

    private func updatePortraitWidth(_ size: CGSize) {
        guard !fullscreenMounted, size.width > 100, size.height >= size.width,
              abs(portraitWidth - size.width) > 0.5 else { return }
        portraitWidth = size.width
    }

    var body: some View {
        GeometryReader { screenGeo in
            let insets = screenGeo.safeAreaInsets
            let fullW = max(1, screenGeo.size.width + insets.leading + insets.trailing)
            let fullH = max(1, screenGeo.size.height + insets.top + insets.bottom)
            let fullCenterX = (screenGeo.size.width + insets.trailing - insets.leading) * 0.5
            let fullCenterY = (screenGeo.size.height + insets.bottom - insets.top) * 0.5
            let isWindowLandscape = fullW > fullH
            let useFullscreenStage = isWindowLandscape
            // True system landscape: Dynamic Island sits on leading/trailing edge, Home Indicator sits natively at the bottom!
            let landLeading = max(16, insets.leading)
            let landTrailing = max(16, insets.trailing)
            let landBottom = max(16, insets.bottom + 4)

            let fallbackW = min(max(1, screenGeo.size.width), 640)
            let fallbackH = fallbackW * 9 / 16
            let slotRect = (portraitSlotRect.width > 1 && portraitSlotRect.height > 1)
                ? portraitSlotRect
                : CGRect(x: (screenGeo.size.width - fallbackW) * 0.5, y: 102, width: fallbackW, height: fallbackH)

            let stageW = useFullscreenStage ? fullW : slotRect.width
            let stageH = useFullscreenStage ? fullH : slotRect.height
            let curPosX: CGFloat = useFullscreenStage ? fullCenterX : slotRect.midX
            let curPosY: CGFloat = useFullscreenStage ? fullCenterY : slotRect.midY
            let hidePortraitLayer = useFullscreenStage || pendingInitialFullscreen || (isDismissing && pendingDismissAction != nil)

            ZStack(alignment: .topLeading) {
                C.bg.ignoresSafeArea()

                // Layer 1: Portrait page stays stably mounted underneath -> ZERO pop-in or sideways flash!
                VStack(spacing: 0) {
                    BlueHeader(
                        title: activeRow.title,
                        trailing: Self.isCameraUITest ? nil : AnyView(
                            HeaderGlassCircleButton(
                                systemName: isCurrentFavorite ? "star.fill" : "star",
                                accessibilityLabel: isCurrentFavorite ? "取消收藏" : "收藏此摄像头",
                                fontSize: 15
                            ) {
                                toggleCurrentFavorite()
                            }
                        ),
                        back: { exitAndDismiss() }
                    )
                    Picker("播放方式", selection: $mode) {
                        Text(Mode.live.rawValue).tag(Mode.live)
                        Text(Mode.replay.rawValue).tag(Mode.replay)
                        if !Self.isCameraUITest {
                            let unread = motionStore.unreadCount(for: activeCameraKey)
                            Text(unread > 0 ? "\(Mode.events.rawValue)(\(min(unread, 99)))" : Mode.events.rawValue)
                                .tag(Mode.events)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 10)
                    .frame(maxWidth: 640)

                    // Exact placeholder measuring the portrait video slot in `"cameraDetailRoot"` coordinates.
                    Color.clear
                        .frame(width: min(max(1, screenGeo.size.width), 640), height: portraitVideoHeight)
                        .background(
                            GeometryReader { slotGeo in
                                Color.clear.preference(
                                    key: CameraSlotFrameKey.self,
                                    value: slotGeo.frame(in: .named("cameraDetailRoot"))
                                )
                            }
                        )

                    ScrollView {
                        portraitControls
                            .padding(.horizontal, 16)
                            .padding(.top, 12)
                            .padding(.bottom, 20)
                            .frame(maxWidth: 640)
                            .frame(maxWidth: .infinity)
                    }
                    .softScrollEdges(.bottom)
                }
                .frame(width: screenGeo.size.width, height: screenGeo.size.height)
                .opacity(hidePortraitLayer ? 0 : 1)
                .allowsHitTesting(!hidePortraitLayer)
                .accessibilityHidden(hidePortraitLayer)

                // Layer 2: Solid black cinema backdrop during fullscreen / landscape rotation.
                Color.black
                    .frame(width: fullW, height: fullH)
                    .position(x: fullCenterX, y: fullCenterY)
                    .opacity(hidePortraitLayer ? 1 : 0)
                    .allowsHitTesting(hidePortraitLayer)

                // Layer 3: Single stably-mounted player & native-landscape fullscreen HUD (mounts=1, zero stream reconnect!).
                ZStack {
                    videoStage(isStageFullscreen: useFullscreenStage, leadingInset: landLeading)
                        .frame(width: stageW, height: stageH)

                    if useFullscreenStage && !isRotatingStage {
                        Group {
                            if isFullscreenLocked {
                                fullscreenLockedOverlay
                                    .padding(.leading, landLeading)
                                    .padding(.trailing, landTrailing)
                            } else if (playing || isSeekingReplay) && showHUD {
                                fullscreenHUD(fullWidth: fullW, leadingInset: landLeading, trailingInset: landTrailing, bottomInset: landBottom)
                            } else {
                                fullscreenMinimalOverlay
                                    .padding(.leading, landLeading)
                                    .padding(.trailing, landTrailing)
                                    .padding(.bottom, max(10, landBottom - 8))
                            }
                        }
                        .environment(\.colorScheme, .dark)

                        if showCameraDrawer {
                            FullscreenCameraDrawer(
                                cameras: cameras,
                                activeCameraID: activeRow.id,
                                leadingInset: landLeading,
                                bottomInset: landBottom,
                                onSelect: { cam in
                                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                                        showCameraDrawer = false
                                    }
                                    switchCamera(to: cam)
                                },
                                onClose: {
                                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                                        showCameraDrawer = false
                                    }
                                    scheduleHUDHide()
                                }
                            )
                            .transition(.opacity)
                            .zIndex(20)
                        }

                        if let snapshot = recentSnapshot, !isFullscreenLocked {
                            snapshotPreviewCard(snapshot)
                                .padding(.leading, landLeading)
                                .padding(.trailing, landTrailing)
                                .transition(.move(edge: .trailing).combined(with: .opacity))
                                .zIndex(25)
                        } else if let clip = recentClip, !isFullscreenLocked {
                            recordedClipPreviewCard(clip)
                                .padding(.leading, landLeading)
                                .padding(.trailing, landTrailing)
                                .transition(.move(edge: .trailing).combined(with: .opacity))
                                .zIndex(25)
                        }

                        CameraFeedbackHUDOverlay(
                            brightnessHUD: brightnessHUD,
                            isLongPressBoosting: isLongPressBoosting,
                            boostLabel: Self.speedLabel(controller.rate),
                            isFullscreen: isFullscreen,
                            fullscreenTopY: showHUD ? 68 : 18,
                            portraitTopY: slotRect.minY + 46
                        )
                        .padding(.leading, landLeading)
                        .padding(.trailing, landTrailing)
                        .zIndex(30)

                        if let statusBanner {
                            statusBannerView(statusBanner)
                                .padding(.leading, landLeading)
                                .padding(.trailing, landTrailing)
                                .zIndex(35)
                        }
                    }
                }
                .frame(width: stageW, height: stageH)
                .position(x: curPosX, y: curPosY)

                // Portrait-mode floating overlays (cards / brightness / banner)
                if !useFullscreenStage && !isRotatingStage && !pendingInitialFullscreen {
                    if let snapshot = recentSnapshot {
                        snapshotPreviewCard(snapshot)
                            .frame(width: screenGeo.size.width, height: screenGeo.size.height)
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                    } else if let clip = recentClip {
                        recordedClipPreviewCard(clip)
                            .frame(width: screenGeo.size.width, height: screenGeo.size.height)
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                    }

                    CameraFeedbackHUDOverlay(
                        brightnessHUD: brightnessHUD,
                        isLongPressBoosting: isLongPressBoosting,
                        boostLabel: Self.speedLabel(controller.rate),
                        isFullscreen: isFullscreen,
                        fullscreenTopY: showHUD ? 68 : 18,
                        portraitTopY: slotRect.minY + 46
                    )
                    .frame(width: screenGeo.size.width, height: screenGeo.size.height)

                    if let statusBanner {
                        statusBannerView(statusBanner)
                            .frame(width: screenGeo.size.width, height: screenGeo.size.height)
                    }
                }
            }
            .coordinateSpace(name: "cameraDetailRoot")
            .onPreferenceChange(CameraSlotFrameKey.self) { rect in
                guard !isWindowLandscape, screenGeo.size.height >= screenGeo.size.width else { return }
                guard rect.width > 1, rect.height > 1, rect.minY > 40 else { return }
                if abs(portraitSlotRect.minY - rect.minY) > 0.5
                    || abs(portraitSlotRect.width - rect.width) > 0.5
                    || abs(portraitSlotRect.height - rect.height) > 0.5 {
                    portraitSlotRect = rect
                }
            }
            .onAppear {
                updatePortraitWidth(screenGeo.size)
                syncOrientationState(isWindowLandscape)
            }
            .onChange(of: screenGeo.size) { updatePortraitWidth($0) }
            .onChange(of: isWindowLandscape) { landscape in
                if !landscape, let action = pendingDismissAction {
                    pendingDismissAction = nil
                    dismissFailsafeTask?.cancel()
                    dismissFailsafeTask = nil
                    dismissSettleTask?.cancel()
                    dismissSettleTask = Task { @MainActor in
                        do { try await Task.sleep(nanoseconds: 220_000_000) } catch { return }
                        action()
                    }
                    return
                }
                syncOrientationState(landscape)
            }
        }
        .navigationPopGuard(
            disableEdgePop: isFullscreen || isRotatingStage || isScrubbing || controller.zoomScale > 1.02,
            disableContentPop: isFullscreen || isRotatingStage || isScrubbing || controller.zoomScale > 1.02
        )
        .hideTabBar()
        .hideSystemNavBar()
        .statusBarHidden(isFullscreen || pendingInitialFullscreen)
        .hideSystemIndicatorsIfNeeded(isFullscreen && (!showHUD || isFullscreenLocked))
        .onChange(of: playing && !controller.isPaused) { active in
            UIApplication.shared.isIdleTimerDisabled = active && scenePhase == .active
            syncAudioSession()
        }
        .onChange(of: controller.isMuted) { _ in
            syncAudioSession()
        }
        .onChange(of: motionSensitivity) { val in
            if prefsInitialized && !Self.isCameraUITest { CameraUserPreferences.motionSensitivity = val }
        }
        .onChange(of: motionAlertSound) { val in
            if prefsInitialized && !Self.isCameraUITest { CameraUserPreferences.motionAlertSound = val }
        }
        .onChange(of: motionAutoRecordClip) { val in
            if prefsInitialized && !Self.isCameraUITest { CameraUserPreferences.motionAutoRecordClip = val }
        }
        .onReceive(NotificationCenter.default.publisher(for: .cameraAudioRouteDisconnected)) { _ in
            guard !controller.isMuted, (playing || session != nil) else { return }
            controller.toggleMute()
            syncAudioSession()
            showBanner("音频设备已断开，已自动静音")
        }
        .onReceive(NotificationCenter.default.publisher(for: .cameraAudioInterruptionBegan)) { _ in
            guard playing && !controller.isPaused else { return }
            controller.togglePause()
            syncAudioSession()
        }
        .onChange(of: mode) { newMode in
            let prev = previousMode
            previousMode = newMode
            if newMode == .events {
                stopAutoTour(silent: true)
                motionStore.markAllRead(for: activeCameraKey)
            }
            // Switching between Live and Events keeps the live video stream running smoothly (0ms interruption!)
            if prev != .replay && newMode != .replay {
                if !Self.isCameraUITest && request == nil {
                    startPlayback(poster: CameraThumbnailCache.shared.cachedImage(for: activeRow))
                }
                return
            }
            stopVideoRecording(silent: true, saveManualToPhotos: true)
            stopMotionGuard()
            stopAutoTour(silent: true)
            exitFullscreenIfNeeded()
            lastStreamURL = nil
            lastStreamURLFetchedAt = nil
            reset()
            if newMode != .replay && !Self.isCameraUITest {
                startPlayback(poster: CameraThumbnailCache.shared.cachedImage(for: activeRow))
            } else if newMode == .replay {
                if let evtDate = pendingEventReplayJump {
                    pendingEventReplayJump = nil
                    let now = Date()
                    let jumpStart = min(now.addingTimeInterval(-60), evtDate.addingTimeInterval(-15))
                    let jumpEnd = min(now, max(jumpStart.addingTimeInterval(60), evtDate.addingTimeInterval(300)))
                    expectedPresetStart = (jumpStart != start) ? jumpStart : nil
                    expectedPresetEnd = (jumpEnd != end) ? jumpEnd : nil
                    start = jumpStart
                    end = jumpEnd
                    replayAnchor = jumpStart
                    selectedReplayChipID = nil
                    userEditedReplayRange = true
                    startPlayback(anchor: jumpStart)
                } else if !userEditedReplayRange {
                    let now = Date()
                    let freshStart = now.addingTimeInterval(-3600)
                    expectedPresetStart = (freshStart != start) ? freshStart : nil
                    expectedPresetEnd = (now != end) ? now : nil
                    start = freshStart
                    end = now
                    replayAnchor = freshStart
                }
            }
        }
        .onChange(of: start) { newStart in
            if let expected = expectedPresetStart, abs(expected.timeIntervalSince(newStart)) < 0.01 {
                expectedPresetStart = nil
                return
            }
            userEditedReplayRange = true
            selectedReplayChipID = nil
            if mode == .replay { reset() }
        }
        .onChange(of: end) { newEnd in
            if let expected = expectedPresetEnd, abs(expected.timeIntervalSince(newEnd)) < 0.01 {
                expectedPresetEnd = nil
                return
            }
            userEditedReplayRange = true
            selectedReplayChipID = nil
            if mode == .replay { reset() }
        }
        .task(id: request) {
            if let request { await load(request) }
        }
        .task(id: activeRow.id) {
            if !prefsInitialized {
                prefsInitialized = true
                if !Self.isCameraUITest {
                    controller.isMuted = CameraUserPreferences.isMuted
                    preferredProfile = CameraUserPreferences.prefersSoftwareDecode(for: activeRow) ? .rtspTCPSoftware : .rtspTCPHardware
                    fillFullscreen = CameraUserPreferences.fillFullscreen
                    motionSensitivity = CameraUserPreferences.motionSensitivity
                    motionAlertSound = CameraUserPreferences.motionAlertSound
                    motionAutoRecordClip = CameraUserPreferences.motionAutoRecordClip
                }
                if let initialStreamURL, CameraStreamAddress.isRTSP(initialStreamURL) {
                    prefetchedLiveURL = initialStreamURL
                    prefetchedLiveAt = Date()
                }
                if startInFullscreen && !isFullscreen {
                    pendingInitialFullscreen = true
                    pendingFullscreenTarget = true
                    isRotatingStage = true
                    showHUD = true
                    // 旋转过渡与取流起播并行执行，不再把起播阻塞在 220ms 动画等待之后
                    fullscreenTransitionTask?.cancel()
                    fullscreenTransitionTask = Task { @MainActor in
                        do { try await Task.sleep(nanoseconds: 140_000_000) } catch { return }
                        guard !Task.isCancelled, !isDismissing, pendingFullscreenTarget == true else { return }
                        AppOrientationDelegate.enterLandscape()
                        scheduleRotationHUDReveal(delayMs: 1200)
                    }
                }
            }
            isCurrentFavorite = CameraUserPreferences.isFavorite(activeRow)
            if !Self.isCameraUITest {
                CameraUserPreferences.recordRecent(activeRow)
                onStateChanged?()
            }
            CameraStreamPlayer.prewarm()
            if Self.isCameraUITest {
                await prefetchLiveURL()
            } else if isLiveMode && request == nil {
                startPlayback(poster: CameraThumbnailCache.shared.cachedImage(for: activeRow))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            guard request != nil || session != nil || playing || isSeekingReplay || isRecordingVideo || motionGuardEnabled || tourIntervalSeconds != nil else { return }
            stopVideoRecording(silent: true, saveManualToPhotos: true)
            stopMotionGuard()
            stopAutoTour(silent: true)
            let wasActivelyPlaying = !controller.isPaused || pausedForClipPreview
            resumeLiveOnForeground = (isLiveMode && !Self.isCameraUITest && wasActivelyPlaying)
            resumeReplayAnchor = (mode == .replay && !Self.isCameraUITest && wasActivelyPlaying) ? currentReplayDate : nil
            UIApplication.shared.isIdleTimerDisabled = false
            reset()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification).receive(on: DispatchQueue.main)) { _ in
            if isRecordingVideo {
                stopVideoRecording(silent: true, saveManualToPhotos: true)
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background && (request != nil || session != nil || playing || isSeekingReplay || isRecordingVideo || motionGuardEnabled || isFullscreen || tourIntervalSeconds != nil) {
                stopVideoRecording(silent: true, saveManualToPhotos: true)
                stopMotionGuard()
                stopAutoTour(silent: true)
                let wasActivelyPlaying = !controller.isPaused || pausedForClipPreview
                if wasActivelyPlaying {
                    resumeLiveOnForeground = (isLiveMode && !Self.isCameraUITest)
                    resumeReplayAnchor = (mode == .replay && !Self.isCameraUITest) ? currentReplayDate : nil
                }
                UIApplication.shared.isIdleTimerDisabled = false
                // Defer orientation/fullscreen exit to foreground return instead of mutating UIKit layers during .background.
                reset()
            } else if phase == .active {
                if !isFullscreen && AppOrientationDelegate.isAnySceneLandscape {
                    AppOrientationDelegate.returnToPortrait()
                }
                if activeModal?.isClipPlayback == true {
                    // Defer live/replay resume until clip/event sheet closes so audio never overlaps clip playback
                    if resumeLiveOnForeground {
                        resumeLiveOnForeground = false
                        pausedForClipPreview = true
                    }
                    if let savedAnchor = resumeReplayAnchor {
                        resumeReplayAnchor = nil
                        deferredResumeReplayAnchorOnModalDismiss = savedAnchor
                        pausedForClipPreview = true
                    }
                } else if resumeLiveOnForeground {
                    resumeLiveOnForeground = false
                    if isLiveMode && !Self.isCameraUITest && request == nil {
                        showBanner("正在恢复实时画面…")
                        startPlayback()
                    }
                } else if let savedAnchor = resumeReplayAnchor {
                    resumeReplayAnchor = nil
                    if mode == .replay && !Self.isCameraUITest && request == nil && start < end {
                        showBanner("正在恢复录像回放…")
                        startPlayback(anchor: savedAnchor)
                    }
                }
                syncAudioSession()
            } else {
                UIApplication.shared.isIdleTimerDisabled = false
                syncAudioSession()
            }
        }
        .onAppear {
            CameraAudioSessionCoordinator.shared.beginVideoSession(token: audioToken)
            if !Self.isCameraUITest {
                FloatingCameraPIPManager.shared.dismiss()
                CameraReachabilityStore.shared.pauseProbing()
            }
            if resumeLiveOnAppear && isLiveMode && !Self.isCameraUITest && request == nil {
                resumeLiveOnAppear = false
                startPlayback()
            } else if let savedAnchor = resumeReplayAnchor, mode == .replay && !Self.isCameraUITest && request == nil && start < end {
                resumeReplayAnchor = nil
                startPlayback(anchor: savedAnchor)
            }
            syncAudioSession()
        }
        .onDisappear {
            stopVideoRecording(silent: true, saveManualToPhotos: true)
            stopMotionGuard()
            hudHideTask?.cancel()
            lockHintTask?.cancel()
            bannerTask?.cancel()
            snapshotHideTask?.cancel()
            clipHideTask?.cancel()
            adjacentPrefetchTask?.cancel()
            pendingJumpTask?.cancel()
            thumbnailCaptureTask?.cancel()
            brightnessHideTask?.cancel()
            fullscreenTransitionTask?.cancel()
            deferredTransitionTask?.cancel()
            dismissFailsafeTask?.cancel()
            dismissSettleTask?.cancel()
            dismissSettleTask = nil
            pendingDismissAction = nil
            liveReconnectTask?.cancel()
            stablePlaybackTask?.cancel()
            stopAutoTour(silent: true)
            statusBanner = nil
            recentSnapshot = nil
            cleanupTemporaryClipIfUnpresented(recentClip?.fileURL)
            recentClip = nil
            brightnessHUD.value = nil
            isMinimizingToPIP = false
            resumeLiveOnForeground = false
            if reportSnapshot == nil {
                resumeReplayAnchor = nil
            }
            UIApplication.shared.isIdleTimerDisabled = false
            CameraAudioSessionCoordinator.shared.endVideoSession(token: audioToken)
            CameraAudioSessionCoordinator.shared.unregister(token: audioToken)
            exitFullscreenIfNeeded(forDismiss: true)
            reset()
        }
        .sheet(item: $activeModal, onDismiss: handleModalDismiss) { modal in
            switch modal {
            case .shareSnapshot(let snap):
                CameraShareSheet(image: snap.image)
            case .playClip(let url):
                CameraClipPlayerSheet(url: url)
                    .ignoresSafeArea()
            case .shareClip(let url):
                CameraFileShareSheet(items: [url])
            case .motionEvent(let event):
                CameraMotionEventDetailSheet(
                    event: event,
                    onJumpReplay: { eventTime in
                        deferredEventAction = .jumpReplay(eventTime)
                        activeModal = nil
                    },
                    onReportEvent: { img, eventTime in
                        deferredEventAction = .reportEvent(img, eventTime)
                        activeModal = nil
                    },
                    onDelete: {
                        CameraMotionEventStore.shared.deleteEvent(event)
                    }
                )
            }
        }
        .onChange(of: activeModal?.id) { _ in
            if activeModal != nil {
                hudHideTask?.cancel()
            }
            let isPlayingClip = activeModal?.isClipPlayback == true
            if isPlayingClip {
                if playing && !controller.isPaused {
                    pausedForClipPreview = true
                    controller.togglePause()
                }
            } else if pausedForClipPreview && deferredEventAction == nil {
                pausedForClipPreview = false
                let deferredReplay = deferredResumeReplayAnchorOnModalDismiss
                deferredResumeReplayAnchorOnModalDismiss = nil
                if isLiveMode {
                    if (playing && controller.isPaused) || (request == nil && !Self.isCameraUITest) {
                        startPlayback()
                    }
                } else if let deferredReplay, mode == .replay, request == nil, start < end {
                    startPlayback(anchor: deferredReplay)
                } else if playing && controller.isPaused {
                    controller.togglePause()
                }
            }
            if activeModal == nil, let presentedURL = presentedManualClipURL {
                presentedManualClipURL = nil
                if recentClip?.fileURL != presentedURL {
                    try? FileManager.default.removeItem(at: presentedURL)
                }
            }
            syncAudioSession()
            if activeModal == nil && isFullscreen {
                scheduleHUDHide()
            }
        }
        .push(item: $reportSnapshot) { snap in
            FaultReportScreen(
                initialDescription: snap.defaultDescription,
                initialPhotos: [snap.image],
                unitOverride: activeUnitId,
                unitNameOverride: activePlantName
            )
        }
    }

    private func handleModalDismiss() {
        guard let action = deferredEventAction else { return }
        deferredEventAction = nil
        switch action {
        case .jumpReplay(let eventTime):
            jumpToEventReplay(at: eventTime)
        case .reportEvent(let img, let eventTime):
            reportMotionEvent(image: img, at: eventTime)
        }
    }

    private func pushFaultReport(for snapshot: CapturedSnapshot) {
        let wasLandscape = isFullscreen || fullscreenMounted || AppOrientationDelegate.isAnySceneLandscape
        resumeLiveOnAppear = (isLiveMode && !Self.isCameraUITest && (playing || session != nil) && !controller.isPaused)
        if mode == .replay && !Self.isCameraUITest && (playing || session != nil) && !controller.isPaused {
            resumeReplayAnchor = currentReplayDate
        }
        exitFullscreenIfNeeded(forDismiss: false)
        if wasLandscape {
            deferredTransitionTask?.cancel()
            deferredTransitionTask = Task { @MainActor in
                do { try await Task.sleep(nanoseconds: 360_000_000) } catch { return }
                reportSnapshot = snapshot
            }
        } else {
            reportSnapshot = snapshot
        }
    }

    private func minimizeToFloatingPIP() {
        guard !isMinimizingToPIP else { return }
        guard isLiveMode, let url = lastStreamURL else {
            showBanner("仅实时监控支持开启悬浮小窗")
            return
        }
        isMinimizingToPIP = true
        CameraReachabilityStore.shared.pauseProbing()
        stopVideoRecording(silent: true, saveManualToPhotos: true)
        stopMotionGuard()
        stopAutoTour(silent: true)
        Haptics.light()
        let camRow = activeRow
        let camList = cameras
        let resolvedPlant = activePlantName
        let plant = resolvedPlant.isEmpty ? "厂区监控" : resolvedPlant
        let uid = activeUnitId
        let useSoft = ((session?.profile ?? preferredProfile) == .rtspTCPSoftware)
        let fetchedAt = lastStreamURLFetchedAt ?? .distantPast
        let savedPoster = CameraThumbnailCache.shared.cachedImage(for: activeRow)
        let wasFullscreen = isFullscreen || fullscreenMounted || AppOrientationDelegate.isAnySceneLandscape
        exitFullscreenIfNeeded(forDismiss: true)
        // 先停止当前播放器释放海康 NVR 并发通道，保留缩略图定格避免黑屏闪现
        reset(keepPoster: savedPoster != nil)
        if let savedPoster { transitionPoster = savedPoster }
        deferredTransitionTask?.cancel()
        let closeAction = onClose
        let expectedToken = Net.shared.token
        deferredTransitionTask = Task { @MainActor in
            if wasFullscreen {
                do { try await Task.sleep(nanoseconds: 260_000_000) } catch { return }
            }
            guard !Task.isCancelled, !Net.shared.token.isEmpty, Net.shared.token == expectedToken else { return }
            // Clear reference BEFORE dismissing so `.onDisappear` never cancels the post-dismiss PiP presentation!
            deferredTransitionTask = nil
            if let closeAction {
                closeAction()
            } else {
                dismiss()
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 40_000_000)
                guard !Net.shared.token.isEmpty, Net.shared.token == expectedToken else { return }
                FloatingCameraPIPManager.shared.present(
                    camera: camRow,
                    cameras: camList,
                    plantName: plant,
                    unitId: uid,
                    url: url,
                    urlFetchedAt: fetchedAt,
                    preferSoftwareDecode: useSoft
                )
            }
        }
    }

    private func syncAudioSession() {
        let shouldHoldSession = (playing || session != nil)
            && !controller.isPaused
            && scenePhase == .active
            && activeModal?.isClipPlayback != true
        if shouldHoldSession {
            CameraAudioSessionCoordinator.shared.register(token: audioToken, wantsAudio: !controller.isMuted && !isDismissing)
        } else {
            CameraAudioSessionCoordinator.shared.unregister(token: audioToken)
        }
    }

    private func cleanupTemporaryClipIfUnpresented(_ url: URL?) {
        guard let url else { return }
        if presentedManualClipURL == url { return }
        if url.path.hasPrefix(FileManager.default.temporaryDirectory.path) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private var fullscreenOverlayBottomClearance: CGFloat {
        (mode == .replay && showHUD) ? 142 : 84
    }

    private func statusBannerView(_ text: String) -> some View {
        let hasPreviewCard = (recentSnapshot != nil || recentClip != nil)
        let baseBottom: CGFloat = isFullscreen ? fullscreenOverlayBottomClearance : 28
        return VStack {
            Spacer()
            Text(text)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .liquidGlassMedia(
                    in: Capsule(),
                    tint: Color.black.opacity(0.32),
                    interactive: false,
                    fallbackFill: Color.black.opacity(0.72)
                )
                .padding(.bottom, baseBottom + (hasPreviewCard ? 88 : 0))
        }
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    private var effectivePlayerMuted: Bool {
        controller.isMuted || isDismissing || scenePhase != .active || activeModal?.isClipPlayback == true
    }

    private func videoStage(isStageFullscreen: Bool, leadingInset: CGFloat = 16) -> some View {
        ZStack {
            Color.black

            // Native UIKit UIScrollView zoom/pan & gestures inside CameraStreamPlayer: 120Hz hardware-accelerated, zero SwiftUI re-renders.
            // Single/double tap handled in SwiftUI strictly below HUD overlays so UIScrollView recognizers never steal taps from iOS 26 glass buttons!
            CameraStreamPlayer(
                session: session,
                controller: controller,
                muted: effectivePlayerMuted,
                fillScreen: isStageFullscreen && fillFullscreen,
                fillPreference: fillFullscreen,
                isFullscreen: isStageFullscreen,
                isLocked: (isFullscreen && isFullscreenLocked) || showCameraDrawer,
                canZoom: playing,
                canSwipeCamera: canSwitchCameras && !Self.isCameraUITest,
                canBoostReplay: mode == .replay && playing && !controller.isPaused && !Self.isCameraUITest,
                onSwipeCamera: { delta in
                    suppressTapUntilUptime = ProcessInfo.processInfo.systemUptime + 0.18
                    stepCamera(by: delta)
                },
                onBrightnessChange: { value, active in
                    if !active {
                        suppressTapUntilUptime = ProcessInfo.processInfo.systemUptime + 0.18
                    }
                    handleBrightnessChange(value, active: active)
                },
                onReplayBoostChange: { active in
                    if !active {
                        suppressTapUntilUptime = ProcessInfo.processInfo.systemUptime + 0.18
                    }
                    handleReplayBoostChange(active)
                },
                onLiveStall: { revision in
                    handleLiveStall(revision: revision)
                },
                onReplayStall: { revision in
                    handleReplayStall(revision: revision)
                }
            ) { revision, failure, detail, logs, isEnded in
                guard let current = request, current.revision == revision else { return }
                if let failure {
                    let receivedAnyData = !(detail?.contains("收包 0 B") ?? true)
                    // Transparent 1x fresh-token retry if a genuinely cached prefetched single-use URL failed with 0 B before rendering (even if gateway sent RTSP EOF/ended)
                    if !hasRenderedCurrentRequest,
                       !(current.mode == .replay && isEnded),
                       !receivedAnyData,
                       currentRequestUsedPrefetch,
                       current.mode == .live,
                       !isDismissing {
                        currentRequestUsedPrefetch = false
                        prefetchedLiveURL = nil
                        prefetchedLiveAt = nil
                        session = nil
                        playing = false
                        error = nil
                        diagnostic = nil
                        request = Request(mode: current.mode, start: current.start, end: current.end,
                                          profile: current.profile, allowFallback: current.allowFallback,
                                          zeroByteTimeoutSeconds: 5.5)
                        return
                    }
                    // 0.5) 单路实时流首次起播遇到 NVR 并发拒绝/弱网 RTSP 握手 0 字节 -> 渐进超时（5.5s -> 7.0s）重取新令牌重连最多 2 次，绝不提前误标离线
                    if !hasRenderedCurrentRequest,
                       !(current.mode == .replay && isEnded),
                       !receivedAnyData,
                       current.mode == .live,
                       !isDismissing,
                       initialZeroByteRetryCount < 2,
                       let host = lastStreamURL?.host,
                       host != "127.0.0.1", host != "localhost" {
                        initialZeroByteRetryCount += 1
                        let retryAttempt = initialZeroByteRetryCount
                        let backoffNs: UInt64 = retryAttempt == 1 ? 450_000_000 : 1_000_000_000
                        let nextTimeout: TimeInterval = retryAttempt == 1 ? 5.5 : 7.0
                        prefetchedLiveURL = nil
                        prefetchedLiveAt = nil
                        session = nil
                        playing = false
                        error = nil
                        diagnostic = nil
                        liveReconnectTask?.cancel()
                        liveReconnectTask = Task { @MainActor in
                            do { try await Task.sleep(nanoseconds: backoffNs) } catch { return }
                            guard !Task.isCancelled, !self.isDismissing, self.scenePhase == .active else { return }
                            self.request = Request(
                                mode: current.mode,
                                start: current.start,
                                end: current.end,
                                profile: current.profile,
                                allowFallback: current.allowFallback,
                                zeroByteTimeoutSeconds: nextTimeout
                            )
                        }
                        return
                    }
                    if current.allowFallback,
                       !hasRenderedCurrentRequest,
                       !(current.mode == .replay && isEnded),
                       receivedAnyData,
                       !isDismissing,
                       let host = lastStreamURL?.host,
                       host != "127.0.0.1", host != "localhost" {
                        let fallbackProfile: StreamProfile = current.profile == .rtspTCPSoftware
                            ? .rtspTCPHardware : .rtspTCPSoftware
                        session = nil
                        playing = false
                        error = nil
                        diagnostic = nil
                        preferredProfile = fallbackProfile
                        CameraVLCLogStore.shared.reset(capture: true)
                        request = Request(mode: current.mode, start: current.start, end: current.end,
                                          profile: fallbackProfile, allowFallback: false,
                                          zeroByteTimeoutSeconds: 6.5)
                        return
                    }
                    if current.mode == .live && !Self.isCameraUITest && !hasRenderedCurrentRequest,
                       let host = lastStreamURL?.host, host != "127.0.0.1", host != "localhost" {
                        CameraReachabilityStore.shared.mark(activeRow, online: false)
                    }
                    if isRecordingVideo { stopVideoRecording(silent: false, saveManualToPhotos: true) }
                    if isFullscreenLocked {
                        lockHintTask?.cancel()
                        isFullscreenLocked = false
                        showLockHint = false
                        showHUD = true
                    }
                    stablePlaybackTask?.cancel()
                    stablePlaybackTask = nil
                    session = nil
                    playing = false
                    replayEnded = (current.mode == .replay && isEnded)
                    isSeekingReplay = false
                    transitionPoster = nil
                    error = failure
                    diagnostic = detail
                    vlcLogs = logs
                    copiedLogs = false
                    syncAudioSession()
                    handleTourCameraFailure()
                } else {
                    playing = true
                    hasRenderedCurrentRequest = true
                    if activeModal?.isClipPlayback == true && !controller.isPaused {
                        pausedForClipPreview = true
                        controller.togglePause()
                    }
                    replayEnded = false
                    isSeekingReplay = false
                    currentRequestUsedPrefetch = false
                    tourConsecutiveFailures = 0
                    error = nil
                    diagnostic = nil
                    vlcLogs = ""
                    stablePlaybackTask?.cancel()
                    let confirmedRevision = revision
                    stablePlaybackTask = Task { @MainActor in
                        do { try await Task.sleep(nanoseconds: 15_000_000_000) } catch { return }
                        guard self.request?.revision == confirmedRevision, self.playing else { return }
                        self.autoReconnectCount = 0
                        self.initialZeroByteRetryCount = 0
                        self.replayStallReconnectCount = 0
                    }
                    if current.mode == .live && !Self.isCameraUITest {
                        CameraReachabilityStore.shared.mark(activeRow, online: true)
                        if current.profile == .rtspTCPHardware {
                            CameraUserPreferences.setPrefersSoftwareDecode(false, for: activeRow)
                        } else if !current.allowFallback {
                            // Only remember per-camera software fallback when hardware decode failed and software recovered
                            CameraUserPreferences.setPrefersSoftwareDecode(true, for: activeRow)
                        }
                    }
                    if transitionPoster != nil {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
                            transitionPoster = nil
                        }
                    }
                    controller.coordinator?.setMuted(effectivePlayerMuted)
                    syncAudioSession()
                    if let savedRate = pendingReplayRate {
                        pendingReplayRate = nil
                        if current.mode == .replay && abs(savedRate - 1.0) > 0.01 {
                            controller.setRate(savedRate)
                        }
                    }
                    scheduleHUDHide()
                    scheduleAdjacentPrefetch()
                    scheduleThumbnailCapture(for: activeRow)
                    if motionGuardEnabled && isLiveMode && motionGuardTask == nil {
                        startMotionGuardLoop()
                    }
                }
            }
            .modifier(VideoStageTapModifier(
                canZoom: playing && !((isFullscreen && isFullscreenLocked) || showCameraDrawer),
                onSingleTap: {
                    guard ProcessInfo.processInfo.systemUptime >= suppressTapUntilUptime else { return }
                    if isFullscreen && isFullscreenLocked {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                            showLockHint.toggle()
                        }
                        if showLockHint { scheduleLockHintHide() } else { lockHintTask?.cancel() }
                    } else if playing || isSeekingReplay {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                            showHUD.toggle()
                        }
                        if showHUD {
                            scheduleHUDHide()
                        } else {
                            hudHideTask?.cancel()
                        }
                    }
                },
                onDoubleTapAt: { location in
                    controller.toggleDoubleTapZoom(at: location)
                    if (playing || isSeekingReplay) && !(isFullscreen && isFullscreenLocked) {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                            showHUD = true
                        }
                        scheduleHUDHide()
                    }
                }
            ))

            if error == nil && (request != nil || isDismissing || isMinimizingToPIP) && !Self.isCameraUITest, let poster = transitionPoster {
                Color.black
                    .overlay {
                        Image(uiImage: poster)
                            .resizable()
                            .aspectRatio(contentMode: (isStageFullscreen && fillFullscreen) ? .fill : .fit)
                            .blur(radius: 3)
                    }
                    .clipped()
                    .overlay(Color.black.opacity(0.45))
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }

            if let error {
                Button {
                    startPlayback(anchor: replayResumeAnchor)
                } label: {
                    videoStatus(error, detail: diagnostic, icon: "arrow.clockwise.circle")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("camera-start")
            } else if request == nil && !isDismissing && !isMinimizingToPIP {
                Button { startPlayback() } label: {
                    VStack(spacing: 10) {
                        Image(systemName: "play.circle.fill")
                            .font(.system(size: 44))
                            .foregroundStyle(.white.opacity(0.92))
                        Text(isLiveMode ? "点击画面播放监控" : "选好时段后点此播放录像")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.85))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("camera-start")
                .disabled(mode == .replay && start >= end)
            } else if !playing {
                let hint: String = {
                    if isSeekingReplay {
                        return "正在跳转至 \(Self.clockFormat.string(from: replayAnchor))…"
                    }
                    if session == nil { return "正在获取视频…" }
                    return request?.allowFallback == false ? "正在优化视频连接…" : "正在连接视频…"
                }()
                HStack(spacing: 8) {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(0.85)
                    Text(hint)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .liquidGlassMedia(
                    in: Capsule(),
                    tint: Color.black.opacity(0.55),
                    interactive: false,
                    fallbackFill: Color.black.opacity(0.74)
                )
                .allowsHitTesting(false)
            }

            let hasPortraitTopLeftStatus = !isStageFullscreen && playing && (isRecordingVideo || (motionGuardEnabled && isLiveMode))
            if playing && (isRecordingVideo || (motionGuardEnabled && isLiveMode)) && !isFullscreenLocked {
                VStack {
                    HStack(spacing: 6) {
                        if isRecordingVideo {
                            Button {
                                toggleVideoRecording()
                            } label: {
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(Color(hex: 0xEF4444))
                                        .frame(width: 7, height: 7)
                                    CameraRecordDurationLabel(telemetry: controller.telemetry, prefix: "REC ")
                                        .font(.caption2.weight(.bold).monospacedDigit())
                                        .foregroundStyle(.white)
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(Color.black.opacity(0.64), in: Capsule())
                                .overlay(Capsule().strokeBorder(Color(hex: 0xEF4444).opacity(0.65), lineWidth: 0.8))
                                .frame(minHeight: 44)
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("停止录屏")
                        }
                        if motionGuardEnabled && isLiveMode {
                            MotionGuardLiveBadge(liveMeter: motionLiveMeter)
                        }
                        Spacer()
                    }
                    .padding(.top, isStageFullscreen ? (showHUD ? 68 : 14) : 10)
                    .padding(.leading, isStageFullscreen ? max(16, leadingInset) : 10)
                    Spacer()
                }
                .environment(\.colorScheme, .dark)
            }

            if !isStageFullscreen && playing && !isRotatingStage && !pendingInitialFullscreen {
                if showHUD {
                    portraitHUD(topLeftStatusOccupied: hasPortraitTopLeftStatus)
                } else if controller.zoomScale > 1.05 {
                    VStack {
                        HStack {
                            Button {
                                resetZoom()
                            } label: {
                                Text(String(format: "%.1f× 还原", controller.zoomScale))
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 6)
                                    .liquidGlassMedia(
                                        in: Capsule(),
                                        tint: Color.black.opacity(0.42),
                                        interactive: true,
                                        fallbackFill: Color.black.opacity(0.66)
                                    )
                                    .environment(\.colorScheme, .dark)
                            }
                            .buttonStyle(AdaptivePressButtonStyle())
                            Spacer()
                        }
                        .padding(.horizontal, 10)
                        .padding(.top, hasPortraitTopLeftStatus ? 56 : 10)
                        Spacer()
                    }
                }
            }
        }
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: (!isStageFullscreen && portraitWidth > 640) ? 16 : 0, style: .continuous))
    }

    private func snapshotPreviewCard(_ snapshot: CapturedSnapshot) -> some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                HStack(spacing: 10) {
                    Image(uiImage: snapshot.image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 62, height: 46)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.25), lineWidth: 0.6)
                        )

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 4) {
                            Image(systemName: snapshot.savedToPhotos ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(snapshot.savedToPhotos ? .green : .orange)
                            Text(snapshot.savedToPhotos ? "已存相册" : "已截屏")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                            Spacer(minLength: 4)
                            Button {
                                dismissSnapshotCard()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(.white.opacity(0.75))
                                    .frame(width: 32, height: 32)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("关闭截图提示")
                        }
                        HStack(spacing: 6) {
                            Button {
                                Haptics.selection()
                                dismissSnapshotCard()
                                activeModal = .shareSnapshot(snapshot)
                            } label: {
                                Label("分享", systemImage: "square.and.arrow.up")
                                    .font(.caption2.weight(.semibold))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.82)
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(Color.white.opacity(0.22), in: Capsule())
                            }
                            .buttonStyle(TactilePressButtonStyle())

                            if !Self.isCameraUITest {
                                Button {
                                    Haptics.selection()
                                    dismissSnapshotCard()
                                    pushFaultReport(for: snapshot)
                                } label: {
                                    Label("报异常", systemImage: "exclamationmark.triangle.fill")
                                        .font(.caption2.weight(.semibold))
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.82)
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 5)
                                        .background(C.bar.opacity(0.92), in: Capsule())
                                }
                                .buttonStyle(TactilePressButtonStyle())
                            }
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: 276)
                .liquidGlassMedia(
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous),
                    tint: Color.black.opacity(0.36),
                    interactive: false,
                    fallbackFill: Color.black.opacity(0.78)
                )
                .environment(\.colorScheme, .dark)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, isFullscreen ? fullscreenOverlayBottomClearance : 26)
        }
    }

    private var fullscreenLockedOverlay: some View {
        VStack {
            HStack {
                if showLockHint {
                    Button {
                        toggleFullscreenLock()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "lock.fill")
                                .font(.caption.weight(.semibold))
                            Text("已锁定 · 点击解锁")
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .frame(height: 40)
                        .liquidGlassMedia(
                            in: Capsule(),
                            tint: Color.black.opacity(0.32),
                            interactive: true,
                            fallbackFill: Color.black.opacity(0.62)
                        )
                        .frame(minHeight: 44)
                        .contentShape(Capsule())
                    }
                    .buttonStyle(AdaptivePressButtonStyle())
                    .accessibilityLabel("解除全屏防误触锁定")
                    .transition(.opacity)
                }
                Spacer()
            }
            .padding(.top, 12)
            Spacer()
        }
    }

    private func portraitHUD(topLeftStatusOccupied: Bool) -> some View {
        VStack {
            AdaptiveGlassContainer(spacing: 8) {
                HStack(alignment: .top) {
                    if controller.zoomScale > 1.05 {
                        Button {
                            resetZoom()
                        } label: {
                            Text(String(format: "%.1f× 还原", controller.zoomScale))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .liquidGlassMedia(
                                    in: Capsule(),
                                    tint: Color.black.opacity(0.28),
                                    interactive: true,
                                    fallbackFill: Color.black.opacity(0.55)
                                )
                        }
                        .buttonStyle(AdaptivePressButtonStyle())
                        .padding(.top, topLeftStatusOccupied ? 46 : 0)
                    }
                    Spacer()
                    if controller.isPaused {
                        Text("已暂停")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .liquidGlassMedia(
                                in: Capsule(),
                                tint: Color.black.opacity(0.28),
                                interactive: false,
                                fallbackFill: Color.black.opacity(0.55)
                            )
                    } else {
                        CameraMetricsBadge(telemetry: controller.telemetry, style: .portraitGlass)
                    }
                }
            }
            .padding(10)
            .background(
                LinearGradient(
                    colors: [Color.black.opacity(0.46), Color.black.opacity(0.0)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .allowsHitTesting(false)
            )
            Spacer()
            AdaptiveGlassContainer(spacing: 10) {
                HStack(spacing: 10) {
                    HStack(spacing: 2) {
                        hudButton(controller.isPaused ? "play.fill" : "pause.fill", label: controller.isPaused ? "继续播放" : "暂停") {
                            togglePlayPause()
                            scheduleHUDHide()
                        }
                        hudButton(controller.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill", label: controller.isMuted ? "取消静音" : "静音") {
                            toggleMute()
                            scheduleHUDHide()
                        }
                        hudButton("camera.fill", label: "截图") {
                            takeSnapshot()
                            scheduleHUDHide()
                        }
                        if !Self.isCameraUITest {
                            Button {
                                toggleVideoRecording()
                                scheduleHUDHide()
                            } label: {
                                Image(systemName: isRecordingVideo ? "stop.circle.fill" : "record.circle")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(isRecordingVideo ? Color(hex: 0xEF4444) : .white)
                                    .frame(minWidth: 34, minHeight: 34)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.88))
                            .accessibilityLabel(isRecordingVideo ? "停止录屏" : "开始录屏")
                        }
                        if !Self.isCameraUITest && isLiveMode && lastStreamURL != nil {
                            hudButton("pip.enter", label: "悬浮小窗") {
                                minimizeToFloatingPIP()
                            }
                        }
                        hudButton(controller.zoomScale > 1.05 ? "minus.magnifyingglass" : "plus.magnifyingglass", label: "缩放") {
                            cycleZoom()
                            scheduleHUDHide()
                        }
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 40)
                    .liquidGlassMedia(
                        in: Capsule(),
                        tint: Color.black.opacity(0.38),
                        interactive: false,
                        fallbackFill: Color.black.opacity(0.62)
                    )

                    Spacer()

                    Button {
                        enterFullscreen()
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 40, height: 40)
                            .liquidGlassMedia(
                                in: Circle(),
                                tint: Color.black.opacity(0.38),
                                interactive: true,
                                fallbackFill: Color.black.opacity(0.62)
                            )
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(AdaptivePressButtonStyle())
                    .accessibilityLabel("全屏播放")
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 12)
            .padding(.bottom, 10)
            .background(
                LinearGradient(
                    colors: [Color.black.opacity(0.0), Color.black.opacity(0.56)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .allowsHitTesting(false)
            )
        }
        .environment(\.colorScheme, .dark)
    }

    private var fullscreenMinimalOverlay: some View {
        VStack {
            if !playing || Self.isCameraUITest || controller.zoomScale > 1.05 {
                AdaptiveGlassContainer(spacing: 10) {
                    HStack(spacing: 10) {
                        if !playing || Self.isCameraUITest {
                            Button { exitFullscreen() } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "chevron.left")
                                        .font(.system(size: 15.5, weight: .semibold))
                                    Text("退出")
                                        .font(.system(size: 15, weight: .semibold))
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .frame(height: 40)
                                .liquidGlassMedia(
                                    in: Capsule(),
                                    tint: Color.black.opacity(0.26),
                                    interactive: true,
                                    fallbackFill: Color.black.opacity(0.48)
                                )
                                .frame(minHeight: 44)
                                .contentShape(Capsule())
                            }
                            .buttonStyle(AdaptivePressButtonStyle())
                            .accessibilityLabel("退出全屏")
                        }

                        if controller.zoomScale > 1.05 {
                            Button {
                                resetZoom()
                            } label: {
                                Text(String(format: "%.1f× 还原", controller.zoomScale))
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 12)
                                    .frame(height: 40)
                                    .liquidGlassMedia(
                                        in: Capsule(),
                                        tint: Color.black.opacity(0.26),
                                        interactive: true,
                                        fallbackFill: Color.black.opacity(0.48)
                                    )
                            }
                            .buttonStyle(AdaptivePressButtonStyle())
                        }

                        if !playing {
                            Text(activeRow.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.94))
                                .lineLimit(1)
                                .padding(.horizontal, 12)
                                .frame(height: 40)
                                .liquidGlassMedia(
                                    in: Capsule(),
                                    tint: Color.black.opacity(0.24),
                                    interactive: false,
                                    fallbackFill: Color.black.opacity(0.42)
                                )
                        }

                        Spacer()
                    }
                }
                .padding(.top, 12)
            }

            Spacer()

            if (tourIntervalSeconds != nil && mode == .live && !Self.isCameraUITest) || (!playing && canSwitchCameras) {
                AdaptiveGlassContainer(spacing: 10) {
                    HStack(spacing: 10) {
                        Spacer()
                        if let interval = tourIntervalSeconds, mode == .live, !Self.isCameraUITest {
                            Button {
                                stopAutoTour(silent: false)
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: Self.tourSymbol(active: true))
                                        .font(.caption2.weight(.semibold))
                                    CameraTourCountdownLabel(telemetry: controller.telemetry, prefix: "轮巡 ", suffix: "s · 停止")
                                        .font(.caption2.weight(.semibold).monospacedDigit())
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 7)
                                .liquidGlassMedia(
                                    in: Capsule(),
                                    tint: C.bar.opacity(0.45),
                                    interactive: true,
                                    fallbackFill: C.bar.opacity(0.72)
                                )
                            }
                            .buttonStyle(AdaptivePressButtonStyle())
                            .accessibilityLabel("停止自动轮巡，间隔\(interval)秒")
                        }

                        if !playing && canSwitchCameras {
                            HStack(spacing: 8) {
                                Button { stepCamera(by: -1) } label: {
                                    Image(systemName: "backward.end.fill")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .frame(width: 36, height: 36)
                                        .liquidGlassMedia(
                                            in: Circle(),
                                            tint: Color.black.opacity(0.26),
                                            interactive: true,
                                            fallbackFill: Color.black.opacity(0.48)
                                        )
                                }
                                .buttonStyle(AdaptivePressButtonStyle())
                                .accessibilityLabel("上一个摄像头")

                                Button { stepCamera(by: 1) } label: {
                                    Image(systemName: "forward.end.fill")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .frame(width: 36, height: 36)
                                        .liquidGlassMedia(
                                            in: Circle(),
                                            tint: Color.black.opacity(0.26),
                                            interactive: true,
                                            fallbackFill: Color.black.opacity(0.48)
                                        )
                                }
                                .buttonStyle(AdaptivePressButtonStyle())
                                .accessibilityLabel("下一个摄像头")
                            }
                        }
                    }
                }
                .padding(.bottom, 10)
            }
        }
    }

    private func fullscreenHUD(fullWidth: CGFloat, leadingInset: CGFloat, trailingInset: CGFloat, bottomInset: CGFloat) -> some View {
        let compact = fullWidth < 700
        let iconSz: CGFloat = compact ? 16 : 18
        let btnSz: CGFloat = compact ? 34 : 38
        let barH: CGFloat = compact ? 42 : 46

        return VStack(spacing: 0) {
            AdaptiveGlassContainer(spacing: 10) {
                HStack(spacing: 10) {
                    Button { exitFullscreen() } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 15.5, weight: .semibold))
                            Text("退出")
                                .font(.system(size: 15, weight: .semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .frame(height: 40)
                        .liquidGlassMedia(
                            in: Capsule(),
                            tint: Color.black.opacity(0.24),
                            interactive: true,
                            fallbackFill: Color.black.opacity(0.46)
                        )
                        .frame(minHeight: 44)
                        .contentShape(Capsule())
                    }
                    .buttonStyle(AdaptivePressButtonStyle())
                    .accessibilityLabel("退出全屏")

                    Group {
                        if canSwitchCameras {
                            Button {
                                Haptics.selection()
                                hudHideTask?.cancel()
                                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                                    showCameraDrawer = true
                                }
                            } label: {
                                fullscreenTitlePillContent(showChevron: true)
                            }
                            .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.96))
                            .accessibilityLabel("切换摄像头，当前 \(activeRow.title)")
                        } else {
                            fullscreenTitlePillContent(showChevron: false)
                        }
                    }

                    if controller.zoomScale > 1.05 {
                        Button {
                            resetZoom()
                        } label: {
                            Text(String(format: "%.1f× 还原", controller.zoomScale))
                                .font(.system(size: 13.5, weight: .semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .frame(height: 40)
                                .liquidGlassMedia(
                                    in: Capsule(),
                                    tint: Color.black.opacity(0.24),
                                    interactive: true,
                                    fallbackFill: Color.black.opacity(0.46)
                                )
                        }
                        .buttonStyle(AdaptivePressButtonStyle())
                    }

                    // Keep top-right 100% clear so Hikvision camera OSD timestamp is never covered!
                    Spacer(minLength: 120)
                }
            }
            .padding(.leading, max(16, leadingInset))
            .padding(.trailing, max(16, trailingInset))
            .padding(.top, 12)
            .padding(.bottom, 12)
            .background(
                LinearGradient(colors: [.black.opacity(0.42), .clear], startPoint: .top, endPoint: .bottom)
                    .allowsHitTesting(false)
            )

            Spacer()

            // Side-center lock button (Hik-Connect / Bilibili flagship ergonomic placement, zero OSD obstruction)
            HStack {
                Spacer()
                Button {
                    toggleFullscreenLock()
                } label: {
                    Image(systemName: "lock.open.fill")
                        .font(.system(size: 17.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .liquidGlassMedia(
                            in: Circle(),
                            tint: Color.black.opacity(0.26),
                            interactive: true,
                            fallbackFill: Color.black.opacity(0.48)
                        )
                }
                .buttonStyle(AdaptivePressButtonStyle())
                .accessibilityLabel("锁定全屏防误触")
            }
            .padding(.leading, max(16, leadingInset))
            .padding(.trailing, max(16, trailingInset))

            Spacer()

            VStack(spacing: 8) {
                if mode == .replay {
                    replayTimelineBar(darkBackground: true)
                        .padding(.horizontal, 6)
                }

                // Compact split Apple AVPlayer-style glass capsules — comfortably sized icons for landscape thumb control!
                AdaptiveGlassContainer(spacing: compact ? 6 : 9) {
                    HStack(spacing: compact ? 6 : 9) {
                        HStack(spacing: compact ? 2 : (mode == .replay ? 3 : 5)) {
                            hudButton(controller.isPaused ? "play.fill" : "pause.fill", label: controller.isPaused ? "继续播放" : "暂停", iconSize: iconSz, frameSize: btnSz) {
                                togglePlayPause()
                                scheduleHUDHide()
                            }
                            if mode == .replay {
                                hudButton("gobackward.15", label: "快退15秒", iconSize: iconSz, frameSize: btnSz) {
                                    jumpReplay(by: -15)
                                    scheduleHUDHide()
                                }
                                hudButton("goforward.15", label: "快进15秒", iconSize: iconSz, frameSize: btnSz) {
                                    jumpReplay(by: 15)
                                    scheduleHUDHide()
                                }
                                fullscreenSpeedCycleButton(buttonSize: btnSz)
                            }
                            hudButton(controller.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill", label: controller.isMuted ? "取消静音" : "静音", iconSize: iconSz, frameSize: btnSz) {
                                toggleMute()
                                scheduleHUDHide()
                            }
                            hudButton("camera.fill", label: "截图", iconSize: iconSz, frameSize: btnSz) {
                                takeSnapshot()
                                scheduleHUDHide()
                            }
                            if !Self.isCameraUITest {
                                Button {
                                    toggleVideoRecording()
                                    scheduleHUDHide()
                                } label: {
                                    Image(systemName: isRecordingVideo ? "stop.circle.fill" : "record.circle")
                                        .font(.system(size: iconSz, weight: .semibold))
                                        .foregroundStyle(isRecordingVideo ? Color(hex: 0xEF4444) : .white)
                                        .frame(minWidth: btnSz, minHeight: btnSz)
                                        .contentShape(Capsule())
                                }
                                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.88))
                                .accessibilityLabel(isRecordingVideo ? "停止录屏" : "开始录屏")
                            }
                            if !Self.isCameraUITest && isLiveMode && lastStreamURL != nil {
                                hudButton("pip.enter", label: "悬浮小窗", iconSize: iconSz, frameSize: btnSz) {
                                    minimizeToFloatingPIP()
                                }
                            }
                            hudButton(controller.zoomScale > 1.05 ? "minus.magnifyingglass" : "plus.magnifyingglass", label: "缩放", iconSize: iconSz, frameSize: btnSz) {
                                cycleZoom()
                                scheduleHUDHide()
                            }
                        }
                        .padding(.horizontal, compact ? 7 : 10)
                        .frame(height: barH)
                        .liquidGlassMedia(
                            in: Capsule(),
                            tint: Color.black.opacity(0.24),
                            interactive: false,
                            fallbackFill: Color.black.opacity(0.46)
                        )

                        Spacer(minLength: 4)

                        if canSwitchCameras {
                            HStack(spacing: compact ? 2 : 3) {
                                Button { stepCamera(by: -1) } label: {
                                    Image(systemName: "backward.end.fill")
                                        .font(.system(size: compact ? 14.5 : 16, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .frame(width: compact ? 32 : 36, height: btnSz)
                                        .contentShape(Circle())
                                }
                                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.88))
                                .accessibilityLabel("上一个摄像头")

                                Button { stepCamera(by: 1) } label: {
                                    Image(systemName: "forward.end.fill")
                                        .font(.system(size: compact ? 14.5 : 16, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .frame(width: compact ? 32 : 36, height: btnSz)
                                        .contentShape(Circle())
                                }
                                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.88))
                                .accessibilityLabel("下一个摄像头")

                                if mode == .live && !Self.isCameraUITest {
                                    fullscreenTourCycleButton(buttonSize: btnSz)
                                }
                            }
                            .padding(.horizontal, compact ? 5 : 7)
                            .frame(height: barH)
                            .liquidGlassMedia(
                                in: Capsule(),
                                tint: Color.black.opacity(0.24),
                                interactive: false,
                                fallbackFill: Color.black.opacity(0.46)
                            )
                        }

                        Button {
                            toggleFullscreenStretch()
                        } label: {
                            Text(fillFullscreen ? "铺满" : "原比例")
                                .font(.system(size: compact ? 13 : 14, weight: .semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundStyle(.white)
                                .padding(.horizontal, compact ? 11 : 14)
                                .frame(height: barH)
                                .liquidGlassMedia(
                                    in: Capsule(),
                                    tint: fillFullscreen ? C.bar.opacity(0.55) : Color.black.opacity(0.24),
                                    interactive: true,
                                    fallbackFill: fillFullscreen ? C.bar.opacity(0.75) : Color.black.opacity(0.46)
                                )
                                .contentShape(Capsule())
                        }
                        .buttonStyle(AdaptivePressButtonStyle())
                        .accessibilityLabel(fillFullscreen ? "切换为原始比例" : "切换为铺满全屏")

                        Button {
                            exitFullscreen()
                        } label: {
                            Image(systemName: "arrow.down.right.and.arrow.up.left")
                                .font(.system(size: compact ? 16 : 18, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: barH, height: barH)
                                .liquidGlassMedia(
                                    in: Circle(),
                                    tint: Color.black.opacity(0.24),
                                    interactive: true,
                                    fallbackFill: Color.black.opacity(0.46)
                                )
                                .contentShape(Circle())
                        }
                        .buttonStyle(AdaptivePressButtonStyle())
                        .accessibilityLabel("退出全屏")
                    }
                }
            }
            .padding(.leading, max(16, leadingInset))
            .padding(.trailing, max(16, trailingInset))
            .padding(.top, 16)
            .padding(.bottom, max(20, bottomInset + 4))
            .background(
                LinearGradient(
                    colors: [.clear, .black.opacity(0.24), .black.opacity(0.56)],
                    startPoint: .top, endPoint: .bottom
                )
                .allowsHitTesting(false)
            )
        }
    }

    private func fullscreenTitlePillContent(showChevron: Bool) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                Text(activeRow.title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if showChevron {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.85))
                }
            }

            Text(isLiveMode ? "实时" : "回放")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(isLiveMode ? Color.green.opacity(0.82) : Color.blue.opacity(0.84), in: Capsule())

            CameraMetricsBadge(telemetry: controller.telemetry, style: .fullscreenInline)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
        .liquidGlassMedia(
            in: Capsule(),
            tint: Color.black.opacity(0.32),
            interactive: showChevron,
            fallbackFill: Color.black.opacity(0.56)
        )
        .contentShape(Capsule())
    }

    private func hudButton(_ systemName: String, label: String, iconSize: CGFloat = 15.5, frameSize: CGFloat = 34, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(.white)
                .frame(minWidth: frameSize, minHeight: frameSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.88))
        .accessibilityLabel(label)
    }

    private var activeReplayDisplayRate: Float {
        (mode == .replay && !playing) ? (pendingReplayRate ?? controller.rate) : controller.rate
    }

    private func speedMenu(lightText: Bool) -> some View {
        let displayRate = activeReplayDisplayRate
        return Menu {
            ForEach(Self.speeds, id: \.self) { speed in
                Button {
                    if mode == .replay && !playing {
                        pendingReplayRate = speed
                    }
                    controller.setRate(speed)
                    showBanner("播放速度 \(Self.speedLabel(speed))")
                    if isFullscreen { scheduleHUDHide() }
                } label: {
                    if abs(displayRate - speed) < 0.01 {
                        Label(Self.speedLabel(speed), systemImage: "checkmark")
                    } else {
                        Text(Self.speedLabel(speed))
                    }
                }
            }
        } label: {
            HStack(spacing: 3) {
                Text(Self.speedLabel(displayRate))
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .opacity(0.75)
            }
            .foregroundStyle(lightText ? .white : C.barAccent)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(lightText ? Color.white.opacity(0.20) : C.barAccent.opacity(0.14), in: Capsule())
        }
    }

    private static func speedLabel(_ rate: Float) -> String {
        rate == floor(rate) ? "\(Int(rate))×" : String(format: "%.1f×", rate)
    }

    private func fullscreenSpeedCycleButton(buttonSize: CGFloat = 36) -> some View {
        let displayRate = activeReplayDisplayRate
        return Button {
            Haptics.selection()
            let idx = Self.speeds.firstIndex(where: { abs($0 - displayRate) < 0.05 }) ?? 1
            let next = Self.speeds[(idx + 1) % Self.speeds.count]
            if mode == .replay && !playing {
                pendingReplayRate = next
            }
            controller.setRate(next)
            showBanner("播放速度 \(Self.speedLabel(next))")
            scheduleHUDHide()
        } label: {
            Text(Self.speedLabel(displayRate))
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.white)
                .padding(.horizontal, 9)
                .frame(minHeight: max(28, buttonSize - 6))
                .background(Color.white.opacity(0.22), in: Capsule())
                .frame(minHeight: buttonSize)
                .contentShape(Capsule())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.90))
        .accessibilityLabel("切换回放倍速")
    }

    private func fullscreenTourCycleButton(buttonSize: CGFloat = 38) -> some View {
        Button {
            let options: [Int?] = [nil, 15, 30, 60]
            let idx = options.firstIndex(of: tourIntervalSeconds) ?? 0
            let next = options[(idx + 1) % options.count]
            if let sec = next {
                startAutoTour(interval: sec)
            } else {
                stopAutoTour(silent: false)
                scheduleHUDHide()
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: Self.tourSymbol(active: tourIntervalSeconds != nil))
                    .font(.system(size: buttonSize < 36 ? 15 : 16.5, weight: .semibold))
                if tourIntervalSeconds != nil {
                    CameraTourCountdownLabel(telemetry: controller.telemetry, prefix: "", suffix: "s")
                        .font(.caption.weight(.semibold).monospacedDigit())
                }
            }
            .foregroundStyle(tourIntervalSeconds != nil ? Color.cyan : .white)
            .padding(.horizontal, tourIntervalSeconds != nil ? 8 : 0)
            .frame(minWidth: buttonSize, minHeight: buttonSize)
            .contentShape(Capsule())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.90))
        .accessibilityLabel(tourIntervalSeconds != nil ? "切换或关闭自动轮巡" : "开启自动轮巡")
    }

    private func replayTimelineBar(darkBackground: Bool) -> some View {
        CameraReplayTimelineBar(
            telemetry: controller.telemetry,
            start: start,
            end: end,
            replayAnchor: replayAnchor,
            pendingJumpTarget: pendingJumpTarget,
            motionMarkers: currentReplayMotionMarkers,
            darkBackground: darkBackground,
            isScrubbing: $isScrubbing,
            onBeginScrub: {
                hudHideTask?.cancel()
                pendingJumpTask?.cancel()
                pendingJumpTask = nil
                pendingJumpTarget = nil
                pendingJumpAccumulated = 0
            },
            onCommitSeek: { fraction in
                commitReplaySeek(fraction: fraction)
                if isFullscreen { scheduleHUDHide() }
            },
            onCancelScrub: {
                if isFullscreen { scheduleHUDHide() }
            }
        )
    }

    @ViewBuilder
    private var replayMotionMarkerBar: some View {
        let markers = currentReplayMotionMarkers
        if !markers.isEmpty {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(Color(hex: 0xF97316))
                        .frame(width: 7, height: 7)
                    Text("本段 \(markers.count) 处动检异动")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(C.text)
                }
                Spacer(minLength: 4)
                Button {
                    stepReplayMotionMarker(forward: false)
                } label: {
                    Text("上一异动")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(C.warnOrange)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(C.warnOrange.opacity(0.12), in: Capsule())
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))

                Button {
                    stepReplayMotionMarker(forward: true)
                } label: {
                    Text("下一异动")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(C.warnOrange)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(C.warnOrange.opacity(0.12), in: Capsule())
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
            }
            .padding(.top, 2)
        }
    }

    private func stepReplayMotionMarker(forward: Bool) {
        let markers = currentReplayMotionMarkers
        guard !markers.isEmpty else { return }
        Haptics.selection()
        let cur = currentReplayDate
        let chosen: TimelineMotionMarker
        if forward {
            chosen = markers.first(where: { $0.timestamp.timeIntervalSince(cur) > 6 }) ?? markers[0]
        } else {
            chosen = markers.last(where: { cur.timeIntervalSince($0.timestamp) > 6 }) ?? markers[markers.count - 1]
        }
        // 5s pre-roll so operator immediately sees what entered frame
        let preRoll = max(start, chosen.timestamp.addingTimeInterval(-5))
        seekReplayByReload(to: preRoll)
    }

    private var portraitControls: some View {
        VStack(spacing: 12) {
            if !Self.isCameraUITest {
                portraitQuickToolsBar
            }

            if mode == .events && !Self.isCameraUITest {
                CameraMotionEventsPanel(
                    cameraKey: activeCameraKey,
                    cameraTitle: activeRow.title,
                    isLivePlaying: playing && isLiveMode,
                    guardEnabled: $motionGuardEnabled,
                    sensitivity: $motionSensitivity,
                    alertSoundEnabled: $motionAlertSound,
                    autoRecordClip: $motionAutoRecordClip,
                    liveMeter: motionLiveMeter,
                    onToggleGuard: { enabled in
                        setMotionGuardEnabled(enabled)
                    },
                    onSelectEvent: { event in
                        activeModal = .motionEvent(event)
                    }
                )
            } else {
            if canSwitchCameras, let idx = currentCameraIndex {
                HStack(spacing: 8) {
                    Button { stepCamera(by: -1) } label: {
                        Label("上一路", systemImage: "chevron.left")
                            .font(.footnote.weight(.medium))
                            .frame(maxWidth: .infinity, minHeight: 32)
                    }
                    .buttonStyle(.bordered)
                    .tint(C.barAccent)

                    if mode == .live && !Self.isCameraUITest {
                        tourMenu(compactDark: false, indexText: "\(idx + 1)/\(cameras.count)")
                    } else {
                        Text("\(idx + 1) / \(cameras.count)")
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 46, minHeight: 40)
                    }

                    Button { stepCamera(by: 1) } label: {
                        HStack(spacing: 4) {
                            Text("下一路")
                            Image(systemName: "chevron.right")
                        }
                        .font(.footnote.weight(.medium))
                        .frame(maxWidth: .infinity, minHeight: 32)
                    }
                    .buttonStyle(.bordered)
                    .tint(C.barAccent)
                }
            }

            if playing || isSeekingReplay {
                HStack(spacing: 12) {
                    HStack(spacing: 6) {
                        Circle().fill((isSeekingReplay && !playing) ? C.barAccent : (controller.isPaused ? .orange : .green)).frame(width: 7, height: 7)
                        Text((isSeekingReplay && !playing) ? "正在跳转…" : (controller.isPaused ? "已暂停" : "正在播放"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier(playing ? "camera-playing" : "camera-seeking")
                    .accessibilityValue("mounts=\(controller.surfaceMountCount)")
                    if !controller.isPaused && playing {
                        CameraMetricsBadge(telemetry: controller.telemetry, style: .portraitSecondary)
                    }
                    Spacer(minLength: 4)
                    Button("重连") {
                        startPlayback(anchor: replayResumeAnchor)
                    }
                        .font(.footnote)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(C.barAccent)
                        .accessibilityIdentifier("camera-start")
                    Button("停止播放") {
                        stopAutoTour(silent: true)
                        reset()
                    }
                        .font(.footnote)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(C.dangerRed)
                }

                if mode == .replay {
                    VStack(spacing: 10) {
                        replayTimelineBar(darkBackground: false)
                        replayMotionMarkerBar
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                Button { jumpReplay(by: -15) } label: {
                                    Label("-15s", systemImage: "gobackward.15")
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.85)
                                }
                                .buttonStyle(.bordered)
                                .tint(C.barAccent)
                                .controlSize(.small)
                                Button { togglePlayPause() } label: {
                                    Label(controller.isPaused ? "继续" : "暂停",
                                          systemImage: controller.isPaused ? "play.fill" : "pause.fill")
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.85)
                                }
                                .buttonStyle(.bordered)
                                .tint(C.barAccent)
                                .controlSize(.small)
                                Button { jumpReplay(by: 15) } label: {
                                    Label("+15s", systemImage: "goforward.15")
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.85)
                                }
                                .buttonStyle(.bordered)
                                .tint(C.barAccent)
                                .controlSize(.small)
                                speedMenu(lightText: false)
                            }
                            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(12)
                    .elevatedCard(cornerRadius: 14)
                }
            } else if mode == .replay && (replayEnded || error != nil) && start < end {
                VStack(spacing: 10) {
                    replayTimelineBar(darkBackground: false)
                    replayMotionMarkerBar
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            Button { jumpReplay(by: -15) } label: {
                                Label("-15s", systemImage: "gobackward.15")
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                            }
                            .buttonStyle(.bordered)
                            .tint(C.barAccent)
                            .controlSize(.small)
                            Button { jumpReplay(by: 15) } label: {
                                Label("+15s", systemImage: "goforward.15")
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                            }
                            .buttonStyle(.bordered)
                            .tint(C.barAccent)
                            .controlSize(.small)
                            Button { startPlayback(anchor: replayEnded ? start : replayResumeAnchor) } label: {
                                Label(replayEnded ? "重播本段" : "重试当前点", systemImage: "arrow.counterclockwise")
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(C.bar)
                            .controlSize(.small)
                            speedMenu(lightText: false)
                        }
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(12)
                .elevatedCard(cornerRadius: 14)
            } else if request != nil && error == nil {
                HStack {
                    Spacer()
                    Button("停止播放") {
                        stopAutoTour(silent: true)
                        reset()
                    }
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            if mode == .replay {
                replayQuickPresets
                DateRangeBar(start: $start, end: $end, includesTime: true, horizontalPadding: 0)
                if start >= end {
                    Text("结束时间需晚于开始时间")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 4)
                }
                Button { startPlayback() } label: {
                    Text("查询录像")
                        .frame(maxWidth: .infinity, minHeight: 30)
                }
                .buttonStyle(.borderedProminent)
                .tint(C.bar)
                .controlSize(.large)
                .disabled(start >= end)
            }

            if error != nil {
                HStack(spacing: 16) {
                    Button("重新连接") {
                        startPlayback(anchor: replayResumeAnchor)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(C.bar)
                    if let url = lastStreamURL, let vlcURL = externalVLCURL(for: url) {
                        Button("用外部 VLC 打开") { openURL(vlcURL) }
                            .buttonStyle(.bordered)
                            .tint(C.barAccent)
                    }
                }
            }

            if error != nil, let diagnostic, diagnostic.contains("收包 0 B") {
                Text("提示：外网看厂区监控时，若开启了「系统设置 → 运营管理 → 本地网络」可能导致收不到数据，请关闭「本地网络」权限（弹窗选「不允许」）后重试。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 8)
            }

            if error != nil, !vlcLogs.isEmpty {
                DisclosureGroup(isExpanded: $showVLCLogs) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Spacer()
                            Button(copiedLogs ? "已复制" : "复制日志") {
                                UIPasteboard.general.string = "\(diagnostic ?? "")\n\(vlcLogs)"
                                copiedLogs = true
                            }
                            .font(.caption.weight(.medium))
                        }
                        Text(vlcLogs)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .padding(.top, 6)
                } label: {
                    Label("播放器诊断日志", systemImage: "doc.text.magnifyingglass")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(12)
                .elevatedCard(cornerRadius: 14)
            }
            }
        }
    }

    private var portraitQuickToolsBar: some View {
        HStack(spacing: 8) {
            quickToolButton(
                icon: "camera.fill",
                title: "截屏",
                tint: C.barAccent,
                active: false,
                disabled: !playing
            ) {
                takeSnapshot()
            }

            Button {
                toggleVideoRecording()
            } label: {
                let disabled = !playing && !isRecordingVideo
                VStack(spacing: 4) {
                    Image(systemName: isRecordingVideo ? "stop.circle.fill" : "record.circle")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(isRecordingVideo ? .white : (disabled ? C.sub.opacity(0.45) : C.dangerRed))
                        .frame(width: 34, height: 34)
                        .background(
                            isRecordingVideo ? C.dangerRed : C.dangerRed.opacity(disabled ? 0.05 : 0.11),
                            in: Circle()
                        )
                    Group {
                        if isRecordingVideo {
                            CameraRecordDurationLabel(telemetry: controller.telemetry)
                        } else {
                            Text("录屏")
                        }
                    }
                    .font(.system(size: 11.5, weight: isRecordingVideo ? .semibold : .medium).monospacedDigit())
                    .foregroundStyle(isRecordingVideo ? C.dangerRed : (disabled ? C.sub.opacity(0.5) : C.text))
                    .lineLimit(1)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
            .disabled(!playing && !isRecordingVideo)
            .accessibilityLabel(isRecordingVideo ? "停止录屏" : "开始录屏")

            quickToolButton(
                icon: motionGuardEnabled ? "bell.badge.fill" : Self.motionSymbol,
                title: motionGuardEnabled ? "值守中" : "哨兵动检",
                tint: C.warnOrange,
                active: motionGuardEnabled,
                disabled: mode == .replay
            ) {
                setMotionGuardEnabled(!motionGuardEnabled)
            }

            if isLiveMode {
                quickToolButton(
                    icon: "pip.enter",
                    title: "悬浮窗",
                    tint: C.infoTeal,
                    active: false,
                    disabled: lastStreamURL == nil
                ) {
                    minimizeToFloatingPIP()
                }
            } else {
                quickToolButton(
                    icon: "clock.arrow.circlepath",
                    title: "回到实时",
                    tint: C.barAccent,
                    active: false,
                    disabled: false
                ) {
                    Haptics.selection()
                    mode = .live
                }
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 8)
        .elevatedCard(cornerRadius: 14, shadowRadius: 4)
    }

    private func quickToolButton(icon: String, title: String, tint: Color, active: Bool, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(active ? .white : (disabled ? C.sub.opacity(0.45) : tint))
                    .frame(width: 34, height: 34)
                    .background(
                        active ? tint : tint.opacity(disabled ? 0.05 : 0.11),
                        in: Circle()
                    )
                Text(title)
                    .font(.system(size: 11.5, weight: active ? .semibold : .medium).monospacedDigit())
                    .foregroundStyle(active ? tint : (disabled ? C.sub.opacity(0.5) : C.text))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
        .disabled(disabled)
    }

    private func recordedClipPreviewCard(_ clip: RecordedCameraClip) -> some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                HStack(spacing: 10) {
                    ZStack {
                        if let thumb = clip.thumbnail {
                            Image(uiImage: thumb)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 64, height: 46)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        } else {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.white.opacity(0.14))
                                .frame(width: 64, height: 46)
                        }
                        Image(systemName: "play.circle.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.5), radius: 2)
                    }
                    .onTapGesture {
                        presentedManualClipURL = clip.fileURL
                        dismissClipCard(keepFile: true)
                        activeModal = .playClip(clip.fileURL)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 4) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(.green)
                            Text(clip.savedToPhotos
                                 ? "录像已存相册 · \(CameraMP4Recorder.formatDuration(clip.durationSeconds))"
                                 : "录像已导出 · \(CameraMP4Recorder.formatDuration(clip.durationSeconds))")
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Button {
                                dismissClipCard()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(.white.opacity(0.75))
                                    .frame(width: 32, height: 32)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("关闭录像提示")
                        }
                        HStack(spacing: 6) {
                            Button {
                                Haptics.selection()
                                presentedManualClipURL = clip.fileURL
                                dismissClipCard(keepFile: true)
                                activeModal = .playClip(clip.fileURL)
                            } label: {
                                Label("播放", systemImage: "play.fill")
                                    .font(.caption2.weight(.semibold))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.82)
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(Color.white.opacity(0.22), in: Capsule())
                            }
                            .buttonStyle(TactilePressButtonStyle())

                            Button {
                                Haptics.selection()
                                presentedManualClipURL = clip.fileURL
                                dismissClipCard(keepFile: true)
                                activeModal = .shareClip(clip.fileURL)
                            } label: {
                                Label("分享录像", systemImage: "square.and.arrow.up")
                                    .font(.caption2.weight(.semibold))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.82)
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(C.bar.opacity(0.92), in: Capsule())
                            }
                            .buttonStyle(TactilePressButtonStyle())
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: 316)
                .liquidGlassMedia(
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous),
                    tint: Color.black.opacity(0.38),
                    interactive: false,
                    fallbackFill: Color.black.opacity(0.80)
                )
                .environment(\.colorScheme, .dark)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, isFullscreen ? fullscreenOverlayBottomClearance : 26)
        }
    }

    private func dismissClipCard(keepFile: Bool = false) {
        clipHideTask?.cancel()
        let oldURL = recentClip?.fileURL
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
            recentClip = nil
        }
        if !keepFile {
            cleanupTemporaryClipIfUnpresented(oldURL)
        }
    }

    private func presentClipCard(_ clip: RecordedCameraClip) {
        snapshotHideTask?.cancel()
        recentSnapshot = nil
        clipHideTask?.cancel()
        let previousURL = recentClip?.fileURL
        if let previousURL, previousURL != clip.fileURL {
            cleanupTemporaryClipIfUnpresented(previousURL)
        }
        withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.88)) {
            recentClip = clip
        }
        clipHideTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 7_500_000_000) } catch { return }
            let expiredURL = recentClip?.fileURL
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
                recentClip = nil
            }
            cleanupTemporaryClipIfUnpresented(expiredURL)
        }
    }

    private func toggleVideoRecording() {
        if isRecordingVideo {
            stopVideoRecording(silent: false)
        } else {
            startVideoRecording()
        }
    }

    private func startVideoRecording(autoStopAfter maxSeconds: Int? = nil, attachToEventID: String? = nil) {
        guard !isRecordingVideo, !isStartingRecording, playing else {
            if !playing { showBanner("请先等待画面播放后再开始录屏") }
            return
        }
        isStartingRecording = true
        let videoSize = controller.currentVideoSize
        let capSeconds = maxSeconds ?? 180
        Task { @MainActor in
            defer { isStartingRecording = false }
            guard !isRecordingVideo, playing else { return }
            let recorder = CameraMP4Recorder()
            recorder.onEncoderFailure = { [weak recorder] err in
                guard let recorder, self.activeRecorder === recorder else { return }
                recorder.onEncoderFailure = nil
                self.stopVideoRecording(silent: true, saveManualToPhotos: false)
                self.showBanner("录屏中断：\(err.localizedDescription)")
            }
            do {
                _ = try await recorder.startAsync(videoSize: videoSize)
            } catch {
                recorder.onEncoderFailure = nil
                showBanner(error.localizedDescription)
                return
            }
            guard playing && !isRecordingVideo else {
                recorder.onEncoderFailure = nil
                recorder.finish { _ in }
                return
            }
            Haptics.light()
            activeRecorder = recorder
            recordingAttachEventID = attachToEventID
            isRecordingVideo = true
            controller.telemetry.recordingSeconds = 0
            let targetW = Int32(recorder.targetSize.width)
            let targetH = Int32(recorder.targetSize.height)
            if attachToEventID == nil {
                showBanner("开始纯净录屏（无水印 MP4）")
            }

            recordTimerTask?.cancel()
            recordTimerTask = Task { @MainActor in
                while !Task.isCancelled && isRecordingVideo {
                    do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                    guard !Task.isCancelled && isRecordingVideo else { return }
                    if controller.isPaused { continue }
                    controller.telemetry.recordingSeconds += 1
                    if controller.telemetry.recordingSeconds >= capSeconds {
                        stopVideoRecording(silent: attachToEventID != nil)
                        return
                    }
                }
            }

            recordLoopTask?.cancel()
            recordLoopTask = Task { @MainActor in
                let minFrameInterval: CFTimeInterval = 0.10
                while !Task.isCancelled && isRecordingVideo {
                    guard let currentRecorder = activeRecorder, currentRecorder.isActive else { return }
                    if controller.isPaused {
                        do { try await Task.sleep(nanoseconds: 120_000_000) } catch { return }
                        continue
                    }
                    let tickStart = CACurrentMediaTime()
                    if currentRecorder.canAcceptFrame,
                       let img = await controller.captureFrameAsync(width: targetW, height: targetH) {
                        currentRecorder.append(image: img, capturedAt: CACurrentMediaTime())
                    }
                    let elapsed = CACurrentMediaTime() - tickStart
                    let remaining = max(0.015, minFrameInterval - elapsed)
                    do { try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000)) } catch { return }
                }
            }
        }
    }

    private func stopVideoRecording(silent: Bool, saveManualToPhotos: Bool = false) {
        recordLoopTask?.cancel()
        recordLoopTask = nil
        recordTimerTask?.cancel()
        recordTimerTask = nil
        guard let recorder = activeRecorder else {
            isRecordingVideo = false
            controller.telemetry.recordingSeconds = 0
            return
        }
        activeRecorder = nil
        isRecordingVideo = false
        controller.telemetry.recordingSeconds = 0
        let attachEventID = recordingAttachEventID
        recordingAttachEventID = nil
        let title = activeRow.title
        if !silent {
            Haptics.light()
            showBanner("正在合成 MP4 录像…")
        }
        recorder.finish { result in
            switch result {
            case .success(let output):
                if let attachEventID {
                    CameraMotionEventStore.shared.attachClip(
                        eventID: attachEventID,
                        sourceURL: output.url,
                        durationSeconds: output.duration,
                        removeSource: silent
                    )
                }
                if silent {
                    if attachEventID != nil {
                        showBanner("动检 10 秒录像已自动留存")
                    } else if saveManualToPhotos {
                        CameraMP4Recorder.saveMP4ToPhotoLibraryDetailed(output.url) { _ in
                            try? FileManager.default.removeItem(at: output.url)
                        }
                    } else {
                        try? FileManager.default.removeItem(at: output.url)
                    }
                } else {
                    CameraMP4Recorder.saveMP4ToPhotoLibraryDetailed(output.url) { saveResult in
                        let saved = (saveResult == .saved)
                        if saved {
                            Haptics.success()
                        } else if case .permissionDenied = saveResult {
                            showBanner("无相册权限，可直接播放或分享录像")
                        } else if case .failed(let msg) = saveResult {
                            showBanner("相册保存失败：\(msg)")
                        }
                        presentClipCard(RecordedCameraClip(
                            fileURL: output.url,
                            thumbnail: output.thumbnail,
                            durationSeconds: output.duration,
                            cameraTitle: title,
                            savedToPhotos: saved
                        ))
                    }
                }
            case .failure(let err):
                if !silent {
                    showBanner(err.localizedDescription)
                }
            }
        }
    }

    private func setMotionGuardEnabled(_ enabled: Bool) {
        if enabled {
            guard isLiveMode else {
                showBanner("请切换到实时预览后再开启哨兵动检")
                return
            }
            motionGuardEnabled = true
            motionLiveMeter.score = 0
            if !playing && request == nil {
                startPlayback(poster: CameraThumbnailCache.shared.cachedImage(for: activeRow))
            }
            startMotionGuardLoop()
            showBanner("哨兵动检已开启 · 有人异动将自动报警抓拍")
        } else {
            stopMotionGuard()
            showBanner("已关闭哨兵动检")
        }
    }

    private func startMotionGuardLoop() {
        motionGuardTask?.cancel()
        let detector = CameraMotionDetector()
        motionGuardTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 1_200_000_000) } catch { return }
            var consecutiveTriggers = 0
            var lastCameraKey = activeCameraKey
            while !Task.isCancelled && motionGuardEnabled && isLiveMode {
                if activeCameraKey != lastCameraKey {
                    lastCameraKey = activeCameraKey
                    detector.reset()
                    consecutiveTriggers = 0
                    motionLiveMeter.score = 0
                }
                if playing && !controller.isPaused {
                    if isRecordingVideo {
                        // Avoid competing snapshot captures during 10s motion clip recording,
                        // and reset detector so the first post-recording frame doesn't diff a 10s-stale baseline.
                        detector.reset()
                        consecutiveTriggers = 0
                        do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                        continue
                    }
                    let capturedKey = activeCameraKey
                    let capturedTitle = activeRow.title
                    if let sample = await controller.captureFrameAsync(
                        width: Int32(CameraMotionDetector.sampleWidth),
                        height: Int32(CameraMotionDetector.sampleHeight)
                    ) {
                        guard !Task.isCancelled, motionGuardEnabled, activeCameraKey == capturedKey else { return }
                        let sens = motionSensitivity
                        let analysis = await Task.detached(priority: .utility) {
                            detector.analyze(image: sample, sensitivity: sens)
                        }.value
                        guard !Task.isCancelled, motionGuardEnabled, activeCameraKey == capturedKey else { return }
                        motionLiveMeter.score = analysis.score
                        if analysis.triggered {
                            consecutiveTriggers += 1
                            if consecutiveTriggers >= 2 && Date().timeIntervalSince(lastMotionTriggerDate) >= 12.0 {
                                consecutiveTriggers = 0
                                lastMotionTriggerDate = Date()
                                await handleMotionDetected(
                                    cameraKey: capturedKey,
                                    cameraTitle: capturedTitle,
                                    score: analysis.score,
                                    fallbackImage: sample
                                )
                            }
                        } else {
                            consecutiveTriggers = 0
                        }
                    }
                } else {
                    detector.reset()
                    consecutiveTriggers = 0
                    if motionLiveMeter.score != 0 {
                        motionLiveMeter.score = 0
                    }
                }
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
            }
        }
    }

    private func stopMotionGuard() {
        motionGuardEnabled = false
        motionLiveMeter.score = 0
        motionGuardTask?.cancel()
        motionGuardTask = nil
    }

    private func handleMotionDetected(cameraKey: String, cameraTitle: String, score: Double, fallbackImage: UIImage) async {
        if motionAlertSound && !CameraAudioSessionCoordinator.shared.shouldSuppressAlertChime {
            AudioServicesPlaySystemSound(1005)
        }
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
        let hdImage = await controller.captureFrameAsync(width: 960, height: 540) ?? fallbackImage
        guard motionGuardEnabled, activeCameraKey == cameraKey else { return }
        let event = CameraMotionEventStore.shared.recordEvent(
            cameraKey: cameraKey,
            cameraTitle: cameraTitle,
            image: hdImage,
            score: score
        )
        if mode == .events {
            CameraMotionEventStore.shared.markAllRead(for: cameraKey)
        }
        showBanner("动检报警：检测到画面异动（已抓拍）")
        if motionAutoRecordClip && !isRecordingVideo && playing {
            startVideoRecording(autoStopAfter: 10, attachToEventID: event.id)
        }
    }

    private func jumpToEventReplay(at eventTime: Date) {
        Haptics.selection()
        stopMotionGuard()
        pendingEventReplayJump = eventTime
        if mode == .replay {
            pendingEventReplayJump = nil
            let now = Date()
            let jumpStart = min(now.addingTimeInterval(-60), eventTime.addingTimeInterval(-15))
            let jumpEnd = min(now, max(jumpStart.addingTimeInterval(60), eventTime.addingTimeInterval(300)))
            expectedPresetStart = (jumpStart != start) ? jumpStart : nil
            expectedPresetEnd = (jumpEnd != end) ? jumpEnd : nil
            start = jumpStart
            end = jumpEnd
            replayAnchor = jumpStart
            userEditedReplayRange = true
            startPlayback(anchor: jumpStart)
        } else {
            mode = .replay
        }
    }

    private func reportMotionEvent(image: UIImage, at eventTime: Date) {
        pushFaultReport(for: CapturedSnapshot(image: image, cameraTitle: activeRow.title, capturedAt: eventTime))
    }

    private var replaySelectedDayStart: Date {
        let anchor = (selectedReplayChipID?.hasPrefix("recent-") == true) ? end : start
        return DateRangeBar.calendar.startOfDay(for: anchor)
    }

    private var replayTodayStart: Date {
        DateRangeBar.calendar.startOfDay(for: Date())
    }

    private var canStepReplayDayForward: Bool {
        replaySelectedDayStart < replayTodayStart
    }

    private var canStepReplayDayBackward: Bool {
        guard let minDay = DateRangeBar.calendar.date(byAdding: .day, value: -30, to: replayTodayStart) else { return false }
        return replaySelectedDayStart > minDay
    }

    private var replayDayTitle: String {
        let day = replaySelectedDayStart
        let today = replayTodayStart
        if day == today {
            return "今天 · \(Self.monthDayFormat.string(from: day))"
        }
        if let yesterday = DateRangeBar.calendar.date(byAdding: .day, value: -1, to: today), day == yesterday {
            return "昨天 · \(Self.monthDayFormat.string(from: day))"
        }
        return Self.monthDayWeekdayFormat.string(from: day)
    }

    private var replayQuickPresets: some View {
        VStack(spacing: 8) {
            // Day stepper (< 前一天 | 今天 · 12月11日 | 后一天 >)
            HStack(spacing: 8) {
                Button {
                    stepReplayDay(by: -1)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "chevron.left")
                            .font(.caption2.weight(.semibold))
                        Text("前一天")
                            .font(.caption.weight(.medium))
                    }
                    .foregroundStyle(canStepReplayDayBackward ? C.barAccent : C.sub.opacity(0.45))
                    .padding(.horizontal, 10)
                    .frame(minHeight: 32)
                    .contentShape(Rectangle())
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                .disabled(!canStepReplayDayBackward)

                Spacer(minLength: 4)

                Text(replayDayTitle)
                    .font(.subheadline.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(C.text)

                Spacer(minLength: 4)

                Button {
                    stepReplayDay(by: 1)
                } label: {
                    HStack(spacing: 3) {
                        Text("后一天")
                            .font(.caption.weight(.medium))
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(canStepReplayDayForward ? C.barAccent : C.sub.opacity(0.45))
                    .padding(.horizontal, 10)
                    .frame(minHeight: 32)
                    .contentShape(Rectangle())
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                .disabled(!canStepReplayDayForward)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .elevatedCard(cornerRadius: 12)

            // Quick recent presets + time-of-day slices for the selected day
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    presetChip("最近15分", selected: selectedReplayChipID == "recent-15m") {
                        let now = Date()
                        applyReplayPreset(start: now.addingTimeInterval(-15 * 60), end: now, chipID: "recent-15m")
                    }
                    presetChip("最近1小时", selected: selectedReplayChipID == "recent-1h") {
                        let now = Date()
                        applyReplayPreset(start: now.addingTimeInterval(-60 * 60), end: now, chipID: "recent-1h")
                    }
                    presetChip("最近6小时", selected: selectedReplayChipID == "recent-6h") {
                        let now = Date()
                        applyReplayPreset(start: now.addingTimeInterval(-6 * 3600), end: now, chipID: "recent-6h")
                    }
                    sliceChip("全天", startHour: 0, endHour: 24)
                    sliceChip("凌晨", startHour: 0, endHour: 6)
                    sliceChip("上午", startHour: 6, endHour: 12)
                    sliceChip("下午", startHour: 12, endHour: 18)
                    sliceChip("晚间", startHour: 18, endHour: 24)
                }
                .padding(.horizontal, 2)
                .padding(.vertical, 4)
            }
        }
    }

    private func sliceChip(_ title: String, startHour: Int, endHour: Int) -> some View {
        let now = Date()
        let chipID = "slice-\(startHour)-\(endHour)"
        let sliceStart = replaySelectedDayStart.addingTimeInterval(TimeInterval(startHour * 3600))
        let isFuture = sliceStart >= now
        let isSelected = selectedReplayChipID == chipID
        return Button {
            applyReplayDaySlice(startHour: startHour, endHour: endHour, chipID: chipID)
        } label: {
            Text(title)
                .font(.caption.weight(isSelected ? .semibold : .medium))
                .foregroundStyle(isFuture ? C.sub.opacity(0.45) : (isSelected ? .white : C.barAccent))
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .liquidGlassChip(selected: isSelected)
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
        .disabled(isFuture)
    }

    private func stepReplayDay(by days: Int) {
        let cal = DateRangeBar.calendar
        let now = Date()
        let today = replayTodayStart
        guard let targetDay = cal.date(byAdding: .day, value: days, to: replaySelectedDayStart) else { return }
        let clampedDay = min(today, targetDay)
        let currentStartOffset = max(0, start.timeIntervalSince(replaySelectedDayStart))
        let currentEndOffset = max(currentStartOffset + 60, min(24 * 3600 - 1, end.timeIntervalSince(replaySelectedDayStart)))
        let isSingleDayWindow = cal.isDate(start, inSameDayAs: end)
        let preservedChip = (selectedReplayChipID?.hasPrefix("slice-") == true) ? selectedReplayChipID : nil

        var newStart: Date
        var newEnd: Date
        if let chip = preservedChip {
            let parts = chip.split(separator: "-")
            if parts.count == 3, let sh = Int(parts[1]), let eh = Int(parts[2]), sh >= 0, eh > sh {
                newStart = clampedDay.addingTimeInterval(TimeInterval(sh * 3600))
                newEnd = eh >= 24
                    ? clampedDay.addingTimeInterval(24 * 3600 - 1)
                    : clampedDay.addingTimeInterval(TimeInterval(eh * 3600))
            } else {
                newStart = isSingleDayWindow ? clampedDay.addingTimeInterval(currentStartOffset) : clampedDay
                newEnd = isSingleDayWindow ? clampedDay.addingTimeInterval(currentEndOffset) : clampedDay.addingTimeInterval(24 * 3600 - 1)
            }
        } else {
            newStart = isSingleDayWindow ? clampedDay.addingTimeInterval(currentStartOffset) : clampedDay
            newEnd = isSingleDayWindow ? clampedDay.addingTimeInterval(currentEndOffset) : clampedDay.addingTimeInterval(24 * 3600 - 1)
        }
        var nextChip = preservedChip
        if clampedDay == today {
            if newStart >= now.addingTimeInterval(-60) {
                newStart = max(today, now.addingTimeInterval(-3600))
                newEnd = now
                nextChip = "recent-1h"
            } else {
                newEnd = min(newEnd, now)
            }
        }
        if newStart >= newEnd {
            newStart = clampedDay
            newEnd = clampedDay == today ? now : clampedDay.addingTimeInterval(24 * 3600 - 1)
            nextChip = "slice-0-24"
        }
        applyReplayPreset(start: newStart, end: newEnd, chipID: nextChip)
    }

    private func applyReplayDaySlice(startHour: Int, endHour: Int, chipID: String) {
        let now = Date()
        let dayStart = replaySelectedDayStart
        let sliceStart = dayStart.addingTimeInterval(TimeInterval(startHour * 3600))
        guard sliceStart < now else { return }
        let rawEnd = endHour >= 24
            ? dayStart.addingTimeInterval(24 * 3600 - 1)
            : dayStart.addingTimeInterval(TimeInterval(endHour * 3600))
        let sliceEnd = min(rawEnd, now)
        guard sliceStart < sliceEnd else { return }
        applyReplayPreset(start: sliceStart, end: sliceEnd, chipID: chipID)
    }

    private func presetChip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(selected ? .semibold : .medium))
                .foregroundStyle(selected ? .white : C.barAccent)
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .liquidGlassChip(selected: selected)
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
    }

    private func applyReplayPreset(start newStart: Date, end newEnd: Date, chipID: String? = nil) {
        Haptics.selection()
        userEditedReplayRange = true
        selectedReplayChipID = chipID
        expectedPresetStart = (newStart != start) ? newStart : nil
        expectedPresetEnd = (newEnd != end) ? newEnd : nil
        start = newStart
        end = newEnd
        startPlayback()
    }

    private func togglePlayPause() {
        if isSeekingReplay && !playing { return }
        if isLiveMode && controller.isPaused {
            showBanner("已恢复实时画面")
            startPlayback()
        } else {
            controller.togglePause()
        }
    }

    private func videoStatus(_ message: String, detail: String?, icon: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon).font(.title2).accessibilityHidden(true)
            Text(message).font(.footnote).multilineTextAlignment(.center)
            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.65))
                    .multilineTextAlignment(.center)
            }
        }
        .foregroundStyle(.white.opacity(0.85))
        .padding(16)
    }

    private func toggleCurrentFavorite() {
        Haptics.selection()
        isCurrentFavorite = CameraUserPreferences.toggleFavorite(activeRow)
        onStateChanged?()
        showBanner(isCurrentFavorite ? "已收藏此摄像头" : "已取消收藏")
    }

    private func toggleMute() {
        Haptics.selection()
        controller.toggleMute()
        if !Self.isCameraUITest {
            CameraUserPreferences.isMuted = controller.isMuted
        }
        showBanner(controller.isMuted ? "已静音" : "已开启声音")
    }

    private func toggleFullscreenLock() {
        Haptics.selection()
        isFullscreenLocked.toggle()
        if isFullscreenLocked {
            handleReplayBoostChange(false)
            hudHideTask?.cancel()
            withAnimation(.easeInOut(duration: 0.18)) {
                showHUD = false
                showLockHint = true
            }
            scheduleLockHintHide()
        } else {
            lockHintTask?.cancel()
            withAnimation(.easeInOut(duration: 0.18)) {
                showLockHint = false
                showHUD = true
            }
            scheduleHUDHide()
        }
    }

    private func scheduleLockHintHide() {
        lockHintTask?.cancel()
        guard !UIAccessibility.isVoiceOverRunning else { return }
        guard isFullscreen && isFullscreenLocked else { return }
        lockHintTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { return }
            guard isFullscreen && isFullscreenLocked else { return }
            withAnimation(.easeInOut(duration: 0.22)) {
                showLockHint = false
            }
        }
    }

    private func scheduleHUDHide() {
        hudHideTask?.cancel()
        guard !UIAccessibility.isVoiceOverRunning else { return }
        guard playing, !controller.isPaused, !isScrubbing, !showCameraDrawer, activeModal == nil else { return }
        if !isFullscreen && Self.isCameraUITest { return }
        let delaySeconds: UInt64 = isFullscreen ? 5 : 6
        hudHideTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: delaySeconds * 1_000_000_000) } catch { return }
            guard playing, !controller.isPaused, !isScrubbing, !showCameraDrawer, activeModal == nil else { return }
            withAnimation(.easeInOut(duration: 0.22)) {
                showHUD = false
            }
        }
    }

    private func scheduleAdjacentPrefetch() {
        adjacentPrefetchTask?.cancel()
        guard mode == .live, !Self.isCameraUITest, canSwitchCameras, let idx = currentCameraIndex else { return }
        let nextCamera = cameras[(idx + 1) % cameras.count]
        let prevCamera = cameras[(idx - 1 + cameras.count) % cameras.count]
        adjacentPrefetchTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 1_200_000_000) } catch { return }
            guard playing && mode == .live else { return }
            if nextCamera.id != activeRow.id,
               CameraReachabilityStore.shared.effectiveOnlineState(for: nextCamera) != false {
                CameraLiveURLPrefetcher.shared.prefetch(camera: nextCamera, speculative: true)
            }
            if prevCamera.id != activeRow.id && prevCamera.id != nextCamera.id,
               CameraReachabilityStore.shared.effectiveOnlineState(for: prevCamera) != false {
                CameraLiveURLPrefetcher.shared.prefetch(camera: prevCamera, speculative: true)
            }
        }
    }

    private func scheduleThumbnailCapture(for camera: GenericRow) {
        thumbnailCaptureTask?.cancel()
        guard !Self.isCameraUITest else { return }
        let needsLiveRefresh = (mode == .live) || (CameraThumbnailCache.shared.cachedImage(for: camera) == nil)
        guard needsLiveRefresh else { return }
        thumbnailCaptureTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 1_200_000_000) } catch { return }
            guard playing && !controller.isPaused && activeRow.id == camera.id else { return }
            controller.captureLightweightThumbnail { img in
                guard let img else { return }
                CameraThumbnailCache.shared.store(img, for: camera)
            }
        }
    }

    private func handleBrightnessChange(_ value: CGFloat, active: Bool) {
        brightnessHideTask?.cancel()
        brightnessHUD.value = value
        if !active {
            brightnessHideTask = Task { @MainActor in
                do { try await Task.sleep(nanoseconds: 650_000_000) } catch { return }
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                    brightnessHUD.value = nil
                }
            }
        }
    }

    private func handleReplayBoostChange(_ active: Bool) {
        if active {
            guard mode == .replay, playing, !controller.isPaused else { return }
            let base = rateBeforeLongPress ?? controller.rate
            rateBeforeLongPress = base
            let boost: Float = base < 1.95 ? 2.0 : 4.0
            Haptics.light()
            controller.setRate(boost)
            withAnimation(.easeOut(duration: 0.14)) {
                isLongPressBoosting = true
            }
        } else {
            if let prev = rateBeforeLongPress {
                rateBeforeLongPress = nil
                controller.setRate(prev)
            }
            if isLongPressBoosting {
                withAnimation(.easeOut(duration: 0.14)) {
                    isLongPressBoosting = false
                }
            }
        }
    }

    private func tourMenu(compactDark: Bool, indexText: String? = nil) -> some View {
        Menu {
            ForEach([15, 30, 60], id: \.self) { sec in
                Button {
                    startAutoTour(interval: sec)
                } label: {
                    if tourIntervalSeconds == sec {
                        Label("每 \(sec) 秒自动切换", systemImage: "checkmark")
                    } else {
                        Text("每 \(sec) 秒自动切换")
                    }
                }
            }
            if tourIntervalSeconds != nil {
                Divider()
                Button(role: .destructive) {
                    stopAutoTour(silent: false)
                } label: {
                    Label("停止自动轮巡", systemImage: "stop.circle")
                }
            }
        } label: {
            if compactDark {
                HStack(spacing: 3) {
                    Image(systemName: Self.tourSymbol(active: tourIntervalSeconds != nil))
                        .font(.caption.weight(.semibold))
                    if tourIntervalSeconds != nil {
                        CameraTourCountdownLabel(telemetry: controller.telemetry, prefix: "", suffix: "s")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                    }
                }
                .foregroundStyle(tourIntervalSeconds != nil ? Color.cyan : .white)
                .padding(.horizontal, tourIntervalSeconds != nil ? 7 : 0)
                .frame(minWidth: 34, minHeight: 34)
                .contentShape(Capsule())
            } else {
                HStack(spacing: 4) {
                    Image(systemName: Self.tourSymbol(active: tourIntervalSeconds != nil))
                        .font(.caption2.weight(.semibold))
                    if tourIntervalSeconds != nil {
                        CameraTourCountdownLabel(telemetry: controller.telemetry, prefix: "轮巡 ", suffix: "s")
                            .font(.caption.weight(.semibold).monospacedDigit())
                    } else {
                        Text(indexText ?? "轮巡")
                            .font(.caption.weight(.semibold).monospacedDigit())
                    }
                }
                .foregroundStyle(tourIntervalSeconds != nil ? .white : C.barAccent)
                .padding(.horizontal, 10)
                .frame(minHeight: 40)
                .liquidGlassChip(selected: tourIntervalSeconds != nil)
            }
        }
        .accessibilityLabel(tourIntervalSeconds != nil ? "自动轮巡运行中" : "自动轮巡设置")
    }

    private func startAutoTour(interval: Int) {
        guard canSwitchCameras, mode == .live else { return }
        Haptics.selection()
        tourIntervalSeconds = interval
        controller.telemetry.tourCountdown = interval
        tourConsecutiveFailures = 0
        showBanner("已开启自动轮巡（每 \(interval) 秒切下一路）")
        if isFullscreen { scheduleHUDHide() }
        restartTourLoop()
    }

    private func stopAutoTour(silent: Bool) {
        let wasActive = tourIntervalSeconds != nil
        tourTask?.cancel()
        tourTask = nil
        tourIntervalSeconds = nil
        controller.telemetry.tourCountdown = 0
        tourConsecutiveFailures = 0
        if wasActive && !silent {
            Haptics.light()
            showBanner("已停止自动轮巡")
        }
    }

    private func restartTourLoop() {
        tourTask?.cancel()
        guard tourIntervalSeconds != nil else { return }
        tourTask = Task { @MainActor in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                guard let activeInterval = tourIntervalSeconds, mode == .live, canSwitchCameras else { return }
                if (playing && !controller.isPaused) || error != nil {
                    if controller.telemetry.tourCountdown > 1 {
                        controller.telemetry.tourCountdown -= 1
                    } else {
                        controller.telemetry.tourCountdown = activeInterval
                        stepCamera(by: 1, isAutoTour: true)
                    }
                }
            }
        }
    }

    private func handleTourCameraFailure() {
        guard tourIntervalSeconds != nil, mode == .live, canSwitchCameras else { return }
        tourConsecutiveFailures += 1
        if tourConsecutiveFailures >= cameras.count {
            stopAutoTour(silent: true)
            showBanner("点位连续离线，已暂停自动轮巡")
            return
        }
        controller.telemetry.tourCountdown = 3
        showBanner("点位暂不可达，3秒后切至下一路")
    }

    private func handleLiveStall(revision: UUID) {
        guard let current = request, current.revision == revision,
              current.mode == .live, !Self.isCameraUITest,
              !controller.isPaused else { return }
        if let host = lastStreamURL?.host, host == "127.0.0.1" || host == "localhost" { return }
        if autoReconnectCount < 2 {
            autoReconnectCount += 1
            if autoReconnectCount == 2 {
                // Silently switch decoder profile on 2nd auto-reconnect in case the active decoder stalled.
                preferredProfile = (preferredProfile == .rtspTCPSoftware) ? .rtspTCPHardware : .rtspTCPSoftware
            }
            let attempt = autoReconnectCount
            showBanner("画面中断，1 秒后自动重连 (\(attempt)/2)…")
            liveReconnectTask?.cancel()
            let poster = CameraThumbnailCache.shared.cachedImage(for: activeRow)
            liveReconnectTask = Task { @MainActor in
                do { try await Task.sleep(nanoseconds: 1_200_000_000) } catch { return }
                guard self.request?.revision == revision, !self.controller.isPaused else { return }
                guard self.scenePhase == .active else {
                    self.controller.coordinator?.resetStallWatchdogNotification()
                    return
                }
                self.startPlayback(preserveReconnectCount: true, poster: poster)
            }
        } else {
            if isRecordingVideo { stopVideoRecording(silent: false, saveManualToPhotos: true) }
            if isFullscreenLocked {
                lockHintTask?.cancel()
                isFullscreenLocked = false
                showLockHint = false
                showHUD = true
            }
            stablePlaybackTask?.cancel()
            stablePlaybackTask = nil
            session = nil
            playing = false
            transitionPoster = nil
            error = "视频流长时间中断，请点击画面重新连接。"
            diagnostic = "连续 8 秒无新画面"
            syncAudioSession()
            handleTourCameraFailure()
        }
    }

    private func handleReplayStall(revision: UUID) {
        guard let current = request, current.revision == revision,
              current.mode == .replay, !Self.isCameraUITest,
              !controller.isPaused else { return }
        if let host = lastStreamURL?.host, host == "127.0.0.1" || host == "localhost" { return }
        let resumePoint = currentReplayDate
        if replayStallReconnectCount < 1 && end.timeIntervalSince(resumePoint) > 6 {
            replayStallReconnectCount += 1
            showBanner("回放缓冲中断，正在从当前进度续播…")
            seekReplayByReload(to: resumePoint)
        } else {
            if isRecordingVideo { stopVideoRecording(silent: false, saveManualToPhotos: true) }
            if isFullscreenLocked {
                lockHintTask?.cancel()
                isFullscreenLocked = false
                showLockHint = false
                showHUD = true
            }
            session = nil
            playing = false
            isSeekingReplay = false
            transitionPoster = nil
            error = "录像回放缓冲中断，请点击画面重试。"
            diagnostic = "回放连续缓冲超时"
            syncAudioSession()
        }
    }

    private func toggleFullscreenStretch() {
        Haptics.selection()
        fillFullscreen.toggle()
        if !Self.isCameraUITest {
            CameraUserPreferences.fillFullscreen = fillFullscreen
        }
        showBanner(fillFullscreen ? "已切换为铺满全屏" : "已切换为原始比例")
        scheduleHUDHide()
    }

    private func syncOrientationState(_ landscape: Bool) {
        if landscape && pendingInitialFullscreen {
            pendingInitialFullscreen = false
        }
        if let target = pendingFullscreenTarget, target == landscape {
            pendingFullscreenTarget = nil
        }
        if isFullscreen != landscape {
            isFullscreen = landscape
        }
        if fullscreenMounted != landscape {
            fullscreenMounted = landscape
        }
        if !landscape {
            isFullscreenLocked = false
            showLockHint = false
            showCameraDrawer = false
            if controller.zoomScale > 1.01 {
                controller.setZoomScale(1.0, animated: false)
            }
        }
        if isRotatingStage && !(pendingInitialFullscreen && !landscape) {
            scheduleRotationHUDReveal(delayMs: 80)
        }
    }

    private func scheduleRotationHUDReveal(delayMs: UInt64) {
        fullscreenTransitionTask?.cancel()
        fullscreenTransitionTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: delayMs * 1_000_000) } catch { return }
            guard !isDismissing else { return }
            pendingInitialFullscreen = false
            if let target = pendingFullscreenTarget, target != isFullscreen {
                pendingFullscreenTarget = nil
                if !target && isFullscreen {
                    // 退出全屏超时仍未回竖屏：再次强制发起回竖屏重试
                    AppOrientationDelegate.returnToPortrait()
                } else if !isFullscreen && AppOrientationDelegate.orientationMask != .portrait {
                    AppOrientationDelegate.returnToPortrait()
                }
            } else if !isFullscreen && AppOrientationDelegate.orientationMask != .portrait {
                AppOrientationDelegate.returnToPortrait()
            }
            withAnimation(.easeOut(duration: 0.16)) {
                isRotatingStage = false
                showHUD = true
            }
            scheduleHUDHide()
        }
    }

    private func enterFullscreen() {
        ProMotion120Hz.shared.boost(duration: 0.9)
        Haptics.light()
        hudHideTask?.cancel()
        fullscreenTransitionTask?.cancel()
        pendingFullscreenTarget = true
        isFullscreenLocked = false
        showLockHint = false
        showCameraDrawer = false
        onCameraContextChanged?(activeRow.id, true)
        // Hide HUD cleanly BEFORE UIKit rotates, and let actual window geometry (`isWindowLandscape`)
        // drive the fullscreen stage so the video NEVER blows up into a 393×852 vertical portrait stretch!
        isRotatingStage = true
        AppOrientationDelegate.enterLandscape()
        scheduleRotationHUDReveal(delayMs: 1200)
    }

    private func exitFullscreen() {
        ProMotion120Hz.shared.boost(duration: 0.9)
        Haptics.light()
        hudHideTask?.cancel()
        lockHintTask?.cancel()
        fullscreenTransitionTask?.cancel()
        pendingFullscreenTarget = false
        isFullscreenLocked = false
        showLockHint = false
        showCameraDrawer = false
        controller.setZoomScale(1.0, animated: false)
        onCameraContextChanged?(activeRow.id, false)
        // Hide HUD cleanly BEFORE returning to portrait so portrait controls NEVER flash sideways on landscape!
        isRotatingStage = true
        AppOrientationDelegate.returnToPortrait()
        scheduleRotationHUDReveal(delayMs: 1200)
    }

    private func exitFullscreenIfNeeded(forDismiss: Bool = false) {
        hudHideTask?.cancel()
        lockHintTask?.cancel()
        fullscreenTransitionTask?.cancel()
        let wasLandscape = isFullscreen || fullscreenMounted || AppOrientationDelegate.orientationMask != .portrait || AppOrientationDelegate.isAnySceneLandscape
        isFullscreenLocked = false
        showLockHint = false
        showCameraDrawer = false
        pendingInitialFullscreen = false
        pendingFullscreenTarget = nil
        if isFullscreen || fullscreenMounted {
            controller.setZoomScale(1.0, animated: false)
            isFullscreen = false
            fullscreenMounted = false
        }
        if wasLandscape {
            isRotatingStage = true
            AppOrientationDelegate.returnToPortrait()
            if !forDismiss {
                scheduleRotationHUDReveal(delayMs: 360)
            }
        } else {
            isRotatingStage = false
            AppOrientationDelegate.returnToPortrait()
        }
    }

    private func exitAndDismiss() {
        guard !isDismissing else { return }
        isDismissing = true
        if isRecordingVideo { stopVideoRecording(silent: true, saveManualToPhotos: true) }
        stopMotionGuard()
        stopAutoTour(silent: true)
        hudHideTask?.cancel()
        lockHintTask?.cancel()
        liveReconnectTask?.cancel()
        liveReconnectTask = nil
        stablePlaybackTask?.cancel()
        stablePlaybackTask = nil
        // 退场期间立即静音但保持末帧存活，待旋转就位由 onDisappear 后台释放 VLC，杜绝退出黑屏闪顿
        controller.coordinator?.setMuted(true)
        syncAudioSession()
        let needsLandscapeSettle = (UIDevice.current.userInterfaceIdiom == .phone)
            && (isFullscreen || fullscreenMounted || AppOrientationDelegate.orientationMask != .portrait || AppOrientationDelegate.isAnySceneLandscape)
        let savedPoster = CameraThumbnailCache.shared.cachedImage(for: activeRow)
        if !playing, let savedPoster {
            transitionPoster = savedPoster
        }
        exitFullscreenIfNeeded(forDismiss: true)
        let finish = {
            if let onClose {
                onClose()
            } else {
                dismiss()
            }
        }
        if needsLandscapeSettle {
            pendingDismissAction = finish
            dismissFailsafeTask?.cancel()
            let settleMs: UInt64 = {
                if #available(iOS 16.0, *) { return 520 }
                return 680
            }()
            dismissFailsafeTask = Task { @MainActor in
                do { try await Task.sleep(nanoseconds: settleMs * 1_000_000) } catch { return }
                if let pending = pendingDismissAction {
                    pendingDismissAction = nil
                    pending()
                }
            }
        } else {
            finish()
        }
    }

    private func resetZoom() {
        Haptics.light()
        controller.setZoomScale(1.0, animated: true)
        if isFullscreen { scheduleHUDHide() }
    }

    private func cycleZoom() {
        Haptics.light()
        let current = controller.zoomScale
        if current < 1.8 {
            controller.setZoomScale(2.0, animated: true)
        } else if current < 2.8 {
            controller.setZoomScale(3.0, animated: true)
        } else if current < 3.8 {
            controller.setZoomScale(4.0, animated: true)
        } else {
            controller.setZoomScale(1.0, animated: true)
        }
    }

    private func commitReplaySeek(fraction: Double) {
        pendingJumpTask?.cancel()
        pendingJumpTask = nil
        pendingJumpTarget = nil
        pendingJumpAccumulated = 0
        let clamped = min(1, max(0, fraction))
        let targetDate = clampedReplayDate(start.addingTimeInterval(replaySpan * clamped))
        // Always seek Hikvision RTSP playback by requesting a fresh server stream from targetDate.
        // Client-side RTSP Range seeks are ignored/reverted by the gateway and snap the scrubber back.
        seekReplayByReload(to: targetDate)
    }

    private func jumpReplay(by seconds: Int32) {
        guard mode == .replay, start < end else { return }
        Haptics.selection()
        let baseDate = pendingJumpTarget ?? currentReplayDate
        let targetDate = clampedReplayDate(baseDate.addingTimeInterval(TimeInterval(seconds)))
        if abs(targetDate.timeIntervalSince(baseDate)) < 0.5 && pendingJumpTarget == nil {
            showBanner(seconds < 0 ? "已到达录像起点" : "已接近录像末尾")
            return
        }
        pendingJumpTarget = targetDate
        pendingJumpAccumulated += Int(seconds)
        let label = pendingJumpAccumulated >= 0
            ? "快进 \(pendingJumpAccumulated) 秒 · \(Self.clockFormat.string(from: targetDate))"
            : "快退 \(-pendingJumpAccumulated) 秒 · \(Self.clockFormat.string(from: targetDate))"
        showBanner(label)
        pendingJumpTask?.cancel()
        pendingJumpTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 350_000_000) } catch { return }
            guard let finalTarget = pendingJumpTarget else { return }
            pendingJumpTarget = nil
            pendingJumpAccumulated = 0
            pendingJumpTask = nil
            seekReplayByReload(to: finalTarget)
        }
    }

    private func seekReplayByReload(to targetDate: Date) {
        guard mode == .replay, start < end else { return }
        pendingJumpTask?.cancel()
        pendingJumpTask = nil
        pendingJumpTarget = nil
        pendingJumpAccumulated = 0
        if isRecordingVideo { stopVideoRecording(silent: false, saveManualToPhotos: true) }
        let safeTarget = clampedReplayDate(targetDate)
        let profile = request?.profile ?? preferredProfile
        let savedRate = pendingReplayRate ?? rateBeforeLongPress ?? controller.rate
        rateBeforeLongPress = nil
        isLongPressBoosting = false
        pendingReplayRate = savedRate
        replayAnchor = safeTarget
        hasRenderedCurrentRequest = false
        replayEnded = false
        isSeekingReplay = true
        if !Self.isCameraUITest {
            transitionPoster = CameraThumbnailCache.shared.cachedImage(for: activeRow)
        }
        // Stop old VLC stream synchronously so no in-flight 500ms stats poll can overwrite the reset clock.
        controller.stopPlaybackImmediately()
        session = nil
        playing = false
        error = nil
        diagnostic = nil
        controller.resetForNewStream()
        showBanner("正在跳转至 " + Self.clockFormat.string(from: safeTarget))
        request = Request(mode: .replay, start: safeTarget, end: end, profile: profile, allowFallback: true)
    }

    private func takeSnapshot() {
        controller.captureSnapshot { result in
            switch result {
            case .success(let image):
                let snap = CapturedSnapshot(image: image, cameraTitle: activeRow.title, capturedAt: Date())
                saveImageToPhotoLibrary(snap)
            case .failure(let err):
                showBanner(err.localizedDescription)
            }
        }
    }

    private static var motionSymbol: String {
        if #available(iOS 17.0, *) { return "figure.walk.motion" }
        return "figure.walk"
    }

    private static func tourSymbol(active: Bool) -> String {
        if #available(iOS 17.0, *) {
            return active ? "play.rectangle.on.rectangle.fill" : "play.rectangle.on.rectangle"
        }
        return active ? "arrow.triangle.2.circlepath.circle.fill" : "arrow.triangle.2.circlepath.circle"
    }

    private func saveImageToPhotoLibrary(_ snapshot: CapturedSnapshot) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                Task { @MainActor in
                    var unsaved = snapshot
                    unsaved.savedToPhotos = false
                    presentSnapshotCard(unsaved)
                    showBanner("无相册权限，仍可直接分享或报异常")
                }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAsset(from: snapshot.image)
            }) { success, err in
                Task { @MainActor in
                    var updated = snapshot
                    updated.savedToPhotos = success
                    if success {
                        Haptics.success()
                        presentSnapshotCard(updated)
                    } else {
                        presentSnapshotCard(updated)
                        showBanner(err?.localizedDescription ?? "相册保存失败，可直接分享")
                    }
                }
            }
        }
    }

    private func presentSnapshotCard(_ snapshot: CapturedSnapshot) {
        clipHideTask?.cancel()
        recentClip = nil
        snapshotHideTask?.cancel()
        withAnimation(.spring(response: 0.30, dampingFraction: 0.85)) {
            recentSnapshot = snapshot
        }
        snapshotHideTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
            dismissSnapshotCard()
        }
    }

    private func dismissSnapshotCard() {
        snapshotHideTask?.cancel()
        withAnimation(.easeInOut(duration: 0.20)) {
            recentSnapshot = nil
        }
    }

    private func showBanner(_ text: String) {
        bannerTask?.cancel()
        withAnimation(.easeInOut(duration: 0.18)) { statusBanner = text }
        bannerTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { return }
            if statusBanner == text {
                withAnimation(.easeInOut(duration: 0.18)) { statusBanner = nil }
            }
        }
    }

    private func reset(keepPoster: Bool = false) {
        if isRecordingVideo { stopVideoRecording(silent: true, saveManualToPhotos: true) }
        adjacentPrefetchTask?.cancel()
        hudHideTask?.cancel()
        thumbnailCaptureTask?.cancel()
        pendingJumpTask?.cancel()
        liveReconnectTask?.cancel()
        liveReconnectTask = nil
        stablePlaybackTask?.cancel()
        stablePlaybackTask = nil
        pendingJumpTask = nil
        pendingJumpTarget = nil
        pendingJumpAccumulated = 0
        rateBeforeLongPress = nil
        isLongPressBoosting = false
        currentRequestUsedPrefetch = false
        if !keepPoster {
            transitionPoster = nil
        }
        UIApplication.shared.isIdleTimerDisabled = false
        CameraVLCLogStore.shared.setCapturing(false)
        CameraAudioSessionCoordinator.shared.unregister(token: audioToken)
        controller.stopPlaybackImmediately()
        request = nil
        session = nil
        playing = false
        hasRenderedCurrentRequest = false
        replayEnded = false
        isSeekingReplay = false
        error = nil
        diagnostic = nil
        vlcLogs = ""
        copiedLogs = false
        isScrubbing = false
        pendingReplayRate = nil
        controller.resetForNewStream()
    }

    private func startPlayback(preserveReconnectCount: Bool = false, anchor: Date? = nil, poster: UIImage? = nil) {
        let savedRate = (mode == .replay && anchor != nil) ? (pendingReplayRate ?? rateBeforeLongPress ?? controller.rate) : nil
        reset(keepPoster: poster != nil)
        if let poster, !Self.isCameraUITest {
            transitionPoster = poster
        }
        if !preserveReconnectCount {
            autoReconnectCount = 0
            initialZeroByteRetryCount = 0
            replayStallReconnectCount = 0
        }
        if mode == .replay {
            let effectiveStart = anchor.map { clampedReplayDate($0) } ?? start
            replayAnchor = effectiveStart
            if let savedRate, abs(savedRate - 1.0) > 0.01 {
                pendingReplayRate = savedRate
            }
            CameraVLCLogStore.shared.reset()
            request = Request(mode: .replay, start: effectiveStart, end: end, profile: preferredProfile, allowFallback: true)
        } else {
            replayAnchor = start
            CameraVLCLogStore.shared.reset()
            request = Request(mode: .live, start: start, end: end, profile: preferredProfile, allowFallback: true)
        }
    }

    private func switchCamera(to target: GenericRow, isAutoTour: Bool = false) {
        guard target.id != activeRow.id else { return }
        stopVideoRecording(silent: true, saveManualToPhotos: true)
        stopMotionGuard()
        if !isAutoTour {
            Haptics.selection()
            tourConsecutiveFailures = 0
            if let interval = tourIntervalSeconds {
                controller.telemetry.tourCountdown = interval
            }
        }
        if isLiveMode && !Self.isCameraUITest {
            CameraLiveURLPrefetcher.shared.cancelSpeculativePrefetches(except: Net.str(target.raw, "cameraIndexCode"))
            CameraLiveURLPrefetcher.shared.prefetch(camera: target, speculative: false)
        }
        let targetPoster = Self.isCameraUITest ? nil : CameraThumbnailCache.shared.cachedImage(for: target)
        let willStartImmediately = (isLiveMode || (mode == .replay && start < end)) && !Self.isCameraUITest
        if !willStartImmediately {
            reset(keepPoster: targetPoster != nil)
            transitionPoster = targetPoster
        }
        prefetchedLiveURL = nil
        prefetchedLiveAt = nil
        lastStreamURL = nil
        lastStreamURLFetchedAt = nil
        currentRow = target
        if !Self.isCameraUITest {
            preferredProfile = CameraUserPreferences.prefersSoftwareDecode(for: target) ? .rtspTCPSoftware : .rtspTCPHardware
        }
        onCameraContextChanged?(target.id, isFullscreen)
        isCurrentFavorite = CameraUserPreferences.isFavorite(target)
        showBanner(isAutoTour ? "轮巡切换：\(target.title)" : "切换至 \(target.title)")
        if isFullscreen { scheduleHUDHide() }
        if willStartImmediately {
            startPlayback(poster: targetPoster)
        }
    }

    private func stepCamera(by delta: Int, isAutoTour: Bool = false) {
        guard canSwitchCameras, let idx = currentCameraIndex else { return }
        let nextIndex = (idx + delta + cameras.count) % cameras.count
        switchCamera(to: cameras[nextIndex], isAutoTour: isAutoTour)
    }

    private func externalVLCURL(for streamURL: URL) -> URL? {
        var components = URLComponents(string: "vlc-x-callback://x-callback-url/stream")
        components?.queryItems = [URLQueryItem(name: "url", value: streamURL.absoluteString)]
        return components?.url
    }

    private func prefetchLiveURL() async {
        let cameraID = Net.str(activeRow.raw, "cameraIndexCode")
        guard !cameraID.isEmpty else { return }
        let liveFallback = CameraStreamAddress.parse(Net.str(activeRow.raw, "url"))
        do {
            let response = try await Net.shared.queryJSON(
                "SIPAIIS_Visual/work/camera/getCameraPreview.do",
                ["indexCode": cameraID, "type": "hikvision", "previewType": "rtsp"]
            )
            try Task.checkCancellation()
            let address = try CameraStreamAddress.fromResponse(response, liveFallback: liveFallback)
            if CameraStreamAddress.isRTSP(address) {
                prefetchedLiveURL = address
                prefetchedLiveAt = Date()
            }
        } catch {
            // Silent prefetch; explicit play will fetch and display any real error.
        }
    }

    private func load(_ request: Request) async {
        let targetRow = activeRow
        let cameraID = Net.str(targetRow.raw, "cameraIndexCode")
        let liveFallback = request.mode == .live ? CameraStreamAddress.parse(Net.str(targetRow.raw, "url")) : nil
        CameraLiveURLPrefetcher.shared.cancelSpeculativePrefetches(except: cameraID)
        do {
            let address: URL
            let fetchedAt: Date
            var usedPrefetch = false
            var prefetchFailedErr: Error? = nil
            var prefetchedHit: (url: URL, at: Date, fromCache: Bool)? = nil
            if request.mode == .live,
               let cached = prefetchedLiveURL,
               let cachedAt = prefetchedLiveAt,
               Date().timeIntervalSince(cachedAt) < 6 {
                prefetchedLiveURL = nil
                prefetchedLiveAt = nil
                prefetchedHit = (cached, cachedAt, true)
            } else if request.mode == .live, !cameraID.isEmpty {
                switch await CameraLiveURLPrefetcher.shared.consume(cameraID: cameraID) {
                case .hit(let url, let at, let fromCache):
                    prefetchedHit = (url, at, fromCache)
                case .failed(let err, let speculative):
                    // 后台低优推测预取关闭了续签与断连重试；其失败直接视为未命中，走下方标准前台 2 次重试通道
                    if !speculative {
                        prefetchFailedErr = err
                    }
                case .miss:
                    break
                }
            }
            if let hit = prefetchedHit {
                address = hit.url
                fetchedAt = hit.at
                usedPrefetch = hit.fromCache
            } else if let prefetchFailedErr {
                let msg = prefetchFailedErr.localizedDescription
                let retryable = msg.contains("繁忙") || msg.contains("超时") || Net.isUnconfirmedNetworkError(prefetchFailedErr)
                if !retryable {
                    if let liveFallback, CameraStreamAddress.isRTSP(liveFallback) {
                        address = liveFallback
                        fetchedAt = Date()
                    } else {
                        throw prefetchFailedErr
                    }
                } else {
                    try? await Task.sleep(nanoseconds: 120_000_000)
                    try Task.checkCancellation()
                    guard self.request == request else { return }
                    let response = try await Net.shared.queryJSON(
                        "SIPAIIS_Visual/work/camera/getCameraPreview.do",
                        ["indexCode": cameraID, "type": "hikvision", "previewType": "rtsp"],
                        timeoutInterval: 6.0
                    )
                    address = try CameraStreamAddress.fromResponse(response, liveFallback: liveFallback)
                    fetchedAt = Date()
                }
            } else if cameraID.isEmpty {
                guard let liveFallback else { throw APIError.message("此摄像头缺少预览编号") }
                address = liveFallback
                fetchedAt = Date()
            } else {
                var fields = ["indexCode": cameraID, "type": "hikvision", "previewType": "rtsp"]
                let endpoint = request.mode == .live ? "getCameraPreview" : "getCameraBack"
                if request.mode == .replay {
                    fields["beginTime"] = Self.timestamp.string(from: request.start)
                    fields["endTime"] = Self.timestamp.string(from: request.end)
                    fields["recordLocation"] = "1"
                }
                let maxAttempts = request.mode == .live ? 2 : 1
                var resolved: URL?
                var lastErr: Error?
                for attempt in 1...maxAttempts {
                    do {
                        let response = try await Net.shared.queryJSON(
                            "SIPAIIS_Visual/work/camera/\(endpoint).do",
                            fields,
                            timeoutInterval: request.mode == .live ? 5.0 : 10.0
                        )
                        resolved = try CameraStreamAddress.fromResponse(response, liveFallback: liveFallback)
                        break
                    } catch {
                        lastErr = error
                        let retryable = attempt < maxAttempts
                            && !(error is CancellationError)
                            && (error.localizedDescription.contains("繁忙")
                                || error.localizedDescription.contains("超时")
                                || Net.isUnconfirmedNetworkError(error))
                        if retryable {
                            try? await Task.sleep(nanoseconds: 120_000_000)
                            try Task.checkCancellation()
                            guard self.request == request else { return }
                            continue
                        }
                        if request.mode == .live, let liveFallback, CameraStreamAddress.isRTSP(liveFallback) {
                            resolved = liveFallback
                            break
                        }
                        throw error
                    }
                }
                if let resolved {
                    address = resolved
                    fetchedAt = Date()
                } else {
                    throw lastErr ?? APIError.message("后台未返回可播放地址")
                }
            }
            try Task.checkCancellation()
            // 严格要求 scenePhase == .active 才启动 VLC，避免 .inactive 挂起态触发 OpenGL GPU 崩溃；若在 .inactive 期间完成拉流则挂起待切回 .active 自动续播，绝不卡死黑屏转圈
            guard self.request == request else { return }
            guard scenePhase == .active else {
                if request.mode == .live {
                    resumeLiveOnForeground = true
                } else {
                    resumeReplayAnchor = request.start
                }
                self.request = nil
                return
            }
            guard CameraStreamAddress.isRTSP(address) else {
                throw APIError.message(CameraStreamAddress.incompatibleMessage(for: address))
            }
            lastStreamURL = address
            lastStreamURLFetchedAt = fetchedAt
            currentRequestUsedPrefetch = usedPrefetch
            session = StreamSession(
                url: address,
                profile: request.profile,
                isLive: request.mode == .live,
                allowFastDecodeFallback: request.allowFallback,
                revision: request.revision,
                zeroByteTimeoutSeconds: request.zeroByteTimeoutSeconds
            )
            syncAudioSession()
        } catch {
            if !Task.isCancelled, self.request == request {
                self.isSeekingReplay = false
                self.transitionPoster = nil
                let rawMsg = error.localizedDescription
                let wasOfflineBefore = CameraReachabilityStore.shared.effectiveOnlineState(for: targetRow) == false
                if request.mode == .live && !Self.isCameraUITest && !Net.isUnconfirmedNetworkError(error) {
                    if CameraReachabilityStore.isExplicitOfflineMessage(rawMsg) {
                        CameraReachabilityStore.shared.mark(targetRow, online: false)
                    }
                }
                if rawMsg.hasPrefix("后台未返回可播放地址") {
                    if wasOfflineBefore {
                        self.error = "该点位当前处于离线状态，后台未返回视频流"
                    } else if request.mode == .replay {
                        self.error = "该时段暂无录像或后台未返回回放地址"
                    } else {
                        self.error = "暂未获取到播放地址（点位可能刚掉线或并发繁忙），请点重试"
                    }
                } else {
                    self.error = rawMsg
                }
                self.handleTourCameraFailure()
            }
        }
    }

    private static let timestamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = DateRangeBar.zone
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    private static let clockFormat: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = DateRangeBar.zone
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private static let monthDayFormat: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = DateRangeBar.zone
        formatter.dateFormat = "M月d日"
        return formatter
    }()

    private static let monthDayWeekdayFormat: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = DateRangeBar.zone
        formatter.dateFormat = "M月d日 EEE"
        return formatter
    }()
}

enum CameraStreamAddress {
    static func isRTSP(_ url: URL) -> Bool {
        ["rtsp", "rtsps"].contains(url.scheme?.lowercased() ?? "")
    }

    static func incompatibleMessage(for url: URL) -> String {
        switch url.scheme?.lowercased() {
        case "hik", "hikvision", "priv", "private":
            return "后台返回厂商专用视频流，需要海康 iOS 播放 SDK，或由后台提供标准流。"
        case let scheme? where ["http", "https", "rtsp", "rtsps", "rtmp", "rtmps", "ws", "wss"].contains(scheme):
            return "后台返回 \(scheme.uppercased())，当前方案无法使用。"
        default:
            return "后台返回未知视频协议，当前方案无法使用。"
        }
    }

    static func parse(_ value: String) -> URL? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: value), let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    private static func extractURL(from value: Any?, depth: Int = 0) -> URL? {
        guard let value, depth < 4 else { return nil }
        if let text = value as? String {
            if let direct = parse(text) { return direct }
            if let decoded = try? JSONSerialization.jsonObject(with: Data(text.utf8)) {
                return extractURL(from: decoded, depth: depth + 1)
            }
            return nil
        }
        if let dict = value as? [String: Any] {
            for key in ["url", "rtspUrl", "streamUrl", "previewUrl"] {
                if let url = parse(Net.str(dict, key)) { return url }
            }
            for nested in ["result", "data"] {
                if let hit = extractURL(from: dict[nested], depth: depth + 1) { return hit }
            }
        }
        return nil
    }

    private static func extractInnerErrorMessage(from value: Any?, depth: Int = 0) -> String? {
        guard let value, depth < 3 else { return nil }
        if let text = value as? String,
           let decoded = try? JSONSerialization.jsonObject(with: Data(text.utf8)) {
            return extractInnerErrorMessage(from: decoded, depth: depth + 1)
        }
        if let dict = value as? [String: Any] {
            for key in ["msg", "message", "errorMsg", "desc", "error"] {
                let s = Net.str(dict, key).trimmingCharacters(in: .whitespacesAndNewlines)
                let low = s.lowercased()
                if !s.isEmpty && low != "null" && low != "ok" && low != "success" && low != "成功" {
                    return s
                }
            }
            for nested in ["result", "data"] {
                if let hit = extractInnerErrorMessage(from: dict[nested], depth: depth + 1) { return hit }
            }
        }
        return nil
    }

    static func fromResponse(_ response: Any, liveFallback: URL?) throws -> URL {
        if let hit = extractURL(from: response) {
            return hit
        }
        if let innerMsg = extractInnerErrorMessage(from: response) {
            throw APIError.message(innerMsg)
        }
        let envelope = Net.dict(response)
        let code = Net.str(envelope, "code")
        if (code.isEmpty || code == "1"), let liveFallback,
           isRTSP(liveFallback) {
            return liveFallback
        }
        throw APIError.message(Net.message(response, fallback: "后台未返回可播放地址"))
    }
}

#if DEBUG
struct CameraPlaybackPreview: View {
    var body: some View {
        StackNavigation {
            List {
                NavigationLink("连接测试") {
                    CameraDetail(row: GenericRow.from(["name": "连接测试", "url": "rtsp://127.0.0.1:1/fixture"], index: 0))
                }
                NavigationLink("画面测试") {
                    CameraDetail(row: GenericRow.from(["name": "画面测试", "url": "rtsp://127.0.0.1:18554/patrol-fixture"], index: 1))
                }
            }
            .navigationTitle("测试摄像头")
        }
    }
}
#endif

private struct VideoStageTapModifier: ViewModifier {
    let canZoom: Bool
    let onSingleTap: () -> Void
    let onDoubleTapAt: (CGPoint?) -> Void

    func body(content: Content) -> some View {
        // 严禁按动态状态 `canZoom` 在 ViewModifier 顶层拆 if/else 分支，否则首次出图、锁屏或开关抽屉时
        // SwiftUI 会重建整个 CameraStreamPlayer（mounts=2），导致正在播放的 VLC 被销毁重连！
        if #available(iOS 16.0, *) {
            content.gesture(
                SpatialTapGesture(count: 2)
                    .exclusively(before: TapGesture(count: 1))
                    .onEnded { result in
                        switch result {
                        case .first(let value):
                            if canZoom {
                                onDoubleTapAt(value.location)
                            } else {
                                onSingleTap()
                            }
                        case .second:
                            onSingleTap()
                        }
                    }
            )
        } else {
            content.gesture(
                TapGesture(count: 2)
                    .exclusively(before: TapGesture(count: 1))
                    .onEnded { result in
                        switch result {
                        case .first:
                            if canZoom {
                                onDoubleTapAt(nil)
                            } else {
                                onSingleTap()
                            }
                        case .second:
                            onSingleTap()
                        }
                    }
            )
        }
    }
}

private struct CameraStreamPlayer: UIViewRepresentable {
    let session: StreamSession?
    let controller: CameraPlaybackController
    let muted: Bool
    let fillScreen: Bool
    let fillPreference: Bool
    let isFullscreen: Bool
    let isLocked: Bool
    let canZoom: Bool
    let canSwipeCamera: Bool
    let canBoostReplay: Bool
    let onSwipeCamera: (Int) -> Void
    let onBrightnessChange: (CGFloat, Bool) -> Void
    let onReplayBoostChange: (Bool) -> Void
    let onLiveStall: (UUID) -> Void
    let onReplayStall: (UUID) -> Void
    let onPlayback: (UUID, String?, String?, String, Bool) -> Void

    @MainActor
    static func prewarm() {
        Coordinator.prewarmLibrary()
    }

    func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator(controller: controller, onLiveStall: onLiveStall, onReplayStall: onReplayStall, onPlayback: onPlayback)
        controller.coordinator = coordinator
        return coordinator
    }

    func makeUIView(context: Context) -> PlaybackSurface {
        let surface = PlaybackSurface()
        surface.backgroundColor = .black
        surface.clipsToBounds = true
        surface.onReady = { [weak coordinator = context.coordinator] view in
            coordinator?.attachSurface(view)
        }
        surface.onSwipeCamera = onSwipeCamera
        surface.onBrightnessChange = onBrightnessChange
        surface.onReplayBoostChange = onReplayBoostChange
        surface.onZoomScaleChanged = { [weak controller] scale in
            Task { @MainActor in
                if let controller, abs(controller.zoomScale - scale) > 0.02 {
                    controller.zoomScale = scale
                }
            }
        }
        Task { @MainActor [weak controller] in
            controller?.surfaceMountCount += 1
        }
        return surface
    }

    func updateUIView(_ uiView: PlaybackSurface, context: Context) {
        controller.coordinator = context.coordinator
        context.coordinator.onLiveStall = onLiveStall
        context.coordinator.onReplayStall = onReplayStall
        context.coordinator.onPlayback = onPlayback
        uiView.onSwipeCamera = onSwipeCamera
        uiView.onBrightnessChange = onBrightnessChange
        uiView.onReplayBoostChange = onReplayBoostChange
        uiView.updateGestureState(
            isFullscreen: isFullscreen,
            isLocked: isLocked,
            canZoom: canZoom,
            canSwipeCamera: canSwipeCamera,
            canBoostReplay: canBoostReplay
        )
        context.coordinator.update(session: session, muted: muted, fillScreen: fillScreen, fillPreference: fillPreference, isFullscreen: isFullscreen, surface: uiView)
    }

    static func dismantleUIView(_ uiView: PlaybackSurface, coordinator: Coordinator) {
        uiView.onReady = nil
        uiView.onSwipeCamera = nil
        uiView.onBrightnessChange = nil
        uiView.onReplayBoostChange = nil
        uiView.onZoomScaleChanged = nil
        coordinator.teardown()
    }

    final class PlaybackSurface: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
        var onReady: ((PlaybackSurface) -> Void)?
        var onSwipeCamera: ((Int) -> Void)?
        var onBrightnessChange: ((CGFloat, Bool) -> Void)?
        var onReplayBoostChange: ((Bool) -> Void)?
        var onZoomScaleChanged: ((CGFloat) -> Void)?

        let scrollView = UIScrollView()
        let zoomContainer = UIView()
        private var lastBoundsSize: CGSize = .zero
        private enum FullscreenPanAxis { case none, brightness, swipeCamera }
        private var fullscreenPanRecognizer: UIPanGestureRecognizer?
        private var activePanAxis: FullscreenPanAxis = .none
        private var replayLongPressRecognizer: UILongPressGestureRecognizer?
        private var fillScreenEnabled = false
        private var fillPreferenceEnabled = true
        private var lastStretchFullscreen = false
        private var isFullscreenMode = false
        private var isLocked = false
        private var canZoom = false
        private var canSwipeCamera = false
        private var canBoostReplay = false
        private var isBoostingReplay = false
        private var panStartBrightness: CGFloat = 0.5
        private var naturalVideoSize: CGSize = .zero

        private var activeScreen: UIScreen? {
            window?.windowScene?.screen
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            setupScrollView()
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
            setupScrollView()
        }

        private func setupScrollView() {
            backgroundColor = .black
            clipsToBounds = true

            scrollView.delegate = self
            scrollView.minimumZoomScale = 1.0
            scrollView.maximumZoomScale = 4.0
            scrollView.bouncesZoom = true
            scrollView.showsHorizontalScrollIndicator = false
            scrollView.showsVerticalScrollIndicator = false
            scrollView.contentInsetAdjustmentBehavior = .never
            scrollView.backgroundColor = .black
            scrollView.isScrollEnabled = false
            addSubview(scrollView)

            // Keep visual container non-interactive so VLC's OpenGL view can never swallow taps/pinches.
            zoomContainer.backgroundColor = .black
            zoomContainer.clipsToBounds = true
            zoomContainer.isUserInteractionEnabled = false
            scrollView.addSubview(zoomContainer)

            let fullscreenPan = UIPanGestureRecognizer(target: self, action: #selector(handleFullscreenPan(_:)))
            fullscreenPan.maximumNumberOfTouches = 1
            fullscreenPan.delegate = self
            scrollView.addGestureRecognizer(fullscreenPan)
            fullscreenPanRecognizer = fullscreenPan

            let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleReplayLongPress(_:)))
            longPress.minimumPressDuration = 0.40
            longPress.allowableMovement = 18
            longPress.delegate = self
            scrollView.addGestureRecognizer(longPress)
            replayLongPressRecognizer = longPress
        }

        func updateGestureState(isFullscreen: Bool, isLocked: Bool, canZoom: Bool, canSwipeCamera: Bool, canBoostReplay: Bool) {
            let needsBoostCancel = isBoostingReplay && (!canBoostReplay || isLocked)
            self.isFullscreenMode = isFullscreen
            self.canZoom = canZoom
            self.canSwipeCamera = canSwipeCamera
            self.canBoostReplay = canBoostReplay
            self.isLocked = isLocked

            fullscreenPanRecognizer?.isEnabled = isFullscreen && !isLocked
            replayLongPressRecognizer?.isEnabled = canBoostReplay && !isLocked
            scrollView.pinchGestureRecognizer?.isEnabled = !isLocked && canZoom
            scrollView.isScrollEnabled = !isLocked && canZoom && scrollView.zoomScale > 1.01

            if needsBoostCancel {
                isBoostingReplay = false
                DispatchQueue.main.async { [weak self] in
                    self?.onReplayBoostChange?(false)
                }
            }
        }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === fullscreenPanRecognizer {
                guard isFullscreenMode && !isLocked && scrollView.zoomScale <= 1.02,
                      bounds.width > 120, bounds.height > 100 else { return false }
                let loc = gestureRecognizer.location(in: self)
                let vel = fullscreenPanRecognizer?.velocity(in: self) ?? .zero
                let safeLeft = max(24, safeAreaInsets.left)
                let safeRight = max(24, safeAreaInsets.right)
                // Local-coordinate vertical pan on left half -> screen brightness
                if loc.x > safeLeft && loc.x < bounds.width * 0.42 && loc.y > 60 && loc.y < bounds.height - 150 && abs(vel.y) > abs(vel.x) * 1.35 {
                    activePanAxis = .brightness
                    return true
                }
                // Local-coordinate horizontal swipe -> next/previous camera (stay cleanly above replay scrubber)
                if canSwipeCamera && loc.x > max(36, safeLeft) && loc.x < bounds.width - max(36, safeRight) && loc.y > 60 && loc.y < bounds.height - 150 && abs(vel.x) > abs(vel.y) * 1.4 {
                    activePanAxis = .swipeCamera
                    return true
                }
                activePanAxis = .none
                return false
            }
            if gestureRecognizer === replayLongPressRecognizer {
                guard canBoostReplay && !isLocked && scrollView.zoomScale <= 1.02,
                      bounds.height > 80 else { return false }
                let loc = gestureRecognizer.location(in: self)
                return loc.y > 38 && loc.y < bounds.height - 52
            }
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            // 允许单指微滑触发前与双指捏合同时识别，避免一指先落屏劫持双指缩放为调亮度/切镜头
            if gestureRecognizer === fullscreenPanRecognizer,
               let pinch = scrollView.pinchGestureRecognizer,
               otherGestureRecognizer === pinch {
                return true
            }
            return false
        }

        @objc private func handleFullscreenPan(_ recognizer: UIPanGestureRecognizer) {
            let pinchActive = scrollView.pinchGestureRecognizer.map { $0.state == .began || $0.state == .changed } ?? false
            if recognizer.numberOfTouches > 1 || pinchActive || scrollView.zoomScale > 1.02 {
                if activePanAxis == .brightness, let screen = activeScreen {
                    onBrightnessChange?(screen.brightness, false)
                }
                activePanAxis = .none
                recognizer.isEnabled = false
                recognizer.isEnabled = isFullscreenMode && !isLocked
                return
            }
            let isTerminal = (recognizer.state == .ended || recognizer.state == .cancelled || recognizer.state == .failed)
            switch activePanAxis {
            case .brightness:
                guard let screen = activeScreen else {
                    if isTerminal { activePanAxis = .none }
                    return
                }
                switch recognizer.state {
                case .began:
                    panStartBrightness = screen.brightness
                    onBrightnessChange?(panStartBrightness, true)
                case .changed:
                    let dy = recognizer.translation(in: self).y
                    let travel = max(160, bounds.height * 0.62)
                    let next = min(1.0, max(0.05, panStartBrightness - dy / travel))
                    screen.brightness = next
                    onBrightnessChange?(next, true)
                case .ended, .cancelled, .failed:
                    onBrightnessChange?(screen.brightness, false)
                    activePanAxis = .none
                default:
                    break
                }
            case .swipeCamera:
                switch recognizer.state {
                case .ended:
                    let tx = recognizer.translation(in: self).x
                    let vx = recognizer.velocity(in: self).x
                    if abs(tx) >= 52 || abs(vx) >= 420 {
                        onSwipeCamera?(tx < 0 ? 1 : -1)
                    }
                    activePanAxis = .none
                case .cancelled, .failed:
                    activePanAxis = .none
                default:
                    break
                }
            case .none:
                break
            }
        }

        @objc private func handleReplayLongPress(_ recognizer: UILongPressGestureRecognizer) {
            switch recognizer.state {
            case .began:
                guard canBoostReplay, !isLocked else { return }
                isBoostingReplay = true
                onReplayBoostChange?(true)
            case .ended, .cancelled, .failed:
                if isBoostingReplay {
                    isBoostingReplay = false
                    onReplayBoostChange?(false)
                }
            default:
                break
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            if bounds.size != lastBoundsSize && !bounds.isEmpty {
                lastBoundsSize = bounds.size
                let applyLayout = {
                    self.scrollView.frame = self.bounds
                    if self.scrollView.zoomScale != 1.0 {
                        self.scrollView.setZoomScale(1.0, animated: false)
                        self.onZoomScaleChanged?(1.0)
                    }
                    self.zoomContainer.transform = .identity
                    self.zoomContainer.frame = self.bounds
                    self.updateVideoStretchTransform(respectInheritedAnimation: true)
                    self.scrollView.contentSize = self.bounds.size
                    self.scrollView.contentOffset = .zero
                    self.scrollView.isScrollEnabled = false
                }
                if UIView.inheritedAnimationDuration > 0 {
                    // Stay locked to UIKit's rotation animation so video NEVER snaps ahead into a black void!
                    applyLayout()
                } else {
                    UIView.performWithoutAnimation {
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        applyLayout()
                        CATransaction.commit()
                    }
                }
            }
            guard window != nil, !bounds.isEmpty, let onReady else { return }
            self.onReady = nil
            onReady(self)
        }

        func resetNaturalVideoSize() {
            naturalVideoSize = .zero
        }

        func setFillScreen(_ enabled: Bool, fillPreference: Bool, isFullscreen: Bool, videoSize: CGSize) {
            let sizeChanged = videoSize.width > 1 && videoSize.height > 1 && videoSize != naturalVideoSize
            if sizeChanged { naturalVideoSize = videoSize }
            let fillChanged = fillScreenEnabled != enabled || fillPreferenceEnabled != fillPreference
            let fullscreenChanged = lastStretchFullscreen != isFullscreen
            fillScreenEnabled = enabled
            fillPreferenceEnabled = fillPreference
            lastStretchFullscreen = isFullscreen
            guard fillChanged || fullscreenChanged || sizeChanged else { return }
            if fillChanged && !fullscreenChanged && isFullscreen && UIView.inheritedAnimationDuration == 0 {
                // User toggled 铺满 ↔ 原比例 while settled in fullscreen: silky 120Hz GPU morph!
                UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) {
                    self.updateVideoStretchTransform(respectInheritedAnimation: true)
                }
            } else {
                updateVideoStretchTransform(respectInheritedAnimation: true)
            }
        }

        /// Keep VLC renderView's `bounds` pinned to the exact native aspect-fit rectangle (16:9 / 4:3)
        /// so `VLCOpenGLES2VideoView` fills 100% of its OpenGL viewport with ZERO internal black bars
        /// and keeps an invariant 16:9 ratio throughout UIKit rotation — then apply a pure 120Hz GPU
        /// `CGAffineTransform` for instant 0ms edge-to-edge stretch with zero libvlc lag or delayed jumps!
        func updateVideoStretchTransform(respectInheritedAnimation: Bool = false) {
            let containerBounds = zoomContainer.bounds
            guard containerBounds.width > 1, containerBounds.height > 1 else { return }
            let windowIsLandscape: Bool = {
                if let win = window { return win.bounds.width > win.bounds.height }
                return lastStretchFullscreen
            }()
            let effectiveFill = windowIsLandscape && fillPreferenceEnabled
            let fitSize = VLCVideoAspectHelper.fitSize(videoSize: naturalVideoSize, inside: containerBounds.size)
            let targetTransform = VLCVideoAspectHelper.stretchTransform(
                fitSize: fitSize,
                containerSize: containerBounds.size,
                fillScreen: effectiveFill
            )
            let apply = {
                for subview in self.zoomContainer.subviews {
                    subview.clipsToBounds = true
                    subview.bounds = CGRect(origin: .zero, size: fitSize)
                    subview.center = CGPoint(x: containerBounds.midX, y: containerBounds.midY)
                    subview.transform = targetTransform
                    for glView in subview.subviews {
                        glView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                        glView.contentMode = .scaleAspectFit
                        glView.layer.contentsGravity = .resizeAspect
                        if glView.frame != subview.bounds {
                            glView.frame = subview.bounds
                        }
                    }
                }
            }
            if respectInheritedAnimation && UIView.inheritedAnimationDuration > 0 {
                apply()
            } else {
                UIView.performWithoutAnimation {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    apply()
                    CATransaction.commit()
                }
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { setNeedsLayout() }
        }

        func setZoom(_ scale: CGFloat, animated: Bool) {
            let clamped = min(scrollView.maximumZoomScale, max(scrollView.minimumZoomScale, scale))
            if clamped > 1.01 && scrollView.bounds.width > 1 && scrollView.bounds.height > 1 {
                let targetW = scrollView.bounds.width / clamped
                let targetH = scrollView.bounds.height / clamped
                let curScale = max(1.0, scrollView.zoomScale)
                let centerX: CGFloat
                let centerY: CGFloat
                if curScale > 1.02 {
                    centerX = (scrollView.contentOffset.x + scrollView.bounds.width * 0.5) / curScale
                    centerY = (scrollView.contentOffset.y + scrollView.bounds.height * 0.5) / curScale
                } else {
                    centerX = zoomContainer.bounds.midX
                    centerY = zoomContainer.bounds.midY
                }
                let originX = min(max(0, centerX - targetW * 0.5), max(0, zoomContainer.bounds.width - targetW))
                let originY = min(max(0, centerY - targetH * 0.5), max(0, zoomContainer.bounds.height - targetH))
                let rect = CGRect(x: originX, y: originY, width: targetW, height: targetH)
                scrollView.zoom(to: rect, animated: animated)
            } else {
                scrollView.setZoomScale(clamped, animated: animated)
            }
            scrollView.isScrollEnabled = !isLocked && canZoom && clamped > 1.01
            onZoomScaleChanged?(clamped)
        }

        func toggleDoubleTapZoom(at locationInSurface: CGPoint?) {
            if scrollView.zoomScale > 1.05 {
                setZoom(1.0, animated: true)
            } else {
                guard scrollView.bounds.width > 1,
                      scrollView.bounds.height > 1,
                      zoomContainer.bounds.width > 1,
                      zoomContainer.bounds.height > 1 else { return }
                let targetScale: CGFloat = 2.5
                let point: CGPoint
                if let loc = locationInSurface, loc.x.isFinite, loc.y.isFinite {
                    point = convert(loc, to: zoomContainer)
                } else {
                    point = CGPoint(x: zoomContainer.bounds.midX, y: zoomContainer.bounds.midY)
                }
                guard point.x.isFinite, point.y.isFinite else { return }
                let size = CGSize(
                    width: scrollView.bounds.width / targetScale,
                    height: scrollView.bounds.height / targetScale
                )
                guard size.width > 0.5, size.height > 0.5, size.width.isFinite, size.height.isFinite else { return }
                let originX = min(max(0, point.x - size.width * 0.5), max(0, zoomContainer.bounds.width - size.width))
                let originY = min(max(0, point.y - size.height * 0.5), max(0, zoomContainer.bounds.height - size.height))
                scrollView.zoom(to: CGRect(origin: CGPoint(x: originX, y: originY), size: size), animated: true)
                scrollView.isScrollEnabled = !isLocked && canZoom
                onZoomScaleChanged?(targetScale)
            }
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            zoomContainer
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            scrollView.isScrollEnabled = !isLocked && canZoom && scrollView.zoomScale > 1.01
            let offsetX = max((scrollView.bounds.width - scrollView.contentSize.width) * 0.5, 0)
            let offsetY = max((scrollView.bounds.height - scrollView.contentSize.height) * 0.5, 0)
            zoomContainer.center = CGPoint(
                x: scrollView.contentSize.width * 0.5 + offsetX,
                y: scrollView.contentSize.height * 0.5 + offsetY
            )
        }

        func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
            scrollView.isScrollEnabled = !isLocked && canZoom && scale > 1.01
            onZoomScaleChanged?(scale)
        }
    }

    /// Thread-safe stop flag so background polling never touches `VLCMediaPlayer` once stopping begins.
    private final class StopFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false

        var isStopped: Bool {
            lock.lock()
            defer { lock.unlock() }
            return stopped
        }

        func markStopped() {
            lock.lock()
            stopped = true
            lock.unlock()
        }
    }

    @MainActor
    final class Coordinator: NSObject, VLCMediaPlayerDelegate {
        private static let setupQueue = DispatchQueue(label: "com.patrol.checkin.camera-player.setup", qos: .userInitiated, attributes: .concurrent)
        private static let stopQueue = DispatchQueue(label: "com.patrol.checkin.camera-player.stop", qos: .userInitiated, attributes: .concurrent)
        private static let snapshotPollQueue = DispatchQueue(label: "com.patrol.checkin.camera-player.snappoll", qos: .utility)

        private weak var controller: CameraPlaybackController?
        var onLiveStall: (UUID) -> Void
        var onReplayStall: (UUID) -> Void
        var onPlayback: (UUID, String?, String?, String, Bool) -> Void
        private weak var containerSurface: PlaybackSurface?
        private var surfaceReady = false
        private var currentSession: StreamSession?

        private var activeRevision: UUID?
        private var activePlayer: VLCMediaPlayer?
        private var activeMedia: VLCMedia?
        private var activeRenderView: UIView?
        private var activeStopFlag: StopFlag?
        private var activeQueue: DispatchQueue?
        private var pollWorkItem: DispatchWorkItem?
        private var timeoutTask: Task<Void, Never>?
        private var pictureConfirmed = false
        private var playStartedAt: Date?
        private var firstBytesReceivedAt: Date?
        private var firstDecodedAt: Date?
        private var receivedBytes = 0
        private var decodedFrames = 0
        private var displayedFrames = 0
        private var trackCount = 0
        private var lastState: VLCMediaPlayerState?
        private var desiredMuted = false
        private var lastUserPauseCommandAt: Date = .distantPast
        private var fillScreen = false
        private var fillPreference = true
        private var isFullscreen = false
        private var naturalVideoSize: CGSize = .zero
        private var lastMetricBytes = 0
        private var lastMetricDate: Date?
        private var lastWatchdogFrames = 0
        private var lastWatchdogDisplayed = 0
        private var lastWatchdogBytes = 0
        private var stallTicks = 0
        private var stallNotified = false
        private var replayOriginTimeMs: Int32?
        private var replayOriginElapsedSeconds: Double = 0
        private var replayLastTimeMs: Int32?
        private var replayLastTickDate: Date?
        private var replayAccumulatedSeconds: Double = 0
        private var replayLastDecodedFrames = 0
        private var replayStallTicks = 0
        private var replayStallNotified = false

        init(controller: CameraPlaybackController,
             onLiveStall: @escaping (UUID) -> Void,
             onReplayStall: @escaping (UUID) -> Void,
             onPlayback: @escaping (UUID, String?, String?, String, Bool) -> Void) {
            self.controller = controller
            self.onLiveStall = onLiveStall
            self.onReplayStall = onReplayStall
            self.onPlayback = onPlayback
        }

        func attachSurface(_ view: PlaybackSurface) {
            containerSurface = view
            surfaceReady = true
            view.setFillScreen(fillScreen, fillPreference: fillPreference, isFullscreen: isFullscreen, videoSize: naturalVideoSize)
            if let session = currentSession, activeRevision != session.revision {
                start(session)
            }
        }

        func update(session: StreamSession?, muted: Bool, fillScreen: Bool, fillPreference: Bool, isFullscreen: Bool, surface: PlaybackSurface) {
            containerSurface = surface
            if surface.window != nil && !surface.bounds.isEmpty {
                surfaceReady = true
            }
            let mutedChanged = desiredMuted != muted
            desiredMuted = muted
            self.fillScreen = fillScreen
            self.fillPreference = fillPreference
            self.isFullscreen = isFullscreen
            surface.setFillScreen(fillScreen, fillPreference: fillPreference, isFullscreen: isFullscreen, videoSize: naturalVideoSize)
            if session != currentSession {
                currentSession = session
                stopActivePlayback()
                if let session, surfaceReady {
                    start(session)
                }
            } else if mutedChanged {
                setMuted(muted)
            }
        }

        func teardown() {
            currentSession = nil
            stopActivePlayback()
            containerSurface = nil
            surfaceReady = false
        }

        func setZoomScale(_ scale: CGFloat, animated: Bool) {
            containerSurface?.setZoom(scale, animated: animated)
        }

        func toggleDoubleTapZoom(at location: CGPoint?) {
            containerSurface?.toggleDoubleTapZoom(at: location)
        }

        func setPaused(_ paused: Bool) {
            lastUserPauseCommandAt = Date()
            guard let player = activePlayer, let queue = activeQueue, let stopFlag = activeStopFlag else { return }
            queue.async {
                guard !stopFlag.isStopped else { return }
                if paused { player.pause() } else { player.play() }
            }
        }

        func setMuted(_ muted: Bool) {
            desiredMuted = muted
            guard let player = activePlayer, let queue = activeQueue, let stopFlag = activeStopFlag else { return }
            queue.async {
                guard !stopFlag.isStopped else { return }
                player.audio?.isMuted = muted
            }
        }

        func setRate(_ rate: Float) {
            guard let player = activePlayer, let queue = activeQueue, let stopFlag = activeStopFlag else { return }
            queue.async {
                guard !stopFlag.isStopped else { return }
                player.rate = rate
            }
        }

        func captureSnapshot(completion: @escaping @MainActor (Result<UIImage, Error>) -> Void) {
            guard pictureConfirmed, let player = activePlayer, let queue = activeQueue, let stopFlag = activeStopFlag else {
                completion(.failure(APIError.message("画面尚未就绪，请稍候")))
                return
            }
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("camera-snap-\(UUID().uuidString).png")
            let pollQueue = Self.snapshotPollQueue
            let maxSnapPx: CGFloat = ProcessInfo.processInfo.physicalMemory <= 3_400_000_000 ? 1920 : 2560
            queue.async {
                guard !stopFlag.isStopped else {
                    Task { @MainActor in completion(.failure(APIError.message("播放已停止"))) }
                    return
                }
                player.saveVideoSnapshot(at: tempURL.path, withWidth: 0, andHeight: 0)
                func decodeCappedSnapshot(at url: URL) -> UIImage? {
                    autoreleasepool {
                        guard let data = try? Data(contentsOf: url),
                              CameraMP4Recorder.isCompletePNG(data) else { return nil }
                        return AttachmentMediaCache.downsampleImage(at: url, maxPixelSize: maxSnapPx) ?? UIImage(data: data)
                    }
                }
                func pollSnapshot(_ attempt: Int) {
                    guard !stopFlag.isStopped else {
                        try? FileManager.default.removeItem(at: tempURL)
                        Task { @MainActor in completion(.failure(APIError.message("播放已停止"))) }
                        return
                    }
                    if let vlcImage = decodeCappedSnapshot(at: tempURL) {
                        try? FileManager.default.removeItem(at: tempURL)
                        Task { @MainActor in completion(.success(vlcImage)) }
                        return
                    }
                    if attempt >= 14 {
                        let vlcImage = decodeCappedSnapshot(at: tempURL)
                        try? FileManager.default.removeItem(at: tempURL)
                        Task { @MainActor in
                            if let vlcImage {
                                completion(.success(vlcImage))
                            } else {
                                completion(.failure(APIError.message("截图超时，请稍后重试")))
                            }
                        }
                        return
                    }
                    pollQueue.asyncAfter(deadline: .now() + .milliseconds(40)) {
                        pollSnapshot(attempt + 1)
                    }
                }
                pollQueue.asyncAfter(deadline: .now() + .milliseconds(90)) {
                    pollSnapshot(0)
                }
            }
        }

        var currentVideoSize: CGSize { naturalVideoSize }

        func captureFrame(width: Int32, height: Int32, completion: @escaping @Sendable (UIImage?) -> Void) {
            guard pictureConfirmed, let player = activePlayer, let queue = activeQueue, let stopFlag = activeStopFlag else {
                completion(nil)
                return
            }
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("vlc-frame-\(UUID().uuidString).png")
            let pollQueue = Self.snapshotPollQueue
            queue.async {
                guard !stopFlag.isStopped else {
                    completion(nil)
                    return
                }
                player.saveVideoSnapshot(at: tempURL.path, withWidth: width, andHeight: height)
                func poll(_ attempt: Int) {
                    guard !stopFlag.isStopped else {
                        try? FileManager.default.removeItem(at: tempURL)
                        completion(nil)
                        return
                    }
                    if let data = try? Data(contentsOf: tempURL),
                       CameraMP4Recorder.isCompletePNG(data),
                       let img = UIImage(data: data) {
                        try? FileManager.default.removeItem(at: tempURL)
                        completion(img)
                        return
                    }
                    if attempt >= 10 {
                        let complete: UIImage? = {
                            guard let data = try? Data(contentsOf: tempURL),
                                  CameraMP4Recorder.isCompletePNG(data) else { return nil }
                            return UIImage(data: data)
                        }()
                        try? FileManager.default.removeItem(at: tempURL)
                        completion(complete)
                        return
                    }
                    pollQueue.asyncAfter(deadline: .now() + .milliseconds(25)) {
                        poll(attempt + 1)
                    }
                }
                pollQueue.asyncAfter(deadline: .now() + .milliseconds(35)) {
                    poll(0)
                }
            }
        }

        func captureLightweightThumbnail(completion: @escaping @MainActor (UIImage?) -> Void) {
            guard pictureConfirmed, let player = activePlayer, let queue = activeQueue, let stopFlag = activeStopFlag else {
                completion(nil)
                return
            }
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("camera-thumb-\(UUID().uuidString).png")
            let pollQueue = Self.snapshotPollQueue
            queue.async {
                guard !stopFlag.isStopped else {
                    Task { @MainActor in completion(nil) }
                    return
                }
                player.saveVideoSnapshot(at: tempURL.path, withWidth: 320, andHeight: 180)
                func pollThumb(_ attempt: Int) {
                    guard !stopFlag.isStopped else {
                        try? FileManager.default.removeItem(at: tempURL)
                        Task { @MainActor in completion(nil) }
                        return
                    }
                    if let data = try? Data(contentsOf: tempURL),
                       CameraMP4Recorder.isCompletePNG(data),
                       let img = UIImage(data: data) {
                        try? FileManager.default.removeItem(at: tempURL)
                        Task { @MainActor in completion(img) }
                        return
                    }
                    if attempt >= 8 {
                        try? FileManager.default.removeItem(at: tempURL)
                        Task { @MainActor in completion(nil) }
                        return
                    }
                    pollQueue.asyncAfter(deadline: .now() + .milliseconds(35)) {
                        pollThumb(attempt + 1)
                    }
                }
                pollQueue.asyncAfter(deadline: .now() + .milliseconds(80)) {
                    pollThumb(0)
                }
            }
        }

        static func prewarmLibrary() {
            CameraVLCLogStore.shared.prewarmSynchronized()
        }

        func resetStallWatchdogNotification() {
            stallNotified = false
            stallTicks = 0
        }

        private func start(_ session: StreamSession) {
            guard let surface = containerSurface else { return }
            stopActivePlayback()

            let revision = session.revision
            activeRevision = revision
            pictureConfirmed = false
            playStartedAt = nil
            firstBytesReceivedAt = nil
            firstDecodedAt = nil
            receivedBytes = 0
            decodedFrames = 0
            displayedFrames = 0
            trackCount = 0
            lastState = nil

            surface.setZoom(1.0, animated: false)
            let container = surface.zoomContainer
            let renderView = VLCVideoAspectHelper.VideoRenderContainerView(frame: container.bounds)
            renderView.backgroundColor = .black
            renderView.isUserInteractionEnabled = false
            renderView.autoresizingMask = []
            container.addSubview(renderView)
            activeRenderView = renderView
            naturalVideoSize = .zero
            lastMetricBytes = 0
            lastMetricDate = nil
            lastWatchdogFrames = 0
            lastWatchdogDisplayed = 0
            lastWatchdogBytes = 0
            stallTicks = 0
            stallNotified = false
            replayOriginTimeMs = nil
            replayOriginElapsedSeconds = 0
            replayLastTimeMs = nil
            replayLastTickDate = nil
            replayAccumulatedSeconds = 0
            replayLastDecodedFrames = 0
            replayStallTicks = 0
            replayStallNotified = false
            surface.resetNaturalVideoSize()
            surface.updateVideoStretchTransform()

            let stopFlag = StopFlag()
            activeStopFlag = stopFlag
            let playerQueue = DispatchQueue(label: "com.patrol.checkin.camera-player.run.\(revision.uuidString.prefix(8))", qos: .userInitiated)
            activeQueue = playerQueue

            CameraVLCLogStore.shared.setCapturing(!session.allowFastDecodeFallback)

            Self.setupQueue.async { [weak self] in
                guard !stopFlag.isStopped else { return }
                CameraVLCLogStore.shared.installIfNeeded()
                let player = VLCMediaPlayer()
                let media = VLCMedia(url: session.url)
                media.addOption(":rtsp-tcp")
                media.addOption(":no-rtsp-mcast")
                media.addOption(":network-caching=\(session.isLive ? 300 : 480)")
                media.addOption(":rtsp-frame-buffer-size=1048576")
                media.addOption(":avcodec-fast")
                if session.isLive {
                    media.addOption(":drop-late-frames")
                    media.addOption(":clock-jitter=500")
                } else {
                    media.addOption(":clock-jitter=300")
                }
                if session.profile == .rtspTCPSoftware {
                    // MobileVLCKit 3.7.5 (libVLC 3.0.21) requires :no-videotoolbox to truly disable VideoToolbox
                    media.addOption(":no-videotoolbox")
                    media.addOption(":avcodec-hw=none")
                    media.addOption(":avcodec-threads=2")
                    media.addOption(":avcodec-skiploopfilter=1")
                }
                Task { @MainActor [weak self] in
                    guard let self,
                          self.activeRevision == revision,
                          !stopFlag.isStopped,
                          UIApplication.shared.applicationState == .active else {
                        NotificationCenter.default.removeObserver(player)
                        playerQueue.async { withExtendedLifetime((player, media)) {} }
                        return
                    }
                    self.activePlayer = player
                    self.activeMedia = media
                    player.drawable = renderView
                    player.media = media
                    player.delegate = self
                    self.playStartedAt = Date()
                    let initialMuted = self.desiredMuted
                    playerQueue.async {
                        guard !stopFlag.isStopped else { return }
                        player.videoCropGeometry = nil
                        player.scaleFactor = 0
                        player.videoAspectRatio = nil
                        player.audio?.isMuted = initialMuted
                        player.play()
                        player.audio?.isMuted = initialMuted
                    }
                    self.scheduleStatsPoll(player: player, media: media, queue: playerQueue, stopFlag: stopFlag, revision: revision)
                }
            }

            let timeoutSeconds: UInt64 = {
                if !session.isLive { return 12 }
                let minForRetry = UInt64(ceil(max(8.5, session.zeroByteTimeoutSeconds + 3.5)))
                return session.allowFastDecodeFallback ? minForRetry : max(11, minForRetry)
            }()
            timeoutTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(nanoseconds: timeoutSeconds * 1_000_000_000) } catch { return }
                guard let self, self.activeRevision == revision else { return }
                self.failPlayback(revision: revision, message: self.playbackFailure)
            }
        }

        private static func formatResolution(_ size: CGSize) -> String {
            guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return "" }
            let h = Int(round(min(size.width, size.height)))
            let w = Int(round(max(size.width, size.height)))
            guard h > 100 && w > 100 else { return "" }
            if h >= 2100 { return "4K" }
            if h >= 1400 { return "2K" }
            if h >= 1000 { return "1080P" }
            if h >= 700 { return "720P" }
            if h >= 460 { return "480P" }
            return "\(w)×\(h)"
        }

        private static func formatBitrate(bytesPerSecond: Double) -> String {
            guard bytesPerSecond.isFinite, bytesPerSecond >= 512 else { return "" }
            let kb = bytesPerSecond / 1024.0
            if kb >= 1024 {
                return String(format: "%.1f MB/s", kb / 1024.0)
            }
            return "\(Int(round(kb))) KB/s"
        }

        private func scheduleStatsPoll(player: VLCMediaPlayer, media: VLCMedia, queue: DispatchQueue, stopFlag: StopFlag, revision: UUID) {
            let interval: DispatchTimeInterval
            if !pictureConfirmed {
                interval = .milliseconds(60)
            } else if currentSession?.isLive == true {
                interval = .seconds(2)
            } else {
                interval = .milliseconds(500)
            }
            let needTracksCount = (trackCount == 0 && !pictureConfirmed)
            pollWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard !stopFlag.isStopped else { return }
                let stats = media.statistics
                let received = max(Int(stats.readBytes), Int(stats.demuxReadBytes))
                let decoded = Int(stats.decodedVideo)
                let displayedCount = Int(stats.displayedPictures)
                let displayed = displayedCount > 0
                let hasVideoOut = player.hasVideoOut
                let videoSize = hasVideoOut ? player.videoSize : .zero
                // Avoid allocating Obj-C tracksInformation dictionaries once video output or tracks are seen
                let tracks = (needTracksCount && (received > 0 || hasVideoOut)) ? media.tracksInformation.count : 0
                let hasVideoOutSize = hasVideoOut && videoSize.width.isFinite && videoSize.height.isFinite && videoSize.width > 0 && videoSize.height > 0
                let timeMs = player.time.intValue
                let currentRate = player.rate
                let paused = player.state == .paused
                let actualMuted = player.audio?.isMuted
                let now = Date()
                Task { @MainActor [weak self] in
                    guard let self, self.activeRevision == revision, !stopFlag.isStopped else { return }
                    if let actualMuted, actualMuted != self.desiredMuted {
                        self.setMuted(self.desiredMuted)
                    }
                    self.receivedBytes = max(self.receivedBytes, received)
                    self.decodedFrames = max(self.decodedFrames, decoded)
                    self.displayedFrames = max(self.displayedFrames, displayedCount)
                    self.trackCount = max(self.trackCount, tracks)
                    if hasVideoOutSize && self.decodedFrames > 0 && self.firstDecodedAt == nil {
                        self.firstDecodedAt = now
                    }
                    // 硬解模式必须真实出图（displayedPictures > 0），严禁 VideoToolbox 黑屏假就绪绕过软解回退
                    #if targetEnvironment(simulator)
                    let allowDecodedFallback = true
                    #else
                    let allowDecodedFallback = (self.currentSession?.profile == .rtspTCPSoftware)
                    #endif
                    let pictureReady = displayed || (
                        allowDecodedFallback && hasVideoOutSize && self.decodedFrames >= 2 &&
                        (self.firstDecodedAt.map { now.timeIntervalSince($0) >= 0.25 } ?? false)
                    )
                    if !self.pictureConfirmed {
                        if self.currentSession?.isLive == true,
                           self.receivedBytes == 0,
                           let startedAt = self.playStartedAt,
                           let zeroByteLimit = self.currentSession?.zeroByteTimeoutSeconds,
                           now.timeIntervalSince(startedAt) >= zeroByteLimit {
                            self.failPlayback(revision: revision, message: "连接超时")
                            return
                        }
                        if self.receivedBytes >= 8_192 && self.firstBytesReceivedAt == nil {
                            self.firstBytesReceivedAt = now
                        }
                        if let firstAt = self.firstBytesReceivedAt,
                           self.currentSession?.allowFastDecodeFallback == true,
                           !pictureReady,
                           now.timeIntervalSince(firstAt) >= 2.8 {
                            self.failPlayback(revision: revision, message: "解码器未输出画面，正在切换解码模式…")
                            return
                        }
                    }
                    if videoSize.width.isFinite && videoSize.height.isFinite && videoSize.width > 1 && videoSize.height > 1 && self.naturalVideoSize != videoSize {
                        self.naturalVideoSize = videoSize
                        self.containerSurface?.setFillScreen(self.fillScreen, fillPreference: self.fillPreference, isFullscreen: self.isFullscreen, videoSize: videoSize)
                        let res = Self.formatResolution(videoSize)
                        if let ctrl = self.controller, ctrl.telemetry.videoResolutionText != res {
                            ctrl.telemetry.videoResolutionText = res
                        }
                    }
                    if pictureReady && !self.pictureConfirmed {
                        self.pictureConfirmed = true
                        self.timeoutTask?.cancel()
                        self.timeoutTask = nil
                        self.lastMetricBytes = self.receivedBytes
                        self.lastMetricDate = now
                        self.lastWatchdogFrames = self.decodedFrames
                        self.lastWatchdogDisplayed = self.displayedFrames
                        self.lastWatchdogBytes = self.receivedBytes
                        self.stallTicks = 0
                        self.replayOriginTimeMs = timeMs > 0 ? timeMs : nil
                        self.replayOriginElapsedSeconds = 0
                        self.replayLastTimeMs = timeMs > 0 ? timeMs : nil
                        self.replayLastTickDate = now
                        self.replayAccumulatedSeconds = 0
                        self.replayLastDecodedFrames = self.decodedFrames
                        self.replayStallTicks = 0
                        self.replayStallNotified = false
                        self.setMuted(self.desiredMuted)
                        CameraVLCLogStore.shared.setCapturing(false)
                        self.containerSurface?.setFillScreen(self.fillScreen, fillPreference: self.fillPreference, isFullscreen: self.isFullscreen, videoSize: self.naturalVideoSize)
                        self.containerSurface?.updateVideoStretchTransform()
                        self.onPlayback(revision, nil, nil, "", false)
                    }
                    if self.pictureConfirmed, let ctrl = self.controller {
                        if Date().timeIntervalSince(self.lastUserPauseCommandAt) > 0.6 && ctrl.isPaused != paused {
                            ctrl.isPaused = paused
                        }
                        if self.currentSession?.isLive == false {
                            let prevTick = self.replayLastTickDate ?? now
                            let wallDt = max(0, min(2.0, now.timeIntervalSince(prevTick)))
                            self.replayLastTickDate = now

                            if paused {
                                self.replayStallTicks = 0
                                self.replayStallNotified = false
                                self.replayLastDecodedFrames = self.decodedFrames
                                if timeMs > 0 {
                                    self.replayOriginTimeMs = timeMs
                                    self.replayOriginElapsedSeconds = self.replayAccumulatedSeconds
                                    self.replayLastTimeMs = timeMs
                                }
                            } else {
                                let isBufferingStall: Bool
                                if self.decodedFrames > 0 {
                                    if self.decodedFrames > self.replayLastDecodedFrames {
                                        self.replayLastDecodedFrames = self.decodedFrames
                                        self.replayStallTicks = 0
                                        self.replayStallNotified = false
                                    } else {
                                        self.replayStallTicks += 1
                                    }
                                    isBufferingStall = self.replayStallTicks >= 3
                                } else {
                                    self.replayStallTicks = 0
                                    isBufferingStall = false
                                }

                                if self.replayStallTicks >= 20 && !self.replayStallNotified {
                                    self.replayStallNotified = true
                                    self.onReplayStall(revision)
                                    guard self.activeRevision == revision, !stopFlag.isStopped else { return }
                                } else if !isBufferingStall {
                                    let effectiveRate = Double(max(0.25, currentRate > 0 ? currentRate : ctrl.rate))
                                    let wallStep = wallDt * effectiveRate
                                    // PTS-origin anchor eliminates cumulative +22.5% drift on coarse Hikvision RTSP keyframe ticks
                                    if timeMs > 0 {
                                        if let originMs = self.replayOriginTimeMs {
                                            let lastMs = self.replayLastTimeMs ?? originMs
                                            if timeMs >= lastMs {
                                                let ptsElapsed = self.replayOriginElapsedSeconds + Double(timeMs - originMs) / 1000.0
                                                let stepDelta = ptsElapsed - self.replayAccumulatedSeconds
                                                if stepDelta >= 0 && stepDelta <= max(4.0, wallStep * 4.0) {
                                                    self.replayAccumulatedSeconds = max(self.replayAccumulatedSeconds, ptsElapsed)
                                                } else if stepDelta >= -1.5 && stepDelta < 0 {
                                                    // Slight jitter where wall clock ran slightly ahead of coarse PTS tick: keep monotonic
                                                    self.replayAccumulatedSeconds += min(wallStep * 0.5, 0.35)
                                                } else {
                                                    // Discontinuous NVR PTS jump or large negative drift: re-anchor origin cleanly
                                                    self.replayAccumulatedSeconds += wallStep
                                                    self.replayOriginTimeMs = timeMs
                                                    self.replayOriginElapsedSeconds = self.replayAccumulatedSeconds
                                                }
                                                self.replayLastTimeMs = timeMs
                                            } else {
                                                // Backward PTS wrap/reset: re-anchor origin cleanly
                                                self.replayAccumulatedSeconds += wallStep
                                                self.replayOriginTimeMs = timeMs
                                                self.replayOriginElapsedSeconds = self.replayAccumulatedSeconds
                                                self.replayLastTimeMs = timeMs
                                            }
                                        } else {
                                            self.replayOriginTimeMs = timeMs
                                            self.replayOriginElapsedSeconds = self.replayAccumulatedSeconds
                                            self.replayLastTimeMs = timeMs
                                            self.replayAccumulatedSeconds += wallStep
                                        }
                                    } else {
                                        self.replayAccumulatedSeconds += wallStep
                                    }
                                    if abs(ctrl.telemetry.replayElapsedSeconds - self.replayAccumulatedSeconds) >= 0.2 {
                                        ctrl.telemetry.replayElapsedSeconds = self.replayAccumulatedSeconds
                                    }
                                }
                            }
                        } else {
                            // Lightweight 2s live bitrate + silent-stall watchdog (displayed/decoded frames + byte fallback)
                            if let prevDate = self.lastMetricDate {
                                let dt = now.timeIntervalSince(prevDate)
                                if dt >= 1.2 {
                                    let delta = max(0, self.receivedBytes - self.lastMetricBytes)
                                    let rateText = paused ? "" : Self.formatBitrate(bytesPerSecond: Double(delta) / dt)
                                    if ctrl.telemetry.bitrateText != rateText { ctrl.telemetry.bitrateText = rateText }
                                    self.lastMetricBytes = self.receivedBytes
                                    self.lastMetricDate = now
                                }
                            } else {
                                self.lastMetricBytes = self.receivedBytes
                                self.lastMetricDate = now
                            }
                            if !paused {
                                let progressed: Bool
                                if self.displayedFrames > 0 || self.decodedFrames > 0 {
                                    progressed = self.displayedFrames > self.lastWatchdogDisplayed || self.decodedFrames > self.lastWatchdogFrames
                                    self.lastWatchdogDisplayed = self.displayedFrames
                                    self.lastWatchdogFrames = self.decodedFrames
                                    self.lastWatchdogBytes = self.receivedBytes
                                } else if self.receivedBytes > 0 {
                                    progressed = self.receivedBytes > self.lastWatchdogBytes
                                    self.lastWatchdogBytes = self.receivedBytes
                                } else {
                                    progressed = false
                                }
                                if progressed {
                                    self.stallTicks = 0
                                    self.stallNotified = false
                                } else {
                                    self.stallTicks += 1
                                    if self.stallTicks >= 4 && !self.stallNotified {
                                        self.stallNotified = true
                                        self.onLiveStall(revision)
                                        // If caller kept the session running (e.g. localhost fixture), keep polling cleanly
                                        guard self.activeRevision == revision, !stopFlag.isStopped else { return }
                                        self.stallTicks = 0
                                    }
                                }
                            } else {
                                self.stallTicks = 0
                            }
                        }
                    }
                    self.scheduleStatsPoll(player: player, media: media, queue: queue, stopFlag: stopFlag, revision: revision)
                }
            }
            pollWorkItem = item
            queue.asyncAfter(deadline: .now() + interval, execute: item)
        }

        private static func removeObserversRecursively(from view: UIView) {
            NotificationCenter.default.removeObserver(view)
            for subview in view.subviews {
                removeObserversRecursively(from: subview)
            }
        }

        func stopActivePlayback() {
            pollWorkItem?.cancel()
            pollWorkItem = nil
            timeoutTask?.cancel()
            timeoutTask = nil
            activeRevision = nil
            pictureConfirmed = false
            replayOriginTimeMs = nil
            replayOriginElapsedSeconds = 0
            replayLastTimeMs = nil
            replayLastTickDate = nil
            replayAccumulatedSeconds = 0
            replayLastDecodedFrames = 0
            replayStallTicks = 0
            replayStallNotified = false
            activeStopFlag?.markStopped()
            activeStopFlag = nil

            let stoppingPlayer = activePlayer
            let stoppingMedia = activeMedia
            let renderView = activeRenderView
            let teardownQueue = activeQueue ?? Self.stopQueue
            activePlayer = nil
            activeMedia = nil
            activeRenderView = nil
            activeQueue = nil

            // Keep VLCOpenGLES2VideoView observers alive until `stop()` finishes on `teardownQueue`
            // so background GL pause notifications prevent `gpus_ReturnNotPermittedKillClient`,
            // then clear `drawable` & remove observers/superview strictly on MainActor.
            if let renderView {
                renderView.isHidden = true
            }

            if let stoppingPlayer {
                let bgTask = CameraBackgroundTaskGuard(name: "vlc-player-stop")
                teardownQueue.async {
                    stoppingPlayer.delegate = nil
                    NotificationCenter.default.removeObserver(stoppingPlayer)
                    stoppingPlayer.audio?.isMuted = true
                    stoppingPlayer.stop()
                    stoppingPlayer.media = nil
                    withExtendedLifetime(stoppingMedia) {}
                    DispatchQueue.main.async {
                        stoppingPlayer.drawable = nil
                        if let renderView {
                            Self.removeObserversRecursively(from: renderView)
                            renderView.removeFromSuperview()
                        }
                        withExtendedLifetime(stoppingPlayer) {}
                        bgTask.end()
                    }
                }
            } else if let renderView {
                Self.removeObserversRecursively(from: renderView)
                renderView.removeFromSuperview()
            }
        }

        private func failPlayback(revision: UUID, message: String, isEnded: Bool = false) {
            guard activeRevision == revision else { return }
            let detail = diagnosticSummary
            let logs = CameraVLCLogStore.shared.recentSummary()
            stopActivePlayback()
            onPlayback(revision, message, detail, logs, isEnded)
        }

        private var playbackFailure: String {
            if decodedFrames > 0 { return "已解码 \(decodedFrames) 帧，但画面输出失败。" }
            if receivedBytes > 0 { return "已收到 \(receivedBytes) 字节，但未解码出画面。" }
            return "内置播放器未收到视频数据。"
        }

        private var diagnosticSummary: String {
            let profile = currentSession?.profile == .rtspTCPHardware ? "TCP自动" : "TCP软解"
            return "\(profile) · 状态：\(Self.stateLabel(lastState)) · 轨道 \(trackCount) · 收包 \(receivedBytes) B · 解码 \(decodedFrames) 帧"
        }

        private static func stateLabel(_ state: VLCMediaPlayerState?) -> String {
            guard let state else { return "空闲" }
            switch state {
            case .stopped: return "已停止"
            case .opening: return "正在打开"
            case .buffering: return "缓冲中"
            case .ended: return "已结束"
            case .error: return "播放出错"
            case .playing: return "播放中"
            case .paused: return "已暂停"
            case .esAdded: return "已识别轨道"
            @unknown default: return "未知"
            }
        }

        nonisolated func mediaPlayerStateChanged(_ notification: Notification) {
            guard let changedPlayer = notification.object as? VLCMediaPlayer else { return }
            let playerID = ObjectIdentifier(changedPlayer)
            // Read `player.state` strictly on `activeQueue` guarded by `stopFlag` so teardown never AB-BA deadlocks main thread
            Task { @MainActor [weak self] in
                guard let self,
                      let revision = self.activeRevision,
                      let player = self.activePlayer,
                      let queue = self.activeQueue,
                      let flag = self.activeStopFlag,
                      !flag.isStopped,
                      ObjectIdentifier(player) == playerID else { return }
                queue.async { [weak self] in
                    guard !flag.isStopped else { return }
                    let state = player.state
                    Task { @MainActor [weak self] in
                        guard let self,
                              self.activeRevision == revision,
                              !flag.isStopped else { return }
                        self.lastState = state
                        switch state {
                        case .esAdded, .playing:
                            self.setMuted(self.desiredMuted)
                        case .error:
                            self.failPlayback(revision: revision, message: self.playbackFailure)
                        case .ended:
                            let endedMsg = (self.currentSession?.isLive == false)
                                ? "录像回放已结束，可拖动进度条或重新查询。"
                                : "视频流已结束，点击画面重新连接。"
                            self.failPlayback(revision: revision, message: endedMsg, isEnded: true)
                        case .stopped:
                            self.failPlayback(revision: revision, message: "播放已停止，请重新连接。")
                        default:
                            break
                        }
                    }
                }
            }
        }
    }
}

private struct CameraProbeHeaderView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject var progress: CameraReachabilityProgress
    let onlineCount: Int
    let offlineCount: Int
    let loadedCount: Int
    let visibleCount: Int
    let totalCount: Int?
    let onRetest: () -> Void

    @ViewBuilder
    private var statusSummaryView: some View {
        Group {
            if progress.isProbing && progress.totalProbeCount > 0 {
                Text("检测 \(progress.probedCount)/\(progress.totalProbeCount) · 在线 \(onlineCount) · 离线 \(offlineCount)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(C.sub)
            } else if onlineCount > 0 || offlineCount > 0 {
                HStack(spacing: 8) {
                    HStack(spacing: 4) {
                        Circle().fill(C.okGreen).frame(width: 6, height: 6)
                        Text("在线 \(onlineCount)")
                            .font(.caption.weight(.medium).monospacedDigit())
                            .foregroundStyle(C.bodyText)
                    }
                    HStack(spacing: 4) {
                        Circle().fill(C.mutedIcon).frame(width: 6, height: 6)
                        Text("离线 \(offlineCount)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(C.sub)
                    }
                }
            } else if let totalCount, totalCount > loadedCount {
                Text("已加载 \(loadedCount) / 共 \(totalCount) 路")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(C.sub)
            } else {
                Text("共 \(visibleCount) 路")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(C.sub)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.82)
    }

    @ViewBuilder
    private var retestButton: some View {
        if !progress.isProbing && loadedCount > 0 {
            Button(action: onRetest) {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 9.5, weight: .semibold))
                    Text("重测")
                        .font(.caption2.weight(.semibold))
                }
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(C.barAccent)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(C.barAccent.opacity(0.13), in: Capsule())
                .frame(minHeight: 38)
                .contentShape(Rectangle())
            }
            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
            .accessibilityLabel("重新检测在线状态")
        }
    }

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("监控点位")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(C.sub)
                        .lineLimit(1)
                    if progress.isProbing {
                        ProgressView()
                            .scaleEffect(0.62)
                            .frame(width: 14, height: 14)
                    }
                    Spacer(minLength: 4)
                    retestButton
                }
                statusSummaryView
            }
            .frame(minHeight: 38)
        } else {
            HStack(spacing: 6) {
                Text("监控点位")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(C.sub)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                if progress.isProbing {
                    ProgressView()
                        .scaleEffect(0.62)
                        .frame(width: 14, height: 14)
                }
                Spacer(minLength: 4)
                statusSummaryView
                retestButton
            }
            .frame(minHeight: 38)
        }
    }
}

private struct CameraShareSheet: UIViewControllerRepresentable {
    let image: UIImage

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [image], applicationActivities: nil)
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

private struct CameraSlotFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next.width > 1 && next.height > 1 { value = next }
    }
}

private extension View {
    @ViewBuilder
    func hideSystemIndicatorsIfNeeded(_ hidden: Bool) -> some View {
        if #available(iOS 16.0, *) {
            self.persistentSystemOverlays(hidden ? .hidden : .automatic)
        } else {
            self
        }
    }
}

// MARK: - 掌上中控室：2×2 四路监控同屏墙（海康互联 / 萤石云级旗舰体验）

private enum QuadSlotStatus: Equatable {
    case empty
    case connecting
    case playing(resolution: String, bitrate: String)
    case failed(String)

    var isPlaying: Bool {
        if case .playing = self { return true }
        return false
    }
}

/// Per-tile isolated observable state so 3.5s bitrate refreshes & 120Hz pinch-zoom badges
/// ONLY re-render that single tile's micro HUD and NEVER redraw `QuadCameraWallScreen` or sibling VLC views.
@MainActor
private final class QuadSlotTileModel: ObservableObject {
    @Published var status: QuadSlotStatus = .empty
    @Published var zoomScale: CGFloat = 1.0
    var resetZoomHandler: (() -> Void)?
    var cycleZoomHandler: (() -> Void)?
}

private struct QuadCameraWallScreen: View {
    private struct SlotPickerTarget: Identifiable {
        let id: Int
    }

    let unitID: String
    let cameras: [GenericRow]
    let onOpenDetail: (GenericRow) -> Void
    let onClose: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var reachability: CameraReachabilityStore { CameraReachabilityStore.shared }
    @State private var audioToken = UUID()
    @State private var hasInitialized = false
    @State private var orderedCatalog: [GenericRow] = []
    @State private var slots: [GenericRow?] = [nil, nil, nil, nil]
    @State private var playingFlags: [Bool] = [false, false, false, false]
    @State private var slotRevisions: [UUID] = [UUID(), UUID(), UUID(), UUID()]
    @State private var slotStaggerEnabled: [Bool] = [true, true, true, true]
    @State private var slotAllowOfflineProbe: [Bool] = [false, false, false, false]
    @State private var slotZoomedFlags: [Bool] = [false, false, false, false]
    @State private var zoomCycleTokens: [Int] = [0, 0, 0, 0]
    @State private var pageIndex: Int = 0
    @State private var selectedSlot = 0
    @State private var expandedSlot: Int? = nil
    @State private var unmutedSlot: Int? = nil
    @State private var isLandscape = true
    @State private var latestWindowLandscape = false
    @State private var isRotating = true
    @State private var pendingInitialLandscape = true
    @State private var rotateGuardTask: Task<Void, Never>?
    @State private var closeFailsafeTask: Task<Void, Never>?
    @State private var pendingCloseAction: (() -> Void)? = nil
    @State private var closeSettleTask: Task<Void, Never>? = nil
    @State private var showHUD = true
    @State private var hudHideTask: Task<Void, Never>?
    @State private var fillStretch = true
    @State private var wallDismissing = false
    @State private var pickingSlot: Int? = nil
    @State private var pickerQuery = ""

    private var orderedCameras: [GenericRow] {
        orderedCatalog.isEmpty ? cameras : orderedCatalog
    }

    private var pageCount: Int {
        max(1, (orderedCameras.count + 3) / 4)
    }

    private var pageRangeLabel: String {
        let total = orderedCameras.count
        guard total > 0 else { return "0/0" }
        let start = min(total, pageIndex * 4 + 1)
        let end = min(total, (pageIndex + 1) * 4)
        return "\(start)-\(end)/\(total)"
    }

    private var onlineCount: Int {
        playingFlags.filter { $0 }.count
    }

    private var activeSlotCount: Int {
        slots.compactMap { $0 }.count
    }

    private var filteredPickerCameras: [GenericRow] {
        let q = pickerQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty { return orderedCameras }
        return orderedCameras.filter { $0.title.localizedCaseInsensitiveContains(q) }
    }

    private func slotNumberForCamera(_ camera: GenericRow) -> Int? {
        for i in 0..<4 {
            if slots[i]?.id == camera.id { return i + 1 }
        }
        return nil
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            GeometryReader { safeGeo in
                let insets = safeGeo.safeAreaInsets
                let fullW = max(1, safeGeo.size.width + insets.leading + insets.trailing)
                let fullH = max(1, safeGeo.size.height + insets.top + insets.bottom)
                let fullCenterX = (safeGeo.size.width + insets.trailing - insets.leading) * 0.5
                let fullCenterY = (safeGeo.size.height + insets.bottom - insets.top) * 0.5
                let isWindowLandscape = fullW > fullH
                // True system landscape: Home Indicator lives natively at the bottom edge so 1 upward swipe exits cleanly.
                let landSafeInsets = EdgeInsets(
                    top: max(6, insets.top),
                    leading: max(12, insets.leading),
                    bottom: max(14, insets.bottom),
                    trailing: max(12, insets.trailing)
                )
                let portraitHeaderH: CGFloat = 46
                let portraitGridW = max(1, safeGeo.size.width)
                let portraitGridH = max(180, min(floor(safeGeo.size.height * 0.44), floor(portraitGridW * 9.0 / 16.0)))
                let wideLayout = isWindowLandscape
                let stageW = wideLayout ? fullW : portraitGridW
                let stageH = wideLayout ? fullH : portraitGridH
                let stageCenterX = wideLayout ? fullCenterX : (portraitGridW * 0.5)
                let stageCenterY = wideLayout ? fullCenterY : (portraitHeaderH + portraitGridH * 0.5)
                let showPortraitChrome = !wideLayout && !isRotating && !pendingInitialLandscape && !(wallDismissing && pendingCloseAction != nil)

                ZStack(alignment: .topLeading) {
                    if showPortraitChrome {
                        portraitHeaderBar
                            .frame(width: safeGeo.size.width, height: portraitHeaderH)

                        portraitControlDeck
                            .frame(
                                width: safeGeo.size.width,
                                height: max(0, safeGeo.size.height - portraitHeaderH - portraitGridH),
                                alignment: .top
                            )
                            .offset(y: portraitHeaderH + portraitGridH)
                    }

                    // Single stably-mounted 4-tile canvas in native system landscape/portrait (zero stream reconnect!).
                    ZStack {
                        quadGridCanvas(
                            width: stageW,
                            height: stageH,
                            wideLayout: wideLayout,
                            safeInsets: wideLayout ? landSafeInsets : EdgeInsets()
                        )
                        .frame(width: stageW, height: stageH)
                        .ignoresSafeArea(.keyboard)

                        if wideLayout && showHUD && !isRotating && pickingSlot == nil && !wallDismissing {
                            landscapeFloatingHUD(availableWidth: max(1, stageW - landSafeInsets.leading - landSafeInsets.trailing))
                                .padding(.leading, landSafeInsets.leading)
                                .padding(.trailing, landSafeInsets.trailing)
                                .padding(.bottom, max(20, landSafeInsets.bottom + 6))
                                .frame(width: stageW, height: stageH, alignment: .bottom)
                                .zIndex(25)
                                .transition(.opacity)
                        }

                        if wideLayout && !wallDismissing, let slotIdx = pickingSlot {
                            landscapeCameraPickerOverlay(for: slotIdx, safeInsets: landSafeInsets)
                                .frame(width: stageW, height: stageH)
                                .transition(.opacity)
                                .zIndex(30)
                        }
                    }
                    .frame(width: stageW, height: stageH)
                    .position(x: stageCenterX, y: stageCenterY)
                    .opacity(pendingInitialLandscape ? 0 : 1)
                    .allowsHitTesting(!pendingInitialLandscape && !isRotating && !wallDismissing)
                }
                .frame(width: safeGeo.size.width, height: safeGeo.size.height, alignment: .topLeading)
                .onAppear {
                    latestWindowLandscape = isWindowLandscape
                    isLandscape = isWindowLandscape
                    if isWindowLandscape {
                        pendingInitialLandscape = false
                        if isRotating {
                            rotateGuardTask?.cancel()
                            isRotating = false
                        }
                    }
                }
                .onChange(of: isWindowLandscape) { landscape in
                    latestWindowLandscape = landscape
                    if isLandscape != landscape { isLandscape = landscape }
                    if landscape && pendingInitialLandscape {
                        pendingInitialLandscape = false
                    }
                    if !landscape, let action = pendingCloseAction {
                        pendingCloseAction = nil
                        closeFailsafeTask?.cancel()
                        closeFailsafeTask = nil
                        closeSettleTask?.cancel()
                        // 给系统横转竖动画留足 220ms 稳态时间，避免下方监控目录页短暂横着闪现
                        closeSettleTask = Task { @MainActor in
                            do { try await Task.sleep(nanoseconds: 220_000_000) } catch { return }
                            action()
                        }
                        return
                    }
                    if isRotating && !wallDismissing {
                        rotateGuardTask?.cancel()
                        rotateGuardTask = Task { @MainActor in
                            do { try await Task.sleep(nanoseconds: 80_000_000) } catch { return }
                            pendingInitialLandscape = false
                            withAnimation(.easeOut(duration: 0.12)) {
                                isRotating = false
                            }
                            scheduleHUDHideIfNeeded()
                        }
                    }
                }
            }
        }
        .ignoresSafeArea(.keyboard)
        .preferredColorScheme(.dark)
        .statusBarHidden(latestWindowLandscape || pendingInitialLandscape)
        .hideSystemIndicatorsIfNeeded(latestWindowLandscape && !showHUD)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification).receive(on: DispatchQueue.main)) { _ in
            // 2–3GB iOS 15 旧机内存告警时自动降载为当前焦点单路并清理监控内存缓存，避免被 Jetsam 闪退
            pickingSlot = nil
            pickerQuery = ""
            if expandedSlot == nil {
                if let target = (slots.indices.contains(selectedSlot) && slots[selectedSlot] != nil)
                    ? selectedSlot
                    : slots.firstIndex(where: { $0 != nil }) {
                    selectedSlot = target
                    expandedSlot = target
                }
            }
            CameraThumbnailCache.shared.clearMemoryOnly()
            CameraLiveURLPrefetcher.shared.clear()
            VideoCatalogScreen.clearMemoryCaches()
        }
        .onAppear {
            ProMotion120Hz.shared.boost(duration: 0.9)
            CameraAudioSessionCoordinator.shared.beginVideoSession(token: audioToken)
            CameraStreamPlayer.prewarm()
            FloatingCameraPIPManager.shared.dismiss()
            CameraReachabilityStore.shared.pauseProbing()
            CameraVLCLogStore.shared.setCapturing(false)
            if !hasInitialized {
                hasInitialized = true
                initializeSlots()
            }
            if AppOrientationDelegate.isAnySceneLandscape {
                latestWindowLandscape = true
                isLandscape = true
            }
            if !latestWindowLandscape {
                isRotating = true
                pendingInitialLandscape = true
                rotateGuardTask?.cancel()
                rotateGuardTask = Task { @MainActor in
                    // 等待 fullScreenCover 呈现动画稳态后再切横屏，并将兜底超时拉长至 900ms 覆盖 320/640ms 几何重试窗口
                    do { try await Task.sleep(nanoseconds: 140_000_000) } catch { return }
                    guard !wallDismissing else { return }
                    if !latestWindowLandscape {
                        AppOrientationDelegate.enterLandscape()
                    }
                    do { try await Task.sleep(nanoseconds: 900_000_000) } catch { return }
                    guard !wallDismissing else { return }
                    isLandscape = latestWindowLandscape
                    if !latestWindowLandscape && AppOrientationDelegate.orientationMask != .portrait {
                        AppOrientationDelegate.returnToPortrait()
                    }
                    pendingInitialLandscape = false
                    withAnimation(.easeOut(duration: 0.16)) { isRotating = false }
                    scheduleHUDHideIfNeeded()
                }
            } else {
                pendingInitialLandscape = false
                isRotating = false
                scheduleHUDHideIfNeeded()
            }
        }
        .onDisappear {
            hudHideTask?.cancel()
            rotateGuardTask?.cancel()
            closeFailsafeTask?.cancel()
            closeSettleTask?.cancel()
            closeSettleTask = nil
            pendingCloseAction = nil
            wallDismissing = true
            UIApplication.shared.isIdleTimerDisabled = false
            QuadWallStopRegistry.shared.stopAllImmediately()
            CameraAudioSessionCoordinator.shared.endVideoSession(token: audioToken)
            CameraAudioSessionCoordinator.shared.unregister(token: audioToken)
            AppOrientationDelegate.returnToPortrait()
        }
        .onChange(of: onlineCount > 0) { anyPlaying in
            UIApplication.shared.isIdleTimerDisabled = anyPlaying && !wallDismissing && scenePhase == .active
            syncQuadAudioSession()
        }
        .onChange(of: unmutedSlot) { _ in
            syncQuadAudioSession()
        }
        .onChange(of: expandedSlot) { _ in
            syncQuadAudioSession()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification).receive(on: DispatchQueue.main)) { _ in
            // Synchronously tear down all active quad VLC/OpenGL renderers on background entry to prevent
            // `gpus_ReturnNotPermittedKillClient` crashes on iOS 15–18.
            playingFlags = [false, false, false, false]
            UIApplication.shared.isIdleTimerDisabled = false
            QuadWallStopRegistry.shared.stopAllImmediately()
            syncQuadAudioSession()
        }
        .onChange(of: scenePhase) { phase in
            if phase != .active {
                if phase == .background {
                    playingFlags = [false, false, false, false]
                    QuadWallStopRegistry.shared.stopAllImmediately()
                }
                UIApplication.shared.isIdleTimerDisabled = false
            }
            syncQuadAudioSession()
        }
        .onReceive(NotificationCenter.default.publisher(for: .cameraAudioRouteDisconnected)) { _ in
            if unmutedSlot != nil {
                unmutedSlot = nil
                syncQuadAudioSession()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .cameraAudioInterruptionBegan)) { _ in
            if unmutedSlot != nil {
                unmutedSlot = nil
                syncQuadAudioSession()
            }
        }
        .onChange(of: pickingSlot != nil) { isPicking in
            if isPicking {
                hudHideTask?.cancel()
            } else {
                scheduleHUDHideIfNeeded()
            }
        }
        .sheet(item: Binding<SlotPickerTarget?>(
            get: { (!latestWindowLandscape && !wallDismissing && !pendingInitialLandscape && !isRotating) ? pickingSlot.map(SlotPickerTarget.init(id:)) : nil },
            set: { if $0 == nil { pickingSlot = nil; pickerQuery = "" } }
        )) { target in
            cameraPickerSheet(for: target.id)
                .preferredColorScheme(.dark)
        }
    }

    private func quadGridCanvas(width: CGFloat, height: CGFloat, wideLayout: Bool, safeInsets: EdgeInsets) -> some View {
        let gap: CGFloat = wideLayout ? 1.5 : 2
        let leftW = max(1, floor((width - gap) / 2))
        let rightW = max(1, width - leftW - gap)
        let topH = max(1, floor((height - gap) / 2))
        let bottomH = max(1, height - topH - gap)

        return ZStack(alignment: .topLeading) {
            Color.black

            ForEach(0..<4, id: \.self) { index in
                let isExpanded = expandedSlot == index
                let hiddenByExpand = expandedSlot != nil && !isExpanded
                let col = index % 2
                let row = index / 2
                let tileW = isExpanded ? width : (col == 0 ? leftW : rightW)
                let tileH = isExpanded ? height : (row == 0 ? topH : bottomH)
                let originX = isExpanded ? 0 : (col == 0 ? 0 : leftW + gap)
                let originY = isExpanded ? 0 : (row == 0 ? 0 : topH + gap)

                QuadSlotTileView(
                    index: index,
                    camera: slots[index],
                    revision: slotRevisions[index],
                    staggered: slotStaggerEnabled[index],
                    allowOfflineProbe: slotAllowOfflineProbe[index],
                    zoomCycleToken: zoomCycleTokens[index],
                    // 退场旋转期间保持画面定格不提前黑屏；仅在后台、空槽或单路放大隐藏时暂停，真正退出由 onDisappear 后台释放
                    shouldPlay: scenePhase != .background && slots[index] != nil && !hiddenByExpand,
                    isDismissing: wallDismissing,
                    isFocused: selectedSlot == index,
                    isExpanded: isExpanded,
                    isUnmuted: !wallDismissing && unmutedSlot == index && !hiddenByExpand && scenePhase == .active,
                    fillStretch: fillStretch,
                    showControls: (!wideLayout || showHUD) && !isRotating && !wallDismissing,
                    wideLayout: wideLayout,
                    safeInsets: safeInsets,
                    onPlayingChanged: { isPlaying in
                        if playingFlags.indices.contains(index), playingFlags[index] != isPlaying {
                            playingFlags[index] = isPlaying
                        }
                    },
                    onZoomActiveChanged: { zoomed in
                        if slotZoomedFlags.indices.contains(index), slotZoomedFlags[index] != zoomed {
                            slotZoomedFlags[index] = zoomed
                        }
                    },
                    onSingleTap: {
                        handleTileSingleTap(index: index, wideLayout: wideLayout)
                    },
                    onDoubleTap: {
                        handleTileDoubleTap(index: index)
                    },
                    onToggleMute: {
                        Haptics.selection()
                        unmutedSlot = (unmutedSlot == index) ? nil : index
                        scheduleHUDHideIfNeeded()
                    },
                    onPickCamera: {
                        guard !pendingInitialLandscape && !isRotating && !wallDismissing else { return }
                        Haptics.selection()
                        selectedSlot = index
                        withAnimation(.easeOut(duration: 0.18)) {
                            pickingSlot = index
                        }
                    },
                    onToggleExpand: {
                        Haptics.selection()
                        let collapsing = (expandedSlot == index)
                        if collapsing {
                            slotStaggerEnabled = [false, false, false, false]
                        }
                        withAnimation(.easeInOut(duration: 0.20)) {
                            expandedSlot = collapsing ? nil : index
                        }
                        scheduleHUDHideIfNeeded()
                    },
                    onRetry: {
                        Haptics.selection()
                        slotStaggerEnabled[index] = false
                        slotAllowOfflineProbe[index] = true
                        slotRevisions[index] = UUID()
                    },
                    onOpenDetail: { cam in
                        openCameraDetail(cam)
                    }
                )
                .id(index)
                .frame(width: tileW, height: tileH)
                .offset(x: originX, y: originY)
                .opacity(hiddenByExpand ? 0 : 1)
                .allowsHitTesting(!hiddenByExpand)
                .accessibilityHidden(hiddenByExpand)
                .zIndex(isExpanded ? 10 : 1)
            }
        }
        .clipped()
    }

    // MARK: 横屏底部居中自动隐藏悬浮液态玻璃控制坞（绝不遮挡顶排镜头标题与右上角海康时钟）

    private func landscapeFloatingHUD(availableWidth: CGFloat) -> some View {
        let compact = availableWidth < 760
        let hPad: CGFloat = compact ? 10 : 13
        let fontSz: CGFloat = compact ? 12.5 : 13.5
        let barH: CGFloat = compact ? 40 : 42
        return HStack(spacing: compact ? 5 : 6) {
            // 将「退出」按钮钉在 ScrollView 之外，避免 UIScrollView 水平拖拽识别器吞掉点击导致需要点多次才能退出
            Button {
                Haptics.light()
                closeWall()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "xmark")
                        .font(.system(size: fontSz, weight: .bold))
                    Text("退出")
                        .font(.system(size: fontSz, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, hPad + 2)
                .frame(minHeight: barH)
                .liquidGlassMedia(in: Capsule(), tint: Color.black.opacity(0.42), interactive: true, fallbackFill: Color.black.opacity(0.68))
                .frame(minHeight: 44)
                .contentShape(Capsule())
            }
            .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
            .accessibilityLabel("退出四分屏")

            ScrollView(.horizontal, showsIndicators: false) {
                AdaptiveGlassContainer(spacing: compact ? 5 : 6) {
                    HStack(spacing: compact ? 5 : 6) {

                HStack(spacing: 5) {
                    Image(systemName: onlineCount > 0 ? "checkmark.circle.fill" : "clock.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(onlineCount > 0 ? Color(hex: 0x34D399) : Color.orange)
                    Text("\(onlineCount)/\(max(1, activeSlotCount)) 在线")
                        .font(.system(size: compact ? 11.5 : 12.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, compact ? 8 : 10)
                .frame(height: barH)
                .liquidGlassMedia(in: Capsule(), tint: Color.black.opacity(0.36), interactive: false, fallbackFill: Color.black.opacity(0.58))

                if pageCount > 1 {
                    HStack(spacing: 2) {
                        Button {
                            stepPage(by: -1)
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 12.5, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: compact ? 30 : 34, height: barH)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.88))
                        .accessibilityLabel("上一组四路")

                        Text(pageRangeLabel)
                            .font(.system(size: compact ? 11 : 12, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.92))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)

                        Button {
                            stepPage(by: 1)
                        } label: {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12.5, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: compact ? 30 : 34, height: barH)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.88))
                        .accessibilityLabel("下一组四路")
                    }
                    .padding(.horizontal, 4)
                    .frame(height: barH)
                    .liquidGlassMedia(in: Capsule(), tint: Color.black.opacity(0.38), interactive: false, fallbackFill: Color.black.opacity(0.60))
                }

                if let expanded = expandedSlot, let cam = slots[expanded] {
                    Button {
                        openCameraDetail(cam)
                    } label: {
                        Label(compact ? "回放" : "回放/详情", systemImage: "clock.arrow.circlepath")
                            .font(.system(size: compact ? 11.5 : 12.5, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(.white)
                            .padding(.horizontal, hPad)
                            .frame(minHeight: barH)
                            .liquidGlassMedia(in: Capsule(), tint: C.bar.opacity(0.55), interactive: true, fallbackFill: C.bar.opacity(0.78))
                            .frame(minHeight: 44)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
                }

                Button {
                    Haptics.selection()
                    fillStretch.toggle()
                    scheduleHUDHideIfNeeded()
                } label: {
                    Text(fillStretch ? "铺满" : "原比例")
                        .font(.system(size: fontSz, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(.white)
                        .padding(.horizontal, hPad)
                        .frame(minHeight: barH)
                        .liquidGlassMedia(in: Capsule(), tint: fillStretch ? C.bar.opacity(0.52) : Color.black.opacity(0.38), interactive: true, fallbackFill: fillStretch ? C.bar.opacity(0.76) : Color.black.opacity(0.60))
                        .frame(minHeight: 44)
                        .contentShape(Capsule())
                }
                .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))

                Button {
                    Haptics.selection()
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                        pickingSlot = expandedSlot ?? selectedSlot
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: compact ? 12 : 12.5, weight: .semibold))
                        if !compact {
                            Text("换镜头")
                                .font(.system(size: fontSz, weight: .semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, compact ? 10 : 11)
                    .frame(minHeight: barH)
                    .liquidGlassMedia(in: Capsule(), tint: Color.black.opacity(0.38), interactive: true, fallbackFill: Color.black.opacity(0.60))
                    .frame(minHeight: 44)
                    .contentShape(Capsule())
                }
                .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
                .accessibilityLabel("更换镜头")

                Button {
                    Haptics.selection()
                    refreshAllSlots()
                    scheduleHUDHideIfNeeded()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: barH, height: barH)
                        .liquidGlassMedia(in: Circle(), tint: Color.black.opacity(0.38), interactive: true, fallbackFill: Color.black.opacity(0.60))
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.92))
                .accessibilityLabel("刷新全部镜头")

                Button {
                    Haptics.selection()
                    toggleOrientation()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "rectangle.portrait")
                            .font(.system(size: fontSz, weight: .semibold))
                        if !compact {
                            Text("竖屏")
                                .font(.system(size: fontSz, weight: .semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, compact ? 10 : 11)
                    .frame(minHeight: barH)
                    .liquidGlassMedia(in: Capsule(), tint: Color.black.opacity(0.38), interactive: true, fallbackFill: Color.black.opacity(0.60))
                    .frame(minHeight: 44)
                    .contentShape(Capsule())
                }
                .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
                .accessibilityLabel("切换为竖屏")
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 4)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 8)
        // 吸收控制坞缝隙与边缘的误触，绝不穿透到底层画面导致「点退出却隐藏控制栏」
        .background(
            Color.black.opacity(0.001)
                .contentShape(Capsule())
                .onTapGesture {
                    scheduleHUDHideIfNeeded()
                }
        )
        .dynamicTypeSize(...DynamicTypeSize.large)
        .frame(maxWidth: .infinity, alignment: .center)
    }

    // MARK: 竖屏海康互联风格专业控制台（标准比例四分屏 + 快捷切镜/分页/缩放操作台）

    private var portraitHeaderBar: some View {
        HStack(spacing: 8) {
            Button {
                closeWall()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                        .font(.caption.weight(.bold))
                    Text("退出")
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.12), in: Capsule())
            }
            .buttonStyle(.plain)

            HStack(spacing: 5) {
                Image(systemName: onlineCount > 0 ? "checkmark.circle.fill" : "clock.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(onlineCount > 0 ? Color(hex: 0x34D399) : Color.orange)
                Text("监控墙 · \(onlineCount)/\(max(1, activeSlotCount)) 在线")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
            }

            Spacer(minLength: 4)

            Button {
                Haptics.selection()
                toggleOrientation()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "rectangle")
                        .font(.caption.weight(.semibold))
                    Text("横屏满屏")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(C.bar, in: Capsule())
            }
            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
        }
        .padding(.horizontal, 12)
        .background(Color(hex: 0x0B0D11).ignoresSafeArea(edges: .top))
    }

    private var portraitControlDeck: some View {
        let activeIdx = expandedSlot ?? selectedSlot
        let activeCam = slots.indices.contains(activeIdx) ? slots[activeIdx] : nil
        let activeUnmuted = activeCam != nil && unmutedSlot == activeIdx
        let activeZoomed = activeCam != nil && slotZoomedFlags.indices.contains(activeIdx) && slotZoomedFlags[activeIdx]

        return VStack(spacing: 0) {
            // Selected channel info bar
            HStack(spacing: 8) {
                Text("画面 \(activeIdx + 1)")
                    .font(.caption2.weight(.bold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(C.bar, in: Capsule())

                Text(activeCam?.title ?? "未配置镜头")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if let activeCam {
                    Button {
                        openCameraDetail(activeCam)
                    } label: {
                        Label("回放 / 详情", systemImage: "clock.arrow.circlepath")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.white.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 10)

            // Quick action toolbar
            HStack(spacing: 8) {
                deckActionButton(
                    icon: activeUnmuted ? "speaker.wave.2.fill" : "speaker.slash.fill",
                    title: activeUnmuted ? "声音开" : "静音",
                    active: activeUnmuted,
                    disabled: activeCam == nil
                ) {
                    guard activeCam != nil else { return }
                    Haptics.selection()
                    unmutedSlot = activeUnmuted ? nil : activeIdx
                }

                deckActionButton(
                    icon: expandedSlot == activeIdx ? "square.grid.2x2" : "arrow.up.left.and.arrow.down.right",
                    title: expandedSlot == activeIdx ? "四分屏" : "放大单看",
                    active: expandedSlot == activeIdx,
                    disabled: activeCam == nil
                ) {
                    guard activeCam != nil else { return }
                    Haptics.selection()
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.20)) {
                        expandedSlot = (expandedSlot == activeIdx) ? nil : activeIdx
                    }
                }

                deckActionButton(
                    icon: activeZoomed ? "minus.magnifyingglass" : "plus.magnifyingglass",
                    title: activeZoomed ? "缩放中" : "画面缩放",
                    active: activeZoomed,
                    disabled: activeCam == nil
                ) {
                    guard activeCam != nil else { return }
                    Haptics.selection()
                    zoomCycleTokens[activeIdx] &+= 1
                }

                deckActionButton(
                    icon: fillStretch ? "rectangle.arrowtriangle.2.outward" : "aspectratio",
                    title: fillStretch ? "铺满" : "原比例",
                    active: fillStretch
                ) {
                    Haptics.selection()
                    fillStretch.toggle()
                }

                deckActionButton(
                    icon: "arrow.clockwise",
                    title: "刷新",
                    active: false
                ) {
                    Haptics.selection()
                    refreshAllSlots()
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)

            // Group pagination + quick tip
            HStack(spacing: 8) {
                Text("双击单看 · 双指放大画面")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.52))
                    .lineLimit(1)
                    .minimumScaleFactor(0.80)
                Spacer(minLength: 4)
                if pageCount > 1 {
                    HStack(spacing: 6) {
                        Button {
                            stepPage(by: -1)
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.white)
                                .frame(width: 32, height: 32)
                                .background(Color.white.opacity(0.12), in: Circle())
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("上一组四路")

                        Text("第 \(pageIndex + 1)/\(pageCount) 组 (\(pageRangeLabel))")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.86))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)

                        Button {
                            stepPage(by: 1)
                        } label: {
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.white)
                                .frame(width: 32, height: 32)
                                .background(Color.white.opacity(0.12), in: Circle())
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("下一组四路")
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 8)

            Divider().overlay(Color.white.opacity(0.08))

            // 1-Tap camera assignment list (online first, offline at bottom)
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(orderedCameras) { cam in
                        let onlineState = reachability.effectiveOnlineState(for: cam)
                        let assignedSlot = slotNumberForCamera(cam)
                        Button {
                            assign(camera: cam, to: activeIdx)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: onlineState == true ? "checkmark.circle.fill" : (onlineState == false ? "wifi.slash" : "questionmark.circle"))
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(onlineState == true ? Color(hex: 0x34D399) : (onlineState == false ? Color.white.opacity(0.45) : Color.orange))
                                Text(cam.title)
                                    .font(.subheadline.weight(assignedSlot != nil ? .semibold : .regular))
                                    .foregroundStyle(onlineState == false ? .white.opacity(0.5) : .white)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                if let assignedSlot {
                                    Text("画面 \(assignedSlot)")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(C.bar.opacity(0.85), in: Capsule())
                                } else if onlineState == false {
                                    Text("离线")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.white.opacity(0.55))
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2.5)
                                        .background(Color.white.opacity(0.10), in: Capsule())
                                } else {
                                    Text("切入画面 \(activeIdx + 1)")
                                        .font(.caption2)
                                        .foregroundStyle(.white.opacity(0.48))
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background(
                                assignedSlot == (activeIdx + 1) ? C.barAccent.opacity(0.22) : Color.white.opacity(0.06),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(
                                        assignedSlot == (activeIdx + 1) ? C.barAccent.opacity(0.78) : Color.clear,
                                        lineWidth: 0.9
                                    )
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
        }
        .background(Color(hex: 0x0E1015).ignoresSafeArea(edges: .bottom))
    }

    private func deckActionButton(icon: String, title: String, active: Bool, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                Text(title)
                    .font(.system(size: 10.5, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(active ? C.bar.opacity(0.85) : Color.white.opacity(0.10),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .opacity(disabled ? 0.38 : 1.0)
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.95))
        .disabled(disabled)
    }

    private func syncQuadAudioSession() {
        let hasActiveAudio = !wallDismissing && unmutedSlot != nil && (expandedSlot == nil || expandedSlot == unmutedSlot)
        let shouldHold = scenePhase == .active && onlineCount > 0
        if shouldHold {
            CameraAudioSessionCoordinator.shared.register(token: audioToken, wantsAudio: hasActiveAudio)
        } else {
            CameraAudioSessionCoordinator.shared.unregister(token: audioToken)
        }
    }

    // MARK: Actions & Lifecycle

    private func handleTileSingleTap(index: Int, wideLayout: Bool) {
        let wasDifferent = (selectedSlot != index)
        if wasDifferent {
            Haptics.selection()
            selectedSlot = index
        }
        if wideLayout {
            if wasDifferent && showHUD {
                scheduleHUDHideIfNeeded()
                return
            }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                showHUD.toggle()
            }
            if showHUD {
                scheduleHUDHideIfNeeded()
            } else {
                hudHideTask?.cancel()
            }
        }
    }

    private func handleTileDoubleTap(index: Int) {
        guard slots.indices.contains(index), slots[index] != nil else { return }
        Haptics.selection()
        selectedSlot = index
        let collapsing = (expandedSlot == index)
        if collapsing {
            slotStaggerEnabled = [false, false, false, false]
        }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.20)) {
            expandedSlot = collapsing ? nil : index
        }
        scheduleHUDHideIfNeeded()
    }

    private func scheduleHUDHideIfNeeded() {
        hudHideTask?.cancel()
        guard !UIAccessibility.isVoiceOverRunning else { return }
        guard latestWindowLandscape, pickingSlot == nil, !wallDismissing else { return }
        hudHideTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 4_000_000_000) } catch { return }
            guard latestWindowLandscape, pickingSlot == nil, !wallDismissing else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
                showHUD = false
            }
        }
    }

    private func stepPage(by delta: Int) {
        guard pageCount > 1 else { return }
        Haptics.selection()
        pageIndex = (pageIndex + delta + pageCount) % pageCount
        expandedSlot = nil
        unmutedSlot = nil
        let start = pageIndex * 4
        let slice = Array(orderedCameras.dropFirst(start).prefix(4))
        var next: [GenericRow?] = [nil, nil, nil, nil]
        for (i, cam) in slice.enumerated() {
            next[i] = cam
        }
        slots = next
        if !slots.indices.contains(selectedSlot) || slots[selectedSlot] == nil {
            selectedSlot = slots.firstIndex(where: { $0 != nil }) ?? 0
        }
        playingFlags = [false, false, false, false]
        slotZoomedFlags = [false, false, false, false]
        slotStaggerEnabled = [true, true, true, true]
        slotAllowOfflineProbe = [false, false, false, false]
        for i in 0..<4 { slotRevisions[i] = UUID() }
        persistSlots()
        scheduleHUDHideIfNeeded()
    }

    private func landscapeCameraPickerOverlay(for slotIndex: Int, safeInsets: EdgeInsets) -> some View {
        ZStack(alignment: .trailing) {
            Color.black.opacity(0.45)
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                        pickingSlot = nil
                        pickerQuery = ""
                    }
                }

            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text("选择画面 \(slotIndex + 1) 镜头")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Spacer()
                    Button {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                            pickingSlot = nil
                            pickerQuery = ""
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white.opacity(0.85))
                            .frame(width: 28, height: 28)
                            .background(Color.white.opacity(0.14), in: Circle())
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭选镜面板")
                }
                .padding(.horizontal, 14)
                .padding(.top, max(8, safeInsets.top))
                .padding(.bottom, 8)

                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.6))
                    TextField("搜索摄像头", text: $pickerQuery)
                        .font(.caption)
                        .foregroundStyle(.white)
                        .disableAutocorrection(true)
                    if !pickerQuery.isEmpty {
                        Button { pickerQuery = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.65))
                                .frame(width: 30, height: 30)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清除搜索")
                    }
                }
                .padding(.leading, 10)
                .padding(.trailing, pickerQuery.isEmpty ? 10 : 2)
                .frame(height: 32)
                .background(Color.white.opacity(0.12), in: Capsule())
                .padding(.horizontal, 12)
                .padding(.bottom, 8)

                Divider().overlay(Color.white.opacity(0.12))

                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(filteredPickerCameras) { cam in
                            let onlineState = reachability.effectiveOnlineState(for: cam)
                            let assigned = slotNumberForCamera(cam)
                            Button {
                                assign(camera: cam, to: slotIndex)
                                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                                    pickingSlot = nil
                                    pickerQuery = ""
                                }
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: onlineState == true ? "checkmark.circle.fill" : (onlineState == false ? "wifi.slash" : "questionmark.circle"))
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(onlineState == true ? Color(hex: 0x34D399) : (onlineState == false ? Color.white.opacity(0.45) : Color.orange))
                                    Text(cam.title)
                                        .font(.caption.weight(assigned != nil ? .semibold : .regular))
                                        .foregroundStyle(onlineState == false ? .white.opacity(0.48) : .white)
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                    if let assigned {
                                        Text("画面 \(assigned)")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background(C.bar.opacity(0.85), in: Capsule())
                                    } else if onlineState == false {
                                        Text("离线")
                                            .font(.caption2)
                                            .foregroundStyle(.white.opacity(0.5))
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 9)
                                .background(
                                    slots[slotIndex]?.id == cam.id ? C.bar.opacity(0.28) : Color.white.opacity(0.08),
                                    in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(10)
                    .padding(.bottom, max(8, safeInsets.bottom))
                }
                .dismissKeyboardOnDrag()
            }
            .padding(.trailing, safeInsets.trailing)
            .frame(maxWidth: 290 + safeInsets.trailing)
            .frame(maxHeight: .infinity)
            .darkVideoDrawerSurface(cornerRadius: 0, tintColor: .black, tintOpacity: 0.72, solidFallback: Color(hex: 0x10131A), showBorder: false)
            .accessibilityAddTraits(.isModal)
        }
    }

    private func cameraPickerSheet(for slotIndex: Int) -> some View {
        StackNavigation(lightStatusBar: false) {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("搜索摄像头", text: $pickerQuery)
                        .font(.subheadline)
                        .disableAutocorrection(true)
                    if !pickerQuery.isEmpty {
                        Button { pickerQuery = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                                .frame(width: 34, height: 38)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清除搜索")
                    }
                }
                .padding(.leading, 12)
                .padding(.trailing, pickerQuery.isEmpty ? 12 : 4)
                .frame(minHeight: 38)
                .adaptiveSearchField()
                .padding(12)

                if filteredPickerCameras.isEmpty {
                    EmptyHint(
                        text: pickerQuery.isEmpty ? "暂无可选摄像头" : "未找到匹配的摄像头",
                        systemImage: "video.slash"
                    )
                    Spacer(minLength: 0)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(filteredPickerCameras.enumerated()), id: \.element.id) { idx, cam in
                                let onlineState = reachability.effectiveOnlineState(for: cam)
                                let assigned = slotNumberForCamera(cam)
                                let isFav = CameraUserPreferences.isFavorite(cam)
                                VStack(spacing: 0) {
                                    Button {
                                        assign(camera: cam, to: slotIndex)
                                        pickingSlot = nil
                                        pickerQuery = ""
                                    } label: {
                                        HStack(spacing: 8) {
                                            if let onlineState {
                                                Image(systemName: onlineState ? "checkmark.circle.fill" : "wifi.slash")
                                                    .font(.system(size: 11, weight: .semibold))
                                                    .foregroundStyle(onlineState ? C.okGreen : C.sub)
                                            }
                                            Text(cam.title)
                                                .font(.subheadline)
                                                .foregroundStyle(onlineState == false ? .secondary : .primary)
                                                .multilineTextAlignment(.leading)
                                            if isFav {
                                                Image(systemName: "star.fill")
                                                    .font(.caption2)
                                                    .foregroundStyle(.orange)
                                            }
                                            Spacer(minLength: 4)
                                            if let assigned {
                                                Text("画面 \(assigned)")
                                                    .font(.caption2.weight(.semibold))
                                                    .lineLimit(1)
                                                    .fixedSize(horizontal: true, vertical: false)
                                                    .foregroundStyle(.white)
                                                    .padding(.horizontal, 7)
                                                    .padding(.vertical, 2)
                                                    .background(C.bar.opacity(0.85), in: Capsule())
                                            } else if let onlineState {
                                                Text(onlineState ? "在线" : "离线")
                                                    .font(.caption2.weight(.semibold))
                                                    .lineLimit(1)
                                                    .fixedSize(horizontal: true, vertical: false)
                                                    .foregroundStyle(onlineState ? C.okGreen : C.sub)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background((onlineState ? C.okGreen : C.sub).opacity(0.12), in: Capsule())
                                            }
                                            if slots[slotIndex]?.id == cam.id {
                                                Image(systemName: "checkmark").foregroundStyle(C.barAccent)
                                            }
                                        }
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 12)
                                        .frame(minHeight: 44)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)

                                    if idx + 1 < filteredPickerCameras.count {
                                        Divider().padding(.leading, 14)
                                    }
                                }
                            }
                        }
                        .elevatedCard(cornerRadius: 14, shadowOpacity: 0.03, shadowRadius: 4, shadowY: 1)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 16)
                    }
                    .dismissKeyboardOnDrag()
                }
            }
            .background(C.bg)
            .navigationTitle("选择画面 \(slotIndex + 1) 镜头")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { pickingSlot = nil; pickerQuery = "" }
                }
            }
        }
    }

    private func initializeSlots() {
        let online = cameras.filter { reachability.effectiveOnlineState(for: $0) == true }
        let unknown = cameras.filter { reachability.effectiveOnlineState(for: $0) == nil }
        let offline = cameras.filter { reachability.effectiveOnlineState(for: $0) == false }
        let list = online + unknown + offline
        orderedCatalog = list
        let savedKeys = CameraUserPreferences.quadWallKeys(unit: unitID)
        let byKey = Dictionary(list.map { (CameraUserPreferences.cameraKey($0), $0) }, uniquingKeysWith: { first, _ in first })
        var initial: [GenericRow] = []
        var usedIDs: Set<String> = []
        let hasEnoughOnline = list.filter { reachability.effectiveOnlineState(for: $0) != false }.count >= 4
        for k in savedKeys {
            if let hit = byKey[k],
               (!hasEnoughOnline || reachability.effectiveOnlineState(for: hit) != false),
               usedIDs.insert(hit.id).inserted {
                initial.append(hit)
            }
            if initial.count == 4 { break }
        }
        for cam in list where initial.count < 4 {
            if usedIDs.insert(cam.id).inserted {
                initial.append(cam)
            }
        }
        var padded: [GenericRow?] = [nil, nil, nil, nil]
        for (i, cam) in initial.prefix(4).enumerated() {
            padded[i] = cam
        }
        slots = padded
        playingFlags = [false, false, false, false]
        slotZoomedFlags = [false, false, false, false]
        slotStaggerEnabled = [true, true, true, true]
        slotAllowOfflineProbe = [false, false, false, false]
        pageIndex = 0
    }

    private func assign(camera: GenericRow, to slotIndex: Int) {
        guard slots.indices.contains(slotIndex) else { return }
        if slots[slotIndex]?.id == camera.id && playingFlags[slotIndex] {
            return
        }
        Haptics.selection()
        if let existingIdx = slots.firstIndex(where: { $0?.id == camera.id }), existingIdx != slotIndex {
            let previous = slots[slotIndex]
            slots[slotIndex] = camera
            slots[existingIdx] = previous
            if unmutedSlot == existingIdx {
                unmutedSlot = slotIndex
            } else if unmutedSlot == slotIndex {
                unmutedSlot = existingIdx
            }
            slotStaggerEnabled[slotIndex] = false
            slotStaggerEnabled[existingIdx] = false
            slotAllowOfflineProbe[slotIndex] = true
            slotAllowOfflineProbe[existingIdx] = true
            slotRevisions[slotIndex] = UUID()
            slotRevisions[existingIdx] = UUID()
        } else {
            if unmutedSlot == slotIndex { unmutedSlot = nil }
            slots[slotIndex] = camera
            slotStaggerEnabled[slotIndex] = false
            slotAllowOfflineProbe[slotIndex] = true
            slotRevisions[slotIndex] = UUID()
        }
        persistSlots()
    }

    private func persistSlots() {
        let keys = slots.compactMap { $0.map { CameraUserPreferences.cameraKey($0) } }
        CameraUserPreferences.saveQuadWallKeys(keys, unit: unitID)
    }

    private func refreshAllSlots() {
        // 智能刷新：若已有正常播放中的通道且仅部分通道卡在连接中/离线，只重连异常通道，绝不打断已出图画面
        let stalledIndices = (0..<4).filter { slots[$0] != nil && !playingFlags[$0] }
        let targetIndices = stalledIndices.isEmpty
            ? (0..<4).filter { slots[$0] != nil }
            : stalledIndices
        for (offset, i) in targetIndices.enumerated() {
            slotStaggerEnabled[i] = offset > 0
            slotAllowOfflineProbe[i] = true
            slotRevisions[i] = UUID()
        }
    }

    private func toggleOrientation() {
        ProMotion120Hz.shared.boost(duration: 0.9)
        hudHideTask?.cancel()
        rotateGuardTask?.cancel()
        pickingSlot = nil
        pickerQuery = ""
        isRotating = true
        let targetLandscape = !latestWindowLandscape
        showHUD = true
        if targetLandscape {
            AppOrientationDelegate.enterLandscape()
        } else {
            AppOrientationDelegate.returnToPortrait()
        }
        rotateGuardTask = Task { @MainActor in
            // 兜底窗口覆盖 AppOrientationDelegate 的 320ms/640ms 几何重试周期，避免提前打断正常旋转
            do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
            guard !wallDismissing else { return }
            // Always reflect real window geometry so portrait controls can NEVER soft-lock!
            isLandscape = latestWindowLandscape
            if (targetLandscape && !latestWindowLandscape) || (!targetLandscape && latestWindowLandscape) {
                AppOrientationDelegate.returnToPortrait()
            }
            pendingInitialLandscape = false
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                isRotating = false
            }
            scheduleHUDHideIfNeeded()
        }
    }

    private func performDismissWithPortraitSettle(_ action: @escaping () -> Void) {
        guard !wallDismissing else { return }
        hudHideTask?.cancel()
        rotateGuardTask?.cancel()
        closeFailsafeTask?.cancel()
        pickingSlot = nil
        pickerQuery = ""
        unmutedSlot = nil
        wallDismissing = true
        QuadWallStopRegistry.shared.muteAllImmediately()
        syncQuadAudioSession()
        isRotating = true
        UIApplication.shared.isIdleTimerDisabled = false
        // 仅当手机端窗口当前真实处于横屏时才等待竖屏几何动画就位；已在竖屏或分屏 iPad 上直接秒关
        let needsLandscapeSettle = (UIDevice.current.userInterfaceIdiom == .phone)
            && (latestWindowLandscape || AppOrientationDelegate.isAnySceneLandscape)
        if needsLandscapeSettle {
            pendingCloseAction = action
            AppOrientationDelegate.returnToPortrait()
            let settleMs: UInt64 = {
                if #available(iOS 16.0, *) { return 480 }
                return 620
            }()
            closeFailsafeTask = Task { @MainActor in
                do { try await Task.sleep(nanoseconds: settleMs * 1_000_000) } catch { return }
                if let pending = pendingCloseAction {
                    pendingCloseAction = nil
                    pending()
                }
            }
        } else {
            AppOrientationDelegate.returnToPortrait()
            action()
        }
    }

    private func openCameraDetail(_ camera: GenericRow) {
        // Immediately stop all 4 quad streams & prefetch target RTSP URL in parallel with portrait rotation
        CameraLiveURLPrefetcher.shared.cancelSpeculativePrefetches(except: Net.str(camera.raw, "cameraIndexCode"))
        CameraLiveURLPrefetcher.shared.prefetch(camera: camera, speculative: false)
        performDismissWithPortraitSettle {
            onOpenDetail(camera)
        }
    }

    private func closeWall() {
        performDismissWithPortraitSettle {
            onClose()
        }
    }
}

/// Isolated single quadrant tile with its own `@StateObject` telemetry & 120Hz pinch-to-zoom state.
private struct QuadSlotTileView: View {
    let index: Int
    let camera: GenericRow?
    let revision: UUID
    let staggered: Bool
    let allowOfflineProbe: Bool
    let zoomCycleToken: Int
    let shouldPlay: Bool
    let isDismissing: Bool
    let isFocused: Bool
    let isExpanded: Bool
    let isUnmuted: Bool
    let fillStretch: Bool
    let showControls: Bool
    let wideLayout: Bool
    let safeInsets: EdgeInsets
    let onPlayingChanged: (Bool) -> Void
    let onZoomActiveChanged: (Bool) -> Void
    let onSingleTap: () -> Void
    let onDoubleTap: () -> Void
    let onToggleMute: () -> Void
    let onPickCamera: () -> Void
    let onToggleExpand: () -> Void
    let onRetry: () -> Void
    let onOpenDetail: (GenericRow) -> Void

    @StateObject private var model = QuadSlotTileModel()

    var body: some View {
        ZStack {
            Color(hex: 0x0B0D11)

            if let camera {
                if !model.status.isPlaying, let thumb = CameraThumbnailCache.shared.cachedImage(for: camera) {
                    Color.clear
                        .overlay {
                            Image(uiImage: thumb)
                                .resizable()
                                .scaledToFill()
                                .blur(radius: 3)
                                .opacity(0.40)
                        }
                        .clipped()
                }

                QuadSlotPlayerContainer(
                    camera: camera,
                    slotIndex: index,
                    revision: revision,
                    staggered: staggered,
                    allowOfflineProbe: allowOfflineProbe,
                    shouldPlay: shouldPlay,
                    isDismissing: isDismissing,
                    muted: !isUnmuted,
                    fillStretch: fillStretch,
                    onStatusChanged: { next in
                        let wasPlaying = model.status.isPlaying
                        model.status = next
                        if wasPlaying != next.isPlaying {
                            onPlayingChanged(next.isPlaying)
                        }
                    },
                    onZoomChanged: { scale in
                        if abs(model.zoomScale - scale) > 0.02 {
                            model.zoomScale = scale
                        }
                        onZoomActiveChanged(scale > 1.05)
                    },
                    onBindZoomControls: { resetAction, cycleAction in
                        model.resetZoomHandler = resetAction
                        model.cycleZoomHandler = cycleAction
                    },
                    onSingleTap: onSingleTap,
                    onDoubleTap: onDoubleTap
                )
                .gesture(
                    TapGesture(count: 2)
                        .exclusively(before: TapGesture(count: 1))
                        .onEnded { result in
                            switch result {
                            case .first:
                                if model.zoomScale > 1.05 {
                                    model.resetZoomHandler?()
                                } else {
                                    onDoubleTap()
                                }
                            case .second:
                                onSingleTap()
                            }
                        }
                )
            } else {
                Button {
                    onPickCamera()
                } label: {
                    VStack(spacing: 6) {
                        Image(systemName: "plus.circle")
                            .font(.title3)
                            .foregroundStyle(.white.opacity(0.5))
                        Text("添加画面 \(index + 1)")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            if let camera {
                switch model.status {
                case .connecting:
                    VStack(spacing: 5) {
                        ProgressView()
                            .tint(.white)
                            .scaleEffect(isExpanded ? 1.0 : 0.8)
                        Text("连接中…")
                            .font(.system(size: isExpanded ? 12 : 10, weight: .medium))
                            .foregroundStyle(.white.opacity(0.84))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.black.opacity(0.52), in: Capsule())
                    .allowsHitTesting(false)
                case .failed(let msg):
                    let tinyTile = !wideLayout && !isExpanded
                    VStack(spacing: tinyTile ? 4 : 6) {
                        Text(msg)
                            .font(.system(size: isExpanded ? 12.5 : (tinyTile ? 10 : 10.5)))
                            .foregroundStyle(.white.opacity(0.92))
                            .lineLimit(tinyTile ? 1 : 2)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 6)
                        HStack(spacing: tinyTile ? 6 : 8) {
                            Button(action: onRetry) {
                                Text("重试")
                                    .font(.system(size: tinyTile ? 10.5 : 11.5, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, tinyTile ? 10 : 12)
                                    .padding(.vertical, tinyTile ? 4 : 6)
                                    .background(C.bar, in: Capsule())
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)

                            Button(action: onPickCamera) {
                                Text("换镜头")
                                    .font(.system(size: tinyTile ? 10.5 : 11.5, weight: .medium))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, tinyTile ? 10 : 12)
                                    .padding(.vertical, tinyTile ? 4 : 6)
                                    .background(Color.white.opacity(0.22), in: Capsule())
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(tinyTile ? 6 : 8)
                    .background(Color.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .padding(.horizontal, 6)
                    .padding(.top, tinyTile ? 14 : 20)
                case .playing, .empty:
                    EmptyView()
                }

                // Minimal HUD: in portrait 2x2 hide duplicate top-right buttons (controlled via deck below);
                // in landscape/expanded show sleek translucent corner controls!
                let showTopRightButtons = showControls && (wideLayout || isExpanded)
                VStack(spacing: 0) {
                    HStack(alignment: .top, spacing: 4) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 4) {
                                Image(systemName: statusSymbolName(model.status))
                                    .font(.system(size: isExpanded ? 9 : 7.5, weight: .bold))
                                    .foregroundStyle(statusDotColor(model.status))
                                Text(camera.title)
                                    .font(.system(size: isExpanded ? 13 : 10.5, weight: .semibold))
                                    .foregroundStyle(.white.opacity(showControls ? 0.98 : 0.84))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3.5)
                            .background(Color.black.opacity(showControls ? 0.58 : 0.44), in: Capsule())

                            if showControls && (wideLayout || isExpanded), case let .playing(res, rate) = model.status {
                                let info = [res, rate].filter { !$0.isEmpty }.joined(separator: " · ")
                                if !info.isEmpty {
                                    Text(info)
                                        .font(.system(size: isExpanded ? 10.5 : 9, weight: .medium).monospacedDigit())
                                        .foregroundStyle(.white.opacity(0.86))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.black.opacity(0.46), in: Capsule())
                                }
                            }
                        }
                        .allowsHitTesting(false)

                        Spacer(minLength: 2)

                        if showTopRightButtons {
                            HStack(spacing: 0) {
                                if !model.status.isPlaying {
                                    tileIconButton(
                                        systemName: "arrow.clockwise",
                                        active: false,
                                        label: "重连此画面",
                                        action: onRetry
                                    )
                                }
                                tileIconButton(
                                    systemName: isUnmuted ? "speaker.wave.2.fill" : "speaker.slash.fill",
                                    active: isUnmuted,
                                    label: isUnmuted ? "静音" : "开启声音",
                                    action: onToggleMute
                                )
                                tileIconButton(
                                    systemName: "arrow.triangle.2.circlepath",
                                    active: false,
                                    label: "更换镜头",
                                    action: onPickCamera
                                )
                                tileIconButton(
                                    systemName: isExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                                    active: isExpanded,
                                    label: isExpanded ? "还原四分屏" : "全屏单看",
                                    action: onToggleExpand
                                )
                            }
                            .transition(.opacity)
                        }
                    }
                    // Rock-steady top padding respecting full Dynamic Island / safe-area insets
                    .padding(.top, (wideLayout && (isExpanded || index < 2)) ? max(8, safeInsets.top + 2) : 8)
                    .padding(.leading, (wideLayout && (isExpanded || index % 2 == 0)) ? max(10, safeInsets.leading) : 6)
                    .padding(.trailing, (wideLayout && (isExpanded || index % 2 == 1)) ? max(10, safeInsets.trailing) : 6)

                    Spacer(minLength: 0)

                    if model.zoomScale > 1.05 {
                        HStack(spacing: 6) {
                            Spacer()
                            Button {
                                Haptics.selection()
                                model.resetZoomHandler?()
                            } label: {
                                Text(String(format: "%.1f× 还原", model.zoomScale))
                                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(C.bar.opacity(0.88), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("还原画面缩放")
                        }
                        .padding(.leading, (wideLayout && (isExpanded || index % 2 == 0)) ? max(10, safeInsets.leading) : 6)
                        .padding(.trailing, (wideLayout && (isExpanded || index % 2 == 1)) ? max(10, safeInsets.trailing) : 6)
                        .padding(.bottom, bottomHUDClearance)
                        .transition(.opacity)
                    }
                }
            }
        }
        .clipped()
        .overlay {
            if !isExpanded {
                if isFocused && (showControls || !wideLayout) {
                    Rectangle()
                        .strokeBorder(C.barAccent.opacity(0.95), lineWidth: 1.8)
                        .allowsHitTesting(false)
                } else {
                    Rectangle()
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
            }
        }
        .onChange(of: zoomCycleToken) { _ in
            model.cycleZoomHandler?()
        }
        .onChange(of: camera?.id) { nextID in
            model.resetZoomHandler?()
            model.zoomScale = 1.0
            onZoomActiveChanged(false)
            if nextID == nil {
                model.status = .empty
                onPlayingChanged(false)
            }
        }
    }

    private func tileIconButton(systemName: String, active: Bool, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(active ? C.bar.opacity(0.88) : Color.black.opacity(0.55), in: Circle())
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private var bottomHUDClearance: CGFloat {
        guard wideLayout && (isExpanded || index >= 2) else { return 6 }
        return showControls ? max(66, safeInsets.bottom + 58) : max(10, safeInsets.bottom)
    }

    private func statusSymbolName(_ status: QuadSlotStatus) -> String {
        switch status {
        case .playing: return "circle.fill"
        case .connecting: return "clock.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .empty: return "video.slash"
        }
    }

    private func statusDotColor(_ status: QuadSlotStatus) -> Color {
        switch status {
        case .playing: return .green
        case .connecting: return .orange
        case .failed: return .red
        case .empty: return .gray
        }
    }
}

/// Manages URL fetching (with 1 automatic silent retry) + fresh-URL software decode fallback for a single slot.
private struct QuadSlotPlayerContainer: View {
    let camera: GenericRow
    let slotIndex: Int
    let revision: UUID
    let staggered: Bool
    let allowOfflineProbe: Bool
    let shouldPlay: Bool
    let isDismissing: Bool
    let muted: Bool
    let fillStretch: Bool
    let onStatusChanged: (QuadSlotStatus) -> Void
    let onZoomChanged: (CGFloat) -> Void
    let onBindZoomControls: (@escaping () -> Void, @escaping () -> Void) -> Void
    let onSingleTap: () -> Void
    let onDoubleTap: () -> Void

    @State private var boundStream: (cameraID: String, revision: UUID, url: URL)?
    @State private var useSoftwareFallback = false
    @State private var hasRenderedInAttempt = false
    @State private var hasConfirmedOnceInSession = false
    @State private var currentAttemptUsedPrefetch = false
    @State private var initialRetryCount = 0
    @State private var autoReconnectCount = 0
    @State private var playRevision = UUID()
    @State private var fallbackTask: Task<Void, Never>?
    @State private var stablePlaybackTask: Task<Void, Never>?

    private struct FetchKey: Equatable {
        let cameraID: String
        let revision: UUID
        let shouldPlay: Bool
    }

    private var activeURL: URL? {
        guard shouldPlay, let bound = boundStream,
              bound.cameraID == camera.id, bound.revision == revision else { return nil }
        return bound.url
    }

    private var currentZeroByteTimeoutSeconds: TimeInterval {
        if allowOfflineProbe || hasConfirmedOnceInSession || initialRetryCount >= 2 {
            return 6.8
        }
        if initialRetryCount == 1 {
            return 5.5
        }
        return 4.5
    }

    var body: some View {
        QuadSlotVLCView(
            url: activeURL,
            revision: playRevision,
            softwareDecode: useSoftwareFallback,
            zeroByteTimeoutSeconds: currentZeroByteTimeoutSeconds,
            muted: muted,
            fillStretch: fillStretch,
            captureThumbIfMissing: CameraThumbnailCache.shared.cachedImage(for: camera) == nil,
            onPictureConfirmed: { rev, res, rate in
                guard rev == playRevision else { return }
                hasRenderedInAttempt = true
                hasConfirmedOnceInSession = true
                currentAttemptUsedPrefetch = false
                CameraReachabilityStore.shared.mark(camera, online: true)
                CameraUserPreferences.setPrefersSoftwareDecode(useSoftwareFallback, for: camera)
                onStatusChanged(.playing(resolution: res, bitrate: rate))
                // 稳定播放满 15 秒后才归零重连计数，杜绝弱网闪断引发无限循环重连
                stablePlaybackTask?.cancel()
                let confirmedRev = rev
                stablePlaybackTask = Task { @MainActor in
                    do { try await Task.sleep(nanoseconds: 15_000_000_000) } catch { return }
                    guard playRevision == confirmedRev, shouldPlay, !isDismissing else { return }
                    autoReconnectCount = 0
                    initialRetryCount = 0
                }
            },
            onThumbnailCaptured: { rev, snapshot in
                guard rev == playRevision else { return }
                CameraThumbnailCache.shared.store(snapshot, for: camera)
            },
            onMetricsUpdated: { rev, res, rate in
                guard rev == playRevision else { return }
                onStatusChanged(.playing(resolution: res, bitrate: rate))
            },
            onFailure: { rev, message, receivedBytes in
                guard rev == playRevision else { return }
                stablePlaybackTask?.cancel()
                stablePlaybackTask = nil
                guard !isDismissing else {
                    fallbackTask?.cancel()
                    fallbackTask = nil
                    return
                }
                // 0) 若消费了缓存的一次性海康预取令牌且 0 字节首帧失败 -> 静默重新申请新令牌重连一次
                if !hasRenderedInAttempt && receivedBytes == 0 && currentAttemptUsedPrefetch && shouldPlay {
                    currentAttemptUsedPrefetch = false
                    boundStream = nil
                    onStatusChanged(.connecting)
                    fallbackTask?.cancel()
                    let expectedRevision = revision
                    let expectedCamID = camera.id
                    fallbackTask = Task { @MainActor in
                        await fetchStreamURL(expectedCameraID: expectedCamID, expectedRevision: expectedRevision, skipPrefetchCache: true)
                    }
                } else if !hasRenderedInAttempt && receivedBytes == 0 && shouldPlay && initialRetryCount < 2 {
                    // 0.5) 4 路并发起播或刚退墙重进时 NVR 偶发拒绝/拖慢某路 RTSP 握手（0 字节）-> 渐进退避快速取新令牌重连（最多 2 次）
                    initialRetryCount += 1
                    let backoffNs: UInt64 = initialRetryCount == 1 ? 500_000_000 : 1_100_000_000
                    boundStream = nil
                    onStatusChanged(.connecting)
                    fallbackTask?.cancel()
                    let expectedRevision = revision
                    let expectedCamID = camera.id
                    fallbackTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: backoffNs)
                        guard !Task.isCancelled, !isDismissing else { return }
                        await fetchStreamURL(expectedCameraID: expectedCamID, expectedRevision: expectedRevision, skipPrefetchCache: true)
                    }
                } else if !hasRenderedInAttempt && !useSoftwareFallback && shouldPlay && receivedBytes > 0 {
                    // 1) 首帧出图失败但有字节流 -> 自动切换软解重连一次
                    useSoftwareFallback = true
                    boundStream = nil
                    onStatusChanged(.connecting)
                    fallbackTask?.cancel()
                    let expectedRevision = revision
                    let expectedCamID = camera.id
                    fallbackTask = Task { @MainActor in
                        guard !isDismissing else { return }
                        await fetchStreamURL(expectedCameraID: expectedCamID, expectedRevision: expectedRevision, skipPrefetchCache: true)
                    }
                } else if hasConfirmedOnceInSession && shouldPlay && autoReconnectCount < 2 {
                    // 2) 播放中途因 5G 抖动/NVR 超时卡顿断流 -> 重置本轮出图标记（允许重连时软解兜底）并自动重连
                    autoReconnectCount += 1
                    hasRenderedInAttempt = false
                    boundStream = nil
                    onStatusChanged(.connecting)
                    fallbackTask?.cancel()
                    let expectedRevision = revision
                    let expectedCamID = camera.id
                    fallbackTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 450_000_000)
                        guard !Task.isCancelled, !isDismissing else { return }
                        await fetchStreamURL(expectedCameraID: expectedCamID, expectedRevision: expectedRevision, skipPrefetchCache: true)
                    }
                } else {
                    // 终态失败：务必清空 boundStream 彻底停掉底层 VLC，防止重绘反复死循环重启失效流！
                    let failedHost = boundStream?.url.host
                    boundStream = nil
                    if !hasConfirmedOnceInSession,
                       let host = failedHost, host != "127.0.0.1", host != "localhost" {
                        CameraReachabilityStore.shared.mark(camera, online: false)
                    }
                    onStatusChanged(.failed(message))
                }
            },
            onZoomChanged: onZoomChanged,
            onBindZoomControls: onBindZoomControls,
            onSingleTap: onSingleTap,
            onDoubleTap: onDoubleTap
        )
        .task(id: FetchKey(cameraID: camera.id, revision: revision, shouldPlay: shouldPlay)) {
            fallbackTask?.cancel()
            fallbackTask = nil
            stablePlaybackTask?.cancel()
            stablePlaybackTask = nil
            guard shouldPlay else {
                boundStream = nil
                hasRenderedInAttempt = false
                hasConfirmedOnceInSession = false
                currentAttemptUsedPrefetch = false
                onStatusChanged(.empty)
                return
            }
            if !allowOfflineProbe && CameraReachabilityStore.shared.isRecentlyConfirmedOffline(for: camera) {
                boundStream = nil
                hasRenderedInAttempt = false
                hasConfirmedOnceInSession = false
                onStatusChanged(.failed("该点位当前离线"))
                return
            }
            useSoftwareFallback = CameraUserPreferences.prefersSoftwareDecode(for: camera)
            hasRenderedInAttempt = false
            hasConfirmedOnceInSession = false
            currentAttemptUsedPrefetch = false
            initialRetryCount = 0
            autoReconnectCount = 0
            boundStream = nil
            onStatusChanged(.connecting)
            // Stagger NVR RTSP handshakes cleanly across 4-up batch loads to prevent Hikvision NVR concurrent setup rejection
            if staggered && slotIndex > 0 {
                let staggerMs: UInt64 = [0, 260, 720, 1180][min(slotIndex, 3)]
                if staggerMs > 0 {
                    do { try await Task.sleep(nanoseconds: staggerMs * 1_000_000) } catch { return }
                    guard !Task.isCancelled else { return }
                }
            }
            await fetchStreamURL(expectedCameraID: camera.id, expectedRevision: revision, skipPrefetchCache: false)
        }
        .onChange(of: isDismissing) { dismissing in
            if dismissing {
                fallbackTask?.cancel()
                fallbackTask = nil
                stablePlaybackTask?.cancel()
                stablePlaybackTask = nil
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification).receive(on: DispatchQueue.main)) { _ in
            fallbackTask?.cancel()
            fallbackTask = nil
            stablePlaybackTask?.cancel()
            stablePlaybackTask = nil
            boundStream = nil
        }
        .onDisappear {
            fallbackTask?.cancel()
            fallbackTask = nil
            stablePlaybackTask?.cancel()
            stablePlaybackTask = nil
        }
    }

    private func fetchStreamURL(expectedCameraID: String, expectedRevision: UUID, skipPrefetchCache: Bool = false) async {
        guard !isDismissing else { return }
        let code = Net.str(camera.raw, "cameraIndexCode")
        let fallback = CameraStreamAddress.parse(Net.str(camera.raw, "url"))
        do {
            let url: URL
            var prefetchedHit: URL? = nil
            var usedPrefetch = false
            var prefetchErr: Error? = nil
            if !skipPrefetchCache && !code.isEmpty {
                switch await CameraLiveURLPrefetcher.shared.consume(cameraID: code) {
                case .hit(let hitURL, _, let fromCache):
                    prefetchedHit = hitURL
                    usedPrefetch = fromCache
                case .failed(let err, let speculative):
                    if !speculative {
                        prefetchErr = err
                    }
                case .miss:
                    break
                }
            }
            if let prefetchedHit {
                url = prefetchedHit
            } else if let prefetchErr {
                if let fallback, CameraStreamAddress.isRTSP(fallback) {
                    url = fallback
                } else {
                    throw prefetchErr
                }
            } else if code.isEmpty {
                guard let fallback else { throw APIError.message("缺少预览编号") }
                url = fallback
            } else {
                var resolved: URL?
                var lastErr: Error?
                for attempt in 1...2 {
                    do {
                        let response = try await Net.shared.queryJSON(
                            "SIPAIIS_Visual/work/camera/getCameraPreview.do",
                            ["indexCode": code, "type": "hikvision", "previewType": "rtsp"],
                            timeoutInterval: 6.5
                        )
                        resolved = try CameraStreamAddress.fromResponse(response, liveFallback: fallback)
                        break
                    } catch {
                        lastErr = error
                        if attempt < 2 && !(error is CancellationError) {
                            try? await Task.sleep(nanoseconds: 250_000_000)
                            try Task.checkCancellation()
                            continue
                        }
                        throw error
                    }
                }
                guard let resolved else { throw lastErr ?? APIError.message("后台未返回可播放地址") }
                url = resolved
            }
            try Task.checkCancellation()
            guard shouldPlay,
                  !isDismissing,
                  camera.id == expectedCameraID,
                  revision == expectedRevision,
                  UIApplication.shared.applicationState == .active else { return }
            guard CameraStreamAddress.isRTSP(url) else {
                throw APIError.message("流地址不兼容")
            }
            currentAttemptUsedPrefetch = usedPrefetch
            boundStream = (expectedCameraID, expectedRevision, url)
            playRevision = UUID()
        } catch {
            if !Task.isCancelled && shouldPlay && !isDismissing && camera.id == expectedCameraID && revision == expectedRevision {
                let rawMsg = error.localizedDescription
                if !Net.isUnconfirmedNetworkError(error) {
                    if CameraReachabilityStore.isExplicitOfflineMessage(rawMsg) {
                        CameraReachabilityStore.shared.mark(camera, online: false)
                    }
                }
                let msg = rawMsg.hasPrefix("后台未返回可播放地址")
                    ? (CameraReachabilityStore.shared.effectiveOnlineState(for: camera) == false ? "该点位当前离线" : "暂未获取到地址，点重试")
                    : rawMsg
                onStatusChanged(.failed(msg))
            }
        }
    }
}

/// Ultra-smooth 120Hz `VLCMediaPlayer` tile surface with built-in native `UIScrollView` pinch-to-zoom (1×~4×),
/// zoomed pan, single-tap HUD toggle, double-tap zoom/expand, and zero-warp OpenGL rotation layout.
private struct QuadSlotVLCView: UIViewRepresentable {
    let url: URL?
    let revision: UUID
    let softwareDecode: Bool
    let zeroByteTimeoutSeconds: TimeInterval
    let muted: Bool
    let fillStretch: Bool
    let captureThumbIfMissing: Bool
    let onPictureConfirmed: (UUID, String, String) -> Void
    let onThumbnailCaptured: (UUID, UIImage) -> Void
    let onMetricsUpdated: (UUID, String, String) -> Void
    let onFailure: (UUID, String, Int) -> Void
    let onZoomChanged: (CGFloat) -> Void
    let onBindZoomControls: (@escaping () -> Void, @escaping () -> Void) -> Void
    let onSingleTap: () -> Void
    let onDoubleTap: () -> Void

    fileprivate final class QuadVideoHostView: UIView, UIScrollViewDelegate {
        let scrollView = UIScrollView()
        let zoomContainer = UIView()
        weak var renderView: UIView?
        var onSingleTap: (() -> Void)?
        var onDoubleTap: (() -> Void)?
        var onZoomChanged: ((CGFloat) -> Void)?

        private var lastBoundsSize: CGSize = .zero
        private var targetZoomScale: CGFloat = 1.0
        var fillStretch: Bool = true {
            didSet {
                guard oldValue != fillStretch else { return }
                if UIView.inheritedAnimationDuration == 0 && bounds.width > 1 && bounds.height > 1 {
                    UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) {
                        self.applyStretchTransform(respectInheritedAnimation: true)
                    }
                } else {
                    applyStretchTransform(respectInheritedAnimation: true)
                }
            }
        }
        var videoSize: CGSize = CGSize(width: 16, height: 9) {
            didSet { if oldValue != videoSize { applyStretchTransform(respectInheritedAnimation: true) } }
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            setup()
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
            setup()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { setNeedsLayout() }
        }

        private func setup() {
            backgroundColor = .clear
            clipsToBounds = true

            scrollView.delegate = self
            scrollView.minimumZoomScale = 1.0
            scrollView.maximumZoomScale = 4.0
            scrollView.bouncesZoom = true
            scrollView.showsHorizontalScrollIndicator = false
            scrollView.showsVerticalScrollIndicator = false
            scrollView.contentInsetAdjustmentBehavior = .never
            scrollView.backgroundColor = .clear
            scrollView.isScrollEnabled = false
            addSubview(scrollView)

            zoomContainer.backgroundColor = .clear
            zoomContainer.clipsToBounds = true
            zoomContainer.isUserInteractionEnabled = false
            scrollView.addSubview(zoomContainer)
        }

        func resetZoom(animated: Bool) {
            targetZoomScale = 1.0
            scrollView.setZoomScale(1.0, animated: animated)
            scrollView.isScrollEnabled = false
            DispatchQueue.main.async { [weak self] in
                self?.onZoomChanged?(1.0)
            }
        }

        func cycleZoom() {
            let current = max(scrollView.zoomScale, targetZoomScale)
            let target: CGFloat = current < 1.8 ? 2.0 : (current < 2.8 ? 3.2 : 1.0)
            targetZoomScale = target
            if target > 1.01 && scrollView.bounds.width > 1 && scrollView.bounds.height > 1 {
                let targetW = scrollView.bounds.width / target
                let targetH = scrollView.bounds.height / target
                let rect = CGRect(
                    x: zoomContainer.bounds.midX - targetW * 0.5,
                    y: zoomContainer.bounds.midY - targetH * 0.5,
                    width: targetW,
                    height: targetH
                )
                scrollView.zoom(to: rect, animated: true)
            } else {
                scrollView.setZoomScale(target, animated: true)
            }
            scrollView.isScrollEnabled = target > 1.01
            DispatchQueue.main.async { [weak self] in
                self?.onZoomChanged?(target)
            }
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            zoomContainer
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            scrollView.isScrollEnabled = scrollView.zoomScale > 1.01
            let offsetX = max((scrollView.bounds.width - scrollView.contentSize.width) * 0.5, 0)
            let offsetY = max((scrollView.bounds.height - scrollView.contentSize.height) * 0.5, 0)
            zoomContainer.center = CGPoint(
                x: scrollView.contentSize.width * 0.5 + offsetX,
                y: scrollView.contentSize.height * 0.5 + offsetY
            )
        }

        func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
            targetZoomScale = scale
            scrollView.isScrollEnabled = scale > 1.01
            DispatchQueue.main.async { [weak self] in
                self?.onZoomChanged?(scale)
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.width > 1, bounds.height > 1 else { return }
            guard bounds.size != lastBoundsSize else { return }
            lastBoundsSize = bounds.size
            var didResetZoom = false
            let applyLayout = {
                self.scrollView.frame = self.bounds
                if self.scrollView.zoomScale != 1.0 {
                    self.targetZoomScale = 1.0
                    self.scrollView.setZoomScale(1.0, animated: false)
                    didResetZoom = true
                }
                self.zoomContainer.transform = .identity
                self.zoomContainer.frame = self.bounds
                self.scrollView.contentSize = self.bounds.size
                self.scrollView.contentOffset = .zero
                self.scrollView.isScrollEnabled = false
                self.applyStretchTransform(respectInheritedAnimation: true)
            }
            if UIView.inheritedAnimationDuration > 0 {
                applyLayout()
            } else {
                UIView.performWithoutAnimation {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    applyLayout()
                    CATransaction.commit()
                }
            }
            if didResetZoom {
                DispatchQueue.main.async { [weak self] in
                    self?.onZoomChanged?(1.0)
                }
            }
        }

        /// Keep VLC renderView's `bounds` pinned to the exact aspect-fit rectangle and stretch via
        /// pure 120Hz GPU `CGAffineTransform` so toggling `铺满 ↔ 原比例` & rotation never glitch or jump.
        func applyStretchTransform(respectInheritedAnimation: Bool = false) {
            let containerBounds = zoomContainer.bounds
            guard let rv = renderView, containerBounds.width > 1, containerBounds.height > 1 else { return }
            let fitSize = VLCVideoAspectHelper.fitSize(videoSize: videoSize, inside: containerBounds.size)
            let targetTransform = VLCVideoAspectHelper.stretchTransform(
                fitSize: fitSize,
                containerSize: containerBounds.size,
                fillScreen: fillStretch
            )
            let apply = {
                rv.clipsToBounds = true
                rv.bounds = CGRect(origin: .zero, size: fitSize)
                rv.center = CGPoint(x: containerBounds.midX, y: containerBounds.midY)
                rv.transform = targetTransform
                for glView in rv.subviews {
                    glView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                    glView.contentMode = .scaleAspectFit
                    glView.layer.contentsGravity = .resizeAspect
                    if glView.frame != rv.bounds {
                        glView.frame = rv.bounds
                    }
                }
            }
            if respectInheritedAnimation && UIView.inheritedAnimationDuration > 0 {
                apply()
            } else {
                UIView.performWithoutAnimation {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    apply()
                    CATransaction.commit()
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let host = QuadVideoHostView()
        host.fillStretch = fillStretch
        host.onSingleTap = onSingleTap
        host.onDoubleTap = onDoubleTap
        host.onZoomChanged = onZoomChanged
        context.coordinator.attachHost(host)
        onBindZoomControls(
            { [weak host] in host?.resetZoom(animated: true) },
            { [weak host] in host?.cycleZoom() }
        )
        return host
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        let c = context.coordinator
        if let host = uiView as? QuadVideoHostView {
            host.fillStretch = fillStretch
            host.onSingleTap = onSingleTap
            host.onDoubleTap = onDoubleTap
            host.onZoomChanged = onZoomChanged
            c.attachHost(host)
        }
        c.captureThumbIfMissing = captureThumbIfMissing
        c.onPictureConfirmed = onPictureConfirmed
        c.onThumbnailCaptured = onThumbnailCaptured
        c.onMetricsUpdated = onMetricsUpdated
        c.onFailure = onFailure
        c.update(url: url, revision: revision, softwareDecode: softwareDecode, zeroByteTimeoutSeconds: zeroByteTimeoutSeconds, muted: muted)
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.stopActive()
        coordinator.detachHost()
    }

    private final class StopFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
        func markStopped() { lock.lock(); stopped = true; lock.unlock() }
    }

    @MainActor
    final class Coordinator: NSObject, VLCMediaPlayerDelegate {
        private static let setupQueue = DispatchQueue(label: "com.patrol.checkin.quad-wall.setup", qos: .userInitiated, attributes: .concurrent)
        private static let stopQueue = DispatchQueue(label: "com.patrol.checkin.quad-wall.stop", qos: .userInitiated, attributes: .concurrent)
        private static let snapshotPollQueue = DispatchQueue(label: "com.patrol.checkin.quad-wall.snappoll", qos: .utility)

        private weak var hostView: QuadVideoHostView?
        var captureThumbIfMissing = false
        var onPictureConfirmed: ((UUID, String, String) -> Void)?
        var onThumbnailCaptured: ((UUID, UIImage) -> Void)?
        var onMetricsUpdated: ((UUID, String, String) -> Void)?
        var onFailure: ((UUID, String, Int) -> Void)?

        fileprivate func attachHost(_ host: QuadVideoHostView) {
            hostView = host
            QuadWallStopRegistry.shared.register(self)
        }
        fileprivate func detachHost() {
            hostView = nil
            QuadWallStopRegistry.shared.unregister(self)
        }

        private var activeURL: URL?
        private var activeRevision: UUID?
        private var requestedSoftware = false
        private var effectiveSoftware = false
        private var activePlayer: VLCMediaPlayer?
        private var activeMedia: VLCMedia?
        private var activeRenderView: UIView?
        private var activeStopFlag: StopFlag?
        private var activeQueue: DispatchQueue?
        private var pollWorkItem: DispatchWorkItem?
        private var thumbWorkItem: DispatchWorkItem?
        private var timeoutTask: Task<Void, Never>?
        private var pictureConfirmed = false
        private var playStartedAt: Date?
        private var zeroByteTimeoutSeconds: TimeInterval = 4.5
        private var firstBytesReceivedAt: Date?
        private var firstDecodedAt: Date?
        private var currentMuted = true
        private var receivedBytes = 0
        private var lastBytes = 0
        private var lastDate: Date?
        private var lastWatchdogFrames = 0
        private var lastWatchdogDisplayed = 0
        private var lastWatchdogBytes = 0
        private var stallTicks = 0

        func update(url: URL?, revision: UUID, softwareDecode: Bool, zeroByteTimeoutSeconds: TimeInterval, muted: Bool) {
            self.zeroByteTimeoutSeconds = zeroByteTimeoutSeconds
            if url != activeURL || revision != activeRevision || softwareDecode != requestedSoftware {
                stopActive()
                activeURL = url
                activeRevision = revision
                requestedSoftware = softwareDecode
                effectiveSoftware = false
                currentMuted = muted
                if let url, UIApplication.shared.applicationState == .active {
                    start(url: url, revision: revision, softwareDecode: softwareDecode)
                }
            } else if currentMuted != muted {
                currentMuted = muted
                setMuted(muted)
            }
        }

        func setMuted(_ muted: Bool) {
            currentMuted = muted
            guard let player = activePlayer, let queue = activeQueue, let flag = activeStopFlag else { return }
            queue.async {
                guard !flag.isStopped else { return }
                player.audio?.isMuted = muted
            }
        }

        private func start(url: URL, revision: UUID, softwareDecode: Bool) {
            guard let host = hostView else { return }
            pictureConfirmed = false
            playStartedAt = nil
            firstBytesReceivedAt = nil
            firstDecodedAt = nil
            receivedBytes = 0
            lastBytes = 0
            lastDate = nil
            lastWatchdogFrames = 0
            lastWatchdogDisplayed = 0
            lastWatchdogBytes = 0
            stallTicks = 0

            host.resetZoom(animated: false)
            let renderView = VLCVideoAspectHelper.VideoRenderContainerView(frame: host.zoomContainer.bounds)
            renderView.backgroundColor = .black
            renderView.isUserInteractionEnabled = false
            host.zoomContainer.addSubview(renderView)
            host.renderView = renderView
            host.videoSize = CGSize(width: 16, height: 9)
            host.applyStretchTransform()
            activeRenderView = renderView

            let flag = StopFlag()
            activeStopFlag = flag
            // 每次起播分配独立串行队列，避免阻塞中的旧 player.stop() 拖死新连接的 play() 与统计轮询
            let queue = DispatchQueue(label: "com.patrol.checkin.quad-wall.slot.\(revision.uuidString.prefix(8))", qos: .userInitiated)
            activeQueue = queue

            let isLowRAMDevice = ProcessInfo.processInfo.physicalMemory <= 4_300_000_000
            let useSoftwareDecode = softwareDecode && (!isLowRAMDevice || QuadWallStopRegistry.shared.activeSoftwareSlotCount(excluding: self) < 1)
            effectiveSoftware = useSoftwareDecode

            Self.setupQueue.async { [weak self] in
                guard !flag.isStopped else { return }
                let player = VLCMediaPlayer()
                let media = VLCMedia(url: url)
                media.addOption(":rtsp-tcp")
                media.addOption(":no-rtsp-mcast")
                // 4 路并发 2K 海康流：低内存旧机（2-4GB RAM）自动收窄 RTSP 缓冲与软解线程防 Jetsam 闪退
                media.addOption(":network-caching=360")
                media.addOption(isLowRAMDevice ? ":rtsp-frame-buffer-size=524288" : ":rtsp-frame-buffer-size=1048576")
                media.addOption(":avcodec-fast")
                media.addOption(":drop-late-frames")
                media.addOption(":clock-jitter=500")
                if useSoftwareDecode {
                    media.addOption(":no-videotoolbox")
                    media.addOption(":avcodec-hw=none")
                    media.addOption(":avcodec-skiploopfilter=1")
                    media.addOption(isLowRAMDevice ? ":avcodec-threads=1" : ":avcodec-threads=2")
                }
                Task { @MainActor [weak self] in
                    guard let self,
                          self.activeRevision == revision,
                          !flag.isStopped,
                          UIApplication.shared.applicationState == .active else {
                        NotificationCenter.default.removeObserver(player)
                        queue.async { withExtendedLifetime((player, media)) {} }
                        return
                    }
                    self.activePlayer = player
                    self.activeMedia = media
                    player.drawable = renderView
                    player.media = media
                    player.delegate = self
                    self.playStartedAt = Date()
                    let desiredMuted = self.currentMuted
                    queue.async {
                        guard !flag.isStopped else { return }
                        player.videoCropGeometry = nil
                        player.scaleFactor = 0
                        player.videoAspectRatio = nil
                        player.audio?.isMuted = desiredMuted
                        player.play()
                        player.audio?.isMuted = desiredMuted
                    }
                    self.schedulePoll(player: player, media: media, queue: queue, flag: flag, revision: revision)
                }
            }

            let totalTimeoutNs = UInt64(max(8.5, zeroByteTimeoutSeconds + 3.0) * 1_000_000_000)
            timeoutTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(nanoseconds: totalTimeoutNs) } catch { return }
                guard let self, self.activeRevision == revision, !self.pictureConfirmed else { return }
                let bytesSeen = self.receivedBytes
                self.stopActive()
                self.onFailure?(revision, "连接超时", bytesSeen)
            }
        }

        private func schedulePoll(player: VLCMediaPlayer, media: VLCMedia, queue: DispatchQueue, flag: StopFlag, revision: UUID) {
            let interval: DispatchTimeInterval = pictureConfirmed ? .milliseconds(2000) : .milliseconds(150)
            pollWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard !flag.isStopped else { return }
                let stats = media.statistics
                let bytes = max(Int(stats.readBytes), Int(stats.demuxReadBytes))
                let displayedCount = Int(stats.displayedPictures)
                let displayed = displayedCount > 0
                let decoded = Int(stats.decodedVideo)
                let hasVideoOut = player.hasVideoOut
                let videoSize = hasVideoOut ? player.videoSize : .zero
                let actualMuted = player.audio?.isMuted
                let validSize = videoSize.width.isFinite && videoSize.height.isFinite && videoSize.width > 0 && videoSize.height > 0
                let now = Date()
                Task { @MainActor [weak self] in
                    guard let self, self.activeRevision == revision, !flag.isStopped else { return }
                    self.receivedBytes = max(self.receivedBytes, bytes)
                    if hasVideoOut && validSize && decoded > 0 && self.firstDecodedAt == nil {
                        self.firstDecodedAt = now
                    }
                    // 硬解模式严格要求 displayedPictures > 0 防止黑屏假就绪；软解回退模式允许稳定解码出图确认
                    let ready = displayed || (
                        self.effectiveSoftware && hasVideoOut && validSize && decoded >= 2 &&
                        (self.firstDecodedAt.map { now.timeIntervalSince($0) >= 0.25 } ?? false)
                    )
                    if !self.pictureConfirmed {
                        if self.receivedBytes == 0,
                           let startedAt = self.playStartedAt,
                           now.timeIntervalSince(startedAt) >= self.zeroByteTimeoutSeconds {
                            // 渐进超时（4.5s -> 5.5s -> 6.8s）内仍 0 字节说明本次 RTSP 握手已被 NVR 丢弃/占满，立刻中断重连
                            self.stopActive()
                            self.onFailure?(revision, "连接超时", 0)
                            return
                        }
                        if self.receivedBytes >= 16_384 && self.firstBytesReceivedAt == nil {
                            self.firstBytesReceivedAt = now
                        }
                        // 硬解模式下只要已收包且 2.6s 仍未真实出图（不论 decoded==0 还是硬解黑帧卡死），立即切软解重连
                        if !self.effectiveSoftware && !self.requestedSoftware,
                           let firstAt = self.firstBytesReceivedAt,
                           !displayed,
                           now.timeIntervalSince(firstAt) >= 2.6 {
                            let bytesSeen = self.receivedBytes
                            self.stopActive()
                            self.onFailure?(revision, "正在切换解码模式…", bytesSeen)
                            return
                        }
                    }
                    if let actualMuted, actualMuted != self.currentMuted {
                        self.setMuted(self.currentMuted)
                    }
                    if validSize {
                        self.hostView?.videoSize = videoSize
                    }
                    let res = Self.formatRes(videoSize)
                    var rate = ""
                    if let prev = self.lastDate {
                        let dt = now.timeIntervalSince(prev)
                        if dt >= 1.0 {
                            let bps = Double(max(0, bytes - self.lastBytes)) / dt
                            rate = Self.formatRate(bps)
                            self.lastBytes = bytes
                            self.lastDate = now
                        }
                    } else {
                        self.lastBytes = bytes
                        self.lastDate = now
                    }
                    if !self.pictureConfirmed && ready {
                        self.pictureConfirmed = true
                        self.timeoutTask?.cancel()
                        self.timeoutTask = nil
                        self.lastWatchdogFrames = decoded
                        self.lastWatchdogDisplayed = displayedCount
                        self.lastWatchdogBytes = bytes
                        self.stallTicks = 0
                        self.setMuted(self.currentMuted)
                        self.hostView?.applyStretchTransform()
                        self.onPictureConfirmed?(revision, res, rate)
                        if self.captureThumbIfMissing {
                            self.captureThumb(player: player, queue: queue, flag: flag, revision: revision)
                        }
                    } else if self.pictureConfirmed {
                        let progressed: Bool
                        if displayedCount > 0 || decoded > 0 {
                            progressed = displayedCount > self.lastWatchdogDisplayed || decoded > self.lastWatchdogFrames
                            self.lastWatchdogDisplayed = displayedCount
                            self.lastWatchdogFrames = decoded
                            self.lastWatchdogBytes = bytes
                        } else if bytes > 0 {
                            progressed = bytes > self.lastWatchdogBytes
                            self.lastWatchdogBytes = bytes
                        } else {
                            progressed = false
                        }
                        if progressed {
                            self.stallTicks = 0
                        } else {
                            self.stallTicks += 1
                            if self.stallTicks >= 4 {
                                let bytesSeen = self.receivedBytes
                                self.stopActive()
                                self.onFailure?(revision, "画面卡顿中断", bytesSeen)
                                return
                            }
                        }
                        if !res.isEmpty || !rate.isEmpty {
                            self.onMetricsUpdated?(revision, res, rate)
                        }
                    }
                    self.schedulePoll(player: player, media: media, queue: queue, flag: flag, revision: revision)
                }
            }
            pollWorkItem = item
            queue.asyncAfter(deadline: .now() + interval, execute: item)
        }

        private func captureThumb(player: VLCMediaPlayer, queue: DispatchQueue, flag: StopFlag, revision: UUID) {
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("quad-thumb-\(UUID().uuidString).png")
            let pollQueue = Self.snapshotPollQueue
            thumbWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard !flag.isStopped else { return }
                player.saveVideoSnapshot(at: tempURL.path, withWidth: 320, andHeight: 180)
                func pollQuadThumb(_ attempt: Int) {
                    guard !flag.isStopped else {
                        try? FileManager.default.removeItem(at: tempURL)
                        return
                    }
                    if let data = try? Data(contentsOf: tempURL),
                       CameraMP4Recorder.isCompletePNG(data),
                       let img = UIImage(data: data) {
                        try? FileManager.default.removeItem(at: tempURL)
                        Task { @MainActor [weak self] in
                            guard let self, self.activeRevision == revision, !flag.isStopped else { return }
                            self.onThumbnailCaptured?(revision, img)
                        }
                        return
                    }
                    if attempt >= 8 {
                        try? FileManager.default.removeItem(at: tempURL)
                        return
                    }
                    pollQueue.asyncAfter(deadline: .now() + .milliseconds(35)) {
                        pollQuadThumb(attempt + 1)
                    }
                }
                pollQueue.asyncAfter(deadline: .now() + .milliseconds(90)) {
                    pollQuadThumb(0)
                }
            }
            thumbWorkItem = item
            queue.asyncAfter(deadline: .now() + .milliseconds(600), execute: item)
        }

        private static func formatRes(_ size: CGSize) -> String {
            guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return "" }
            let h = Int(round(min(size.width, size.height)))
            guard h > 100 else { return "" }
            if h >= 2100 { return "4K" }
            if h >= 1400 { return "2K" }
            if h >= 1000 { return "1080P" }
            if h >= 700 { return "720P" }
            return "480P"
        }

        private static func formatRate(_ bps: Double) -> String {
            guard bps.isFinite, bps >= 512 else { return "" }
            let kb = bps / 1024.0
            if kb >= 1024 { return String(format: "%.1f MB/s", kb / 1024.0) }
            return "\(Int(round(kb))) KB/s"
        }

        private static func removeObserversRecursively(from view: UIView) {
            NotificationCenter.default.removeObserver(view)
            for sub in view.subviews { removeObserversRecursively(from: sub) }
        }

        func stopActive() {
            pollWorkItem?.cancel()
            pollWorkItem = nil
            thumbWorkItem?.cancel()
            thumbWorkItem = nil
            timeoutTask?.cancel()
            timeoutTask = nil
            activeRevision = nil
            pictureConfirmed = false
            playStartedAt = nil
            receivedBytes = 0
            stallTicks = 0
            activeStopFlag?.markStopped()
            activeStopFlag = nil

            let stopping = activePlayer
            let stoppingMedia = activeMedia
            let renderView = activeRenderView
            let queue = activeQueue ?? Self.stopQueue
            activePlayer = nil
            activeMedia = nil
            activeRenderView = nil
            activeQueue = nil
            if hostView?.renderView === renderView {
                hostView?.renderView = nil
            }

            if let renderView {
                renderView.isHidden = true
            }
            if let stopping {
                let bgTask = CameraBackgroundTaskGuard(name: "vlc-quad-stop")
                queue.async {
                    stopping.delegate = nil
                    NotificationCenter.default.removeObserver(stopping)
                    stopping.audio?.isMuted = true
                    stopping.stop()
                    stopping.media = nil
                    withExtendedLifetime(stoppingMedia) {}
                    DispatchQueue.main.async {
                        stopping.drawable = nil
                        if let renderView {
                            Self.removeObserversRecursively(from: renderView)
                            renderView.removeFromSuperview()
                        }
                        withExtendedLifetime(stopping) {}
                        bgTask.end()
                    }
                }
            } else if let renderView {
                Self.removeObserversRecursively(from: renderView)
                renderView.removeFromSuperview()
            }
        }

        nonisolated func mediaPlayerStateChanged(_ notification: Notification) {
            guard let changed = notification.object as? VLCMediaPlayer else { return }
            let pid = ObjectIdentifier(changed)
            Task { @MainActor [weak self] in
                guard let self,
                      let player = self.activePlayer,
                      let queue = self.activeQueue,
                      let flag = self.activeStopFlag,
                      !flag.isStopped,
                      ObjectIdentifier(player) == pid else { return }
                guard let rev = self.activeRevision else { return }
                queue.async { [weak self] in
                    guard !flag.isStopped else { return }
                    let state = player.state
                    Task { @MainActor [weak self] in
                        guard let self, self.activeRevision == rev, !flag.isStopped else { return }
                        switch state {
                        case .esAdded, .playing:
                            self.setMuted(self.currentMuted)
                        case .error, .ended, .stopped:
                            let bytesSeen = self.receivedBytes
                            self.stopActive()
                            let msg: String
                            if state == .ended { msg = "流已断开" }
                            else if state == .stopped { msg = "播放已停止" }
                            else { msg = "连接失败" }
                            self.onFailure?(rev, msg, bytesSeen)
                        default:
                            break
                        }
                    }
                }
            }
        }

        var isActivelySoftwareDecoding: Bool {
            activePlayer != nil && effectiveSoftware
        }
    }
}

/// Synchronously tracks live `QuadSlotVLCView.Coordinator` instances so `didEnterBackgroundNotification`
/// can immediately tear down all 4 OpenGL/VLC renderers without waiting on multi-hop SwiftUI passes,
/// and caps concurrent FFmpeg software decoders on 2–4GB RAM devices.
@MainActor
private final class QuadWallStopRegistry {
    static let shared = QuadWallStopRegistry()
    private let coordinators = NSHashTable<QuadSlotVLCView.Coordinator>.weakObjects()

    func register(_ coordinator: QuadSlotVLCView.Coordinator) {
        if !coordinators.contains(coordinator) {
            coordinators.add(coordinator)
        }
    }

    func unregister(_ coordinator: QuadSlotVLCView.Coordinator) {
        coordinators.remove(coordinator)
    }

    func activeSoftwareSlotCount(excluding current: QuadSlotVLCView.Coordinator) -> Int {
        coordinators.allObjects.filter { $0 !== current && $0.isActivelySoftwareDecoding }.count
    }

    func muteAllImmediately() {
        for coordinator in coordinators.allObjects {
            coordinator.setMuted(true)
        }
    }

    func stopAllImmediately() {
        for coordinator in coordinators.allObjects {
            coordinator.stopActive()
        }
    }
}
