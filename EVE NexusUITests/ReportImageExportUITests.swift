import XCTest

@MainActor
final class ReportImageExportUITests: XCTestCase {
    func testExportRequiresConfirmationThenShowsSuccessAlert() {
        checkExport(language: "en", confirmationTitle: "Confirm export as image", cancel: "Cancel", confirm: "Confirm", savedTitle: "Image saved to Photos.", ok: "OK")
    }

    func testChineseExportConfirmationAndSuccess() {
        checkExport(language: "zh-Hans", confirmationTitle: "确认导出为图片", cancel: "取消", confirm: "确认", savedTitle: "图片已保存到相册。", ok: "OK")
    }

    func testRussianExportConfirmationAndSuccess() {
        checkExport(language: "ru", confirmationTitle: "Экспортировать в изображение?", cancel: "Отмена", confirm: "Подтвердить", savedTitle: "Изображение сохранено в Фото.", ok: "Да")
    }

    private func checkExport(language: String, confirmationTitle: String, cancel: String, confirm: String, savedTitle: String, ok: String) {
        let app = XCUIApplication()
        app.launchEnvironment["EVE_REPORT_EXPORT_UI_TEST"] = "1"
        app.launchArguments += ["-AppleLanguages", "(\(language))", "-AppleLocale", language, "-selectedLanguage", language]
        app.launch()
        let export = app.buttons["report.export"]
        XCTAssertTrue(export.waitForExistence(timeout: 10))
        export.tap()
        let confirmation = app.alerts[confirmationTitle]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        confirmation.buttons[cancel].tap()
        XCTAssertFalse(app.alerts.firstMatch.exists)
        XCTAssertTrue(export.isEnabled)
        for _ in 0..<2 {
            export.tap()
            XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
            XCTAssertFalse(app.alerts[savedTitle].exists)
            confirmation.buttons[confirm].tap()
            let saved = app.alerts[savedTitle]
            XCTAssertTrue(saved.waitForExistence(timeout: 15))
            XCTAssertFalse(app.buttons["report.page.0"].exists)
            saved.buttons[ok].tap()
            XCTAssertFalse(app.alerts.firstMatch.exists)
            XCTAssertTrue(app.staticTexts["Image export test fixture"].exists)
        }
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Image saved after confirmation (\(language))"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
