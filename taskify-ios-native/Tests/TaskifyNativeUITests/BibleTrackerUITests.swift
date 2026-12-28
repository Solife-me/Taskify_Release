import XCTest

/// One-off runtime smoke test for the Bible tracker, plus a couple of the other
/// recently-added Boards/Upcoming features, driven via XCUITest since this
/// environment has no interactive Simulator window to click into by hand.
final class BibleTrackerUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testMarkAllChaptersReadForOneBook() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_FRESH_STORE"] = "1"
        app.launch()

        openSettings(app, group: "Bible")
        let toggle = app.switches["Bible Reading Tracker"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        if toggle.value as? String == "0" { toggle.tap() }

        openTab(app, "Boards")
        let boardPicker = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Week")).firstMatch
        XCTAssertTrue(boardPicker.waitForExistence(timeout: 10))
        boardPicker.tap()
        let bible = app.buttons["Bible"]
        XCTAssertTrue(bible.waitForExistence(timeout: 5))
        bible.tap()

        let genesis = app.buttons["Genesis"]
        XCTAssertTrue(genesis.waitForExistence(timeout: 5))
        let markAll = app.buttons["Mark all as read"]
        XCTAssertFalse(markAll.exists)
        genesis.tap()

        let chapter1 = app.buttons["Chapter 1"]
        let chapter2 = app.buttons["Chapter 2"]
        XCTAssertTrue(chapter1.waitForExistence(timeout: 5))
        if chapter1.value as? String != "Read" { chapter1.tap() }
        XCTAssertTrue(markAll.waitForExistence(timeout: 5))
        markAll.tap()

        XCTAssertTrue(app.buttons["Complete Book"].waitForExistence(timeout: 5))
        XCTAssertFalse(markAll.exists)
        XCTAssertEqual(genesis.value as? String, "50 of 50 chapters read")
        XCTAssertEqual(chapter1.value as? String, "Read")
        XCTAssertEqual(chapter2.value as? String, "Read")

        chapter2.tap()
        XCTAssertTrue(markAll.waitForExistence(timeout: 5))
        XCTAssertEqual(genesis.value as? String, "49 of 50 chapters read")
        genesis.tap()
        XCTAssertEqual(app.buttons["Exodus"].value as? String, "0 of 40 chapters read")
    }

    func testBibleTrackerFlow() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_FRESH_STORE"] = "1"
        app.launch()

        openSettings(app, group: "Bible")

        let toggle = app.switches["Bible Reading Tracker"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        if let value = toggle.value as? String, value == "0" {
            toggle.tap()
        }

        openTab(app, "Boards")

        // Open the board switcher menu (its label is the current board's name).
        let menuButton = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Week")).firstMatch
        XCTAssertTrue(menuButton.waitForExistence(timeout: 10))
        menuButton.tap()

        let bibleMenuItem = app.buttons["Bible"]
        XCTAssertTrue(bibleMenuItem.waitForExistence(timeout: 5))
        bibleMenuItem.tap()

        XCTAssertTrue(app.staticTexts["Bible Reading Tracker"].waitForExistence(timeout: 10))
        attach(app, name: "bible-01-tracker-home")

        // Expand Genesis and mark chapter 1 read, then long-press chapter 2 for the verse editor.
        let genesis = app.buttons["Genesis"]
        XCTAssertTrue(genesis.waitForExistence(timeout: 10))
        genesis.tap()

        let chapter1 = app.buttons["Chapter 1"]
        XCTAssertTrue(chapter1.waitForExistence(timeout: 5))
        chapter1.tap()
        attach(app, name: "bible-02-genesis-chapter1-read")

        let chapter2 = app.buttons["Chapter 2"]
        XCTAssertTrue(chapter2.waitForExistence(timeout: 5))
        chapter2.press(forDuration: 1.5)

        let verseSheetTitle = app.navigationBars["Genesis 2"]
        XCTAssertTrue(verseSheetTitle.waitForExistence(timeout: 5))
        attach(app, name: "bible-03-verse-editor-opened")

        let verse1 = app.buttons["1"]
        XCTAssertTrue(verse1.waitForExistence(timeout: 3))
        verse1.tap()
        app.buttons["6"].tap()
        for verse in 1...6 {
            XCTAssertTrue(app.buttons["\(verse)"].isSelected)
        }
        XCTAssertFalse(app.buttons["7"].isSelected)

        app.buttons["3"].tap()
        XCTAssertFalse(app.buttons["3"].isSelected)
        attach(app, name: "bible-04-verses-selected")

        app.buttons["Done"].tap()
        XCTAssertTrue(chapter2.waitForExistence(timeout: 5))
        XCTAssertEqual(chapter2.value as? String, "5 of 25 verses read")
        attach(app, name: "bible-05-back-to-tracker-partial-chapter")

        // Collapse Genesis, then fully complete Ruth (4 short chapters).
        genesis.tap()

        let ruth = app.buttons["Ruth"]
        XCTAssertTrue(ruth.waitForExistence(timeout: 10))
        ruth.tap()

        for chapter in 1...4 {
            let button = app.buttons["Chapter \(chapter)"]
            XCTAssertTrue(button.waitForExistence(timeout: 5))
            button.tap()
        }
        attach(app, name: "bible-06-ruth-all-chapters-read")

        let completeBookButton = app.buttons["Complete Book"]
        XCTAssertTrue(completeBookButton.waitForExistence(timeout: 5))
        completeBookButton.tap()
        attach(app, name: "bible-07-ruth-completed")

        // Show completed books.
        let showCompletedButton = app.buttons["Show completed tasks"]
        XCTAssertTrue(showCompletedButton.waitForExistence(timeout: 5))
        showCompletedButton.tap()

        XCTAssertTrue(app.staticTexts["Ruth"].waitForExistence(timeout: 5))
        attach(app, name: "bible-08-completed-books-list")

        let restoreButton = app.buttons["Restore"].firstMatch
        XCTAssertTrue(restoreButton.waitForExistence(timeout: 5))
        restoreButton.tap()
        attach(app, name: "bible-09-after-restore")

        // Hide completed again, then reset progress and confirm the archive entry appears.
        let hideCompletedButton = app.buttons["Hide completed tasks"]
        XCTAssertTrue(hideCompletedButton.waitForExistence(timeout: 5))
        hideCompletedButton.tap()

        let resetButton = app.buttons["Reset Progress"]
        XCTAssertTrue(resetButton.waitForExistence(timeout: 5))
        resetButton.tap()

        let confirmReset = app.buttons["Reset & Archive"]
        XCTAssertTrue(confirmReset.waitForExistence(timeout: 5))
        confirmReset.tap()

        XCTAssertTrue(app.staticTexts["ARCHIVE"].waitForExistence(timeout: 5))
        attach(app, name: "bible-10-after-reset-archive")
    }

    func testBoardSortAndUpcomingFilterSmoke() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_FRESH_STORE"] = "1"
        app.launch()

        openTab(app, "Boards")

        // The previously selected board persists across launches; make sure we're on the
        // (non-Bible) Week board, which has a sort button, before proceeding.
        let boardSwitcher = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Week"))
            .firstMatch
        if boardSwitcher.waitForExistence(timeout: 5) {
            // Already on Week.
        } else {
            let anySwitcher = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Bible")).firstMatch
            if anySwitcher.waitForExistence(timeout: 5) {
                anySwitcher.tap()
                let weekMenuItem = app.buttons["Week"]
                if weekMenuItem.waitForExistence(timeout: 5) {
                    weekMenuItem.tap()
                }
            }
        }

        let sortButton = app.buttons["Sort tasks"]
        XCTAssertTrue(sortButton.waitForExistence(timeout: 10))
        sortButton.tap()

        XCTAssertTrue(app.navigationBars["Sort Board"].waitForExistence(timeout: 5))
        attach(app, name: "board-01-sort-sheet")

        let dueDateOption = app.buttons["Due Date"]
        if dueDateOption.waitForExistence(timeout: 3) {
            dueDateOption.tap()
        }
        app.buttons["Done"].tap()

        app.buttons["Upcoming"].tap()
        let upcomingSortButton = app.buttons["Sort and filter upcoming tasks"]
        XCTAssertTrue(upcomingSortButton.waitForExistence(timeout: 10))
        upcomingSortButton.tap()

        XCTAssertTrue(app.navigationBars["Sort & Filter"].waitForExistence(timeout: 5))
        attach(app, name: "upcoming-01-sort-filter-sheet")

        let usHolidaysToggle = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "US Holidays")).firstMatch
        if usHolidaysToggle.waitForExistence(timeout: 3) {
            usHolidaysToggle.tap()
            attach(app, name: "upcoming-02-us-holidays-toggled")
            usHolidaysToggle.tap()
        }

        app.buttons["Done"].tap()
        attach(app, name: "upcoming-03-back-to-list")
    }

    /// Regression test for a reported bug: a drag gesture starting on top of a chapter cell
    /// (as opposed to empty space) must still scroll the surrounding list. Psalms (150 chapters)
    /// is used because its grid overflows the screen, unlike shorter books.
    func testChapterGridScrollsWhenTouchStartsOnAChapter() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_FRESH_STORE"] = "1"
        app.launch()

        openSettings(app, group: "Bible")
        let bibleToggle = app.switches["Bible Reading Tracker"]
        XCTAssertTrue(bibleToggle.waitForExistence(timeout: 10))
        if let value = bibleToggle.value as? String, value == "0" {
            bibleToggle.tap()
        }

        openTab(app, "Boards")

        let bibleMenuButton = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Bible")).firstMatch
        if bibleMenuButton.waitForExistence(timeout: 5) {
            // Already on the Bible board.
        } else {
            let switcher = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Week")).firstMatch
            if switcher.waitForExistence(timeout: 5) {
                switcher.tap()
                let bibleMenuItem = app.buttons["Bible"]
                if bibleMenuItem.waitForExistence(timeout: 5) {
                    bibleMenuItem.tap()
                }
            }
        }

        XCTAssertTrue(app.staticTexts["Bible Reading Tracker"].waitForExistence(timeout: 10))

        let psalmsButton = app.buttons["Psalms"]
        var attempts = 0
        while !psalmsButton.exists, attempts < 20 {
            app.swipeUp()
            attempts += 1
        }
        XCTAssertTrue(psalmsButton.waitForExistence(timeout: 5))
        psalmsButton.tap()

        let chapter1 = app.buttons["Chapter 1"]
        XCTAssertTrue(chapter1.waitForExistence(timeout: 5))
        attach(app, name: "scroll-01-psalms-expanded-top")
        let initialFrame = chapter1.frame

        // Perform the scroll gesture starting *on top of* a chapter cell, matching the reported bug.
        let midChapter = app.buttons["Chapter 20"]
        XCTAssertTrue(midChapter.waitForExistence(timeout: 5))
        midChapter.swipeUp()
        midChapter.swipeUp()

        if chapter1.exists {
            attach(app, name: "scroll-02-after-swiping-on-chapter-cell")
            XCTAssertNotEqual(
                chapter1.frame.minY,
                initialFrame.minY,
                "Scrolling did not move the page when the gesture started on a chapter cell"
            )
        }
        // If chapter1 no longer exists at all, it scrolled off-screen entirely, which is also
        // proof scrolling worked.
    }

    func testFastingRemindersFlow() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_FRESH_STORE"] = "1"
        app.launch()

        openSettings(app, group: "Bible")

        let toggle = app.switches["Fasting Reminders"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        if let value = toggle.value as? String, value == "0" {
            toggle.tap()
        }

        // Switch to "Random days" and max out the per-month count so at least one generated
        // task is guaranteed to land within the current (visible-immediately) week, regardless
        // of which real-world weekday this test happens to run on.
        let randomModeButton = app.buttons["Random days"]
        XCTAssertTrue(randomModeButton.waitForExistence(timeout: 5))
        randomModeButton.tap()

        let incrementButton = app.steppers.firstMatch.buttons.element(boundBy: 1)
        XCTAssertTrue(incrementButton.waitForExistence(timeout: 5))
        for _ in 0..<30 {
            incrementButton.tap()
        }
        attach(app, name: "fasting-01-settings-configured")

        openTab(app, "Boards")

        // Make sure we're on a week board (previous tests may have left a different board selected).
        let weekMenuButton = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Week")).firstMatch
        if !weekMenuButton.waitForExistence(timeout: 5) {
            let anySwitcher = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Bible")).firstMatch
            if anySwitcher.waitForExistence(timeout: 5) {
                anySwitcher.tap()
                let weekMenuItem = app.buttons["Week"]
                if weekMenuItem.waitForExistence(timeout: 5) {
                    weekMenuItem.tap()
                }
            }
        }

        let fastingTask = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Fasting")).firstMatch
        // Generation waits for relay history and the account-sync lookup, which take longer when
        // the relays are slow to answer.
        XCTAssertTrue(fastingTask.waitForExistence(timeout: 30))
        attach(app, name: "fasting-02-task-visible-on-week-board")
    }

    func testScriptureMemoryFlow() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_FRESH_STORE"] = "1"
        app.launch()

        openSettings(app, group: "Bible")

        let bibleToggle = app.switches["Bible Reading Tracker"]
        XCTAssertTrue(bibleToggle.waitForExistence(timeout: 10))
        if let value = bibleToggle.value as? String, value == "0" {
            bibleToggle.tap()
        }

        let scriptureToggle = app.switches["Scripture Memory"]
        XCTAssertTrue(scriptureToggle.waitForExistence(timeout: 10))
        if let value = scriptureToggle.value as? String, value == "0" {
            scriptureToggle.tap()
        }

        // Make sure the target board is "Week" (deterministic regardless of prior test runs).
        let boardPicker = app.buttons["Board"]
        if boardPicker.waitForExistence(timeout: 5) {
            boardPicker.tap()
            let weekOption = app.buttons["Week"]
            if weekOption.waitForExistence(timeout: 3) {
                weekOption.tap()
            }
        }
        attach(app, name: "scripture-01-settings-configured")

        openTab(app, "Boards")

        let bibleMenuButton = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Bible")).firstMatch
        if bibleMenuButton.waitForExistence(timeout: 5) {
            // Already on the Bible board.
        } else {
            let switcher = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Week")).firstMatch
            if switcher.waitForExistence(timeout: 5) {
                switcher.tap()
                let bibleMenuItem = app.buttons["Bible"]
                if bibleMenuItem.waitForExistence(timeout: 5) {
                    bibleMenuItem.tap()
                }
            }
        }
        XCTAssertTrue(app.staticTexts["Bible Reading Tracker"].waitForExistence(timeout: 10))

        let addButton = app.buttons["Add"]
        func scrollToScriptureMemory() {
            var attempts = 0
            while !addButton.isHittable, attempts < 20 {
                app.swipeUp()
                attempts += 1
            }
            XCTAssertTrue(addButton.isHittable)
        }

        func switchBoard(from current: String, to destination: String) {
            let switcher = app.buttons[current]
            XCTAssertTrue(switcher.waitForExistence(timeout: 5))
            switcher.tap()
            let board = app.buttons[destination]
            XCTAssertTrue(board.waitForExistence(timeout: 5))
            board.tap()
        }

        // Scroll down to the Scripture Memory section and add Genesis 1 (entire chapter).
        scrollToScriptureMemory()
        addButton.tap()

        let genesisButton = app.buttons["Genesis"]
        XCTAssertTrue(genesisButton.waitForExistence(timeout: 5))
        genesisButton.tap()

        let chapter1 = app.buttons["1"]
        XCTAssertTrue(chapter1.waitForExistence(timeout: 5))
        chapter1.tap()

        let selectEntireChapter = app.buttons["Select Entire Chapter"]
        XCTAssertTrue(selectEntireChapter.waitForExistence(timeout: 5))
        selectEntireChapter.tap()

        // "Select Entire Chapter" sets explicit start/end verses (1-31 for Genesis 1), so the
        // reference is formatted as a verse range, not the bare "Genesis 1".
        let addGenesis1 = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Add Genesis 1")).firstMatch
        XCTAssertTrue(addGenesis1.waitForExistence(timeout: 5))
        addGenesis1.tap()

        let addedEntry = app.buttons["scripture-memory-entry-Genesis 1:1-31"]
        XCTAssertTrue(addedEntry.waitForExistence(timeout: 10))
        attach(app, name: "scripture-02-entry-added")

        let reviewTask = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Review Genesis 1")).firstMatch
        let reviewText = app.staticTexts["scripture-review-verse-text"]
        switchBoard(from: "Bible", to: "Week")
        XCTAssertTrue(reviewTask.waitForExistence(timeout: 10))
        reviewTask.tap()
        XCTAssertTrue(app.navigationBars["Edit Task"].waitForExistence(timeout: 5))
        XCTAssertFalse(reviewText.exists)
        app.buttons["Cancel"].tap()
        switchBoard(from: "Week", to: "Bible")
        scrollToScriptureMemory()

        let passage = "First line of the passage.\nSecond line of the passage."
        addedEntry.tap()
        let verseEditor = app.textViews["scripture-verse-editor"]
        XCTAssertTrue(verseEditor.waitForExistence(timeout: 5))
        verseEditor.tap()
        verseEditor.typeText(passage)
        app.buttons["Save"].tap()
        XCTAssertTrue(addedEntry.waitForExistence(timeout: 5))
        addedEntry.tap()
        XCTAssertTrue(verseEditor.waitForExistence(timeout: 5))
        XCTAssertEqual(verseEditor.value as? String, passage)
        app.buttons["Cancel"].tap()

        switchBoard(from: "Bible", to: "Week")
        XCTAssertTrue(reviewTask.waitForExistence(timeout: 10))
        attach(app, name: "scripture-03-review-task-on-week-board")
        XCTAssertFalse(app.staticTexts[passage].exists)
        reviewTask.tap()
        XCTAssertTrue(reviewText.waitForExistence(timeout: 5))
        XCTAssertEqual(reviewText.label, passage)
    }

    func testAppRelayEditsSurviveRelaunchAndDoNotChangeBoardRelays() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_FRESH_STORE"] = "1"
        app.launchEnvironment["TASKIFY_UI_TEST_ACCOUNT_SYNC"] = "1"
        app.launch()

        openSettings(app, group: "Nostr & Sync")

        XCTAssertTrue(app.buttons["Copy private key (nsec)"].exists)
        let copyNpub = app.buttons["Copy public key (npub)"]
        XCTAssertTrue(copyNpub.exists)
        XCTAssertTrue(app.buttons["taskify-icloud-key-backup"].exists)
        copyNpub.tap()
        XCTAssertEqual(copyNpub.value as? String, "Copied")
        XCTAssertFalse(app.buttons["Inspect sync queue"].exists)
        XCTAssertFalse(app.secureTextFields["Import nsec or 64-character secret"].exists)

        let relaySettings = app.buttons.matching(
            NSPredicate(format: "identifier == %@ OR label BEGINSWITH %@", "taskify-app-relays", "App relays")
        ).firstMatch
        let relayField = app.textFields["app-relay-input"]
        XCTAssertFalse(relayField.exists)
        for _ in 0..<5 where !relaySettings.isHittable { app.swipeUp() }
        XCTAssertTrue(relaySettings.isHittable)
        relaySettings.tap()

        var scrolls = 0
        while !relayField.isHittable, scrolls < 12 {
            app.swipeUp()
            scrolls += 1
        }
        XCTAssertTrue(relayField.waitForExistence(timeout: 5), "App relays should be editable")
        attach(app, name: "apprelays-01-list")

        let removeDamus = app.buttons["remove-app-relay-relay.damus.io"]
        XCTAssertTrue(removeDamus.waitForExistence(timeout: 5))
        removeDamus.tap()
        XCTAssertTrue(
            app.staticTexts.matching(
                NSPredicate(format: "label CONTAINS[c] %@", "App relays updated")
            ).firstMatch.waitForExistence(timeout: 5)
        )
        XCTAssertFalse(
            app.buttons["remove-app-relay-relay.damus.io"].exists,
            "A removed app relay should leave the list"
        )
        attach(app, name: "apprelays-02-removed")

        relayField.tap()
        relayField.typeText("wss://relay.example.com")
        app.buttons["Add"].firstMatch.tap()
        XCTAssertTrue(
            app.buttons["remove-app-relay-relay.example.com"].waitForExistence(timeout: 5),
            "An added app relay should appear in the list"
        )

        let inboxSettings = app.buttons["taskify-inbox-relays"]
        XCTAssertTrue(inboxSettings.isHittable)
        inboxSettings.tap()
        XCTAssertTrue(app.textFields["inbox-relay-input"].waitForExistence(timeout: 5))

        let blossom = app.buttons["Manage Blossom storage"]
        for _ in 0..<6 where !blossom.isHittable { app.swipeUp() }
        XCTAssertTrue(blossom.isHittable)
        XCTAssertFalse(app.buttons["Add server"].exists)

        let mediaSettings = app.buttons["taskify-media-servers"]
        XCTAssertTrue(mediaSettings.isHittable)
        mediaSettings.tap()
        XCTAssertTrue(app.buttons["Add server"].waitForExistence(timeout: 5))
        app.buttons["Add server"].tap()
        let mediaURLField = app.textFields["media-server-input"]
        XCTAssertTrue(mediaURLField.waitForExistence(timeout: 5))
        let customMediaHost = "media-\(UUID().uuidString.prefix(6).lowercased()).example"
        mediaURLField.tap()
        mediaURLField.typeText("https://\(customMediaHost)")
        app.buttons["media-server-submit"].tap()
        let customServer = app.buttons.matching(
            NSPredicate(format: "label CONTAINS[c] %@", customMediaHost)
        ).firstMatch
        XCTAssertTrue(customServer.waitForExistence(timeout: 5))
        customServer.tap()
        XCTAssertTrue(app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS[c] %@", customMediaHost)
        ).firstMatch.waitForExistence(timeout: 5))

        let developerSettings = app.buttons["Developer settings"]
        for _ in 0..<6 where !developerSettings.isHittable { app.swipeUp() }
        XCTAssertTrue(developerSettings.isHittable)
        XCTAssertLessThan(app.staticTexts["Apple Watch"].frame.minY, developerSettings.frame.minY)
        developerSettings.tap()

        let inspectQueue = app.buttons["Inspect sync queue"]
        for _ in 0..<8 where !inspectQueue.isHittable { app.swipeUp() }
        XCTAssertTrue(inspectQueue.isHittable)
        inspectQueue.tap()
        let queue = app.navigationBars["Sync queue"]
        XCTAssertTrue(queue.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Account backup"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["wss://relay.example.com"].firstMatch.exists)
        queue.buttons["Done"].tap()

        // The edits above must not have touched any board's own relay list. Boards is its own
        // Settings group, above Nostr & Sync.
        let boardsHeader = app.buttons.matching(NSPredicate(format: "label == %@ AND value IN {'Collapsed', 'Expanded'}", "Boards")).firstMatch
        while !boardsHeader.isHittable, scrolls < 24 {
            app.swipeDown()
            scrolls += 1
        }
        if (boardsHeader.value as? String) == "Collapsed" { boardsHeader.tap() }
        while app.buttons["Manage Week"].exists == false, scrolls < 30 {
            app.swipeUp()
            scrolls += 1
        }
        let manageWeek = app.buttons["Manage Week"]
        XCTAssertTrue(manageWeek.waitForExistence(timeout: 10))
        manageWeek.tap()

        // Assert against the board card's own remove buttons. Those are labelled with the full
        // relay URL, where the app relay rows above are labelled with just the host, so these
        // queries cannot accidentally match the app relay list behind the sheet.
        XCTAssertTrue(
            app.buttons["Remove wss://relay.damus.io"].waitForExistence(timeout: 10),
            "Removing an app relay must not remove it from an existing board"
        )
        XCTAssertFalse(
            app.buttons["Remove wss://relay.example.com"].exists,
            "Adding an app relay must not add it to an existing board"
        )
        attach(app, name: "apprelays-03-board-relays-unchanged")

        app.terminate()
        app.launchEnvironment.removeValue(forKey: "TASKIFY_UI_TEST_FRESH_STORE")
        app.launch()
        openSettings(app, group: "Nostr & Sync")
        app.swipeUp()
        XCTAssertTrue(relaySettings.waitForExistence(timeout: 5))
        relaySettings.tap()
        for _ in 0..<12 where !relayField.exists { app.swipeUp() }
        XCTAssertTrue(relayField.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["remove-app-relay-relay.example.com"].exists)
        XCTAssertFalse(app.buttons["remove-app-relay-relay.damus.io"].exists)
    }

    func testReorderBoards() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_FRESH_STORE"] = "1"
        app.launch()

        openSettings(app, group: "Boards")

        // Create a second board so there's something to reorder against "Week".
        let boardNameField = app.textFields["Board name"]
        XCTAssertTrue(boardNameField.waitForExistence(timeout: 10))
        boardNameField.tap()
        boardNameField.typeText("Reorder Test List")

        let listsSegment = app.buttons["Lists"]
        XCTAssertTrue(listsSegment.waitForExistence(timeout: 5))
        listsSegment.tap()

        let createButton = app.buttons["Create list board"]
        XCTAssertTrue(createButton.waitForExistence(timeout: 5))
        createButton.tap()

        let weekHandle = app.descendants(matching: .any)["Reorder Week"]
        let listHandle = app.descendants(matching: .any)["Reorder Reorder Test List"]
        XCTAssertTrue(weekHandle.waitForExistence(timeout: 10))
        XCTAssertTrue(listHandle.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(listHandle.frame.midY, weekHandle.frame.midY)

        listHandle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.6, thenDragTo: app.buttons["Manage Week"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)))
        XCTAssertTrue(listHandle.waitForExistence(timeout: 5))
        XCTAssertLessThan(listHandle.frame.midY, weekHandle.frame.midY)

        app.terminate()
        app.launchEnvironment.removeValue(forKey: "TASKIFY_UI_TEST_FRESH_STORE")
        app.launch()
        openSettings(app, group: "Boards")
        XCTAssertTrue(listHandle.waitForExistence(timeout: 10))
        XCTAssertLessThan(listHandle.frame.midY, weekHandle.frame.midY)

        openTab(app, "Boards")
        let switcher = app.buttons["Reorder Test List"]
        XCTAssertTrue(switcher.waitForExistence(timeout: 10))
        switcher.tap()
        let listOption = app.buttons["Reorder Test List"].firstMatch
        let weekOption = app.buttons["Week"]
        XCTAssertTrue(weekOption.waitForExistence(timeout: 5))
        XCTAssertLessThan(listOption.frame.midY, weekOption.frame.midY)
    }

    func testArchivedBoardsStartCollapsedAndCanBeRestored() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_FRESH_STORE"] = "1"
        app.launch()
        openSettings(app, group: "Boards")

        let nameField = app.textFields["Board name"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 10))
        nameField.tap()
        nameField.typeText("Archive Test Board")
        app.buttons["Create weekly board"].tap()

        let manageBoard = app.buttons["Manage Archive Test Board"]
        XCTAssertTrue(manageBoard.waitForExistence(timeout: 5))
        manageBoard.tap()
        let archive = app.buttons["Archive board"]
        for _ in 0..<6 where !archive.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(archive.isHittable)
        archive.tap()
        XCTAssertTrue(archive.waitForNonExistence(timeout: 5))
        XCTAssertFalse(manageBoard.exists, "Archived rows should start hidden")

        let archived = app.buttons["Archived"]
        XCTAssertTrue(archived.waitForExistence(timeout: 5))
        archived.tap()
        XCTAssertTrue(manageBoard.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Restore"].exists)

        archived.tap()
        XCTAssertTrue(manageBoard.waitForNonExistence(timeout: 5))

        archived.tap()
        app.buttons["Restore"].tap()
        XCTAssertTrue(archived.waitForNonExistence(timeout: 5))
        XCTAssertTrue(manageBoard.waitForExistence(timeout: 5), "Restoring should return the board to the active list")
    }

    /// Assumes a fresh app install so the Week board's "today" column has exactly one task.
    func testTaskStreakBadge() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_FRESH_STORE"] = "1"
        app.launch()

        openTab(app, "Boards")

        let quickAddField = app.textFields["New Task"]
        XCTAssertTrue(quickAddField.waitForExistence(timeout: 10))
        quickAddField.tap()
        quickAddField.typeText("Streak Test")
        // Typed as a separate step from submission to avoid a race that can drop the final
        // keystroke when a newline is appended directly to typeText's string.
        quickAddField.typeText("\n")

        let editButton = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Edit Streak")).firstMatch
        XCTAssertTrue(editButton.waitForExistence(timeout: 10))
        editButton.tap()

        // The task editor opens as a sheet; set it to repeat daily. The Picker's accessibility
        // label concatenates the current value (e.g. "Repeat, Never"), not just "Repeat".
        let repeatRow = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Repeat")).firstMatch
        XCTAssertTrue(repeatRow.waitForExistence(timeout: 10))
        repeatRow.tap()

        let dailyOption = app.buttons["Daily"]
        XCTAssertTrue(dailyOption.waitForExistence(timeout: 5))
        dailyOption.tap()

        app.buttons["Save"].tap()
        attach(app, name: "streak-01-daily-task-saved")

        // Complete it once; a "1" streak badge should appear. Completed tasks are hidden from
        // the board by default, so reveal them first via the "Show completed" header toggle.
        let completeButton = app.buttons["Complete task"].firstMatch
        XCTAssertTrue(completeButton.waitForExistence(timeout: 10))
        completeButton.tap()

        let showCompletedButton = app.buttons["Show completed tasks"]
        XCTAssertTrue(showCompletedButton.waitForExistence(timeout: 5))
        showCompletedButton.tap()

        let streakBadgeAfterOne = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS[c] %@", "completion streak"))
            .firstMatch
        XCTAssertTrue(streakBadgeAfterOne.waitForExistence(timeout: 10))
        XCTAssertTrue(streakBadgeAfterOne.label.contains("1"))
        attach(app, name: "streak-02-badge-after-first-completion")

        // Un-completing should decrement the streak back to 0 and hide the badge.
        let uncompleteButton = app.buttons["Mark incomplete"].firstMatch
        XCTAssertTrue(uncompleteButton.waitForExistence(timeout: 10))
        uncompleteButton.tap()

        let streakBadgeAfterUndo = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS[c] %@", "completion streak"))
            .firstMatch
        let disappeared = !streakBadgeAfterUndo.waitForExistence(timeout: 5)
        XCTAssertTrue(disappeared, "Streak badge should disappear once the streak drops back to 0")
        attach(app, name: "streak-03-badge-hidden-after-undo")
    }

    /// The tab bar's button, not a Settings group header of the same name.
    private func openTab(_ app: XCUIApplication, _ name: String) {
        app.buttons.matching(NSPredicate(format: "label == %@ AND NOT (value IN {'Collapsed', 'Expanded'})", name)).firstMatch.tap()
    }

    /// Settings opens with its groups collapsed; expands `group` so its controls exist.
    private func openSettings(_ app: XCUIApplication, group: String) {
        openTab(app, "Settings")
        let header = app.buttons.matching(NSPredicate(format: "label == %@ AND (value == 'Collapsed' OR value == 'Expanded')", group)).firstMatch
        XCTAssertTrue(header.waitForExistence(timeout: 10), "Settings group \(group)")
        if (header.value as? String) == "Collapsed" { header.tap() }
    }

    private func attach(_ app: XCUIApplication, name: String) {
        let screenshot = app.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)

        let data = screenshot.pngRepresentation
        let path = "/tmp/taskify_screens/\(name).png"
        try? data.write(to: URL(fileURLWithPath: path))
    }
}

