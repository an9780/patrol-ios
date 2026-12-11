import SwiftUI

// MARK: - 视觉王炸 #3：掌上战情指挥大屏（自动适配普通单厂中控 & 高权限多厂区态势雷达）

struct CommandCenterScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @StateObject private var plantStore = DigitalPlantStore()
    @StateObject private var voice = AIVoiceEngine()

    struct AggregatePlantRow: Identifiable {
        let id: String
        let name: String
        let flow: String
        let loadRate: Double
        let loadRateText: String
        let yesterdayFlow: String
    }

    @State private var aggregatePlants: [AggregatePlantRow] = []
    @State private var aggregateTotalFlow = "—"
    @State private var aggregateYesterday = "—"
    @State private var aggregateMonth = "—"
    @State private var loadingAggregate = false
    @State private var cameras: [GenericRow] = []
    @State private var aiContext: AICopilotContext? = nil
    @State private var openingCameraID: String? = nil

    private static let dayFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(hex: 0x050B18), Color(hex: 0x0A152E), Color(hex: 0x040914)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            GeometryReader { outerGeo in
                VStack(spacing: 8) {
                    cockpitTopBar(availableWidth: outerGeo.size.width)

                    if app.isAggregateUnit {
                        multiPlantCockpitBody
                    } else {
                        singlePlantCockpitBody
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
        }
        .preferredColorScheme(.dark)
        .statusBar(hidden: true)
        .onAppear {
            AppOrientationDelegate.setOrientation(.landscape, rotateTo: .landscapeRight)
        }
        .onDisappear {
            plantStore.stopTimeLapse()
            voice.stopSpeaking()
            AppOrientationDelegate.setOrientation(.portrait, rotateTo: .portrait)
        }
        .task(id: [app.unit, String(app.isAggregateUnit)]) {
            if app.isAggregateUnit {
                await loadAggregateCockpit()
            } else {
                async let p: Void = plantStore.load(unit: app.unit)
                async let c: Void = loadPlantCameras()
                _ = await (p, c)
            }
        }
        .sheet(item: $aiContext) { ctx in
            AICopilotSheet(context: ctx)
        }
    }

    // MARK: - 顶栏（自适应 667pt iPhone SE 横屏至 Pro Max，零整页每秒重绘）

    private func cockpitTopBar(availableWidth: CGFloat) -> some View {
        let compactBar = availableWidth < 740
        return HStack(spacing: compactBar ? 6 : 10) {
            HStack(spacing: 5) {
                Image(systemName: app.isAggregateUnit ? "globe.asia.australia.fill" : "waveform.path.ecg")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(Color(hex: 0x38BDF8))
                Text(app.isAggregateUnit
                     ? (compactBar ? "\(app.unitName) · 战情雷达" : "\(app.unitName) · 战情指挥雷达")
                     : (compactBar ? "\(app.unitName) · 中控大屏" : "\(app.unitName) · 掌上中控大屏"))
                    .font(.system(size: compactBar ? 13.5 : 15.5, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }

            if !app.isAggregateUnit {
                HStack(spacing: 4) {
                    Circle()
                        .fill(plantStore.currentEffluentHealthy ? Color(hex: 0x34D399) : Color(hex: 0xF87171))
                        .frame(width: 7, height: 7)
                    Text(plantStore.currentEffluentHealthy ? (compactBar ? "达标" : "GB 18918 达标") : "异常告警")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(plantStore.currentEffluentHealthy ? Color(hex: 0x6EE7B7) : Color(hex: 0xFCA5A5))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(Color.white.opacity(0.08), in: Capsule())
            } else if !aggregatePlants.isEmpty {
                Text(compactBar ? "\(aggregatePlants.count)厂 · \(aggregateTotalFlow)" : "管辖 \(aggregatePlants.count) 厂 · 实时 \(aggregateTotalFlow) m³/h")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(Color(hex: 0x7DD3FC))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color(hex: 0x38BDF8).opacity(0.15), in: Capsule())
            }

            Spacer(minLength: 4)

            if !compactBar {
                CockpitClockLabel()
            }

            if !app.isAggregateUnit {
                Button {
                    Haptics.light()
                    Task { await plantStore.toggleTimeLapse(unit: app.unit) }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: plantStore.replayActive ? "stop.circle.fill" : "clock.arrow.2.circlepath")
                            .font(.caption.weight(.bold))
                        Text(plantStore.replayActive ? (compactBar ? "停止" : "退出回放") : (compactBar ? "回放" : "24h回放"))
                            .font(.caption.weight(.semibold))
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .foregroundStyle(plantStore.replayActive ? .black : .white)
                    .padding(.horizontal, compactBar ? 8 : 10)
                    .padding(.vertical, 6)
                    .background(
                        plantStore.replayActive ? Color(hex: 0xFBBF24) : Color.white.opacity(0.12),
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
            }

            Button {
                Haptics.selection()
                if voice.isSpeaking {
                    voice.stopSpeaking()
                } else {
                    openCockpitAI()
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: voice.isSpeaking ? "stop.fill" : "sparkles")
                        .font(.caption.weight(.bold))
                    Text(voice.isSpeaking ? "停播" : (compactBar ? "AI简报" : (app.isAggregateUnit ? "AI 风险点名" : "AI 战情简报")))
                        .font(.caption.weight(.semibold))
                        .fixedSize(horizontal: true, vertical: false)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, compactBar ? 8 : 10)
                .padding(.vertical, 6)
                .background(Color(hex: 0x4F46E5), in: Capsule())
            }
            .buttonStyle(.plain)

            Button {
                Haptics.selection()
                dismiss()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                    Text("退出")
                        .font(.caption.weight(.semibold))
                        .fixedSize(horizontal: true, vertical: false)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, compactBar ? 8 : 10)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.14), in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, compactBar ? 8 : 10)
        .padding(.vertical, 6)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.10), lineWidth: 0.6))
    }

    // MARK: - 普通单厂横屏中控大屏

    private var singlePlantCockpitBody: some View {
        GeometryReader { geo in
            let rightW = min(305, max(230, floor(geo.size.width * 0.42)))
            HStack(spacing: 10) {
                // 左侧：活体数字水厂实时工艺流
                VStack(spacing: 4) {
                    HStack {
                        Text(plantStore.replayActive ? "24小时工艺演化回放" : "全工艺链实时数字孪生")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color(hex: 0x7DD3FC))
                        Spacer()
                        if plantStore.replayActive {
                            Button {
                                plantStore.toggleReplayPlayPause()
                            } label: {
                                Image(systemName: plantStore.replayPlaying ? "pause.fill" : "play.fill")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(.black)
                                    .padding(5)
                                    .background(Color(hex: 0xFBBF24), in: Circle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.top, 8)

                    DigitalPlantFlowCanvas(store: plantStore, compact: true) { _ in
                        openCockpitAI()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color(hex: 0x38BDF8).opacity(0.22), lineWidth: 0.7))

                // 右侧：核心出水遥测 + 快速画中画摄像头 + 告警滚动栏
                VStack(spacing: 8) {
                    effluentTelemetryPanel
                    cameraAndAlarmsPanel
                }
                .frame(width: rightW)
            }
        }
    }

    private var effluentTelemetryPanel: some View {
        let keyMetrics = extractKeyCockpitMetrics()
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("核心出水 & 水量遥测", systemImage: "speedometer")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color(hex: 0x34D399))
                Spacer()
                Text("实时")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.55))
            }
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
                ForEach(keyMetrics.prefix(6)) { m in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(m.name)
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.68))
                            .lineLimit(1)
                        Text(m.valueText.isEmpty ? "—" : PlantReadingValue.displayValue(m.valueText))
                            .font(.system(size: 13.5, weight: .bold).monospacedDigit())
                            .foregroundStyle(m.isExceeded ? Color(hex: 0xFCA5A5) : .white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        (m.isExceeded ? Color.red.opacity(0.22) : Color.white.opacity(0.06)),
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(m.isExceeded ? Color(hex: 0xF87171).opacity(0.6) : Color.white.opacity(0.08), lineWidth: 0.6)
                    )
                }
            }
        }
        .padding(9)
        .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.white.opacity(0.10), lineWidth: 0.6))
    }

    private var cameraAndAlarmsPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !cameras.isEmpty {
                HStack {
                    Label("一键开启悬浮监控画中画", systemImage: "pip.enter")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color(hex: 0x7DD3FC))
                    Spacer()
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(cameras.prefix(8)) { cam in
                            let camID = Net.str(cam.raw, "cameraIndexCode")
                            let camName = Net.str(cam.raw, "cameraName").isEmpty ? cam.title : Net.str(cam.raw, "cameraName")
                            Button {
                                Haptics.selection()
                                Task { await launchCameraInPIP(cam) }
                            } label: {
                                HStack(spacing: 4) {
                                    if openingCameraID == camID {
                                        ProgressView().tint(.white).scaleEffect(0.65)
                                    } else {
                                        Image(systemName: "video.fill").font(.system(size: 10))
                                    }
                                    Text(camName)
                                        .font(.system(size: 11, weight: .medium))
                                        .lineLimit(1)
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(Color(hex: 0x0EA5E9).opacity(0.24), in: Capsule())
                                .overlay(Capsule().strokeBorder(Color(hex: 0x38BDF8).opacity(0.45), lineWidth: 0.6))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            Divider().overlay(Color.white.opacity(0.10))

            HStack {
                Label("近24h 实时告警动态", systemImage: "bell.badge.fill")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color(hex: 0xFBBF24))
                Spacer()
                Text("\(plantStore.activeAlarms.count) 条")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.6))
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 5) {
                    if plantStore.activeAlarms.isEmpty {
                        Text("近 24 小时暂无报警记录，全厂运行平稳。")
                            .font(.caption2)
                            .foregroundStyle(Color(hex: 0x6EE7B7))
                    } else {
                        ForEach(plantStore.activeAlarms.prefix(6).indices, id: \.self) { idx in
                            let row = plantStore.activeAlarms[idx]
                            let desc = Net.str(row, "describe").isEmpty ? Net.str(row, "content") : Net.str(row, "describe")
                            let status = Net.str(row, "status")
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(status == "0" ? Color(hex: 0xF87171) : Color(hex: 0x34D399))
                                    .frame(width: 6, height: 6)
                                Text(desc)
                                    .font(.caption2)
                                    .foregroundStyle(.white.opacity(0.88))
                                    .lineLimit(1)
                                Spacer()
                                Text(String(AlarmStore.displayTime(row).dropFirst(11).prefix(5)))
                                    .font(.system(size: 9.5).monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.5))
                            }
                        }
                    }
                }
            }
        }
        .padding(9)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.white.opacity(0.10), lineWidth: 0.6))
    }

    // MARK: - 高权限多厂区态势雷达大屏

    private var multiPlantCockpitBody: some View {
        let overloadCount = aggregatePlants.filter { $0.loadRate > 100 }.count
        let highLoadCount = aggregatePlants.filter { $0.loadRate >= 90 && $0.loadRate <= 100 }.count
        let normalCount = max(0, aggregatePlants.count - overloadCount - highLoadCount)

        return GeometryReader { geo in
            let rightW = min(305, max(230, floor(geo.size.width * 0.42)))
            HStack(spacing: 10) {
                // 左侧：多厂区暗夜态势雷达 + 汇总 KPI
                VStack(spacing: 10) {
                    HStack(spacing: 8) {
                        cockpitKPI(title: "总实时流量", value: aggregateTotalFlow, unit: "m³/h", color: Color(hex: 0x38BDF8))
                        cockpitKPI(title: "昨日总处理", value: aggregateYesterday, unit: "万吨", color: Color(hex: 0x34D399))
                        cockpitKPI(title: "本月累计", value: aggregateMonth, unit: "万吨", color: Color(hex: 0xA78BFA))
                    }

                    ZStack {
                        RadarSweepBackdrop()
                        VStack(spacing: 10) {
                            HStack(spacing: 12) {
                                radarPill(label: "运行正常", count: normalCount, color: Color(hex: 0x34D399))
                                radarPill(label: "高负荷", count: highLoadCount, color: Color(hex: 0xFBBF24))
                                radarPill(label: "超负荷", count: overloadCount, color: Color(hex: 0xF87171))
                            }
                            Text("点击右侧任意厂区，可立即切入该厂单厂数字孪生大屏")
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.65))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .padding(.horizontal, 8)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color(hex: 0x38BDF8).opacity(0.22), lineWidth: 0.7))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                // 右侧：厂区负荷率实时排行榜
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label("下属厂区负荷实时排行", systemImage: "chart.bar.xaxis")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color(hex: 0x7DD3FC))
                        Spacer()
                        if loadingAggregate { ProgressView().tint(.white).scaleEffect(0.7) }
                    }
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(aggregatePlants.sorted { $0.loadRate > $1.loadRate }) { p in
                                let color: Color = p.loadRate > 100 ? Color(hex: 0xF87171) : (p.loadRate >= 90 ? Color(hex: 0xFBBF24) : Color(hex: 0x34D399))
                                Button {
                                    if !p.id.isEmpty && app.orgUnits.contains(where: { $0.id == p.id }) {
                                        Haptics.selection()
                                        app.unit = p.id
                                    }
                                } label: {
                                    HStack(spacing: 8) {
                                        Circle().fill(color).frame(width: 7, height: 7)
                                        Text(p.name)
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.white)
                                            .lineLimit(1)
                                        Spacer()
                                        Text("\(p.flow) m³/h")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.white.opacity(0.72))
                                            .lineLimit(1)
                                        Text(p.loadRateText == "—" ? "—" : "\(p.loadRateText)%")
                                            .font(.caption.weight(.bold).monospacedDigit())
                                            .foregroundStyle(color)
                                            .frame(width: 48, alignment: .trailing)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 8)
                                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(10)
                .frame(width: rightW)
                .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.white.opacity(0.10), lineWidth: 0.6))
            }
        }
    }

    private func cockpitKPI(title: String, value: String, unit: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.white.opacity(0.68))
            Text(value)
                .font(.system(size: 18, weight: .bold).monospacedDigit())
                .foregroundStyle(color)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(unit).font(.system(size: 9.5)).foregroundStyle(.white.opacity(0.55))
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(color.opacity(0.28), lineWidth: 0.7))
    }

    private func radarPill(label: String, count: Int, color: Color) -> some View {
        VStack(spacing: 2) {
            Text("\(count)")
                .font(.system(size: 24, weight: .bold).monospacedDigit())
                .foregroundStyle(color)
            Text(label)
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.78))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(color.opacity(0.45), lineWidth: 0.8))
    }

    private func extractKeyCockpitMetrics() -> [DigitalPlantMetric] {
        let all = plantStore.stages.flatMap(\.metrics).filter { !$0.digital && !$0.valueText.isEmpty }
        let priority = ["出水cod", "出水氨氮", "出水总磷", "出水tp", "出水总氮", "出水tn", "出水ph", "瞬时流量", "溶解氧"]
        var picked: [DigitalPlantMetric] = []
        var seen = Set<String>()
        for kw in priority {
            if let hit = all.first(where: { $0.name.lowercased().contains(kw) && seen.insert($0.id).inserted }) {
                picked.append(hit)
            }
        }
        for m in all where picked.count < 6 && seen.insert(m.id).inserted {
            picked.append(m)
        }
        return picked
    }

    private func loadPlantCameras() async {
        guard !app.unit.isEmpty else { return }
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_Visual/work/camera/getStatusList.do",
                ["unitId": app.unit, "page": "1", "rows": "30", "sort": "unit_id", "order": "asc", "search_name": ""]
            )
            let root = Net.dict(raw)
            let rows = Net.objectRows(root["rows"] ?? Net.dict(root["result"])["rows"] ?? root["result"] ?? raw) ?? []
            let mapped = rows.enumerated().map { GenericRow.from($0.element, index: $0.offset) }
            let online = mapped.filter { !Self.isCameraOffline($0) }
            let offline = mapped.filter { Self.isCameraOffline($0) }
            cameras = online + offline
        } catch {
            cameras = []
        }
    }

    private static func isCameraOffline(_ camera: GenericRow) -> Bool {
        for key in ["online", "isOnline", "cameraStatus", "status", "onlineStatus", "state"] {
            let val = Net.str(camera.raw, key).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if val.isEmpty { continue }
            if ["0", "false", "offline", "离线", "断开"].contains(val) { return true }
            if ["1", "true", "online", "在线", "正常"].contains(val) { return false }
        }
        return false
    }

    private func launchCameraInPIP(_ cam: GenericRow) async {
        let camID = Net.str(cam.raw, "cameraIndexCode")
        let camName = Net.str(cam.raw, "cameraName").isEmpty ? cam.title : Net.str(cam.raw, "cameraName")
        guard !camID.isEmpty, openingCameraID == nil else { return }
        openingCameraID = camID
        defer { openingCameraID = nil }
        let fallback = CameraStreamAddress.parse(Net.str(cam.raw, "url"))
        do {
            let resp = try await Net.shared.queryJSON(
                "SIPAIIS_Visual/work/camera/getCameraPreview.do",
                ["indexCode": camID, "type": "hikvision", "previewType": "rtsp"]
            )
            let url = try CameraStreamAddress.fromResponse(resp, liveFallback: fallback)
            guard CameraStreamAddress.isRTSP(url) else { return }
            FloatingCameraPIPManager.shared.present(
                cameraID: camID,
                cameraName: camName,
                plantName: app.unitName,
                unitId: app.unit,
                url: url
            )
            dismiss()
        } catch {
            app.show("摄像头取流失败：\(error.localizedDescription)")
        }
    }

    private func loadAggregateCockpit() async {
        loadingAggregate = true
        defer { loadingAggregate = false }
        let now = Date()
        let todayStr = Self.dayFmt.string(from: now)
        let monthStart = String(todayStr.prefix(8)) + "01"
        let endStr = Self.dayFmt.string(from: now.addingTimeInterval(20 * 86_400))
        do {
            async let monRaw = Net.shared.getQuery("SIPAIIS_DataCenter/zone/monitorInfo4Visual.do", ["unitId": app.unit])
            async let runRaw = try? Net.shared.getQuery(
                "SIPAIIS_DataCenter/zone/runInfo4Visual.do",
                ["unitId": app.unit, "stdt": monthStart, "eddt": endStr]
            )
            let mRes = try await monRaw
            let rRes = await runRaw

            let root = Net.dict(mRes)
            let packed = root["result"] ?? root["data"] ?? mRes
            let rows = Net.objectRows(packed) ?? []
            aggregatePlants = rows.enumerated().map { idx, row in
                let id = Net.str(row, "id").isEmpty ? Net.str(row, "unitId") : Net.str(row, "id")
                let name = Net.str(row, "name")
                let flow = PlantReadingValue.clean(Net.str(row, "flow"))
                let rateRaw = PlantReadingValue.clean(Net.str(row, "rate")).replacingOccurrences(of: "%", with: "")
                let rateVal = Double(rateRaw) ?? 0
                return AggregatePlantRow(
                    id: id.isEmpty ? "agg-\(idx)" : id,
                    name: name.isEmpty ? "厂区 \(idx + 1)" : name,
                    flow: flow.isEmpty ? "—" : PlantReadingValue.displayValue(flow),
                    loadRate: rateVal,
                    loadRateText: rateRaw.isEmpty ? "—" : PlantReadingValue.displayValue(rateRaw),
                    yesterdayFlow: PlantReadingValue.clean(Net.str(row, "yesterdayFlow"))
                )
            }
            if let rRes {
                let rDict = Net.dict(Net.dict(rRes)["result"] ?? rRes)
                let cur = PlantReadingValue.clean(Net.str(rDict, "instantaneousFlow"))
                let yest = PlantReadingValue.clean(Net.str(rDict, "yesterdayFlow"))
                let mon = PlantReadingValue.clean(Net.str(rDict, "monFlow"))
                if !cur.isEmpty { aggregateTotalFlow = PlantReadingValue.displayValue(cur) }
                if let y = Double(yest) { aggregateYesterday = String(format: "%.2f", y / 10_000.0) }
                if let m = Double(mon) { aggregateMonth = String(format: "%.2f", m / 10_000.0) }
            }
        } catch {
            aggregatePlants = []
        }
    }

    private func openCockpitAI() {
        if app.isAggregateUnit {
            let lines = aggregatePlants.sorted { $0.loadRate > $1.loadRate }.prefix(15).map {
                "\($0.name)：实时流量 \($0.flow) m³/h，负荷率 \($0.loadRateText)%"
            }.joined(separator: "\n")
            aiContext = AICopilotContext(
                unitId: app.unit,
                plantName: app.unitName,
                sceneTitle: "战情大屏 · 多厂区风险点名榜",
                structuredData: "管辖单位：\(app.unitName)（共 \(aggregatePlants.count) 厂，总实时流量 \(aggregateTotalFlow) m³/h）\n\(lines)",
                quickActions: [
                    AIQuickAction(title: "多厂区风险 Top3 点名榜", icon: "flame.fill", prompt: "请按超负荷、高负荷与异常波动风险从高到低点名 Top 3 重点关注厂区，给出今日巡查与调度指令。"),
                    AIQuickAction(title: "60秒领导语音汇报", icon: "speaker.wave.2.fill", prompt: "请用干练汇报口吻生成一段约150字的《片区运行战情语音简报》，重点报总水量、高负荷厂区和今日管控要点。", autoSpeak: true)
                ],
                autoRunActionIndex: 0
            )
        } else {
            let health = AIOfflineRuleAnalyzer.analyzePlantReadings(plantName: app.unitName, readings: plantStore.allReadings)
            aiContext = AICopilotContext(
                unitId: app.unit,
                plantName: app.unitName,
                sceneTitle: "中控大屏 · AI 战情简报",
                structuredData: health.structuredSummary,
                quickActions: [
                    AIQuickAction(title: "60秒语音厂情早报", icon: "speaker.wave.2.fill", prompt: "请用播音主持风格生成约150字的《今日厂情早报》，包含核心进出水指标、国标达标余量与本班最该盯紧的一件事。", autoSpeak: true),
                    AIQuickAction(title: "全厂运行深度体检", icon: "stethoscope", prompt: "请做一次全面工艺运行体检并输出微信群交接班快报。")
                ],
                autoRunActionIndex: 0
            )
        }
    }
}

private struct CockpitClockLabel: View {
    private static let clockFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { context in
            Text(Self.clockFmt.string(from: context.date))
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.white.opacity(0.76))
                .fixedSize(horizontal: true, vertical: false)
        }
    }
}

private struct RadarSweepBackdrop: View {
    @State private var spinning = false

    var body: some View {
        GeometryReader { geo in
            let d = min(geo.size.width, geo.size.height) * 0.82
            ZStack {
                ForEach([0.35, 0.65, 1.0], id: \.self) { scale in
                    Circle()
                        .stroke(Color(hex: 0x38BDF8).opacity(0.16), lineWidth: 0.8)
                        .frame(width: d * scale, height: d * scale)
                }
                AngularGradient(
                    gradient: Gradient(colors: [Color(hex: 0x38BDF8).opacity(0.28), Color.clear, Color.clear]),
                    center: .center
                )
                .frame(width: d, height: d)
                .clipShape(Circle())
                .rotationEffect(.degrees(spinning ? 360 : 0))
                .onAppear {
                    withAnimation(.linear(duration: 6.0).repeatForever(autoreverses: false)) {
                        spinning = true
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .allowsHitTesting(false)
    }
}
