import SwiftUI
import UIKit

struct DateRangeBar: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Binding var start: Date
    @Binding var end: Date
    var includesTime = false
    var horizontalPadding: CGFloat = 12
    @State private var editing: Boundary?

    private enum Boundary: String, Identifiable {
        case start = "开始"
        case end = "结束"
        var id: Self { self }
    }

    nonisolated static let zone = TimeZone(identifier: "Asia/Shanghai") ?? .current
    nonisolated static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar
    }()
    nonisolated private static let date = LockedDateFormatter { f in
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = zone
        f.dateFormat = "yyyy-MM-dd"
    }
    nonisolated private static let dateTime = LockedDateFormatter { f in
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = zone
        f.dateFormat = "yyyy-MM-dd HH:mm"
    }
    nonisolated private static let shortDateTime = LockedDateFormatter { f in
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = zone
        f.dateFormat = "MM-dd HH:mm"
    }

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize || (includesTime && dynamicTypeSize >= .xxLarge) {
                VStack(spacing: 6) {
                    stackedButton(.start, value: start)
                    stackedButton(.end, value: end)
                }
            } else {
                unifiedBar
            }
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity)
        .businessDatePickerSheet(item: $editing) { boundary in
            picker(boundary)
        }
    }

    private var unifiedBar: some View {
        let currentYear = Self.calendar.component(.year, from: Date())
        let sameYear = Self.calendar.component(.year, from: start) == currentYear
            && Self.calendar.component(.year, from: end) == currentYear
        let startText = Self.compactDisplay(start, includesTime: includesTime, omitCurrentYear: sameYear)
        let endText = Self.compactDisplay(end, includesTime: includesTime, omitCurrentYear: sameYear)

        return HStack(spacing: 0) {
            Image(systemName: "calendar")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(C.barAccent)
                .padding(.leading, 11)
                .padding(.trailing, 4)
                .accessibilityHidden(true)

            Button {
                Haptics.selection()
                editing = .start
            } label: {
                Text(startText)
                    .font(.system(size: 13, weight: .medium).monospacedDigit())
                    .foregroundStyle(C.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
                    .frame(maxWidth: .infinity, minHeight: 38)
                    .contentShape(Rectangle())
            }
            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.97))
            .accessibilityLabel("开始" + (includesTime ? "时间" : "日期"))
            .accessibilityValue(Self.display(start, includesTime: includesTime))

            Image(systemName: "arrow.right")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(C.sub.opacity(0.75))
                .padding(.horizontal, 4)
                .accessibilityHidden(true)

            Button {
                Haptics.selection()
                editing = .end
            } label: {
                Text(endText)
                    .font(.system(size: 13, weight: .medium).monospacedDigit())
                    .foregroundStyle(C.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
                    .frame(maxWidth: .infinity, minHeight: 38)
                    .padding(.trailing, 8)
                    .contentShape(Rectangle())
            }
            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.97))
            .accessibilityLabel("结束" + (includesTime ? "时间" : "日期"))
            .accessibilityValue(Self.display(end, includesTime: includesTime))
        }
        .frame(minHeight: 40)
        .background(C.surface, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(C.cardHairline, lineWidth: 0.7)
        )
    }

    private func stackedButton(_ boundary: Boundary, value: Date) -> some View {
        let text = Self.display(value, includesTime: includesTime)
        return Button {
            Haptics.selection()
            editing = boundary
        } label: {
            HStack(spacing: 6) {
                Text(boundary.rawValue)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(C.sub)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Text(text)
                    .font(.system(size: 13, weight: .medium))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 42)
            .foregroundColor(C.text)
            .background(C.surface, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(C.cardHairline, lineWidth: 0.7)
            )
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.97))
        .accessibilityLabel(boundary.rawValue + (includesTime ? "时间" : "日期"))
        .accessibilityValue(text)
    }

    private func picker(_ boundary: Boundary) -> some View {
        let title = "选择" + boundary.rawValue + (includesTime ? "时间" : "日期")
        let calendar = Self.calendar
        let other = boundary == .start ? end : start
        return BusinessDatePickerSheet(title: title, date: boundary == .start ? start : end, includesTime: includesTime,
            invalidMessage: includesTime ? "开始时间需早于结束时间" : "开始日期不能晚于结束日期",
            quickNowDate: {
                let now = Date()
                if boundary == .start {
                    let latestAllowed = includesTime ? other.addingTimeInterval(-60) : other
                    return min(now, latestAllowed)
                }
                return max(now, includesTime ? other.addingTimeInterval(60) : other)
            },
            isValid: { draft in
                let comparison = calendar.compare(draft, to: other, toGranularity: includesTime ? .minute : .day)
                if includesTime {
                    return boundary == .start ? comparison == .orderedAscending : comparison == .orderedDescending
                }
                return boundary == .start ? comparison != .orderedDescending : comparison != .orderedAscending
            }) { draft in
                if boundary == .start { start = draft } else { end = draft }
            }
    }

    nonisolated static func display(_ value: Date, includesTime: Bool) -> String {
        (includesTime ? dateTime : date).string(from: value)
    }

    nonisolated static func compactDisplay(_ value: Date, includesTime: Bool, omitCurrentYear: Bool) -> String {
        if includesTime && omitCurrentYear {
            return shortDateTime.string(from: value)
        }
        return display(value, includesTime: includesTime)
    }
}

