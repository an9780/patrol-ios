import AVKit
import Combine
import MobileVLCKit
import SwiftUI

struct VideoCatalogScreen: View {
    @EnvironmentObject private var app: AppState
    @State private var query = ""
    @State private var rows: [GenericRow] = []
    @State private var page = 0
    @State private var hasMore = true
    @State private var busy = false
    @State private var error: String?
    @State private var loadedQuery = ""
    @State private var loadedUnit = ""
    @State private var loadID = UUID()

    var body: some View {
        List {
            ForEach(rows) { camera in
                NavigationLink {
                    CameraDetail(row: camera)
                } label: {
                    Label {
                        Text(camera.title).font(.body.weight(.medium))
                    } icon: {
                        Image(systemName: "video.fill")
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 34, height: 34)
                            .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 9))
                    }
                    .padding(.vertical, 4)
                }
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
        .navigationTitle("视频监控")
        .navigationBarHidden(false)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索摄像头")
        .task(id: Search(unit: app.unit, query: query)) {
            if !query.isEmpty {
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled else { return }
            }
            await load(first: true)
        }
        .refreshable { await load(first: true) }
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
    @Environment(\.openURL) private var openURL
    let row: GenericRow
    @State private var mode: Mode = .live
    @State private var start = Date().addingTimeInterval(-3600)
    @State private var end = Date()
    @State private var request: Request?
    @State private var stream: URL?
    @State private var player: AVPlayer?
    @State private var connecting = false
    @State private var error: String?
    @State private var playbackStopped = false

    private enum Mode: String, Hashable {
        case live = "实时预览"
        case replay = "录像回放"
    }

