import SwiftUI

struct ProductionMonitoringScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.scenePhase) private var scenePhase
    @State private var tab = 0
    @State private var groups: [FormOption] = []
    @State private var group = ""
    @State private var centralPoints: [Reading] = []
    @State private var centralLoading = false
    @State private var centralError: String?
    @State private var sectionCode = ""
    @State private var signal = ""
    @State private var sections: [FormOption] = []
    @State private var points: [Reading] = []
    @State private var page = 0
    @State private var more = false
    @State private var loading = false
    @State private var error: String?
    @State private var sectionError: String?
    @State private var requestNumber = 0
    @State private var sectionsLoaded = false

    private struct PointFilter: Equatable {
        let unit: String
        let section: String
        let signal: String
        let refresh: Int
    }

    private var filter: PointFilter {
        PointFilter(unit: app.unit, section: sectionCode, signal: signal, refresh: app.foregroundRefresh)
    }

    private struct LiveFilter: Equatable {
        let active: Bool
        let tab: Int
        let group: String
        let points: PointFilter
    }

    private var liveFilter: LiveFilter {
        LiveFilter(active: scenePhase == .active && app.tab == 2 && !app.isAggregateUnit,
                   tab: tab, group: group, points: filter)
    }

    private struct Reading: Identifiable {
        let id: String
        let name: String
        let value: String
        let digital: Bool
    }

    var body: some View {
        if app.isAggregateUnit {
            ProductionBoardScreen(embedded: true)
        } else {
            singlePlantBody
        }
    }

    private var singlePlantBody: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "生产监视", trailing: AnyView(
                NavigationLink {
                    ProductionBoardScreen()
                } label: {
                    HeaderGlassPill {
                        Text("生产看板")
                            .font(.caption.weight(.medium))
                            .foregroundColor(.white)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                    }
                    .frame(minHeight: 44)
                }
            ))
            MonitoringTabs(titles: ["集控监视", "所有点"], selection: $tab)
            if tab == 0 {
                centralMonitoring
            } else {
                AdaptiveGlassContainer(spacing: 10) {
                    HStack(spacing: 10) {
                        Picker("工艺段", selection: $sectionCode) {
                            if sections.isEmpty { Text("工艺段").tag("") }
                            ForEach(sections) { section in Text(section.name).tag(section.id) }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .accessibilityLabel("工艺段")
                        .frame(maxWidth: .infinity, minHeight: 38)
                        .adaptiveInputControl(in: Capsule(), legacyCornerRadius: 10)

                        Picker("信号类型", selection: $signal) {
                            Text("全部信号").tag("")
                            ForEach(["AI", "DI", "AO", "DO"], id: \.self) { type in
                                Text(type).tag(type)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .accessibilityLabel("信号类型")
                        .frame(maxWidth: .infinity, minHeight: 38)
                        .adaptiveInputControl(in: Capsule(), legacyCornerRadius: 10)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
                .disabled(!sectionsLoaded)
                List {
                    if let sectionError = sectionError {
                        Text(sectionError).foregroundColor(.red)
                        Button("重试读取工艺段") { Task { await loadSections() } }
                    }
                    if let error = error {
                        Text(error).foregroundColor(.red)
                        Button("重试") { Task { await load(page: 1) } }
                    } else if sectionsLoaded && points.isEmpty && !loading {
                        Text("暂无测点").foregroundColor(.secondary)
                    }
                    ForEach(points) { point in
                        readingLink(point)
                    }
                    if loading { ProgressView() }
                    if more && !loading {
                        Button("加载更多") { Task { await load(page: page + 1) } }
                    }
                }
                .listStyle(.plain)
                .softScrollEdges(.vertical)
                .refreshable { await load(page: 1) }
                .task(id: filter) { await load(page: 1) }
            }
        }
        .task(id: app.unit) {
            async let allPointOptions: Void = loadSections()
            async let centralOptions: Void = loadGroups()
            _ = await (allPointOptions, centralOptions)
        }
        .onChange(of: app.foregroundRefresh) { _ in
            if tab == 0 && groups.isEmpty {
                Task { await loadGroups() }
            } else if tab == 1 && !sectionsLoaded {
                Task { await loadSections() }
            }
        }
        .task(id: liveFilter) {
            let activeFilter = liveFilter
            guard activeFilter.active else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { return }
                guard activeFilter == liveFilter else { return }
                if activeFilter.tab == 0 && !centralLoading {
                    await loadGroupPoints(quiet: true)
                } else if activeFilter.tab == 1 && !loading {
                    await load(page: 1, quiet: true)
                }
            }
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea(edges: .bottom))
        .navigationBarHidden(true)
    }

    private var centralMonitoring: some View {
        VStack(spacing: 0) {
            Picker("监视范围", selection: $group) {
                if groups.isEmpty { Text("暂无监视范围").tag("") }
                ForEach(groups) { item in Text(item.name).tag(item.id) }
            }
            .pickerStyle(.menu)
            .frame(maxWidth: .infinity, minHeight: 38)
            .adaptiveInputControl(in: Capsule(), legacyCornerRadius: 10)
            .padding(.horizontal, 14)
            .padding(.bottom, 8)
            List {
                if centralLoading { ProgressView() }
                if let error = centralError {
                    Text(error).foregroundColor(.secondary)
                    Button("重试") { Task { await loadGroups() } }
                } else if !centralLoading && centralPoints.isEmpty {
                    Text("暂无测点").foregroundColor(.secondary)
                }
                ForEach(centralPoints) { readingLink($0) }
            }
            .listStyle(.plain)
            .softScrollEdges(.vertical)
            .refreshable { await loadGroupPoints() }
        }
        .task(id: [group, String(app.foregroundRefresh)]) { await loadGroupPoints() }
    }

    private func readingLink(_ point: Reading) -> some View {
        NavigationLink {
            PointHistoryScreen(pointId: point.id, pointName: point.name)
        } label: {
            HStack(spacing: 9) {
                PlantReadingIcon(name: point.name)
                Text(point.name)
                Spacer()
                PlantReadingValue(name: point.name, value: point.value, digital: point.digital)
            }
            .frame(minHeight: 38)
        }
    }

    private func loadGroups() async {
        centralError = nil
        do {
            let response = try await Net.shared.query(
                "SIPAIIS_DataCenter/work/scadaPic/getlist4Combo.do",
                ["companyId": app.unit, "type": "1"])
            try Task.checkCancellation()
            guard let rows = Net.objectRows(response) else {
                throw APIError.message(Net.message(response, fallback: "监视范围加载失败"))
            }
            groups = rows.compactMap { item in
                let id = Net.str(item, "id")
                let name = Net.str(item, "text")
                guard !id.isEmpty, !name.isEmpty, FormOption.showsProcessItem(name) else { return nil }
                return FormOption(id: id, name: name)
            }
            let newGroup = groups.contains { $0.id == group } ? group : groups.first?.id ?? ""
            if group == newGroup { await loadGroupPoints() }
            else { group = newGroup }
        } catch {
            if !Task.isCancelled { centralError = error.localizedDescription }
        }
    }

    private func loadGroupPoints(quiet: Bool = false) async {
        let requestedGroup = group
        guard !requestedGroup.isEmpty else {
            centralPoints = []
            centralLoading = false
            return
        }
        if !quiet { centralLoading = true; centralError = nil }
        defer { if requestedGroup == group { centralLoading = false } }
        do {
            let response = try await Net.shared.query(
                "SIPAIIS_DataCenter/work/scadaPic/getMPointList.do",
                ["companyId": app.unit, "pid": requestedGroup])
            try Task.checkCancellation()
            guard requestedGroup == group else { return }
            guard let rows = Net.objectRows(response) else {
                throw APIError.message(Net.message(response, fallback: "测点加载失败"))
            }
            centralPoints = rows.compactMap { item in
                makeReading(Net.dict(item["mPoint"]))
            }
            centralError = nil
        } catch {
            if !Task.isCancelled && (!quiet || centralPoints.isEmpty) { centralError = error.localizedDescription }
        }
    }

    private func makeReading(_ row: [String: Any], sectionName: String = "") -> Reading? {
        let id = Net.str(row, "id")
        guard !id.isEmpty else { return nil }
        let name = Net.str(row, "parmname").replacingOccurrences(of: "入水", with: "进水")
        guard FormOption.showsProcessItem(name) else { return nil }
        let location = sectionName.replacingOccurrences(of: "入水", with: "进水")
        let direction = ["进水", "出水"].filter { location.contains($0) }
        let label = direction.count == 1 && !name.contains("进水") && !name.contains("出水") && !name.isEmpty
            ? direction[0] + name : name
        let value = PlantReadingValue.clean(Net.str(row, "parmvalue"))
        let kind = Net.str(row, "signaltype")
        let signalType = (kind.isEmpty ? Net.str(row, "signalType") : kind).uppercased()
        let digital = signalType == "DI" || signalType == "DO"
        return Reading(id: id, name: label.isEmpty ? id : label,
                       value: digital || value.isEmpty ? value : value + PlantReadingValue.clean(Net.str(row, "unit")),
                       digital: digital)
    }

    private func load(page requestedPage: Int, quiet: Bool = false) async {
        let current = filter
        guard !current.section.isEmpty, requestedPage == 1 || !loading else { return }
        requestNumber += 1
        let request = requestNumber
        if requestedPage == 1 && !quiet {
            points = []
            page = 0
            more = false
        }
        if !quiet { loading = true }
        defer { if requestNumber == request { loading = false } }
        if !quiet { error = nil }
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_DataCenter/work/processSection/getMPointByProcessSection4APP.do",
                ["bizid": current.unit, "processSectionCode": current.section,
                 "page": String(requestedPage), "rows": "20", "sort": "ParmName", "signaltype": current.signal])
            try Task.checkCancellation()
            guard requestNumber == request, filter == current else { return }
            let root = Net.dict(raw)
            let result = Net.dict(root["result"])
            let payload = result["list"] ?? result["rows"] ?? root["rows"] ?? root["result"] ?? raw
            guard let rows = Net.objectRows(payload) else {
                throw APIError.message("服务未返回测点列表")
            }
            let sectionName = sections.first { $0.id == current.section }?.name ?? ""
            let decoded = rows.compactMap { makeReading($0, sectionName: sectionName) }
            if quiet && page > 1 {
                let updates = Dictionary(decoded.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                points = points.map { updates[$0.id] ?? $0 }
                error = nil
                return
            }
            if quiet { points = [] }
            var ids = Set(points.map(\.id))
            for point in decoded where ids.insert(point.id).inserted {
                points.append(point)
            }
            page = requestedPage
            let total = Net.int(result, "total")
            more = !rows.isEmpty && (total > 0 ? requestedPage * 20 < total : rows.count == 20)
            error = nil
        } catch {
            if !Task.isCancelled && requestNumber == request && (!quiet || points.isEmpty) { self.error = error.localizedDescription }
        }
    }

    private func loadSections() async {
        sectionError = nil
        sectionsLoaded = false
        do {
            let raw = try await Net.shared.query("SIPAIIS_DataCenter/work/processSection/getlist.do",
                ["unitId": app.unit, "page": "1", "rows": "1000"])
            try Task.checkCancellation()
            let root = Net.dict(raw)
            let records = root["rows"] ?? Net.dict(root["result"])["rows"] ?? root["result"] ?? raw
            guard let rows = Net.objectRows(records) else {
                throw APIError.message("服务未返回工艺段列表")
            }
            sections = rows.compactMap { row in
                let code = Net.str(row, "code")
                let name = Net.str(row, "name")
                guard !code.isEmpty, !name.isEmpty, FormOption.showsProcessItem(name) else { return nil }
                return FormOption(id: code, name: name)
            }
            if !sections.contains(where: { $0.id == sectionCode }) {
                sectionCode = sections.first?.id ?? ""
            }
            sectionsLoaded = true
            if sections.isEmpty { sectionError = "后台未返回可用工艺段。" }
        } catch {
            if !Task.isCancelled { sectionError = error.localizedDescription }
        }
    }
}



