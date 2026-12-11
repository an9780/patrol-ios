import CoreLocation
import Foundation
import XCTest
@testable import PatrolCheckin

final class PatrolAndSessionTests: XCTestCase {
    func testProductionSnapshotKeepsFlowAndDischargeQualitySeparate() {
        let readings: [HomePlantReadings.Category: [HomePlantReadings.Reading]] = [
            .flow: [.init(pointId: "flow", name: "出水瞬时流量", value: "12.3 m³/h", digital: false)],
            .quality: [
                .init(pointId: "out", name: "出水 PH", value: "7.1", digital: false),
                .init(pointId: "in", name: "进水 PH", value: "8.2", digital: false)
            ]
        ]
        let overview = ProductionBoardGroup.snapshot(readings, kind: .overview)
        XCTAssertEqual(overview.map(\.title), ["当前水量", "当前出水水质"])
        XCTAssertEqual(overview.last?.rows.map(\.label), ["出水 PH"])
        XCTAssertEqual(overview.last?.rows.first?.pointID, "out")
        let flowSnap = ProductionBoardGroup.snapshot(readings, kind: .flow)
        XCTAssertEqual(flowSnap.first?.rows.first?.value, "12.3 m³/h")
        XCTAssertEqual(flowSnap.first?.rows.first?.pointID, "flow")

        let rawSummary = [ProductionBoardGroup(id: 0, title: "水量概况", rows: [
            .init(id: 0, label: "瞬时流量", value: "70.8"),
            .init(id: 1, label: "本月累计水量", value: "28460")
        ])]
        let enriched = ProductionBoardGroup.enrichFlowGroups(rawSummary, with: [
            .init(pointId: "p-inst", name: "出水瞬时流量", value: "70.8 m³/h", digital: false),
            .init(pointId: "p-cum", name: "出水累计水量", value: "28460 m³", digital: false)
        ])
        XCTAssertEqual(enriched.first?.rows.compactMap(\.pointID), ["p-inst", "p-cum"])
        XCTAssertEqual(enriched.count, 2)
        XCTAssertEqual(enriched.last?.title, "厂区水量测点")
    }

    func testProductionBoardDecodesTheThreeAndroidResponseShapes() throws {
        let overview = try ProductionBoardGroup.decode(["code": "1", "result": [["name": "测试厂区", "flow": "42.1"]]], kind: .overview)
        XCTAssertEqual(overview.first?.title, "测试厂区")
        XCTAssertEqual(overview.first?.rows.first?.value, "42.1")

        let flow = try ProductionBoardGroup.decode(["result": ["instantaneousFlow": "2", "yesterdayFlow": "12",
            "monFlow": "34", "instantaneousFlowId": "instant", "monFlowId": "month"]], kind: .flow)
        XCTAssertEqual(flow.first?.rows.map(\.value), ["2", "12", "34"])
        XCTAssertEqual(flow.first?.rows.last?.label, "本月累计水量")
        XCTAssertEqual(flow.first?.rows.compactMap(\.pointID), ["instant", "month"])

        let water: [String: Any] = ["result": ["data": [["title": "区", "biz": [["bizName": "厂", "OUTPH": "8.409700000000001"]]]]]]
        let quality = try ProductionBoardGroup.decode(water, kind: .quality)
        XCTAssertEqual(quality.first?.title, "区 · 厂")
        XCTAssertEqual(quality.first?.rows.first?.value, "8.4097")
        XCTAssertThrowsError(try ProductionBoardGroup.decode(["code": "10001"], kind: .quality))
    }

