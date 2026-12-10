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
}

struct VideoCatalogScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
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
        let favs = rows.filter { isFavorite($0) }
        if showFavoritesOnly { return favs }
        let rest = rows.filter { !isFavorite($0) }
        return favs + rest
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
        favoriteKeys = CameraUserPreferences.favoriteKeys()
        recentKeys = CameraUserPreferences.recentKeys()
    }

    static func prewarmPlayer() {
        CameraStreamPlayer.prewarm()
    }

    private func toggleFavorite(_ camera: GenericRow) {
        Haptics.selection()
        CameraUserPreferences.toggleFavorite(camera)
        favoriteKeys = CameraUserPreferences.favoriteKeys()
    }

    private func openCamera(_ camera: GenericRow) {
        CameraLiveURLPrefetcher.shared.prefetch(camera: camera)
        CameraUserPreferences.recordRecent(camera)
        recentKeys = CameraUserPreferences.recentKeys()
        selectedCamera = camera
    }

    private func cameraOnlineState(_ camera: GenericRow) -> Bool? {
        for key in ["online", "isOnline", "cameraStatus", "status"] {
            let val = Net.str(camera.raw, key).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if val.isEmpty { continue }
            if ["1", "true", "online", "在线", "正常"].contains(val) { return true }
            if ["0", "false", "offline", "离线", "断开"].contains(val) { return false }
        }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "视频监控", back: { dismiss() })
            searchBar
            if app.orgUnits.count > 1 {
                unitFilterBar
            }
            if !recentCameras.isEmpty {
                recentCamerasBar
            }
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
                                    ZStack(alignment: .bottomTrailing) {
                                        Image(systemName: fav ? "star.circle.fill" : "video.fill")
                                            .font(.subheadline)
                                            .foregroundStyle(fav ? Color.orange : Color.accentColor)
                                            .frame(width: 30, height: 30)
                                            .background(
                                                (fav ? Color.orange : Color.accentColor).opacity(0.11),
                                                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            )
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
                                            .foregroundStyle(.primary)
                                            .multilineTextAlignment(.leading)
                                        HStack(spacing: 6) {
                                            if let plantLabel = cameraPlantName(camera), activeOrgUnit?.isAggregate == true {
                                                Text(plantLabel)
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                            }
                                            if let onlineState {
                                                Text(onlineState ? "在线" : "离线")
                                                    .font(.caption2.weight(.medium))
                                                    .foregroundStyle(onlineState ? Color.green : Color.secondary)
                                            }
                                        }
                                    }
                                    Spacer(minLength: 4)
                                }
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
                        HStack {
                            Text(showFavoritesOnly ? "已收藏监控" : "监控点位")
                            Spacer()
                            if showFavoritesOnly {
                                Text("\(displayedRows.count) 路").monospacedDigit()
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
            .softScrollEdges(.vertical)
            .refreshable { await load(first: true) }
            .dismissKeyboardOnDrag()
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea(edges: .bottom))
        .navigationBarHidden(true)
        .keyboardDoneToolbar()
        .push(item: $selectedCamera) { camera in
            CameraDetail(
                row: camera,
                cameras: displayedRows,
                onClose: {
                    loadLocalPrefs()
                    selectedCamera = nil
                },
                onStateChanged: {
                    loadLocalPrefs()
                }
            )
        }
        .task(id: Search(unit: activeUnitID, query: query)) {
            if !query.isEmpty {
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled else { return }
            }
            await load(first: true)
        }
        .onAppear {
            loadLocalPrefs()
            CameraStreamPlayer.prewarm()
        }
    }

    private var recentCamerasBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Text("最近")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(recentCameras) { camera in
                    Button {
                        Haptics.selection()
                        openCamera(camera)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(C.bar)
                            Text(camera.title)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.primary)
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
        .background(Color(uiColor: .systemGroupedBackground))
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
        .background(Color(uiColor: .systemGroupedBackground))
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
        .background(Color(uiColor: .systemGroupedBackground))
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
        let hasInstantCache = first && !rows.isEmpty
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
                let row = GenericRow.from(item, index: (next - 1) * 30 + index)
                if seen.insert(row.id).inserted { results.append(row) }
            }
            rows = results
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

@MainActor
private final class CameraPlaybackController: ObservableObject {
    @Published var isPaused = false
    @Published var isMuted = false
    @Published var rate: Float = 1.0
    @Published var isSeekable = false
    @Published var position: Float = 0
    @Published var timeMs: Int32 = 0
    @Published var lengthMs: Int32 = 0
    @Published var zoomScale: CGFloat = 1.0
    @Published var surfaceMountCount = 0
    @Published var videoResolutionText = ""
    @Published var bitrateText = ""

    weak var coordinator: CameraStreamPlayer.Coordinator?

    func resetForNewStream() {
        isPaused = false
        rate = 1.0
        isSeekable = false
        position = 0
        timeMs = 0
        lengthMs = 0
        zoomScale = 1.0
        videoResolutionText = ""
        bitrateText = ""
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

    func seekInStream(to fraction: Float) -> Bool {
        guard isSeekable else { return false }
        let clamped = min(1, max(0, fraction))
        position = clamped
        coordinator?.seek(to: clamped)
        return true
    }

    func jumpInStream(by seconds: Int32) -> Bool {
        guard isSeekable else { return false }
        coordinator?.jump(by: seconds)
        return true
    }

    func captureSnapshot(completion: @escaping (Result<UIImage, Error>) -> Void) {
        guard let coordinator else {
            completion(.failure(APIError.message("当前未在播放画面")))
            return
        }
        coordinator.captureSnapshot(completion: completion)
    }
}

private struct CapturedSnapshot: Identifiable {
    let id = UUID()
    let image: UIImage
    let cameraTitle: String
    let capturedAt: Date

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

private struct CameraDetail: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    let row: GenericRow
    var cameras: [GenericRow] = []
    var onClose: (() -> Void)? = nil
    var onStateChanged: (() -> Void)? = nil

