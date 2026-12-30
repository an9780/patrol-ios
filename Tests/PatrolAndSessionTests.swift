import CoreLocation
import Foundation
import UIKit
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
        XCTAssertEqual(cod.map(\.upper), [40])
        XCTAssertTrue(cod[0].isExceeded(by: 42.1))
        XCTAssertFalse(cod[0].isExceeded(by: 39.9))

        let nh3 = SCADALimitPresets.presets(for: "出水氨氮")
        XCTAssertEqual(nh3.map(\.upper), [5])

        let tp = SCADALimitPresets.presets(for: "出水总磷")
        XCTAssertEqual(tp.map(\.upper), [0.5])

        let tn = SCADALimitPresets.presets(for: "出水 TN")
        XCTAssertEqual(tn.map(\.upper), [15])

        // 已去除 SS / 悬浮物标准，且进水不提供排放超标预设
        XCTAssertTrue(SCADALimitPresets.presets(for: "出水 SS").isEmpty)
        XCTAssertTrue(SCADALimitPresets.presets(for: "出水悬浮物").isEmpty)
        XCTAssertTrue(SCADALimitPresets.presets(for: "进水 COD").isEmpty)
        XCTAssertTrue(SCADALimitPresets.presets(for: "进水氨氮").isEmpty)

        let ph = SCADALimitPresets.presets(for: "出水 PH")
        XCTAssertEqual(ph.first?.lower, 6.0)
        XCTAssertEqual(ph.first?.upper, 9.0)
        XCTAssertTrue(ph[0].isExceeded(by: 5.8))
        XCTAssertTrue(ph[0].isExceeded(by: 9.2))
        XCTAssertFalse(ph[0].isExceeded(by: 7.4))
    }

    func testVideoCatalogResolvesOnlineAndOfflineCameraStates() {
        let onlineCam = GenericRow(id: "c1", title: "二沉池", subtitle: "", status: "", raw: ["online": "1"])
        let offlineZero = GenericRow(id: "c2", title: "泵站1", subtitle: "", status: "", raw: ["online": "0"])
        let offlineText = GenericRow(id: "c3", title: "泵站2", subtitle: "", status: "", raw: ["statusName": "离线"])
        let activeEnabledOnly = GenericRow(id: "c5", title: "周界1", subtitle: "", status: "", raw: ["active": 1, "cameraIndexCode": "cam-1"])
        let activeOffline = GenericRow(id: "c6", title: "泵站3", subtitle: "", status: "", raw: ["active": 0])
        let activeBoolOff = GenericRow(id: "c7", title: "泵站4", subtitle: "", status: "", raw: ["active": false])
        let httpOnlyCam = GenericRow(id: "c8", title: "泵站5", subtitle: "", status: "", raw: ["active": 1, "url": "http://example.invalid/live"])
        let unknownCam = GenericRow(id: "c4", title: "配电房", subtitle: "", status: "", raw: [:])

        XCTAssertEqual(VideoCatalogScreen.resolveOnlineState(onlineCam), true)
        XCTAssertEqual(VideoCatalogScreen.resolveOnlineState(offlineZero), false)
        XCTAssertEqual(VideoCatalogScreen.resolveOnlineState(offlineText), false)
        XCTAssertNil(VideoCatalogScreen.resolveOnlineState(activeEnabledOnly))
        XCTAssertEqual(VideoCatalogScreen.resolveOnlineState(activeOffline), false)
        XCTAssertEqual(VideoCatalogScreen.resolveOnlineState(activeBoolOff), false)
        XCTAssertEqual(VideoCatalogScreen.resolveOnlineState(httpOnlyCam), false)
        XCTAssertNil(VideoCatalogScreen.resolveOnlineState(unknownCam))
    }

    func testCameraStreamAddressExtractsNestedDataAndInnerErrors() throws {
        let nestedJSON = #"{"code":"0","msg":"success","data":{"url":"rtsp://stream.example/nested/1"}}"#
        let url = try CameraStreamAddress.fromResponse(["code": 1, "result": nestedJSON], liveFallback: nil)
        XCTAssertEqual(url.absoluteString, "rtsp://stream.example/nested/1")

        let errJSON = #"{"code":"0x01b01301","msg":"设备离线或通道未启用"}"#
        XCTAssertThrowsError(try CameraStreamAddress.fromResponse(["code": 1, "result": errJSON], liveFallback: nil)) { error in
            XCTAssertEqual(error.localizedDescription, "设备离线或通道未启用")
        }
    }

    func testCameraMotionDetectorIgnoresClockAndExposureAndDetectsIntrusion() {
        let w = CameraMotionDetector.sampleWidth
        let h = CameraMotionDetector.sampleHeight
        let base = [UInt8](repeating: 100, count: w * h)

        // 1. Identical frame -> zero motion
        let same = CameraMotionDetector.compareLuma(previous: base, current: base, sensitivity: .medium)
        XCTAssertFalse(same.triggered)
        XCTAssertEqual(same.activeBlocks, 0)

        // 2. Top 14% ticking Hikvision timestamp clock changed -> ignored (zero false alarm)
        var clockChanged = base
        for y in 0..<Int(Double(h) * 0.14) {
            for x in (w / 2)..<w { clockChanged[y * w + x] = 250 }
        }
        let clockRes = CameraMotionDetector.compareLuma(previous: base, current: clockChanged, sensitivity: .high)
        XCTAssertFalse(clockRes.triggered)

        // 3. Global auto-exposure shift (+25 across entire frame) -> compensated & ignored
        let exposureShift = base.map { UInt8(min(255, Int($0) + 25)) }
        let expRes = CameraMotionDetector.compareLuma(previous: base, current: exposureShift, sensitivity: .medium)
        XCTAssertFalse(expRes.triggered)

        // 4. Localized person walking across mid-frame (~15% area) -> triggers alarm!
        var intrusion = base
        for y in 25..<65 {
            for x in 50..<95 { intrusion[y * w + x] = 210 }
        }
        let alarmRes = CameraMotionDetector.compareLuma(previous: base, current: intrusion, sensitivity: .medium)
        XCTAssertTrue(alarmRes.triggered)
        XCTAssertGreaterThanOrEqual(alarmRes.activeBlocks, 2)
        XCTAssertGreaterThan(alarmRes.score, 0.2)

        // 5. PNG IEND verifier & duration formatter
        let fakePNG = Data([0x89, 0x50, 0x4E, 0x47] + Array(repeating: UInt8(0x01), count: 20)
            + [0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82])
        XCTAssertTrue(CameraMP4Recorder.isCompletePNG(fakePNG))
        XCTAssertFalse(CameraMP4Recorder.isCompletePNG(Data([0x89, 0x50, 0x4E, 0x47, 0x00])))
        XCTAssertEqual(CameraMP4Recorder.formatDuration(75), "01:15")
    }

    @MainActor
    private func makeNetwork() -> (Net, URLSession) {
        SessionStub.fixture = SessionFixture()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SessionStub.self]
        let session = URLSession(configuration: configuration)
        return (Net(session: session, base: "https://patrol-test.invalid"), session)
    }

    @MainActor
    func testPhotoDraftDeduplicationAndEditGeometry() async {
        func makeSolidImage(size: CGSize, color: UIColor) -> UIImage {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
                color.setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
            }
        }

        let redImage = makeSolidImage(size: CGSize(width: 400, height: 200), color: .red)
        let blueImage = makeSolidImage(size: CGSize(width: 400, height: 200), color: .blue)

        let d1 = await UploadPhotoDraft.make(from: redImage, assetID: "asset-1")
        let d1DuplicateSameAsset = await UploadPhotoDraft.make(from: blueImage, assetID: "asset-1")
        let d1DuplicateSameBytes = await UploadPhotoDraft.make(from: redImage, assetID: nil)
        let d2 = await UploadPhotoDraft.make(from: blueImage, assetID: "asset-2")

        let batch = UploadPhotoDraft.deduplicate(
            incoming: [d1, d1DuplicateSameAsset, d1DuplicateSameBytes, d2],
            existing: []
        )
        XCTAssertEqual(batch.accepted.count, 2)
        XCTAssertEqual(batch.skipped, 2)

        let secondRound = UploadPhotoDraft.deduplicate(
            incoming: [d1DuplicateSameBytes, d2],
            existing: batch.accepted
        )
        XCTAssertEqual(secondRound.accepted.count, 0)
        XCTAssertEqual(secondRound.skipped, 2)

        let rotated = redImage.rotated90Clockwise()
        XCTAssertEqual(Int(rotated.size.width), 200)
        XCTAssertEqual(Int(rotated.size.height), 400)

        let cropped = redImage.cropped(normalizedRect: CGRect(x: 0.25, y: 0.0, width: 0.5, height: 0.5))
        XCTAssertEqual(Int(cropped.size.width), 200)
        XCTAssertEqual(Int(cropped.size.height), 100)

        let origDraft = await d1.withQualityMode(original: true)
        XCTAssertTrue(origDraft.useOriginalQuality)
        XCTAssertNotNil(origDraft.jpegData)
        XCTAssertEqual(origDraft.fingerprint, d1.fingerprint)

        let pixelated = redImage.pixelatedForMosaic()
        XCTAssertEqual(Int(pixelated.size.width), 400)
        let blurred = redImage.blurredForMosaic()
        XCTAssertEqual(Int(blurred.size.height), 200)

        let autoEnhanced = redImage.applyingEnhancement(.auto)
        XCTAssertEqual(Int(autoEnhanced.size.width), 400)
        XCTAssertEqual(Int(autoEnhanced.size.height), 200)
        let nightEnhanced = redImage.applyingEnhancement(.nightBoost)
        XCTAssertEqual(Int(nightEnhanced.size.width), 400)
        XCTAssertEqual(Int(nightEnhanced.size.height), 200)

        XCTAssertEqual(WeChatPhotoEditorView.TextStyle.plain.next, .outlined)
        XCTAssertEqual(WeChatPhotoEditorView.TextStyle.outlined.next, .solidPill)
        XCTAssertEqual(WeChatPhotoEditorView.TextStyle.solidPill.next, .softPill)
        XCTAssertEqual(WeChatPhotoEditorView.TextStyle.softPill.next, .engineeringCard)
        XCTAssertEqual(WeChatPhotoEditorView.TextStyle.engineeringCard.next, .plain)
        XCTAssertEqual(WeChatPhotoEditorView.currentTimestampText().count, 19)
    }

    @MainActor
    func testVLCAspectHelperAndFloatingPIPReturnFlow() async {
        XCTAssertEqual(
            VLCVideoAspectHelper.ratioString(fillScreen: true, containerSize: CGSize(width: 852, height: 393)),
            "852:393"
        )
        XCTAssertNil(VLCVideoAspectHelper.ratioString(fillScreen: false, containerSize: CGSize(width: 852, height: 393)))
        XCTAssertNil(VLCVideoAspectHelper.ratioString(fillScreen: true, containerSize: .zero))

        let landFit = VLCVideoAspectHelper.fitSize(videoSize: CGSize(width: 1920, height: 1080), inside: CGSize(width: 852, height: 393))
        XCTAssertEqual(landFit.height, 393, accuracy: 0.5)
        XCTAssertEqual(landFit.width, 393 * 16.0 / 9.0, accuracy: 0.5)
        let landStretch = VLCVideoAspectHelper.stretchTransform(fitSize: landFit, containerSize: CGSize(width: 852, height: 393), fillScreen: true)
        XCTAssertEqual(landStretch.a, 852.0 / landFit.width, accuracy: 0.005)
        XCTAssertEqual(landStretch.d, 1.0, accuracy: 0.005)
        XCTAssertEqual(
            VLCVideoAspectHelper.stretchTransform(fitSize: landFit, containerSize: CGSize(width: 852, height: 393), fillScreen: false),
            .identity
        )
        let portFit = VLCVideoAspectHelper.fitSize(videoSize: CGSize(width: 1920, height: 1080), inside: CGSize(width: 393, height: 393 * 9.0 / 16.0))
        XCTAssertEqual(
            VLCVideoAspectHelper.stretchTransform(fitSize: portFit, containerSize: CGSize(width: 393, height: 393 * 9.0 / 16.0), fillScreen: true),
            .identity
        )
    }

    @MainActor
    func testCode10002TriggersSilentSessionRecoveryAndRetriesRead() async throws {
        let (net, session) = makeNetwork()
        defer { session.invalidateAndCancel() }
        _ = try await net.login(user: "test-user", password: "test-password")
        let result = try await net.query("reads/code10002")
        XCTAssertTrue(Net.isOK(result))
        XCTAssertEqual(net.token, "new-session")
        XCTAssertEqual(SessionStub.fixture.counts, [2, 2, 0])
    }

    @MainActor
    func testSCADALimitStorePersistsAcrossRestartAndEvaluatesViolations() {
        let suiteName = "com.patrol.checkin.tests.scada.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store1 = SCADALimitStore(defaults: defaults, storageKey: "limits", namespaceProvider: { "https://test.local" })
        let limit = SCADALimitRange(lower: 1.0, upper: 4.0, label: "自定义")
        store1.setLimit(limit, forPointID: "pt-level-1", name: "当前液位")
        XCTAssertEqual(store1.limit(forPointID: "pt-level-1", name: "当前液位"), limit)

        // Simulate full app restart with fresh SCADALimitStore instance
        let store2 = SCADALimitStore(defaults: defaults, storageKey: "limits", namespaceProvider: { "https://test.local" })
        XCTAssertEqual(store2.limit(forPointID: "pt-level-1", name: "当前液位"), limit)

        XCTAssertEqual(SCADALimitStore.parseNumericValue("4.85 m"), 4.85)
        XCTAssertEqual(SCADALimitStore.parseNumericValue("0.88mg/L"), 0.88)
        XCTAssertEqual(SCADALimitStore.parseNumericValue("-1.5"), -1.5)
        XCTAssertNil(SCADALimitStore.parseNumericValue("2026-12-13"))
        XCTAssertNil(SCADALimitStore.parseNumericValue("--"))

        if case let .aboveUpper(val, bound, _)? = store2.evaluate(valueText: "4.85 m", pointID: "pt-level-1", name: "当前液位") {
            XCTAssertEqual(val, 4.85, accuracy: 0.001)
            XCTAssertEqual(bound, 4.0, accuracy: 0.001)
        } else {
            XCTFail("应触发超上限报警")
        }

        if case let .belowLower(val, bound, _)? = store2.evaluate(valueText: "0.75 m", pointID: "pt-level-1", name: "当前液位") {
            XCTAssertEqual(val, 0.75, accuracy: 0.001)
            XCTAssertEqual(bound, 1.0, accuracy: 0.001)
        } else {
            XCTFail("应触发低于下限报警")
        }

        XCTAssertNil(store2.evaluate(valueText: "2.79 m", pointID: "pt-level-1", name: "当前液位"))
        XCTAssertNil(store2.evaluate(valueText: "5.0", digital: true, pointID: "pt-level-1", name: "当前液位"))

        store2.setLimit(nil, forPointID: "pt-level-1", name: "当前液位")
        let store3 = SCADALimitStore(defaults: defaults, storageKey: "limits", namespaceProvider: { "https://test.local" })
        XCTAssertNil(store3.limit(forPointID: "pt-level-1", name: "当前液位"))
    }

    func testWorkOrderIssuerInfoResolvesDirectoryAndFlowInitiator() {
        let directory = ["402881e889ab1234567890abcdef1234": "黄彬威"]

        // 1. Opaque insuser ID resolved via user directory + ISO timestamp formatted to yyyy-MM-dd HH:mm
        let dispatchRow: [String: Any] = [
            "id": "ord-1",
            "insuser": "402881e889ab1234567890abcdef1234",
            "insdt": "2026-12-11T16:58:23",
            "contents": "下班前请测量药剂投加量"
        ]
        let resolvedFromDir = WorkOrderIssuerInfo.resolve(dicts: [dispatchRow], userDirectory: directory)
        XCTAssertEqual(resolvedFromDir.person, "黄彬威")
        XCTAssertEqual(resolvedFromDir.time, "2026-12-11 16:58")

        // 2. Opaque insuser ID without directory falls back to initiating flow record (never displays raw UUID)
        let resolvedFromFlow = WorkOrderIssuerInfo.resolve(
            dicts: [["insuser": "402881e889ab1234567890abcdef9999", "insdt": "1900-01-01 00:00:00"]],
            flowEntries: [
                (node: "审核", user: "李工", time: "2026-12-12 09:30:00"),
                (node: "调度发起", user: "张班长", time: "2026-12-11 17:10:00")
            ],
            userDirectory: [:]
        )
        XCTAssertEqual(resolvedFromFlow.person, "张班长")
        XCTAssertEqual(resolvedFromFlow.time, "2026-12-11 17:10")

        // 3. DispatchStore.fields surfaces both 下发人 and 下发时间
        let fields = DispatchStore.fields(for: dispatchRow, userDirectory: directory)
        XCTAssertEqual(fields.first { $0.0 == "下发人" }?.1, "黄彬威")
        XCTAssertEqual(fields.first { $0.0 == "下发时间" }?.1, "2026-12-11 16:58")
    }

    func testMonitoringSelectionStorePersistsPerPlantAndClearsCleanly() {
        let suiteName = "com.patrol.checkin.tests.monitor.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // First launch has no saved section -> defaults to grid ("")
        XCTAssertEqual(MonitoringSelectionStore.savedSection(for: "plant-A", server: "https://test.local", defaults: defaults), "")

        // Saving a section persists across launches and stays isolated per plant
        MonitoringSelectionStore.saveSection("bio-pool", for: "plant-A", server: "https://test.local", defaults: defaults)
        MonitoringSelectionStore.saveSection("blower-room", for: "plant-B", server: "https://test.local", defaults: defaults)
        XCTAssertEqual(MonitoringSelectionStore.savedSection(for: "plant-A", server: "https://test.local", defaults: defaults), "bio-pool")
        XCTAssertEqual(MonitoringSelectionStore.savedSection(for: "plant-B", server: "https://test.local", defaults: defaults), "blower-room")

        // Clearing returns plant-A to grid without touching plant-B
        MonitoringSelectionStore.saveSection("", for: "plant-A", server: "https://test.local", defaults: defaults)
        XCTAssertEqual(MonitoringSelectionStore.savedSection(for: "plant-A", server: "https://test.local", defaults: defaults), "")
        XCTAssertEqual(MonitoringSelectionStore.savedSection(for: "plant-B", server: "https://test.local", defaults: defaults), "blower-room")

        // Central group selection also persists per plant
        MonitoringSelectionStore.saveGroup("grp-1", for: "plant-A", server: "https://test.local", defaults: defaults)
        XCTAssertEqual(MonitoringSelectionStore.savedGroup(for: "plant-A", server: "https://test.local", defaults: defaults), "grp-1")
    }

    @MainActor
    func testFormOptionCachesStoreIsolateAndClearCleanly() {
        FaultReportSectionCache.shared.clear()
        ScheduleOptionsCache.shared.clear()
        defer {
            FaultReportSectionCache.shared.clear()
            ScheduleOptionsCache.shared.clear()
        }

        let secA = [FormOption(id: "s1", name: "生化池"), FormOption(id: "s2", name: "二沉池")]
        FaultReportSectionCache.shared.store(secA, for: "unit-A")
        XCTAssertEqual(FaultReportSectionCache.shared.sections(for: "unit-A")?.map(\.id), ["s1", "s2"])
        XCTAssertNil(FaultReportSectionCache.shared.sections(for: "unit-B"))

        let schedEntry = ScheduleOptionsCache.Entry(
            plants: [FormOption(id: "p1", name: "那霍镇")],
            reviewers: [FormOption(id: "u1", name: "黄彬威")],
            types: [FormOption(id: "t1", name: "药剂调整")]
        )
        ScheduleOptionsCache.shared.store(schedEntry, for: "unit-A")
        XCTAssertEqual(ScheduleOptionsCache.shared.entry(for: "unit-A")?.types.first?.name, "药剂调整")
        XCTAssertNil(ScheduleOptionsCache.shared.entry(for: "unit-B"))

        FaultReportSectionCache.shared.clear()
        ScheduleOptionsCache.shared.clear()
        XCTAssertNil(FaultReportSectionCache.shared.sections(for: "unit-A"))
        XCTAssertNil(ScheduleOptionsCache.shared.entry(for: "unit-A"))
    }

    func testWorkOrderIssuerResolvesSumitManAndSuppressesPlaceholderDates() {
        let row: [String: Any] = [
            "sumitMan": "u-99",
            "insdt": "1900-01-01 00:00:00",
            "submitTime": "2026-12-13T18:30:45"
        ]
        let info = WorkOrderIssuerInfo.resolve(dicts: [row], userDirectory: ["u-99": "陈工"])
        XCTAssertEqual(info.person, "陈工")
        XCTAssertEqual(info.time, "2026-12-13 18:30")
        XCTAssertEqual(WorkOrderIssuerInfo.cleanTimestamp("1900-01-01 00:00:00"), "")
        XCTAssertEqual(WorkOrderIssuerInfo.cleanTimestamp("0000-00-00 00:00:00"), "")
    }

    @MainActor
    func testSCADALimitCooldownAndPresetFalsePositiveExclusion() {
        let suiteName = "com.patrol.checkin.test.cooldown.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var clock = Date(timeIntervalSince1970: 1_700_000_000)
        let store = SCADALimitStore(
            defaults: defaults,
            storageKey: "limits",
            namespaceProvider: { "https://test.local" },
            cooldownInterval: 300,
            nowProvider: { clock }
        )
        store.setLimit(SCADALimitRange(lower: nil, upper: 50, label: "一级A"), forPointID: "p-cod", name: "出水COD")

        XCTAssertTrue(store.notifyIfNewlyExceeded([(pointID: "p-cod", name: "出水COD", valueText: "52.4 mg/L", digital: false)], playFeedback: false))
        // Repeated exceedance while still violated -> no spam
        clock = clock.addingTimeInterval(15)
        XCTAssertFalse(store.notifyIfNewlyExceeded([(pointID: "p-cod", name: "出水COD", valueText: "53.1 mg/L", digital: false)], playFeedback: false))
        // Recovers to normal, then oscillates back over limit 30s later -> suppressed by 5-min cooldown
        clock = clock.addingTimeInterval(15)
        XCTAssertFalse(store.notifyIfNewlyExceeded([(pointID: "p-cod", name: "出水COD", valueText: "49.5 mg/L", digital: false)], playFeedback: false))
        clock = clock.addingTimeInterval(30)
        XCTAssertFalse(store.notifyIfNewlyExceeded([(pointID: "p-cod", name: "出水COD", valueText: "50.8 mg/L", digital: false)], playFeedback: false))
        // After 5-min cooldown elapses & recovers & exceeds again -> alerts once
        clock = clock.addingTimeInterval(260)
        XCTAssertFalse(store.notifyIfNewlyExceeded([(pointID: "p-cod", name: "出水COD", valueText: "48.0 mg/L", digital: false)], playFeedback: false))
        clock = clock.addingTimeInterval(60)
        XCTAssertTrue(store.notifyIfNewlyExceeded([(pointID: "p-cod", name: "出水COD", valueText: "55.0 mg/L", digital: false)], playFeedback: false))

        // Preset false-positive exclusions
        XCTAssertTrue(SCADALimitPresets.presets(for: "好氧池MLSS").isEmpty)
        XCTAssertTrue(SCADALimitPresets.presets(for: "进水Phase电流").isEmpty)
        XCTAssertFalse(SCADALimitPresets.isPHName("ThreePhase电压"))
        XCTAssertTrue(SCADALimitPresets.isPHName("出水pH"))
        XCTAssertTrue(SCADALimitPresets.presets(for: "出水SS").isEmpty)
    }

    @MainActor
    func testCameraSystemSafetyGuardsAndMedianMotionDetection() async {
        // 1. VLCVideoAspectHelper finite / single-axis-zero / clamp safety
        XCTAssertNil(VLCVideoAspectHelper.ratioString(fillScreen: true, containerSize: CGSize(width: CGFloat.infinity, height: 393)))
        XCTAssertNil(VLCVideoAspectHelper.ratioString(fillScreen: true, containerSize: CGSize(width: CGFloat.nan, height: 393)))
        let zeroHeightFit = VLCVideoAspectHelper.fitSize(videoSize: CGSize(width: 1920, height: 0), inside: CGSize(width: 800, height: 450))
        XCTAssertEqual(zeroHeightFit.width, 800, accuracy: 0.5)
        XCTAssertEqual(zeroHeightFit.height, 450, accuracy: 0.5)
        XCTAssertEqual(VLCVideoAspectHelper.fitSize(videoSize: CGSize(width: 1920, height: 1080), inside: CGSize(width: CGFloat.nan, height: 400)), .zero)
        let extremeStretch = VLCVideoAspectHelper.stretchTransform(
            fitSize: CGSize(width: 100, height: 100),
            containerSize: CGSize(width: 1200, height: 100),
            fillScreen: true
        )
        XCTAssertEqual(extremeStretch.a, 4.0, accuracy: 0.001)
        XCTAssertEqual(
            VLCVideoAspectHelper.stretchTransform(fitSize: CGSize(width: CGFloat.nan, height: 100), containerSize: CGSize(width: 800, height: 400), fillScreen: true),
            .identity
        )

        // 2. Median-based CameraMotionDetector handles large (~36%) foreground vehicle/person without mean-shift suppression
        let w = CameraMotionDetector.sampleWidth
        let h = CameraMotionDetector.sampleHeight
        let base = [UInt8](repeating: 90, count: w * h)
        var largeObject = base
        for y in 20..<75 {
            for x in 15..<115 { largeObject[y * w + x] = 205 }
        }
        let largeRes = CameraMotionDetector.compareLuma(previous: base, current: largeObject, sensitivity: .low)
        XCTAssertTrue(largeRes.triggered)
        XCTAssertGreaterThanOrEqual(largeRes.activeBlocks, 6)

        // Global uniform exposure jump (+35) still cleanly rejected by median compensation
        let uniformShift = base.map { UInt8(min(255, Int($0) + 35)) }
        XCTAssertFalse(CameraMotionDetector.compareLuma(previous: base, current: uniformShift, sensitivity: .high).triggered)

        // Full-frame IR-cut brightness jump (+80 across 85% of frame) is still cleanly rejected
        var irCutJump = base.map { UInt8(min(255, Int($0) + 80)) }
        for y in 0..<h {
            for x in 0..<Int(Double(w) * 0.15) { irCutJump[y * w + x] = base[y * w + x] }
        }
        XCTAssertFalse(CameraMotionDetector.compareLuma(previous: base, current: irCutJump, sensitivity: .high).triggered)
    }

    func testRTSPStreamProberParsesResponsesSDPInterleavedRTPAndDigestAuth() throws {
        // 1. Clean URI strips credentials while keeping path & query
        let credURL = try XCTUnwrap(URL(string: "rtsp://admin:pass123@10.0.0.5:554/openUrl/abc?t=1"))
        XCTAssertEqual(RTSPStreamProber.cleanRequestURI(from: credURL), "rtsp://10.0.0.5:554/openUrl/abc?t=1")

        // 2. Parse DESCRIBE 200 OK with SDP and extract m=video control track (ignoring audio track)
        let sdp = [
            "v=0",
            "o=- 1 1 IN IP4 10.0.0.5",
            "a=control:*",
            "m=audio 0 RTP/AVP 8",
            "a=control:trackID=2",
            "m=video 0 RTP/AVP 96",
            "a=rtpmap:96 H264/90000",
            "a=control:trackID=1"
        ].joined(separator: "\r\n") + "\r\n"
        let rawResp = "RTSP/1.0 200 OK\r\nCSeq: 1\r\nContent-Base: rtsp://10.0.0.5:554/openUrl/abc/\r\nContent-Length: \(sdp.utf8.count)\r\n\r\n\(sdp)"
        var buf = Data(rawResp.utf8)
        let parsed = try XCTUnwrap(RTSPStreamProber.consumeNextResponse(from: &buf))
        XCTAssertEqual(parsed.response.statusCode, 200)
        XCTAssertFalse(parsed.sawVideoRTP)
        XCTAssertTrue(buf.isEmpty)

        let base = try XCTUnwrap(URL(string: parsed.response.headers["content-base"] ?? ""))
        let track = RTSPStreamProber.extractVideoTrackControl(fromSDP: parsed.response.body, baseURL: base)
        XCTAssertTrue(track.hasVideo)
        XCTAssertEqual(track.trackURL.absoluteString, "rtsp://10.0.0.5:554/openUrl/abc/trackID=1")

        // 3. Parse Session & Transport interleaved channel
        XCTAssertEqual(RTSPStreamProber.parseSessionID(from: "987654321;timeout=60"), "987654321")
        XCTAssertEqual(RTSPStreamProber.parseInterleavedRTPChannel(from: "RTP/AVP/TCP;unicast;interleaved=2-3"), 2)

        // 4. Interleaved RTP video packet arriving ahead of PLAY 200 OK is detected cleanly
        var mixed = Data([0x24, 0x00, 0x00, 0x10]) + Data(repeating: 0x80, count: 16)
        mixed.append(Data("RTSP/1.0 200 OK\r\nCSeq: 3\r\n\r\n".utf8))
        let playParsed = try XCTUnwrap(RTSPStreamProber.consumeNextResponse(from: &mixed, videoRTPChannel: 0))
        XCTAssertEqual(playParsed.response.statusCode, 200)
        XCTAssertTrue(playParsed.sawVideoRTP)

        // 5. Interleaved RTCP (ch 1) followed by video RTP (ch 0)
        var mediaBuf = Data([0x24, 0x01, 0x00, 0x08]) + Data(repeating: 0xAA, count: 8)
        mediaBuf.append(Data([0x24, 0x00, 0x00, 0x14]) + Data(repeating: 0xBB, count: 20))
        let p1 = try XCTUnwrap(RTSPStreamProber.consumeInterleavedPacket(from: &mediaBuf))
        XCTAssertEqual(p1.channel, 1)
        XCTAssertEqual(p1.payloadLength, 8)
        let p2 = try XCTUnwrap(RTSPStreamProber.consumeInterleavedPacket(from: &mediaBuf))
        XCTAssertEqual(p2.channel, 0)
        XCTAssertEqual(p2.payloadLength, 20)

        // 5b. Stray 'R' byte ahead of interleaved '$' packet does not stall parsing
        var strayBuf = Data([0x52, 0x24, 0x00, 0x00, 0x06]) + Data(repeating: 0xCC, count: 6)
        let p3 = try XCTUnwrap(RTSPStreamProber.consumeInterleavedPacket(from: &strayBuf))
        XCTAssertEqual(p3.channel, 0)
        XCTAssertEqual(p3.payloadLength, 6)

        // 6. Basic & Digest Authorization header builders (including incremented nc)
        let basic = RTSPStreamProber.buildAuthorizationHeader(
            wwwAuthenticate: "Basic realm=\"Hikvision\"",
            method: "DESCRIBE",
            uri: "rtsp://10.0.0.5:554/stream",
            user: "admin",
            password: "secret"
        )
        XCTAssertEqual(basic, "Basic YWRtaW46c2VjcmV0")

        let digest = try XCTUnwrap(RTSPStreamProber.buildAuthorizationHeader(
            wwwAuthenticate: #"Digest realm="IP Camera", nonce="abc12345", qop="auth""#,
            method: "DESCRIBE",
            uri: "rtsp://10.0.0.5:554/stream",
            user: "admin",
            password: "secret"
        ))
        XCTAssertTrue(digest.hasPrefix("Digest username=\"admin\""))
        XCTAssertTrue(digest.contains("realm=\"IP Camera\""))
        XCTAssertTrue(digest.contains("nonce=\"abc12345\""))
        XCTAssertTrue(digest.contains("nc=00000001"))
        XCTAssertTrue(digest.contains("response=\""))

        let digest2 = try XCTUnwrap(RTSPStreamProber.buildAuthorizationHeader(
            wwwAuthenticate: #"Digest realm="IP Camera", nonce="abc12345", qop="auth""#,
            method: "SETUP",
            uri: "rtsp://10.0.0.5:554/stream/trackID=1",
            user: "admin",
            password: "secret",
            nonceCount: 2
        ))
        XCTAssertTrue(digest2.contains("nc=00000002"))
    }

    @MainActor
    func testAlarmPlantResolutionCategoryLocalizationAndHiddenStorePersistence() {
        let orgs = [
            OrgUnit(id: "p1", name: "那霍镇水质净化厂", type: "W", depth: 1),
            OrgUnit(id: "p2", name: "望夫镇水质净化厂", type: "W", depth: 1)
        ]
        let nestedRow: [String: Any] = [
            "id": "alm-1",
            "unit": ["id": "p2", "name": "望夫镇水质净化厂"],
            "processSection": ["sname": "出水池"],
            "alarmTypeLv1": "unchange"
        ]
        XCTAssertEqual(
            AlarmStore.resolvePlantName(nestedRow, orgUnits: orgs, fallbackPlantName: "那霍镇水质净化厂", isAggregateUnit: true),
            "望夫镇水质净化厂"
        )
        XCTAssertEqual(AlarmStore.resolveSectionName(nestedRow), "出水池")
        XCTAssertEqual(AlarmStore.categoryDisplayName(nestedRow), "断流/数据不变")

        let idOnlyRow: [String: Any] = ["id": "alm-2", "unitId": "p1", "alarmTypeLv1": "pro"]
        XCTAssertEqual(
            AlarmStore.resolvePlantName(idOnlyRow, orgUnits: orgs, fallbackPlantName: "", isAggregateUnit: true),
            "那霍镇水质净化厂"
        )
        XCTAssertEqual(AlarmStore.categoryDisplayName(idOnlyRow), "水质水量")

        let fallbackRow: [String: Any] = ["id": "alm-3", "alarmType": "COMMU"]
        XCTAssertEqual(
            AlarmStore.resolvePlantName(fallbackRow, orgUnits: orgs, fallbackPlantName: "那霍镇水质净化厂", isAggregateUnit: false),
            "那霍镇水质净化厂"
        )
        XCTAssertEqual(AlarmStore.categoryDisplayName(fallbackRow), "通讯")

        let suiteName = "com.patrol.checkin.tests.alarmHidden.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store1 = AlarmHiddenStore(defaults: defaults, namespaceProvider: { "ns-test" })
        XCTAssertEqual(store1.hiddenCount, 0)
        store1.hide("alm-1")
        store1.hideMany(["alm-2", "alm-1"])
        XCTAssertEqual(store1.hiddenCount, 2)
        XCTAssertTrue(store1.isHidden("alm-1"))
        XCTAssertTrue(store1.isHidden("alm-2"))

        // Persists across restart
        let store2 = AlarmHiddenStore(defaults: defaults, namespaceProvider: { "ns-test" })
        XCTAssertEqual(store2.hiddenCount, 2)
        XCTAssertTrue(store2.isHidden("alm-2"))

        store2.restoreAll()
        XCTAssertEqual(store2.hiddenCount, 0)
        XCTAssertFalse(store2.isHidden("alm-1"))
    }

    func testPlantReadingIconClassificationCoversAllCategoriesAndEquipmentTypes() {
        // 水质各项指标各自独立配色与化学缩写
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "出水 COD").kind, .cod)
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "出水 COD").content, .glyph("COD"))
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "出水 PH").kind, .ph)
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "出水 PH").content, .glyph("pH"))
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "出水氨氮").kind, .nh3)
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "出水氨氮").content, .glyph("NH₃"))
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "出水 TN").kind, .tn)
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "出水 TP").kind, .tp)
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "好氧池溶解氧").kind, .doValue)
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "生化池污泥浓度").kind, .ss)

        // 水量与仪表遥测（仪表优先于设备名）
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "今日进水累计", isWaterVolume: true).kind, .waterVolume)
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "进水瞬时流量", isWaterVolume: true).kind, .flowRate)
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "集水池液位").kind, .level)
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "1#鼓风机频率").kind, .frequency)
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "1#进水池提升泵电流").kind, .electrical)
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "鼓风机出口压力").kind, .pressure)
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "1#鼓风机轴承温度").kind, .temperature)

        // 设备开关量：彻底区分泵/风机/机械/阀门与故障监测，不再千篇一律 Eqp
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "1#进水池提升泵运行").kind, .pump)
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "1#进水池提升泵故障").kind, .faultChannel)
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "1#鼓风机运行").kind, .blower)
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "1#鼓风机故障").kind, .faultChannel)
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "1#鼓风机变频器故障").kind, .faultChannel)
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "1#提升泵绕组超温报警").kind, .faultChannel)
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "粗格栅运行").kind, .mechanical)
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "进水泵房粗格栅运行").kind, .mechanical)
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "曝气沉砂池提升泵运行").kind, .pump)
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "COD分析仪故障").kind, .faultChannel)
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "电度累计量").kind, .electrical)
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "今日进水累计", isWaterVolume: false).kind, .waterVolume)
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "出水 BOD").kind, .bod)
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "出水硝态氮").kind, .tn)
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "曝气风压").kind, .pressure)
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "叠螺脱水机运行").kind, .mechanical)
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "进水电动阀远程").kind, .valve)
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "系统就地控制").kind, .controlMode)
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "未命名设备状态").kind, .genericEquipment)

        // 开关量 LED 极性校验：超温/报警/过载/急停等故障通道 0=正常灰、1=报警红/橙，严禁反转
        let overheatOk = PlantReadingValue.digitalStatus(name: "1#提升泵绕组超温报警", value: "0")
        XCTAssertFalse(overheatOk.active)
        XCTAssertEqual(overheatOk.label, "正常")
        let overheatAlarm = PlantReadingValue.digitalStatus(name: "1#提升泵绕组超温报警", value: "1")
        XCTAssertTrue(overheatAlarm.active)
        XCTAssertEqual(overheatAlarm.label, "故障报警")
        let mildWarn = PlantReadingValue.digitalStatus(name: "1#加药泵需维护警告", value: "1")
        XCTAssertTrue(mildWarn.active)
        XCTAssertEqual(mildWarn.label, "预警")
        let pumpStop = PlantReadingValue.digitalStatus(name: "1#进水池提升泵运行", value: "0")
        XCTAssertTrue(pumpStop.active)
        XCTAssertEqual(pumpStop.label, "停止")
        let pumpRun = PlantReadingValue.digitalStatus(name: "1#进水池提升泵运行", value: "1")
        XCTAssertTrue(pumpRun.active)
        XCTAssertEqual(pumpRun.label, "运行")
    }

    @MainActor
    func testRemoteAttachmentGalleryClassificationDeduplicationAndDiskLRU() throws {
        // 1. Image vs document classification (checks filename AND filepath fallback)
        XCTAssertTrue(RemoteAttachmentItem.isImageFile(filename: "IMG_20261214_093719.jpg", path: "/a/b"))
        XCTAssertTrue(RemoteAttachmentItem.isImageFile(filename: "现场照片", path: "/2026/sv30_60min.JPEG"))
        XCTAssertTrue(RemoteAttachmentItem.isImageFile(filename: "photo.HEIC", path: "/2026/photo.HEIC"))
        XCTAssertFalse(RemoteAttachmentItem.isImageFile(filename: "操作规程.pdf", path: "/doc/a.pdf"))
        XCTAssertFalse(RemoteAttachmentItem.isImageFile(filename: "台账.xlsx", path: "/doc/b.xlsx"))

        // 2. Deduplication across flow steps keeps chronological order and jumps to tapped index
        let img1 = RemoteAttachmentItem(source: .taskMaterial(path: "2026/1.jpg"), filename: "1.jpg", subtitle: "调度分析")
        let img2 = RemoteAttachmentItem(source: .taskMaterial(path: "2026/2.jpg"), filename: "2.jpg", subtitle: "调度分析")
        let pdf1 = RemoteAttachmentItem(source: .taskMaterial(path: "2026/spec.pdf"), filename: "spec.pdf", subtitle: "调度分析")
        let img1Dup = RemoteAttachmentItem(source: .taskMaterial(path: "2026/1.jpg"), filename: "1.jpg", subtitle: "执行审核")
        let img3 = RemoteAttachmentItem(source: .taskMaterial(path: "2026/3.png"), filename: "3.png", subtitle: "执行审核")

        let deduped = RemoteAttachmentItem.deduplicatedImages(from: [img1, img2, pdf1, img1Dup, img3])
        XCTAssertEqual(deduped.count, 3)
        XCTAssertEqual(deduped.map(\.filename), ["1.jpg", "2.jpg", "3.png"])

        let session = try XCTUnwrap(AttachmentGallerySession.make(items: [img1, img2, pdf1, img1Dup, img3], tapped: img3))
        XCTAssertEqual(session.items.count, 3)
        XCTAssertEqual(session.initialIndex, 2)

        // 3. Disk cache round-trip + ImageIO downsampling + LRU eviction
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("att-cache-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let cache = AttachmentMediaCache(cacheDirectory: tempRoot, maxDiskBytes: 2500)
        let url1 = cache.diskFileURL(for: img1)
        let url2 = cache.diskFileURL(for: img2)
        try FileManager.default.createDirectory(at: url1.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: url2.deletingLastPathComponent(), withIntermediateDirectories: true)

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 200, height: 200), format: format)
        let imgData = try XCTUnwrap(renderer.image { ctx in
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 200))
        }.jpegData(compressionQuality: 0.9))
        try imgData.write(to: url1)
        let newerBytes = Data(repeating: 0xAB, count: 1400)
        try newerBytes.write(to: url2)

        // Make url1 older than url2 so LRU evicts url1 first while keeping url2 below 80% target
        let oldDate = Date(timeIntervalSinceNow: -3600)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: url1.path)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: url1.deletingLastPathComponent().path)
        XCTAssertNotNil(cache.cachedFileURL(for: img1))

        let thumb = try XCTUnwrap(AttachmentMediaCache.downsampleImage(at: url1, maxPixelSize: 80))
        XCTAssertLessThanOrEqual(max(thumb.size.width, thumb.size.height), 82)

        let trimCap = Int64(imgData.count) + Int64(newerBytes.count) - 100
        AttachmentMediaCache.trimDiskCache(at: tempRoot, maxBytes: max(1850, trimCap))
        XCTAssertNil(cache.cachedFileURL(for: img1))
        XCTAssertNotNil(cache.cachedFileURL(for: img2))
    }

    func testAuditRegressionsPasswordLongChinesePlantFaultKeywordsAndGenericRow() {
        // 1. ChangePasswordScreen accepts underscore and rejects whitespace/non-ASCII
        XCTAssertTrue(ChangePasswordScreen.isValidPassword("Abc_1234"))
        XCTAssertTrue(ChangePasswordScreen.isValidPassword("Patrol!2026"))
        XCTAssertFalse(ChangePasswordScreen.isValidPassword("Abc 1234"))
        XCTAssertFalse(ChangePasswordScreen.isValidPassword("Abc\n1234"))
        XCTAssertFalse(ChangePasswordScreen.isValidPassword("Abc12345"))
        XCTAssertFalse(ChangePasswordScreen.isValidPassword("abc_1234"))
        XCTAssertFalse(ChangePasswordScreen.isValidPassword("ABC_1234"))
        XCTAssertFalse(ChangePasswordScreen.isValidPassword("Abc_123"))

        // 2. AlarmStore preserves long (24+ char) Chinese plant names instead of treating them as opaque IDs
        let longPlant = "茂名市电白区那霍镇农村生活污水处理及水质净化示范中心厂"
        let longPlantRow: [String: Any] = ["id": "alm-long", "unitName": longPlant]
        XCTAssertEqual(
            AlarmStore.resolvePlantName(longPlantRow, orgUnits: [], fallbackPlantName: "", isAggregateUnit: true),
            longPlant
        )

        // 3. Expanded fault keywords in PlantReadingValue.digitalStatus
        for name in ["1#泵电机过热告警", "2#泵密封渗漏", "进线断相检测"] {
            let normal = PlantReadingValue.digitalStatus(name: name, value: "0")
            XCTAssertFalse(normal.active, "0 应表示正常: \(name)")
            let triggered = PlantReadingValue.digitalStatus(name: name, value: "1")
            XCTAssertTrue(triggered.active, "1 应触发故障/告警: \(name)")
        }

        // 4. GenericRow deduplicates title/subtitle, supports lowercase equipmentname, cleans placeholder dates, preserves non-ISO T
        let eqRow = GenericRow.from([
            "id": "eq-1",
            "equipmentname": "1#提升泵",
            "insdt": "1900-01-01 00:00:00",
            "remark": "2026年Test运行正常"
        ], index: 0)
        XCTAssertEqual(eqRow.title, "1#提升泵")
        XCTAssertEqual(eqRow.subtitle, "2026年Test运行正常")

        let isoRow = GenericRow.from(["id": "r-2", "title": "工艺单", "insdt": "2026-12-14T08:30:59"], index: 1)
        XCTAssertEqual(isoRow.subtitle, "2026-12-14 08:30")
    }

    @MainActor
    func testPhase2NumericInputParserUnitNormalizationAndUserDirectoryBatchLearn() {
        // 1. NumericInputParser handles Chinese/fullwidth digits, punctuation, commas, Unicode minus & rejects malformed tokens
        XCTAssertEqual(NumericInputParser.parseSignedBound("６。５"), 6.5)
        XCTAssertEqual(NumericInputParser.parseSignedBound("１００．２５"), 100.25)
        XCTAssertEqual(NumericInputParser.parseSignedBound("1,250.50"), 1250.5)
        XCTAssertEqual(NumericInputParser.parseSignedBound("　３５０　"), 350.0)
        XCTAssertEqual(NumericInputParser.parseSignedBound("−3.5"), -3.5)
        XCTAssertEqual(NumericInputParser.parseSignedBound("－12.5"), -12.5)
        XCTAssertEqual(NumericInputParser.parseSignedBound("0"), 0.0)
        for bad in ["", " ", "-", ".", "NaN", "nan", "Inf", "-infinity", "0x10", "1e5", "1.2.3", "abc"] {
            XCTAssertNil(NumericInputParser.parseSignedBound(bad), "Should reject invalid bound: \(bad)")
        }

        XCTAssertEqual(NumericInputParser.parseNonNegativeCurrency("0"), 0.0)
        XCTAssertEqual(NumericInputParser.parseNonNegativeCurrency("１，２８０。５０"), 1280.5)
        XCTAssertNil(NumericInputParser.parseNonNegativeCurrency("-1"))
        XCTAssertNil(NumericInputParser.parseNonNegativeCurrency("NaN"))

        XCTAssertEqual(NumericInputParser.parseNonNegativeInt("0"), 0)
        XCTAssertEqual(NumericInputParser.parseNonNegativeInt("４２"), 42)
        XCTAssertNil(NumericInputParser.parseNonNegativeInt("1.5"))
        XCTAssertNil(NumericInputParser.parseNonNegativeInt("-3"))

        // 2. PlantReadingValue unit normalization preserves displayValue contract
        XCTAssertEqual(PlantReadingValue.normalizeUnit("m3/h"), "m³/h")
        XCTAssertEqual(PlantReadingValue.normalizeUnit("m3"), "m³")
        XCTAssertEqual(PlantReadingValue.normalizeUnit("mg/l"), "mg/L")
        XCTAssertEqual(PlantReadingValue.displayValue("1.86340000001mg/l"), "1.8634mg/l")
        XCTAssertEqual(PlantReadingValue.withUnit("12.5", unit: "mg/l"), "12.5 mg/L")

        // 3. UserDirectoryCache.learn(pairs:) batches valid human names and filters opaque IDs
        let suiteName = "com.patrol.checkin.tests.userdir.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let dir = UserDirectoryCache(defaults: defaults, storagePrefix: "test.userdir.")
        dir.learn(pairs: [
            (id: "u-1", name: "黄彬威"),
            (id: "u-2", name: "402881e889ab1234567890abcdef1234"),
            (id: "", name: "空编号"),
            (id: "u-3", name: "陈工")
        ])
        XCTAssertEqual(dir.namesByID["u-1"], "黄彬威")
        XCTAssertEqual(dir.namesByID["u-3"], "陈工")
        XCTAssertNil(dir.namesByID["u-2"])
    }

    @MainActor
    func testV125FeaturesRemovalRatesComplianceSLAReplayMarkersGeometryAndOfflineKB() throws {
        // 1. Feature 【1】: HomePlantReadings.computeRemovalRates + HomeStore.formatShiftBrief
        let qualityRows: [HomePlantReadings.Reading] = [
            .init(pointId: "in-cod", name: "进水 COD", value: "200 mg/L", digital: false),
            .init(pointId: "out-cod", name: "出水 COD", value: "20 mg/L", digital: false),
            .init(pointId: "in-nh3", name: "入水氨氮", value: "30 mg/L", digital: false),
            .init(pointId: "out-nh3", name: "出水氨氮", value: "1.5 mg/L", digital: false),
            .init(pointId: "in-tp", name: "进水总磷", value: "0 mg/L", digital: false),
            .init(pointId: "out-tp", name: "出水总磷", value: "0.2 mg/L", digital: false)
        ]
        let rates = HomePlantReadings.computeRemovalRates(from: qualityRows)
        XCTAssertEqual(rates.map(\.id), ["cod", "nh3"])
        XCTAssertEqual(rates.first?.percent ?? 0, 90.0, accuracy: 0.01)
        XCTAssertEqual(rates.last?.percent ?? 0, 95.0, accuracy: 0.01)

        let brief = HomeStore.formatShiftBrief(
            plantName: "那霍镇水质净化厂",
            date: "2026-12-14",
            flowInstant: "120 m³/h",
            flowYesterday: "2850 m³",
            flowMonth: "42000 m³",
            submitted: 3,
            total: 4,
            activeAlarmCount: 1,
            pendingOrderCount: 2,
            snapshot: nil
        )
        XCTAssertTrue(brief.contains("那霍镇水质净化厂"))
        XCTAssertTrue(brief.contains("120 m³/h"))
        XCTAssertTrue(brief.contains("3/4"))

        // 2. Feature 【3】: SCADAComplianceMetrics + HistoryChartMath extreme values
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let limit = SCADALimitRange(lower: 6.0, upper: 9.0, label: "国标")
        let scadaSamples: [(time: Date, value: Double)] = [
            (t0, 7.0),
            (t0.addingTimeInterval(600), 9.5),
            (t0.addingTimeInterval(1200), 9.8),
            (t0.addingTimeInterval(1800), 7.2)
        ]
        let compliance = SCADAComplianceMetrics.compute(samples: scadaSamples, limit: limit)
        XCTAssertEqual(compliance.sampleCount, 4)
        XCTAssertEqual(compliance.exceededCount, 2)
        XCTAssertEqual(compliance.episodeCount, 1)
        XCTAssertEqual(compliance.complianceRate, 50.0, accuracy: 0.1)
        XCTAssertGreaterThan(compliance.exceededDuration, 0)
        XCTAssertEqual(compliance.trendDelta ?? 0, 0.2, accuracy: 0.001)

        // 3. Feature 【10】: WorkOrderIssuerInfo.elapsedDurationText & overdueDays
        let refDate = try XCTUnwrap(WorkOrderIssuerInfo.parseFlexibleDate("2026-12-14 15:30:00"))
        XCTAssertEqual(WorkOrderIssuerInfo.elapsedDurationText(from: "2026-12-14 13:15:00", now: refDate), "2时15分")
        XCTAssertEqual(WorkOrderIssuerInfo.elapsedDurationText(from: "2026-12-12 10:30:00", now: refDate), "2天5时")
        XCTAssertEqual(WorkOrderIssuerInfo.elapsedDurationText(from: "1900-01-01 00:00:00", now: refDate), "")
        XCTAssertEqual(WorkOrderIssuerInfo.overdueDays(deadlineRaw: "2026-12-11", comparedTo: refDate), 3)
        XCTAssertEqual(WorkOrderIssuerInfo.overdueDays(deadlineRaw: "2026-12-14", comparedTo: refDate), 0)
        XCTAssertNil(WorkOrderIssuerInfo.overdueDays(deadlineRaw: "1900-01-01", comparedTo: refDate))

        // 4. Shift.parseTime midnight/24:00/fractional ISO & Net.objectRows / PlantReadingValue non-finite safety
        let midnight24 = try XCTUnwrap(Shift.parseTime("2026-12-14 24:00:00"))
        let nextDay00 = try XCTUnwrap(Shift.parseTime("2026-12-15 00:00:00"))
        XCTAssertEqual(midnight24.timeIntervalSince1970, nextDay00.timeIntervalSince1970, accuracy: 1.0)
        XCTAssertNotNil(Shift.parseTime("2026-12-14T08:30:00.123Z"))
        XCTAssertNil(Shift.parseTime("1900-01-01 00:00:00"))
        let mixedRows: [Any] = [["id": "1"], "skip", ["id": "2"]]
        XCTAssertEqual(Net.objectRows(mixedRows)?.count, 2)
        XCTAssertEqual(PlantReadingValue.clean("Infinity"), "")
        XCTAssertEqual(PlantReadingValue.clean("NaN"), "")

        // 5. Feature 【5】 CameraReplayMotionMarkers.computeMarkers (coalescing + clamping + empty span)
        let replayStart = t0
        let replayEnd = t0.addingTimeInterval(3600)
        let motionEvents: [CameraMotionEvent] = [
            .init(id: "e1", cameraKey: "c1", cameraTitle: "大门口", timestamp: replayStart.addingTimeInterval(300), intensityPercent: 45, imageFileName: "1.jpg", clipFileName: nil, clipDurationSeconds: nil, unread: true),
            .init(id: "e2", cameraKey: "c1", cameraTitle: "大门口", timestamp: replayStart.addingTimeInterval(315), intensityPercent: 72, imageFileName: "2.jpg", clipFileName: nil, clipDurationSeconds: nil, unread: true),
            .init(id: "e3", cameraKey: "c1", cameraTitle: "大门口", timestamp: replayStart.addingTimeInterval(1800), intensityPercent: 60, imageFileName: "3.jpg", clipFileName: nil, clipDurationSeconds: nil, unread: false),
            .init(id: "e-out", cameraKey: "c1", cameraTitle: "大门口", timestamp: replayEnd.addingTimeInterval(600), intensityPercent: 90, imageFileName: "4.jpg", clipFileName: nil, clipDurationSeconds: nil, unread: false)
        ]
        let markers = CameraReplayMotionMarkers.computeMarkers(events: motionEvents, start: replayStart, end: replayEnd)
        XCTAssertEqual(markers.count, 2)
        XCTAssertEqual(markers[0].count, 2)
        XCTAssertEqual(markers[0].peakIntensityPercent, 72)
        XCTAssertEqual(markers[1].fraction, 0.5, accuracy: 0.01)
        XCTAssertTrue(CameraReplayMotionMarkers.computeMarkers(events: motionEvents, start: replayEnd, end: replayStart).isEmpty)

        // 6. Feature 【5】 UploadPhotoDraft.formattedByteSize
        XCTAssertEqual(UploadPhotoDraft.formattedByteSize(512 * 1024), "512KB")
        XCTAssertEqual(UploadPhotoDraft.formattedByteSize(2_621_440), "2.5MB")
        XCTAssertEqual(UploadPhotoDraft.formattedByteSize(0), "")

        // 7. PipelineGeometry.sanitizeCoordinate (zero/NaN rejection + swapped lat/lon auto-fix)
        XCTAssertNil(PipelineGeometry.sanitizeCoordinate(CLLocationCoordinate2D(latitude: 0, longitude: 0)))
        XCTAssertNil(PipelineGeometry.sanitizeCoordinate(CLLocationCoordinate2D(latitude: .nan, longitude: 111.0)))
        let swapped = try XCTUnwrap(PipelineGeometry.sanitizeCoordinate(CLLocationCoordinate2D(latitude: 111.2, longitude: 21.6)))
        XCTAssertEqual(swapped.latitude, 21.6, accuracy: 0.001)
        XCTAssertEqual(swapped.longitude, 111.2, accuracy: 0.001)

        // 8. Feature 【19】 KnowledgeOfflineCache persistence, favorite toggle & session clear
        let kbSuite = "com.patrol.checkin.tests.kb.\(UUID().uuidString)"
        let kbDefaults = UserDefaults(suiteName: kbSuite)!
        defer { kbDefaults.removePersistentDomain(forName: kbSuite) }
        let sampleDoc = KnowledgeOfflineCache.CachedDoc(
            id: "doc-1", title: "MBR膜清洗操作规程", subtitle: "标准作业指导",
            status: "1", version: "2.0", updatedAt: "2026-12-14", categoryName: "工艺SOP", fileCount: 1
        )
        KnowledgeOfflineCache.saveDocs([sampleDoc], forTypeId: "cat-1", defaults: kbDefaults)
        XCTAssertEqual(KnowledgeOfflineCache.loadDocs(forTypeId: "cat-1", defaults: kbDefaults).first?.title, "MBR膜清洗操作规程")
        XCTAssertTrue(KnowledgeOfflineCache.toggleFavorite(sampleDoc, defaults: kbDefaults))
        XCTAssertTrue(KnowledgeOfflineCache.isFavorite(docId: "doc-1", defaults: kbDefaults))
        XCTAssertFalse(KnowledgeOfflineCache.toggleFavorite(sampleDoc, defaults: kbDefaults))
        XCTAssertFalse(KnowledgeOfflineCache.isFavorite(docId: "doc-1", defaults: kbDefaults))
        KnowledgeOfflineCache.clear(forServer: Net.server, userID: Net.shared.userid, defaults: kbDefaults)
        XCTAssertTrue(KnowledgeOfflineCache.loadDocs(forTypeId: "cat-1", defaults: kbDefaults).isEmpty)
    }

    @MainActor
    func testDataAnomalyDetectorAndPersistentMonthlyArchive() throws {
        // 1. 恒值（连续多小时无变化）+ 自动识别恢复时刻与恢复读数
        let base = Date(timeIntervalSince1970: 1_797_000_000)
        let flatSamples: [HistorySample] = [
            HistorySample(time: base, value: 18.42),
            HistorySample(time: base.addingTimeInterval(3600), value: 18.42),
            HistorySample(time: base.addingTimeInterval(7200), value: 18.42),
            HistorySample(time: base.addingTimeInterval(12600), value: 18.42), // 3.5h unchanged
            HistorySample(time: base.addingTimeInterval(16200), value: 21.15)  // recovered at +4.5h
        ]
        let flatEpisodes = DataAnomalyDetector.detectFlatlineEpisodes(samples: flatSamples, minDurationHours: 3.0)
        XCTAssertEqual(flatEpisodes.count, 1)
        XCTAssertEqual(flatEpisodes.first?.durationMinutes, 270)
        XCTAssertEqual(flatEpisodes.first?.sampleCount, 4)
        XCTAssertEqual(flatEpisodes.first?.recoveredAt, base.addingTimeInterval(16200))
        XCTAssertEqual(flatEpisodes.first?.recoveredValue ?? 0, 21.15, accuracy: 0.001)

        let shortFlat: [HistorySample] = [
            HistorySample(time: base, value: 18.42),
            HistorySample(time: base.addingTimeInterval(7200), value: 18.42) // only 2h < 3h
        ]
        XCTAssertTrue(DataAnomalyDetector.detectFlatlineEpisodes(samples: shortFlat, minDurationHours: 3.0).isEmpty)

        // 2. 出水一级A（COD≤40、总氮≤15）超标 + 恢复时刻识别 + 同日两段独立超标分离
        let outCODLimit = DataAnomalyDetector.effectiveStandardLimit(for: "出水 COD", customLimit: nil)
        XCTAssertEqual(outCODLimit?.upper, 40)
        XCTAssertNil(DataAnomalyDetector.effectiveStandardLimit(for: "进水 COD", customLimit: nil))

        let outTNLimit = try XCTUnwrap(DataAnomalyDetector.effectiveStandardLimit(for: "出水总氮", customLimit: nil))
        XCTAssertEqual(outTNLimit.upper, 15)
        let tnSamples: [HistorySample] = [
            HistorySample(time: base, value: 12.1),                          // normal
            HistorySample(time: base.addingTimeInterval(3600), value: 16.5), // ep1 start (+1h)
            HistorySample(time: base.addingTimeInterval(7200), value: 13.8), // ep1 recovered (+2h)
            HistorySample(time: base.addingTimeInterval(18000), value: 17.4),// ep2 start (+5h)
            HistorySample(time: base.addingTimeInterval(21600), value: 18.2),// ep2 peak (+6h)
            HistorySample(time: base.addingTimeInterval(25200), value: 14.0) // ep2 recovered (+7h)
        ]
        let tnEpisodes = DataAnomalyDetector.detectExceedanceEpisodes(samples: tnSamples, limit: outTNLimit)
        XCTAssertEqual(tnEpisodes.count, 2)
        XCTAssertEqual(tnEpisodes[0].startedAt, base.addingTimeInterval(3600))
        XCTAssertEqual(tnEpisodes[0].recoveredAt, base.addingTimeInterval(7200))
        XCTAssertEqual(tnEpisodes[0].recoveredValue ?? 0, 13.8, accuracy: 0.001)
        XCTAssertEqual(tnEpisodes[0].durationMinutes, 60)
        XCTAssertEqual(tnEpisodes[1].peakValue, 18.2, accuracy: 0.001)
        XCTAssertEqual(tnEpisodes[1].recoveredAt, base.addingTimeInterval(25200))
        XCTAssertEqual(tnEpisodes[1].durationMinutes, 120)

        // 3. 实时监测自动建档 + 峰值更新 + 自动盖戳恢复时间 + 曲线导入去重补齐恢复 + 永久落盘
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PatrolDataAnomalyTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let limitSuite = "com.patrol.checkin.tests.anomaly.limits.\(UUID().uuidString)"
        let limitDefaults = UserDefaults(suiteName: limitSuite)!
        defer { limitDefaults.removePersistentDomain(forName: limitSuite) }
        let isolatedLimitStore = SCADALimitStore(defaults: limitDefaults, storageKey: "limits", namespaceProvider: { "https://anomaly.test" })

        let store = DataAnomalyStore(directory: tempDir, limitStore: isolatedLimitStore)
        let monthKey = DataAnomalyRecord.monthKey(for: base)

        // 3a. 模拟 18:00 实时刷到出水总氮 16.5 超标 -> 自动建档、触发报警且尚未恢复
        let t1800 = base.addingTimeInterval(3600)
        let t1830 = base.addingTimeInterval(5400)
        let t1900 = base.addingTimeInterval(7200)
        store.observeLiveReadings(
            plantID: "p1",
            plantName: "那霍镇",
            readings: [(pointID: "tn-1", name: "出水总氮", valueText: "16.5 mg/L", digital: false)],
            operatorName: "测试员",
            now: t1800,
            playFeedback: false
        )
        XCTAssertEqual(store.records.count, 1)
        XCTAssertEqual(store.ongoingCount(plantID: "p1"), 1)
        XCTAssertNil(store.records.first?.recoveredAt)
        XCTAssertTrue(store.latestAlertEvent?.message.contains("超标报警") == true)
        XCTAssertEqual(store.activeOngoingAlarms(plantID: "p1", now: t1800).count, 1)

        // 3b. 18:30 刷新升至 17.6 -> 更新峰值且不重复建档
        store.observeLiveReadings(
            plantID: "p1",
            plantName: "那霍镇",
            readings: [(pointID: "tn-1", name: "出水总氮", valueText: "17.6 mg/L", digital: false)],
            operatorName: "测试员",
            now: t1830,
            playFeedback: false
        )
        XCTAssertEqual(store.records.count, 1)
        XCTAssertEqual(store.records.first?.peakNumeric ?? 0, 17.6, accuracy: 0.001)

        // 3c. 19:00 回落至 13.8 -> 自动盖戳恢复时间与恢复读数，并退出实时报警横幅！
        store.observeLiveReadings(
            plantID: "p1",
            plantName: "那霍镇",
            readings: [(pointID: "tn-1", name: "出水总氮", valueText: "13.8 mg/L", digital: false)],
            operatorName: "测试员",
            now: t1900,
            playFeedback: false
        )
        XCTAssertEqual(store.records.count, 1)
        XCTAssertEqual(store.ongoingCount(plantID: "p1"), 0)
        XCTAssertEqual(store.activeOngoingAlarms(plantID: "p1", now: t1900).count, 0)
        XCTAssertEqual(store.records.first?.recoveredAt, t1900)
        XCTAssertEqual(store.records.first?.recoveredValue, "13.8 mg/L")
        XCTAssertEqual(store.records.first?.durationMinutes, 60)

        // 3d. 连续 3 小时实时同值监测（显式将阈值设为 3h 验证实时建档 + 同值报警 + 恢复解除；同时验证新默认阈值为 6h）
        XCTAssertEqual(store.config.flatlineHours, 6)
        store.config.flatlineHours = 3
        let flatStart = base.addingTimeInterval(36_000) // +10h (distinct from TN)
        for step in 0...6 { // every 30min across 3 hours (0m..180m)
            store.observeLiveReadings(
                plantID: "p1",
                plantName: "那霍镇",
                readings: [(pointID: "nh3-live", name: "进水氨氮", valueText: "24.5 mg/L", digital: false)],
                operatorName: "测试员",
                now: flatStart.addingTimeInterval(Double(step) * 1800),
                playFeedback: false
            )
        }
        let liveFlat = store.records.first { $0.pointID == "nh3-live" && $0.kind == .flatline }
        XCTAssertNotNil(liveFlat)
        XCTAssertNil(liveFlat?.recoveredAt)
        XCTAssertTrue(store.latestAlertEvent?.message.contains("同值报警") == true)
        XCTAssertEqual(store.activeOngoingAlarms(plantID: "p1", now: flatStart.addingTimeInterval(10_800)).count, 1)

        // 第 3.5 小时数值变化为 26.8 -> 自动记录恢复时刻与恢复读数，解除实时报警
        let flatRecoverTime = flatStart.addingTimeInterval(12_600)
        store.observeLiveReadings(
            plantID: "p1",
            plantName: "那霍镇",
            readings: [(pointID: "nh3-live", name: "进水氨氮", valueText: "26.8 mg/L", digital: false)],
            operatorName: "测试员",
            now: flatRecoverTime,
            playFeedback: false
        )
        let recoveredFlat = store.records.first { $0.pointID == "nh3-live" && $0.kind == .flatline }
        XCTAssertEqual(recoveredFlat?.recoveredAt, flatRecoverTime)
        XCTAssertEqual(recoveredFlat?.recoveredValue, "26.8 mg/L")
        XCTAssertEqual(store.activeOngoingAlarms(plantID: "p1", now: flatRecoverTime).count, 0)

        // 3e. 历史曲线导入一段新的恒值异常（已恢复事件不应触发新的实时报警）
        let analyzedFlat = DataAnomalyDetector.analyzeSeries(
            samples: flatSamples,
            pointID: "cod-1",
            pointName: "出水 COD",
            unitText: "mg/L",
            plantID: "p1",
            plantName: "那霍镇",
            customLimit: nil,
            flatlineHours: 3.0,
            source: .curveImport,
            operatorName: "测试员",
            now: t1900
        )
        let impRes = store.importCurveRecords(analyzedFlat)
        XCTAssertEqual(impRes.inserted, 1)
        XCTAssertEqual(store.records.count, 3)

        // 3f. 添加一条误报排除记录，验证月报总份数自动剔除误报
        let fp = DataAnomalyRecord(
            id: "rec-fp-1",
            dedupKey: "flatline|p1|m3|fp",
            kind: .flatline,
            source: .autoScan,
            status: .falsePositive,
            plantID: "p1",
            plantName: "那霍镇",
            pointID: "m3",
            pointName: "出水流量",
            unitText: "m³/h",
            startedAt: base.addingTimeInterval(3600),
            endedAt: base.addingTimeInterval(18000),
            recoveredAt: base.addingTimeInterval(18000),
            recoveredValue: "45 m³/h",
            detectedAt: base,
            durationMinutes: 240,
            sampleCount: 5,
            observedValue: "0 m³/h",
            thresholdText: "连续 ≥3 小时同值无变化",
            reason: "停水检修",
            operatorName: "测试员"
        )
        XCTAssertEqual(store.upsert(fp), .inserted)

        let summary = store.monthlySummary(monthKey: monthKey, plantID: "p1")
        XCTAssertEqual(summary.effectiveTotal, 3)
        XCTAssertEqual(summary.exceedanceCount, 1)
        XCTAssertEqual(summary.flatlineCount, 2)
        XCTAssertEqual(summary.ongoingCount, 0)
        XCTAssertEqual(summary.falsePositiveCount, 1)

        let reportText = store.formatMonthlyReportText(monthKey: monthKey, plantID: "p1", plantLabel: "那霍镇")
        XCTAssertTrue(reportText.contains("有效异常报告总计：3 份"))
        XCTAssertTrue(reportText.contains("恢复值：13.8 mg/L"))
        XCTAssertTrue(reportText.contains("恢复值：26.8 mg/L"))

        // 3g. 刷盘后使用全新 Store 实例重新加载，验证退出账号/重登/重启均永久保留恢复时间与读数
        store.flushPendingWritesForTesting()
        let reloaded = DataAnomalyStore(directory: tempDir, limitStore: isolatedLimitStore)
        XCTAssertEqual(reloaded.records.count, 4)
        XCTAssertEqual(reloaded.effectiveCount(forMonth: monthKey, plantID: "p1"), 3)
        let reloadedTN = reloaded.records.first { $0.pointID == "tn-1" }
        XCTAssertEqual(reloadedTN?.recoveredAt, t1900)
        XCTAssertEqual(reloadedTN?.recoveredValue, "13.8 mg/L")
    }

    func testLiveActivityCompactTagCoversMetricsWordBoundariesAndInflowAliases() {
        let now = Date(timeIntervalSince1970: 1_797_000_000)
        func makeRec(_ name: String, kind: DataAnomalyRecord.Kind) -> DataAnomalyRecord {
            DataAnomalyRecord(
                id: UUID().uuidString,
                dedupKey: UUID().uuidString,
                kind: kind,
                source: .autoScan,
                status: .pending,
                plantID: "p1",
                plantName: "那霍镇",
                pointID: "pt1",
                pointName: name,
                unitText: "",
                startedAt: now,
                endedAt: now,
                detectedAt: now,
                durationMinutes: 10,
                sampleCount: 1,
                observedValue: "",
                thresholdText: "",
                reason: "",
                operatorName: ""
            )
        }

        XCTAssertEqual(PatrolAlarmLiveActivityManager.compactTag(for: makeRec("出水 COD", kind: .exceedance)), "COD超标")
        XCTAssertEqual(PatrolAlarmLiveActivityManager.compactTag(for: makeRec("出水化学需氧量", kind: .flatline)), "COD同值")
        XCTAssertEqual(PatrolAlarmLiveActivityManager.compactTag(for: makeRec("出水总氮", kind: .exceedance)), "总氮超标")
        XCTAssertEqual(PatrolAlarmLiveActivityManager.compactTag(for: makeRec("出水 TN", kind: .exceedance)), "总氮超标")
        XCTAssertEqual(PatrolAlarmLiveActivityManager.compactTag(for: makeRec("进水 NH3-N", kind: .flatline)), "氨氮同值")
        XCTAssertEqual(PatrolAlarmLiveActivityManager.compactTag(for: makeRec("出水 TP", kind: .exceedance)), "总磷超标")
        XCTAssertEqual(PatrolAlarmLiveActivityManager.compactTag(for: makeRec("出水 pH", kind: .exceedance)), "pH超标")
        XCTAssertEqual(PatrolAlarmLiveActivityManager.compactTag(for: makeRec("进水流量", kind: .flatline)), "流量同值")
        XCTAssertEqual(PatrolAlarmLiveActivityManager.compactTag(for: makeRec("好氧池 DO", kind: .exceedance)), "溶氧超标")

        // 词边界与误匹配防护
        XCTAssertNotEqual(PatrolAlarmLiveActivityManager.compactTag(for: makeRec("好氧池MLSS", kind: .exceedance)), "SS超标")
        XCTAssertEqual(PatrolAlarmLiveActivityManager.compactTag(for: makeRec("Output流量", kind: .exceedance)), "流量超标")
        XCTAssertEqual(PatrolAlarmLiveActivityManager.compactTag(for: makeRec("Bypass流量", kind: .exceedance)), "流量超标")
        XCTAssertNotEqual(PatrolAlarmLiveActivityManager.compactTag(for: makeRec("ThreePhase电压", kind: .exceedance)), "pH超标")
        XCTAssertNotEqual(PatrolAlarmLiveActivityManager.compactTag(for: makeRec("Partner指标", kind: .exceedance)), "总氮超标")
        XCTAssertNotEqual(PatrolAlarmLiveActivityManager.compactTag(for: makeRec("DO通道1", kind: .exceedance)), "溶氧超标")

        // 前缀剥离（出水 / 进水 / 入水）
        XCTAssertEqual(PatrolAlarmLiveActivityManager.compactTag(for: makeRec("出水浊度", kind: .exceedance)), "浊度超标")
        XCTAssertEqual(PatrolAlarmLiveActivityManager.compactTag(for: makeRec("进水浊度", kind: .flatline)), "浊度同值")
        XCTAssertEqual(PatrolAlarmLiveActivityManager.compactTag(for: makeRec("入水浊度", kind: .exceedance)), "浊度超标")
    }

    func testDataAnomalyRecordAndConfigBackwardCompatibleDecoding() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let minimalJSON = """
        {
          "id": "legacy-1",
          "dedupKey": "exceed|p1|pt1|hi|2026-12-11-1800",
          "kind": "exceedance",
          "plantName": "正在加载…",
          "startedAt": "2026-12-11T10:00:00Z",
          "endedAt": "2026-12-11T09:00:00Z",
          "recoveredAt": "2026-12-11T08:00:00Z",
          "durationMinutes": -10,
          "sampleCount": 0
        }
        """.data(using: .utf8)!
        let rec = try decoder.decode(DataAnomalyRecord.self, from: minimalJSON)
        XCTAssertEqual(rec.source, .autoScan)
        XCTAssertEqual(rec.status, .pending)
        XCTAssertEqual(rec.plantName, "")
        XCTAssertEqual(rec.endedAt, rec.startedAt)
        XCTAssertEqual(rec.recoveredAt, rec.startedAt)
        XCTAssertEqual(rec.durationMinutes, 0)
        XCTAssertEqual(rec.sampleCount, 1)
        XCTAssertEqual(rec.violatedUpper, true)
        XCTAssertEqual(rec.monthKey, "2026-12")

        let cfg = try decoder.decode(DataAnomalyConfig.self, from: "{}".data(using: .utf8)!)
        XCTAssertTrue(cfg.autoScanEnabled)
        XCTAssertTrue(cfg.alarmAlertEnabled)
        XCTAssertTrue(cfg.liveActivityEnabled)
        XCTAssertEqual(cfg.flatlineHours, 6)
        XCTAssertFalse(cfg.syncServerAlarms)
        XCTAssertTrue(cfg.inflowOutflowOnly)
        XCTAssertTrue(cfg.ignoreZeroFlowFlatline)
    }

    @MainActor
    func testDataAnomalyStorePurgesLegacyServerAlarmsAndRejectsNewOnes() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PatrolDataAnomalyPurge-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let legacyJSON = """
        [
          {
            "id": "srv-1",
            "dedupKey": "alarm|p1|ph|1",
            "kind": "exceedance",
            "source": "serverAlarm",
            "status": "confirmed",
            "plantID": "p1",
            "plantName": "那霍镇",
            "pointID": "ph-1",
            "pointName": "出水 PH",
            "startedAt": "2026-12-15T14:00:00Z",
            "endedAt": "2026-12-15T14:18:00Z",
            "thresholdText": "触发下限报警(限值为 6.5000)，当前值为 6.4450"
          },
          {
            "id": "real-1",
            "dedupKey": "exceed|p1|tn-1|hi|2026-12-15-1800",
            "kind": "exceedance",
            "source": "autoScan",
            "status": "pending",
            "plantID": "p1",
            "plantName": "那霍镇",
            "pointID": "tn-1",
            "pointName": "出水总氮",
            "startedAt": "2026-12-15T10:00:00Z",
            "endedAt": "2026-12-15T11:00:00Z",
            "peakNumeric": 16.4,
            "observedValue": "峰值 16.4 mg/L",
            "thresholdText": "一级A ≤15"
          }
        ]
        """.data(using: .utf8)!
        try legacyJSON.write(to: tempDir.appendingPathComponent("records_v1.json"))

        let store = DataAnomalyStore(directory: tempDir)
        XCTAssertEqual(store.records.count, 1)
        XCTAssertEqual(store.records.first?.id, "real-1")
        store.flushPendingWritesForTesting()

        // 再次加载确认已从磁盘永久清理且不接受新增 serverAlarm
        let reloaded = DataAnomalyStore(directory: tempDir)
        XCTAssertEqual(reloaded.records.count, 1)
        let blocked = DataAnomalyRecord(
            id: "srv-2", dedupKey: "alarm|2", kind: .exceedance, source: .serverAlarm,
            status: .confirmed, plantID: "p1", plantName: "那霍镇", pointID: "ph-1",
            pointName: "出水 PH", unitText: "", startedAt: Date(), endedAt: Date(),
            detectedAt: Date(), durationMinutes: 5, sampleCount: 1, observedValue: "",
            thresholdText: "触发下限报警", reason: "", operatorName: ""
        )
        XCTAssertEqual(reloaded.upsert(blocked), .unchanged)
        XCTAssertEqual(reloaded.records.count, 1)
    }

    func testCurveAnomalyImportPickableDownsampling() {
        let base = Date(timeIntervalSince1970: 1_797_000_000)
        let limit = SCADALimitRange(lower: nil, upper: 15, label: "一级A")

        // 1. 300 点单段超标：保留首尾、极值与全部越限边界，总数 <= 40
        var singleExcursion: [HistorySample] = []
        for i in 0..<300 {
            let v: Double = (100...140).contains(i) ? (i == 120 ? 22.5 : 16.5) : (i == 200 ? 4.2 : 10.0)
            singleExcursion.append(HistorySample(time: base.addingTimeInterval(Double(i) * 300), value: v))
        }
        let picked = CurveAnomalyImportSheet.buildPickableSamples(from: singleExcursion, limit: limit, maxCount: 40)
        XCTAssertLessThanOrEqual(picked.count, 40)
        XCTAssertEqual(picked.first?.time, singleExcursion.first?.time)
        XCTAssertEqual(picked.last?.time, singleExcursion.last?.time)
        XCTAssertTrue(picked.contains { $0.value == 22.5 })
        XCTAssertTrue(picked.contains { $0.value == 4.2 })
        XCTAssertTrue(picked.contains { $0.time == singleExcursion[100].time })
        XCTAssertTrue(picked.contains { $0.time == singleExcursion[141].time })

        // 2. 144 点 24h 曲线下采样到 120 点：尾部最后 4 小时（索引 118...142）必须被均匀覆盖，无尾部盲区
        let daily = (0..<144).map { i in
            HistorySample(time: base.addingTimeInterval(Double(i) * 600), value: 10.0 + Double(i % 5) * 0.1)
        }
        let dailyPicked = CurveAnomalyImportSheet.buildPickableSamples(from: daily, limit: nil, maxCount: 120)
        XCTAssertLessThanOrEqual(dailyPicked.count, 120)
        let tailStart = daily[118].time
        let tailEnd = daily[142].time
        let tailHits = dailyPicked.filter { $0.time >= tailStart && $0.time <= tailEnd }
        XCTAssertGreaterThan(tailHits.count, 10)

        // 3. 高频抖动（300 点反复跨越警戒线）：仍严格遵守 maxCount 上限
        let noisy = (0..<300).map { i in
            HistorySample(time: base.addingTimeInterval(Double(i) * 60), value: i.isMultiple(of: 2) ? 14.5 : 15.5)
        }
        let noisyPicked = CurveAnomalyImportSheet.buildPickableSamples(from: noisy, limit: limit, maxCount: 40)
        XCTAssertLessThanOrEqual(noisyPicked.count, 40)
    }

    func testInflowOutflowAliasExclusionZeroFlowAndGapSafety() {
        let base = Date(timeIntervalSince1970: 1_797_000_000)

        // 1. 进水/入水/SS/中段工艺/工艺参考DO/累计/试剂绝不判超标（即使传入 customLimit，进水与 SS 也绝不判超标）
        let fakeLimit = SCADALimitRange(lower: nil, upper: 40, label: "自定义")
        XCTAssertTrue(DataAnomalyDetector.isInflowPoint("入水 COD"))
        XCTAssertTrue(DataAnomalyDetector.isInflowPoint("进水氨氮"))
        XCTAssertNil(DataAnomalyDetector.effectiveStandardLimit(for: "入水 COD", customLimit: nil))
        XCTAssertNil(DataAnomalyDetector.effectiveStandardLimit(for: "进水 COD", customLimit: fakeLimit))
        XCTAssertNil(DataAnomalyDetector.effectiveStandardLimit(for: "进水氨氮", customLimit: fakeLimit))
        XCTAssertNil(DataAnomalyDetector.effectiveStandardLimit(for: "出水 SS", customLimit: nil))
        XCTAssertNil(DataAnomalyDetector.effectiveStandardLimit(for: "出水 SS", customLimit: fakeLimit))
        XCTAssertNil(DataAnomalyDetector.effectiveStandardLimit(for: "好氧池 COD", customLimit: nil))
        XCTAssertNil(DataAnomalyDetector.effectiveStandardLimit(for: "出水溶解氧", customLimit: nil))
        XCTAssertNil(DataAnomalyDetector.effectiveStandardLimit(for: "出水COD试剂余量", customLimit: nil))
        XCTAssertNil(DataAnomalyDetector.effectiveStandardLimit(for: "COD", customLimit: nil))
        XCTAssertEqual(DataAnomalyDetector.effectiveStandardLimit(for: "总排口 COD", customLimit: nil)?.upper, 40)
        XCTAssertEqual(DataAnomalyDetector.effectiveStandardLimit(for: "出水氨氮", customLimit: nil)?.upper, 5)
        XCTAssertEqual(DataAnomalyDetector.effectiveStandardLimit(for: "出水 TP", customLimit: nil)?.upper, 0.5)
        XCTAssertEqual(DataAnomalyDetector.effectiveStandardLimit(for: "出水 TN", customLimit: nil)?.upper, 15)

        // 2. 出入水全覆盖规则：出水5项+流量全纳入，进水仅统计COD与氨氮（进水pH、进水流量、进水TN/TP、SS与中段工艺全排除）
        XCTAssertTrue(DataAnomalyDetector.isInflowOutflowMonitoredPoint("出水 COD"))
        XCTAssertTrue(DataAnomalyDetector.isInflowOutflowMonitoredPoint("出水氨氮"))
        XCTAssertTrue(DataAnomalyDetector.isInflowOutflowMonitoredPoint("出水 TP"))
        XCTAssertTrue(DataAnomalyDetector.isInflowOutflowMonitoredPoint("出水TN浓度"))
        XCTAssertTrue(DataAnomalyDetector.isInflowOutflowMonitoredPoint("出水 PH"))
        XCTAssertTrue(DataAnomalyDetector.isInflowOutflowMonitoredPoint("出水流量"))
        XCTAssertTrue(DataAnomalyDetector.isInflowOutflowMonitoredPoint("进水 COD"))
        XCTAssertTrue(DataAnomalyDetector.isInflowOutflowMonitoredPoint("入水氨氮"))
        XCTAssertFalse(DataAnomalyDetector.isInflowOutflowMonitoredPoint("进水流量"))
        XCTAssertFalse(DataAnomalyDetector.isInflowOutflowMonitoredPoint("进水 PH"))
        XCTAssertFalse(DataAnomalyDetector.isInflowOutflowMonitoredPoint("进水 pH"))
        XCTAssertFalse(DataAnomalyDetector.isInflowOutflowMonitoredPoint("进水 TN"))
        XCTAssertFalse(DataAnomalyDetector.isInflowOutflowMonitoredPoint("进水 TP"))
        XCTAssertFalse(DataAnomalyDetector.isInflowOutflowMonitoredPoint("出水 SS"))
        XCTAssertFalse(DataAnomalyDetector.isInflowOutflowMonitoredPoint("出水悬浮物"))
        XCTAssertFalse(DataAnomalyDetector.isInflowOutflowMonitoredPoint("今日进水量"))
        XCTAssertFalse(DataAnomalyDetector.isInflowOutflowMonitoredPoint("好氧池MLSS"))
        XCTAssertFalse(DataAnomalyDetector.isInflowOutflowMonitoredPoint("DO通道1"))
        XCTAssertEqual(PlantReadingIcon.resolveSpec(name: "今日入水累计", isWaterVolume: false).kind, .waterVolume)

        // 2b. 进水 COD 高值（82.75 mg/L）连续 4 小时恒定 -> 仅记录 1 份同值异常，绝不记录超标
        let inflowFlatSamples = [
            HistorySample(time: base, value: 82.75),
            HistorySample(time: base.addingTimeInterval(3600), value: 82.75),
            HistorySample(time: base.addingTimeInterval(7200), value: 82.75),
            HistorySample(time: base.addingTimeInterval(10800), value: 82.75),
            HistorySample(time: base.addingTimeInterval(14400), value: 96.2)
        ]
        let inflowRecs = DataAnomalyDetector.analyzeSeries(
            samples: inflowFlatSamples, pointID: "in-cod", pointName: "进水 COD", unitText: "mg/L",
            plantID: "p1", plantName: "那霍镇", customLimit: fakeLimit, flatlineHours: 3.0,
            source: .autoScan, operatorName: "测试", now: base
        )
        XCTAssertEqual(inflowRecs.count, 1)
        XCTAssertEqual(inflowRecs.first?.kind, .flatline)
        XCTAssertEqual(inflowRecs.first?.recoveredValue, "96.2 mg/L")

        // 3. 10 小时通讯断档（仅有 10:00 和 20:00 两点同值）不误报同值；NaN/Inf 安全过滤
        let outageSamples = [
            HistorySample(time: base, value: 7.2),
            HistorySample(time: base.addingTimeInterval(3600), value: .nan),
            HistorySample(time: base.addingTimeInterval(10 * 3600), value: 7.2)
        ]
        XCTAssertTrue(DataAnomalyDetector.detectFlatlineEpisodes(samples: outageSamples, minDurationHours: 3.0).isEmpty)

        // 4. 夜间停泵零流量（0.0 m³/h）忽略同值误报，而出水 COD 恒定 0.0 必须检出断流故障
        let zeroRun = (0...4).map { HistorySample(time: base.addingTimeInterval(Double($0) * 3600), value: 0.0) }
        let flowRecs = DataAnomalyDetector.analyzeSeries(
            samples: zeroRun, pointID: "f1", pointName: "出水流量", unitText: "m³/h",
            plantID: "p1", plantName: "那霍镇", customLimit: nil, flatlineHours: 3.0,
            source: .autoScan, operatorName: "测试", now: base
        )
        XCTAssertTrue(flowRecs.isEmpty)
        let codZeroRecs = DataAnomalyDetector.analyzeSeries(
            samples: zeroRun, pointID: "c1", pointName: "出水 COD", unitText: "mg/L",
            plantID: "p1", plantName: "那霍镇", customLimit: nil, flatlineHours: 3.0,
            source: .autoScan, operatorName: "测试", now: base
        )
        XCTAssertEqual(codZeroRecs.filter { $0.kind == .flatline }.count, 1)

        // 5. pH 下限→上限极性翻转（5.5 -> 9.5）自动拆分为独立两段且前段正确闭合
        let phLimit = SCADALimitRange(lower: 6.0, upper: 9.0, label: "国标 pH")
        let phSamples = [
            HistorySample(time: base, value: 5.5),
            HistorySample(time: base.addingTimeInterval(1800), value: 9.5),
            HistorySample(time: base.addingTimeInterval(3600), value: 7.2)
        ]
        let phEps = DataAnomalyDetector.detectExceedanceEpisodes(samples: phSamples, limit: phLimit)
        XCTAssertEqual(phEps.count, 2)
        XCTAssertFalse(phEps[0].violatedUpper)
        XCTAssertNotNil(phEps[0].recoveredAt)
        XCTAssertTrue(phEps[1].violatedUpper)
        XCTAssertEqual(phEps[1].recoveredAt, base.addingTimeInterval(3600))
    }

    @MainActor
    func testDataAnomalyAccountIsolationAndCrossMonthOngoing() {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PatrolDataAnomalyIso-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let limitSuite = "com.patrol.checkin.tests.iso.limits.\(UUID().uuidString)"
        let limitDefaults = UserDefaults(suiteName: limitSuite)!
        defer { limitDefaults.removePersistentDomain(forName: limitSuite) }
        let isolatedLimitStore = SCADALimitStore(defaults: limitDefaults, storageKey: "limits", namespaceProvider: { "https://iso.test" })

        let store = DataAnomalyStore(directory: tempDir, limitStore: isolatedLimitStore)
        let mar31 = Date(timeIntervalSince1970: 1_774_969_200) // 2026-03-31 23:00 CST

        // 账号 A（厂区 pA）记录一条未恢复异常
        store.updateAuthorizedPlants(["pA"])
        store.observeLiveReadings(
            plantID: "pA",
            plantName: "厂区A",
            readings: [(pointID: "tn-a", name: "出水总氮", valueText: "18.5 mg/L", digital: false)],
            operatorName: "用户A",
            now: mar31,
            playFeedback: false
        )
        XCTAssertEqual(store.allOngoingRecords().count, 1)
        XCTAssertEqual(store.activeOngoingAlarms(plantID: nil, now: mar31.addingTimeInterval(3600)).count, 1)

        // 切换到账号 B（厂区 pB）：绝不泄漏厂区 A 的报警与报告，且空 plantID "" 不得视作通配符
        store.updateAuthorizedPlants(["pB"])
        XCTAssertEqual(store.allOngoingRecords().count, 0)
        XCTAssertEqual(store.activeOngoingAlarms(plantID: nil, now: mar31.addingTimeInterval(3600)).count, 0)
        XCTAssertEqual(store.activeOngoingAlarms(plantID: "", now: mar31.addingTimeInterval(3600)).count, 0)

        // 账号 A 重新登录：永久档案毫发无损立即恢复可见，且跨月仍保留在 allOngoingRecords 中
        store.updateAuthorizedPlants(["pA"])
        XCTAssertEqual(store.allOngoingRecords().count, 1)
        XCTAssertEqual(store.records(forMonth: "2026-03", plantID: "pA").count, 1)
    }

    @MainActor
    func testAcknowledgeOngoingAlarmsSilencesBannerAndPersistsWhilePreservingReport() {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PatrolDataAnomalyAck-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let limitSuite = "com.patrol.checkin.tests.ack.limits.\(UUID().uuidString)"
        let limitDefaults = UserDefaults(suiteName: limitSuite)!
        defer { limitDefaults.removePersistentDomain(forName: limitSuite) }
        let isolatedLimitStore = SCADALimitStore(defaults: limitDefaults, storageKey: "limits", namespaceProvider: { "https://ack.test" })

        let store = DataAnomalyStore(directory: tempDir, limitStore: isolatedLimitStore)
        let now = Date(timeIntervalSince1970: 1_774_969_200)

        store.observeLiveReadings(
            plantID: "p1",
            plantName: "霞洞镇",
            readings: [(pointID: "tn-1", name: "出水总氮", valueText: "18.5 mg/L", digital: false)],
            operatorName: "值班员",
            now: now,
            playFeedback: false
        )
        let firstAlarms = store.activeOngoingAlarms(plantID: "p1", now: now.addingTimeInterval(600))
        XCTAssertEqual(firstAlarms.count, 1)
        XCTAssertEqual(store.allOngoingRecords().count, 1)

        // 点「知道了」：仅隐藏横幅/灵动岛并静音，异常报告档案仍保留
        let recID = firstAlarms[0].id
        store.acknowledgeOngoingAlarms([recID])
        XCTAssertEqual(store.activeOngoingAlarms(plantID: "p1", now: now.addingTimeInterval(600)).count, 0)
        XCTAssertEqual(store.allOngoingRecords().count, 1)
        XCTAssertFalse(store.triggerOngoingAlarmIfNeeded(firstAlarms, now: now.addingTimeInterval(900), playFeedback: false))

        // 刷盘并重建 store 实例：已点「知道了」状态持久化保持生效
        store.flushPendingWritesForTesting()
        let reloaded = DataAnomalyStore(directory: tempDir, limitStore: isolatedLimitStore)
        XCTAssertEqual(reloaded.activeOngoingAlarms(plantID: "p1", now: now.addingTimeInterval(1200)).count, 0)
        XCTAssertEqual(reloaded.allOngoingRecords().count, 1)

        // 新发生的另一条异常（不同 ID）仍正常弹出提醒
        reloaded.observeLiveReadings(
            plantID: "p1",
            plantName: "霞洞镇",
            readings: [(pointID: "cod-1", name: "出水COD", valueText: "65.0 mg/L", digital: false)],
            operatorName: "值班员",
            now: now.addingTimeInterval(1200),
            playFeedback: false
        )
        XCTAssertEqual(reloaded.activeOngoingAlarms(plantID: "p1", now: now.addingTimeInterval(1200)).count, 1)
        XCTAssertEqual(reloaded.allOngoingRecords().count, 2)

        // 警戒线横幅「知道了」：当前超限签名静音，恢复正常后自动清除以便下次再超限重新提醒
        let range = SCADALimitRange(lower: nil, upper: 15, label: "一级A")
        isolatedLimitStore.setLimit(range, forPointID: "tn-1", name: "出水总氮")
        let violation = range.violation(for: 18.5)!
        let alertItem = SCADALimitAlarmBanner.AlertItem(
            id: "tn-1",
            pointID: "tn-1",
            name: "出水总氮",
            valueText: "18.5 mg/L",
            violation: violation
        )
        XCTAssertFalse(isolatedLimitStore.isAlertAcknowledged(alertItem))
        isolatedLimitStore.acknowledgeAlerts([alertItem])
        XCTAssertTrue(isolatedLimitStore.isAlertAcknowledged(alertItem))

        // 模拟测点恢复正常读数后，静音标记自动清空
        isolatedLimitStore.notifyIfNewlyExceeded(
            [(pointID: "tn-1", name: "出水总氮", valueText: "12.0 mg/L", digital: false)],
            playFeedback: false
        )
        XCTAssertFalse(isolatedLimitStore.isAlertAcknowledged(alertItem))
    }

    @MainActor
    func testDataAnomalyLeaderBriefFormattingMatchesBossWeChatStyle() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        func cst(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
            cal.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute))!
        }

        // 1. 测点名转自然中文名（SCADA 缩写自动转中文 + 词边界保护）
        XCTAssertEqual(DataAnomalyRecord.leaderPointName(for: "出水 TP"), "出水总磷")
        XCTAssertEqual(DataAnomalyRecord.leaderPointName(for: "出水总磷(TP)"), "出水总磷")
        XCTAssertEqual(DataAnomalyRecord.leaderPointName(for: "出水 TN"), "出水总氮")
        XCTAssertEqual(DataAnomalyRecord.leaderPointName(for: "进水 NH3-N"), "进水氨氮")
        XCTAssertEqual(DataAnomalyRecord.leaderPointName(for: "出水 COD"), "出水COD")
        XCTAssertEqual(DataAnomalyRecord.leaderPointName(for: "出水 PH"), "出水pH")
        XCTAssertEqual(DataAnomalyRecord.leaderPointName(for: "HTTP接口"), "HTTP接口")
        XCTAssertEqual(DataAnomalyRecord.leaderPointName(for: "ThreePhase电压"), "ThreePhase电压")
        XCTAssertEqual(DataAnomalyRecord.leaderPointName(for: "Partner指标"), "Partner指标")

        // 2. 当天超标并恢复：严格符合「12月12日19时出水总磷超标，21时恢复正常」
        let tpSameDay = DataAnomalyRecord(
            id: "tp-1",
            dedupKey: "tp-1",
            kind: .exceedance,
            source: .autoScan,
            status: .confirmed,
            plantID: "p1",
            plantName: "那霍镇",
            pointID: "pt-tp",
            pointName: "出水 TP",
            unitText: "mg/L",
            startedAt: cst(12, 12, 19, 0),
            endedAt: cst(12, 12, 21, 0),
            recoveredAt: cst(12, 12, 21, 0),
            recoveredValue: "0.28 mg/L",
            detectedAt: cst(12, 12, 19, 5),
            durationMinutes: 120,
            sampleCount: 3,
            observedValue: "峰值 0.62 mg/L",
            thresholdText: "≤0.5 mg/L",
            reason: "",
            operatorName: "值班员"
        )
        XCTAssertEqual(tpSameDay.leaderBriefText, "12月12日19时出水总磷超标，21时恢复正常")
        XCTAssertEqual(tpSameDay.leaderDetailText, "12月12日19时出水总磷超标，21时恢复正常（峰值 0.62 mg/L，恢复值：0.28 mg/L）")

        // 3. 跨天恢复含分钟
        let crossDay = DataAnomalyRecord(
            id: "tp-2",
            dedupKey: "tp-2",
            kind: .exceedance,
            source: .autoScan,
            status: .pending,
            plantID: "p1",
            plantName: "那霍镇",
            pointID: "pt-tp",
            pointName: "出水总磷",
            unitText: "mg/L",
            startedAt: cst(12, 12, 23, 0),
            endedAt: cst(12, 13, 1, 30),
            recoveredAt: cst(12, 13, 1, 30),
            recoveredValue: "0.31 mg/L",
            detectedAt: cst(12, 12, 23, 5),
            durationMinutes: 150,
            sampleCount: 4,
            observedValue: "峰值 0.58 mg/L",
            thresholdText: "≤0.5 mg/L",
            reason: "",
            operatorName: "值班员"
        )
        XCTAssertEqual(crossDay.leaderBriefText, "12月12日23时出水总磷超标，12月13日01时30分恢复正常")

        // 4. 尚未恢复
        let ongoing = DataAnomalyRecord(
            id: "tp-3",
            dedupKey: "tp-3",
            kind: .exceedance,
            source: .passiveLive,
            status: .pending,
            plantID: "p1",
            plantName: "那霍镇",
            pointID: "pt-tn",
            pointName: "出水 TN",
            unitText: "mg/L",
            startedAt: cst(12, 12, 18, 0),
            endedAt: cst(12, 12, 18, 0),
            recoveredAt: nil,
            recoveredValue: "",
            detectedAt: cst(12, 12, 18, 0),
            durationMinutes: 0,
            sampleCount: 1,
            observedValue: "16.4 mg/L",
            thresholdText: "≤15 mg/L",
            reason: "",
            operatorName: "值班员"
        )
        XCTAssertEqual(ongoing.leaderBriefText, "12月12日18时出水总氮超标，目前尚未恢复")

        // 5. 同值无变化并恢复
        let flat = DataAnomalyRecord(
            id: "flat-1",
            dedupKey: "flat-1",
            kind: .flatline,
            source: .autoScan,
            status: .confirmed,
            plantID: "p1",
            plantName: "那霍镇",
            pointID: "pt-nh3",
            pointName: "进水氨氮",
            unitText: "mg/L",
            startedAt: cst(12, 12, 14, 0),
            endedAt: cst(12, 12, 18, 0),
            recoveredAt: cst(12, 12, 18, 0),
            recoveredValue: "21.2 mg/L",
            detectedAt: cst(12, 12, 18, 0),
            durationMinutes: 240,
            sampleCount: 5,
            observedValue: "18.5 mg/L",
            thresholdText: "连续 ≥4 小时同值无变化",
            reason: "",
            operatorName: "值班员"
        )
        XCTAssertEqual(flat.leaderBriefText, "12月12日14时进水氨氮连续4小时同值无变化，18时恢复正常")

        // 6. Store 月度领导简报清单格式化
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("patrol-leader-brief-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let limitSuite = "patrol.leader.limits.\(UUID().uuidString)"
        let limitDefaults = UserDefaults(suiteName: limitSuite)!
        defer { limitDefaults.removePersistentDomain(forName: limitSuite) }
        let isolatedLimitStore = SCADALimitStore(defaults: limitDefaults, storageKey: "limits", namespaceProvider: { "https://leader.test" })
        let store = DataAnomalyStore(directory: tempDir, limitStore: isolatedLimitStore)
        store.updateAuthorizedPlants(["p1"])
        store.config.flatlineHours = 4
        XCTAssertEqual(store.upsert(tpSameDay), .inserted)
        XCTAssertEqual(
            store.formatLeaderBriefListText(monthKey: "2026-12", plantID: "p1", plantLabel: "那霍镇"),
            "12月12日19时出水总磷超标，21时恢复正常"
        )
        XCTAssertEqual(store.upsert(flat), .inserted)
        let listText = store.formatLeaderBriefListText(monthKey: "2026-12", plantID: "p1", plantLabel: "那霍镇")
        XCTAssertEqual(
            listText,
            "1. 12月12日14时进水氨氮连续4小时同值无变化，18时恢复正常\n2. 12月12日19时出水总磷超标，21时恢复正常"
        )
    }

    @MainActor
    func testCustomOutflowFlowExceedanceLimitPerPlantAndGlobal() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        func cst(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
            cal.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute))!
        }

        // 1. 配置编解码兼容 + 单厂/全局回退优先级
        var cfg = try JSONDecoder().decode(DataAnomalyConfig.self, from: "{}".data(using: .utf8)!)
        XCTAssertNil(cfg.outflowFlowUpperLimit)
        XCTAssertTrue(cfg.outflowFlowUpperLimitByPlant.isEmpty)
        XCTAssertNil(cfg.effectiveOutflowFlowUpperLimit(forPlantID: "p1"))

        cfg.setOutflowFlowUpperLimit(200, forPlantID: "")
        XCTAssertEqual(cfg.effectiveOutflowFlowUpperLimit(forPlantID: "p1"), 200)
        cfg.setOutflowFlowUpperLimit(120, forPlantID: "p1")
        XCTAssertEqual(cfg.effectiveOutflowFlowUpperLimit(forPlantID: "p1"), 120)
        XCTAssertEqual(cfg.effectiveOutflowFlowUpperLimit(forPlantID: "p2"), 200)
        cfg.setOutflowFlowUpperLimit(nil, forPlantID: "p1")
        XCTAssertEqual(cfg.effectiveOutflowFlowUpperLimit(forPlantID: "p1"), 200)

        // 2. 未设上限时出水流量不报超标；设上限 120 后超过即报超标且自动识别恢复时刻
        let samples = [
            HistorySample(time: cst(12, 12, 18, 0), value: 98.0),
            HistorySample(time: cst(12, 12, 19, 0), value: 138.5),
            HistorySample(time: cst(12, 12, 20, 0), value: 145.2),
            HistorySample(time: cst(12, 12, 21, 0), value: 92.0)
        ]
        XCTAssertNil(DataAnomalyDetector.effectiveStandardLimit(for: "出水流量", customLimit: nil, outflowFlowUpperLimit: nil))
        let noLimitRecs = DataAnomalyDetector.analyzeSeries(
            samples: samples, pointID: "out-flow", pointName: "出水流量", unitText: "m³/h",
            plantID: "p1", plantName: "那霍镇", customLimit: nil, flatlineHours: 3.0,
            source: .autoScan, operatorName: "测试", now: cst(12, 12, 22, 0),
            outflowFlowUpperLimit: nil
        )
        XCTAssertTrue(noLimitRecs.isEmpty)

        let limitedRecs = DataAnomalyDetector.analyzeSeries(
            samples: samples, pointID: "out-flow", pointName: "出水流量", unitText: "m³/h",
            plantID: "p1", plantName: "那霍镇", customLimit: nil, flatlineHours: 3.0,
            source: .autoScan, operatorName: "测试", now: cst(12, 12, 22, 0),
            outflowFlowUpperLimit: 120
        )
        XCTAssertEqual(limitedRecs.count, 1)
        XCTAssertEqual(limitedRecs.first?.kind, .exceedance)
        XCTAssertEqual(limitedRecs.first?.leaderBriefText, "12月12日19时出水流量超标，21时恢复正常")
        XCTAssertEqual(limitedRecs.first?.recoveredValue, "92 m³/h")

        // 3. 实时读数触发与恢复 + 进水流量即使高值也绝不建档
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("patrol-flow-limit-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let limitSuite = "patrol.flow.limits.\(UUID().uuidString)"
        let limitDefaults = UserDefaults(suiteName: limitSuite)!
        defer { limitDefaults.removePersistentDomain(forName: limitSuite) }
        let isolatedLimitStore = SCADALimitStore(defaults: limitDefaults, storageKey: "limits", namespaceProvider: { "https://flow.test" })
        let store = DataAnomalyStore(directory: tempDir, limitStore: isolatedLimitStore)
        store.updateAuthorizedPlants(["p1"])
        store.config.setOutflowFlowUpperLimit(120, forPlantID: "p1")

        let t19 = cst(12, 12, 19, 0)
        let t21 = cst(12, 12, 21, 0)
        store.observeLiveReadings(
            plantID: "p1",
            plantName: "那霍镇",
            readings: [
                (pointID: "out-flow", name: "出水流量", valueText: "135 m³/h", digital: false),
                (pointID: "in-flow", name: "进水流量", valueText: "260 m³/h", digital: false)
            ],
            operatorName: "测试",
            now: t19,
            playFeedback: false
        )
        XCTAssertEqual(store.records.count, 1)
        XCTAssertEqual(store.records.first?.pointName, "出水流量")
        XCTAssertNil(store.records.first?.recoveredAt)

        store.observeLiveReadings(
            plantID: "p1",
            plantName: "那霍镇",
            readings: [(pointID: "out-flow", name: "出水流量", valueText: "95 m³/h", digital: false)],
            operatorName: "测试",
            now: t21,
            playFeedback: false
        )
        XCTAssertEqual(store.records.first?.recoveredAt, t21)
        XCTAssertEqual(store.records.first?.leaderBriefText, "12月12日19时出水流量超标，21时恢复正常")
    }

    @MainActor
    func testCumulativeOutflowFlowNeverTriggersAndPurgesStoredRecords() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        func cst(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
            cal.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute))!
        }

        // 1. 累计/累积流量表名及纯体积单位（m³ / 吨）绝不纳入监测，也绝不触发超标
        XCTAssertTrue(DataAnomalyDetector.isCumulativeFlowName("出水流量累积"))
        XCTAssertTrue(DataAnomalyDetector.isCumulativeFlowName("累计出水流量"))
        XCTAssertTrue(DataAnomalyDetector.isCumulativeFlowName("总累计水量"))
        XCTAssertFalse(DataAnomalyDetector.isCumulativeFlowName("出水瞬时流量"))
        XCTAssertFalse(DataAnomalyDetector.isCumulativeFlowName("出水流量"))

        XCTAssertTrue(DataAnomalyDetector.isCumulativeVolumeUnit("m³"))
        XCTAssertTrue(DataAnomalyDetector.isCumulativeVolumeUnit("m3"))
        XCTAssertTrue(DataAnomalyDetector.isCumulativeVolumeUnit("吨"))
        XCTAssertFalse(DataAnomalyDetector.isCumulativeVolumeUnit("m³/h"))
        XCTAssertFalse(DataAnomalyDetector.isCumulativeVolumeUnit("m3/h"))
        XCTAssertFalse(DataAnomalyDetector.isCumulativeVolumeUnit("L/s"))

        XCTAssertFalse(DataAnomalyDetector.isInflowOutflowMonitoredPoint("出水流量累积", unitText: "m³"))
        XCTAssertFalse(DataAnomalyDetector.isInflowOutflowMonitoredPoint("出水流量", unitText: "m³"))
        XCTAssertTrue(DataAnomalyDetector.isInflowOutflowMonitoredPoint("出水瞬时流量", unitText: "m³/h"))
        XCTAssertTrue(DataAnomalyDetector.isInflowOutflowMonitoredPoint("出水流量", unitText: "m³/h"))

        let custom120 = SCADALimitRange(lower: nil, upper: 120, label: "自定义")
        XCTAssertNil(DataAnomalyDetector.effectiveStandardLimit(for: "出水流量累积", customLimit: custom120, outflowFlowUpperLimit: 120, unitText: "m³"))
        XCTAssertNil(DataAnomalyDetector.effectiveStandardLimit(for: "出水流量", customLimit: custom120, outflowFlowUpperLimit: 120, unitText: "m³"))
        XCTAssertNotNil(DataAnomalyDetector.effectiveStandardLimit(for: "出水瞬时流量", customLimit: nil, outflowFlowUpperLimit: 120, unitText: "m³/h"))

        let cumSamples = [
            HistorySample(time: cst(12, 16, 8, 0), value: 1585800),
            HistorySample(time: cst(12, 16, 10, 0), value: 1585865),
            HistorySample(time: cst(12, 16, 12, 0), value: 1585920)
        ]
        XCTAssertTrue(DataAnomalyDetector.analyzeSeries(
            samples: cumSamples, pointID: "cum-flow", pointName: "出水流量累积", unitText: "m³",
            plantID: "p1", plantName: "那霍镇", customLimit: custom120, flatlineHours: 3.0,
            source: .autoScan, operatorName: "测试", now: cst(12, 16, 12, 30), outflowFlowUpperLimit: 120
        ).isEmpty)

        // 2. 启动加载旧档案时，已误存入磁盘的「出水流量累积」记录会被自动清理，真实超标记录完好保留
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("patrol-cum-purge-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let bogusCumulative = DataAnomalyRecord(
            id: "bogus-cum", dedupKey: "exceed|p1|cum|hi|202612161200", kind: .exceedance, source: .passiveLive,
            status: .pending, plantID: "p1", plantName: "那霍镇", pointID: "cum", pointName: "出水流量累积",
            unitText: "m³", startedAt: cst(12, 16, 12, 0), endedAt: cst(12, 16, 12, 10),
            recoveredAt: nil, recoveredValue: "", peakNumeric: 1585865, violatedUpper: true,
            detectedAt: cst(12, 16, 12, 0), durationMinutes: 10, sampleCount: 2,
            observedValue: "峰值 1585865 m³", thresholdText: "自定义 ≤120", reason: "", operatorName: "测试"
        )
        let validTN = DataAnomalyRecord(
            id: "valid-tn", dedupKey: "exceed|p1|tn|hi|202612151643", kind: .exceedance, source: .autoScan,
            status: .pending, plantID: "p1", plantName: "那霍镇", pointID: "tn", pointName: "出水 TN",
            unitText: "mg/L", startedAt: cst(12, 15, 16, 43), endedAt: cst(12, 15, 17, 43),
            recoveredAt: cst(12, 15, 17, 43), recoveredValue: "0.5064 mg/L", peakNumeric: 26.4323, violatedUpper: true,
            detectedAt: cst(12, 15, 17, 45), durationMinutes: 60, sampleCount: 5,
            observedValue: "峰值 26.4323 mg/L", thresholdText: "≤15", reason: "", operatorName: "测试"
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let seedData = try encoder.encode([bogusCumulative, validTN])
        try seedData.write(to: tempDir.appendingPathComponent("records_v1.json"))

        let store = DataAnomalyStore(directory: tempDir)
        store.updateAuthorizedPlants(["p1"])
        XCTAssertEqual(store.records.map(\.id), ["valid-tn"])

        // 实时观测收到「出水流量累积」也绝不建档
        store.config.setOutflowFlowUpperLimit(120, forPlantID: "p1")
        store.observeLiveReadings(
            plantID: "p1",
            plantName: "那霍镇",
            readings: [
                (pointID: "cum", name: "出水流量累积", valueText: "1585865 m³", digital: false),
                (pointID: "cum2", name: "出水流量", valueText: "1585865 m³", digital: false)
            ],
            operatorName: "测试",
            now: cst(12, 16, 12, 15),
            playFeedback: false
        )
        XCTAssertEqual(store.records.map(\.id), ["valid-tn"])
    }

    func testMonthlyScanWindowAndChunkedHistoryWindows() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        func cst(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0, _ second: Int = 0) -> Date {
            cal.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute, second: second))!
        }

        let now = cst(12, 16, 12, 30, 0)
        // 当前月窗口：本月 1 日 00:00:00 至 now
        let decWindow = DataAnomalyScanRange.monthWindow(forMonthKey: "2026-12", now: now)
        XCTAssertEqual(decWindow.start, cst(12, 1, 0, 0, 0))
        XCTAssertEqual(decWindow.end, now)

        // 历史整月窗口：11 月 1 日 00:00:00 至 11 月 30 日 23:59:59
        let novWindow = DataAnomalyScanRange.monthWindow(forMonthKey: "2026-11", now: now)
        XCTAssertEqual(novWindow.start, cst(11, 1, 0, 0, 0))
        XCTAssertEqual(novWindow.end, cst(11, 30, 23, 59, 59))

        // <= 7 天保持单段直拉，> 7 天自动 7 天无漏缝切片
        let shortWindow = DateInterval(start: cst(12, 9, 12, 30), end: now)
        XCTAssertEqual(PointHistoryScreen.chunkedWindows(for: shortWindow, maxChunkDays: 7).count, 1)

        let monthChunks = PointHistoryScreen.chunkedWindows(for: novWindow, maxChunkDays: 7)
        XCTAssertEqual(monthChunks.count, 5)
        XCTAssertEqual(monthChunks.first?.start, novWindow.start)
        XCTAssertEqual(monthChunks.last?.end, novWindow.end)
        for idx in 1..<monthChunks.count {
            XCTAssertEqual(monthChunks[idx].start, monthChunks[idx - 1].end)
        }
    }

    func testAppInstallGuardPurgesFreshInstallAndPreservesUpgrade() {
        // 1. 全新安装 / 卸载重装（UserDefaults 为空）-> 触发钥匙串清理并写入安装标记
        let freshSuite = "patrol.installguard.fresh.\(UUID().uuidString)"
        let freshDefaults = UserDefaults(suiteName: freshSuite)!
        defer { freshDefaults.removePersistentDomain(forName: freshSuite) }

        var freshPurgeCount = 0
        XCTAssertTrue(AppInstallGuard.purgeKeychainIfFreshInstall(defaults: freshDefaults) {
            freshPurgeCount += 1
        })
        XCTAssertEqual(freshPurgeCount, 1)
        XCTAssertTrue(freshDefaults.bool(forKey: AppInstallGuard.installMarkerKey))

        // 后续启动不再重复清理
        XCTAssertFalse(AppInstallGuard.purgeKeychainIfFreshInstall(defaults: freshDefaults) {
            freshPurgeCount += 1
        })
        XCTAssertEqual(freshPurgeCount, 1)

        // 2. 老版本覆盖升级（UserDefaults 保留了历史 user / session 标记）-> 绝不清理钥匙串，保持免登
        let upgradeSuite = "patrol.installguard.upgrade.\(UUID().uuidString)"
        let upgradeDefaults = UserDefaults(suiteName: upgradeSuite)!
        defer { upgradeDefaults.removePersistentDomain(forName: upgradeSuite) }
        upgradeDefaults.set("tester", forKey: "user")

        var upgradePurgeCount = 0
        XCTAssertFalse(AppInstallGuard.purgeKeychainIfFreshInstall(defaults: upgradeDefaults) {
            upgradePurgeCount += 1
        })
        XCTAssertEqual(upgradePurgeCount, 0)
        XCTAssertTrue(upgradeDefaults.bool(forKey: AppInstallGuard.installMarkerKey))
    }

    @MainActor
    func testDiskSWRCacheConcurrentReadsAndClearAllDiskAndWait() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("patrol-swr-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cache = DiskSWRCache(directory: tempDir)
        let ns = "https://swr.test|u1"
        for i in 0..<8 {
            cache.save(["item-\(i)", "value-\(i)"], namespace: ns, key: "k-\(i)")
        }
        // 确认 L1 内存立即可读，且清空 L1 后可并发从 L2 磁盘回填
        XCTAssertEqual(cache.peekMemory([String].self, namespace: ns, key: "k-3", freshTTL: 60)?.value, ["item-3", "value-3"])
        // 确定性等待异步编码与 barrier 写盘全部落定，杜绝 sleep 抖动
        await cache.flushPendingWrites()
        cache.clearMemory()
        XCTAssertNil(cache.peekMemory([String].self, namespace: ns, key: "k-3", freshTTL: 60))

        var loadedCount = 0
        await withTaskGroup(of: Bool.self) { group in
            for i in 0..<8 {
                group.addTask {
                    let hit = await cache.load([String].self, namespace: ns, key: "k-\(i)", freshTTL: 60)
                    return hit?.value == ["item-\(i)", "value-\(i)"] && hit?.isFresh == true
                }
            }
            for await ok in group {
                if ok { loadedCount += 1 }
            }
        }
        XCTAssertEqual(loadedCount, 8)
        XCTAssertGreaterThan(cache.diskUsageBytes(), 0)

        await cache.clearAllDiskAndWait()
        XCTAssertEqual(cache.diskUsageBytes(), 0)
        let afterClear = await cache.load([String].self, namespace: ns, key: "k-0", freshTTL: 60)
        XCTAssertNil(afterClear)
    }

    @MainActor
    func testDataAnomalyMultiDayRecoveryClearRecoveryCustomLimitAndExclusionReason() {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("patrol-v133-anomaly-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let limitSuite = "patrol.v133.limits.\(UUID().uuidString)"
        let limitDefaults = UserDefaults(suiteName: limitSuite)!
        defer { limitDefaults.removePersistentDomain(forName: limitSuite) }
        let isolatedLimitStore = SCADALimitStore(defaults: limitDefaults, storageKey: "limits", namespaceProvider: { "https://v133.test" })
        isolatedLimitStore.setLimit(SCADALimitRange(lower: 1.5, upper: 5.0, label: "自定义"), forPointID: "do-1", name: "好氧池溶解氧")

        let store = DataAnomalyStore(directory: tempDir, limitStore: isolatedLimitStore)
        store.updateAuthorizedPlants(["p1"])
        let t0 = Date(timeIntervalSince1970: 1_797_000_000)

        // 1. P1-58: 跨 5 天（120 小时 > 旧 72h 截断）的超标仍可正常刷新峰值并自动盖戳恢复
        store.observeLiveReadings(
            plantID: "p1", plantName: "那霍镇",
            readings: [(pointID: "tn-long", name: "出水总氮", valueText: "17.2 mg/L", digital: false)],
            operatorName: "测试", now: t0, playFeedback: false
        )
        let tDay4 = t0.addingTimeInterval(96 * 3600)
        store.observeLiveReadings(
            plantID: "p1", plantName: "那霍镇",
            readings: [(pointID: "tn-long", name: "出水总氮", valueText: "19.8 mg/L", digital: false)],
            operatorName: "测试", now: tDay4, playFeedback: false
        )
        XCTAssertEqual(store.records.count, 1)
        XCTAssertEqual(store.records.first?.peakNumeric ?? 0, 19.8, accuracy: 0.001)

        let tDay5 = t0.addingTimeInterval(120 * 3600)
        store.observeLiveReadings(
            plantID: "p1", plantName: "那霍镇",
            readings: [(pointID: "tn-long", name: "出水总氮", valueText: "12.4 mg/L", digital: false)],
            operatorName: "测试", now: tDay5, playFeedback: false
        )
        XCTAssertEqual(store.records.count, 1)
        XCTAssertEqual(store.records.first?.recoveredAt, tDay5)
        XCTAssertEqual(store.records.first?.recoveredValue, "12.4 mg/L")
        XCTAssertEqual(store.records.first?.durationMinutes, 120 * 60)

        // 2. P1-62: 清空恢复时间时同步重置 endedAt、durationMinutes 与 recoveredValue
        if let recID = store.records.first?.id {
            store.updateRecord(id: recID, status: .pending, reason: "复核中", recoveredAt: .some(nil), recoveredValue: "")
            let cleared = store.records.first { $0.id == recID }
            XCTAssertNil(cleared?.recoveredAt)
            XCTAssertEqual(cleared?.endedAt, t0)
            XCTAssertEqual(cleared?.durationMinutes, 0)
            XCTAssertEqual(cleared?.recoveredValue, "")
        } else {
            XCTFail("Expected TN record")
        }

        // 3. P1-56: 配置了自定义警戒线的非进出水测点（好氧池溶解氧）在 inflowOutflowOnly=true 下也能正常建档并持久化
        store.observeLiveReadings(
            plantID: "p1", plantName: "那霍镇",
            readings: [(pointID: "do-1", name: "好氧池溶解氧", valueText: "6.4 mg/L", digital: false)],
            operatorName: "测试", now: tDay5, playFeedback: false
        )
        XCTAssertTrue(store.records.contains { $0.pointID == "do-1" })
        store.flushPendingWritesForTesting()
        let reloaded = DataAnomalyStore(directory: tempDir, limitStore: isolatedLimitStore)
        XCTAssertTrue(reloaded.records.contains { $0.pointID == "do-1" })

        // 4. P1-61: 排除原因准确区分累计流量、SS 与进水非监测项
        XCTAssertNotNil(DataAnomalyStore.exclusionReason(kind: .exceedance, source: .curveImport, pointName: "出水流量累积", unitText: "m³", inflowOutflowOnly: false))
        XCTAssertNotNil(DataAnomalyStore.exclusionReason(kind: .exceedance, source: .curveImport, pointName: "出水 SS", unitText: "mg/L", inflowOutflowOnly: false))
        XCTAssertNotNil(DataAnomalyStore.exclusionReason(kind: .flatline, source: .curveImport, pointName: "进水 PH", unitText: "", inflowOutflowOnly: false))
        XCTAssertNotNil(DataAnomalyStore.exclusionReason(kind: .flatline, source: .curveImport, pointName: "进水流量", unitText: "m³/h", inflowOutflowOnly: false))
        XCTAssertNil(DataAnomalyStore.exclusionReason(kind: .exceedance, source: .curveImport, pointName: "出水 COD", unitText: "mg/L", inflowOutflowOnly: false))
        XCTAssertNil(DataAnomalyStore.exclusionReason(kind: .flatline, source: .curveImport, pointName: "进水氨氮", unitText: "mg/L", inflowOutflowOnly: false))
    }

    @MainActor
    func testKnowledgeOfflineCacheClearRespectsPreserveFavorites() {
        let suite = "com.patrol.checkin.tests.kb.preserve.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let doc = KnowledgeOfflineCache.CachedDoc(
            id: "fav-doc-1", title: "风机巡检作业指导书", subtitle: "离线必读",
            status: "1", version: "1.0", updatedAt: "2026-12-16", categoryName: "设备SOP", fileCount: 1
        )
        KnowledgeOfflineCache.saveDocs([doc], forTypeId: "cat-1", defaults: defaults)
        KnowledgeOfflineCache.saveDetail(
            .init(summary: "收藏详情", version: "1.0", updatedAt: "2026-12-16", attachments: [.init(id: 1, name: "sop.pdf", path: "/kb/sop.pdf", sizeBytes: 1024)]),
            forDocId: "fav-doc-1",
            defaults: defaults
        )
        KnowledgeOfflineCache.saveDetail(
            .init(summary: "非收藏详情", version: "1.0", updatedAt: "2026-12-16", attachments: []),
            forDocId: "plain-doc-2",
            defaults: defaults
        )
        XCTAssertTrue(KnowledgeOfflineCache.toggleFavorite(doc, defaults: defaults))
        XCTAssertTrue(KnowledgeOfflineCache.isFavorite(docId: "fav-doc-1", defaults: defaults))

        KnowledgeOfflineCache.clear(forServer: Net.server, userID: Net.shared.userid, preserveFavorites: true, defaults: defaults)
        XCTAssertTrue(KnowledgeOfflineCache.loadDocs(forTypeId: "cat-1", defaults: defaults).isEmpty)
        XCTAssertTrue(KnowledgeOfflineCache.isFavorite(docId: "fav-doc-1", defaults: defaults))
        XCTAssertNotNil(KnowledgeOfflineCache.loadDetail(forDocId: "fav-doc-1", defaults: defaults))
        XCTAssertNil(KnowledgeOfflineCache.loadDetail(forDocId: "plain-doc-2", defaults: defaults))

        KnowledgeOfflineCache.clear(forServer: Net.server, userID: Net.shared.userid, preserveFavorites: false, defaults: defaults)
        XCTAssertFalse(KnowledgeOfflineCache.isFavorite(docId: "fav-doc-1", defaults: defaults))
        XCTAssertNil(KnowledgeOfflineCache.loadDetail(forDocId: "fav-doc-1", defaults: defaults))
    }

    @MainActor
    func testDataAnomalyPerAccountAndPerPlantSeparateDiskStorageAndLeaderAccess() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("patrol-v134-account-plant-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let limitSuite = "patrol.v134.limits.\(UUID().uuidString)"
        let limitDefaults = UserDefaults(suiteName: limitSuite)!
        defer { limitDefaults.removePersistentDomain(forName: limitSuite) }
        let isolatedLimitStore = SCADALimitStore(defaults: limitDefaults, storageKey: "limits", namespaceProvider: { "https://v134.test" })

        let server = "https://v134.test"
        let t0 = Date(timeIntervalSince1970: 1_797_100_000)
        let monthKey = DataAnomalyRecord.monthKey(for: t0)

        // 0. 模拟旧版 v1.32 混合单文件 records_v1.json（同时含 A厂 与 B厂 历史记录）
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let legacyA = DataAnomalyRecord(
            id: "leg-A", dedupKey: "exceed|pA|tn-a|hi|leg", kind: .exceedance, source: .autoScan,
            status: .confirmed, plantID: "pA", plantName: "那霍镇", pointID: "tn-a", pointName: "出水总氮",
            unitText: "mg/L", startedAt: t0, endedAt: t0.addingTimeInterval(3600),
            recoveredAt: t0.addingTimeInterval(3600), recoveredValue: "12.0 mg/L",
            peakNumeric: 18.2, violatedUpper: true, detectedAt: t0, durationMinutes: 60, sampleCount: 3,
            observedValue: "峰值 18.2 mg/L", thresholdText: "≤15", reason: "", operatorName: "旧记录"
        )
        let legacyB = DataAnomalyRecord(
            id: "leg-B", dedupKey: "exceed|pB|tp-b|hi|leg", kind: .exceedance, source: .autoScan,
            status: .confirmed, plantID: "pB", plantName: "霞洞镇", pointID: "tp-b", pointName: "出水总磷",
            unitText: "mg/L", startedAt: t0, endedAt: t0.addingTimeInterval(3600),
            recoveredAt: t0.addingTimeInterval(3600), recoveredValue: "0.31 mg/L",
            peakNumeric: 0.68, violatedUpper: true, detectedAt: t0, durationMinutes: 60, sampleCount: 3,
            observedValue: "峰值 0.68 mg/L", thresholdText: "≤0.5", reason: "", operatorName: "旧记录"
        )
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        try enc.encode([legacyA, legacyB]).write(to: tempDir.appendingPathComponent("records_v1.json"))

        let store = DataAnomalyStore(directory: tempDir, limitStore: isolatedLimitStore)

        // 1. 普通 A厂 账号 userA 登录：只迁移并看见 A厂，绝不看见 B厂，且无法写入 B厂 数据
        store.bindAccountSession(server: server, userID: "userA", authorizedPlantIDs: ["pA"], isMultiPlantLeader: false, loadSynchronously: true)
        XCTAssertFalse(store.isMultiPlantLeader)
        XCTAssertEqual(store.records.map(\.id), ["leg-A"])
        store.config.flatlineHours = 4
        store.config.setOutflowFlowUpperLimit(120, forPlantID: "pA")
        store.observeLiveReadings(
            plantID: "pA", plantName: "那霍镇",
            readings: [(pointID: "cod-a", name: "出水 COD", valueText: "48.5 mg/L", digital: false)],
            operatorName: "员工A", now: t0.addingTimeInterval(7200), playFeedback: false
        )
        // 越权写入 B厂 必须被拦截
        store.observeLiveReadings(
            plantID: "pB", plantName: "霞洞镇",
            readings: [(pointID: "cod-b", name: "出水 COD", valueText: "52.0 mg/L", digital: false)],
            operatorName: "员工A", now: t0.addingTimeInterval(7200), playFeedback: false
        )
        XCTAssertEqual(store.records.count, 2)
        XCTAssertTrue(store.records.allSatisfy { $0.plantID == "pA" })
        store.flushPendingWritesForTesting()

        // 2. 退出并切换至普通 B厂 账号 userB：内存先清零，只看见 B厂 历史，配置完全独立
        store.resetSessionTransientState()
        XCTAssertTrue(store.records.isEmpty)
        store.bindAccountSession(server: server, userID: "userB", authorizedPlantIDs: ["pB"], isMultiPlantLeader: false, loadSynchronously: true)
        XCTAssertEqual(store.records.map(\.id), ["leg-B"])
        XCTAssertEqual(store.config.flatlineHours, 6)
        XCTAssertNil(store.config.effectiveOutflowFlowUpperLimit(forPlantID: "pB"))
        // B厂 越权读取或写入 A厂 均被隔离
        XCTAssertEqual(store.records(forMonth: monthKey, plantID: "pA").count, 0)
        store.observeLiveReadings(
            plantID: "pA", plantName: "那霍镇",
            readings: [(pointID: "tn-a2", name: "出水总氮", valueText: "20.0 mg/L", digital: false)],
            operatorName: "员工B", now: t0.addingTimeInterval(10800), playFeedback: false
        )
        XCTAssertTrue(store.records.allSatisfy { $0.plantID == "pB" })
        store.flushPendingWritesForTesting()

        // 3. 同在 A厂 的另一名员工账号 userA2：与 userA 各自独立保存，互不混用配置和新增记录
        store.resetSessionTransientState()
        store.bindAccountSession(server: server, userID: "userA2", authorizedPlantIDs: ["pA"], isMultiPlantLeader: false, loadSynchronously: true)
        XCTAssertEqual(store.records.map(\.id), ["leg-A"])
        XCTAssertEqual(store.config.flatlineHours, 6)

        // 4. 切回 userA：完整恢复 userA 自己的 2 条记录与 4 小时配置，仍无任何 B厂 记录
        store.resetSessionTransientState()
        store.bindAccountSession(server: server, userID: "userA", authorizedPlantIDs: ["pA"], isMultiPlantLeader: false, loadSynchronously: true)
        XCTAssertEqual(store.records.count, 2)
        XCTAssertEqual(store.config.flatlineHours, 4)
        XCTAssertEqual(store.config.effectiveOutflowFlowUpperLimit(forPlantID: "pA"), 120)
        XCTAssertTrue(store.records.allSatisfy { $0.plantID == "pA" })

        // 5. 高权限领导账号 leader1（管辖 pA/pB/pC）：可查看全部所辖厂区，且每个厂区按独立文件落盘保存
        store.resetSessionTransientState()
        store.bindAccountSession(server: server, userID: "leader1", authorizedPlantIDs: ["pA", "pB", "pC"], isMultiPlantLeader: true, loadSynchronously: true)
        XCTAssertTrue(store.isMultiPlantLeader)
        XCTAssertEqual(Set(store.records.map(\.plantID)), ["pA", "pB"])
        store.observeLiveReadings(
            plantID: "pC", plantName: "望夫镇",
            readings: [(pointID: "nh3-c", name: "出水氨氮", valueText: "8.2 mg/L", digital: false)],
            operatorName: "领导", now: t0.addingTimeInterval(14400), playFeedback: false
        )
        store.flushPendingWritesForTesting()
        let leaderSummary = store.monthlySummary(monthKey: monthKey, plantID: nil)
        XCTAssertEqual(leaderSummary.effectiveTotal, 3)
        XCTAssertEqual(leaderSummary.plantBreakdown.count, 3)

        // 校验领导目录下 pA/pB/pC 各自保存为 3 个独立厂区 JSON 文件
        let leaderPlantsDir = DataAnomalyStore.accountDirectoryURL(root: tempDir, accountKey: "\(server)|leader1")
            .appendingPathComponent("plants", isDirectory: true)
        let savedFiles = try FileManager.default.contentsOfDirectory(atPath: leaderPlantsDir.path).filter { $0.hasSuffix(".json") }
        XCTAssertEqual(savedFiles.count, 3)

        // 删除 pB 记录后重登 leader1：pB 厂区文件被同步清除，不会僵尸复活，pA 与 pC 完好保留
        store.deleteRecord(id: "leg-B")
        store.flushPendingWritesForTesting()
        store.resetSessionTransientState()
        store.bindAccountSession(server: server, userID: "leader1", authorizedPlantIDs: ["pA", "pB", "pC"], isMultiPlantLeader: true, loadSynchronously: true)
        XCTAssertEqual(Set(store.records.map(\.plantID)), ["pA", "pC"])
        XCTAssertEqual(store.records.count, 2)
    }

    @MainActor
    func testDataAnomalyYearlySummaryLeaderRankingZeroPaddedHoursAndFlowDeduplication() throws {
        // 1. 凌晨小时补零（01时52分 / 03时53分，不要 3时）
        var comps = DateComponents()
        comps.timeZone = TimeZone(identifier: "Asia/Shanghai")
        comps.year = 2026; comps.month = 12; comps.day = 1; comps.hour = 1; comps.minute = 52
        let start1 = DataAnomalyRecord.shanghaiCalendar.date(from: comps)!
        comps.hour = 3; comps.minute = 53
        let rec1 = DataAnomalyRecord.shanghaiCalendar.date(from: comps)!
        let earlyText = DataAnomalyRecord.makeLeaderBriefText(
            kind: .exceedance,
            pointName: "出水 TN",
            startedAt: start1,
            recoveredAt: rec1,
            durationMinutes: 121
        )
        XCTAssertEqual(earlyText, "12月1日01时52分出水总氮超标，03时53分恢复正常")

        // 2. 年度报告总量与领导多厂排名（按月 + 全年）
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("patrol-v140-yearly-rank-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let limitSuite = "patrol.v140.limits.\(UUID().uuidString)"
        let limitDefaults = UserDefaults(suiteName: limitSuite)!
        defer { limitDefaults.removePersistentDomain(forName: limitSuite) }
        let isolatedLimitStore = SCADALimitStore(defaults: limitDefaults, storageKey: "limits", namespaceProvider: { "https://v140.test" })
        let store = DataAnomalyStore(directory: tempDir, limitStore: isolatedLimitStore)
        store.bindAccountSession(server: "https://v140.test", userID: "leader-rank", authorizedPlantIDs: ["pA", "pB", "pC"], isMultiPlantLeader: true, loadSynchronously: true)

        func makeRec(id: String, plantID: String, plantName: String, month: Int, day: Int, kind: DataAnomalyRecord.Kind = .exceedance, status: DataAnomalyRecord.Status = .confirmed) -> DataAnomalyRecord {
            var c = DateComponents()
            c.timeZone = TimeZone(identifier: "Asia/Shanghai")
            c.year = 2026; c.month = month; c.day = day; c.hour = 10; c.minute = 0
            let d = DataAnomalyRecord.shanghaiCalendar.date(from: c)!
            return DataAnomalyRecord(
                id: id, dedupKey: id, kind: kind, source: .manual, status: status,
                plantID: plantID, plantName: plantName, pointID: "pt-\(id)", pointName: "出水 TP",
                unitText: "mg/L", startedAt: d, endedAt: d.addingTimeInterval(3600),
                recoveredAt: d.addingTimeInterval(3600), recoveredValue: "0.2 mg/L",
                peakNumeric: 0.6, violatedUpper: true, detectedAt: d, durationMinutes: 60, sampleCount: 2,
                observedValue: "峰值 0.6 mg/L", thresholdText: "≤0.5", reason: "", operatorName: "测试"
            )
        }
        // 11月: pB 2份, pA 1份; 12月: pA 3份 (另含1份误报不计入), pB 1份, pC 1份
        _ = store.upsert(makeRec(id: "r1", plantID: "pB", plantName: "霞洞镇", month: 11, day: 5), persistImmediately: false)
        _ = store.upsert(makeRec(id: "r2", plantID: "pB", plantName: "霞洞镇", month: 11, day: 9, kind: .flatline), persistImmediately: false)
        _ = store.upsert(makeRec(id: "r3", plantID: "pA", plantName: "那霍镇", month: 11, day: 12), persistImmediately: false)
        _ = store.upsert(makeRec(id: "r4", plantID: "pA", plantName: "那霍镇", month: 12, day: 1), persistImmediately: false)
        _ = store.upsert(makeRec(id: "r5", plantID: "pA", plantName: "那霍镇", month: 12, day: 3), persistImmediately: false)
        _ = store.upsert(makeRec(id: "r6", plantID: "pA", plantName: "那霍镇", month: 12, day: 5, kind: .flatline), persistImmediately: false)
        _ = store.upsert(makeRec(id: "r7", plantID: "pA", plantName: "那霍镇", month: 12, day: 6, status: .falsePositive), persistImmediately: false)
        _ = store.upsert(makeRec(id: "r8", plantID: "pB", plantName: "霞洞镇", month: 12, day: 7), persistImmediately: false)
        _ = store.upsert(makeRec(id: "r9", plantID: "pC", plantName: "望夫镇", month: 12, day: 8), persistImmediately: false)

        let novSummary = store.monthlySummary(monthKey: "2026-11", plantID: nil)
        XCTAssertEqual(novSummary.plantRanking.first?.plantID, "pB")
        XCTAssertEqual(novSummary.plantRanking.first?.total, 2)

        let decSummary = store.monthlySummary(monthKey: "2026-12", plantID: nil)
        XCTAssertEqual(decSummary.effectiveTotal, 5)
        XCTAssertEqual(decSummary.plantRanking.first?.plantID, "pA")
        XCTAssertEqual(decSummary.plantRanking.first?.total, 3)

        let yrSummary = store.yearlySummary(year: 2026, plantID: nil)
        XCTAssertEqual(yrSummary.effectiveTotal, 8)
        XCTAssertEqual(yrSummary.plantRanking.map(\.plantID), ["pA", "pB", "pC"])
        XCTAssertEqual(yrSummary.plantRanking.map(\.total), [4, 3, 1])
        let m11 = yrSummary.monthlyItems.first { $0.month == 11 }
        let m12 = yrSummary.monthlyItems.first { $0.month == 12 }
        XCTAssertEqual(m11?.topPlantName, "霞洞镇")
        XCTAssertEqual(m11?.topPlantCount, 2)
        XCTAssertEqual(m12?.topPlantName, "那霍镇")
        XCTAssertEqual(m12?.topPlantCount, 3)

        // 普通单厂视角只统计本厂今年报告总数
        let plantASummary = store.yearlySummary(year: 2026, plantID: "pA")
        XCTAssertEqual(plantASummary.effectiveTotal, 4)
        XCTAssertEqual(store.records(forYear: 2026, plantID: "pA").filter(\.isEffectiveReport).count, 4)

        // 3. WorkOrderFlowEntry.decode 去重重复的审核节点并合并唯一照片
        let dupPayload: [String: Any] = [
            "businessUnitRecords": [
                [
                    "id": "same-id", "taskName": "审核", "record": "审核结果为：通过。提交至：谭亮。",
                    "insdt": "2026-12-16 16:53:00", "user": ["caption": "谭亮"],
                    "files": [["filepath": "/a/1.jpg", "filename": "1.jpg"], ["filepath": "/a/2.jpg", "filename": "2.jpg"]]
                ],
                [
                    "id": "same-id", "taskName": "审核", "record": "审核结果为：通过。提交至：谭亮。",
                    "insdt": "2026-12-16 16:53:00", "user": ["caption": "谭亮"],
                    "files": [["filepath": "/a/1.jpg", "filename": "1.jpg"], ["filepath": "/a/3.jpg", "filename": "3.jpg"]]
                ],
                [
                    "id": "same-id", "taskName": "审核", "record": "审核结果为：通过。提交至：谭亮。",
                    "insdt": "2026-12-16 16:53:00", "user": ["caption": "谭亮"],
                    "files": [["filepath": "/a/2.jpg", "filename": "2.jpg"]]
                ]
            ]
        ]
        let decodedEntries = WorkOrderFlowEntry.decode(dupPayload)
        XCTAssertEqual(decodedEntries.count, 1)
        XCTAssertEqual(decodedEntries.first?.files.map(\.filepath), ["/a/1.jpg", "/a/2.jpg", "/a/3.jpg"])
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
        if path.hasSuffix("/code10002") {
            return request.value(forHTTPHeaderField: "token") == "new-session"
                ? (200, "{\"code\":1,\"rows\":[]}")
                : (200, "{\"code\":10002,\"msg\":null}")
        }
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
