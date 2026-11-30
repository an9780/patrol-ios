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

enum CameraPlaybackOption: String, CaseIterable, Identifiable {
    case automatic = "自动"
    case rtsp = "RTSP 默认"
    case tcp = "RTSP TCP"
    case software = "RTSP TCP · 软件解码"
    case hls = "HLS · 系统播放器"
    case hlsVLC = "HLS · 内置 VLC"
    case rtmp = "RTMP · 内置 VLC"
    case direct = "摄像头目录地址"

    var id: Self { self }
    var requestsHLS: Bool { self == .hls || self == .hlsVLC }
    var usesTCP: Bool { self == .automatic || self == .tcp || self == .software }
    var previewType: String {
        if requestsHLS { return "hls" }
        return self == .rtmp ? "rtmp" : "rtsp"
    }

    var nextAutomaticLiveOption: Self? {
        switch self {
        case .automatic: return .hls
        case .hls: return .rtmp
        default: return nil
        }
    }

    func accepts(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        if requestsHLS {
            return scheme == "https" || (self == .hlsVLC && scheme == "http" && url.pathExtension.lowercased() == "m3u8")
        }
        if self == .rtmp { return ["rtmp", "rtmps"].contains(scheme) }
        if self == .automatic || self == .direct { return ["https", "rtsp", "rtsps"].contains(scheme) }
        return ["rtsp", "rtsps"].contains(scheme)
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
    @State private var rtspFallback: URL?
    @State private var player: AVPlayer?
    @State private var connecting = false
    @State private var error: String?
    @State private var playbackStopped = false
    @State private var option: CameraPlaybackOption = .automatic
    @State private var results: [CameraPlaybackOption: String] = [:]
    @State private var showingResults = false

    private enum Mode: String, Hashable {
        case live = "实时预览"
        case replay = "录像回放"
    }

    private struct Request: Equatable {
        let mode: Mode
        let start: Date
        let end: Date
        let option: CameraPlaybackOption
        var sourceURL: URL? = nil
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
            results.removeAll()
            if option == .direct || option == .rtmp { option = .automatic }
            if newMode == .live { startRequest() }
        }
        .onChange(of: start) { _ in resetReplayRange() }
        .onChange(of: end) { _ in resetReplayRange() }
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
                    Label("正在播放 · \(protocolLabel)", systemImage: "play.fill")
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
                playbackOptions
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
                if error != nil, let rtspFallback {
                    Menu("用内置 VLC 重试同一地址") {
                        Button("RTSP 默认") { retryInApp(rtspFallback, using: .rtsp) }
                        Button("RTSP TCP") { retryInApp(rtspFallback, using: .tcp) }
                        Button("RTSP TCP · 软件解码") { retryInApp(rtspFallback, using: .software) }
                    }
                    Button("用 VLC 打开") { openInVLC(rtspFallback) }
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

    private var playbackOptions: some View {
        VStack(alignment: .leading, spacing: 10) {
            Menu {
                ForEach(availableOptions) { choice in
                    Button {
                        option = choice
                        if mode == .live || (request != nil && start < end) { startRequest() }
                    } label: {
                        if choice == option { Label(choice.rawValue, systemImage: "checkmark") }
                        else { Text(choice.rawValue) }
                    }
                }
            } label: {
                HStack {
                    Label("播放方案", systemImage: "slider.horizontal.3")
                    Spacer(minLength: 8)
                    Text(option.rawValue).multilineTextAlignment(.trailing)
                    Image(systemName: "chevron.up.chevron.down").font(.caption2)
                }
                .frame(minHeight: 44)
            }
            .accessibilityIdentifier("camera-playback-option")
            if !results.isEmpty {
                DisclosureGroup("本次测试结果", isExpanded: $showingResults) {
                    ForEach(availableOptions.filter { results[$0] != nil }) { choice in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(choice.rawValue).fontWeight(.medium)
                            Text(results[choice] ?? "").foregroundStyle(.secondary)
                        }
                        .font(.footnote)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 6)
                    }
                }
                .font(.subheadline)
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    private var availableOptions: [CameraPlaybackOption] {
        CameraPlaybackOption.allCases.filter { mode == .live || ($0 != .direct && $0 != .rtmp) }
    }

    private var protocolLabel: String {
        stream?.scheme?.uppercased() ?? ""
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
                            if status == .playing, self.player === player { reportPlayback(nil) }
                        }
                } else if let stream, error == nil {
                    let currentRequest = request
                    GeometryReader { geometry in
                        CameraStreamPlayer(url: stream, option: currentRequest?.option ?? .automatic) { failure in
                            guard request == currentRequest else { return }
                            reportPlayback(failure)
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
        rtspFallback = nil
        error = nil
        connecting = false
        playbackStopped = false
    }

    private func startRequest() {
        reset()
        request = Request(mode: mode, start: start, end: end, option: option)
    }

    private func resetReplayRange() {
        guard mode == .replay else { return }
        reset()
        results.removeAll()
    }

    private func reportPlayback(_ failure: String?) {
        guard let request else { return }
        connecting = false
        error = failure
        results[request.option] = failure ?? "播放成功（\(protocolLabel)）"
        if failure != nil, option == .automatic, request.mode == .live,
           request.option == .automatic, let source = rtspFallback {
            reset()
            rtspFallback = source
            self.request = Request(mode: request.mode, start: request.start, end: request.end,
                                   option: .rtsp, sourceURL: source)
            return
        }
        if failure != nil, option == .automatic, request.mode == .live,
           !Net.str(row.raw, "cameraIndexCode").isEmpty,
           let alternative = request.sourceURL != nil && request.option == .rtsp
                ? CameraPlaybackOption.hls : request.option.nextAutomaticLiveOption {
            tryLiveAlternative(alternative, from: request)
        }
    }

    private func tryLiveAlternative(_ alternative: CameraPlaybackOption, from previous: Request) {
        let previousRTSP = rtspFallback
        reset()
        rtspFallback = previousRTSP
        request = Request(mode: previous.mode, start: previous.start, end: previous.end, option: alternative)
    }

    private func stopPlayback() {
        reset()
        playbackStopped = true
    }

    private func retryInApp(_ url: URL, using playback: CameraPlaybackOption) {
        reset()
        rtspFallback = url
        option = playback
        request = Request(mode: mode, start: start, end: end, option: playback, sourceURL: url)
    }

    private func useFallback(for playback: AVPlayer) {
        guard player === playback else { return }
        playback.pause()
        if request?.option == .hls && option != .automatic {
            player = nil
            reportPlayback("系统播放器未能打开 HTTPS 流，可试 HLS · 内置 VLC。")
            return
        }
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
            if let source = request.sourceURL {
                url = source
            } else if request.option == .direct {
                guard let directURL, request.option.accepts(directURL) else {
                    throw APIError.message("摄像头目录未提供可播放的地址。")
                }
                url = directURL
            } else if request.mode == .live, request.option == .automatic,
                      let directURL, Self.nativeStream(directURL) {
                url = directURL
            } else if !camera.isEmpty {
                var fields = ["indexCode": camera, "type": "hikvision", "previewType": request.option.previewType]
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
                let fallback = request.mode == .live && request.option == .automatic ? directURL : nil
                url = try CameraStreamAddress.fromResponse(raw, liveFallback: fallback)
            } else if let directURL, request.mode == .live, request.option.previewType == "rtsp" {
                url = directURL
            } else if request.option.requestsHLS || request.option == .rtmp {
                throw APIError.message("摄像头缺少预览编号，无法向后台请求 \(request.option.previewType.uppercased())。")
            } else {
                throw APIError.message("此摄像头缺少预览编号")
            }
            try Task.checkCancellation()
            guard self.request == request else { return }
            let automaticHLS = option == .automatic && request.option == .hls
            guard request.option.accepts(url) || (automaticHLS && CameraPlaybackOption.hlsVLC.accepts(url)) else {
                throw APIError.message(CameraStreamAddress.incompatibleMessage(for: url))
            }
            stream = url
            if Self.isRTSP(url) { rtspFallback = url }
            connecting = true
            if url.scheme?.lowercased() == "https", request.option != .hlsVLC {
                let playback = AVPlayer(url: url)
                player = playback
                playback.play()
            }
        } catch {
            if !Task.isCancelled, self.request == request { reportPlayback(error.localizedDescription) }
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
    static func incompatibleMessage(for url: URL) -> String {
        switch url.scheme?.lowercased() {
        case "http" where url.pathExtension.lowercased() == "m3u8":
            return "后台返回 HTTP HLS，可选「HLS · 内置 VLC」播放。"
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
    let option: CameraPlaybackOption
    let onPlayback: (String?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPlayback: onPlayback) }

    func makeUIView(context: Context) -> PlaybackSurface {
        let surface = PlaybackSurface()
        surface.backgroundColor = .black
        surface.clipsToBounds = true
        surface.onReady = { [weak coordinator = context.coordinator] view in
            coordinator?.play(url, option: option, in: view)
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
        // Keep a single player active until VLC has stopped and detached its rendering view.
        private static var active: Coordinator?
        private static weak var waiting: Coordinator?
        private static let worker = DispatchQueue(label: "com.patrol.checkin.camera-player", qos: .userInitiated)
        private var player: VLCMediaPlayer?
        private var pending: (URL, CameraPlaybackOption, UIView)?
        private let onPlayback: (String?) -> Void
        private var timeout: Task<Void, Never>?
        private var waitingTimeout: Task<Void, Never>?
        private var closing = false
        private var receivedBytes = 0
        private var decodedFrames = 0

        init(onPlayback: @escaping (String?) -> Void) { self.onPlayback = onPlayback }

        func play(_ url: URL, option: CameraPlaybackOption, in surface: UIView) {
            guard !closing else { return }
            pending = (url, option, surface)
            if Self.active == nil {
                beginPendingPlayback()
            } else {
                Self.waiting?.stop()
                Self.waiting = self
                waitingTimeout = Task { @MainActor [weak self] in
                    do { try await Task.sleep(nanoseconds: 8_000_000_000) } catch { return }
                    guard let self, Self.waiting === self else { return }
                    self.stop()
                    self.onPlayback("上一条视频还在断开，尚未打开新视频。")
                }
            }
        }

        private func beginPendingPlayback() {
            guard !closing, Self.active == nil, let (url, option, surface) = pending else { return }
            if Self.waiting === self { Self.waiting = nil }
            waitingTimeout?.cancel()
            pending = nil
            Self.active = self
            let isRTSP = ["rtsp", "rtsps"].contains(url.scheme?.lowercased() ?? "")
            Self.worker.async {
                var options = ["--network-caching=1500"]
                if option == .software { options.append("--avcodec-hw=none") }
                let player = VLCMediaPlayer(options: options)
                let media = VLCMedia(url: url)
                if isRTSP && option.usesTCP { media.addOption(":rtsp-tcp") }
                player.drawable = surface
                player.media = media
                DispatchQueue.main.async { self.install(player) }
            }
            timeout = Task { @MainActor [weak self] in
                let timeout: UInt64 = isRTSP ? 30_000_000_000 : 15_000_000_000
                do { try await Task.sleep(nanoseconds: timeout) } catch { return }
                guard let self, !self.closing else { return }
                self.onPlayback(self.playbackFailure)
                self.stop()
            }
        }

        private var playbackFailure: String {
            if decodedFrames > 0 { return "已解码 \(decodedFrames) 帧，但画面输出失败。" }
            if receivedBytes > 0 { return "已收到 \(receivedBytes) 字节，但未解码出画面。" }
            return "内置播放器未收到视频数据。"
        }

        private func install(_ player: VLCMediaPlayer) {
            self.player = player
            if closing {
                finish()
                return
            }
            player.delegate = self
            Self.worker.async { player.play() }
            checkForPicture(player)
        }

        func stop() {
            guard !closing else { return }
            closing = true
            pending = nil
            waitingTimeout?.cancel()
            if Self.waiting === self { Self.waiting = nil }
            timeout?.cancel()
            if let player { Self.worker.async { player.stop() } }
        }

        private func finish() {
            guard let player else { return }
            player.delegate = nil
            self.player = nil
            Self.worker.async {
                player.drawable = nil
                DispatchQueue.main.async {
                    guard Self.active === self else { return }
                    Self.active = nil
                    Self.waiting?.beginPendingPlayback()
                }
            }
        }

        private func checkForPicture(_ player: VLCMediaPlayer) {
            guard let media = player.media else { return }
            Self.worker.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in
                let stats = media.statistics
                let received = max(Int(stats.readBytes), Int(stats.demuxReadBytes))
                let decoded = Int(stats.decodedVideo)
                let displayed = stats.displayedPictures > 0
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.closing else { return }
                    self.receivedBytes = max(self.receivedBytes, received)
                    self.decodedFrames = max(self.decodedFrames, decoded)
                    if displayed {
                        self.timeout?.cancel()
                        self.onPlayback(nil)
                    } else {
                        self.checkForPicture(player)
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
