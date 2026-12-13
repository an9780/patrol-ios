import MobileVLCKit
import SwiftUI
import UIKit

// MARK: - 通用 VLC 拉伸全屏 / 原比例辅助（彻底修复单路全屏、四分屏、悬浮窗黑边无法拉伸问题）

enum VLCVideoAspectHelper {
    /// Returns the VLC `videoAspectRatio` string (`"W:H"`) when stretch-to-fill is active, or `nil` for native aspect.
    static func ratioString(fillScreen: Bool, containerSize: CGSize) -> String? {
        guard fillScreen, containerSize.width > 2, containerSize.height > 2 else { return nil }
        let w = max(1, Int(round(containerSize.width)))
        let h = max(1, Int(round(containerSize.height)))
        return "\(w):\(h)"
    }

    /// Applies stretch-to-fill or native aspect ratio directly to libvlc's OpenGL/Metal vout.
    /// Must be invoked on the player's dedicated queue while not stopped.
    static func apply(on player: VLCMediaPlayer, fillScreen: Bool, containerSize: CGSize) {
        player.videoCropGeometry = nil
        player.scaleFactor = 0
        if let ratio = ratioString(fillScreen: fillScreen, containerSize: containerSize) {
            ratio.withCString { cstr in
                player.videoAspectRatio = UnsafeMutablePointer<CChar>(mutating: cstr)
            }
        } else {
            player.videoAspectRatio = nil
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
        let url: URL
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

    @Published var activeStream: ActiveStream? = nil
    @Published var returnTarget: ReturnTarget? = nil
    @Published var isMuted: Bool = true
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
    @Published var statusText: String = "连接中…"
    @Published var softwareDecode: Bool = true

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

    private init() {}

    func present(camera: GenericRow,
                 cameras: [GenericRow],
                 plantName: String,
                 unitId: String,
                 url: URL,
                 preferSoftwareDecode: Bool) {
        reconnectTask?.cancel()
        reconnectTask = nil
        let code = Net.str(camera.raw, "cameraIndexCode")
        isMuted = true
        isPlaying = false
        softwareDecode = preferSoftwareDecode
        statusText = "正在接入…"
        activeStream = ActiveStream(
            camera: camera,
            cameras: cameras.isEmpty ? [camera] : cameras,
            cameraID: code.isEmpty ? camera.id : code,
            cameraName: camera.title,
            plantName: plantName,
            unitId: unitId,
            url: url,
            urlFetchedAt: Date(),
            preferSoftwareDecode: preferSoftwareDecode,
            revision: UUID()
        )
        Haptics.light()
    }

    /// 退出悬浮小窗并直接跳回完整监控播放页（支持直达横屏全屏或竖屏详情）
    func openPlayer(fullscreen: Bool) {
        guard let stream = activeStream else { return }
        Haptics.light()
        ProMotion120Hz.shared.boost(duration: 0.9)
        let freshURL: URL? = Date().timeIntervalSince(stream.urlFetchedAt) < 20 ? stream.url : nil
        let target = ReturnTarget(
            camera: stream.camera,
            cameras: stream.cameras,
            plantName: stream.plantName,
            unitId: stream.unitId,
            initialStreamURL: freshURL,
            startInFullscreen: fullscreen
        )
        // 先关闭小窗释放 RTSP 并发通道，再平滑弹出完整播放页
        dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
            self?.returnTarget = target
        }
    }

    func dismiss() {
        reconnectTask?.cancel()
        reconnectTask = nil
        activeStream = nil
        isPlaying = false
        statusText = ""
    }

    func handleForegroundResume() {
        guard let cur = activeStream else { return }
        if Date().timeIntervalSince(cur.urlFetchedAt) > 20 {
            reconnectActiveStream()
        }
    }

    func reconnectActiveStream() {
        guard let cur = activeStream else { return }
        reconnectTask?.cancel()
        isPlaying = false
        statusText = "正在重连…"
        let code = Net.str(cur.camera.raw, "cameraIndexCode").trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = CameraStreamAddress.parse(Net.str(cur.camera.raw, "url")) ?? cur.url
        let expectedCameraID = cur.cameraID

        guard !code.isEmpty else {
            activeStream = ActiveStream(
                camera: cur.camera,
                cameras: cur.cameras,
                cameraID: cur.cameraID,
                cameraName: cur.cameraName,
                plantName: cur.plantName,
                unitId: cur.unitId,
                url: cur.url,
                urlFetchedAt: Date(),
                preferSoftwareDecode: cur.preferSoftwareDecode,
                revision: UUID()
            )
            return
        }

        reconnectTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var resolvedURL = cur.url
            do {
                let response = try await Net.shared.queryJSON(
                    "SIPAIIS_Visual/work/camera/getCameraPreview.do",
                    ["indexCode": code, "type": "hikvision", "previewType": "rtsp"]
                )
                try Task.checkCancellation()
                let fresh = try CameraStreamAddress.fromResponse(response, liveFallback: fallback)
                if CameraStreamAddress.isRTSP(fresh) {
                    resolvedURL = fresh
                }
            } catch is CancellationError {
                return
            } catch {
                // Keep previous URL as fallback if transient network error occurred
            }
            guard !Task.isCancelled, let latest = self.activeStream, latest.cameraID == expectedCameraID else { return }
            self.activeStream = ActiveStream(
                camera: latest.camera,
                cameras: latest.cameras,
                cameraID: latest.cameraID,
                cameraName: latest.cameraName,
                plantName: latest.plantName,
                unitId: latest.unitId,
                url: resolvedURL,
                urlFetchedAt: Date(),
                preferSoftwareDecode: latest.preferSoftwareDecode,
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
            .fullScreenCover(item: $manager.returnTarget) { target in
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
    @ObservedObject private var manager = FloatingCameraPIPManager.shared

    @State private var dockedRight = true
    @State private var verticalFraction: CGFloat = 0.16
    @State private var dragOffset: CGSize = .zero
    @State private var pinchScale: CGFloat = 1.0
    @State private var isDragging = false
    @State private var showControls = true
    @State private var hideControlsTask: Task<Void, Never>?
    @State private var wasBackgrounded = false

    private func basePipSize(in screen: CGSize) -> CGSize {
        let minW = max(158, floor(screen.width * 0.42))
        let maxW = max(minW, floor(screen.width * 0.94))
        let w = clamp(floor(screen.width * manager.widthFraction), min: minW, max: maxW)
        let h = floor(w * 9.0 / 16.0)
        return CGSize(width: w, height: h)
    }

    var body: some View {
        ZStack {
            if let stream = manager.activeStream {
                GeometryReader { geo in
                    let size = basePipSize(in: geo.size)
                    let minScale = max(0.65, 158 / max(1, size.width))
                    let maxScale = min(1.65, max(1.0, (geo.size.width - 16) / max(1, size.width)))
                    let clampedScale = clamp(pinchScale, min: minScale, max: maxScale)
                    let scaledW = size.width * clampedScale
                    let scaledH = size.height * clampedScale
                    let basePos = restPosition(in: geo.size, pipSize: size)
                    let livePosX = clamp(
                        basePos.x + dragOffset.width,
                        min: scaledW * 0.5 + 8,
                        max: geo.size.width - scaledW * 0.5 - 8
                    )
                    let livePosY = clamp(
                        basePos.y + dragOffset.height,
                        min: scaledH * 0.5 + 54,
                        max: geo.size.height - scaledH * 0.5 - 98
                    )

                    pipCard(stream: stream)
                        .frame(width: size.width, height: size.height)
                        // 纯 GPU 缩放（捏合过程中零 OpenGL framebuffer 重分配，满帧 120Hz 零卡顿）
                        .scaleEffect(clampedScale)
                        .position(x: livePosX, y: livePosY)
                        .gesture(
                            DragGesture(minimumDistance: 5)
                                .onChanged { value in
                                    if !isDragging {
                                        isDragging = true
                                        ProMotion120Hz.shared.boost(duration: 1.0)
                                    }
                                    dragOffset = value.translation
                                }
                                .onEnded { value in
                                    isDragging = false
                                    ProMotion120Hz.shared.boost(duration: 0.7)
                                    let predictedX = basePos.x + value.predictedEndTranslation.width
                                    let finalY = clamp(
                                        basePos.y + value.translation.height,
                                        min: size.height * 0.5 + 54,
                                        max: geo.size.height - size.height * 0.5 - 98
                                    )
                                    let minY = size.height * 0.5 + 56
                                    let maxY = max(minY + 1, geo.size.height - size.height * 0.5 - 100)
                                    let nextVFrac = clamp((finalY - minY) / (maxY - minY), min: 0, max: 1)
                                    let nextRight = predictedX >= geo.size.width * 0.5
                                    Haptics.selection()
                                    withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
                                        dockedRight = nextRight
                                        verticalFraction = nextVFrac
                                        dragOffset = .zero
                                    }
                                }
                        )
                        .simultaneousGesture(
                            MagnificationGesture()
                                .onChanged { value in
                                    ProMotion120Hz.shared.boost(duration: 0.8)
                                    pinchScale = value
                                }
                                .onEnded { value in
                                    let next = manager.clampWidthFraction(manager.widthFraction * value)
                                    Haptics.selection()
                                    withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
                                        manager.widthFraction = next
                                        pinchScale = 1.0
                                    }
                                    scheduleControlAutoHide()
                                }
                        )
                        .transition(.scale(scale: 0.84).combined(with: .opacity))
                }
                .ignoresSafeArea(.keyboard)
                .onChange(of: scenePhase) { phase in
                    if phase != .active {
                        isDragging = false
                        dragOffset = .zero
                        pinchScale = 1.0
                    }
                    if phase == .background {
                        wasBackgrounded = true
                    } else if phase == .active && wasBackgrounded {
                        wasBackgrounded = false
                        manager.handleForegroundResume()
                    }
                }
                .onChange(of: manager.activeStream?.revision) { _ in
                    showControls = true
                    scheduleControlAutoHide()
                }
            }
        }
    }

    private func pipCard(stream: FloatingCameraPIPManager.ActiveStream) -> some View {
        ZStack {
            // 独立阴影底板，避免 CoreAnimation 对实时 OpenGL 图层每帧做离屏阴影合成（根治掉帧）
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.black)
                .shadow(color: Color.black.opacity(0.42), radius: 14, x: 0, y: 6)

            ZStack {
                Color.black

                FloatingPIPVLCView(
                    url: stream.url,
                    revision: stream.revision,
                    isActive: scenePhase != .background,
                    softwareDecode: manager.softwareDecode,
                    muted: manager.isMuted,
                    onStateChange: { playing, text in
                        if manager.isPlaying != playing { manager.isPlaying = playing }
                        if manager.statusText != text { manager.statusText = text }
                    },
                    onRequestDecodeFallback: {
                        manager.softwareDecode.toggle()
                        manager.statusText = manager.softwareDecode ? "切换软解重连…" : "切换硬解重连…"
                    }
                )

                if !manager.isPlaying {
                    if manager.statusText == "视频流已断开" {
                        Button {
                            Haptics.selection()
                            manager.reconnectActiveStream()
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 11, weight: .bold))
                                Text("已断开 · 点击重连")
                                    .font(.system(size: 10.5, weight: .semibold))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 7)
                            .liquidGlassMedia(
                                in: Capsule(),
                                tint: Color.black.opacity(0.42),
                                interactive: true,
                                fallbackFill: Color.black.opacity(0.72)
                            )
                        }
                        .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
                    } else {
                        VStack(spacing: 4) {
                            ProgressView().tint(.white).scaleEffect(0.8)
                            Text(manager.statusText)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.90))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .liquidGlassMedia(
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous),
                            tint: Color.black.opacity(0.35),
                            interactive: false,
                            fallbackFill: Color.black.opacity(0.62)
                        )
                        .allowsHitTesting(false)
                    }
                }

                // 顶部栏 + 底部控制栏
                VStack(spacing: 0) {
                    HStack(spacing: 5) {
                        Button {
                            manager.openPlayer(fullscreen: false)
                        } label: {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(manager.isPlaying ? Color(hex: 0x34D399) : Color(hex: 0xFBBF24))
                                    .frame(width: 6, height: 6)
                                Text(stream.cameraName)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                            }
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("返回监控播放页")

                        Spacer(minLength: 2)

                        if showControls {
                            Button {
                                manager.openPlayer(fullscreen: false)
                            } label: {
                                Image(systemName: "pip.exit")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.white)
                                    .frame(width: 26, height: 26)
                                    .liquidGlassMedia(
                                        in: Circle(),
                                        tint: Color.black.opacity(0.28),
                                        interactive: true,
                                        fallbackFill: Color.black.opacity(0.58)
                                    )
                                    .frame(width: 32, height: 32)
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
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 26, height: 26)
                                .liquidGlassMedia(
                                    in: Circle(),
                                    tint: Color.black.opacity(0.28),
                                    interactive: true,
                                    fallbackFill: Color.black.opacity(0.58)
                                )
                                .frame(width: 32, height: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.90))
                        .accessibilityLabel("关闭悬浮窗")
                    }
                    .padding(.horizontal, 6)
                    .padding(.top, 2)
                    .padding(.bottom, 4)
                    .background(
                        LinearGradient(colors: [Color.black.opacity(0.68), .clear], startPoint: .top, endPoint: .bottom)
                    )

                    Spacer(minLength: 0)

                    HStack(spacing: 4) {
                        if showControls {
                            Button {
                                Haptics.selection()
                                manager.isMuted.toggle()
                                scheduleControlAutoHide()
                            } label: {
                                Image(systemName: manager.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 28, height: 28)
                                    .liquidGlassMedia(
                                        in: Circle(),
                                        tint: Color.black.opacity(0.28),
                                        interactive: true,
                                        fallbackFill: Color.black.opacity(0.58)
                                    )
                                    .frame(width: 34, height: 34)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.90))
                            .accessibilityLabel(manager.isMuted ? "取消静音" : "静音")

                            Button {
                                Haptics.selection()
                                withAnimation(.spring(response: 0.26, dampingFraction: 0.85)) {
                                    manager.cycleSizePreset()
                                }
                                scheduleControlAutoHide()
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: "rectangle.arrowtriangle.2.outward")
                                        .font(.system(size: 9.5, weight: .bold))
                                    Text(manager.sizePresetLabel)
                                        .font(.system(size: 10, weight: .semibold))
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 9)
                                .frame(height: 28)
                                .liquidGlassMedia(
                                    in: Capsule(),
                                    tint: Color.black.opacity(0.28),
                                    interactive: true,
                                    fallbackFill: Color.black.opacity(0.58)
                                )
                                .frame(minHeight: 34)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.92))
                            .accessibilityLabel("切换小中大尺寸")
                        }

                        Spacer(minLength: 2)

                        // 常驻右下角「全屏」液态玻璃按钮：点击直接跳到监控播放页并进入横屏拉伸全屏
                        Button {
                            manager.openPlayer(fullscreen: true)
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.system(size: 9.5, weight: .bold))
                                if showControls {
                                    Text("全屏")
                                        .font(.system(size: 10, weight: .semibold))
                                }
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, showControls ? 9 : 0)
                            .frame(minWidth: 28, minHeight: 28)
                            .liquidGlassMedia(
                                in: Capsule(),
                                tint: showControls ? Color.white.opacity(0.22) : Color.black.opacity(0.26),
                                interactive: true,
                                fallbackFill: Color.black.opacity(showControls ? 0.65 : 0.42)
                            )
                            .frame(minWidth: 34, minHeight: 34)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.90))
                        .accessibilityLabel("全屏查看监控")
                    }
                    .padding(.horizontal, 6)
                    .padding(.top, 2)
                    .padding(.bottom, 3)
                    .background(
                        LinearGradient(colors: [.clear, Color.black.opacity(showControls ? 0.68 : 0.24)], startPoint: .top, endPoint: .bottom)
                    )
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.26), lineWidth: 0.9)
            )
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                manager.openPlayer(fullscreen: true)
            }
            .onTapGesture {
                withAnimation(.easeInOut(duration: 0.16)) {
                    showControls.toggle()
                }
                if showControls { scheduleControlAutoHide() }
            }
        }
        .environment(\.colorScheme, .dark)
        .onAppear { scheduleControlAutoHide() }
        .onDisappear { hideControlsTask?.cancel() }
    }

    private func scheduleControlAutoHide() {
        hideControlsTask?.cancel()
        hideControlsTask = Task {
            try? await Task.sleep(nanoseconds: 4_200_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) { showControls = false }
        }
    }

    private func restPosition(in size: CGSize, pipSize: CGSize) -> CGPoint {
        let halfW = pipSize.width * 0.5
        let halfH = pipSize.height * 0.5
        let padX: CGFloat = 10
        let minY = halfH + 56
        let maxY = max(minY, size.height - halfH - 100)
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
        guard lo <= hi else { return lo }
        return Swift.min(Swift.max(value, lo), hi)
    }
}

