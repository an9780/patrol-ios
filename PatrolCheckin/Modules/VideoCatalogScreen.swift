import MobileVLCKit
import SwiftUI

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

private struct CameraDetail: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    let row: GenericRow

    @State private var mode: Mode = .live
    @State private var start = Date().addingTimeInterval(-3600)
    @State private var end = Date()
    @State private var request: Request?
    @State private var stream: URL?
    @State private var playing = false
    @State private var error: String?
    @State private var diagnostic: String?

    private enum Mode: String, Hashable {
        case live = "实时预览"
        case replay = "录像回放"
    }

    private struct Request: Equatable {
        let mode: Mode
        let start: Date
        let end: Date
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
                    Label("RTSP TCP · 软件解码", systemImage: "video")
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
            if phase == .background { reset() }
        }
        .onDisappear { reset() }
    }

    private var videoSurface: some View {
        Color.black
            .aspectRatio(16 / 9, contentMode: .fit)
            .overlay {
                if let stream, error == nil, let request {
                    GeometryReader { geometry in
                        CameraStreamPlayer(url: stream) { failure, detail in
                            guard self.request == request else { return }
                            playing = failure == nil
                            error = failure
                            diagnostic = detail
                        }
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .id(request.revision)
                    }
                }
                if let error {
                    videoStatus(error, detail: diagnostic, icon: "exclamationmark.circle")
                } else if request == nil {
                    videoStatus(mode == .live ? "点播放查看监控" : "选择时段后查询录像", detail: nil, icon: "play.rectangle")
                } else if !playing {
                    ProgressView(stream == nil ? "正在获取视频…" : "正在连接视频…")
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
        stream = nil
        playing = false
        error = nil
        diagnostic = nil
    }

    private func startPlayback() {
        reset()
        request = Request(mode: mode, start: start, end: end)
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
            stream = address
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
    let url: URL
    let onPlayback: (String?, String?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPlayback: onPlayback) }

    func makeUIView(context: Context) -> PlaybackSurface {
        let surface = PlaybackSurface()
        surface.backgroundColor = .black
        surface.clipsToBounds = true
        surface.onReady = { [weak coordinator = context.coordinator] view in
            coordinator?.play(url, in: view)
        }
        return surface
    }

    func updateUIView(_ uiView: PlaybackSurface, context: Context) {}

    static func dismantleUIView(_ uiView: PlaybackSurface, coordinator: Coordinator) {
        uiView.onReady = nil
        coordinator.stop()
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

    @MainActor
    final class Coordinator: NSObject, VLCMediaPlayerDelegate {
        // Serialize normal stream teardown while never letting a stalled stop block the UI or future streams.
        private static var active: Coordinator?
        private static weak var waiting: Coordinator?
        private static let setupQueue = DispatchQueue(label: "com.patrol.checkin.camera-player.setup", qos: .userInitiated)
        private static let stopQueue = DispatchQueue(label: "com.patrol.checkin.camera-player.stop", qos: .userInitiated, attributes: .concurrent)

        private var player: VLCMediaPlayer?
        private var surface: UIView?
        private var pending: (URL, UIView)?
        private let onPlayback: (String?, String?) -> Void
        private var pollTask: Task<Void, Never>?
        private var timeout: Task<Void, Never>?
        private var waitingTimeout: Task<Void, Never>?
        private var stopReleaseTask: Task<Void, Never>?
        private var closing = false
        private var finished = false
        private var receivedBytes = 0
        private var decodedFrames = 0
        private var lastState: VLCMediaPlayerState?

        init(onPlayback: @escaping (String?, String?) -> Void) { self.onPlayback = onPlayback }

        func play(_ url: URL, in surface: UIView) {
            guard !closing else { return }
            pending = (url, surface)
            if Self.active == nil {
                beginPendingPlayback()
            } else {
                Self.waiting?.stop()
                Self.waiting = self
                waitingTimeout = Task { @MainActor [weak self] in
                    do { try await Task.sleep(nanoseconds: 8_000_000_000) } catch { return }
                    guard let self, Self.waiting === self else { return }
                    self.stop()
                    self.onPlayback("上一条视频还在断开，尚未打开新视频。", nil)
                }
            }
        }

        private func beginPendingPlayback() {
            guard !closing, Self.active == nil, let (url, surface) = pending else { return }
            if Self.waiting === self { Self.waiting = nil }
            waitingTimeout?.cancel()
            waitingTimeout = nil
            pending = nil
            Self.active = self
            Self.setupQueue.async {
                let player = VLCMediaPlayer(options: ["--network-caching=1500", "--avcodec-hw=none", "--rtsp-tcp"])
                let media = VLCMedia(url: url)
                media.addOption(":rtsp-tcp")
                media.addOption(":network-caching=1500")
                DispatchQueue.main.async { self.install(player, media: media, surface: surface) }
            }
            timeout = Task { @MainActor [weak self] in
                do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { return }
                guard let self, !self.closing else { return }
                self.failPlayback(self.playbackFailure)
            }
        }

        private var playbackFailure: String {
            if decodedFrames > 0 { return "已解码 \(decodedFrames) 帧，但画面输出失败。" }
            if receivedBytes > 0 { return "已收到 \(receivedBytes) 字节，但未解码出画面。" }
            return "内置播放器未收到视频数据。"
        }

        private var diagnosticSummary: String {
            "状态：\(Self.stateLabel(lastState)) · 收包 \(receivedBytes) B · 解码 \(decodedFrames) 帧"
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

        private func install(_ player: VLCMediaPlayer, media: VLCMedia, surface: UIView) {
            self.player = player
            self.surface = surface
            if closing {
                finish()
                return
            }
            player.drawable = surface
            player.media = media
            player.delegate = self
            player.play()
            startPicturePolling()
        }

        func stop() {
            guard !closing else { return }
            closing = true
            pending = nil
            pollTask?.cancel()
            pollTask = nil
            waitingTimeout?.cancel()
            waitingTimeout = nil
            if Self.waiting === self { Self.waiting = nil }
            timeout?.cancel()
            timeout = nil
            guard let stoppingPlayer = player else { return }
            let retainedSurface = surface
            self.player = nil
            self.surface = nil
            stoppingPlayer.delegate = nil
            // Release the active slot after a short grace period even if libVLC's stop() stalls on a dead TCP socket.
            stopReleaseTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(nanoseconds: 2_500_000_000) } catch { return }
                self?.releaseActiveSlot()
            }
            Self.stopQueue.async {
                stoppingPlayer.stop()
                DispatchQueue.main.async { [weak self] in
                    stoppingPlayer.drawable = nil
                    withExtendedLifetime(retainedSurface) {}
                    withExtendedLifetime(stoppingPlayer) {}
                    self?.finish()
                }
            }
        }

        private func failPlayback(_ message: String) {
            guard !closing else { return }
            let detail = diagnosticSummary
            stop()
            onPlayback(message, detail)
        }

        private func releaseActiveSlot() {
            stopReleaseTask?.cancel()
            stopReleaseTask = nil
            guard Self.active === self else { return }
            Self.active = nil
            Self.waiting?.beginPendingPlayback()
        }

        private func finish() {
            guard !finished else { return }
            finished = true
            pollTask?.cancel()
            pollTask = nil
            timeout?.cancel()
            timeout = nil
            waitingTimeout?.cancel()
            waitingTimeout = nil
            player?.delegate = nil
            player?.drawable = nil
            player = nil
            surface = nil
            releaseActiveSlot()
        }

        private func startPicturePolling() {
            pollTask?.cancel()
            pollTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(nanoseconds: 250_000_000) } catch { return }
                    guard let self, !self.closing, let player = self.player else { return }
                    if let media = player.media {
                        let stats = media.statistics
                        let received = max(Int(stats.readBytes), Int(stats.demuxReadBytes))
                        let decoded = Int(stats.decodedVideo)
                        self.receivedBytes = max(self.receivedBytes, received)
                        self.decodedFrames = max(self.decodedFrames, decoded)
                        let hasVideoSize = player.hasVideoOut && player.videoSize.width > 0 && player.videoSize.height > 0
                        if stats.displayedPictures > 0 || hasVideoSize {
                            self.timeout?.cancel()
                            self.timeout = nil
                            self.onPlayback(nil, nil)
                            return
                        }
                    }
                }
            }
        }

        nonisolated func mediaPlayerStateChanged(_ notification: Notification) {
            guard let changedPlayer = notification.object as? VLCMediaPlayer else { return }
            let state = changedPlayer.state
            let playerID = ObjectIdentifier(changedPlayer)
            DispatchQueue.main.async { [weak self] in
                guard let self, let player = self.player, ObjectIdentifier(player) == playerID else { return }
                self.lastState = state
                if self.closing {
                    if state == .stopped { self.finish() }
                    return
                }
                switch state {
                case .error:
                    self.failPlayback(self.playbackFailure)
                case .ended:
                    self.failPlayback("播放已结束，可以重新连接或查询录像。")
                case .stopped:
                    let detail = self.diagnosticSummary
                    self.closing = true
                    self.finish()
                    self.onPlayback("播放已停止，请重新连接。", detail)
                default:
                    break
                }
            }
        }
    }
}
