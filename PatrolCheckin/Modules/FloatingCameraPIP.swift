@preconcurrency import MobileVLCKit
import SwiftUI
import UIKit

// MARK: - 通用 VLC 拉伸全屏 / 原比例辅助（彻底修复单路全屏、四分屏、悬浮窗黑边无法拉伸问题）

enum VLCVideoAspectHelper {
    /// Returns the VLC `videoAspectRatio` string (`"W:H"`) when stretch-to-fill is active, or `nil` for native aspect.
    static func ratioString(fillScreen: Bool, containerSize: CGSize) -> String? {
        guard fillScreen,
              containerSize.width.isFinite, containerSize.height.isFinite,
              containerSize.width > 2, containerSize.height > 2 else { return nil }
        let w = max(1, Int(round(containerSize.width)))
        let h = max(1, Int(round(containerSize.height)))
        return "\(w):\(h)"
    }

    /// Computes the exact aspect-fit size inside `containerSize` for `videoSize` (defaults to 16:9 before first frame).
    /// Pinning `renderView.bounds` to this exact ratio keeps `VLCOpenGLES2VideoView`'s OpenGL viewport 100% filled
    /// with zero internal letterboxing, allowing pure 120Hz GPU `CGAffineTransform` stretch with zero libvlc lag
    /// and zero mid-rotation pancake/spaghetti distortion.
    static func fitSize(videoSize: CGSize, inside containerSize: CGSize) -> CGSize {
        guard containerSize.width.isFinite, containerSize.height.isFinite,
              containerSize.width > 1, containerSize.height > 1 else {
            return .zero
        }
        let validVideo = videoSize.width.isFinite && videoSize.height.isFinite
            && videoSize.width > 1 && videoSize.height > 1
        let vw = validVideo ? videoSize.width : 16
        let vh = validVideo ? videoSize.height : 9
        let videoAspect = vw / vh
        let containerAspect = containerSize.width / containerSize.height
        if containerAspect > videoAspect {
            return CGSize(width: containerSize.height * videoAspect, height: containerSize.height)
        } else {
            return CGSize(width: containerSize.width, height: containerSize.width / videoAspect)
        }
    }

    /// Pure GPU transform mapping `fitSize` edge-to-edge onto `containerSize` when `fillScreen == true`,
    /// or `.identity` for true undistorted native aspect ratio.
    static func stretchTransform(fitSize: CGSize, containerSize: CGSize, fillScreen: Bool) -> CGAffineTransform {
        guard fillScreen,
              fitSize.width.isFinite, fitSize.height.isFinite,
              containerSize.width.isFinite, containerSize.height.isFinite,
              fitSize.width > 1, fitSize.height > 1,
              containerSize.width > 1, containerSize.height > 1 else {
            return .identity
        }
        let rawSX = containerSize.width / fitSize.width
        let rawSY = containerSize.height / fitSize.height
        guard rawSX.isFinite, rawSY.isFinite, rawSX > 0, rawSY > 0 else { return .identity }
        let sx = min(4.0, max(0.25, rawSX))
        let sy = min(4.0, max(0.25, rawSY))
        guard abs(sx - 1) > 0.004 || abs(sy - 1) > 0.004 else { return .identity }
        return CGAffineTransform(scaleX: sx, y: sy)
    }

    /// Container view assigned to `VLCMediaPlayer.drawable`. Automatically pins VLC's lazily inserted
    /// `VLCOpenGLES2VideoView` to `bounds` with `.scaleAspectFit` / `.resizeAspect` so rotation never shears it.
    final class VideoRenderContainerView: UIView {
        override func didAddSubview(_ subview: UIView) {
            super.didAddSubview(subview)
            subview.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            subview.contentMode = .scaleAspectFit
            subview.layer.contentsGravity = .resizeAspect
            subview.frame = bounds
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            for subview in subviews {
                if subview.frame != bounds {
                    subview.frame = bounds
                }
            }
        }
    }
}

// MARK: - 应用内自由悬浮 · 监控画中画小窗管理器

@MainActor
final class FloatingCameraPIPManager: ObservableObject {
    static let shared = FloatingCameraPIPManager()

    struct ActiveStream: Equatable {
        let camera: GenericRow
        let cameras: [GenericRow]
        let cameraID: String
        let cameraName: String
        let plantName: String
        let unitId: String
        let url: URL?
        let urlFetchedAt: Date
        let preferSoftwareDecode: Bool
        let revision: UUID

        static func == (lhs: ActiveStream, rhs: ActiveStream) -> Bool {
            lhs.cameraID == rhs.cameraID
                && lhs.cameraName == rhs.cameraName
                && lhs.url == rhs.url
                && lhs.preferSoftwareDecode == rhs.preferSoftwareDecode
                && lhs.revision == rhs.revision
        }
    }

    struct ReturnTarget: Identifiable {
        let id = UUID()
        let camera: GenericRow
        let cameras: [GenericRow]
        let plantName: String
        let unitId: String
        let initialStreamURL: URL?
        let startInFullscreen: Bool
    }

    private static let widthFractionKey = "com.patrol.checkin.pip.widthFraction"
    private var reconnectTask: Task<Void, Never>?
    private var pendingOpenWork: DispatchWorkItem?
    private var resolveToken = UUID()
    private let audioToken = UUID()
    private var midStreamReconnectCount = 0
    /// Synchronous teardown hook bound by `FloatingPIPVLCView.Coordinator` (token-scoped so old coordinator teardown never wipes a newer one).
    private var stopCurrentPlayerToken: UUID?
    private var stopCurrentPlayerHandler: (() -> Void)?

    func registerStopHandler(token: UUID, handler: @escaping () -> Void) {
        stopCurrentPlayerToken = token
        stopCurrentPlayerHandler = handler
    }

    func unregisterStopHandler(token: UUID) {
        if stopCurrentPlayerToken == token {
            stopCurrentPlayerToken = nil
            stopCurrentPlayerHandler = nil
        }
    }

    @Published var activeStream: ActiveStream? = nil
    @Published var returnTarget: ReturnTarget? = nil
    private var isSceneActive: Bool = true
    @Published var isMuted: Bool = true {
        didSet {
            if activeStream != nil {
                CameraAudioSessionCoordinator.shared.register(token: audioToken, wantsAudio: !isMuted && isSceneActive)
            }
        }
    }

    var isTransitioningOrActive: Bool {
        activeStream != nil || returnTarget != nil || pendingOpenWork != nil || isResolvingURL || isPlaying
    }
    @Published var widthFraction: CGFloat = {
        let saved = UserDefaults.standard.double(forKey: widthFractionKey)
        if saved >= 0.42 && saved <= 0.94 { return CGFloat(saved) }
        return 0.62
    }() {
        didSet {
            UserDefaults.standard.set(Double(widthFraction), forKey: Self.widthFractionKey)
        }
    }
    @Published var isPlaying: Bool = false
    @Published var isResolvingURL: Bool = false
    @Published var statusText: String = "连接中…"
    @Published var softwareDecode: Bool = true
    @Published private(set) var hasTriedDecodeFallbackForCurrentStream: Bool = false