struct BusinessDateButton: View {
    let title: String
    let date: Date?
    var includesTime = false
    var invalidMessage = "请选择有效日期"
    var isValid: (Date) -> Bool = { _ in true }
    let onSelect: (Date) -> Void
    @State private var showing = false

    var body: some View {
        let value = date.map { DateRangeBar.display($0, includesTime: includesTime) } ?? "点击选择"
        Button {
            Haptics.selection()
            showing = true
        } label: {
            HStack(spacing: 6) {
                Text(value)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .foregroundColor(date == nil ? C.sub : C.text)
                Spacer(minLength: 4)
                Image(systemName: "calendar")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(C.sub.opacity(0.8))
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(value)
        .businessDatePickerSheet(isPresented: $showing) {
            BusinessDatePickerSheet(title: "选择" + title, date: date ?? Date(), includesTime: includesTime,
                                    invalidMessage: invalidMessage, isValid: isValid, onSelect: onSelect)
        }
    }
}

// MARK: - iOS 15 精准高度底部弹窗（彻底消除 iOS 15 原生 sheet 全屏/半屏大块底部空白）

private struct LegacyBottomSheetDismissKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

extension EnvironmentValues {
    var legacyBottomSheetDismiss: (() -> Void)? {
        get { self[LegacyBottomSheetDismissKey.self] }
        set { self[LegacyBottomSheetDismissKey.self] = newValue }
    }
}

private struct LegacyBoolSheetToken: Identifiable {
    let id = "bool-sheet"
}

private struct TopRoundedCornersShape: Shape {
    var radius: CGFloat = 20
    func path(in rect: CGRect) -> Path {
        let path = UIBezierPath(
            roundedRect: rect,
            byRoundingCorners: [.topLeft, .topRight],
            cornerRadii: CGSize(width: radius, height: radius)
        )
        return Path(path.cgPath)
    }
}

private struct LegacyBottomDrawerContainer<Content: View>: View {
    let content: () -> Content
    let onFinishDismiss: () -> Void
    @State private var appeared = false
    @State private var dragOffset: CGFloat = 0
    @State private var dismissing = false

    private func triggerDismiss() {
        guard !dismissing else { return }
        dismissing = true
        withAnimation(.easeInOut(duration: 0.20)) {
            appeared = false
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.21) {
            onFinishDismiss()
        }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black
                .opacity(appeared ? 0.34 : 0.001)
                .ignoresSafeArea()
                .onTapGesture { triggerDismiss() }

            VStack(spacing: 0) {
                Capsule()
                    .fill(Color.secondary.opacity(0.38))
                    .frame(width: 38, height: 5)
                    .padding(.top, 8)
                    .padding(.bottom, 2)
                content()
                    .environment(\.legacyBottomSheetDismiss, triggerDismiss)
            }
            .frame(maxWidth: .infinity)
            .background(
                C.bg
                    .clipShape(TopRoundedCornersShape(radius: 20))
                    .ignoresSafeArea(edges: .bottom)
            )
            .shadow(color: Color.black.opacity(0.18), radius: 16, y: -4)
            .offset(y: appeared ? max(0, dragOffset) : 360)
            .gesture(
                DragGesture(minimumDistance: 8)
                    .onChanged { value in
                        if value.translation.height > 0 {
                            dragOffset = value.translation.height
                        }
                    }
                    .onEnded { value in
                        if value.translation.height > 64 || value.predictedEndTranslation.height > 120 {
                            triggerDismiss()
                        } else {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                dragOffset = 0
                            }
                        }
                    }
            )
        }
        .onAppear {
            withAnimation(.spring(response: 0.30, dampingFraction: 0.88)) {
                appeared = true
            }
        }
    }
}

private final class LegacyTransparentHostingController<Content: View>: UIHostingController<Content> {
    var onExternalDismiss: (() -> Void)?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed {
            onExternalDismiss?()
        }
    }
}

private struct LegacyModalBottomSheetHost<Item: Identifiable, SheetContent: View>: UIViewControllerRepresentable {
    @Binding var item: Item?
    let content: (Item) -> SheetContent

