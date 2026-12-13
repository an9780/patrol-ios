import AudioToolbox
import MobileVLCKit
import Photos
import SwiftUI
import UIKit

@MainActor
private final class CameraLiveURLPrefetcher {
    static let shared = CameraLiveURLPrefetcher()
    private var inFlight: [String: Task<URL?, Never>] = [:]
    private var cached: [String: (url: URL, at: Date)] = [:]

    func prefetch(camera: GenericRow) {
        let cameraID = Net.str(camera.raw, "cameraIndexCode")
        guard !cameraID.isEmpty else { return }
        if let hit = cached[cameraID], Date().timeIntervalSince(hit.at) < 20 { return }
        if inFlight[cameraID] != nil { return }
        let liveFallback = CameraStreamAddress.parse(Net.str(camera.raw, "url"))
        inFlight[cameraID] = Task { [weak self] in
            defer { self?.inFlight.removeValue(forKey: cameraID) }
            do {
                let response = try await Net.shared.queryJSON(
                    "SIPAIIS_Visual/work/camera/getCameraPreview.do",
                    ["indexCode": cameraID, "type": "hikvision", "previewType": "rtsp"]
                )
                let address = try CameraStreamAddress.fromResponse(response, liveFallback: liveFallback)
                guard CameraStreamAddress.isRTSP(address) else { return nil }
                self?.cached[cameraID] = (address, Date())
                return address
            } catch {
                return nil
            }
        }
    }

    func storePrefetched(cameraID: String, url: URL) {
        guard !cameraID.isEmpty, CameraStreamAddress.isRTSP(url) else { return }
        cached[cameraID] = (url, Date())
    }

    func consume(cameraID: String) async -> URL? {
        guard !cameraID.isEmpty else { return nil }
        if let hit = cached.removeValue(forKey: cameraID), Date().timeIntervalSince(hit.at) < 25 {
            return hit.url
        }
        if let task = inFlight[cameraID], let url = await task.value {
            cached.removeValue(forKey: cameraID)
            return url
        }
        return nil
    }
}

@MainActor
private enum CameraUserPreferences {
    private static let mutedKey = "com.patrol.checkin.camera.isMuted"
    private static let hwDecodeKey = "com.patrol.checkin.camera.preferHardwareDecode"
    private static let fillFullscreenKey = "com.patrol.checkin.camera.fillFullscreen"

    static var isMuted: Bool {
        get { UserDefaults.standard.bool(forKey: mutedKey) }
        set { UserDefaults.standard.set(newValue, forKey: mutedKey) }
    }

    static var preferHardwareDecode: Bool {
        get { UserDefaults.standard.bool(forKey: hwDecodeKey) }
        set { UserDefaults.standard.set(newValue, forKey: hwDecodeKey) }
    }

    static var fillFullscreen: Bool {
        get {
            if UserDefaults.standard.object(forKey: fillFullscreenKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: fillFullscreenKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: fillFullscreenKey) }
    }

    static var favoriteStorageKey: String {
        "com.patrol.checkin.favoriteCameras.\(Net.server).\(Net.shared.userid)"
    }

    static var recentStorageKey: String {
        "com.patrol.checkin.recentCameras.\(Net.server).\(Net.shared.userid)"
    }

    static func cameraKey(_ camera: GenericRow) -> String {
        let code = Net.str(camera.raw, "cameraIndexCode")
        return code.isEmpty ? camera.id : code
    }

    static func favoriteKeys() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: favoriteStorageKey) ?? [])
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
        UserDefaults.standard.set(Array(set), forKey: favoriteStorageKey)
        return nowFavorite
    }

    static func recentKeys() -> [String] {
        UserDefaults.standard.stringArray(forKey: recentStorageKey) ?? []
    }

    static func recordRecent(_ camera: GenericRow) {
        let key = cameraKey(camera)
        guard !key.isEmpty else { return }
        var list = recentKeys().filter { $0 != key }
        list.insert(key, at: 0)
        if list.count > 6 { list = Array(list.prefix(6)) }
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
    private let diskDirectory: URL?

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
                  let url = fileURL(for: key) else { continue }
            loadingKeys.insert(key)
            pairs.append((key, url))
            if pairs.count >= 40 { break }
        }
        guard !pairs.isEmpty else { return }
        Task.detached(priority: .utility) { [weak self] in
            var loaded: [(String, UIImage)] = []
            for (key, url) in pairs {
                if let data = try? Data(contentsOf: url), let img = UIImage(data: data) {
                    loaded.append((key, img))
                }
            }
            let finishedKeys = pairs.map(\.0)
            await MainActor.run {
                guard let self else { return }
                for key in finishedKeys { self.loadingKeys.remove(key) }
                guard !loaded.isEmpty else { return }
                for (key, img) in loaded {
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
        let targetURL = fileURL(for: key)
        Task.detached(priority: .utility) { [weak self] in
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
            if let targetURL, let jpeg = resized.jpegData(compressionQuality: 0.72) {
                try? jpeg.write(to: targetURL, options: .atomic)
            }
            await MainActor.run {
                guard let self else { return }
                let cost = Int(targetSize.width * targetSize.height * 4)
                self.memory.setObject(resized, forKey: key as NSString, cost: max(1, cost))
                self.revision &+= 1
            }
        }
    }

    func clear() {
        memory.removeAllObjects()
        loadingKeys.removeAll()
        revision &+= 1
        let dir = diskDirectory
        Task.detached(priority: .utility) {
            guard let dir else { return }
            let fm = FileManager.default
            if let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for url in entries { try? fm.removeItem(at: url) }
            }
        }
    }
}

/// Real-time verified camera availability store (never trusts DB `active=1` as online).
/// Performs bounded lightweight JSON `getCameraPreview.do` probes (0 RTSP channels opened)
/// and records live playback success/failure so offline cameras are accurately flagged & sunk to bottom.
@MainActor
final class CameraReachabilityStore: ObservableObject {
    static let shared = CameraReachabilityStore()

    private struct Entry {
        let isOnline: Bool
        let updatedAt: Date
    }

    @Published private(set) var revision = 0
    @Published private(set) var isProbing = false

    private var entries: [String: Entry] = [:]
    private var activeProbeTask: Task<Void, Never>?
    private let onlineTTL: TimeInterval = 8 * 60
    private let offlineTTL: TimeInterval = 5 * 60

    private init() {}

    private func storageKey(for camera: GenericRow) -> String {
        let key = CameraUserPreferences.cameraKey(camera)
        guard !key.isEmpty else { return "" }
        return "\(Net.server)|\(key)"
    }

    func effectiveOnlineState(for camera: GenericRow) -> Bool? {
        let staticState = VideoCatalogScreen.resolveOnlineState(camera)
        if staticState == false { return false }
        let skey = storageKey(for: camera)
        if !skey.isEmpty, let entry = entries[skey] {
            let ttl = entry.isOnline ? onlineTTL : offlineTTL
            if Date().timeIntervalSince(entry.updatedAt) < ttl {
                return entry.isOnline
            }
        }
        return staticState
    }

    func mark(_ camera: GenericRow, online: Bool) {
        let skey = storageKey(for: camera)
        guard !skey.isEmpty else { return }
        let changed = entries[skey]?.isOnline != online
        entries[skey] = Entry(isOnline: online, updatedAt: Date())
        if changed {
            revision &+= 1
        }
    }

    func clear() {
        activeProbeTask?.cancel()
        activeProbeTask = nil
        entries.removeAll()
        isProbing = false
        revision &+= 1
    }

    func probeCameras(_ cameras: [GenericRow], force: Bool = false) {
        guard !ProcessInfo.processInfo.arguments.contains("--camera-playback-test") else { return }
        let candidates: [GenericRow] = Array(cameras.filter { cam in
            if VideoCatalogScreen.resolveOnlineState(cam) == false { return false }
            let skey = storageKey(for: cam)
            guard !skey.isEmpty else { return false }
            if !force, let entry = entries[skey] {
                let ttl = entry.isOnline ? onlineTTL : offlineTTL
                if Date().timeIntervalSince(entry.updatedAt) < ttl { return false }
            }
            return true
        }.prefix(20))
        guard !candidates.isEmpty else { return }
        let tasks: [(index: Int, code: String, fallback: URL?)] = candidates.enumerated().map { idx, cam in
            let code = Net.str(cam.raw, "cameraIndexCode").trimmingCharacters(in: .whitespacesAndNewlines)
            let fallback = CameraStreamAddress.parse(Net.str(cam.raw, "url"))
            return (idx, code, fallback)
        }
        activeProbeTask?.cancel()
        isProbing = true
        activeProbeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isProbing = false }
            let maxConcurrent = 3
            var nextIndex = 0
            await withTaskGroup(of: (Int, Bool?).self) { group in
                func enqueueNext() {
                    guard nextIndex < tasks.count else { return }
                    let item = tasks[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        let ok = await Self.probeSingle(code: item.code, liveFallback: item.fallback)
                        return (item.index, ok)
                    }
                }
                for _ in 0..<min(maxConcurrent, tasks.count) {
                    enqueueNext()
                }
                for await (idx, online) in group {
                    if Task.isCancelled { break }
                    if let online, candidates.indices.contains(idx) {
                        self.mark(candidates[idx], online: online)
                    }
                    enqueueNext()
                }
            }
        }
    }

    private static func probeSingle(code: String, liveFallback: URL?) async -> Bool? {
        if code.isEmpty {
            guard let liveFallback else { return false }
            return CameraStreamAddress.isRTSP(liveFallback)
        }
        do {
            let response = try await Net.shared.queryJSON(
                "SIPAIIS_Visual/work/camera/getCameraPreview.do",
                ["indexCode": code, "type": "hikvision", "previewType": "rtsp"]
            )
            try Task.checkCancellation()
            let address = try CameraStreamAddress.fromResponse(response, liveFallback: liveFallback)
            if CameraStreamAddress.isRTSP(address) {
                CameraLiveURLPrefetcher.shared.storePrefetched(cameraID: code, url: address)
                return true
            }
            return false
        } catch is CancellationError {
            return nil
        } catch is URLError {
            return nil
        } catch {
            let msg = error.localizedDescription
            if msg.contains("超时") || msg.contains("繁忙") || msg.contains("网络") || msg.contains("登录") {
                return nil
            }
            return false
        }
    }
}

