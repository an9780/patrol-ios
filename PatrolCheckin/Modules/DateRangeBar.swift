import SwiftUI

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

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize || (includesTime && dynamicTypeSize >= .xxLarge) {
                VStack(spacing: 6) {
                    button(.start, value: start, showPrefix: true)
                    button(.end, value: end, showPrefix: true)
                }
            } else {
                HStack(spacing: 8) {
                    button(.start, value: start, showPrefix: false)
                    Text("至").font(.footnote).foregroundColor(C.sub)
                    button(.end, value: end, showPrefix: false)
                }
            }
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .sheet(item: $editing) { boundary in
            picker(boundary)
        }
    }

    private func button(_ boundary: Boundary, value: Date, showPrefix: Bool) -> some View {
        let text = Self.display(value, includesTime: includesTime)
        return Button {
            Haptics.selection()
            editing = boundary
        } label: {
            HStack(spacing: 6) {
                if showPrefix {
                    Text(boundary.rawValue)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(C.sub)
                }
                Text(text)
                    .font(.system(size: 13, weight: .medium))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 44)
            .foregroundColor(C.text)
            .adaptiveInputControl(in: RoundedRectangle(cornerRadius: 11, style: .continuous), legacyCornerRadius: 10)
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
            Text(value)
                .monospacedDigit()
                .lineLimit(1)
                .foregroundColor(date == nil ? C.sub : C.text)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(value)
        .sheet(isPresented: $showing) {
            BusinessDatePickerSheet(title: "选择" + title, date: date ?? Date(), includesTime: includesTime,
                                    invalidMessage: invalidMessage, isValid: isValid, onSelect: onSelect)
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
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var draft: Date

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
        verticalSizeClass == .compact || dynamicTypeSize.isAccessibilitySize
    }

    var body: some View {
        let content = controls
            .background(C.bg.ignoresSafeArea())
            .tint(C.barAccent)
        if #available(iOS 16.4, *) {
            content
                .presentationDetents(needsTallSheet ? [.large] : [.height(374), .large])
                .presentationDragIndicator(.visible)
                .presentationBackground(C.bg)
        } else if #available(iOS 16.0, *) {
            content
                .presentationDetents(needsTallSheet ? [.large] : [.height(374), .large])
                .presentationDragIndicator(.visible)
        } else {
            content.frame(maxHeight: .infinity, alignment: .top)
        }
    }

    @ViewBuilder
    private var controls: some View {
        let inner = pickerBody
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 12)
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
        return VStack(spacing: 4) {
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
                HStack(spacing: 8) {
                    cancelButton
                    Spacer(minLength: 4)
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(C.text)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 4)
                    nowButton
                    confirmButton(valid: valid)
                }
            }
            DatePicker(title, selection: $draft, displayedComponents: includesTime ? [.date, .hourAndMinute] : .date)
                .labelsHidden()
                .datePickerStyle(.wheel)
                .frame(maxWidth: .infinity)
                .frame(height: verticalSizeClass == .compact ? 170 : 216)
                .clipped()
            Text(invalidMessage)
                .font(.footnote)
                .foregroundColor(C.dangerRed)
                .frame(minHeight: 18)
                .opacity(valid ? 0 : 1)
                .accessibilityHidden(valid)
        }
    }

    private var cancelButton: some View {
        Button("取消") { dismiss() }
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
    }

    private var nowButton: some View {
        Button(includesTime ? "现在" : "今天") {
            Haptics.selection()
            draft = quickNowDate?() ?? Date()
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(C.barAccent)
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
    }

    private func confirmButton(valid: Bool) -> some View {
        Button("确定") {
            Haptics.selection()
            let calendar = DateRangeBar.calendar
            let value = includesTime ? calendar.dateInterval(of: .minute, for: draft)?.start ?? draft
                                     : calendar.startOfDay(for: draft)
            onSelect(value)
            dismiss()
        }
        .font(.body.weight(.semibold))
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
        .disabled(!valid)
    }
}
