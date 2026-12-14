import SwiftUI

struct DateRangeBar: View {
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

    static let zone = TimeZone(identifier: "Asia/Shanghai") ?? .current
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar
    }()
    private static let date = formatter("yyyy-MM-dd")
    private static let dateTime = formatter("yyyy-MM-dd HH:mm")

    var body: some View {
        HStack(spacing: 8) {
            button(.start, value: start)
            Text("至").font(.footnote).foregroundColor(C.sub)
            button(.end, value: end)
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .sheet(item: $editing) { boundary in
            picker(boundary)
        }
    }

    private func button(_ boundary: Boundary, value: Date) -> some View {
        let text = Self.display(value, includesTime: includesTime)
        return Button {
            Haptics.selection()
            editing = boundary
        } label: {
            Text(text)
                .font(.system(size: 13, weight: .medium))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, minHeight: 40)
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

    static func display(_ value: Date, includesTime: Bool) -> String {
        (includesTime ? dateTime : date).string(from: value)
    }

    private static func formatter(_ pattern: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        formatter.dateFormat = pattern
        return formatter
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
    let isValid: (Date) -> Bool
    let onSelect: (Date) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var draft: Date

    init(title: String, date: Date, includesTime: Bool, invalidMessage: String = "请选择有效日期",
         isValid: @escaping (Date) -> Bool = { _ in true }, onSelect: @escaping (Date) -> Void) {
        self.title = title
        self.includesTime = includesTime
        self.invalidMessage = invalidMessage
        self.isValid = isValid
        self.onSelect = onSelect
        _draft = State(initialValue: date)
    }

    var body: some View {
        let content = controls
            .background(C.bg.ignoresSafeArea())
            .tint(C.bar)
        if #available(iOS 16.4, *) {
            content
                .presentationDetents(verticalSizeClass == .compact ? [.large] : [.height(368), .large])
                .presentationDragIndicator(.visible)
                .presentationBackground(C.bg)
        } else if #available(iOS 16.0, *) {
            content
                .presentationDetents(verticalSizeClass == .compact ? [.large] : [.height(368), .large])
                .presentationDragIndicator(.visible)
        } else {
            content.frame(maxHeight: .infinity, alignment: .top)
        }
    }

    private var controls: some View {
        let valid = isValid(draft)
        return ScrollView {
            VStack(spacing: 4) {
                HStack(spacing: 8) {
                    Button("取消") { dismiss() }
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                    Spacer()
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(C.text)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button(includesTime ? "现在" : "今天") {
                        Haptics.selection()
                        draft = Date()
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(C.bar)
                    .frame(minWidth: 40, minHeight: 44)
                    .contentShape(Rectangle())
                    Button("确定") {
                        Haptics.selection()
                        let calendar = DateRangeBar.calendar
                        let value = includesTime ? calendar.dateInterval(of: .minute, for: draft)?.start ?? draft
                                                 : calendar.startOfDay(for: draft)
                        onSelect(value)
                        dismiss()
                    }
                    .font(.body.weight(.semibold))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                    .disabled(!valid)
                }
                DatePicker(title, selection: $draft, displayedComponents: includesTime ? [.date, .hourAndMinute] : .date)
                    .labelsHidden()
                    .datePickerStyle(.wheel)
                    .frame(maxWidth: .infinity)
                    .frame(height: 216)
                    .clipped()
                Text(invalidMessage)
                    .font(.footnote)
                    .foregroundColor(C.dangerRed)
                    .frame(minHeight: 18)
                    .opacity(valid ? 0 : 1)
                    .accessibilityHidden(valid)
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 12)
        }
        .environment(\.calendar, DateRangeBar.calendar)
        .environment(\.timeZone, DateRangeBar.zone)
        .environment(\.locale, Locale(identifier: "zh_CN"))
    }
}