struct VideoCatalogScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var thumbCache = CameraThumbnailCache.shared
    @ObservedObject private var reachability = CameraReachabilityStore.shared
    @State private var query = ""
    @State private var selectedUnitID: String?
    @State private var rows: [GenericRow] = []
    @State private var totalCount: Int?
    @State private var selectedCamera: GenericRow?
    @State private var page = 0
    @State private var hasMore = true
    @State private var busy = false
    @State private var error: String?
    @State private var loadedQuery = ""
    @State private var loadedUnit = ""
    @State private var loadID = UUID()
    @State private var favoriteKeys: Set<String> = []
    @State private var recentKeys: [String] = []
    @State private var showFavoritesOnly = false
    @State private var catalogCache: [String: [GenericRow]] = [:]
    @State private var totalCache: [String: Int] = [:]
    @State private var lastViewedCameraID: String?
    @State private var lastSessionUsedFullscreen = false
    @State private var showQuadWall = false

    private var activeUnitID: String {
        selectedUnitID ?? app.unit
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

    private var displayedRows: [GenericRow] {
        _ = reachability.revision
        let base = showFavoritesOnly ? rows.filter { isFavorite($0) } : rows
        let onlineFavs = base.filter { isFavorite($0) && cameraOnlineState($0) == true }
        let unknownFavs = base.filter { isFavorite($0) && cameraOnlineState($0) == nil }
        let onlineRest = base.filter { !isFavorite($0) && cameraOnlineState($0) == true }
        let unknownRest = base.filter { !isFavorite($0) && cameraOnlineState($0) == nil }
        let offlineFavs = base.filter { isFavorite($0) && cameraOnlineState($0) == false }
        let offlineRest = base.filter { !isFavorite($0) && cameraOnlineState($0) == false }
        return onlineFavs + unknownFavs + onlineRest + unknownRest + offlineFavs + offlineRest
    }

    private var recentCameras: [GenericRow] {
        guard query.isEmpty && !showFavoritesOnly else { return [] }
        let lookup = Dictionary(rows.map { (cameraKey($0), $0) }, uniquingKeysWith: { first, _ in first })
        return recentKeys.compactMap { lookup[$0] }
    }

    private var loadedFavoriteCount: Int {
        rows.reduce(0) { $0 + (isFavorite($1) ? 1 : 0) }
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

    private func toggleFavorite(_ camera: GenericRow) {
        Haptics.selection()
        CameraUserPreferences.toggleFavorite(camera)
        favoriteKeys = CameraUserPreferences.favoriteKeys()
    }

    private func openCamera(_ camera: GenericRow) {
        CameraLiveURLPrefetcher.shared.prefetch(camera: camera)
        CameraUserPreferences.recordRecent(camera)
        lastViewedCameraID = camera.id
        lastSessionUsedFullscreen = false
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
        VStack(spacing: 0) {
            BlueHeader(
                title: "视频监控",
                trailing: displayedRows.count >= 2 ? AnyView(
                    Button {
                        Haptics.selection()
                        showQuadWall = true
                    } label: {
                        HeaderGlassPill {
                            HStack(spacing: 4) {
                                Image(systemName: "square.grid.2x2")
                                    .font(.caption.weight(.semibold))
                                Text("四分屏")
                                    .font(.caption.weight(.semibold))
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                        }
                        .frame(minHeight: 44)
                    }
                    .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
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
            ScrollViewReader { scrollProxy in
            List {
                Section {
                    ForEach(displayedRows) { camera in
                        let fav = isFavorite(camera)
                        let onlineState = cameraOnlineState(camera)
                        HStack(spacing: 10) {
                            Button {
                                openCamera(camera)
                            } label: {
                                HStack(spacing: 12) {
                                    let thumb = thumbCache.cachedImage(for: camera)
                                    ZStack(alignment: .bottomTrailing) {
                                        if let thumb {
                                            Image(uiImage: thumb)
                                                .resizable()
                                                .scaledToFill()
                                                .frame(width: 56, height: 38)
                                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                                .overlay(
                                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                        .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                                                )
                                                .overlay(alignment: .topLeading) {
                                                    if fav {
                                                        Image(systemName: "star.fill")
                                                            .font(.system(size: 8.5, weight: .bold))
                                                            .foregroundStyle(.white)
                                                            .padding(3)
                                                            .background(Color.orange, in: Circle())
                                                            .padding(3)
                                                    }
                                                }
                                        } else {
                                            Image(systemName: fav ? "star.circle.fill" : "video.fill")
                                                .font(.subheadline)
                                                .foregroundStyle(fav ? Color.orange : Color.accentColor)
                                                .frame(width: 56, height: 38)
                                                .background(
                                                    (fav ? Color.orange : Color.accentColor).opacity(0.10),
                                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                )
                                        }
                                        if let onlineState {
                                            Circle()
                                                .fill(onlineState ? Color.green : Color.gray)
                                                .frame(width: 9, height: 9)
                                                .overlay(Circle().stroke(C.surface, lineWidth: 1.5))
                                                .offset(x: 2, y: 2)
                                        }
                                    }
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(camera.title)
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(onlineState == false ? .secondary : .primary)
                                            .multilineTextAlignment(.leading)
                                        HStack(spacing: 6) {
                                            if let plantLabel = cameraPlantName(camera), activeOrgUnit?.isAggregate == true {
                                                Text(plantLabel)
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                            }
                                            if let onlineState {
                                                Text(onlineState ? "在线" : "离线")
                                                    .font(.caption2.weight(.semibold))
                                                    .foregroundStyle(onlineState ? C.okGreen : C.sub)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 1.5)
                                                    .background((onlineState ? C.okGreen : C.sub).opacity(0.12), in: Capsule())
                                            }
                                        }
                                    }
                                    Spacer(minLength: 4)
                                }
                                .opacity(onlineState == false ? 0.65 : 1.0)
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Button {
                                toggleFavorite(camera)
                            } label: {
                                Image(systemName: fav ? "star.fill" : "star")
                                    .font(.subheadline)
                                    .foregroundStyle(fav ? Color.orange : Color.secondary.opacity(0.65))
                                    .frame(width: 34, height: 34)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(fav ? "取消收藏" : "收藏置顶")

                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .id(camera.id)
                        .onAppear {
                            if !showFavoritesOnly && hasMore && !busy && camera.id == displayedRows.last?.id {
                                Task { await load(first: false) }
                            }
                        }
                    }
                    if busy {
                        ProgressView().frame(maxWidth: .infinity).accessibilityLabel("正在加载摄像头")
                    } else if let error {
                        VStack(alignment: .leading, spacing: 10) {
                            Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
                            Button("重试") { Task { await load(first: true) } }
                        }
                    } else if displayedRows.isEmpty {
                        Label(
                            showFavoritesOnly ? "暂无收藏的摄像头，点击列表右侧星标即可置顶"
                                : (query.isEmpty ? "暂无摄像头" : "未找到匹配的摄像头"),
                            systemImage: showFavoritesOnly ? "star.slash" : "video.slash"
                        )
                        .foregroundStyle(.secondary)
                    }
                    if hasMore && !rows.isEmpty && !showFavoritesOnly && !busy {
                        Button("加载更多") { Task { await load(first: false) } }
                    }
                } header: {
                    if !displayedRows.isEmpty {
                        let onlineCnt = displayedRows.filter { cameraOnlineState($0) == true }.count
                        let offlineCnt = displayedRows.filter { cameraOnlineState($0) == false }.count
                        HStack(spacing: 6) {
                            Text(showFavoritesOnly ? "已收藏监控" : "监控点位")
                            if reachability.isProbing {
                                ProgressView().scaleEffect(0.65)
                            }
                            Spacer()
                            if showFavoritesOnly {
                                Text("\(displayedRows.count) 路").monospacedDigit()
                            } else if onlineCnt > 0 || offlineCnt > 0 {
                                Text("在线 \(onlineCnt) · 离线 \(offlineCnt)").monospacedDigit()
                            } else if let totalCount, totalCount > rows.count {
                                Text("已加载 \(rows.count) / 共 \(totalCount) 路").monospacedDigit()
                            } else {
                                Text("共 \(displayedRows.count) 路").monospacedDigit()
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .hideScrollBackground()
            .background(C.bg)
            .softScrollEdges(.vertical)
            .refreshable { await load(first: true) }
            .dismissKeyboardOnDrag()
            .onChange(of: selectedCamera == nil) { isClosed in
                guard isClosed, lastSessionUsedFullscreen, let targetID = lastViewedCameraID else { return }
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
                cameras: displayedRows,
                plantName: cameraPlantName(camera) ?? activeOrgUnit?.name ?? app.unitName,
                unitId: activeUnitID,
                onClose: {
                    loadLocalPrefs()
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
            if error == nil && loadedUnit == activeUnitID && loadedQuery == trimmed {
                return
            }
            if !trimmed.isEmpty {
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled else { return }
            }
            await load(first: true)
        }
        .onAppear {
            loadLocalPrefs()
            thumbCache.preload(cameras: rows)
            if !rows.isEmpty {
                reachability.probeCameras(rows, force: false)
            }
            CameraStreamPlayer.prewarm()
        }
        .fullScreenCover(isPresented: $showQuadWall) {
            QuadCameraWallScreen(
                unitID: activeUnitID,
                cameras: displayedRows,
                onOpenDetail: { camera in
                    showQuadWall = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        openCamera(camera)
                    }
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
                                Circle()
                                    .fill(onlineState ? Color.green : Color.gray)
                                    .frame(width: 6, height: 6)
                            } else {
                                Image(systemName: "clock.arrow.circlepath")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(C.bar)
                            }
                            Text(camera.title)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(onlineState == false ? .secondary : .primary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .liquidGlassChip(selected: false)
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
        }
        .background(C.bg)
    }

    private var unitFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(app.orgUnits) { node in
                    let isSelected = activeUnitID == node.id
                    Button {
                        guard activeUnitID != node.id else { return }
                        Haptics.selection()
                        selectedUnitID = node.id
                    } label: {
                        HStack(spacing: 4) {
                            if node.isAggregate {
                                Text("全部·")
                                    .font(.caption.weight(.semibold))
                            }
                            Text(node.name)
                                .font(.caption.weight(isSelected ? .semibold : .regular))
                        }
                        .foregroundStyle(isSelected ? .white : .primary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .liquidGlassChip(selected: isSelected)
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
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
        if !unitId.isEmpty, let matched = app.orgUnits.first(where: { $0.id == unitId }) {
            return matched.name
        }
        return nil
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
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
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除搜索")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .adaptiveSearchField()

            Button {
                Haptics.selection()
                showFavoritesOnly.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: showFavoritesOnly ? "star.fill" : "star")
                        .font(.subheadline)
                    Text(loadedFavoriteCount > 0 ? "收藏 \(loadedFavoriteCount)" : "收藏")
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                }
                .foregroundStyle(showFavoritesOnly ? .white : .orange)
                .padding(.horizontal, 13)
                .padding(.vertical, 9)
                .liquidGlassChip(selected: showFavoritesOnly, tint: .orange)
            }
            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
            .accessibilityLabel(showFavoritesOnly ? "显示全部摄像头" : "只看收藏摄像头")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(C.bg)
    }

    private struct Search: Equatable {
        let unit: String
        let query: String
    }

    private func load(first: Bool) async {
        guard first || !busy else { return }
        let id = UUID()
        loadID = id
        defer { if loadID == id { busy = false } }
        error = nil
        let next = first ? 1 : page + 1
        let unit = activeUnitID
        let search = first ? query.trimmingCharacters(in: .whitespacesAndNewlines) : loadedQuery
        let cacheKey = "\(unit)|\(search)"
        if first && (unit != loadedUnit || search != loadedQuery) {
            if let cached = catalogCache[cacheKey], !cached.isEmpty {
                rows = cached
                totalCount = totalCache[cacheKey]
            } else {
                rows = []
                totalCount = nil
            }
            hasMore = false
        }
        let hasInstantCache = first && (!rows.isEmpty || (loadedUnit == unit && loadedQuery == search && error == nil))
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
            var results = first ? [] : rows
            var seen = Set(results.map(\.id))
            for (index, item) in data.enumerated() {
                let base = GenericRow.from(item, index: (next - 1) * 30 + index)
                let code = Net.str(item, "cameraIndexCode")
                let row = (base.id.hasPrefix("row-") && !code.isEmpty)
                    ? GenericRow(id: code, title: base.title, subtitle: base.subtitle, status: base.status, raw: base.raw)
                    : base
                if seen.insert(row.id).inserted { results.append(row) }
            }
            rows = results
            thumbCache.preload(cameras: results)
            reachability.probeCameras(results, force: first)
            loadedUnit = unit
            loadedQuery = search
            page = next
            let total = response["total"] != nil ? Net.int(response, "total") : nil
            totalCount = total
            if first {
                catalogCache[cacheKey] = results
                if let total { totalCache[cacheKey] = total }
            }
            hasMore = total == nil ? data.count == 30 : next * 30 < (total ?? 0)
        } catch {
            if !Task.isCancelled, loadID == id, !hasInstantCache || rows.isEmpty { self.error = error.localizedDescription }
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
    let revision: UUID
}

private final class CameraVLCLogStore: NSObject, VLCLibraryLogReceiverProtocol {
    static let shared = CameraVLCLogStore()
    private let lock = NSLock()
    private var installed = false
    private var capturing = true
    private var lines: [String] = []

    func installIfNeeded() {
        lock.lock()
        let shouldInstall = !installed
        installed = true
        lock.unlock()
        guard shouldInstall else { return }
        let library = VLCLibrary.shared()
        library.debugLogging = true
        library.debugLoggingLevel = 2
        library.debugLoggingTarget = self
    }

    func setCapturing(_ enabled: Bool) {
        lock.lock()
        capturing = enabled
        lock.unlock()
    }

    func reset() {
        lock.lock()
        capturing = true
        lines.removeAll(keepingCapacity: true)
        lock.unlock()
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

    func handleMessage(_ message: String, debugLevel level: Int32) {
        lock.lock()
        let shouldCapture = capturing || level >= 3
        lock.unlock()
        guard shouldCapture else { return }
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lock.lock()
        lines.append("[\(level)] \(trimmed)")
        if lines.count > 120 { lines.removeFirst(lines.count - 120) }
        lock.unlock()
    }
}

/// High-frequency stream telemetry isolated from `CameraPlaybackController` so 2Hz replay ticks,
/// live bitrate refreshes, and 1Hz auto-tour countdowns NEVER rebuild `CameraDetail` or flicker menus/HUDs.
@MainActor
private final class CameraStreamTelemetry: ObservableObject {
    @Published var replayElapsedSeconds: Double = 0
    @Published var videoResolutionText = ""
    @Published var bitrateText = ""
    @Published var tourCountdown: Int = 0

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

    func captureSnapshot(completion: @escaping (Result<UIImage, Error>) -> Void) {
        guard let coordinator else {
            completion(.failure(APIError.message("当前未在播放画面")))
            return
        }
        coordinator.captureSnapshot(completion: completion)
    }

    func captureLightweightThumbnail(completion: @escaping (UIImage?) -> Void) {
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
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .liquidGlassMedia(
                        in: Capsule(),
                        tint: Color.black.opacity(0.26),
                        interactive: false,
                        fallbackFill: Color.black.opacity(0.50)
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

private struct CameraReplayTimelineBar: View {
    @ObservedObject var telemetry: CameraStreamTelemetry
    let start: Date
    let end: Date
    let replayAnchor: Date
    let pendingJumpTarget: Date?
    let darkBackground: Bool
    @Binding var isScrubbing: Bool
    @Binding var scrubFraction: Double
    let onBeginScrub: () -> Void
    let onCommitSeek: (Double) -> Void
    let onCancelScrub: () -> Void

    @GestureState private var isDraggingScrubber = false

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
            return start.addingTimeInterval(replaySpan * scrubFraction)
        }
        if let pendingJumpTarget {
            return pendingJumpTarget
        }
        return min(end, max(start, replayAnchor.addingTimeInterval(telemetry.replayElapsedSeconds)))
    }

    private var fraction: Double {
        if isScrubbing { return min(max(scrubFraction, 0), 1) }
        return min(1, max(0, currentDate.timeIntervalSince(start) / replaySpan))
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

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(darkBackground ? Color.white.opacity(0.28) : Color(uiColor: .systemGray4))
                        .frame(height: trackHeight)

                    Capsule()
                        .fill(darkBackground ? Color.white : C.bar)
                        .frame(width: max(trackHeight, filledWidth), height: trackHeight)

                    Circle()
                        .fill(darkBackground ? Color.white : C.bar)
                        .frame(width: thumbSize, height: thumbSize)
                        .shadow(color: Color.black.opacity(darkBackground ? 0.45 : 0.18), radius: 3, y: 1)
                        .position(x: thumbX, y: geo.size.height * 0.5)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .highPriorityGesture(
                    DragGesture(minimumDistance: 0)
                        .updating($isDraggingScrubber) { _, state, _ in
                            state = true
                        }
                        .onChanged { value in
                            if !isScrubbing {
                                isScrubbing = true
                                onBeginScrub()
                            }
                            scrubFraction = min(max(Double(value.location.x / width), 0), 1)
                        }
                        .onEnded { value in
                            let next = min(max(Double(value.location.x / width), 0), 1)
                            scrubFraction = next
                            isScrubbing = false
                            onCommitSeek(next)
                        }
                )
            }
            .frame(height: 28)
            .animation(.easeOut(duration: 0.14), value: isScrubbing)

            Text(Self.clockFormat.string(from: end))
                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                .foregroundStyle(darkBackground ? .white.opacity(0.80) : C.sub)
                .shadow(color: darkBackground ? .black.opacity(0.75) : .clear, radius: 2, y: 1)
        }
        .overlay(alignment: .top) {
            if isScrubbing {
                Text("松手跳转至 " + Self.clockFormat.string(from: currentDate))
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.72), in: Capsule())
                    .offset(y: -30)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.14), value: isScrubbing)
        .onChange(of: isDraggingScrubber) { dragging in
            if !dragging && isScrubbing {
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

/// Rock-solid fullscreen camera switcher drawer (zero flicker, never auto-closes on HUD timer).
private struct FullscreenCameraDrawer: View {
    let cameras: [GenericRow]
    let activeCameraID: String
    var leadingInset: CGFloat = 14
    var bottomInset: CGFloat = 12
    let onSelect: (GenericRow) -> Void
    let onClose: () -> Void

    @ObservedObject private var reachability = CameraReachabilityStore.shared

    private var sortedCameras: [GenericRow] {
        _ = reachability.revision
        let online = cameras.filter { reachability.effectiveOnlineState(for: $0) != false }
        let offline = cameras.filter { reachability.effectiveOnlineState(for: $0) == false }
        return online + offline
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
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(Color.white.opacity(0.10)).frame(height: 0.6)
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
                                        Circle()
                                            .fill(onlineState == false ? Color.gray : Color.green)
                                            .frame(width: 7, height: 7)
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
                    .onAppear {
                        proxy.scrollTo(activeCameraID, anchor: .center)
                    }
                }
            }
            .frame(width: 280)
            .frame(maxHeight: .infinity)
            .background(.ultraThinMaterial)
            .background(Color(hex: 0x0D1117).opacity(0.76))
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.8)
            )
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
    @ObservedObject private var motionStore = CameraMotionEventStore.shared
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
    @State private var prefetchedLiveURL: URL?
    @State private var prefetchedLiveAt: Date?
    @State private var playing = false
    @State private var isSeekingReplay = false
    @State private var error: String?
    @State private var diagnostic: String?
    @State private var vlcLogs = ""
    @State private var copiedLogs = false

    @State private var isFullscreen = false
    @State private var fullscreenMounted = false
    @State private var fullscreenAnimProgress: CGFloat = 0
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
    @State private var isScrubbing = false
    @State private var scrubFraction: Double = 0
    @State private var pendingJumpTarget: Date?
    @State private var pendingJumpAccumulated: Int = 0
    @State private var transitionPoster: UIImage?
    @State private var brightnessHUDValue: CGFloat?
    @State private var isLongPressBoosting = false
    @State private var rateBeforeLongPress: Float?
    @State private var tourIntervalSeconds: Int? = nil
    @State private var tourConsecutiveFailures: Int = 0
    @State private var showCameraDrawer = false
    @State private var statusBanner: String?
    @State private var expectedPresetStart: Date?
    @State private var expectedPresetEnd: Date?
    @State private var selectedReplayChipID: String? = "recent-1h"
    @State private var userEditedReplayRange = false
    @State private var prefsInitialized = false
    @State private var isCurrentFavorite = false
    @State private var autoReconnectCount = 0
    @State private var resumeLiveOnForeground = false
    @State private var resumeReplayAnchor: Date?
    @State private var resumeLiveOnAppear = false
    @State private var pendingReplayRate: Float?
    @State private var recentSnapshot: CapturedSnapshot?
    @State private var shareSnapshot: CapturedSnapshot?
    @State private var reportSnapshot: CapturedSnapshot?

    // 纯净 MP4 录制状态
    @State private var isRecordingVideo = false
    @State private var recordingSeconds = 0
    @State private var activeRecorder: CameraMP4Recorder? = nil
    @State private var recordingAttachEventID: String? = nil
    @State private var recordLoopTask: Task<Void, Never>? = nil
    @State private var recordTimerTask: Task<Void, Never>? = nil
    @State private var recentClip: RecordedCameraClip? = nil
    @State private var clipHideTask: Task<Void, Never>? = nil
    @State private var playingClipURL: URL? = nil
    @State private var pausedForClipPreview = false
    @State private var shareClipURL: URL? = nil

    // 本地哨兵动检报警状态
    @State private var motionGuardEnabled = false
    @State private var motionSensitivity: MotionSensitivity = .medium
    @State private var motionAlertSound = true
    @State private var motionAutoRecordClip = true
    @State private var liveMotionScore: Double = 0
    @State private var motionGuardTask: Task<Void, Never>? = nil
    @State private var lastMotionTriggerDate: Date = .distantPast
    @State private var pendingEventReplayJump: Date? = nil

    private var activeRow: GenericRow { currentRow ?? row }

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
        if isScrubbing {
            return start.addingTimeInterval(replaySpan * scrubFraction)
        }
        if let pendingJumpTarget {
            return pendingJumpTarget
        }
        return min(end, max(start, replayAnchor.addingTimeInterval(controller.telemetry.replayElapsedSeconds)))
    }

    private var replayResumeAnchor: Date? {
        guard mode == .replay else { return nil }
        let current = currentReplayDate
        if end.timeIntervalSince(current) <= 5 { return start }
        return current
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
            let useFullscreenStage = fullscreenMounted || isWindowLandscape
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
                .opacity(useFullscreenStage ? 0 : 1)
                .allowsHitTesting(!useFullscreenStage)
                .accessibilityHidden(useFullscreenStage)

                // Layer 2: Solid black cinema backdrop during fullscreen / landscape rotation.
                Color.black
                    .frame(width: fullW, height: fullH)
                    .position(x: fullCenterX, y: fullCenterY)
                    .opacity(useFullscreenStage ? 1 : 0)
                    .allowsHitTesting(useFullscreenStage)

                // Layer 3: Single stably-mounted player & native-landscape fullscreen HUD (mounts=1, zero stream reconnect!).
                ZStack {
                    videoStage(isStageFullscreen: useFullscreenStage, leadingInset: landLeading)
                        .frame(width: stageW, height: stageH)

                    if isFullscreen && fullscreenMounted {
                        Group {
                            if isFullscreenLocked {
                                fullscreenLockedOverlay
                                    .padding(.leading, landLeading)
                                    .padding(.trailing, landTrailing)
                            } else if (playing || isSeekingReplay) && showHUD {
                                fullscreenHUD(leadingInset: landLeading, trailingInset: landTrailing, bottomInset: landBottom)
                            } else {
                                fullscreenMinimalOverlay
                                    .padding(.leading, landLeading)
                                    .padding(.trailing, landTrailing)
                                    .padding(.bottom, landBottom - 8)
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
                                    withAnimation(.easeOut(duration: 0.18)) {
                                        showCameraDrawer = false
                                    }
                                    switchCamera(to: cam)
                                },
                                onClose: {
                                    withAnimation(.easeOut(duration: 0.18)) {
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

                        if isLongPressBoosting || brightnessHUDValue != nil {
                            feedbackHUDView
                                .padding(.leading, landLeading)
                                .padding(.trailing, landTrailing)
                                .zIndex(30)
                        }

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
                if !useFullscreenStage {
                    if let snapshot = recentSnapshot {
                        snapshotPreviewCard(snapshot)
                            .frame(width: screenGeo.size.width, height: screenGeo.size.height)
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                    } else if let clip = recentClip {
                        recordedClipPreviewCard(clip)
                            .frame(width: screenGeo.size.width, height: screenGeo.size.height)
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                    }

                    if isLongPressBoosting || brightnessHUDValue != nil {
                        feedbackHUDView
                            .frame(width: screenGeo.size.width, height: screenGeo.size.height)
                    }

                    if let statusBanner {
                        statusBannerView(statusBanner)
                            .frame(width: screenGeo.size.width, height: screenGeo.size.height)
                    }
                }
            }
            .coordinateSpace(name: "cameraDetailRoot")
            .onPreferenceChange(CameraSlotFrameKey.self) { rect in
                guard !fullscreenMounted, !isFullscreen, screenGeo.size.height >= screenGeo.size.width else { return }
                guard rect.width > 1, rect.height > 1 else { return }
                if abs(portraitSlotRect.minY - rect.minY) > 0.5
                    || abs(portraitSlotRect.width - rect.width) > 0.5
                    || abs(portraitSlotRect.height - rect.height) > 0.5 {
                    portraitSlotRect = rect
                }
            }
            .onAppear { updatePortraitWidth(screenGeo.size) }
            .onChange(of: screenGeo.size) { updatePortraitWidth($0) }
        }
        .background(FullscreenPopGestureGuard(disabled: fullscreenMounted))
        .hideTabBar()
        .hideSystemNavBar()
        .statusBar(hidden: isFullscreen)
        .onChange(of: playing) { isPlaying in
            UIApplication.shared.isIdleTimerDisabled = isPlaying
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
            stopVideoRecording(silent: true)
            stopMotionGuard()
            stopAutoTour(silent: true)
            exitFullscreenIfNeeded()
            lastStreamURL = nil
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
                    preferredProfile = CameraUserPreferences.preferHardwareDecode ? .rtspTCPHardware : .rtspTCPSoftware
                    fillFullscreen = CameraUserPreferences.fillFullscreen
                }
                if let initialStreamURL, CameraStreamAddress.isRTSP(initialStreamURL) {
                    prefetchedLiveURL = initialStreamURL
                    prefetchedLiveAt = Date()
                }
                if startInFullscreen && !isFullscreen {
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    withTransaction(tx) {
                        isFullscreen = true
                        fullscreenMounted = true
                        fullscreenAnimProgress = 1.0
                        showHUD = true
                    }
                    AppOrientationDelegate.enterLandscape()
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
        .onChange(of: scenePhase) { phase in
            if phase == .background && (session != nil || playing || isSeekingReplay || isRecordingVideo || motionGuardEnabled) {
                stopVideoRecording(silent: true)
                stopMotionGuard()
                stopAutoTour(silent: true)
                resumeLiveOnForeground = (isLiveMode && !Self.isCameraUITest && !controller.isPaused)
                resumeReplayAnchor = (mode == .replay && !Self.isCameraUITest && !controller.isPaused) ? currentReplayDate : nil
                UIApplication.shared.isIdleTimerDisabled = false
                exitFullscreenIfNeeded()
                reset()
            } else if phase == .active {
                if resumeLiveOnForeground {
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
            }
        }
        .onAppear {
            if !Self.isCameraUITest {
                FloatingCameraPIPManager.shared.dismiss()
            }
            if resumeLiveOnAppear && isLiveMode && !Self.isCameraUITest && request == nil {
                resumeLiveOnAppear = false
                startPlayback()
            }
        }
        .onDisappear {
            stopVideoRecording(silent: true)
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
            stopAutoTour(silent: true)
            resumeLiveOnForeground = false
            resumeReplayAnchor = nil
            UIApplication.shared.isIdleTimerDisabled = false
            exitFullscreenIfNeeded()
            reset()
        }
        .sheet(item: $shareSnapshot) { snap in
            CameraShareSheet(image: snap.image)
        }
        .sheet(isPresented: Binding(get: { playingClipURL != nil }, set: { if !$0 { playingClipURL = nil } })) {
            if let url = playingClipURL {
                CameraClipPlayerSheet(url: url)
                    .ignoresSafeArea()
            }
        }
        .onChange(of: playingClipURL != nil) { isPlayingClip in
            if isPlayingClip {
                if playing && !controller.isPaused {
                    pausedForClipPreview = true
                    controller.togglePause()
                }
            } else if pausedForClipPreview {
                pausedForClipPreview = false
                if playing && controller.isPaused {
                    controller.togglePause()
                }
            }
        }
        .sheet(isPresented: Binding(get: { shareClipURL != nil }, set: { if !$0 { shareClipURL = nil } })) {
            if let url = shareClipURL {
                CameraFileShareSheet(items: [url])
            }
        }
        .push(item: $reportSnapshot) { snap in
            FaultReportScreen(
                initialDescription: snap.defaultDescription,
                initialPhotos: [snap.image],
                unitOverride: unitId,
                unitNameOverride: plantName
            )
        }
    }

    private func minimizeToFloatingPIP() {
        guard isLiveMode, let url = lastStreamURL else {
            showBanner("仅实时监控支持开启悬浮小窗")
            return
        }
        stopVideoRecording(silent: true)
        stopMotionGuard()
        Haptics.light()
        let camRow = activeRow
        let camList = cameras
        let plant = plantName.isEmpty ? "厂区监控" : plantName
        let uid = unitId
        let useSoft = (preferredProfile == .rtspTCPSoftware)
        let wasFullscreen = isFullscreen || fullscreenMounted
        exitFullscreenIfNeeded()
        // 先停止当前播放器释放海康 NVR 并发通道，再开启悬浮小窗避免双路冲突卡顿
        reset()
        let finishDismiss = {
            if let onClose {
                onClose()
            } else {
                dismiss()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                FloatingCameraPIPManager.shared.present(
                    camera: camRow,
                    cameras: camList,
                    plantName: plant,
                    unitId: uid,
                    url: url,
                    preferSoftwareDecode: useSoft
                )
            }
        }
        if wasFullscreen {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                finishDismiss()
            }
        } else {
            finishDismiss()
        }
    }

    private var feedbackHUDView: some View {
        VStack {
            if let brightness = brightnessHUDValue {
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
                    Text("\(Self.speedLabel(controller.rate)) 快进中")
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
        .padding(.top, isFullscreen ? 54 : 74)
        .allowsHitTesting(false)
        .environment(\.colorScheme, .dark)
    }

    private func statusBannerView(_ text: String) -> some View {
        VStack {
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
                .padding(.bottom, isFullscreen ? 72 : 28)
        }
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    private func videoStage(isStageFullscreen: Bool, leadingInset: CGFloat = 16) -> some View {
        ZStack {
            Color.black

            // Native UIKit UIScrollView zoom/pan & gestures inside CameraStreamPlayer: 120Hz hardware-accelerated, zero SwiftUI re-renders.
            CameraStreamPlayer(
                session: session,
                controller: controller,
                fillScreen: isStageFullscreen && fillFullscreen,
                isFullscreen: isStageFullscreen,
                isLocked: isFullscreen && isFullscreenLocked,
                canSwipeCamera: canSwitchCameras && !Self.isCameraUITest,
                canBoostReplay: mode == .replay && playing && !controller.isPaused && !Self.isCameraUITest,
                onSingleTap: {
                    if isFullscreen && isFullscreenLocked {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showLockHint.toggle()
                        }
                        if showLockHint { scheduleLockHintHide() } else { lockHintTask?.cancel() }
                    } else if playing || isSeekingReplay {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showHUD.toggle()
                        }
                        if showHUD {
                            scheduleHUDHide()
                        } else {
                            hudHideTask?.cancel()
                        }
                    }
                },
                onDoubleTap: {
                    if (playing || isSeekingReplay) && !(isFullscreen && isFullscreenLocked) {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showHUD = true
                        }
                        scheduleHUDHide()
                    }
                },
                onSwipeCamera: { delta in
                    stepCamera(by: delta)
                },
                onBrightnessChange: { value, active in
                    handleBrightnessChange(value, active: active)
                },
                onReplayBoostChange: { active in
                    handleReplayBoostChange(active)
                },
                onLiveStall: { revision in
                    handleLiveStall(revision: revision)
                }
            ) { revision, failure, detail, logs in
                guard let current = request, current.revision == revision else { return }
                if let failure {
                    if current.allowFallback,
                       let host = lastStreamURL?.host,
                       host != "127.0.0.1", host != "localhost" {
                        let fallbackProfile: StreamProfile = current.profile == .rtspTCPSoftware
                            ? .rtspTCPHardware : .rtspTCPSoftware
                        session = nil
                        playing = false
                        error = nil
                        diagnostic = nil
                        preferredProfile = fallbackProfile
                        if !Self.isCameraUITest {
                            CameraUserPreferences.preferHardwareDecode = (fallbackProfile == .rtspTCPHardware)
                        }
                        request = Request(mode: current.mode, start: current.start, end: current.end,
                                          profile: fallbackProfile, allowFallback: false)
                        return
                    }
                    if isRecordingVideo { stopVideoRecording(silent: true) }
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
                    error = failure
                    diagnostic = detail
                    vlcLogs = logs
                    copiedLogs = false
                    handleTourCameraFailure()
                } else {
                    playing = true
                    isSeekingReplay = false
                    autoReconnectCount = 0
                    tourConsecutiveFailures = 0
                    error = nil
                    diagnostic = nil
                    vlcLogs = ""
                    if current.mode == .live && !Self.isCameraUITest {
                        CameraReachabilityStore.shared.mark(activeRow, online: true)
                    }
                    if transitionPoster != nil {
                        withAnimation(.easeOut(duration: 0.22)) {
                            transitionPoster = nil
                        }
                    }
                    controller.coordinator?.setMuted(controller.isMuted)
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

            if !playing && error == nil && request != nil && !Self.isCameraUITest, let poster = transitionPoster {
                Image(uiImage: poster)
                    .resizable()
                    .aspectRatio(contentMode: (isFullscreen && fillFullscreen) ? .fill : .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .blur(radius: 3)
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
            } else if request == nil {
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
                ProgressView(hint)
                    .tint(.white).foregroundStyle(.white)
            }

            if playing && (isRecordingVideo || motionGuardEnabled) && !isFullscreenLocked {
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
                                    Text("REC \(CameraMP4Recorder.formatDuration(recordingSeconds))")
                                        .font(.caption2.weight(.bold).monospacedDigit())
                                        .foregroundStyle(.white)
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(Color.black.opacity(0.64), in: Capsule())
                                .overlay(Capsule().strokeBorder(Color(hex: 0xEF4444).opacity(0.65), lineWidth: 0.8))
                            }
                            .buttonStyle(.plain)
                        }
                        if motionGuardEnabled && isLiveMode {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(liveMotionScore > 0.25 ? Color(hex: 0xF97316) : Color(hex: 0x34D399))
                                    .frame(width: 6, height: 6)
                                Text("哨兵值守")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.white)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color.black.opacity(0.56), in: Capsule())
                            .allowsHitTesting(false)
                        }
                        Spacer()
                    }
                    .padding(.top, isStageFullscreen ? 54 : 10)
                    .padding(.leading, isStageFullscreen ? max(16, leadingInset) : 10)
                    Spacer()
                }
                .environment(\.colorScheme, .dark)
            }

            if !isStageFullscreen && playing {
                if showHUD {
                    portraitHUD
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
                                        tint: Color.black.opacity(0.28),
                                        interactive: true,
                                        fallbackFill: Color.black.opacity(0.55)
                                    )
                            }
                            .buttonStyle(AdaptivePressButtonStyle())
                            Spacer()
                        }
                        .padding(10)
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
                                    .frame(width: 22, height: 22)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("关闭截图提示")
                        }
                        HStack(spacing: 6) {
                            Button {
                                Haptics.selection()
                                dismissSnapshotCard()
                                shareSnapshot = snapshot
                            } label: {
                                Label("分享", systemImage: "square.and.arrow.up")
                                    .font(.caption2.weight(.semibold))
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
                                    resumeLiveOnAppear = (isLiveMode && !Self.isCameraUITest && (playing || session != nil) && !controller.isPaused)
                                    exitFullscreenIfNeeded()
                                    reportSnapshot = snapshot
                                } label: {
                                    Label("报异常", systemImage: "exclamationmark.triangle.fill")
                                        .font(.caption2.weight(.semibold))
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
                .frame(maxWidth: 254)
                .liquidGlassMedia(
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous),
                    tint: Color.black.opacity(0.36),
                    interactive: false,
                    fallbackFill: Color.black.opacity(0.78)
                )
                .environment(\.colorScheme, .dark)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, isFullscreen ? 84 : 26)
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
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .liquidGlassMedia(
                            in: Capsule(),
                            tint: Color.black.opacity(0.32),
                            interactive: true,
                            fallbackFill: Color.black.opacity(0.62)
                        )
                    }
                    .buttonStyle(AdaptivePressButtonStyle())
                    .accessibilityLabel("解除全屏防误触锁定")
                    .transition(.opacity)
                }
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            Spacer()
        }
    }

    private var portraitHUD: some View {
        VStack {
            AdaptiveGlassContainer(spacing: 8) {
                HStack {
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
                        tint: Color.black.opacity(0.24),
                        interactive: true,
                        fallbackFill: Color.black.opacity(0.46)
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
                                tint: Color.black.opacity(0.24),
                                interactive: true,
                                fallbackFill: Color.black.opacity(0.46)
                            )
                    }
                    .buttonStyle(AdaptivePressButtonStyle())
                    .accessibilityLabel("全屏播放")
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
        }
        .environment(\.colorScheme, .dark)
    }

    private var fullscreenMinimalOverlay: some View {
        VStack {
            AdaptiveGlassContainer(spacing: 10) {
                HStack(spacing: 10) {
                    Button { exitFullscreen() } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                                .font(.subheadline.weight(.semibold))
                            Text("退出全屏")
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 8)
                        .liquidGlassMedia(
                            in: Capsule(),
                            tint: Color.black.opacity(0.26),
                            interactive: true,
                            fallbackFill: Color.black.opacity(0.48)
                        )
                    }
                    .buttonStyle(AdaptivePressButtonStyle())
                    .accessibilityLabel("退出全屏")

                    if controller.zoomScale > 1.05 {
                        Button {
                            resetZoom()
                        } label: {
                            Text(String(format: "%.1f× 还原", controller.zoomScale))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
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
                            .padding(.vertical, 6)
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
            .padding(.horizontal, 14)
            .padding(.top, 10)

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
                                    Image(systemName: "play.rectangle.on.rectangle.fill")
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
                                        .frame(width: 34, height: 34)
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
                                        .frame(width: 34, height: 34)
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
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            }
        }
    }

    private func fullscreenHUD(leadingInset: CGFloat, trailingInset: CGFloat, bottomInset: CGFloat) -> some View {
        VStack(spacing: 0) {
            AdaptiveGlassContainer(spacing: 10) {
                HStack(spacing: 10) {
                    Button { exitFullscreen() } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 15.5, weight: .semibold))
                            Text("退出")
                                .font(.system(size: 15, weight: .semibold))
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
                    }
                    .buttonStyle(AdaptivePressButtonStyle())
                    .accessibilityLabel("退出全屏")

                    HStack(spacing: 8) {
                        if canSwitchCameras {
                            Button {
                                Haptics.selection()
                                hudHideTask?.cancel()
                                withAnimation(.easeOut(duration: 0.2)) {
                                    showCameraDrawer = true
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Text(activeRow.title)
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                        .frame(maxWidth: 240, alignment: .leading)
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(.white.opacity(0.85))
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("切换摄像头")
                        } else {
                            Text(activeRow.title)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .frame(maxWidth: 260, alignment: .leading)
                        }

                        Text(isLiveMode ? "实时" : "回放")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(isLiveMode ? Color.green.opacity(0.82) : Color.blue.opacity(0.84), in: Capsule())

                        CameraMetricsBadge(telemetry: controller.telemetry, style: .fullscreenInline)
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 40)
                    .liquidGlassMedia(
                        in: Capsule(),
                        tint: Color.black.opacity(0.24),
                        interactive: canSwitchCameras,
                        fallbackFill: Color.black.opacity(0.46)
                    )

                    if controller.zoomScale > 1.05 {
                        Button {
                            resetZoom()
                        } label: {
                            Text(String(format: "%.1f× 还原", controller.zoomScale))
                                .font(.system(size: 13.5, weight: .semibold))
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
                    Spacer()
                }
            }
            .padding(.leading, max(16, leadingInset))
            .padding(.trailing, max(16, trailingInset))
            .padding(.top, 12)
            .padding(.bottom, 12)
            .background(
                LinearGradient(colors: [.black.opacity(0.42), .clear], startPoint: .top, endPoint: .bottom)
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
                AdaptiveGlassContainer(spacing: 9) {
                    HStack(spacing: 9) {
                        HStack(spacing: mode == .replay ? 3 : 5) {
                            hudButton(controller.isPaused ? "play.fill" : "pause.fill", label: controller.isPaused ? "继续播放" : "暂停", iconSize: 18, frameSize: 38) {
                                togglePlayPause()
                                scheduleHUDHide()
                            }
                            if mode == .replay {
                                hudButton("gobackward.15", label: "快退15秒", iconSize: 18, frameSize: 38) {
                                    jumpReplay(by: -15)
                                    scheduleHUDHide()
                                }
                                hudButton("goforward.15", label: "快进15秒", iconSize: 18, frameSize: 38) {
                                    jumpReplay(by: 15)
                                    scheduleHUDHide()
                                }
                                fullscreenSpeedCycleButton
                            }
                            hudButton(controller.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill", label: controller.isMuted ? "取消静音" : "静音", iconSize: 18, frameSize: 38) {
                                toggleMute()
                                scheduleHUDHide()
                            }
                            hudButton("camera.fill", label: "截图", iconSize: 18, frameSize: 38) {
                                takeSnapshot()
                                scheduleHUDHide()
                            }
                            if !Self.isCameraUITest {
                                Button {
                                    toggleVideoRecording()
                                    scheduleHUDHide()
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: isRecordingVideo ? "stop.circle.fill" : "record.circle")
                                            .font(.system(size: 18, weight: .semibold))
                                        if isRecordingVideo {
                                            Text(CameraMP4Recorder.formatDuration(recordingSeconds))
                                                .font(.caption.weight(.bold).monospacedDigit())
                                        }
                                    }
                                    .foregroundStyle(isRecordingVideo ? Color(hex: 0xEF4444) : .white)
                                    .padding(.horizontal, isRecordingVideo ? 7 : 0)
                                    .frame(minWidth: 38, minHeight: 38)
                                    .contentShape(Capsule())
                                }
                                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.88))
                                .accessibilityLabel(isRecordingVideo ? "停止录屏" : "开始录屏")
                            }
                            if !Self.isCameraUITest && isLiveMode && lastStreamURL != nil {
                                hudButton("pip.enter", label: "悬浮小窗", iconSize: 18, frameSize: 38) {
                                    minimizeToFloatingPIP()
                                }
                            }
                            hudButton(controller.zoomScale > 1.05 ? "minus.magnifyingglass" : "plus.magnifyingglass", label: "缩放", iconSize: 18, frameSize: 38) {
                                cycleZoom()
                                scheduleHUDHide()
                            }
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 46)
                        .liquidGlassMedia(
                            in: Capsule(),
                            tint: Color.black.opacity(0.24),
                            interactive: true,
                            fallbackFill: Color.black.opacity(0.46)
                        )

                        Spacer(minLength: 6)

                        if canSwitchCameras {
                            HStack(spacing: 3) {
                                Button { stepCamera(by: -1) } label: {
                                    Image(systemName: "backward.end.fill")
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .frame(width: 36, height: 38)
                                        .contentShape(Circle())
                                }
                                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.88))
                                .accessibilityLabel("上一个摄像头")

                                Button { stepCamera(by: 1) } label: {
                                    Image(systemName: "forward.end.fill")
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .frame(width: 36, height: 38)
                                        .contentShape(Circle())
                                }
                                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.88))
                                .accessibilityLabel("下一个摄像头")

                                if mode == .live && !Self.isCameraUITest {
                                    fullscreenTourCycleButton
                                }
                            }
                            .padding(.horizontal, 7)
                            .frame(height: 46)
                            .liquidGlassMedia(
                                in: Capsule(),
                                tint: Color.black.opacity(0.24),
                                interactive: true,
                                fallbackFill: Color.black.opacity(0.46)
                            )
                        }

                        Button {
                            toggleFullscreenStretch()
                        } label: {
                            Text(fillFullscreen ? "铺满" : "原比例")
                                .font(.system(size: 14, weight: .semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .frame(height: 46)
                                .liquidGlassMedia(
                                    in: Capsule(),
                                    tint: fillFullscreen ? C.bar.opacity(0.55) : Color.black.opacity(0.24),
                                    interactive: true,
                                    fallbackFill: fillFullscreen ? C.bar.opacity(0.75) : Color.black.opacity(0.46)
                                )
                        }
                        .buttonStyle(AdaptivePressButtonStyle())
                        .accessibilityLabel(fillFullscreen ? "切换为原始比例" : "切换为铺满全屏")

                        Button {
                            exitFullscreen()
                        } label: {
                            Image(systemName: "arrow.down.right.and.arrow.up.left")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 46, height: 46)
                                .liquidGlassMedia(
                                    in: Circle(),
                                    tint: Color.black.opacity(0.24),
                                    interactive: true,
                                    fallbackFill: Color.black.opacity(0.46)
                                )
                        }
                        .buttonStyle(AdaptivePressButtonStyle())
                        .accessibilityLabel("退出全屏")
                    }
                }
            }
            .padding(.leading, max(16, leadingInset))
            .padding(.trailing, max(16, trailingInset))
            .padding(.top, 16)
            .padding(.bottom, max(18, bottomInset))
            .background(
                LinearGradient(
                    colors: [.clear, .black.opacity(0.24), .black.opacity(0.56)],
                    startPoint: .top, endPoint: .bottom
                )
            )
        }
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

    private func speedMenu(lightText: Bool) -> some View {
        Menu {
            ForEach(Self.speeds, id: \.self) { speed in
                Button {
                    controller.setRate(speed)
                    showBanner("播放速度 \(Self.speedLabel(speed))")
                    if isFullscreen { scheduleHUDHide() }
                } label: {
                    if abs(controller.rate - speed) < 0.01 {
                        Label(Self.speedLabel(speed), systemImage: "checkmark")
                    } else {
                        Text(Self.speedLabel(speed))
                    }
                }
            }
        } label: {
            Text(Self.speedLabel(controller.rate))
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(lightText ? .white : Color.accentColor)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(lightText ? Color.white.opacity(0.20) : Color.accentColor.opacity(0.12), in: Capsule())
        }
    }

    private static func speedLabel(_ rate: Float) -> String {
        rate == floor(rate) ? "\(Int(rate))×" : String(format: "%.1f×", rate)
    }

    private var fullscreenSpeedCycleButton: some View {
        Button {
            Haptics.selection()
            let cur = controller.rate
            let idx = Self.speeds.firstIndex(where: { abs($0 - cur) < 0.05 }) ?? 1
            let next = Self.speeds[(idx + 1) % Self.speeds.count]
            controller.setRate(next)
            showBanner("播放速度 \(Self.speedLabel(next))")
            scheduleHUDHide()
        } label: {
            Text(Self.speedLabel(controller.rate))
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.22), in: Capsule())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.90))
        .accessibilityLabel("切换回放倍速")
    }

    private var fullscreenTourCycleButton: some View {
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
                Image(systemName: tourIntervalSeconds != nil ? "play.rectangle.on.rectangle.fill" : "play.rectangle.on.rectangle")
                    .font(.system(size: 16.5, weight: .semibold))
                if tourIntervalSeconds != nil {
                    CameraTourCountdownLabel(telemetry: controller.telemetry, prefix: "", suffix: "s")
                        .font(.caption.weight(.semibold).monospacedDigit())
                }
            }
            .foregroundStyle(tourIntervalSeconds != nil ? Color.cyan : .white)
            .padding(.horizontal, tourIntervalSeconds != nil ? 8 : 0)
            .frame(minWidth: 38, minHeight: 38)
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
            darkBackground: darkBackground,
            isScrubbing: $isScrubbing,
            scrubFraction: $scrubFraction,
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
                    liveMotionScore: liveMotionScore,
                    onToggleGuard: { enabled in
                        setMotionGuardEnabled(enabled)
                    },
                    onJumpReplay: { eventTime in
                        jumpToEventReplay(at: eventTime)
                    },
                    onReportEvent: { img, eventTime in
                        reportMotionEvent(image: img, at: eventTime)
                    }
                )
            } else {
            if canSwitchCameras, let idx = currentCameraIndex {
                HStack(spacing: 8) {
                    Button { stepCamera(by: -1) } label: {
                        Label("上一路", systemImage: "chevron.left")
                            .font(.footnote.weight(.medium))
                            .frame(maxWidth: .infinity, minHeight: 34)
                    }
                    .adaptiveGlassButton(prominent: false, tint: C.bar)

                    if mode == .live && !Self.isCameraUITest {
                        tourMenu(compactDark: false, indexText: "\(idx + 1)/\(cameras.count)")
                    } else {
                        Text("\(idx + 1) / \(cameras.count)")
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 46)
                    }

                    Button { stepCamera(by: 1) } label: {
                        HStack(spacing: 4) {
                            Text("下一路")
                            Image(systemName: "chevron.right")
                        }
                        .font(.footnote.weight(.medium))
                        .frame(maxWidth: .infinity, minHeight: 34)
                    }
                    .adaptiveGlassButton(prominent: false, tint: C.bar)
                }
            }

            if playing || isSeekingReplay {
                HStack(spacing: 12) {
                    HStack(spacing: 6) {
                        Circle().fill((isSeekingReplay && !playing) ? C.bar : (controller.isPaused ? .orange : .green)).frame(width: 7, height: 7)
                        Text((isSeekingReplay && !playing) ? "正在跳转…" : (controller.isPaused ? "已暂停" : "正在播放"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier(playing ? "camera-playing" : "camera-seeking")
                    .accessibilityValue("mounts=\(controller.surfaceMountCount)")
                    if !controller.isPaused && playing {
                        CameraMetricsBadge(telemetry: controller.telemetry, style: .portraitSecondary)
                    }
                    Spacer()
                    Button("重连") {
                        startPlayback(anchor: replayResumeAnchor)
                    }
                        .font(.footnote)
                        .accessibilityIdentifier("camera-start")
                    Button("停止播放") {
                        stopAutoTour(silent: true)
                        reset()
                    }
                        .font(.footnote)
                        .foregroundStyle(.red)
                }

                if mode == .replay {
                    VStack(spacing: 10) {
                        replayTimelineBar(darkBackground: false)
                        HStack(spacing: 8) {
                            Button { jumpReplay(by: -15) } label: {
                                Label("-15秒", systemImage: "gobackward.15").font(.footnote)
                            }
                            .adaptiveGlassButton(prominent: false, tint: C.bar)
                            Button { togglePlayPause() } label: {
                                Label(controller.isPaused ? "继续" : "暂停",
                                      systemImage: controller.isPaused ? "play.fill" : "pause.fill")
                                    .font(.footnote)
                            }
                            .adaptiveGlassButton(prominent: false, tint: C.bar)
                            Button { jumpReplay(by: 15) } label: {
                                Label("+15秒", systemImage: "goforward.15").font(.footnote)
                            }
                            .adaptiveGlassButton(prominent: false, tint: C.bar)
                            Spacer()
                            speedMenu(lightText: false)
                        }
                    }
                    .padding(12)
                    .elevatedCard(cornerRadius: 14)
                }
            } else if request != nil && error == nil {
                HStack {
                    Spacer()
                    Button("停止播放") { reset() }
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            if mode == .replay {
                replayQuickPresets
                DateRangeBar(start: $start, end: $end, includesTime: true)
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
                .adaptiveGlassButton(prominent: true, tint: C.bar)
                .controlSize(.large)
                .disabled(start >= end)
            }

            if error != nil {
                HStack(spacing: 16) {
                    Button("重新连接") {
                        startPlayback(anchor: replayResumeAnchor)
                    }
                        .adaptiveGlassButton(prominent: true, tint: C.bar)
                    if let url = lastStreamURL, let vlcURL = externalVLCURL(for: url) {
                        Button("用外部 VLC 打开") { openURL(vlcURL) }
                            .adaptiveGlassButton(prominent: false)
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
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("播放器内核日志")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(copiedLogs ? "已复制" : "复制日志") {
                            UIPasteboard.general.string = "\(diagnostic ?? "")\n\(vlcLogs)"
                            copiedLogs = true
                        }
                        .font(.caption)
                    }
                    Text(vlcLogs)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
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
                tint: C.bar,
                active: false,
                disabled: !playing
            ) {
                takeSnapshot()
            }

            quickToolButton(
                icon: isRecordingVideo ? "stop.circle.fill" : "record.circle",
                title: isRecordingVideo ? CameraMP4Recorder.formatDuration(recordingSeconds) : "录屏",
                tint: C.dangerRed,
                active: isRecordingVideo,
                disabled: !playing && !isRecordingVideo
            ) {
                toggleVideoRecording()
            }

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
                    tint: C.bar,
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
                        dismissClipCard()
                        playingClipURL = clip.fileURL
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
                                    .frame(width: 22, height: 22)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        HStack(spacing: 6) {
                            Button {
                                Haptics.selection()
                                dismissClipCard()
                                playingClipURL = clip.fileURL
                            } label: {
                                Label("播放", systemImage: "play.fill")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(Color.white.opacity(0.22), in: Capsule())
                            }
                            .buttonStyle(TactilePressButtonStyle())

                            Button {
                                Haptics.selection()
                                dismissClipCard()
                                shareClipURL = clip.fileURL
                            } label: {
                                Label("分享微信", systemImage: "square.and.arrow.up")
                                    .font(.caption2.weight(.semibold))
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
                .frame(maxWidth: 280)
                .liquidGlassMedia(
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous),
                    tint: Color.black.opacity(0.38),
                    interactive: false,
                    fallbackFill: Color.black.opacity(0.80)
                )
                .environment(\.colorScheme, .dark)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, isFullscreen ? 84 : 26)
        }
    }

    private func dismissClipCard() {
        clipHideTask?.cancel()
        withAnimation(.easeOut(duration: 0.18)) {
            recentClip = nil
        }
    }

    private func presentClipCard(_ clip: RecordedCameraClip) {
        snapshotHideTask?.cancel()
        recentSnapshot = nil
        clipHideTask?.cancel()
        withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
            recentClip = clip
        }
        clipHideTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 7_500_000_000) } catch { return }
            withAnimation(.easeOut(duration: 0.22)) {
                recentClip = nil
            }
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
        guard !isRecordingVideo, playing else {
            if !playing { showBanner("请先等待画面播放后再开始录屏") }
            return
        }
        let recorder = CameraMP4Recorder()
        do {
            _ = try recorder.start(videoSize: controller.currentVideoSize)
        } catch {
            showBanner(error.localizedDescription)
            return
        }
        Haptics.light()
        activeRecorder = recorder
        recordingAttachEventID = attachToEventID
        isRecordingVideo = true
        recordingSeconds = 0
        let targetW = Int32(recorder.targetSize.width)
        let targetH = Int32(recorder.targetSize.height)
        let capSeconds = maxSeconds ?? 180
        if attachToEventID == nil {
            showBanner("开始纯净录屏（无水印 MP4）")
        }

        recordTimerTask?.cancel()
        recordTimerTask = Task { @MainActor in
            while !Task.isCancelled && isRecordingVideo {
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                guard !Task.isCancelled && isRecordingVideo else { return }
                recordingSeconds += 1
                if recordingSeconds >= capSeconds {
                    stopVideoRecording(silent: attachToEventID != nil)
                    return
                }
            }
        }

        recordLoopTask?.cancel()
        recordLoopTask = Task { @MainActor in
            while !Task.isCancelled && isRecordingVideo {
                guard let currentRecorder = activeRecorder, currentRecorder.isActive else { return }
                if let img = await controller.captureFrameAsync(width: targetW, height: targetH) {
                    currentRecorder.append(image: img, capturedAt: CACurrentMediaTime())
                }
                do { try await Task.sleep(nanoseconds: 35_000_000) } catch { return }
            }
        }
    }

    private func stopVideoRecording(silent: Bool) {
        recordLoopTask?.cancel()
        recordLoopTask = nil
        recordTimerTask?.cancel()
        recordTimerTask = nil
        guard let recorder = activeRecorder else {
            isRecordingVideo = false
            recordingSeconds = 0
            return
        }
        activeRecorder = nil
        isRecordingVideo = false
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
                        durationSeconds: output.duration
                    )
                }
                if silent {
                    try? FileManager.default.removeItem(at: output.url)
                    if attachEventID != nil {
                        showBanner("动检 10 秒录像已自动留存")
                    }
                } else {
                    CameraMP4Recorder.saveMP4ToPhotoLibrary(output.url) { saved in
                        Haptics.success()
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
            liveMotionScore = 0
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
            while !Task.isCancelled && motionGuardEnabled && isLiveMode {
                if playing && !controller.isPaused {
                    if let sample = await controller.captureFrameAsync(
                        width: Int32(CameraMotionDetector.sampleWidth),
                        height: Int32(CameraMotionDetector.sampleHeight)
                    ) {
                        let sens = motionSensitivity
                        let analysis = await Task.detached(priority: .utility) {
                            detector.analyze(image: sample, sensitivity: sens)
                        }.value
                        guard !Task.isCancelled && motionGuardEnabled else { return }
                        liveMotionScore = analysis.score
                        if analysis.triggered && Date().timeIntervalSince(lastMotionTriggerDate) >= 12.0 {
                            lastMotionTriggerDate = Date()
                            await handleMotionDetected(score: analysis.score, fallbackImage: sample)
                        }
                    }
                } else {
                    liveMotionScore = 0
                }
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
            }
        }
    }

    private func stopMotionGuard() {
        motionGuardEnabled = false
        liveMotionScore = 0
        motionGuardTask?.cancel()
        motionGuardTask = nil
    }

    private func handleMotionDetected(score: Double, fallbackImage: UIImage) async {
        if motionAlertSound {
            AudioServicesPlaySystemSound(1005)
        }
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
        let hdImage = await controller.captureFrameAsync(width: 960, height: 540) ?? fallbackImage
        let event = CameraMotionEventStore.shared.recordEvent(
            cameraKey: activeCameraKey,
            cameraTitle: activeRow.title,
            image: hdImage,
            score: score
        )
        if mode == .events {
            CameraMotionEventStore.shared.markAllRead(for: activeCameraKey)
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
        resumeLiveOnAppear = (isLiveMode && !Self.isCameraUITest && (playing || session != nil) && !controller.isPaused)
        exitFullscreenIfNeeded()
        reportSnapshot = CapturedSnapshot(image: image, cameraTitle: activeRow.title, capturedAt: eventTime)
    }

    private var replaySelectedDayStart: Date {
        DateRangeBar.calendar.startOfDay(for: start)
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
                    .foregroundStyle(canStepReplayDayBackward ? C.bar : C.sub.opacity(0.45))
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
                    .foregroundStyle(canStepReplayDayForward ? C.bar : C.sub.opacity(0.45))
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
                .foregroundStyle(isFuture ? C.sub.opacity(0.45) : (isSelected ? .white : C.bar))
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

        var newStart = isSingleDayWindow ? clampedDay.addingTimeInterval(currentStartOffset) : clampedDay
        var newEnd = isSingleDayWindow ? clampedDay.addingTimeInterval(currentEndOffset) : clampedDay.addingTimeInterval(24 * 3600 - 1)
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
                .foregroundStyle(selected ? .white : C.bar)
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
        if mode == .live && controller.isPaused {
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
        guard playing, !controller.isPaused, !isScrubbing, !showCameraDrawer else { return }
        if !isFullscreen && Self.isCameraUITest { return }
        let delaySeconds: UInt64 = isFullscreen ? 5 : 6
        hudHideTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: delaySeconds * 1_000_000_000) } catch { return }
            guard playing, !controller.isPaused, !isScrubbing, !showCameraDrawer else { return }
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
            if nextCamera.id != activeRow.id {
                CameraLiveURLPrefetcher.shared.prefetch(camera: nextCamera)
            }
            if prevCamera.id != activeRow.id && prevCamera.id != nextCamera.id {
                CameraLiveURLPrefetcher.shared.prefetch(camera: prevCamera)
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
        brightnessHUDValue = value
        if !active {
            brightnessHideTask = Task { @MainActor in
                do { try await Task.sleep(nanoseconds: 650_000_000) } catch { return }
                withAnimation(.easeOut(duration: 0.2)) {
                    brightnessHUDValue = nil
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
                    Image(systemName: tourIntervalSeconds != nil ? "play.rectangle.on.rectangle.fill" : "play.rectangle.on.rectangle")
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
                    Image(systemName: tourIntervalSeconds != nil ? "play.rectangle.on.rectangle.fill" : "play.rectangle.on.rectangle")
                        .font(.caption2.weight(.semibold))
                    if tourIntervalSeconds != nil {
                        CameraTourCountdownLabel(telemetry: controller.telemetry, prefix: "轮巡 ", suffix: "s")
                            .font(.caption.weight(.semibold).monospacedDigit())
                    } else {
                        Text(indexText ?? "轮巡")
                            .font(.caption.weight(.semibold).monospacedDigit())
                    }
                }
                .foregroundStyle(tourIntervalSeconds != nil ? .white : C.bar)
                .padding(.horizontal, 10)
                .frame(minHeight: 34)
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
                CameraUserPreferences.preferHardwareDecode = (preferredProfile == .rtspTCPHardware)
            }
            showBanner("画面中断，正在自动重连 (\(autoReconnectCount)/2)…")
            startPlayback(preserveReconnectCount: true, poster: CameraThumbnailCache.shared.cachedImage(for: activeRow))
        } else {
            if isRecordingVideo { stopVideoRecording(silent: true) }
            if isFullscreenLocked {
                lockHintTask?.cancel()
                isFullscreenLocked = false
                showLockHint = false
                showHUD = true
            }
            session = nil
            playing = false
            transitionPoster = nil
            error = "视频流长时间中断，请点击画面重新连接。"
            diagnostic = "连续 8 秒无新画面"
            handleTourCameraFailure()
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

    private func enterFullscreen() {
        ProMotion120Hz.shared.boost(duration: 0.9)
        Haptics.light()
        hudHideTask?.cancel()
        fullscreenTransitionTask?.cancel()
        isFullscreenLocked = false
        showLockHint = false
        showHUD = true
        onCameraContextChanged?(activeRow.id, true)
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            isFullscreen = true
            fullscreenMounted = true
            fullscreenAnimProgress = 1
        }
        AppOrientationDelegate.enterLandscape()
        scheduleHUDHide()
    }

    private func exitFullscreen() {
        ProMotion120Hz.shared.boost(duration: 0.9)
        Haptics.light()
        hudHideTask?.cancel()
        lockHintTask?.cancel()
        fullscreenTransitionTask?.cancel()
        isFullscreenLocked = false
        showLockHint = false
        showCameraDrawer = false
        controller.setZoomScale(1.0, animated: false)
        onCameraContextChanged?(activeRow.id, false)
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            isFullscreen = false
            fullscreenMounted = false
            fullscreenAnimProgress = 0
            showHUD = true
        }
        AppOrientationDelegate.returnToPortrait()
        scheduleHUDHide()
    }

    private func exitFullscreenIfNeeded() {
        hudHideTask?.cancel()
        lockHintTask?.cancel()
        fullscreenTransitionTask?.cancel()
        isFullscreenLocked = false
        showLockHint = false
        showCameraDrawer = false
        if isFullscreen || fullscreenMounted {
            controller.setZoomScale(1.0, animated: false)
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                isFullscreen = false
                fullscreenMounted = false
                fullscreenAnimProgress = 0
            }
        }
        AppOrientationDelegate.returnToPortrait()
    }

    private func exitAndDismiss() {
        let wasLandscape = isFullscreen || fullscreenMounted || AppOrientationDelegate.orientationMask != .portrait
        exitFullscreenIfNeeded()
        reset()
        let finish = {
            if let onClose {
                onClose()
            } else {
                dismiss()
            }
        }
        if wasLandscape {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                finish()
            }
        } else {
            finish()
        }
    }

    private func resetZoom() {
        Haptics.light()
        controller.setZoomScale(1.0, animated: true)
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
        let safeTarget = clampedReplayDate(targetDate)
        let profile = request?.profile ?? preferredProfile
        let savedRate = pendingReplayRate ?? rateBeforeLongPress ?? controller.rate
        rateBeforeLongPress = nil
        isLongPressBoosting = false
        pendingReplayRate = savedRate
        replayAnchor = safeTarget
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
        if isRecordingVideo { stopVideoRecording(silent: true) }
        adjacentPrefetchTask?.cancel()
        hudHideTask?.cancel()
        thumbnailCaptureTask?.cancel()
        pendingJumpTask?.cancel()
        pendingJumpTask = nil
        pendingJumpTarget = nil
        pendingJumpAccumulated = 0
        rateBeforeLongPress = nil
        isLongPressBoosting = false
        if !keepPoster {
            transitionPoster = nil
        }
        UIApplication.shared.isIdleTimerDisabled = false
        controller.stopPlaybackImmediately()
        request = nil
        session = nil
        playing = false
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
        let savedRate = (mode == .replay && anchor != nil) ? (pendingReplayRate ?? controller.rate) : nil
        reset(keepPoster: poster != nil)
        if let poster, !Self.isCameraUITest {
            transitionPoster = poster
        }
        if !preserveReconnectCount { autoReconnectCount = 0 }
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
        stopVideoRecording(silent: true)
        stopMotionGuard()
        if !isAutoTour {
            Haptics.selection()
            tourConsecutiveFailures = 0
            if let interval = tourIntervalSeconds {
                controller.telemetry.tourCountdown = interval
            }
        }
        CameraLiveURLPrefetcher.shared.prefetch(camera: target)
        let targetPoster = Self.isCameraUITest ? nil : CameraThumbnailCache.shared.cachedImage(for: target)
        reset(keepPoster: targetPoster != nil)
        transitionPoster = targetPoster
        prefetchedLiveURL = nil
        prefetchedLiveAt = nil
        lastStreamURL = nil
        currentRow = target
        onCameraContextChanged?(target.id, isFullscreen)
        isCurrentFavorite = CameraUserPreferences.isFavorite(target)
        showBanner(isAutoTour ? "轮巡切换：\(target.title)" : "切换至 \(target.title)")
        if isFullscreen { scheduleHUDHide() }
        if (isLiveMode || (mode == .replay && start < end)) && !Self.isCameraUITest {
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
        do {
            let address: URL
            if request.mode == .live,
               let cached = prefetchedLiveURL,
               let cachedAt = prefetchedLiveAt,
               Date().timeIntervalSince(cachedAt) < 25 {
                prefetchedLiveURL = nil
                prefetchedLiveAt = nil
                address = cached
            } else if request.mode == .live,
                      let prefetched = await CameraLiveURLPrefetcher.shared.consume(cameraID: cameraID) {
                address = prefetched
            } else if cameraID.isEmpty {
                guard let liveFallback else { throw APIError.message("此摄像头缺少预览编号") }
                address = liveFallback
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
                        let response = try await Net.shared.queryJSON("SIPAIIS_Visual/work/camera/\(endpoint).do", fields)
                        resolved = try CameraStreamAddress.fromResponse(response, liveFallback: liveFallback)
                        break
                    } catch {
                        lastErr = error
                        let retryable = attempt < maxAttempts
                            && !(error is CancellationError)
                            && (error.localizedDescription.contains("未返回可播放地址")
                                || error.localizedDescription.contains("繁忙")
                                || error.localizedDescription.contains("超时"))
                        if retryable {
                            try? await Task.sleep(nanoseconds: 750_000_000)
                            try Task.checkCancellation()
                            guard self.request == request else { return }
                            continue
                        }
                        throw error
                    }
                }
                if let resolved {
                    address = resolved
                } else {
                    throw lastErr ?? APIError.message("后台未返回可播放地址")
                }
            }
            try Task.checkCancellation()
            guard self.request == request else { return }
            guard CameraStreamAddress.isRTSP(address) else {
                throw APIError.message(CameraStreamAddress.incompatibleMessage(for: address))
            }
            lastStreamURL = address
            session = StreamSession(url: address, profile: request.profile, isLive: request.mode == .live, revision: request.revision)
        } catch {
            if !Task.isCancelled, self.request == request {
                self.isSeekingReplay = false
                self.transitionPoster = nil
                let rawMsg = error.localizedDescription
                if request.mode == .live && !Self.isCameraUITest && !(error is URLError) {
                    let isTransient = rawMsg.contains("超时") || rawMsg.contains("繁忙") || rawMsg.contains("网络") || rawMsg.contains("登录")
                    if !isTransient {
                        CameraReachabilityStore.shared.mark(targetRow, online: false)
                    }
                }
                if rawMsg == "后台未返回可播放地址" {
                    if CameraReachabilityStore.shared.effectiveOnlineState(for: targetRow) == false {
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
        let envelope = Net.dict(response)
        let code = Net.str(envelope, "code")
        if (code.isEmpty || code == "1"), let liveFallback,
           isRTSP(liveFallback) {
            return liveFallback
        }
        if let innerMsg = extractInnerErrorMessage(from: response) {
            throw APIError.message(innerMsg)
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

private struct CameraStreamPlayer: UIViewRepresentable {
    let session: StreamSession?
    let controller: CameraPlaybackController
    let fillScreen: Bool
    let isFullscreen: Bool
    let isLocked: Bool
    let canSwipeCamera: Bool
    let canBoostReplay: Bool
    let onSingleTap: () -> Void
    let onDoubleTap: () -> Void
    let onSwipeCamera: (Int) -> Void
    let onBrightnessChange: (CGFloat, Bool) -> Void
    let onReplayBoostChange: (Bool) -> Void
    let onLiveStall: (UUID) -> Void
    let onPlayback: (UUID, String?, String?, String) -> Void

    @MainActor
    static func prewarm() {
        Coordinator.prewarmLibrary()
    }

    func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator(controller: controller, onLiveStall: onLiveStall, onPlayback: onPlayback)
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
        surface.onContainerSizeChanged = { [weak coordinator = context.coordinator] size in
            coordinator?.updateContainerSize(size)
        }
        surface.onSingleTap = onSingleTap
        surface.onDoubleTap = onDoubleTap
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
        context.coordinator.onPlayback = onPlayback
        uiView.onSingleTap = onSingleTap
        uiView.onDoubleTap = onDoubleTap
        uiView.onSwipeCamera = onSwipeCamera
        uiView.onBrightnessChange = onBrightnessChange
        uiView.onReplayBoostChange = onReplayBoostChange
        uiView.updateGestureState(
            isFullscreen: isFullscreen,
            isLocked: isLocked,
            canSwipeCamera: canSwipeCamera,
            canBoostReplay: canBoostReplay
        )
        context.coordinator.update(session: session, fillScreen: fillScreen, isFullscreen: isFullscreen, surface: uiView)
    }

    static func dismantleUIView(_ uiView: PlaybackSurface, coordinator: Coordinator) {
        uiView.onReady = nil
        uiView.onContainerSizeChanged = nil
        uiView.onSingleTap = nil
        uiView.onDoubleTap = nil
        uiView.onSwipeCamera = nil
        uiView.onBrightnessChange = nil
        uiView.onReplayBoostChange = nil
        uiView.onZoomScaleChanged = nil
        coordinator.teardown()
    }

    final class PlaybackSurface: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
        var onReady: ((PlaybackSurface) -> Void)?
        var onContainerSizeChanged: ((CGSize) -> Void)?
        var onSingleTap: (() -> Void)?
        var onDoubleTap: (() -> Void)?
        var onSwipeCamera: ((Int) -> Void)?
        var onBrightnessChange: ((CGFloat, Bool) -> Void)?
        var onReplayBoostChange: ((Bool) -> Void)?
        var onZoomScaleChanged: ((CGFloat) -> Void)?

        let scrollView = UIScrollView()
        let zoomContainer = UIView()
        private var lastBoundsSize: CGSize = .zero
        private enum FullscreenPanAxis { case none, brightness, swipeCamera }
        private var singleTapRecognizer: UITapGestureRecognizer?
        private var doubleTapRecognizer: UITapGestureRecognizer?
        private var fullscreenPanRecognizer: UIPanGestureRecognizer?
        private var activePanAxis: FullscreenPanAxis = .none
        private var replayLongPressRecognizer: UILongPressGestureRecognizer?
        private var fillScreenEnabled = false
        private var isFullscreenMode = false
        private var isLocked = false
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

            let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
            doubleTap.numberOfTapsRequired = 2
            doubleTap.cancelsTouchesInView = false
            doubleTap.delegate = self
            scrollView.addGestureRecognizer(doubleTap)
            doubleTapRecognizer = doubleTap

            let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
            singleTap.numberOfTapsRequired = 1
            singleTap.cancelsTouchesInView = false
            singleTap.require(toFail: doubleTap)
            singleTap.delegate = self
            scrollView.addGestureRecognizer(singleTap)
            singleTapRecognizer = singleTap

            let fullscreenPan = UIPanGestureRecognizer(target: self, action: #selector(handleFullscreenPan(_:)))
            fullscreenPan.maximumNumberOfTouches = 1
            fullscreenPan.cancelsTouchesInView = false
            fullscreenPan.delegate = self
            scrollView.addGestureRecognizer(fullscreenPan)
            fullscreenPanRecognizer = fullscreenPan

            let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleReplayLongPress(_:)))
            longPress.minimumPressDuration = 0.40
            longPress.allowableMovement = 18
            longPress.cancelsTouchesInView = false
            longPress.delegate = self
            scrollView.addGestureRecognizer(longPress)
            replayLongPressRecognizer = longPress
        }

        func updateGestureState(isFullscreen: Bool, isLocked: Bool, canSwipeCamera: Bool, canBoostReplay: Bool) {
            let needsBoostCancel = isBoostingReplay && (!canBoostReplay || isLocked)
            self.isFullscreenMode = isFullscreen
            self.canSwipeCamera = canSwipeCamera
            self.canBoostReplay = canBoostReplay
            self.isLocked = isLocked

            doubleTapRecognizer?.isEnabled = !isLocked
            fullscreenPanRecognizer?.isEnabled = isFullscreen && !isLocked
            replayLongPressRecognizer?.isEnabled = canBoostReplay && !isLocked
            scrollView.pinchGestureRecognizer?.isEnabled = !isLocked
            scrollView.isScrollEnabled = !isLocked && scrollView.zoomScale > 1.01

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
                // Local-coordinate vertical pan on left half -> screen brightness
                if loc.x < bounds.width * 0.42 && loc.y > 48 && loc.y < bounds.height - 132 && abs(vel.y) > abs(vel.x) * 1.35 {
                    activePanAxis = .brightness
                    return true
                }
                // Local-coordinate horizontal swipe -> next/previous camera (100% accurate under 90° GPU rotation!)
                if canSwipeCamera && loc.x > 36 && loc.x < bounds.width - 36 && loc.y > 48 && loc.y < bounds.height - 132 && abs(vel.x) > abs(vel.y) * 1.4 {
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
            false
        }

        @objc private func handleFullscreenPan(_ recognizer: UIPanGestureRecognizer) {
            switch activePanAxis {
            case .brightness:
                guard let screen = activeScreen else { return }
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
                onContainerSizeChanged?(bounds.size)
            }
            guard window != nil, !bounds.isEmpty, let onReady else { return }
            self.onReady = nil
            onReady(self)
        }

        func resetNaturalVideoSize() {
            naturalVideoSize = .zero
        }

        func setFillScreen(_ enabled: Bool, videoSize: CGSize) {
            let sizeChanged = videoSize.width > 1 && videoSize.height > 1 && videoSize != naturalVideoSize
            if sizeChanged { naturalVideoSize = videoSize }
            let fillChanged = fillScreenEnabled != enabled
            fillScreenEnabled = enabled
            if fillChanged || sizeChanged {
                updateVideoStretchTransform(respectInheritedAnimation: false)
            }
        }

        /// Keep VLC renderView & OpenGL view pinned edge-to-edge to containerBounds (transform ALWAYS `.identity`),
        /// while `VLCVideoAspectHelper` switches `player.videoAspectRatio` between `"W:H"` (true stretch-to-fill
        /// with zero black bars and zero OSD clipping) and `nil` (native SAR/DAR original aspect ratio).
        func updateVideoStretchTransform(respectInheritedAnimation: Bool = false) {
            let containerBounds = zoomContainer.bounds
            guard containerBounds.width > 1, containerBounds.height > 1 else { return }
            let apply = {
                for subview in self.zoomContainer.subviews {
                    subview.transform = .identity
                    subview.clipsToBounds = true
                    subview.frame = containerBounds
                    for glView in subview.subviews {
                        glView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                        glView.frame = subview.bounds
                        glView.setNeedsLayout()
                    }
                    subview.layoutIfNeeded()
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
                let centerX = zoomContainer.bounds.midX
                let centerY = zoomContainer.bounds.midY
                let rect = CGRect(
                    x: centerX - targetW * 0.5,
                    y: centerY - targetH * 0.5,
                    width: targetW,
                    height: targetH
                )
                scrollView.zoom(to: rect, animated: animated)
            } else {
                scrollView.setZoomScale(clamped, animated: animated)
            }
            scrollView.isScrollEnabled = clamped > 1.01
            onZoomScaleChanged?(clamped)
        }

        @objc private func handleSingleTap() {
            onSingleTap?()
        }

        @objc private func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
            if scrollView.zoomScale > 1.05 {
                setZoom(1.0, animated: true)
            } else {
                let targetScale: CGFloat = 2.5
                let point = recognizer.location(in: zoomContainer)
                let size = CGSize(
                    width: scrollView.bounds.width / targetScale,
                    height: scrollView.bounds.height / targetScale
                )
                let origin = CGPoint(x: point.x - size.width / 2, y: point.y - size.height / 2)
                scrollView.zoom(to: CGRect(origin: origin, size: size), animated: true)
                scrollView.isScrollEnabled = true
                onZoomScaleChanged?(targetScale)
            }
            onDoubleTap?()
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
            scrollView.isScrollEnabled = scale > 1.01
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
        private static let setupQueue = DispatchQueue(label: "com.patrol.checkin.camera-player.setup", qos: .userInitiated)
        private static let stopQueue = DispatchQueue(label: "com.patrol.checkin.camera-player.stop", qos: .userInitiated, attributes: .concurrent)

        private weak var controller: CameraPlaybackController?
        var onLiveStall: (UUID) -> Void
        var onPlayback: (UUID, String?, String?, String) -> Void
        private weak var containerSurface: PlaybackSurface?
        private var surfaceReady = false
        private var currentSession: StreamSession?

        private var activeRevision: UUID?
        private var activePlayer: VLCMediaPlayer?
        private var activeRenderView: UIView?
        private var activeStopFlag: StopFlag?
        private var activeQueue: DispatchQueue?
        private var timeoutTask: Task<Void, Never>?
        private var pictureConfirmed = false
        private var videoOutReadyTicks = 0
        private var receivedBytes = 0
        private var decodedFrames = 0
        private var trackCount = 0
        private var lastState: VLCMediaPlayerState?
        private var fillScreen = false
        private var isFullscreen = false
        private var containerSize: CGSize = .zero
        private var lastAppliedAspectKey: String?
        private var aspectSettleWork: DispatchWorkItem?
        private var naturalVideoSize: CGSize = .zero
        private var lastMetricBytes = 0
        private var lastMetricDate: Date?
        private var lastWatchdogFrames = 0
        private var stallTicks = 0
        private var stallNotified = false
        private var replayLastTimeMs: Int32?
        private var replayLastTickDate: Date?
        private var replayAccumulatedSeconds: Double = 0
        private var replayLastDecodedFrames = 0
        private var replayStallTicks = 0

        init(controller: CameraPlaybackController,
             onLiveStall: @escaping (UUID) -> Void,
             onPlayback: @escaping (UUID, String?, String?, String) -> Void) {
            self.controller = controller
            self.onLiveStall = onLiveStall
            self.onPlayback = onPlayback
        }

        func attachSurface(_ view: PlaybackSurface) {
            containerSurface = view
            surfaceReady = true
            if view.bounds.width > 2 && view.bounds.height > 2 {
                containerSize = view.bounds.size
            }
            view.setFillScreen(fillScreen, videoSize: naturalVideoSize)
            applyAspectRatioIfNeeded(force: true)
            if let session = currentSession, activeRevision != session.revision {
                start(session)
            }
        }

        func updateContainerSize(_ size: CGSize) {
            guard size.width > 2, size.height > 2 else { return }
            containerSize = size
            applyAspectRatioIfNeeded(force: false)
            aspectSettleWork?.cancel()
            let revision = activeRevision
            let work = DispatchWorkItem { [weak self] in
                guard let self, let rev = revision, self.activeRevision == rev else { return }
                self.containerSurface?.updateVideoStretchTransform()
                self.applyAspectRatioIfNeeded(force: true)
            }
            aspectSettleWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.42, execute: work)
        }

        private func applyAspectRatioIfNeeded(force: Bool) {
            guard let player = activePlayer, let queue = activeQueue, let stopFlag = activeStopFlag else { return }
            let effectiveSize = (containerSize.width > 2 && containerSize.height > 2)
                ? containerSize
                : (containerSurface?.bounds.size ?? .zero)
            // Skip transient portrait-tall frame while rotating into landscape fullscreen
            if fillScreen && isFullscreen && effectiveSize.height > effectiveSize.width { return }
            let key = VLCVideoAspectHelper.ratioString(fillScreen: fillScreen, containerSize: effectiveSize) ?? "native"
            if key == lastAppliedAspectKey && (!force || !fillScreen) { return }
            lastAppliedAspectKey = key
            let fill = fillScreen
            queue.async {
                guard !stopFlag.isStopped else { return }
                VLCVideoAspectHelper.apply(on: player, fillScreen: fill, containerSize: effectiveSize)
            }
        }

        func update(session: StreamSession?, fillScreen: Bool, isFullscreen: Bool, surface: PlaybackSurface) {
            containerSurface = surface
            if surface.window != nil && !surface.bounds.isEmpty {
                surfaceReady = true
                if surface.bounds.width > 2 && surface.bounds.height > 2 {
                    containerSize = surface.bounds.size
                }
            }
            let fillChanged = self.fillScreen != fillScreen || self.isFullscreen != isFullscreen
            self.fillScreen = fillScreen
            self.isFullscreen = isFullscreen
            surface.setFillScreen(fillScreen, videoSize: naturalVideoSize)
            if fillChanged {
                applyAspectRatioIfNeeded(force: true)
            } else {
                applyAspectRatioIfNeeded(force: false)
            }
            if session != currentSession {
                currentSession = session
                stopActivePlayback()
                if let session, surfaceReady {
                    start(session)
                }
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

        func setPaused(_ paused: Bool) {
            guard let player = activePlayer, let queue = activeQueue, let stopFlag = activeStopFlag else { return }
            queue.async {
                guard !stopFlag.isStopped else { return }
                if paused { player.pause() } else { player.play() }
            }
        }

        func setMuted(_ muted: Bool) {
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

        func captureSnapshot(completion: @escaping (Result<UIImage, Error>) -> Void) {
            guard let player = activePlayer, let queue = activeQueue, let stopFlag = activeStopFlag else {
                completion(.failure(APIError.message("当前未在播放画面")))
                return
            }
            let renderView = activeRenderView
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("camera-snap-\(UUID().uuidString).png")
            queue.async {
                guard !stopFlag.isStopped else {
                    DispatchQueue.main.async { completion(.failure(APIError.message("播放已停止"))) }
                    return
                }
                player.saveVideoSnapshot(at: tempURL.path, withWidth: 0, andHeight: 0)
                func pollSnapshot(_ attempt: Int) {
                    guard !stopFlag.isStopped else {
                        try? FileManager.default.removeItem(at: tempURL)
                        DispatchQueue.main.async { completion(.failure(APIError.message("播放已停止"))) }
                        return
                    }
                    if let data = try? Data(contentsOf: tempURL),
                       CameraMP4Recorder.isCompletePNG(data),
                       let vlcImage = UIImage(data: data) {
                        try? FileManager.default.removeItem(at: tempURL)
                        DispatchQueue.main.async { completion(.success(vlcImage)) }
                        return
                    }
                    if attempt >= 10 {
                        let data = try? Data(contentsOf: tempURL)
                        let vlcImage = data.flatMap { UIImage(data: $0) }
                        try? FileManager.default.removeItem(at: tempURL)
                        DispatchQueue.main.async {
                            if let vlcImage {
                                completion(.success(vlcImage))
                                return
                            }
                            if let view = renderView, !view.bounds.isEmpty {
                                let renderer = UIGraphicsImageRenderer(bounds: view.bounds)
                                let fallback = renderer.image { _ in
                                    view.drawHierarchy(in: view.bounds, afterScreenUpdates: false)
                                }
                                completion(.success(fallback))
                            } else {
                                completion(.failure(APIError.message("截图失败，请稍后重试")))
                            }
                        }
                        return
                    }
                    queue.asyncAfter(deadline: .now() + .milliseconds(40)) {
                        pollSnapshot(attempt + 1)
                    }
                }
                queue.asyncAfter(deadline: .now() + .milliseconds(90)) {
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
                        let fallback = UIImage(contentsOfFile: tempURL.path)
                        try? FileManager.default.removeItem(at: tempURL)
                        completion(fallback)
                        return
                    }
                    queue.asyncAfter(deadline: .now() + .milliseconds(25)) {
                        poll(attempt + 1)
                    }
                }
                queue.asyncAfter(deadline: .now() + .milliseconds(35)) {
                    poll(0)
                }
            }
        }

        func captureLightweightThumbnail(completion: @escaping (UIImage?) -> Void) {
            guard pictureConfirmed, let player = activePlayer, let queue = activeQueue, let stopFlag = activeStopFlag else {
                completion(nil)
                return
            }
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("camera-thumb-\(UUID().uuidString).png")
            queue.async {
                guard !stopFlag.isStopped else {
                    DispatchQueue.main.async { completion(nil) }
                    return
                }
                player.saveVideoSnapshot(at: tempURL.path, withWidth: 320, andHeight: 180)
                func pollThumb(_ attempt: Int) {
                    if let data = try? Data(contentsOf: tempURL),
                       CameraMP4Recorder.isCompletePNG(data),
                       let img = UIImage(data: data) {
                        try? FileManager.default.removeItem(at: tempURL)
                        DispatchQueue.main.async { completion(img) }
                        return
                    }
                    if attempt >= 8 {
                        let img = (try? Data(contentsOf: tempURL)).flatMap { UIImage(data: $0) }
                        try? FileManager.default.removeItem(at: tempURL)
                        DispatchQueue.main.async { completion(img) }
                        return
                    }
                    queue.asyncAfter(deadline: .now() + .milliseconds(35)) {
                        pollThumb(attempt + 1)
                    }
                }
                queue.asyncAfter(deadline: .now() + .milliseconds(80)) {
                    pollThumb(0)
                }
            }
        }

        static func prewarmLibrary() {
            setupQueue.async {
                CameraVLCLogStore.shared.installIfNeeded()
                _ = VLCLibrary.shared()
            }
        }

        private func start(_ session: StreamSession) {
            guard let surface = containerSurface else { return }
            stopActivePlayback()

            let revision = session.revision
            activeRevision = revision
            pictureConfirmed = false
            videoOutReadyTicks = 0
            receivedBytes = 0
            decodedFrames = 0
            trackCount = 0
            lastState = nil

            surface.setZoom(1.0, animated: false)
            let container = surface.zoomContainer
            let renderView = UIView(frame: container.bounds)
            renderView.backgroundColor = .black
            renderView.isUserInteractionEnabled = false
            renderView.autoresizingMask = []
            container.addSubview(renderView)
            activeRenderView = renderView
            naturalVideoSize = .zero
            lastMetricBytes = 0
            lastMetricDate = nil
            lastWatchdogFrames = 0
            stallTicks = 0
            stallNotified = false
            replayLastTimeMs = nil
            replayLastTickDate = nil
            replayAccumulatedSeconds = 0
            replayLastDecodedFrames = 0
            replayStallTicks = 0
            surface.resetNaturalVideoSize()
            surface.updateVideoStretchTransform()
            lastAppliedAspectKey = nil
            if surface.bounds.width > 2 && surface.bounds.height > 2 {
                containerSize = surface.bounds.size
            }

            let stopFlag = StopFlag()
            activeStopFlag = stopFlag
            let playerQueue = DispatchQueue(label: "com.patrol.checkin.camera-player.run.\(revision.uuidString.prefix(8))", qos: .userInitiated)
            activeQueue = playerQueue

            Self.setupQueue.async {
                CameraVLCLogStore.shared.installIfNeeded()
                let player = VLCMediaPlayer()
                let media = VLCMedia(url: session.url)
                media.addOption(":rtsp-tcp")
                media.addOption(":no-rtsp-mcast")
                media.addOption(":network-caching=\(session.isLive ? 260 : 500)")
                media.addOption(":rtsp-frame-buffer-size=1000000")
                if session.isLive {
                    media.addOption(":live-caching=260")
                    media.addOption(":drop-late-frames")
                    media.addOption(":clock-jitter=0")
                    media.addOption(":clock-synchro=0")
                }
                if session.profile == .rtspTCPSoftware {
                    media.addOption(":avcodec-hw=none")
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.activeRevision == revision, !stopFlag.isStopped else {
                        NotificationCenter.default.removeObserver(player)
                        playerQueue.async { withExtendedLifetime(player) {} }
                        return
                    }
                    self.activePlayer = player
                    player.drawable = renderView
                    player.media = media
                    player.delegate = self
                    let initFill = self.fillScreen
                    let initSize = self.containerSize
                    self.lastAppliedAspectKey = VLCVideoAspectHelper.ratioString(fillScreen: initFill, containerSize: initSize) ?? "native"
                    playerQueue.async {
                        guard !stopFlag.isStopped else { return }
                        player.play()
                        VLCVideoAspectHelper.apply(on: player, fillScreen: initFill, containerSize: initSize)
                    }
                    self.scheduleStatsPoll(player: player, media: media, queue: playerQueue, stopFlag: stopFlag, revision: revision)
                }
            }

            let timeoutSeconds: UInt64 = session.profile == .rtspTCPSoftware ? 18 : 15
            timeoutTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(nanoseconds: timeoutSeconds * 1_000_000_000) } catch { return }
                guard let self, self.activeRevision == revision else { return }
                self.failPlayback(revision: revision, message: self.playbackFailure)
            }
        }

        private static func formatResolution(_ size: CGSize) -> String {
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
            guard bytesPerSecond >= 512 else { return "" }
            let kb = bytesPerSecond / 1024.0
            if kb >= 1024 {
                return String(format: "%.1f MB/s", kb / 1024.0)
            }
            return "\(Int(round(kb))) KB/s"
        }

        private func scheduleStatsPoll(player: VLCMediaPlayer, media: VLCMedia, queue: DispatchQueue, stopFlag: StopFlag, revision: UUID) {
            let interval: DispatchTimeInterval
            if !pictureConfirmed {
                interval = .milliseconds(40)
            } else if currentSession?.isLive == true {
                interval = .seconds(2)
            } else {
                interval = .milliseconds(500)
            }
            queue.asyncAfter(deadline: .now() + interval) { [weak self] in
                guard !stopFlag.isStopped else { return }
                let stats = media.statistics
                let received = max(Int(stats.readBytes), Int(stats.demuxReadBytes))
                let decoded = Int(stats.decodedVideo)
                let displayed = stats.displayedPictures > 0
                let hasVideoOut = player.hasVideoOut
                let videoSize = hasVideoOut ? player.videoSize : .zero
                let tracks = media.tracksInformation.count
                let hasRenderedFrame = displayed || (hasVideoOut && videoSize.width > 0 && videoSize.height > 0 && decoded > 0)
                let hasVideoOutSize = hasVideoOut && videoSize.width > 0 && videoSize.height > 0
                let timeMs = player.time.intValue
                let currentRate = player.rate
                let paused = player.state == .paused
                let now = Date()
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.activeRevision == revision, !stopFlag.isStopped else { return }
                    self.receivedBytes = max(self.receivedBytes, received)
                    self.decodedFrames = max(self.decodedFrames, decoded)
                    self.trackCount = max(self.trackCount, tracks)
                    if hasVideoOutSize {
                        self.videoOutReadyTicks += 1
                    } else {
                        self.videoOutReadyTicks = 0
                    }
                    let pictureReady = hasRenderedFrame || self.videoOutReadyTicks >= 3
                    if videoSize.width > 1 && videoSize.height > 1 && self.naturalVideoSize != videoSize {
                        self.naturalVideoSize = videoSize
                        self.containerSurface?.setFillScreen(self.fillScreen, videoSize: videoSize)
                        self.applyAspectRatioIfNeeded(force: true)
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
                        self.stallTicks = 0
                        self.replayLastTimeMs = timeMs > 0 ? timeMs : nil
                        self.replayLastTickDate = now
                        self.replayAccumulatedSeconds = 0
                        self.replayLastDecodedFrames = self.decodedFrames
                        self.replayStallTicks = 0
                        CameraVLCLogStore.shared.setCapturing(false)
                        self.containerSurface?.setFillScreen(self.fillScreen, videoSize: self.naturalVideoSize)
                        self.applyAspectRatioIfNeeded(force: true)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                            guard let self, self.activeRevision == revision, !stopFlag.isStopped else { return }
                            self.containerSurface?.updateVideoStretchTransform()
                            self.applyAspectRatioIfNeeded(force: true)
                        }
                        self.onPlayback(revision, nil, nil, "")
                    }
                    if self.pictureConfirmed, let ctrl = self.controller {
                        if ctrl.isPaused != paused { ctrl.isPaused = paused }
                        if self.currentSession?.isLive == false {
                            let prevTick = self.replayLastTickDate ?? now
                            let wallDt = max(0, min(2.0, now.timeIntervalSince(prevTick)))
                            self.replayLastTickDate = now

                            if paused {
                                self.replayStallTicks = 0
                                self.replayLastDecodedFrames = self.decodedFrames
                                if timeMs > 0 { self.replayLastTimeMs = timeMs }
                            } else {
                                let isBufferingStall: Bool
                                if self.decodedFrames > 0 {
                                    if self.decodedFrames > self.replayLastDecodedFrames {
                                        self.replayLastDecodedFrames = self.decodedFrames
                                        self.replayStallTicks = 0
                                    } else {
                                        self.replayStallTicks += 1
                                    }
                                    isBufferingStall = self.replayStallTicks >= 3
                                } else {
                                    self.replayStallTicks = 0
                                    isBufferingStall = false
                                }

                                if !isBufferingStall {
                                    let effectiveRate = Double(max(0.25, currentRate > 0 ? currentRate : ctrl.rate))
                                    let wallStep = wallDt * effectiveRate
                                    let step: Double
                                    if let prevMs = self.replayLastTimeMs, timeMs > prevMs {
                                        let ptsStep = Double(timeMs - prevMs) / 1000.0
                                        if ptsStep >= 0.05 && ptsStep <= max(2.5, wallStep * 2.2) {
                                            step = ptsStep
                                        } else {
                                            step = wallStep
                                        }
                                    } else {
                                        step = wallStep
                                    }
                                    self.replayAccumulatedSeconds += step
                                    if abs(ctrl.telemetry.replayElapsedSeconds - self.replayAccumulatedSeconds) >= 0.2 {
                                        ctrl.telemetry.replayElapsedSeconds = self.replayAccumulatedSeconds
                                    }
                                }
                                if timeMs > 0 { self.replayLastTimeMs = timeMs }
                            }
                        } else {
                            // Lightweight 2s live bitrate + silent-stall watchdog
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
                            if !paused && self.decodedFrames > 0 {
                                if self.decodedFrames == self.lastWatchdogFrames {
                                    self.stallTicks += 1
                                    if self.stallTicks >= 4 && !self.stallNotified {
                                        self.stallNotified = true
                                        self.onLiveStall(revision)
                                        return
                                    }
                                } else {
                                    self.lastWatchdogFrames = self.decodedFrames
                                    self.stallTicks = 0
                                }
                            } else {
                                self.stallTicks = 0
                            }
                        }
                    }
                    self.scheduleStatsPoll(player: player, media: media, queue: queue, stopFlag: stopFlag, revision: revision)
                }
            }
        }

        private static func removeObserversRecursively(from view: UIView) {
            NotificationCenter.default.removeObserver(view)
            for subview in view.subviews {
                removeObserversRecursively(from: subview)
            }
        }

        func stopActivePlayback() {
            timeoutTask?.cancel()
            timeoutTask = nil
            aspectSettleWork?.cancel()
            aspectSettleWork = nil
            activeRevision = nil
            pictureConfirmed = false
            replayLastTimeMs = nil
            replayLastTickDate = nil
            replayAccumulatedSeconds = 0
            replayLastDecodedFrames = 0
            replayStallTicks = 0
            activeStopFlag?.markStopped()
            activeStopFlag = nil

            let stoppingPlayer = activePlayer
            let renderView = activeRenderView
            let teardownQueue = activeQueue ?? Self.stopQueue
            activePlayer = nil
            activeRenderView = nil
            activeQueue = nil

            // Detach delegate, NotificationCenter observers (including VLCOpenGLES2VideoView subviews),
            // and superview BEFORE stopping on teardownQueue so UIKit layout/window/lifecycle callbacks
            // on the main thread can never AB-BA deadlock with libvlc's vout teardown.
            if let stoppingPlayer {
                stoppingPlayer.delegate = nil
                NotificationCenter.default.removeObserver(stoppingPlayer)
            }
            if let renderView {
                Self.removeObserversRecursively(from: renderView)
                renderView.isHidden = true
                renderView.removeFromSuperview()
            }

            if let stoppingPlayer {
                teardownQueue.async {
                    stoppingPlayer.stop()
                    withExtendedLifetime(stoppingPlayer) {}
                    if let renderView {
                        DispatchQueue.main.async {
                            withExtendedLifetime(renderView) {}
                        }
                    }
                }
            }
        }

        private func failPlayback(revision: UUID, message: String) {
            guard activeRevision == revision else { return }
            let detail = diagnosticSummary
            let logs = CameraVLCLogStore.shared.recentSummary()
            stopActivePlayback()
            onPlayback(revision, message, detail, logs)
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
            guard let state else { return "idle" }
            switch state {
            case .stopped: return "stopped"
            case .opening: return "opening"
            case .buffering: return "buffering"
            case .ended: return "ended"
            case .error: return "error"
            case .playing: return "playing"
            case .paused: return "paused"
            case .esAdded: return "esAdded"
            @unknown default: return "unknown"
            }
        }

        nonisolated func mediaPlayerStateChanged(_ notification: Notification) {
            guard let changedPlayer = notification.object as? VLCMediaPlayer else { return }
            let state = changedPlayer.state
            let playerID = ObjectIdentifier(changedPlayer)
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      let revision = self.activeRevision,
                      let player = self.activePlayer,
                      ObjectIdentifier(player) == playerID else { return }
                self.lastState = state
                switch state {
                case .playing:
                    self.applyAspectRatioIfNeeded(force: true)
                case .error:
                    self.failPlayback(revision: revision, message: self.playbackFailure)
                case .ended:
                    let endedMsg = (self.currentSession?.isLive == false)
                        ? "录像回放已结束，可拖动进度条或重新查询。"
                        : "视频流已结束，点击画面重新连接。"
                    self.failPlayback(revision: revision, message: endedMsg)
                case .stopped:
                    self.failPlayback(revision: revision, message: "播放已停止，请重新连接。")
                default:
                    break
                }
            }
        }
    }
}

