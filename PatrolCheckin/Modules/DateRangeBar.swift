import SwiftUI

struct DateRangeBar: View {
    @Binding var start: Date
    @Binding var end: Date
    var includesTime = false
    @State private var editing: Boundary?
    @State private var draft = Date()

    private enum Boundary: String, Identifiable {
        case start = "开始"
        case end = "结束"
        var id: Self { self }
    }

    private static let zone = TimeZone(identifier: "Asia/Shanghai") ?? .current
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
        .frame(maxWidth: includesTime ? 470 : 390)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .sheet(item: $editing) { boundary in
            if #available(iOS 16.0, *) {
                picker(boundary).presentationDetents([.height(360), .large])
            } else {
                picker(boundary)
            }
        }
    }

    private func button(_ boundary: Boundary, value: Date) -> some View {
        let text = (includesTime ? Self.dateTime : Self.date).string(from: value)
        return Button {
            draft = value
            editing = boundary
        } label: {
            Text(text)
                .font(.system(size: 13, weight: .medium))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .padding(.horizontal, 5)
                .frame(maxWidth: .infinity, minHeight: 44)
                .foregroundColor(C.text)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(C.line, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(boundary.rawValue + (includesTime ? "时间" : "日期"))
        .accessibilityValue(text)
    }

    private func picker(_ boundary: Boundary) -> some View {
        let title = "选择" + boundary.rawValue + (includesTime ? "时间" : "日期")
        let calendar = Self.calendar
        let other = boundary == .start ? end : start
        let comparison = calendar.compare(draft, to: other, toGranularity: includesTime ? .minute : .day)
        let valid = boundary == .start ? comparison != .orderedDescending : comparison != .orderedAscending

        return VStack(spacing: 12) {
            HStack {
                Button("取消") { editing = nil }.frame(minHeight: 44)
                Spacer()
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("确定") {
                    let value = includesTime ? calendar.dateInterval(of: .minute, for: draft)?.start ?? draft
                                             : calendar.startOfDay(for: draft)
                    if boundary == .start { start = value } else { end = value }
                    editing = nil
                }
                .frame(minHeight: 44)
                .disabled(!valid)
            }
            DatePicker(title, selection: $draft, displayedComponents: includesTime ? [.date, .hourAndMinute] : .date)
                .labelsHidden()
                .datePickerStyle(.wheel)
                .frame(maxWidth: .infinity)
            if !valid {
                Text(includesTime ? "开始时间不能晚于结束时间" : "开始日期不能晚于结束日期")
                    .font(.footnote).foregroundColor(.red)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .environment(\.calendar, calendar)
        .environment(\.timeZone, Self.zone)
        .environment(\.locale, Locale(identifier: "zh_CN"))
    }

    private static func formatter(_ pattern: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        formatter.dateFormat = pattern
        return formatter
    }
}
