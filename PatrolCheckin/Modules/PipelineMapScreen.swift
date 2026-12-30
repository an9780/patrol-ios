import CoreLocation
import MapKit
import SwiftUI
import UIKit

// MARK: - 管网几何测距与坐标校验工具（支持真实点到折线/多边形最小大地距离）

enum PipelineGeometry {
    nonisolated static func isValidNonZeroCoordinate(_ c: CLLocationCoordinate2D) -> Bool {
        CLLocationCoordinate2DIsValid(c)
            && c.latitude.isFinite && c.longitude.isFinite
            && (abs(c.latitude) > 1e-6 || abs(c.longitude) > 1e-6)
    }

    /// 过滤 (0,0)/NaN 并纠正明显经纬度颠倒的坐标
    nonisolated static func sanitizeCoordinate(_ c: CLLocationCoordinate2D) -> CLLocationCoordinate2D? {
        guard c.latitude.isFinite, c.longitude.isFinite else { return nil }
        if isValidNonZeroCoordinate(c) { return c }
        let swapped = CLLocationCoordinate2D(latitude: c.longitude, longitude: c.latitude)
        if isValidNonZeroCoordinate(swapped) { return swapped }
        return nil
    }

    /// 计算当前位置到管线折线 / 多边形 / 中心点的真实最小大地距离（米）
    nonisolated static func minimumDistanceMeters(
        from origin: CLLocationCoordinate2D,
        toPolylines polylines: [[CLLocationCoordinate2D]] = [],
        polygons: [[CLLocationCoordinate2D]] = [],
        fallbackCenter: CLLocationCoordinate2D? = nil
    ) -> CLLocationDistance? {
        guard isValidNonZeroCoordinate(origin) else { return nil }
        let originMP = MKMapPoint(origin)
        var best: CLLocationDistance = .greatestFiniteMagnitude

        for ring in polygons where ring.count >= 3 {
            if pointInPolygon(origin, ring: ring) {
                return 0
            }
            for i in 0..<ring.count {
                let a = ring[i]
                let b = ring[(i + 1) % ring.count]
                guard isValidNonZeroCoordinate(a), isValidNonZeroCoordinate(b) else { continue }
                let d = pointToSegmentMeters(originMP, MKMapPoint(a), MKMapPoint(b))
                if d.isFinite && d >= 0 && d < best { best = d }
            }
        }

        for line in polylines where !line.isEmpty {
            if line.count == 1 {
                if isValidNonZeroCoordinate(line[0]) {
                    let d = originMP.distance(to: MKMapPoint(line[0]))
                    if d.isFinite && d >= 0 && d < best { best = d }
                }
            } else {
                for i in 0..<(line.count - 1) {
                    let a = line[i]
                    let b = line[i + 1]
                    guard isValidNonZeroCoordinate(a), isValidNonZeroCoordinate(b) else { continue }
                    let d = pointToSegmentMeters(originMP, MKMapPoint(a), MKMapPoint(b))
                    if d.isFinite && d >= 0 && d < best { best = d }
                }
            }
        }

        if best < .greatestFiniteMagnitude {
            return best
        }
        if let center = fallbackCenter, isValidNonZeroCoordinate(center) {
            let d = CLLocation(latitude: origin.latitude, longitude: origin.longitude)
                .distance(from: CLLocation(latitude: center.latitude, longitude: center.longitude))
            if d.isFinite && d >= 0 { return d }
        }
        return nil
    }

    private nonisolated static func pointToSegmentMeters(_ p: MKMapPoint, _ a: MKMapPoint, _ b: MKMapPoint) -> CLLocationDistance {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let lenSq = dx * dx + dy * dy
        guard lenSq > 1e-9 else { return p.distance(to: a) }
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lenSq))
        let closest = MKMapPoint(x: a.x + t * dx, y: a.y + t * dy)
        return p.distance(to: closest)
    }

    private nonisolated static func pointInPolygon(_ p: CLLocationCoordinate2D, ring: [CLLocationCoordinate2D]) -> Bool {
        var inside = false
        var j = ring.count - 1
        for i in 0..<ring.count {
            let xi = ring[i].longitude, yi = ring[i].latitude
            let xj = ring[j].longitude, yj = ring[j].latitude
            let crosses = ((yi > p.latitude) != (yj > p.latitude))
            if crosses {
                let xIntersect = (xj - xi) * (p.latitude - yi) / ((yj - yi) == 0 ? 1e-12 : (yj - yi)) + xi
                if p.longitude < xIntersect { inside.toggle() }
            }
            j = i
        }
        return inside
    }
}

// MARK: - 实时定位追踪（用于管网地图当前位置蓝点与巡检点距离测算）

@MainActor
private final class PipelineLocationTracker: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published private(set) var currentLocation: CLLocation?
    @Published private(set) var authorizationStatus: CLAuthorizationStatus
    @Published private(set) var accuracyAuthorization: CLAccuracyAuthorization
    nonisolated(unsafe) private let manager = CLLocationManager()
    private var isTracking = false

    override init() {
        self.authorizationStatus = manager.authorizationStatus
        self.accuracyAuthorization = manager.accuracyAuthorization
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        // 2m filter balances crisp manhole proximity check-in with low idle SwiftUI rebuild frequency
        manager.distanceFilter = 2.0
    }

    deinit {
        manager.stopUpdatingLocation()
        manager.delegate = nil
    }

    func start() {
        isTracking = true
        let status = manager.authorizationStatus
        authorizationStatus = status
        accuracyAuthorization = manager.accuracyAuthorization
        if status == .notDetermined {
            manager.requestWhenInUseAuthorization()
        } else if status == .authorizedWhenInUse || status == .authorizedAlways {
            manager.startUpdatingLocation()
        }
    }

    func stop() {
        isTracking = false
        manager.stopUpdatingLocation()
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        let accuracy = manager.accuracyAuthorization
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.authorizationStatus = status
            self.accuracyAuthorization = accuracy
            guard self.isTracking else { return }
            if status == .authorizedWhenInUse || status == .authorizedAlways {
                self.manager.startUpdatingLocation()
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let latest = locations.last, latest.horizontalAccuracy >= 0 else { return }
        Task { @MainActor [weak self] in
            guard let self, self.isTracking else { return }
            self.currentLocation = latest
            PatrolSubmissionLocation.recordExternalFix(latest)
        }
    }
}

private enum PipelineMapLayerStyle: Int, CaseIterable {
    case standard = 0
    case hybrid = 1
    case satellite = 2

    var title: String {
        switch self {
        case .standard:  return "标准"
        case .hybrid:    return "混合"
        case .satellite: return "卫星"
        }
    }

    var icon: String {
        switch self {
        case .standard:  return "map"
        case .hybrid:    return "globe.asia.australia.fill"
        case .satellite: return "camera.aperture"
        }
    }

    var mkMapType: MKMapType {
        switch self {
        case .standard:  return .standard
        case .hybrid:    return .hybrid
        case .satellite: return .satellite
        }
    }

    var next: Self {
        Self(rawValue: (rawValue + 1) % Self.allCases.count) ?? .standard
    }
}

private struct PipelineFocusCommand: Equatable {
    let id = UUID()
    let coordinate: CLLocationCoordinate2D?
    let spanMeters: Double
    let fitAll: Bool
    var focusUser = false

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
}

private enum PlantCoordinateDatum: String, CaseIterable, Identifiable {
    case wgs84
    case gcj02
    case bd09

    var id: Self { self }

    var title: String {
        switch self {
        case .wgs84: return "标准 GPS (WGS-84)"
        case .gcj02: return "高德/火星 (GCJ-02)"
        case .bd09:  return "百度坐标 (BD-09)"
        }
    }

    var shortTitle: String {
        switch self {
        case .wgs84: return "标准GPS"
        case .gcj02: return "高德坐标"
        case .bd09:  return "百度坐标"
        }
    }

    func toMapDisplay(_ raw: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        switch self {
        case .wgs84: return PatrolLocationFix.wgs84ToGcj02(raw)
        case .gcj02: return raw
        case .bd09:  return PatrolLocationFix.bd09ToGcj02(raw)
        }
    }

    func toWGS84(_ raw: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        switch self {
        case .wgs84: return raw
        case .gcj02: return PatrolLocationFix.gcj02ToWgs84(raw)
        case .bd09:  return PatrolLocationFix.gcj02ToWgs84(PatrolLocationFix.bd09ToGcj02(raw))
        }
    }

    static func saved(for unit: String) -> Self {
        guard !unit.isEmpty,
              let raw = UserDefaults.standard.string(forKey: "pipeline.plantDatum.\(unit)"),
              let value = Self(rawValue: raw) else { return .wgs84 }
        return value
    }

    static func save(_ datum: Self, for unit: String) {
        guard !unit.isEmpty else { return }
        UserDefaults.standard.set(datum.rawValue, forKey: "pipeline.plantDatum.\(unit)")
    }
}

private enum PlantCustomPinStore {
    private static func key(for unit: String) -> String { "pipeline.customPlantPin.\(unit)" }

    static func saved(for unit: String) -> CLLocationCoordinate2D? {
        guard !unit.isEmpty,
              let raw = UserDefaults.standard.string(forKey: key(for: unit)) else { return nil }
        let parts = raw.split(separator: ",")
        guard parts.count == 2,
              let lat = Double(parts[0]),
              let lon = Double(parts[1]) else { return nil }
        let coord = CLLocationCoordinate2D(latitude: lat, longitude: lon)
        return PipelineGeometry.isValidNonZeroCoordinate(coord) ? coord : nil
    }

    static func save(_ gcj02: CLLocationCoordinate2D, for unit: String) {
        guard !unit.isEmpty, PipelineGeometry.isValidNonZeroCoordinate(gcj02) else { return }
        UserDefaults.standard.set("\(gcj02.latitude),\(gcj02.longitude)", forKey: key(for: unit))
    }

    static func clear(for unit: String) {
        guard !unit.isEmpty else { return }
        UserDefaults.standard.removeObject(forKey: key(for: unit))
    }
}

private struct MapNavigationTarget {
    let name: String
    let gcjCoordinate: CLLocationCoordinate2D
}

// MARK: - 管网巡检 / 厂区位置主界面

