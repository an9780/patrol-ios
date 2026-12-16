import Photos
import SwiftUI
import UIKit

/// 沉浸式全屏照片查看器：纯黑背景 + 原生 UIKit 120Hz 双指捏合/双击缩放 + 悬浮暗色液态玻璃关闭与保存按钮
struct ZoomableImageViewer: View {
    let image: UIImage
    let onClose: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showChrome = true
    @State private var dismissDragProgress: CGFloat = 0
    @State private var chromeWasVisibleBeforeDrag: Bool?
    @State private var saveHint: String?
    @State private var hintTask: Task<Void, Never>?
    @State private var saving = false

    var body: some View {
        ZStack {
            Color.black
                .opacity(max(0.0, 1.0 - dismissDragProgress * 0.92))
                .ignoresSafeArea()

            ZoomableImageScrollView(
                image: image,
                onToggleChrome: {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                        showChrome.toggle()
                    }
                },
                onDragDismissProgress: { progress in
                    let clamped = max(0, min(1, progress))
                    dismissDragProgress = clamped
                    if clamped > 0.04 {
                        if chromeWasVisibleBeforeDrag == nil {
                            chromeWasVisibleBeforeDrag = showChrome
                        }
                        if showChrome { showChrome = false }
                    } else if clamped <= 0.001, let restore = chromeWasVisibleBeforeDrag {
                        chromeWasVisibleBeforeDrag = nil
                        if showChrome != restore {
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                                showChrome = restore
                            }
                        }
                    }
                },
                onDismiss: onClose
            )
            .ignoresSafeArea()

            VStack {
                if showChrome {
                    AdaptiveGlassContainer(spacing: 10) {
                        HStack {
                            Button(action: onClose) {
                                HStack(spacing: 4) {
                                    Image(systemName: "xmark")
                                        .font(.subheadline.weight(.semibold))
                                    Text("关闭")
                                        .font(.subheadline.weight(.medium))
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                                .foregroundStyle(.white)
                                .shadow(color: .black.opacity(0.6), radius: 2, y: 1)
                                .padding(.horizontal, 14)
                                .frame(minHeight: 44)
                                .liquidGlassMedia(
                                    in: Capsule(),
                                    tint: Color.black.opacity(0.62),
                                    interactive: true,
                                    fallbackFill: Color.black.opacity(0.76)
                                )
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
                            .accessibilityLabel("关闭")

                            Spacer()

                            Button {
                                saveToPhotos()
                            } label: {
                                HStack(spacing: 5) {
                                    if saving {
                                        ProgressView().tint(.white).scaleEffect(0.75)
                                    } else {
                                        Image(systemName: "square.and.arrow.down")
                                            .font(.subheadline.weight(.semibold))
                                    }
                                    Text(saving ? "保存中…" : "保存")
                                        .font(.subheadline.weight(.medium))
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                                .foregroundStyle(.white)
                                .shadow(color: .black.opacity(0.6), radius: 2, y: 1)
                                .padding(.horizontal, 14)
                                .frame(minHeight: 44)
                                .liquidGlassMedia(
                                    in: Capsule(),
                                    tint: Color.black.opacity(0.62),
                                    interactive: true,
                                    fallbackFill: Color.black.opacity(0.76)
                                )
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
                            .disabled(saving)
                            .accessibilityLabel("保存到相册")
                        }
                    }
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .padding(.horizontal, 14)
                    .padding(.top, 10)
                    .background(
                        LinearGradient(colors: [.black.opacity(0.76), .black.opacity(0.36), .clear], startPoint: .top, endPoint: .bottom)
                            .ignoresSafeArea(edges: [.top, .horizontal])
                            .allowsHitTesting(false)
                    )
                    .transition(.opacity)
                }

                Spacer()

                if let saveHint {
                    Text(saveHint)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .liquidGlassMedia(
                            in: Capsule(),
                            tint: Color.black.opacity(0.48),
                            interactive: false,
                            fallbackFill: Color.black.opacity(0.72)
                        )
                        .padding(.horizontal, 16)
                        .padding(.bottom, 28)
                        .transition(.opacity)
                }
            }
        }
        .background(ClearFullScreenBackgroundView())
        .preferredColorScheme(.dark)
        .statusBarHidden(!showChrome)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: saveHint)
        .onDisappear {
            hintTask?.cancel()
            hintTask = nil
        }
    }

    private func saveToPhotos() {
        guard !saving else { return }
        saving = true
        let img = image
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                Task { @MainActor in
                    saving = false
                    showHint("请在系统设置中允许保存图片到相册")
                }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAsset(from: img)
            }) { ok, error in
                let message = error?.localizedDescription
                Task { @MainActor in
                    saving = false
                    if ok {
                        Haptics.success()
                        showHint("已保存到系统相册")
                    } else {
                        showHint(message ?? "保存失败")
                    }
                }
            }
        }
    }

    private func showHint(_ text: String) {
        saveHint = text
        hintTask?.cancel()
        hintTask = Task {
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            guard !Task.isCancelled else { return }
            if saveHint == text { saveHint = nil }
        }
    }
}