private struct CameraShareSheet: UIViewControllerRepresentable {
    let image: UIImage

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [image], applicationActivities: nil)
        if let popover = controller.popoverPresentationController {
            popover.permittedArrowDirections = []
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

/// Disables UINavigationController's interactive back-swipe while rotated GPU fullscreen is active
/// so dragging near the rotated bottom toolbar never accidentally pops CameraDetail.
private struct FullscreenPopGestureGuard: UIViewRepresentable {
    let disabled: Bool

    final class GuardView: UIView {
        var shouldDisable = false {
            didSet { apply() }
        }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            apply()
        }
        func apply() {
            var responder: UIResponder? = self
            while let r = responder {
                if let vc = r as? UIViewController, let nav = vc.navigationController {
                    nav.interactivePopGestureRecognizer?.isEnabled = !shouldDisable
                    if #available(iOS 26.0, *) {
                        let contentPop: UIGestureRecognizer? = nav.interactiveContentPopGestureRecognizer
                        contentPop?.isEnabled = !shouldDisable
                    }
                    return
                }
                responder = r.next
            }
        }
    }

    func makeUIView(context: Context) -> GuardView {
        let v = GuardView()
        v.isHidden = true
        v.isUserInteractionEnabled = false
        v.shouldDisable = disabled
        return v
    }

    func updateUIView(_ uiView: GuardView, context: Context) {
        if uiView.shouldDisable != disabled {
            uiView.shouldDisable = disabled
        }
    }

    static func dismantleUIView(_ uiView: GuardView, coordinator: ()) {
        uiView.shouldDisable = false
        uiView.apply()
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
    let unitID: String
    let cameras: [GenericRow]
    let onOpenDetail: (GenericRow) -> Void
    let onClose: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var reachability = CameraReachabilityStore.shared
    @State private var slots: [GenericRow?] = [nil, nil, nil, nil]
    @State private var playingFlags: [Bool] = [false, false, false, false]
    @State private var slotRevisions: [UUID] = [UUID(), UUID(), UUID(), UUID()]
    @State private var zoomCycleTokens: [Int] = [0, 0, 0, 0]
    @State private var pageIndex: Int = 0
    @State private var selectedSlot = 0
    @State private var expandedSlot: Int? = nil
    @State private var unmutedSlot: Int? = nil
    @State private var isLandscape = true
    @State private var isRotating = false
    @State private var rotateGuardTask: Task<Void, Never>?
    @State private var showHUD = true
    @State private var hudHideTask: Task<Void, Never>?
    @State private var fillStretch = true
    @State private var wallDismissing = false
    @State private var pickingSlot: Int? = nil
    @State private var pickerQuery = ""

    private var orderedCameras: [GenericRow] {
        _ = reachability.revision
        let online = cameras.filter { reachability.effectiveOnlineState(for: $0) == true }
        let unknown = cameras.filter { reachability.effectiveOnlineState(for: $0) == nil }
        let offline = cameras.filter { reachability.effectiveOnlineState(for: $0) == false }
        return online + unknown + offline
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
                let portraitGridH = max(180, min(floor(safeGeo.size.height * 0.44), floor(portraitGridW * 0.66)))
                let wideLayout = isLandscape || isWindowLandscape
                let stageW = wideLayout ? fullW : portraitGridW
                let stageH = wideLayout ? fullH : portraitGridH
                let stageCenterX = wideLayout ? fullCenterX : (portraitGridW * 0.5)
                let stageCenterY = wideLayout ? fullCenterY : (portraitHeaderH + portraitGridH * 0.5)

                ZStack(alignment: .topLeading) {
                    if !wideLayout {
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

                        if wideLayout && showHUD && !isRotating && pickingSlot == nil {
                            landscapeFloatingHUD
                                .padding(.leading, landSafeInsets.leading)
                                .padding(.trailing, landSafeInsets.trailing)
                                .padding(.bottom, max(8, landSafeInsets.bottom - 2))
                                .frame(width: stageW, height: stageH, alignment: .bottom)
                                .transition(.opacity)
                        }

                        if wideLayout, let slotIdx = pickingSlot {
                            landscapeCameraPickerOverlay(for: slotIdx, safeInsets: landSafeInsets)
                                .frame(width: stageW, height: stageH)
                                .transition(.opacity)
                                .zIndex(30)
                        }
                    }
                    .frame(width: stageW, height: stageH)
                    .position(x: stageCenterX, y: stageCenterY)
                }
                .frame(width: safeGeo.size.width, height: safeGeo.size.height, alignment: .topLeading)
            }
        }
        .environment(\.colorScheme, .dark)
        .statusBar(hidden: isLandscape)
        .onAppear {
            FloatingCameraPIPManager.shared.dismiss()
            CameraVLCLogStore.shared.setCapturing(false)
            if isLandscape {
                AppOrientationDelegate.enterLandscape()
            }
            initializeSlots()
            scheduleHUDHideIfNeeded()
        }
        .onDisappear {
            hudHideTask?.cancel()
            rotateGuardTask?.cancel()
            wallDismissing = true
            UIApplication.shared.isIdleTimerDisabled = false
            AppOrientationDelegate.returnToPortrait()
            CameraVLCLogStore.shared.setCapturing(true)
        }
        .onChange(of: onlineCount > 0) { anyPlaying in
            UIApplication.shared.isIdleTimerDisabled = anyPlaying && !wallDismissing
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background {
                playingFlags = [false, false, false, false]
                UIApplication.shared.isIdleTimerDisabled = false
            }
        }
        .onChange(of: pickingSlot != nil) { isPicking in
            if isPicking {
                hudHideTask?.cancel()
            } else {
                scheduleHUDHideIfNeeded()
            }
        }
        .sheet(isPresented: Binding(
            get: { !isLandscape && pickingSlot != nil },
            set: { if !$0 { pickingSlot = nil; pickerQuery = "" } }
        )) {
            if let slotIndex = pickingSlot {
                cameraPickerSheet(for: slotIndex)
            }
        }
    }

    private func quadGridCanvas(width: CGFloat, height: CGFloat, wideLayout: Bool, safeInsets: EdgeInsets) -> some View {
        let gap: CGFloat = wideLayout ? 1.5 : 2
        let cellW = max(1, floor((width - gap) / 2))
        let cellH = max(1, floor((height - gap) / 2))

        return ZStack(alignment: .topLeading) {
            Color.black

            ForEach(0..<4, id: \.self) { index in
                let isExpanded = expandedSlot == index
                let hiddenByExpand = expandedSlot != nil && !isExpanded
                let col = index % 2
                let row = index / 2
                let tileW = isExpanded ? width : cellW
                let tileH = isExpanded ? height : cellH
                let originX = isExpanded ? 0 : CGFloat(col) * (cellW + gap)
                let originY = isExpanded ? 0 : CGFloat(row) * (cellH + gap)

                QuadSlotTileView(
                    index: index,
                    camera: slots[index],
                    revision: slotRevisions[index],
                    zoomCycleToken: zoomCycleTokens[index],
                    shouldPlay: !wallDismissing && scenePhase != .background && slots[index] != nil,
                    isFocused: selectedSlot == index,
                    isExpanded: isExpanded,
                    isUnmuted: unmutedSlot == index && !hiddenByExpand,
                    fillStretch: fillStretch,
                    showControls: (!wideLayout || showHUD) && !isRotating,
                    wideLayout: wideLayout,
                    safeInsets: safeInsets,
                    onPlayingChanged: { isPlaying in
                        if playingFlags.indices.contains(index), playingFlags[index] != isPlaying {
                            playingFlags[index] = isPlaying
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
                        Haptics.selection()
                        selectedSlot = index
                        pickingSlot = index
                    },
                    onToggleExpand: {
                        Haptics.selection()
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                            expandedSlot = (expandedSlot == index) ? nil : index
                        }
                        scheduleHUDHideIfNeeded()
                    },
                    onRetry: {
                        Haptics.selection()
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
                .zIndex(isExpanded ? 10 : 1)
            }
        }
        .clipped()
    }

    // MARK: 横屏底部居中自动隐藏悬浮液态玻璃控制坞（绝不遮挡顶排镜头标题与右上角海康时钟）

    private var landscapeFloatingHUD: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            ScrollView(.horizontal, showsIndicators: false) {
                AdaptiveGlassContainer(spacing: 6) {
                    HStack(spacing: 6) {
                        Button {
                            closeWall()
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "xmark")
                                    .font(.system(size: 13.5, weight: .bold))
                                Text("退出")
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .frame(height: 38)
                            .liquidGlassMedia(in: Capsule(), tint: Color.black.opacity(0.36), interactive: true)
                        }
                        .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))

                        HStack(spacing: 5) {
                            Circle()
                                .fill(onlineCount > 0 ? Color.green : Color.orange)
                                .frame(width: 7, height: 7)
                            Text("\(onlineCount)/\(max(1, activeSlotCount)) 在线")
                                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.white)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .padding(.horizontal, 11)
                        .frame(height: 38)
                        .liquidGlassMedia(in: Capsule(), tint: Color.black.opacity(0.34), interactive: false)

                        if pageCount > 1 {
                            HStack(spacing: 3) {
                                Button {
                                    stepPage(by: -1)
                                } label: {
                                    Image(systemName: "chevron.left")
                                        .font(.system(size: 13, weight: .bold))
                                        .foregroundStyle(.white)
                                        .frame(width: 30, height: 32)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("上一组四路")

                                Text(pageRangeLabel)
                                    .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.92))
                                    .fixedSize(horizontal: true, vertical: false)

                                Button {
                                    stepPage(by: 1)
                                } label: {
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 13, weight: .bold))
                                        .foregroundStyle(.white)
                                        .frame(width: 30, height: 32)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("下一组四路")
                            }
                            .padding(.horizontal, 6)
                            .frame(height: 38)
                            .liquidGlassMedia(in: Capsule(), tint: Color.black.opacity(0.36), interactive: true)
                        }

                        if let expanded = expandedSlot, let cam = slots[expanded] {
                            Button {
                                openCameraDetail(cam)
                            } label: {
                                Label("回放/详情", systemImage: "clock.arrow.circlepath")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 12)
                                    .frame(height: 38)
                                    .liquidGlassMedia(in: Capsule(), tint: C.bar.opacity(0.55), interactive: true)
                            }
                            .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
                        }

                        Button {
                            Haptics.selection()
                            fillStretch.toggle()
                            scheduleHUDHideIfNeeded()
                        } label: {
                            Text(fillStretch ? "铺满" : "原比例")
                                .font(.system(size: 13.5, weight: .semibold))
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .frame(height: 38)
                                .liquidGlassMedia(in: Capsule(), tint: fillStretch ? C.bar.opacity(0.52) : Color.black.opacity(0.36), interactive: true)
                        }
                        .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))

                        Button {
                            Haptics.selection()
                            pickingSlot = expandedSlot ?? selectedSlot
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                    .font(.system(size: 13, weight: .semibold))
                                Text("换镜头")
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 11)
                            .frame(height: 38)
                            .liquidGlassMedia(in: Capsule(), tint: Color.black.opacity(0.36), interactive: true)
                        }
                        .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))

                        Button {
                            Haptics.selection()
                            refreshAllSlots()
                            scheduleHUDHideIfNeeded()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 38, height: 38)
                                .liquidGlassMedia(in: Circle(), tint: Color.black.opacity(0.36), interactive: true)
                        }
                        .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.92))
                        .accessibilityLabel("刷新全部镜头")

                        Button {
                            Haptics.selection()
                            toggleOrientation()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "rectangle.portrait")
                                    .font(.system(size: 13.5, weight: .semibold))
                                Text("竖屏")
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 11)
                            .frame(height: 38)
                            .liquidGlassMedia(in: Capsule(), tint: Color.black.opacity(0.36), interactive: true)
                        }
                        .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
                    }
                    .padding(.horizontal, 8)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.bottom, 6)
        }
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
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.12), in: Capsule())
            }
            .buttonStyle(.plain)

            HStack(spacing: 5) {
                Circle()
                    .fill(onlineCount > 0 ? Color.green : Color.orange)
                    .frame(width: 7, height: 7)
                Text("监控墙 · \(onlineCount)/\(max(1, activeSlotCount)) 在线")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .lineLimit(1)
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
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(C.bar, in: Capsule())
            }
            .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
        }
        .padding(.horizontal, 12)
        .background(Color(hex: 0x0B0D11))
    }

    private var portraitControlDeck: some View {
        let activeIdx = expandedSlot ?? selectedSlot
        let activeCam = slots.indices.contains(activeIdx) ? slots[activeIdx] : nil
        let activeUnmuted = unmutedSlot == activeIdx

        return VStack(spacing: 0) {
            // Selected channel info bar
            HStack(spacing: 8) {
                Text("画面 \(activeIdx + 1)")
                    .font(.caption2.weight(.bold))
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
                    icon: activeUnmuted ? "speaker.wave.2.fill" : "speaker.slash",
                    title: activeUnmuted ? "声音开" : "静音",
                    active: activeUnmuted
                ) {
                    Haptics.selection()
                    unmutedSlot = activeUnmuted ? nil : activeIdx
                }

                deckActionButton(
                    icon: expandedSlot == activeIdx ? "square.grid.2x2" : "arrow.up.left.and.arrow.down.right",
                    title: expandedSlot == activeIdx ? "四分屏" : "放大单看",
                    active: expandedSlot == activeIdx
                ) {
                    guard activeCam != nil else { return }
                    Haptics.selection()
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                        expandedSlot = (expandedSlot == activeIdx) ? nil : activeIdx
                    }
                }

                deckActionButton(
                    icon: "plus.magnifyingglass",
                    title: "画面缩放",
                    active: false
                ) {
                    guard activeCam != nil else { return }
                    Haptics.selection()
                    zoomCycleTokens[activeIdx] &+= 1
                }

                deckActionButton(
                    icon: fillStretch ? "arrow.up.left.and.down.right.magnifyingglass" : "rectangle.arrowtriangle.2.outward",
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
                Text("双击单看 · 双指自由放大缩小画面")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.52))
                Spacer()
                if pageCount > 1 {
                    HStack(spacing: 6) {
                        Button {
                            stepPage(by: -1)
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.white)
                                .frame(width: 26, height: 24)
                                .background(Color.white.opacity(0.12), in: Circle())
                        }
                        .buttonStyle(.plain)

                        Text("第 \(pageIndex + 1)/\(pageCount) 组 (\(pageRangeLabel))")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.86))

                        Button {
                            stepPage(by: 1)
                        } label: {
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.white)
                                .frame(width: 26, height: 24)
                                .background(Color.white.opacity(0.12), in: Circle())
                        }
                        .buttonStyle(.plain)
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
                                Circle()
                                    .fill(onlineState == true ? Color.green : (onlineState == false ? Color.gray : Color.orange))
                                    .frame(width: 7, height: 7)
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
                                assignedSlot == (activeIdx + 1) ? C.bar.opacity(0.24) : Color.white.opacity(0.06),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(
                                        assignedSlot == (activeIdx + 1) ? C.bar.opacity(0.75) : Color.clear,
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
        .background(Color(hex: 0x0E1015))
    }

    private func deckActionButton(icon: String, title: String, active: Bool, action: @escaping () -> Void) -> some View {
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
        }
        .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.95))
    }

    // MARK: Actions & Lifecycle

    private func handleTileSingleTap(index: Int, wideLayout: Bool) {
        if selectedSlot != index {
            Haptics.selection()
            selectedSlot = index
        }
        if wideLayout {
            withAnimation(.easeInOut(duration: 0.18)) {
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
        withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
            expandedSlot = (expandedSlot == index) ? nil : index
        }
        scheduleHUDHideIfNeeded()
    }

    private func scheduleHUDHideIfNeeded() {
        hudHideTask?.cancel()
        guard isLandscape, pickingSlot == nil else { return }
        hudHideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled, isLandscape, pickingSlot == nil else { return }
            withAnimation(.easeOut(duration: 0.22)) {
                showHUD = false
            }
        }
    }

    private func stepPage(by delta: Int) {
        guard pageCount > 1 else { return }
        Haptics.selection()
        pageIndex = (pageIndex + delta + pageCount) % pageCount
        expandedSlot = nil
        let start = pageIndex * 4
        let slice = Array(orderedCameras.dropFirst(start).prefix(4))
        var next: [GenericRow?] = [nil, nil, nil, nil]
        for (i, cam) in slice.enumerated() {
            next[i] = cam
        }
        slots = next
        playingFlags = [false, false, false, false]
        for i in 0..<4 { slotRevisions[i] = UUID() }
        persistSlots()
        scheduleHUDHideIfNeeded()
    }

    private func landscapeCameraPickerOverlay(for slotIndex: Int, safeInsets: EdgeInsets) -> some View {
        ZStack(alignment: .trailing) {
            Color.black.opacity(0.45)
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeOut(duration: 0.18)) {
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
                        withAnimation(.easeOut(duration: 0.18)) {
                            pickingSlot = nil
                            pickerQuery = ""
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white.opacity(0.85))
                            .frame(width: 28, height: 28)
                            .background(Color.white.opacity(0.14), in: Circle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                Divider().overlay(Color.white.opacity(0.12))

                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(orderedCameras) { cam in
                            let onlineState = reachability.effectiveOnlineState(for: cam)
                            let assigned = slotNumberForCamera(cam)
                            Button {
                                assign(camera: cam, to: slotIndex)
                                withAnimation(.easeOut(duration: 0.18)) {
                                    pickingSlot = nil
                                    pickerQuery = ""
                                }
                            } label: {
                                HStack(spacing: 8) {
                                    Circle()
                                        .fill(onlineState == true ? Color.green : (onlineState == false ? Color.gray : Color.orange))
                                        .frame(width: 7, height: 7)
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
            }
            .padding(.trailing, safeInsets.trailing)
            .frame(width: 290 + safeInsets.trailing)
            .frame(maxHeight: .infinity)
            .background(.ultraThinMaterial)
            .background(Color.black.opacity(0.72))
        }
    }

    private func cameraPickerSheet(for slotIndex: Int) -> some View {
        StackNavigation {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("搜索摄像头", text: $pickerQuery)
                        .font(.subheadline)
                    if !pickerQuery.isEmpty {
                        Button { pickerQuery = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: 36)
                .adaptiveSearchField()
                .padding(12)

                List(filteredPickerCameras) { cam in
                    let onlineState = reachability.effectiveOnlineState(for: cam)
                    Button {
                        assign(camera: cam, to: slotIndex)
                        pickingSlot = nil
                        pickerQuery = ""
                    } label: {
                        HStack(spacing: 8) {
                            if let onlineState {
                                Circle()
                                    .fill(onlineState ? Color.green : Color.gray)
                                    .frame(width: 8, height: 8)
                            }
                            Text(cam.title)
                                .foregroundStyle(onlineState == false ? .secondary : .primary)
                            Spacer()
                            if let onlineState {
                                Text(onlineState ? "在线" : "离线")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(onlineState ? C.okGreen : C.sub)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background((onlineState ? C.okGreen : C.sub).opacity(0.12), in: Capsule())
                            }
                            if slots[slotIndex]?.id == cam.id {
                                Image(systemName: "checkmark").foregroundStyle(C.bar)
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .hideScrollBackground()
                .background(C.bg)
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
        let list = orderedCameras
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
        pageIndex = 0
    }

    private func assign(camera: GenericRow, to slotIndex: Int) {
        guard slots.indices.contains(slotIndex) else { return }
        Haptics.selection()
        if let existingIdx = slots.firstIndex(where: { $0?.id == camera.id }), existingIdx != slotIndex {
            let previous = slots[slotIndex]
            slots[slotIndex] = camera
            slots[existingIdx] = previous
            slotRevisions[slotIndex] = UUID()
            slotRevisions[existingIdx] = UUID()
        } else {
            slots[slotIndex] = camera
            slotRevisions[slotIndex] = UUID()
        }
        persistSlots()
    }

    private func persistSlots() {
        let keys = slots.compactMap { $0.map { CameraUserPreferences.cameraKey($0) } }
        CameraUserPreferences.saveQuadWallKeys(keys, unit: unitID)
    }

    private func refreshAllSlots() {
        for i in 0..<4 where slots[i] != nil {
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
        isLandscape.toggle()
        showHUD = true
        if isLandscape {
            AppOrientationDelegate.enterLandscape()
        } else {
            AppOrientationDelegate.returnToPortrait()
        }
        rotateGuardTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 280_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.16)) {
                isRotating = false
            }
            scheduleHUDHideIfNeeded()
        }
    }

    private func openCameraDetail(_ camera: GenericRow) {
        guard !wallDismissing else { return }
        hudHideTask?.cancel()
        rotateGuardTask?.cancel()
        wallDismissing = true
        let needsPortrait = isLandscape || AppOrientationDelegate.orientationMask != .portrait
        AppOrientationDelegate.returnToPortrait()
        if needsPortrait {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                onOpenDetail(camera)
            }
        } else {
            onOpenDetail(camera)
        }
    }

    private func closeWall() {
        guard !wallDismissing else { return }
        hudHideTask?.cancel()
        rotateGuardTask?.cancel()
        wallDismissing = true
        let needsPortrait = isLandscape || AppOrientationDelegate.orientationMask != .portrait
        AppOrientationDelegate.returnToPortrait()
        if needsPortrait {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                onClose()
            }
        } else {
            onClose()
        }
    }
}

/// Isolated single quadrant tile with its own `@StateObject` telemetry & 120Hz pinch-to-zoom state.
private struct QuadSlotTileView: View {
    let index: Int
    let camera: GenericRow?
    let revision: UUID
    let zoomCycleToken: Int
    let shouldPlay: Bool
    let isFocused: Bool
    let isExpanded: Bool
    let isUnmuted: Bool
    let fillStretch: Bool
    let showControls: Bool
    let wideLayout: Bool
    let safeInsets: EdgeInsets
    let onPlayingChanged: (Bool) -> Void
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
                    shouldPlay: shouldPlay,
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
                    },
                    onBindZoomControls: { resetAction, cycleAction in
                        model.resetZoomHandler = resetAction
                        model.cycleZoomHandler = cycleAction
                    },
                    onSingleTap: onSingleTap,
                    onDoubleTap: onDoubleTap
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
                    VStack(spacing: 6) {
                        Text(msg)
                            .font(.system(size: isExpanded ? 12.5 : 10.5))
                            .foregroundStyle(.white.opacity(0.90))
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 8)
                        HStack(spacing: 8) {
                            Button(action: onRetry) {
                                Text("重试")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(C.bar, in: Capsule())
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)

                            Button(action: onPickCamera) {
                                Text("换镜头")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(Color.white.opacity(0.22), in: Capsule())
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(8)
                    .background(Color.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .padding(6)
                case .playing, .empty:
                    EmptyView()
                }

                // Minimal HUD: when hidden in landscape, ONLY a sleek translucent corner camera badge remains!
                VStack(spacing: 0) {
                    HStack(alignment: .top, spacing: 4) {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(statusDotColor(model.status))
                                .frame(width: 6, height: 6)
                            Text(camera.title)
                                .font(.system(size: isExpanded ? 13 : 10.5, weight: .semibold))
                                .foregroundStyle(.white.opacity(showControls ? 0.98 : 0.84))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3.5)
                        .background(Color.black.opacity(showControls ? 0.56 : 0.34), in: Capsule())
                        .allowsHitTesting(false)

                        if model.zoomScale > 1.05 {
                            Button {
                                Haptics.selection()
                                model.resetZoomHandler?()
                            } label: {
                                Text(String(format: "%.1f× 还原", model.zoomScale))
                                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3.5)
                                    .background(C.bar.opacity(0.88), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }

                        Spacer(minLength: 2)

                        if showControls {
                            HStack(spacing: 4) {
                                tileIconButton(
                                    systemName: isUnmuted ? "speaker.wave.2.fill" : "speaker.slash",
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
                    .padding(.top, 8)
                    .padding(.leading, (wideLayout && (isExpanded || index % 2 == 0)) ? max(10, safeInsets.leading) : 6)
                    .padding(.trailing, (wideLayout && (isExpanded || index % 2 == 1)) ? max(10, safeInsets.trailing) : 6)

                    Spacer(minLength: 0)

                    if showControls {
                        HStack(spacing: 6) {
                            if case let .playing(res, rate) = model.status {
                                let info = [res, rate].filter { !$0.isEmpty }.joined(separator: " · ")
                                if !info.isEmpty {
                                    Text(info)
                                        .font(.system(size: isExpanded ? 11 : 9.5, weight: .medium).monospacedDigit())
                                        .foregroundStyle(.white.opacity(0.88))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2.5)
                                        .background(Color.black.opacity(0.50), in: Capsule())
                                        .allowsHitTesting(false)
                                }
                            }
                            Spacer()
                            if isExpanded && !wideLayout {
                                Button {
                                    onOpenDetail(camera)
                                } label: {
                                    Label("回放 / 详情", systemImage: "clock.arrow.circlepath")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .liquidGlassMedia(in: Capsule(), tint: C.bar.opacity(0.45), interactive: true)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.leading, (wideLayout && (isExpanded || index % 2 == 0)) ? max(10, safeInsets.leading) : 6)
                        .padding(.trailing, (wideLayout && (isExpanded || index % 2 == 1)) ? max(10, safeInsets.trailing) : 6)
                        .padding(.bottom, (wideLayout && (isExpanded || index >= 2)) ? max(50, safeInsets.bottom + 46) : 6)
                        .transition(.opacity)
                    }
                }
            }
        }
        .clipped()
        .overlay {
            if isFocused && !isExpanded && (showControls || !wideLayout) {
                Rectangle()
                    .strokeBorder(C.bar.opacity(0.92), lineWidth: 1.8)
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: zoomCycleToken) { _ in
            model.cycleZoomHandler?()
        }
        .onChange(of: camera?.id) { nextID in
            model.resetZoomHandler?()
            model.zoomScale = 1.0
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
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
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

/// Manages URL fetching (with 1 automatic silent retry) + hardware/software auto-fallback for a single slot.
private struct QuadSlotPlayerContainer: View {
    let camera: GenericRow
    let slotIndex: Int
    let revision: UUID
    let shouldPlay: Bool
    let muted: Bool
    let fillStretch: Bool
    let onStatusChanged: (QuadSlotStatus) -> Void
    let onZoomChanged: (CGFloat) -> Void
    let onBindZoomControls: (@escaping () -> Void, @escaping () -> Void) -> Void
    let onSingleTap: () -> Void
    let onDoubleTap: () -> Void

    @State private var streamURL: URL?
    @State private var useSoftwareFallback = false
    @State private var playRevision = UUID()
    @State private var initialRevision: UUID? = nil
    @State private var initialCameraID: String? = nil

    private struct FetchKey: Equatable {
        let cameraID: String
        let revision: UUID
        let shouldPlay: Bool
    }

    var body: some View {
        QuadSlotVLCView(
            url: shouldPlay ? streamURL : nil,
            revision: playRevision,
            softwareDecode: useSoftwareFallback,
            muted: muted,
            fillStretch: fillStretch,
            captureThumbIfMissing: CameraThumbnailCache.shared.cachedImage(for: camera) == nil,
            onPictureConfirmed: { res, rate, snapshot in
                if let snapshot {
                    CameraThumbnailCache.shared.store(snapshot, for: camera)
                }
                CameraReachabilityStore.shared.mark(camera, online: true)
                onStatusChanged(.playing(resolution: res, bitrate: rate))
            },
            onMetricsUpdated: { res, rate in
                onStatusChanged(.playing(resolution: res, bitrate: rate))
            },
            onFailure: { message in
                if !useSoftwareFallback {
                    useSoftwareFallback = true
                    playRevision = UUID()
                    onStatusChanged(.connecting)
                } else {
                    onStatusChanged(.failed(message))
                }
            },
            onZoomChanged: onZoomChanged,
            onBindZoomControls: onBindZoomControls,
            onSingleTap: onSingleTap,
            onDoubleTap: onDoubleTap
        )
        .task(id: FetchKey(cameraID: camera.id, revision: revision, shouldPlay: shouldPlay)) {
            guard shouldPlay else {
                streamURL = nil
                return
            }
            if initialCameraID != camera.id {
                initialCameraID = camera.id
                initialRevision = revision
            }
            let isManualRetry = (initialRevision != nil && initialRevision != revision)
            if !isManualRetry && CameraReachabilityStore.shared.effectiveOnlineState(for: camera) == false {
                streamURL = nil
                onStatusChanged(.failed("该点位当前离线"))
                return
            }
            useSoftwareFallback = false
            streamURL = nil
            onStatusChanged(.connecting)
            // Stagger NVR RTSP handshakes cleanly so 4 streams never starve each other or hit ISC rate limit
            if slotIndex > 0 {
                try? await Task.sleep(nanoseconds: UInt64(slotIndex) * 480_000_000)
                guard !Task.isCancelled else { return }
            }
            await fetchStreamURL()
        }
    }

    private func fetchStreamURL() async {
        let code = Net.str(camera.raw, "cameraIndexCode")
        let fallback = CameraStreamAddress.parse(Net.str(camera.raw, "url"))
        do {
            let url: URL
            if let prefetched = await CameraLiveURLPrefetcher.shared.consume(cameraID: code) {
                url = prefetched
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
                            ["indexCode": code, "type": "hikvision", "previewType": "rtsp"]
                        )
                        resolved = try CameraStreamAddress.fromResponse(response, liveFallback: fallback)
                        break
                    } catch {
                        lastErr = error
                        if attempt < 2 && !(error is CancellationError) {
                            try? await Task.sleep(nanoseconds: 850_000_000)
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
            guard CameraStreamAddress.isRTSP(url) else {
                throw APIError.message("流地址不兼容")
            }
            streamURL = url
            playRevision = UUID()
        } catch {
            if !Task.isCancelled {
                let rawMsg = error.localizedDescription
                if !(error is URLError) {
                    let isTransient = rawMsg.contains("超时") || rawMsg.contains("繁忙") || rawMsg.contains("网络") || rawMsg.contains("登录")
                    if !isTransient {
                        CameraReachabilityStore.shared.mark(camera, online: false)
                    }
                }
                let msg = rawMsg == "后台未返回可播放地址"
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
    let muted: Bool
    let fillStretch: Bool
    let captureThumbIfMissing: Bool
    let onPictureConfirmed: (String, String, UIImage?) -> Void
    let onMetricsUpdated: (String, String) -> Void
    let onFailure: (String) -> Void
    let onZoomChanged: (CGFloat) -> Void
    let onBindZoomControls: (@escaping () -> Void, @escaping () -> Void) -> Void
    let onSingleTap: () -> Void
    let onDoubleTap: () -> Void

    fileprivate final class QuadVideoHostView: UIView, UIScrollViewDelegate {
        let scrollView = UIScrollView()
        let zoomContainer = UIView()
        weak var renderView: UIView?
        var onContainerSizeChanged: ((CGSize) -> Void)?
        var onSingleTap: (() -> Void)?
        var onDoubleTap: (() -> Void)?
        var onZoomChanged: ((CGFloat) -> Void)?

        private var lastBoundsSize: CGSize = .zero
        var fillStretch: Bool = true {
            didSet { if oldValue != fillStretch { applyStretchTransform() } }
        }
        var videoSize: CGSize = CGSize(width: 16, height: 9) {
            didSet { if oldValue != videoSize { applyStretchTransform() } }
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            setup()
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
            setup()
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

            let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap))
            doubleTap.numberOfTapsRequired = 2
            doubleTap.cancelsTouchesInView = false
            scrollView.addGestureRecognizer(doubleTap)

            let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
            singleTap.numberOfTapsRequired = 1
            singleTap.cancelsTouchesInView = false
            singleTap.require(toFail: doubleTap)
            scrollView.addGestureRecognizer(singleTap)
        }

        @objc private func handleSingleTap() {
            onSingleTap?()
        }

        @objc private func handleDoubleTap() {
            if scrollView.zoomScale > 1.05 {
                resetZoom(animated: true)
            } else {
                onDoubleTap?()
            }
        }

        func resetZoom(animated: Bool) {
            scrollView.setZoomScale(1.0, animated: animated)
            scrollView.isScrollEnabled = false
            onZoomChanged?(1.0)
        }

        func cycleZoom() {
            let current = scrollView.zoomScale
            let target: CGFloat = current < 1.8 ? 2.0 : (current < 2.8 ? 3.2 : 1.0)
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
            onZoomChanged?(target)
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
            scrollView.isScrollEnabled = scale > 1.01
            onZoomChanged?(scale)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.width > 1, bounds.height > 1 else { return }
            guard bounds.size != lastBoundsSize else { return }
            lastBoundsSize = bounds.size
            let applyLayout = {
                self.scrollView.frame = self.bounds
                if self.scrollView.zoomScale != 1.0 {
                    self.scrollView.setZoomScale(1.0, animated: false)
                    self.onZoomChanged?(1.0)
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
            onContainerSizeChanged?(bounds.size)
        }

        /// Keep VLC renderView & OpenGL subview pinned edge-to-edge to containerBounds while
        /// `VLCVideoAspectHelper` controls true stretch-to-fill (`"W:H"`) vs native original ratio (`nil`).
        func applyStretchTransform(respectInheritedAnimation: Bool = false) {
            let containerBounds = zoomContainer.bounds
            guard let rv = renderView, containerBounds.width > 1, containerBounds.height > 1 else { return }
            let apply = {
                rv.transform = .identity
                rv.clipsToBounds = true
                rv.frame = containerBounds
                for glView in rv.subviews {
                    glView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                    glView.frame = rv.bounds
                    glView.setNeedsLayout()
                }
                rv.layoutIfNeeded()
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
        host.onContainerSizeChanged = { [weak coordinator = context.coordinator] size in
            coordinator?.updateContainerSize(size)
        }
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
            host.onContainerSizeChanged = { [weak coordinator = context.coordinator] size in
                coordinator?.updateContainerSize(size)
            }
            host.onSingleTap = onSingleTap
            host.onDoubleTap = onDoubleTap
            host.onZoomChanged = onZoomChanged
            c.attachHost(host)
        }
        c.captureThumbIfMissing = captureThumbIfMissing
        c.onPictureConfirmed = onPictureConfirmed
        c.onMetricsUpdated = onMetricsUpdated
        c.onFailure = onFailure
        c.update(url: url, revision: revision, softwareDecode: softwareDecode, muted: muted, fillStretch: fillStretch)
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        if let host = uiView as? QuadVideoHostView {
            host.onContainerSizeChanged = nil
        }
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
        private static let setupQueue = DispatchQueue(label: "com.patrol.checkin.quad-wall.setup", qos: .userInitiated)
        private static let stopQueue = DispatchQueue(label: "com.patrol.checkin.quad-wall.stop", qos: .userInitiated, attributes: .concurrent)

        private weak var hostView: QuadVideoHostView?
        var captureThumbIfMissing = false
        var onPictureConfirmed: ((String, String, UIImage?) -> Void)?
        var onMetricsUpdated: ((String, String) -> Void)?
        var onFailure: ((String) -> Void)?

        fileprivate func attachHost(_ host: QuadVideoHostView) { hostView = host }
        fileprivate func detachHost() { hostView = nil }

        private var activeURL: URL?
        private var activeRevision: UUID?
        private var activeSoftware = false
        private var activePlayer: VLCMediaPlayer?
        private var activeRenderView: UIView?
        private var activeStopFlag: StopFlag?
        private var activeQueue: DispatchQueue?
        private var timeoutTask: Task<Void, Never>?
        private var pictureConfirmed = false
        private var currentMuted = true
        private var currentFillStretch = true
        private var containerSize: CGSize = .zero
        private var lastAppliedAspectKey: String?
        private var aspectSettleWork: DispatchWorkItem?
        private var lastBytes = 0
        private var lastDate: Date?

        func updateContainerSize(_ size: CGSize) {
            guard size.width > 2, size.height > 2 else { return }
            containerSize = size
            applyAspectRatioIfNeeded(force: false)
            aspectSettleWork?.cancel()
            let rev = activeRevision
            let work = DispatchWorkItem { [weak self] in
                guard let self, let rev, self.activeRevision == rev else { return }
                self.hostView?.applyStretchTransform()
                self.applyAspectRatioIfNeeded(force: true)
            }
            aspectSettleWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.42, execute: work)
        }

        private func applyAspectRatioIfNeeded(force: Bool) {
            guard let player = activePlayer, let queue = activeQueue, let flag = activeStopFlag else { return }
            let effectiveSize = (containerSize.width > 2 && containerSize.height > 2)
                ? containerSize
                : (hostView?.bounds.size ?? .zero)
            let key = VLCVideoAspectHelper.ratioString(fillScreen: currentFillStretch, containerSize: effectiveSize) ?? "native"
            if key == lastAppliedAspectKey && (!force || !currentFillStretch) { return }
            lastAppliedAspectKey = key
            let fill = currentFillStretch
            queue.async {
                guard !flag.isStopped else { return }
                VLCVideoAspectHelper.apply(on: player, fillScreen: fill, containerSize: effectiveSize)
            }
        }

        func update(url: URL?, revision: UUID, softwareDecode: Bool, muted: Bool, fillStretch: Bool) {
            let fillChanged = currentFillStretch != fillStretch
            currentFillStretch = fillStretch
            if let host = hostView, host.bounds.width > 2, host.bounds.height > 2 {
                containerSize = host.bounds.size
            }
            if url != activeURL || revision != activeRevision || softwareDecode != activeSoftware {
                activeURL = url
                activeRevision = revision
                activeSoftware = softwareDecode
                currentMuted = muted
                stopActive()
                if let url {
                    start(url: url, revision: revision, softwareDecode: softwareDecode, muted: muted)
                }
            } else {
                if currentMuted != muted {
                    currentMuted = muted
                    setMuted(muted)
                }
                if fillChanged {
                    applyAspectRatioIfNeeded(force: true)
                } else {
                    applyAspectRatioIfNeeded(force: false)
                }
            }
        }

        private func setMuted(_ muted: Bool) {
            guard let player = activePlayer, let queue = activeQueue, let flag = activeStopFlag else { return }
            queue.async {
                guard !flag.isStopped else { return }
                player.audio?.isMuted = muted
            }
        }

        private func start(url: URL, revision: UUID, softwareDecode: Bool, muted: Bool) {
            guard let host = hostView else { return }
            pictureConfirmed = false
            lastBytes = 0
            lastDate = nil

            let renderView = UIView(frame: host.zoomContainer.bounds)
            renderView.backgroundColor = .black
            renderView.isUserInteractionEnabled = false
            host.zoomContainer.addSubview(renderView)
            host.renderView = renderView
            host.applyStretchTransform()
            activeRenderView = renderView
            lastAppliedAspectKey = nil
            if host.bounds.width > 2 && host.bounds.height > 2 {
                containerSize = host.bounds.size
            }

            let flag = StopFlag()
            activeStopFlag = flag
            let queue = DispatchQueue(label: "com.patrol.checkin.quad-wall.run.\(revision.uuidString.prefix(8))", qos: .userInitiated)
            activeQueue = queue

            Self.setupQueue.async { [weak self] in
                let player = VLCMediaPlayer()
                let media = VLCMedia(url: url)
                media.addOption(":rtsp-tcp")
                media.addOption(":no-rtsp-mcast")
                media.addOption(":network-caching=420")
                media.addOption(":live-caching=420")
                media.addOption(":rtsp-frame-buffer-size=512000")
                media.addOption(":avcodec-fast")
                media.addOption(":avcodec-threads=2")
                media.addOption(":avcodec-skip-loop-filter=4")
                media.addOption(":drop-late-frames")
                media.addOption(":clock-jitter=0")
                media.addOption(":clock-synchro=0")
                if softwareDecode {
                    media.addOption(":avcodec-hw=none")
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.activeRevision == revision, !flag.isStopped else {
                        NotificationCenter.default.removeObserver(player)
                        queue.async { withExtendedLifetime(player) {} }
                        return
                    }
                    self.activePlayer = player
                    player.drawable = renderView
                    player.media = media
                    player.delegate = self
                    let initFill = self.currentFillStretch
                    let initSize = self.containerSize
                    self.lastAppliedAspectKey = VLCVideoAspectHelper.ratioString(fillScreen: initFill, containerSize: initSize) ?? "native"
                    queue.async {
                        guard !flag.isStopped else { return }
                        player.play()
                        player.audio?.isMuted = muted
                        VLCVideoAspectHelper.apply(on: player, fillScreen: initFill, containerSize: initSize)
                    }
                    self.schedulePoll(player: player, media: media, queue: queue, flag: flag, revision: revision)
                }
            }

            timeoutTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(nanoseconds: 10_000_000_000) } catch { return }
                guard let self, self.activeRevision == revision, !self.pictureConfirmed else { return }
                self.stopActive()
                self.onFailure?("连接超时")
            }
        }

        private func schedulePoll(player: VLCMediaPlayer, media: VLCMedia, queue: DispatchQueue, flag: StopFlag, revision: UUID) {
            let interval: DispatchTimeInterval = pictureConfirmed ? .milliseconds(3500) : .milliseconds(150)
            queue.asyncAfter(deadline: .now() + interval) { [weak self] in
                guard !flag.isStopped else { return }
                let stats = media.statistics
                let bytes = max(Int(stats.readBytes), Int(stats.demuxReadBytes))
                let displayed = stats.displayedPictures > 0
                let decoded = Int(stats.decodedVideo)
                let hasVideoOut = player.hasVideoOut
                let videoSize = hasVideoOut ? player.videoSize : .zero
                let ready = displayed || (hasVideoOut && videoSize.width > 0 && videoSize.height > 0 && decoded > 0)
                let now = Date()
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.activeRevision == revision, !flag.isStopped else { return }
                    if videoSize.width > 0 && videoSize.height > 0 {
                        let sizeChanged = self.hostView?.videoSize != videoSize
                        self.hostView?.videoSize = videoSize
                        if sizeChanged {
                            self.applyAspectRatioIfNeeded(force: true)
                        }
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
                        self.setMuted(self.currentMuted)
                        self.applyAspectRatioIfNeeded(force: true)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                            guard let self, self.activeRevision == revision, !flag.isStopped else { return }
                            self.hostView?.applyStretchTransform()
                            self.applyAspectRatioIfNeeded(force: true)
                        }
                        self.onPictureConfirmed?(res, rate, nil)
                        if self.captureThumbIfMissing {
                            self.captureThumb(player: player, queue: queue, flag: flag, res: res, rate: rate)
                        }
                    } else if self.pictureConfirmed && (!res.isEmpty || !rate.isEmpty) {
                        self.onMetricsUpdated?(res, rate)
                    }
                    self.schedulePoll(player: player, media: media, queue: queue, flag: flag, revision: revision)
                }
            }
        }

        private func captureThumb(player: VLCMediaPlayer, queue: DispatchQueue, flag: StopFlag, res: String, rate: String) {
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("quad-thumb-\(UUID().uuidString).png")
            queue.asyncAfter(deadline: .now() + .milliseconds(600)) { [weak self] in
                guard !flag.isStopped else { return }
                player.saveVideoSnapshot(at: tempURL.path, withWidth: 320, andHeight: 180)
                func pollQuadThumb(_ attempt: Int) {
                    if let data = try? Data(contentsOf: tempURL),
                       CameraMP4Recorder.isCompletePNG(data),
                       let img = UIImage(data: data) {
                        try? FileManager.default.removeItem(at: tempURL)
                        DispatchQueue.main.async { self?.onPictureConfirmed?(res, rate, img) }
                        return
                    }
                    if attempt >= 8 {
                        let img = (try? Data(contentsOf: tempURL)).flatMap { UIImage(data: $0) }
                        try? FileManager.default.removeItem(at: tempURL)
                        guard let img else { return }
                        DispatchQueue.main.async { self?.onPictureConfirmed?(res, rate, img) }
                        return
                    }
                    queue.asyncAfter(deadline: .now() + .milliseconds(35)) {
                        pollQuadThumb(attempt + 1)
                    }
                }
                queue.asyncAfter(deadline: .now() + .milliseconds(90)) {
                    pollQuadThumb(0)
                }
            }
        }

        private static func formatRes(_ size: CGSize) -> String {
            let h = Int(round(min(size.width, size.height)))
            guard h > 100 else { return "" }
            if h >= 2100 { return "4K" }
            if h >= 1400 { return "2K" }
            if h >= 1000 { return "1080P" }
            if h >= 700 { return "720P" }
            return "480P"
        }

        private static func formatRate(_ bps: Double) -> String {
            guard bps >= 512 else { return "" }
            let kb = bps / 1024.0
            if kb >= 1024 { return String(format: "%.1f MB/s", kb / 1024.0) }
            return "\(Int(round(kb))) KB/s"
        }

        private static func removeObserversRecursively(from view: UIView) {
            NotificationCenter.default.removeObserver(view)
            for sub in view.subviews { removeObserversRecursively(from: sub) }
        }

        func stopActive() {
            timeoutTask?.cancel()
            timeoutTask = nil
            aspectSettleWork?.cancel()
            aspectSettleWork = nil
            pictureConfirmed = false
            activeStopFlag?.markStopped()
            activeStopFlag = nil

            let stopping = activePlayer
            let renderView = activeRenderView
            let queue = activeQueue ?? Self.stopQueue
            activePlayer = nil
            activeRenderView = nil
            activeQueue = nil

            if let stopping {
                stopping.delegate = nil
                NotificationCenter.default.removeObserver(stopping)
            }
            if let renderView {
                Self.removeObserversRecursively(from: renderView)
                renderView.isHidden = true
                renderView.removeFromSuperview()
            }
            if let stopping {
                queue.async {
                    stopping.stop()
                    withExtendedLifetime(stopping) {}
                    if let renderView {
                        DispatchQueue.main.async { withExtendedLifetime(renderView) {} }
                    }
                }
            }
        }

        nonisolated func mediaPlayerStateChanged(_ notification: Notification) {
            guard let changed = notification.object as? VLCMediaPlayer else { return }
            let state = changed.state
            let pid = ObjectIdentifier(changed)
            DispatchQueue.main.async { [weak self] in
                guard let self, let player = self.activePlayer, ObjectIdentifier(player) == pid else { return }
                if state == .playing {
                    self.applyAspectRatioIfNeeded(force: true)
                } else if state == .error || state == .ended {
                    self.stopActive()
                    self.onFailure?(state == .ended ? "流已断开" : "连接失败")
                }
            }
        }
    }
}