struct PipelineMapScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let unit: String
    let plant: String
    let date: String
    let locationOnly: Bool

    @StateObject private var locationTracker = PipelineLocationTracker()
    @State private var selectedDate: Date
    @State private var isScreenVisible = false
    @State private var hasCurrentPlanRemarks = false
    @State private var confirmDiscardFailedPhotos = false
    @State private var pendingActionAfterDiscardPhotos: (() -> Void)?

    init(unit: String, plant: String, date: String, locationOnly: Bool = false) {
        self.unit = unit
        self.plant = plant
        self.date = date
        self.locationOnly = locationOnly
        _selectedDate = State(initialValue: Self.dayFormatter.date(from: date) ?? Date())
    }
    @State private var mapStyle: PipelineMapLayerStyle = .hybrid
    @State private var showPipePoints = false
    @State private var focusCommand: PipelineFocusCommand?
    @State private var map: PipelineMapData?
    @State private var plans: [Shift] = []
    @State private var planID = ""
    @State private var records: [PipelineRecord] = []
    @State private var recordFilter = 0 // 0 全部, 1 待检, 2 已检
    @State private var panelExpanded = true
    @State private var selectedFeature: PipelineMapData.Feature?
    @State private var mapError: String?
    @State private var taskError: String?
    @State private var pointError: String?
    @State private var submitting: String?
    @State private var submittingShift = false
    @State private var confirmShiftSubmit = false
    @State private var loading = true
    @State private var inFlightRecordPlanID = ""
    @State private var loadingPlans = false
    @State private var loadingRecords = false
    private enum MapRoute: Identifiable {
        case editNetwork
        case editAsset(PipelineEditableAsset)
        case report
        var id: String {
            switch self {
            case .editNetwork: return "edit-network"
            case .editAsset(let asset): return "edit-asset-\(asset.id)"
            case .report: return "report"
            }
        }
    }

    @State private var activeRoute: MapRoute?
    @State private var showRemarks = false
    private struct PhotoReviewBatch: Identifiable {
        let id = UUID()
        let drafts: [UploadPhotoDraft]
    }
    @State private var showCamera = false
    @State private var showLibrary = false
    @State private var photoSheetDismissed = true
    @State private var pendingPhotoReview: [UploadPhotoDraft]?
    @State private var activePhotoReview: PhotoReviewBatch?
    @State private var uploadedAssetIDs: Set<String> = []
    @State private var uploadedFingerprints: Set<String> = []
    @State private var failedUploadPhotos: [UploadPhotoDraft] = []
    @State private var importingPhotoCount = 0
    @State private var uploadingPhotos = false
    @State private var uploadingPhotoStep = 0
    @State private var uploadingPhotoCount = 0
    @State private var uploadedPhotoCount = 0
    @State private var remarksRevision = 0
    @State private var lastLoadedMapUnit = ""
    @State private var lastLoadedPlanKey = ""
    @State private var lastLoadedRecordPlanID = ""
    @State private var mapRequestID = UUID()
    @State private var planRequestID = UUID()
    @State private var recordRequestID = UUID()
    @State private var plantDatum: PlantCoordinateDatum = .wgs84
    @State private var showPlantPinCallout = false
    @State private var isPickingPlantPin = false
    @State private var hasCustomPlantPin = false
    @State private var navTarget: MapNavigationTarget?
    @State private var showNavChooser = false
    @State private var legendHeight: CGFloat = 50

    private struct LegendHeightKey: PreferenceKey {
        static var defaultValue: CGFloat = 0
        static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
            let next = nextValue()
            if next > 0 { value = next }
        }
    }

    private static let imageryGlassTint = Color(red: 0.06, green: 0.09, blue: 0.16).opacity(0.70)
    private static let imageryGlassFallback = Color(red: 0.06, green: 0.09, blue: 0.16).opacity(0.86)

    private var isImageryMap: Bool {
        map != nil && (mapStyle == .hybrid || mapStyle == .satellite)
    }

    // 卫星/混合图层的深色液态玻璃面板统一显式高对比配色（避免 iOS 26 .glassEffect 内动态 UIColor 回落为浅色黑字）
    private var panelPrimaryText: Color { isImageryMap ? .white : C.text }
    private var panelBodyText: Color { isImageryMap ? Color.white.opacity(0.92) : C.bodyText }
    private var panelSubText: Color { isImageryMap ? Color.white.opacity(0.76) : C.sub }
    private var panelAccentText: Color { isImageryMap ? Color(hex: 0x7FB2FF) : C.barAccent }
    private var panelGreenText: Color { isImageryMap ? Color(hex: 0x4ADE80) : C.okGreen }
    private var panelErrorText: Color { isImageryMap ? Color(hex: 0xFCA5A5) : C.errorText }
    private var panelChipBg: Color {
        isImageryMap ? Color.white.opacity(0.16)
            : (colorScheme == .dark ? C.cardBg.opacity(0.78) : Color.black.opacity(0.075))
    }
    private var panelTrackBg: Color { isImageryMap ? Color.white.opacity(0.18) : C.trackBg }
    private var panelDividerColor: Color { isImageryMap ? Color.white.opacity(0.16) : C.line }

    private var estimatedBottomInset: CGFloat {
        let isLandscape = verticalSizeClass == .compact
        let base: CGFloat = locationOnly
            ? (isLandscape ? 96 : 118)
            : (panelExpanded ? (isLandscape ? 148 : (plans.isEmpty ? 92 : 254)) : (isLandscape ? 66 : 78))
        let callout: CGFloat = selectedFeature != nil ? (isLandscape ? 88 : 118) : 0
        return base + callout
    }

    private func runOrConfirmDiscardPhotos(_ action: @escaping () -> Void) {
        if !failedUploadPhotos.isEmpty {
            pendingActionAfterDiscardPhotos = action
            confirmDiscardFailedPhotos = true
        } else {
            action()
        }
    }

    private func refreshHasRemarks() {
        guard !planID.isEmpty else {
            hasCurrentPlanRemarks = false
            return
        }
        hasCurrentPlanRemarks = !TaskRemarksScreen
            .draft(userID: Net.shared.userid, unit: activeUnit, recordID: planID)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty
    }

    private var isBusyWithSubmission: Bool {
        submitting != nil || submittingShift || uploadingPhotos || importingPhotoCount > 0
    }

    private let patrolRoot = "SIPAIIS_Patrol/timeEfficiency"

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private var activeUnit: String {
        app.unit.isEmpty ? unit : app.unit
    }

    private var activePlant: String {
        app.unitName.isEmpty ? plant : app.unitName
    }

    private var activeDateString: String {
        Self.dayFormatter.string(from: selectedDate)
    }

    private var currentPlan: Shift? {
        plans.first { $0.id == planID }
    }

    private var doneCount: Int {
        records.filter(\.done).count
    }

    private var pendingCount: Int {
        records.filter { !$0.done }.count
    }

    private var filteredRecords: [PipelineRecord] {
        switch recordFilter {
        case 1: return records.filter { !$0.done }
        case 2: return records.filter(\.done)
        default: return records
        }
    }

    private var completedFeatureIDs: Set<String> {
        guard let map else { return [] }
        var out: Set<String> = []
        for record in records where record.done {
            if let ids = map.featureIDs(for: record.id) {
                out.formUnion(ids)
            }
        }
        return out
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(
                title: locationOnly ? "厂区位置" : "管网巡检",
                trailing: AnyView(headerTrailing),
                back: {
                    guard !isBusyWithSubmission else { return }
                    runOrConfirmDiscardPhotos { dismiss() }
                }
            )

            ZStack(alignment: .bottom) {
                Group {
                    if let map {
                        ZStack {
                            if let snapshot = PipelineMapSnapshotCache.shared.image(
                                unitID: activeUnit,
                                locationOnly: locationOnly,
                                style: mapStyle,
                                colorScheme: colorScheme
                            ) {
                                Image(uiImage: snapshot)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                    .clipped()
                                    .ignoresSafeArea(edges: .bottom)
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }
                            PipelineMap(
                                unitID: activeUnit,
                                locationOnly: locationOnly,
                                plantName: activePlant,
                                showPlantPin: !locationOnly,
                                showPipePoints: locationOnly ? true : showPipePoints,
                                data: map,
                                completed: completedFeatureIDs,
                                selectedFeatureID: selectedFeature?.id,
                                mapStyle: mapStyle,
                                colorScheme: colorScheme,
                                scaleTopInset: locationOnly ? 10 : (legendHeight + 18),
                                bottomMargin: estimatedBottomInset,
                                showsUserLocation: scenePhase == .active && isScreenVisible,
                                focusCommand: focusCommand,
                                isPickingPlantPin: isPickingPlantPin,
                                onSelectPlantPin: {
                                    guard !locationOnly else { return }
                                    Haptics.selection()
                                    let apply = {
                                        selectedFeature = nil
                                        panelExpanded = false
                                        showPlantPinCallout = true
                                    }
                                    if reduceMotion { apply() }
                                    else { withAnimation(.spring(response: 0.28, dampingFraction: 0.86), apply) }
                                },
                                onPickPlantPin: { coord in
                                    applyCustomPlantPin(coord)
                                },
                                onSelectFeature: { feature in
                                    guard !locationOnly else { return }
                                    if let feature {
                                        Haptics.selection()
                                        let apply = {
                                            showPlantPinCallout = false
                                            selectedFeature = feature
                                            if !locationOnly && panelExpanded {
                                                panelExpanded = false
                                            }
                                        }
                                        if reduceMotion { apply() }
                                        else { withAnimation(.spring(response: 0.28, dampingFraction: 0.86), apply) }
                                    } else if selectedFeature != nil || showPlantPinCallout {
                                        let clear = {
                                            selectedFeature = nil
                                            showPlantPinCallout = false
                                        }
                                        if reduceMotion { clear() }
                                        else { withAnimation(.easeInOut(duration: 0.16), clear) }
                                    }
                                }
                            )
                            .ignoresSafeArea(edges: .bottom)
                        }
                    } else if loading {
                        ProgressView(locationOnly ? "正在加载厂区位置…" : "正在加载管网图层…")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if let mapError {
                        EmptyHint(
                            text: mapError,
                            systemImage: "map.fill",
                            isError: !(app.isAggregateUnit && activeUnit == app.unit),
                            actionTitle: (app.isAggregateUnit && activeUnit == app.unit) ? nil : "重试加载地图",
                            action: (app.isAggregateUnit && activeUnit == app.unit) ? nil : { Task { await loadMap() } }
                        )
                        .padding(24)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                // ── 顶部悬浮地图工具与图例 ──
                VStack(spacing: 8) {
                    HStack(alignment: .top, spacing: 8) {
                        if let map, !locationOnly {
                            mapLegendPill(map)
                                .background(GeometryReader { g in
                                    Color.clear.preference(key: LegendHeightKey.self, value: g.size.height)
                                })
                        }
                        Spacer()
                        if map != nil {
                            mapFloatingControls
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 10)

                    if isPickingPlantPin {
                        HStack(spacing: 8) {
                            Image(systemName: "mappin.and.ellipse")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                            Text("请点击地图上的真实厂区位置")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Button("取消") {
                                Haptics.selection()
                                isPickingPlantPin = false
                            }
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Color.white.opacity(0.22), in: Capsule())
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(C.okGreenSolid, in: Capsule())
                        .shadow(color: Color.black.opacity(0.26), radius: 8, y: 3)
                        .padding(.horizontal, 16)
                    }

                    Spacer()
                }
                .onPreferenceChange(LegendHeightKey.self) { nextHeight in
                    if abs(legendHeight - nextHeight) > 0.5 {
                        DispatchQueue.main.async {
                            legendHeight = nextHeight
                        }
                    }
                }

                // ── 底部悬浮卡（仅在地图就绪时展示，避免空态/报错页底部多出孤立深色底板）──
                if map != nil {
                    AdaptiveGlassContainer(spacing: 8) {
                        VStack(spacing: 6) {
                            if showPlantPinCallout && !locationOnly {
                                plantPinCalibrationCard
                                    .padding(.horizontal, 16)
                                    .transition(.move(edge: .bottom).combined(with: .opacity))
                            } else if let feature = selectedFeature {
                                featureCalloutCard(feature)
                                    .padding(.horizontal, 16)
                                    .transition(.move(edge: .bottom).combined(with: .opacity))
                            }

                            if locationOnly {
                                adaptiveMapBottomPanel {
                                    locationOnlyContent
                                }
                            } else {
                                adaptiveMapBottomPanel {
                                    planSummaryContent
                                }
                            }
                        }
                    }
                }
            }
        }
        .background(C.bg)
        .hideSystemNavBar()
        .navigationPopGuard(disableEdgePop: isBusyWithSubmission || showRemarks || !failedUploadPhotos.isEmpty, disableContentPop: true)
        .onAppear {
            isScreenVisible = true
            refreshHasRemarks()
            if scenePhase == .active { locationTracker.start() }
        }
        .onDisappear {
            isScreenVisible = false
            locationTracker.stop()
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active && isScreenVisible {
                locationTracker.start()
            } else {
                locationTracker.stop()
            }
        }
        .onChange(of: verticalSizeClass) { nextSize in
            if nextSize == .compact && panelExpanded {
                panelExpanded = false
            }
        }
        .push(item: $activeRoute) { route in
            switch route {
            case .editNetwork:
                if let map {
                    PipelineEditorScreen(
                        plant: activePlant,
                        assets: map.lines.compactMap(\.editable) + map.points.compactMap(\.editable),
                        onSaved: {},
                        onAssetPatched: { assetID, merged, geometryChanged in
                            patchMapAsset(assetID: assetID, merged: merged, geometryChanged: geometryChanged)
                        }
                    )
                    .environmentObject(app)
                }
            case .editAsset(let asset):
                PipelineAssetForm(plant: activePlant, asset: asset, onSaved: {}, onAttributesSaved: { merged, geometryChanged in
                    patchMapAsset(assetID: asset.id, merged: merged, geometryChanged: geometryChanged)
                })
                .environmentObject(app)
            case .report:
                FaultReportScreen(patrolRecordID: planID).environmentObject(app)
            }
        }
        .background {
            Color.clear.fullScreenCover(isPresented: $showCamera, onDismiss: {
                photoSheetDismissed = true
                DispatchQueue.main.async {
                    presentPendingPhotoReviewIfReady()
                }
            }) {
                SingleCameraDraftPicker(
                    quality: 0.72,
                    onStartImport: { importingPhotoCount = 1 },
                    onComplete: { draft in
                        importingPhotoCount = 0
                        if let draft { handlePickedSupplementPhotos([draft]) }
                    }
                )
                .ignoresSafeArea()
            }
        }
        .background {
            Color.clear.sheet(isPresented: $showLibrary, onDismiss: {
                photoSheetDismissed = true
                DispatchQueue.main.async {
                    presentPendingPhotoReviewIfReady()
                }
            }) {
                OrderedPhotoLibraryPicker(
                    selectionLimit: 18,
                    quality: 0.72,
                    onStartImport: { count in importingPhotoCount = count },
                    onComplete: { picked in
                        importingPhotoCount = 0
                        handlePickedSupplementPhotos(picked)
                    }
                )
            }
        }
        .background {
            Color.clear.fullScreenCover(item: $activePhotoReview, onDismiss: {
                DispatchQueue.main.async {
                    presentPendingPhotoReviewIfReady()
                }
            }) { batch in
                WeChatPhotoReviewSheet(
                    mode: .confirmBatch,
                    drafts: batch.drafts,
                    initialIndex: 0,
                    confirmTitle: "上传",
                    orderContext: ["管网巡检", selectedFeature?.name ?? ""].filter { !$0.isEmpty }.joined(separator: " "),
                    onConfirm: { confirmed in
                        activePhotoReview = nil
                        guard !confirmed.isEmpty else { return }
                        Task { await uploadSupplementPhotos(confirmed) }
                    },
                    onCancel: {
                        activePhotoReview = nil
                    }
                )
            }
        }
        .overlay {
            if showRemarks && !planID.isEmpty {
                TaskRemarksDialog(recordId: planID, unitOverride: activeUnit, isPresented: $showRemarks) {
                    remarksRevision += 1
                    refreshHasRemarks()
                    pointError = nil
                }
                .environmentObject(app)
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .background {
            Color.clear.alert("仍有未上传的现场照片", isPresented: $confirmDiscardFailedPhotos) {
                Button("留在此页", role: .cancel) {
                    pendingActionAfterDiscardPhotos = nil
                }
                Button("放弃并继续", role: .destructive) {
                    failedUploadPhotos = []
                    let action = pendingActionAfterDiscardPhotos
                    pendingActionAfterDiscardPhotos = nil
                    action?()
                }
            } message: {
                Text("当前还有 \(failedUploadPhotos.count) 张照片等待续传，继续操作将丢弃待续传队列。")
            }
        }
        .background {
            Color.clear.alert("确认提交管网巡检", isPresented: $confirmShiftSubmit) {
                Button("取消", role: .cancel) {}
                Button("确认提交") { Task { await submitCurrentShift() } }
            } message: {
                Text(pendingCount == 0
                     ? "全部 \(records.count) 个管网巡检点已完成，提交时将上传本次现场定位。"
                     : "还有 \(pendingCount) 个管网点位未打卡，提交时将一并上传备注与现场定位。")
            }
        }
        .task(id: activeUnit) {
            if map != nil && lastLoadedMapUnit == activeUnit { return }
            plantDatum = PlantCoordinateDatum.saved(for: activeUnit)
            hasCustomPlantPin = PlantCustomPinStore.saved(for: activeUnit) != nil
            showPlantPinCallout = false
            isPickingPlantPin = false
            selectedFeature = nil
            if !locationOnly, let cached = Self.cachedMapData(for: activeUnit) {
                map = cached
                mapError = nil
                loading = false
                lastLoadedMapUnit = activeUnit
                return
            }
            map = nil
            mapError = nil
            await loadMap()
        }
        .background {
            Color.clear.confirmationDialog(
                "选择导航地图",
                isPresented: $showNavChooser,
                titleVisibility: .visible
            ) {
                if let target = navTarget {
                    Button("苹果地图") { openAppleMaps(target) }
                    if Self.canOpenAmap {
                        Button("高德地图") { openAmap(target) }
                    }
                    if Self.canOpenBaiduMaps {
                        Button("百度地图") { openBaiduMaps(target) }
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                if let target = navTarget {
                    Text("导航至「\(target.name)」")
                }
            }
        }
        .task(id: "\(activeUnit)|\(activeDateString)") {
            guard !locationOnly else { return }
            let key = "\(activeUnit)|\(activeDateString)"
            if !plans.isEmpty && lastLoadedPlanKey == key { return }
            showRemarks = false
            recordFilter = 0
            uploadedPhotoCount = 0
            uploadedAssetIDs = []
            uploadedFingerprints = []
            failedUploadPhotos = []
            taskError = nil
            pointError = nil
            if lastLoadedPlanKey != key {
                plans = []
                planID = ""
                records = []
                lastLoadedRecordPlanID = ""
            }
            await loadPlans()
        }
        .task(id: planID) {
            showRemarks = false
            refreshHasRemarks()
            guard !planID.isEmpty else { return }
            if (lastLoadedRecordPlanID == planID && !records.isEmpty) || inFlightRecordPlanID == planID { return }
            recordFilter = 0
            uploadedPhotoCount = 0
            uploadedAssetIDs = []
            uploadedFingerprints = []
            failedUploadPhotos = []
            await loadRecords(for: planID, quiet: false)
        }
    }

    // MARK: - 顶栏右侧操作

    @ViewBuilder
    private var headerTrailing: some View {
        HStack(spacing: 4) {
            if app.orgUnits.count > 1 {
                let unitPill = HeaderGlassPill(subtlePillOnLegacy: true) {
                    HStack(spacing: 2) {
                        Text(activePlant)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                            .frame(maxWidth: 64, alignment: .trailing)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .fixedSize()
                            .accessibilityHidden(true)
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 9)
                    .frame(minHeight: 34)
                }
                .frame(minHeight: 44)

                Menu {
                    ForEach(app.orgUnits) { node in
                        Button {
                            if app.unit != node.id {
                                runOrConfirmDiscardPhotos {
                                    Haptics.selection()
                                    app.unit = node.id
                                }
                            }
                        } label: {
                            let indent = String(repeating: "　", count: min(node.depth, 3))
                            let prefix = node.isAggregate ? "[\(node.levelBadge)] " : ""
                            let label = "\(indent)\(prefix)\(node.name)"
                            if app.unit == node.id { Label(label, systemImage: "checkmark") }
                            else { Text(label) }
                        }
                    }
                } label: {
                    unitPill
                }
                .accessibilityLabel("切换厂区")
                .accessibilityValue(activePlant)
                .disabled(isBusyWithSubmission)
            }
            HeaderGlassCircleButton(systemName: "arrow.clockwise", accessibilityLabel: "刷新管网", fontSize: 14, hitWidth: 44) {
                Task {
                    if locationOnly {
                        await loadMap(forceRefresh: true)
                    } else {
                        async let mapTask: Void = loadMap(forceRefresh: true)
                        async let planTask: Void = loadPlans()
                        _ = await (mapTask, planTask)
                    }
                }
            }
            .disabled(isBusyWithSubmission)
        }
    }

    // MARK: - 地图悬浮图例与控制按钮

    @ViewBuilder
    private func mapLegendPill(_ data: PipelineMapData) -> some View {
        let content = VStack(alignment: .leading, spacing: 4) {
            Text("管线 \(data.lines.count) · 管点 \(data.points.count)")
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundColor(isImageryMap ? .white : C.text)
            HStack(spacing: 8) {
                legendItem(color: isImageryMap ? Color(hex: 0x60A5FA) : Color(uiColor: .systemBlue), title: "待检", style: .pending)
                legendItem(color: isImageryMap ? Color(hex: 0x4ADE80) : Color(uiColor: .systemGreen), title: "已检", style: .done)
                legendItem(color: isImageryMap ? Color(hex: 0xFBBF24) : Color(uiColor: .systemOrange), title: "选中", style: .selected)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)

        if isImageryMap {
            content
                .environment(\.colorScheme, .dark)
                .liquidGlassMedia(
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous),
                    tint: Self.imageryGlassTint,
                    interactive: false,
                    fallbackFill: Self.imageryGlassFallback
                )
        } else {
            content
                .liquidGlassChrome(
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous),
                    tint: colorScheme == .dark ? Color.black.opacity(0.32) : Color.white.opacity(0.45),
                    interactive: false,
                    clear: false,
                    shadowOpacity: 0.14
                )
        }
    }

    private enum LegendMarkerStyle { case pending, done, selected }

    private func legendItem(color: Color, title: String, style: LegendMarkerStyle) -> some View {
        HStack(spacing: 3.5) {
            switch style {
            case .pending:
                Capsule()
                    .stroke(color, style: StrokeStyle(lineWidth: 2, dash: [3, 2]))
                    .frame(width: 11, height: 5)
            case .done:
                ZStack {
                    Circle().fill(color)
                    Image(systemName: "checkmark")
                        .font(.system(size: 5.5, weight: .bold))
                        .foregroundColor(.white)
                }
                .frame(width: 10, height: 10)
            case .selected:
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(color)
                    .overlay(RoundedRectangle(cornerRadius: 2, style: .continuous).strokeBorder(.white.opacity(0.9), lineWidth: 0.9))
                    .rotationEffect(.degrees(45))
                    .frame(width: 7.5, height: 7.5)
            }
            Text(title)
                .font(.caption2.weight(.medium))
                .foregroundColor(isImageryMap ? .white.opacity(0.90) : C.sub)
        }
    }

    private var mapFloatingControls: some View {
        AdaptiveGlassContainer(spacing: 8) {
            if verticalSizeClass == .compact {
                HStack(spacing: 8) {
                    floatingControlButtons
                }
            } else {
                VStack(spacing: 8) {
                    floatingControlButtons
                }
            }
        }
    }

    @ViewBuilder
    private var floatingControlButtons: some View {
        let darkGlassTint = Self.imageryGlassTint
        let darkGlassFallback = Self.imageryGlassFallback
        let lightGlassTint = colorScheme == .dark ? Color.black.opacity(0.32) : Color.white.opacity(0.45)

        let mapStyleButtonLabel: some View = Group {
            let labelView = VStack(spacing: 2) {
                Image(systemName: mapStyle.icon)
                    .font(.system(size: 14, weight: .semibold))
                Text(mapStyle.title)
                    .font(.system(size: 9.5, weight: .medium))
            }
            .foregroundColor(isImageryMap ? .white : C.text)
            .frame(width: 44, height: 44)
            if isImageryMap {
                labelView.liquidGlassMedia(in: RoundedRectangle(cornerRadius: 13, style: .continuous), tint: darkGlassTint, interactive: true, fallbackFill: darkGlassFallback)
            } else {
                labelView.liquidGlassChrome(in: RoundedRectangle(cornerRadius: 13, style: .continuous), tint: lightGlassTint, interactive: true, shadowOpacity: 0.14)
            }
        }
        let mapStyleMenuItems: some View = ForEach(PipelineMapLayerStyle.allCases, id: \.rawValue) { style in
            Button {
                guard mapStyle != style else { return }
                Haptics.selection()
                mapStyle = style
            } label: {
                let optionTitle: String = {
                    switch style {
                    case .standard: return "标准地图"
                    case .hybrid: return "卫星混合"
                    case .satellite: return "纯卫星图"
                    }
                }()
                if mapStyle == style {
                    Label(optionTitle, systemImage: "checkmark")
                } else {
                    Label(optionTitle, systemImage: style.icon)
                }
            }
        }
        if #available(iOS 16.0, *) {
            Menu {
                mapStyleMenuItems
            } label: {
                mapStyleButtonLabel
            } primaryAction: {
                Haptics.selection()
                mapStyle = mapStyle.next
            }
            .accessibilityLabel("切换地图图层，当前\(mapStyle.title)")
            .accessibilityHint("轻点循环切换，长按直接选择标准、混合或卫星图层")
        } else {
            Menu {
                mapStyleMenuItems
            } label: {
                mapStyleButtonLabel
            }
            .accessibilityLabel("切换地图图层，当前\(mapStyle.title)")
            .accessibilityHint("轻点选择标准、混合或卫星图层")
        }

        if !locationOnly, let map, !map.points.isEmpty {
            Button {
                Haptics.selection()
                showPipePoints.toggle()
                if !showPipePoints && selectedFeature?.kind == .point {
                    selectedFeature = nil
                }
            } label: {
                let labelView = VStack(spacing: 2) {
                    Image(systemName: showPipePoints ? "eye.fill" : "eye.slash")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text("管点")
                        .font(.system(size: 9.5, weight: .medium))
                }
                .foregroundColor(showPipePoints ? .white : (isImageryMap ? .white.opacity(0.88) : C.text))
                .frame(width: 44, height: 44)
                if showPipePoints {
                    labelView
                        .background(C.bar, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.28), lineWidth: 0.75)
                        )
                        .shadow(color: C.bar.opacity(0.35), radius: 5, y: 2)
                } else if isImageryMap {
                    labelView.liquidGlassMedia(in: RoundedRectangle(cornerRadius: 13, style: .continuous), tint: darkGlassTint, interactive: true, fallbackFill: darkGlassFallback)
                } else {
                    labelView.liquidGlassChrome(in: RoundedRectangle(cornerRadius: 13, style: .continuous), tint: lightGlassTint, interactive: true, shadowOpacity: 0.14)
                }
            }
            .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.92))
            .accessibilityLabel(showPipePoints ? "隐藏管点数字" : "显示管点数字")
        }

        Button {
            Haptics.selection()
            let status = locationTracker.authorizationStatus
            if status == .denied || status == .restricted {
                app.show("定位权限已关闭，请在系统设置中开启定位")
                return
            }
            locationTracker.start()
            let fallback = locationTracker.currentLocation.map {
                PatrolLocationFix.wgs84ToGcj02($0.coordinate)
            }
            focusCommand = PipelineFocusCommand(
                coordinate: fallback,
                spanMeters: 350,
                fitAll: false,
                focusUser: true
            )
            if locationTracker.currentLocation == nil {
                app.show("正在获取当前定位…")
            }
        } label: {
            let iconView = Image(systemName: locationTracker.currentLocation != nil ? "location.fill" : "location")
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(panelAccentText)
                .frame(width: 44, height: 44)
            if isImageryMap {
                iconView.liquidGlassMedia(in: Circle(), tint: darkGlassTint, interactive: true, fallbackFill: darkGlassFallback)
            } else {
                iconView.liquidGlassChrome(in: Circle(), tint: lightGlassTint, interactive: true, shadowOpacity: 0.14)
            }
        }
        .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.92))
        .accessibilityLabel("定位到当前位置")

        Button {
            Haptics.selection()
            focusCommand = PipelineFocusCommand(coordinate: nil, spanMeters: 0, fitAll: true)
        } label: {
            let iconView = Image(systemName: "scope")
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(isImageryMap ? .white : C.text)
                .frame(width: 44, height: 44)
            if isImageryMap {
                iconView.liquidGlassMedia(in: Circle(), tint: darkGlassTint, interactive: true, fallbackFill: darkGlassFallback)
            } else {
                iconView.liquidGlassChrome(in: Circle(), tint: lightGlassTint, interactive: true, shadowOpacity: 0.14)
            }
        }
        .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.92))
        .accessibilityLabel("全览管网")
    }

    // MARK: - 地图要素点击详情浮卡

    @ViewBuilder
    private func featureCalloutCard(_ feature: PipelineMapData.Feature) -> some View {
        let matchedRecord = records.first { map?.featureIDs(for: $0.id)?.contains(feature.id) == true }
        let distMeters: CLLocationDistance? = locationTracker.currentLocation.flatMap { loc in
            feature.minimumDistanceMeters(from: loc.coordinate)
        }
        let distText = distMeters.map { "距当前位置 " + Self.formatMeters($0) }
        let inRange = distMeters.map { Int($0.rounded()) <= 80 } ?? false
        let displayTitle = feature.name.isEmpty
            ? feature.id.replacingOccurrences(of: "HLXPA", with: " → ")
            : feature.name
        let stackActions = dynamicTypeSize >= .xLarge
        let cardContent = VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Image(systemName: feature.kind == .line ? "point.topleft.down.curvedto.point.bottomright.up" : "mappin.circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(isImageryMap ? Color(hex: 0xFBBF24) : C.warnOrange)
                Text(displayTitle)
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundColor(panelPrimaryText)
                    .lineLimit(1)
                if let kind = feature.kind {
                    Text(kind.rawValue)
                        .font(.caption2.weight(.medium))
                        .foregroundColor(panelAccentText)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(isImageryMap ? Color.white.opacity(0.16) : C.bar.opacity(0.12), in: Capsule())
                }
                if let rec = matchedRecord {
                    StatusPill(text: rec.done ? "已巡检" : "待巡检", color: rec.done ? panelGreenText : (isImageryMap ? Color(hex: 0xFBBF24) : C.warnOrange))
                        .fixedSize(horizontal: true, vertical: false)
                }
                Spacer(minLength: 4)
                Button {
                    if reduceMotion { selectedFeature = nil }
                    else { withAnimation(.easeInOut(duration: 0.16)) { selectedFeature = nil } }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundColor(panelSubText)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.vertical, -8)
                .padding(.trailing, -10)
                .accessibilityLabel("关闭要素详情")
            }

            if let pairs = feature.editable?.highlightPairs, !pairs.isEmpty {
                let shown = Array(pairs.prefix(6))
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 3) {
                    ForEach(Array(shown.enumerated()), id: \.offset) { _, pair in
                        HStack(spacing: 4) {
                            Text(pair.label + ":")
                                .font(.caption2)
                                .foregroundColor(panelSubText)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                            Text(pair.value)
                                .font(.caption2.weight(.medium))
                                .foregroundColor(panelBodyText)
                                .lineLimit(1)
                        }
                    }
                }
            }

            if let pointError, !panelExpanded {
                Text(pointError)
                    .font(.caption)
                    .foregroundColor(panelErrorText)
            }

            let hasThreeButtons = (feature.displayCenter != nil) && (feature.editable != nil) && (matchedRecord != nil && matchedRecord?.done == false)

            VStack(alignment: .leading, spacing: 5) {
                if (hasThreeButtons || stackActions), let distText {
                    Label(distText, systemImage: "figure.walk")
                        .font(.caption.monospacedDigit())
                        .foregroundColor(inRange ? panelGreenText : panelSubText)
                        .lineLimit(1)
                }
                if stackActions {
                    VStack(spacing: 5) {
                        HStack(spacing: 6) {
                            if let coord = feature.displayCenter {
                                calloutNavButton(coord: coord, title: displayTitle, fullWidth: true)
                            }
                            if let editable = feature.editable {
                                calloutEditButton(editable: editable, fullWidth: true)
                            }
                        }
                        if let rec = matchedRecord, !rec.done {
                            calloutCheckInButton(rec: rec, inRange: inRange, fullWidth: true)
                        }
                    }
                } else {
                    HStack(spacing: 6) {
                        if !hasThreeButtons, let distText {
                            Label(distText, systemImage: "figure.walk")
                                .font(.caption.monospacedDigit())
                                .foregroundColor(inRange ? panelGreenText : panelSubText)
                                .lineLimit(1)
                                .minimumScaleFactor(0.82)
                        }
                        Spacer(minLength: 4)
                        if let coord = feature.displayCenter {
                            calloutNavButton(coord: coord, title: displayTitle, fullWidth: false)
                        }
                        if let editable = feature.editable {
                            calloutEditButton(editable: editable, fullWidth: false)
                        }
                        if let rec = matchedRecord, !rec.done {
                            calloutCheckInButton(rec: rec, inRange: inRange, fullWidth: false)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)

        if isImageryMap {
            cardContent
                .environment(\.colorScheme, .dark)
                .liquidGlassMedia(
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous),
                    tint: Self.imageryGlassTint,
                    interactive: false,
                    fallbackFill: Self.imageryGlassFallback
                )
        } else {
            cardContent
                .liquidGlassChrome(
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous),
                    tint: colorScheme == .dark ? Color.black.opacity(0.32) : Color.white.opacity(0.45),
                    interactive: false,
                    clear: false,
                    shadowOpacity: 0.14
                )
        }
    }

    private func calloutNavButton(coord: CLLocationCoordinate2D, title: String, fullWidth: Bool = false) -> some View {
        Button {
            openNavigation(to: coord, name: title)
        } label: {
            Label("导航", systemImage: "arrow.triangle.turn.up.right.diamond.fill")
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .foregroundColor(panelAccentText)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: 36)
                .background(isImageryMap ? Color.white.opacity(0.18) : C.barAccent.opacity(0.12), in: Capsule())
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.95))
    }

    private func calloutEditButton(editable: PipelineEditableAsset, fullWidth: Bool = false) -> some View {
        Button {
            activeRoute = .editAsset(editable)
        } label: {
            Label("编辑资料", systemImage: "pencil")
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .foregroundColor(panelPrimaryText)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: 36)
                .background(panelChipBg, in: Capsule())
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.95))
        .disabled(isBusyWithSubmission)
    }

    private func calloutCheckInButton(rec: PipelineRecord, inRange: Bool, fullWidth: Bool = false) -> some View {
        Button {
            Task { await checkIn(rec) }
        } label: {
            HStack(spacing: 4) {
                if submitting == rec.id {
                    ProgressView().tint(.white).scaleEffect(0.7)
                }
                Text(submitting == rec.id ? "打卡中…" : "现场打卡")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .foregroundColor(.white)
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: 36)
            .background(inRange ? C.okGreenSolid : C.bar, in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.95))
        .disabled(isBusyWithSubmission || currentPlan?.isSubmitted == true)
    }

    // MARK: - 厂区位置模式底卡

    private var locationOnlyContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 9) {
                Image(systemName: "mappin.and.ellipse")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(panelAccentText)
                    .frame(width: 32, height: 32)
                    .background(isImageryMap ? Color.white.opacity(0.16) : C.bar.opacity(0.12), in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text(activePlant)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(panelPrimaryText)
                    if let wgs = map?.wgsCenter {
                        let coordStr = String(format: "%.5f, %.5f", wgs.latitude, wgs.longitude)
                        let dist = distanceLabel(to: wgs)
                        Text(dist.map { "\($0) · \(coordStr)" } ?? coordStr)
                            .font(.caption2.monospacedDigit())
                            .foregroundColor(panelSubText)
                    }
                }
                Spacer(minLength: 4)
                if let display = map?.displayCenter {
                    Button {
                        openNavigation(to: display, name: activePlant)
                    } label: {
                        Label("导航", systemImage: "arrow.triangle.turn.up.right.diamond.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(C.bar, in: Capsule())
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                }
            }
            if map?.rawCenter != nil || hasCustomPlantPin {
                HStack(spacing: 6) {
                    Text(hasCustomPlantPin ? "已手动校准厂区位置" : "已自动纠偏至中国地图底图")
                        .font(.caption2)
                        .foregroundColor(panelSubText)
                        .lineLimit(1)
                        .minimumScaleFactor(0.84)
                    Spacer(minLength: 4)
                    Button {
                        Haptics.selection()
                        isPickingPlantPin.toggle()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "mappin.and.ellipse").font(.caption2)
                            Text(isPickingPlantPin ? "点击地图…" : "手动标点")
                                .font(.caption2.weight(.medium))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .foregroundColor(isPickingPlantPin ? .white : panelGreenText)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(
                            isPickingPlantPin
                                ? C.okGreenSolid
                                : (isImageryMap ? Color.white.opacity(0.16) : C.okGreen.opacity(0.12)),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                    let datumItems: [StablePopoverMenuItem] = {
                        var list = PlantCoordinateDatum.allCases.enumerated().map { idx, datum in
                            StablePopoverMenuItem(
                                id: "datum:\(datum.rawValue)",
                                title: datum.title,
                                isSelected: !hasCustomPlantPin && plantDatum == datum,
                                dividerAfter: idx == PlantCoordinateDatum.allCases.count - 1 && hasCustomPlantPin && map?.rawCenter != nil
                            )
                        }
                        if hasCustomPlantPin && map?.rawCenter != nil {
                            list.append(StablePopoverMenuItem(
                                id: "reset",
                                title: "恢复后台默认坐标",
                                isSelected: false,
                                systemImage: "arrow.uturn.backward"
                            ))
                        }
                        return list
                    }()
                    StablePopoverMenu(items: datumItems, minWidth: 196, maxWidth: 260) { action in
                        if action == "reset" {
                            resetPlantPinToBackend()
                        } else if action.hasPrefix("datum:"),
                                  let datum = PlantCoordinateDatum(rawValue: String(action.dropFirst(6))) {
                            applyPlantDatum(datum)
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "scope").font(.caption2)
                            Text(hasCustomPlantPin ? "已校准" : plantDatum.shortTitle)
                                .font(.caption2.weight(.medium))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                            Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                        }
                        .foregroundColor(panelAccentText)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(isImageryMap ? Color.white.opacity(0.16) : C.bar.opacity(0.10), in: Capsule())
                    }
                }
            }
        }
    }

    private var plantPinCalibrationCard: some View {
        let title: String = {
            let trimmed = activePlant.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return "厂区位置" }
            return (trimmed.hasSuffix("厂") || trimmed.hasSuffix("厂区") || trimmed.hasSuffix("站")) ? trimmed : "\(trimmed)厂区"
        }()
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "building.2.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 24, height: 24)
                    .background(C.okGreenSolid, in: Circle())
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(panelPrimaryText)
                        .lineLimit(1)
                    Text(hasCustomPlantPin ? "已手动校准位置（永久保存）" : "后台坐标 · \(plantDatum.shortTitle)（位置偏了可切换制式或手动标点）")
                        .font(.caption2)
                        .foregroundStyle(panelSubText)
                        .lineLimit(2)
                }
                Spacer(minLength: 4)
                Button {
                    Haptics.selection()
                    showPlantPinCallout = false
                    isPickingPlantPin = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(panelSubText)
                        .frame(width: 28, height: 28)
                        .background(panelChipBg, in: Circle())
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 6) {
                ForEach(PlantCoordinateDatum.allCases) { datum in
                    let active = !hasCustomPlantPin && plantDatum == datum
                    Button {
                        applyPlantDatum(datum)
                    } label: {
                        Text(datum.shortTitle)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(active ? .white : panelPrimaryText)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(active ? C.bar : panelChipBg, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                Spacer(minLength: 2)
                Button {
                    Haptics.selection()
                    isPickingPlantPin = true
                    showPlantPinCallout = false
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "mappin.and.ellipse")
                            .font(.caption2.weight(.semibold))
                        Text("手动标点")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(C.okGreenSolid, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background {
            if isImageryMap {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Self.imageryGlassFallback)
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.7)
                    )
            } else {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(C.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(C.cardHairline, lineWidth: 0.7)
                    )
            }
        }
        .shadow(color: Color.black.opacity(0.20), radius: 8, y: 3)
    }

    private func applyPlantDatum(_ datum: PlantCoordinateDatum) {
        Haptics.selection()
        plantDatum = datum
        PlantCoordinateDatum.save(datum, for: activeUnit)
        PlantCustomPinStore.clear(for: activeUnit)
        hasCustomPlantPin = false
        isPickingPlantPin = false
        guard let currentMap = map, let raw = currentMap.rawCenter else { return }
        let display = datum.toMapDisplay(raw)
        let wgs = datum.toWGS84(raw)
        if locationOnly {
            Self.mapDataCache.removeValue(forKey: Self.mapCacheKey(for: activeUnit))
            let marker = MKPointAnnotation()
            marker.coordinate = display
            marker.title = activePlant
            map = PipelineMapData(
                id: currentMap.id,
                metadataVersion: currentMap.metadataVersion + 1,
                rawCenter: raw,
                displayCenter: display,
                wgsCenter: wgs,
                lines: [],
                points: [.init(id: activeUnit, name: activePlant, kind: .point,
                               shapes: [marker], wgsCenter: wgs, displayCenter: display)]
            )
            focusCommand = PipelineFocusCommand(coordinate: display, spanMeters: 1000, fitAll: false)
        } else {
            let updated = currentMap.withPlantCenter(displayCenter: display, wgsCenter: wgs)
            map = updated
            Self.mapDataCache[Self.mapCacheKey(for: activeUnit)] = (updated, Date())
            if let sel = selectedFeature, sel.id == activeUnit {
                selectedFeature = updated.points.first { $0.id == activeUnit } ?? sel
            }
            focusCommand = PipelineFocusCommand(coordinate: display, spanMeters: 800, fitAll: false)
        }
    }

    private func applyCustomPlantPin(_ gcj02: CLLocationCoordinate2D) {
        guard PipelineGeometry.isValidNonZeroCoordinate(gcj02) else { return }
        Haptics.success()
        PlantCustomPinStore.save(gcj02, for: activeUnit)
        hasCustomPlantPin = true
        isPickingPlantPin = false
        showPlantPinCallout = false
        let wgs = PatrolLocationFix.gcj02ToWgs84(gcj02)
        guard let currentMap = map else { return }
        if locationOnly {
            Self.mapDataCache.removeValue(forKey: Self.mapCacheKey(for: activeUnit))
            let marker = MKPointAnnotation()
            marker.coordinate = gcj02
            marker.title = activePlant
            map = PipelineMapData(
                id: currentMap.id,
                metadataVersion: currentMap.metadataVersion + 1,
                rawCenter: currentMap.rawCenter,
                displayCenter: gcj02,
                wgsCenter: wgs,
                lines: [],
                points: [.init(id: activeUnit, name: activePlant, kind: .point,
                               shapes: [marker], wgsCenter: wgs, displayCenter: gcj02)]
            )
        } else {
            let updated = currentMap.withPlantCenter(displayCenter: gcj02, wgsCenter: wgs)
            map = updated
            Self.mapDataCache[Self.mapCacheKey(for: activeUnit)] = (updated, Date())
            if let sel = selectedFeature, sel.id == activeUnit {
                selectedFeature = updated.points.first { $0.id == activeUnit } ?? sel
            }
        }
        app.show("已保存\(activePlant)厂区位置")
    }

    private func resetPlantPinToBackend() {
        PlantCustomPinStore.clear(for: activeUnit)
        hasCustomPlantPin = false
        applyPlantDatum(plantDatum)
        app.show("已恢复后台默认坐标")
    }

    // MARK: - 管网巡检底部控制面板（可折叠 + 进度 + 点位聚焦 + 打卡/异常/拍照/备注/提交）

    private var panelGrabber: some View {
        Capsule()
            .fill(isImageryMap ? Color.white.opacity(0.45) : Color(uiColor: .tertiaryLabel).opacity(0.5))
            .frame(width: 32, height: 3.5)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, minHeight: 14)
            .contentShape(Rectangle())
            .onTapGesture {
                Haptics.selection()
                let nextExpanded = !panelExpanded
                let apply = {
                    panelExpanded = nextExpanded
                    if nextExpanded { selectedFeature = nil }
                }
                if reduceMotion { apply() }
                else { withAnimation(.spring(response: 0.28, dampingFraction: 0.86), apply) }
            }
            .gesture(
                DragGesture(minimumDistance: 12)
                    .onEnded { value in
                        guard abs(value.translation.height) > abs(value.translation.width) else { return }
                        if value.translation.height > 20 && panelExpanded {
                            Haptics.selection()
                            if reduceMotion { panelExpanded = false }
                            else { withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) { panelExpanded = false } }
                        } else if value.translation.height < -20 && !panelExpanded {
                            Haptics.selection()
                            let apply = {
                                panelExpanded = true
                                selectedFeature = nil
                            }
                            if reduceMotion { apply() }
                            else { withAnimation(.spring(response: 0.28, dampingFraction: 0.86), apply) }
                        }
                    }
            )
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(panelExpanded ? "收起管网面板" : "展开管网面板")
    }

    @ViewBuilder
    private func adaptiveMapBottomPanel<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        let panelBody = VStack(spacing: 2) {
            if !locationOnly { panelGrabber }
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 11)
        .padding(.top, locationOnly ? 8 : 3)
        .padding(.bottom, 7)

        if #available(iOS 26.0, *), AppDesignSystem.usesLiquidGlass {
            Group {
                if isImageryMap {
                    panelBody
                        .environment(\.colorScheme, .dark)
                        .liquidGlassMedia(
                            in: RoundedRectangle(cornerRadius: 16, style: .continuous),
                            tint: Self.imageryGlassTint,
                            interactive: false,
                            fallbackFill: Self.imageryGlassFallback
                        )
                } else {
                    panelBody
                        .liquidGlassChrome(
                            in: RoundedRectangle(cornerRadius: 16, style: .continuous),
                            tint: colorScheme == .dark ? Color.black.opacity(0.32) : Color.white.opacity(0.45),
                            interactive: false,
                            clear: false,
                            shadowOpacity: 0.14
                        )
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 5)
        } else {
            // iOS 15–18: Crisp floating frosted rounded card matching iOS 26 geometry & landscape safe areas.
            Group {
                if isImageryMap {
                    panelBody
                        .environment(\.colorScheme, .dark)
                        .liquidGlassMedia(
                            in: RoundedRectangle(cornerRadius: 16, style: .continuous),
                            tint: Self.imageryGlassTint,
                            interactive: false,
                            fallbackFill: Self.imageryGlassFallback
                        )
                } else {
                    panelBody
                        .liquidGlassChrome(
                            in: RoundedRectangle(cornerRadius: 16, style: .continuous),
                            tint: nil,
                            interactive: false,
                            clear: false,
                            shadowOpacity: 0.14
                        )
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 5)
        }
    }

    private var planSummaryContent: some View {
        VStack(alignment: .leading, spacing: 4) {
            // ── 顶部标题行：厂区 + 日期切换 + 编辑管网 + 折叠按钮（紧凑省空间） ──
            HStack(spacing: 5) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(activePlant)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(panelPrimaryText)
                        .lineLimit(1)
                    if !records.isEmpty {
                        Text(pendingCount == 0 ? "全部 \(records.count) 点已巡检" : "已巡检 \(doneCount)/\(records.count) · 待检 \(pendingCount)")
                            .font(.caption2.monospacedDigit())
                            .foregroundColor(pendingCount == 0 ? panelGreenText : panelSubText)
                            .lineLimit(1)
                            .minimumScaleFactor(0.84)
                    } else if plans.isEmpty && !panelExpanded {
                        Text(loadingPlans ? "正在读取任务…" : (taskError ?? "暂无管网巡检任务"))
                            .font(.caption2)
                            .foregroundColor(taskError != nil ? panelErrorText : panelSubText)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)

                // 日期步进器（紧凑胶囊）
                HStack(spacing: 1) {
                    Button {
                        if let prev = DateRangeBar.calendar.date(byAdding: .day, value: -1, to: selectedDate) {
                            runOrConfirmDiscardPhotos {
                                Haptics.selection()
                                selectedDate = prev
                            }
                        }
                    } label: {
                        Image(systemName: "chevron.left").font(.system(size: 10, weight: .semibold))
                            .frame(minWidth: 26, minHeight: 30)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isBusyWithSubmission)
                    .opacity(isBusyWithSubmission ? 0.38 : 1)
                    .accessibilityLabel("前一天")
                    Text(String(activeDateString.dropFirst(5)))
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    let nextDisabled = isBusyWithSubmission || DateRangeBar.calendar.isDateInToday(selectedDate)
                    Button {
                        if let next = DateRangeBar.calendar.date(byAdding: .day, value: 1, to: selectedDate),
                           next <= Date() {
                            runOrConfirmDiscardPhotos {
                                Haptics.selection()
                                selectedDate = next
                            }
                        }
                    } label: {
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                            .frame(minWidth: 26, minHeight: 30)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(nextDisabled)
                    .opacity(nextDisabled ? 0.32 : 1)
                    .accessibilityLabel("后一天")
                }
                .foregroundColor(panelPrimaryText)
                .padding(.horizontal, 2)
                .background(panelChipBg, in: Capsule())

                if let map, map.lines.contains(where: { $0.editable != nil }) || map.points.contains(where: { $0.editable != nil }) {
                    Button {
                        activeRoute = .editNetwork
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(isImageryMap ? .white : C.barAccent)
                            .frame(width: 28, height: 28)
                            .background(isImageryMap ? Color.white.opacity(0.18) : C.barAccent.opacity(0.12), in: Circle())
                            .frame(minWidth: 34, minHeight: 34)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, -3)
                    .disabled(isBusyWithSubmission)
                    .opacity(isBusyWithSubmission ? 0.38 : 1)
                    .accessibilityLabel("编辑管网")
                }

                Button {
                    Haptics.selection()
                    let nextExpanded = !panelExpanded
                    let apply = {
                        panelExpanded = nextExpanded
                        if nextExpanded { selectedFeature = nil }
                    }
                    if reduceMotion { apply() }
                    else { withAnimation(.spring(response: 0.28, dampingFraction: 0.86), apply) }
                } label: {
                    Image(systemName: panelExpanded ? "chevron.down" : "chevron.up")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(isImageryMap ? .white.opacity(0.94) : C.sub)
                        .frame(width: 28, height: 28)
                        .background(panelChipBg, in: Circle())
                        .frame(minWidth: 34, minHeight: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, -3)
                .accessibilityLabel(panelExpanded ? "收起面板" : "展开面板")
            }

            // ── 进度条 ──
            if !records.isEmpty {
                let ratio = Double(doneCount) / Double(max(1, records.count))
                GeometryReader { barGeo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(panelTrackBg)
                        Capsule()
                            .fill(pendingCount == 0 ? panelGreenText : panelAccentText)
                            .frame(width: max(ratio > 0 ? 6 : 0, barGeo.size.width * CGFloat(max(0, min(1, ratio)))))
                    }
                }
                .frame(height: 3.5)
                .accessibilityLabel("管网巡检进度")
                .accessibilityValue("\(Int((ratio * 100).rounded()))%")
            }

            if panelExpanded {
                if plans.isEmpty {
                    HStack(spacing: 6) {
                        if loadingPlans {
                            ProgressView()
                                .tint(isImageryMap ? .white : nil)
                                .scaleEffect(0.75)
                        }
                        Text(loadingPlans ? "正在读取管网任务…" : (taskError ?? "\(activeDateString) 暂无管网巡检任务"))
                            .font(.caption)
                            .foregroundStyle(taskError != nil ? panelErrorText : panelSubText)
                        Spacer(minLength: 4)
                        if taskError != nil && !loadingPlans {
                            Button("重试") { Task { await loadPlans() } }
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(panelAccentText)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(panelChipBg, in: Capsule())
                        }
                    }
                    .padding(.vertical, 1)
                } else {
                    HStack(spacing: 8) {
                        let planItems = plans.map { plan in
                            StablePopoverMenuItem(
                                id: plan.id,
                                title: "\(plan.name)  \(plan.rangeText)",
                                isSelected: plan.id == planID
                            )
                        }
                        StablePopoverMenu(
                            items: planItems,
                            disabled: isBusyWithSubmission || plans.count <= 1,
                            minWidth: 220,
                            maxWidth: 300
                        ) { selectedID in
                            guard selectedID != planID else { return }
                            runOrConfirmDiscardPhotos {
                                planID = selectedID
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(currentPlan.map { "\($0.name)  \($0.rangeText)" } ?? "选择巡检任务")
                                    .font(.caption.weight(.semibold).monospacedDigit())
                                    .lineLimit(1)
                                if plans.count > 1 {
                                    Image(systemName: "chevron.up.chevron.down")
                                        .font(.system(size: 9, weight: .semibold))
                                        .accessibilityHidden(true)
                                }
                            }
                            .foregroundColor(panelAccentText)
                            .frame(minHeight: 30, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .disabled(isBusyWithSubmission || plans.count <= 1)

                        Spacer(minLength: 4)
                        if let plan = currentPlan {
                            let phase = plan.phase(at: Date())
                            StatusPill(
                                text: phase.rawValue,
                                color: phase == .done ? (isImageryMap ? C.infoTeal : C.doneText) : (phase == .active ? panelAccentText : panelSubText)
                            )
                            .fixedSize(horizontal: true, vertical: false)
                        }
                    }

                    // 避免在液态玻璃底板内嵌原生玻璃分段器（玻璃套玻璃），改用实底胶囊切换器
                    if records.count > 1 {
                        let filterItems: [(Int, String)] = [
                            (0, "全部(\(records.count))"),
                            (1, "待检(\(pendingCount))"),
                            (2, "已检(\(doneCount))")
                        ]
                        HStack(spacing: 4) {
                            ForEach(filterItems, id: \.0) { idx, label in
                                let active = recordFilter == idx
                                Button {
                                    guard recordFilter != idx else { return }
                                    Haptics.selection()
                                    recordFilter = idx
                                } label: {
                                    Text(label)
                                        .font(.caption.weight(active ? .semibold : .medium))
                                        .monospacedDigit()
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.82)
                                        .foregroundColor(active ? (isImageryMap ? .white : C.text) : panelBodyText)
                                        .frame(maxWidth: .infinity, minHeight: 28)
                                        .padding(.horizontal, 6)
                                        .background(
                                            active
                                                ? (isImageryMap ? Color.white.opacity(0.28) : (colorScheme == .dark ? Color(hex: 0x33353D) : Color.white))
                                                : Color.clear,
                                            in: Capsule()
                                        )
                                        .shadow(
                                            color: (active && !isImageryMap) ? Color.black.opacity(colorScheme == .dark ? 0.28 : 0.10) : .clear,
                                            radius: 2.5, x: 0, y: 1
                                        )
                                        .contentShape(Capsule())
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(active ? .isSelected : [])
                            }
                        }
                        .padding(2.5)
                        .background(panelChipBg, in: Capsule())
                    }

                    if loadingRecords && records.isEmpty {
                        ProgressView("正在读取巡检点…")
                            .tint(isImageryMap ? .white : nil)
                            .foregroundColor(panelSubText)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                    if let pointError {
                        HStack(spacing: 8) {
                            Text(pointError)
                                .font(.caption)
                                .foregroundStyle(panelErrorText)
                            Spacer(minLength: 4)
                            if records.isEmpty && !planID.isEmpty && !loadingRecords {
                                Button("重试") { Task { await loadRecords(for: planID, quiet: false) } }
                                    .font(.caption2.weight(.semibold))
                                    .foregroundColor(panelAccentText)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(panelChipBg, in: Capsule())
                            }
                        }
                    }

                    let shownRecords = filteredRecords
                    if !shownRecords.isEmpty {
                        let lastRecordID = shownRecords.last?.id
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(shownRecords) { item in
                                    patrolPointRow(item)
                                    if item.id != lastRecordID {
                                        Rectangle().fill(panelDividerColor).frame(height: 0.5)
                                    }
                                }
                            }
                        }
                        .frame(maxHeight: verticalSizeClass == .compact ? 84 : 168)
                    } else if !loadingRecords && pointError == nil {
                        Text(records.isEmpty ? "该任务暂无巡检点" : "当前筛选下无巡检点")
                            .font(.caption)
                            .foregroundStyle(panelSubText)
                            .padding(.vertical, 4)
                    }

                    // ── 管网巡检闭环操作条：异常上报 / 图片补充 / 备注 / 完成提交 ──
                    if let plan = currentPlan {
                        let _ = remarksRevision
                        let hasRemarks = hasCurrentPlanRemarks
                        let submitDisabled = isBusyWithSubmission || plan.isSubmitted || loadingRecords || records.isEmpty
                        Rectangle().fill(panelDividerColor).frame(height: 0.5)
                        if dynamicTypeSize >= .xLarge {
                            VStack(spacing: 6) {
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 6) {
                                        pipelineToolButtons(plan: plan, hasRemarks: hasRemarks)
                                    }
                                }
                                pipelineSubmitButton(plan: plan, submitDisabled: submitDisabled, fullWidth: true)
                            }
                        } else {
                            HStack(spacing: 6) {
                                pipelineToolButtons(plan: plan, hasRemarks: hasRemarks)
                                Spacer(minLength: 2)
                                pipelineSubmitButton(plan: plan, submitDisabled: submitDisabled, fullWidth: false)
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func pipelineToolButtons(plan: Shift, hasRemarks: Bool) -> some View {
        Button { activeRoute = .report } label: {
            compactToolButton("异常", systemImage: "exclamationmark.triangle")
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.95))

        let mapPhotoItems: [StablePopoverMenuItem] = {
            var list: [StablePopoverMenuItem] = []
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                list.append(StablePopoverMenuItem(id: "camera", title: "拍照并预览编辑", isSelected: false, systemImage: "camera"))
            }
            list.append(StablePopoverMenuItem(
                id: "library",
                title: "从相册选择并编辑",
                isSelected: false,
                dividerAfter: !failedUploadPhotos.isEmpty,
                systemImage: "photo.on.rectangle.angled"
            ))
            if !failedUploadPhotos.isEmpty {
                list.append(StablePopoverMenuItem(
                    id: "retry",
                    title: "续传剩余 \(failedUploadPhotos.count) 张照片",
                    isSelected: false,
                    systemImage: "arrow.clockwise"
                ))
            }
            return list
        }()
        StablePopoverMenu(items: mapPhotoItems, minWidth: 200, maxWidth: 268) { action in
            switch action {
            case "camera":
                photoSheetDismissed = false
                showCamera = true
            case "library":
                photoSheetDismissed = false
                showLibrary = true
            case "retry":
                let retryBatch = failedUploadPhotos
                Task { await uploadSupplementPhotos(retryBatch) }
            default:
                break
            }
        } label: {
            if importingPhotoCount > 0 || uploadingPhotos {
                HStack(spacing: 4) {
                    ProgressView()
                        .tint(isImageryMap ? .white : nil)
                        .scaleEffect(0.7)
                    Text(importingPhotoCount > 0
                         ? "导入\(importingPhotoCount)"
                         : "\(max(1, uploadingPhotoStep))/\(max(1, uploadingPhotoCount))")
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                }
                .foregroundColor(panelAccentText)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .frame(minHeight: 34)
                .background(panelChipBg, in: Capsule())
            } else {
                compactToolButton(
                    failedUploadPhotos.isEmpty
                        ? (uploadedPhotoCount > 0 ? "已传\(uploadedPhotoCount)" : "拍照")
                        : "待续传\(failedUploadPhotos.count)",
                    systemImage: "camera",
                    tint: !failedUploadPhotos.isEmpty ? (isImageryMap ? Color(hex: 0xFBBF24) : C.warnOrange) : (uploadedPhotoCount > 0 ? panelAccentText : panelBodyText)
                )
            }
        }
        .disabled(uploadingPhotos || importingPhotoCount > 0)

        Button {
            if reduceMotion { showRemarks = true }
            else { withAnimation(.easeInOut(duration: 0.18)) { showRemarks = true } }
        } label: {
            compactToolButton(
                hasRemarks ? "已备注" : "备注",
                systemImage: hasRemarks ? "checkmark.square" : "note.text",
                tint: hasRemarks ? panelAccentText : panelBodyText
            )
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.95))
        .disabled(plan.isSubmitted)
        .opacity(plan.isSubmitted ? 0.38 : 1)
    }

    private func pipelineSubmitButton(plan: Shift, submitDisabled: Bool, fullWidth: Bool) -> some View {
        // 外层面板已为液态玻璃材质，此处使用实心高对比主胶囊，避免玻璃套玻璃导致光学浑浊
        Button {
            Haptics.impact(.medium)
            prepareShiftSubmission(for: plan)
        } label: {
            HStack(spacing: 5) {
                if submittingShift {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .tint(.white)
                        .scaleEffect(0.75)
                }
                Text(submittingShift ? "提交中…" : (plan.isSubmitted ? "已提交" : "完成任务"))
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .foregroundColor(submitDisabled && !submittingShift ? panelSubText : .white)
            .padding(.horizontal, 11)
            .padding(.vertical, 5)
            .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: 34)
            .fixedSize(horizontal: !fullWidth, vertical: false)
            .background(
                submitDisabled && !submittingShift
                    ? panelChipBg
                    : C.bar,
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        submitDisabled && !submittingShift ? panelDividerColor : Color.white.opacity(0.18),
                        lineWidth: 0.6
                    )
            )
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
        .disabled(submitDisabled)
    }

    private func compactToolButton(_ title: String, systemImage: String, tint: Color? = nil) -> some View {
        HStack(spacing: 3.5) {
            Image(systemName: systemImage).font(.caption.weight(.medium))
            Text(title)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .minimumScaleFactor(0.82)
        }
        .fixedSize(horizontal: true, vertical: false)
        .foregroundColor(tint ?? panelBodyText)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(minHeight: 34)
        .background(panelChipBg, in: Capsule())
    }

    private func patrolPointRow(_ item: PipelineRecord) -> some View {
        let matched = feature(for: item.id)
        let displayCoord = matched?.displayCenter
        let distMeters: CLLocationDistance? = locationTracker.currentLocation.flatMap { loc in
            guard let d = matched?.minimumDistanceMeters(from: loc.coordinate), d.isFinite, d >= 0 else { return nil }
            return d
        }
        let inRange = distMeters.map { Int($0.rounded()) <= 80 } ?? false
        let labelText = item.id.replacingOccurrences(of: "HLXPA", with: " → ")

        return HStack(spacing: 8) {
            Button {
                if let matched {
                    Haptics.selection()
                    if matched.kind == .point && !showPipePoints {
                        showPipePoints = true
                    }
                    let apply = {
                        selectedFeature = matched
                        panelExpanded = false
                    }
                    if reduceMotion { apply() }
                    else { withAnimation(.spring(response: 0.28, dampingFraction: 0.86), apply) }
                    if let c = matched.displayCenter {
                        focusCommand = PipelineFocusCommand(coordinate: c, spanMeters: 260, fitAll: false)
                    }
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(labelText)
                        .font(.system(size: 13.5, weight: selectedFeature?.id == matched?.id ? .semibold : .regular))
                        .foregroundColor(selectedFeature?.id == matched?.id ? panelAccentText : panelBodyText)
                        .lineLimit(1)
                    if let distMeters {
                        Text(inRange ? "距你 \(Int(distMeters.rounded()))m · 可打卡" : "距你 \(Self.formatMeters(distMeters))")
                            .font(.caption2.monospacedDigit())
                            .foregroundColor(inRange ? panelGreenText : panelSubText)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let displayCoord {
                Button {
                    openNavigation(to: displayCoord, name: labelText)
                } label: {
                    Image(systemName: "arrow.triangle.turn.up.right.diamond")
                        .font(.footnote)
                        .foregroundColor(panelSubText)
                        .frame(width: 38, height: 38)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("导航至该巡检点")
            }

            if item.done {
                Label("已巡检", systemImage: "checkmark.circle.fill")
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(panelGreenText)
            } else {
                Button {
                    Task { await checkIn(item) }
                } label: {
                    HStack(spacing: 4) {
                        if submitting == item.id {
                            ProgressView().tint(.white).scaleEffect(0.7)
                        }
                        Text(submitting == item.id ? "打卡中…" : "现场打卡")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(minHeight: 34)
                    .background(inRange ? C.okGreenSolid : C.bar, in: Capsule())
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.95))
                .disabled(isBusyWithSubmission || currentPlan?.isSubmitted == true)
            }
        }
        .frame(minHeight: 44)
        .padding(.vertical, 2)
    }

    // MARK: - 坐标匹配、导航与测距辅助

    private func feature(for recordID: String) -> PipelineMapData.Feature? {
        map?.feature(for: recordID)
    }

    private func distanceLabel(to coordinate: CLLocationCoordinate2D) -> String? {
        guard let loc = locationTracker.currentLocation else { return nil }
        let d = loc.distance(from: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude))
        return "距当前位置 " + Self.formatMeters(d)
    }

    private static func formatMeters(_ meters: CLLocationDistance) -> String {
        if meters < 1000 { return "\(Int(meters.rounded()))m" }
        return String(format: "%.1fkm", meters / 1000.0)
    }

    private static let canOpenAmap: Bool = {
        guard let url = URL(string: "iosamap://") else { return false }
        return UIApplication.shared.canOpenURL(url)
    }()

    private static let canOpenBaiduMaps: Bool = {
        guard let url = URL(string: "baidumap://") else { return false }
        return UIApplication.shared.canOpenURL(url)
    }()

    private func openNavigation(to gcjCoordinate: CLLocationCoordinate2D, name: String) {
        let target = MapNavigationTarget(name: name, gcjCoordinate: gcjCoordinate)
        if Self.canOpenAmap || Self.canOpenBaiduMaps {
            navTarget = target
            showNavChooser = true
        } else {
            openAppleMaps(target)
        }
    }

    private func openAppleMaps(_ target: MapNavigationTarget) {
        let placemark = MKPlacemark(coordinate: target.gcjCoordinate)
        let item = MKMapItem(placemark: placemark)
        item.name = target.name
        item.openInMaps(launchOptions: [
            MKLaunchOptionsDirectionsModeKey: locationOnly
                ? MKLaunchOptionsDirectionsModeDriving
                : MKLaunchOptionsDirectionsModeWalking
        ])
    }

    private func openAmap(_ target: MapNavigationTarget) {
        var components = URLComponents(string: "iosamap://navi")
        components?.queryItems = [
            URLQueryItem(name: "sourceApplication", value: "运营管理"),
            URLQueryItem(name: "poiname", value: target.name),
            URLQueryItem(name: "lat", value: String(format: "%.6f", target.gcjCoordinate.latitude)),
            URLQueryItem(name: "lon", value: String(format: "%.6f", target.gcjCoordinate.longitude)),
            URLQueryItem(name: "dev", value: "0"),
            URLQueryItem(name: "style", value: "2")
        ]
        if let url = components?.url {
            UIApplication.shared.open(url)
        }
    }

    private func openBaiduMaps(_ target: MapNavigationTarget) {
        let bd = PatrolLocationFix.gcj02ToBd09(target.gcjCoordinate)
        let safeName = target.name
            .replacingOccurrences(of: "|", with: " ")
            .replacingOccurrences(of: ":", with: " ")
            .replacingOccurrences(of: "&", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = safeName.isEmpty ? "目标点位" : safeName
        let dest = "name:\(finalName)|latlng:\(String(format: "%.6f", bd.latitude)),\(String(format: "%.6f", bd.longitude))"
        var components = URLComponents(string: "baidumap://map/direction")
        components?.queryItems = [
            URLQueryItem(name: "origin", value: "{{我的位置}}"),
            URLQueryItem(name: "destination", value: dest),
            URLQueryItem(name: "coord_type", value: "bd09ll"),
            URLQueryItem(name: "mode", value: locationOnly ? "driving" : "walking"),
            URLQueryItem(name: "src", value: "ios.patrol.checkin")
        ]
        if let url = components?.url {
            UIApplication.shared.open(url)
        }
    }

    // MARK: - 管网图层内存缓存（10 分钟，二次进入免重下数 MB ArcGIS GeoJSON）

    @MainActor
    private static var mapDataCache: [String: (data: PipelineMapData, savedAt: Date)] = [:]

    @MainActor
    private static func mapCacheKey(for unit: String) -> String {
        "\(Net.server)|\(unit)"
    }

    @MainActor
    private static func cachedMapData(for unit: String) -> PipelineMapData? {
        guard !unit.isEmpty,
              let entry = mapDataCache[mapCacheKey(for: unit)],
              Date().timeIntervalSince(entry.savedAt) < 600 else {
            return nil
        }
        return entry.data
    }

    @MainActor
    static func clearCache() {
        mapDataCache.removeAll()
        PipelineMapSnapshotCache.shared.clearAll()
        PipelineMapHostPool.shared.clear()
    }

    private func patchMapAsset(assetID: String, merged: [String: Any], geometryChanged: Bool) {
        let currentUnit = activeUnit
        if geometryChanged {
            Self.mapDataCache.removeValue(forKey: Self.mapCacheKey(for: currentUnit))
            Task { await loadMap(forceRefresh: true) }
            return
        }
        guard let existing = map else { return }
        let patched = existing.patchingAsset(assetID: assetID, merged: merged)
        map = patched
        Self.mapDataCache[Self.mapCacheKey(for: currentUnit)] = (patched, Date())
        if let sel = selectedFeature, sel.editable?.id == assetID {
            selectedFeature = patched.feature(for: sel.id) ?? sel
        }
    }

    nonisolated private static func pickMatchingBizConfig(from raw: Any, unitID: String, plantName: String) -> [String: Any]? {
        guard let rows = Net.objectRows(Net.dict(raw)["result"]), !rows.isEmpty else { return nil }
        if rows.count == 1 { return rows[0] }
        let idKeys = ["unitId", "unitid", "bizId", "bizid", "id", "companyId", "companyid", "orgId", "orgid", "UNIT_ID", "BIZ_ID"]
        if let exactByID = rows.first(where: { row in
            idKeys.contains { Net.str(row, $0) == unitID }
        }) {
            return exactByID
        }
        let cleanPlant = PlantReadingValue.clean(plantName)
        if !cleanPlant.isEmpty {
            let nameKeys = ["unitName", "bizName", "name", "companyName", "BIZ_NAME", "UNIT_NAME"]
            if let exactByName = rows.first(where: { row in
                nameKeys.contains {
                    let v = PlantReadingValue.clean(Net.str(row, $0))
                    return !v.isEmpty && (v == cleanPlant || v.contains(cleanPlant) || cleanPlant.contains(v))
                }
            }) {
                return exactByName
            }
        }
        return rows.first
    }

    // MARK: - 网络请求与巡检闭环

    private func loadMap(forceRefresh: Bool = false) async {
        let requestedUnit = activeUnit
        let reqID = UUID()
        mapRequestID = reqID
        if app.isAggregateUnit && requestedUnit == app.unit {
            loading = false
            map = nil
            mapError = locationOnly
                ? "当前为汇总单位，请在右上角切换至具体厂区查看位置"
                : "当前为汇总单位，请在右上角切换至具体厂区查看管网"
            return
        }
        if !forceRefresh && !locationOnly, let cached = Self.cachedMapData(for: requestedUnit) {
            map = cached
            mapError = nil
            loading = false
            lastLoadedMapUnit = requestedUnit
            return
        }
        let ns = DiskSWRCache.currentNamespace()
        let bizDiskKey = "pipe_biz_v1|\(requestedUnit)"
        loading = (map == nil)
        defer { if mapRequestID == reqID { loading = false } }
        var publishedSeed = false
        do {
            var config: [String: Any]?
            var bizNeedsBackgroundRefresh = false
            if !forceRefresh,
               let cachedBiz = await DiskSWRCache.shared.loadRawData(
                    namespace: ns,
                    key: bizDiskKey,
                    freshTTL: 24 * 3600,
                    maxStaleTTL: 7 * 86400
               ) {
                config = await Task.detached(priority: .userInitiated) {
                    (try? JSONSerialization.jsonObject(with: cachedBiz.value)) as? [String: Any]
                }.value
                bizNeedsBackgroundRefresh = !cachedBiz.isFresh
            }
            try Task.checkCancellation()
            guard mapRequestID == reqID, requestedUnit == activeUnit else { return }
            if config == nil {
                let raw = try await Net.shared.query(
                    "SIPAIIS_DataCenter/visual/datacenterVisual4Biz/getBizInfoAll.do",
                    ["unitId": requestedUnit, "tags": "DACCJS,DACCCS", "ng": ""])
                try Task.checkCancellation()
                guard mapRequestID == reqID, requestedUnit == activeUnit else { return }
                guard let fetchedConfig = Self.pickMatchingBizConfig(from: raw, unitID: requestedUnit, plantName: activePlant) else {
                    throw APIError.message(Net.message(raw, fallback: "未获取到厂区地图配置"))
                }
                config = fetchedConfig
                if JSONSerialization.isValidJSONObject(fetchedConfig),
                   let bizData = try? JSONSerialization.data(withJSONObject: fetchedConfig) {
                    DiskSWRCache.shared.saveRawData(bizData, namespace: ns, key: bizDiskKey)
                }
            } else if bizNeedsBackgroundRefresh {
                // 超过 24h 的旧厂区地图配置先立即渲染，后台静默刷新磁盘缓存
                let expectedPlantName = activePlant
                Task.detached(priority: .utility) {
                    guard let raw = try? await Net.shared.query(
                        "SIPAIIS_DataCenter/visual/datacenterVisual4Biz/getBizInfoAll.do",
                        ["unitId": requestedUnit, "tags": "DACCJS,DACCCS", "ng": ""],
                        background: true
                    ),
                          let fetchedConfig = Self.pickMatchingBizConfig(from: raw, unitID: requestedUnit, plantName: expectedPlantName),
                          JSONSerialization.isValidJSONObject(fetchedConfig),
                          let bizData = try? JSONSerialization.data(withJSONObject: fetchedConfig) else { return }
                    DiskSWRCache.shared.saveRawData(bizData, namespace: ns, key: bizDiskKey)
                }
            }
            guard let config else {
                throw APIError.message("未获取到厂区地图配置")
            }
            let latText = Net.str(config, "lttd").isEmpty ? Net.str(config, "LTTD") : Net.str(config, "lttd")
            let lonText = Net.str(config, "lgtd").isEmpty ? Net.str(config, "LGTD") : Net.str(config, "lgtd")
            let rawCandidate = CLLocationCoordinate2D(latitude: Double(latText) ?? .nan,
                                                      longitude: Double(lonText) ?? .nan)
            let safeRaw = PipelineGeometry.sanitizeCoordinate(rawCandidate)
            let customDisplay = PlantCustomPinStore.saved(for: requestedUnit)
            hasCustomPlantPin = (customDisplay != nil)
            let datum = plantDatum
            let displayCoordinate = customDisplay ?? safeRaw.map { datum.toMapDisplay($0) }
            let wgsCoordinate = customDisplay.map { PatrolLocationFix.gcj02ToWgs84($0) } ?? safeRaw.map { datum.toWGS84($0) }
            if locationOnly {
                guard let displayCoordinate, let wgsCoordinate else {
                    throw APIError.message("当前厂区未配置位置坐标")
                }
                let marker = MKPointAnnotation()
                marker.coordinate = displayCoordinate
                marker.title = activePlant
                try Task.checkCancellation()
                guard mapRequestID == reqID, requestedUnit == activeUnit else { return }
                map = PipelineMapData(
                    rawCenter: safeRaw,
                    displayCenter: displayCoordinate,
                    wgsCenter: wgsCoordinate,
                    lines: [],
                    points: [.init(id: requestedUnit, name: activePlant, kind: .point,
                                   shapes: [marker], wgsCenter: wgsCoordinate, displayCenter: displayCoordinate)]
                )
                mapError = nil
                lastLoadedMapUnit = requestedUnit
                return
            }
            let linePath = Net.str(config, "LINE_MAP_URL")
            let pointPath = Net.str(config, "POINT_MAP_URL")
            let line = try PipelineMapData.layer(linePath)
            let point = try PipelineMapData.layer(pointPath)
            guard line != nil || point != nil else {
                throw APIError.message("该厂区尚未配置管网图层")
            }
            // P0-28: 厂区中心坐标就绪即先发布轻量底图种子，让 MKMapView 立刻拉瓦片并展示底部面板，不再死等 GeoJSON 下载完成
            if map == nil, safeRaw != nil || displayCoordinate != nil {
                map = PipelineMapData(
                    rawCenter: safeRaw,
                    displayCenter: displayCoordinate,
                    wgsCenter: wgsCoordinate,
                    lines: [],
                    points: []
                )
                publishedSeed = true
                mapError = nil
            }
            async let lineResult: Result<[PipelineMapData.Feature], Error> = {
                do { return .success(try await PipelineMapData.features(line, kind: .line, servicePath: linePath, namespace: ns, forceRefresh: forceRefresh)) }
                catch { return .failure(error) }
            }()
            async let pointResult: Result<[PipelineMapData.Feature], Error> = {
                do { return .success(try await PipelineMapData.features(point, kind: .point, servicePath: pointPath, namespace: ns, forceRefresh: forceRefresh)) }
                catch { return .failure(error) }
            }()
            let (lRes, pRes) = await (lineResult, pointResult)
            try Task.checkCancellation()
            guard mapRequestID == reqID, requestedUnit == activeUnit else { return }
            var lineFeatures: [PipelineMapData.Feature] = []
            var pointFeatures: [PipelineMapData.Feature] = []
            var layerError: Error?
            switch lRes {
            case .success(let list): lineFeatures = list
            case .failure(let err): layerError = err
            }
            switch pRes {
            case .success(let list): pointFeatures = list
            case .failure(let err): if layerError == nil { layerError = err }
            }
            if lineFeatures.isEmpty && pointFeatures.isEmpty, let layerError {
                throw layerError
            }
            let capturedLines = lineFeatures
            let capturedPoints = pointFeatures
            let refreshedMap = await Task.detached(priority: .userInitiated) {
                PipelineMapData(
                    rawCenter: safeRaw,
                    displayCenter: displayCoordinate,
                    wgsCenter: wgsCoordinate,
                    lines: capturedLines,
                    points: capturedPoints
                )
            }.value
            try Task.checkCancellation()
            guard mapRequestID == reqID, requestedUnit == activeUnit else { return }
            if Self.mapDataCache.count >= 8 {
                if let oldest = Self.mapDataCache.min(by: { $0.value.savedAt < $1.value.savedAt })?.key {
                    Self.mapDataCache.removeValue(forKey: oldest)
                }
            }
            Self.mapDataCache[Self.mapCacheKey(for: requestedUnit)] = (refreshedMap, Date())
            map = refreshedMap
            if let prevSelected = selectedFeature {
                selectedFeature = refreshedMap.feature(for: prevSelected.id)
            }
            mapError = nil
            lastLoadedMapUnit = requestedUnit
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && mapRequestID == reqID && requestedUnit == activeUnit {
                if publishedSeed {
                    map = nil
                }
                mapError = error.localizedDescription
            }
        }
    }

    private func loadPlans() async {
        let requestedUnit = activeUnit
        let requestedDate = activeDateString
        let reqID = UUID()
        planRequestID = reqID
        if app.isAggregateUnit && requestedUnit == app.unit {
            loadingPlans = false
            plans = []
            planID = ""
            records = []
            taskError = nil
            return
        }
        let ns = DiskSWRCache.currentNamespace()
        let plansKey = "pipe_plans_v1|\(requestedUnit)|\(requestedDate)"
        var hydratedFresh = false
        if plans.isEmpty,
           let cached = await DiskSWRCache.shared.load([Shift].self, namespace: ns, key: plansKey, freshTTL: 45, maxStaleTTL: 24 * 3600) {
            guard !Task.isCancelled, planRequestID == reqID, requestedUnit == activeUnit, requestedDate == activeDateString else { return }
            plans = cached.value
            let preservedID = (!planID.isEmpty && plans.contains(where: { $0.id == planID })) ? planID : nil
            let nextPlanID = preservedID ?? plans.first { $0.phase(at: Date()) == .active }?.id ?? plans.first?.id ?? ""
            lastLoadedPlanKey = "\(requestedUnit)|\(requestedDate)"
            hydratedFresh = cached.isFresh
            if !nextPlanID.isEmpty {
                planID = nextPlanID
                inFlightRecordPlanID = nextPlanID
                await loadRecords(for: nextPlanID, quiet: !records.isEmpty)
            }
            if hydratedFresh {
                loadingPlans = false
                return
            }
        }
        loadingPlans = plans.isEmpty
        taskError = nil
        defer { if planRequestID == reqID { loadingPlans = false } }
        do {
            let raw = try await Net.shared.postWithQueryItems(
                "\(patrolRoot)/patrolRecord/getPatrolRecordByDay4Gis.do",
                ["unitId": requestedUnit, "type": "G", "patrolDate": requestedDate, "ng": ""], readOnly: true)
            try Task.checkCancellation()
            guard planRequestID == reqID, requestedUnit == activeUnit, requestedDate == activeDateString else { return }
            guard let rows = Net.objectRows(Net.dict(raw)["result"]) else {
                throw APIError.message(Net.message(raw, fallback: "未获取到管网任务"))
            }
            let decodedPlans: [Shift] = rows.compactMap { row in
                let id = Net.str(row, "id")
                guard !id.isEmpty else { return nil }
                return Shift(id: id, name: Net.str(row, "name"),
                             start: Net.str(row, "startTime"), end: Net.str(row, "endTime"),
                             resultId: "", serverStatus: Net.str(row, "status"), patrolType: "G")
            }
            plans = decodedPlans
            DiskSWRCache.shared.save(decodedPlans, namespace: ns, key: plansKey)
            let preservedID = (!planID.isEmpty && plans.contains(where: { $0.id == planID })) ? planID : nil
            let nextPlanID = preservedID ?? plans.first { $0.phase(at: Date()) == .active }?.id ?? plans.first?.id ?? ""
            lastLoadedPlanKey = "\(requestedUnit)|\(requestedDate)"
            if !nextPlanID.isEmpty {
                let changedPlan = planID != nextPlanID
                if changedPlan { planID = nextPlanID }
                inFlightRecordPlanID = nextPlanID
                await loadRecords(for: nextPlanID, quiet: !changedPlan && !records.isEmpty)
            } else {
                planID = ""
                records = []
            }
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && planRequestID == reqID && requestedUnit == activeUnit && requestedDate == activeDateString && plans.isEmpty {
                taskError = error.localizedDescription
            }
        }
    }

    private func loadRecords(for id: String, quiet: Bool = false) async {
        let reqID = UUID()
        recordRequestID = reqID
        inFlightRecordPlanID = id
        defer {
            if recordRequestID == reqID {
                loadingRecords = false
                if inFlightRecordPlanID == id { inFlightRecordPlanID = "" }
            }
        }
        let ns = DiskSWRCache.currentNamespace()
        let recordsKey = "pipe_records_v1|\(id)"
        var hydratedFresh = false
        if !quiet && (lastLoadedRecordPlanID != id || records.isEmpty) {
            if let cached = await DiskSWRCache.shared.load([PipelineRecord].self, namespace: ns, key: recordsKey, freshTTL: 30, maxStaleTTL: 24 * 3600) {
                guard !Task.isCancelled, recordRequestID == reqID, planID == id else { return }
                records = cached.value
                lastLoadedRecordPlanID = id
                hydratedFresh = cached.isFresh
                if hydratedFresh {
                    return
                }
            }
        }
        let samePlan = (lastLoadedRecordPlanID == id && !records.isEmpty)
        if !quiet && !samePlan {
            loadingRecords = true
            records = []
        } else if records.isEmpty {
            loadingRecords = true
        }
        pointError = nil
        do {
            let raw = try await Net.shared.postWithQueryItems(
                "\(patrolRoot)/patrolPoint/getPatrolPointForRecord.do",
                ["patrolRecordId": id], readOnly: true)
            guard let rows = Net.objectRows(Net.dict(raw)["result"]) else {
                throw APIError.message(Net.message(raw, fallback: "未获取到任务巡检点"))
            }
            try Task.checkCancellation()
            guard recordRequestID == reqID, planID == id else { return }
            var seen: Set<String> = []
            let decoded: [PipelineRecord] = rows.compactMap { row in
                let pid = Net.str(row, "patrolPointId")
                guard !pid.isEmpty, seen.insert(pid).inserted else { return nil }
                let st = Net.str(row, "status")
                return PipelineRecord(id: pid, done: st == "已巡检" || st == "3")
            }
            records = decoded
            lastLoadedRecordPlanID = id
            DiskSWRCache.shared.save(decoded, namespace: ns, key: recordsKey)
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && recordRequestID == reqID && planID == id && (!samePlan || !quiet) {
                pointError = error.localizedDescription
            }
        }
    }

    private func checkIn(_ item: PipelineRecord) async {
        guard !isBusyWithSubmission, !item.done,
              let plan = plans.first(where: { $0.id == planID }) else { return }
        if let restriction = plan.checkInRestriction(at: Date()) {
            pointError = restriction
            app.show(restriction, style: .error)
            return
        }
        guard let targetFeature = feature(for: item.id),
              targetFeature.wgsCenter != nil || !targetFeature.wgsPolylines.isEmpty || !targetFeature.wgsPolygons.isEmpty else {
            let msg = "该巡检点在管网图层中没有匹配坐标"
            pointError = msg
            app.show(msg, style: .error)
            return
        }
        submitting = item.id
        pointError = nil
        defer { submitting = nil }
        do {
            let fix: PatrolLocationFix
            if locationTracker.accuracyAuthorization == .fullAccuracy,
               let live = locationTracker.currentLocation,
               CLLocationCoordinate2DIsValid(live.coordinate),
               live.horizontalAccuracy >= 0, live.horizontalAccuracy <= 25,
               abs(live.timestamp.timeIntervalSinceNow) <= 15,
               (73.66...135.05).contains(live.coordinate.longitude),
               (3.86...53.55).contains(live.coordinate.latitude) {
                fix = PatrolLocationFix(coordinate: live.coordinate, timestamp: live.timestamp)
            } else {
                fix = try await PatrolSubmissionLocation(desiredAccuracy: kCLLocationAccuracyBest, requirePreciseAccuracy: true).read()
            }
            guard planID == plan.id else { return }
            guard let dist = targetFeature.minimumDistanceMeters(from: fix.coordinate), dist >= 0, dist.isFinite else {
                throw APIError.message("当前管网点位坐标异常，无法测距打卡")
            }
            let roundedDist = Int(dist.rounded())
            guard roundedDist <= 80 else {
                throw APIError.message("当前距该点约 \(roundedDist) 米，请到 80 米以内再打卡")
            }
            if let restriction = plan.checkInRestriction(at: Date()) { throw APIError.message(restriction) }
            let raw: Any
            do {
                raw = try await Net.shared.postWithQueryItems(
                    "\(patrolRoot)/patrolRecord/updatePatrolPoint4GIS.do",
                    ["patrolRecordId": plan.id, "patrolPointId": item.id], readOnly: false)
            } catch where Net.isUnconfirmedNetworkError(error) {
                throw APIError.message("打卡结果未确认，请点击右上角刷新查看状态")
            }
            guard Net.str(Net.dict(raw), "code") == "1" else {
                throw APIError.message(Net.message(raw, fallback: "管网打卡未完成，请重试"))
            }
            guard planID == plan.id else { return }
            if let index = records.firstIndex(where: { $0.id == item.id }) {
                records[index].done = true
                DiskSWRCache.shared.save(records, namespace: DiskSWRCache.currentNamespace(), key: "pipe_records_v1|\(plan.id)")
            }
            Haptics.success()
            app.show("管网点位打卡成功", style: .success)
        } catch {
            if planID == plan.id && !Task.isCancelled && !(error is CancellationError) {
                Haptics.error()
                pointError = error.localizedDescription
                app.show(error.localizedDescription, style: .error)
            }
        }
    }

    private func handlePickedSupplementPhotos(_ incoming: [UploadPhotoDraft]) {
        guard !incoming.isEmpty else { return }
        var knownAssets = uploadedAssetIDs
        var knownFingerprints = uploadedFingerprints
        for item in failedUploadPhotos {
            if let aid = item.assetID, !aid.isEmpty { knownAssets.insert(aid) }
            if let fp = item.fingerprint, !fp.isEmpty { knownFingerprints.insert(fp) }
        }
        let deduped = UploadPhotoDraft.deduplicate(
            incoming: incoming,
            existingAssetIDs: knownAssets,
            existingFingerprints: knownFingerprints
        )
        if deduped.skipped > 0 {
            app.show("已自动跳过 \(deduped.skipped) 张重复照片")
        }
        guard !deduped.accepted.isEmpty else { return }
        pendingPhotoReview = deduped.accepted
        if !showCamera && !showLibrary && photoSheetDismissed {
            presentPendingPhotoReviewIfReady()
        }
    }

    private func presentPendingPhotoReviewIfReady() {
        guard !showCamera, !showLibrary, photoSheetDismissed, activePhotoReview == nil,
              let batch = pendingPhotoReview, !batch.isEmpty else { return }
        pendingPhotoReview = nil
        activePhotoReview = PhotoReviewBatch(drafts: batch)
    }

    private func uploadSupplementPhotos(_ batch: [UploadPhotoDraft]) async {
        let targetPlanID = planID
        guard !uploadingPhotos, !submittingShift, !batch.isEmpty, !targetPlanID.isEmpty else { return }
        uploadingPhotos = true
        uploadingPhotoStep = 1
        uploadingPhotoCount = batch.count
        defer { uploadingPhotos = false }
        let result = await PatrolPhotoUploader.uploadDrafts(batch, recordId: targetPlanID) { step, total in
            uploadingPhotoStep = step
            uploadingPhotoCount = total
        }
        guard planID == targetPlanID else { return }
        if !result.uploadedDrafts.isEmpty {
            for draft in result.uploadedDrafts {
                if let aid = draft.assetID, !aid.isEmpty { uploadedAssetIDs.insert(aid) }
                if let fp = draft.fingerprint, !fp.isEmpty { uploadedFingerprints.insert(fp) }
            }
            uploadedPhotoCount += result.uploadedDrafts.count
        }
        let uploadedIDs = Set(result.uploadedDrafts.map(\.id))
        var mergedFailed = failedUploadPhotos.filter { !uploadedIDs.contains($0.id) }
        var existingFailedIDs = Set(mergedFailed.map(\.id))
        let newRemaining = result.remaining.filter { existingFailedIDs.insert($0.id).inserted }
        if !newRemaining.isEmpty {
            let compacted = await Task.detached(priority: .utility) {
                newRemaining.map { $0.compactedForRetryQueue() }
            }.value
            mergedFailed.append(contentsOf: compacted)
        }
        failedUploadPhotos = mergedFailed

        if let error = result.error {
            let msg = result.uploadedDrafts.isEmpty
                ? "照片上传失败：\(error.localizedDescription)"
                : "已上传 \(result.uploadedDrafts.count) 张，剩余 \(mergedFailed.count) 张可点击拍照菜单续传"
            pointError = msg
            app.show(msg, style: result.uploadedDrafts.isEmpty ? .error : .info)
        } else {
            Haptics.success()
            app.show("已补充 \(result.uploadedDrafts.count) 张现场照片", style: .success)
        }
    }

    private func prepareShiftSubmission(for plan: Shift) {
        guard !isBusyWithSubmission, !plan.isSubmitted else { return }
        if let restriction = plan.checkInRestriction(at: Date()) {
            pointError = restriction
            app.show(restriction)
            return
        }
        let remarks = TaskRemarksScreen.draft(userID: Net.shared.userid, unit: activeUnit, recordID: plan.id)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if pendingCount > 0 && remarks.isEmpty {
            let msg = "还有未巡检点位，请先点击「备注」填写说明后再提交"
            pointError = msg
            app.show(msg)
            showRemarks = true
            return
        }
        confirmShiftSubmit = true
    }

    private func submitCurrentShift() async {
        guard !isBusyWithSubmission, let plan = currentPlan, !plan.isSubmitted else { return }
        if let restriction = plan.checkInRestriction(at: Date()) {
            pointError = restriction
            app.show(restriction)
            return
        }
        let remarks = TaskRemarksScreen.draft(userID: Net.shared.userid, unit: activeUnit, recordID: plan.id)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if pendingCount > 0 && remarks.isEmpty {
            let msg = "还有未巡检点位，请先点击「备注」填写说明后再提交"
            pointError = msg
            app.show(msg)
            showRemarks = true
            return
        }
        submittingShift = true
        pointError = nil
        defer { submittingShift = false }
        do {
            let workerID = Net.shared.userid
            let fix: PatrolLocationFix
            if let live = locationTracker.currentLocation,
               CLLocationCoordinate2DIsValid(live.coordinate),
               live.horizontalAccuracy >= 0, live.horizontalAccuracy <= 50,
               abs(live.timestamp.timeIntervalSinceNow) <= 15,
               (73.66...135.05).contains(live.coordinate.longitude),
               (3.86...53.55).contains(live.coordinate.latitude) {
                fix = PatrolLocationFix(coordinate: live.coordinate, timestamp: live.timestamp)
            } else {
                fix = try await PatrolSubmissionLocation().read()
            }
            guard planID == plan.id else { return }
            let posRes = try await Net.shared.postJSONArray(
                "\(patrolRoot)/workerPosition/saveBatch.do",
                [fix.payload(for: plan.id, workerID: workerID)])
            guard Net.str(Net.dict(posRes), "code") == "1" else {
                throw APIError.message(Net.message(posRes, fallback: "现场位置上传失败"))
            }
            guard planID == plan.id else { return }
            let allDoneAtSubmit = pendingCount == 0
            let res: Any
            do {
                res = try await Net.shared.post(
                    "\(patrolRoot)/patrolRecord/updatePatrolRecordByAPP.do",
                    ["id": plan.id, "workResult": remarks, "workerId": workerID])
            } catch where Net.isUnconfirmedNetworkError(error) {
                throw APIError.message("提交结果未确认，请点击右上角刷新查看任务状态")
            }
            guard Net.str(Net.dict(res), "code") == "1" else {
                throw APIError.message(Net.message(res, fallback: "管网任务提交未完成，请重试"))
            }
            if let idx = plans.firstIndex(where: { $0.id == plan.id }) {
                let doneNow = planID == plan.id ? pendingCount == 0 : allDoneAtSubmit
                plans[idx].serverStatus = doneNow ? "3" : "4"
                plans[idx].workResult = remarks
                DiskSWRCache.shared.save(plans, namespace: DiskSWRCache.currentNamespace(), key: "pipe_plans_v1|\(activeUnit)|\(activeDateString)")
            }
            TaskRemarksScreen.clearDraft(userID: workerID, unit: activeUnit, recordID: plan.id)
            hasCurrentPlanRemarks = false
            app.patrolRevision += 1
            Haptics.success()
            app.show("管网巡检任务提交成功", style: .success)
        } catch {
            if planID == plan.id && !Task.isCancelled && !(error is CancellationError) {
                Haptics.error()
                pointError = error.localizedDescription
                app.show(error.localizedDescription)
            }
        }
    }
}

private struct PipelineRecord: Identifiable, Codable {
    let id: String
    var done: Bool
}

private struct PipelineMapData {
    struct Feature: Identifiable {
        let id: String
        let name: String
        var kind: PipelineEditableAsset.Kind? = nil
        let shapes: [MKShape]
        var editable: PipelineEditableAsset? = nil
        let wgsCenter: CLLocationCoordinate2D?
        let displayCenter: CLLocationCoordinate2D?
        var wgsPolylines: [[CLLocationCoordinate2D]] = []
        var wgsPolygons: [[CLLocationCoordinate2D]] = []

        func minimumDistanceMeters(from origin: CLLocationCoordinate2D) -> CLLocationDistance? {
            PipelineGeometry.minimumDistanceMeters(
                from: origin,
                toPolylines: wgsPolylines,
                polygons: wgsPolygons,
                fallbackCenter: wgsCenter
            )
        }
    }

    let id: UUID
    let rawCenter: CLLocationCoordinate2D?
    let displayCenter: CLLocationCoordinate2D?
    let wgsCenter: CLLocationCoordinate2D?
    let lines: [Feature]
    let points: [Feature]
    let metadataVersion: Int
    private let featureLookup: [String: Feature]
    private let featureIDsByKey: [String: [String]]

    init(id: UUID = UUID(),
         metadataVersion: Int = 0,
         rawCenter: CLLocationCoordinate2D?,
         displayCenter: CLLocationCoordinate2D?,
         wgsCenter: CLLocationCoordinate2D?,
         lines: [Feature],
         points: [Feature]) {
        self.id = id
        self.metadataVersion = metadataVersion
        self.rawCenter = rawCenter
        self.displayCenter = displayCenter
        self.wgsCenter = wgsCenter
        self.lines = lines
        self.points = points

        let allFeatures = lines + points
        var lookup: [String: Feature] = [:]
        var idBuckets: [String: [String]] = [:]
        lookup.reserveCapacity(allFeatures.count * 2)
        idBuckets.reserveCapacity(allFeatures.count * 2)

        for f in allFeatures {
            if !f.id.isEmpty {
                if lookup[f.id] == nil { lookup[f.id] = f }
                idBuckets[f.id, default: []].append(f.id)
            }
        }
        for f in allFeatures {
            if !f.name.isEmpty {
                if lookup[f.name] == nil { lookup[f.name] = f }
                if f.name != f.id {
                    idBuckets[f.name, default: []].append(f.id)
                }
            }
            if f.id.contains("HLXPA") {
                let parts = f.id.components(separatedBy: "HLXPA")
                if parts.count == 2 {
                    let reversed = "\(parts[1])HLXPA\(parts[0])"
                    if reversed != f.id {
                        if lookup[reversed] == nil { lookup[reversed] = f }
                        idBuckets[reversed, default: []].append(f.id)
                    }
                }
            }
        }
        self.featureLookup = lookup
        self.featureIDsByKey = idBuckets
    }

    /// 纯属性修改就地补丁：保持同一 `id`，MapKit 零重绘且免重下数 MB ArcGIS GeoJSON
    func patchingAsset(assetID: String, merged: [String: Any]) -> PipelineMapData {
        func patchList(_ list: [Feature]) -> [Feature] {
            list.map { f in
                guard let ed = f.editable, ed.id == assetID else { return f }
                let updatedEditable = ed.withUpdatedAttributes(merged)
                let newName = updatedEditable.name.isEmpty ? f.name : updatedEditable.name
                return Feature(
                    id: f.id,
                    name: newName,
                    kind: f.kind,
                    shapes: f.shapes,
                    editable: updatedEditable,
                    wgsCenter: f.wgsCenter,
                    displayCenter: f.displayCenter,
                    wgsPolylines: f.wgsPolylines,
                    wgsPolygons: f.wgsPolygons
                )
            }
        }
        return PipelineMapData(
            id: id,
            metadataVersion: metadataVersion + 1,
            rawCenter: rawCenter,
            displayCenter: displayCenter,
            wgsCenter: wgsCenter,
            lines: patchList(lines),
            points: patchList(points)
        )
    }

    /// 厂区位置就地更新：保持同一 `id`，免重下 GeoJSON，仅即时移动绿色厂区标
    func withPlantCenter(displayCenter: CLLocationCoordinate2D?, wgsCenter: CLLocationCoordinate2D?) -> PipelineMapData {
        PipelineMapData(
            id: id,
            metadataVersion: metadataVersion + 1,
            rawCenter: rawCenter,
            displayCenter: displayCenter,
            wgsCenter: wgsCenter,
            lines: lines,
            points: points
        )
    }

    func feature(for recordID: String) -> Feature? {
        featureLookup[recordID]
    }

    func featureIDs(for recordID: String) -> [String]? {
        featureIDsByKey[recordID]
    }

    private static func extractWGSCoordinates(from shapes: [MKShape]) -> (polylines: [[CLLocationCoordinate2D]], polygons: [[CLLocationCoordinate2D]]) {
        var polylines: [[CLLocationCoordinate2D]] = []
        var polygons: [[CLLocationCoordinate2D]] = []
        func appendPolyline(_ line: MKPolyline) {
            let count = line.pointCount
            guard count > 0 else { return }
            let pts = line.points()
            var coords: [CLLocationCoordinate2D] = []
            coords.reserveCapacity(count)
            for i in 0..<count {
                if let safe = PipelineGeometry.sanitizeCoordinate(pts[i].coordinate) {
                    coords.append(safe)
                }
            }
            if !coords.isEmpty { polylines.append(coords) }
        }
        func appendPolygon(_ polygon: MKPolygon) {
            let count = polygon.pointCount
            guard count >= 3 else { return }
            let pts = polygon.points()
            var coords: [CLLocationCoordinate2D] = []
            coords.reserveCapacity(count)
            for i in 0..<count {
                if let safe = PipelineGeometry.sanitizeCoordinate(pts[i].coordinate) {
                    coords.append(safe)
                }
            }
            if coords.count >= 3 { polygons.append(coords) }
        }
        for shape in shapes {
            if let line = shape as? MKPolyline {
                appendPolyline(line)
            } else if let multi = shape as? MKMultiPolyline {
                for line in multi.polylines { appendPolyline(line) }
            } else if let polygon = shape as? MKPolygon {
                appendPolygon(polygon)
            } else if let multiPoly = shape as? MKMultiPolygon {
                for polygon in multiPoly.polygons { appendPolygon(polygon) }
            }
        }
        return (polylines, polygons)
    }

    private static func centerOf(shapes: [MKShape]) -> CLLocationCoordinate2D? {
        let bounds = shapes.compactMap { ($0 as? MKOverlay)?.boundingMapRect }
            .filter { !$0.isNull && ($0.size.width > 0 || $0.size.height > 0) }
            .reduce(MKMapRect.null) { $0.union($1) }
        if !bounds.isNull {
            let candidate = MKMapPoint(x: bounds.midX, y: bounds.midY).coordinate
            if let safe = PipelineGeometry.sanitizeCoordinate(candidate) { return safe }
        }
        if let coord = shapes.first?.coordinate,
           let safe = PipelineGeometry.sanitizeCoordinate(coord) {
            return safe
        }
        return nil
    }

    private static func convertPolylineToGCJ02(_ line: MKPolyline) -> MKPolyline? {
        let count = line.pointCount
        guard count > 0 else { return nil }
        let pts = line.points()
        var coords = [CLLocationCoordinate2D]()
        coords.reserveCapacity(count)
        for i in 0..<count {
            if let safe = PipelineGeometry.sanitizeCoordinate(pts[i].coordinate) {
                coords.append(PatrolLocationFix.wgs84ToGcj02(safe))
            }
        }
        guard !coords.isEmpty else { return nil }
        return MKPolyline(coordinates: &coords, count: coords.count)
    }

    private static func convertPolygonToGCJ02(_ polygon: MKPolygon) -> MKPolygon? {
        let count = polygon.pointCount
        guard count > 0 else { return nil }
        let pts = polygon.points()
        var coords = [CLLocationCoordinate2D]()
        coords.reserveCapacity(count)
        for i in 0..<count {
            if let safe = PipelineGeometry.sanitizeCoordinate(pts[i].coordinate) {
                coords.append(PatrolLocationFix.wgs84ToGcj02(safe))
            }
        }
        guard coords.count >= 3 else { return nil }
        let interiors = polygon.interiorPolygons?.compactMap { convertPolygonToGCJ02($0) }
        return MKPolygon(coordinates: &coords, count: coords.count, interiorPolygons: interiors)
    }

    private static func convertShapeToGCJ02(_ shape: MKShape) -> MKShape? {
        if let line = shape as? MKPolyline {
            return convertPolylineToGCJ02(line)
        }
        if let multi = shape as? MKMultiPolyline {
            let converted = multi.polylines.compactMap { convertPolylineToGCJ02($0) }
            return converted.isEmpty ? nil : MKMultiPolyline(converted)
        }
        if let marker = shape as? MKPointAnnotation {
            guard let safe = PipelineGeometry.sanitizeCoordinate(marker.coordinate) else { return nil }
            let shifted = MKPointAnnotation()
            shifted.coordinate = PatrolLocationFix.wgs84ToGcj02(safe)
            shifted.title = marker.title
            shifted.subtitle = marker.subtitle
            return shifted
        }
        if let polygon = shape as? MKPolygon {
            return convertPolygonToGCJ02(polygon)
        }
        if let multiPolygon = shape as? MKMultiPolygon {
            let converted = multiPolygon.polygons.compactMap { convertPolygonToGCJ02($0) }
            return converted.isEmpty ? nil : MKMultiPolygon(converted)
        }
        return shape
    }

    static func layer(_ value: String) throws -> URL? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let base = URL(string: Net.server),
              !trimmed.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              !trimmed.contains("://") else {
            throw APIError.message("管网图层配置格式异常")
        }
        return base.appendingPathComponent("arcgis/rest/services")
            .appendingPathComponent(trimmed)
            .appendingPathComponent("FeatureServer/0/query")
    }

    private static let bgRefreshLock = NSLock()
    private static var inFlightBgRefreshKeys = Set<String>()

    private static func beginBgRefresh(_ token: String) -> Bool {
        bgRefreshLock.lock()
        defer { bgRefreshLock.unlock() }
        return inFlightBgRefreshKeys.insert(token).inserted
    }

    private static func finishBgRefresh(_ token: String) {
        bgRefreshLock.lock()
        defer { bgRefreshLock.unlock() }
        inFlightBgRefreshKeys.remove(token)
    }

    static func features(
        _ layer: URL?,
        kind: PipelineEditableAsset.Kind,
        servicePath: String,
        namespace: String,
        forceRefresh: Bool
    ) async throws -> [Feature] {
        guard let layer, var url = URLComponents(url: layer, resolvingAgainstBaseURL: false) else { return [] }
        url.queryItems = ["where": "1=1", "outFields": "*", "outSR": "4326", "f": "geojson"]
            .map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let requestURL = url.url else { throw APIError.message("管网图层地址无效") }
        let diskKey = "pipe_geo_v1|\(servicePath)"
        let data: Data
        var shouldSaveAfterDecode = false
        if !forceRefresh,
           let hit = await DiskSWRCache.shared.loadRawData(
                namespace: namespace,
                key: diskKey,
                freshTTL: 24 * 3600,
                maxStaleTTL: 7 * 86400
           ) {
            // 7 天内磁盘管网 GeoJSON 直接秒开渲染；超过 24h 时仅在后台静默更新缓存（按 key 去重并先校验 GeoJSON 有效再落盘）
            data = hit.value
            if !hit.isFresh {
                let refreshToken = "\(namespace)|\(diskKey)"
                if Self.beginBgRefresh(refreshToken) {
                    let bgURL = requestURL
                    let bgNS = namespace
                    let bgKey = diskKey
                    Task.detached(priority: .utility) {
                        defer {
                            Self.finishBgRefresh(refreshToken)
                        }
                        var req = URLRequest(url: bgURL)
                        req.cachePolicy = .reloadIgnoringLocalCacheData
                        req.timeoutInterval = 30
                        if let (fetched, response) = try? await Net.shared.fetchRawData(req, priority: URLSessionTask.lowPriority),
                           (response as? HTTPURLResponse)?.statusCode == 200,
                           fetched.count > 64 {
                            // 轻量头部特征校验（0ms / 零全量 MKGeoJSONDecoder 解码开销）
                            let head = String(data: fetched.prefix(512), encoding: .utf8) ?? ""
                            let validGeoJSON = head.contains("\"FeatureCollection\"")
                                && head.contains("\"features\"")
                                && !head.contains("\"error\"")
                            if validGeoJSON {
                                DiskSWRCache.shared.saveRawData(fetched, namespace: bgNS, key: bgKey)
                            }
                        }
                    }
                }
            }
        } else {
            do {
                var req = URLRequest(url: requestURL)
                req.cachePolicy = .reloadIgnoringLocalCacheData
                req.timeoutInterval = 30
                let (fetched, response) = try await Net.shared.fetchRawData(req, priority: URLSessionTask.highPriority)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                    throw APIError.message("无法读取 ArcGIS 管网图层")
                }
                data = fetched
                shouldSaveAfterDecode = true
            } catch {
                if let fallback = await DiskSWRCache.shared.loadRawData(
                    namespace: namespace,
                    key: diskKey,
                    freshTTL: 24 * 3600,
                    maxStaleTTL: 7 * 86400
                ) {
                    data = fallback.value
                } else {
                    throw error
                }
            }
        }
        try Task.checkCancellation()
        // 在后台协作线程解析数 MB GeoJSON 与坐标纠偏（autoreleasepool 及时回收临时 Foundation/MapKit 对象）
        let parsedFeatures: [Feature] = try await Task.detached(priority: .userInitiated) {
            try autoreleasepool {
                let decoded: [MKGeoJSONObject]
                do {
                    let decoder = MKGeoJSONDecoder()
                    decoded = try decoder.decode(data)
                } catch {
                    if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let arcError = json["error"] as? [String: Any] {
                        let msg = Net.str(arcError, "message")
                        throw APIError.message(msg.isEmpty ? "ArcGIS 图层服务返回错误" : "图层服务异常：\(msg)")
                    }
                    throw error
                }
                let serviceName = servicePath.trimmingCharacters(in: .whitespacesAndNewlines)
                    .split(separator: "/").last.map(String.init) ?? ""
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
                    let safeID = key.isEmpty ? (objectID.isEmpty ? UUID().uuidString : "\(kind.rawValue)-\(objectID)") : key
                    let wgsCoords = extractWGSCoordinates(from: feature.geometry)
                    let wgsCenter = centerOf(shapes: feature.geometry)
                    let gcjShapes = feature.geometry.compactMap { convertShapeToGCJ02($0) }
                    guard !gcjShapes.isEmpty else { return nil }
                    let displayCenter = centerOf(shapes: gcjShapes) ?? wgsCenter.map { PatrolLocationFix.wgs84ToGcj02($0) }
                    return Feature(
                        id: safeID,
                        name: name,
                        kind: kind,
                        shapes: gcjShapes,
                        editable: editable,
                        wgsCenter: wgsCenter,
                        displayCenter: displayCenter,
                        wgsPolylines: wgsCoords.polylines,
                        wgsPolygons: wgsCoords.polygons
                    )
                }
            }
        }.value
        if shouldSaveAfterDecode && !parsedFeatures.isEmpty {
            DiskSWRCache.shared.saveRawData(data, namespace: namespace, key: diskKey)
        }
        return parsedFeatures
    }
}

// MARK: - 交互式 MapKit 管网地图视图（支持图层切换、合批渲染、选中高亮、聚合点位、蓝点定位）

private final class CasedPolylineRenderer: MKPolylineRenderer {
    /// Pre-resolved immutable CGColors computed on MainActor in `rendererFor`, safe to read from MapKit background tile threads.
    var resolvedCasingCGColor: CGColor = UIColor.white.withAlphaComponent(0.88).cgColor
    var resolvedStrokeCGColor: CGColor?

    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        guard zoomScale > 0, zoomScale.isFinite else {
            super.draw(mapRect, zoomScale: zoomScale, in: context)
            return
        }
        let baseWidth = MKRoadWidthAtZoomScale(zoomScale)
        let scaledWidth = max(lineWidth / zoomScale, baseWidth * 0.25)
        let casingWidth = scaledWidth + 2.6 / zoomScale
        let padMap = Double(casingWidth)
        let paddedMapRect = mapRect.insetBy(dx: -padMap, dy: -padMap)
        guard paddedMapRect.intersects(polyline.boundingMapRect) else { return }
        let count = polyline.pointCount
        guard count >= 2 else { return }
        // 线程局部路径：杜绝 MapKit 多瓦片线程并发读写 self.path 导致的 EXC_BAD_ACCESS 闪退，且描边宽度与外框严格对齐
        let localPath = CGMutablePath()
        let pts = polyline.points()
        localPath.move(to: point(for: pts[0]))
        for i in 1..<count {
            localPath.addLine(to: point(for: pts[i]))
        }
        context.saveGState()
        context.clip(to: rect(for: paddedMapRect))
        context.addPath(localPath)
        context.setStrokeColor(resolvedCasingCGColor)
        context.setLineWidth(casingWidth)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.strokePath()

        if let strokeCG = resolvedStrokeCGColor {
            context.addPath(localPath)
            context.setStrokeColor(strokeCG)
            context.setLineWidth(scaledWidth)
            context.setLineCap(lineCap)
            context.setLineJoin(lineJoin)
            if let pattern = lineDashPattern, !pattern.isEmpty {
                let lengths = pattern.map { CGFloat($0.doubleValue) / zoomScale }
                context.setLineDash(phase: lineDashPhase / zoomScale, lengths: lengths)
            }
            context.strokePath()
        }
        context.restoreGState()
    }
}

private final class CasedMultiPolylineRenderer: MKMultiPolylineRenderer {
    /// Pre-resolved immutable CGColors computed on MainActor in `rendererFor`, safe to read from MapKit background tile threads.
    var resolvedCasingCGColor: CGColor = UIColor.white.withAlphaComponent(0.88).cgColor
    var resolvedStrokeCGColor: CGColor?

    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        guard zoomScale > 0, zoomScale.isFinite else {
            super.draw(mapRect, zoomScale: zoomScale, in: context)
            return
        }
        let baseWidth = MKRoadWidthAtZoomScale(zoomScale)
        let scaledWidth = max(lineWidth / zoomScale, baseWidth * 0.25)
        let casingWidth = scaledWidth + 2.6 / zoomScale
        let padMap = Double(casingWidth)
        let paddedMapRect = mapRect.insetBy(dx: -padMap, dy: -padMap)
        guard paddedMapRect.intersects(multiPolyline.boundingMapRect) else { return }

        // 仅构建并描边与当前瓦片相交的折线子集，放大查看单条街道时跳过屏外数百条管线
        let visiblePath = CGMutablePath()
        var hasVisible = false
        for line in multiPolyline.polylines {
            guard paddedMapRect.intersects(line.boundingMapRect) else { continue }
            let count = line.pointCount
            guard count >= 2 else { continue }
            let pts = line.points()
            visiblePath.move(to: point(for: pts[0]))
            for i in 1..<count {
                visiblePath.addLine(to: point(for: pts[i]))
            }
            hasVisible = true
        }
        guard hasVisible else { return }

        let clipRect = rect(for: paddedMapRect)
        context.saveGState()
        context.clip(to: clipRect)
        context.addPath(visiblePath)
        context.setStrokeColor(resolvedCasingCGColor)
        context.setLineWidth(casingWidth)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.strokePath()

        if let strokeCG = resolvedStrokeCGColor {
            context.addPath(visiblePath)
            context.setStrokeColor(strokeCG)
            context.setLineWidth(scaledWidth)
            context.setLineCap(lineCap)
            context.setLineJoin(lineJoin)
            if let pattern = lineDashPattern, !pattern.isEmpty {
                let lengths = pattern.map { CGFloat($0.doubleValue) / zoomScale }
                context.setLineDash(phase: lineDashPhase / zoomScale, lengths: lengths)
            }
            context.strokePath()
        }
        context.restoreGState()
    }
}

@MainActor
private final class PipelineMapSnapshotCache {
    static let shared = PipelineMapSnapshotCache()

    private var memoryCache: [String: UIImage] = [:]
    private var lruOrder: [String] = []
    private let maxMemoryItems = 6
    private let diskDirectory: URL?

    private init() {
        if let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let dir = caches.appendingPathComponent("patrol_map_snapshots", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            diskDirectory = dir
        } else {
            diskDirectory = nil
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.clearMemory()
            }
        }
    }

    private func cacheKey(unitID: String, locationOnly: Bool, style: PipelineMapLayerStyle, colorScheme: ColorScheme) -> String {
        let mode = locationOnly ? "loc" : "net"
        let scheme = colorScheme == .dark ? "dark" : "light"
        let ns = DiskSWRCache.currentNamespace()
        let raw = "\(ns)_\(unitID)_\(mode)_\(style.rawValue)_\(scheme)"
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        return raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }.map(String.init).joined()
    }

    private func fileURL(for key: String) -> URL? {
        diskDirectory?.appendingPathComponent("\(key).jpg")
    }

    func image(unitID: String, locationOnly: Bool, style: PipelineMapLayerStyle, colorScheme: ColorScheme) -> UIImage? {
        guard !unitID.isEmpty else { return nil }
        let key = cacheKey(unitID: unitID, locationOnly: locationOnly, style: style, colorScheme: colorScheme)
        if let cached = memoryCache[key] {
            if let idx = lruOrder.firstIndex(of: key) {
                lruOrder.remove(at: idx)
            }
            lruOrder.append(key)
            return cached
        }
        if let url = fileURL(for: key),
           let data = try? Data(contentsOf: url),
           let img = UIImage(data: data) {
            storeInMemory(img, for: key)
            return img
        }
        return nil
    }

    func capture(from mapView: MKMapView, unitID: String, locationOnly: Bool, style: PipelineMapLayerStyle, colorScheme: ColorScheme) {
        guard !unitID.isEmpty,
              mapView.bounds.width > 40,
              mapView.bounds.height > 40,
              mapView.window != nil else { return }
        let format = UIGraphicsImageRendererFormat()
        format.scale = min(UIScreen.main.scale, 2.0)
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(bounds: mapView.bounds, format: format)
        let snapshot = renderer.image { _ in
            mapView.drawHierarchy(in: mapView.bounds, afterScreenUpdates: false)
        }
        let key = cacheKey(unitID: unitID, locationOnly: locationOnly, style: style, colorScheme: colorScheme)
        storeInMemory(snapshot, for: key)
        if let url = fileURL(for: key) {
            Task.detached(priority: .utility) {
                guard let jpeg = snapshot.jpegData(compressionQuality: 0.72) else { return }
                try? jpeg.write(to: url, options: .atomic)
            }
        }
    }

    private func storeInMemory(_ image: UIImage, for key: String) {
        memoryCache[key] = image
        if let idx = lruOrder.firstIndex(of: key) {
            lruOrder.remove(at: idx)
        }
        lruOrder.append(key)
        while lruOrder.count > maxMemoryItems {
            let evicted = lruOrder.removeFirst()
            memoryCache.removeValue(forKey: evicted)
        }
    }

    func clearMemory() {
        memoryCache.removeAll(keepingCapacity: false)
        lruOrder.removeAll(keepingCapacity: false)
    }

    func clearAll() {
        clearMemory()
        guard let dir = diskDirectory else { return }
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }
}

