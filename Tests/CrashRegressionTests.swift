import XCTest
@testable import PatrolCheckin

final class CrashRegressionTests: XCTestCase {
    private func shanghaiDate(year: Int, month: Int, day: Int, hour: Int, minute: Int) -> Date {
        var comps = DateComponents()
        comps.timeZone = TimeZone(identifier: "Asia/Shanghai")
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.second = 0
        return DataAnomalyRecord.shanghaiCalendar.date(from: comps)!
    }

    func testDefaultFlatlineHoursIsSixAndDecodesMissingKeyAsSix() throws {
        let fresh = DataAnomalyConfig()
        XCTAssertEqual(fresh.flatlineHours, 6)

        let decoded = try JSONDecoder().decode(DataAnomalyConfig.self, from: Data("{}".utf8))
        XCTAssertEqual(decoded.flatlineHours, 6)
    }

    func testEffluentPHNeverTriggersFlatlineAndEvaluatesClockHourAverages() throws {
        // 1. 出水 pH 连续 12 小时恒定 7.12 -> 绝不产生同值异常
        let start = shanghaiDate(year: 2026, month: 12, day: 6, hour: 0, minute: 0)
        let flatPHSamples = (0...12).map { h in
            HistorySample(time: start.addingTimeInterval(Double(h) * 3600), value: 7.12)
        }
        let flatDetected = DataAnomalyDetector.analyzeSeries(
            samples: flatPHSamples,
            pointID: "ph-1",
            pointName: "出水 PH",
            unitText: "",
            plantID: "p1",
            plantName: "霞洞镇",
            customLimit: nil,
            flatlineHours: 6,
            source: .autoScan,
            operatorName: "测试",
            now: start.addingTimeInterval(13 * 3600)
        )
        XCTAssertTrue(flatDetected.isEmpty, "出水 pH 绝不能产生数据同值异常")
        XCTAssertNotNil(DataAnomalyStore.exclusionReason(
            kind: .flatline,
            source: .autoScan,
            pointName: "出水 PH",
            unitText: "",
            inflowOutflowOnly: false
        ))

        // 2. 出水 pH 瞬时跌落至 0 持续 5 分钟（15:47–15:52）其余时间 6.95 -> 15时均值 ≈ 6.37（6~9 正常）-> 默认绝不记录为异常！
        let t1500 = shanghaiDate(year: 2026, month: 12, day: 6, hour: 15, minute: 0)
        let briefDropSamples: [HistorySample] = [
            HistorySample(time: t1500, value: 6.95),
            HistorySample(time: shanghaiDate(year: 2026, month: 12, day: 6, hour: 15, minute: 30), value: 6.95),
            HistorySample(time: shanghaiDate(year: 2026, month: 12, day: 6, hour: 15, minute: 47), value: 0.0),
            HistorySample(time: shanghaiDate(year: 2026, month: 12, day: 6, hour: 15, minute: 52), value: 6.95),
            HistorySample(time: shanghaiDate(year: 2026, month: 12, day: 6, hour: 16, minute: 10), value: 6.95)
        ]
        let briefDetected = DataAnomalyDetector.analyzeSeries(
            samples: briefDropSamples,
            pointID: "ph-1",
            pointName: "出水 PH",
            unitText: "",
            plantID: "p1",
            plantName: "霞洞镇",
            customLimit: nil,
            flatlineHours: 6,
            source: .autoScan,
            operatorName: "测试",
            now: shanghaiDate(year: 2026, month: 12, day: 6, hour: 17, minute: 0)
        )
        XCTAssertTrue(briefDetected.isEmpty, "出水 pH 自然小时均值在 6~9 正常范围内绝不能记录为异常")

        // 历史曲线页预览（includeCompliantPH: true）仍可计算准确小时均值展示给操作员
        let briefPreview = DataAnomalyDetector.analyzeSeries(
            samples: briefDropSamples,
            pointID: "ph-1",
            pointName: "出水 PH",
            unitText: "",
            plantID: "p1",
            plantName: "霞洞镇",
            customLimit: nil,
            flatlineHours: 6,
            source: .curveImport,
            operatorName: "测试",
            now: shanghaiDate(year: 2026, month: 12, day: 6, hour: 17, minute: 0),
            includeCompliantPH: true
        )
        XCTAssertEqual(briefPreview.count, 1)
        let briefRec = try XCTUnwrap(briefPreview.first)
        XCTAssertEqual(briefRec.hourlyAverageCompliant, true)
        XCTAssertGreaterThan(briefRec.hourlyAverage ?? 0, 6.0)
        XCTAssertTrue(briefRec.hourlyAverageDetail.contains("15时均值"))

        // 3. 出水 pH 跨整点跌落至 0（15:47–16:09，共 22 分钟）-> 15时均值 ≈ 5.44 < 6 超标 -> 必须记录异常！
        let longDropSamples: [HistorySample] = [
            HistorySample(time: shanghaiDate(year: 2026, month: 12, day: 6, hour: 14, minute: 30), value: 6.95),
            HistorySample(time: t1500, value: 6.95),
            HistorySample(time: shanghaiDate(year: 2026, month: 12, day: 6, hour: 15, minute: 47), value: 0.0),
            HistorySample(time: shanghaiDate(year: 2026, month: 12, day: 6, hour: 16, minute: 9), value: 6.95),
            HistorySample(time: shanghaiDate(year: 2026, month: 12, day: 6, hour: 17, minute: 10), value: 6.95)
        ]
        let longDetected = DataAnomalyDetector.analyzeSeries(
            samples: longDropSamples,
            pointID: "ph-1",
            pointName: "出水 PH",
            unitText: "",
            plantID: "p1",
            plantName: "霞洞镇",
            customLimit: nil,
            flatlineHours: 6,
            source: .autoScan,
            operatorName: "测试",
            now: shanghaiDate(year: 2026, month: 12, day: 6, hour: 18, minute: 0)
        )
        XCTAssertEqual(longDetected.count, 1)
        let longRec = try XCTUnwrap(longDetected.first)
        XCTAssertEqual(longRec.hourlyAverageCompliant, false)
        XCTAssertFalse(longRec.isPHHourlyExempt)
        XCTAssertTrue(longRec.isEffectiveReport, "1小时均值 < 6 必须计入正式超标报告")
        XCTAssertLessThan(longRec.hourlyAverage ?? 9.9, 6.0)
        XCTAssertTrue(longRec.hourlyAverageDetail.contains("15时均值"))
        XCTAssertTrue(longRec.hourlyAverageDetail.contains("16时均值"))

        // 4. 出水 pH 飙高导致自然小时均值 > 9 -> 必须记录异常！
        let highPHSamples: [HistorySample] = [
            HistorySample(time: shanghaiDate(year: 2026, month: 12, day: 6, hour: 11, minute: 0), value: 7.2),
            HistorySample(time: shanghaiDate(year: 2026, month: 12, day: 6, hour: 11, minute: 10), value: 9.8),
            HistorySample(time: shanghaiDate(year: 2026, month: 12, day: 6, hour: 12, minute: 0), value: 7.2)
        ]
        let highDetected = DataAnomalyDetector.analyzeSeries(
            samples: highPHSamples,
            pointID: "ph-1",
            pointName: "出水 PH",
            unitText: "",
            plantID: "p1",
            plantName: "霞洞镇",
            customLimit: nil,
            flatlineHours: 6,
            source: .autoScan,
            operatorName: "测试",
            now: shanghaiDate(year: 2026, month: 12, day: 6, hour: 13, minute: 0)
        )
        XCTAssertEqual(highDetected.count, 1)
        XCTAssertEqual(highDetected.first?.hourlyAverageCompliant, false)
        XCTAssertGreaterThan(highDetected.first?.hourlyAverage ?? 0, 9.0)
    }

