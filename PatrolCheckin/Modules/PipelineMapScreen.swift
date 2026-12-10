import CoreLocation
import MapKit
import SwiftUI

struct PipelineMapScreen: View {
    @Environment(\.dismiss) private var dismiss
    let unit: String
    let plant: String
    let date: String
    var locationOnly = false

    @State private var map: PipelineMapData?
    @State private var plans: [Shift] = []
    @State private var planID = ""
    @State private var records: [PipelineRecord] = []
    @State private var mapError: String?
    @State private var taskError: String?
    @State private var pointError: String?
    @State private var submitting: String?
    @State private var loading = true
    @State private var loadingRecords = false
    @State private var editingNetwork = false

    private let patrolRoot = "SIPAIIS_Patrol/timeEfficiency"

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: locationOnly ? "厂区位置" : "管网巡检", back: { if submitting == nil { dismiss() } })
            ZStack(alignment: .bottom) {
                Group {
                    if let map {
                        PipelineMap(data: map, completed: Set(records.filter(\.done).map(\.id)))
                            .ignoresSafeArea(edges: .bottom)
                    } else if loading {
                        ProgressView("正在加载管网…")
                    } else if let mapError {
                        VStack(spacing: 10) {
                            Text(mapError).multilineTextAlignment(.center)
                            Button("重试加载地图") { Task { await loadMap() } }
                                .adaptiveGlassButton(prominent: true, tint: C.bar)
                        }
                        .foregroundStyle(.secondary)
                        .padding()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if locationOnly {
                    adaptiveMapBottomPanel {
                        HStack(spacing: 8) {
                            Image(systemName: "mappin.and.ellipse")
                                .foregroundStyle(C.bar)
                            Text(plant).font(.headline)
                            Spacer()
                        }
                    }
                } else {
                    adaptiveMapBottomPanel {
                        planSummaryContent
                    }
                }
            }
        }
        .background(C.bg)
        .navigationBarHidden(true)
        .sheet(isPresented: $editingNetwork) {
            if let map {
                PipelineEditorScreen(plant: plant, assets: map.lines.compactMap(\.editable) + map.points.compactMap(\.editable)) {
                    Task { await loadMap() }
                }
            }
        }
        .task(id: unit) {
            if locationOnly {
                await loadMap()
            } else {
                async let mapLoad: Void = loadMap()
                async let taskLoad: Void = loadPlans()
                _ = await (mapLoad, taskLoad)
            }
        }
        .task(id: planID) {
            if !planID.isEmpty { await loadRecords(for: planID) }
        }
    }

    @ViewBuilder
    private func adaptiveMapBottomPanel<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        if #available(iOS 26.0, *) {
            // iOS 26 / 27: Detached floating Liquid Glass map panel.
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .liquidGlassChrome(in: RoundedRectangle(cornerRadius: 18, style: .continuous), shadowOpacity: 0.14)
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
        } else {
            // iOS 15–25: Classic Apple Maps bottom sheet anchored to bottom safe area with grab handle.
            VStack(spacing: 10) {
                Capsule()
                    .fill(Color(uiColor: .tertiaryLabel).opacity(0.6))
                    .frame(width: 36, height: 4.5)
                content()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 14)
            .background {
                ZStack {
                    RoundCorners(corners: [.topLeft, .topRight], radius: 20).fill(.regularMaterial)
                    RoundCorners(corners: [.topLeft, .topRight], radius: 20).fill(Color(uiColor: .systemBackground).opacity(0.45))
                }
                .shadow(color: .black.opacity(0.12), radius: 14, y: -3)
                .ignoresSafeArea(edges: .bottom)
            }
        }
    }

    private var planSummaryContent: some View {
        VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(plant).font(.headline)
                    Spacer()
                    if let map, map.lines.contains(where: { $0.editable != nil }) || map.points.contains(where: { $0.editable != nil }) {
                        Button("编辑管网") { editingNetwork = true }
                            .font(.subheadline)
                            .disabled(submitting != nil)
                    }
                }
                if plans.isEmpty {
                    Text(taskError ?? (loading ? "正在读取任务…" : "今日暂无管网巡检任务"))
                        .font(.subheadline).foregroundStyle(.secondary)
                } else {
                    Picker("巡检任务", selection: $planID) {
                        ForEach(plans) { plan in
                            Text("\(plan.name)  \(plan.rangeText)").tag(plan.id)
                        }
                    }
                    .pickerStyle(.menu)
                    .disabled(submitting != nil)
                    if loadingRecords { ProgressView("正在读取巡检点…") }
                    if let pointError {
                        Text(pointError).font(.footnote).foregroundStyle(.secondary)
                    }
                    if !records.isEmpty {
                        ScrollView {
                            LazyVStack(alignment: .leading) {
                                ForEach(records) { item in
                                    HStack {
                                        Text(item.id.replacingOccurrences(of: "HLXPA", with: " → "))
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                        if item.done {
                                            Label("已巡检", systemImage: "checkmark.circle.fill")
                                                .foregroundStyle(.green)
                                        } else {
                                            Button(submitting == item.id ? "处理中…" : "现场打卡") {
                                                Task { await checkIn(item) }
                                            }
                                            .disabled(submitting != nil)
                                        }
                                    }
                                    .font(.subheadline)
                                    .frame(minHeight: 34)
                                    Divider()
                                }
                            }
                        }
                        .frame(maxHeight: 150)
                    } else if !loadingRecords && pointError == nil {
                        Text("该任务暂无巡检点").font(.footnote).foregroundStyle(.secondary)
                    }
                }
        }
    }

    private func loadMap() async {
        loading = true
        defer { loading = false }
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_DataCenter/visual/datacenterVisual4Biz/getBizInfoAll.do",
                ["unitId": unit, "tags": "DACCJS,DACCCS", "ng": ""])
            guard let config = Net.objectRows(Net.dict(raw)["result"])?.first else {
                throw APIError.message(Net.message(raw, fallback: "后台未返回厂区地图配置"))
            }
            let coordinate = CLLocationCoordinate2D(latitude: Double(Net.str(config, "lttd")) ?? .nan,
                                                    longitude: Double(Net.str(config, "lgtd")) ?? .nan)
            let hasCoordinate = CLLocationCoordinate2DIsValid(coordinate)
                && (coordinate.latitude != 0 || coordinate.longitude != 0)
            if locationOnly {
                guard hasCoordinate else { throw APIError.message("当前厂区未配置位置") }
                let marker = MKPointAnnotation()
                marker.coordinate = coordinate
                try Task.checkCancellation()
                map = PipelineMapData(center: coordinate, lines: [],
                    points: [.init(id: unit, name: plant, shapes: [marker])])
                mapError = nil
                return
            }
            let linePath = Net.str(config, "LINE_MAP_URL")
            let pointPath = Net.str(config, "POINT_MAP_URL")
            let line = try PipelineMapData.layer(linePath)
            let point = try PipelineMapData.layer(pointPath)
            guard line != nil || point != nil else {
                throw APIError.message("该厂区尚未配置管网图层")
            }
            async let lineFeatures = PipelineMapData.features(line, kind: .line, servicePath: linePath)
            async let pointFeatures = PipelineMapData.features(point, kind: .point, servicePath: pointPath)
            let features = try await (lineFeatures, pointFeatures)
            try Task.checkCancellation()
            map = PipelineMapData(
                center: hasCoordinate ? coordinate : nil,
                lines: features.0, points: features.1
            )
            mapError = nil
        } catch {
            if !Task.isCancelled { mapError = error.localizedDescription }
        }
    }

    private func loadPlans() async {
        do {
            let raw = try await Net.shared.postWithQueryItems(
                "\(patrolRoot)/patrolRecord/getPatrolRecordByDay4Gis.do",
                ["unitId": unit, "type": "G", "patrolDate": date, "ng": ""], readOnly: true)
            guard let rows = Net.objectRows(Net.dict(raw)["result"]) else {
                throw APIError.message(Net.message(raw, fallback: "后台未返回管网任务"))
            }
            try Task.checkCancellation()
            plans = rows.compactMap { row in
                let id = Net.str(row, "id")
                guard !id.isEmpty else { return nil }
                return Shift(id: id, name: Net.str(row, "name"),
                             start: Net.str(row, "startTime"), end: Net.str(row, "endTime"),
                             resultId: "", serverStatus: Net.str(row, "status"), patrolType: "G")
            }
            planID = plans.first { $0.phase(at: Date()) == .active }?.id ?? plans.first?.id ?? ""
        } catch {
            if !Task.isCancelled { taskError = error.localizedDescription }
        }
    }

    private func loadRecords(for id: String) async {
        loadingRecords = true
        records = []
        pointError = nil
        defer { if planID == id { loadingRecords = false } }
        do {
            let raw = try await Net.shared.postWithQueryItems(
                "\(patrolRoot)/patrolPoint/getPatrolPointForRecord.do",
                ["patrolRecordId": id], readOnly: true)
            guard let rows = Net.objectRows(Net.dict(raw)["result"]) else {
                throw APIError.message(Net.message(raw, fallback: "后台未返回任务巡检点"))
            }
            try Task.checkCancellation()
            guard planID == id else { return }
            var seen: Set<String> = []
            records = rows.compactMap { row in
                let id = Net.str(row, "patrolPointId")
                guard !id.isEmpty, seen.insert(id).inserted else { return nil }
                return PipelineRecord(id: id, done: Net.str(row, "status") == "已巡检")
            }
        } catch {
            if !Task.isCancelled, planID == id { pointError = error.localizedDescription }
        }
    }

    private func checkIn(_ item: PipelineRecord) async {
        guard submitting == nil, !item.done,
              let plan = plans.first(where: { $0.id == planID }) else { return }
        if let restriction = plan.checkInRestriction(at: Date()) { pointError = restriction; return }
        guard let coordinates = map?.lines.first(where: { $0.id == item.id })?.center else {
            pointError = "该巡检点在管线图层中没有匹配坐标"
            return
        }
        submitting = item.id
        pointError = nil
        defer { submitting = nil }
        do {
            let fix = try await PatrolSubmissionLocation().read()
            let current = CLLocation(latitude: fix.coordinate.latitude, longitude: fix.coordinate.longitude)
            let target = CLLocation(latitude: coordinates.latitude, longitude: coordinates.longitude)
            guard current.distance(from: target) < 80 else {
                throw APIError.message("请到巡检点 80 米以内再打卡")
            }
            guard planID == plan.id else { return }
            if let restriction = plan.checkInRestriction(at: Date()) { throw APIError.message(restriction) }
            let raw = try await Net.shared.postWithQueryItems(
                "\(patrolRoot)/patrolRecord/updatePatrolPoint4GIS.do",
                ["patrolRecordId": plan.id, "patrolPointId": item.id], readOnly: false)
            guard Net.str(Net.dict(raw), "code") == "1" else {
                throw APIError.message(Net.message(raw, fallback: "后台未确认管网打卡"))
            }
            if let index = records.firstIndex(where: { $0.id == item.id }) { records[index].done = true }
        } catch {
            pointError = error.localizedDescription
        }
    }
}

