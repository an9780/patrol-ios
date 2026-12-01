import MobileVLCKit
import SwiftUI
import UIKit

struct VideoCatalogScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var rows: [GenericRow] = []
    @State private var selectedCamera: GenericRow?
    @State private var page = 0
    @State private var hasMore = true
    @State private var busy = false
    @State private var error: String?
    @State private var loadedQuery = ""
    @State private var loadedUnit = ""
    @State private var loadID = UUID()

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "视频监控", back: { dismiss() })
            searchBar
            List {
                ForEach(rows) { camera in
                    Button {
                        selectedCamera = camera
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "video.fill")
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 34, height: 34)
                                .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 9))
                            Text(camera.title)
                                .font(.body.weight(.medium))
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 8)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                if busy {
                    ProgressView().frame(maxWidth: .infinity).accessibilityLabel("正在加载摄像头")
                } else if let error {
                    VStack(alignment: .leading, spacing: 10) {
                        Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
                        Button("重试") { Task { await load(first: true) } }
                    }
                } else if rows.isEmpty {
                    Label(query.isEmpty ? "暂无摄像头" : "未找到匹配的摄像头", systemImage: "video.slash")
                        .foregroundStyle(.secondary)
                }
                if hasMore && !rows.isEmpty {
                    Button("加载更多") { Task { await load(first: false) } }.disabled(busy)
                }
            }
            .listStyle(.insetGrouped)
            .refreshable { await load(first: true) }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationBarHidden(true)
        .push(item: $selectedCamera) { camera in
            CameraDetail(row: camera)
        }
        .task(id: Search(unit: app.unit, query: query)) {
            if !query.isEmpty {
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled else { return }
            }
            await load(first: true)
        }
    }

    private var searchBar: some View {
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
        let unit = app.unit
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
        library.debugLoggingLevel = 3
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
                || low.contains("demux") || low.contains("es ") || low.contains("tcp") || low.contains("udp")
        }
        let chosen = (interesting.isEmpty ? snapshot : interesting).suffix(maxLines)
        return chosen.joined(separator: "\n")
    }

    func handleMessage(_ message: String, debugLevel level: Int32) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lock.lock()
        lines.append("[\(level)] \(trimmed)")
        if lines.count > 160 { lines.removeFirst(lines.count - 160) }
        lock.unlock()
    }
}

