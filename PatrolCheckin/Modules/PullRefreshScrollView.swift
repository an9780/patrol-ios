import SwiftUI
import UIKit

struct PullRefreshScrollView<Content: View>: View {
    var updatedAt: Date? = nil
    var centerShortContent = false
    let refresh: @MainActor () async -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(iOS 17.0, *) {
            // iOS 17–27: Pure native 120Hz ScrollView + `.refreshable` (zero GeometryReader, zero UIKit ScrollProbe).
            // Cooperates directly with iOS 26/27 TabView soft scroll-edge Liquid Glass blending.
            ScrollView {
                if centerShortContent {
                    VStack(spacing: 0, content: content)
                        .frame(maxWidth: .infinity)
                        .containerRelativeFrame(.vertical, alignment: .center)
                } else {
                    VStack(spacing: 0, content: content)
                        .frame(maxWidth: .infinity, alignment: .top)
                }
            }
            .softScrollEdges(.vertical)
            .refreshable { await refresh() }
        } else if #available(iOS 16.0, *) {
            if centerShortContent {
                GeometryReader { viewport in
                    ScrollView {
                        VStack(spacing: 0, content: content)
                            .frame(maxWidth: .infinity, minHeight: viewport.size.height, alignment: .center)
                    }
                    .refreshable { await refresh() }
                }
            } else {
                ScrollView {
                    VStack(spacing: 0, content: content)
                        .frame(maxWidth: .infinity, alignment: .top)
                }
                .refreshable { await refresh() }
            }
        } else {
            // iOS 15 fallback: SwiftUI ScrollView `.refreshable` requires iOS 16+, so attach UIRefreshControl cleanly.
            GeometryReader { viewport in
                ScrollView {
                    page(height: viewport.size.height + 1)
                        .background(RefreshControlHost(updatedAt: updatedAt, refresh: refresh))
                }
            }
        }
    }

    private func page(height: CGFloat) -> some View {
        VStack(spacing: 0, content: content)
            .frame(maxWidth: .infinity, minHeight: height, alignment: centerShortContent ? .center : .top)
    }
}

private struct RefreshControlHost: UIViewRepresentable {
    let updatedAt: Date?
    let refresh: @MainActor () async -> Void

    func makeCoordinator() -> Coordinator { Coordinator(refresh: refresh) }

    func makeUIView(context: Context) -> ScrollProbe {
        let probe = ScrollProbe()
        probe.isUserInteractionEnabled = false
        probe.connect = { [weak coordinator = context.coordinator] scroll in
            coordinator?.attach(to: scroll)
        }
        return probe
    }

    func updateUIView(_ probe: ScrollProbe, context: Context) {
        context.coordinator.refresh = refresh
        context.coordinator.updatedAt = updatedAt
        context.coordinator.updateTitle()
        probe.findScrollView()
    }

    static func dismantleUIView(_ probe: ScrollProbe, coordinator: Coordinator) {
        probe.connect = nil
        coordinator.detach()
    }

    final class ScrollProbe: UIView {
        var connect: ((UIScrollView) -> Void)?
        private weak var attachedScroll: UIScrollView?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil {
                attachedScroll = nil
            } else {
                findScrollView()
            }
        }

        func findScrollView() {
            guard window != nil else { return }
            if let attachedScroll, attachedScroll.window === window { return }
            var ancestor = superview
            while let view = ancestor {
                if let scroll = view as? UIScrollView {
                    attachedScroll = scroll
                    connect?(scroll)
                    return
                }
                ancestor = view.superview
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        private let control = UIRefreshControl()
        private weak var scroll: UIScrollView?
        private var previousBounces = true
        private var previousAlwaysBounce = false
        private var task: Task<Void, Never>?
        private var completed = false
        var updatedAt: Date?
        var refresh: @MainActor () async -> Void

        init(refresh: @escaping @MainActor () async -> Void) {
            self.refresh = refresh
            super.init()
            control.addTarget(self, action: #selector(pulled), for: .valueChanged)
        }

        func attach(to view: UIScrollView) {
            if scroll !== view {
                detach()
                scroll = view
                previousBounces = view.bounces
                previousAlwaysBounce = view.alwaysBounceVertical
            }
            view.bounces = true
            view.alwaysBounceVertical = true
            if view.refreshControl !== control { view.refreshControl = control }
        }

        func detach() {
            task?.cancel()
            control.endRefreshing()
            if scroll?.refreshControl === control {
                scroll?.refreshControl = nil
                scroll?.bounces = previousBounces
                scroll?.alwaysBounceVertical = previousAlwaysBounce
            }
            scroll = nil
        }

        func updateTitle() {
            var title = completed ? "刷新完成" : (control.isRefreshing ? "正在刷新…" : "下拉刷新")
            if let updatedAt {
                title += "\n上次更新 " + Self.clock.string(from: updatedAt)
            }
            guard control.attributedTitle?.string != title else { return }
            control.attributedTitle = NSAttributedString(string: title, attributes: [
                .font: UIFont.preferredFont(forTextStyle: .footnote),
                .foregroundColor: UIColor.secondaryLabel
            ])
        }

        @objc private func pulled() {
            guard task == nil else { return }
            let refresh = refresh
            let previousUpdate = updatedAt
            updateTitle()
            task = Task {
                defer {
                    completed = false
                    control.endRefreshing()
                    updateTitle()
                    task = nil
                }
                await refresh()
                // Give SwiftUI time to deliver the updated timestamp to the refresh control.
                try? await Task.sleep(nanoseconds: 150_000_000)
                if !Task.isCancelled, let updatedAt, updatedAt != previousUpdate {
                    completed = true
                    updateTitle()
                    try? await Task.sleep(nanoseconds: 450_000_000)
                }
            }
        }

        private static let clock: DateFormatter = {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "MM-dd HH:mm"
            return formatter
        }()
    }
}