@MainActor
private final class PipelineMapHostPool {
    static let shared = PipelineMapHostPool()

    final class Host {
        let mapView: MKMapView
        let scaleTopConstraint: NSLayoutConstraint
        var lastServer: String = ""
        var lastUnitID: String = ""
        var lastLocationOnly: Bool = false
        var lastMapStyle: PipelineMapLayerStyle?
        var hasRenderedTiles: Bool = false

        init(mapView: MKMapView, scaleTopConstraint: NSLayoutConstraint) {
            self.mapView = mapView
            self.scaleTopConstraint = scaleTopConstraint
        }
    }

    private var cachedHost: Host?

    private init() {
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.clear()
                PipelineMap.Coordinator.clearRenderCaches()
            }
        }
    }

    func clear() {
        cachedHost = nil
    }

    func checkout(scaleTopInset: CGFloat) -> Host {
        if let host = cachedHost {
            cachedHost = nil
            if abs(host.scaleTopConstraint.constant - scaleTopInset) > 0.5 {
                host.scaleTopConstraint.constant = scaleTopInset
            }
            return host
        }
        let view = MKMapView()
        view.backgroundColor = C.bgUIColor
        view.showsScale = false
        view.showsCompass = false

        let scale = MKScaleView(mapView: view)
        scale.scaleVisibility = .adaptive
        scale.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scale)

        let compass = MKCompassButton(mapView: view)
        compass.compassVisibility = .adaptive
        compass.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(compass)

        let scaleTop = scale.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: scaleTopInset)
        NSLayoutConstraint.activate([
            scale.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            scaleTop,
            compass.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            compass.topAnchor.constraint(equalTo: scale.bottomAnchor, constant: 8)
        ])
        return Host(mapView: view, scaleTopConstraint: scaleTop)
    }

    func checkin(_ host: Host) {
        cachedHost = host
    }
}

