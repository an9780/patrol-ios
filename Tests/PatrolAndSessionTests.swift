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
        XCTAssertEqual(WeChatPhotoEditorView.TextStyle.softPill.next, .plain)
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

        let manager = FloatingCameraPIPManager.shared
        manager.dismiss()
        manager.returnTarget = nil
        let cam = GenericRow(id: "cam-1", title: "1号生化池", subtitle: "", status: "", raw: ["cameraIndexCode": "cam-1"])
        let url = URL(string: "rtsp://127.0.0.1:18554/live")!
        manager.present(camera: cam, cameras: [cam], plantName: "测试厂区", unitId: "u1", url: url, preferSoftwareDecode: true)
        XCTAssertEqual(manager.activeStream?.cameraID, "cam-1")
        XCTAssertEqual(manager.softwareDecode, true)

        manager.openPlayer(fullscreen: true)
        XCTAssertNil(manager.activeStream)
        try? await Task.sleep(nanoseconds: 140_000_000)
        XCTAssertEqual(manager.returnTarget?.camera.id, "cam-1")
        XCTAssertEqual(manager.returnTarget?.initialStreamURL, url)
        XCTAssertEqual(manager.returnTarget?.startInFullscreen, true)
        manager.returnTarget = nil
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
        XCTAssertEqual(SCADALimitPresets.presets(for: "出水SS").first?.upper, 10)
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
