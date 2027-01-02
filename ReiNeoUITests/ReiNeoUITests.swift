import XCTest

@MainActor
final class ReiNeoUITests: XCTestCase {
    private func launchApp(largeText: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        if largeText {
            app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityM"]
        }
        app.launch()
        return app
    }

    func testMapSearchAndExplicitCoordinatesDoNotRequestLocation() {
        let app = launchApp()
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
        let app = launchApp()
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
        XCTAssertTrue(app.staticTexts["Check that the path is safe to walk."].exists)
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
        let app = launchApp()
        app.openApp("Live Captions")
        XCTAssertTrue(app.navigationBars["Live Captions"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.switches["captions-interim-text"].isEnabled)
        XCTAssertTrue(app.buttons["sound-pickup"].isEnabled)
        XCTAssertFalse(app.buttons["swap-languages"].exists)
        XCTAssertTrue(app.buttons["start-captions"].exists)
        XCTAssertFalse(app.buttons["start-captions"].isEnabled)
    }

    func testScheduleDoesNotPromptForCalendarAccessWithoutGlasses() {
        let app = launchApp()
        app.openSetting("schedule")
        XCTAssertTrue(app.navigationBars["Schedule"].waitForExistence(timeout: 4))
        let sync = app.switches["sync-calendars"]
        XCTAssertTrue(sync.waitForExistence(timeout: 3))
        XCTAssertFalse(sync.isEnabled)
        XCTAssertEqual(sync.value as? String, "0")
        XCTAssertFalse(app.staticTexts["Connect your glasses to read the schedule."].exists)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        XCTAssertFalse(app.buttons["edit-calendars"].exists)
    }

    func testMuseOffersSignInWithoutAConnectionPromptOffline() {
        let app = launchApp()
        app.openApp("Muse")
        XCTAssertTrue(app.navigationBars["Muse"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.staticTexts["Connect your glasses to set up Muse."].exists)
        XCTAssertFalse(app.staticTexts["Waiting for Muse support."].exists)
        XCTAssertTrue(app.buttons["Sign In to RayNeo"].isEnabled)
        XCTAssertEqual(app.secureTextFields.count, 0)
        app.buttons["Sign In to RayNeo"].tap()
        XCTAssertTrue(app.navigationBars["RayNeo Account"].waitForExistence(timeout: 4))
    }

    func testLiveRewindAndAssistantSearchFindDeviceSettingsWithoutSeparateRows() {
        let app = launchApp()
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
        let app = launchApp()
        app.openApp("Conversation Assist")
        XCTAssertTrue(app.navigationBars["Conversation Assist"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Sign In to RayNeo"].isEnabled)
        XCTAssertFalse(app.buttons["start-answers"].isEnabled)
        XCTAssertTrue(app.buttons["answers-language"].isEnabled)
        app.buttons["answers-language"].tap()
        XCTAssertTrue(app.staticTexts["Japanese (Japan)"].waitForExistence(timeout: 3))
    }

    func testLifeLogShowsTheJournalAndSignInOffline() {
        let app = launchApp()
        app.openApp("Life Log")
        XCTAssertTrue(app.navigationBars["Life Log"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["Sign In to RayNeo"].isEnabled)
        XCTAssertTrue(app.staticTexts["No Entries"].waitForExistence(timeout: 3))
    }

    func testRecordingLibraryIsAvailableOfflineWhileCaptureRequiresGlasses() {
        let app = launchApp()
        app.openApp("Voice Memo")
        XCTAssertTrue(app.navigationBars["Voice Memo"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["start-recording"].exists)
        XCTAssertEqual(app.buttons["start-recording"].label, "Start Voice Memo")
        XCTAssertFalse(app.buttons["start-recording"].isEnabled)
        XCTAssertTrue(app.staticTexts["No Voice Memo records"].waitForExistence(timeout: 3))
    }

    func testWriteReadAndDeleteAnOfflineTeleprompterScript() {
        let app = launchApp()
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
        let app = launchApp()
        app.openApp("Translation")
        XCTAssertTrue(app.navigationBars["Translation"].waitForExistence(timeout: 4))
        let swap = app.buttons["swap-languages"]
        XCTAssertTrue(swap.waitForExistence(timeout: 3))
        let source = app.buttons["translation-source"]
        let original = source.value as? String
        XCTAssertNotNil(original)
        swap.tap()
        XCTAssertNotEqual(source.value as? String, original)
        swap.tap()
        XCTAssertEqual(source.value as? String, original)
        XCTAssertTrue(app.switches["translation-interim-text"].isEnabled)
        XCTAssertTrue(app.buttons["sound-pickup"].isEnabled)
        XCTAssertFalse(app.buttons["start-translation"].isEnabled)
        app.reveal(app.buttons["Sign In to RayNeo"])
        XCTAssertFalse(app.buttons["History"].exists)
    }

    func testHistoryWorksWithoutAnAccountOrGlasses() {
        let app = launchApp()
        app.openSetting("history")
        XCTAssertTrue(app.staticTexts["No Conversations"].waitForExistence(timeout: 4))
    }

    func testDeviceManagementIsOnlyInGlassesBeforePairing() {
        let app = launchApp()
        XCTAssertTrue(app.buttons["Find Nearby Glasses"].waitForExistence(timeout: 6))
        app.reveal(app.buttons["storage"])
        XCTAssertTrue(app.buttons["storage"].isEnabled)
        XCTAssertTrue(app.buttons["dashboard"].exists)
        XCTAssertFalse(app.buttons["dashboard"].isEnabled)
        XCTAssertTrue(app.buttons["firmware-update"].exists)
        XCTAssertFalse(app.buttons["firmware-update"].isEnabled)
        let details = app.buttons["connection"]
        app.reveal(details)
        details.tap()
        XCTAssertTrue(app.navigationBars["Connection"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["Reconnect"].exists)
        XCTAssertTrue(app.buttons["Find Nearby Glasses"].isEnabled)
        app.reveal(app.buttons["Connection Activity"])
        XCTAssertFalse(app.buttons["system-status"].exists)
        XCTAssertFalse(app.buttons["hardware-details"].exists)
        XCTAssertFalse(app.buttons["unlink-glasses"].exists)
        app.tabBars.buttons["Settings"].tap()
        XCTAssertTrue(app.buttons["account"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.staticTexts["Connections"].exists)
        XCTAssertFalse(app.buttons["Find Nearby Glasses"].exists)
        for id in ["connection", "dashboard", "firmware-update", "storage", "activity"] {
            XCTAssertFalse(app.buttons[id].exists, id)
        }
        XCTAssertTrue(app.buttons["display"].exists)
        app.reveal(app.buttons["mac-link"])
        XCTAssertFalse(app.buttons["storage"].exists)
        XCTAssertFalse(app.buttons["activity"].exists)
    }

    func testOfflineStorageDoesNotOfferAnUnusableDownloadOrDeleteAction() {
        let app = launchApp()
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
        let app = launchApp()
        let storage = app.buttons["storage"]
        app.reveal(storage)
        storage.tap()
        let row = app.descendants(matching: .any)["size-recordings"]
        XCTAssertTrue(row.waitForExistence(timeout: 4))
        XCTAssertTrue(row.label.contains("Voice Memo"))
        XCTAssertFalse(row.label.contains("Unknown"))
        XCTAssertNotEqual(row.value as? String, "Unknown")
        for category in ["recordings", "history", "scripts", "walks"] {
            XCTAssertFalse(app.buttons["size-" + category].exists)
        }
    }

    func testAnUnconfiguredMacCannotControlGlassesOrReceiveLogs() {
        let app = launchApp()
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
        let app = launchApp(largeText: true)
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
        let app = launchApp()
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
        app.textFields["Email"].tap()
        app.textFields["Email"].typeText("test@example.net")
        XCTAssertFalse(app.buttons["sign-in"].isEnabled)
        app.secureTextFields["Password"].tap()
        app.secureTextFields["Password"].typeText("fixture")
        let offline = app.staticTexts["This build doesn’t include a RayNeo client. Offline features are still available."]
        XCTAssertEqual(app.buttons["sign-in"].isEnabled, !offline.exists)
    }

    func testAppsRemainVisibleAndOnlyGlassesActionsAreDisabledOffline() {
        let app = launchApp()
        app.tabBars.buttons["Apps"].tap()
        XCTAssertTrue(app.navigationBars["Apps"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.staticTexts["Connect your glasses to use live features."].exists)
        XCTAssertFalse(app.staticTexts["Waiting for apps from your glasses."].exists)
        for title in [
            "Translation", "Live Captions", "Conversation Assist", "Voice Memo", "Life Log",
            "Teleprompter", "Navigation", "To-Dos", "Focus", "Muse",
        ] {
            let card = app.buttons["app-open-" + title]
            app.reveal(card)
            XCTAssertTrue(card.isEnabled, title)
            XCTAssertFalse(card.label.contains("On your glasses"), title)
            let action = app.buttons["app-action-" + title]
            if title == "Voice Memo" {
                XCTAssertEqual(action.label, "Start Voice Memo")
                XCTAssertTrue(card.label.contains("Saved on iPhone"))
                XCTAssertFalse(card.label.contains("iPhone & Mac Link"))
            }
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
        let app = launchApp()
        app.tabBars.buttons["Settings"].tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 3))
        search.tap()
        search.typeText("language")
        let display = app.buttons["glasses-language"]
        XCTAssertTrue(display.waitForExistence(timeout: 3))
        XCTAssertFalse(display.isEnabled)
        XCTAssertFalse(app.buttons["translation"].exists)
        XCTAssertFalse(app.buttons["app-open-Translation"].exists)
        XCTAssertFalse(app.buttons["Translation"].exists)
        XCTAssertFalse(app.buttons["account"].exists)
        let voice = app.buttons["voice-language"]
        XCTAssertTrue(voice.isEnabled)
        voice.tap()
        XCTAssertTrue(app.navigationBars["Voice Language"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["voice-ja-JP"].exists)
    }

    func testSettingsSearchFindsNestedControlsAndExcludesDeviceManagement() {
        let app = launchApp()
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
        let app = launchApp(largeText: true)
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
