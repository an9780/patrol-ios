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

struct VideoCatalogScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var selectedUnitID: String?
    @State private var rows: [GenericRow] = []
    @State private var selectedCamera: GenericRow?
    @State private var page = 0
    @State private var hasMore = true
    @State private var busy = false
    @State private var error: String?
    @State private var loadedQuery = ""
    @State private var loadedUnit = ""
    @State private var loadID = UUID()
    @State private var favoriteKeys: Set<String> = []
    @State private var showFavoritesOnly = false

    private var activeUnitID: String {
        selectedUnitID ?? app.unit
    }

    private var activeOrgUnit: OrgUnit? {
        app.orgUnits.first { $0.id == activeUnitID }
    }

    private var favoriteStorageKey: String {
        "com.patrol.checkin.favoriteCameras.\(Net.server).\(Net.shared.userid)"
    }

    private func cameraKey(_ camera: GenericRow) -> String {
        let code = Net.str(camera.raw, "cameraIndexCode")
        return code.isEmpty ? camera.id : code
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

    private func loadFavorites() {
        let saved = UserDefaults.standard.stringArray(forKey: favoriteStorageKey) ?? []
        favoriteKeys = Set(saved)
    }

    private func toggleFavorite(_ camera: GenericRow) {
        Haptics.selection()
        let key = cameraKey(camera)
        if favoriteKeys.contains(key) {
            favoriteKeys.remove(key)
        } else {
            favoriteKeys.insert(key)
        }
        UserDefaults.standard.set(Array(favoriteKeys), forKey: favoriteStorageKey)
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "视频监控", back: { dismiss() })
            searchBar
            if app.orgUnits.count > 1 {
                unitFilterBar
            }
            List {
                ForEach(displayedRows) { camera in
                    let fav = isFavorite(camera)
                    HStack(spacing: 10) {
                        Button {
                            CameraLiveURLPrefetcher.shared.prefetch(camera: camera)
                            selectedCamera = camera
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: fav ? "star.circle.fill" : "video.fill")
                                    .foregroundStyle(fav ? Color.orange : Color.accentColor)
                                    .frame(width: 34, height: 34)
                                    .background(
                                        (fav ? Color.orange : Color.accentColor).opacity(0.11),
                                        in: RoundedRectangle(cornerRadius: 9)
                                    )
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(camera.title)
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .multilineTextAlignment(.leading)
                                    if let plantLabel = cameraPlantName(camera), activeOrgUnit?.isAggregate == true {
                                        Text(plantLabel)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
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
                if hasMore && !rows.isEmpty && !showFavoritesOnly {
                    Button("加载更多") { Task { await load(first: false) } }.disabled(busy)
                }
            }
            .listStyle(.insetGrouped)
            .refreshable { await load(first: true) }
            .dismissKeyboardOnDrag()
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationBarHidden(true)
        .keyboardDoneToolbar()
        .push(item: $selectedCamera) { camera in
            CameraDetail(row: camera, cameras: displayedRows, onClose: { selectedCamera = nil })
        }
        .task(id: Search(unit: activeUnitID, query: query)) {
            if !query.isEmpty {
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled else { return }
            }
            await load(first: true)
        }
        .onAppear {
            loadFavorites()
            CameraStreamPlayer.prewarm()
        }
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
                        .padding(.vertical, 6)
                        .background(
                            isSelected ? C.bar : Color(uiColor: .secondarySystemGroupedBackground),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
        }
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
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))

            Button {
                Haptics.selection()
                showFavoritesOnly.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: showFavoritesOnly ? "star.fill" : "star")
                        .font(.subheadline)
                    Text("收藏")
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(showFavoritesOnly ? .white : .orange)
                .padding(.horizontal, 11)
                .padding(.vertical, 9)
                .background(
                    showFavoritesOnly ? Color.orange : Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 10)
                )
            }
            .buttonStyle(.plain)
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
        busy = true
        defer { if loadID == id { busy = false } }
        error = nil
        let next = first ? 1 : page + 1
        let unit = activeUnitID
        let search = first ? query.trimmingCharacters(in: .whitespacesAndNewlines) : loadedQuery
        if first && (unit != loadedUnit || search != loadedQuery) {
            rows = []
            hasMore = false
        }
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
            hasMore = response["total"] == nil ? data.count == 30 : next*30 < Net.int(response, "total")
        } catch {
            if !Task.isCancelled, loadID == id { self.error = error.localizedDescription }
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

    func reset() {
        lock.lock()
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

    weak var coordinator: CameraStreamPlayer.Coordinator?

    func resetForNewStream() {
        isPaused = false
        rate = 1.0
        isSeekable = false
        position = 0
        timeMs = 0
        lengthMs = 0
        zoomScale = 1.0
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

private struct CameraDetail: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    let row: GenericRow
    var cameras: [GenericRow] = []
    var onClose: (() -> Void)? = nil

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
    @State private var fillFullscreen = true
    @State private var portraitWidth: CGFloat = min(UIScreen.main.bounds.width, UIScreen.main.bounds.height)
    @State private var showHUD = true
    @State private var hudHideTask: Task<Void, Never>?
    @State private var isScrubbing = false
    @State private var scrubFraction: Double = 0
    @State private var statusBanner: String?
    @State private var suppressReplayRangeReset = false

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
                    BlueHeader(title: activeRow.title, back: { exitAndDismiss() })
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
                }
            }
            .ignoresSafeArea(isFullscreen ? .all : [])

            if isFullscreen {
                // Safe-area-respecting overlay so exit/controls are never under Dynamic Island or hidden forever.
                if playing && showHUD {
                    fullscreenHUD
                } else {
                    fullscreenMinimalOverlay
                }
            }

            if let statusBanner {
                VStack {
                    Spacer()
                    Text(statusBanner)
                        .font(.subheadline)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color.black.opacity(0.82), in: Capsule())
                        .padding(.bottom, isFullscreen ? 76 : 28)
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
            CameraStreamPlayer.prewarm()
            if Self.isCameraUITest {
                await prefetchLiveURL()
            } else if mode == .live && request == nil {
                startPlayback()
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background && (session != nil || playing) {
                UIApplication.shared.isIdleTimerDisabled = false
                exitFullscreenIfNeeded()
                reset()
            }
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            exitFullscreenIfNeeded()
            reset()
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
                onSingleTap: {
                    if playing {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showHUD.toggle()
                        }
                        if showHUD && isFullscreen {
                            scheduleHUDHide()
                        } else {
                            hudHideTask?.cancel()
                        }
                    }
                },
                onDoubleTap: {
                    if playing {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showHUD = true
                        }
                        if isFullscreen {
                            scheduleHUDHide()
                        }
                    }
                }
            ) { revision, failure, detail, logs in
                guard let current = request, current.revision == revision else { return }
                if let failure {
                    if current.allowFallback,
                       current.profile == .rtspTCPSoftware,
                       let host = lastStreamURL?.host,
                       host != "127.0.0.1", host != "localhost" {
                        session = nil
                        playing = false
                        error = nil
                        diagnostic = nil
                        preferredProfile = .rtspTCPHardware
                        request = Request(mode: current.mode, start: current.start, end: current.end,
                                          profile: .rtspTCPHardware, allowFallback: false)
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
                    error = nil
                    diagnostic = nil
                    vlcLogs = ""
                    controller.coordinator?.setMuted(controller.isMuted)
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
                            .font(.system(size: 52))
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
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Color.black.opacity(0.62), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            Spacer()
                        }
                        .padding(10)
                        Spacer()
                    }
                }
            }
        }
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: isFullscreen ? 0 : 16))
    }

    private var portraitHUD: some View {
        VStack {
            HStack {
                if controller.zoomScale > 1.05 {
                    Button {
                        resetZoom()
                    } label: {
                        Text(String(format: "%.1f× 还原", controller.zoomScale))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.black.opacity(0.62), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
                if controller.isPaused {
                    Text("已暂停")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.62), in: Capsule())
                }
            }
            .padding(10)
            Spacer()
            HStack(spacing: 14) {
                hudButton(controller.isPaused ? "play.fill" : "pause.fill", label: controller.isPaused ? "继续播放" : "暂停") {
                    togglePlayPause()
                }
                hudButton(controller.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill", label: controller.isMuted ? "取消静音" : "静音") {
                    controller.toggleMute()
                }
                hudButton("camera.fill", label: "截图") {
                    takeSnapshot()
                }
                hudButton(controller.zoomScale > 1.05 ? "minus.magnifyingglass" : "plus.magnifyingglass", label: "缩放") {
                    cycleZoom()
                }
                Spacer()
                hudButton("arrow.up.left.and.arrow.down.right", label: "全屏播放") {
                    enterFullscreen()
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                LinearGradient(colors: [.clear, .black.opacity(0.72)], startPoint: .top, endPoint: .bottom)
            )
        }
    }

    private var fullscreenMinimalOverlay: some View {
        VStack {
            HStack(spacing: 10) {
                Button { exitFullscreen() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.subheadline.weight(.semibold))
                        Text("退出全屏")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.black.opacity(0.50), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("退出全屏")

                if controller.zoomScale > 1.05 {
                    Button {
                        resetZoom()
                    } label: {
                        Text(String(format: "%.1f× 还原", controller.zoomScale))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 8)
                            .background(Color.black.opacity(0.50), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                if !playing {
                    Text(activeRow.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)
                }

                Spacer()

                if !playing && canSwitchCameras {
                    HStack(spacing: 6) {
                        Button { stepCamera(by: -1) } label: {
                            Image(systemName: "backward.end.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(width: 32, height: 30)
                                .background(Color.black.opacity(0.50), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("上一个摄像头")

                        Button { stepCamera(by: 1) } label: {
                            Image(systemName: "forward.end.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(width: 32, height: 30)
                                .background(Color.black.opacity(0.50), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("下一个摄像头")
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
            HStack(spacing: 10) {
                Button { exitFullscreen() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.subheadline.weight(.semibold))
                        Text("退出")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Color.white.opacity(0.18), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("退出全屏")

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
                                .font(.headline)
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Image(systemName: "chevron.down")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.85))
                        }
                    }
                    .accessibilityLabel("切换摄像头")
                } else {
                    Text(activeRow.title)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }

                Text(mode == .live ? "实时" : "回放")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(mode == .live ? Color.green.opacity(0.75) : Color.blue.opacity(0.8), in: Capsule())

                Spacer()

                if canSwitchCameras {
                    HStack(spacing: 4) {
                        Button { stepCamera(by: -1) } label: {
                            Image(systemName: "backward.end.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(width: 30, height: 28)
                                .background(Color.white.opacity(0.18), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("上一个摄像头")

                        Button { stepCamera(by: 1) } label: {
                            Image(systemName: "forward.end.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(width: 30, height: 28)
                                .background(Color.white.opacity(0.18), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("下一个摄像头")
                    }
                }

                if controller.zoomScale > 1.05 {
                    Button {
                        resetZoom()
                    } label: {
                        Text(String(format: "%.1f× 还原", controller.zoomScale))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.white.opacity(0.22), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 10)
            .background(
                LinearGradient(colors: [.black.opacity(0.72), .clear], startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea(edges: [.top, .horizontal])
            )

            Spacer()

            VStack(spacing: 10) {
                if mode == .replay {
                    replayTimelineBar(darkBackground: true)
                }
                HStack(spacing: 14) {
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
                        controller.toggleMute()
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
                    Button {
                        toggleFullscreenStretch()
                    } label: {
                        Text(fillFullscreen ? "拉伸铺满" : "原始比例")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                fillFullscreen ? C.bar.opacity(0.85) : Color.white.opacity(0.20),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(fillFullscreen ? "切换为原始比例" : "切换为拉伸全屏")

                    Button {
                        toggleDecoderProfile()
                    } label: {
                        Text((request?.profile ?? preferredProfile) == .rtspTCPSoftware ? "软解" : "硬解")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Color.white.opacity(0.20), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("切换视频解码模式")

                    Spacer()
                    hudButton("arrow.down.right.and.arrow.up.left", label: "退出全屏") {
                        exitFullscreen()
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 10)
            .background(
                LinearGradient(colors: [.clear, .black.opacity(0.78)], startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea(edges: [.bottom, .horizontal])
            )
        }
    }

    private func hudButton(_ systemName: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 34, height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
                    .buttonStyle(.bordered)
                    .tint(C.bar)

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
                    .buttonStyle(.bordered)
                    .tint(C.bar)
                }
            }

            if playing {
                HStack(spacing: 12) {
                    HStack(spacing: 6) {
                        Circle().fill(.green).frame(width: 7, height: 7)
                        Text(controller.isPaused ? "已暂停" : "正在播放")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("camera-playing")
                    .accessibilityValue("mounts=\(controller.surfaceMountCount)")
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
                        HStack(spacing: 10) {
                            Button { jumpReplay(by: -15) } label: {
                                Label("-15秒", systemImage: "gobackward.15").font(.footnote)
                            }
                            .buttonStyle(.bordered)
                            Button { togglePlayPause() } label: {
                                Label(controller.isPaused ? "继续" : "暂停",
                                      systemImage: controller.isPaused ? "play.fill" : "pause.fill")
                                    .font(.footnote)
                            }
                            .buttonStyle(.bordered)
                            Button { jumpReplay(by: 15) } label: {
                                Label("+15秒", systemImage: "goforward.15").font(.footnote)
                            }
                            .buttonStyle(.bordered)
                            Spacer()
                            speedMenu(lightText: false)
                        }
                    }
                    .padding(12)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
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
                    Button("重新连接") { startPlayback() }
                        .buttonStyle(.borderedProminent)
                        .tint(C.bar)
                    if let url = lastStreamURL, let vlcURL = externalVLCURL(for: url) {
                        Button("用外部 VLC 打开") { openURL(vlcURL) }
                            .buttonStyle(.bordered)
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
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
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
            }
        }
    }

    private func presetChip(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(C.bar)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(C.bar.opacity(0.10), in: Capsule())
        }
        .buttonStyle(.plain)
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

    private func scheduleHUDHide() {
        hudHideTask?.cancel()
        guard isFullscreen, playing, !controller.isPaused, !isScrubbing else { return }
        hudHideTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
            guard isFullscreen, playing, !controller.isPaused, !isScrubbing else { return }
            withAnimation(.easeInOut(duration: 0.22)) {
                showHUD = false
            }
        }
    }

    private func toggleFullscreenStretch() {
        Haptics.selection()
        fillFullscreen.toggle()
        showBanner(fillFullscreen ? "已切换为拉伸全屏" : "已切换为原始比例")
        scheduleHUDHide()
    }

    private func enterFullscreen() {
        Haptics.light()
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
        controller.setZoomScale(1.0, animated: false)
        AppOrientationDelegate.setOrientation(.portrait, rotateTo: .portrait)
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            isFullscreen = false
            showHUD = true
        }
    }

    private func exitFullscreenIfNeeded() {
        hudHideTask?.cancel()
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
        let profile = request?.profile ?? .rtspTCPSoftware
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
                saveImageToPhotoLibrary(image)
            case .failure(let err):
                showBanner(err.localizedDescription)
            }
        }
    }

    private func saveImageToPhotoLibrary(_ image: UIImage) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                Task { @MainActor in showBanner("请在系统设置中允许保存照片到相册") }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAsset(from: image)
            }) { success, err in
                Task { @MainActor in
                    if success {
                        Haptics.success()
                        showBanner("截图已保存到相册")
                    } else {
                        showBanner(err?.localizedDescription ?? "截图保存失败")
                    }
                }
            }
        }
    }

    private func showBanner(_ text: String) {
        withAnimation { statusBanner = text }
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if statusBanner == text {
                withAnimation { statusBanner = nil }
            }
        }
    }

    private func reset() {
        UIApplication.shared.isIdleTimerDisabled = false
        request = nil
        session = nil
        playing = false
        error = nil
        diagnostic = nil
        vlcLogs = ""
        copiedLogs = false
        isScrubbing = false
        controller.resetForNewStream()
    }

    private func startPlayback() {
        reset()
        replayAnchor = start
        CameraVLCLogStore.shared.reset()
        request = Request(mode: mode, start: start, end: end, profile: preferredProfile, allowFallback: preferredProfile == .rtspTCPSoftware)
    }

    private func toggleDecoderProfile() {
        Haptics.selection()
        preferredProfile = (preferredProfile == .rtspTCPSoftware) ? .rtspTCPHardware : .rtspTCPSoftware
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
    let onSingleTap: () -> Void
    let onDoubleTap: () -> Void
    let onPlayback: (UUID, String?, String?, String) -> Void

    @MainActor
    static func prewarm() {
        Coordinator.prewarmLibrary()
    }

    func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator(controller: controller, onPlayback: onPlayback)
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
            singleTap.delegate = self
            scrollView.addGestureRecognizer(singleTap)
            singleTapRecognizer = singleTap
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            if (gestureRecognizer === singleTapRecognizer && otherGestureRecognizer === doubleTapRecognizer)
                || (gestureRecognizer === doubleTapRecognizer && otherGestureRecognizer === singleTapRecognizer) {
                return true
            }
            return false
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
        private var videoSizePollRetries = 0

        init(controller: CameraPlaybackController, onPlayback: @escaping (UUID, String?, String?, String) -> Void) {
            self.controller = controller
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
            videoSizePollRetries = 0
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

        private func scheduleStatsPoll(player: VLCMediaPlayer, media: VLCMedia, queue: DispatchQueue, stopFlag: StopFlag, revision: UUID) {
            let interval: DispatchTimeInterval = pictureConfirmed ? .milliseconds(500) : .milliseconds(40)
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
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.activeRevision == revision, !stopFlag.isStopped else { return }
                    self.receivedBytes = max(self.receivedBytes, received)
                    self.decodedFrames = max(self.decodedFrames, decoded)
                    self.trackCount = max(self.trackCount, tracks)
                    if videoSize.width > 1 && videoSize.height > 1 && self.naturalVideoSize != videoSize {
                        self.naturalVideoSize = videoSize
                        self.containerSurface?.setFillScreen(self.fillScreen, videoSize: videoSize)
                    }
                    if pictureReady && !self.pictureConfirmed {
                        self.pictureConfirmed = true
                        self.timeoutTask?.cancel()
                        self.timeoutTask = nil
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
                        }
                    }
                    // Stop polling once live picture is confirmed and natural aspect ratio is captured (or after short retry cap).
                    if self.pictureConfirmed && self.currentSession?.isLive == true {
                        if self.naturalVideoSize.width > 1 || self.videoSizePollRetries >= 12 {
                            return
                        }
                        self.videoSizePollRetries += 1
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