    var sizePresetLabel: String {
        if widthFraction < 0.54 { return "小" }
        if widthFraction < 0.80 { return "中" }
        return "大"
    }

    func cycleSizePreset() {
        if widthFraction < 0.54 {
            widthFraction = 0.66
        } else if widthFraction < 0.80 {
            widthFraction = 0.92
        } else {
            widthFraction = 0.46
        }
    }

    func clampWidthFraction(_ value: CGFloat) -> CGFloat {
        min(0.94, max(0.42, value))
    }

    private init() {
        NotificationCenter.default.addObserver(
            forName: .cameraAudioRouteDisconnected,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.activeStream != nil, !self.isMuted else { return }
                self.isMuted = true
            }
        }
        NotificationCenter.default.addObserver(
            forName: .cameraAudioInterruptionBegan,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.activeStream != nil else { return }
                if !self.isMuted { self.isMuted = true }
                CameraAudioSessionCoordinator.shared.register(token: self.audioToken, wantsAudio: false)
            }
        }
        NotificationCenter.default.addObserver(
            forName: .cameraAudioInterruptionEnded,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.activeStream != nil else { return }
                CameraAudioSessionCoordinator.shared.register(token: self.audioToken, wantsAudio: !self.isMuted && self.isSceneActive)
            }
        }
    }

    func present(camera: GenericRow,
                 cameras: [GenericRow],
                 plantName: String,
                 unitId: String,
                 url: URL,
                 urlFetchedAt: Date = Date(),
                 preferSoftwareDecode: Bool) {
        pendingOpenWork?.cancel()
        pendingOpenWork = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        resolveToken = UUID()
        midStreamReconnectCount = 0
        CameraReachabilityStore.shared.pauseProbing()
        let code = Net.str(camera.raw, "cameraIndexCode").trimmingCharacters(in: .whitespacesAndNewlines)
        isMuted = true
        isPlaying = false
        hasTriedDecodeFallbackForCurrentStream = false
        let effectiveSoft = preferSoftwareDecode || CameraUserPreferences.prefersSoftwareDecode(for: camera)
        softwareDecode = effectiveSoft
        statusText = "正在连接…"
        CameraAudioSessionCoordinator.shared.register(token: audioToken, wantsAudio: false)
        activeStream = ActiveStream(
            camera: camera,
            cameras: cameras.isEmpty ? [camera] : cameras,
            cameraID: code.isEmpty ? camera.id : code,
            cameraName: camera.title,
            plantName: plantName,
            unitId: unitId,
            url: code.isEmpty ? url : nil,
            urlFetchedAt: urlFetchedAt,
            preferSoftwareDecode: effectiveSoft,
            revision: UUID()
        )
        Haptics.light()
        // Hikvision ISC openUrl RTSP tokens are single-use: since CameraDetail already consumed `url`,
        // start with `url = nil` and always fetch a fresh token so PiP never replays a dead token.
        if !code.isEmpty {
            reconnectActiveStream(resetFallback: true)
        } else {
            isResolvingURL = false
        }
    }

    /// 退出悬浮小窗并直接跳回完整监控播放页（支持直达横屏全屏或竖屏详情）
    func openPlayer(fullscreen: Bool) {
        guard let stream = activeStream else { return }
        if Self.hasActivePresentedModal() {
            // 避免弹窗遮挡时先关闭小窗却无法弹出播放页导致双丢
            Haptics.warning()
            return
        }
        Haptics.light()
        ProMotion120Hz.shared.boost(duration: 0.9)
        CameraReachabilityStore.shared.pauseProbing()
        let code = Net.str(stream.camera.raw, "cameraIndexCode").trimmingCharacters(in: .whitespacesAndNewlines)
        // Hikvision ISC tokens are single-use: never hand an already-played token back to CameraDetail;
        // prefetch a brand-new URL in parallel while dismissing PiP.
        let freshURL: URL? = code.isEmpty ? stream.url : nil
        if !code.isEmpty {
            CameraLiveURLPrefetcher.shared.cancelSpeculativePrefetches(except: code)
            CameraLiveURLPrefetcher.shared.prefetch(camera: stream.camera, speculative: false)
        }
        let target = ReturnTarget(
            camera: stream.camera,
            cameras: stream.cameras,
            plantName: stream.plantName,
            unitId: stream.unitId,
            initialStreamURL: freshURL,
            startInFullscreen: fullscreen
        )
        // 同步释放小窗 VLC 通道（零 NVR 并发争抢、杜绝连点重入），等待 60ms 退场动画稳态后再挂载完整播放页
        dismiss()
        scheduleOpenReturnTarget(target, attemptsRemaining: 3, delay: 0.06)
    }

    private func scheduleOpenReturnTarget(_ target: ReturnTarget, attemptsRemaining: Int, delay: TimeInterval) {
        pendingOpenWork?.cancel()
        let work = DispatchWorkItem { @MainActor [weak self] in
            guard let self else { return }
            self.pendingOpenWork = nil
            if Self.hasActivePresentedModal() {
                if attemptsRemaining > 0 {
                    self.scheduleOpenReturnTarget(target, attemptsRemaining: attemptsRemaining - 1, delay: 0.22)
                }
                return
            }
            self.returnTarget = target
        }
        pendingOpenWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private static func hasActivePresentedModal() -> Bool {
        func hasPresented(in vc: UIViewController) -> Bool {
            if vc.presentedViewController != nil { return true }
            for child in vc.children {
                if hasPresented(in: child) { return true }
            }
            return false
        }
        for scene in UIApplication.shared.connectedScenes {
            guard let ws = scene as? UIWindowScene,
                  ws.activationState == .foregroundActive || ws.activationState == .foregroundInactive else { continue }
            for window in ws.windows where !window.isHidden {
                if window.windowLevel == .alert { return true }
                if window.windowLevel == .normal, let root = window.rootViewController, hasPresented(in: root) {
                    return true
                }
            }
        }
        return false
    }

    func dismiss() {
        pendingOpenWork?.cancel()
        pendingOpenWork = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        resolveToken = UUID()
        midStreamReconnectCount = 0
        // Synchronously tear down VLC BEFORE SwiftUI's spring exit animation so the NVR channel is freed in 0ms
        stopCurrentPlayerHandler?()
        activeStream = nil
        isPlaying = false
        isResolvingURL = false
        hasTriedDecodeFallbackForCurrentStream = false
        statusText = ""
        CameraAudioSessionCoordinator.shared.unregister(token: audioToken)
    }

    /// Clears active PiP, any pending return transition, and any presented return player (e.g. on logout/session expiry).
    func clearAll() {
        dismiss()
        returnTarget = nil
    }

    func handleSceneDeactivated(enteredBackground: Bool) {
        isSceneActive = false
        if enteredBackground {
            reconnectTask?.cancel()
            reconnectTask = nil
            // Synchronously tear down VLC / OpenGL renderer on background entry so iOS 15–18 never triggers
            // `gpus_ReturnNotPermittedKillClient` before SwiftUI's deferred updateUIView pass runs.
            stopCurrentPlayerHandler?()
            isPlaying = false
            CameraAudioSessionCoordinator.shared.unregister(token: audioToken)
        } else if activeStream != nil {
            // 通知中心/控制中心/来电横幅等 .inactive 期间降级为静音环境会话，绝不霸占 .playback 打断其他音频
            CameraAudioSessionCoordinator.shared.register(token: audioToken, wantsAudio: false)
        }
    }

    func handleSceneActivated(wasBackgrounded: Bool) {
        isSceneActive = true
        guard let cur = activeStream else { return }
        CameraAudioSessionCoordinator.shared.register(token: audioToken, wantsAudio: !isMuted)
        if wasBackgrounded {
            let code = Net.str(cur.camera.raw, "cameraIndexCode").trimmingCharacters(in: .whitespacesAndNewlines)
            if !code.isEmpty || Date().timeIntervalSince(cur.urlFetchedAt) > 15 {
                reconnectActiveStream(resetFallback: true)
            }
        }
    }

    func handleForegroundResume() {
        handleSceneActivated(wasBackgrounded: true)
    }

    func requestMidStreamReconnect(for revision: UUID) {
        guard let cur = activeStream, cur.revision == revision else { return }
        guard midStreamReconnectCount < 1 else {
            isPlaying = false
            statusText = "视频流已断开"
            return
        }
        midStreamReconnectCount += 1
        statusText = "网络波动，正在自动重连…"
        reconnectActiveStream(resetFallback: false)
    }

    func markPlaybackStable(for revision: UUID) {
        guard let cur = activeStream, cur.revision == revision else { return }
        midStreamReconnectCount = 0
        if hasTriedDecodeFallbackForCurrentStream && softwareDecode {
            CameraUserPreferences.setPrefersSoftwareDecode(true, for: cur.camera)
        }
    }

    func requestDecodeFallback(for revision: UUID) {
        guard let cur = activeStream, cur.revision == revision else { return }
        guard !hasTriedDecodeFallbackForCurrentStream else {
            isPlaying = false
            statusText = "视频流已断开"
            return
        }
        hasTriedDecodeFallbackForCurrentStream = true
        softwareDecode.toggle()
        statusText = "正在重连…"
        reconnectActiveStream(resetFallback: false)
    }

    func reconnectActiveStream(resetFallback: Bool = true) {
        guard let cur = activeStream else { return }
        reconnectTask?.cancel()
        let currentResolveToken = UUID()
        resolveToken = currentResolveToken
        isPlaying = false
        if resetFallback {
            hasTriedDecodeFallbackForCurrentStream = false
            midStreamReconnectCount = 0
            statusText = "正在重连…"
        }
        let code = Net.str(cur.camera.raw, "cameraIndexCode").trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = CameraStreamAddress.parse(Net.str(cur.camera.raw, "url"))
        let expectedCameraID = cur.cameraID
        let preferSoft = softwareDecode

        guard !code.isEmpty else {
            isResolvingURL = false
            activeStream = ActiveStream(
                camera: cur.camera,
                cameras: cur.cameras,
                cameraID: cur.cameraID,
                cameraName: cur.cameraName,
                plantName: cur.plantName,
                unitId: cur.unitId,
                url: cur.url ?? fallback,
                urlFetchedAt: Date(),
                preferSoftwareDecode: preferSoft,
                revision: UUID()
            )
            return
        }

        // Clear any previously consumed Hikvision URL while resolving so VLC never replays a dead single-use token
        if cur.url != nil {
            activeStream = ActiveStream(
                camera: cur.camera,
                cameras: cur.cameras,
                cameraID: cur.cameraID,
                cameraName: cur.cameraName,
                plantName: cur.plantName,
                unitId: cur.unitId,
                url: nil,
                urlFetchedAt: cur.urlFetchedAt,
                preferSoftwareDecode: preferSoft,
                revision: UUID()
            )
        }

        isResolvingURL = true
        reconnectTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.resolveToken == currentResolveToken {
                    self.isResolvingURL = false
                }
            }
            var resolvedURL: URL? = nil
            do {
                let response = try await Net.shared.queryJSON(
                    "SIPAIIS_Visual/work/camera/getCameraPreview.do",
                    ["indexCode": code, "type": "hikvision", "previewType": "rtsp"],
                    timeoutInterval: 8.0
                )
                try Task.checkCancellation()
                let fresh = try CameraStreamAddress.fromResponse(response, liveFallback: fallback)
                if CameraStreamAddress.isRTSP(fresh) {
                    resolvedURL = fresh
                }
            } catch is CancellationError {
                return
            } catch {
                resolvedURL = nil
            }
            guard !Task.isCancelled,
                  self.resolveToken == currentResolveToken,
                  let latest = self.activeStream,
                  latest.cameraID == expectedCameraID else { return }
            guard let nextURL = resolvedURL else {
                self.isPlaying = false
                self.statusText = "视频流已断开"
                return
            }
            // Never mount a brand-new VLC/OpenGL player while the app is inactive or backgrounded.
            guard self.isSceneActive && UIApplication.shared.applicationState == .active else {
                self.isPlaying = false
                return
            }
            self.activeStream = ActiveStream(
                camera: latest.camera,
                cameras: latest.cameras,
                cameraID: latest.cameraID,
                cameraName: latest.cameraName,
                plantName: latest.plantName,
                unitId: latest.unitId,
                url: nextURL,
                urlFetchedAt: Date(),
                preferSoftwareDecode: self.softwareDecode,
                revision: UUID()
            )
        }
    }
}