struct MonitoringTabs: View {
    let titles: [String]
    @Binding var selection: Int
    var horizontalPadding: CGFloat = 14
    @Namespace private var tabNamespace

    var body: some View {
        Group {
            if #available(iOS 26.0, *) {
                // iOS 26 / 27: Liquid Glass capsule segmented control.
                AdaptiveGlassContainer(spacing: 6) {
                    HStack(spacing: 4) {
                        ForEach(titles.indices, id: \.self) { index in
                            let isSelected = index == selection
                            Button {
                                guard selection != index else { return }
                                Haptics.selection()
                                selection = index
                            } label: {
                                Text(titles[index])
                                    .font(.subheadline.weight(isSelected ? .semibold : .medium))
                                    .foregroundColor(isSelected ? .white : .secondary)
                                    .frame(maxWidth: .infinity, minHeight: 34)
                                    .background {
                                        if isSelected {
                                            Capsule()
                                                .fill(C.bar)
                                                .matchedGeometryEffect(id: "monitoringTab", in: tabNamespace)
                                        }
                                    }
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.97))
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                    }
                    .padding(4)
                    .liquidGlassChrome(in: Capsule(), shadowOpacity: 0.06)
                }
            } else {
                // iOS 15–25: Classic Apple native UISegmentedControl aesthetic (soft gray track + crisp elevated white thumb).
                HStack(spacing: 2) {
                    ForEach(titles.indices, id: \.self) { index in
                        let isSelected = index == selection
                        Button {
                            guard selection != index else { return }
                            Haptics.selection()
                            selection = index
                        } label: {
                            Text(titles[index])
                                .font(.subheadline.weight(isSelected ? .semibold : .medium))
                                .foregroundColor(isSelected ? C.bar : .secondary)
                                .frame(maxWidth: .infinity, minHeight: 32)
                                .background {
                                    if isSelected {
                                        RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                                            .fill(Color.white)
                                            .shadow(color: .black.opacity(0.08), radius: 3, y: 1)
                                            .matchedGeometryEffect(id: "monitoringTab", in: tabNamespace)
                                    }
                                }
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.97))
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
                .padding(3)
                .background(Color(uiColor: .secondarySystemFill), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            }
        }
        .animation(.spring(response: 0.26, dampingFraction: 0.84), value: selection)
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, 8)
    }
}