    func testProductionBoardSeparatesEmptyResultsFromUnreadableResults() throws {
        for kind in ProductionBoardKind.allCases {
            XCTAssertTrue(try ProductionBoardGroup.decode(["code": "1", "result": NSNull()], kind: kind).isEmpty)
        }
        XCTAssertTrue(try ProductionBoardGroup.decode(["result": [String: Any]()], kind: .flow).isEmpty)
        XCTAssertTrue(try ProductionBoardGroup.decode(["result": ["monFlow": NSNull()]], kind: .flow).isEmpty)
        XCTAssertThrowsError(try ProductionBoardGroup.decode(["result": ["unrecognized": "value"]], kind: .flow))

        let flow = try ProductionBoardGroup.decode(["result": #"{"monFlow":0}"#], kind: .flow)
        XCTAssertEqual(flow.first?.rows.first?.value, "0")
    }

    func testWorkOrderDetailUsesOriginalWorkflowParameters() {
        let order: [String: Any] = [
            "processInstanceId": "order-process",
            "processInstance": ["id": "other-process"],
            "task": ["processInstanceId": "task-process"],
            "businessEntity": ["unitId": "plant"]
        ]
        XCTAssertEqual(WorkOrderNode.detailParameters(taskID: "task", order: order, node: .audit),
                       ["taskId": "task", "processInstanceId": "order-process", "unitId": "audit"])
        XCTAssertEqual(WorkOrderNode.detailParameters(taskID: "task", order: order, node: .commonAudit)["unitId"],
                       "common_audit")
        XCTAssertNil(WorkOrderNode.detailParameters(taskID: "task", order: order, node: .handle)["unitId"])
        XCTAssertTrue(WorkOrderNode.audit.supportsClaim)
        XCTAssertFalse(WorkOrderNode.commonAudit.supportsClaim)
        XCTAssertEqual(WorkOrderNode.fromStatus("work_evaluate"), .workEvaluate)
        XCTAssertFalse(WorkOrderNode.workEvaluate.supportsClaim)
    }

    func testWorkOrderSubmissionRecognizesLegacyResultCodes() {
        XCTAssertTrue(WorkOrderNode.submitSucceeded(["res": 1]))
        XCTAssertTrue(WorkOrderNode.submitSucceeded(["res": "2"]))
        XCTAssertFalse(WorkOrderNode.submitSucceeded(["res": "0", "msg": "后台报错"]))
        XCTAssertFalse(WorkOrderNode.submitSucceeded(["res": "0", "code": 1]))
        XCTAssertTrue(WorkOrderNode.submitSucceeded(["code": "1"]))
    }

    func testWorkOrderOnlyUsesAssignmentFromMatchingTaskAndSession() {
        let listed: [String: Any] = ["id": "task", "assignee": NSNull()]
        let detail = ["id": "task", "assignee": "current-user"]
        let assignee = WorkOrderNode.assignee(taskID: "task", listed: listed, detail: detail)
        XCTAssertTrue(WorkOrderNode.isAssigned(to: "current-user", assignee: assignee, claimedBy: ""))
        XCTAssertEqual(WorkOrderNode.assignee(taskID: "different-task", listed: listed, detail: detail), "")
        XCTAssertFalse(WorkOrderNode.isAssigned(to: "current-user", assignee: "other-user", claimedBy: "current-user"))
        XCTAssertFalse(WorkOrderNode.isAssigned(to: "current-user", assignee: "", claimedBy: "previous-user"))
        XCTAssertTrue(WorkOrderNode.isAssigned(to: "current-user", assignee: "", claimedBy: "current-user"))
    }

    func testWorkOrderHistoryKeepsFlowAndStepAttachments() throws {
        let response: [String: Any] = ["result": [
            "maintenanceDetail": ["id": "fixture-order"],
            "businessUnitRecords": [[
                "id": "fixture-step", "taskName": "任务确认", "record": "通过", "insdt": "2026-11-15 13:29:00",
                "user": ["caption": "测试处理人"], "files": [
                    ["filename": "现场.jpg", "filepath": "fixture/onsite.jpg"],
                    ["filename": "重复.jpg", "filepath": "fixture/onsite.jpg"]
                ]
            ]]
        ]]
        let detail = HistoryDetailScreen.detailResponse(response)
        XCTAssertEqual(Net.str(Net.dict(detail["maintenanceDetail"]), "id"), "fixture-order")
        let entry = try XCTUnwrap(WorkOrderFlowEntry.decode(detail).first)
        XCTAssertEqual(entry.node, "任务确认")
        XCTAssertEqual(entry.record, "通过")
        XCTAssertEqual(entry.user, "测试处理人")
        XCTAssertEqual(entry.time, "2026-11-15 13:29:00")
        XCTAssertEqual(entry.files.map(\.filename), ["现场.jpg"])
    }

    func testOrdinaryWorkOrderNodesAreRecognizedWithoutTransfer() throws {
        let handle = try XCTUnwrap(WorkOrderNode(rawValue: "handle"))
        let audit = try XCTUnwrap(WorkOrderNode(rawValue: "audit"))
        XCTAssertFalse(handle.isAudit)
        XCTAssertTrue(audit.isAudit)
        XCTAssertFalse(handle.supportsHandoff)
        XCTAssertFalse(audit.supportsHandoff)
        XCTAssertTrue(WorkOrderNode.commonHandle.supportsHandoff)
        XCTAssertTrue(WorkOrderNode.commonAudit.supportsHandoff)
        XCTAssertNil(WorkOrderNode(rawValue: "closed"))
    }
    func testReadingDisplayDropsFloatingPointNoiseAndPreservesUnits() {
        XCTAssertEqual(PlantReadingValue.displayValue("8.409700000000001"), "8.4097")
        XCTAssertEqual(PlantReadingValue.displayValue("7.0"), "7")
        XCTAssertEqual(PlantReadingValue.displayValue("43.900000000000001 m³/h"), "43.9 m³/h")
        XCTAssertEqual(PlantReadingValue.displayValue("1.86340000001mg/l"), "1.8634mg/l")
        XCTAssertEqual(PlantReadingValue.displayValue("1682216m³"), "1682216m³")
        let tinyReading = PlantReadingValue.displayValue("0.000008")
        XCTAssertTrue(tinyReading.localizedCaseInsensitiveContains("e"))
        XCTAssertEqual(Double(tinyReading), 0.000008)
    }

    func testReportedVolumeAndInstantaneousFlowKeepTheirOriginalValues() {
        XCTAssertEqual(PlantReadingValue.withUnit("57.86", unit: "m3/h"), "57.86 m³/h")
        XCTAssertEqual(PlantReadingValue.withUnit("517m3", unit: "m3"), "517m³")
        XCTAssertEqual(PlantReadingValue.withUnit("1570650", unit: "m3"), "1570650 m³")
    }

    func testCameraAcceptsOnlyRTSPForSoftwarePlayback() throws {
        let address = try XCTUnwrap(URL(string: "rtsps://example.invalid/camera"))
        let hls = try XCTUnwrap(URL(string: "https://example.invalid/stream.m3u8"))
        let vendor = try XCTUnwrap(URL(string: "hik://example.invalid/camera"))
        XCTAssertTrue(CameraStreamAddress.isRTSP(address))
        XCTAssertFalse(CameraStreamAddress.isRTSP(hls))
        XCTAssertFalse(CameraStreamAddress.isRTSP(vendor))
        XCTAssertThrowsError(try CameraStreamAddress.fromResponse([:], liveFallback: hls))
    }

    func testCameraResponseDecodesSignedAddressesAndKeepsReplaySeparate() throws {
        let address = "rtsp://stream.example/recording?token=sample%2Btoken"
        let data = ["url": address]
        let serialized = String(decoding: try JSONSerialization.data(withJSONObject: data), as: UTF8.self)
        let formats: [Any] = [data, serialized, address]
        for result in formats {
            let url = try CameraStreamAddress.fromResponse(["code": 1, "result": result], liveFallback: nil)
            XCTAssertEqual(url.absoluteString, address)
        }
        let catalogURL = URL(string: "rtsp://stream.example/preview")!
        XCTAssertEqual(try CameraStreamAddress.fromResponse(["code": 1], liveFallback: catalogURL), catalogURL)
        XCTAssertThrowsError(try CameraStreamAddress.fromResponse(["code": 1], liveFallback: nil))
        XCTAssertThrowsError(try CameraStreamAddress.fromResponse(["code": 0], liveFallback: catalogURL))
    }

    func testMorningShiftsAreExpiredAt1307() {
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.timeZone = TimeZone(identifier: "Asia/Shanghai")
        clock.dateFormat = "yyyy-MM-dd HH:mm"
        let now = clock.date(from: "2026-11-29 13:07")!
        let slots = [("08:00", "10:00"), ("10:00", "12:00"), ("14:00", "16:00"), ("16:00", "18:00")]
        let phases = slots.map { start, end -> Shift.Phase in
            var shift = Shift(id: start, name: "巡检", start: "2026-11-29 " + start,
                              end: "2026-11-29 " + end, resultId: "")
            shift.serverStatus = "1"
            return shift.phase(at: now)
        }
        XCTAssertEqual(phases, [.expired, .expired, .upcoming, .upcoming])
    }

    func testCheckedPointsDoNotMarkAnUnsubmittedShiftComplete() {
        let now = Date(timeIntervalSince1970: 1_767_249_000)
        var shift = Shift(id: "shift", name: "巡检", start: "", end: "", resultId: "")
        shift.serverStatus = "2"
        shift.points = [Point(id: "point", recordId: "record", name: "点位", area: "",
                              status: "3", worker: "", finish: "")]
        XCTAssertTrue(shift.allPointsDone)
        XCTAssertEqual(shift.phase(at: now), .active)
        shift.serverStatus = "3"
        XCTAssertEqual(shift.phase(at: now), .done)
    }

    func testAutomaticSubmissionRequiresAllPointsAndAnOpenScheduledShift() {
        let clock = ISO8601DateFormatter()
        let beginning = clock.date(from: "2026-11-30T00:00:00Z")!
        let ending = clock.date(from: "2026-11-30T02:00:00Z")!
        var shift = Shift(id: "shift", name: "巡检", start: "2026-11-30 08:00:00",
                          end: "2026-11-30 10:00:00", resultId: "")
        XCTAssertFalse(shift.canAutomaticallySubmit(at: beginning))
        shift.points = [Point(id: "point", recordId: "record", name: "点位", area: "",
                              status: "0", worker: "", finish: "")]
        XCTAssertFalse(shift.canAutomaticallySubmit(at: beginning))
        shift.points[0].status = "3"
        XCTAssertFalse(shift.canAutomaticallySubmit(at: beginning.addingTimeInterval(-1)))
        XCTAssertTrue(shift.canAutomaticallySubmit(at: beginning))
        XCTAssertFalse(shift.canAutomaticallySubmit(at: ending))
        shift.serverStatus = "3"
        XCTAssertFalse(shift.canAutomaticallySubmit(at: beginning))
    }

    @MainActor
    func testOldSessionIsReplacedAndReadIsRetried() async throws {
        let (net, session) = makeNetwork()
        defer { session.invalidateAndCancel() }
        _ = try await net.login(user: "test-user", password: "test-password")
        let result = try await net.query("reads/once")
        XCTAssertTrue(Net.isOK(result))
        XCTAssertEqual(net.token, "new-session")
        XCTAssertEqual(SessionStub.fixture.counts, [2, 2, 0])
    }

    @MainActor
    func testWriteIsNeverRetriedAutomatically() async throws {
        let (net, session) = makeNetwork()
        defer { session.invalidateAndCancel() }
        _ = try await net.login(user: "test-user", password: "test-password")
        do {
            _ = try await net.post("writes/patrol")
            XCTFail("Expired write should throw")
        } catch APIError.authenticationRequired {
            XCTAssertEqual(SessionStub.fixture.counts, [1, 0, 1])
        }
    }

    @MainActor
    func testUnexplained10001IsReportedAfterOneRecovery() async throws {
        let (net, session) = makeNetwork()
        defer { session.invalidateAndCancel() }
        _ = try await net.login(user: "test-user", password: "test-password")
        for _ in 0..<2 {
            do {
                _ = try await net.query("reads/persistent")
                XCTFail("Persistent failure should remain visible")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("10001"))
            }
        }
        XCTAssertEqual(SessionStub.fixture.counts, [2, 3, 0])
    }

    func testOrgUnitTreePreservesAggregateCompanyAndPlantHierarchy() {
        let payload: [String: Any] = [
            "result": [[
                "id": "corp-1",
                "label": "广业环保集团",
                "type": "C",
                "children": [[
                    "id": "area-1",
                    "label": "电白片区",
                    "type": "CE",
                    "children": [
                        ["id": "plant-1", "label": "那霍镇水质净化厂", "type": "W"],
                        ["id": "plant-2", "label": "霞洞镇水质净化厂", "type": "W"]
                    ]
                ]]
            ]]
        ]

        let units = OrgUnit.parseTree(from: payload)
        XCTAssertEqual(units.map(\.id), ["corp-1", "area-1", "plant-1", "plant-2"])
        XCTAssertEqual(units.map(\.depth), [0, 1, 2, 2])
        XCTAssertTrue(units[0].isAggregate)
        XCTAssertTrue(units[0].showsRunOverview)
        XCTAssertTrue(units[0].isGroupCompany)
        XCTAssertTrue(units[1].isAggregate)
        XCTAssertFalse(units[1].showsRunOverview)
        XCTAssertTrue(units[2].isPlant)
        XCTAssertFalse(units[2].isAggregate)

        XCTAssertEqual(OrgUnit.defaultUnit(in: units, bizid: "corp-1")?.id, "corp-1")
        XCTAssertEqual(OrgUnit.defaultUnit(in: units, bizid: "unknown")?.id, "corp-1")
        XCTAssertEqual(OrgUnit.defaultUnit(in: units, bizid: "plant-2")?.id, "plant-2")
    }

    func testChinaCoordinateTransformsRoundTripAccurately() {
        let wgs = CLLocationCoordinate2D(latitude: 21.6523, longitude: 111.1538)
        let gcj = PatrolLocationFix.wgs84ToGcj02(wgs)
        let shiftMeters = CLLocation(latitude: wgs.latitude, longitude: wgs.longitude)
            .distance(from: CLLocation(latitude: gcj.latitude, longitude: gcj.longitude))
        XCTAssertGreaterThan(shiftMeters, 200)
        XCTAssertLessThan(shiftMeters, 900)

        let recoveredWgs = PatrolLocationFix.gcj02ToWgs84(gcj)
        let wgsError = CLLocation(latitude: wgs.latitude, longitude: wgs.longitude)
            .distance(from: CLLocation(latitude: recoveredWgs.latitude, longitude: recoveredWgs.longitude))
        XCTAssertLessThan(wgsError, 0.5)

        let bd = PatrolLocationFix.gcj02ToBd09(gcj)
        let recoveredGcj = PatrolLocationFix.bd09ToGcj02(bd)
        let gcjError = CLLocation(latitude: gcj.latitude, longitude: gcj.longitude)
            .distance(from: CLLocation(latitude: recoveredGcj.latitude, longitude: recoveredGcj.longitude))
        XCTAssertLessThan(gcjError, 2.0)

        let directBd = PatrolLocationFix.baiduCoordinate(from: wgs)
        XCTAssertEqual(directBd.latitude, bd.latitude, accuracy: 1e-9)
        XCTAssertEqual(directBd.longitude, bd.longitude, accuracy: 1e-9)
    }

    func testSCADALimitPresetsRecognizeGB18918Pollutants() {
        let cod = SCADALimitPresets.presets(for: "出水 COD")
        XCTAssertEqual(cod.map(\.upper), [50, 60])
        XCTAssertTrue(cod[0].isExceeded(by: 52.1))
        XCTAssertFalse(cod[0].isExceeded(by: 49.9))

        let nh3 = SCADALimitPresets.presets(for: "出水氨氮")
        XCTAssertEqual(nh3.map(\.upper), [5, 8])

        let tp = SCADALimitPresets.presets(for: "出水总磷")
        XCTAssertEqual(tp.map(\.upper), [0.5, 1.0])

        let tn = SCADALimitPresets.presets(for: "出水 TN")
        XCTAssertEqual(tn.map(\.upper), [15, 20])

        let ph = SCADALimitPresets.presets(for: "出水 PH")
        XCTAssertEqual(ph.first?.lower, 6.0)
        XCTAssertEqual(ph.first?.upper, 9.0)
        XCTAssertTrue(ph[0].isExceeded(by: 5.8))
        XCTAssertTrue(ph[0].isExceeded(by: 9.2))
        XCTAssertFalse(ph[0].isExceeded(by: 7.4))
    }

    func testAIClientParsesOpenAIStreamDeltaAndNonStreamPayload() {
        let sse = #"{"choices":[{"delta":{"content":"出水COD正常"}}]}"#
        XCTAssertEqual(AIClient.extractStreamDelta(from: sse), "出水COD正常")
        let full = Data(#"{"choices":[{"message":{"content":"建议维持当前PAC投加量"}}]}"#.utf8)
        XCTAssertEqual(AIClient.extractNonStreamText(from: full), "建议维持当前PAC投加量")
        XCTAssertEqual(AIVoiceEngine.stripMarkdownForSpeech("**【结论】** 正常 `COD`"), "，结论： 正常 COD")
    }

    func testAIOfflineAnalyzerDetectsDeadSensorFlatlineAndGB18918Exceedance() {
        let base = Date(timeIntervalSince1970: 1_767_249_000)
        let flatSamples = (0..<8).map { idx in
            (time: base.addingTimeInterval(Double(idx) * 1800), value: 55.2)
        }
        let codLimit = SCADALimitPresets.presets(for: "出水 COD").first
        let report = AIOfflineRuleAnalyzer.detectCurveAnomalies(seriesName: "出水 COD", samples: flatSamples, limit: codLimit)
        XCTAssertTrue(report.hasDeadFlatline)
        XCTAssertEqual(report.exceedanceCount, 8)

        let health = AIOfflineRuleAnalyzer.analyzePlantReadings(
            plantName: "示范厂",
            readings: [
                .quality: [
                    .init(pointId: "1", name: "出水 COD", value: "58.4 mg/l", digital: false),
                    .init(pointId: "2", name: "出水 氨氮", value: "1.2 mg/l", digital: false)
                ]
            ]
        )
        XCTAssertEqual(health.exceeded.count, 1)
        XCTAssertEqual(health.normalCount, 1)
    }

    func testAIFaultMemoryMatchesRelevantPlantCases() {
        let pool = [
            AIFaultMemoryRecord(id: "1", unitId: "plant-a", plantName: "A厂", sectionName: "提升泵房",
                                equipmentName: "2#潜污泵", symptom: "电流突增跳闸伴随异响",
                                resolution: "清理叶轮缠绕纤维杂物后恢复正常", recordedAt: "2026-10-01"),
            AIFaultMemoryRecord(id: "2", unitId: "plant-a", plantName: "A厂", sectionName: "二沉池",
                                equipmentName: "刮泥机", symptom: "行车限位开关松动",
                                resolution: "紧固限位开关并复位", recordedAt: "2026-10-05"),
            AIFaultMemoryRecord(id: "3", unitId: "plant-b", plantName: "B厂", sectionName: "提升泵房",
                                equipmentName: "2#潜污泵", symptom: "电流突增跳闸",
                                resolution: "更换电容", recordedAt: "2026-10-08")
        ]
        let hits = AIFaultMemoryStore.matchCases(in: pool, unitId: "plant-a", query: "2#潜污泵电流偏高异响", limit: 2)
        XCTAssertEqual(hits.first?.id, "1")
        XCTAssertFalse(hits.contains { $0.unitId == "plant-b" })
    }

    func testDigitalPlantClassifiesStagesAndInterpolates24hTimeLapse() {
        XCTAssertEqual(DigitalPlantStore.classifyStage(for: "出水 COD"), .effluent)
        XCTAssertEqual(DigitalPlantStore.classifyStage(for: "好氧池溶解氧"), .biochemical)
        XCTAssertEqual(DigitalPlantStore.classifyStage(for: "液体PAC加药泵"), .advanced)
        XCTAssertEqual(DigitalPlantStore.classifyStage(for: "二沉池回流泵"), .clarifier)

        let t0 = Date(timeIntervalSince1970: 1_767_200_000)
        let t1 = t0.addingTimeInterval(3600)
        let series = [(time: t0, value: 10.0), (time: t1, value: 20.0)]
        let mid = DigitalPlantStore.interpolateValue(in: series, at: t0.addingTimeInterval(1800))
        XCTAssertEqual(mid, 15.0, accuracy: 0.001)
    }

    func testIronManHUDParsesSeverityTagsAccurately() {
        let sample = """
        [高危] 池面异常浮渣：生化池东侧堆积大量褐色粘稠泡沫
        [关注] 液位偏高：集水井接近高液位警戒线
        [正常] 安全护栏：现场照明与护栏完好
        """
        let tags = IronManHUDScanView.parseHUDTags(from: sample)
        XCTAssertEqual(tags.count, 3)
        XCTAssertEqual(tags[0].severity.label, "高危")
        XCTAssertEqual(tags[0].title, "池面异常浮渣")
        XCTAssertEqual(tags[2].severity.label, "正常")
        XCTAssertEqual(tags, IronManHUDScanView.parseHUDTags(from: sample))
    }

    func testVideoCatalogResolvesOnlineAndOfflineCameraStates() {
        let onlineCam = GenericRow(id: "c1", title: "二沉池", subtitle: "", status: "", raw: ["online": "1"])
        let offlineZero = GenericRow(id: "c2", title: "泵站1", subtitle: "", status: "", raw: ["online": "0"])
        let offlineText = GenericRow(id: "c3", title: "泵站2", subtitle: "", status: "", raw: ["statusName": "离线"])
        let unknownCam = GenericRow(id: "c4", title: "配电房", subtitle: "", status: "", raw: [:])

        XCTAssertEqual(VideoCatalogScreen.resolveOnlineState(onlineCam), true)
        XCTAssertEqual(VideoCatalogScreen.resolveOnlineState(offlineZero), false)
        XCTAssertEqual(VideoCatalogScreen.resolveOnlineState(offlineText), false)
        XCTAssertNil(VideoCatalogScreen.resolveOnlineState(unknownCam))
    }

    @MainActor
    private func makeNetwork() -> (Net, URLSession) {
        SessionStub.fixture = SessionFixture()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SessionStub.self]
        let session = URLSession(configuration: configuration)
        return (Net(session: session, base: "https://patrol-test.invalid"), session)
    }
}

private final class SessionFixture {
    private let lock = NSLock()
    private var requests = [0, 0, 0]

    var counts: [Int] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    func reply(to request: URLRequest) -> (Int, String) {
        lock.lock()
        defer { lock.unlock() }
        let path = request.url?.path ?? ""
        if path.hasSuffix("/j_spring_security_check") {
            requests[0] += 1
            let token = requests[0] == 1 ? "old-session" : "new-session"
            return (200, "{\"Access_Token\":\"\(token)\",\"res\":{\"id\":\"worker\",\"bizid\":\"plant\"}}")
        }
        if path.hasPrefix("/writes/") {
            requests[2] += 1
            return (401, "{}")
        }
        requests[1] += 1
        if path.hasSuffix("/persistent") { return (200, "{\"code\":10001}") }
        return request.value(forHTTPHeaderField: "token") == "new-session"
            ? (200, "{\"code\":1,\"rows\":[]}")
            : (401, "{}")
    }
}

private final class SessionStub: URLProtocol {
    static var fixture = SessionFixture()

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "patrol-test.invalid"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let (status, body) = Self.fixture.reply(to: request)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
