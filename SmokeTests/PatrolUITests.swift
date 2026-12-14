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
        XCTAssertTrue(app.staticTexts["核心功能"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["视频监控"].exists)
        XCTAssertFalse(app.buttons["版本信息"].exists)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "当前版本")).firstMatch.exists)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "04-about"
        shot.lifetime = .keepAlways
        add(shot)
        app.buttons["返回"].tap()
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
        app.buttons["temporaryTab"].tap()
        XCTAssertTrue(app.buttons["shift-temp"].exists)
        XCTAssertFalse(daily.exists)
        app.buttons["dailyTab"].tap()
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
}