extension BibleTrackerUITests {
    func testUpcomingFromBibleAndWatchSettings() {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_FRESH_STORE"] = "1"
        app.launchArguments += ["-taskify.upcoming.view", "details"]
        app.launch()
        openSettings(app, group: "Apple Watch")
        XCTAssertTrue(app.buttons["Enable Watch sync"].firstMatch.waitForExistence(timeout: 5))
        openSettings(app, group: "Bible")
        let toggle = app.switches["Bible Reading Tracker"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        if toggle.value as? String == "0" { toggle.tap() }
        openTab(app, "Boards")
        app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Week'")).firstMatch.tap()
        app.buttons["Bible"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Genesis"].waitForExistence(timeout: 5))
        openTab(app, "Upcoming")
        app.buttons["Add task"].firstMatch.tap()
        let title = app.textFields["Title"].firstMatch
        title.tap()
        title.typeText("AuditTask")
        app.buttons["Add"].firstMatch.tap()
        let created = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Edit AuditTask'")).firstMatch
        XCTAssertTrue(created.waitForExistence(timeout: 5))
    }

    func testUpcomingMonthAndAddUseSelectedDay() {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_BOARD_FIXTURE"] = "1"
        app.launchEnvironment["TASKIFY_INITIAL_TAB"] = "upcoming"
        app.launch()
        let calendar = app.buttons["Show calendar view"].firstMatch
        if calendar.waitForExistence(timeout: 3) { calendar.tap() }
        let nextMonth = app.buttons["Next month"].firstMatch
        XCTAssertTrue(nextMonth.waitForExistence(timeout: 5))
        app.buttons["Today"].firstMatch.tap()
        nextMonth.tap()
        let cal = Calendar.current
        let next = cal.date(byAdding: .month, value: 1, to: Date())!
        let label = next.formatted(.dateTime.weekday(.wide).month(.wide).day().year())
        let selected = app.buttons[label].firstMatch
        XCTAssertTrue(selected.waitForExistence(timeout: 5))
        XCTAssertTrue(selected.isSelected)
        app.buttons["Add task"].firstMatch.tap()
        let title = app.textFields["Title"].firstMatch
        title.tap()
        title.typeText("Selected day")
        app.buttons["Add"].firstMatch.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Edit Selected day'"))
            .firstMatch.waitForExistence(timeout: 5))
        app.buttons["Show list view"].firstMatch.tap()
    }
}