private struct PipelineRecord: Identifiable {
    let id: String
    var done: Bool
}

private struct PipelineMapData {
    struct Feature {
        let id: String
        let name: String
        let shapes: [MKShape]
        var editable: PipelineEditableAsset? = nil

        var center: CLLocationCoordinate2D? {
            let bounds = shapes.compactMap { ($0 as? MKOverlay)?.boundingMapRect }
                .reduce(MKMapRect.null) { $0.union($1) }
            guard !bounds.isNull else { return nil }
            return MKMapPoint(x: bounds.midX, y: bounds.midY).coordinate
        }
    }

    let id = UUID()
    let center: CLLocationCoordinate2D?
    let lines: [Feature]
    let points: [Feature]

    static func layer(_ value: String) throws -> URL? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let base = URL(string: Net.server),
              !trimmed.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              !trimmed.contains("://") else {
            throw APIError.message("后台返回了无法识别的管网图层")
        }
        return base.appendingPathComponent("arcgis/rest/services")
            .appendingPathComponent(trimmed)
            .appendingPathComponent("FeatureServer/0/query")
    }

    static func features(_ layer: URL?, kind: PipelineEditableAsset.Kind, servicePath: String) async throws -> [Feature] {
        guard let layer, var url = URLComponents(url: layer, resolvingAgainstBaseURL: false) else { return [] }
        url.queryItems = ["where": "1=1", "outFields": "*", "outSR": "4326", "f": "geojson"]
            .map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let request = url.url else { throw APIError.message("管网图层地址无效") }
        let (data, response) = try await URLSession.shared.data(from: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw APIError.message("无法读取 ArcGIS 管网图层")
        }
        let decoder = MKGeoJSONDecoder()
        let decoded = try decoder.decode(data)
        let serviceName = servicePath.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "/", maxSplits: 1).last.map(String.init) ?? ""
        return decoded.compactMap { object in
            guard let feature = object as? MKGeoJSONFeature else { return nil }
            let fields = feature.properties.flatMap { try? JSONSerialization.jsonObject(with: $0) }
            let row = Net.dict(fields)
            let start = Net.str(row, "SP_NAME")
            let end = Net.str(row, "EP_NAME")
            let lineName = Net.str(row, "PIPE_NAME")
            let name = lineName.isEmpty ? Net.str(row, "POINT_NAME") : lineName
            let key = start.isEmpty || end.isEmpty ? Net.str(row, "POINT_CODE") : "\(start)HLXPA\(end)"
            let objectID = Net.str(row, "OBJECTID")
            let editable = !serviceName.isEmpty && Int(objectID).map { $0 > 0 } == true
                ? PipelineEditableAsset(kind: kind, table: serviceName, objectID: objectID, attributes: row)
                : nil
            return Feature(id: key, name: name, shapes: feature.geometry, editable: editable)
        }
    }
}

