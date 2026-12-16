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

        // 2. 出水 pH 瞬时跌落至 0 持续 5 分钟（15:47–15:52）其余时间 6.95 -> 15时均值 ≈ 6.37 >= 6.0 -> 透明展示均值但自动免报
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
        XCTAssertEqual(briefDetected.count, 1)
        let briefRec = try XCTUnwrap(briefDetected.first)
        XCTAssertEqual(briefRec.hourlyAverageCompliant, true)
        XCTAssertTrue(briefRec.isPHHourlyExempt)
        XCTAssertFalse(briefRec.isEffectiveReport, "1小时均值 >= 6 时不计入正式超标份数")
        XCTAssertGreaterThan(briefRec.hourlyAverage ?? 0, 6.0)
        XCTAssertTrue(briefRec.hourlyAverageDetail.contains("15时均值"))
        XCTAssertTrue(briefRec.hourlyAverageDetail.contains("免报"))

        // 3. 出水 pH 跨整点跌落至 0（15:47–16:09，共 22 分钟）-> 15时 13min 为 0（均值 ≈ 5.44 < 6 超标），16时 9min 为 0（均值 ≈ 5.91 < 6 超标）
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
            .appendingPathComponent("patrol-v143-ranking-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let limitSuite = "patrol.v143.limits.\(UUID().uuidString)"
        let limitDefaults = UserDefaults(suiteName: limitSuite)!
        defer { limitDefaults.removePersistentDomain(forName: limitSuite) }
        let isolatedLimitStore = SCADALimitStore(defaults: limitDefaults, storageKey: "limits", namespaceProvider: { "https://v143.test" })
        let store = DataAnomalyStore(directory: tempDir, limitStore: isolatedLimitStore)
        store.bindAccountSession(
            server: "https://v143.test",
            userID: "leader-v143",
            authorizedPlantIDs: ["p-xd", "p-nh", "p-lt", "p-cp", "p-gz"],
            isMultiPlantLeader: true,
            loadSynchronously: true
        )

        let dec10 = shanghaiDate(year: 2026, month: 12, day: 10, hour: 10, minute: 0)
        let nov10 = shanghaiDate(year: 2026, month: 11, day: 10, hour: 10, minute: 0)

        func insertRec(
            id: String,
            plantID: String,
            plantName: String,
            pointName: String,
            kind: DataAnomalyRecord.Kind,
            at date: Date,
            durMin: Int = 90,
            phExempt: Bool = false
        ) {
            let rec = DataAnomalyRecord(
                id: id, dedupKey: id, kind: kind, source: .autoScan, status: .pending,
                plantID: plantID, plantName: plantName, pointID: "pt-\(id)", pointName: pointName,
                unitText: "mg/L", startedAt: date, endedAt: date.addingTimeInterval(Double(durMin) * 60),
                recoveredAt: date.addingTimeInterval(Double(durMin) * 60), recoveredValue: "10",
                peakNumeric: 20, violatedUpper: true,
                hourlyAverage: phExempt ? 6.65 : nil,
                hourlyAverageCompliant: phExempt ? true : nil,
                hourlyAverageDetail: phExempt ? "10时均值 6.65（正常，免报）" : "",
                detectedAt: date, durationMinutes: durMin, sampleCount: 4,
                observedValue: "峰值 20", thresholdText: "≤15", reason: "", operatorName: "测试"
            )
            _ = store.upsert(rec, persistImmediately: false)
        }

        // 电白板块：霞洞镇 2份超标 + 1份 4h 旧同值 + 1份 pH 均值达标免报；那霍镇 1份 8h 同值；林头镇 0份（达标）
        insertRec(id: "d1", plantID: "p-xd", plantName: "霞洞镇", pointName: "出水 TN", kind: .exceedance, at: dec10)
        insertRec(id: "d2", plantID: "p-xd", plantName: "霞洞镇", pointName: "出水 TP", kind: .exceedance, at: dec10.addingTimeInterval(3600))
        insertRec(id: "d3", plantID: "p-xd", plantName: "霞洞镇", pointName: "出水氨氮", kind: .flatline, at: dec10.addingTimeInterval(7200), durMin: 240)
        insertRec(id: "d4", plantID: "p-xd", plantName: "霞洞镇", pointName: "出水 PH", kind: .exceedance, at: dec10.addingTimeInterval(10800), durMin: 5, phExempt: true)
        insertRec(id: "d5", plantID: "p-nh", plantName: "那霍镇", pointName: "进水氨氮", kind: .flatline, at: dec10, durMin: 480)
        // 高州板块：长坡石龙圩 1份 12月 + 1份 11月；根子镇 0份（达标）
        insertRec(id: "g1", plantID: "p-cp", plantName: "长坡石龙圩", pointName: "出水 COD", kind: .exceedance, at: dec10)
        insertRec(id: "g2", plantID: "p-cp", plantName: "长坡石龙圩", pointName: "出水 COD", kind: .exceedance, at: nov10)

        let allPlantOpts = units.filter(\.isPlant).map { (id: $0.id, name: $0.name) }

        // 1. 全厂 12月排名分析：总计 5 份有效（排除 d4 pH 免报），电白 4 份 vs 高州 1 份，零异常厂区 2 座（林头镇、根子镇）
        let allAnalytics = store.rankingAnalytics(
            isYearly: false,
            monthKey: "2026-12",
            year: 2026,
            scopePlantIDs: nil,
            allPlantsInScope: allPlantOpts,
            sectors: sectors
        )
        XCTAssertEqual(allAnalytics.effectiveTotal, 5)
        XCTAssertEqual(allAnalytics.phExemptCount, 1)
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

        // 3. 清理低于 6 小时的旧同值记录 -> 仅清除 d3（240m），保留 d5（480m）和所有超标
        XCTAssertEqual(store.countFlatlineShorterThan(hours: 6, plantIDs: sectors[0].plantIDs), 1)
        let purgedShort = store.purgeFlatlineShorterThan(hours: 6, plantIDs: sectors[0].plantIDs)
        XCTAssertEqual(purgedShort, 1)
        XCTAssertFalse(store.records.contains { $0.id == "d3" })
        XCTAssertTrue(store.records.contains { $0.id == "d5" })

        // 4. 清除电白板块 2026-12 数据 -> 高州板块 12月与 11月记录毫发无损
        let clearedDB = store.clearRecords(forMonth: "2026-12", plantIDs: sectors[0].plantIDs)
        XCTAssertEqual(clearedDB, 4) // d1, d2, d4, d5
        XCTAssertEqual(store.records.map(\.id).sorted(), ["g1", "g2"])

        // 5. 清空剩余数据
        let clearedAll = store.clearAllRecords(plantIDs: nil)
        XCTAssertEqual(clearedAll, 2)
        XCTAssertTrue(store.records.isEmpty)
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
