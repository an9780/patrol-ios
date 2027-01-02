import SwiftUI
import UIKit

struct PullRefreshScrollView<Content: View>: View {
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    var updatedAt: Date? = nil
    var centerShortContent = false
    var softEdges: Edge.Set = .bottom
    let refresh: @MainActor () async -> Void
    @ViewBuilder let content: () -> Content
    @State private var activeRefreshTask: Task<Void, Never>?

    @MainActor
    private func runNonCancellingRefresh() async {
        ProMotion120Hz.shared.boost(duration: 0.7)
        activeRefreshTask?.cancel()
        let work = Task { @MainActor in
            await refresh()
        }
        activeRefreshTask = work
        await work.value
        if activeRefreshTask == work {
            activeRefreshTask = nil
        }
        ProMotion120Hz.shared.boost(duration: 0.5)
    }

    var body: some View {
        let shortHeight: CGFloat = verticalSizeClass == .compact ? 180 : 340
        Group {
            if #available(iOS 17.0, *) {
                // iOS 17–27: Single persistent VStack avoids structural identity resets when centerShortContent flips,
                // and never clamps tall content to viewport height.
                ScrollView {
                    VStack(spacing: 0, content: content)
                        .frame(
                            maxWidth: .infinity,
                            minHeight: centerShortContent ? shortHeight : nil,
                            alignment: centerShortContent ? .center : .top
                        )
                }
                .scrollBounceBehavior(.always, axes: .vertical)
                .softScrollEdges(softEdges)
                .refreshable { await runNonCancellingRefresh() }
            } else if #available(iOS 16.4, *) {
                GeometryReader { viewport in
                    ScrollView {
                        VStack(spacing: 0, content: content)
                            .frame(
                                maxWidth: .infinity,
                                minHeight: centerShortContent ? max(1, viewport.size.height) : nil,
                                alignment: centerShortContent ? .center : .top
                            )
                    }
                    .scrollBounceBehavior(.always, axes: .vertical)
                    .refreshable { await runNonCancellingRefresh() }
                    .clipped()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
            } else if #available(iOS 16.0, *) {
                GeometryReader { viewport in
                    ScrollView {
                        VStack(spacing: 0, content: content)
                            .frame(
                                maxWidth: .infinity,
                                minHeight: max(1, viewport.size.height + 1),
                                alignment: centerShortContent ? .center : .top
                            )
                    }
                    .refreshable { await runNonCancellingRefresh() }
                    .clipped()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
            } else {
                // iOS 15 fallback: SwiftUI ScrollView `.refreshable` requires iOS 16+, so attach UIRefreshControl cleanly,
                // lock horizontal width & offset so focused TextFields never trigger iOS 15 horizontal scroll shift,
                // and strictly clip scroll bounds so content / background NEVER spills upward over segmented controls.
                GeometryReader { viewport in
                    ScrollView(.vertical) {
                        page(width: max(1, viewport.size.width), height: max(1, viewport.size.height + 1))
                            .background(RefreshControlHost(updatedAt: updatedAt, refresh: refresh))
                    }
                    .clipped()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
            }
        }
        .onDisappear {
            activeRefreshTask?.cancel()
            activeRefreshTask = nil
        }
    }

