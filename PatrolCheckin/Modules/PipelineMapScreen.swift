import CoreLocation
import MapKit
import SwiftUI
import UIKit

// MARK: - 实时定位追踪（用于管网地图当前位置蓝点与巡检点距离测算）

@MainActor
private final class PipelineLocationTracker: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published private(set) var currentLocation: CLLocation?
    @Published private(set) var authorizationStatus: CLAuthorizationStatus
    private let manager = CLLocationManager()
    private var isTracking = false

    override init() {
        self.authorizationStatus = manager.authorizationStatus
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = 5
    }

    func start() {
        isTracking = true
        let status = manager.authorizationStatus
        authorizationStatus = status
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
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.authorizationStatus = status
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

private struct MapNavigationTarget {
    let name: String
    let gcjCoordinate: CLLocationCoordinate2D
}

// MARK: - 管网巡检 / 厂区位置主界面

struct PipelineMapScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let unit: String
    let plant: String
    let date: String
    let locationOnly: Bool

    @StateObject private var locationTracker = PipelineLocationTracker()
    @State private var selectedDate: Date

    init(unit: String, plant: String, date: String, locationOnly: Bool = false) {
        self.unit = unit
        self.plant = plant
        self.date = date
        self.locationOnly = locationOnly
        _selectedDate = State(initialValue: Self.dayFormatter.date(from: date) ?? Date())
    }
    @State private var mapStyle: PipelineMapLayerStyle = .hybrid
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
    @State private var loadingPlans = false
    @State private var loadingRecords = false
    @State private var editingNetwork = false
    @State private var editingSingleAsset: PipelineEditableAsset?
    @State private var showReport = false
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
    @State private var plantDatum: PlantCoordinateDatum = .wgs84
    @State private var navTarget: MapNavigationTarget?
    @State private var showNavChooser = false

    private var isImageryMap: Bool {
        mapStyle == .hybrid || mapStyle == .satellite
    }

    private var estimatedBottomInset: CGFloat {
        let base: CGFloat = locationOnly ? 140 : (panelExpanded ? 290 : 96)
        let callout: CGFloat = selectedFeature != nil ? 132 : 0
        return base + callout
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
                back: { if !isBusyWithSubmission { dismiss() } }
            )

            ZStack(alignment: .bottom) {
                Group {
                    if let map {
                        PipelineMap(
                            unitID: activeUnit,
                            data: map,
                            completed: completedFeatureIDs,
                            selectedFeatureID: selectedFeature?.id,
                            mapType: mapStyle.mkMapType,
                            bottomMargin: estimatedBottomInset,
                            focusCommand: focusCommand,
                            onSelectFeature: { feature in
                                if let feature {
                                    Haptics.selection()
                                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                        selectedFeature = feature
                                        if !locationOnly && panelExpanded {
                                            panelExpanded = false
                                        }
                                    }
                                } else if selectedFeature != nil {
                                    withAnimation(.easeInOut(duration: 0.16)) {
                                        selectedFeature = nil
                                    }
                                }
                            }
                        )
                        .ignoresSafeArea(edges: .bottom)
                    } else if loading {
                        ProgressView("正在加载管网图层…")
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
                VStack {
                    HStack(alignment: .top, spacing: 8) {
                        if let map, !locationOnly {
                            mapLegendPill(map)
                        }
                        Spacer()
                        if map != nil {
                            mapFloatingControls
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
                    Spacer()
                }

                // ── 底部悬浮卡（要素详情浮卡 + 任务控制面板）──
                VStack(spacing: 8) {
                    if let feature = selectedFeature {
                        featureCalloutCard(feature)
                            .padding(.horizontal, 12)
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
        .background(C.bg)
        .hideSystemNavBar()
        .navigationPopGuard(disableEdgePop: isBusyWithSubmission || showRemarks, disableContentPop: true)
        .onAppear {
            locationTracker.start()
        }
        .onDisappear {
            locationTracker.stop()
        }
        .push(isPresented: $editingNetwork) {
            if let map {
                PipelineEditorScreen(
                    plant: activePlant,
                    assets: map.lines.compactMap(\.editable) + map.points.compactMap(\.editable)
                ) {
                    Task { await loadMap() }
                }
                .environmentObject(app)
            }
        }
        .push(item: $editingSingleAsset) { asset in
            PipelineAssetForm(plant: activePlant, asset: asset, onSaved: {
                Task { await loadMap() }
            })
            .environmentObject(app)
        }
        .push(isPresented: $showReport) {
            FaultReportScreen(patrolRecordID: planID).environmentObject(app)
        }
        .background {
            Color.clear.fullScreenCover(isPresented: $showCamera, onDismiss: {
                photoSheetDismissed = true
                presentPendingPhotoReviewIfReady()
            }) {
                SingleCameraDraftPicker(
                    quality: 0.72,
                    onStartImport: { importingPhotoCount = 1 },
                    onComplete: { draft in
                        importingPhotoCount = 0
                        if let draft { handlePickedSupplementPhotos([draft]) }
                    }
                )
            }
        }
        .background {
            Color.clear.sheet(isPresented: $showLibrary, onDismiss: {
                photoSheetDismissed = true
                presentPendingPhotoReviewIfReady()
            }) {
                OrderedPhotoLibraryPicker(
                    selectionLimit: 0,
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
            Color.clear.fullScreenCover(item: $activePhotoReview) { batch in
                WeChatPhotoReviewSheet(
                    mode: .confirmBatch,
                    drafts: batch.drafts,
                    initialIndex: 0,
                    confirmTitle: "上传",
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
                TaskRemarksDialog(recordId: planID, isPresented: $showRemarks) {
                    remarksRevision += 1
                    pointError = nil
                }
                .environmentObject(app)
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .animation(.easeInOut(duration: 0.18), value: showRemarks)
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
            selectedFeature = nil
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
            plans = []
            planID = ""
            records = []
            recordFilter = 0
            uploadedPhotoCount = 0
            uploadedAssetIDs = []
            uploadedFingerprints = []
            failedUploadPhotos = []
            taskError = nil
            pointError = nil
            lastLoadedRecordPlanID = ""
            await loadPlans()
        }
        .task(id: planID) {
            guard !planID.isEmpty else { return }
            if lastLoadedRecordPlanID == planID && !records.isEmpty { return }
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
                Menu {
                    ForEach(app.orgUnits) { node in
                        Button {
                            if app.unit != node.id {
                                Haptics.selection()
                                app.unit = node.id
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
                    HeaderGlassPill(subtlePillOnLegacy: true) {
                        HStack(spacing: 2) {
                            Text(activePlant)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                    }
                    .frame(maxWidth: 94, minHeight: 44)
                }
                .disabled(isBusyWithSubmission)
            }
            HeaderGlassCircleButton(systemName: "arrow.clockwise", accessibilityLabel: "刷新管网", fontSize: 14, hitWidth: 38) {
                Task {
                    await loadMap()
                    if !locationOnly { await loadPlans() }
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
                legendItem(color: Color(uiColor: .systemBlue), title: "待检", dashed: true)
                legendItem(color: Color(uiColor: .systemGreen), title: "已检", dashed: false)
                legendItem(color: Color(uiColor: .systemOrange), title: "选中", dashed: false)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)

        if isImageryMap {
            content
                .liquidGlassMedia(in: RoundedRectangle(cornerRadius: 12, style: .continuous), interactive: false)
        } else {
            content
                .liquidGlassChrome(in: RoundedRectangle(cornerRadius: 12, style: .continuous), tint: C.surface.opacity(0.72), interactive: false, shadowOpacity: 0.14)
        }
    }

    private func legendItem(color: Color, title: String, dashed: Bool) -> some View {
        HStack(spacing: 3.5) {
            if dashed {
                Capsule()
                    .stroke(color, style: StrokeStyle(lineWidth: 2, dash: [3, 2]))
                    .frame(width: 10, height: 4)
            } else {
                Circle()
                    .fill(color)
                    .overlay(Circle().strokeBorder(.white.opacity(0.85), lineWidth: 0.9))
                    .frame(width: 8, height: 8)
            }
            Text(title)
                .font(.caption2.weight(.medium))
                .foregroundColor(isImageryMap ? .white.opacity(0.86) : C.sub)
        }
    }

    private var mapFloatingControls: some View {
        AdaptiveGlassContainer(spacing: 8) {
            VStack(spacing: 8) {
                Button {
                    Haptics.selection()
                    mapStyle = mapStyle.next
                } label: {
                    let labelView = VStack(spacing: 2) {
                        Image(systemName: mapStyle.icon)
                            .font(.system(size: 14, weight: .semibold))
                        Text(mapStyle.title)
                            .font(.system(size: 9.5, weight: .medium))
                    }
                    .foregroundColor(isImageryMap ? .white : C.text)
                    .frame(width: 44, height: 44)
                    if isImageryMap {
                        labelView.liquidGlassMedia(in: RoundedRectangle(cornerRadius: 13, style: .continuous), interactive: true)
                    } else {
                        labelView.liquidGlassChrome(in: RoundedRectangle(cornerRadius: 13, style: .continuous), interactive: true, shadowOpacity: 0.14)
                    }
                }
                .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.92))
                .accessibilityLabel("切换地图图层，当前\(mapStyle.title)")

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
                        .foregroundColor(isImageryMap ? Color(hex: 0x6EA0FF) : C.bar)
                        .frame(width: 44, height: 44)
                    if isImageryMap {
                        iconView.liquidGlassMedia(in: Circle(), interactive: true)
                    } else {
                        iconView.liquidGlassChrome(in: Circle(), interactive: true, shadowOpacity: 0.14)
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
                        iconView.liquidGlassMedia(in: Circle(), interactive: true)
                    } else {
                        iconView.liquidGlassChrome(in: Circle(), interactive: true, shadowOpacity: 0.14)
                    }
                }
                .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.92))
                .accessibilityLabel("全览管网")
            }
        }
    }

    // MARK: - 地图要素点击详情浮卡

    private func featureCalloutCard(_ feature: PipelineMapData.Feature) -> some View {
        let matchedRecord = records.first { map?.featureIDs(for: $0.id)?.contains(feature.id) == true }
        let distText = feature.wgsCenter.flatMap { distanceLabel(to: $0) }
        let displayTitle = feature.name.isEmpty
            ? feature.id.replacingOccurrences(of: "HLXPA", with: " → ")
            : feature.name
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: feature.kind == .line ? "point.topleft.down.curvedto.point.bottomright.up" : "mappin.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(C.warnOrange)
                Text(displayTitle)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(C.text)
                    .lineLimit(1)
                if let kind = feature.kind {
                    Text(kind.rawValue)
                        .font(.caption2.weight(.medium))
                        .foregroundColor(C.bar)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(C.bar.opacity(0.12), in: Capsule())
                }
                if let rec = matchedRecord {
                    StatusPill(text: rec.done ? "已巡检" : "待巡检", color: rec.done ? C.okGreen : C.warnOrange)
                        .fixedSize(horizontal: true, vertical: false)
                }
                Spacer(minLength: 4)
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) { selectedFeature = nil }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(C.sub)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭要素详情")
            }

            if let pairs = feature.editable?.highlightPairs, !pairs.isEmpty {
                let shown = Array(pairs.prefix(6))
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 4) {
                    ForEach(Array(shown.enumerated()), id: \.element.label) { _, pair in
                        HStack(spacing: 4) {
                            Text(pair.label + ":")
                                .font(.caption2)
                                .foregroundColor(C.sub)
                            Text(pair.value)
                                .font(.caption2.weight(.medium))
                                .foregroundColor(C.bodyText)
                                .lineLimit(1)
                        }
                    }
                }
            }

            if let pointError, !panelExpanded {
                Text(pointError)
                    .font(.caption)
                    .foregroundColor(C.errorText)
            }

            let distMeters: CLLocationDistance? = feature.wgsCenter.flatMap { c in
                guard let loc = locationTracker.currentLocation else { return nil }
                return loc.distance(from: CLLocation(latitude: c.latitude, longitude: c.longitude))
            }
            let inRange = distMeters.map { $0 < 80 } ?? false
            let hasThreeButtons = (feature.displayCenter != nil) && (feature.editable != nil) && (matchedRecord != nil && matchedRecord?.done == false)

            VStack(alignment: .leading, spacing: 6) {
                if hasThreeButtons, let distText {
                    Label(distText, systemImage: "figure.walk")
                        .font(.caption.monospacedDigit())
                        .foregroundColor(inRange ? C.okGreen : C.sub)
                        .lineLimit(1)
                }
                HStack(spacing: 6) {
                    if !hasThreeButtons, let distText {
                        Label(distText, systemImage: "figure.walk")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(inRange ? C.okGreen : C.sub)
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                    }
                    Spacer(minLength: 4)
                    if let coord = feature.displayCenter {
                        Button {
                            openNavigation(to: coord, name: displayTitle)
                        } label: {
                            Label("导航", systemImage: "arrow.triangle.turn.up.right.diamond.fill")
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundColor(C.bar)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(C.bar.opacity(0.12), in: Capsule())
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.95))
                    }
                    if let editable = feature.editable {
                        Button {
                            editingSingleAsset = editable
                        } label: {
                            Label("编辑资料", systemImage: "pencil")
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundColor(C.text)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(C.cardBg, in: Capsule())
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.95))
                        .disabled(isBusyWithSubmission)
                    }
                    if let rec = matchedRecord, !rec.done {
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
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 7)
                            .background(inRange ? C.okGreenSolid : C.bar, in: Capsule())
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.95))
                        .disabled(isBusyWithSubmission)
                    }
                }
            }
        }
        .padding(12)
        .liquidGlassChrome(in: RoundedRectangle(cornerRadius: 16, style: .continuous), tint: C.surface.opacity(0.76), interactive: false, shadowOpacity: 0.16)
    }

    // MARK: - 厂区位置模式底卡

    private var locationOnlyContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "mappin.and.ellipse")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(C.bar)
                    .frame(width: 36, height: 36)
                    .background(C.bar.opacity(0.12), in: Circle())
                VStack(alignment: .leading, spacing: 3) {
                    Text(activePlant)
                        .font(.system(size: 16.5, weight: .semibold))
                        .foregroundColor(C.text)
                    if let wgs = map?.wgsCenter {
                        let coordStr = String(format: "%.5f, %.5f", wgs.latitude, wgs.longitude)
                        let dist = distanceLabel(to: wgs)
                        Text(dist.map { "\($0) · \(coordStr)" } ?? coordStr)
                            .font(.caption.monospacedDigit())
                            .foregroundColor(C.sub)
                    }
                }
                Spacer(minLength: 4)
                if let display = map?.displayCenter {
                    Button {
                        openNavigation(to: display, name: activePlant)
                    } label: {
                        Label("导航", systemImage: "arrow.triangle.turn.up.right.diamond.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(C.bar, in: Capsule())
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                }
            }
            if map?.rawCenter != nil {
                HStack(spacing: 8) {
                    Text("已自动纠偏至中国地图底图")
                        .font(.caption2)
                        .foregroundColor(C.sub)
                    Spacer()
                    Menu {
                        ForEach(PlantCoordinateDatum.allCases) { datum in
                            Button {
                                applyPlantDatum(datum)
                            } label: {
                                if plantDatum == datum {
                                    Label(datum.title, systemImage: "checkmark")
                                } else {
                                    Text(datum.title)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "scope").font(.caption2)
                            Text("坐标制式: \(plantDatum.shortTitle)")
                                .font(.caption2.weight(.medium))
                            Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                        }
                        .foregroundColor(C.bar)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(C.bar.opacity(0.10), in: Capsule())
                    }
                }
            }
        }
    }

    private func applyPlantDatum(_ datum: PlantCoordinateDatum) {
        Haptics.selection()
        plantDatum = datum
        PlantCoordinateDatum.save(datum, for: activeUnit)
        guard locationOnly, let raw = map?.rawCenter else { return }
        let display = datum.toMapDisplay(raw)
        let wgs = datum.toWGS84(raw)
        let marker = MKPointAnnotation()
        marker.coordinate = display
        marker.title = activePlant
        map = PipelineMapData(
            rawCenter: raw,
            displayCenter: display,
            wgsCenter: wgs,
            lines: [],
            points: [.init(id: activeUnit, name: activePlant, kind: .point,
                           shapes: [marker], wgsCenter: wgs, displayCenter: display)]
        )
        focusCommand = PipelineFocusCommand(coordinate: display, spanMeters: 1000, fitAll: false)
    }

    // MARK: - 管网巡检底部控制面板（可折叠 + 进度 + 点位聚焦 + 打卡/异常/拍照/备注/提交）

    private var panelGrabber: some View {
        Capsule()
            .fill(Color(uiColor: .tertiaryLabel).opacity(0.6))
            .frame(width: 36, height: 4)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .onTapGesture {
                Haptics.selection()
                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                    panelExpanded.toggle()
                }
            }
            .gesture(
                DragGesture(minimumDistance: 12)
                    .onEnded { value in
                        guard abs(value.translation.height) > abs(value.translation.width) else { return }
                        if value.translation.height > 20 && panelExpanded {
                            Haptics.selection()
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) { panelExpanded = false }
                        } else if value.translation.height < -20 && !panelExpanded {
                            Haptics.selection()
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) { panelExpanded = true }
                        }
                    }
            )
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(panelExpanded ? "收起管网面板" : "展开管网面板")
    }

    @ViewBuilder
    private func adaptiveMapBottomPanel<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        if #available(iOS 26.0, *) {
            VStack(spacing: 4) {
                if !locationOnly { panelGrabber }
                content()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 12)
            .padding(.top, locationOnly ? 12 : 6)
            .padding(.bottom, 12)
            .liquidGlassChrome(in: RoundedRectangle(cornerRadius: 20, style: .continuous), tint: C.surface.opacity(0.76), interactive: false, shadowOpacity: 0.16)
            .padding(.horizontal, 10)
            .padding(.bottom, 8)
        } else {
            VStack(spacing: 4) {
                if !locationOnly { panelGrabber }
                content()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 14)
            .padding(.top, locationOnly ? 12 : 6)
            .padding(.bottom, 12)
            .background {
                if reduceTransparency {
                    RoundCorners(corners: [.topLeft, .topRight], radius: 20)
                        .fill(C.surface)
                        .overlay(
                            RoundCorners(corners: [.topLeft, .topRight], radius: 20)
                                .stroke(C.cardHairline, lineWidth: 0.6)
                        )
                        .ignoresSafeArea(edges: .bottom)
                } else {
                    ZStack {
                        RoundCorners(corners: [.topLeft, .topRight], radius: 20).fill(.regularMaterial)
                        RoundCorners(corners: [.topLeft, .topRight], radius: 20).fill(C.surface.opacity(colorScheme == .dark ? 0.72 : 0.60))
                    }
                    .overlay(alignment: .top) {
                        if colorScheme == .dark {
                            RoundCorners(corners: [.topLeft, .topRight], radius: 20)
                                .stroke(Color.white.opacity(0.08), lineWidth: 0.6)
                        }
                    }
                    .shadow(color: colorScheme == .dark ? .clear : .black.opacity(0.12), radius: 14, y: -3)
                    .ignoresSafeArea(edges: .bottom)
                }
            }
        }
    }

    private var planSummaryContent: some View {
        VStack(alignment: .leading, spacing: 9) {
            // ── 顶部标题行：厂区 + 日期切换 + 编辑管网 + 折叠按钮 ──
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(activePlant)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(C.text)
                        .lineLimit(1)
                    if !records.isEmpty {
                        Text(pendingCount == 0 ? "全部 \(records.count) 点已巡检" : "已巡检 \(doneCount)/\(records.count) · 待检 \(pendingCount)")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(pendingCount == 0 ? C.okGreen : C.sub)
                    }
                }
                Spacer(minLength: 4)

                // 日期步进器（快速切换查昨日/今日管网任务）
                HStack(spacing: 2) {
                    Button {
                        if let prev = DateRangeBar.calendar.date(byAdding: .day, value: -1, to: selectedDate) {
                            Haptics.selection()
                            selectedDate = prev
                        }
                    } label: {
                        Image(systemName: "chevron.left").font(.caption2.weight(.semibold))
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isBusyWithSubmission)
                    .accessibilityLabel("前一天")
                    Text(String(activeDateString.dropFirst(5)))
                        .font(.caption.weight(.medium).monospacedDigit())
                    Button {
                        if let next = DateRangeBar.calendar.date(byAdding: .day, value: 1, to: selectedDate),
                           next <= Date() {
                            Haptics.selection()
                            selectedDate = next
                        }
                    } label: {
                        Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isBusyWithSubmission || DateRangeBar.calendar.isDateInToday(selectedDate))
                    .accessibilityLabel("后一天")
                }
                .foregroundColor(C.bodyText)
                .padding(.horizontal, 2)
                .background(C.cardBg, in: Capsule())

                if let map, map.lines.contains(where: { $0.editable != nil }) || map.points.contains(where: { $0.editable != nil }) {
                    Button {
                        editingNetwork = true
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(C.bar)
                            .frame(width: 36, height: 36)
                            .background(C.bar.opacity(0.12), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isBusyWithSubmission)
                    .accessibilityLabel("编辑管网")
                }

                Button {
                    Haptics.selection()
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                        panelExpanded.toggle()
                    }
                } label: {
                    Image(systemName: panelExpanded ? "chevron.down" : "chevron.up")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(C.sub)
                        .frame(width: 36, height: 36)
                        .background(C.cardBg, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(panelExpanded ? "收起面板" : "展开面板")
            }

            // ── 进度条 ──
            if !records.isEmpty {
                let ratio = Double(doneCount) / Double(max(1, records.count))
                ZStack(alignment: .leading) {
                    Capsule().fill(C.trackBg)
                    Capsule()
                        .fill(pendingCount == 0 ? C.okGreen : C.bar)
                        .scaleEffect(x: CGFloat(max(0, min(1, ratio))), y: 1, anchor: .leading)
                }
                .frame(height: 4)
                .accessibilityLabel("管网巡检进度")
                .accessibilityValue("\(Int((ratio * 100).rounded()))%")
            }

            if panelExpanded {
                if plans.isEmpty {
                    HStack(spacing: 8) {
                        if loadingPlans {
                            ProgressView().scaleEffect(0.8)
                        }
                        Text(loadingPlans ? "正在读取管网任务…" : (taskError ?? "\(activeDateString) 暂无管网巡检任务"))
                            .font(.subheadline)
                            .foregroundStyle(taskError != nil ? C.errorText : C.sub)
                        Spacer(minLength: 4)
                        if taskError != nil && !loadingPlans {
                            Button("重试") { Task { await loadPlans() } }
                                .font(.caption.weight(.semibold))
                                .buttonStyle(.bordered)
                        }
                    }
                    .padding(.vertical, 4)
                } else {
                    HStack(spacing: 8) {
                        Picker("巡检任务", selection: $planID) {
                            ForEach(plans) { plan in
                                Text("\(plan.name)  \(plan.rangeText)").tag(plan.id)
                            }
                        }
                        .pickerStyle(.menu)
                        .disabled(isBusyWithSubmission)

                        Spacer()
                        if let plan = currentPlan {
                            let phase = plan.phase(at: Date())
                            StatusPill(
                                text: phase.rawValue,
                                color: phase == .done ? C.okGreen : (phase == .active ? C.bar : C.sub)
                            )
                            .fixedSize(horizontal: true, vertical: false)
                        }
                    }

                    if records.count > 1 {
                        Picker("点位筛选", selection: $recordFilter) {
                            Text("全部(\(records.count))").tag(0)
                            Text("待检(\(pendingCount))").tag(1)
                            Text("已检(\(doneCount))").tag(2)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .onChange(of: recordFilter) { _ in Haptics.selection() }
                    }

                    if loadingRecords && records.isEmpty {
                        ProgressView("正在读取巡检点…")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                    }
                    if let pointError {
                        HStack(spacing: 8) {
                            Text(pointError)
                                .font(.footnote)
                                .foregroundStyle(C.errorText)
                            Spacer(minLength: 4)
                            if records.isEmpty && !planID.isEmpty && !loadingRecords {
                                Button("重试") { Task { await loadRecords(for: planID, quiet: false) } }
                                    .font(.caption.weight(.semibold))
                                    .buttonStyle(.bordered)
                            }
                        }
                    }

                    if !filteredRecords.isEmpty {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(filteredRecords) { item in
                                    patrolPointRow(item)
                                    if item.id != filteredRecords.last?.id {
                                        Divider()
                                    }
                                }
                            }
                        }
                        .frame(maxHeight: 180)
                    } else if !loadingRecords && pointError == nil {
                        Text(records.isEmpty ? "该任务暂无巡检点" : "当前筛选下无巡检点")
                            .font(.footnote)
                            .foregroundStyle(C.sub)
                            .padding(.vertical, 6)
                    }

                    // ── 管网巡检闭环操作条：异常上报 / 图片补充 / 备注 / 完成提交 ──
                    if let plan = currentPlan {
                        let _ = remarksRevision
                        let hasRemarks = !TaskRemarksScreen.draft(userID: Net.shared.userid, unit: activeUnit, recordID: plan.id)
                            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        let submitDisabled = submittingShift || submitting != nil || plan.isSubmitted || loadingRecords || records.isEmpty
                        Divider()
                        HStack(spacing: 6) {
                            Button { showReport = true } label: {
                                compactToolButton("异常", systemImage: "exclamationmark.triangle")
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.95))

                            Menu {
                                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                                    Button {
                                        photoSheetDismissed = false
                                        showCamera = true
                                    } label: {
                                        Label("拍照并预览编辑", systemImage: "camera")
                                    }
                                }
                                Button {
                                    photoSheetDismissed = false
                                    showLibrary = true
                                } label: {
                                    Label("从相册选择并编辑", systemImage: "photo.on.rectangle.angled")
                                }
                                if !failedUploadPhotos.isEmpty {
                                    Divider()
                                    Button {
                                        let retryBatch = failedUploadPhotos
                                        Task { await uploadSupplementPhotos(retryBatch) }
                                    } label: {
                                        Label("续传剩余 \(failedUploadPhotos.count) 张照片", systemImage: "arrow.clockwise")
                                    }
                                }
                            } label: {
                                if importingPhotoCount > 0 || uploadingPhotos {
                                    HStack(spacing: 4) {
                                        ProgressView().scaleEffect(0.7)
                                        Text(importingPhotoCount > 0
                                             ? "导入\(importingPhotoCount)"
                                             : "\(max(1, uploadingPhotoStep))/\(max(1, uploadingPhotoCount))")
                                            .font(.caption.weight(.medium))
                                            .monospacedDigit()
                                    }
                                    .foregroundColor(C.bar)
                                    .padding(.horizontal, 9)
                                    .frame(height: 34)
                                    .background(C.cardBg, in: Capsule())
                                } else {
                                    compactToolButton(
                                        failedUploadPhotos.isEmpty
                                            ? (uploadedPhotoCount > 0 ? "已传\(uploadedPhotoCount)" : "拍照")
                                            : "待续传\(failedUploadPhotos.count)",
                                        systemImage: "camera",
                                        tint: !failedUploadPhotos.isEmpty ? C.warnOrange : (uploadedPhotoCount > 0 ? C.bar : C.bodyText)
                                    )
                                }
                            }
                            .disabled(uploadingPhotos || importingPhotoCount > 0)

                            Button { showRemarks = true } label: {
                                compactToolButton(
                                    hasRemarks ? "已有备注" : "备注",
                                    systemImage: hasRemarks ? "checkmark.square" : "note.text",
                                    tint: hasRemarks ? C.bar : C.bodyText
                                )
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.95))
                            .disabled(plan.isSubmitted)

                            Spacer(minLength: 2)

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
                                        .minimumScaleFactor(0.88)
                                }
                                .foregroundColor(submitDisabled && !submittingShift ? C.sub : .white)
                                .padding(.horizontal, 11)
                                .frame(height: 34)
                                .background(
                                    submitDisabled && !submittingShift
                                        ? C.cardBg
                                        : C.bar,
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule()
                                        .strokeBorder(
                                            submitDisabled && !submittingShift ? C.cardHairline : Color.white.opacity(0.16),
                                            lineWidth: 0.6
                                        )
                                )
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                            .disabled(submitDisabled)
                        }
                    }
                }
            }
        }
    }

    private func compactToolButton(_ title: String, systemImage: String, tint: Color = C.bodyText) -> some View {
        HStack(spacing: 3.5) {
            Image(systemName: systemImage).font(.caption.weight(.medium))
            Text(title)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .minimumScaleFactor(0.82)
        }
        .foregroundColor(tint)
        .padding(.horizontal, 8)
        .frame(height: 34)
        .background(C.cardBg, in: Capsule())
    }

    private func patrolPointRow(_ item: PipelineRecord) -> some View {
        let matched = feature(for: item.id)
        let wgsCoord = matched?.wgsCenter
        let displayCoord = matched?.displayCenter
        let distMeters = wgsCoord.flatMap { c -> CLLocationDistance? in
            guard let loc = locationTracker.currentLocation else { return nil }
            return loc.distance(from: CLLocation(latitude: c.latitude, longitude: c.longitude))
        }
        let inRange = distMeters.map { $0 < 80 } ?? false
        let labelText = item.id.replacingOccurrences(of: "HLXPA", with: " → ")

        return HStack(spacing: 8) {
            Button {
                if let matched {
                    Haptics.selection()
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                        selectedFeature = matched
                        panelExpanded = false
                    }
                    if let c = matched.displayCenter {
                        focusCommand = PipelineFocusCommand(coordinate: c, spanMeters: 260, fitAll: false)
                    }
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(labelText)
                        .font(.system(size: 14, weight: selectedFeature?.id == matched?.id ? .semibold : .regular))
                        .foregroundColor(selectedFeature?.id == matched?.id ? C.bar : C.bodyText)
                        .lineLimit(1)
                    if let distMeters {
                        Text(inRange ? "距你 \(Int(distMeters.rounded()))m · 可打卡" : "距你 \(Self.formatMeters(distMeters))")
                            .font(.caption2.monospacedDigit())
                            .foregroundColor(inRange ? C.okGreen : C.sub)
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
                        .foregroundColor(C.sub)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("导航至该巡检点")
            }

            if item.done {
                Label("已巡检", systemImage: "checkmark.circle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(C.okGreen)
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
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(inRange ? C.okGreenSolid : C.bar, in: Capsule())
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.95))
                .disabled(submitting != nil)
            }
        }
        .frame(minHeight: 42)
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

    private static var canOpenAmap: Bool {
        guard let url = URL(string: "iosamap://") else { return false }
        return UIApplication.shared.canOpenURL(url)
    }

    private static var canOpenBaiduMaps: Bool {
        guard let url = URL(string: "baidumap://") else { return false }
        return UIApplication.shared.canOpenURL(url)
    }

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
            MKLaunchOptionsDirectionsModeKey: MKLaunchOptionsDirectionsModeDriving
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
        let dest = "name:\(target.name)|latlng:\(String(format: "%.6f", bd.latitude)),\(String(format: "%.6f", bd.longitude))"
        var components = URLComponents(string: "baidumap://map/direction")
        components?.queryItems = [
            URLQueryItem(name: "destination", value: dest),
            URLQueryItem(name: "coord_type", value: "bd09ll"),
            URLQueryItem(name: "mode", value: "driving"),
            URLQueryItem(name: "src", value: "ios.patrol.checkin")
        ]
        if let url = components?.url {
            UIApplication.shared.open(url)
        }
    }

    // MARK: - 网络请求与巡检闭环

    private func loadMap() async {
        let requestedUnit = activeUnit
        if app.isAggregateUnit && requestedUnit == app.unit {
            loading = false
            map = nil
            mapError = locationOnly
                ? "当前为汇总单位，请在右上角切换至具体厂区查看位置"
                : "当前为汇总单位，请在右上角切换至具体厂区查看管网"
            return
        }
        loading = true
        defer { if requestedUnit == activeUnit { loading = false } }
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_DataCenter/visual/datacenterVisual4Biz/getBizInfoAll.do",
                ["unitId": requestedUnit, "tags": "DACCJS,DACCCS", "ng": ""])
            try Task.checkCancellation()
            guard requestedUnit == activeUnit else { return }
            guard let config = Net.objectRows(Net.dict(raw)["result"])?.first else {
                throw APIError.message(Net.message(raw, fallback: "未获取到厂区地图配置"))
            }
            let latText = Net.str(config, "lttd").isEmpty ? Net.str(config, "LTTD") : Net.str(config, "lttd")
            let lonText = Net.str(config, "lgtd").isEmpty ? Net.str(config, "LGTD") : Net.str(config, "lgtd")
            let rawCoordinate = CLLocationCoordinate2D(latitude: Double(latText) ?? .nan,
                                                       longitude: Double(lonText) ?? .nan)
            let hasCoordinate = CLLocationCoordinate2DIsValid(rawCoordinate)
                && (rawCoordinate.latitude != 0 || rawCoordinate.longitude != 0)
            let datum = plantDatum
            let displayCoordinate = hasCoordinate ? datum.toMapDisplay(rawCoordinate) : nil
            let wgsCoordinate = hasCoordinate ? datum.toWGS84(rawCoordinate) : nil
            if locationOnly {
                guard let displayCoordinate, let wgsCoordinate else {
                    throw APIError.message("当前厂区未配置位置坐标")
                }
                let marker = MKPointAnnotation()
                marker.coordinate = displayCoordinate
                marker.title = activePlant
                try Task.checkCancellation()
                guard requestedUnit == activeUnit else { return }
                map = PipelineMapData(
                    rawCenter: rawCoordinate,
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
            async let lineResult: Result<[PipelineMapData.Feature], Error> = {
                do { return .success(try await PipelineMapData.features(line, kind: .line, servicePath: linePath)) }
                catch { return .failure(error) }
            }()
            async let pointResult: Result<[PipelineMapData.Feature], Error> = {
                do { return .success(try await PipelineMapData.features(point, kind: .point, servicePath: pointPath)) }
                catch { return .failure(error) }
            }()
            let (lRes, pRes) = await (lineResult, pointResult)
            try Task.checkCancellation()
            guard requestedUnit == activeUnit else { return }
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
            let refreshedMap = PipelineMapData(
                rawCenter: hasCoordinate ? rawCoordinate : nil,
                displayCenter: displayCoordinate,
                wgsCenter: wgsCoordinate,
                lines: lineFeatures, points: pointFeatures
            )
            map = refreshedMap
            if let prevSelected = selectedFeature {
                selectedFeature = refreshedMap.feature(for: prevSelected.id)
            }
            mapError = nil
            lastLoadedMapUnit = requestedUnit
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && requestedUnit == activeUnit {
                mapError = error.localizedDescription
            }
        }
    }

    private func loadPlans() async {
        let requestedUnit = activeUnit
        let requestedDate = activeDateString
        if app.isAggregateUnit && requestedUnit == app.unit {
            loadingPlans = false
            plans = []
            planID = ""
            records = []
            taskError = nil
            return
        }
        loadingPlans = true
        taskError = nil
        defer { if requestedUnit == activeUnit && requestedDate == activeDateString { loadingPlans = false } }
        do {
            let raw = try await Net.shared.postWithQueryItems(
                "\(patrolRoot)/patrolRecord/getPatrolRecordByDay4Gis.do",
                ["unitId": requestedUnit, "type": "G", "patrolDate": requestedDate, "ng": ""], readOnly: true)
            try Task.checkCancellation()
            guard requestedUnit == activeUnit, requestedDate == activeDateString else { return }
            guard let rows = Net.objectRows(Net.dict(raw)["result"]) else {
                throw APIError.message(Net.message(raw, fallback: "未获取到管网任务"))
            }
            plans = rows.compactMap { row in
                let id = Net.str(row, "id")
                guard !id.isEmpty else { return nil }
                return Shift(id: id, name: Net.str(row, "name"),
                             start: Net.str(row, "startTime"), end: Net.str(row, "endTime"),
                             resultId: "", serverStatus: Net.str(row, "status"), patrolType: "G")
            }
            let preservedID = (!planID.isEmpty && plans.contains(where: { $0.id == planID })) ? planID : nil
            let nextPlanID = preservedID ?? plans.first { $0.phase(at: Date()) == .active }?.id ?? plans.first?.id ?? ""
            lastLoadedPlanKey = "\(requestedUnit)|\(requestedDate)"
            if planID == nextPlanID {
                if !planID.isEmpty {
                    await loadRecords(for: planID, quiet: !records.isEmpty)
                } else {
                    records = []
                }
            } else {
                planID = nextPlanID
                if planID.isEmpty { records = [] }
            }
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && requestedUnit == activeUnit && requestedDate == activeDateString {
                taskError = error.localizedDescription
            }
        }
    }

    private func loadRecords(for id: String, quiet: Bool = false) async {
        if !quiet || records.isEmpty {
            loadingRecords = true
            records = []
        }
        pointError = nil
        defer { if planID == id { loadingRecords = false } }
        do {
            let raw = try await Net.shared.postWithQueryItems(
                "\(patrolRoot)/patrolPoint/getPatrolPointForRecord.do",
                ["patrolRecordId": id], readOnly: true)
            guard let rows = Net.objectRows(Net.dict(raw)["result"]) else {
                throw APIError.message(Net.message(raw, fallback: "未获取到任务巡检点"))
            }
            try Task.checkCancellation()
            guard planID == id else { return }
            var seen: Set<String> = []
            records = rows.compactMap { row in
                let pid = Net.str(row, "patrolPointId")
                guard !pid.isEmpty, seen.insert(pid).inserted else { return nil }
                let st = Net.str(row, "status")
                return PipelineRecord(id: pid, done: st == "已巡检" || st == "3")
            }
            lastLoadedRecordPlanID = id
        } catch {
            if !Task.isCancelled && !(error is CancellationError), planID == id {
                pointError = error.localizedDescription
            }
        }
    }

    private func checkIn(_ item: PipelineRecord) async {
        guard submitting == nil, !item.done,
              let plan = plans.first(where: { $0.id == planID }) else { return }
        if let restriction = plan.checkInRestriction(at: Date()) {
            pointError = restriction
            app.show(restriction)
            return
        }
        guard let coordinates = feature(for: item.id)?.wgsCenter else {
            let msg = "该巡检点在管网图层中没有匹配坐标"
            pointError = msg
            app.show(msg)
            return
        }
        submitting = item.id
        pointError = nil
        defer { submitting = nil }
        do {
            let fix: PatrolLocationFix
            if let live = locationTracker.currentLocation,
               CLLocationCoordinate2DIsValid(live.coordinate),
               live.horizontalAccuracy >= 0, live.horizontalAccuracy <= 25,
               abs(live.timestamp.timeIntervalSinceNow) <= 5,
               (73.66...135.05).contains(live.coordinate.longitude),
               (3.86...53.55).contains(live.coordinate.latitude) {
                fix = PatrolLocationFix(coordinate: live.coordinate, timestamp: live.timestamp)
            } else {
                fix = try await PatrolSubmissionLocation(desiredAccuracy: kCLLocationAccuracyBest, requirePreciseAccuracy: true).read()
            }
            guard planID == plan.id else { return }
            let current = CLLocation(latitude: fix.coordinate.latitude, longitude: fix.coordinate.longitude)
            let target = CLLocation(latitude: coordinates.latitude, longitude: coordinates.longitude)
            let dist = current.distance(from: target)
            guard dist < 80 else {
                throw APIError.message("当前距该点约 \(Int(dist.rounded())) 米，请到 80 米以内再打卡")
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
            if let index = records.firstIndex(where: { $0.id == item.id }) { records[index].done = true }
            Haptics.success()
            app.show("管网点位打卡成功 ✓")
        } catch {
            if planID == plan.id && !Task.isCancelled && !(error is CancellationError) {
                Haptics.error()
                pointError = error.localizedDescription
                app.show(error.localizedDescription)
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
        guard !uploadingPhotos, !batch.isEmpty, !targetPlanID.isEmpty else { return }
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
        for item in result.remaining where existingFailedIDs.insert(item.id).inserted {
            mergedFailed.append(item.compactedForRetryQueue())
        }
        failedUploadPhotos = mergedFailed

        if let error = result.error {
            let msg = result.uploadedDrafts.isEmpty
                ? "照片上传失败：\(error.localizedDescription)"
                : "已上传 \(result.uploadedDrafts.count) 张，剩余 \(mergedFailed.count) 张可点击拍照菜单续传"
            pointError = msg
            app.show(msg)
        } else {
            Haptics.success()
            app.show("已补充 \(result.uploadedDrafts.count) 张现场照片 ✓")
        }
    }

    private func prepareShiftSubmission(for plan: Shift) {
        guard !submittingShift, !plan.isSubmitted else { return }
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
        guard !submittingShift, let plan = currentPlan, !plan.isSubmitted else { return }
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
            let fix = try await PatrolSubmissionLocation().read()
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
            }
            Haptics.success()
            app.show("管网巡检任务提交成功 ✓")
        } catch {
            if planID == plan.id && !Task.isCancelled && !(error is CancellationError) {
                Haptics.error()
                pointError = error.localizedDescription
                app.show(error.localizedDescription)
            }
        }
    }
}

