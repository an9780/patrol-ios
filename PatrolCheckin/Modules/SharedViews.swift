import Photos
import SwiftUI
import UIKit

/// 沉浸式全屏照片查看器：纯黑背景 + 原生 UIKit 120Hz 双指捏合/双击缩放 + 悬浮暗色液态玻璃关闭与保存按钮
struct ZoomableImageViewer: View {
    let image: UIImage
    let onClose: () -> Void
    @State private var saveHint: String?
    @State private var saving = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            ZoomableImageScrollView(image: image)
                .ignoresSafeArea()

            VStack {
                AdaptiveGlassContainer(spacing: 10) {
                    HStack {
                        Button(action: onClose) {
                            HStack(spacing: 4) {
                                Image(systemName: "xmark")
                                    .font(.subheadline.weight(.semibold))
                                Text("关闭")
                                    .font(.subheadline.weight(.medium))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 8)
                            .liquidGlassMedia(
                                in: Capsule(),
                                tint: Color.black.opacity(0.24),
                                interactive: true,
                                fallbackFill: Color.black.opacity(0.46)
                            )
                        }
                        .buttonStyle(AdaptivePressButtonStyle())
                        .accessibilityLabel("返回")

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
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 8)
                            .liquidGlassMedia(
                                in: Capsule(),
                                tint: Color.black.opacity(0.24),
                                interactive: true,
                                fallbackFill: Color.black.opacity(0.46)
                            )
                        }
                        .buttonStyle(AdaptivePressButtonStyle())
                        .disabled(saving)
                        .accessibilityLabel("保存到相册")
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .background(
                    LinearGradient(colors: [.black.opacity(0.45), .clear], startPoint: .top, endPoint: .bottom)
                        .ignoresSafeArea(edges: [.top, .horizontal])
                )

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
                        .padding(.bottom, 28)
                        .transition(.opacity)
                }
            }
            .environment(\.colorScheme, .dark)
        }
        .animation(.easeInOut(duration: 0.18), value: saveHint)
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
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            if saveHint == text { saveHint = nil }
        }
    }
}

private struct ZoomableImageScrollView: UIViewRepresentable {
    let image: UIImage

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIScrollView {
        let scroll = UIScrollView()
        scroll.backgroundColor = .clear
        scroll.delegate = context.coordinator
        scroll.minimumZoomScale = 1.0
        scroll.maximumZoomScale = 4.0
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.bouncesZoom = true
        scroll.contentInsetAdjustmentBehavior = .never

        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleAspectFit
        imageView.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            imageView.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
            imageView.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor)
        ])
        context.coordinator.imageView = imageView
        context.coordinator.scrollView = scroll

        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(doubleTap)
        return scroll
    }

    func updateUIView(_ scroll: UIScrollView, context: Context) {
        if context.coordinator.imageView?.image !== image {
            context.coordinator.imageView?.image = image
            scroll.setZoomScale(1.0, animated: false)
        }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var imageView: UIImageView?
        weak var scrollView: UIScrollView?

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            imageView
        }

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard let scroll = scrollView, let imageView else { return }
            if scroll.zoomScale > 1.05 {
                scroll.setZoomScale(1.0, animated: true)
            } else {
                let point = gesture.location(in: imageView)
                let scale: CGFloat = 2.5
                let width = scroll.bounds.width / scale
                let height = scroll.bounds.height / scale
                let rect = CGRect(x: point.x - width / 2, y: point.y - height / 2, width: width, height: height)
                scroll.zoom(to: rect, animated: true)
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