    @StateObject private var controller = CameraPlaybackController()
    @State private var currentRow: GenericRow?
    @State private var preferredProfile: StreamProfile = .rtspTCPSoftware
    @State private var mode: Mode = .live
    @State private var start = Date().addingTimeInterval(-3600)
    @State private var end = Date()
    @State private var replayAnchor = Date().addingTimeInterval(-3600)
    @State private var request: Request?
    @State private var session: StreamSession?
    @State private var lastStreamURL: URL?
    @State private var prefetchedLiveURL: URL?
    @State private var prefetchedLiveAt: Date?
    @State private var playing = false
    @State private var error: String?
    @State private var diagnostic: String?
    @State private var vlcLogs = ""
    @State private var copiedLogs = false

    @State private var isFullscreen = false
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
    @State private var isScrubbing = false
    @State private var scrubFraction: Double = 0
    @State private var statusBanner: String?
    @State private var suppressReplayRangeReset = false
    @State private var prefsInitialized = false
    @State private var isCurrentFavorite = false
    @State private var autoReconnectCount = 0
    @State private var resumeLiveOnForeground = false
    @State private var resumeLiveOnAppear = false
    @State private var pendingReplayRate: Float?
    @State private var recentSnapshot: CapturedSnapshot?
    @State private var shareSnapshot: CapturedSnapshot?
    @State private var reportSnapshot: CapturedSnapshot?

    private var activeRow: GenericRow { currentRow ?? row }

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

    private var currentReplayDate: Date {
        if isScrubbing {
            return start.addingTimeInterval(replaySpan * scrubFraction)
        }
        if controller.lengthMs > 0 && controller.position > 0 && abs(replayAnchor.timeIntervalSince(start)) < 2 {
            return start.addingTimeInterval(replaySpan * Double(controller.position))
        }
        let elapsed = max(0, Double(controller.timeMs) / 1000.0)
        return min(end, max(start, replayAnchor.addingTimeInterval(elapsed)))
    }