private struct PipelineRecord: Identifiable {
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
    }

    let id = UUID()
    let rawCenter: CLLocationCoordinate2D?
    let displayCenter: CLLocationCoordinate2D?
    let wgsCenter: CLLocationCoordinate2D?
    let lines: [Feature]
    let points: [Feature]
    private let featureLookup: [String: Feature]
    private let featureIDsByKey: [String: [String]]

    init(rawCenter: CLLocationCoordinate2D?,
         displayCenter: CLLocationCoordinate2D?,
         wgsCenter: CLLocationCoordinate2D?,
         lines: [Feature],
         points: [Feature]) {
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

    func feature(for recordID: String) -> Feature? {
        featureLookup[recordID]
    }

    func featureIDs(for recordID: String) -> [String]? {
        featureIDsByKey[recordID]
    }

    private static func centerOf(shapes: [MKShape]) -> CLLocationCoordinate2D? {
        let bounds = shapes.compactMap { ($0 as? MKOverlay)?.boundingMapRect }
            .reduce(MKMapRect.null) { $0.union($1) }
        if !bounds.isNull {
            return MKMapPoint(x: bounds.midX, y: bounds.midY).coordinate
        }
        if let coord = shapes.first?.coordinate,
           CLLocationCoordinate2DIsValid(coord),
           (coord.latitude != 0 || coord.longitude != 0) {
            return coord
        }
        return nil
    }

    private static func convertPolylineToGCJ02(_ line: MKPolyline) -> MKPolyline {
        let count = line.pointCount
        guard count > 0 else { return line }
        let pts = line.points()
        var coords = [CLLocationCoordinate2D]()
        coords.reserveCapacity(count)
        for i in 0..<count {
            coords.append(PatrolLocationFix.wgs84ToGcj02(pts[i].coordinate))
        }
        return MKPolyline(coordinates: &coords, count: coords.count)
    }

    private static func convertPolygonToGCJ02(_ polygon: MKPolygon) -> MKPolygon {
        let count = polygon.pointCount
        let pts = polygon.points()
        var coords = [CLLocationCoordinate2D]()
        coords.reserveCapacity(count)
        for i in 0..<count {
            coords.append(PatrolLocationFix.wgs84ToGcj02(pts[i].coordinate))
        }
        let interiors = polygon.interiorPolygons?.map { convertPolygonToGCJ02($0) }
        return MKPolygon(coordinates: &coords, count: coords.count, interiorPolygons: interiors)
    }

    private static func convertShapeToGCJ02(_ shape: MKShape) -> MKShape {
        if let line = shape as? MKPolyline {
            return convertPolylineToGCJ02(line)
        }
        if let multi = shape as? MKMultiPolyline {
            return MKMultiPolyline(multi.polylines.map { convertPolylineToGCJ02($0) })
        }
        if let marker = shape as? MKPointAnnotation {
            let shifted = MKPointAnnotation()
            shifted.coordinate = PatrolLocationFix.wgs84ToGcj02(marker.coordinate)
            shifted.title = marker.title
            shifted.subtitle = marker.subtitle
            return shifted
        }
        if let polygon = shape as? MKPolygon {
            return convertPolygonToGCJ02(polygon)
        }
        if let multiPolygon = shape as? MKMultiPolygon {
            return MKMultiPolygon(multiPolygon.polygons.map { convertPolygonToGCJ02($0) })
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

    static func features(_ layer: URL?, kind: PipelineEditableAsset.Kind, servicePath: String) async throws -> [Feature] {
        guard let layer, var url = URLComponents(url: layer, resolvingAgainstBaseURL: false) else { return [] }
        url.queryItems = ["where": "1=1", "outFields": "*", "outSR": "4326", "f": "geojson"]
            .map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let request = url.url else { throw APIError.message("管网图层地址无效") }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(from: request)
        } catch {
            throw Net.friendlyNetworkError(error)
        }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw APIError.message("无法读取 ArcGIS 管网图层")
        }
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let arcError = json["error"] as? [String: Any] {
            let msg = Net.str(arcError, "message")
            throw APIError.message(msg.isEmpty ? "ArcGIS 图层服务返回错误" : "图层服务异常：\(msg)")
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
            let safeID = key.isEmpty ? (objectID.isEmpty ? UUID().uuidString : "\(kind.rawValue)-\(objectID)") : key
            let wgsCenter = centerOf(shapes: feature.geometry)
            let gcjShapes = feature.geometry.map { convertShapeToGCJ02($0) }
            let displayCenter = centerOf(shapes: gcjShapes) ?? wgsCenter.map { PatrolLocationFix.wgs84ToGcj02($0) }
            return Feature(
                id: safeID,
                name: name,
                kind: kind,
                shapes: gcjShapes,
                editable: editable,
                wgsCenter: wgsCenter,
                displayCenter: displayCenter
            )
        }
    }
}

