#if DEBUG
import SwiftUI
import UIKit

/// Local offline visual-audit harness activated strictly via `--ui-visual-audit` in UI tests.
/// Seeds deterministic Chinese fixtures into `DiskSWRCache`, `KnowledgeOfflineCache`, and `DataAnomalyStore`
/// so CI captures real pixel-accurate screenshots on BOTH Pro Max (430–440pt) AND Compact (375–390pt) simulators
/// across Legacy iOS 15–18 Light/Dark modes and Modern iOS 26/27 without touching any production server.
struct UIVisualAuditRootView: View {
    @StateObject private var app = AppState()
    @State private var seeded = false
    @State private var pushedScreen: PushedAuditScreen?
    @State private var modalScreen: ModalAuditScreen?

    private enum PushedAuditScreen: String, Identifiable {
        case video, alarm, schedule, knowledge, anomaly
        var id: String { rawValue }
    }

    private enum ModalAuditScreen: String, Identifiable {
        case fault, login, my
        var id: String { rawValue }
    }

    private var requestedScheme: ColorScheme? {
        let args = ProcessInfo.processInfo.arguments
        if args.contains("--ui-appearance=dark") { return .dark }
        if args.contains("--ui-appearance=light") { return .light }
        return nil
    }

    private func applyRequestedWindowAppearance() {
        let style: UIUserInterfaceStyle
        switch requestedScheme {
        case .dark: style = .dark
        case .light: style = .light
        case nil: style = .unspecified
        }
        for scene in UIApplication.shared.connectedScenes {
            guard let ws = scene as? UIWindowScene else { continue }
            for window in ws.windows {
                window.overrideUserInterfaceStyle = style
                if !AppDesignSystem.usesLiquidGlass {
                    PatrolCheckinApp.refreshLiveLegacyTabBars(in: window)
                }
            }
        }
    }

