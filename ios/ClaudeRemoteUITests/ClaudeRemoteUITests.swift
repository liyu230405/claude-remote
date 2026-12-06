import XCTest

/// 需要 Mac 上先起 daemon：CR_TOKEN=uitest CR_HOST=127.0.0.1 CR_PORT=8801（真实模式，只读历史不发消息，不花钱）。
final class ClaudeRemoteUITests: XCTestCase {
    func testHistoryModeModelEffort() throws {
        let app = XCUIApplication()
        app.launchEnvironment["CR_TEST_HOST"] = "127.0.0.1:8801|uitest"
        app.launch()

        // 1. 历史会话已导入：标题里的数字 > 0，且能点开一条
        let header = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '这台机器的历史会话'")).firstMatch
        XCTAssertTrue(header.waitForExistence(timeout: 15), "没有历史会话标题")
        XCTAssertFalse(header.label.contains("（0）"), "历史会话为 0：\(header.label)")
        // 点历史里的一条会话（hello 是之前 Mac 上测试留下的短会话）
        let row = app.staticTexts.matching(NSPredicate(format: "label == 'hello'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5), "找不到历史会话行")
        row.tap()
        // 历史内容加载出来
        let loaded = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'hello'")).count > 1
        XCTAssertTrue(loaded || app.textFields.firstMatch.waitForExistence(timeout: 10), "历史内容没加载")

        // 2. 模式：切到 Manual，菜单标签应变成 Manual
        let modeMenu = app.buttons["modeMenu"]
        XCTAssertTrue(modeMenu.waitForExistence(timeout: 10), "没有模式菜单")
        XCTAssertTrue(modeMenu.label.contains("Auto"), "默认不是 Auto：\(modeMenu.label)")
        modeMenu.tap()
        app.buttons["mode-default"].tap()
        XCTAssertTrue(waitLabel(modeMenu, contains: "Manual"), "模式没切过去：\(modeMenu.label)")

        // 3. 模型和 effort
        let modelMenu = app.buttons["modelMenu"]
        modelMenu.tap()
        app.buttons["model-haiku"].tap()
        XCTAssertTrue(waitLabel(modelMenu, contains: "haiku"), "模型没切过去：\(modelMenu.label)")
        modelMenu.tap()
        app.buttons["effort-low"].tap()
        XCTAssertTrue(waitLabel(modelMenu, contains: "low"), "effort 没切过去：\(modelMenu.label)")

        // 4. 切回 Auto
        modeMenu.tap()
        app.buttons["mode-auto"].tap()
        XCTAssertTrue(waitLabel(modeMenu, contains: "Auto", timeout: 8), "没切回 Auto：\(modeMenu.label)")
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.lifetime = .keepAlways; add(shot)
    }

    private func waitLabel(_ e: XCUIElement, contains s: String, timeout: TimeInterval = 5) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if e.label.contains(s) { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return false
    }
}
