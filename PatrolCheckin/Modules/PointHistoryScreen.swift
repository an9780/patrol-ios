import SwiftUI

struct PointHistoryScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    let pointId: String
    let pointName: String

    @State private var interval: DateInterval
    @State private var query: DateInterval
    @State private var reloadCount = 0
    @State private var samples: [HistorySample] = []
    @State private var loading = true
    @State private var error: String?
    @State private var editingDate: DateBoundary?

    private enum DateBoundary: String, Identifiable {
        case start = "开始时间"
        case end = "结束时间"
        var id: Self { self }
    }

    private static let zone = TimeZone(identifier: "Asia/Shanghai") ?? .current
    private static let timestamp = formatter("yyyy-MM-dd HH:mm:ss")
    private static let minuteTimestamp = formatter("yyyy-MM-dd HH:mm")
    private static let dayTimestamp = formatter("yyyy-MM-dd")

    init(pointId: String, pointName: String, initialInterval: DateInterval? = nil) {
        self.pointId = pointId
        self.pointName = pointName
        let now = Date()
        let window = initialInterval ?? DateInterval(start: now.addingTimeInterval(-86_400), end: now)
        _interval = State(initialValue: window)
        _query = State(initialValue: window)
    }

    var body: some View {
        VStack(spacing: 10) {
            BlueHeader(title: "历史曲线", back: { dismiss() })

            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(C.bar)
                        .frame(width: 28, height: 28)
                        .background(C.bar.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                    Text(pointName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    Spacer()
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        quickRangeChip("近6小时", hours: 6)
                        quickRangeChip("近24小时", hours: 24)
                        quickRangeChip("近3天", hours: 72)
                        quickRangeChip("近7天", hours: 168)
                    }
                    .padding(.horizontal, 2)
                    .padding(.vertical, 4)
                }

                HStack(spacing: 6) {
                    dateControl(.start, date: interval.start)
                    Text("至").font(.caption).foregroundStyle(.secondary)
                    dateControl(.end, date: interval.end)
                }

                HStack(spacing: 8) {
                    action("上一天", primary: false) { shift(-1) }
                    action("查询", primary: true) { runQuery() }
                    action("下一天", primary: false) { shift(1) }
                }
            }
            .padding(12)
            .elevatedCard(cornerRadius: 14, shadowRadius: 5)
            .padding(.horizontal, 12)
            .padding(.top, 2)

            if !loading && error == nil && !samples.isEmpty {
                HistorySummaryBar(samples: samples, pointName: pointName)
                    .padding(.horizontal, 12)
            }
            Group {
                if loading {
                    ProgressView("正在读取历史曲线…")
                } else if let error {
                    EmptyHint(text: error)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                } else if samples.isEmpty {
                    EmptyHint(text: "该时段暂无历史数据")
                } else {
                    HistoryChart(samples: samples, pointName: pointName)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .elevatedCard(cornerRadius: 14, shadowRadius: 5)
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
        .environment(\.timeZone, Self.zone)
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea(edges: .bottom))
        .navigationBarHidden(true)
        .task(id: [reloadCount, app.foregroundRefresh]) { await load(window: query) }
        .sheet(item: $editingDate) { boundary in
            BusinessDatePickerSheet(title: "选择" + boundary.rawValue,
                                    date: boundary == .start ? interval.start : interval.end, includesTime: true) {
                updateDate($0, start: boundary == .start)
            }
        }
    }

    private func quickRangeChip(_ title: String, hours: Double) -> some View {
        Button {
            Haptics.selection()
            let now = Date()
            interval = DateInterval(start: now.addingTimeInterval(-hours * 3600), end: now)
            runQuery()
        } label: {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(C.bar)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .liquidGlassChip(selected: false)
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
    }

    private func dateControl(_ boundary: DateBoundary, date: Date) -> some View {
        let label = DateRangeBar.display(date, includesTime: true)
        return Button {
            editingDate = boundary
        } label: {
            Text(label)
                .font(.system(size: 12)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.72)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, minHeight: 34)
                .padding(.horizontal, 6)
                .background(Color(uiColor: .tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(C.cardHairline, lineWidth: 0.6))
                .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(boundary.rawValue)
        .accessibilityValue(label)
    }

    private func updateDate(_ date: Date, start: Bool) {
        interval = start ? DateInterval(start: date, end: max(date, interval.end))
                         : DateInterval(start: min(date, interval.start), end: date)
    }

    private func action(_ title: String, primary: Bool, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Text(title)
                .font(.system(size: 14, weight: primary ? .semibold : .medium))
                .foregroundColor(primary ? .white : C.bar)
                .frame(maxWidth: .infinity, minHeight: 34)
                .background(primary ? C.bar : C.bar.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }

    private func shift(_ days: Int) {
        let seconds = TimeInterval(days) * 86_400
        interval = DateInterval(start: interval.start.addingTimeInterval(seconds), duration: interval.duration)
        runQuery()
    }

    private func runQuery() {
        query = interval
        reloadCount += 1
    }

    private func load(window: DateInterval) async {
        loading = true
        error = nil
        samples = []
        defer { if !Task.isCancelled { loading = false } }
        let id = PlantReadingValue.clean(pointId)
        guard !id.isEmpty else {
            error = "后台未提供此测点的历史编号"
            return
        }
        let bizID = Net.shared.bizid
        guard !bizID.isEmpty else {
            error = "登录信息缺少所属组织，请重新登录"
            return
        }
        guard window.duration > 0 else {
            error = "结束时间需晚于开始时间"
            return
        }
        do {
            var records = try await fetchRecords(bizID: bizID, pointID: id, window: window)
            if records.isEmpty && !app.unit.isEmpty && app.unit != bizID {
                if let unitRecords = try? await fetchRecords(bizID: app.unit, pointID: id, window: window),
                   !unitRecords.isEmpty {
                    records = unitRecords
                }
            }
            try Task.checkCancellation()
            samples = records.compactMap { record in
                guard let date = Self.parseDate(record),
                      let value = Double(Net.str(record, "parmvalue")), value.isFinite else { return nil }
                return HistorySample(time: date, value: value)
            }.sorted { $0.time < $1.time }
            if !records.isEmpty && samples.isEmpty {
                error = "后台返回的历史数据无法读取"
            }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func fetchRecords(bizID: String, pointID: String, window: DateInterval) async throws -> [[String: Any]] {
        let raw = try await Net.shared.query(
            "SIPAIIS_DataCenter/work/mpoint/getHistory.do",
            ["bizId": bizID, "ids": pointID, "sort": "insdt", "order": "desc",
             "sdt": Self.timestamp.string(from: window.start), "edt": Self.timestamp.string(from: window.end)])
        try Task.checkCancellation()
        guard let records = Self.historyRows(raw) else {
            throw APIError.message(Net.message(raw, fallback: "历史数据查询失败，请重试"))
        }
        return records
    }

    private static func parseDate(_ record: [String: Any]) -> Date? {
        for key in ["measuredt", "insdt"] {
            let raw = Net.str(record, key).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { continue }
            if let numeric = Double(raw), numeric.isFinite, numeric > 1_000_000_000 {
                let seconds = numeric > 10_000_000_000 ? numeric / 1000.0 : numeric
                return Date(timeIntervalSince1970: seconds)
            }
            let normalized = raw.replacingOccurrences(of: "T", with: " ")
            if normalized.count >= 19, let date = timestamp.date(from: String(normalized.prefix(19))) {
                return date
            }
            if normalized.count >= 16, let date = minuteTimestamp.date(from: String(normalized.prefix(16))) {
                return date
            }
            if normalized.count >= 10, let date = dayTimestamp.date(from: String(normalized.prefix(10))) {
                return date
            }
        }
        return nil
    }

    private static func historyRows(_ value: Any) -> [[String: Any]]? {
        if let rows = Net.objectRows(value) { return rows }
        // 一次查询一个测点。接口直接返回时，最外层按测点分组。
        if let series = value as? [[[String: Any]]], series.count == 1 {
            return series[0]
        }
        if let text = value as? String,
           let decoded = try? JSONSerialization.jsonObject(with: Data(text.utf8)) {
            return historyRows(decoded)
        }
        let payload = Net.dict(value)
        for key in ["result", "data", "rows", "list"] {
            if let nested = payload[key], let rows = historyRows(nested) { return rows }
        }
        return nil
    }

    fileprivate static func formatter(_ pattern: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        formatter.dateFormat = pattern
        return formatter
    }
}

private struct HistorySample {
    let time: Date
    let value: Double
}

private struct HistorySummaryBar: View {
    let samples: [HistorySample]
    let pointName: String

    private var isCumulative: Bool {
        pointName.contains("累计")
    }

    private func formatted(_ value: Double) -> String {
        PlantReadingValue.displayValue(String(value))
    }

    var body: some View {
        let first = samples.first?.value ?? 0
        let last = samples.last?.value ?? 0
        let minVal = samples.map(\.value).min() ?? 0
        let maxVal = samples.map(\.value).max() ?? 0
        HStack(spacing: 0) {
            if isCumulative && samples.count >= 2 {
                let delta = last - first
                metric("起始", formatted(first))
                Divider().frame(height: 26)
                metric("结束", formatted(last))
                Divider().frame(height: 26)
                metric("时段累计", delta >= 0 ? formatted(delta) : "表计重置", highlight: delta >= 0)
            } else {
                metric("最新", formatted(last), highlight: true)
                Divider().frame(height: 26)
                metric("最大", formatted(maxVal))
                Divider().frame(height: 26)
                metric("最小", formatted(minVal))
            }
        }
        .padding(.vertical, 6)
        .background(C.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(C.cardHairline, lineWidth: 0.6))
    }

    private func metric(_ title: String, _ value: String, highlight: Bool = false) -> some View {
        VStack(spacing: 2) {
            Text(title).font(.caption2).foregroundColor(C.sub)
            Text(value)
                .font(.system(size: 13, weight: highlight ? .semibold : .regular))
                .monospacedDigit()
                .foregroundColor(highlight ? C.blue : C.text)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 4)
    }
}

private struct HistoryChart: View {
    let samples: [HistorySample]
    let pointName: String
    @State private var selected: Int?
    private static let axisDate = PointHistoryScreen.formatter("MM-dd HH:mm")
    private static let readingDate = PointHistoryScreen.formatter("yyyy-MM-dd HH:mm:ss")

    private func plotRect(_ size: CGSize) -> CGRect {
        CGRect(x: 38, y: 25, width: max(1, size.width - 51), height: max(1, size.height - 54))
    }

    private func selectReading(at location: CGPoint, in size: CGSize) {
        guard let first = samples.first, let last = samples.last else { return }
        let plot = plotRect(size)
        let fraction = min(1, max(0, (location.x - plot.minX) / plot.width))
        let time = first.time.addingTimeInterval(last.time.timeIntervalSince(first.time) * fraction)
        selected = samples.indices.min {
            abs(samples[$0].time.timeIntervalSince(time)) < abs(samples[$1].time.timeIntervalSince(time))
        }
    }

    var body: some View {
        Canvas { context, size in
            let plot = plotRect(size)
            let values = samples.map(\.value)
            let low = min(0, values.min() ?? 0)
            let high = max(values.max() ?? 1, low + 0.0001)
            let magnitude = pow(10, floor(log10((high - low) / 5)))
            let step = ceil((high - low) / (5 * magnitude)) * magnitude
            let usesPHScale = pointName.lowercased().contains("ph") && low >= 0 && high <= 14
            let bottom = usesPHScale ? 0 : floor(low / step) * step
            let top = usesPHScale ? 14 : max(ceil(high / step) * step, bottom + step)
            let gridSteps = usesPHScale ? 7 : 5
            let first = samples.first?.time ?? Date()
            let last = samples.last?.time ?? first
            let duration = last.timeIntervalSince(first)

            for index in 0...gridSteps {
                let fraction = Double(index) / Double(gridSteps)
                let y = plot.maxY - plot.height * fraction
                var grid = Path()
                grid.move(to: CGPoint(x: plot.minX, y: y))
                grid.addLine(to: CGPoint(x: plot.maxX, y: y))
                context.stroke(grid, with: .color(.gray.opacity(0.28)), style: StrokeStyle(lineWidth: 0.5, dash: [3, 3]))
                let value = bottom + (top - bottom) * fraction
                context.draw(Text(String(format: "%.4g", value)).font(.system(size: 10)).foregroundColor(C.sub),
                             at: CGPoint(x: plot.minX - 5, y: y), anchor: .trailing)
            }
            var axes = Path()
            axes.move(to: CGPoint(x: plot.minX, y: plot.minY))
            axes.addLine(to: CGPoint(x: plot.minX, y: plot.maxY))
            axes.addLine(to: CGPoint(x: plot.maxX, y: plot.maxY))
            context.stroke(axes, with: .color(.gray.opacity(0.5)), lineWidth: 0.5)
            let labelCount = max(1, min(4, Int(plot.width / 75)))
            for index in 0...labelCount {
                if duration == 0 && index != 0 { continue }
                let fraction = Double(index) / Double(labelCount)
                let time = first.addingTimeInterval(duration * fraction)
                let x = plot.minX + plot.width * fraction
                let anchor: UnitPoint = index == 0 ? .topLeading : index == labelCount ? .topTrailing : .top
                context.draw(Text(Self.axisDate.string(from: time)).font(.system(size: 9.5)).foregroundColor(C.sub),
                             at: CGPoint(x: x, y: plot.maxY + 4), anchor: anchor)
            }
            context.draw(Text("■ 值").font(.system(size: 10)).foregroundColor(.green),
                         at: CGPoint(x: plot.maxX, y: 11), anchor: .trailing)

            var line = Path()
            for (index, sample) in samples.enumerated() {
                let fraction = duration > 0 ? sample.time.timeIntervalSince(first) / duration : 0.5
                let x = plot.minX + plot.width * fraction
                let y = plot.maxY - plot.height * ((sample.value - bottom) / (top - bottom))
                if index == 0 { line.move(to: CGPoint(x: x, y: y)) }
                else { line.addLine(to: CGPoint(x: x, y: y)) }
                if samples.count == 1 {
                    context.fill(Path(ellipseIn: CGRect(x: x - 2, y: y - 2, width: 4, height: 4)), with: .color(.green))
                }
            }
            context.stroke(line, with: .color(.green), lineWidth: 1)
            if let selected = selected, samples.indices.contains(selected) {
                let sample = samples[selected]
                let fraction = duration > 0 ? sample.time.timeIntervalSince(first) / duration : 0.5
                let x = plot.minX + plot.width * fraction
                let y = plot.maxY - plot.height * ((sample.value - bottom) / (top - bottom))
                var guide = Path()
                guide.move(to: CGPoint(x: x, y: plot.minY))
                guide.addLine(to: CGPoint(x: x, y: plot.maxY))
                context.stroke(guide, with: .color(.orange.opacity(0.65)), lineWidth: 1)
                context.fill(Path(ellipseIn: CGRect(x: x - 4, y: y - 4, width: 8, height: 8)), with: .color(C.blue))

                let width: CGFloat = 148
                let height: CGFloat = 44
                let offset = min(max(x - width / 2, 4), max(4, size.width - width - 4))
                let top = min(max(y - height - 8, plot.minY), max(plot.minY, plot.maxY - height))
                let box = CGRect(x: offset, y: top, width: width, height: height)
                context.fill(Path(roundedRect: box, cornerRadius: 6), with: .color(.black.opacity(0.75)))
                context.draw(Text(PlantReadingValue.displayValue(String(sample.value))).font(.system(size: 14)).foregroundColor(.white),
                             at: CGPoint(x: box.midX, y: box.minY + 12))
                context.draw(Text(Self.readingDate.string(from: sample.time)).font(.system(size: 11)).foregroundColor(.white),
                             at: CGPoint(x: box.midX, y: box.minY + 31))
            }
        }
        .overlay {
            GeometryReader { proxy in
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local)
                        .onChanged { selectReading(at: $0.location, in: proxy.size) })
            }
            .accessibilityHidden(true)
        }
        .accessibilityLabel("历史曲线")
        .accessibilityValue(readingSummary)
        .accessibilityHint("调整以查看前后测量值")
        .accessibilityAdjustableAction { direction in
            guard !samples.isEmpty else { return }
            switch direction {
            case .increment: selected = min((selected ?? -1) + 1, samples.count - 1)
            case .decrement: selected = max((selected ?? samples.count) - 1, 0)
            @unknown default: break
            }
        }
    }

    private var readingSummary: String {
        guard let selected = selected, samples.indices.contains(selected) else {
            return "\(samples.count) 条历史读数"
        }
        let sample = samples[selected]
        return PlantReadingValue.displayValue(String(sample.value)) + "，" + Self.readingDate.string(from: sample.time)
    }
}