// MARK: - 交互式 MapKit 管网地图视图（支持图层切换、选中高亮、点击选管线/管点、蓝点定位）

private final class CasedPolylineRenderer: MKPolylineRenderer {
    var casingColor: UIColor = UIColor.white.withAlphaComponent(0.88)

    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        let baseWidth = MKRoadWidthAtZoomScale(zoomScale)
        let scaledWidth = max(lineWidth / zoomScale, baseWidth * 0.25)
        context.saveGState()
        context.addPath(path)
        context.setStrokeColor(casingColor.cgColor)
        context.setLineWidth(scaledWidth + 2.6 / zoomScale)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.strokePath()
        context.restoreGState()
        super.draw(mapRect, zoomScale: zoomScale, in: context)
    }
}

private final class CasedMultiPolylineRenderer: MKMultiPolylineRenderer {
    var casingColor: UIColor = UIColor.white.withAlphaComponent(0.88)

    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        let baseWidth = MKRoadWidthAtZoomScale(zoomScale)
        let scaledWidth = max(lineWidth / zoomScale, baseWidth * 0.25)
        context.saveGState()
        context.addPath(path)
        context.setStrokeColor(casingColor.cgColor)
        context.setLineWidth(scaledWidth + 2.6 / zoomScale)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.strokePath()
        context.restoreGState()
        super.draw(mapRect, zoomScale: zoomScale, in: context)
    }
}