private final class FittedZoomScrollView: UIScrollView {
    let imageView = UIImageView()
    private var lastBoundsSize: CGSize = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        minimumZoomScale = 1.0
        maximumZoomScale = 5.0
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        bouncesZoom = true
        contentInsetAdjustmentBehavior = .never
        imageView.contentMode = .scaleAspectFit
        imageView.clipsToBounds = true
        addSubview(imageView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard transform == .identity else { return }
        if bounds.size != lastBoundsSize {
            lastBoundsSize = bounds.size
            zoomScale = 1.0
            layoutImageToFit()
        }
    }

    func layoutImageToFit() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        guard let imgSize = imageView.image?.size, imgSize.width > 0, imgSize.height > 0 else {
            imageView.frame = CGRect(origin: .zero, size: bounds.size)
            contentSize = bounds.size
            return
        }
        let scale = min(bounds.width / imgSize.width, bounds.height / imgSize.height)
        let fitted = CGSize(width: max(1, imgSize.width * scale), height: max(1, imgSize.height * scale))
        imageView.frame = CGRect(origin: .zero, size: fitted)
        contentSize = fitted
        centerImageView()
    }

    func centerImageView() {
        var frame = imageView.frame
        frame.origin.x = frame.size.width < bounds.width ? (bounds.width - frame.size.width) * 0.5 : 0
        frame.origin.y = frame.size.height < bounds.height ? (bounds.height - frame.size.height) * 0.5 : 0
        imageView.frame = frame
    }
}