    final class Coordinator {
        weak var presentedVC: UIViewController?
        var presentedID: AnyHashable?
        var isDismissingProgrammatically = false
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> UIViewController {
        let vc = UIViewController()
        vc.view.backgroundColor = .clear
        vc.view.isUserInteractionEnabled = false
        return vc
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {
        let coordinator = context.coordinator
        if let currentItem = item {
            let newID = AnyHashable(currentItem.id)
            if coordinator.presentedVC != nil && coordinator.presentedID == newID {
                return
            }
            if let existing = coordinator.presentedVC {
                coordinator.isDismissingProgrammatically = true
                existing.dismiss(animated: false) {
                    coordinator.isDismissingProgrammatically = false
                }
                coordinator.presentedVC = nil
                coordinator.presentedID = nil
            }
            guard let host = Self.topPresenter(from: uiViewController) else { return }
            let capturedContent = content(currentItem)
            let dismissAction: () -> Void = { [weak coordinator] in
                guard let coordinator else { return }
                if let vc = coordinator.presentedVC {
                    coordinator.isDismissingProgrammatically = true
                    vc.dismiss(animated: false) {
                        coordinator.isDismissingProgrammatically = false
                    }
                    coordinator.presentedVC = nil
                    coordinator.presentedID = nil
                }
                if self.item != nil {
                    self.item = nil
                }
            }
            let drawer = LegacyBottomDrawerContainer(content: { capturedContent }, onFinishDismiss: dismissAction)
            let modal = LegacyTransparentHostingController(rootView: drawer)
            modal.modalPresentationStyle = .overFullScreen
            modal.modalTransitionStyle = .crossDissolve
            modal.onExternalDismiss = { [weak coordinator] in
                guard let coordinator, !coordinator.isDismissingProgrammatically else { return }
                coordinator.presentedVC = nil
                coordinator.presentedID = nil
                DispatchQueue.main.async {
                    if self.item != nil {
                        self.item = nil
                    }
                }
            }
            coordinator.presentedVC = modal
            coordinator.presentedID = newID
            DispatchQueue.main.async {
                guard coordinator.presentedVC === modal, host.presentedViewController == nil else { return }
                host.present(modal, animated: false)
            }
        } else if let existing = coordinator.presentedVC {
            coordinator.isDismissingProgrammatically = true
            existing.dismiss(animated: false) {
                coordinator.isDismissingProgrammatically = false
            }
            coordinator.presentedVC = nil
            coordinator.presentedID = nil
        }
    }

    static func dismantleUIViewController(_ uiViewController: UIViewController, coordinator: Coordinator) {
        if let existing = coordinator.presentedVC {
            coordinator.isDismissingProgrammatically = true
            existing.dismiss(animated: false)
            coordinator.presentedVC = nil
            coordinator.presentedID = nil
        }
    }

    private static func topPresenter(from anchor: UIViewController) -> UIViewController? {
        var top: UIViewController? = anchor.view.window?.rootViewController ?? anchor
        while let next = top?.presentedViewController, !next.isBeingDismissed {
            top = next
        }
        return top
    }
}

extension View {
    /// 统一日期/时间滚轮弹窗容器：iOS 16+ 使用原生精准 `.presentationDetents([.height(242)])`，
    /// iOS 15 使用等高透明底部抽屉，彻底杜绝 iOS 15 弹出全屏/半屏大块空白。
    @ViewBuilder
    func businessDatePickerSheet<Item: Identifiable, Content: View>(
        item: Binding<Item?>,
        @ViewBuilder content: @escaping (Item) -> Content
    ) -> some View {
        if #available(iOS 16.0, *) {
            self.sheet(item: item, content: content)
        } else {
            self.background(
                LegacyModalBottomSheetHost(item: item, content: content)
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            )
        }
    }

    @ViewBuilder
    func businessDatePickerSheet<Content: View>(
        isPresented: Binding<Bool>,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        if #available(iOS 16.0, *) {
            self.sheet(isPresented: isPresented, content: content)
        } else {
            self.businessDatePickerSheet(
                item: Binding<LegacyBoolSheetToken?>(
                    get: { isPresented.wrappedValue ? LegacyBoolSheetToken() : nil },
                    set: { if $0 == nil { isPresented.wrappedValue = false } }
                )
            ) { _ in
                content()
            }
        }
    }
}