// MARK: - 悬浮窗专用轻量 VLC 播放器（零音频锁风暴 + 全满屏拉伸 + 流畅解码参数 + 后台零死锁异步 teardown）

private struct FloatingPIPVLCView: UIViewRepresentable {
    let url: URL
    let revision: UUID
    let isActive: Bool
    let softwareDecode: Bool
    let muted: Bool
    let onStateChange: @MainActor (Bool, String) -> Void
    let onRequestDecodeFallback: @MainActor () -> Void

    fileprivate final class PIPVideoHostView: UIView {
        weak var renderView: UIView?
        var onBoundsChanged: ((CGSize) -> Void)?
        private var lastBoundsSize: CGSize = .zero

        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.width > 1, bounds.height > 1 else { return }
            guard bounds.size != lastBoundsSize else { return }
            lastBoundsSize = bounds.size
            applyLayout()
            onBoundsChanged?(bounds.size)
        }

        func applyLayout() {
            guard let rv = renderView, bounds.width > 1, bounds.height > 1 else { return }
            let apply = {
                rv.transform = .identity
                rv.clipsToBounds = true
                rv.frame = self.bounds
                for glView in rv.subviews {
                    glView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                    glView.frame = rv.bounds
                }
                rv.layoutIfNeeded()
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
            onRequestDecodeFallback: onRequestDecodeFallback
        )
    }