    private struct Request: Equatable {
        let mode: Mode
        let start: Date
        let end: Date
        let compatibilityMode: Bool
        let revision = UUID()
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: row.title, back: { dismiss() })
            playerContent
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationBarHidden(true)
        .onAppear { if mode == .live, request == nil { startRequest() } }
        .onChange(of: mode) { newMode in
            reset()
            if newMode == .live { startRequest() }
        }
        .task(id: request) {
            if let request { await load(request) }
        }
        .task(id: connecting ? request?.revision : nil) {
            guard connecting, let playback = player else { return }
            do { try await Task.sleep(nanoseconds: 8_000_000_000) } catch { return }
            guard connecting, self.player === playback else { return }
            useFallback(for: playback)
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background { stopPlayback() }
        }
        .onDisappear { reset() }
    }

    private var playerContent: some View {
        ScrollView {
            VStack(spacing: 16) {
                Picker("播放方式", selection: $mode) {
                    Label(Mode.live.rawValue, systemImage: "video").tag(Mode.live)
                    Label(Mode.replay.rawValue, systemImage: "clock.arrow.circlepath").tag(Mode.replay)
                }
                .pickerStyle(.segmented)
                videoSurface
                if stream != nil, !connecting, error == nil {
                    Label("正在播放", systemImage: "play.fill")
                        .font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("camera-playing")
                }
                if mode == .replay {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("录像时段", systemImage: "calendar").font(.subheadline.weight(.semibold))
                        DateRangeBar(start: $start, end: $end, includesTime: true)
                        if start >= end {
                            Text("结束时间需晚于开始时间").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
                }
                Button { startRequest() } label: {
                    Label(mode == .live ? "重新连接" : "查询录像", systemImage: mode == .live ? "arrow.clockwise" : "magnifyingglass")
                        .frame(maxWidth: .infinity, minHeight: 30)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(mode == .replay && start >= end)
                if request != nil && error == nil {
                    Button("停止播放", action: stopPlayback)
                }
                if error != nil, let stream, Self.isRTSP(stream), let request {
                    if !request.compatibilityMode {
                        Button("用兼容模式重试") { startRequest(compatibilityMode: true) }
                    }
                    Button("用 VLC 打开") { openInVLC(stream) }
                    Button("打开系统设置") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
        }
    }

    private var videoSurface: some View {
        Color.black
            .aspectRatio(16 / 9, contentMode: .fit)
            .overlay {
                if let player, let item = player.currentItem {
                    VideoPlayer(player: player)
                        .onReceive(item.publisher(for: \.status).receive(on: DispatchQueue.main)) { status in
                            if status == .failed { useFallback(for: player) }
                        }
                        .onReceive(player.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main)) { status in
                            if status == .playing, self.player === player { connecting = false }
                        }
                } else if let stream, error == nil {
                    let currentRequest = request
                    GeometryReader { geometry in
                        CameraStreamPlayer(url: stream, compatibilityMode: currentRequest?.compatibilityMode ?? false) { failure in
                            guard request == currentRequest else { return }
                            connecting = false
                            if let failure { error = failure }
                        }
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .id(currentRequest?.revision)
                    }
                }
                if let error {
                    videoStatus(error, icon: "exclamationmark.circle")
                } else if connecting || (request != nil && stream == nil) {
                    ProgressView(connecting ? "正在连接视频…" : "正在获取视频…")
                        .tint(.white).foregroundStyle(.white)
                } else if request == nil {
                    videoStatus(playbackStopped ? "播放已停止" : "请选择时段，查询录像", icon: "play.rectangle")
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private func videoStatus(_ message: String, icon: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon).font(.title2).accessibilityHidden(true)
            Text(message).font(.footnote).multilineTextAlignment(.center)
        }
        .foregroundStyle(.white.opacity(0.85))
        .padding(16)
    }

    private func reset() {
        request = nil
        player?.pause()
        player = nil
        stream = nil
        error = nil
        connecting = false
        playbackStopped = false
    }

    private func startRequest(compatibilityMode: Bool = false) {
        reset()
        request = Request(mode: mode, start: start, end: end, compatibilityMode: compatibilityMode)
    }

    private func stopPlayback() {
        reset()
        playbackStopped = true
    }

    private func useFallback(for playback: AVPlayer) {
        guard player === playback else { return }
        playback.pause()
        connecting = true
        player = nil
    }

    private func openInVLC(_ stream: URL) {
        var link = URLComponents()
        link.scheme = "vlc-x-callback"
        link.host = "x-callback-url"
        link.path = "/stream"
        link.queryItems = [URLQueryItem(name: "url", value: stream.absoluteString)]
        guard let url = link.url else { return }
        openURL(url) { accepted in
            if !accepted { error = "请先安装 iPhone 版 VLC，再试打开视频。" }
        }
    }

    private func load(_ request: Request) async {
        let camera = Net.str(row.raw, "cameraIndexCode")
        do {
            let directURL = CameraStreamAddress.parse(Net.str(row.raw, "url"))
            let url: URL
            if request.mode == .live, let directURL, Self.nativeStream(directURL) {
                url = directURL
            } else if !camera.isEmpty {
                var fields = ["indexCode": camera, "type": "hikvision", "previewType": "rtsp"]
                let endpoint: String
                if request.mode == .live {
                    endpoint = "getCameraPreview"
                } else {
                    endpoint = "getCameraBack"
                    fields["beginTime"] = Self.timestamp.string(from: request.start)
                    fields["endTime"] = Self.timestamp.string(from: request.end)
                    fields["recordLocation"] = "1"
                }
                let raw = try await Net.shared.queryJSON("SIPAIIS_Visual/work/camera/\(endpoint).do", fields)
                url = try CameraStreamAddress.fromResponse(raw, liveFallback: request.mode == .live ? directURL : nil)
            } else if let directURL, request.mode == .live, directURL.host != nil {
                url = directURL
            } else {
                throw APIError.message("此摄像头缺少预览编号")
            }
            try Task.checkCancellation()
            guard self.request == request else { return }
            switch url.scheme?.lowercased() {
            case "https":
                let playback = AVPlayer(url: url)
                player = playback
                stream = url
                connecting = true
                playback.play()
            case "rtsp", "rtsps":
                stream = url
                connecting = true
            default:
                throw APIError.message("该摄像头未提供 iPhone 可播放的 HTTPS 或 RTSP 视频流，请联系监控平台管理员。")
            }
        } catch {
            if !Task.isCancelled, self.request == request { self.error = error.localizedDescription }
        }
    }

    private static func nativeStream(_ url: URL) -> Bool {
        url.host != nil && url.scheme?.lowercased() == "https"
            && ["m3u8", "mp4", "mov"].contains(url.pathExtension.lowercased())
    }

    private static func isRTSP(_ url: URL) -> Bool {
        ["rtsp", "rtsps"].contains(url.scheme?.lowercased() ?? "")
    }

    private static let timestamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()
}

enum CameraStreamAddress {
    static func parse(_ value: String) -> URL? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: value), let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    static func fromResponse(_ response: Any, liveFallback: URL?) throws -> URL {
        let envelope = Net.dict(response)
        let result = envelope["result"]
        if let jsonText = result as? String {
            if let address = parse(jsonText) { return address }
            if let decoded = try? JSONSerialization.jsonObject(with: Data(jsonText.utf8)),
               let address = parse(Net.str(Net.dict(decoded), "url")) { return address }
        }
        if let address = parse(Net.str(Net.dict(result), "url")) ?? parse(Net.str(envelope, "url")) {
            return address
        }
        let code = Net.str(envelope, "code")
        if (code.isEmpty || code == "1"), let liveFallback,
           ["https", "rtsp", "rtsps"].contains(liveFallback.scheme?.lowercased() ?? "") {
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
    let compatibilityMode: Bool
    let onPlayback: (String?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPlayback: onPlayback) }

    func makeUIView(context: Context) -> PlaybackSurface {
        let surface = PlaybackSurface()
        surface.backgroundColor = .black
        surface.clipsToBounds = true
        surface.onReady = { [weak coordinator = context.coordinator] view in
            coordinator?.play(url, compatibilityMode: compatibilityMode, in: view)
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
        // VLCKit stops asynchronously. Keep each session alive until the stop event.
        private static var sessions: [ObjectIdentifier: Coordinator] = [:]
        private let worker = DispatchQueue(label: "com.patrol.checkin.camera-player", qos: .userInitiated)
        private var player: VLCMediaPlayer?
        private var playlist: VLCMediaListPlayer?
        private var surface: UIView?
        private let onPlayback: (String?) -> Void
        private var timeout: Task<Void, Never>?
        private var closing = false
        private var receivedData = false
        private var decodedVideo = false

        init(onPlayback: @escaping (String?) -> Void) { self.onPlayback = onPlayback }

        func play(_ url: URL, compatibilityMode: Bool, in surface: UIView) {
            guard Self.sessions.count < 2 else {
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.closing else { return }
                    self.onPlayback("上次播放还在关闭，请稍后重试。")
                }
                return
            }
            Self.sessions[ObjectIdentifier(self)] = self
            self.surface = surface
            let isRTSP = ["rtsp", "rtsps"].contains(url.scheme?.lowercased() ?? "")
            worker.async {
                let options = compatibilityMode ? ["--avcodec-hw=none", "--codec=avcodec,all"] : ["--network-caching=1500"]
                let playlist = VLCMediaListPlayer(options: options)
                let media = VLCMedia(url: url)
                if isRTSP && compatibilityMode { media.addOption(":rtsp-tcp") }
                playlist.mediaPlayer.drawable = surface
                playlist.rootMedia = media
                DispatchQueue.main.async { self.install(playlist, media: media) }
            }
            timeout = Task { @MainActor [weak self] in
                do { try await Task.sleep(nanoseconds: 15_000_000_000) } catch { return }
                guard let self, !self.closing else { return }
                self.onPlayback(self.playbackFailure)
                self.stop()
            }
        }

        private var playbackFailure: String {
            if decodedVideo { return "已解码视频，但画面输出失败。" }
            if receivedData { return "已收到视频流，但未能解码出画面。" }
            return "没有收到视频数据。请检查摄像头网络，局域网摄像头还需允许本地网络访问。"
        }

        private func install(_ playlist: VLCMediaListPlayer, media: VLCMedia) {
            let player = playlist.mediaPlayer
            self.player = player
            self.playlist = playlist
            if closing {
                finish()
                return
            }
            player.delegate = self
            worker.async { playlist.play() }
            checkForPicture(media)
        }

        func stop() {
            guard !closing else { return }
            closing = true
            timeout?.cancel()
            if let playlist { worker.async { playlist.stop() } }
        }

        private func finish() {
            guard let player, let playlist else { return }
            player.delegate = nil
            self.player = nil
            self.playlist = nil
            worker.async {
                withExtendedLifetime(playlist) { player.drawable = nil }
                DispatchQueue.main.async {
                    self.surface = nil
                    Self.sessions.removeValue(forKey: ObjectIdentifier(self))
                }
            }
        }

        private func checkForPicture(_ media: VLCMedia) {
            worker.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in
                let stats = media.statistics
                let received = stats.readBytes > 0 || stats.demuxReadBytes > 0
                let decoded = stats.decodedVideo > 0
                let displayed = stats.displayedPictures > 0
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.closing else { return }
                    self.receivedData = self.receivedData || received
                    self.decodedVideo = self.decodedVideo || decoded
                    if displayed {
                        self.timeout?.cancel()
                        self.onPlayback(nil)
                    } else {
                        self.checkForPicture(media)
                    }
                }
            }
        }

        nonisolated func mediaPlayerStateChanged(_ notification: Notification) {
            guard let changedPlayer = notification.object as? VLCMediaPlayer else { return }
            let state = changedPlayer.state
            DispatchQueue.main.async { [weak self] in
                guard let self, self.player === changedPlayer else { return }
                if self.closing {
                    if state == .stopped { self.finish() }
                    return
                }
                switch state {
                case .error:
                    self.onPlayback(self.playbackFailure)
                    self.stop()
                case .ended:
                    self.onPlayback("播放已结束，可以重新连接或查询录像。")
                    self.stop()
                case .stopped:
                    self.closing = true
                    self.timeout?.cancel()
                    self.onPlayback("播放已停止，请重新连接。")
                    self.finish()
                default:
                    break
                }
            }
        }
    }
}
