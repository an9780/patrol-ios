import MobileVLCKit
import SwiftUI
import UIKit

// MARK: - 应用内自由悬浮 · 监控画中画小窗管理器

@MainActor
final class FloatingCameraPIPManager: ObservableObject {
    static let shared = FloatingCameraPIPManager()

    struct ActiveStream: Equatable {
        let cameraID: String
        let cameraName: String
        let plantName: String
        let unitId: String
        let url: URL
        let revision: UUID
    }

    private static let widthFractionKey = "com.patrol.checkin.pip.widthFraction"

    @Published var activeStream: ActiveStream? = nil
    @Published var isMuted: Bool = true
    @Published var widthFraction: CGFloat = {
        let saved = UserDefaults.standard.double(forKey: widthFractionKey)
        if saved >= 0.42 && saved <= 0.96 { return CGFloat(saved) }
        return 0.66
    }() {
        didSet {
            UserDefaults.standard.set(Double(widthFraction), forKey: Self.widthFractionKey)
        }
    }
    @Published var isPlaying: Bool = false
    @Published var statusText: String = "连接中…"
    @Published var softwareDecode: Bool = false

    var sizePresetLabel: String {
        if widthFraction < 0.54 { return "小" }
        if widthFraction < 0.82 { return "中" }
        return "大"
    }

    func cycleSizePreset() {
        if widthFraction < 0.54 {
            widthFraction = 0.68
        } else if widthFraction < 0.82 {
            widthFraction = 0.94
        } else {
            widthFraction = 0.46
        }
    }

    func clampWidthFraction(_ value: CGFloat) -> CGFloat {
        min(0.96, max(0.42, value))
    }

    private init() {}

    func present(cameraID: String, cameraName: String, plantName: String, unitId: String, url: URL) {
        isMuted = true
        isPlaying = false
        softwareDecode = false
        statusText = "正在接入…"
        activeStream = ActiveStream(
            cameraID: cameraID,
            cameraName: cameraName,
            plantName: plantName,
            unitId: unitId,
            url: url,
            revision: UUID()
        )
        Haptics.light()
    }

    func dismiss() {
        activeStream = nil
        isPlaying = false
        statusText = ""
    }
}

// MARK: - 悬浮小窗视图（挂在 MainTabView 顶层，跨 Tab 自由拖拽吸边）

struct FloatingCameraPIPOverlay: View {
    @EnvironmentObject private var app: AppState
    @ObservedObject private var manager = FloatingCameraPIPManager.shared

    @State private var anchorCorner: Corner = .topTrailing
    @State private var dragOffset: CGSize = .zero
    @State private var pinchScale: CGFloat = 1.0
    @State private var cornerResizeDeltaW: CGFloat = 0
    @State private var showControls = true
    @State private var hideControlsTask: Task<Void, Never>?

    private enum Corner {
        case topLeading, topTrailing, bottomLeading, bottomTrailing
    }

    private func pipSize(in screen: CGSize) -> CGSize {
        let baseW = screen.width * manager.widthFraction
        let scaledW = baseW * pinchScale + cornerResizeDeltaW
        let minW = max(156, floor(screen.width * 0.42))
        let maxW = max(minW, floor(screen.width * 0.96))
        let w = clamp(floor(scaledW), min: minW, max: maxW)
        let h = floor(w * 9.0 / 16.0)
        return CGSize(width: w, height: h)
    }