    func makeUIView(context: Context) -> UIView {
        let container = PIPVideoHostView()
        container.backgroundColor = .black
        container.clipsToBounds = true
        container.onBoundsChanged = { [weak coordinator = context.coordinator] size in
            coordinator?.updateContainerSize(size)
        }
        context.coordinator.attach(to: container)
        context.coordinator.configure(url: url, revision: revision, isActive: isActive, softwareDecode: softwareDecode, muted: muted)
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onStateChange = onStateChange
        context.coordinator.onRequestDecodeFallback = onRequestDecodeFallback
        context.coordinator.configure(url: url, revision: revision, isActive: isActive, softwareDecode: softwareDecode, muted: muted)
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        if let host = uiView as? PIPVideoHostView {
            host.onBoundsChanged = nil
        }
        coordinator.teardown()
    }

    final class Coordinator: NSObject, VLCMediaPlayerDelegate {
        private static let setupQueue = DispatchQueue(label: "com.patrol.checkin.pip.vlc.setup", qos: .userInitiated)
        private static let stopQueue = DispatchQueue(label: "com.patrol.checkin.pip.vlc.stop", qos: .utility, attributes: .concurrent)

        private final class StopFlag: @unchecked Sendable {
            let lock = NSLock()
            var cancelled = false
            func markCancelled() { lock.lock(); cancelled = true; lock.unlock() }
            var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
        }

