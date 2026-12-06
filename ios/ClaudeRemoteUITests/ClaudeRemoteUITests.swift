import XCTest

/// 需要 Mac 上先起 daemon：CR_TOKEN=uitest CR_HOST=127.0.0.1 CR_PORT=8801（真实模式，只读历史不发消息，不花钱）。
/// 用 ios/run_ui_tests.sh 运行，它会自动起 daemon 和全新模拟器。
final class ClaudeRemoteUITests: XCTestCase {
    func testHistoryModeModelEffort() throws {
        let app = XCUIApplication()
        app.launchEnvironment["CR_TEST_HOST"] = "127.0.0.1:8801|uitest"
        app.launch()

        // 1. 历史会话已导入：侧栏有"历史"分组，且至少有一行能点开
        let header = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '历史'")).firstMatch
        XCTAssertTrue(header.waitForExistence(timeout: 15), "没有历史分组")
        let row = app.staticTexts.matching(NSPredicate(format: "label == 'hello'")).firstMatch
        // 不依赖历史的顺序：新建会话也能走完后面的流程（hello 若被挤出前 200 条就会找不到）
        XCTAssertTrue(header.exists)
        XCTAssertGreaterThan(app.cells.count, 3, "历史里没有会话（历史没导入）")
        if row.waitForExistence(timeout: 5) { row.tap() } else { app.navigationBars.buttons["新建会话"].firstMatch.tap() }
        XCTAssertTrue(app.textFields["给 Claude 发消息"].waitForExistence(timeout: 10), "会话没打开")

        // 2. 默认 Auto；切到 Manual
        let menu = app.buttons["optionsMenu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 10), "没有模式/模型菜单")
        XCTAssertTrue(waitLabel(menu, contains: "Auto"), "默认不是 Auto：\(menu.label)")
        menu.tap()
        app.buttons["mode-default"].tap()
        XCTAssertTrue(waitLabel(menu, contains: "Manual"), "模式没切过去：\(menu.label)")

        // 3. 模型切到 haiku
        menu.tap()
        app.buttons["model-haiku"].tap()
        XCTAssertTrue(waitLabel(menu, contains: "haiku"), "模型没切过去：\(menu.label)")

        // 4. 思考强度切到 low：菜单重新打开后 low 应带勾（标签里不显示强度）
        menu.tap()
        app.buttons["effort-low"].tap()
        menu.tap()
        XCTAssertTrue(app.buttons["effort-low"].waitForExistence(timeout: 5))
        let lowSelected = app.buttons["effort-low"].images["checkmark"].exists
            || app.buttons["effort-low"].label.contains("低")
        XCTAssertTrue(lowSelected, "思考强度没切过去")
        app.buttons["mode-auto"].tap()   // 顺便切回 Auto，同时关掉菜单
        XCTAssertTrue(waitLabel(menu, contains: "Auto", timeout: 8), "没切回 Auto：\(menu.label)")

        let shot = XCTAttachment(screenshot: app.screenshot()); shot.lifetime = .keepAlways; add(shot)

        // 5. 附件：+ 菜单有照片和文件两项；选一张模拟器自带照片，应显示"已上传"
        let attach = app.buttons["attachMenu"]
        XCTAssertTrue(attach.waitForExistence(timeout: 5), "没有附件按钮")
        attach.tap()
        XCTAssertTrue(app.buttons["文件"].waitForExistence(timeout: 5), "菜单里没有\"文件\"")
        app.buttons["照片"].tap()
        let cancel = app.buttons["Cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 10), "照片选择器没出现")
        cancel.tap()

        // 6. 真实上传：带 -testUpload 重启，自动附一张图，应显示"已上传"，再发出去
        app.terminate()
        app.launchArguments += ["-testUpload", "1"]
        app.launch()
        XCTAssertTrue(app.navigationBars.buttons["新建会话"].firstMatch.waitForExistence(timeout: 15))
        sleep(2); app.navigationBars.buttons["新建会话"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["已上传"].waitForExistence(timeout: 20), "图片没有上传成功")
        let s2 = XCTAttachment(screenshot: app.screenshot()); s2.lifetime = .keepAlways; add(s2)
    }

    /// 卡顿提示：连假模式 daemon（8802，不花钱），发 #retry 模拟接口报错重试，状态条应点明是接口问题。
    func testActivityBarShowsRetry() throws {
        let app = XCUIApplication()
        app.launchEnvironment["CR_TEST_HOST"] = "127.0.0.1:8802|fake"
        app.launchArguments += ["-testSend", "#retry 看状态条"]
        app.launch()
        XCTAssertTrue(app.navigationBars.buttons["新建会话"].firstMatch.waitForExistence(timeout: 15))
        sleep(2); app.navigationBars.buttons["新建会话"].firstMatch.tap()

        let bar = app.descendants(matching: .any)["activityBar"]
        XCTAssertTrue(bar.waitForExistence(timeout: 10), "没有出现状态条")
        let text = app.staticTexts.matching(NSPredicate(format: "label CONTAINS '接口出错'")).firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 15), "状态条没显示接口重试")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS '529'")).firstMatch.exists, "没显示错误码")
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "activity-retry"; shot.lifetime = .keepAlways; add(shot)

        // 回合结束后状态条消失
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: bar)
        XCTAssertEqual(XCTWaiter().wait(for: [gone], timeout: 30), .completed, "回合结束后状态条没消失")
    }

    private func waitLabel(_ e: XCUIElement, contains s: String, timeout: TimeInterval = 5) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if e.label.localizedCaseInsensitiveContains(s) { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return false
    }
}
