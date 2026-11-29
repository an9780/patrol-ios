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
    let row: GenericRow
    @State private var mode: Mode = .live
    @State private var start = Date().addingTimeInterval(-3600)
    @State private var end = Date()
    @State private var request: Request?
    @State private var stream: URL?
    @State private var player: AVPlayer?
    @State private var connecting = false
    @State private var error: String?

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
        ScrollView {
            VStack(spacing: 16) {
                Picker("播放方式", selection: $mode) {
                    Label(Mode.live.rawValue, systemImage: "video").tag(Mode.live)
                    Label(Mode.replay.rawValue, systemImage: "clock.arrow.circlepath").tag(Mode.replay)
                }
                .pickerStyle(.segmented)
                videoSurface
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
            }
            .padding(16)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle(row.title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if mode == .live, request == nil { startRequest() } }
        .onChange(of: mode) { newMode in
            reset()
            if newMode == .live { startRequest() }
        }
        .task(id: request) {
            if let request { await load(request) }
        }
        .onDisappear { reset() }
    }

    private var videoSurface: some View {
        Color.black
            .aspectRatio(16 / 9, contentMode: .fit)
            .overlay {
                if let player, let item = player.currentItem {
                    VideoPlayer(player: player)
                        .onReceive(item.publisher(for: \.status).receive(on: DispatchQueue.main)) { status in
                            guard status == .failed, self.player === player else { return }
                            player.pause()
                            self.player = nil
                            connecting = true
                        }
                } else if let stream {
                    let currentRequest = request
                    CameraStreamPlayer(url: stream) { failure in
                        guard request == currentRequest else { return }
                        connecting = false
                        if let failure { error = failure; self.stream = nil }
                    }
                    .id(currentRequest?.revision)
                }
                if let error {
                    videoStatus(error, icon: "exclamationmark.circle")
                } else if connecting || (request != nil && stream == nil) {
                    ProgressView(connecting ? "正在连接视频…" : "正在获取视频…")
                        .tint(.white).foregroundStyle(.white)
                } else if request == nil {
                    videoStatus("请选择时段，查询录像", icon: "play.rectangle")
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
    }

    private func startRequest() {
        reset()
        request = Request(mode: mode, start: start, end: end)
    }

    private func load(_ request: Request) async {
        let camera = Net.str(row.raw, "cameraIndexCode")
        do {
            let directURL = URL(string: Net.str(row.raw, "url"))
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
                let result = Net.dict(Net.dict(raw)["result"])
                guard let returned = URL(string: Net.str(result, "url")), returned.host != nil else {
                    throw APIError.message(Net.message(raw, fallback: "后台未返回可播放地址"))
                }
                url = returned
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

    private static let timestamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()
}

private struct CameraStreamPlayer: UIViewRepresentable {
    let url: URL
    let onPlayback: (String?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPlayback: onPlayback) }

    func makeUIView(context: Context) -> UIView {
        let surface = UIView()
        surface.backgroundColor = .black
        surface.clipsToBounds = true
        context.coordinator.play(url, in: surface)
        return surface
    }

    func updateUIView(_ uiView: UIView, context: Context) {}

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.stop()
    }

    final class Coordinator: NSObject, VLCMediaPlayerDelegate {
        private let player = VLCMediaPlayer()
        private let onPlayback: (String?) -> Void
        private var timeout: Task<Void, Never>?
        private var active = false

        init(onPlayback: @escaping (String?) -> Void) { self.onPlayback = onPlayback }

        func play(_ url: URL, in surface: UIView) {
            active = true
            let media = VLCMedia(url: url)
            if ["rtsp", "rtsps"].contains(url.scheme?.lowercased() ?? "") {
                media.addOption(":rtsp-tcp")
            }
            player.delegate = self
            player.drawable = surface
            player.media = media
            player.play()
            timeout = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 16_000_000_000)
                guard !Task.isCancelled, let self, self.active else { return }
                self.onPlayback("连接视频超时，请重试或检查摄像头网络。")
            }
        }

        func stop() {
            active = false
            timeout?.cancel()
            player.delegate = nil
            player.stop()
            player.drawable = nil
        }

        func mediaPlayerStateChanged(_ notification: Notification) {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active else { return }
                switch self.player.state {
                case .playing:
                    self.timeout?.cancel()
                    self.onPlayback(nil)
                case .error:
                    self.timeout?.cancel()
                    self.onPlayback("视频播放失败，请重试。若持续失败，请检查摄像头网络或播放格式。")
                default:
                    break
                }
            }
        }
    }
}