        var onStateChange: @MainActor (Bool, String) -> Void
        var onRequestDecodeFallback: @MainActor () -> Void

        private weak var containerView: PIPVideoHostView?
        private var activeRenderView: UIView?
        private var player: VLCMediaPlayer?
        private var activeQueue: DispatchQueue?
        private var currentURL: URL?
        private var currentRevision: UUID?
        private var currentActive = false
        private var currentSoftware = true
        private var currentMuted: Bool?
        private var didFallback = false
        private var stopFlag = StopFlag()
        private var hasReceivedPicture = false
        private var containerSize: CGSize = .zero
        private var appliedAspectKey: String?
        private var aspectSettleWork: DispatchWorkItem?
        private var fallbackTimer: DispatchWorkItem?

        init(
            onStateChange: @escaping @MainActor (Bool, String) -> Void,
            onRequestDecodeFallback: @escaping @MainActor () -> Void
        ) {
            self.onStateChange = onStateChange
            self.onRequestDecodeFallback = onRequestDecodeFallback
        }

        func attach(to view: PIPVideoHostView) {
            containerView = view
            if view.bounds.width > 1 && view.bounds.height > 1 {
                containerSize = view.bounds.size
            }
        }

        func updateContainerSize(_ size: CGSize) {
            guard size.width > 2, size.height > 2 else { return }
            containerSize = size
            applyAspectRatioIfNeeded(force: false)
            aspectSettleWork?.cancel()
            let flag = stopFlag
            let work = DispatchWorkItem { [weak self] in
                guard let self, !flag.isCancelled else { return }
                self.containerView?.applyLayout()
                self.applyAspectRatioIfNeeded(force: true)
            }
            aspectSettleWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.42, execute: work)
        }