private final class PlantCenterAnnotation: MKPointAnnotation {}

private struct PipelineMap: UIViewRepresentable {
    let unitID: String
    let locationOnly: Bool
    let plantName: String
    let showPlantPin: Bool
    let showPipePoints: Bool
    let data: PipelineMapData
    let completed: Set<String>
    let selectedFeatureID: String?
    let mapStyle: PipelineMapLayerStyle
    let colorScheme: ColorScheme
    let scaleTopInset: CGFloat
    let bottomMargin: CGFloat
    let showsUserLocation: Bool
    let focusCommand: PipelineFocusCommand?
    let isPickingPlantPin: Bool
    let onSelectPlantPin: () -> Void
    let onPickPlantPin: (CLLocationCoordinate2D) -> Void
    let onSelectFeature: (PipelineMapData.Feature?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onSelectFeature: onSelectFeature,
            onSelectPlantPin: onSelectPlantPin,
            onPickPlantPin: onPickPlantPin
        )
    }

    /// iOS 16+ 必须统一通过 `preferredConfiguration` 切换底图，禁止混用已废弃的 `mapType` / `pointOfInterestFilter`
    /// （iOS 26 下混用旧属性会导致从卫星/混合切回标准矢量底图时画面卡死在卫星图）。
    private func applyMapConfiguration(to view: MKMapView, style: PipelineMapLayerStyle) {
        if #available(iOS 16.0, *) {
            switch style {
            case .standard:
                let config = MKStandardMapConfiguration(elevationStyle: .flat, emphasisStyle: .default)
                config.pointOfInterestFilter = .excludingAll
                config.showsTraffic = false
                view.preferredConfiguration = config
            case .hybrid:
                let config = MKHybridMapConfiguration(elevationStyle: .flat)
                config.pointOfInterestFilter = .excludingAll
                config.showsTraffic = false
                view.preferredConfiguration = config
            case .satellite:
                let config = MKImageryMapConfiguration(elevationStyle: .flat)
                view.preferredConfiguration = config
            }
        } else {
            view.mapType = style.mkMapType
            view.pointOfInterestFilter = .excludingAll
        }
    }

    func makeUIView(context: Context) -> MKMapView {
        let host = PipelineMapHostPool.shared.checkout(scaleTopInset: scaleTopInset)
        let view = host.mapView
        let isWarmHit = host.hasRenderedTiles
            && host.lastServer == Net.server
            && host.lastUnitID == unitID
            && host.lastLocationOnly == locationOnly
            && host.lastMapStyle == mapStyle

        view.backgroundColor = C.bgUIColor
        view.delegate = context.coordinator
        if host.lastMapStyle != mapStyle {
            applyMapConfiguration(to: view, style: mapStyle)
            host.lastMapStyle = mapStyle
        }
        context.coordinator.appliedMapStyle = mapStyle
        context.coordinator.activeColorScheme = colorScheme
        view.showsUserLocation = showsUserLocation
        view.layoutMargins = UIEdgeInsets(top: 12, left: 12, bottom: bottomMargin, right: 12)

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleMapTap(_:)))
        tap.cancelsTouchesInView = false
        Self.requireDoubleTapFailureRecursively(in: view, for: tap)
        view.addGestureRecognizer(tap)

        context.coordinator.host = host
        context.coordinator.scaleTopConstraint = host.scaleTopConstraint
        context.coordinator.tapRecognizer = tap
        context.coordinator.mapView = view
        context.coordinator.activeUnitID = unitID
        context.coordinator.activeLocationOnly = locationOnly

        if isWarmHit {
            view.alpha = 1
            context.coordinator.hasRevealedMap = true
        } else {
            if let center = data.displayCenter, PipelineGeometry.isValidNonZeroCoordinate(center) {
                view.setRegion(
                    MKCoordinateRegion(center: center, latitudinalMeters: 1200, longitudinalMeters: 1200),
                    animated: false
                )
            }
            view.alpha = 0
            context.coordinator.hasRevealedMap = false
            context.coordinator.scheduleRevealFallback(for: view)
        }
        return view
    }

    static func dismantleUIView(_ uiView: MKMapView, coordinator: Coordinator) {
        coordinator.cancelRevealFallback()
        let style = coordinator.appliedMapStyle ?? .hybrid
        if coordinator.hasRevealedMap && uiView.alpha > 0.9 && !coordinator.activeUnitID.isEmpty {
            PipelineMapSnapshotCache.shared.capture(
                from: uiView,
                unitID: coordinator.activeUnitID,
                locationOnly: coordinator.activeLocationOnly,
                style: style,
                colorScheme: coordinator.activeColorScheme
            )
        }
        uiView.showsUserLocation = false
        if let tap = coordinator.tapRecognizer {
            uiView.removeGestureRecognizer(tap)
            coordinator.tapRecognizer = nil
        }
        uiView.removeOverlays(uiView.overlays)
        uiView.removeAnnotations(uiView.annotations.filter { !($0 is MKUserLocation) && !($0 is MKClusterAnnotation) })
        if PipelineGeometry.isValidNonZeroCoordinate(uiView.centerCoordinate) {
            uiView.camera = MKMapCamera(
                lookingAtCenter: uiView.centerCoordinate,
                fromDistance: max(300, uiView.camera.centerCoordinateDistance),
                pitch: 0,
                heading: 0
            )
        }
        uiView.delegate = nil
        if let host = coordinator.host {
            host.lastServer = Net.server
            host.lastUnitID = coordinator.activeUnitID
            host.lastLocationOnly = coordinator.activeLocationOnly
            host.lastMapStyle = coordinator.appliedMapStyle
            host.hasRenderedTiles = coordinator.hasRevealedMap
            PipelineMapHostPool.shared.checkin(host)
            coordinator.host = nil
        }
        coordinator.mapView = nil
    }

    private static func requireDoubleTapFailureRecursively(in root: UIView, for tap: UITapGestureRecognizer) {
        for candidate in root.gestureRecognizers ?? [] {
            if let doubleTap = candidate as? UITapGestureRecognizer, doubleTap.numberOfTapsRequired == 2 {
                tap.require(toFail: doubleTap)
            }
        }
        for sub in root.subviews {
            requireDoubleTapFailureRecursively(in: sub, for: tap)
        }
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        let coordinator = context.coordinator
        coordinator.activeUnitID = unitID
        coordinator.activeLocationOnly = locationOnly
        coordinator.activeColorScheme = colorScheme
        coordinator.onSelectFeature = onSelectFeature
        coordinator.onSelectPlantPin = onSelectPlantPin
        coordinator.onPickPlantPin = onPickPlantPin
        coordinator.isPickingPlantPin = isPickingPlantPin
        let previousStyle = coordinator.appliedMapStyle
        let styleChanged = (previousStyle != mapStyle)
        let wasImagery = (previousStyle == .satellite || previousStyle == .hybrid)
        let nowImagery = (mapStyle == .satellite || mapStyle == .hybrid)
        let schemeChanged = (coordinator.appliedColorScheme != nil && coordinator.appliedColorScheme != colorScheme)
        coordinator.appliedColorScheme = colorScheme
        let imageryModeChanged = (previousStyle != nil && wasImagery != nowImagery) || schemeChanged
        if styleChanged {
            coordinator.appliedMapStyle = mapStyle
            applyMapConfiguration(to: map, style: mapStyle)
            map.setNeedsDisplay()
        }
        if map.showsUserLocation != showsUserLocation {
            map.showsUserLocation = showsUserLocation
        }
        if let constraint = coordinator.scaleTopConstraint, abs(constraint.constant - scaleTopInset) > 0.5 {
            constraint.constant = scaleTopInset
        }
        let targetMargins = UIEdgeInsets(top: 12, left: 12, bottom: bottomMargin, right: 12)
        if map.layoutMargins != targetMargins {
            map.layoutMargins = targetMargins
        }

        let initial = coordinator.lastID != data.id
        if initial {
            let hasGeometry = !data.lines.isEmpty || !data.points.isEmpty
            let shouldFitCamera = coordinator.fittedUnitID != unitID
            coordinator.lastID = data.id
            coordinator.lastMetadataVersion = data.metadataVersion
            if hasGeometry {
                coordinator.fittedUnitID = unitID
            }
            coordinator.completed = completed
            coordinator.selectedFeatureID = selectedFeatureID
            coordinator.useLargePinMarkers = data.lines.isEmpty && data.points.count <= 3
            coordinator.shouldClusterPoints = data.points.count > 40
            coordinator.overlayFeatures = []
            coordinator.overlayFeatureIDSet = []
            coordinator.annotationsByFeatureID = [:]
            coordinator.annotationToFeature = [:]
            coordinator.pipePointAnnotations = []
            coordinator.appliedShowPipePoints = showPipePoints
            map.removeOverlays(map.overlays)
            map.removeAnnotations(map.annotations.filter { !($0 is MKUserLocation) && !($0 is MKClusterAnnotation) })

            var pipeAnnotations: [MKPointAnnotation] = []
            pipeAnnotations.reserveCapacity(data.points.count)
            for feature in data.lines + data.points {
                for shape in feature.shapes {
                    if let overlay = shape as? MKOverlay {
                        coordinator.overlayFeatures.append((overlay, feature))
                        coordinator.overlayFeatureIDSet.insert(feature.id)
                    } else if let marker = shape as? MKPointAnnotation {
                        marker.title = feature.name.isEmpty ? feature.id : feature.name
                        coordinator.annotationToFeature[ObjectIdentifier(marker)] = feature
                        coordinator.annotationsByFeatureID[feature.id, default: []].append(marker)
                        pipeAnnotations.append(marker)
                    }
                }
            }
            coordinator.pipePointAnnotations = pipeAnnotations
            coordinator.rebuildBatchedOverlays(in: map)
            var initialAnnotations: [MKPointAnnotation] = showPipePoints ? pipeAnnotations : []
            if showPlantPin,
               let plantCenter = data.displayCenter,
               PipelineGeometry.isValidNonZeroCoordinate(plantCenter) {
                let pin = PlantCenterAnnotation()
                pin.coordinate = plantCenter
                let trimmed = plantName.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    pin.title = "厂区"
                } else if trimmed.hasSuffix("厂") || trimmed.hasSuffix("厂区") || trimmed.hasSuffix("站") {
                    pin.title = trimmed
                } else {
                    pin.title = "\(trimmed)厂区"
                }
                initialAnnotations.append(pin)
            }
            if !initialAnnotations.isEmpty { map.addAnnotations(initialAnnotations) }
            if shouldFitCamera && !coordinator.userInteracted {
                coordinator.isProgrammaticRegionChange = true
                coordinator.fitAll(in: map, data: data, animated: false)
                coordinator.isProgrammaticRegionChange = false
            }
        } else {
            if coordinator.appliedShowPipePoints != showPipePoints {
                coordinator.appliedShowPipePoints = showPipePoints
                if showPipePoints {
                    if !coordinator.pipePointAnnotations.isEmpty {
                        map.addAnnotations(coordinator.pipePointAnnotations)
                    }
                } else {
                    let removable = map.annotations.filter {
                        !($0 is MKUserLocation) && !($0 is MKClusterAnnotation) && !($0 is PlantCenterAnnotation)
                    }
                    if !removable.isEmpty {
                        map.removeAnnotations(removable)
                    }
                }
            }
            if coordinator.lastMetadataVersion != data.metadataVersion {
                coordinator.lastMetadataVersion = data.metadataVersion
                coordinator.refreshFeatureMetadata(from: data)
                if showPlantPin,
                   let plantCenter = data.displayCenter,
                   PipelineGeometry.isValidNonZeroCoordinate(plantCenter) {
                    if let existingPin = map.annotations.first(where: { $0 is PlantCenterAnnotation }) as? PlantCenterAnnotation {
                        existingPin.coordinate = plantCenter
                    } else {
                        let pin = PlantCenterAnnotation()
                        pin.coordinate = plantCenter
                        let trimmed = plantName.trimmingCharacters(in: .whitespacesAndNewlines)
                        if trimmed.isEmpty {
                            pin.title = "厂区"
                        } else if trimmed.hasSuffix("厂") || trimmed.hasSuffix("厂区") || trimmed.hasSuffix("站") {
                            pin.title = trimmed
                        } else {
                            pin.title = "\(trimmed)厂区"
                        }
                        map.addAnnotation(pin)
                    }
                } else if !showPlantPin,
                          let plantCenter = data.displayCenter,
                          PipelineGeometry.isValidNonZeroCoordinate(plantCenter),
                          data.lines.isEmpty,
                          let marker = map.annotations.first(where: { !($0 is MKUserLocation) && !($0 is MKClusterAnnotation) }) as? MKPointAnnotation {
                    marker.coordinate = plantCenter
                }
            }
            let stateChanged = coordinator.completed != completed || coordinator.selectedFeatureID != selectedFeatureID
            var didRebuildOverlays = false
            if stateChanged {
                let completedDiff = coordinator.completed.symmetricDifference(completed)
                let oldSel = coordinator.selectedFeatureID
                var changedIDs = completedDiff
                if let oldSel { changedIDs.insert(oldSel) }
                if let newSel = selectedFeatureID { changedIDs.insert(newSel) }

                coordinator.completed = completed
                coordinator.selectedFeatureID = selectedFeatureID
                coordinator.useLargePinMarkers = data.lines.isEmpty && data.points.count <= 3
                coordinator.shouldClusterPoints = data.points.count > 40

                // 仅当有管线打卡状态变更或影像模式切换时才重建底图合批；单选/取消管线仅替换顶层 .aboveLabels 高亮层，保留 MapKit 底图瓦片缓存
                let needsBaseRebuild = imageryModeChanged || !completedDiff.isDisjoint(with: coordinator.overlayFeatureIDSet)
                if needsBaseRebuild {
                    coordinator.rebuildBatchedOverlays(in: map)
                    didRebuildOverlays = true
                } else if oldSel != selectedFeatureID {
                    let touchesOverlay = (oldSel.map { coordinator.overlayFeatureIDSet.contains($0) } ?? false)
                        || (selectedFeatureID.map { coordinator.overlayFeatureIDSet.contains($0) } ?? false)
                    if touchesOverlay {
                        coordinator.updateSelectionOverlays(in: map)
                    }
                }

                for fid in changedIDs {
                    let isSelected = fid == selectedFeatureID
                    let isDone = completed.contains(fid)
                    let color: UIColor = isSelected ? .systemOrange : (isDone ? .systemGreen : .systemBlue)
                    for marker in coordinator.annotationsByFeatureID[fid] ?? [] {
                        guard let view = map.view(for: marker) else { continue }
                        if let markerView = view as? MKMarkerAnnotationView {
                            markerView.markerTintColor = color
                        } else {
                            view.clusteringIdentifier = (coordinator.shouldClusterPoints && !isSelected) ? "PipelineNodeCluster" : nil
                            coordinator.styleNodeView(view, color: color, selected: isSelected, done: isDone, traits: map.traitCollection)
                        }
                    }
                }
            }
            if imageryModeChanged && !didRebuildOverlays {
                coordinator.rebuildBatchedOverlays(in: map)
            }
            if schemeChanged {
                Coordinator.clearRenderCaches()
                for marker in coordinator.pipePointAnnotations {
                    guard let view = map.view(for: marker),
                          let feature = coordinator.annotationToFeature[ObjectIdentifier(marker)] else { continue }
                    let isSelected = feature.id == selectedFeatureID
                    let isDone = completed.contains(feature.id)
                    let color: UIColor = isSelected ? .systemOrange : (isDone ? .systemGreen : .systemBlue)
                    if let markerView = view as? MKMarkerAnnotationView {
                        markerView.markerTintColor = color
                    } else {
                        coordinator.styleNodeView(view, color: color, selected: isSelected, done: isDone, traits: map.traitCollection)
                    }
                }
            }
        }

        if let focusCommand, coordinator.lastFocusID != focusCommand.id {
            coordinator.lastFocusID = focusCommand.id
            coordinator.isProgrammaticRegionChange = true
            defer { coordinator.isProgrammaticRegionChange = false }
            if focusCommand.fitAll {
                coordinator.fitAll(in: map, data: data, animated: true)
            } else if focusCommand.focusUser {
                // 在中国地区必须读取 MapKit 提供的 GCJ-02 userLocation.coordinate，而非原生 WGS-84 location.coordinate（避免 500m 偏移）
                let mapUserCoord: CLLocationCoordinate2D? = map.userLocation.location != nil ? map.userLocation.coordinate : nil
                let validUser = mapUserCoord.flatMap {
                    PipelineGeometry.isValidNonZeroCoordinate($0) ? $0 : nil
                }
                let fallbackValid = focusCommand.coordinate.flatMap {
                    PipelineGeometry.isValidNonZeroCoordinate($0) ? $0 : nil
                }
                if let coord = validUser ?? fallbackValid {
                    let region = MKCoordinateRegion(
                        center: coord,
                        latitudinalMeters: max(120, focusCommand.spanMeters),
                        longitudinalMeters: max(120, focusCommand.spanMeters)
                    )
                    map.setRegion(region, animated: true)
                }
            } else if let coord = focusCommand.coordinate, PipelineGeometry.isValidNonZeroCoordinate(coord) {
                let region = MKCoordinateRegion(
                    center: coord,
                    latitudinalMeters: max(120, focusCommand.spanMeters),
                    longitudinalMeters: max(120, focusCommand.spanMeters)
                )
                map.setRegion(region, animated: true)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, MKMapViewDelegate {
        weak var mapView: MKMapView?
        var host: PipelineMapHostPool.Host?
        weak var tapRecognizer: UITapGestureRecognizer?
        var scaleTopConstraint: NSLayoutConstraint?
        var activeUnitID: String = ""
        var activeLocationOnly: Bool = false
        var activeColorScheme: ColorScheme = .light
        var userInteracted = false
        var isProgrammaticRegionChange = false
        var onSelectFeature: (PipelineMapData.Feature?) -> Void
        var lastID: UUID?
        var appliedMapStyle: PipelineMapLayerStyle?
        var appliedColorScheme: ColorScheme?
        var lastMetadataVersion: Int = -1
        var fittedUnitID: String?
        var lastFocusID: UUID?
        var pendingFitRetryCount = 0
        var completed: Set<String> = []
        var selectedFeatureID: String?
        var useLargePinMarkers = false
        var shouldClusterPoints = false
        var completedOverlays: Set<ObjectIdentifier> = []
        var selectedOverlays: Set<ObjectIdentifier> = []
        var activeSelectedOverlays: [MKOverlay] = []
        var baseDirectOverlayIDs: Set<ObjectIdentifier> = []
        var overlayFeatureIDSet: Set<String> = []
        var overlayFeatures: [(MKOverlay, PipelineMapData.Feature)] = []
        var annotationsByFeatureID: [String: [MKPointAnnotation]] = [:]
        var annotationToFeature: [ObjectIdentifier: PipelineMapData.Feature] = [:]
        var onSelectPlantPin: () -> Void
        var onPickPlantPin: (CLLocationCoordinate2D) -> Void
        var isPickingPlantPin = false
        var pipePointAnnotations: [MKPointAnnotation] = []
        var appliedShowPipePoints = false
        private var lastDidSelectTime: CFTimeInterval = 0
        var hasRevealedMap = false
        private var revealFallbackTask: Task<Void, Never>?

        func scheduleRevealFallback(for map: MKMapView) {
            guard !hasRevealedMap else { return }
            revealFallbackTask?.cancel()
            revealFallbackTask = Task { @MainActor [weak self, weak map] in
                try? await Task.sleep(nanoseconds: 380_000_000)
                guard !Task.isCancelled, let self, let map else { return }
                self.revealMapIfNeeded(map, animated: true)
            }
        }

        func cancelRevealFallback() {
            revealFallbackTask?.cancel()
            revealFallbackTask = nil
        }

        func revealMapIfNeeded(_ map: MKMapView, animated: Bool) {
            guard !hasRevealedMap else { return }
            hasRevealedMap = true
            revealFallbackTask?.cancel()
            revealFallbackTask = nil
            if animated {
                UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                    map.alpha = 1
                }
            } else {
                map.alpha = 1
            }
        }

        func mapView(_ mapView: MKMapView, regionWillChangeAnimated animated: Bool) {
            if hasRevealedMap && !isProgrammaticRegionChange {
                userInteracted = true
            }
        }

        func mapViewDidFinishRenderingMap(_ mapView: MKMapView, fullyRendered: Bool) {
            host?.hasRenderedTiles = true
            revealMapIfNeeded(mapView, animated: true)
        }

        init(
            onSelectFeature: @escaping (PipelineMapData.Feature?) -> Void,
            onSelectPlantPin: @escaping () -> Void,
            onPickPlantPin: @escaping (CLLocationCoordinate2D) -> Void
        ) {
            self.onSelectFeature = onSelectFeature
            self.onSelectPlantPin = onSelectPlantPin
            self.onPickPlantPin = onPickPlantPin
        }

        func refreshFeatureMetadata(from data: PipelineMapData) {
            var byID: [String: PipelineMapData.Feature] = [:]
            for f in data.lines + data.points { byID[f.id] = f }
            overlayFeatures = overlayFeatures.map { (overlay, old) in
                (overlay, byID[old.id] ?? old)
            }
            for (fid, markers) in annotationsByFeatureID {
                guard let updated = byID[fid] else { continue }
                let nextTitle = updated.name.isEmpty ? updated.id : updated.name
                for marker in markers {
                    marker.title = nextTitle
                    annotationToFeature[ObjectIdentifier(marker)] = updated
                }
            }
        }

        func rebuildBatchedOverlays(in map: MKMapView) {
            map.removeOverlays(map.overlays)
            completedOverlays.removeAll(keepingCapacity: true)
            selectedOverlays.removeAll(keepingCapacity: true)
            activeSelectedOverlays.removeAll(keepingCapacity: true)
            baseDirectOverlayIDs.removeAll(keepingCapacity: true)

            var pendingLines: [MKPolyline] = []
            var completedLines: [MKPolyline] = []
            var baseOverlays: [MKOverlay] = []
            var topSelectedOverlays: [MKOverlay] = []

            for (overlay, feature) in overlayFeatures {
                let isSelected = feature.id == selectedFeatureID
                let isDone = completed.contains(feature.id)
                if let line = overlay as? MKPolyline {
                    if isDone { completedLines.append(line) } else { pendingLines.append(line) }
                    if isSelected {
                        selectedOverlays.insert(ObjectIdentifier(overlay))
                        if isDone { completedOverlays.insert(ObjectIdentifier(overlay)) }
                        topSelectedOverlays.append(overlay)
                    }
                } else if let multi = overlay as? MKMultiPolyline {
                    if isDone { completedLines.append(contentsOf: multi.polylines) }
                    else { pendingLines.append(contentsOf: multi.polylines) }
                    if isSelected {
                        selectedOverlays.insert(ObjectIdentifier(overlay))
                        if isDone { completedOverlays.insert(ObjectIdentifier(overlay)) }
                        topSelectedOverlays.append(overlay)
                    }
                } else if isSelected {
                    selectedOverlays.insert(ObjectIdentifier(overlay))
                    if isDone { completedOverlays.insert(ObjectIdentifier(overlay)) }
                    topSelectedOverlays.append(overlay)
                } else {
                    if isDone { completedOverlays.insert(ObjectIdentifier(overlay)) }
                    baseDirectOverlayIDs.insert(ObjectIdentifier(overlay))
                    baseOverlays.append(overlay)
                }
            }

            if !pendingLines.isEmpty {
                let batch = MKMultiPolyline(pendingLines)
                baseOverlays.append(batch)
            }
            if !completedLines.isEmpty {
                let batch = MKMultiPolyline(completedLines)
                completedOverlays.insert(ObjectIdentifier(batch))
                baseOverlays.append(batch)
            }
            if !baseOverlays.isEmpty {
                map.addOverlays(baseOverlays, level: .aboveRoads)
            }
            if !topSelectedOverlays.isEmpty {
                activeSelectedOverlays = topSelectedOverlays
                map.addOverlays(topSelectedOverlays, level: .aboveLabels)
            }
        }

        func updateSelectionOverlays(in map: MKMapView) {
            var nextTop: [MKOverlay] = []
            if let selID = selectedFeatureID {
                for (overlay, feature) in overlayFeatures where feature.id == selID {
                    if baseDirectOverlayIDs.contains(ObjectIdentifier(overlay)) {
                        // 非折线对象（如多边形）已在底层直接添加，回退完整重建以避免同对象重复挂载
                        rebuildBatchedOverlays(in: map)
                        return
                    }
                    nextTop.append(overlay)
                }
            }
            // 若旧选中对象为非折线（先前未纳入 baseOverlays），切走时需恢复底层绘制
            if activeSelectedOverlays.contains(where: { !($0 is MKPolyline) && !($0 is MKMultiPolyline) }) {
                rebuildBatchedOverlays(in: map)
                return
            }
            if !activeSelectedOverlays.isEmpty {
                map.removeOverlays(activeSelectedOverlays)
                activeSelectedOverlays.removeAll(keepingCapacity: true)
            }
            selectedOverlays.removeAll(keepingCapacity: true)
            for overlay in nextTop {
                selectedOverlays.insert(ObjectIdentifier(overlay))
            }
            if !nextTop.isEmpty {
                activeSelectedOverlays = nextTop
                map.addOverlays(nextTop, level: .aboveLabels)
            }
        }

        func fitAll(in map: MKMapView, data: PipelineMapData, animated: Bool, retryAttempt: Int = 0) {
            // 防止 MKMapView 尚未完成首次布局（bounds == .zero）时调用 setVisibleMapRect 触发 edgePadding 溢出导致退回全省大视角
            if (map.bounds.width < 100 || map.bounds.height < 100) {
                if retryAttempt < 8 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self, weak map] in
                        guard let self, let map, self.lastID == data.id else { return }
                        self.fitAll(in: map, data: data, animated: animated, retryAttempt: retryAttempt + 1)
                    }
                    return
                }
                if let center = data.displayCenter, PipelineGeometry.isValidNonZeroCoordinate(center) {
                    map.setRegion(MKCoordinateRegion(center: center, latitudinalMeters: 1200, longitudinalMeters: 1200), animated: animated)
                }
                return
            }
            let nonUserAnnotations = map.annotations.filter { !($0 is MKUserLocation) }
            if map.overlays.isEmpty, nonUserAnnotations.count == 1, let only = nonUserAnnotations.first,
               PipelineGeometry.isValidNonZeroCoordinate(only.coordinate) {
                map.setRegion(
                    MKCoordinateRegion(center: only.coordinate, latitudinalMeters: 900, longitudinalMeters: 900),
                    animated: animated
                )
                return
            }
            var bounds = map.overlays.map(\.boundingMapRect)
                .filter { !$0.isNull && ($0.size.width > 0 || $0.size.height > 0) }
                .reduce(MKMapRect.null) { $0.union($1) }
            if bounds.isNull || (bounds.size.width <= 0 && bounds.size.height <= 0) {
                for ann in nonUserAnnotations where PipelineGeometry.isValidNonZeroCoordinate(ann.coordinate) {
                    let pt = MKMapPoint(ann.coordinate)
                    let rect = MKMapRect(x: pt.x - 100, y: pt.y - 100, width: 200, height: 200)
                    bounds = bounds.isNull ? rect : bounds.union(rect)
                }
            }
            let w = map.bounds.width
            let h = map.bounds.height
            let safeTop: CGFloat = h > 0 ? min(72, h * 0.16) : 48
            let safeLeft: CGFloat = w > 0 ? min(36, w * 0.12) : 24
            let safeRight: CGFloat = w > 0 ? min(56, w * 0.16) : 36
            let desiredBottom = max(120, map.layoutMargins.bottom)
            let dynamicBottom: CGFloat = h > 0 ? min(desiredBottom, h * 0.42) : min(desiredBottom, 200)
            if !bounds.isNull && (bounds.size.width > 0 || bounds.size.height > 0) {
                let paddedBounds = bounds.insetBy(dx: bounds.size.width < 1 ? -120 : 0, dy: bounds.size.height < 1 ? -120 : 0)
                map.setVisibleMapRect(paddedBounds, edgePadding: UIEdgeInsets(top: safeTop, left: safeLeft, bottom: dynamicBottom, right: safeRight),
                                      animated: animated)
            } else if let center = data.displayCenter, PipelineGeometry.isValidNonZeroCoordinate(center) {
                map.setRegion(MKCoordinateRegion(center: center, latitudinalMeters: 1200,
                                                 longitudinalMeters: 1200), animated: animated)
            }
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            let oid = ObjectIdentifier(overlay)
            let isSelected = selectedOverlays.contains(oid)
            let isDone = completedOverlays.contains(oid)
            let color: UIColor = isSelected ? .systemOrange : (isDone ? .systemGreen : .systemBlue)
            let width: CGFloat = isSelected ? 6 : 4
            let dash: [NSNumber]? = (!isSelected && !isDone) ? [8, 5] : nil
            let isImagery = (appliedMapStyle == .satellite || appliedMapStyle == .hybrid)
            let traits = mapView.traitCollection
            let resolvedStroke = color.resolvedColor(with: traits)
            let casing = isImagery
                ? UIColor(white: 0.05, alpha: 0.80)
                : (traits.userInterfaceStyle == .dark ? UIColor(white: 0.08, alpha: 0.86) : UIColor.white.withAlphaComponent(0.88))
            let resolvedCasingCG = casing.resolvedColor(with: traits).cgColor
            let resolvedStrokeCG = resolvedStroke.cgColor
            if let line = overlay as? MKPolyline {
                let renderer = CasedPolylineRenderer(polyline: line)
                renderer.resolvedCasingCGColor = resolvedCasingCG
                renderer.resolvedStrokeCGColor = resolvedStrokeCG
                renderer.strokeColor = resolvedStroke
                renderer.lineWidth = width
                renderer.lineCap = .round
                renderer.lineDashPattern = dash
                return renderer
            }
            if let lines = overlay as? MKMultiPolyline {
                let renderer = CasedMultiPolylineRenderer(multiPolyline: lines)
                renderer.resolvedCasingCGColor = resolvedCasingCG
                renderer.resolvedStrokeCGColor = resolvedStrokeCG
                renderer.strokeColor = resolvedStroke
                renderer.lineWidth = width
                renderer.lineCap = .round
                renderer.lineDashPattern = dash
                return renderer
            }
            if let polygon = overlay as? MKPolygon {
                let renderer = MKPolygonRenderer(polygon: polygon)
                renderer.strokeColor = resolvedStroke
                renderer.fillColor = resolvedStroke.withAlphaComponent(isSelected ? 0.28 : 0.16)
                renderer.lineWidth = max(2, width - 2)
                return renderer
            }
            if let multiPolygon = overlay as? MKMultiPolygon {
                let renderer = MKMultiPolygonRenderer(multiPolygon: multiPolygon)
                renderer.strokeColor = resolvedStroke
                renderer.fillColor = resolvedStroke.withAlphaComponent(isSelected ? 0.28 : 0.16)
                renderer.lineWidth = max(2, width - 2)
                return renderer
            }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if annotation is MKUserLocation { return nil }
            if let plantPin = annotation as? PlantCenterAnnotation {
                let identifier = "PipelinePlantCenterPin"
                let view = (mapView.dequeueReusableAnnotationView(withIdentifier: identifier) as? MKMarkerAnnotationView)
                    ?? MKMarkerAnnotationView(annotation: plantPin, reuseIdentifier: identifier)
                view.annotation = plantPin
                view.canShowCallout = false
                view.clusteringIdentifier = nil
                view.displayPriority = .required
                view.titleVisibility = .visible
                view.zPriority = .max
                view.markerTintColor = UIColor(red: 0.08, green: 0.68, blue: 0.36, alpha: 1.0)
                view.glyphImage = UIImage(systemName: "building.2.fill")
                view.glyphTintColor = .white
                return view
            }
            if let cluster = annotation as? MKClusterAnnotation {
                let identifier = "PipelineClusterBadge"
                let view = mapView.dequeueReusableAnnotationView(withIdentifier: identifier)
                    ?? MKAnnotationView(annotation: cluster, reuseIdentifier: identifier)
                view.annotation = cluster
                view.canShowCallout = false
                view.displayPriority = .defaultHigh
                let count = cluster.memberAnnotations.count
                let allDone = cluster.memberAnnotations.allSatisfy { member in
                    guard let m = member as? MKPointAnnotation,
                          let f = annotationToFeature[ObjectIdentifier(m)] else { return false }
                    return completed.contains(f.id)
                }
                view.image = Self.clusterBadgeImage(count: count, allDone: allDone, traits: mapView.traitCollection)
                return view
            }
            let marker = annotation as? MKPointAnnotation
            let feature = marker.flatMap { annotationToFeature[ObjectIdentifier($0)] }
            let isSelected = feature?.id == selectedFeatureID
            let isDone = feature.map { completed.contains($0.id) } ?? false
            let color: UIColor = isSelected ? .systemOrange : (isDone ? .systemGreen : .systemBlue)

            if useLargePinMarkers {
                let identifier = "PipelinePlantPin"
                let view = (mapView.dequeueReusableAnnotationView(withIdentifier: identifier) as? MKMarkerAnnotationView)
                    ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: identifier)
                view.annotation = annotation
                view.canShowCallout = false
                view.displayPriority = .required
                view.markerTintColor = color
                view.glyphImage = UIImage(systemName: "building.2.fill")
                return view
            }

            let identifier = "PipelineCompactDot"
            let view = mapView.dequeueReusableAnnotationView(withIdentifier: identifier)
                ?? MKAnnotationView(annotation: annotation, reuseIdentifier: identifier)
            view.annotation = annotation
            view.canShowCallout = false
            view.collisionMode = .circle
            view.clusteringIdentifier = (shouldClusterPoints && !isSelected) ? "PipelineNodeCluster" : nil
            styleNodeView(view, color: color, selected: isSelected, done: isDone, traits: mapView.traitCollection)
            return view
        }

        func styleNodeView(_ view: MKAnnotationView, color: UIColor, selected: Bool, done: Bool = false, traits: UITraitCollection = .current) {
            view.image = Self.nodeDotImage(color: color, selected: selected, done: done, traits: traits)
            view.displayPriority = selected ? .required : .defaultLow
            view.zPriority = selected ? .max : .defaultUnselected
            view.centerOffset = .zero
        }

        private static var dotCache: [String: UIImage] = [:]
        private static var clusterCache: [String: UIImage] = [:]

        static func clearRenderCaches() {
            dotCache.removeAll(keepingCapacity: false)
            clusterCache.removeAll(keepingCapacity: false)
        }

        private static func clusterBadgeImage(count: Int, allDone: Bool, traits: UITraitCollection) -> UIImage {
            let label = count > 99 ? "99+" : "\(count)"
            let key = "\(label)|\(allDone)|\(traits.userInterfaceStyle.rawValue)"
            if let cached = clusterCache[key] { return cached }
            let diameter: CGFloat = count >= 100 ? 32 : 28
            let pad: CGFloat = 3
            let canvas = CGSize(width: diameter + pad * 2, height: diameter + pad * 2)
            let fillColor = (allDone ? UIColor.systemGreen : UIColor.systemBlue).resolvedColor(with: traits)
            let img = UIGraphicsImageRenderer(size: canvas).image { ctx in
                let cg = ctx.cgContext
                let rect = CGRect(x: pad, y: pad, width: diameter, height: diameter)
                cg.setShadow(offset: CGSize(width: 0, height: 1), blur: 3, color: UIColor.black.withAlphaComponent(0.32).cgColor)
                cg.setFillColor(fillColor.cgColor)
                cg.fillEllipse(in: rect)
                cg.setShadow(offset: .zero, blur: 0, color: nil)
                cg.setStrokeColor(UIColor.white.cgColor)
                cg.setLineWidth(2.0)
                cg.strokeEllipse(in: rect.insetBy(dx: 0.8, dy: 0.8))
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.monospacedDigitSystemFont(ofSize: count >= 100 ? 10.5 : 12, weight: .bold),
                    .foregroundColor: UIColor.white
                ]
                let size = (label as NSString).size(withAttributes: attrs)
                (label as NSString).draw(
                    in: CGRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2, width: size.width, height: size.height),
                    withAttributes: attrs
                )
            }
            if clusterCache.count > 96 { clusterCache.removeAll(keepingCapacity: true) }
            clusterCache[key] = img
            return img
        }

        private static func nodeDotImage(color: UIColor, selected: Bool, done: Bool, traits: UITraitCollection) -> UIImage {
            let styleRaw = traits.userInterfaceStyle.rawValue
            let resolved = color.resolvedColor(with: traits)
            let key = "\(color.description)|\(selected)|\(done)|\(styleRaw)"
            if let cached = dotCache[key] { return cached }
            let diameter: CGFloat = selected ? 20 : 12
            let pad: CGFloat = selected ? 6 : 3
            let canvas = CGSize(width: diameter + pad * 2, height: diameter + pad * 2)
            let img = UIGraphicsImageRenderer(size: canvas).image { ctx in
                let cg = ctx.cgContext
                if selected {
                    let haloRect = CGRect(x: 1, y: 1, width: canvas.width - 2, height: canvas.height - 2)
                    cg.setFillColor(resolved.withAlphaComponent(0.28).cgColor)
                    cg.fillEllipse(in: haloRect)
                }
                let circleRect = CGRect(x: pad, y: pad, width: diameter, height: diameter)
                cg.setShadow(offset: CGSize(width: 0, height: 1), blur: 2.5, color: UIColor.black.withAlphaComponent(0.38).cgColor)
                cg.setFillColor(resolved.cgColor)
                cg.fillEllipse(in: circleRect)
                cg.setShadow(offset: .zero, blur: 0, color: nil)
                cg.setStrokeColor(UIColor.white.cgColor)
                cg.setLineWidth(selected ? 2.4 : 1.7)
                cg.strokeEllipse(in: circleRect.insetBy(dx: 0.8, dy: 0.8))

                // Colorblind-safe inner glyph: checkmark for completed, hollow dot for pending
                if done {
                    cg.setStrokeColor(UIColor.white.cgColor)
                    cg.setLineWidth(selected ? 2.0 : 1.5)
                    cg.setLineCap(.round)
                    cg.setLineJoin(.round)
                    let cx = circleRect.midX
                    let cy = circleRect.midY
                    let r = diameter * 0.24
                    cg.move(to: CGPoint(x: cx - r, y: cy + r * 0.05))
                    cg.addLine(to: CGPoint(x: cx - r * 0.2, y: cy + r * 0.78))
                    cg.addLine(to: CGPoint(x: cx + r * 1.1, y: cy - r * 0.68))
                    cg.strokePath()
                } else if !selected {
                    let inner = circleRect.insetBy(dx: diameter * 0.32, dy: diameter * 0.32)
                    cg.setFillColor(UIColor.white.cgColor)
                    cg.fillEllipse(in: inner)
                }
            }
            if dotCache.count > 64 { dotCache.removeAll(keepingCapacity: true) }
            dotCache[key] = img
            return img
        }

        func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
            guard !isPickingPlantPin else {
                if let ann = view.annotation {
                    mapView.deselectAnnotation(ann, animated: false)
                }
                return
            }
            if let cluster = view.annotation as? MKClusterAnnotation {
                lastDidSelectTime = CACurrentMediaTime()
                mapView.deselectAnnotation(cluster, animated: false)
                let coords = cluster.memberAnnotations.map(\.coordinate).filter { PipelineGeometry.isValidNonZeroCoordinate($0) }
                guard !coords.isEmpty else { return }
                let latSpan = (coords.map(\.latitude).max() ?? 0) - (coords.map(\.latitude).min() ?? 0)
                let lonSpan = (coords.map(\.longitude).max() ?? 0) - (coords.map(\.longitude).min() ?? 0)
                // 重合点位或已放大到极近距离时，直接展开选中首个要素避免死循环放大
                if (latSpan < 0.00015 && lonSpan < 0.00015) || mapView.region.span.latitudeDelta < 0.0018 {
                    if let firstMarker = cluster.memberAnnotations.compactMap({ $0 as? MKPointAnnotation }).first,
                       let feature = annotationToFeature[ObjectIdentifier(firstMarker)] {
                        onSelectFeature(feature)
                        return
                    }
                }
                if latSpan < 0.0005 && lonSpan < 0.0005, let center = coords.first {
                    mapView.setRegion(MKCoordinateRegion(center: center, latitudinalMeters: 120, longitudinalMeters: 120), animated: true)
                } else {
                    var rect = MKMapRect.null
                    for c in coords {
                        let p = MKMapPoint(c)
                        let r = MKMapRect(x: p.x - 40, y: p.y - 40, width: 80, height: 80)
                        rect = rect.isNull ? r : rect.union(r)
                    }
                    if !rect.isNull {
                        let bottomPad = min(max(120, mapView.layoutMargins.bottom), max(120, mapView.bounds.height * 0.42))
                        mapView.setVisibleMapRect(
                            rect,
                            edgePadding: UIEdgeInsets(top: 72, left: 40, bottom: bottomPad, right: 48),
                            animated: true
                        )
                    }
                }
                return
            }
            if let plantPin = view.annotation as? PlantCenterAnnotation {
                lastDidSelectTime = CACurrentMediaTime()
                mapView.deselectAnnotation(plantPin, animated: false)
                onSelectPlantPin()
                return
            }
            guard let marker = view.annotation as? MKPointAnnotation,
                  let feature = annotationToFeature[ObjectIdentifier(marker)] else { return }
            lastDidSelectTime = CACurrentMediaTime()
            mapView.deselectAnnotation(marker, animated: false)
            onSelectFeature(feature)
        }

        @objc func handleMapTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, let mapView else { return }
            if isPickingPlantPin {
                let tapPoint = recognizer.location(in: mapView)
                let coord = mapView.convert(tapPoint, toCoordinateFrom: mapView)
                if PipelineGeometry.isValidNonZeroCoordinate(coord) {
                    onPickPlantPin(coord)
                }
                return
            }
            // 防止与 didSelect 双重触发同一节点的选中回调
            if CACurrentMediaTime() - lastDidSelectTime < 0.16 { return }
            let tapPoint = recognizer.location(in: mapView)
            // Select nearest visible annotation directly within generous 18pt radius (eliminates 8pt tap dead-zone moat).
            var bestNodeFeature: PipelineMapData.Feature?
            var bestNodeDist: CGFloat = 18
            var hitPlantPin = false
            for item in mapView.annotations(in: mapView.visibleMapRect) {
                guard let marker = item as? MKPointAnnotation,
                      let annView = mapView.view(for: marker),
                      !annView.isHidden, annView.alpha > 0.05 else { continue }
                let center = annView.convert(CGPoint(x: annView.bounds.midX, y: annView.bounds.midY), to: mapView)
                let dist = hypot(tapPoint.x - center.x, tapPoint.y - center.y)
                if dist < bestNodeDist {
                    if marker is PlantCenterAnnotation {
                        bestNodeDist = dist
                        bestNodeFeature = nil
                        hitPlantPin = true
                    } else if let feature = annotationToFeature[ObjectIdentifier(marker)] {
                        bestNodeDist = dist
                        bestNodeFeature = feature
                        hitPlantPin = false
                    }
                }
            }
            if hitPlantPin {
                onSelectPlantPin()
                return
            }
            if let bestNodeFeature {
                onSelectFeature(bestNodeFeature)
                return
            }
            // 使用四角转换构造旋转地图安全的点击包围盒
            let corners = [
                CGPoint(x: tapPoint.x - 28, y: tapPoint.y - 28),
                CGPoint(x: tapPoint.x + 28, y: tapPoint.y - 28),
                CGPoint(x: tapPoint.x - 28, y: tapPoint.y + 28),
                CGPoint(x: tapPoint.x + 28, y: tapPoint.y + 28)
            ].map { MKMapPoint(mapView.convert($0, toCoordinateFrom: mapView)) }
            let minX = corners.map(\.x).min() ?? 0
            let maxX = corners.map(\.x).max() ?? 0
            let minY = corners.map(\.y).min() ?? 0
            let maxY = corners.map(\.y).max() ?? 0
            let tapRect = MKMapRect(x: minX, y: minY, width: max(maxX - minX, 60), height: max(maxY - minY, 60))

            var bestFeature: PipelineMapData.Feature?
            var bestDistance: CGFloat = 22
            for (overlay, feature) in overlayFeatures {
                guard overlay.boundingMapRect.intersects(tapRect) else { continue }
                let d = distanceToOverlay(overlay, tapPoint: tapPoint, in: mapView)
                if d < bestDistance {
                    bestDistance = d
                    bestFeature = feature
                }
            }
            onSelectFeature(bestFeature)
        }

        private func distanceToOverlay(_ overlay: MKOverlay, tapPoint: CGPoint, in mapView: MKMapView) -> CGFloat {
            if let line = overlay as? MKPolyline {
                return distanceToPolyline(line, tapPoint: tapPoint, in: mapView)
            }
            if let multi = overlay as? MKMultiPolyline {
                return multi.polylines.map { distanceToPolyline($0, tapPoint: tapPoint, in: mapView) }.min() ?? .greatestFiniteMagnitude
            }
            if let polygon = overlay as? MKPolygon {
                return distanceToPolygon(polygon, tapPoint: tapPoint, in: mapView)
            }
            if let multiPoly = overlay as? MKMultiPolygon {
                return multiPoly.polygons.map { distanceToPolygon($0, tapPoint: tapPoint, in: mapView) }.min() ?? .greatestFiniteMagnitude
            }
            return .greatestFiniteMagnitude
        }

        private func distanceToPolygon(_ polygon: MKPolygon, tapPoint: CGPoint, in mapView: MKMapView) -> CGFloat {
            let count = polygon.pointCount
            guard count >= 3 else { return .greatestFiniteMagnitude }
            let pts = polygon.points()
            let path = CGMutablePath()
            var screenPts: [CGPoint] = []
            screenPts.reserveCapacity(count)
            for i in 0..<count {
                let pt = mapView.convert(pts[i].coordinate, toPointTo: mapView)
                screenPts.append(pt)
                if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
            }
            path.closeSubpath()
            if path.contains(tapPoint) { return 0 }
            var minDist = CGFloat.greatestFiniteMagnitude
            for i in 0..<screenPts.count {
                let d = pointToSegmentDistance(tapPoint, screenPts[i], screenPts[(i + 1) % screenPts.count])
                if d < minDist { minDist = d }
            }
            return minDist
        }

        private func distanceToPolyline(_ line: MKPolyline, tapPoint: CGPoint, in mapView: MKMapView) -> CGFloat {
            let count = line.pointCount
            guard count >= 2 else { return .greatestFiniteMagnitude }
            let pts = line.points()
            var minDist = CGFloat.greatestFiniteMagnitude
            var prev = mapView.convert(pts[0].coordinate, toPointTo: mapView)
            for i in 1..<count {
                let cur = mapView.convert(pts[i].coordinate, toPointTo: mapView)
                let d = pointToSegmentDistance(tapPoint, prev, cur)
                if d < minDist { minDist = d }
                prev = cur
            }
            return minDist
        }

        private func pointToSegmentDistance(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
            let dx = b.x - a.x
            let dy = b.y - a.y
            let lenSq = dx * dx + dy * dy
            guard lenSq > 0.0001 else { return hypot(p.x - a.x, p.y - a.y) }
            let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lenSq))
            return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
        }
    }
}