    var body: some View {
        StackNavigation {
            VStack(spacing: 0) {
                BlueHeader(title: "UI 多机视觉审计")
                if !seeded {
                    ProgressView("正在装载本地审计样本…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(C.bg)
                } else {
                    List {
                        Section("iOS 15–18 / 26–27 全覆盖页面") {
                            Button("异常工单（5页签含调度）") { modalScreen = .fault }
                                .accessibilityIdentifier("audit-fault")
                            Button("视频监控目录") { pushedScreen = .video }
                                .accessibilityIdentifier("audit-video")
                            Button("历史报警（30条）") { pushedScreen = .alarm }
                                .accessibilityIdentifier("audit-alarm")
                            Button("调度单列表") { pushedScreen = .schedule }
                                .accessibilityIdentifier("audit-schedule")
                            Button("知识库文档与Word正文") { pushedScreen = .knowledge }
                                .accessibilityIdentifier("audit-knowledge")
                            Button("数据异常报告") { pushedScreen = .anomaly }
                                .accessibilityIdentifier("audit-anomaly")
                            Button("我的页面") { modalScreen = .my }
                                .accessibilityIdentifier("audit-my")
                            Button("登录页布局") { modalScreen = .login }
                                .accessibilityIdentifier("audit-login")
                        }
                        .listRowBackground(C.surface)
                    }
                    .listStyle(.insetGrouped)
                    .hideScrollBackground()
                    .background(C.bg)
                    .compactFormTopPadding(8)
                }
            }
            .background(C.bg.ignoresSafeArea(edges: .bottom))
            .hideSystemNavBar()
            .push(item: $pushedScreen) { screen in
                switch screen {
                case .video:
                    VideoCatalogScreen()
                        .environmentObject(app)
                case .alarm:
                    AlarmScreen()
                        .environmentObject(app)
                case .schedule:
                    ScheduleListScreen()
                        .environmentObject(app)
                case .knowledge:
                    KnowledgeDocScreen(typeId: "", typeName: "全部文档")
                        .environmentObject(app)
                case .anomaly:
                    DataAnomalyScreen()
                        .environmentObject(app)
                }
            }
        }
        .preferredColorScheme(requestedScheme)
        .fullScreenCover(item: $modalScreen) { screen in
            Group {
                switch screen {
                case .fault:
                    StackNavigation {
                        FaultScreen(isTabActive: true)
                            .environmentObject(app)
                            .overlay(alignment: .bottomTrailing) {
                                Button("退出审计") { modalScreen = nil }
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(Color.black.opacity(0.68), in: Capsule())
                                    .padding(.trailing, 14)
                                    .padding(.bottom, 12)
                                    .accessibilityIdentifier("audit-close")
                            }
                    }
                case .my:
                    StackNavigation {
                        MyScreen(isTabActive: true)
                            .environmentObject(app)
                            .overlay(alignment: .bottomTrailing) {
                                Button("退出审计") { modalScreen = nil }
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(Color.black.opacity(0.68), in: Capsule())
                                    .padding(.trailing, 14)
                                    .padding(.bottom, 12)
                                    .accessibilityIdentifier("audit-close")
                            }
                    }
                case .login:
                    LoginView()
                        .environmentObject(app)
                        .overlay(alignment: .topLeading) {
                            Button("退出审计") { modalScreen = nil }
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(Color.black.opacity(0.55), in: Capsule())
                                .padding(.leading, 14)
                                .padding(.top, 8)
                                .accessibilityIdentifier("audit-close")
                        }
                }
            }
            .preferredColorScheme(screen == .login ? .dark : requestedScheme)
        }
        .task {
            applyRequestedWindowAppearance()
            await seedAllFixtures()
            seeded = true
        }
    }

    @MainActor
    private func seedAllFixtures() async {
        let unitID = "audit-plant-1"
        app.configureVisualAuditFixture(unitID: unitID)
        let ns = DiskSWRCache.currentNamespace()

        func saveJSON(_ obj: Any, key: String) {
            guard JSONSerialization.isValidJSONObject(obj),
                  let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
            DiskSWRCache.shared.saveRawData(data, namespace: ns, key: key)
        }

        // 1. FaultScreen 4 work-order tabs
        let faultRows: [[String: Any]] = [
            [
                "id": "flt-101",
                "abnormityDescription": "1# 提升泵机械密封轻微渗漏，请安排班组排查更换",
                "title": "1# 提升泵机械密封轻微渗漏，请安排班组排查更换",
                "status": "待处理",
                "equipmentname": "1# 进水提升泵",
                "processSectionName": "粗格栅提升泵房",
                "insuserName": "林值班",
                "insdt": "2026-12-16 14:25:00"
            ],
            [
                "id": "flt-102",
                "abnormityDescription": "好氧池 2# 溶氧仪探头读数漂移，需停池标定清洗",
                "title": "好氧池 2# 溶氧仪探头读数漂移，需停池标定清洗",
                "status": "处理中",
                "equipmentname": "2# 在线溶氧仪",
                "processSectionName": "AAO 生化池",
                "insuserName": "黄文坤",
                "insdt": "2026-12-16 09:40:00"
            ]
        ]
        saveJSON(["rows": faultRows, "total": faultRows.count], key: "fault_list|异常上报|\(unitID)")
        saveJSON(["rows": faultRows, "total": faultRows.count], key: "fault_list|检修工单|")
        saveJSON(["rows": faultRows, "total": faultRows.count], key: "fault_list|维修工单|")
        saveJSON(["rows": faultRows, "total": faultRows.count], key: "fault_list|异常处置|")

        // 2. DispatchListTab & ScheduleListScreen
        let dispatchRows: [[String: Any]] = [
            [
                "id": "disp-201",
                "businessId": "disp-201",
                "taskId": "task-201",
                "status": "1",
                "typeName": "药剂投加调度",
                "adjustmentLevel": "2",
                "contents": "下班前请测量聚合氯化铝与碳源药剂投加量，并上传现场加药桶液位图片。",
                "targetCompany": ["id": unitID, "name": "电白霞洞镇水质净化厂"],
                "insuserName": "黄文坤",
                "insdt": "2026-12-16 17:12:00",
                "tasks": [["id": "task-201", "name": "办理中", "createTime": "2026-12-16 17:12:00"]],
                "businessEntity": [
                    "id": "disp-201",
                    "status": "1",
                    "typeName": "药剂投加调度",
                    "adjustmentLevel": "2",
                    "contents": "下班前请测量聚合氯化铝与碳源药剂投加量，并上传现场加药桶液位图片。",
                    "targetCompany": ["id": unitID, "name": "电白霞洞镇水质净化厂"],
                    "insuserName": "黄文坤",
                    "insdt": "2026-12-16 17:12:00"
                ],
                "task": ["id": "task-201", "name": "办理中", "createTime": "2026-12-16 17:12:00"]
            ],
            [
                "id": "disp-202",
                "businessId": "disp-202",
                "taskId": "task-202",
                "status": "1",
                "typeName": "生化工艺调度",
                "adjustmentLevel": "1",
                "contents": "请测量 SV30（1 到 5 分钟 1 分钟一张，10 分钟、15 分钟、30 分钟）、SV120，共九张，并上传照片。",
                "targetCompany": ["id": unitID, "name": "电白霞洞镇水质净化厂"],
                "insuserName": "吴树峰",
                "insdt": "2026-12-16 10:56:00",
                "tasks": [["id": "task-202", "name": "办理中", "createTime": "2026-12-16 10:56:00"]],
                "businessEntity": [
                    "id": "disp-202",
                    "status": "1",
                    "typeName": "生化工艺调度",
                    "adjustmentLevel": "1",
                    "contents": "请测量 SV30（1 到 5 分钟 1 分钟一张，10 分钟、15 分钟、30 分钟）、SV120，共九张，并上传照片。",
                    "targetCompany": ["id": unitID, "name": "电白霞洞镇水质净化厂"],
                    "insuserName": "吴树峰",
                    "insdt": "2026-12-16 10:56:00"
                ],
                "task": ["id": "task-202", "name": "办理中", "createTime": "2026-12-16 10:56:00"]
            ]
        ]
        saveJSON(["rows": dispatchRows, "total": dispatchRows.count], key: "dispatch_list")
        saveJSON(["rows": dispatchRows, "total": dispatchRows.count], key: "schedule_list|\(unitID)")

        // 3. VideoCatalogScreen (6 online + 3 offline)
        let cameraRows: [[String: Any]] = [
            ["id": "cam-1", "cameraIndexCode": "cam-1", "name": "电白霞洞镇周界 1", "status": "1"],
            ["id": "cam-2", "cameraIndexCode": "cam-2", "name": "电白霞洞镇纤维转盘", "status": "1"],
            ["id": "cam-3", "cameraIndexCode": "cam-3", "name": "电白霞洞镇配电房", "status": "1"],
            ["id": "cam-4", "cameraIndexCode": "cam-4", "name": "电白霞洞镇在线仪表房", "status": "1"],
            ["id": "cam-5", "cameraIndexCode": "cam-5", "name": "电白霞洞镇办公楼楼顶", "status": "1"],
            ["id": "cam-6", "cameraIndexCode": "cam-6", "name": "电白霞洞镇出水总排口", "status": "1"],
            ["id": "cam-7", "cameraIndexCode": "cam-7", "name": "电白霞洞镇泵站 1", "status": "0"],
            ["id": "cam-8", "cameraIndexCode": "cam-8", "name": "电白霞洞镇泵站 2", "status": "0"],
            ["id": "cam-9", "cameraIndexCode": "cam-9", "name": "电白霞洞镇泵站 3", "status": "0"]
        ]
        saveJSON(["rows": cameraRows, "total": cameraRows.count], key: "video_catalog|\(unitID)|")

        // 4. AlarmScreen (30 items so badge renders "全部 30" without vertical wrap!)
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(identifier: "Asia/Shanghai")
        df.dateFormat = "yyyy-MM-dd"
        let now = Date()
        let start7 = DateRangeBar.calendar.date(byAdding: .day, value: -7, to: now) ?? now
        let s10 = df.string(from: start7)
        let e10 = df.string(from: now)
        var alarmRows: [[String: Any]] = []
        for i in 1...30 {
            let isFlow = (i % 3 == 1)
            let pt = isFlow ? "出水流量" : "出水 PH"
            let desc = isFlow
                ? "出水流量 测量点于 \(e10) 20:\(String(format: "%02d", i % 60)):17 触发上限报警（限值为 50.00），当前值为 50.\(String(format: "%02d", i))。"
                : "出水 PH 测量点于 \(e10) 17:\(String(format: "%02d", i % 60)):17 触发下限报警（限值为 6.5000），当前值为 6.4288。"
            alarmRows.append([
                "id": "alm-\(i)",
                "pointName": pt,
                "alarmLevel": "4",
                "alarmType": "pro",
                "status": i == 1 ? "0" : "2",
                "describe": desc,
                "processSectionName": "在线仪表房",
                "alarmTime": "\(e10) 17:\(String(format: "%02d", i % 60)):17",
                "recoverTime": i == 1 ? "" : "\(e10) 17:\(String(format: "%02d", (i + 15) % 60)):17"
            ])
        }
        saveJSON(["rows": alarmRows, "total": 30, "hasMore": false], key: "alarm_p1_v3|\(unitID)|近7天|\(s10)|\(e10)")

        // 5. KnowledgeDocScreen + KnowledgeAttachmentScreen with real Word-pasted HTML
        let wordHTML = """
        <p style="text-indent: 44.15pt; text-align: center;"><strong>对标企业（北控水务）情况报告</strong></p>
        <p style="text-indent: 32pt; text-align: center;">（2021年8月更新）</p>
        <p style="text-indent: 32pt;">为深入贯彻落实国务院国资委、省国资委、集团总部对标世界一流管理提升工作精神及要求，截至目前，广业环保集团已成立对标提升工作领导小组，加强组织管理；制定了对标提升工作方案和工作清单，形成包括战略管理、组织管理、运营管理、财务管理、科技管理等九个方面的管理改善措施。</p>
        <p style="text-indent: 32.15pt; text-align: left;"><strong>一、北控水务基本情况</strong></p>
        <p style="text-align: left;"><strong>（一）企业基本情况</strong></p>
        <p style="text-indent: 32pt; text-align: left;"><span style="color: black;">北京控股集团有限公司（简称&ldquo;北控集团&rdquo;）成立于2005年1月18日，是由京泰（实业）集团有限公司、北京控股有限公司和北京市燃气集团有限责任公司联合重组设立的国有独资公司。</span></p>
        """
        let sampleDocs: [KnowledgeOfflineCache.CachedDoc] = [
            .init(
                id: "kdoc-1",
                title: "对标企业（北控水务）情况报告",
                subtitle: wordHTML,
                status: "1",
                version: "v2",
                updatedAt: "2023-03-16",
                categoryName: "综合管理",
                fileCount: 0
            ),
            .init(
                id: "kdoc-2",
                title: "所有模块使用说明书",
                subtitle: "<p>请参照用户使用说明书！</p>",
                status: "1",
                version: "v3",
                updatedAt: "2023-09-14",
                categoryName: "操作手册",
                fileCount: 1
            ),
            .init(
                id: "kdoc-3",
                title: "进水水质异常应急机制的建立与示范",
                subtitle: "<p style=\"text-align: left;\"><strong>合理化建议具体内容（有图可另附）：</strong>进水高浓度冲击应对预案与工艺调控流程。</p>",
                status: "1",
                version: "v2",
                updatedAt: "2023-03-16",
                categoryName: "工艺运维",
                fileCount: 2
            )
        ]
        KnowledgeOfflineCache.saveDocs(sampleDocs, forTypeId: "")
        KnowledgeOfflineCache.markDocsFetched(forTypeId: "")
        KnowledgeOfflineCache.saveDetail(
            .init(summary: wordHTML, version: "v2", updatedAt: "2023-03-16", attachments: []),
            forDocId: "kdoc-1"
        )

        // 6. DataAnomalyStore demo data (scoped to the audit fixture plants without overwriting app.unit)
        let anomalyStore = DataAnomalyStore.shared
        anomalyStore.bindAccountSession(
            server: Net.server,
            userID: "audit_demo",
            authorizedPlantIDs: [unitID, "audit-plant-2"],
            isMultiPlantLeader: true,
            loadSynchronously: true
        )
        anomalyStore.config.autoScanEnabled = false
        anomalyStore.config.alarmAlertEnabled = false
        anomalyStore.config.flatlineHours = 6
        _ = anomalyStore.clearAllRecords(plantIDs: nil)
        let recStart = now.addingTimeInterval(-3600 * 8)
        let recEnd = now.addingTimeInterval(-3600 * 1)
        let auditRec = DataAnomalyRecord(
            id: "audit-anom-1", dedupKey: "audit-anom-1",
            kind: .exceedance, source: .autoScan, status: .pending,
            plantID: unitID, plantName: "电白霞洞镇水质净化厂",
            pointID: "pt-audit-tn", pointName: "出水 TN", unitText: "mg/L",
            startedAt: recStart, endedAt: recEnd,
            recoveredAt: recEnd, recoveredValue: "11.2 mg/L",
            peakNumeric: 18.42, violatedUpper: true,
            hourlyAverage: nil, hourlyAverageCompliant: nil, hourlyAverageDetail: "",
            detectedAt: recStart, durationMinutes: 420, sampleCount: 12,
            observedValue: "峰值 18.42 mg/L", thresholdText: "限值 ≤15",
            reason: "", operatorName: "审计"
        )
        _ = anomalyStore.upsert(auditRec, persistImmediately: false)

        await DiskSWRCache.shared.flushPendingWrites()
    }
}
#endif