private struct ZoomableImageScrollView: UIViewRepresentable {
    let image: UIImage
    let onToggleChrome: () -> Void
    let onDragDismissProgress: (CGFloat) -> Void
    let onDismiss: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> FittedZoomScrollView {
        let scroll = FittedZoomScrollView()
        scroll.delegate = context.coordinator
        scroll.imageView.image = image
        context.coordinator.scrollView = scroll

        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleSingleTap))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        scroll.addGestureRecognizer(singleTap)

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDismissPan(_:)))
        pan.delegate = context.coordinator
        scroll.addGestureRecognizer(pan)

        return scroll
    }

    static func dismantleUIView(_ scroll: FittedZoomScrollView, coordinator: Coordinator) {
        scroll.delegate = nil
        coordinator.scrollView = nil
    }

    func updateUIView(_ scroll: FittedZoomScrollView, context: Context) {
        context.coordinator.parent = self
        if scroll.imageView.image !== image {
            scroll.imageView.image = image
            scroll.setZoomScale(1.0, animated: false)
            scroll.layoutImageToFit()
        }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate, UIGestureRecognizerDelegate {
        var parent: ZoomableImageScrollView
        weak var scrollView: FittedZoomScrollView?

        init(parent: ZoomableImageScrollView) {
            self.parent = parent
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            self.scrollView?.imageView
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            self.scrollView?.centerImageView()
        }

        @objc func handleSingleTap() {
            parent.onToggleChrome()
        }

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard let scroll = scrollView else { return }
            let animateSpring: (@escaping () -> Void) -> Void = { block in
                if UIAccessibility.isReduceMotionEnabled {
                    block()
                } else {
                    UIView.animate(
                        withDuration: 0.32,
                        delay: 0,
                        usingSpringWithDamping: 0.86,
                        initialSpringVelocity: 0.5,
                        options: [.allowUserInteraction, .beginFromCurrentState],
                        animations: block
                    )
                }
            }
            if scroll.zoomScale > 1.05 {
                animateSpring {
                    scroll.setZoomScale(1.0, animated: false)
                    scroll.centerImageView()
                }
            } else {
                let imageView = scroll.imageView
                let point = gesture.location(in: imageView)
                let fillShortAxisScale: CGFloat = {
                    guard imageView.bounds.width > 1, imageView.bounds.height > 1 else { return 2.5 }
                    let sx = scroll.bounds.width / imageView.bounds.width
                    let sy = scroll.bounds.height / imageView.bounds.height
                    return max(sx, sy)
                }()
                let scale = max(2.2, min(3.4, max(2.4, fillShortAxisScale)))
                let width = scroll.bounds.width / scale
                let height = scroll.bounds.height / scale
                let x = max(0, min(point.x - width / 2, max(0, imageView.bounds.width - width)))
                let y = max(0, min(point.y - height / 2, max(0, imageView.bounds.height - height)))
                let rect = CGRect(x: x, y: y, width: width, height: height)
                animateSpring {
                    scroll.zoom(to: rect, animated: false)
                    scroll.centerImageView()
                }
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer,
                  let scroll = scrollView else { return true }
            guard scroll.zoomScale <= 1.001 else { return false }
            let v = pan.velocity(in: scroll)
            return v.y > 40 && abs(v.y) > abs(v.x) * 1.5
        }

        @objc func handleDismissPan(_ pan: UIPanGestureRecognizer) {
            guard let scroll = scrollView else { return }
            let t = pan.translation(in: scroll.superview ?? scroll)
            let v = pan.velocity(in: scroll.superview ?? scroll)
            switch pan.state {
            case .changed:
                let progress = max(0, min(1, t.y / max(220, scroll.bounds.height * 0.42)))
                let scale = max(0.58, 1.0 - progress * 0.34)
                let tx: CGFloat = t.y > 0 ? t.x * 0.5 : 0
                scroll.transform = CGAffineTransform(translationX: tx, y: max(0, t.y))
                    .scaledBy(x: scale, y: scale)
                parent.onDragDismissProgress(progress)
            case .ended:
                if t.y > 95 || v.y > 680 {
                    parent.onDismiss()
                } else {
                    if UIAccessibility.isReduceMotionEnabled {
                        scroll.transform = .identity
                    } else {
                        UIView.animate(withDuration: 0.24, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0.4, options: [.allowUserInteraction]) {
                            scroll.transform = .identity
                        }
                    }
                    parent.onDragDismissProgress(0)
                }
            case .cancelled, .failed:
                if UIAccessibility.isReduceMotionEnabled {
                    scroll.transform = .identity
                } else {
                    UIView.animate(withDuration: 0.22, delay: 0, usingSpringWithDamping: 0.88, initialSpringVelocity: 0.3, options: [.allowUserInteraction]) {
                        scroll.transform = .identity
                    }
                }
                parent.onDragDismissProgress(0)
            default:
                break
            }
        }
    }
}

struct RoundCorners: Shape {
    var corners: UIRectCorner = .allCorners
    var radius: CGFloat = 8
    func path(in rect: CGRect) -> Path {
        Path(UIBezierPath(roundedRect: rect, byRoundingCorners: corners,
                          cornerRadii: CGSize(width: radius, height: radius)).cgPath)
    }
}
