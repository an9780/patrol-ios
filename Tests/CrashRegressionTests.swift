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
            let isPH = SCADALimitPresets.isPHName(pointName)
            let rec = DataAnomalyRecord(
                id: id, dedupKey: id, kind: kind, source: .autoScan, status: .pending,
                plantID: plantID, plantName: plantName, pointID: "pt-\(id)", pointName: pointName,
                unitText: isPH ? "" : "mg/L", startedAt: date, endedAt: date.addingTimeInterval(Double(durMin) * 60),
                recoveredAt: date.addingTimeInterval(Double(durMin) * 60), recoveredValue: isPH ? "7.05" : "10",
                peakNumeric: isPH ? 4.8 : 20, violatedUpper: !isPH,
                hourlyAverage: phCompliant != nil ? (phCompliant == true ? 6.65 : 5.44) : nil,
                hourlyAverageCompliant: phCompliant,
                hourlyAverageDetail: phCompliant == true ? "10时均值 6.65（正常，免报）" : (phCompliant == false ? "10时均值 5.44（<6 超标需汇报）" : ""),
                detectedAt: date, durationMinutes: durMin, sampleCount: 4,
                observedValue: isPH ? "谷值 4.8" : "峰值 20", thresholdText: isPH ? "6~9" : "≤15", reason: "", operatorName: "测试"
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

    @MainActor
    func testHistoricalFlatlineNeverCrossMonthsInflatesAndCorruptedRecordsAutoPurge() throws {
        let apr11 = shanghaiDate(year: 2026, month: 4, day: 11, hour: 18, minute: 50)
        let dec16 = shanghaiDate(year: 2026, month: 12, day: 16, hour: 22, minute: 8)

        // 1. 历史 4月11日同值 7 小时后遇到 >4h 断档，扫描于 12月16日时必须就地闭合在 4月12日 01:50，绝不遗留 recoveredAt == nil
        let aprSamples: [HistorySample] = (0...7).map { h in
            HistorySample(time: apr11.addingTimeInterval(Double(h) * 3600), value: 0.4369)
        } + [
            HistorySample(time: apr11.addingTimeInterval(20 * 3600), value: 0.512)
        ]
        let detected = DataAnomalyDetector.analyzeSeries(
            samples: aprSamples,
            pointID: "nh3-out",
            pointName: "出水氨氮",
            unitText: "mg/L",
            plantID: "p-xd",
            plantName: "霞洞镇",
            customLimit: nil,
            flatlineHours: 6,
            source: .autoScan,
            operatorName: "测试",
            now: dec16
        )
        XCTAssertEqual(detected.count, 1)
        let ep = try XCTUnwrap(detected.first)
        XCTAssertNotNil(ep.recoveredAt, "断档终止的历史同值必须就地闭合，避免数月后被实时监测误盖戳")
        XCTAssertEqual(ep.durationMinutes, 420)
        XCTAssertTrue(ep.recoveredValue.isEmpty)

        // 2. 即便磁盘里曾残留一条 4月11日未恢复的 autoScan 记录，12月16日实时监测绝不给它跨数月盖戳成 5979 小时；
        //    同时磁盘中已被旧版写坏的 5979h / 1727h 记录启动读盘时自动清除
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("patrol-v147-5979h-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let limitSuite = "patrol.v147.5979h.\(UUID().uuidString)"
        let limitDefaults = UserDefaults(suiteName: limitSuite)!
        defer { limitDefaults.removePersistentDomain(forName: limitSuite) }
        let isolatedLimitStore = SCADALimitStore(defaults: limitDefaults, storageKey: "limits", namespaceProvider: { "https://v147.test" })

        let corrupted5979h = DataAnomalyRecord(
            id: "bad-5979h", dedupKey: "flatline|p-xd|nh3|2026-04-11-1850", kind: .flatline, source: .autoScan, status: .pending,
            plantID: "p-xd", plantName: "霞洞镇", pointID: "nh3-out", pointName: "出水氨氮", unitText: "mg/L",
            startedAt: apr11, endedAt: dec16, recoveredAt: dec16, recoveredValue: "0.055 mg/L",
            peakNumeric: 0.4369, violatedUpper: true, detectedAt: apr11, durationMinutes: 358_758, sampleCount: 8,
            observedValue: "0.4369 mg/L", thresholdText: "连续 ≥6 小时同值无变化", reason: "", operatorName: "测试"
        )
        let staleOpenApr = DataAnomalyRecord(
            id: "stale-open-apr", dedupKey: "flatline|p-xd|nh3|2026-04-12-0000", kind: .flatline, source: .autoScan, status: .pending,
            plantID: "p-xd", plantName: "霞洞镇", pointID: "nh3-out", pointName: "出水氨氮", unitText: "mg/L",
            startedAt: apr11, endedAt: apr11.addingTimeInterval(7 * 3600), recoveredAt: nil, recoveredValue: "",
            peakNumeric: 0.4369, violatedUpper: true, detectedAt: apr11, durationMinutes: 420, sampleCount: 8,
            observedValue: "0.4369 mg/L", thresholdText: "连续 ≥6 小时同值无变化", reason: "", operatorName: "测试"
        )
        let valid8h = DataAnomalyRecord(
            id: "valid-8h", dedupKey: "flatline|p-xd|nh3|2026-04-17-1454", kind: .flatline, source: .autoScan, status: .pending,
            plantID: "p-xd", plantName: "霞洞镇", pointID: "nh3-out", pointName: "出水氨氮", unitText: "mg/L",
            startedAt: shanghaiDate(year: 2026, month: 4, day: 17, hour: 14, minute: 54),
            endedAt: shanghaiDate(year: 2026, month: 4, day: 17, hour: 22, minute: 3),
            recoveredAt: shanghaiDate(year: 2026, month: 4, day: 17, hour: 22, minute: 3),
            recoveredValue: "0.0839 mg/L", peakNumeric: 0.0868, violatedUpper: true,
            detectedAt: shanghaiDate(year: 2026, month: 4, day: 17, hour: 22, minute: 5),
            durationMinutes: 429, sampleCount: 9,
            observedValue: "0.0868 mg/L", thresholdText: "连续 ≥6 小时同值无变化", reason: "", operatorName: "测试"
        )
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        try enc.encode([corrupted5979h, staleOpenApr, valid8h]).write(to: tempDir.appendingPathComponent("records_v1.json"))

        let store = DataAnomalyStore(directory: tempDir, limitStore: isolatedLimitStore)
        XCTAssertFalse(store.records.contains(where: { $0.id == "bad-5979h" }), "旧版跨数月膨胀的 5979 小时错乱记录读盘时应自动清除")
        XCTAssertTrue(store.records.contains(where: { $0.id == "valid-8h" }), "正常 7~8 小时同值记录应完好保留")

        // 12月16日实时观测到 0.055 mg/L，绝不能给 4月11日的 stale-open-apr 盖戳 12月16日恢复
        store.observeLiveReadings(
            plantID: "p-xd",
            plantName: "霞洞镇",
            readings: [(pointID: "nh3-out", name: "出水氨氮", valueText: "0.055 mg/L", digital: false)],
            operatorName: "测试",
            now: dec16,
            playFeedback: false
        )
        let afterLive = store.records.first { $0.id == "stale-open-apr" }
        XCTAssertNil(afterLive?.recoveredAt, "实时监测绝不能跨越数月给旧历史同值记录盖戳成今天恢复")
    }

    @MainActor
    func testPHWildOscillationMergesIntoSingleClockHourEpisodeAndPurgesCorruptedCards() throws {
        // 复现 10月9日电极剧烈抖动（14.81 -> 0 -> 10.84 -> 0 -> 7.12）
        let samples: [HistorySample] = [
            HistorySample(time: shanghaiDate(year: 2026, month: 10, day: 9, hour: 15, minute: 0), value: 7.2),
            HistorySample(time: shanghaiDate(year: 2026, month: 10, day: 9, hour: 15, minute: 33), value: 14.8115),
            HistorySample(time: shanghaiDate(year: 2026, month: 10, day: 9, hour: 15, minute: 34), value: 0.0),
            HistorySample(time: shanghaiDate(year: 2026, month: 10, day: 9, hour: 16, minute: 0), value: 0.0),
            HistorySample(time: shanghaiDate(year: 2026, month: 10, day: 9, hour: 17, minute: 33), value: 10.8491),
            HistorySample(time: shanghaiDate(year: 2026, month: 10, day: 9, hour: 17, minute: 39), value: 0.0),
            HistorySample(time: shanghaiDate(year: 2026, month: 10, day: 9, hour: 18, minute: 5), value: 7.12),
            HistorySample(time: shanghaiDate(year: 2026, month: 10, day: 9, hour: 19, minute: 0), value: 7.15)
        ]
        let detected = DataAnomalyDetector.analyzeSeries(
            samples: samples,
            pointID: "ph-out",
            pointName: "出水 PH",
            unitText: "",
            plantID: "p-xd",
            plantName: "霞洞镇",
            customLimit: nil,
            flatlineHours: 6,
            source: .autoScan,
            operatorName: "测试",
            now: shanghaiDate(year: 2026, month: 10, day: 10, hour: 8, minute: 0)
        )
        XCTAssertEqual(detected.count, 1, "连续抖动超标小时应合并为单份异常报告，绝不拆成多张互相矛盾的废卡")
        let rec = try XCTUnwrap(detected.first)
        XCTAssertFalse(rec.violatedUpper)
        XCTAssertEqual(rec.hourlyAverageCompliant, false)
        XCTAssertLessThan(rec.hourlyAverage ?? 9.9, 6.0)
        XCTAssertEqual(rec.recoveredValue, "7.12", "恢复读数必须是真正回到 6~9 范围内的正常读数，绝不能写 0 或 10.84")
        XCTAssertEqual(rec.recoveredAt, shanghaiDate(year: 2026, month: 10, day: 9, hour: 18, minute: 5))
        XCTAssertTrue(rec.hourlyAverageDetail.contains("15时均值"))
        XCTAssertTrue(rec.hourlyAverageDetail.contains("16时均值"))
        XCTAssertTrue(rec.hourlyAverageDetail.contains("17时均值"))

        // 验证磁盘里旧版 3 张坏 pH 卡启动自动清理，合法 pH 卡完好保留
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("patrol-v147-ph-purge-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let limitSuite = "patrol.v147.ph.\(UUID().uuidString)"
        let limitDefaults = UserDefaults(suiteName: limitSuite)!
        defer { limitDefaults.removePersistentDomain(forName: limitSuite) }
        let isolatedLimitStore = SCADALimitStore(defaults: limitDefaults, storageKey: "limits", namespaceProvider: { "https://v147ph.test" })

        let t1533 = shanghaiDate(year: 2026, month: 10, day: 9, hour: 15, minute: 33)
        let t1733 = shanghaiDate(year: 2026, month: 10, day: 9, hour: 17, minute: 33)
        let badPolarity = DataAnomalyRecord(
            id: "bad-ph-1", dedupKey: "bad-ph-1", kind: .exceedance, source: .autoScan, status: .pending,
            plantID: "p-xd", plantName: "霞洞镇", pointID: "ph-out", pointName: "出水 PH", unitText: "",
            startedAt: t1533, endedAt: t1533, recoveredAt: t1533, recoveredValue: "0",
            peakNumeric: 14.8115, violatedUpper: true, hourlyAverage: 5.79, hourlyAverageCompliant: false,
            hourlyAverageDetail: "15时均值 5.79（<6 超标需汇报）",
            detectedAt: t1533, durationMinutes: 0, sampleCount: 1, observedValue: "峰值 14.8115", thresholdText: "6~9", reason: "", operatorName: ""
        )
        let badRecVal = DataAnomalyRecord(
            id: "bad-ph-2", dedupKey: "bad-ph-2", kind: .exceedance, source: .autoScan, status: .pending,
            plantID: "p-xd", plantName: "霞洞镇", pointID: "ph-out", pointName: "出水 PH", unitText: "",
            startedAt: t1533, endedAt: t1733, recoveredAt: t1733, recoveredValue: "10.8372",
            peakNumeric: 0.0, violatedUpper: false, hourlyAverage: 3.51, hourlyAverageCompliant: false,
            hourlyAverageDetail: "17时均值 3.51（<6 超标需汇报）",
            detectedAt: t1733, durationMinutes: 120, sampleCount: 3, observedValue: "谷值 0", thresholdText: "6~9", reason: "", operatorName: ""
        )
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        try enc.encode([badPolarity, badRecVal, rec]).write(to: tempDir.appendingPathComponent("records_v1.json"))

        let store = DataAnomalyStore(directory: tempDir, limitStore: isolatedLimitStore)
        XCTAssertEqual(store.records.map(\.id), [rec.id], "旧版坏 pH 卡片应被自动清理，仅保留规范的 pH 时均超标记录")
    }

    func testRichHTMLFormatterStripsTagsDecodesEntitiesAndParsesStructuredBlocks() throws {
        let simpleHTML = "<p>请参照用户使用说明书！</p>"
        XCTAssertEqual(RichHTMLFormatter.plainPreview(simpleHTML), "请参照用户使用说明书！")

        let reportHTML = """
        <style>.foo { color: red; }</style>
        <!-- Word comment -->
        <p style="text-indent: 44.15pt; text-align: center;"><strong>对标企业（北控水务）情况报告</strong></p>
        <p style="text-indent: 32pt; text-align: center;">（2021年8月更新）</p>
        <p style="text-indent: 32pt; text-align: center;">&nbsp; </p>
        <p style="text-indent: 32pt; text-align: left;"><span style="color: black;">北京控股集团有限公司（简称&ldquo;北控集团&rdquo;）成立于2005年1月18日，COD &le; 40 mg/L。</span></p>
        <p style="text-indent: 32.15pt; text-align: left;"><strong>一、北控水务基本情况</strong></p>
        <ul><li>重点优化加药系统</li><li>提升除磷效率</li></ul>
        """
        let preview = RichHTMLFormatter.plainPreview(reportHTML, maxLength: 160)
        XCTAssertFalse(preview.contains("<p"))
        XCTAssertFalse(preview.contains("style="))
        XCTAssertFalse(preview.contains("color: red"))
        XCTAssertTrue(preview.contains("对标企业（北控水务）情况报告"))
        XCTAssertTrue(preview.contains("“北控集团”"))
        XCTAssertTrue(preview.contains("≤ 40"))

        let blocks = RichHTMLFormatter.parseBlocks(reportHTML)
        XCTAssertEqual(blocks.count, 6, "空白占位段与 style/注释应自动过滤")
        XCTAssertEqual(blocks[0].style, .subheading)
        XCTAssertEqual(blocks[0].alignment, .center)
        XCTAssertEqual(blocks[0].plainText, "对标企业（北控水务）情况报告")
        XCTAssertEqual(blocks[1].alignment, .center)
        XCTAssertEqual(blocks[1].plainText, "（2021年8月更新）")
        XCTAssertEqual(blocks[2].style, .paragraph)
        XCTAssertTrue(blocks[2].hasFirstLineIndent)
        XCTAssertTrue(blocks[2].plainText.contains("“北控集团”"))
        XCTAssertEqual(blocks[3].style, .subheading)
        XCTAssertEqual(blocks[3].plainText, "一、北控水务基本情况")
        XCTAssertEqual(blocks[4].style, .listItem)
        XCTAssertEqual(blocks[5].style, .listItem)

        // 双重转义 HTML 与纯文本数学比较符保护
        XCTAssertEqual(RichHTMLFormatter.plainPreview("&lt;p&gt;出水总氮&lt;/p&gt;"), "出水总氮")
        XCTAssertEqual(RichHTMLFormatter.plainPreview("pH < 6 或 > 9 时汇报"), "pH < 6 或 > 9 时汇报")
    }

    // MARK: - v1.48 Regression Tests

    func testDispatchResolveStatusMarksCompletedWhenTasksEmptyAndWorkflowPassed() {
        let passedStep = FlowStep(
            id: "s1", taskName: "审核", record: "审核结果为：通过。提交至：周锦红。",
            userName: "周锦红", time: "2026-12-17 10:18", processid: "p1", taskid: "",
            taskdefinitionkey: "audit", type: "1", files: []
        )
        // SIPAIIS 常见坑：流程已办结（tasks == []），但 businessEntity.status 仍为 "1"
        XCTAssertEqual(
            DispatchStore.resolveStatus(rawStatus: "1", tasks: [], steps: [passedStep]),
            "已完成",
            "tasks 明确为空数组时不应再误显示办理中，必须归结为已完成"
        )
        // 仍存在待办节点时优先展示当前待办节点名
        XCTAssertEqual(
            DispatchStore.resolveStatus(rawStatus: "1", tasks: [["name": "调度分析"]], steps: [passedStep]),
            "调度分析"
        )
        // 驳回态校验
        let rejectedStep = FlowStep(
            id: "s2", taskName: "审核", record: "审核结果为：驳回。",
            userName: "审核员", time: "2026-12-17 10:30", processid: "p1", taskid: "",
            taskdefinitionkey: "audit", type: "1", files: []
        )
        XCTAssertEqual(
            DispatchStore.resolveStatus(rawStatus: "1", tasks: [], steps: [rejectedStep]),
            "已驳回"
        )
        XCTAssertEqual(
            DispatchStore.resolveStatus(rawStatus: "3", tasks: nil, steps: []),
            "已驳回"
        )
        XCTAssertEqual(
            DispatchStore.resolveStatus(rawStatus: "1", tasks: nil, steps: [passedStep], isEnded: true),
            "已完成"
        )
    }

    func testEquipmentMeasurementPointsExtractParseAndMatchAndroidPayload() throws {
        // 还原安卓 EquSearchActivity$c：mPoint4APP 在根字典同级而非 detail 内部
        let detail: [String: Any] = ["id": "eq-1", "equipmentname": "出水提升泵 1#"]
        let root: [String: Any] = [
            "code": "1",
            "result": detail,
            "mPoint4APP": [
                ["id": "mp1", "parmname": "PAC加药泵启停", "parmvalue": "0", "signalType": "AI", "unit": ""],
                ["mPoint": #"{"id":"mp2","parmName":"PAC加药泵运行","parmValue":"1","signalType":"DI"}"#]
            ]
        ]
        let rows = EquipmentCardScreen.extractMeasurementPoints(from: [detail, root])
        XCTAssertEqual(rows.count, 2, "必须能从根字典同级 mPoint4APP 提取设备测量点")

        let first = try XCTUnwrap(EquipmentCardScreen.parseMeasurementPoint(rows[0], index: 0))
        XCTAssertEqual(first.name, "PAC加药泵启停")
        XCTAssertEqual(first.reading, "0")
        XCTAssertFalse(first.digital)

        let second = try XCTUnwrap(EquipmentCardScreen.parseMeasurementPoint(rows[1], index: 1))
        XCTAssertEqual(second.name, "PAC加药泵运行")
        XCTAssertEqual(second.reading, "1")
        XCTAssertTrue(second.digital)

        XCTAssertTrue(EquipmentCardScreen.matchesEquipmentName(pointName: "1#出水提升泵运行", equipmentName: "出水提升泵 1#"))
        XCTAssertFalse(EquipmentCardScreen.matchesEquipmentName(pointName: "2#出水提升泵运行", equipmentName: "出水提升泵 1#"))
    }

    func testProductionBoardPeriodTotalizerIgnoresZeroDropoutsAndUpwardSpikes() throws {
        let groups: [ProductionBoardGroup] = [
            ProductionBoardGroup(id: 0, title: "水量概况", rows: [
                .init(id: 0, label: "瞬时流量", value: "40.06 m³/h", pointID: "pt-inst"),
                .init(id: 1, label: "本月累计水量", value: "12000 m³", pointID: "pt-total")
            ]),
            ProductionBoardGroup(id: 1, title: "厂区水量测点", rows: [
                .init(id: 0, label: "出水今日累计", value: "458 m³", pointID: "pt-today"),
                .init(id: 1, label: "出水总累计", value: "1377167 m³", pointID: "pt-total-main")
            ])
        ]
        let picked = try XCTUnwrap(ProductionBoardGroup.pickPeriodFlowPoint(from: groups))
        XCTAssertEqual(picked.pointID, "pt-total-main", "应优先选择总累计表底测点，而非每日清零的今日累计")
        XCTAssertTrue(picked.isTotalizer)

        let t0 = shanghaiDate(year: 2026, month: 12, day: 15, hour: 0, minute: 0)
        let samples: [(date: Date, value: Double)] = [
            (t0, 10000.0),
            (t0.addingTimeInterval(3600), 0.0),         // 通讯断线 0 值跌落
            (t0.addingTimeInterval(7200), 10200.0),
            (t0.addingTimeInterval(10800), 999999.0),   // 孤立单点向上毛刺
            (t0.addingTimeInterval(14400), 10450.0),
            (t0.addingTimeInterval(18000), 10800.0)
        ]
        let calc = try XCTUnwrap(ProductionBoardGroup.computeTotalizerVolume(samples: samples))
        XCTAssertEqual(calc.volume, 800.0, accuracy: 0.01, "应剔除 0 值与孤立毛刺并得出准确累计水量 800 m³")
        XCTAssertEqual(calc.startReading ?? -1, 10000.0, accuracy: 0.01)
        XCTAssertEqual(calc.endReading ?? -1, 10800.0, accuracy: 0.01)

        // 瞬时流量积分兜底测试：100 m³/h 持续 2 小时 = 200 m³
        let instCalc = try XCTUnwrap(ProductionBoardGroup.computeIntegratedInstantFlow(samples: [
            (t0, 100.0),
            (t0.addingTimeInterval(3600), 100.0),
            (t0.addingTimeInterval(7200), 100.0)
        ], unit: "m³/h"))
        XCTAssertEqual(instCalc.volume, 200.0, accuracy: 0.01)
        XCTAssertTrue(instCalc.isEstimatedFromInstantFlow)
    }

    func testWeChatPhotoEditorSuggestedQuickChipsMatchOrderContent() {
        let svOrder = "请测量 SV30（1到5分钟1分钟一张，10分钟，15分钟，30分钟）、SV120，共九张，并上传照片。"
        XCTAssertEqual(
            WeChatPhotoEditorView.suggestedQuickChips(for: svOrder),
            ["1分钟", "2分钟", "3分钟", "4分钟", "5分钟", "10分钟", "15分钟", "30分钟", "120分钟"]
        )

        let sv60Order = "测量SV30，1-5分钟、10分钟、30分钟、60分钟、120分钟拍照上传"
        XCTAssertEqual(
            WeChatPhotoEditorView.suggestedQuickChips(for: sv60Order),
            ["1分钟", "2分钟", "3分钟", "4分钟", "5分钟", "10分钟", "30分钟", "60分钟", "120分钟"]
        )

        let cleanOrder = "请今天内将进出水花篮头，污泥探头和溶解氧探头拿上来进行清洗一遍并排空风机冷凝水。"
        let cleanChips = WeChatPhotoEditorView.suggestedQuickChips(for: cleanOrder)
        XCTAssertTrue(cleanChips.contains("进水花篮头"))
        XCTAssertTrue(cleanChips.contains("出水花篮头"))
        XCTAssertTrue(cleanChips.contains("污泥探头"))
        XCTAssertTrue(cleanChips.contains("溶解氧探头"))
        XCTAssertTrue(cleanChips.contains("风机冷凝水"))
        XCTAssertTrue(cleanChips.contains("清洗前"))
        XCTAssertTrue(cleanChips.contains("清洗后"))

        let sludgeOrder = "根据污泥浓度计算，本厂今日应脱泥793公斤。"
        let sludgeChips = WeChatPhotoEditorView.suggestedQuickChips(for: sludgeOrder)
        XCTAssertTrue(sludgeChips.contains("脱泥前"))
        XCTAssertTrue(sludgeChips.contains("脱泥后"))
        XCTAssertTrue(sludgeChips.contains("泥饼状态"))

        XCTAssertEqual(
            WeChatPhotoEditorView.suggestedQuickChips(for: ""),
            [],
            "无关联工单时不再展示固定无关词条"
        )
    }

    func testPlantEquipmentAggregatorMergesBySectionAndExtractsStartStopEvents() throws {
        // 1. 还原 PC 组态与手机端真实测点：鼓风机2（运行/频率反馈/频率设定）与 1#提升泵（运行/故障）合并
        let blowerRaw: [[String: Any]] = [
            ["id": "b2-run", "parmname": "B402_R_鼓风机2（运行）", "parmvalue": "1", "signaltype": "DI"],
            ["id": "b2-hz", "parmname": "B402_IN_1_鼓风机2（频率反馈）", "parmvalue": "37.33", "unit": "Hz", "signaltype": "AI"],
            ["id": "b2-set", "parmname": "B402_OUT_1_鼓风机2（频率设定）", "parmvalue": "45", "unit": "Hz", "signaltype": "AO"],
            ["id": "b2-flt", "parmname": "B402_F_鼓风机2（故障）", "parmvalue": "0", "signaltype": "DI"],
            ["id": "cod-ignore", "parmname": "出水COD", "parmvalue": "18.5", "unit": "mg/L", "signaltype": "AI"]
        ]
        let pumpRaw: [[String: Any]] = [
            ["id": "p1-run", "parmname": "1#进水池提升泵运行", "parmvalue": "0", "signaltype": "DI"],
            ["id": "p1-flt", "parmname": "1#进水池提升泵故障", "parmvalue": "1", "signaltype": "DI"]
        ]
        let blowerPts = blowerRaw.compactMap { PlantEquipmentAggregator.parseRawSectionPoint($0, sectionCode: "sec-blower", sectionName: "鼓风机房") }
        let pumpPts = pumpRaw.compactMap { PlantEquipmentAggregator.parseRawSectionPoint($0, sectionCode: "sec-inlet", sectionName: "进水泵房") }
        XCTAssertEqual(blowerPts.count, 4, "纯水质 COD 测点应被排除，鼓风机 4 个测点完整保留")

        let groups = PlantEquipmentAggregator.aggregate(sectionPoints: [
            (sectionCode: "sec-blower", sectionName: "鼓风机房", points: blowerPts),
            (sectionCode: "sec-inlet", sectionName: "进水泵房", points: pumpPts)
        ])
        XCTAssertEqual(groups.count, 2)
        let blower = try XCTUnwrap(groups[0].devices.first)
        XCTAssertEqual(blower.name, "鼓风机2")
        XCTAssertEqual(blower.isRunning, true)
        XCTAssertEqual(blower.isFaulty, false)
        XCTAssertEqual(blower.extraParams.count, 2, "频率反馈与频率设定应自动合并到鼓风机2卡片下")

        let pump = try XCTUnwrap(groups[1].devices.first)
        XCTAssertEqual(pump.name, "1#进水池提升泵")
        XCTAssertEqual(pump.isRunning, false)
        XCTAssertEqual(pump.isFaulty, true, "故障信号为 1 时应标红置顶告警")

        // 2. 还原 PC 端启停记录表（02:25:18 停止 -> 03:21:48 启动）
        let t1 = shanghaiDate(year: 2026, month: 12, day: 17, hour: 1, minute: 0)
        let tStop = shanghaiDate(year: 2026, month: 12, day: 17, hour: 2, minute: 25)
        let tStart = shanghaiDate(year: 2026, month: 12, day: 17, hour: 3, minute: 21)
        let tEnd = shanghaiDate(year: 2026, month: 12, day: 17, hour: 5, minute: 21)
        let summary = PlantEquipmentAggregator.extractStateTransitions(
            samples: [
                (t1, 1.0),
                (tStop, 0.0),
                (tStart, 1.0),
                (tEnd, 1.0)
            ],
            pointName: "B402_R_鼓风机2（运行）",
            windowEnd: tEnd
        )
        XCTAssertEqual(summary.startCount, 1)
        XCTAssertEqual(summary.stopCount, 1)
        XCTAssertEqual(summary.events.count, 2)
        XCTAssertEqual(summary.events[0].isOn, true, "最新一条应为 03:21 启动")
        XCTAssertEqual(summary.events[0].timestamp, tStart)
        XCTAssertEqual(summary.events[1].isOn, false, "较早一条应为 02:25 停止")
        XCTAssertEqual(summary.events[1].timestamp, tStop)
        XCTAssertGreaterThan(summary.totalOnSeconds, 3 * 3600, "累计运行应约 3 小时 25 分")
    }

    func testAuditRegressionsPhotoChipsBoardUnitsDispatchAndEquipment() throws {
        // 1. WeChatPhotoEditorView 词条匹配防误报与周期/枚举展开
        XCTAssertFalse(
            WeChatPhotoEditorView.suggestedQuickChips(for: "导出CSV报表并检查10Hz与SV01状态").contains("30分钟"),
            "CSV / SV01 不得误触发 SV30 沉降比词条"
        )
        XCTAssertFalse(
            WeChatPhotoEditorView.suggestedQuickChips(for: "请10分钟内上报鼓风机故障").contains("10分钟"),
            "“10分钟内”限期短语不得劫持故障工单为沉降比分钟词条"
        )
        XCTAssertEqual(
            WeChatPhotoEditorView.suggestedQuickChips(for: "SV30每2分钟拍一张，拍到10分钟"),
            ["2分钟", "4分钟", "6分钟", "8分钟", "10分钟"]
        )
        XCTAssertEqual(
            WeChatPhotoEditorView.suggestedQuickChips(for: "请拍SV30沉降比，5、10、30分钟各拍一张"),
            ["5分钟", "10分钟", "30分钟"]
        )

        // 2. ProductionBoard 瞬时流量多单位积分系数（L/min, L/h, m³/m, m³/d）
        let t0 = shanghaiDate(year: 2026, month: 12, day: 16, hour: 8, minute: 0)
        let t1 = t0.addingTimeInterval(3600) // 1 小时
        // 1000 L/min = 60 m³/h -> 1 小时 60 m³
        let lpm = try XCTUnwrap(ProductionBoardGroup.computeIntegratedInstantFlow(samples: [(t0, 1000.0), (t1, 1000.0)], unit: "L/min"))
        XCTAssertEqual(lpm.volume, 60.0, accuracy: 0.01)
        // 2000 L/h = 2 m³/h -> 1 小时 2 m³
        let lph = try XCTUnwrap(ProductionBoardGroup.computeIntegratedInstantFlow(samples: [(t0, 2000.0), (t1, 2000.0)], unit: "L/h"))
        XCTAssertEqual(lph.volume, 2.0, accuracy: 0.01)
        // 1 m³/m = 60 m³/h -> 1 小时 60 m³
        let m3m = try XCTUnwrap(ProductionBoardGroup.computeIntegratedInstantFlow(samples: [(t0, 1.0), (t1, 1.0)], unit: "m³/m"))
        XCTAssertEqual(m3m.volume, 60.0, accuracy: 0.01)
        // 2400 m³/d = 100 m³/h -> 1 小时 100 m³
        let m3d = try XCTUnwrap(ProductionBoardGroup.computeIntegratedInstantFlow(samples: [(t0, 2400.0), (t1, 2400.0)], unit: "m³/d"))
        XCTAssertEqual(m3d.volume, 100.0, accuracy: 0.01)

        // 3. DispatchStore 终态优先与审核通过含“驳回”字样防误判
        let passAfterRejectStep = FlowStep(
            id: "s1", taskName: "审核", record: "审核结果为：通过。审核意见：已按上次驳回意见整改完成",
            userName: "审核员", time: "2026-12-17 10:00:00",
            processid: "p1", taskid: "", taskdefinitionkey: "", type: ""
        )
        XCTAssertEqual(
            DispatchStore.resolveStatus(
                rawStatus: "1",
                tasks: [["name": "残余旧待办"]],
                steps: [passAfterRejectStep],
                isEnded: true
            ),
            "已完成",
            "isEnded=true 时必须优先判定已完成，且通过意见中提及“驳回”不得误判已驳回"
        )
        let realRejectStep = FlowStep(
            id: "s2", taskName: "审核", record: "审核结果为：不通过。请补充现场照片",
            userName: "审核员", time: "2026-12-17 10:05:00",
            processid: "p1", taskid: "", taskdefinitionkey: "", type: ""
        )
        XCTAssertEqual(
            DispatchStore.resolveStatus(rawStatus: "1", tasks: [], steps: [realRejectStep], isEnded: false),
            "已驳回"
        )
        XCTAssertTrue(DispatchStore.detectEnded(in: [["procEndTime": "2026-12-17 10:00:00"]]))
        XCTAssertTrue(DispatchStore.detectEnded(in: [["processStatus": "completed"]]))

        // 4. PlantEquipmentHub 阀门独立聚合、带修饰前缀设备合并、模拟量不误判运行状态、0分钟格式化 & 编号精准匹配
        let eqRaw: [[String: Any]] = [
            ["id": "v1-open", "parmname": "排泥电动阀开到位", "parmvalue": "1", "signaltype": "DI"],
            ["id": "v1-close", "parmname": "排泥电动阀关到位", "parmvalue": "0", "signaltype": "DI"],
            ["id": "b1-run", "parmname": "罗茨鼓风机1#运行", "parmvalue": "1", "signaltype": "DI"],
            ["id": "b1-hz", "parmname": "B402_IN_1_鼓风机1（运行频率）", "parmvalue": "42.5", "unit": "Hz", "signaltype": "AI"],
            ["id": "b1-hr", "parmname": "鼓风机1#累计运行时间", "parmvalue": "1230", "unit": "h", "signaltype": "AI"]
        ]
        let parsedPts = eqRaw.compactMap { PlantEquipmentAggregator.parseRawSectionPoint($0, sectionCode: "sec-1", sectionName: "生化区") }
        let hzPt = try XCTUnwrap(parsedPts.first(where: { $0.id == "b1-hz" }))
        XCTAssertNotEqual(hzPt.role, .run, "运行频率属于模拟量，不得误归类为运行开关量")
        XCTAssertNil(parsedPts.first(where: { $0.id == "b1-hr" }), "累计运行时间应被设备运行角色过滤器排除，不得误归类为运行状态")
        XCTAssertNil(PlantEquipmentAggregator.classifyRole(name: "鼓风机1#累计运行时间", digital: false))

        let secGroups = PlantEquipmentAggregator.aggregate(sectionPoints: [
            (sectionCode: "sec-1", sectionName: "生化区", points: parsedPts)
        ])
        XCTAssertEqual(secGroups.count, 1)
        let devices = secGroups[0].devices
        XCTAssertFalse(devices.contains(where: { $0.name.contains("排泥电动阀") }), "电动阀/电磁阀等附属阀门应过滤不展示")
        let blowerMatches = devices.filter { $0.name.contains("鼓风机") }
        XCTAssertEqual(blowerMatches.count, 1, "罗茨鼓风机1# 与 鼓风机1（运行频率）应合并到同一设备卡片")
        XCTAssertEqual(PlantEquipmentAggregator.formatDuration(seconds: 0), "0分钟")

        // EquipmentCardScreen 测点设备编号精准匹配：1# 不得误匹配 11#，10# 正常互换匹配
        XCTAssertFalse(EquipmentCardScreen.matchesEquipmentName(pointName: "11#提升泵运行", equipmentName: "1#提升泵"))
        XCTAssertTrue(EquipmentCardScreen.matchesEquipmentName(pointName: "提升泵10#运行", equipmentName: "10#提升泵"))
        XCTAssertTrue(EquipmentCardScreen.matchesEquipmentName(pointName: "B402_IN_1_鼓风机2（频率反馈）", equipmentName: "罗茨鼓风机2#"))

        // 重点设备过滤与 S_/A_ 前缀合并：排除手自动运行指令、停止线圈、PAC/PAM 加药、循环水泵、阀门及空壳无状态行
        let junkAndDupRaw: [[String: Any]] = [
            ["id": "j1", "parmname": "2#设备间歇停止分", "parmvalue": "1", "signaltype": "DI"],
            ["id": "j2", "parmname": "2#设备间歇运行分", "parmvalue": "0", "signaltype": "DI"],
            ["id": "j3", "parmname": "当前运行台数", "parmvalue": "2", "signaltype": "DI"],
            ["id": "j4", "parmname": "运行台数", "parmvalue": "1", "signaltype": "DI"],
            ["id": "j5", "parmname": "配电房轴流风机1#运行", "parmvalue": "1", "signaltype": "DI"],
            ["id": "j6", "parmname": "行车前进到位", "parmvalue": "0", "signaltype": "DI"],
            ["id": "j7", "parmname": "1#反洗阀开到位", "parmvalue": "1", "signaltype": "DI"],
            ["id": "j8", "parmname": "转盘反洗电磁阀开", "parmvalue": "1", "signaltype": "DI"],
            ["id": "j9", "parmname": "出水提升泵手动运行1", "parmvalue": "1", "signaltype": "DI"],
            ["id": "j10", "parmname": "混合液回流泵自动运行2", "parmvalue": "0", "signaltype": "DI"],
            ["id": "j11", "parmname": "鼓风机停止1", "parmvalue": "1", "signaltype": "DI"],
            ["id": "j12", "parmname": "PAC1#加药泵运行", "parmvalue": "0", "signaltype": "DI"],
            ["id": "j13", "parmname": "PAM2#搅拌机运行", "parmvalue": "0", "signaltype": "DI"],
            ["id": "j14", "parmname": "加药泵1运行", "parmvalue": "0", "signaltype": "DI"],
            ["id": "j15", "parmname": "除臭循环水泵1运行", "parmvalue": "0", "signaltype": "DI"],
            ["id": "j16", "parmname": "除臭风机运行", "parmvalue": "", "signaltype": "DI"],
            ["id": "d1", "parmname": "出水提升泵1运行", "parmvalue": "1", "signaltype": "DI"],
            ["id": "d2", "parmname": "S_出水提升泵1运行", "parmvalue": "1", "signaltype": "DI"],
            ["id": "d3", "parmname": "A_出水提升泵1自动", "parmvalue": "1", "signaltype": "DI"],
            ["id": "d4", "parmname": "混合液回流泵P1运行", "parmvalue": "1", "signaltype": "DI"],
            ["id": "d5", "parmname": "管道式紫外消毒1#运行", "parmvalue": "1", "signaltype": "DI"],
            ["id": "d6", "parmname": "生物滤池除臭装置1#运行", "parmvalue": "1", "signaltype": "DI"],
            ["id": "d7", "parmname": "纤维转盘1#运行", "parmvalue": "1", "signaltype": "DI"]
        ]
        let filteredPts = junkAndDupRaw.compactMap {
            PlantEquipmentAggregator.parseRawSectionPoint($0, sectionCode: "sec-2", sectionName: "工艺主机")
        }
        let excludedIDs = Set((1...15).map { "j\($0)" })
        XCTAssertFalse(filteredPts.contains(where: { excludedIDs.contains($0.id) }),
                       "手自动运行指令、停止线圈、PAC/PAM、加药泵、循环水泵、反洗阀/电磁阀等冗余项应全部过滤")
        let dosingGroups = PlantEquipmentAggregator.aggregate(sectionPoints: [
            (sectionCode: "sec-2", sectionName: "工艺主机", points: filteredPts)
        ])
        XCTAssertEqual(dosingGroups.count, 1)
        XCTAssertEqual(dosingGroups[0].devices.count, 5, "出水提升泵1(含S_/A_合并)、混合液回流泵P1、紫外消毒1#、除臭装置1# 与纤维转盘1#等重点主机应精准保留，空壳无状态行应过滤")
        XCTAssertTrue(dosingGroups[0].devices.contains(where: { $0.name.contains("出水提升泵1") }))
        XCTAssertTrue(dosingGroups[0].devices.contains(where: { $0.name.contains("混合液回流泵P1") }))
        XCTAssertTrue(dosingGroups[0].devices.contains(where: { $0.name.contains("纤维转盘1#") }))

        // 同值检测超细微漂移容差回归（真实出水 TN 案例：10.5768 / 10.5758 / 10.5903 持续 11 小时后恢复至 2.474）
        let flatT0 = Date(timeIntervalSince1970: 1_766_242_800)
        let microJitterSamples: [HistorySample] = [
            HistorySample(time: flatT0, value: 10.5768),
            HistorySample(time: flatT0.addingTimeInterval(20 * 60), value: 10.5758),
            HistorySample(time: flatT0.addingTimeInterval(100 * 60), value: 10.5903),
            HistorySample(time: flatT0.addingTimeInterval(252 * 60), value: 10.5768),
            HistorySample(time: flatT0.addingTimeInterval(456 * 60), value: 10.5768),
            HistorySample(time: flatT0.addingTimeInterval(617 * 60), value: 10.5768),
            HistorySample(time: flatT0.addingTimeInterval(682 * 60), value: 2.474)
        ]
        let flatEpisodes = DataAnomalyDetector.detectFlatlineEpisodes(samples: microJitterSamples, minDurationHours: 6.0)
        XCTAssertEqual(flatEpisodes.count, 1, "带 0.14% 极细微噪声的 10+ 小时卡死同值应完整检出为 1 段")
        XCTAssertEqual(flatEpisodes.first?.recoveredValue ?? 0, 2.474, accuracy: 0.001)

        // 低浓度出水氨氮正常小幅波动（0.0868 -> 0.0723 -> 0.0781 -> 0.0694 -> 0.0723 -> 0.0694 -> 0.0926）绝不得误判为同值
        let nh3NormalSamples: [HistorySample] = [
            HistorySample(time: flatT0, value: 0.0868),
            HistorySample(time: flatT0.addingTimeInterval(80 * 60), value: 0.0723),
            HistorySample(time: flatT0.addingTimeInterval(120 * 60), value: 0.0781),
            HistorySample(time: flatT0.addingTimeInterval(180 * 60), value: 0.0694),
            HistorySample(time: flatT0.addingTimeInterval(280 * 60), value: 0.0723),
            HistorySample(time: flatT0.addingTimeInterval(360 * 60), value: 0.0694),
            HistorySample(time: flatT0.addingTimeInterval(420 * 60), value: 0.0926)
        ]
        let nh3FalseFlat = DataAnomalyDetector.detectFlatlineEpisodes(samples: nh3NormalSamples, minDurationHours: 6.0, pointName: "出水氨氮")
        XCTAssertEqual(nh3FalseFlat.count, 0, "低浓度出水氨氮 0.0694~0.0926 属正常波动，不得误判为同值")

        // 现场仪表现实正常数据验证（总氮 3.137->3.115->3.153->3.163->3.172->3.156 与总磷 0.113->0.107->0.103->0.099->0.095 均属正常，不得误报同值）
        let tnNormalSamples: [HistorySample] = [3.137, 3.137, 3.115, 3.153, 3.163, 3.172, 3.156].enumerated().map { idx, val in
            HistorySample(time: flatT0.addingTimeInterval(Double(idx) * 3600), value: val)
        }
        XCTAssertEqual(DataAnomalyDetector.detectFlatlineEpisodes(samples: tnNormalSamples, minDurationHours: 6.0, pointName: "出水总氮").count, 0)
        let tpNormalSamples: [HistorySample] = [0.113, 0.113, 0.107, 0.106, 0.103, 0.101, 0.099, 0.097, 0.095].enumerated().map { idx, val in
            HistorySample(time: flatT0.addingTimeInterval(Double(idx) * 3600), value: val)
        }
        XCTAssertEqual(DataAnomalyDetector.detectFlatlineEpisodes(samples: tpNormalSamples, minDurationHours: 6.0, pointName: "出水总磷").count, 0)

        // 调度单多级流转终态判定：提交至下一审批人不得误判为已办结
        XCTAssertFalse(DispatchStore.isTerminalRecordText("审核结果为：通过。提交至：周锦红。", taskName: "审核"))
        XCTAssertTrue(DispatchStore.isTerminalRecordText("审核结果为：通过。提交至：结束。", taskName: "审核"))
        XCTAssertTrue(DispatchStore.isTerminalRecordText("审核结果为：通过。", taskName: "审核"))

        // 关键主机边界保留：运行/停止合一点、P1_/P2_编号保留、启停单点、除臭排风机、鼓风机运行1+故障1合并
        let edgeEqRaw: [[String: Any]] = [
            ["id": "e1", "parmname": "1#进水提升泵运行/停止", "parmvalue": "1", "signaltype": "DI"],
            ["id": "e2", "parmname": "P1_混合液回流泵运行", "parmvalue": "1", "signaltype": "DI"],
            ["id": "e3", "parmname": "P2_混合液回流泵运行", "parmvalue": "0", "signaltype": "DI"],
            ["id": "e4", "parmname": "1#格栅除污机启停", "parmvalue": "1", "signaltype": "DI"],
            ["id": "e5", "parmname": "生物滤池除臭排风机1#运行", "parmvalue": "1", "signaltype": "DI"],
            ["id": "e6", "parmname": "鼓风机运行1", "parmvalue": "1", "signaltype": "DI"],
            ["id": "e7", "parmname": "鼓风机故障1", "parmvalue": "0", "signaltype": "DI"]
        ]
        let edgePts = edgeEqRaw.compactMap { PlantEquipmentAggregator.parseRawSectionPoint($0, sectionCode: "sec-e", sectionName: "核心区") }
        let edgeGroups = PlantEquipmentAggregator.aggregate(sectionPoints: [(sectionCode: "sec-e", sectionName: "核心区", points: edgePts)])
        XCTAssertEqual(edgeGroups.first?.devices.count, 6, "P1_/P2_ 应分列为 2 台，鼓风机运行1+故障1 应合并为 1 台，其余主机均应保留")
    }

    @MainActor
    func testSameDayAnomalyMergeAndDeletedTombstone() {
        // 同日同测点多次超标合为一份报告（如 TP 一天超标两次）
        let mergeDir = FileManager.default.temporaryDirectory.appendingPathComponent("test.anomaly.merge.\(UUID().uuidString)", isDirectory: true)
        let mergeDefaults = UserDefaults(suiteName: "test.anomaly.merge.\(UUID().uuidString)")!
        let mergeStore = DataAnomalyStore(
            directory: mergeDir,
            limitStore: SCADALimitStore(defaults: mergeDefaults, storageKey: "merge.lim", namespaceProvider: { "https://merge.test" })
        )
        let dayStart = Date(timeIntervalSince1970: 1_766_628_000) // 2026-12-25 10:00 +0800
        let tp1 = DataAnomalyRecord(
            id: "tp-1", dedupKey: "ex|p1|tp|1", kind: .exceedance, source: .curveImport, status: .pending,
            plantID: "p1", plantName: "那霍镇", pointID: "pt-tp", pointName: "出水总磷", unitText: "mg/L",
            startedAt: dayStart, endedAt: dayStart.addingTimeInterval(3600),
            recoveredAt: dayStart.addingTimeInterval(3600), recoveredValue: "0.35 mg/L",
            peakNumeric: 0.62, detectedAt: dayStart, durationMinutes: 60, sampleCount: 4,
            observedValue: "0.62 mg/L", thresholdText: "≤0.5 mg/L", reason: "", operatorName: ""
        )
        let tp2 = DataAnomalyRecord(
            id: "tp-2", dedupKey: "ex|p1|tp|2", kind: .exceedance, source: .curveImport, status: .pending,
            plantID: "p1", plantName: "那霍镇", pointID: "pt-tp", pointName: "出水总磷", unitText: "mg/L",
            startedAt: dayStart.addingTimeInterval(5 * 3600), endedAt: dayStart.addingTimeInterval(7 * 3600),
            recoveredAt: dayStart.addingTimeInterval(7 * 3600), recoveredValue: "0.30 mg/L",
            peakNumeric: 0.78, detectedAt: dayStart.addingTimeInterval(5 * 3600), durationMinutes: 120, sampleCount: 6,
            observedValue: "0.78 mg/L", thresholdText: "≤0.5 mg/L", reason: "", operatorName: ""
        )
        _ = mergeStore.upsert(tp1)
        _ = mergeStore.upsert(tp2)
        XCTAssertEqual(mergeStore.sameDaySiblings(for: tp1).count, 2)
        let mergedTP = mergeStore.mergeSameDayRecords(for: tp1)
        XCTAssertNotNil(mergedTP)
        XCTAssertEqual(mergeStore.records.count, 1, "同日 2 次总磷超标合并后应只计 1 份报告")
        XCTAssertEqual(mergedTP?.peakNumeric ?? 0, 0.78, accuracy: 0.001)
        XCTAssertTrue(mergedTP?.reason.contains("同日合并（共 2 次）") == true)

        // 删除后的异常报告再次扫描不得复活
        if let idToDelete = mergedTP?.id {
            mergeStore.deleteRecord(id: idToDelete)
            XCTAssertEqual(mergeStore.records.count, 0)
            let rescanOutcome = mergeStore.upsert(tp1)
            if case .unchanged = rescanOutcome {
                // expected
            } else {
                XCTFail("已手动删除的异常报告重新扫描时不得再次入库")
            }
            XCTAssertEqual(mergeStore.records.count, 0)
        }
    }

    func testFlowReadingsPairedByPeriodInflowThenOutflow() {
        let raw: [HomePlantReadings.Reading] = [
            .init(pointId: "1", name: "出水瞬时流量", value: "41.56 m³/h", digital: false),
            .init(pointId: "2", name: "出水昨日累计", value: "820 m³", digital: false),
            .init(pointId: "3", name: "出水今日累计", value: "584 m³", digital: false),
            .init(pointId: "4", name: "出水总累计", value: "1594944 m³", digital: false),
            .init(pointId: "5", name: "进水瞬时流量", value: "39.7 m³/h", digital: false),
            .init(pointId: "6", name: "进水昨日累计", value: "853 m³", digital: false),
            .init(pointId: "7", name: "进水今日累计", value: "561 m³", digital: false),
            .init(pointId: "8", name: "进水总累计", value: "1706976 m³", digital: false)
        ]
        let sorted = HomePlantReadings.sortFlowReadings(raw).map(\.name)
        XCTAssertEqual(sorted, [
            "进水瞬时流量", "出水瞬时流量",
            "进水今日累计", "出水今日累计",
            "进水昨日累计", "出水昨日累计",
            "进水总累计", "出水总累计"
        ])
    }

    func testHomeAggregateLiveInstantFlowExtraction() {
        let withOutflow: [HomePlantReadings.Reading] = [
            .init(pointId: "1", name: "出水昨日累计", value: "16567 m³", digital: false),
            .init(pointId: "2", name: "出水总累计", value: "1594944 m³", digital: false),
            .init(pointId: "3", name: "进水瞬时流量", value: "612.4 m³/h", digital: false),
            .init(pointId: "4", name: "出水瞬时流量", value: "688.5 m³/h", digital: false),
            .init(pointId: "5", name: "回流瞬时流量", value: "900 m³/h", digital: false)
        ]
        XCTAssertEqual(HomeAggregateOverview.extractLiveInstantFlow(from: withOutflow) ?? 0, 688.5, accuracy: 0.01)

        let inflowOnly: [HomePlantReadings.Reading] = [
            .init(pointId: "1", name: "出水瞬时流量", value: "0 m³/h", digital: false),
            .init(pointId: "2", name: "进水瞬时流量", value: "420.2 m³/h", digital: false),
            .init(pointId: "3", name: "出水昨日累计", value: "16567 m³", digital: false)
        ]
        XCTAssertEqual(HomeAggregateOverview.extractLiveInstantFlow(from: inflowOnly) ?? 0, 420.2, accuracy: 0.01)

        let trulyStopped: [HomePlantReadings.Reading] = [
            .init(pointId: "1", name: "出水瞬时流量", value: "0 m³/h", digital: false),
            .init(pointId: "2", name: "进水瞬时流量", value: "0 m³/h", digital: false),
            .init(pointId: "3", name: "出水昨日累计", value: "16567 m³", digital: false)
        ]
        XCTAssertNil(HomeAggregateOverview.extractLiveInstantFlow(from: trulyStopped))
    }

    func testQualityZeroValuesSinkToBottomAndMonitoringPartitionsActiveFirst() {
        let quality: [HomePlantReadings.Reading] = [
            .init(pointId: "1", name: "出水COD", value: "13.21 mg/L", digital: false),
            .init(pointId: "1b", name: "出水氨氮", value: "0 mg/L", digital: false),
            .init(pointId: "2", name: "进水COD", value: "76.65 mg/L", digital: false),
            .init(pointId: "3", name: "进水PH", value: "0", digital: false),
            .init(pointId: "4", name: "进水氨氮", value: "16.84 mg/L", digital: false),
            .init(pointId: "5", name: "进水TN", value: "", digital: false)
        ]
        // 首页水质页签：出水为 0 保留在原位，仅进水/其他为 0 或空值移至末尾
        let sortedQ = HomePlantReadings.sortQualityOrInstrumentReadings(quality, keepOutflowZeroInPlace: true).map(\.name)
        XCTAssertEqual(sortedQ, ["出水COD", "出水氨氮", "进水COD", "进水氨氮", "进水PH", "进水TN"])

        // 仪表页签：所有 0 值均移至末尾
        let sortedInst = HomePlantReadings.sortQualityOrInstrumentReadings(quality, keepOutflowZeroInPlace: false).map(\.name)
        XCTAssertEqual(sortedInst, ["出水COD", "进水COD", "进水氨氮", "出水氨氮", "进水PH", "进水TN"])

        let mon: [ProductionMonitoringScreen.Reading] = [
            .init(id: "m1", name: "好氧池MLSS", value: "0 mg/L", unit: "mg/L", digital: false),
            .init(id: "m2", name: "进水PH", value: "0", unit: "", digital: false),
            .init(id: "m3", name: "行车后退到位", value: "0", unit: "", digital: true),
            .init(id: "m4", name: "出水TN", value: "11.188 mg/L", unit: "mg/L", digital: false),
            .init(id: "m5", name: "当前液位", value: "2.8 m", unit: "m", digital: false),
            .init(id: "m6", name: "好氧池DO", value: "1.04 mg/L", unit: "mg/L", digital: false)
        ]
        let part = ProductionMonitoringScreen.sortAndPartitionReadings(mon)
        XCTAssertEqual(part.active.map(\.name), ["出水TN", "当前液位", "好氧池DO"])
        XCTAssertEqual(part.inactive.map(\.name), ["行车后退到位", "好氧池MLSS", "进水PH"])
    }

    func testBridgeScraperRecognizedAndDirectionNoiseExcluded() {
        let rows: [[String: Any]] = [
            ["mpointid": "sc1", "parmname": "行车吸泥机1#运行", "parmvalue": "1", "signaltype": "DI"],
            ["mpointid": "sc2", "parmname": "行车吸泥机1#故障", "parmvalue": "0", "signaltype": "DI"],
            ["mpointid": "sc3", "parmname": "行车吸泥机1#远程", "parmvalue": "1", "signaltype": "DI"],
            ["mpointid": "sc4", "parmname": "二沉池行车运行", "parmvalue": "0", "signaltype": "DI"],
            ["mpointid": "sc5", "parmname": "二沉池行车前进", "parmvalue": "1", "signaltype": "DI"],
            ["mpointid": "sc6", "parmname": "二沉池行车后退到位", "parmvalue": "1", "signaltype": "DI"],
            ["mpointid": "sc7", "parmname": "撇渣器运行", "parmvalue": "1", "signaltype": "DI"]
        ]
        let parsed = rows.compactMap {
            PlantEquipmentAggregator.parseRawSectionPoint($0, sectionCode: "sec_2", sectionName: "二沉池")
        }
        // 限位开关与撇渣不进入重点设备，方向点不误作独立运行态
        XCTAssertFalse(parsed.contains(where: { $0.rawName.contains("后退到位") }))
        XCTAssertFalse(parsed.contains(where: { $0.rawName.contains("撇渣") }))
        XCTAssertFalse(parsed.contains(where: { $0.rawName.contains("前进") && $0.role == .run }))
        let groups = PlantEquipmentAggregator.aggregate(
            sectionPoints: [(sectionCode: "sec_2", sectionName: "二沉池", points: parsed)]
        )
        XCTAssertEqual(groups.count, 1)
        let devices = groups[0].devices
        XCTAssertEqual(devices.count, 2)

        let scraper1 = devices.first(where: { $0.name == "行车吸泥机1#" })
        XCTAssertNotNil(scraper1)
        XCTAssertEqual(scraper1?.isRunning, true)
        XCTAssertEqual(scraper1?.isFaulty, false)
        XCTAssertEqual(scraper1?.controlModeBadge, "远程")

        let bridge = devices.first(where: { $0.name == "二沉池行车" })
        XCTAssertNotNil(bridge)
        XCTAssertEqual(bridge?.isRunning, false)

        // 核心机电工艺段优先于仪表/配电房拉取
        XCTAssertLessThan(
            HomePlantEquipmentSection.sectionFetchPriority("二沉池"),
            HomePlantEquipmentSection.sectionFetchPriority("在线仪表房")
        )
        XCTAssertLessThan(
            HomePlantEquipmentSection.sectionFetchPriority("风机房"),
            HomePlantEquipmentSection.sectionFetchPriority("配电房")
        )
    }

    @MainActor
    func testAuthoritativeCurveCorrectsLiveStampedRecoveryAndLimitAlarmLogsStaySeparate() {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("patrol-v155-anomaly-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let limitSuite = "patrol.v155.limits.\(UUID().uuidString)"
        let limitDefaults = UserDefaults(suiteName: limitSuite)!
        defer { limitDefaults.removePersistentDomain(forName: limitSuite) }

        let t0 = Date(timeIntervalSince1970: 1_798_300_000)
        let limitStore = SCADALimitStore(
            defaults: limitDefaults,
            storageKey: "limits",
            namespaceProvider: { "https://v155.test" },
            nowProvider: { t0 }
        )
        let levelRange = SCADALimitRange(lower: 1.0, upper: 4.0, label: "自定义")
        limitStore.setLimit(levelRange, forPointID: "lvl-1", name: "当前液位", plantID: "p1", plantName: "那霍镇", unit: "m")

        // 1. 自定义液位警戒线（1~4 m）绝不混入「数据异常报告」，但独立触发警戒线报警记录与顶部提醒横幅
        XCTAssertNil(DataAnomalyDetector.effectiveStandardLimit(for: "当前液位", customLimit: levelRange, unitText: "m"))
        let notified = limitStore.notifyIfNewlyExceeded(
            [(pointID: "lvl-1", name: "当前液位", valueText: "0.95 m", digital: false)],
            playFeedback: false
        )
        XCTAssertTrue(notified)
        XCTAssertEqual(limitStore.alarmLogs.count, 1)
        XCTAssertEqual(limitStore.alarmLogs.first?.pointName, "当前液位")
        XCTAssertEqual(limitStore.alarmLogs.first?.valueText, "0.95 m")
        XCTAssertTrue(limitStore.latestAlertBanner?.message.contains("当前液位") == true)

        // 15 分钟内重复同方向不刷屏
        XCTAssertFalse(limitStore.recordAlarmLogIfNew(
            pointID: "lvl-1",
            pointName: "当前液位",
            plantID: "p1",
            plantName: "那霍镇",
            valueText: "0.94 m",
            range: levelRange,
            violation: levelRange.violation(for: 0.94)!,
            triggeredAt: t0.addingTimeInterval(120)
        ))
        XCTAssertEqual(limitStore.alarmLogs.count, 1)

        // 2. 自动巡检先建档「未恢复」出水 TP，早上 06:56 实时监测滞后盖戳，随后权威历史曲线查出真实恢复 05:47 -> 必须自动纠正为 05:47！
        let store = DataAnomalyStore(directory: tempDir, limitStore: limitStore)
        store.updateAuthorizedPlants(["p1"])

        let startTP = t0
        let trueRecoveryTP = t0.addingTimeInterval(6 * 3600)                 // +6h (05:47)
        let delayedLiveRecoveryTP = t0.addingTimeInterval(7 * 3600 + 9 * 60) // +7h9m (06:56)

        let openAutoScan = DataAnomalyRecord(
            id: UUID().uuidString,
            dedupKey: "exceed|p1|tp-1|hi|start",
            kind: .exceedance,
            source: .autoScan,
            status: .pending,
            plantID: "p1",
            plantName: "那霍镇",
            pointID: "tp-1",
            pointName: "出水 TP",
            unitText: "mg/L",
            startedAt: startTP,
            endedAt: t0.addingTimeInterval(5 * 3600),
            recoveredAt: nil,
            recoveredValue: "",
            peakNumeric: 0.7765,
            violatedUpper: true,
            detectedAt: t0.addingTimeInterval(5 * 3600),
            durationMinutes: 300,
            sampleCount: 40,
            observedValue: "峰值 0.7765 mg/L",
            thresholdText: "≤0.5",
            reason: "",
            operatorName: "测试"
        )
        XCTAssertEqual(store.upsert(openAutoScan, persistImmediately: false), .inserted)

        // 06:56 打开 App，实时监测读到正常值 0.1992 mg/L，临时按 06:56 盖戳
        store.observeLiveReadings(
            plantID: "p1",
            plantName: "那霍镇",
            readings: [(pointID: "tp-1", name: "出水 TP", valueText: "0.1992 mg/L", digital: false)],
            operatorName: "测试",
            now: delayedLiveRecoveryTP,
            playFeedback: false
        )
        XCTAssertEqual(store.records.first?.recoveredAt, delayedLiveRecoveryTP)
        XCTAssertEqual(store.records.first?.recoveryStampedByLive, true)

        // 后续权威历史曲线巡检算出了精确恢复时刻 05:47 (0.4154 mg/L) -> 必须纠正回 05:47、6 小时、0.4154 mg/L！
        let authoritativeCurve = DataAnomalyRecord(
            id: UUID().uuidString,
            dedupKey: "exceed|p1|tp-1|hi|start",
            kind: .exceedance,
            source: .autoScan,
            status: .pending,
            plantID: "p1",
            plantName: "那霍镇",
            pointID: "tp-1",
            pointName: "出水 TP",
            unitText: "mg/L",
            startedAt: startTP,
            endedAt: trueRecoveryTP,
            recoveredAt: trueRecoveryTP,
            recoveredValue: "0.4154 mg/L",
            peakNumeric: 0.7765,
            violatedUpper: true,
            detectedAt: delayedLiveRecoveryTP.addingTimeInterval(3600),
            durationMinutes: 360,
            sampleCount: 53,
            observedValue: "峰值 0.7765 mg/L",
            thresholdText: "≤0.5",
            reason: "",
            operatorName: "测试"
        )
        XCTAssertEqual(store.upsert(authoritativeCurve, persistImmediately: false), .updated)
        XCTAssertEqual(store.records.count, 1)
        XCTAssertEqual(store.records.first?.recoveredAt, trueRecoveryTP)
        XCTAssertEqual(store.records.first?.recoveredValue, "0.4154 mg/L")
        XCTAssertEqual(store.records.first?.durationMinutes, 360)
        XCTAssertEqual(store.records.first?.recoveryStampedByLive, false)
    }

    func testExpiredPatrolShiftAllowsDirectSubmissionWithoutRemarks() {
        var shift = Shift(
            id: "s-exp",
            name: "那霍生产巡检",
            start: "2026-12-27 08:00:00",
            end: "2026-12-27 10:00:00",
            resultId: ""
        )
        let afterEnd = Shift.parseTime("2026-12-27 20:15:00")!
        let duringShift = Shift.parseTime("2026-12-27 09:00:00")!
        let beforeStart = Shift.parseTime("2026-12-27 07:30:00")!

        XCTAssertEqual(shift.phase(at: afterEnd), .expired)
        // 已过期班次允许补打卡与直接点「完成」提交（最终状态由服务端判定），但仍不自动静默提交
        XCTAssertNil(shift.checkInRestriction(at: afterEnd))
        XCTAssertNil(shift.submissionRestriction(at: afterEnd))
        XCTAssertFalse(shift.canAutomaticallySubmit(at: afterEnd))
        XCTAssertNil(shift.checkInRestriction(at: duringShift))
        XCTAssertNil(shift.submissionRestriction(at: duringShift))
        XCTAssertNotNil(shift.checkInRestriction(at: beforeStart))
        XCTAssertNotNil(shift.submissionRestriction(at: beforeStart))

        shift.serverStatus = "4"
        XCTAssertEqual(shift.submissionRestriction(at: afterEnd), "任务已提交")
        shift.serverStatus = "3"
        XCTAssertEqual(shift.submissionRestriction(at: afterEnd), "任务已提交")
    }

    func testPlantEquipmentSectionsSinkInactiveBeforePumpStations() {
        func makeDevice(name: String, running: Bool) -> PlantEquipmentDevice {
            let runPt = PlantEquipmentPoint(
                id: "p-\(name)",
                pointID: "p-\(name)",
                rawName: "\(name)运行",
                shortLabel: "运行",
                value: running ? "1" : "0",
                unit: "",
                digital: true,
                role: .run,
                sectionCode: "s",
                sectionName: "s"
            )
            return PlantEquipmentDevice(
                id: "d-\(name)",
                name: name,
                sectionCode: "s",
                sectionName: "s",
                runPoint: runPt,
                faultPoint: nil,
                remotePoint: nil,
                autoPoint: nil,
                controlPoint: nil,
                extraParams: [],
                allPoints: [runPt]
            )
        }
        let groups: [PlantEquipmentSectionGroup] = [
            PlantEquipmentSectionGroup(id: "blower", code: "blower", name: "风机房", devices: [makeDevice(name: "鼓风机1", running: true)]),
            PlantEquipmentSectionGroup(id: "dewater", code: "dewater", name: "脱水机房", devices: [makeDevice(name: "叠螺机", running: false)]),
            PlantEquipmentSectionGroup(id: "uv", code: "uv", name: "消毒池", devices: [makeDevice(name: "紫外线消毒", running: false)]),
            PlantEquipmentSectionGroup(id: "filter", code: "filter", name: "纤维转盘", devices: [makeDevice(name: "出水提升泵2", running: true)]),
            PlantEquipmentSectionGroup(id: "pump1", code: "pump1", name: "水丰农场泵站", devices: [makeDevice(name: "提升泵1", running: true)]),
            PlantEquipmentSectionGroup(id: "grid", code: "grid", name: "细格栅", devices: [makeDevice(name: "粗格栅1", running: false)]),
            PlantEquipmentSectionGroup(id: "pump2", code: "pump2", name: "外围泵站2", devices: [makeDevice(name: "提升泵2", running: false)])
        ]
        let sorted = PlantEquipmentAggregator.sortSections(groups)
        XCTAssertEqual(
            sorted.map(\.name),
            ["风机房", "纤维转盘", "脱水机房", "消毒池", "细格栅", "水丰农场泵站", "外围泵站2"]
        )
    }

    func testProcessSectionSortPrioritizesCoreProcessAndSinksPowerRoomLast() {
        let raw: [FormOption] = [
            .init(id: "1", name: "配电房"),
            .init(id: "2", name: "出水在线仪表房"),
            .init(id: "3", name: "进水在线仪表房"),
            .init(id: "4", name: "除臭"),
            .init(id: "5", name: "应急池"),
            .init(id: "6", name: "风机房"),
            .init(id: "7", name: "脱水机房"),
            .init(id: "8", name: "尾水泵房"),
            .init(id: "9", name: "消毒池"),
            .init(id: "10", name: "深度处理池"),
            .init(id: "11", name: "中间提升泵房"),
            .init(id: "12", name: "生化池"),
            .init(id: "13", name: "提升泵房")
        ]
        let sorted = ProductionMonitoringScreen.sortProcessSections(raw).map(\.name)
        XCTAssertEqual(sorted.first, "提升泵房")
        XCTAssertEqual(sorted.last, "配电房")
        XCTAssertLessThan(sorted.firstIndex(of: "提升泵房")!, sorted.firstIndex(of: "风机房")!)
        XCTAssertLessThan(sorted.firstIndex(of: "尾水泵房")!, sorted.firstIndex(of: "出水在线仪表房")!)
        XCTAssertLessThan(sorted.firstIndex(of: "出水在线仪表房")!, sorted.firstIndex(of: "进水在线仪表房")!)
        XCTAssertLessThan(sorted.firstIndex(of: "进水在线仪表房")!, sorted.firstIndex(of: "脱水机房")!)
        XCTAssertLessThan(sorted.firstIndex(of: "生化池")!, sorted.firstIndex(of: "脱水机房")!)
        XCTAssertLessThan(sorted.firstIndex(of: "应急池")!, sorted.firstIndex(of: "配电房")!)
    }

    func testScadaEquipmentStatusParsingAndLiveBlowerMatching() {
        let rawPayload: [[String: Any]] = [
            [
                "id": "em-b3",
                "equipid": "eq-b3",
                "txt": "罗茨鼓风机3#",
                "posx": 300, "posy": 200,
                "equMpointSort": [
                    "DI": [
                        "runDiJson": #"{"parmvalue":0,"id":"b3_run","parmname":"罗茨鼓风机3#运行"}"#,
                        "autoDiJson": #"{"parmvalue":0,"id":"b3_auto","parmname":"手动"}"#
                    ],
                    "DO": [:]
                ]
            ],
            [
                "id": "em-b1",
                "equipid": "eq-b1",
                "txt": "罗茨鼓风机1#",
                "posx": 100, "posy": 200,
                "equMpointSort": [
                    "DI": [
                        "runDiJson": #"{"parmvalue":1,"id":"b1_run","parmname":"罗茨鼓风机1#运行"}"#,
                        "faultDiJson": #"{"parmvalue":0,"id":"b1_fault","parmname":"故障"}"#,
                        "autoDiJson": #"{"parmvalue":1,"id":"b1_auto","parmname":"自动"}"#
                    ],
                    "DO": [:]
                ]
            ],
            [
                "id": "em-b2",
                "equipid": "eq-b2",
                "txt": "罗茨鼓风机2#",
                "posx": 200, "posy": 200,
                "equMpointSort": [
                    "DI": [
                        "runDiJson": #"{"parmvalue":1,"id":"b2_run","parmname":"罗茨鼓风机2#运行"}"#,
                        "rmtDiJson": #"{"parmvalue":1,"id":"b2_rmt","parmname":"远程"}"#
                    ],
                    "DO": [:]
                ]
            ],
            [
                "id": "em-fault",
                "equipid": "eq-fault",
                "txt": "叠螺机1#",
                "posx": 50, "posy": 100,
                "equMpointSort": [
                    "DI": [
                        "runDiJson": #"{"parmvalue":1,"id":"d1_run","parmname":"叠螺机运行"}"#,
                        "faultDiJson": #"{"parmvalue":1,"id":"d1_fault","parmname":"叠螺机故障"}"#
                    ],
                    "DO": [:]
                ]
            ],
            [
                "id": "em-transformer",
                "equipid": "eq-t",
                "txt": "1#变压器",
                "equMpointSort": ["DI": [:], "DO": [:]]
            ]
        ]

        let parsed = ScadaEquipmentStatusItem.parseRows(rawPayload)
        XCTAssertEqual(parsed.count, 4, "变压器应被过滤")
        XCTAssertEqual(parsed.map(\.name), ["叠螺机1#", "罗茨鼓风机1#", "罗茨鼓风机2#", "罗茨鼓风机3#"])
        XCTAssertTrue(parsed[0].isFault)
        XCTAssertEqual(parsed[0].statusText, "故障")
        XCTAssertEqual(parsed[1].statusText, "运行中")
        XCTAssertEqual(parsed[1].autoModeLabel, "自动")
        XCTAssertEqual(parsed[2].remoteModeLabel, "远程")
        XCTAssertEqual(parsed[3].statusText, "已停止")
        XCTAssertEqual(parsed[3].autoModeLabel, "手动")

        let points: [ProductionMonitoringScreen.Reading] = [
            .init(id: "p-set", name: "风机最高运行频率", value: "50 Hz", unit: "Hz", digital: false),
            .init(id: "p-out", name: "风机输出频率", value: "47 Hz", unit: "Hz", digital: false),
            .init(id: "p-f1", name: "鼓风机1（频率反馈）", value: "39.22 Hz", unit: "Hz", digital: false),
            .init(id: "p-f2", name: "鼓风机2（频率反馈）", value: "38.79 Hz", unit: "Hz", digital: false)
        ]

        let blowers = LiveBlowerStatus.match(equipment: parsed, points: points)
        XCTAssertEqual(blowers.map(\.equipment.name), ["罗茨鼓风机1#", "罗茨鼓风机2#", "罗茨鼓风机3#"])
        XCTAssertEqual(blowers[0].frequencyText, "39.22 Hz")
        XCTAssertEqual(blowers[1].frequencyText, "38.79 Hz")
        XCTAssertNil(blowers[2].frequencyText)
    }
}