        func configure(url: URL, revision: UUID, isActive: Bool, softwareDecode: Bool, muted: Bool) {
            if !isActive {
                if currentActive || player != nil {
                    currentActive = false
                    teardownPlayerOnly()
                    Task { @MainActor [weak self] in
                        self?.onStateChange(false, "已暂停")
                    }
                }
                return
            }
            if currentActive && currentURL == url && currentRevision == revision && currentSoftware == softwareDecode {
                // 仅在静音状态真正变化时才触碰 libvlc，彻底避免拖拽 120Hz 重绘风暴阻塞解码器
                if currentMuted != muted, let player, let queue = activeQueue {
                    currentMuted = muted
                    let flag = stopFlag
                    queue.async {
                        guard !flag.isCancelled else { return }
                        player.audio?.isMuted = muted
                    }
                }
                return
            }
            if currentURL != url || currentRevision != revision || !currentActive {
                didFallback = false
            }
            currentActive = true
            start(url: url, revision: revision, softwareDecode: softwareDecode, muted: muted)
        }

        private func applyAspectRatioIfNeeded(force: Bool) {
            guard let player, let queue = activeQueue, containerSize.width > 2, containerSize.height > 2 else { return }
            let key = VLCVideoAspectHelper.ratioString(fillScreen: true, containerSize: containerSize)
            if !force && key == appliedAspectKey { return }
            appliedAspectKey = key
            let size = containerSize
            let flag = stopFlag
            queue.async {
                guard !flag.isCancelled else { return }
                VLCVideoAspectHelper.apply(on: player, fillScreen: true, containerSize: size)
            }
        }

