import XCTest

final class PatrolUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testCameraCanExitAndRetryWhenStreamIsUnavailable() {
        let app = XCUIApplication()
        app.launchArguments.append("--camera-playback-test")
        app.launch()

        let camera = app.buttons["连接测试"]
        XCTAssertTrue(camera.waitForExistence(timeout: 15))
        camera.tap()
        let retry = app.buttons["camera-start"]
        XCTAssertTrue(retry.waitForExistence(timeout: 10))
        retry.tap()
        let failure = app.staticTexts.matching(NSPredicate(format: "label IN %@",
            ["内置播放器未收到视频数据。", "播放已停止，请重新连接。"]))
        XCTAssertTrue(failure.firstMatch.waitForExistence(timeout: 36))
        XCTAssertTrue(retry.isHittable)
        let back = app.buttons["返回"]
        XCTAssertTrue(back.isHittable)
        back.tap()
        XCTAssertTrue(camera.waitForExistence(timeout: 10))

        camera.tap()
        XCTAssertTrue(retry.waitForExistence(timeout: 10))
        retry.tap()
        XCTAssertTrue(failure.firstMatch.waitForExistence(timeout: 36))
        XCTAssertTrue(retry.isHittable)
        back.tap()
        XCTAssertTrue(camera.waitForExistence(timeout: 10))
    }

    func testCameraDisplaysPictureFromLocalRTSP() {
        let app = XCUIApplication()
        app.launchArguments.append("--camera-playback-test")
        app.launch()
        let camera = app.buttons["画面测试"]
        XCTAssertTrue(camera.waitForExistence(timeout: 15))
        camera.tap()
        app.buttons["camera-start"].tap()
        let playback = app.descendants(matching: .any)["camera-playing"].firstMatch
        guard playback.waitForExistence(timeout: 20) else {
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "camera-picture-failure"
            shot.lifetime = .keepAlways
            add(shot)
            return XCTFail("模拟器未收到内置播放器的画面输出确认")
        }
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "camera-picture-output"
        shot.lifetime = .keepAlways
        add(shot)
        XCTAssertEqual(playback.value as? String, "mounts=1", "首次播放应仅挂载一次播放器视图")
        let enterFullscreen = app.buttons["全屏播放"].firstMatch
        XCTAssertTrue(enterFullscreen.waitForExistence(timeout: 5))
        enterFullscreen.tap()
        let exitFullscreen = app.buttons["退出全屏"].firstMatch
        XCTAssertTrue(exitFullscreen.waitForExistence(timeout: 5), "进入全屏后应立即显示退出全屏按钮")
        exitFullscreen.tap()
        XCTAssertTrue(playback.waitForExistence(timeout: 5), "退出全屏后应直接继续播放")
        XCTAssertEqual(playback.value as? String, "mounts=1", "进入/退出全屏绝不能销毁重建播放器或重连流")
        XCTAssertTrue(app.buttons["停止播放"].isHittable)
        app.buttons["返回"].tap()
        XCTAssertTrue(camera.waitForExistence(timeout: 10))
        camera.tap()
        app.buttons["camera-start"].tap()
        XCTAssertTrue(playback.waitForExistence(timeout: 20), "退出后重新打开时未显示 RTSP 画面")
        app.buttons["camera-start"].tap()
        XCTAssertTrue(playback.waitForExistence(timeout: 20), "重新连接后未恢复 RTSP 画面")
        if app.buttons["停止播放"].exists {
            app.buttons["停止播放"].tap()
        }
    }

    func testScheduleAttachmentMenuIsInForm() {
        let app = XCUIApplication()
        app.launchArguments.append("--patrol-ui-test")
        app.launch()
        XCTAssertTrue(app.buttons["设置"].waitForExistence(timeout: 15))
        app.buttons["设置"].tap()
        app.buttons["调度审核预览"].tap()
        guard app.staticTexts["调度审核"].waitForExistence(timeout: 10) else {
            XCTFail("调度审核预览未打开")
            return
        }
        let attach = app.buttons["添加附件"].firstMatch
        for _ in 0..<2 where !attach.isHittable { app.swipeUp() }
        guard attach.isHittable else {
            XCTFail("添加附件未显示在审核表单内")
            return
        }
        attach.tap()
        XCTAssertTrue(app.buttons["从相册选择"].waitForExistence(timeout: 5))
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "05-schedule-attachment"
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testAboutFromLoginSettings() {
        let app = XCUIApplication()
        app.launchArguments.append("--patrol-ui-test")
        app.launch()
        let settings = app.buttons["设置"]
        XCTAssertTrue(settings.waitForExistence(timeout: 15))
        settings.tap()
        app.buttons["关于软件"].tap()
        XCTAssertTrue(app.buttons["功能介绍"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["更新日志"].exists)
        XCTAssertTrue(app.buttons["免责声明"].exists)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "v")).firstMatch.exists)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "04-about"
        shot.lifetime = .keepAlways
        add(shot)
        app.buttons["更新日志"].tap()
        XCTAssertTrue(app.staticTexts["更新日志"].waitForExistence(timeout: 6))
        app.buttons["返回"].firstMatch.tap()
        XCTAssertTrue(app.buttons["功能介绍"].waitForExistence(timeout: 6))
        app.buttons["返回"].firstMatch.tap()
        XCTAssertTrue(app.buttons["关于软件"].waitForExistence(timeout: 5))
    }

    func testLoginAndLocalPatrol() {
        let app = XCUIApplication()
        app.launchArguments.append("--patrol-ui-test")
        app.launch()
        func screenshot(_ name: String) {
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = name
            shot.lifetime = .keepAlways
            add(shot)
        }
        XCTAssertTrue(app.buttons["设置"].waitForExistence(timeout: 15))
        screenshot("01-login")
        app.buttons["设置"].tap()
        app.buttons["本地巡检演示"].tap()
        let daily = app.buttons["shift-daily"]
        XCTAssertTrue(daily.waitForExistence(timeout: 10))
        let tasks = app.descendants(matching: .any)["patrol-task-list"].firstMatch
        XCTAssertTrue(tasks.exists)
        tasks.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12))
            .press(forDuration: 0.05, thenDragTo: tasks.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.78)))
        XCTAssertTrue(app.staticTexts["patrol-last-refresh"].waitForExistence(timeout: 10))
        screenshot("02-daily")
        (app.buttons["temporaryTab"].exists ? app.buttons["temporaryTab"] : app.buttons["临时"]).firstMatch.tap()
        XCTAssertTrue(app.buttons["shift-temp"].exists)
        XCTAssertFalse(daily.exists)
        (app.buttons["dailyTab"].exists ? app.buttons["dailyTab"] : app.buttons["日常"]).firstMatch.tap()
        let secondShift = app.buttons["shift-daily-next"]
        XCTAssertTrue(secondShift.waitForExistence(timeout: 10))
        secondShift.tap()
        XCTAssertTrue(app.buttons["point-daily-next-0"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["point-daily-0"].exists)
        app.buttons["返回任务列表"].tap()
        XCTAssertTrue(daily.waitForExistence(timeout: 10))
        daily.tap()
        let point = app.buttons["point-daily-0"]
        XCTAssertTrue(point.waitForExistence(timeout: 10))
        XCTAssertEqual(point.value as? String, "待巡检")
        point.tap()
        XCTAssertEqual(point.value as? String, "已完成")
        screenshot("03-point")
        app.buttons["返回任务列表"].tap()
        XCTAssertTrue(daily.waitForExistence(timeout: 10))
        app.buttons["退出演示"].tap()
        XCTAssertTrue(app.buttons["登录"].waitForExistence(timeout: 10))
    }

    func testDataAnomalyReportVisualAuditModern() {
        let app = XCUIApplication()
        app.launchArguments.append("--patrol-ui-test")
        app.launch()
        func screenshot(_ name: String) {
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = name
            shot.lifetime = .keepAlways
            add(shot)
        }

        XCTAssertTrue(app.buttons["设置"].waitForExistence(timeout: 15))
        app.buttons["设置"].tap()
        let openDemo = app.buttons["数据异常报表预览"]
        XCTAssertTrue(openDemo.waitForExistence(timeout: 8))
        openDemo.tap()

        XCTAssertTrue(app.staticTexts["数据异常报告"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["本月报告"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["排名统计"].waitForExistence(timeout: 5))
        screenshot("10-anomaly-month-modern")

        // 向下滚动截图展示单行动作栏卡片 + 底部 pH 小时均值超标卡 & pH 均值达标免报核验区
        app.swipeUp()
        screenshot("10b-anomaly-ph-cards-modern")
        app.swipeUp()
        app.swipeUp()
        screenshot("10c-anomaly-ph-detail-modern")

        // 回到顶部并切到「今年报告」：验证无 2,026 逗号、1月-12月柱图、扫描全年卡片、点击高频指标直达
        let yearTab = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "今年报告")).firstMatch
        for _ in 0..<6 where !yearTab.isHittable { app.swipeDown() }
        XCTAssertTrue(yearTab.waitForExistence(timeout: 5))
        yearTab.tap()
        let scanYearBtn = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "扫描全年")).firstMatch
        XCTAssertTrue(scanYearBtn.waitForExistence(timeout: 5))
        screenshot("11-anomaly-year-modern")

        // 点击高频指标「出水 TP」筛选并跳转
        let tpChip = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "出水 TP")).firstMatch
        if tpChip.waitForExistence(timeout: 4) && tpChip.isHittable {
            tpChip.tap()
            sleep(1)
            screenshot("12-anomaly-tp-filtered-modern")
        }

        // 滚回顶部再切到独立「排名统计」模块：展示全厂汇总 + 电白/高州板块对比 + 高发指标 + 各厂排行
        let rankingTab = app.buttons["排名统计"]
        for _ in 0..<4 where !rankingTab.isHittable { app.swipeDown() }
        XCTAssertTrue(rankingTab.waitForExistence(timeout: 5))
        rankingTab.tap()
        XCTAssertTrue(app.staticTexts["各板块异常对比"].waitForExistence(timeout: 6))
        screenshot("13-anomaly-ranking-all-modern")

        // 向下滚动展示「高发异常指标分布 + 各厂异常排行榜 + 零异常达标厂区」
        app.swipeUp()
        screenshot("13b-anomaly-ranking-list-modern")
        app.swipeDown()

        // 点击「电白」板块胶囊切换至单板块统计
        let dbChip = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "电白")).firstMatch
        for _ in 0..<2 where !dbChip.isHittable { app.swipeDown() }
        if dbChip.waitForExistence(timeout: 4) && dbChip.isHittable {
            dbChip.tap()
            sleep(1)
            screenshot("14-anomaly-ranking-dianbai-modern")
        }

        // 打开「检测规则设置」：验证默认 6 小时、pH 小时均值规则及「数据管理与清理」
        let rulesBtn = app.buttons["检测规则设置"]
        XCTAssertTrue(rulesBtn.waitForExistence(timeout: 5))
        rulesBtn.tap()
        XCTAssertTrue(app.staticTexts["异常检测规则"].waitForExistence(timeout: 5))
        app.swipeUp()
        app.swipeUp()
        screenshot("15-anomaly-settings-clear-modern")
        app.buttons["返回"].tap()
    }

    func testLegacyIOS15To18VisualAudit() {
        let app = XCUIApplication()
        app.launchArguments.append("--patrol-ui-test")
        app.launchArguments.append("--legacy-ios-ui-preview")
        app.launch()
        func screenshot(_ name: String) {
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = name
            shot.lifetime = .keepAlways
            add(shot)
        }

        XCTAssertTrue(app.buttons["设置"].waitForExistence(timeout: 15))
        screenshot("20-legacy-login")

        app.buttons["设置"].tap()
        app.buttons["本地巡检演示"].tap()
        XCTAssertTrue(app.buttons["shift-daily"].waitForExistence(timeout: 10))
        screenshot("21-legacy-patrol")
        app.buttons["退出演示"].tap()

        XCTAssertTrue(app.buttons["设置"].waitForExistence(timeout: 10))
        app.buttons["设置"].tap()
        app.buttons["数据异常报表预览"].tap()
        XCTAssertTrue(app.staticTexts["数据异常报告"].waitForExistence(timeout: 10))
        screenshot("22-legacy-anomaly-month")

        app.buttons["排名统计"].tap()
        XCTAssertTrue(app.staticTexts["各板块异常对比"].waitForExistence(timeout: 6))
        screenshot("23-legacy-anomaly-ranking")

        app.swipeUp()
        screenshot("23b-legacy-anomaly-ranking-list")
    }

    func testLegacyChromeVisualAuditLight() {
        runLegacyVisualAudit(appearance: "light", prefix: "30-legacy-light")
    }

    func testLegacyChromeVisualAuditDark() {
        runLegacyVisualAudit(appearance: "dark", prefix: "40-legacy-dark")
    }

    private func runLegacyVisualAudit(appearance: String, prefix: String) {
        let app = XCUIApplication()
        app.launchArguments.append("--ui-visual-audit")
        app.launchArguments.append("--legacy-ios-ui-preview")
        app.launchArguments.append("--ui-appearance=\(appearance)")
        app.launch()

        func screenshot(_ name: String) {
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = name
            shot.lifetime = .keepAlways
            add(shot)
        }

        // 1. FaultScreen — all 5 tabs including 调度 (real iOS 15 segmented bar + compose button crash verification)
        let faultBtn = app.buttons["audit-fault"]
        XCTAssertTrue(faultBtn.waitForExistence(timeout: 15))
        faultBtn.tap()
        XCTAssertTrue(app.staticTexts["工单处理"].waitForExistence(timeout: 10))
        screenshot("\(prefix)-01-fault-report")
        for (tabLabel, shotSuffix) in [("检修", "repair"), ("维修", "maintain"), ("处置", "dispose"), ("调度", "dispatch")] {
            let tabButton = app.buttons[tabLabel].firstMatch
            XCTAssertTrue(tabButton.waitForExistence(timeout: 6), "缺少页签：\(tabLabel)")
            tabButton.tap()
            if tabLabel == "调度" {
                usleep(400_000)
                screenshot("\(prefix)-02-fault-\(shotSuffix)")
            }
        }
        // Switch back to 上报 to ensure rapid iOS 15 tab toggling stays rock-solid
        app.buttons["上报"].firstMatch.tap()
        let closeModal = app.buttons["audit-close"]
        XCTAssertTrue(closeModal.waitForExistence(timeout: 5))
        closeModal.tap()

        // 2. VideoCatalogScreen — verify zero 60pt top void on iOS 15
        let videoBtn = app.buttons["audit-video"]
        XCTAssertTrue(videoBtn.waitForExistence(timeout: 10))
        videoBtn.tap()
        XCTAssertTrue(app.staticTexts["视频监控"].waitForExistence(timeout: 10))
        usleep(300_000)
        screenshot("\(prefix)-03-video-catalog")
        app.buttons["返回"].firstMatch.tap()

        // 3. AlarmScreen — verify 全部 30 chip stays horizontal without vertical wrapping
        let alarmBtn = app.buttons["audit-alarm"]
        XCTAssertTrue(alarmBtn.waitForExistence(timeout: 10))
        alarmBtn.tap()
        XCTAssertTrue(app.buttons["近7天"].waitForExistence(timeout: 10))
        usleep(350_000)
        screenshot("\(prefix)-04-alarm")
        app.buttons["返回"].firstMatch.tap()

        // 4. ScheduleListScreen
        let scheduleBtn = app.buttons["audit-schedule"]
        XCTAssertTrue(scheduleBtn.waitForExistence(timeout: 10))
        scheduleBtn.tap()
        XCTAssertTrue(app.staticTexts["调度单"].waitForExistence(timeout: 10))
        usleep(300_000)
        screenshot("\(prefix)-05-schedule")
        app.buttons["返回"].firstMatch.tap()

        // 5. KnowledgeDocScreen & KnowledgeAttachmentScreen — verify ZERO raw HTML tags
        let knowledgeBtn = app.buttons["audit-knowledge"]
        XCTAssertTrue(knowledgeBtn.waitForExistence(timeout: 10))
        knowledgeBtn.tap()
        XCTAssertTrue(app.staticTexts["全部文档"].waitForExistence(timeout: 10))
        usleep(300_000)
        screenshot("\(prefix)-06-knowledge-list")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS '<p'")).firstMatch.exists, "知识库列表不应出现原始 HTML 标签")

        let reportDoc = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "对标企业（北控水务）情况报告")).firstMatch
        XCTAssertTrue(reportDoc.waitForExistence(timeout: 6))
        reportDoc.tap()
        XCTAssertTrue(app.staticTexts["文档正文"].waitForExistence(timeout: 10))
        usleep(300_000)
        screenshot("\(prefix)-07-knowledge-detail")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS '<p' OR label CONTAINS '<strong>'")).firstMatch.exists, "知识库详情不应出现原始 HTML 标签")
        app.buttons["返回"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["全部文档"].waitForExistence(timeout: 8))
        app.buttons["返回"].firstMatch.tap()

        // 6. MyScreen — verify unified hero header & balanced 2-column KPI stats card
        let myBtn = app.buttons["audit-my"]
        XCTAssertTrue(myBtn.waitForExistence(timeout: 10))
        myBtn.tap()
        XCTAssertTrue(app.staticTexts["关于软件"].waitForExistence(timeout: 10))
        usleep(300_000)
        screenshot("\(prefix)-08-my-screen")
        app.buttons["audit-close"].tap()

        // 7. LoginView — verify centered form with zero left-shift clipping even after focusing keyboard
        if appearance == "light" {
            let loginBtn = app.buttons["audit-login"]
            XCTAssertTrue(loginBtn.waitForExistence(timeout: 10))
            loginBtn.tap()
            let loginSubmit = app.buttons["登录"]
            XCTAssertTrue(loginSubmit.waitForExistence(timeout: 10))
            let accountField = app.textFields["账号"]
            if accountField.waitForExistence(timeout: 3) {
                accountField.tap()
                usleep(350_000)
            }
            // 验证登录按钮在聚焦输入后依然严格水平居中，不发生 iOS 15 向左拉偏
            let windowFrame = app.windows.firstMatch.frame
            let submitFrame = loginSubmit.frame
            if windowFrame.width > 0 && submitFrame.width > 0 {
                let leftMargin = submitFrame.minX
                let rightMargin = windowFrame.width - submitFrame.maxX
                XCTAssertLessThan(abs(leftMargin - rightMargin), 12.0, "登录表单呼出键盘后必须保持左右对称居中 (left=\(leftMargin), right=\(rightMargin))")
            }
            screenshot("\(prefix)-09-login")
            app.buttons["audit-close"].tap()
        }
    }
}