    var body: some View {
        ZStack {
            if let stream = manager.activeStream {
                GeometryReader { geo in
                    let size = pipSize(in: geo.size)
                    let targetPos = position(for: anchorCorner, in: geo.size, pipSize: size)
                    pipCard(stream: stream, screenWidth: geo.size.width)
                        .frame(width: size.width, height: size.height)
                        .position(
                            x: clamp(targetPos.x + dragOffset.width, min: size.width / 2 + 8, max: geo.size.width - size.width / 2 - 8),
                            y: clamp(targetPos.y + dragOffset.height, min: size.height / 2 + 54, max: geo.size.height - size.height / 2 - 96)
                        )
                        .gesture(
                            DragGesture(minimumDistance: 6)
                                .onChanged { value in
                                    dragOffset = value.translation
                                }
                                .onEnded { value in
                                    let finalX = targetPos.x + value.predictedEndTranslation.width
                                    let finalY = targetPos.y + value.predictedEndTranslation.height
                                    let left = finalX < geo.size.width * 0.5
                                    let top = finalY < geo.size.height * 0.5
                                    let nextCorner: Corner
                                    switch (top, left) {
                                    case (true, true):   nextCorner = .topLeading
                                    case (true, false):  nextCorner = .topTrailing
                                    case (false, true):  nextCorner = .bottomLeading
                                    case (false, false): nextCorner = .bottomTrailing
                                    }
                                    Haptics.selection()
                                    withAnimation(.spring(response: 0.34, dampingFraction: 0.80)) {
                                        anchorCorner = nextCorner
                                        dragOffset = .zero
                                    }
                                }
                        )
                        .simultaneousGesture(
                            MagnificationGesture()
                                .onChanged { value in
                                    pinchScale = value
                                }
                                .onEnded { value in
                                    let next = manager.clampWidthFraction(manager.widthFraction * value)
                                    Haptics.selection()
                                    withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                                        manager.widthFraction = next
                                        pinchScale = 1.0
                                    }
                                    scheduleControlAutoHide()
                                }
                        )
                        .transition(.scale(scale: 0.82).combined(with: .opacity))
                }
                .ignoresSafeArea(.keyboard)
            }
        }
    }

    private func pipCard(stream: FloatingCameraPIPManager.ActiveStream, screenWidth: CGFloat) -> some View {
        ZStack {
            Color.black

            FloatingPIPVLCView(
                url: stream.url,
                revision: stream.revision,
                softwareDecode: manager.softwareDecode,
                muted: manager.isMuted,
                onStateChange: { playing, text in
                    manager.isPlaying = playing
                    manager.statusText = text
                },
                onRequestSoftwareFallback: {
                    if !manager.softwareDecode {
                        manager.softwareDecode = true
                        manager.statusText = "切换软解重连…"
                    }
                }
            )

            if !manager.isPlaying {
                VStack(spacing: 4) {
                    ProgressView().tint(.white).scaleEffect(0.8)
                    Text(manager.statusText)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.86))
                }
                .padding(8)
                .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
            }

            // 顶部点位名与关闭
            VStack(spacing: 0) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(manager.isPlaying ? Color(hex: 0x34D399) : Color(hex: 0xFBBF24))
                        .frame(width: 6, height: 6)
                    Text(stream.cameraName)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    Button {
                        Haptics.selection()
                        manager.dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 24, height: 24)
                            .background(Color.black.opacity(0.55), in: Circle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 7)
                .padding(.top, 5)
                .background(
                    LinearGradient(colors: [Color.black.opacity(0.65), .clear], startPoint: .top, endPoint: .bottom)
                )

                Spacer()

                HStack(spacing: 6) {
                    if showControls {
                        Button {
                            Haptics.selection()
                            manager.isMuted.toggle()
                            scheduleControlAutoHide()
                        } label: {
                            Image(systemName: manager.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 26, height: 26)
                                .background(Color.black.opacity(0.58), in: Circle())
                        }
                        .buttonStyle(.plain)

                        Button {
                            Haptics.selection()
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                                manager.cycleSizePreset()
                            }
                            scheduleControlAutoHide()
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: manager.widthFraction >= 0.82 ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                                    .font(.system(size: 9.5, weight: .bold))
                                Text(manager.sizePresetLabel)
                                    .font(.system(size: 10, weight: .semibold))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .frame(height: 26)
                            .background(Color.black.opacity(0.58), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("切换小中大尺寸")
                    }

                    Spacer(minLength: 2)

                    // 常驻右下角单指拖拽无级缩放手柄（单手随时拉大拉小）
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white.opacity(showControls ? 0.92 : 0.65))
                        .frame(width: 26, height: 26)
                        .background(Color.black.opacity(showControls ? 0.62 : 0.36), in: Circle())
                        .contentShape(Rectangle())
                        .highPriorityGesture(
                            DragGesture(minimumDistance: 2)
                                .onChanged { value in
                                    let isRightSide = (anchorCorner == .topTrailing || anchorCorner == .bottomTrailing) && manager.widthFraction < 0.80
                                    let isBottom = (anchorCorner == .bottomLeading || anchorCorner == .bottomTrailing)
                                    let dx = isRightSide ? -value.translation.width : value.translation.width
                                    let dy = (isBottom ? -value.translation.height : value.translation.height) * 1.4
                                    cornerResizeDeltaW = abs(dx) >= abs(dy) ? dx : dy
                                }
                                .onEnded { _ in
                                    let curW = screenWidth * manager.widthFraction + cornerResizeDeltaW
                                    let next = manager.clampWidthFraction(curW / max(1, screenWidth))
                                    Haptics.selection()
                                    withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
                                        manager.widthFraction = next
                                        cornerResizeDeltaW = 0
                                    }
                                    scheduleControlAutoHide()
                                }
                        )
                        .accessibilityLabel("拖拽缩放画中画大小")
                }
                .padding(.horizontal, 7)
                .padding(.bottom, 6)
                .background(
                    LinearGradient(colors: [.clear, Color.black.opacity(showControls ? 0.68 : 0.22)], startPoint: .top, endPoint: .bottom)
                )
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.white.opacity(0.28), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.38), radius: 14, x: 0, y: 6)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            Haptics.selection()
            withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                manager.cycleSizePreset()
            }
            scheduleControlAutoHide()
        }
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.18)) {
                showControls.toggle()
            }
            if showControls { scheduleControlAutoHide() }
        }
        .onAppear { scheduleControlAutoHide() }
        .onDisappear { hideControlsTask?.cancel() }
    }

    private func scheduleControlAutoHide() {
        hideControlsTask?.cancel()
        hideControlsTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) { showControls = false }
        }
    }

    private func position(for corner: Corner, in size: CGSize, pipSize: CGSize) -> CGPoint {
        let halfW = pipSize.width / 2
        let halfH = pipSize.height / 2
        let padX: CGFloat = 10
        let topPad: CGFloat = 58
        let bottomPad: CGFloat = 102
        let centerWide = pipSize.width >= size.width * 0.80
        switch corner {
        case .topLeading:     return CGPoint(x: centerWide ? size.width * 0.5 : (halfW + padX), y: halfH + topPad)
        case .topTrailing:    return CGPoint(x: centerWide ? size.width * 0.5 : (size.width - halfW - padX), y: halfH + topPad)
        case .bottomLeading:  return CGPoint(x: centerWide ? size.width * 0.5 : (halfW + padX), y: size.height - halfH - bottomPad)
        case .bottomTrailing: return CGPoint(x: centerWide ? size.width * 0.5 : (size.width - halfW - padX), y: size.height - halfH - bottomPad)
        }
    }

    private func clamp(_ value: CGFloat, min lo: CGFloat, max hi: CGFloat) -> CGFloat {
        guard lo <= hi else { return lo }
        return Swift.min(Swift.max(value, lo), hi)
    }
}