        private func start(url: URL, revision: UUID, softwareDecode: Bool, muted: Bool) {
            teardownPlayerOnly()
            guard let host = containerView else { return }
            currentURL = url
            currentRevision = revision
            currentSoftware = softwareDecode
            currentMuted = muted
            hasReceivedPicture = false
            appliedAspectKey = nil
            if host.bounds.width > 2 && host.bounds.height > 2 {
                containerSize = host.bounds.size
            }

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
                self.onStateChange(false, softwareDecode ? "连接中…" : "硬解连接中…")
            }

            Self.setupQueue.async { [weak self] in
                let p = VLCMediaPlayer()
                let media = VLCMedia(url: url)
                // 与主播放器一致的高稳低卡顿 RTSP 参数：充足帧缓冲 + 关闭时钟抢占 + 禁用激进跳帧
                media.addOption(":rtsp-tcp")
                media.addOption(":no-rtsp-mcast")
                media.addOption(":network-caching=340")
                media.addOption(":live-caching=340")
                media.addOption(":rtsp-frame-buffer-size=1000000")
                media.addOption(":drop-late-frames")
                media.addOption(":clock-jitter=0")
                media.addOption(":clock-synchro=0")
                if softwareDecode {
                    media.addOption(":avcodec-hw=none")
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.currentRevision == revision, !flag.isCancelled else {
                        NotificationCenter.default.removeObserver(p)
                        queue.async { withExtendedLifetime(p) {} }
                        return
                    }
                    self.player = p
                    p.drawable = renderView
                    p.media = media
                    p.delegate = self
                    let size = self.containerSize
                    queue.async {
                        guard !flag.isCancelled else { return }
                        p.play()
                        p.audio?.isMuted = muted
                        VLCVideoAspectHelper.apply(on: p, fillScreen: true, containerSize: size)
                    }
                    self.scheduleReadyPoll(player: p, media: media, queue: queue, flag: flag, revision: revision)
                }
            }