struct BusinessDatePickerSheet: View {
    let title: String
    let includesTime: Bool
    let invalidMessage: String
    let quickNowDate: (() -> Date)?
    let isValid: (Date) -> Bool
    let onSelect: (Date) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.legacyBottomSheetDismiss) private var legacyBottomSheetDismiss
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var draft: Date

    private func closeSheet() {
        if let legacyBottomSheetDismiss {
            legacyBottomSheetDismiss()
        } else {
            dismiss()
        }
    }

    init(title: String, date: Date, includesTime: Bool, invalidMessage: String = "请选择有效日期",
         quickNowDate: (() -> Date)? = nil,
         isValid: @escaping (Date) -> Bool = { _ in true }, onSelect: @escaping (Date) -> Void) {
        self.title = title
        self.includesTime = includesTime
        self.invalidMessage = invalidMessage
        self.quickNowDate = quickNowDate
        self.isValid = isValid
        self.onSelect = onSelect
        _draft = State(initialValue: date)
    }

    private var needsTallSheet: Bool {
        verticalSizeClass == .compact || dynamicTypeSize >= .xLarge
    }

    var body: some View {
        // Tight detent matching actual header (36pt) + wheel (178pt) + minimal breathing room;
        // iOS automatically accounts for bottom safe area / floating card chrome outside .height(...).
        let compactDetent: CGFloat = 242
        let content = controls
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(C.bg.ignoresSafeArea())
            .tint(C.barAccent)
        if #available(iOS 16.4, *) {
            content
                .presentationDetents(needsTallSheet ? [.large] : [.height(compactDetent)])
                .presentationDragIndicator(.visible)
                .presentationBackground(C.bg)
        } else if #available(iOS 16.0, *) {
            content
                .presentationDetents(needsTallSheet ? [.large] : [.height(compactDetent)])
                .presentationDragIndicator(.visible)
        } else {
            // iOS 15 宿主在 LegacyBottomDrawerContainer 内：按滚轮自然高度紧贴渲染，零底部大块空白
            controls
                .frame(maxWidth: .infinity)
                .tint(C.barAccent)
        }
    }

    @ViewBuilder
    private var controls: some View {
        let inner = pickerBody
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 4)
        Group {
            if needsTallSheet {
                ScrollView { inner }
            } else {
                inner
            }
        }
        .environment(\.calendar, DateRangeBar.calendar)
        .environment(\.timeZone, DateRangeBar.zone)
        .environment(\.locale, Locale(identifier: "zh_CN"))
    }

    private var pickerBody: some View {
        let valid = isValid(draft)
        let wheelHeight: CGFloat = {
            if verticalSizeClass == .compact { return valid ? 156 : 138 }
            return valid ? 178 : 156
        }()
        return VStack(spacing: 2) {
            if dynamicTypeSize.isAccessibilitySize {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(C.text)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .accessibilityAddTraits(.isHeader)
                HStack(spacing: 8) {
                    cancelButton
                    Spacer()
                    nowButton
                    confirmButton(valid: valid)
                }
            } else {
                HStack(spacing: 6) {
                    cancelButton
                    Spacer(minLength: 4)
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(C.text)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 4)
                    nowButton
                    confirmButton(valid: valid)
                }
            }
            if !valid {
                Text(invalidMessage)
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(C.dangerRed)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .background(C.dangerRed.opacity(0.10), in: Capsule())
                    .transition(.opacity)
            }
            DatePicker(title, selection: $draft, displayedComponents: includesTime ? [.date, .hourAndMinute] : .date)
                .labelsHidden()
                .datePickerStyle(.wheel)
                .frame(maxWidth: .infinity)
                .frame(height: wheelHeight)
                .clipped()
        }
    }

    private var cancelButton: some View {
        Button("取消") { closeSheet() }
            .font(.subheadline)
            .foregroundStyle(C.sub)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .frame(minWidth: 44, minHeight: 36)
            .contentShape(Rectangle())
    }

    private var nowButton: some View {
        Button(includesTime ? "现在" : "今天") {
            Haptics.selection()
            draft = quickNowDate?() ?? Date()
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(C.barAccent)
        .padding(.horizontal, 10)
        .frame(minHeight: 28)
        .background(C.barAccent.opacity(0.12), in: Capsule())
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .frame(minWidth: 44, minHeight: 36)
        .contentShape(Rectangle())
    }

    private func confirmButton(valid: Bool) -> some View {
        Button("确定") {
            Haptics.selection()
            let calendar = DateRangeBar.calendar
            let value = includesTime ? calendar.dateInterval(of: .minute, for: draft)?.start ?? draft
                                     : calendar.startOfDay(for: draft)
            onSelect(value)
            closeSheet()
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(valid ? .white : C.sub)
        .padding(.horizontal, 13)
        .frame(minHeight: 30)
        .background(valid ? C.bar : C.trackBg, in: Capsule())
        .overlay(
            Capsule().strokeBorder(valid ? Color.clear : C.cardHairline, lineWidth: 0.6)
        )
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .frame(minWidth: 44, minHeight: 36)
        .contentShape(Rectangle())
        .disabled(!valid)
    }
}
