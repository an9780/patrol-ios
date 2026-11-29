import SwiftUI

// MARK: - 主页

@MainActor
final class HomeStore: ObservableObject {
    @Published var loadError: String?
    @Published var total = 0
    @Published var unsubmitted = 0
    @Published var submitted = 0
    @Published var currentTask = ""
    @Published var duration = ""

    func load(unit: String, date: String) async {
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_Patrol/timeEfficiency/patrolRecord/getPatrolRecord4APP.do",
                ["unitId": unit, "userid": Net.shared.userid, "type": "P",
                 "patrolDate": date, "page": "1", "rows": "100"])
            try Task.checkCancellation()
            guard let tasks = Net.dict(raw)["content1"], !(tasks is NSNull) else {
                throw APIError.message("服务未返回今日任务")
            }
            let arr = Net.array(tasks)
            total = arr.count
            var done = 0
            for t in arr {
                let st = Net.str(t, "status")
                if st == "3" || st == "4" { done += 1 }
            }
            submitted = done
            unsubmitted = max(0, total - done)
            loadError = nil
            currentTask = ""
            duration = ""
            let clock = DateFormatter()
            clock.locale = Locale(identifier: "en_US_POSIX")
            clock.timeZone = TimeZone(identifier: "Asia/Shanghai")
            clock.dateFormat = "yyyy-MM-dd HH:mm"
            let now = clock.string(from: Date())
            if let cur = arr.first(where: {
                let start = Net.str($0, "startTime").replacingOccurrences(of: "T", with: " ")
                let end = Net.str($0, "endTime").replacingOccurrences(of: "T", with: " ")
                return start.count >= 16 && end.count >= 16
                    && String(start.prefix(16)) <= now && now < String(end.prefix(16))
            }) {
                currentTask = Net.str(cur, "name")
                let s = Net.str(cur, "startTime")
                let e = Net.str(cur, "endTime")
                if s.count >= 16 && e.count >= 16 {
                    duration = String(s.dropFirst(11).prefix(5)) + " — " + String(e.dropFirst(11).prefix(5))
                }
            }
        } catch { if !Task.isCancelled { loadError = error.localizedDescription } }
    }
}

struct HomeScreen: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @StateObject private var store = HomeStore()

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ZStack(alignment: .top) {
                    VStack(spacing: 0) {
                        // 当前厂区 30dp
                        plantHeader
                        .padding(.top, 10)

                        // 三个计数 75dp
                        HStack(spacing: 0) {
                            stat("今日任务", "moudle_all_count", store.total)
                            stat("未提交", "moudle_uncom_count", store.unsubmitted)
                            stat("已提交", "moudle_com_count", store.submitted)
                        }
                        .padding(.horizontal, 12)
                        .frame(height: 70)
                        .padding(.top, 6)
                    }
                }
                .frame(height: 152, alignment: .top)
                .background { HeaderArtwork(asset: "moudle_main_title_bg", bottomCornerRadius: 16) }

                currentTaskCard
                    .padding(.horizontal, 14)
                    .padding(.top, -20)
                    .padding(.bottom, 5)

                LazyVGrid(columns: Array(
                    repeating: GridItem(.flexible(), spacing: 6),
                    count: dynamicTypeSize.isAccessibilitySize ? 2 : 4
                ), spacing: 10) {
                    module("巡检任务", "moudle_fg_main_patrol") { PatrolScreen() }
                    module("异常上报", "moudle_fg_main_fault") { FaultReportScreen() }
                    module("调度申请", "moudle_fg_main_data") { ScheduleListScreen() }
                    module("设备查询", "moudle_fg_main_equ") { EquipmentSearchScreen() }
                    module("历史报警", "moudle_fg_main_alarm") { AlarmScreen() }
                    module("保养工单", "moudle_fg_main_com_adj") { MaintainScreen() }
                    module("管网巡检", "moudle_fg_main_file") {
                        PipelineMapScreen(unit: app.unit, plant: app.unitName, date: app.date)
                    }
                    module("视频监控", "moudle_fg_main_video") { VideoCatalogScreen() }
                }
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity)
                .background(Color.white)

                HomePlantReadings(unit: app.unit)
            }
        }
        .background(Color.white, ignoresSafeAreaEdges: [])
        .navigationBarHidden(true)
        .task(id: [app.unit, String(app.foregroundRefresh)]) {
            await store.load(unit: app.unit, date: app.date)
        }
    }

    private var plantHeader: some View {
        HStack(spacing: 6) {
            Menu {
                ForEach(app.plants) { plant in
                    Button { app.unit = plant.id } label: {
                        if app.unit == plant.id { Label(plant.name, systemImage: "checkmark") }
                        else { Text(plant.name) }
                    }
                }
                if app.plants.isEmpty {
                    Text(app.loadingPlants ? "正在读取厂区" : app.plantError ?? "暂无可选厂区")
                    if !app.loadingPlants { Button("重新读取") { Task { await app.loadPlants() } } }
                }
            } label: {
                HStack(spacing: 6) {
                    Text("当前厂区").font(.subheadline).foregroundStyle(.white.opacity(0.75))
                    Text(app.unitName).foregroundStyle(.white).lineLimit(1)
                    Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.85))
                }
                .padding(.horizontal, 10)
                .frame(minHeight: 44)
            }
            .accessibilityLabel("切换厂区")
            .accessibilityValue(app.unitName)
            Spacer(minLength: 0)
            NavigationLink {
                PipelineMapScreen(unit: app.unit, plant: app.unitName, date: app.date, locationOnly: true)
            } label: {
                Image("moudle_location").resizable().scaledToFit().frame(width: 22, height: 22)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(app.unit.isEmpty)
            .accessibilityLabel("查看厂区位置")
        }
        .padding(.trailing, 6)
    }

    private var currentTaskCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            taskLine("当前任务", value: store.duration.isEmpty ? "暂无" : store.duration)
            taskLine("任务", value: store.currentTask.isEmpty ? "暂无任务" : store.currentTask)
            if let error = store.loadError {
                Button {
                    Task { await store.load(unit: app.unit, date: app.date) }
                } label: {
                    Label("任务读取失败，点击重试", systemImage: "arrow.clockwise")
                        .font(.footnote)
                }
                .accessibilityHint(error)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 72, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.white))
        .shadow(color: .black.opacity(0.10), radius: 3, y: 1)
    }

    private func taskLine(_ label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label + "：").foregroundColor(C.text)
            Text(value).foregroundColor(C.sub)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.subheadline)
    }

    private func stat(_ title: String, _ icon: String, _ value: Int) -> some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                Image(icon).resizable().scaledToFit()
                    .padding(.horizontal, 5).padding(.top, 8)
                    .frame(height: 55)
                Text(title)
                    .font(.system(size: 12)).foregroundColor(.white)
                    .frame(height: 15)
            }
            .frame(maxWidth: .infinity)
            Text(store.loadError == nil ? String(value) : "—")
                .font(.system(size: 26)).foregroundColor(.white)
                .padding(.leading, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: 70)
        .frame(maxWidth: .infinity)
    }

    private func module<Destination: View>(_ title: String, _ icon: String,
                                          @ViewBuilder destination: () -> Destination) -> some View {
        NavigationLink(destination: destination()) {
            VStack(spacing: 4) {
                Image(icon).resizable().scaledToFit()
                    .frame(width: 38, height: 38)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, minHeight: 60)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