            if !didFallback {
                let timer = DispatchWorkItem { [weak self] in
                    guard let self, !flag.isCancelled, !self.hasReceivedPicture, !self.didFallback else { return }
                    self.didFallback = true
                    Task { @MainActor in self.onRequestDecodeFallback() }
                }
                fallbackTimer = timer
                DispatchQueue.main.asyncAfter(deadline: .now() + 7.5, execute: timer)
            } else {
                let timer = DispatchWorkItem { [weak self] in
                    guard let self, !flag.isCancelled, !self.hasReceivedPicture else { return }
                    self.teardownPlayerOnly()
                    Task { @MainActor in self.onStateChange(false, "视频流已断开") }
                }
                fallbackTimer = timer
                DispatchQueue.main.asyncAfter(deadline: .now() + 10.0, execute: timer)
            }
        }

        private func scheduleReadyPoll(player: VLCMediaPlayer,
                                       media: VLCMedia,
                                       queue: DispatchQueue,
                                       flag: StopFlag,
                                       revision: UUID) {
            queue.asyncAfter(deadline: .now() + .milliseconds(120)) { [weak self] in
                guard !flag.isCancelled else { return }
                let stats = media.statistics
                let displayed = stats.displayedPictures > 0
                let decoded = Int(stats.decodedVideo)
                let hasVideoOut = player.hasVideoOut
                let videoSize = hasVideoOut ? player.videoSize : .zero
                let ready = displayed || (hasVideoOut && videoSize.width > 0 && videoSize.height > 0 && decoded > 0)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.currentRevision == revision, !flag.isCancelled else { return }
                    if ready {
                        self.markPictureReady()
                    } else if !self.hasReceivedPicture {
                        self.scheduleReadyPoll(player: player, media: media, queue: queue, flag: flag, revision: revision)
                    }
                }
            }
        }

        func mediaPlayerStateChanged(_ aNotification: Notification) {
            guard let changed = aNotification.object as? VLCMediaPlayer else { return }
            let state = changed.state
            let hasOut = changed.hasVideoOut
            let size = hasOut ? changed.videoSize : .zero
            let pid = ObjectIdentifier(changed)
            DispatchQueue.main.async { [weak self] in
                guard let self, let p = self.player, ObjectIdentifier(p) == pid, !self.stopFlag.isCancelled else { return }
                switch state {
                case .playing:
                    self.applyAspectRatioIfNeeded(force: true)
                    if hasOut || size.width > 0 {
                        self.markPictureReady()
                    }
                case .error, .ended, .stopped:
                    if !self.hasReceivedPicture && !self.didFallback {
                        self.didFallback = true
                        Task { @MainActor [weak self] in self?.onRequestDecodeFallback() }
                    } else {
                        Task { @MainActor [weak self] in self?.onStateChange(false, "视频流已断开") }
                    }
                default:
                    break
                }
            }
        }

        private func markPictureReady() {
            guard !hasReceivedPicture else { return }
            hasReceivedPicture = true
            fallbackTimer?.cancel()
            fallbackTimer = nil
            if let player, let queue = activeQueue, let muted = currentMuted {
                let flag = stopFlag
                queue.async {
                    guard !flag.isCancelled else { return }
                    player.audio?.isMuted = muted
                }
            }
            applyAspectRatioIfNeeded(force: true)
            // MobileVLCKit vout 稳定后再补一次拉伸比例，杜绝首帧黑边
            let flag = stopFlag
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self, !flag.isCancelled else { return }
                self.containerView?.applyLayout()
                self.applyAspectRatioIfNeeded(force: true)
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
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
            aspectSettleWork?.cancel()
            aspectSettleWork = nil
            let old = player
            let oldView = activeRenderView
            let queue = activeQueue ?? Self.stopQueue
            player = nil
            activeQueue = nil
            activeRenderView = nil
            currentMuted = nil
            appliedAspectKey = nil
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