// MARK: - 独立隔离的画中画返回监控页承载层（不触发 MainTabView 重绘）

struct FloatingCameraPIPReturnHost: View {
    @EnvironmentObject private var app: AppState
    @ObservedObject private var manager = FloatingCameraPIPManager.shared

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .fullScreenCover(item: $manager.returnTarget, onDismiss: {
                FloatingCameraPIPManager.shared.returnTarget = nil
                AppOrientationDelegate.returnToPortrait()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                    if FloatingCameraPIPManager.shared.returnTarget == nil {
                        AppOrientationDelegate.returnToPortrait()
                    }
                }
            }) { target in
                StackNavigation {
                    CameraDetail(
                        row: target.camera,
                        cameras: target.cameras,
                        plantName: target.plantName,
                        unitId: target.unitId,
                        initialStreamURL: target.initialStreamURL,
                        startInFullscreen: target.startInFullscreen,
                        onClose: {
                            FloatingCameraPIPManager.shared.returnTarget = nil
                        }
                    )
                    .environmentObject(app)
                }
            }
    }
}

// MARK: - 悬浮小窗视图（120Hz 纯 GPU 拖拽/双指缩放 + 左右吸边 + 一键全屏/回监控播放页）

struct FloatingCameraPIPOverlay: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var manager = FloatingCameraPIPManager.shared

    @State private var dockedRight = true
    @State private var verticalFraction: CGFloat = 0.16
    @State private var dragOffset: CGSize = .zero
    @State private var pinchScale: CGFloat = 1.0
    @GestureState private var isPinching = false
    @State private var isDragging = false
    @State private var showControls = true
    @State private var hideControlsTask: Task<Void, Never>?
    @State private var wasBackgrounded = false

    private func verticalPads(in geo: GeometryProxy) -> (top: CGFloat, bottom: CGFloat) {
        // GeometryReader inside FloatingCameraPIPOverlay already respects top/bottom safe areas;
        // reserve BlueHeader clearance in portrait so the PiP never snaps over navigation buttons.
        let isLandscape = geo.size.width > geo.size.height
        return isLandscape ? (12, 16) : (52, 68)
    }

    private func basePipSize(in screen: CGSize, topPad: CGFloat, bottomPad: CGFloat) -> CGSize {
        let safeW = max(160, screen.width)
        let safeH = max(160, screen.height)
        let shortSide = min(safeW, safeH)
        let maxWByWidth = max(120, floor(safeW * 0.94))
        let maxHAvail = max(72, safeH - topPad - bottomPad - 12)
        let maxWByHeight = max(120, floor(maxHAvail * 16.0 / 9.0))
        let maxW = max(120, min(maxWByWidth, maxWByHeight))
        let minW = min(maxW, max(120, floor(shortSide * 0.42)))
        let w = clamp(floor(shortSide * manager.widthFraction), min: minW, max: maxW)
        let h = max(68, floor(w * 9.0 / 16.0))
        return CGSize(width: w, height: h)
    }

    var body: some View {
        ZStack {
            if let stream = manager.activeStream {
                GeometryReader { geo in
                    if geo.size.width > 1 && geo.size.height > 1 {
                        let pads = verticalPads(in: geo)
                        let size = basePipSize(in: geo.size, topPad: pads.top, bottomPad: pads.bottom)
                        let shortSide = max(1, min(geo.size.width, geo.size.height))
                        let maxW = max(120, min(
                            max(120, floor(geo.size.width * 0.94)),
                            max(120, floor(max(72, geo.size.height - pads.top - pads.bottom - 12) * 16.0 / 9.0))
                        ))
                        let minW = min(maxW, max(120, floor(shortSide * 0.42)))
                        let minScale = max(0.45, min(1.0, minW / max(1, size.width)))
                        let maxScale = max(minScale, min(1.8, maxW / max(1, size.width)))
                        let clampedScale = clamp(pinchScale, min: minScale, max: maxScale)
                        let scaledW = size.width * clampedScale
                        let scaledH = size.height * clampedScale
                        let basePos = restPosition(in: geo.size, pipSize: size, topPad: pads.top, bottomPad: pads.bottom)
                        let livePosX = clamp(
                            basePos.x + dragOffset.width,
                            min: scaledW * 0.5 + 12,
                            max: geo.size.width - scaledW * 0.5 - 12
                        )
                        let livePosY = clamp(
                            basePos.y + dragOffset.height,
                            min: scaledH * 0.5 + pads.top,
                            max: geo.size.height - scaledH * 0.5 - pads.bottom
                        )

                        pipCard(stream: stream, pipWidth: size.width)
                            .frame(width: size.width, height: size.height)
                            // 纯 GPU 缩放（捏合过程中零 OpenGL framebuffer 重分配，满帧 120Hz 零卡顿）
                            .scaleEffect(clampedScale)
                            .gesture(
                                DragGesture(minimumDistance: 10, coordinateSpace: .named("pipOverlay"))
                                    .onChanged { value in
                                        guard !isPinching else { return }
                                        if !isDragging {
                                            isDragging = true
                                            hideControlsTask?.cancel()
                                            ProMotion120Hz.shared.boost(duration: 1.0)
                                        }
                                        dragOffset = value.translation
                                    }
                                    .onEnded { value in
                                        isDragging = false
                                        guard !isPinching else {
                                            dragOffset = .zero
                                            return
                                        }
                                        ProMotion120Hz.shared.boost(duration: 0.7)
                                        let predictedX = basePos.x + value.predictedEndTranslation.width
                                        let minY = size.height * 0.5 + pads.top
                                        let maxY = max(minY + 1, geo.size.height - size.height * 0.5 - pads.bottom)
                                        let momentumY = value.translation.height + (value.predictedEndTranslation.height - value.translation.height) * 0.35
                                        let finalY = clamp(basePos.y + momentumY, min: minY, max: maxY)
                                        let nextVFrac = clamp((finalY - minY) / (maxY - minY), min: 0, max: 1)
                                        let nextRight = predictedX >= geo.size.width * 0.5
                                        Haptics.selection()
                                        if reduceMotion {
                                            dockedRight = nextRight
                                            verticalFraction = nextVFrac
                                            dragOffset = .zero
                                        } else {
                                            withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
                                                dockedRight = nextRight
                                                verticalFraction = nextVFrac
                                                dragOffset = .zero
                                            }
                                        }
                                        scheduleControlAutoHide()
                                    }
                            )
                            .simultaneousGesture(
                                MagnificationGesture()
                                    .updating($isPinching) { _, state, _ in
                                        state = true
                                    }
                                    .onChanged { value in
                                        ProMotion120Hz.shared.boost(duration: 0.8)
                                        if dragOffset != .zero { dragOffset = .zero }
                                        pinchScale = value
                                    }
                                    .onEnded { value in
                                        let effectiveScale = clamp(value, min: minScale, max: maxScale)
                                        let next = manager.clampWidthFraction(manager.widthFraction * effectiveScale)
                                        Haptics.selection()
                                        // Commit exact pixel-matched frame & reset scale in one non-animated transaction
                                        // so UIViewRepresentable never suffers a double-spring pop on finger lift!
                                        var tx = Transaction()
                                        tx.disablesAnimations = true
                                        withTransaction(tx) {
                                            manager.widthFraction = next
                                            pinchScale = 1.0
                                            dragOffset = .zero
                                        }
                                        scheduleControlAutoHide()
                                    }
                            )
                            .position(x: livePosX, y: livePosY)
                    } else {
                        Color.clear
                    }
                }
                .coordinateSpace(name: "pipOverlay")
                .ignoresSafeArea(.keyboard)
                .transition(.scale(scale: 0.88).combined(with: .opacity))
                .onAppear {
                    showControls = true
                    dragOffset = .zero
                    pinchScale = 1.0
                    isDragging = false
                    wasBackgrounded = (scenePhase == .background)
                    scheduleControlAutoHide()
                }
                .onDisappear {
                    hideControlsTask?.cancel()
                    dragOffset = .zero
                    pinchScale = 1.0
                    isDragging = false
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                    wasBackgrounded = true
                    manager.handleSceneDeactivated(enteredBackground: true)
                }
                .onChange(of: scenePhase) { phase in
                    if phase != .active {
                        isDragging = false
                        dragOffset = .zero
                        pinchScale = 1.0
                    }
                    if phase == .background {
                        wasBackgrounded = true
                        manager.handleSceneDeactivated(enteredBackground: true)
                    } else if phase == .inactive {
                        manager.handleSceneDeactivated(enteredBackground: false)
                    } else if phase == .active {
                        let returningFromBg = wasBackgrounded
                        wasBackgrounded = false
                        manager.handleSceneActivated(wasBackgrounded: returningFromBg)
                    }
                }
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86), value: manager.activeStream != nil)
        .onChange(of: manager.activeStream?.revision) { rev in
            guard rev != nil else { return }
            showControls = true
            scheduleControlAutoHide()
        }
    }

    private func pipCard(stream: FloatingCameraPIPManager.ActiveStream, pipWidth: CGFloat) -> some View {
        let compact = pipWidth < 196
        let btnSize: CGFloat = compact ? 26 : 30
        let hitSize: CGFloat = compact ? 36 : 44
        let cornerRadius: CGFloat = {
            if AppDesignSystem.usesLiquidGlass { return 18 }
            return 16
        }()
        let expectedRevision = stream.revision
        return ZStack {
            // 独立阴影底板，避免 CoreAnimation 对实时 OpenGL 图层每帧做离屏阴影合成（根治掉帧）
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(Color.black)
                .shadow(color: Color.black.opacity(0.42), radius: 14, x: 0, y: 6)

            ZStack {
                Color.black

                if let streamURL = stream.url {
                    FloatingPIPVLCView(
                        url: streamURL,
                        revision: stream.revision,
                        isActive: !wasBackgrounded && !manager.isResolvingURL,
                        isPausedForBackground: wasBackgrounded,
                        softwareDecode: manager.softwareDecode,
                        hasTriedFallback: manager.hasTriedDecodeFallbackForCurrentStream,
                        muted: manager.isMuted || scenePhase != .active,
                        onStateChange: { playing, text in
                            guard manager.activeStream?.revision == expectedRevision else { return }
                            if manager.isPlaying != playing { manager.isPlaying = playing }
                            if manager.statusText != text { manager.statusText = text }
                        },
                        onRequestDecodeFallback: {
                            manager.requestDecodeFallback(for: expectedRevision)
                        },
                        onRequestMidStreamReconnect: {
                            manager.requestMidStreamReconnect(for: expectedRevision)
                        },
                        onPlaybackStable: {
                            manager.markPlaybackStable(for: expectedRevision)
                        }
                    )
                }

                // 顶部栏 + 中段加载/重连槽位 + 底部控制栏（小尺寸下绝不与顶栏撞车）
                VStack(spacing: 0) {
                    AdaptiveGlassContainer(spacing: 4) {
                        HStack(spacing: 4) {
                            Button {
                                manager.openPlayer(fullscreen: false)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: manager.isPlaying ? "dot.radiowaves.left.and.right" : (wasBackgrounded ? "pause.circle.fill" : "clock.fill"))
                                        .font(.system(size: 8.5, weight: .bold))
                                        .foregroundStyle(manager.isPlaying ? Color(hex: 0x34D399) : Color(hex: 0xFBBF24))
                                    Text(stream.cameraName)
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(.white.opacity(showControls ? 1.0 : 0.78))
                                        .lineLimit(1)
                                }
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("返回监控播放页，\(stream.cameraName)")

                            Spacer(minLength: 2)

                            if showControls {
                                Button {
                                    manager.openPlayer(fullscreen: false)
                                } label: {
                                    Image(systemName: "pip.exit")
                                        .font(.system(size: compact ? 9.5 : 10, weight: .bold))
                                        .foregroundStyle(.white)
                                        .frame(width: btnSize, height: btnSize)
                                        .liquidGlassMedia(
                                            in: Circle(),
                                            tint: Color.black.opacity(0.28),
                                            interactive: true,
                                            fallbackFill: Color.black.opacity(0.58)
                                        )
                                        .frame(width: hitSize, height: hitSize)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.90))
                                .accessibilityLabel("回到监控播放页")
                            }

                            Button {
                                Haptics.selection()
                                manager.dismiss()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: compact ? 9.5 : 10, weight: .bold))
                                    .foregroundStyle(.white)
                                    .frame(width: btnSize, height: btnSize)
                                    .liquidGlassMedia(
                                        in: Circle(),
                                        tint: Color.black.opacity(0.28),
                                        interactive: true,
                                        fallbackFill: Color.black.opacity(0.58)
                                    )
                                    .frame(width: hitSize, height: hitSize)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.90))
                            .accessibilityLabel("关闭悬浮窗")
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.top, 2)
                    .padding(.bottom, 3)
                    .background(
                        LinearGradient(colors: [Color.black.opacity(showControls ? 0.68 : 0.36), .clear], startPoint: .top, endPoint: .bottom)
                    )

                    Spacer(minLength: 0)

                    if !manager.isPlaying {
                        if manager.statusText == "视频流已断开" {
                            Button {
                                Haptics.selection()
                                manager.reconnectActiveStream()
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.system(size: 10.5, weight: .bold))
                                    Text(compact ? "重连" : "已断开 · 点击重连")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .lineLimit(1)
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .liquidGlassMedia(
                                    in: Capsule(),
                                    tint: Color.black.opacity(0.42),
                                    interactive: true,
                                    fallbackFill: Color.black.opacity(0.72)
                                )
                            }
                            .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
                        } else {
                            HStack(spacing: 5) {
                                ProgressView().tint(.white).scaleEffect(compact ? 0.68 : 0.78)
                                Text(manager.statusText)
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.92))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, compact ? 4 : 6)
                            .liquidGlassMedia(
                                in: Capsule(),
                                tint: Color.black.opacity(0.36),
                                interactive: false,
                                fallbackFill: Color.black.opacity(0.64)
                            )
                            .allowsHitTesting(false)
                        }
                    }

                    Spacer(minLength: 0)

                    if manager.isPlaying {
                        AdaptiveGlassContainer(spacing: 4) {
                            HStack(spacing: compact ? 3 : 4) {
                                if showControls {
                                    Button {
                                        Haptics.selection()
                                        manager.isMuted.toggle()
                                        CameraUserPreferences.isMuted = manager.isMuted
                                        scheduleControlAutoHide()
                                    } label: {
                                        Image(systemName: manager.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                                            .font(.system(size: compact ? 9.5 : 10.5, weight: .semibold))
                                            .foregroundStyle(.white)
                                            .frame(width: btnSize, height: btnSize)
                                            .liquidGlassMedia(
                                                in: Circle(),
                                                tint: Color.black.opacity(0.28),
                                                interactive: true,
                                                fallbackFill: Color.black.opacity(0.58)
                                            )
                                            .frame(width: hitSize, height: hitSize)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.90))
                                    .accessibilityLabel(manager.isMuted ? "取消静音" : "静音")

                                    Button {
                                        Haptics.selection()
                                        var tx = Transaction()
                                        tx.disablesAnimations = true
                                        withTransaction(tx) {
                                            manager.cycleSizePreset()
                                        }
                                        scheduleControlAutoHide()
                                    } label: {
                                        HStack(spacing: 3) {
                                            Image(systemName: "rectangle.arrowtriangle.2.outward")
                                                .font(.system(size: 9.5, weight: .bold))
                                            if !compact {
                                                Text(manager.sizePresetLabel)
                                                    .font(.system(size: 10, weight: .semibold))
                                            }
                                        }
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, compact ? 6 : 9)
                                        .frame(height: btnSize)
                                        .liquidGlassMedia(
                                            in: Capsule(),
                                            tint: Color.black.opacity(0.28),
                                            interactive: true,
                                            fallbackFill: Color.black.opacity(0.58)
                                        )
                                        .frame(minHeight: hitSize)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.92))
                                    .accessibilityLabel("切换小中大尺寸")
                                }

                                Spacer(minLength: 2)

                                // 常驻右下角「全屏」液态玻璃按钮：点击直接跳到监控播放页并进入横屏拉伸全屏
                                let showFullText = showControls && !compact
                                Button {
                                    manager.openPlayer(fullscreen: true)
                                } label: {
                                    HStack(spacing: 3) {
                                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                                            .font(.system(size: 9.5, weight: .bold))
                                        if showFullText {
                                            Text("全屏")
                                                .font(.system(size: 10, weight: .semibold))
                                        }
                                    }
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, showFullText ? 9 : 0)
                                    .frame(minWidth: btnSize, minHeight: btnSize)
                                    .liquidGlassMedia(
                                        in: Capsule(),
                                        tint: showControls ? Color.white.opacity(0.22) : Color.black.opacity(0.26),
                                        interactive: true,
                                        fallbackFill: Color.black.opacity(showControls ? 0.65 : 0.42)
                                    )
                                    .frame(minWidth: hitSize, minHeight: hitSize)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.90))
                                .accessibilityLabel("全屏查看监控")
                            }
                        }
                        .padding(.horizontal, 6)
                        .padding(.top, 2)
                        .padding(.bottom, 3)
                        .background(
                            LinearGradient(colors: [.clear, Color.black.opacity(showControls ? 0.68 : 0.0)], startPoint: .top, endPoint: .bottom)
                        )
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [Color.white.opacity(0.28), Color.white.opacity(0.08)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.75
                    )
            )
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
                    showControls.toggle()
                }
                if showControls { scheduleControlAutoHide() }
            }
        }
        .environment(\.colorScheme, .dark)
    }

    private func scheduleControlAutoHide() {
        hideControlsTask?.cancel()
        guard !UIAccessibility.isVoiceOverRunning else { return }
        hideControlsTask = Task {
            try? await Task.sleep(nanoseconds: 4_200_000_000)
            guard !Task.isCancelled, !UIAccessibility.isVoiceOverRunning else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { showControls = false }
        }
    }

    private func restPosition(in size: CGSize, pipSize: CGSize, topPad: CGFloat, bottomPad: CGFloat) -> CGPoint {
        let halfW = pipSize.width * 0.5
        let halfH = pipSize.height * 0.5
        let padX: CGFloat = 12
        let minY = halfH + topPad
        let maxY = max(minY, size.height - halfH - bottomPad)
        let y = minY + (maxY - minY) * clamp(verticalFraction, min: 0, max: 1)
        let centerWide = pipSize.width >= size.width * 0.80
        let x: CGFloat
        if centerWide {
            x = size.width * 0.5
        } else {
            x = dockedRight ? (size.width - halfW - padX) : (halfW + padX)
        }
        return CGPoint(x: x, y: y)
    }

    private func clamp(_ value: CGFloat, min lo: CGFloat, max hi: CGFloat) -> CGFloat {
        guard lo <= hi else { return (lo + hi) * 0.5 }
        return Swift.min(Swift.max(value, lo), hi)
    }
}