private struct CameraDetail: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    let row: GenericRow

    @State private var mode: Mode = .live
    @State private var start = Date().addingTimeInterval(-3600)
    @State private var end = Date()
    @State private var request: Request?
    @State private var session: StreamSession?
    @State private var lastStreamURL: URL?
    @State private var playing = false
    @State private var error: String?
    @State private var diagnostic: String?
    @State private var vlcLogs = ""
    @State private var copiedLogs = false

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

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: row.title, back: { dismiss() })
            ScrollView {
                VStack(spacing: 16) {
                    Picker("播放方式", selection: $mode) {
                        Text(Mode.live.rawValue).tag(Mode.live)
                        Text(Mode.replay.rawValue).tag(Mode.replay)
                    }
                    .pickerStyle(.segmented)
                    videoSurface
                    if playing {
                        Label("正在播放 · RTSP", systemImage: "play.fill")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("camera-playing")
                    }
                    if mode == .replay {
                        DateRangeBar(start: $start, end: $end, includesTime: true)
                    }
                    Label(request?.profile.label ?? StreamProfile.rtspTCPSoftware.label, systemImage: "video")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button { startPlayback() } label: {
                        Text(mode == .live ? (request == nil ? "播放监控" : "重新连接") : "查询录像")
                            .frame(maxWidth: .infinity, minHeight: 30)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .accessibilityIdentifier("camera-start")
                    .disabled(mode == .replay && start >= end)
                    if request != nil && error == nil {
                        Button("停止播放") { reset() }
                    }
                    if error != nil, let url = lastStreamURL, let vlcURL = externalVLCURL(for: url) {
                        Button("用外部 VLC 打开") { openURL(vlcURL) }
                            .font(.subheadline)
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
                .padding(16)
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationBarHidden(true)
        .onChange(of: mode) { _ in reset() }
        .onChange(of: start) { _ in if mode == .replay { reset() } }
        .onChange(of: end) { _ in if mode == .replay { reset() } }
        .task(id: request) {
            if let request { await load(request) }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background && (session != nil || playing) {
                reset()
            }
        }
        .onDisappear { reset() }
    }

    private var videoSurface: some View {
        Color.black
            .aspectRatio(16 / 9, contentMode: .fit)
            .overlay {
                // Keep the surface stably mounted so SwiftUI never tears down the UIView mid-stop on error.
                GeometryReader { geometry in
                    CameraStreamPlayer(session: session) { revision, failure, detail, logs in
                        guard let current = request, current.revision == revision else { return }
                        if let failure {
                            if current.allowFallback,
                               current.profile == .rtspTCPSoftware,
                               let host = lastStreamURL?.host,
                               host != "127.0.0.1", host != "localhost" {
                                // Automatically retry once with RTSP TCP + hardware/auto decoding.
                                session = nil
                                playing = false
                                error = nil
                                diagnostic = nil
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
                        }
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height)
                }
                if let error {
                    videoStatus(error, detail: diagnostic, icon: "exclamationmark.circle")
                } else if request == nil {
                    videoStatus(mode == .live ? "点播放查看监控" : "选择时段后查询录像", detail: nil, icon: "play.rectangle")
                } else if !playing {
                    let hint = session == nil ? "正在获取视频…"
                        : (request?.profile == .rtspTCPHardware ? "正在切换自动解码连接…" : "正在连接视频…")
                    ProgressView(hint)
                        .tint(.white).foregroundStyle(.white)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 16))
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

    private func reset() {
        request = nil
        session = nil
        playing = false
        error = nil
        diagnostic = nil
        vlcLogs = ""
        copiedLogs = false
    }

    private func startPlayback() {
        reset()
        CameraVLCLogStore.shared.reset()
        request = Request(mode: mode, start: start, end: end, profile: .rtspTCPSoftware, allowFallback: true)
    }

    private func externalVLCURL(for streamURL: URL) -> URL? {
        var components = URLComponents(string: "vlc-x-callback://x-callback-url/stream")
        components?.queryItems = [URLQueryItem(name: "url", value: streamURL.absoluteString)]
        return components?.url
    }

    private func load(_ request: Request) async {
        let cameraID = Net.str(row.raw, "cameraIndexCode")
        let liveFallback = request.mode == .live ? CameraStreamAddress.parse(Net.str(row.raw, "url")) : nil
        do {
            let address: URL
            if cameraID.isEmpty {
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
            session = StreamSession(url: address, profile: request.profile, revision: request.revision)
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
        NavigationView {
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
        .navigationViewStyle(.stack)
    }
}
#endif

private struct CameraStreamPlayer: UIViewRepresentable {
    let session: StreamSession?
    let onPlayback: (UUID, String?, String?, String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPlayback: onPlayback) }

    func makeUIView(context: Context) -> PlaybackSurface {
        let surface = PlaybackSurface()
        surface.backgroundColor = .black
        surface.clipsToBounds = true
        surface.onReady = { [weak coordinator = context.coordinator] view in
            coordinator?.attachSurface(view)
        }
        return surface
    }

    func updateUIView(_ uiView: PlaybackSurface, context: Context) {
        context.coordinator.update(session: session, surface: uiView)
    }

    static func dismantleUIView(_ uiView: PlaybackSurface, coordinator: Coordinator) {
        uiView.onReady = nil
        coordinator.teardown()
    }

    final class PlaybackSurface: UIView {
        var onReady: ((UIView) -> Void)?

        override func layoutSubviews() {
            super.layoutSubviews()
            guard window != nil, !bounds.isEmpty, let onReady else { return }
            self.onReady = nil
            onReady(self)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { setNeedsLayout() }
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

        private let onPlayback: (UUID, String?, String?, String) -> Void
        private weak var containerSurface: UIView?
        private var surfaceReady = false
        private var currentSession: StreamSession?

        private var activeRevision: UUID?
        private var activePlayer: VLCMediaPlayer?
        private var activeRenderView: UIView?
        private var activeStopFlag: StopFlag?
        private var activeQueue: DispatchQueue?
        private var timeoutTask: Task<Void, Never>?
        private var receivedBytes = 0
        private var decodedFrames = 0
        private var trackCount = 0
        private var lastState: VLCMediaPlayerState?

        init(onPlayback: @escaping (UUID, String?, String?, String) -> Void) { self.onPlayback = onPlayback }

        func attachSurface(_ view: UIView) {
            containerSurface = view
            surfaceReady = true
            if let session = currentSession, activeRevision != session.revision {
                start(session)
            }
        }

        func update(session: StreamSession?, surface: UIView) {
            containerSurface = surface
            if surface.window != nil && !surface.bounds.isEmpty {
                surfaceReady = true
            }
            guard session != currentSession else { return }
            currentSession = session
            stopActivePlayback()
            if let session, surfaceReady {
                start(session)
            }
        }

        func teardown() {
            currentSession = nil
            stopActivePlayback()
            containerSurface = nil
            surfaceReady = false
        }

        private func start(_ session: StreamSession) {
            guard let container = containerSurface else { return }
            stopActivePlayback()

            let revision = session.revision
            activeRevision = revision
            receivedBytes = 0
            decodedFrames = 0
            trackCount = 0
            lastState = nil

            let renderView = UIView(frame: container.bounds)
            renderView.backgroundColor = .black
            renderView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.addSubview(renderView)
            activeRenderView = renderView

            let stopFlag = StopFlag()
            activeStopFlag = stopFlag
            let playerQueue = DispatchQueue(label: "com.patrol.checkin.camera-player.run.\(revision.uuidString.prefix(8))", qos: .userInitiated)
            activeQueue = playerQueue

            Self.setupQueue.async {
                CameraVLCLogStore.shared.installIfNeeded()
                let player = VLCMediaPlayer()
                let media = VLCMedia(url: session.url)
                media.addOption(":rtsp-tcp")
                media.addOption(":network-caching=1500")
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

            let timeoutSeconds: UInt64 = session.profile == .rtspTCPSoftware ? 12 : 15
            timeoutTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(nanoseconds: timeoutSeconds * 1_000_000_000) } catch { return }
                guard let self, self.activeRevision == revision else { return }
                self.failPlayback(revision: revision, message: self.playbackFailure)
            }
        }

        private func scheduleStatsPoll(player: VLCMediaPlayer, media: VLCMedia, queue: DispatchQueue, stopFlag: StopFlag, revision: UUID) {
            queue.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in
                guard !stopFlag.isStopped else { return }
                let stats = media.statistics
                let received = max(Int(stats.readBytes), Int(stats.demuxReadBytes))
                let decoded = Int(stats.decodedVideo)
                let displayed = stats.displayedPictures > 0
                let hasVideoOut = player.hasVideoOut
                let videoSize = hasVideoOut ? player.videoSize : .zero
                let tracks = media.tracksInformation.count
                let pictureReady = displayed || (hasVideoOut && videoSize.width > 0 && videoSize.height > 0)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.activeRevision == revision, !stopFlag.isStopped else { return }
                    self.receivedBytes = max(self.receivedBytes, received)
                    self.decodedFrames = max(self.decodedFrames, decoded)
                    self.trackCount = max(self.trackCount, tracks)
                    if pictureReady {
                        self.timeoutTask?.cancel()
                        self.timeoutTask = nil
                        self.onPlayback(revision, nil, nil, "")
                    } else {
                        self.scheduleStatsPoll(player: player, media: media, queue: queue, stopFlag: stopFlag, revision: revision)
                    }
                }
            }
        }

        private func stopActivePlayback() {
            timeoutTask?.cancel()
            timeoutTask = nil
            activeRevision = nil
            activeStopFlag?.markStopped()
            activeStopFlag = nil

            let stoppingPlayer = activePlayer
            let renderView = activeRenderView
            let teardownQueue = activeQueue ?? Self.stopQueue
            activePlayer = nil
            activeRenderView = nil
            activeQueue = nil

            // Detach delegate and NotificationCenter observers immediately so AVAudioSession route changes
            // (e.g. switching to/from external VLC) can never deadlock on a stopping player on the main thread.
            if let stoppingPlayer {
                stoppingPlayer.delegate = nil
                NotificationCenter.default.removeObserver(stoppingPlayer)
            }
            renderView?.isHidden = true

            if let stoppingPlayer {
                teardownQueue.async {
                    stoppingPlayer.stop()
                    if let renderView {
                        DispatchQueue.main.async {
                            renderView.removeFromSuperview()
                        }
                    }
                }
            } else {
                renderView?.removeFromSuperview()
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