    private var currentReplayFraction: Double {
        if isScrubbing { return scrubFraction }
        return min(1, max(0, currentReplayDate.timeIntervalSince(start) / replaySpan))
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

    private var portraitVideoHeight: CGFloat {
        let stageWidth = min(max(1, portraitWidth - 32), 640)
        return stageWidth * 9 / 16
    }

    private func updatePortraitWidth(_ size: CGSize) {
        guard !isFullscreen, size.width > 100, size.height >= size.width,
              abs(portraitWidth - size.width) > 0.5 else { return }
        portraitWidth = size.width
    }

    var body: some View {
        ZStack {
            (isFullscreen ? Color.black : Color(uiColor: .systemGroupedBackground))
                .ignoresSafeArea()

            VStack(spacing: 0) {
                if !isFullscreen {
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
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 10)
                    .frame(maxWidth: 640)
                }

                // Single stably-mounted player view across portrait & fullscreen (zero structural branch = zero reconnect / zero teardown).
                videoStage
                    .frame(height: isFullscreen ? nil : portraitVideoHeight)
                    .frame(maxWidth: isFullscreen ? .infinity : 640, maxHeight: isFullscreen ? .infinity : nil)
                    .padding(.horizontal, isFullscreen ? 0 : 16)

                if !isFullscreen {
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
            }
            .ignoresSafeArea(isFullscreen ? .all : [])

            if isFullscreen {
                // Safe-area-respecting overlay so exit/controls are never under Dynamic Island or hidden forever.
                Group {
                    if isFullscreenLocked {
                        fullscreenLockedOverlay
                    } else if playing && showHUD {
                        fullscreenHUD
                    } else {
                        fullscreenMinimalOverlay
                    }
                }
                .environment(\.colorScheme, .dark)
            }

            if let snapshot = recentSnapshot, !isFullscreenLocked {
                snapshotPreviewCard(snapshot)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }

            if let statusBanner {
                VStack {
                    Spacer()
                    Text(statusBanner)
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
                        .padding(.bottom, isFullscreen ? 82 : 28)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear { updatePortraitWidth(geo.size) }
                    .onChange(of: geo.size) { updatePortraitWidth($0) }
            }
        )
        .navigationBarHidden(true)
        .statusBar(hidden: isFullscreen)
        .onChange(of: playing) { isPlaying in
            UIApplication.shared.isIdleTimerDisabled = isPlaying
        }
        .onChange(of: mode) { newMode in
            exitFullscreenIfNeeded()
            reset()
            if newMode == .live && !Self.isCameraUITest {
                startPlayback()
            }
        }
        .onChange(of: start) { _ in
            if mode == .replay && !suppressReplayRangeReset { reset() }
        }
        .onChange(of: end) { _ in
            if mode == .replay && !suppressReplayRangeReset { reset() }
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
            }
            isCurrentFavorite = CameraUserPreferences.isFavorite(activeRow)
            if !Self.isCameraUITest {
                CameraUserPreferences.recordRecent(activeRow)
                onStateChanged?()
            }
            CameraStreamPlayer.prewarm()
            if Self.isCameraUITest {
                await prefetchLiveURL()
            } else if mode == .live && request == nil {
                startPlayback()
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background && (session != nil || playing) {
                resumeLiveOnForeground = (mode == .live && !Self.isCameraUITest && !controller.isPaused)
                UIApplication.shared.isIdleTimerDisabled = false
                exitFullscreenIfNeeded()
                reset()
            } else if phase == .active && resumeLiveOnForeground {
                resumeLiveOnForeground = false
                if mode == .live && !Self.isCameraUITest && request == nil {
                    showBanner("正在恢复实时画面…")
                    startPlayback()
                }
            }
        }
        .onAppear {
            if resumeLiveOnAppear && mode == .live && !Self.isCameraUITest && request == nil {
                resumeLiveOnAppear = false
                startPlayback()
            }
        }
        .onDisappear {
            hudHideTask?.cancel()
            lockHintTask?.cancel()
            bannerTask?.cancel()
            snapshotHideTask?.cancel()
            adjacentPrefetchTask?.cancel()
            resumeLiveOnForeground = false
            UIApplication.shared.isIdleTimerDisabled = false
            exitFullscreenIfNeeded()
            reset()
        }
        .sheet(item: $shareSnapshot) { snap in
            CameraShareSheet(image: snap.image)
        }
        .push(item: $reportSnapshot) { snap in
            FaultReportScreen(initialDescription: snap.defaultDescription, initialPhotos: [snap.image])
        }
    }

    private var videoStage: some View {
        ZStack {
            Color.black

            // Native UIKit UIScrollView zoom/pan inside CameraStreamPlayer: 120Hz hardware-accelerated, zero SwiftUI re-renders.
            CameraStreamPlayer(
                session: session,
                controller: controller,
                fillScreen: isFullscreen && fillFullscreen,
                isLocked: isFullscreen && isFullscreenLocked,
                onSingleTap: {
                    if isFullscreen && isFullscreenLocked {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showLockHint.toggle()
                        }
                        if showLockHint { scheduleLockHintHide() } else { lockHintTask?.cancel() }
                    } else if playing {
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
                    if playing && !(isFullscreen && isFullscreenLocked) {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showHUD = true
                        }
                        scheduleHUDHide()
                    }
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
                    session = nil
                    playing = false
                    error = failure
                    diagnostic = detail
                    vlcLogs = logs
                    copiedLogs = false
                } else {
                    playing = true
                    autoReconnectCount = 0
                    error = nil
                    diagnostic = nil
                    vlcLogs = ""
                    controller.coordinator?.setMuted(controller.isMuted)
                    if let savedRate = pendingReplayRate {
                        pendingReplayRate = nil
                        if current.mode == .replay && abs(savedRate - 1.0) > 0.01 {
                            controller.setRate(savedRate)
                        }
                    }
                    scheduleHUDHide()
                    scheduleAdjacentPrefetch()
                }
            }

            if let error {
                Button { startPlayback() } label: {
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
                        Text(mode == .live ? "点击画面播放监控" : "选好时段后点此播放录像")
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
                let hint = session == nil ? "正在获取视频…"
                    : (request?.profile == .rtspTCPHardware ? "正在切换自动解码连接…" : "正在连接视频…")
                ProgressView(hint)
                    .tint(.white).foregroundStyle(.white)
            }

            if !isFullscreen && playing {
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
        .clipShape(RoundedRectangle(cornerRadius: isFullscreen ? 0 : 16, style: .continuous))
    }

    private var streamMetricsText: String {
        let parts = [controller.videoResolutionText, controller.bitrateText].filter { !$0.isEmpty }
        return parts.joined(separator: " · ")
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
                            Image(systemName: "checkmark.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(.green)
                            Text("已存相册")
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
                                    resumeLiveOnAppear = (mode == .live && !Self.isCameraUITest && (playing || session != nil) && !controller.isPaused)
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
                    } else if !streamMetricsText.isEmpty {
                        Text(streamMetricsText)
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

                    if !playing && error != nil {
                        Button {
                            toggleDecoderProfile()
                        } label: {
                            Text((request?.profile ?? preferredProfile) == .rtspTCPSoftware ? "切硬解" : "切软解")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 8)
                                .liquidGlassMedia(
                                    in: Capsule(),
                                    tint: Color.black.opacity(0.26),
                                    interactive: true,
                                    fallbackFill: Color.black.opacity(0.48)
                                )
                        }
                        .buttonStyle(AdaptivePressButtonStyle())
                        .accessibilityLabel("切换视频解码模式")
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
            .padding(.top, 10)
            Spacer()
        }
    }

    private var fullscreenHUD: some View {
        VStack(spacing: 0) {
            AdaptiveGlassContainer(spacing: 10) {
                HStack(spacing: 10) {
                    Button { exitFullscreen() } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                                .font(.subheadline.weight(.semibold))
                            Text("退出")
                                .font(.subheadline.weight(.semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 8)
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
                            Menu {
                                ForEach(cameras) { cam in
                                    Button {
                                        switchCamera(to: cam)
                                    } label: {
                                        if cam.id == activeRow.id {
                                            Label(cam.title, systemImage: "checkmark")
                                        } else {
                                            Text(cam.title)
                                        }
                                    }
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Text(activeRow.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                    Image(systemName: "chevron.down")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.white.opacity(0.85))
                                }
                            }
                            .accessibilityLabel("切换摄像头")
                        } else {
                            Text(activeRow.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                        }

                        Text(mode == .live ? "实时" : "回放")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(mode == .live ? Color.green.opacity(0.82) : Color.blue.opacity(0.84), in: Capsule())

                        if !streamMetricsText.isEmpty {
                            Text(streamMetricsText)
                                .font(.caption2.weight(.medium))
                                .monospacedDigit()
                                .foregroundStyle(.white.opacity(0.84))
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .liquidGlassMedia(
                        in: Capsule(),
                        tint: Color.black.opacity(0.24),
                        interactive: canSwitchCameras,
                        fallbackFill: Color.black.opacity(0.46)
                    )

                    Spacer()

                    HStack(spacing: 4) {
                        if canSwitchCameras {
                            Button { stepCamera(by: -1) } label: {
                                Image(systemName: "backward.end.fill")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 34, height: 34)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.88))
                            .accessibilityLabel("上一个摄像头")

                            Button { stepCamera(by: 1) } label: {
                                Image(systemName: "forward.end.fill")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 34, height: 34)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.88))
                            .accessibilityLabel("下一个摄像头")

                            Rectangle()
                                .fill(Color.white.opacity(0.22))
                                .frame(width: 0.75, height: 16)
                                .padding(.horizontal, 2)
                        }

                        Button {
                            toggleFullscreenLock()
                        } label: {
                            Image(systemName: "lock.open.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(width: 34, height: 34)
                                .contentShape(Circle())
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.88))
                        .accessibilityLabel("锁定全屏防误触")
                    }
                    .padding(.horizontal, 5)
                    .frame(height: 34)
                    .liquidGlassMedia(
                        in: Capsule(),
                        tint: Color.black.opacity(0.24),
                        interactive: true,
                        fallbackFill: Color.black.opacity(0.46)
                    )

                    if controller.zoomScale > 1.05 {
                        Button {
                            resetZoom()
                        } label: {
                            Text(String(format: "%.1f× 还原", controller.zoomScale))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 11)
                                .frame(height: 34)
                                .liquidGlassMedia(
                                    in: Capsule(),
                                    tint: Color.black.opacity(0.24),
                                    interactive: true,
                                    fallbackFill: Color.black.opacity(0.46)
                                )
                        }
                        .buttonStyle(AdaptivePressButtonStyle())
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 10)
            .background(
                LinearGradient(colors: [.black.opacity(0.42), .clear], startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea(edges: [.top, .horizontal])
            )

            Spacer()

            VStack(spacing: 10) {
                if mode == .replay {
                    replayTimelineBar(darkBackground: true)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .liquidGlassMedia(
                            in: RoundedRectangle(cornerRadius: hudControlCornerRadius(portrait: false), style: .continuous),
                            tint: Color.black.opacity(0.42),
                            interactive: false,
                            fallbackFill: Color.black.opacity(0.56)
                        )
                }

                // Compact split Apple AVPlayer-style glass capsules — zero empty stretched glass void!
                AdaptiveGlassContainer(spacing: 10) {
                    HStack(spacing: 10) {
                        HStack(spacing: mode == .replay ? 2 : 4) {
                            hudButton(controller.isPaused ? "play.fill" : "pause.fill", label: controller.isPaused ? "继续播放" : "暂停") {
                                togglePlayPause()
                                scheduleHUDHide()
                            }
                            if mode == .replay {
                                hudButton("gobackward.15", label: "快退15秒") {
                                    jumpReplay(by: -15)
                                    scheduleHUDHide()
                                }
                                hudButton("goforward.15", label: "快进15秒") {
                                    jumpReplay(by: 15)
                                    scheduleHUDHide()
                                }
                                speedMenu(lightText: true)
                            }
                            hudButton(controller.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill", label: controller.isMuted ? "取消静音" : "静音") {
                                toggleMute()
                                scheduleHUDHide()
                            }
                            hudButton("camera.fill", label: "截图") {
                                takeSnapshot()
                                scheduleHUDHide()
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

                        Spacer(minLength: 8)

                        HStack(spacing: 5) {
                            Button {
                                toggleFullscreenStretch()
                            } label: {
                                Text(fillFullscreen ? "铺满" : "原比例")
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(
                                        fillFullscreen ? Color.white.opacity(0.24) : Color.white.opacity(0.08),
                                        in: Capsule()
                                    )
                            }
                            .buttonStyle(TactilePressButtonStyle())
                            .accessibilityLabel(fillFullscreen ? "切换为原始比例" : "切换为拉伸全屏")

                            Button {
                                toggleDecoderProfile()
                            } label: {
                                Text((request?.profile ?? preferredProfile) == .rtspTCPSoftware ? "软解" : "硬解")
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .foregroundStyle(.white.opacity(0.92))
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(Color.white.opacity(0.12), in: Capsule())
                            }
                            .buttonStyle(TactilePressButtonStyle())
                            .accessibilityLabel("切换视频解码模式")
                        }
                        .padding(.horizontal, 6)
                        .frame(height: 40)
                        .liquidGlassMedia(
                            in: Capsule(),
                            tint: Color.black.opacity(0.24),
                            interactive: true,
                            fallbackFill: Color.black.opacity(0.46)
                        )

                        Button {
                            exitFullscreen()
                        } label: {
                            Image(systemName: "arrow.down.right.and.arrow.up.left")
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
                        .accessibilityLabel("退出全屏")
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 10)
            .background(
                LinearGradient(colors: [.clear, .black.opacity(0.30)], startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea(edges: [.bottom, .horizontal])
            )
        }
    }

    private func hudControlCornerRadius(portrait: Bool) -> CGFloat {
        if #available(iOS 26.0, *) {
            return portrait ? 22 : 24
        } else {
            return portrait ? 12 : 14
        }
    }

    private func hudButton(_ systemName: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(minWidth: 34, minHeight: 34)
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

    private func replayTimelineBar(darkBackground: Bool) -> some View {
        VStack(spacing: 4) {
            HStack {
                Text(Self.clockFormat.string(from: currentReplayDate))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(darkBackground ? .white : .primary)
                Spacer()
                if isScrubbing {
                    Text("松手跳转至 " + Self.clockFormat.string(from: currentReplayDate))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(darkBackground ? .yellow : Color.accentColor)
                    Spacer()
                }
                Text(Self.clockFormat.string(from: end))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(darkBackground ? .white.opacity(0.75) : .secondary)
            }
            Slider(
                value: Binding(
                    get: { currentReplayFraction },
                    set: { scrubFraction = $0 }
                ),
                in: 0...1,
                onEditingChanged: { editing in
                    isScrubbing = editing
                    if !editing {
                        commitReplaySeek(fraction: scrubFraction)
                        if isFullscreen { scheduleHUDHide() }
                    } else {
                        hudHideTask?.cancel()
                    }
                }
            )
            .tint(darkBackground ? .white : C.bar)
        }
    }

    private var portraitControls: some View {
        VStack(spacing: 12) {
            if canSwitchCameras, let idx = currentCameraIndex {
                HStack(spacing: 10) {
                    Button { stepCamera(by: -1) } label: {
                        Label("上一路", systemImage: "chevron.left")
                            .font(.footnote.weight(.medium))
                            .frame(maxWidth: .infinity, minHeight: 34)
                    }
                    .adaptiveGlassButton(prominent: false, tint: C.bar)

                    Text("\(idx + 1) / \(cameras.count)")
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 46)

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

            if playing {
                HStack(spacing: 12) {
                    HStack(spacing: 6) {
                        Circle().fill(controller.isPaused ? .orange : .green).frame(width: 7, height: 7)
                        Text(controller.isPaused ? "已暂停" : "正在播放")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("camera-playing")
                    .accessibilityValue("mounts=\(controller.surfaceMountCount)")
                    if !streamMetricsText.isEmpty && !controller.isPaused {
                        Text(streamMetricsText)
                            .font(.caption2.weight(.medium))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button((request?.profile ?? preferredProfile) == .rtspTCPSoftware ? "软解" : "硬解") {
                        toggleDecoderProfile()
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(C.bar)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(C.bar.opacity(0.10), in: Capsule())
                    Button("重连") { startPlayback() }
                        .font(.footnote)
                        .accessibilityIdentifier("camera-start")
                    Button("停止播放") { reset() }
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
                    Button("重新连接") { startPlayback() }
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

    private var replayQuickPresets: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                presetChip("最近15分") {
                    let now = Date()
                    applyReplayPreset(start: now.addingTimeInterval(-15 * 60), end: now)
                }
                presetChip("最近1小时") {
                    let now = Date()
                    applyReplayPreset(start: now.addingTimeInterval(-60 * 60), end: now)
                }
                presetChip("最近6小时") {
                    let now = Date()
                    applyReplayPreset(start: now.addingTimeInterval(-6 * 3600), end: now)
                }
                presetChip("今天") {
                    let now = Date()
                    var cal = Calendar(identifier: .gregorian)
                    cal.timeZone = DateRangeBar.zone
                    let dayStart = cal.startOfDay(for: now)
                    applyReplayPreset(start: dayStart, end: now)
                }
                presetChip("昨天") {
                    let now = Date()
                    var cal = Calendar(identifier: .gregorian)
                    cal.timeZone = DateRangeBar.zone
                    let todayStart = cal.startOfDay(for: now)
                    if let yesterdayStart = cal.date(byAdding: .day, value: -1, to: todayStart) {
                        applyReplayPreset(start: yesterdayStart, end: todayStart.addingTimeInterval(-1))
                    }
                }
            }
            .padding(.horizontal, 2)
            .padding(.vertical, 5)
        }
    }

    private func presetChip(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(C.bar)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .liquidGlassChip(selected: false)
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
    }

    private func applyReplayPreset(start newStart: Date, end newEnd: Date) {
        Haptics.selection()
        suppressReplayRangeReset = true
        start = newStart
        end = newEnd
        DispatchQueue.main.async {
            suppressReplayRangeReset = false
        }
        startPlayback()
    }

    private func togglePlayPause() {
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
        guard playing, !controller.isPaused, !isScrubbing else { return }
        if !isFullscreen && Self.isCameraUITest { return }
        let delaySeconds: UInt64 = isFullscreen ? 5 : 6
        hudHideTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: delaySeconds * 1_000_000_000) } catch { return }
            guard playing, !controller.isPaused, !isScrubbing else { return }
            withAnimation(.easeInOut(duration: 0.22)) {
                showHUD = false
            }
        }
    }

    private func scheduleAdjacentPrefetch() {
        adjacentPrefetchTask?.cancel()
        guard mode == .live, !Self.isCameraUITest, canSwitchCameras, let idx = currentCameraIndex else { return }
        let nextCamera = cameras[(idx + 1) % cameras.count]
        guard nextCamera.id != activeRow.id else { return }
        adjacentPrefetchTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 1_500_000_000) } catch { return }
            guard playing && mode == .live else { return }
            CameraLiveURLPrefetcher.shared.prefetch(camera: nextCamera)
        }
    }

    private func handleLiveStall(revision: UUID) {
        guard let current = request, current.revision == revision,
              current.mode == .live, !Self.isCameraUITest,
              !controller.isPaused else { return }
        if let host = lastStreamURL?.host, host == "127.0.0.1" || host == "localhost" { return }
        if autoReconnectCount < 2 {
            autoReconnectCount += 1
            showBanner("画面中断，正在自动重连 (\(autoReconnectCount)/2)…")
            startPlayback(preserveReconnectCount: true)
        } else {
            session = nil
            playing = false
            error = "视频流长时间中断，请点击画面重新连接。"
            diagnostic = "连续 8 秒无新画面"
        }
    }

    private func toggleFullscreenStretch() {
        Haptics.selection()
        fillFullscreen.toggle()
        if !Self.isCameraUITest {
            CameraUserPreferences.fillFullscreen = fillFullscreen
        }
        showBanner(fillFullscreen ? "已切换为拉伸全屏" : "已切换为原始比例")
        scheduleHUDHide()
    }

    private func enterFullscreen() {
        Haptics.light()
        isFullscreenLocked = false
        showLockHint = false
        showHUD = true
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            isFullscreen = true
        }
        AppOrientationDelegate.setOrientation(.landscape, rotateTo: .landscapeRight)
        scheduleHUDHide()
    }

    private func exitFullscreen() {
        Haptics.light()
        hudHideTask?.cancel()
        lockHintTask?.cancel()
        isFullscreenLocked = false
        showLockHint = false
        controller.setZoomScale(1.0, animated: false)
        AppOrientationDelegate.setOrientation(.portrait, rotateTo: .portrait)
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            isFullscreen = false
            showHUD = true
        }
        scheduleHUDHide()
    }

    private func exitFullscreenIfNeeded() {
        hudHideTask?.cancel()
        lockHintTask?.cancel()
        isFullscreenLocked = false
        showLockHint = false
        guard isFullscreen else { return }
        controller.setZoomScale(1.0, animated: false)
        AppOrientationDelegate.setOrientation(.portrait, rotateTo: .portrait)
        isFullscreen = false
    }

    private func exitAndDismiss() {
        exitFullscreenIfNeeded()
        reset()
        if let onClose {
            onClose()
        } else {
            dismiss()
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
        let clamped = min(0.995, max(0, fraction))
        let targetDate = start.addingTimeInterval(replaySpan * clamped)
        if controller.isSeekable && controller.lengthMs > 0 && abs(replayAnchor.timeIntervalSince(start)) < 2 {
            if controller.seekInStream(to: Float(clamped)) {
                showBanner("已跳转至 " + Self.clockFormat.string(from: targetDate))
                return
            }
        }
        seekReplayByReload(to: targetDate)
    }

    private func jumpReplay(by seconds: Int32) {
        if controller.isSeekable && controller.lengthMs > 0 {
            if controller.jumpInStream(by: seconds) {
                showBanner(seconds > 0 ? "快进 \(seconds) 秒" : "快退 \(-seconds) 秒")
                return
            }
        }
        let targetDate = min(end.addingTimeInterval(-5), max(start, currentReplayDate.addingTimeInterval(TimeInterval(seconds))))
        seekReplayByReload(to: targetDate)
    }

    private func seekReplayByReload(to targetDate: Date) {
        guard mode == .replay, targetDate < end else { return }
        let profile = request?.profile ?? preferredProfile
        let savedRate = controller.rate
        pendingReplayRate = savedRate
        replayAnchor = targetDate
        session = nil
        playing = false
        error = nil
        diagnostic = nil
        controller.resetForNewStream()
        showBanner("正在跳转至 " + Self.clockFormat.string(from: targetDate))
        request = Request(mode: .replay, start: targetDate, end: end, profile: profile, allowFallback: true)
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

    private func saveImageToPhotoLibrary(_ snapshot: CapturedSnapshot) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                Task { @MainActor in
                    presentSnapshotCard(snapshot)
                    showBanner("无相册权限，仍可直接分享或报异常")
                }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAsset(from: snapshot.image)
            }) { success, err in
                Task { @MainActor in
                    if success {
                        Haptics.success()
                        presentSnapshotCard(snapshot)
                    } else {
                        presentSnapshotCard(snapshot)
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

    private func reset() {
        adjacentPrefetchTask?.cancel()
        hudHideTask?.cancel()
        UIApplication.shared.isIdleTimerDisabled = false
        request = nil
        session = nil
        playing = false
        error = nil
        diagnostic = nil
        vlcLogs = ""
        copiedLogs = false
        isScrubbing = false
        pendingReplayRate = nil
        controller.resetForNewStream()
    }

    private func startPlayback(preserveReconnectCount: Bool = false) {
        reset()
        if !preserveReconnectCount { autoReconnectCount = 0 }
        replayAnchor = start
        CameraVLCLogStore.shared.reset()
        request = Request(mode: mode, start: start, end: end, profile: preferredProfile, allowFallback: true)
    }

    private func toggleDecoderProfile() {
        Haptics.selection()
        preferredProfile = (preferredProfile == .rtspTCPSoftware) ? .rtspTCPHardware : .rtspTCPSoftware
        if !Self.isCameraUITest {
            CameraUserPreferences.preferHardwareDecode = (preferredProfile == .rtspTCPHardware)
        }
        showBanner(preferredProfile == .rtspTCPSoftware ? "已切换为软件解码" : "已切换为硬件解码")
        if isFullscreen { scheduleHUDHide() }
        startPlayback()
    }

    private func switchCamera(to target: GenericRow) {
        guard target.id != activeRow.id else { return }
        Haptics.selection()
        CameraLiveURLPrefetcher.shared.prefetch(camera: target)
        reset()
        prefetchedLiveURL = nil
        prefetchedLiveAt = nil
        lastStreamURL = nil
        currentRow = target
        isCurrentFavorite = CameraUserPreferences.isFavorite(target)
        showBanner("切换至 \(target.title)")
        if isFullscreen { scheduleHUDHide() }
        if (mode == .live || (mode == .replay && start < end)) && !Self.isCameraUITest {
            startPlayback()
        }
    }

    private func stepCamera(by delta: Int) {
        guard canSwitchCameras, let idx = currentCameraIndex else { return }
        let nextIndex = (idx + delta + cameras.count) % cameras.count
        switchCamera(to: cameras[nextIndex])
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
                let response = try await Net.shared.queryJSON("SIPAIIS_Visual/work/camera/\(endpoint).do", fields)
                address = try CameraStreamAddress.fromResponse(response, liveFallback: liveFallback)
            }
            try Task.checkCancellation()
            guard self.request == request else { return }
            guard CameraStreamAddress.isRTSP(address) else {
                throw APIError.message(CameraStreamAddress.incompatibleMessage(for: address))
            }
            lastStreamURL = address
            session = StreamSession(url: address, profile: request.profile, isLive: request.mode == .live, revision: request.revision)
        } catch {
            if !Task.isCancelled, self.request == request { self.error = error.localizedDescription }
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

    static func fromResponse(_ response: Any, liveFallback: URL?) throws -> URL {
        let envelope = Net.dict(response)
        let payloads: [Any?] = [envelope["result"], envelope["data"], response]
        for payload in payloads {
            if let jsonText = payload as? String {
                if let address = parse(jsonText) { return address }
                if let decoded = try? JSONSerialization.jsonObject(with: Data(jsonText.utf8)),
                   let address = parse(Net.str(Net.dict(decoded), "url")) { return address }
            }
            if let address = parse(Net.str(Net.dict(payload), "url")) { return address }
        }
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

private struct CameraStreamPlayer: UIViewRepresentable {
    let session: StreamSession?
    let controller: CameraPlaybackController
    let fillScreen: Bool
    let isLocked: Bool
    let onSingleTap: () -> Void
    let onDoubleTap: () -> Void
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
        surface.onSingleTap = onSingleTap
        surface.onDoubleTap = onDoubleTap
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
        uiView.onSingleTap = onSingleTap
        uiView.onDoubleTap = onDoubleTap
        uiView.setLocked(isLocked)
        context.coordinator.update(session: session, fillScreen: fillScreen, surface: uiView)
    }

    static func dismantleUIView(_ uiView: PlaybackSurface, coordinator: Coordinator) {
        uiView.onReady = nil
        uiView.onSingleTap = nil
        uiView.onDoubleTap = nil
        uiView.onZoomScaleChanged = nil
        coordinator.teardown()
    }

    final class PlaybackSurface: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
        var onReady: ((PlaybackSurface) -> Void)?
        var onSingleTap: (() -> Void)?
        var onDoubleTap: (() -> Void)?
        var onZoomScaleChanged: ((CGFloat) -> Void)?

        let scrollView = UIScrollView()
        let zoomContainer = UIView()
        private var lastBoundsSize: CGSize = .zero
        private var singleTapRecognizer: UITapGestureRecognizer?
        private var doubleTapRecognizer: UITapGestureRecognizer?
        private var fillScreenEnabled = false
        private var isLocked = false
        private var naturalVideoSize: CGSize = .zero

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
        }

        func setLocked(_ locked: Bool) {
            guard isLocked != locked else { return }
            isLocked = locked
            doubleTapRecognizer?.isEnabled = !locked
            scrollView.pinchGestureRecognizer?.isEnabled = !locked
            scrollView.isScrollEnabled = !locked && scrollView.zoomScale > 1.01
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            false
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            if bounds.size != lastBoundsSize && !bounds.isEmpty {
                lastBoundsSize = bounds.size
                scrollView.frame = bounds
                if scrollView.zoomScale != 1.0 {
                    scrollView.setZoomScale(1.0, animated: false)
                    onZoomScaleChanged?(1.0)
                }
                zoomContainer.transform = .identity
                zoomContainer.frame = bounds
                updateVideoStretchTransform()
                scrollView.contentSize = bounds.size
                scrollView.contentOffset = .zero
                scrollView.isScrollEnabled = false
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
                updateVideoStretchTransform()
            }
        }

        /// GPU-level stretch on renderView so entering/exiting fullscreen or toggling stretch is 0ms with zero VLC vout reset.
        func updateVideoStretchTransform() {
            let containerSize = zoomContainer.bounds.size
            guard containerSize.width > 1, containerSize.height > 1 else { return }
            let containerAspect = containerSize.width / containerSize.height
            let videoAspect: CGFloat = (naturalVideoSize.width > 1 && naturalVideoSize.height > 1)
                ? (naturalVideoSize.width / naturalVideoSize.height)
                : (16.0 / 9.0)
            let stretchTransform: CGAffineTransform
            if fillScreenEnabled {
                if containerAspect > videoAspect * 1.01 {
                    stretchTransform = CGAffineTransform(scaleX: min(2.0, containerAspect / videoAspect), y: 1.0)
                } else if videoAspect > containerAspect * 1.01 {
                    stretchTransform = CGAffineTransform(scaleX: 1.0, y: min(2.0, videoAspect / containerAspect))
                } else {
                    stretchTransform = .identity
                }
            } else {
                stretchTransform = .identity
            }
            let center = CGPoint(x: containerSize.width * 0.5, y: containerSize.height * 0.5)
            for subview in zoomContainer.subviews {
                subview.transform = .identity
                subview.bounds = CGRect(origin: .zero, size: containerSize)
                subview.center = center
                for glView in subview.subviews {
                    glView.frame = subview.bounds
                    glView.setNeedsLayout()
                }
                subview.layoutIfNeeded()
                subview.transform = stretchTransform
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { setNeedsLayout() }
        }

        func setZoom(_ scale: CGFloat, animated: Bool) {
            let clamped = min(scrollView.maximumZoomScale, max(scrollView.minimumZoomScale, scale))
            scrollView.setZoomScale(clamped, animated: animated)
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
        private let onLiveStall: (UUID) -> Void
        private let onPlayback: (UUID, String?, String?, String) -> Void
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
        private var receivedBytes = 0
        private var decodedFrames = 0
        private var trackCount = 0
        private var lastState: VLCMediaPlayerState?
        private var fillScreen = false
        private var naturalVideoSize: CGSize = .zero
        private var lastMetricBytes = 0
        private var lastMetricDate: Date?
        private var lastWatchdogFrames = 0
        private var stallTicks = 0
        private var stallNotified = false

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
            view.setFillScreen(fillScreen, videoSize: naturalVideoSize)
            if let session = currentSession, activeRevision != session.revision {
                start(session)
            }
        }

        func update(session: StreamSession?, fillScreen: Bool, surface: PlaybackSurface) {
            containerSurface = surface
            if surface.window != nil && !surface.bounds.isEmpty {
                surfaceReady = true
            }
            self.fillScreen = fillScreen
            surface.setFillScreen(fillScreen, videoSize: naturalVideoSize)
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

        func seek(to fraction: Float) {
            guard let player = activePlayer, let queue = activeQueue, let stopFlag = activeStopFlag else { return }
            queue.async {
                guard !stopFlag.isStopped else { return }
                player.position = fraction
            }
        }

        func jump(by seconds: Int32) {
            guard let player = activePlayer, let queue = activeQueue, let stopFlag = activeStopFlag else { return }
            queue.async {
                guard !stopFlag.isStopped else { return }
                if seconds >= 0 {
                    player.jumpForward(seconds)
                } else {
                    player.jumpBackward(-seconds)
                }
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
                queue.asyncAfter(deadline: .now() + .milliseconds(220)) {
                    let vlcImage = UIImage(contentsOfFile: tempURL.path)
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
            surface.resetNaturalVideoSize()
            surface.updateVideoStretchTransform()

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
                media.addOption(":network-caching=\(session.isLive ? 200 : 500)")
                media.addOption(":rtsp-frame-buffer-size=1000000")
                if session.isLive {
                    media.addOption(":live-caching=200")
                    media.addOption(":drop-late-frames")
                    media.addOption(":skip-frames")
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
                    playerQueue.async {
                        guard !stopFlag.isStopped else { return }
                        player.play()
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
                let pictureReady = displayed || (hasVideoOut && videoSize.width > 0 && videoSize.height > 0)
                let seekable = player.isSeekable
                let pos = player.position
                let timeMs = player.time.intValue
                let lengthMs = media.length.intValue
                let paused = player.state == .paused
                let now = Date()
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.activeRevision == revision, !stopFlag.isStopped else { return }
                    self.receivedBytes = max(self.receivedBytes, received)
                    self.decodedFrames = max(self.decodedFrames, decoded)
                    self.trackCount = max(self.trackCount, tracks)
                    if videoSize.width > 1 && videoSize.height > 1 && self.naturalVideoSize != videoSize {
                        self.naturalVideoSize = videoSize
                        self.containerSurface?.setFillScreen(self.fillScreen, videoSize: videoSize)
                        let res = Self.formatResolution(videoSize)
                        if let ctrl = self.controller, ctrl.videoResolutionText != res {
                            ctrl.videoResolutionText = res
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
                        CameraVLCLogStore.shared.setCapturing(false)
                        self.containerSurface?.setFillScreen(self.fillScreen, videoSize: self.naturalVideoSize)
                        self.onPlayback(revision, nil, nil, "")
                    }
                    if self.pictureConfirmed, let ctrl = self.controller {
                        if ctrl.isPaused != paused { ctrl.isPaused = paused }
                        if self.currentSession?.isLive == false {
                            if ctrl.isSeekable != seekable { ctrl.isSeekable = seekable }
                            if abs(ctrl.position - pos) > 0.001 { ctrl.position = pos }
                            if ctrl.timeMs != timeMs { ctrl.timeMs = timeMs }
                            if ctrl.lengthMs != lengthMs { ctrl.lengthMs = lengthMs }
                        } else {
                            // Lightweight 2s live bitrate + silent-stall watchdog
                            if let prevDate = self.lastMetricDate {
                                let dt = now.timeIntervalSince(prevDate)
                                if dt >= 1.2 {
                                    let delta = max(0, self.receivedBytes - self.lastMetricBytes)
                                    let rateText = paused ? "" : Self.formatBitrate(bytesPerSecond: Double(delta) / dt)
                                    if ctrl.bitrateText != rateText { ctrl.bitrateText = rateText }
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

        private func stopActivePlayback() {
            timeoutTask?.cancel()
            timeoutTask = nil
            activeRevision = nil
            pictureConfirmed = false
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
                case .error:
                    self.failPlayback(revision: revision, message: self.playbackFailure)
                case .ended:
                    self.failPlayback(revision: revision, message: "播放已结束，可以重新连接或查询录像。")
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
