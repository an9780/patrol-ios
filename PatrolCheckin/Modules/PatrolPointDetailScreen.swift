import SwiftUI

// MARK: - 点位详情（照 res/layout/activity_patrol_point_detail.xml 逐项还原）
// 数据接口来自 PatrolPointDetailActivity 实际调用：
//   getPatrolContents4APP.do          巡检内容
//   getMPoint4APP.do                  自动测量点
//   getPatrolMeasurePoint4APP.do      手动测量点
//   getEquipmentByPatrolPoint4APP.do  设备列表
// 提交：
//   updatePatrolPointByAPP.do {id: recordId}

@MainActor
final class PointDetailStore: ObservableObject {
    @Published var content = ""
    @Published var autoPoints: [[String: Any]] = []
    @Published var manualPoints: [[String: Any]] = []
    @Published var equipment: [[String: Any]] = []
    @Published var loading = false
    @Published var submitting = false
    @Published var error: String?

    func load(unit: String, pointId: String, recordId: String) async {
        loading = true
        error = nil
        let base: [String: String] = ["unitId": unit, "patrolPointId": pointId,
                                      "patrolRecordId": recordId]
        do {
            // 巡检内容
            if let raw = try? await Net.shared.post(
                "SIPAIIS_Patrol/timeEfficiency/patrolContentsRecord/getPatrolContents4APP.do", base) {
                content = Net.str(Net.dict(raw), "content")
                if content.isEmpty {
                    content = Net.array(raw).first.map { Net.str($0, "content") } ?? ""
                }
            }
            // 自动测量点
            if let raw = try? await Net.shared.post(
                "SIPAIIS_Patrol/timeEfficiency/patrolPoint/getMPoint4APP.do", base) {
                autoPoints = Net.array(raw, key: "rows").isEmpty ? Net.array(raw) : Net.array(raw, key: "rows")
            }
            // 手动测量点
            if let raw = try? await Net.shared.post(
                "SIPAIIS_Patrol/timeEfficiency/patrolMeasurePointRecord/getPatrolMeasurePoint4APP.do", base) {
                manualPoints = Net.array(raw, key: "rows").isEmpty ? Net.array(raw) : Net.array(raw, key: "rows")
            }
            // 设备列表
            if let raw = try? await Net.shared.post(
                "SIPAIIS_Patrol/timeEfficiency/patrolRecord/getEquipmentByPatrolPoint4APP.do", base) {
                equipment = Net.array(raw, key: "rows").isEmpty ? Net.array(raw) : Net.array(raw, key: "rows")
            }
        }
        loading = false
    }

    func submit(recordId: String) async -> Bool {
        submitting = true
        defer { submitting = false }
        do {
            let raw = try await Net.shared.post(
                "SIPAIIS_Patrol/timeEfficiency/patrolRecord/updatePatrolPointByAPP.do",
                ["id": recordId])
            return Net.isOK(raw)
        } catch {
            error = error?.isEmpty == false ? error : error?.description
            return false
        }
    }
}

struct PatrolPointDetailScreen: View {
    @EnvironmentObject var app: AppState
    let point: Point

    @StateObject private var store = PointDetailStore()
    @State private var showFault = false
    @State private var msg: String?