// MARK: - 悬浮窗专用轻量 VLC 播放器（零音频锁风暴 + 全满屏拉伸 + 流畅解码参数 + 后台零死锁异步 teardown）

private struct FloatingPIPVLCView: UIViewRepresentable {
    let url: URL
    let revision: UUID
    let isActive: Bool
    var isPausedForBackground: Bool = false
    let softwareDecode: Bool
    let hasTriedFallback: Bool
    let muted: Bool
    let onStateChange: @MainActor (Bool, String) -> Void
    let onRequestDecodeFallback: @MainActor () -> Void
    let onRequestMidStreamReconnect: @MainActor () -> Void
    let onPlaybackStable: @MainActor () -> Void

    fileprivate final class PIPVideoHostView: UIView {
        weak var renderView: UIView?
        private var lastBoundsSize: CGSize = .zero
        var videoSize: CGSize = CGSize(width: 16, height: 9) {
            didSet {
                if oldValue != videoSize { applyLayout() }
            }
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
            let fit = VLCVideoAspectHelper.fitSize(videoSize: videoSize, inside: bounds.size)
            let stretch = VLCVideoAspectHelper.stretchTransform(fitSize: fit, containerSize: bounds.size, fillScreen: true)
            let apply = {
                rv.clipsToBounds = true
                rv.bounds = CGRect(origin: .zero, size: fit)
                rv.center = CGPoint(x: self.bounds.midX, y: self.bounds.midY)
                rv.transform = stretch
                for glView in rv.subviews {
                    glView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                    glView.contentMode = .scaleAspectFit
                    glView.layer.contentsGravity = .resizeAspect
                    glView.frame = rv.bounds
                }
            }
            if UIView.inheritedAnimationDuration > 0 {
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

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onStateChange: onStateChange,
            onRequestDecodeFallback: onRequestDecodeFallback,
            onRequestMidStreamReconnect: onRequestMidStreamReconnect,
            onPlaybackStable: onPlaybackStable
        )
    }

    func makeUIView(context: Context) -> UIView {
        let container = PIPVideoHostView()
        container.backgroundColor = .black
        container.clipsToBounds = true
        context.coordinator.attach(to: container)
        context.coordinator.configure(url: url, revision: revision, isActive: isActive, isPausedForBackground: isPausedForBackground, softwareDecode: softwareDecode, hasTriedFallback: hasTriedFallback, muted: muted)
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onStateChange = onStateChange
        context.coordinator.onRequestDecodeFallback = onRequestDecodeFallback
        context.coordinator.onRequestMidStreamReconnect = onRequestMidStreamReconnect
        context.coordinator.onPlaybackStable = onPlaybackStable
        context.coordinator.configure(url: url, revision: revision, isActive: isActive, isPausedForBackground: isPausedForBackground, softwareDecode: softwareDecode, hasTriedFallback: hasTriedFallback, muted: muted)
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.teardown()
    }

    @MainActor
    final class Coordinator: NSObject, VLCMediaPlayerDelegate {
        private static let setupQueue = DispatchQueue(label: "com.patrol.checkin.pip.vlc.setup", qos: .userInitiated)
        private static let stopQueue = DispatchQueue(label: "com.patrol.checkin.pip.vlc.stop", qos: .utility, attributes: .concurrent)

        private final class StopFlag: @unchecked Sendable {
            let lock = NSLock()
            var cancelled = false
            var desiredMuted: Bool
            init(muted: Bool) { self.desiredMuted = muted }
            func markCancelled() { lock.lock(); cancelled = true; lock.unlock() }
            var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
            func setMuted(_ m: Bool) { lock.lock(); desiredMuted = m; lock.unlock() }
            var muted: Bool { lock.lock(); defer { lock.unlock() }; return desiredMuted }
        }

        var onStateChange: @MainActor (Bool, String) -> Void
        var onRequestDecodeFallback: @MainActor () -> Void
        var onRequestMidStreamReconnect: @MainActor () -> Void
        var onPlaybackStable: @MainActor () -> Void

        private let registrationToken = UUID()
        private weak var containerView: PIPVideoHostView?
        private var activeRenderView: UIView?
        private var player: VLCMediaPlayer?
        private var activeMedia: VLCMedia?
        private var activeQueue: DispatchQueue?
        private var pollWork: DispatchWorkItem?
        private var currentURL: URL?
        private var currentRevision: UUID?
        private var currentActive = false
        private var currentSoftware = true
        private var currentMuted: Bool = true
        private var didFallback = false
        private var stopFlag = StopFlag(muted: true)
        private var hasReceivedPicture = false
        private var firstBytesReceivedAt: Date?
        private var receivedBytes = 0
        private var stableTicks = 0
        private var lastWatchdogFrames = 0
        private var lastWatchdogDisplayed = 0
        private var lastWatchdogBytes = 0
        private var stallTicks = 0
        private var fallbackTimer: DispatchWorkItem?

        init(
            onStateChange: @escaping @MainActor (Bool, String) -> Void,
            onRequestDecodeFallback: @escaping @MainActor () -> Void,
            onRequestMidStreamReconnect: @escaping @MainActor () -> Void,
            onPlaybackStable: @escaping @MainActor () -> Void
        ) {
            self.onStateChange = onStateChange
            self.onRequestDecodeFallback = onRequestDecodeFallback
            self.onRequestMidStreamReconnect = onRequestMidStreamReconnect
            self.onPlaybackStable = onPlaybackStable
        }

        private func notifyStateAsync(_ playing: Bool, _ text: String) {
            DispatchQueue.main.async { [weak self] in
                self?.onStateChange(playing, text)
            }
        }

        func attach(to view: PIPVideoHostView) {
            containerView = view
            FloatingCameraPIPManager.shared.registerStopHandler(token: registrationToken) { [weak self] in
                self?.teardownPlayerOnly()
            }
        }

        func configure(url: URL, revision: UUID, isActive: Bool, isPausedForBackground: Bool, softwareDecode: Bool, hasTriedFallback: Bool, muted: Bool) {
            if !isActive {
                currentMuted = muted
                stopFlag.setMuted(muted)
                if currentActive || player != nil {
                    currentActive = false
                    teardownPlayerOnly()
                }
                if isPausedForBackground {
                    notifyStateAsync(false, "已暂停")
                }
                return
            }
            if currentActive && currentURL == url && currentRevision == revision && currentSoftware == softwareDecode {
                // Always track mute even while player is still constructing on setupQueue!
                if currentMuted != muted {
                    currentMuted = muted
                    stopFlag.setMuted(muted)
                    if let player, let queue = activeQueue {
                        let flag = stopFlag
                        queue.async {
                            guard !flag.isCancelled else { return }
                            player.audio?.isMuted = flag.muted
                        }
                    }
                }
                return
            }
            didFallback = hasTriedFallback
            currentActive = true
            start(url: url, revision: revision, softwareDecode: softwareDecode, muted: muted)
        }

        private func start(url: URL, revision: UUID, softwareDecode: Bool, muted: Bool) {
            teardownPlayerOnly()
            guard let host = containerView else { return }
            currentURL = url
            currentRevision = revision
            currentSoftware = softwareDecode
            currentMuted = muted
            hasReceivedPicture = false
            firstBytesReceivedAt = nil
            receivedBytes = 0
            stableTicks = 0
            lastWatchdogFrames = 0
            lastWatchdogDisplayed = 0
            lastWatchdogBytes = 0
            stallTicks = 0

            let renderView = VLCVideoAspectHelper.VideoRenderContainerView(frame: host.bounds)
            renderView.backgroundColor = .black
            renderView.isUserInteractionEnabled = false
            host.addSubview(renderView)
            host.renderView = renderView
            host.videoSize = CGSize(width: 16, height: 9)
            host.applyLayout()
            activeRenderView = renderView

            let flag = StopFlag(muted: muted)
            stopFlag = flag
            // 每次起播分配独立串行队列，避免阻塞中的旧 player.stop() 拖死新连接的 play() 与统计轮询
            let queue = DispatchQueue(label: "com.patrol.checkin.pip.vlc.\(revision.uuidString.prefix(8))", qos: .userInitiated)
            activeQueue = queue

            notifyStateAsync(false, softwareDecode ? "连接中…" : "硬解连接中…")

            Self.setupQueue.async { [weak self] in
                guard !flag.isCancelled else { return }
                let p = VLCMediaPlayer()
                let media = VLCMedia(url: url)
                media.addOption(":rtsp-tcp")
                media.addOption(":no-rtsp-mcast")
                media.addOption(":network-caching=220")
                media.addOption(":rtsp-frame-buffer-size=1000000")
                media.addOption(":avcodec-fast")
                media.addOption(":drop-late-frames")
                media.addOption(":clock-jitter=500")
                if softwareDecode {
                    media.addOption(":no-videotoolbox")
                    media.addOption(":avcodec-hw=none")
                    media.addOption(":avcodec-threads=2")
                    media.addOption(":avcodec-skiploopfilter=1")
                }
                Task { @MainActor [weak self] in
                    guard let self, self.currentRevision == revision, !flag.isCancelled else {
                        NotificationCenter.default.removeObserver(p)
                        queue.async { withExtendedLifetime((p, media)) {} }
                        return
                    }
                    self.player = p
                    self.activeMedia = media
                    p.drawable = renderView
                    p.media = media
                    p.delegate = self
                    queue.async {
                        guard !flag.isCancelled else { return }
                        let desiredMuted = flag.muted
                        p.videoCropGeometry = nil
                        p.scaleFactor = 0
                        p.videoAspectRatio = nil
                        p.audio?.isMuted = desiredMuted
                        p.play()
                        p.audio?.isMuted = flag.muted
                    }
                    self.scheduleReadyPoll(player: p, media: media, queue: queue, flag: flag, revision: revision)
                }
            }

            if !didFallback {
                let timer = DispatchWorkItem { @MainActor [weak self] in
                    guard let self, self.currentRevision == revision, !flag.isCancelled, !self.hasReceivedPicture, !self.didFallback else { return }
                    if self.receivedBytes > 0 {
                        self.didFallback = true
                        self.teardownPlayerOnly()
                        self.onRequestDecodeFallback()
                    } else {
                        self.teardownPlayerOnly()
                        self.onStateChange(false, "视频流已断开")
                    }
                }
                fallbackTimer = timer
                DispatchQueue.main.asyncAfter(deadline: .now() + 6.5, execute: timer)
            } else {
                let timer = DispatchWorkItem { @MainActor [weak self] in
                    guard let self, self.currentRevision == revision, !flag.isCancelled, !self.hasReceivedPicture else { return }
                    self.teardownPlayerOnly()
                    self.onStateChange(false, "视频流已断开")
                }
                fallbackTimer = timer
                DispatchQueue.main.asyncAfter(deadline: .now() + 9.0, execute: timer)
            }
        }

        private func scheduleReadyPoll(player: VLCMediaPlayer,
                                       media: VLCMedia,
                                       queue: DispatchQueue,
                                       flag: StopFlag,
                                       revision: UUID) {
            pollWork?.cancel()
            let interval: DispatchTimeInterval = hasReceivedPicture ? .milliseconds(2500) : .milliseconds(120)
            let work = DispatchWorkItem { [weak self] in
                guard !flag.isCancelled else { return }
                let desiredMuted = flag.muted
                if let audio = player.audio, audio.isMuted != desiredMuted {
                    audio.isMuted = desiredMuted
                }
                let stats = media.statistics
                let displayedCount = Int(stats.displayedPictures)
                let displayed = displayedCount > 0
                let decoded = Int(stats.decodedVideo)
                let received = max(Int(stats.readBytes), Int(stats.demuxReadBytes))
                let hasVideoOut = player.hasVideoOut
                let videoSize = hasVideoOut ? player.videoSize : .zero
                Task { @MainActor [weak self] in
                    guard let self, self.currentRevision == revision, !flag.isCancelled else { return }
                    if videoSize.width > 1 && videoSize.height > 1 {
                        self.containerView?.videoSize = videoSize
                    }
                    // 硬解模式必须真实出图（displayedPictures > 0），严禁 VideoToolbox 黑屏假就绪绕过软解回退
                    let ready = displayed || (self.currentSoftware && hasVideoOut && videoSize.width > 0 && videoSize.height > 0 && decoded > 0)
                    if !self.hasReceivedPicture {
                        self.receivedBytes = max(self.receivedBytes, received)
                        let now = Date()
                        if self.receivedBytes >= 65_536 && self.firstBytesReceivedAt == nil {
                            self.firstBytesReceivedAt = now
                        }
                        if ready {
                            self.lastWatchdogFrames = decoded
                            self.lastWatchdogDisplayed = displayedCount
                            self.lastWatchdogBytes = received
                            self.stallTicks = 0
                            self.stableTicks = 0
                            self.markPictureReady()
                        } else if !self.didFallback,
                                  let firstAt = self.firstBytesReceivedAt,
                                  !displayed,
                                  now.timeIntervalSince(firstAt) >= 3.0 {
                            self.didFallback = true
                            self.teardownPlayerOnly()
                            self.onRequestDecodeFallback()
                            return
                        }
                        self.scheduleReadyPoll(player: player, media: media, queue: queue, flag: flag, revision: revision)
                    } else {
                        // Mid-playback stall watchdog (~10s with zero new rendered frames & zero new bytes -> 1 auto-reconnect)
                        let progressed: Bool = self.currentSoftware
                            ? ((decoded > self.lastWatchdogFrames) || (received > self.lastWatchdogBytes))
                            : (displayedCount > self.lastWatchdogDisplayed)
                        if progressed {
                            self.lastWatchdogFrames = decoded
                            self.lastWatchdogDisplayed = displayedCount
                            self.lastWatchdogBytes = received
                            self.stallTicks = 0
                            self.stableTicks += 1
                            if self.stableTicks == 6 {
                                self.onPlaybackStable()
                            }
                            self.scheduleReadyPoll(player: player, media: media, queue: queue, flag: flag, revision: revision)
                        } else {
                            self.stallTicks += 1
                            if self.stallTicks >= 4 {
                                self.teardownPlayerOnly()
                                self.onRequestMidStreamReconnect()
                            } else {
                                self.scheduleReadyPoll(player: player, media: media, queue: queue, flag: flag, revision: revision)
                            }
                        }
                    }
                }
            }
            pollWork = work
            queue.asyncAfter(deadline: .now() + interval, execute: work)
        }

        nonisolated func mediaPlayerStateChanged(_ aNotification: Notification) {
            guard let changed = aNotification.object as? VLCMediaPlayer else { return }
            let pid = ObjectIdentifier(changed)
            // Never read `changed.state` synchronously on main thread before verifying active ownership,
            // preventing libvlc AB-BA mutex deadlocks during teardown!
            Task { @MainActor [weak self] in
                guard let self, let p = self.player, ObjectIdentifier(p) == pid,
                      let queue = self.activeQueue, !self.stopFlag.isCancelled else { return }
                let flag = self.stopFlag
                let revision = self.currentRevision
                queue.async { [weak self] in
                    guard !flag.isCancelled else { return }
                    let state = p.state
                    if state == .esAdded || state == .playing {
                        p.audio?.isMuted = flag.muted
                        return
                    }
                    guard state == .error || state == .ended || state == .stopped else { return }
                    Task { @MainActor [weak self] in
                        guard let self, self.currentRevision == revision, !flag.isCancelled else { return }
                        if !self.hasReceivedPicture && !self.didFallback && self.receivedBytes > 0 {
                            self.didFallback = true
                            self.teardownPlayerOnly()
                            self.onRequestDecodeFallback()
                        } else if self.hasReceivedPicture {
                            self.teardownPlayerOnly()
                            self.onRequestMidStreamReconnect()
                        } else {
                            self.teardownPlayerOnly()
                            self.onStateChange(false, "视频流已断开")
                        }
                    }
                }
            }
        }

        private func markPictureReady() {
            guard !hasReceivedPicture else { return }
            hasReceivedPicture = true
            fallbackTimer?.cancel()
            fallbackTimer = nil
            let flag = stopFlag
            if let player, let queue = activeQueue {
                queue.async {
                    guard !flag.isCancelled else { return }
                    player.audio?.isMuted = flag.muted
                }
            }
            containerView?.applyLayout()
            onStateChange(true, "实时播放")
        }

        private static func removeObserversRecursively(from view: UIView) {
            NotificationCenter.default.removeObserver(view)
            for sub in view.subviews { removeObserversRecursively(from: sub) }
        }

        private func teardownPlayerOnly() {
            stopFlag.markCancelled()
            currentActive = false
            pollWork?.cancel()
            pollWork = nil
            fallbackTimer?.cancel()
            fallbackTimer = nil
            let old = player
            let oldMedia = activeMedia
            let oldView = activeRenderView
            let queue = activeQueue ?? Self.stopQueue
            player = nil
            activeMedia = nil
            activeQueue = nil
            activeRenderView = nil
            if let oldView, containerView?.renderView === oldView {
                containerView?.renderView = nil
            }
            if let oldView {
                oldView.isHidden = true
            }
            if let old {
                let bgGuard = CameraBackgroundTaskGuard(name: "PatrolPIPStopVLC")
                // Keep VLCOpenGLES2VideoView observers intact until `stop()` finishes so background GL
                // pause notifications remain active, then clear `drawable` & detach on MainActor.
                queue.async {
                    old.delegate = nil
                    NotificationCenter.default.removeObserver(old)
                    old.audio?.isMuted = true
                    old.stop()
                    old.media = nil
                    withExtendedLifetime(oldMedia) {}
                    DispatchQueue.main.async {
                        old.drawable = nil
                        if let oldView {
                            Self.removeObserversRecursively(from: oldView)
                            oldView.removeFromSuperview()
                        }
                        withExtendedLifetime(old) {}
                        bgGuard.end()
                    }
                }
            } else if let oldView {
                Self.removeObserversRecursively(from: oldView)
                oldView.removeFromSuperview()
            }
        }

        func teardown() {
            teardownPlayerOnly()
            containerView = nil
            FloatingCameraPIPManager.shared.unregisterStopHandler(token: registrationToken)
        }
    }
}
