import XCTest

@MainActor
final class ReiNeoUITests: XCTestCase {
    func testOfflineCaptionsOfferOneLanguageAndCannotUseTranslationConsent() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.tabBars.buttons["Settings"].tap()
        let captions = app.buttons["captions"]
        XCTAssertTrue(captions.waitForExistence(timeout: 3))
        captions.tap()
        XCTAssertTrue(app.navigationBars["Live Captions"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.switches["allow-captions"].exists)
        XCTAssertTrue(app.switches["captions-interim-text"].isEnabled)
        XCTAssertTrue(app.buttons["sound-pickup"].exists)
        XCTAssertFalse(app.switches["allow-captions"].isEnabled)
        XCTAssertFalse(app.switches["allow-translation"].exists)
        XCTAssertFalse(app.buttons["swap-languages"].exists)
        XCTAssertTrue(app.buttons["start-captions"].exists)
        XCTAssertFalse(app.buttons["start-captions"].isEnabled)
    }

    func testLiveRewindIsSeparateFromLiveMicrophoneAccess() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.tabBars.buttons["Settings"].tap()
        let rewind = app.buttons["live-rewind"]
        if !rewind.isHittable { app.swipeUp() }
        XCTAssertTrue(rewind.waitForExistence(timeout: 3))
        rewind.tap()
        XCTAssertTrue(app.navigationBars["Live Rewind"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.switches["allow-rewind"].exists)
        XCTAssertFalse(app.switches["allow-rewind"].isEnabled)
        XCTAssertTrue(app.buttons["Sign In to RayNeo"].exists)
    }

    func testConversationAssistOptionsAreAvailableOfflineWithoutAuthorizingAudio() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.tabBars.buttons["Settings"].tap()
        let assist = app.buttons["conversation-assist"]
        XCTAssertTrue(assist.waitForExistence(timeout: 3))
        assist.tap()
        XCTAssertTrue(app.navigationBars["Conversation Assist"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.switches["allow-answers"].isEnabled)
        XCTAssertFalse(app.buttons["start-answers"].isEnabled)
        app.buttons["answers-language"].tap()
        XCTAssertTrue(app.staticTexts["Japanese (Japan)"].waitForExistence(timeout: 3))
    }

    func testLifeLogIsReadableOfflineAndCannotArmWithoutAnAccountAndGlasses() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.tabBars.buttons["Settings"].tap()
        let lifeLog = app.buttons["life-log"]
        if !lifeLog.isHittable { app.swipeUp() }
        XCTAssertTrue(lifeLog.waitForExistence(timeout: 3))
        lifeLog.tap()
        XCTAssertTrue(app.navigationBars["Life Log"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.switches["life-log-permission"].exists)
        XCTAssertFalse(app.switches["life-log-permission"].isEnabled)
        XCTAssertTrue(app.staticTexts["No Entries"].waitForExistence(timeout: 3))
    }

    func testRecordingLibraryIsAvailableOfflineWithIndependentConsent() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.tabBars.buttons["Settings"].tap()
        let recordings = app.buttons["recordings"]
        if !recordings.isHittable { app.swipeUp() }
        XCTAssertTrue(recordings.waitForExistence(timeout: 3))
        recordings.tap()
        XCTAssertTrue(app.navigationBars["Recordings"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.switches["allow-recording"].exists)
        XCTAssertFalse(app.switches["allow-recording"].isEnabled)
        XCTAssertTrue(app.buttons["start-recording"].exists)
        XCTAssertFalse(app.buttons["start-recording"].isEnabled)
        XCTAssertTrue(app.staticTexts["No Recordings"].waitForExistence(timeout: 3))
    }

    func testWriteReadAndDeleteAnOfflineTeleprompterScript() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.tabBars.buttons["Settings"].tap()
        let scripts = app.buttons["scripts"]
        if !scripts.isHittable { app.swipeUp() }
        XCTAssertTrue(scripts.waitForExistence(timeout: 3))
        scripts.tap()
        let add = app.buttons["add-script"]
        XCTAssertTrue(add.waitForExistence(timeout: 3))
        add.tap()
        let title = app.textFields["script-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["save-script"].isEnabled)
        let name = "Talk " + String(UUID().uuidString.prefix(6))
        title.tap()
        title.typeText(name)
        let text = app.textViews["script-body"]
        text.tap()
        text.typeText("First line.\nSecond line.")
        app.buttons["save-script"].tap()
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 4))
        row.tap()
        XCTAssertTrue(app.buttons["send-script"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["send-script"].isEnabled)
        app.buttons["script-actions"].tap()
        app.buttons["Delete Script"].tap()
        app.buttons["Delete"].tap()
        XCTAssertTrue(add.waitForExistence(timeout: 3))
        XCTAssertFalse(row.exists)
    }

    func testOfflineSpeechChoicesDoNotStartTheMicrophone() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.tabBars.buttons["Settings"].tap()
        let row = app.buttons["translation"]
        XCTAssertTrue(row.waitForExistence(timeout: 4))
        row.tap()
        XCTAssertTrue(app.navigationBars["Live Translation"].waitForExistence(timeout: 4))
        let swap = app.buttons["swap-languages"]
        XCTAssertTrue(swap.waitForExistence(timeout: 3))
        let source = app.buttons["translation-source"]
        let original = source.value as? String
        XCTAssertNotNil(original)
        swap.tap()
        XCTAssertNotEqual(source.value as? String, original)
        swap.tap()
        XCTAssertEqual(source.value as? String, original)
        XCTAssertTrue(app.switches["allow-translation"].exists)
        XCTAssertTrue(app.switches["translation-interim-text"].isEnabled)
        XCTAssertFalse(app.switches["allow-translation"].isEnabled)
        XCTAssertFalse(app.buttons["start-translation"].isEnabled)
        app.navigationBars.buttons.firstMatch.tap()
        app.buttons["assistant"].tap()
        XCTAssertTrue(app.navigationBars["AI Assistant"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.switches["allow-assistant"].exists)
        XCTAssertFalse(app.switches["allow-assistant"].isEnabled)
        XCTAssertTrue(app.buttons["Sign In to RayNeo"].exists)
    }

    func testHistoryWorksWithoutAnAccountOrGlasses() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.tabBars.buttons["Settings"].tap()
        let row = app.buttons["history"]
        if !row.isHittable { app.swipeUp() }
        XCTAssertTrue(row.waitForExistence(timeout: 4))
        row.tap()
        XCTAssertTrue(app.staticTexts["No Conversations"].waitForExistence(timeout: 4))
    }

    func testOfflineStorageDoesNotOfferAnUnusableDownloadOrDeleteAction() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.tabBars.buttons["Settings"].tap()
        let storage = app.buttons["storage"]
        if !storage.isHittable { app.swipeUp() }
        XCTAssertTrue(storage.waitForExistence(timeout: 4))
        storage.tap()
        XCTAssertTrue(app.buttons["collect-logs"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["collect-logs"].isEnabled)
        XCTAssertFalse(app.buttons["Delete Sent Logs"].isEnabled)
    }

    func testAnUnconfiguredMacCannotControlGlassesOrReceiveLogs() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.tabBars.buttons["Settings"].tap()
        let row = app.buttons["mac-link"]
        if !row.isHittable { app.swipeUp() }
        XCTAssertTrue(row.waitForExistence(timeout: 3))
        row.tap()
        XCTAssertTrue(app.buttons["import-mac"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.switches["mac-control"].exists)
        XCTAssertFalse(app.switches["log-forwarding"].exists)
    }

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