private struct PipelineMap: UIViewRepresentable {
    let unitID: String
    let data: PipelineMapData
    let completed: Set<String>
    let selectedFeatureID: String?
    let mapType: MKMapType
    let bottomMargin: CGFloat
    let focusCommand: PipelineFocusCommand?
    let onSelectFeature: (PipelineMapData.Feature?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onSelectFeature: onSelectFeature) }

    func makeUIView(context: Context) -> MKMapView {
        let view = MKMapView()
        view.backgroundColor = C.bgUIColor
        view.delegate = context.coordinator
        view.mapType = mapType
        view.showsUserLocation = true
        view.showsScale = false
        view.showsCompass = false
        view.pointOfInterestFilter = .excludingAll
        view.layoutMargins = UIEdgeInsets(top: 12, left: 12, bottom: bottomMargin, right: 12)

        let scale = MKScaleView(mapView: view)
        scale.scaleVisibility = .adaptive
        scale.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scale)

        let compass = MKCompassButton(mapView: view)
        compass.compassVisibility = .adaptive
        compass.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(compass)

        NSLayoutConstraint.activate([
            scale.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            scale.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 66),
            compass.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            compass.topAnchor.constraint(equalTo: scale.bottomAnchor, constant: 8)
        ])

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleMapTap(_:)))
        tap.cancelsTouchesInView = false
        for candidate in ([view] + view.subviews).flatMap({ $0.gestureRecognizers ?? [] }) {
            if let doubleTap = candidate as? UITapGestureRecognizer, doubleTap.numberOfTapsRequired == 2 {
                tap.require(toFail: doubleTap)
            }
        }
        view.addGestureRecognizer(tap)
        context.coordinator.mapView = view
        return view
    }

    static func dismantleUIView(_ uiView: MKMapView, coordinator: Coordinator) {
        uiView.delegate = nil
        coordinator.mapView = nil
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onSelectFeature = onSelectFeature
        if map.mapType != mapType {
            map.mapType = mapType
        }
        let targetMargins = UIEdgeInsets(top: 12, left: 12, bottom: bottomMargin, right: 12)
        if map.layoutMargins != targetMargins {
            map.layoutMargins = targetMargins
        }

        let initial = coordinator.lastID != data.id
        if initial {
            let shouldFitCamera = coordinator.fittedUnitID != unitID
            coordinator.lastID = data.id
            coordinator.fittedUnitID = unitID
            coordinator.completed = completed
            coordinator.selectedFeatureID = selectedFeatureID
            coordinator.useLargePinMarkers = data.lines.isEmpty && data.points.count <= 3
            coordinator.completedOverlays = []
            coordinator.selectedOverlays = []
            coordinator.overlayFeatures = []
            coordinator.overlaysByFeatureID = [:]
            coordinator.annotationsByFeatureID = [:]
            coordinator.annotationToFeature = [:]
            map.removeOverlays(map.overlays)
            map.removeAnnotations(map.annotations.filter { !($0 is MKUserLocation) })

            var batchOverlays: [MKOverlay] = []
            var batchAnnotations: [MKPointAnnotation] = []
            batchOverlays.reserveCapacity(data.lines.count)
            batchAnnotations.reserveCapacity(data.points.count)
            for feature in data.lines + data.points {
                let isDone = completed.contains(feature.id)
                let isSelected = feature.id == selectedFeatureID
                for shape in feature.shapes {
                    if let overlay = shape as? MKOverlay {
                        if isDone { coordinator.completedOverlays.insert(ObjectIdentifier(overlay)) }
                        if isSelected { coordinator.selectedOverlays.insert(ObjectIdentifier(overlay)) }
                        coordinator.overlayFeatures.append((overlay, feature))
                        coordinator.overlaysByFeatureID[feature.id, default: []].append(overlay)
                        batchOverlays.append(overlay)
                    } else if let marker = shape as? MKPointAnnotation {
                        marker.title = feature.name.isEmpty ? feature.id : feature.name
                        coordinator.annotationToFeature[ObjectIdentifier(marker)] = feature
                        coordinator.annotationsByFeatureID[feature.id, default: []].append(marker)
                        batchAnnotations.append(marker)
                    }
                }
            }
            if !batchOverlays.isEmpty { map.addOverlays(batchOverlays, level: .aboveRoads) }
            if !batchAnnotations.isEmpty { map.addAnnotations(batchAnnotations) }
            if shouldFitCamera {
                coordinator.fitAll(in: map, data: data, animated: false)
            }
        } else if coordinator.completed != completed || coordinator.selectedFeatureID != selectedFeatureID {
            var changedIDs = coordinator.completed.symmetricDifference(completed)
            if let oldSel = coordinator.selectedFeatureID { changedIDs.insert(oldSel) }
            if let newSel = selectedFeatureID { changedIDs.insert(newSel) }

            coordinator.completed = completed
            coordinator.selectedFeatureID = selectedFeatureID
            coordinator.useLargePinMarkers = data.lines.isEmpty && data.points.count <= 3

            var overlaysToRefresh: [MKOverlay] = []
            var selectedOverlaysToPromote: [MKOverlay] = []
            for fid in changedIDs {
                let isDone = completed.contains(fid)
                let isSelected = fid == selectedFeatureID
                for overlay in coordinator.overlaysByFeatureID[fid] ?? [] {
                    let oid = ObjectIdentifier(overlay)
                    if isDone { coordinator.completedOverlays.insert(oid) } else { coordinator.completedOverlays.remove(oid) }
                    if isSelected {
                        coordinator.selectedOverlays.insert(oid)
                        selectedOverlaysToPromote.append(overlay)
                    } else {
                        coordinator.selectedOverlays.remove(oid)
                    }
                    overlaysToRefresh.append(overlay)
                }
            }
            if !overlaysToRefresh.isEmpty {
                let promotedSet = Set(selectedOverlaysToPromote.map { ObjectIdentifier($0) })
                var fallbackReadd: [MKOverlay] = []
                for overlay in overlaysToRefresh where !promotedSet.contains(ObjectIdentifier(overlay)) {
                    let oid = ObjectIdentifier(overlay)
                    let isDone = coordinator.completedOverlays.contains(oid)
                    let color: UIColor = isDone ? .systemGreen : .systemBlue
                    if let pathRenderer = map.renderer(for: overlay) as? MKOverlayPathRenderer {
                        pathRenderer.strokeColor = color
                        pathRenderer.lineWidth = 4
                        pathRenderer.lineDashPattern = isDone ? nil : [8, 5]
                        if overlay is MKPolygon || overlay is MKMultiPolygon {
                            pathRenderer.fillColor = color.withAlphaComponent(0.16)
                        }
                        pathRenderer.setNeedsDisplay()
                    } else {
                        fallbackReadd.append(overlay)
                    }
                }
                if !fallbackReadd.isEmpty {
                    map.removeOverlays(fallbackReadd)
                    map.addOverlays(fallbackReadd, level: .aboveRoads)
                }
                if !selectedOverlaysToPromote.isEmpty {
                    // Promote selected overlay on top so it never sits buried under adjacent pipes
                    map.removeOverlays(selectedOverlaysToPromote)
                    map.addOverlays(selectedOverlaysToPromote, level: .aboveLabels)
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
                        coordinator.styleNodeView(view, color: color, selected: isSelected, done: isDone, traits: map.traitCollection)
                    }
                }
            }
        }

        if let focusCommand, coordinator.lastFocusID != focusCommand.id {
            coordinator.lastFocusID = focusCommand.id
            if focusCommand.fitAll {
                coordinator.fitAll(in: map, data: data, animated: true)
            } else if focusCommand.focusUser {
                let userCoord = map.userLocation.location?.coordinate
                let validUser = userCoord.flatMap {
                    CLLocationCoordinate2DIsValid($0) && ($0.latitude != 0 || $0.longitude != 0) ? $0 : nil
                }
                if let coord = validUser ?? focusCommand.coordinate {
                    let region = MKCoordinateRegion(
                        center: coord,
                        latitudinalMeters: max(120, focusCommand.spanMeters),
                        longitudinalMeters: max(120, focusCommand.spanMeters)
                    )
                    map.setRegion(region, animated: true)
                }
            } else if let coord = focusCommand.coordinate {
                let region = MKCoordinateRegion(
                    center: coord,
                    latitudinalMeters: max(120, focusCommand.spanMeters),
                    longitudinalMeters: max(120, focusCommand.spanMeters)
                )
                map.setRegion(region, animated: true)
            }
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        weak var mapView: MKMapView?
        var onSelectFeature: (PipelineMapData.Feature?) -> Void
        var lastID: UUID?
        var fittedUnitID: String?
        var lastFocusID: UUID?
        var completed: Set<String> = []
        var selectedFeatureID: String?
        var useLargePinMarkers = false
        var completedOverlays: Set<ObjectIdentifier> = []
        var selectedOverlays: Set<ObjectIdentifier> = []
        var overlayFeatures: [(MKOverlay, PipelineMapData.Feature)] = []
        var overlaysByFeatureID: [String: [MKOverlay]] = [:]
        var annotationsByFeatureID: [String: [MKPointAnnotation]] = [:]
        var annotationToFeature: [ObjectIdentifier: PipelineMapData.Feature] = [:]

        init(onSelectFeature: @escaping (PipelineMapData.Feature?) -> Void) {
            self.onSelectFeature = onSelectFeature
        }

        func fitAll(in map: MKMapView, data: PipelineMapData, animated: Bool) {
            let nonUserAnnotations = map.annotations.filter { !($0 is MKUserLocation) }
            if map.overlays.isEmpty, nonUserAnnotations.count == 1, let only = nonUserAnnotations.first {
                map.setRegion(
                    MKCoordinateRegion(center: only.coordinate, latitudinalMeters: 900, longitudinalMeters: 900),
                    animated: animated
                )
                return
            }
            var bounds = map.overlays.map(\.boundingMapRect).reduce(MKMapRect.null) { $0.union($1) }
            if bounds.isNull || bounds.isEmpty {
                for ann in nonUserAnnotations {
                    let pt = MKMapPoint(ann.coordinate)
                    let rect = MKMapRect(x: pt.x - 100, y: pt.y - 100, width: 200, height: 200)
                    bounds = bounds.isNull ? rect : bounds.union(rect)
                }
            }
            if !bounds.isNull && !bounds.isEmpty {
                map.setVisibleMapRect(bounds, edgePadding: UIEdgeInsets(top: 72, left: 36, bottom: 260, right: 56),
                                      animated: animated)
            } else if let center = data.displayCenter {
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
            if let line = overlay as? MKPolyline {
                let renderer = CasedPolylineRenderer(polyline: line)
                renderer.strokeColor = color
                renderer.lineWidth = width
                renderer.lineCap = .round
                renderer.lineDashPattern = dash
                return renderer
            }
            if let lines = overlay as? MKMultiPolyline {
                let renderer = CasedMultiPolylineRenderer(multiPolyline: lines)
                renderer.strokeColor = color
                renderer.lineWidth = width
                renderer.lineCap = .round
                renderer.lineDashPattern = dash
                return renderer
            }
            if let polygon = overlay as? MKPolygon {
                let renderer = MKPolygonRenderer(polygon: polygon)
                renderer.strokeColor = color
                renderer.fillColor = color.withAlphaComponent(isSelected ? 0.28 : 0.16)
                renderer.lineWidth = max(2, width - 2)
                return renderer
            }
            if let multiPolygon = overlay as? MKMultiPolygon {
                let renderer = MKMultiPolygonRenderer(multiPolygon: multiPolygon)
                renderer.strokeColor = color
                renderer.fillColor = color.withAlphaComponent(isSelected ? 0.28 : 0.16)
                renderer.lineWidth = max(2, width - 2)
                return renderer
            }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if annotation is MKUserLocation { return nil }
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
            dotCache[key] = img
            return img
        }

        func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
            guard let marker = view.annotation as? MKPointAnnotation,
                  let feature = annotationToFeature[ObjectIdentifier(marker)] else { return }
            mapView.deselectAnnotation(marker, animated: false)
            onSelectFeature(feature)
        }

        @objc func handleMapTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, let mapView else { return }
            let tapPoint = recognizer.location(in: mapView)
            // Select nearest visible annotation directly within generous 18pt radius (eliminates 8pt tap dead-zone moat).
            var bestNodeFeature: PipelineMapData.Feature?
            var bestNodeDist: CGFloat = 18
            for item in mapView.annotations(in: mapView.visibleMapRect) {
                guard let marker = item as? MKPointAnnotation,
                      let annView = mapView.view(for: marker),
                      !annView.isHidden, annView.alpha > 0.05 else { continue }
                let center = annView.convert(CGPoint(x: annView.bounds.midX, y: annView.bounds.midY), to: mapView)
                let dist = hypot(tapPoint.x - center.x, tapPoint.y - center.y)
                if dist < bestNodeDist, let feature = annotationToFeature[ObjectIdentifier(marker)] {
                    bestNodeDist = dist
                    bestNodeFeature = feature
                }
            }
            if let bestNodeFeature {
                onSelectFeature(bestNodeFeature)
                return
            }
            let tapCoord = mapView.convert(tapPoint, toCoordinateFrom: mapView)
            let offsetCoord = mapView.convert(CGPoint(x: tapPoint.x + 28, y: tapPoint.y), toCoordinateFrom: mapView)
            let tapMP = MKMapPoint(tapCoord)
            let ptRadius = max(abs(MKMapPoint(offsetCoord).x - tapMP.x), 50)
            let tapRect = MKMapRect(x: tapMP.x - ptRadius, y: tapMP.y - ptRadius, width: ptRadius * 2, height: ptRadius * 2)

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
            return .greatestFiniteMagnitude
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