private struct PipelineMap: UIViewRepresentable {
    let data: PipelineMapData
    let completed: Set<String>

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MKMapView {
        let view = MKMapView()
        view.delegate = context.coordinator
        view.pointOfInterestFilter = .excludingAll
        return view
    }

    static func dismantleUIView(_ uiView: MKMapView, coordinator: Coordinator) {
        uiView.delegate = nil
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        let coordinator = context.coordinator
        let initial = coordinator.lastID != data.id
        guard initial || coordinator.completed != completed else { return }
        coordinator.lastID = data.id
        coordinator.completed = completed
        coordinator.completedOverlays = []
        map.removeOverlays(map.overlays)
        map.removeAnnotations(map.annotations)
        for feature in data.lines + data.points {
            for shape in feature.shapes {
                if let overlay = shape as? MKOverlay {
                    if completed.contains(feature.id) { coordinator.completedOverlays.insert(ObjectIdentifier(overlay)) }
                    map.addOverlay(overlay)
                } else if let marker = shape as? MKPointAnnotation {
                    marker.title = feature.name
                    map.addAnnotation(marker)
                }
            }
        }
        if initial {
            let bounds = map.overlays.map(\.boundingMapRect).reduce(MKMapRect.null) { $0.union($1) }
            if !bounds.isNull && !bounds.isEmpty {
                map.setVisibleMapRect(bounds, edgePadding: UIEdgeInsets(top: 30, left: 30, bottom: 30, right: 30),
                                      animated: false)
            } else if let center = data.center {
                map.setRegion(MKCoordinateRegion(center: center, latitudinalMeters: 1200,
                                                 longitudinalMeters: 1200), animated: false)
            }
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var lastID: UUID?
        var completed: Set<String> = []
        var completedOverlays: Set<ObjectIdentifier> = []

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            let color: UIColor = completedOverlays.contains(ObjectIdentifier(overlay)) ? .systemGreen : .systemBlue
            if let line = overlay as? MKPolyline {
                let renderer = MKPolylineRenderer(polyline: line)
                renderer.strokeColor = color
                renderer.lineWidth = 4
                return renderer
            }
            if let lines = overlay as? MKMultiPolyline {
                let renderer = MKMultiPolylineRenderer(multiPolyline: lines)
                renderer.strokeColor = color
                renderer.lineWidth = 4
                return renderer
            }
            return MKOverlayRenderer(overlay: overlay)
        }
    }
}