    private func page(width: CGFloat, height: CGFloat) -> some View {
        VStack(spacing: 0, content: content)
            .frame(width: width, alignment: centerShortContent ? .center : .top)
            .frame(minHeight: height, alignment: centerShortContent ? .center : .top)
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
        let coord = context.coordinator
        coord.refresh = refresh
        coord.updatedAt = updatedAt
        DispatchQueue.main.async { [weak probe, weak coord] in
            coord?.updateTitle()
            probe?.findScrollView()
        }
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
                DispatchQueue.main.async { [weak self] in
                    self?.findScrollView()
                }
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
        private var offsetObservation: NSKeyValueObservation?
        private var isClampingHorizontal = false
        private var previousBounces = true
        private var previousAlwaysBounce = false
        private var previousAlwaysBounceHorizontal = false
        private var previousClipsToBounds = true
        private var task: Task<Void, Never>?
        private var activeToken: UUID?
        private var pendingEndRefreshing = false
        private var completed = false
        var updatedAt: Date?
        var refresh: @MainActor () async -> Void

        init(refresh: @escaping @MainActor () async -> Void) {
            self.refresh = refresh
            super.init()
            control.addTarget(self, action: #selector(pulled), for: .valueChanged)
        }

        deinit {
            task?.cancel()
        }

        func attach(to view: UIScrollView) {
            if scroll !== view {
                detach()
                scroll = view
                previousBounces = view.bounces
                previousAlwaysBounce = view.alwaysBounceVertical
                previousAlwaysBounceHorizontal = view.alwaysBounceHorizontal
                previousClipsToBounds = view.clipsToBounds
                control.addTarget(self, action: #selector(pulled), for: .valueChanged)
                offsetObservation = view.observe(\.contentOffset, options: [.new]) { [weak self] sv, _ in
                    guard let self, !self.isClampingHorizontal else { return }
                    guard !sv.isTracking && !sv.isDragging && !sv.isDecelerating else { return }
                    let pt = sv.contentOffset
                    guard abs(pt.x) > 0.5 else { return }
                    self.isClampingHorizontal = true
                    sv.contentOffset = CGPoint(x: 0, y: pt.y)
                    self.isClampingHorizontal = false
                }
            }
            view.bounces = true
            view.alwaysBounceVertical = true
            view.alwaysBounceHorizontal = false
            view.isDirectionalLockEnabled = true
            view.clipsToBounds = true
            if abs(view.contentOffset.x) > 0.5 {
                view.contentOffset = CGPoint(x: 0, y: view.contentOffset.y)
            }
            if view.refreshControl !== control { view.refreshControl = control }
            if pendingEndRefreshing && view.window != nil {
                pendingEndRefreshing = false
                control.endRefreshing()
                updateTitle()
            }
        }

        func detach() {
            offsetObservation?.invalidate()
            offsetObservation = nil
            task?.cancel()
            task = nil
            activeToken = nil
            pendingEndRefreshing = false
            completed = false
            control.removeTarget(self, action: nil, for: .allEvents)
            control.endRefreshing()
            if scroll?.refreshControl === control {
                scroll?.refreshControl = nil
                scroll?.bounces = previousBounces
                scroll?.alwaysBounceVertical = previousAlwaysBounce
                scroll?.alwaysBounceHorizontal = previousAlwaysBounceHorizontal
                scroll?.clipsToBounds = previousClipsToBounds
            }
            scroll = nil
        }

        func updateTitle() {
            var title = completed ? "刷新完成" : (control.isRefreshing ? "正在刷新…" : "下拉刷新")
            if let updatedAt {
                title += " · 上次更新 " + Self.clock.string(from: updatedAt)
            }
            guard control.attributedTitle?.string != title else { return }
            control.attributedTitle = NSAttributedString(string: title, attributes: [
                .font: UIFont.preferredFont(forTextStyle: .footnote),
                .foregroundColor: UIColor.secondaryLabel
            ])
        }

        @objc private func pulled() {
            if task != nil {
                guard completed else { return }
                task?.cancel()
                task = nil
                activeToken = nil
                completed = false
            }
            let refresh = refresh
            let previousUpdate = updatedAt
            let token = UUID()
            activeToken = token
            pendingEndRefreshing = false
            updateTitle()
            task = Task { @MainActor [weak self] in
                defer {
                    if let self, self.activeToken == token {
                        self.completed = false
                        if self.scroll?.window != nil {
                            self.control.endRefreshing()
                        } else {
                            self.pendingEndRefreshing = true
                        }
                        self.updateTitle()
                        self.task = nil
                        self.activeToken = nil
                    }
                }
                await refresh()
                // Give SwiftUI time to deliver the updated timestamp to the refresh control.
                try? await Task.sleep(nanoseconds: 150_000_000)
                guard let self, self.activeToken == token, !Task.isCancelled else { return }
                if let updatedAt = self.updatedAt, updatedAt != previousUpdate {
                    self.completed = true
                    self.updateTitle()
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