// MARK: - 悬浮窗专用轻量 VLC 播放器（后台零死锁异步 teardown）

private struct FloatingPIPVLCView: UIViewRepresentable {
    let url: URL
    let revision: UUID
    let softwareDecode: Bool
    let muted: Bool
    let onStateChange: @MainActor (Bool, String) -> Void
    let onRequestSoftwareFallback: @MainActor () -> Void

    fileprivate final class PIPVideoHostView: UIView {
        weak var renderView: UIView?
        private var lastBoundsSize: CGSize = .zero
        var videoSize: CGSize = CGSize(width: 16, height: 9) {
            didSet { if oldValue != videoSize { applyLayout() } }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.width > 1, bounds.height > 1 else { return }
            guard bounds.size != lastBoundsSize else { return }
            lastBoundsSize = bounds.size
            applyLayout()
        }

        func applyLayout() {
            guard let rv = renderView, bounds.width > 1, bounds.height > 1 else { return }
            let center = CGPoint(x: bounds.width * 0.5, y: bounds.height * 0.5)
            let vw = videoSize.width > 0 ? videoSize.width : 16
            let vh = videoSize.height > 0 ? videoSize.height : 9
            let boxAspect = bounds.width / bounds.height
            let vidAspect = vw / vh
            let sx = boxAspect > vidAspect ? min(1.5, boxAspect / vidAspect) : 1.0
            let sy = vidAspect > boxAspect ? min(1.5, vidAspect / boxAspect) : 1.0
            UIView.performWithoutAnimation {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                rv.transform = .identity
                rv.bounds = CGRect(origin: .zero, size: bounds.size)
                rv.center = center
                for glView in rv.subviews {
                    glView.frame = rv.bounds
                    glView.setNeedsLayout()
                }
                rv.layoutIfNeeded()
                rv.transform = CGAffineTransform(scaleX: sx, y: sy)
                CATransaction.commit()
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onStateChange: onStateChange,
            onRequestSoftwareFallback: onRequestSoftwareFallback
        )
    }

    func makeUIView(context: Context) -> UIView {
        let container = PIPVideoHostView()
        container.backgroundColor = .black
        container.clipsToBounds = true
        context.coordinator.attach(to: container)
        context.coordinator.configure(url: url, revision: revision, softwareDecode: softwareDecode, muted: muted)
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.configure(url: url, revision: revision, softwareDecode: softwareDecode, muted: muted)
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.teardown()
    }

    final class Coordinator: NSObject, VLCMediaPlayerDelegate {
        private static let setupQueue = DispatchQueue(label: "com.patrol.checkin.pip.vlc.setup", qos: .userInitiated)
        private static let stopQueue = DispatchQueue(label: "com.patrol.checkin.pip.vlc.stop", qos: .utility, attributes: .concurrent)

        private final class StopFlag {
            let lock = NSLock()
            var cancelled = false
            func markCancelled() { lock.lock(); cancelled = true; lock.unlock() }
            var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
        }

        private let onStateChange: @MainActor (Bool, String) -> Void
        private let onRequestSoftwareFallback: @MainActor () -> Void

        private weak var containerView: PIPVideoHostView?
        private var activeRenderView: UIView?
        private var player: VLCMediaPlayer?
        private var activeQueue: DispatchQueue?
        private var currentURL: URL?
        private var currentRevision: UUID?
        private var currentSoftware = false
        private var stopFlag = StopFlag()
        private var hasReceivedPicture = false
        private var fallbackTimer: DispatchWorkItem?

        init(
            onStateChange: @escaping @MainActor (Bool, String) -> Void,
            onRequestSoftwareFallback: @escaping @MainActor () -> Void
        ) {
            self.onStateChange = onStateChange
            self.onRequestSoftwareFallback = onRequestSoftwareFallback
        }

        func attach(to view: PIPVideoHostView) {
            containerView = view
        }

        func configure(url: URL, revision: UUID, softwareDecode: Bool, muted: Bool) {
            if currentURL == url && currentRevision == revision && currentSoftware == softwareDecode,
               let player, let queue = activeQueue {
                let flag = stopFlag
                queue.async {
                    guard !flag.isCancelled else { return }
                    player.audio?.isMuted = muted
                }
                return
            }
            start(url: url, revision: revision, softwareDecode: softwareDecode, muted: muted)
        }

        private func start(url: URL, revision: UUID, softwareDecode: Bool, muted: Bool) {
            teardownPlayerOnly()
            guard let host = containerView else { return }
            currentURL = url
            currentRevision = revision
            currentSoftware = softwareDecode
            hasReceivedPicture = false

            let renderView = UIView(frame: host.bounds)
            renderView.backgroundColor = .black
            renderView.isUserInteractionEnabled = false
            host.addSubview(renderView)
            host.renderView = renderView
            host.applyLayout()
            activeRenderView = renderView

            let flag = StopFlag()
            stopFlag = flag
            let queue = DispatchQueue(label: "com.patrol.checkin.pip.run.\(revision.uuidString.prefix(8))", qos: .userInitiated)
            activeQueue = queue

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.onStateChange(false, softwareDecode ? "软解连接中…" : "连接中…")
            }

            Self.setupQueue.async { [weak self] in
                let p = VLCMediaPlayer()
                let media = VLCMedia(url: url)
                media.addOption(":rtsp-tcp")
                media.addOption(":no-rtsp-mcast")
                media.addOption(":network-caching=320")
                media.addOption(":live-caching=320")
                media.addOption(":avcodec-fast")
                media.addOption(":avcodec-threads=2")
                media.addOption(":avcodec-skip-loop-filter=4")
                media.addOption(":drop-late-frames")
                media.addOption(":skip-frames")
                media.addOption(":clock-jitter=0")
                if softwareDecode {
                    media.addOption(":avcodec-hw=none")
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.currentRevision == revision, !flag.isCancelled else {
                        queue.async { withExtendedLifetime(p) {} }
                        return
                    }
                    self.player = p
                    p.drawable = renderView
                    p.media = media
                    p.delegate = self
                    queue.async {
                        guard !flag.isCancelled else { return }
                        p.play()
                        p.audio?.isMuted = muted
                    }
                }
            }

            if !softwareDecode {
                let timer = DispatchWorkItem { [weak self] in
                    guard let self, !flag.isCancelled, !self.hasReceivedPicture else { return }
                    Task { @MainActor in self.onRequestSoftwareFallback() }
                }
                fallbackTimer = timer
                DispatchQueue.main.asyncAfter(deadline: .now() + 7.5, execute: timer)
            }
        }

        private func captureSnapshot(completion: @escaping (UIImage?) -> Void) {
            guard let player, let queue = activeQueue else { completion(nil); return }
            let flag = stopFlag
            let renderView = activeRenderView ?? containerView
            let tmpPath = FileManager.default.temporaryDirectory
                .appendingPathComponent("pip_snap_\(UUID().uuidString).png").path
            queue.async {
                guard !flag.isCancelled else {
                    DispatchQueue.main.async { completion(nil) }
                    return
                }
                player.saveVideoSnapshot(at: tmpPath, withWidth: 0, andHeight: 0)
                queue.asyncAfter(deadline: .now() + .milliseconds(250)) {
                    let img = UIImage(contentsOfFile: tmpPath)
                    try? FileManager.default.removeItem(atPath: tmpPath)
                    DispatchQueue.main.async {
                        if let img {
                            completion(img)
                        } else if let view = renderView, !view.bounds.isEmpty {
                            let renderer = UIGraphicsImageRenderer(bounds: view.bounds)
                            completion(renderer.image { _ in
                                view.drawHierarchy(in: view.bounds, afterScreenUpdates: false)
                            })
                        } else {
                            completion(nil)
                        }
                    }
                }
            }
        }

        func mediaPlayerStateChanged(_ aNotification: Notification) {
            guard let p = player, !stopFlag.isCancelled else { return }
            switch p.state {
            case .playing:
                if p.hasVideoOut || p.videoSize.width > 0 {
                    markPictureReady()
                }
            case .error, .ended, .stopped:
                if !hasReceivedPicture && !currentSoftware {
                    Task { @MainActor [weak self] in self?.onRequestSoftwareFallback() }
                } else {
                    Task { @MainActor [weak self] in self?.onStateChange(false, "视频流已断开") }
                }
            default:
                break
            }
        }

        func mediaPlayerTimeChanged(_ aNotification: Notification) {
            guard !stopFlag.isCancelled, !hasReceivedPicture else { return }
            markPictureReady()
        }

        private func markPictureReady() {
            hasReceivedPicture = true
            fallbackTimer?.cancel()
            fallbackTimer = nil
            let size = player?.videoSize ?? .zero
            Task { @MainActor [weak self] in
                guard let self else { return }
                if size.width > 1 && size.height > 1 {
                    self.containerView?.videoSize = size
                }
                self.onStateChange(true, "实时播放")
            }
        }

        private static func removeObserversRecursively(from view: UIView) {
            NotificationCenter.default.removeObserver(view)
            for sub in view.subviews { removeObserversRecursively(from: sub) }
        }

        private func teardownPlayerOnly() {
            stopFlag.markCancelled()
            fallbackTimer?.cancel()
            fallbackTimer = nil
            let old = player
            let oldView = activeRenderView
            let queue = activeQueue ?? Self.stopQueue
            player = nil
            activeQueue = nil
            activeRenderView = nil
            if let old {
                old.delegate = nil
                NotificationCenter.default.removeObserver(old)
            }
            if let oldView {
                Self.removeObserversRecursively(from: oldView)
                oldView.isHidden = true
                oldView.removeFromSuperview()
            }
            if let old {
                queue.async {
                    old.stop()
                    withExtendedLifetime(old) {}
                    if let oldView {
                        DispatchQueue.main.async { withExtendedLifetime(oldView) {} }
                    }
                }
            }
        }

        func teardown() {
            teardownPlayerOnly()
            containerView = nil
        }
    }
}