    var body: some View {
        VStack(spacing: 0) {
            // 标题栏
            ZStack {
                LinearGradient(colors: [C.gradStart, C.gradEnd],
                               startPoint: .leading, endPoint: .trailing)
                Text("点位详情").font(.system(size: 15)).foregroundColor(.white)
            }
            .frame(height: 50)

            // 蓝色条 32dp：#5989F6，点名 + 上报异常
            HStack(spacing: 0) {
                Text(point.name)
                    .font(.system(size: 15)).foregroundColor(.white)
                    .padding(.leading, 16).padding(.trailing, 16)
                    .lineLimit(1)
                Spacer()
                Button { showFault = true } label: {
                    HStack(spacing: 0) {
                        Image("moudle_iv_bulb")
                            .resizable().scaledToFit()
                            .padding(.leading, 7).padding(.top, 4)
                            .padding(.trailing, 7).padding(.bottom, 7)
                            .frame(width: 32, height: 32)
                        Text("上报异常")
                            .font(.system(size: 15)).foregroundColor(.white)
                            .padding(.trailing, 15)
                            .lineLimit(1)
                    }
                }
                .buttonStyle(.plain)
            }
            .frame(height: 32)
            .background(Color(hex: 0x5989F6))

            ScrollView {
                VStack(spacing: 0) {
                    // 巡检内容正文：#E9E9E9 描边
                    if !store.content.isEmpty {
                        Text(store.content)
                            .font(.system(size: 15)).foregroundColor(.black)
                            .padding(.leading, 15).padding(.trailing, 15)
                            .padding(.top, 8).padding(.bottom, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .overlay(Rectangle().stroke(Color(hex: 0xE9E9E9), lineWidth: 1))
                            .padding(.leading, 16).padding(.trailing, 16)
                            .padding(.top, 16).padding(.bottom, 10)
                    }

                    // 自动测量点
                    section("自动测量点：", store.autoPoints, carded: false)

                    // 巡检内容
                    section("巡检内容：", contentItems(), carded: true)

                    // 手动测量点列表
                    section("手动测量点列表", store.manualPoints, carded: false)

                    // 设备列表
                    section("设备列表：长按设备进入设备巡检", store.equipment, carded: false)

                    Spacer(minLength: 10)
                }
                .padding(.top, 5).padding(.trailing, 5).padding(.bottom, 10)
            }

            // 提交按钮
            Button {
                Task {
                    let ok = await store.submit(recordId: point.recordId)
                    msg = ok ? "打卡成功 ✓" : "打卡失败"
                    app.show(msg ?? "")
                }
            } label: {
                HStack(spacing: 8) {
                    if store.submitting { ProgressView().tint(.white).scaleEffect(0.8) }
                    Text(store.submitting ? "提交中…" : "提交")
                        .font(.system(size: 19)).foregroundColor(.white)
                }
                .frame(maxWidth: .infinity).frame(height: 40)
                .background(C.blue).cornerRadius(3)
            }
            .disabled(store.submitting)
            .padding(.leading, 16).padding(.trailing, 16)
            .padding(.top, 8).padding(.bottom, 20)
        }
        .background(Color(hex: 0xF9F9F9))
        .navigationBarHidden(true)
        .sheet(isPresented: $showFault) {
            NavigationView { FaultReportScreen().environmentObject(app) }
        }
        .task {
            await store.load(unit: app.unit, pointId: point.id, recordId: point.recordId)
        }
    }

    /// 16sp 黑标题 35dp（左缩进 16），下方列表
    private func section(_ title: String, _ rows: [[String: Any]],
                         carded: Bool) -> some View {
        VStack(spacing: 0) {
            Text(title)
                .font(.system(size: 16)).foregroundColor(.black)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 16)
                .frame(height: 35)

            if rows.isEmpty {
                Text("暂无")
                    .font(.system(size: 14)).foregroundColor(C.grayText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 21)
            } else {
                Group {
                    if carded {
                        VStack(spacing: 0) {
                            ForEach(Array(rows.enumerated()), id: \.offset) { _, d in
                                measureRow(d)
                            }
                        }
                        .padding(.top, 4).padding(.bottom, 4)
                        .background(Color.white)
                        .cornerRadius(3)
                        .shadow(color: .black.opacity(0.08), radius: 2, y: 1)
                        .padding(.leading, 16).padding(.trailing, 16).padding(.bottom, 8)
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(rows.enumerated()), id: \.offset) { _, d in
                                measureRow(d)
                            }
                        }
                        .padding(.leading, 5).padding(.trailing, 5).padding(.bottom, 10)
                    }
                }
            }
        }
    }

    /// 测量点行：名称 + 值
    private func measureRow(_ d: [String: Any]) -> some View {
        HStack(spacing: 0) {
            Text(Net.str(d, "pointName").isEmpty
                 ? Net.str(d, "name") : Net.str(d, "pointName"))
                .font(.system(size: 14)).foregroundColor(.black)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(Net.str(d, "value").isEmpty
                 ? Net.str(d, "mvalue") : Net.str(d, "value"))
                .font(.system(size: 14)).foregroundColor(Color(hex: 0x646363))
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
    }

    /// 巡检内容：内容记录行
    private func contentItems() -> [[String: Any]] {
        if !store.content.isEmpty {
            return [["pointName": "巡检内容", "value": store.content]]
        }
        return []
    }
}