    @MainActor
    func testSectorExtractionRankingAnalyticsAndDataClearingIsolation() throws {
        let units: [OrgUnit] = [
            OrgUnit(id: "co-1", name: "粤西区域中心", type: "C", depth: 0, hasChildren: true),
            OrgUnit(id: "sec-db", name: "电白广业环境", type: "B", depth: 1, hasChildren: true),
            OrgUnit(id: "p-xd", name: "霞洞镇", type: "W", depth: 2, hasChildren: false),
            OrgUnit(id: "p-nh", name: "那霍镇", type: "W", depth: 2, hasChildren: false),
            OrgUnit(id: "p-lt", name: "林头镇", type: "W", depth: 2, hasChildren: false),
            OrgUnit(id: "sec-gz", name: "高州环保科技", type: "B", depth: 1, hasChildren: true),
            OrgUnit(id: "p-cp", name: "长坡石龙圩", type: "W", depth: 2, hasChildren: false),
            OrgUnit(id: "p-gz", name: "根子镇", type: "W", depth: 2, hasChildren: false)
        ]

        let sectors = OrgUnit.extractSectors(from: units)
        XCTAssertEqual(sectors.count, 2)
        XCTAssertEqual(sectors[0].shortName, "电白")
        XCTAssertEqual(sectors[0].plantIDs, Set(["p-xd", "p-nh", "p-lt"]))
        XCTAssertEqual(sectors[1].shortName, "高州")
        XCTAssertEqual(sectors[1].plantIDs, Set(["p-cp", "p-gz"]))

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("patrol-v146-ranking-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let limitSuite = "patrol.v146.limits.\(UUID().uuidString)"
        let limitDefaults = UserDefaults(suiteName: limitSuite)!
        defer { limitDefaults.removePersistentDomain(forName: limitSuite) }
        let isolatedLimitStore = SCADALimitStore(defaults: limitDefaults, storageKey: "limits", namespaceProvider: { "https://v146.test" })
        let store = DataAnomalyStore(directory: tempDir, limitStore: isolatedLimitStore)
        store.bindAccountSession(
            server: "https://v146.test",
            userID: "leader-v146",
            authorizedPlantIDs: ["p-xd", "p-nh", "p-lt", "p-cp", "p-gz"],
            isMultiPlantLeader: true,
            loadSynchronously: true
        )

        let dec10 = shanghaiDate(year: 2026, month: 12, day: 10, hour: 10, minute: 0)
        let nov10 = shanghaiDate(year: 2026, month: 11, day: 10, hour: 10, minute: 0)

        @discardableResult
        func insertRec(
            id: String,
            plantID: String,
            plantName: String,
            pointName: String,
            kind: DataAnomalyRecord.Kind,
            at date: Date,
            durMin: Int = 90,
            phCompliant: Bool? = nil
        ) -> DataAnomalyStore.UpsertOutcome {
            let rec = DataAnomalyRecord(
                id: id, dedupKey: id, kind: kind, source: .autoScan, status: .pending,
                plantID: plantID, plantName: plantName, pointID: "pt-\(id)", pointName: pointName,
                unitText: "mg/L", startedAt: date, endedAt: date.addingTimeInterval(Double(durMin) * 60),
                recoveredAt: date.addingTimeInterval(Double(durMin) * 60), recoveredValue: "10",
                peakNumeric: 20, violatedUpper: true,
                hourlyAverage: phCompliant != nil ? (phCompliant == true ? 6.65 : 5.44) : nil,
                hourlyAverageCompliant: phCompliant,
                hourlyAverageDetail: phCompliant == true ? "10时均值 6.65（正常，免报）" : (phCompliant == false ? "10时均值 5.44（<6 超标需汇报）" : ""),
                detectedAt: date, durationMinutes: durMin, sampleCount: 4,
                observedValue: "峰值 20", thresholdText: "≤15", reason: "", operatorName: "测试"
            )
            return store.upsert(rec, persistImmediately: false)
        }

        // 先模拟旧 3 小时规则写入一条 4h 短同值 + 正常 6h 以上同值与超标；同时验证小时均值正常(6~9)的 pH 直接被拒收
        store.config.flatlineHours = 3
        XCTAssertEqual(insertRec(id: "d1", plantID: "p-xd", plantName: "霞洞镇", pointName: "出水 TN", kind: .exceedance, at: dec10), .inserted)
        XCTAssertEqual(insertRec(id: "d2", plantID: "p-xd", plantName: "霞洞镇", pointName: "出水 TP", kind: .exceedance, at: dec10.addingTimeInterval(3600)), .inserted)
        XCTAssertEqual(insertRec(id: "d3", plantID: "p-xd", plantName: "霞洞镇", pointName: "出水氨氮", kind: .flatline, at: dec10.addingTimeInterval(7200), durMin: 240), .inserted)
        XCTAssertEqual(insertRec(id: "d4-ok-ph", plantID: "p-xd", plantName: "霞洞镇", pointName: "出水 PH", kind: .exceedance, at: dec10.addingTimeInterval(10800), durMin: 5, phCompliant: true), .unchanged)
        XCTAssertEqual(insertRec(id: "d4-nil-ph", plantID: "p-xd", plantName: "霞洞镇", pointName: "出水 PH", kind: .exceedance, at: dec10.addingTimeInterval(12000), durMin: 5, phCompliant: nil), .unchanged)
        XCTAssertEqual(insertRec(id: "d4-bad-ph", plantID: "p-xd", plantName: "霞洞镇", pointName: "出水 PH", kind: .exceedance, at: dec10.addingTimeInterval(14400), durMin: 25, phCompliant: false), .inserted)
        XCTAssertEqual(insertRec(id: "d5", plantID: "p-nh", plantName: "那霍镇", pointName: "进水氨氮", kind: .flatline, at: dec10, durMin: 480), .inserted)
        // 高州板块：长坡石龙圩 1份 12月 + 1份 11月；根子镇 0份（达标）
        XCTAssertEqual(insertRec(id: "g1", plantID: "p-cp", plantName: "长坡石龙圩", pointName: "出水 COD", kind: .exceedance, at: dec10), .inserted)
        XCTAssertEqual(insertRec(id: "g2", plantID: "p-cp", plantName: "长坡石龙圩", pointName: "出水 COD", kind: .exceedance, at: nov10), .inserted)

        // 切回 6 小时 -> 必须立刻自动清除 d3（4h 短同值），保留 d5（8h 同值），并且之后再写入 <6h 同值直接拒收
        XCTAssertEqual(store.countFlatlineShorterThan(hours: 6, plantIDs: sectors[0].plantIDs), 1)
        store.config.flatlineHours = 6
        XCTAssertEqual(store.lastAutoPurgedShortFlatlineCount, 1)
        XCTAssertFalse(store.records.contains { $0.id == "d3" }, "切到 6 小时后应立刻自动清除 4 小时旧同值")
        XCTAssertTrue(store.records.contains { $0.id == "d5" })
        XCTAssertEqual(insertRec(id: "d3-retry", plantID: "p-xd", plantName: "霞洞镇", pointName: "出水氨氮", kind: .flatline, at: dec10.addingTimeInterval(18000), durMin: 240), .unchanged, "6 小时规则下低于 6 小时的同值绝不能写入")

        let allPlantOpts = units.filter(\.isPlant).map { (id: $0.id, name: $0.name) }

        // 1. 全厂 12月排名分析：总计 5 份有效（d1, d2, d4-bad-ph, d5, g1），电白 4 份 vs 高州 1 份，零异常厂区 2 座
        let allAnalytics = store.rankingAnalytics(
            isYearly: false,
            monthKey: "2026-12",
            year: 2026,
            scopePlantIDs: nil,
            allPlantsInScope: allPlantOpts,
            sectors: sectors
        )
        XCTAssertEqual(allAnalytics.effectiveTotal, 5)
        XCTAssertEqual(allAnalytics.sectorBreakdown.count, 2)
        XCTAssertEqual(allAnalytics.sectorBreakdown[0].shortName, "电白")
        XCTAssertEqual(allAnalytics.sectorBreakdown[0].totalReports, 4)
        XCTAssertEqual(allAnalytics.sectorBreakdown[1].shortName, "高州")
        XCTAssertEqual(allAnalytics.sectorBreakdown[1].totalReports, 1)
        XCTAssertEqual(Set(allAnalytics.zeroAnomalyPlants.map(\.id)), Set(["p-lt", "p-gz"]))

        // 2. 按电白板块单独统计
        let dbAnalytics = store.rankingAnalytics(
            isYearly: false,
            monthKey: "2026-12",
            year: 2026,
            scopePlantIDs: sectors[0].plantIDs,
            allPlantsInScope: allPlantOpts,
            sectors: sectors
        )
        XCTAssertEqual(dbAnalytics.effectiveTotal, 4)
        XCTAssertEqual(dbAnalytics.totalPlantsInScope, 3)
        XCTAssertEqual(dbAnalytics.zeroAnomalyPlants.map(\.id), ["p-lt"])

        // 3. 清除电白板块 2026-12 数据 -> 高州板块 12月与 11月记录毫发无损
        let clearedDB = store.clearRecords(forMonth: "2026-12", plantIDs: sectors[0].plantIDs)
        XCTAssertEqual(clearedDB, 4) // d1, d2, d4-bad-ph, d5
        XCTAssertEqual(store.records.map(\.id).sorted(), ["g1", "g2"])

        // 4. 清空剩余数据
        let clearedAll = store.clearAllRecords(plantIDs: nil)
        XCTAssertEqual(clearedAll, 2)
        XCTAssertTrue(store.records.isEmpty)

        // 5. 验证旧版 v1.42 磁盘配置（flatlineHours=3 无 configVersion）升级加载时自动升为 6h 并清除磁盘里不足 6h 的旧同值与免报 pH
        let legacyDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("patrol-v146-legacy-mig-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: legacyDir) }
        try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        try Data("{\"flatlineHours\":3}".utf8).write(to: legacyDir.appendingPathComponent("config_v1.json"))
        let legacyEnc = JSONEncoder()
        legacyEnc.dateEncodingStrategy = .iso8601
        let legacyRecs: [DataAnomalyRecord] = [
            DataAnomalyRecord(
                id: "old-4h", dedupKey: "old-4h", kind: .flatline, source: .autoScan, status: .pending,
                plantID: "p-xd", plantName: "霞洞镇", pointID: "pt-1", pointName: "出水 TN", unitText: "mg/L",
                startedAt: dec10, endedAt: dec10.addingTimeInterval(4 * 3600), recoveredAt: dec10.addingTimeInterval(4 * 3600),
                detectedAt: dec10, durationMinutes: 240, sampleCount: 5, observedValue: "14.22", thresholdText: "≥3h", reason: "", operatorName: ""
            ),
            DataAnomalyRecord(
                id: "old-8h", dedupKey: "old-8h", kind: .flatline, source: .autoScan, status: .pending,
                plantID: "p-xd", plantName: "霞洞镇", pointID: "pt-2", pointName: "出水氨氮", unitText: "mg/L",
                startedAt: dec10, endedAt: dec10.addingTimeInterval(8 * 3600), recoveredAt: dec10.addingTimeInterval(8 * 3600),
                detectedAt: dec10, durationMinutes: 480, sampleCount: 9, observedValue: "1.53", thresholdText: "≥3h", reason: "", operatorName: ""
            ),
            DataAnomalyRecord(
                id: "old-ok-ph", dedupKey: "old-ok-ph", kind: .exceedance, source: .autoScan, status: .pending,
                plantID: "p-xd", plantName: "霞洞镇", pointID: "pt-ph", pointName: "出水 PH", unitText: "",
                startedAt: dec10, endedAt: dec10.addingTimeInterval(300), recoveredAt: dec10.addingTimeInterval(300),
                hourlyAverage: 6.68, hourlyAverageCompliant: true, hourlyAverageDetail: "10时均值 6.68（正常，免报）",
                detectedAt: dec10, durationMinutes: 5, sampleCount: 2, observedValue: "谷值 0", thresholdText: "6~9", reason: "", operatorName: ""
            )
        ]
        try legacyEnc.encode(legacyRecs).write(to: legacyDir.appendingPathComponent("records_v1.json"))
        let upgradedStore = DataAnomalyStore(directory: legacyDir, limitStore: isolatedLimitStore)
        XCTAssertEqual(upgradedStore.config.flatlineHours, 6, "旧版默认 3 小时配置应自动迁移至 6 小时")
        XCTAssertEqual(upgradedStore.records.map(\.id), ["old-8h"], "读盘时应自动剔除不足 6 小时旧同值与小时均值达标 pH")
    }

    func testDiskSWRCacheMemoryWarningDoesNotAbortDiskWriteOrRead() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("patrol-v143-swr-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cache = DiskSWRCache(directory: tempDir)
        let payload = Data("{\"ok\":true}".utf8)
        cache.saveRawData(payload, namespace: "test-ns", key: "k-memory-safe")
        // 立刻触发内存清理（模拟 didReceiveMemoryWarning），不应取消刚排队的磁盘落盘或后续读盘
        cache.clearMemory()
        await cache.flushPendingWrites()

        let readBack = await cache.loadRawData(namespace: "test-ns", key: "k-memory-safe", freshTTL: 300)
        XCTAssertEqual(readBack?.value, payload)
        await cache.clearAllDiskAndWait()
    }
}
