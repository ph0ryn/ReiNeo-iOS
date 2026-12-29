import XCTest

@MainActor
final class ReiNeoUITests: XCTestCase {
    func testGettingStartedAndAccountAccessWithoutHardware() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.buttons["Find Nearby Glasses"].waitForExistence(timeout: 8))
        app.tabBars.buttons["Launcher"].tap()
        XCTAssertTrue(app.staticTexts["Connect Your Glasses"].waitForExistence(timeout: 3))
        app.tabBars.buttons["Settings"].tap()
        let account = app.buttons["account"]
        XCTAssertTrue(account.waitForExistence(timeout: 3))
        account.tap()
        XCTAssertTrue(app.textFields["Email"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.secureTextFields["Password"].exists)
        XCTAssertFalse(app.buttons["sign-in"].isEnabled)
        XCTAssertFalse(app.buttons["Sign in with Apple"].exists)
    }

    func testVoiceLanguageIsAvailableWithLargeText() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityM"]
        app.launch()
        app.tabBars.buttons["Settings"].tap()
        let voice = app.buttons["voice-language"]
        XCTAssertTrue(voice.waitForExistence(timeout: 3))
        if !voice.isHittable { app.swipeUp() }
        voice.tap()
        XCTAssertTrue(app.navigationBars["Voice Language"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["voice-ja-JP"].exists)
    }
}
