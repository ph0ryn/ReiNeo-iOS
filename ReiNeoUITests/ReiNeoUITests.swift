import XCTest

@MainActor
final class ReiNeoUITests: XCTestCase {
    func testMapSearchAndExplicitCoordinatesDoNotRequestLocation() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.openApp("Navigation")
        let add = app.buttons["add-walk"]
        XCTAssertTrue(add.waitForExistence(timeout: 4))
        add.tap()
        let search = app.buttons["search-walk-map"]
        XCTAssertTrue(search.waitForExistence(timeout: 4))
        search.tap()
        let bar = app.navigationBars["Search Map"]
        XCTAssertTrue(bar.waitForExistence(timeout: 3))
        XCTAssertFalse(bar.buttons["Search"].isEnabled)
        bar.buttons["Cancel"].tap()
        app.buttons["add-coordinate"].tap()
        let confirm = app.navigationBars["Add Coordinates"].buttons["Add"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 3))
        XCTAssertFalse(confirm.isEnabled)
        let lat = app.textFields["Latitude"]
        lat.tap()
        lat.typeText("35.681")
        let lon = app.textFields["Longitude"]
        lon.tap()
        lon.typeText("139.765")
        XCTAssertTrue(confirm.wait(for: \.isEnabled, toEqual: true, timeout: 3))
        confirm.tap()
        let next = app.staticTexts["Tap the next turn or your destination."]
        XCTAssertTrue(next.waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["save-walk"].isEnabled)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        let close = app.navigationBars["Draw a Route"].buttons["Cancel"]
        close.tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 3))
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(next.waitForExistence(timeout: 3))
        close.tap()
        alert.buttons["Discard Changes"].tap()
        XCTAssertTrue(add.waitForExistence(timeout: 3))
    }

    func testDrawRenameAndDeleteAWalkWithoutLocationOrGlasses() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.openApp("Navigation")
        let add = app.buttons["add-walk"]
        XCTAssertTrue(add.waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["import-walk"].exists)
        add.tap()
        let field = app.textFields["walk-name"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        let save = app.buttons["save-walk"]
        XCTAssertFalse(save.isEnabled)
        let undo = app.buttons["walk-undo"]
        XCTAssertFalse(undo.isEnabled)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.39, dy: 0.42)).tap()
        XCTAssertTrue(undo.wait(for: \.isEnabled, toEqual: true, timeout: 3))
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.33)).tap()
        XCTAssertTrue(
            app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '2 points'")).firstMatch
                .waitForExistence(timeout: 3))
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.61, dy: 0.45)).tap()
        XCTAssertTrue(
            app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '3 points'")).firstMatch
                .waitForExistence(timeout: 3))
        undo.tap()
        let redo = app.buttons["walk-redo"]
        XCTAssertTrue(redo.wait(for: \.isEnabled, toEqual: true, timeout: 3))
        redo.tap()
        XCTAssertTrue(
            app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '3 points'")).firstMatch
                .waitForExistence(timeout: 3))
        let name = "Path " + String(UUID().uuidString.prefix(6))
        field.tap()
        field.typeText(name)
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: true, timeout: 3))
        save.tap()
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        let start = app.buttons["start-walk"]
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        XCTAssertFalse(start.isEnabled)
        XCTAssertEqual(app.alerts.count, 0)
        app.buttons["walk-actions"].tap()
        app.buttons["Edit Route"].tap()
        XCTAssertTrue(field.waitForExistence(timeout: 4))
        let suffix = " Loop"
        field.tap()
        field.typeText(suffix)
        save.tap()
        XCTAssertTrue(app.navigationBars[name + suffix].waitForExistence(timeout: 5))
        app.buttons["walk-actions"].tap()
        app.buttons["Delete Route"].tap()
        app.alerts.firstMatch.buttons["Delete"].tap()
        XCTAssertTrue(add.waitForExistence(timeout: 4))
        XCTAssertFalse(row.exists)
    }

    func testOfflineCaptionsOfferOneLanguageAndDisplayOptions() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.openApp("Live Captions")
        XCTAssertTrue(app.navigationBars["Live Captions"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.switches.matching(NSPredicate(format: "label BEGINSWITH %@", "Allow")).firstMatch.exists)
        XCTAssertTrue(app.switches["captions-interim-text"].isEnabled)
        XCTAssertTrue(app.buttons["sound-pickup"].exists)
        XCTAssertFalse(app.buttons["swap-languages"].exists)
        XCTAssertTrue(app.buttons["start-captions"].exists)
        XCTAssertFalse(app.buttons["start-captions"].isEnabled)
    }

    func testScheduleDoesNotPromptForCalendarAccessWithoutGlasses() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.openSetting("schedule")
        XCTAssertTrue(app.navigationBars["Schedule"].waitForExistence(timeout: 4))
        let choose = app.buttons["choose-events"]
        XCTAssertTrue(choose.exists)
        XCTAssertFalse(choose.isEnabled)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        XCTAssertFalse(app.buttons["replace-schedule"].exists)
    }

    func testMuseShowsConnectionAndSignInOptionsOffline() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.openApp("Muse")
        XCTAssertTrue(app.navigationBars["Muse"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.switches.firstMatch.exists)
        XCTAssertTrue(app.staticTexts["Connect your glasses to set up Muse."].exists)
        XCTAssertTrue(app.buttons["Sign In to RayNeo"].exists)
        XCTAssertEqual(app.secureTextFields.count, 0)
        app.buttons["Sign In to RayNeo"].tap()
        XCTAssertTrue(app.navigationBars["RayNeo Account"].waitForExistence(timeout: 4))
    }

    func testLiveRewindAndAssistantSearchFindDeviceSettingsWithoutSeparateRows() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.tabBars.buttons["Settings"].tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 3))
        let history = app.buttons["history"]
        XCTAssertTrue(history.waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["live-rewind"].exists)
        XCTAssertFalse(app.buttons["assistant"].exists)
        search.tap()
        search.typeText("Live Rewind")
        XCTAssertTrue(history.wait(for: \.exists, toEqual: false, timeout: 3))
        let crown = app.buttons["motion"]
        XCTAssertTrue(crown.waitForExistence(timeout: 3))
        XCTAssertFalse(crown.isEnabled)
        XCTAssertFalse(app.buttons["live-rewind"].exists)
        let microphone = app.buttons["privacy"]
        XCTAssertFalse(microphone.exists)

        search.buttons.firstMatch.tap()
        search.typeText("AI Assistant")
        XCTAssertTrue(microphone.waitForExistence(timeout: 3))
        XCTAssertTrue(history.wait(for: \.exists, toEqual: false, timeout: 3))
        XCTAssertFalse(microphone.isEnabled)
        XCTAssertTrue(crown.exists)
        XCTAssertTrue(app.buttons["voice-language"].isEnabled)
        XCTAssertFalse(app.buttons["assistant"].exists)

        search.buttons.firstMatch.tap()
        search.typeText("Ask AI")
        XCTAssertTrue(microphone.wait(for: \.exists, toEqual: false, timeout: 3))
        XCTAssertTrue(crown.exists)
    }

    func testConversationAssistOptionsAreAvailableOfflineWithoutStartingAudio() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.openApp("Conversation Assist")
        XCTAssertTrue(app.navigationBars["Conversation Assist"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.switches.firstMatch.exists)
        XCTAssertTrue(app.buttons["Sign In to RayNeo"].exists)
        XCTAssertFalse(app.buttons["start-answers"].isEnabled)
        app.buttons["answers-language"].tap()
        XCTAssertTrue(app.staticTexts["Japanese (Japan)"].waitForExistence(timeout: 3))
    }

    func testLifeLogShowsTheJournalAndSignInOffline() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.openApp("Life Log")
        XCTAssertTrue(app.navigationBars["Life Log"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.switches.firstMatch.exists)
        XCTAssertTrue(app.buttons["Sign In to RayNeo"].exists)
        XCTAssertTrue(app.staticTexts["No Entries"].waitForExistence(timeout: 3))
    }

    func testRecordingLibraryIsAvailableOfflineWhileCaptureRequiresGlasses() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.openApp("Recordings")
        XCTAssertTrue(app.navigationBars["Recordings"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.switches.firstMatch.exists)
        XCTAssertTrue(app.buttons["start-recording"].exists)
        XCTAssertFalse(app.buttons["start-recording"].isEnabled)
        XCTAssertTrue(app.staticTexts["No Recordings"].waitForExistence(timeout: 3))
    }

    func testWriteReadAndDeleteAnOfflineTeleprompterScript() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.openApp("Teleprompter")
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
        app.alerts.firstMatch.buttons["Delete"].tap()
        XCTAssertTrue(add.waitForExistence(timeout: 3))
        XCTAssertFalse(row.exists)
    }

    func testOfflineSpeechChoicesDoNotStartTheMicrophone() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.openApp("Live Translation")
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
        XCTAssertFalse(app.switches.matching(NSPredicate(format: "label BEGINSWITH %@", "Allow")).firstMatch.exists)
        XCTAssertTrue(app.switches["translation-interim-text"].isEnabled)
        XCTAssertFalse(app.buttons["start-translation"].isEnabled)
        app.reveal(app.buttons["Sign In to RayNeo"])
        XCTAssertFalse(app.buttons["History"].exists)
    }

    func testHistoryWorksWithoutAnAccountOrGlasses() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.openSetting("history")
        XCTAssertTrue(app.staticTexts["No Conversations"].waitForExistence(timeout: 4))
    }

    func testDeviceManagementIsOnlyInGlassesBeforePairing() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.buttons["Find Nearby Glasses"].waitForExistence(timeout: 6))
        app.reveal(app.buttons["storage"])
        XCTAssertTrue(app.buttons["storage"].isEnabled)
        XCTAssertTrue(app.buttons["dashboard"].exists)
        XCTAssertFalse(app.buttons["dashboard"].isEnabled)
        let details = app.buttons["connection"]
        app.reveal(details)
        details.tap()
        XCTAssertTrue(app.navigationBars["Connection"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Reconnect"].exists)
        XCTAssertFalse(app.buttons["Reconnect"].isEnabled)
        app.reveal(app.buttons["Connection Activity"])
        XCTAssertFalse(app.buttons["system-status"].exists)
        XCTAssertFalse(app.buttons["hardware-details"].exists)
        XCTAssertFalse(app.buttons["unlink-glasses"].exists)
        app.tabBars.buttons["Settings"].tap()
        XCTAssertTrue(app.buttons["account"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.staticTexts["Connections"].exists)
        XCTAssertFalse(app.buttons["Find Nearby Glasses"].exists)
        for id in ["connection", "dashboard", "storage", "activity"] {
            XCTAssertFalse(app.buttons[id].exists, id)
        }
        XCTAssertTrue(app.buttons["display"].exists)
        app.reveal(app.buttons["mac-link"])
        XCTAssertFalse(app.buttons["storage"].exists)
        XCTAssertFalse(app.buttons["activity"].exists)
    }

    func testOfflineStorageDoesNotOfferAnUnusableDownloadOrDeleteAction() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let storage = app.buttons["storage"]
        app.reveal(storage)
        XCTAssertTrue(storage.waitForExistence(timeout: 4))
        storage.tap()
        let collect = app.buttons["collect-logs"]
        app.reveal(collect)
        XCTAssertTrue(collect.waitForExistence(timeout: 3))
        XCTAssertFalse(collect.isEnabled)
        let delete = app.buttons["Delete All Logs"]
        app.reveal(delete)
        XCTAssertFalse(delete.isEnabled)
    }

    func testStorageShowsLocalLibrarySizesWithoutOpeningApps() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let storage = app.buttons["storage"]
        app.reveal(storage)
        storage.tap()
        let row = app.descendants(matching: .any)["size-recordings"]
        XCTAssertTrue(row.waitForExistence(timeout: 4))
        XCTAssertTrue(row.label.contains("Recordings"))
        XCTAssertFalse(row.label.contains("Unknown"))
        XCTAssertNotEqual(row.value as? String, "Unknown")
        for category in ["recordings", "history", "scripts", "walks"] {
            XCTAssertFalse(app.buttons["size-" + category].exists)
        }
    }

    func testAnUnconfiguredMacCannotControlGlassesOrReceiveLogs() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.tabBars.buttons["Settings"].tap()
        let row = app.buttons["mac-link"]
        app.reveal(row)
        XCTAssertTrue(row.waitForExistence(timeout: 3))
        row.tap()
        XCTAssertTrue(app.buttons["create-mac-pairing"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.switches["mac-control"].exists)
        XCTAssertFalse(app.switches["log-forwarding"].exists)
    }

    func testPairingHelpIsReadableBeforeDiscoveryWithLargeText() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityM"]
        app.launch()
        let help = app.buttons["pairing-help"]
        XCTAssertTrue(help.waitForExistence(timeout: 6))
        app.reveal(help)
        help.tap()
        let bar = app.navigationBars["Pairing Help"]
        XCTAssertTrue(bar.waitForExistence(timeout: 4))
        let crown = NSPredicate(format: "label CONTAINS %@", "right temple")
        app.reveal(app.staticTexts.matching(crown).firstMatch)
        app.reveal(app.staticTexts["Reconnecting"])
        XCTAssertFalse(app.alerts.firstMatch.exists)
        bar.buttons["Close"].tap()
        XCTAssertTrue(app.buttons["Find Nearby Glasses"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.navigationBars["Nearby Glasses"].exists)
    }

    func testGettingStartedAndAccountAccessWithoutHardware() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.buttons["Find Nearby Glasses"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.tabBars.buttons["Launcher"].exists)
        app.tabBars.buttons["Apps"].tap()
        XCTAssertTrue(app.navigationBars["Apps"].waitForExistence(timeout: 3))
        for title in ["App Shortcuts", "Crown Shortcuts", "Customize"] {
            let control = app.navigationBars["Apps"].buttons[title]
            XCTAssertTrue(control.exists, title)
            XCTAssertFalse(control.isEnabled, title)
        }
        app.tabBars.buttons["Settings"].tap()
        XCTAssertFalse(app.staticTexts["Speech"].exists)
        XCTAssertFalse(app.staticTexts["Library"].exists)
        let account = app.buttons["account"]
        XCTAssertTrue(account.waitForExistence(timeout: 3))
        account.tap()
        XCTAssertTrue(app.textFields["Email"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.secureTextFields["Password"].exists)
        let international = NSPredicate(format: "label CONTAINS %@", "international RayNeo account")
        XCTAssertTrue(app.staticTexts.matching(international).firstMatch.exists)
        XCTAssertFalse(app.buttons["sign-in"].isEnabled)
        XCTAssertFalse(app.buttons["Sign in with Apple"].exists)
        XCTAssertFalse(app.buttons["Import Client Configuration"].exists)
    }

    func testAppsRemainVisibleAndOnlyGlassesActionsAreDisabledOffline() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.tabBars.buttons["Apps"].tap()
        XCTAssertTrue(app.navigationBars["Apps"].waitForExistence(timeout: 3))
        for title in [
            "Live Translation", "Live Captions", "Conversation Assist", "Recordings", "Life Log",
            "Teleprompter", "Navigation", "To-Dos", "Focus", "Muse",
        ] {
            let card = app.buttons["app-open-" + title]
            app.reveal(card)
            XCTAssertTrue(card.isEnabled, title)
            let action = app.buttons["app-action-" + title]
            switch title {
            case "Life Log", "Navigation", "Muse":
                XCTAssertFalse(action.exists, title)
            default:
                XCTAssertTrue(action.exists, title)
                XCTAssertFalse(action.isEnabled, title)
            }
        }
        for title in ["AI Assistant", "Live Rewind", "History", "Schedule"] {
            XCTAssertFalse(app.buttons["app-open-" + title].exists, title)
            XCTAssertFalse(app.buttons["app-action-" + title].exists, title)
        }
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    func testSettingsSearchIsLimitedToSettings() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.tabBars.buttons["Settings"].tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 3))
        search.tap()
        search.typeText("language")
        let display = app.buttons["glasses-language"]
        XCTAssertTrue(display.waitForExistence(timeout: 3))
        XCTAssertFalse(display.isEnabled)
        XCTAssertFalse(app.buttons["translation"].exists)
        XCTAssertFalse(app.buttons["app-open-Live Translation"].exists)
        XCTAssertFalse(app.buttons["Live Translation"].exists)
        XCTAssertFalse(app.buttons["account"].exists)
        let voice = app.buttons["voice-language"]
        XCTAssertTrue(voice.isEnabled)
        voice.tap()
        XCTAssertTrue(app.navigationBars["Voice Language"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["voice-ja-JP"].exists)
    }

    func testSettingsSearchFindsNestedControlsAndExcludesDeviceManagement() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.tabBars.buttons["Settings"].tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 3))
        search.tap()
        search.typeText("double tap")
        let crown = app.buttons["motion"]
        XCTAssertTrue(crown.waitForExistence(timeout: 3))
        XCTAssertFalse(crown.isEnabled)
        XCTAssertFalse(app.buttons["translation"].exists)
        for query in ["bluetooth", "dashboard", "storage"] {
            search.buttons.firstMatch.tap()
            search.typeText(query)
            XCTAssertFalse(crown.exists)
            for id in ["connection", "dashboard", "storage", "activity"] {
                XCTAssertFalse(app.buttons[id].exists, query)
            }
        }
        XCTAssertFalse(app.buttons["Find Nearby Glasses"].exists)
        XCTAssertFalse(app.buttons["Search Again"].exists)
    }

    func testVoiceLanguageIsAvailableWithLargeText() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityM"]
        app.launch()
        app.tabBars.buttons["Settings"].tap()
        let voice = app.buttons["voice-language"]
        XCTAssertTrue(voice.waitForExistence(timeout: 3))
        app.reveal(voice)
        voice.tap()
        XCTAssertTrue(app.navigationBars["Voice Language"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["voice-ja-JP"].exists)
    }
}

@MainActor
private extension XCUIApplication {
    func openSetting(_ id: String, file: StaticString = #filePath, line: UInt = #line) {
        tabBars.buttons["Settings"].tap()
        let row = buttons[id]
        reveal(row, file: file, line: line)
        row.tap()
    }

    func openApp(_ title: String, file: StaticString = #filePath, line: UInt = #line) {
        tabBars.buttons["Apps"].tap()
        let card = buttons["app-open-" + title]
        reveal(card, file: file, line: line)
        card.tap()
    }

    func reveal(_ row: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        // One full swipe can carry a row from behind the tab bar to behind Search.
        let upper = coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.36))
        let lower = coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
        for _ in 0..<8 {
            let exists = row.exists
            if exists && row.isHittable { return }
            let above = exists && row.frame.midY < frame.midY
            let start = above ? upper : lower
            let end = above ? lower : upper
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .default, thenHoldForDuration: 0.15)
        }
        XCTAssertTrue(row.isHittable, "The row is unreachable.", file: file, line: line)
    }
}
