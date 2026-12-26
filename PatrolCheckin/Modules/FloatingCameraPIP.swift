@preconcurrency import MobileVLCKit
import SwiftUI
import UIKit

// MARK: - 通用 VLC 拉伸全屏 / 原比例辅助（单路全屏与四分屏视频渲染复用）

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
