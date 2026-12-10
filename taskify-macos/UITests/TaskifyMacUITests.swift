import AppKit
import AppIntentsTesting
import Security
import XCTest

final class TaskifyMacUITests: XCTestCase {
    private static let fixtureTaskID = "ui-test-deep-link-task"
    private static let fixtureBoardID = "ui-test-board"
    private static let fixtureTaskTitle = "Open this task from a deep link"
    private static let appBundleID = "solife.me.Taskify.Mac.UITests"

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testIsolatedHostOpensFixtureTaskFromInjectedDeepLink() {
        let app = launchInFreshWindow(arguments: [
            "--taskify-ui-test-open-url", Self.fixtureTaskURL.absoluteString,
        ])
        XCTAssertTrue(app.staticTexts["UI Test Board"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts[Self.fixtureTaskTitle].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["TASK DETAILS"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Edit Task…"].exists)
        XCTAssertFalse(app.staticTexts["Welcome to Taskify"].exists)
    }

    @available(macOS 27.0, *)
    func testTerminatedAppIntentsPersistInIsolatedStore() async throws {
        try requireDevelopmentTeam()
        let taskTitle = "Shortcut task \(UUID().uuidString.prefix(6))"
        // The Shortcuts process uses the default isolated store.
        let app = launchInFreshWindow(sessionID: "default")
        XCTAssertTrue(app.staticTexts["UI Test Board"].waitForExistence(timeout: 10))
        app.terminate()
        XCTAssertEqual(app.state, .notRunning)

        let definitions = IntentDefinitions(bundleIdentifier: Self.appBundleID)
        try await definitions.intents["TaskifyAddTaskIntent"]
            .makeIntent(taskTitle: taskTitle)
            .run()
        let reminderTitle = "Reminder task \(UUID().uuidString.filter(\.isLetter).prefix(6))"
        try await definitions.intents["TaskifyRemindMeIntent"]
            .makeIntent(reminder: "remind me to \(reminderTitle) in 30 minutes")
            .run()

        let relaunched = launchInFreshWindow(sessionID: "default", arguments: ["--taskify-ui-test-preserve-store"])
        XCTAssertTrue(relaunched.staticTexts["UI Test Board"].waitForExistence(timeout: 10))
        relaunched.staticTexts["UI Test Board"].click()
        XCTAssertTrue(relaunched.staticTexts[taskTitle].waitForExistence(timeout: 10))
        XCTAssertTrue(relaunched.staticTexts[reminderTitle].waitForExistence(timeout: 10))
    }

    @available(macOS 27.0, *)
    @MainActor
    func testSpotlightTaskOpensAndCompletionRemovesIt() async throws {
        try requireDevelopmentTeam()
        let app = launchInFreshWindow()
        XCTAssertTrue(app.staticTexts["UI Test Board"].waitForExistence(timeout: 10))
        let definitions = IntentDefinitions(bundleIdentifier: Self.appBundleID)
        let entity = definitions.entities["TaskifyShortcutTaskEntity"]
        try await waitForSpotlightTask(entity, present: true)

        app.open(Self.fixtureTaskURL)
        XCTAssertTrue(app.staticTexts["TASK DETAILS"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts[Self.fixtureTaskTitle].exists)

        let complete = app.buttons["complete-task-button"]
        XCTAssertTrue(complete.waitForExistence(timeout: 5))
        complete.click()
        try await waitForSpotlightTask(entity, present: false)
    }

    /// The Mac app has no wallet: the workspace lists no Wallet destination.
    func testWorkspaceHasNoWallet() {
        let app = launchInFreshWindow()
        XCTAssertTrue(app.staticTexts["UI Test Board"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Chat"].exists)
        XCTAssertFalse(app.staticTexts["Wallet"].exists)
    }

    private static var fixtureTaskURL: URL {
        URL(string: "taskify://task?id=\(fixtureTaskID)&board=\(fixtureBoardID)")!
    }

    private func launchInFreshWindow(
        sessionID: String = UUID().uuidString,
        arguments: [String] = [],
        environment: [String: String] = [:]
    ) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--taskify-ui-test-session", sessionID, "-ApplePersistenceIgnoreState", "YES"] + arguments
        app.launchEnvironment = environment
        app.launch()
        if !app.windows.firstMatch.waitForExistence(timeout: 3) {
            app.typeKey("n", modifierFlags: .command)
        }
        return app
    }

    func testBoardAndChatStayOpenWhenResizingSplitView() throws {
        let app = launchInFreshWindow()

        let board = app.staticTexts["UI Test Board"].firstMatch
        XCTAssertTrue(board.waitForExistence(timeout: 10))
        board.click()
        let task = app.staticTexts["Open this task from a deep link"].firstMatch
        XCTAssertTrue(task.waitForExistence(timeout: 5))

        let splitMenu = app.descendants(matching: .any)["split-view-button"].firstMatch
        XCTAssertTrue(splitMenu.waitForExistence(timeout: 5))
        splitMenu.click()
        app.menuItems["Chat"].firstMatch.click()

        let chat = app.descendants(matching: .any)["split-workspace-chat"].firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 5))
        let peer = app.staticTexts["Paste Test Contact"].firstMatch
        XCTAssertTrue(peer.waitForExistence(timeout: 5))
        peer.click()
        let compactBack = app.buttons["Back to conversations"]
        let composer = app.textViews["chat-composer"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        composer.click()
        composer.typeText("Keep this draft while resizing")

        let divider = try XCTUnwrap(app.windows.firstMatch.splitters.allElementsBoundByIndex
            .filter { $0.isHittable && abs($0.frame.midX - chat.frame.minX) < 16 }.first)
        for (delta, compact) in [(-230.0, false), (290.0, true), (-230.0, false)] {
            let center = divider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            center.click(forDuration: 0.1, thenDragTo: center.withOffset(CGVector(dx: delta, dy: 0)))
            XCTAssertEqual(app.state, .runningForeground)
            XCTAssertTrue(chat.exists)
            XCTAssertTrue(task.exists)
            XCTAssertEqual(compactBack.exists, compact, "The divider should cross the compact breakpoint")
            XCTAssertEqual(composer.value as? String, "Keep this draft while resizing")
        }
    }

    func testSidebarSyncStatusOpensQueueInspector() {
        let app = XCUIApplication()
        app.launchArguments = ["--taskify-ui-test-session", UUID().uuidString]
        app.launch()

        let syncStatus = app.buttons["sync-queue-button"]
        XCTAssertTrue(syncStatus.waitForExistence(timeout: 10))
        syncStatus.click()

        XCTAssertTrue(app.staticTexts["Sync queue"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Delivery snapshot"].exists)
        XCTAssertTrue(app.staticTexts["Queued"].exists)
        XCTAssertTrue(app.buttons["Done"].exists)
    }

    func testWeekBoardCentersTodayEveryTimeItOpens() {
        let app = XCUIApplication()
        app.launchArguments = ["--taskify-ui-test-session", UUID().uuidString]
        app.launch()

        let weekBoard = app.staticTexts["UI Test Week"].firstMatch
        XCTAssertTrue(weekBoard.waitForExistence(timeout: 10))
        weekBoard.click()

        assertTodayIsCentered(in: app)

        let listBoard = app.staticTexts["UI Test Board"].firstMatch
        XCTAssertTrue(listBoard.waitForExistence(timeout: 5))
        listBoard.click()
        weekBoard.click()

        assertTodayIsCentered(in: app)
    }

    func testBoardComposerStaysVisibleWithLongTaskList() {
        let app = launchInFreshWindow()

        let board = app.staticTexts["UI Test Board"].firstMatch
        XCTAssertTrue(board.waitForExistence(timeout: 10))
        board.click()

        let composer = app.textFields["board-add-task-ui-test-todo"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        composer.click()
        for index in 0..<12 {
            composer.typeText("Long list task \(index)")
            composer.typeKey(.return, modifierFlags: [])
        }

        XCTAssertTrue(composer.isHittable)
        XCTAssertLessThanOrEqual(
            composer.frame.maxY,
            app.windows.firstMatch.frame.maxY,
            "The board composer should remain inside the visible window"
        )
    }

    private func assertTodayIsCentered(in app: XCUIApplication) {
        let scrollView = app.scrollViews["week-board-scroll"]
        XCTAssertTrue(scrollView.waitForExistence(timeout: 5))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEEE"
        let weekday = formatter.string(from: Date())
        let today = app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@", weekday)
        ).firstMatch
        XCTAssertTrue(today.waitForExistence(timeout: 5))
        XCTAssertEqual(today.frame.midX, scrollView.frame.midX, accuracy: 24)
    }

    func testCreateEditCompleteAndReopenTaskThroughDeepLink() {
        let sessionID = UUID().uuidString
        let initialTitle = "Task \(UUID().uuidString.prefix(6))"
        let editedTitle = "Edited \(initialTitle)"
        let app = launchInFreshWindow(sessionID: sessionID)

        let board = app.staticTexts["UI Test Board"]
        XCTAssertTrue(board.waitForExistence(timeout: 10))
        board.click()

        let newTask = app.buttons["new-task-button"]
        XCTAssertTrue(newTask.waitForExistence(timeout: 5))
        newTask.click()

        let titleField = app.textFields["task-title-field"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 5))
        titleField.click()
        titleField.typeText(initialTitle)
        app.buttons["save-task-button"].click()

        let createdTitle = app.staticTexts[initialTitle].firstMatch
        XCTAssertTrue(createdTitle.waitForExistence(timeout: 5))
        createdTitle.click()

        let editTask = app.buttons["edit-task-button"]
        XCTAssertTrue(editTask.waitForExistence(timeout: 5))
        editTask.click()

        let editField = app.textFields["task-title-field"]
        XCTAssertTrue(editField.waitForExistence(timeout: 5))
        editField.click()
        editField.typeKey("a", modifierFlags: .command)
        editField.typeText(editedTitle)
        app.buttons["save-task-button"].click()

        let editedCard = app.descendants(matching: .any).matching(NSPredicate(
            format: "label == %@ AND identifier MATCHES %@", editedTitle, "[0-9a-fA-F-]{36}"
        )).firstMatch
        XCTAssertTrue(editedCard.waitForExistence(timeout: 5))
        let taskID = editedCard.identifier
        let completeOnBoard = editedCard.buttons["complete-\(taskID)"]
        XCTAssertTrue(completeOnBoard.waitForExistence(timeout: 5))
        completeOnBoard.click()
        XCTAssertTrue(editedCard.waitForNonExistence(timeout: 5))

        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 10))
        let relaunched = launchInFreshWindow(sessionID: sessionID, arguments: [
            "--taskify-ui-test-preserve-store", "--taskify-ui-test-open-url",
            "taskify://task?id=\(taskID)&board=ui-test-board",
        ])

        XCTAssertTrue(relaunched.staticTexts[editedTitle].firstMatch.waitForExistence(timeout: 10))
        let reopenedComplete = relaunched.buttons["complete-task-button"]
        XCTAssertTrue(reopenedComplete.waitForExistence(timeout: 5))
        XCTAssertEqual(reopenedComplete.label, "Mark Incomplete")
    }

    func testStaleEditorCannotOverwriteNewerWindowEdit() throws {
        let app = launchInFreshWindow()

        let board = app.staticTexts["UI Test Board"].firstMatch
        XCTAssertTrue(board.waitForExistence(timeout: 10))
        board.click()
        app.staticTexts[Self.fixtureTaskTitle].firstMatch.click()
        XCTAssertTrue(app.buttons["edit-task-button"].waitForExistence(timeout: 5))
        app.buttons["edit-task-button"].click()

        let staleTitle = "Stale draft \(UUID().uuidString.prefix(6))"
        let staleField = app.textFields["task-title-field"]
        XCTAssertTrue(staleField.waitForExistence(timeout: 5))
        staleField.click()
        staleField.typeKey("a", modifierFlags: .command)
        staleField.typeText(staleTitle)

        let oldWindowCount = app.windows.count
        app.typeKey("n", modifierFlags: .command)
        XCTAssertTrue(app.windows.element(boundBy: oldWindowCount).waitForExistence(timeout: 5))

        let freshWindow = try XCTUnwrap((0..<app.windows.count).lazy.compactMap { index in
            let window = app.windows.element(boundBy: index)
            return window.staticTexts["UI Test Board"].exists
                && !window.textFields["task-title-field"].exists ? window : nil
        }.first)
        freshWindow.click()
        freshWindow.staticTexts["UI Test Board"].firstMatch.click()
        let fixtureTask = freshWindow.staticTexts["Open this task from a deep link"].firstMatch
        XCTAssertTrue(fixtureTask.waitForExistence(timeout: 5))
        fixtureTask.click()
        XCTAssertTrue(freshWindow.buttons["edit-task-button"].waitForExistence(timeout: 5))
        freshWindow.buttons["edit-task-button"].click()

        let freshTitle = "Fresh edit \(UUID().uuidString.prefix(6))"
        let freshField = freshWindow.textFields["task-title-field"]
        XCTAssertTrue(freshField.waitForExistence(timeout: 5))
        freshField.click()
        freshField.typeKey("a", modifierFlags: .command)
        freshField.typeText(freshTitle)
        freshWindow.buttons["save-task-button"].click()
        XCTAssertTrue(freshWindow.staticTexts[freshTitle].firstMatch.waitForExistence(timeout: 5))

        freshWindow.typeKey("w", modifierFlags: .command)
        let staleSave = app.buttons["save-task-button"].firstMatch
        XCTAssertTrue(staleSave.waitForExistence(timeout: 5))
        staleSave.click()

        let conflict = app.staticTexts["task-editor-error"]
        XCTAssertTrue(conflict.waitForExistence(timeout: 5))
        let message = [conflict.label, conflict.value as? String ?? ""].joined(separator: " ")
        XCTAssertTrue(message.contains("This task changed"), "Unexpected editor error: \(message)")
        app.buttons["Cancel"].firstMatch.click()
        XCTAssertTrue(app.staticTexts[freshTitle].firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts[staleTitle].exists)
    }

    func testAccountSwitchClosesEditorsAndResetsEveryWindow() throws {
        let app = launchInFreshWindow()

        let board = app.staticTexts["UI Test Board"].firstMatch
        XCTAssertTrue(board.waitForExistence(timeout: 10))
        board.click()
        app.staticTexts["Open this task from a deep link"].firstMatch.click()
        XCTAssertTrue(app.buttons["edit-task-button"].waitForExistence(timeout: 5))
        app.buttons["edit-task-button"].click()

        let firstDraft = app.textFields["task-title-field"]
        XCTAssertTrue(firstDraft.waitForExistence(timeout: 5))
        firstDraft.click()
        firstDraft.typeKey("a", modifierFlags: .command)
        firstDraft.typeText("First account draft")

        let oldWindowCount = app.windows.count
        app.typeKey("n", modifierFlags: .command)
        XCTAssertTrue(app.windows.element(boundBy: oldWindowCount).waitForExistence(timeout: 5))

        let secondWindow = try XCTUnwrap((0..<app.windows.count).lazy.compactMap { index in
            let window = app.windows.element(boundBy: index)
            return window.staticTexts["UI Test Board"].exists
                && !window.textFields["task-title-field"].exists ? window : nil
        }.first)
        secondWindow.click()
        secondWindow.staticTexts["UI Test Board"].firstMatch.click()
        let fixtureTask = secondWindow.staticTexts["Open this task from a deep link"].firstMatch
        XCTAssertTrue(fixtureTask.waitForExistence(timeout: 5))
        fixtureTask.click()
        XCTAssertTrue(secondWindow.buttons["edit-task-button"].waitForExistence(timeout: 5))
        secondWindow.buttons["edit-task-button"].click()

        let secondDraft = secondWindow.textFields["task-title-field"]
        XCTAssertTrue(secondDraft.waitForExistence(timeout: 5))
        secondDraft.click()
        secondDraft.typeKey("a", modifierFlags: .command)
        secondDraft.typeText("Second account draft")
        XCTAssertEqual(app.textFields.matching(identifier: "task-title-field").count, 2)

        app.typeKey(",", modifierFlags: .command)
        let accountTab = app.buttons["account-settings-tab"]
        XCTAssertTrue(accountTab.waitForExistence(timeout: 5))
        accountTab.click()

        let keyField = app.secureTextFields["account-private-key-field"]
        XCTAssertTrue(keyField.waitForExistence(timeout: 5))
        keyField.click()
        keyField.typeText(String(repeating: "0", count: 63) + "2")
        app.buttons["switch-account-button"].click()

        let confirmSwitch = app.buttons["confirm-switch-account-button"]
        XCTAssertTrue(confirmSwitch.waitForExistence(timeout: 5))
        confirmSwitch.click()

        XCTAssertTrue(confirmSwitch.waitForNonExistence(timeout: 5))
        app.typeKey("w", modifierFlags: .command)

        let todaySummary = NSPredicate(format: "value BEGINSWITH %@", "0 tasks due today")
        let workspaces = app.windows.containing(todaySummary)
        let editors = app.textFields.matching(identifier: "task-title-field")
        let accountSwitched = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            workspaces.count == 2 && editors.count == 0
        }, object: nil)
        let result = XCTWaiter.wait(for: [accountSwitched], timeout: 10)
        XCTAssertEqual(result, .completed, "Today windows: \(workspaces.count), task editors: \(editors.count)")
        XCTAssertFalse(app.staticTexts["TASK DETAILS"].exists)
    }

    func testCommandQPersistsAnImmediateTaskEdit() {
        let sessionID = UUID().uuidString
        let editedTitle = "Quit-safe edit \(UUID().uuidString.prefix(6))"
        let app = launchInFreshWindow(sessionID: sessionID)

        let board = app.staticTexts["UI Test Board"].firstMatch
        XCTAssertTrue(board.waitForExistence(timeout: 10))
        board.click()
        app.staticTexts["Open this task from a deep link"].firstMatch.click()
        XCTAssertTrue(app.buttons["edit-task-button"].waitForExistence(timeout: 5))
        app.buttons["edit-task-button"].click()

        let titleField = app.textFields["task-title-field"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 5))
        titleField.click()
        titleField.typeKey("a", modifierFlags: .command)
        titleField.typeText(editedTitle)
        app.buttons["save-task-button"].click()
        XCTAssertTrue(app.staticTexts[editedTitle].firstMatch.waitForExistence(timeout: 5))

        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 10))

        let relaunched = launchInFreshWindow(sessionID: sessionID, arguments: [
            "--taskify-ui-test-preserve-store", "--taskify-ui-test-open-url", Self.fixtureTaskURL.absoluteString,
        ])

        XCTAssertTrue(relaunched.staticTexts[editedTitle].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(relaunched.staticTexts["TASK DETAILS"].waitForExistence(timeout: 5))
        XCTAssertFalse(relaunched.staticTexts[Self.fixtureTaskTitle].exists)
    }

    func testPendingPublicationSurvivesOfflineRelaunch() {
        let sessionID = UUID().uuidString
        let editedTitle = "Offline edit \(UUID().uuidString.prefix(6))"
        let app = launchInFreshWindow(sessionID: sessionID)

        let board = app.staticTexts["UI Test Board"].firstMatch
        XCTAssertTrue(board.waitForExistence(timeout: 10))
        board.click()
        app.staticTexts["Open this task from a deep link"].firstMatch.click()
        XCTAssertTrue(app.buttons["edit-task-button"].waitForExistence(timeout: 5))
        app.buttons["edit-task-button"].click()

        let titleField = app.textFields["task-title-field"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 5))
        titleField.click()
        titleField.typeKey("a", modifierFlags: .command)
        titleField.typeText(editedTitle)
        app.buttons["save-task-button"].click()

        let queuedCount = queuedTaskCount(in: app)
        XCTAssertGreaterThan(queuedCount, 0)
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 10))

        let relaunched = launchInFreshWindow(sessionID: sessionID, arguments: [
            "--taskify-ui-test-preserve-store", "--taskify-ui-test-open-url", Self.fixtureTaskURL.absoluteString,
        ])

        XCTAssertTrue(relaunched.staticTexts[editedTitle].firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(queuedTaskCount(in: relaunched), queuedCount)
    }

    private func queuedTaskCount(in app: XCUIApplication) -> Int {
        let count = app.buttons["sync-queue-button"]
        let queued = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard count.exists, let value = count.value as? String else { return false }
            return (Int(value) ?? 0) > 0
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [queued], timeout: 10), .completed, app.debugDescription)
        return (count.value as? String).flatMap(Int.init) ?? 0
    }

    func testRawPNGCanBePastedIntoTaskAndChatComposers() {
        let pasteboardFixture = ["TASKIFY_UI_TEST_PNG_PASTEBOARD": Self.onePixelPNG]
        let app = launchInFreshWindow(environment: pasteboardFixture)

        let board = app.staticTexts["UI Test Board"].firstMatch
        XCTAssertTrue(board.waitForExistence(timeout: 10))
        board.click()
        app.buttons["new-task-button"].click()
        XCTAssertTrue(app.textFields["task-title-field"].waitForExistence(timeout: 5))

        let taskPaste = app.buttons["task-attachment-paste-button"]
        assertPasteButtonEnabled(taskPaste, in: app)
        taskPaste.click()
        XCTAssertTrue(
            app.descendants(matching: .any)["attachment-preview-Pasted Image.png"].waitForExistence(timeout: 5),
            app.debugDescription
        )
        app.terminate()

        // Give the chat composer a fresh clipboard fixture and app process.
        let chatApp = launchInFreshWindow(environment: pasteboardFixture)
        let chat = chatApp.staticTexts["Chat"]
        XCTAssertTrue(chat.waitForExistence(timeout: 5))
        chat.click()
        let fixturePeer = chatApp.staticTexts["Paste Test Contact"]
        XCTAssertTrue(fixturePeer.waitForExistence(timeout: 5))
        fixturePeer.click()

        let chatPaste = chatApp.buttons["chat-attachment-paste-button"]
        assertPasteButtonEnabled(chatPaste, in: chatApp)
        chatPaste.click()
        XCTAssertTrue(
            chatApp.descendants(matching: .any)["attachment-preview-Pasted Image.png"].waitForExistence(timeout: 5),
            chatApp.debugDescription
        )
    }

    func testChatComposerPastesCopiedFilesWithoutReplacingDraft() {
        let app = launchInFreshWindow(environment: ["TASKIFY_UI_TEST_FILE_PASTEBOARD": "1"])

        let chat = app.staticTexts["Chat"]
        XCTAssertTrue(chat.waitForExistence(timeout: 10))
        chat.click()
        let fixturePeer = app.staticTexts["Paste Test Contact"]
        XCTAssertTrue(fixturePeer.waitForExistence(timeout: 5))
        fixturePeer.click()

        let composer = app.textViews["chat-composer"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        composer.click()
        composer.typeText("Draft")
        composer.typeKey("v", modifierFlags: .command)

        for filename in ["Copied notes.txt", "Copied data.csv"] {
            XCTAssertTrue(
                app.descendants(matching: .any)["attachment-preview-\(filename)"].waitForExistence(timeout: 5),
                app.debugDescription
            )
        }
        XCTAssertEqual(composer.value as? String, "Draft")

        composer.typeKey("a", modifierFlags: .command)
        composer.typeKey("c", modifierFlags: .command)
        composer.typeKey(.rightArrow, modifierFlags: [])
        composer.typeKey("v", modifierFlags: .command)
        XCTAssertEqual(composer.value as? String, "DraftDraft")
    }

    func testChatComposerShiftReturnStartsANewLineAndReturnSends() {
        let app = launchInFreshWindow()

        let chat = app.staticTexts["Chat"]
        XCTAssertTrue(chat.waitForExistence(timeout: 10))
        chat.click()
        let fixturePeer = app.staticTexts["Paste Test Contact"]
        XCTAssertTrue(fixturePeer.waitForExistence(timeout: 5))
        fixturePeer.click()

        let composer = app.textViews["chat-composer"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        composer.click()
        let firstLine = "Shift Return \(UUID().uuidString.prefix(6))"
        let secondLine = "Second row"
        composer.typeText(firstLine)
        composer.typeKey(.return, modifierFlags: .shift)
        composer.typeText(secondLine)

        XCTAssertEqual(composer.value as? String, "\(firstLine)\n\(secondLine)")
        composer.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(
            app.staticTexts["\(firstLine)\n\(secondLine)"].waitForExistence(timeout: 10),
            "Plain Return should send the multi-line draft"
        )
    }

    func testEncryptedArrivalRendersInOpenThread() {
        let app = launchInFreshWindow(environment: chatArrivalEnvironment(onStartup: false))
        openChatArrivalThread(in: app)
        XCTAssertFalse(chatArrivalBubble(in: app).exists)
        XCTAssertTrue(chatArrivalBubble(in: app).waitForExistence(timeout: 10))
    }

    func testEncryptedArrivalRendersAfterOpeningThreadFromToday() {
        let app = launchInFreshWindow(environment: chatArrivalEnvironment(onStartup: true))
        let today = app.staticTexts["Today"].firstMatch
        XCTAssertTrue(today.waitForExistence(timeout: 5))
        today.click()
        XCTAssertFalse(app.textViews["chat-composer"].exists)
        let chat = app.staticTexts["Chat"].firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 5))
        chat.click()
        XCTAssertTrue(app.staticTexts["Live fixture message 3"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(app.textViews["chat-composer"].exists)
        openChatArrivalThread(in: app)
        XCTAssertTrue(chatArrivalBubble(in: app).waitForExistence(timeout: 5))
    }

    func testEncryptedArrivalRendersAfterColdLaunch() {
        let app = launchInFreshWindow(environment: chatArrivalEnvironment(onStartup: true))
        app.terminate()
        XCTAssertEqual(app.state, .notRunning)
        app.launch()
        openChatArrivalThread(in: app)
        XCTAssertTrue(chatArrivalBubble(in: app).waitForExistence(timeout: 10))
    }

    private func chatArrivalEnvironment(onStartup: Bool) -> [String: String] {
        [
            "TASKIFY_UI_TEST_CHAT_FIXTURE": "1",
            "TASKIFY_UI_TEST_CHAT_COUNT": "100",
            "TASKIFY_UI_TEST_CHAT_ARRIVALS": "1",
            "TASKIFY_UI_TEST_CHAT_ARRIVALS_ON_STARTUP": onStartup ? "1" : "0",
            "TASKIFY_UI_TEST_CHAT_ARRIVAL_DELAY": onStartup ? "0" : "4",
        ]
    }

    private func openChatArrivalThread(in app: XCUIApplication) {
        let contact = app.staticTexts["UI Test Contact"].firstMatch
        if !contact.exists {
            let chat = app.staticTexts["Chat"].firstMatch
            XCTAssertTrue(chat.waitForExistence(timeout: 10))
            chat.click()
        }
        XCTAssertTrue(contact.waitForExistence(timeout: 5))
        contact.click()
        XCTAssertTrue(app.textViews["chat-composer"].waitForExistence(timeout: 5))
    }

    private func chatArrivalBubble(in app: XCUIApplication) -> XCUIElement {
        let timeline = app.scrollViews["mac-chat-timeline"]
        return timeline.staticTexts["Live fixture message 3"].firstMatch
    }

    /// The composer grows to a cap and then scrolls. A regression here once re-entered AppKit's
    /// layout pass on every keystroke, and typing a draft past the cap aborted the window.
    func testChatComposerLongDraftScrollsWithoutCrashing() {
        let app = XCUIApplication()
        app.launchArguments = ["--taskify-ui-test-session", UUID().uuidString]
        app.launch()

        let chat = app.staticTexts["Chat"]
        XCTAssertTrue(chat.waitForExistence(timeout: 10))
        chat.click()
        let fixturePeer = app.staticTexts["Paste Test Contact"]
        XCTAssertTrue(fixturePeer.waitForExistence(timeout: 5))
        fixturePeer.click()

        let composer = app.textViews["chat-composer"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        composer.click()
        let lines = (1...12).map { "Draft line \($0)" }
        for (index, line) in lines.enumerated() {
            composer.typeText(line)
            if index < lines.count - 1 {
                composer.typeKey(.return, modifierFlags: .shift)
            }
        }

        XCTAssertEqual(composer.value as? String, lines.joined(separator: "\n"))
        XCTAssertEqual(app.state, .runningForeground, "A long draft must not abort the window")
        composer.typeText("!")
        XCTAssertEqual(composer.value as? String, lines.joined(separator: "\n") + "!")
    }

    func testChatAttachmentsRenderInThreadWithRecordButton() {
        let app = XCUIApplication()
        app.launchArguments = ["--taskify-ui-test-session", UUID().uuidString]
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_ATTACHMENTS"] = "1"
        app.launch()

        let chat = app.staticTexts["Chat"]
        XCTAssertTrue(chat.waitForExistence(timeout: 10))
        chat.click()
        let fixturePeer = app.staticTexts["Paste Test Contact"]
        XCTAssertTrue(fixturePeer.waitForExistence(timeout: 5))
        fixturePeer.click()

        XCTAssertTrue(
            app.descendants(matching: .any)["3 photos"].waitForExistence(timeout: 10),
            "Consecutive photos should collapse into one stack"
        )
        XCTAssertTrue(app.staticTexts["Trip Itinerary.pdf"].exists, "A file renders as its own row")
        XCTAssertTrue(app.buttons["Save Trip Itinerary.pdf"].exists)
        XCTAssertTrue(app.buttons["Save 3 photos"].exists, "Incoming photos get a save button beside them")
        XCTAssertTrue(app.staticTexts["Audio Message UI Test"].exists)
        XCTAssertTrue(
            app.buttons["chat-audio-record-button"].exists,
            "The empty message field offers the waveform record button"
        )
        let shot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        shot.name = "mac-chat-attachments"
        shot.lifetime = .keepAlways
        add(shot)

        app.descendants(matching: .any)["3 photos"].click()
        XCTAssertTrue(app.staticTexts["3 Photos"].waitForExistence(timeout: 5), "The stack opens every photo")
        let gallery = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        gallery.name = "mac-chat-photo-gallery"
        gallery.lifetime = .keepAlways
        add(gallery)
    }

    func testSentBoardRendersAsACardInChat() {
        let app = XCUIApplication()
        app.launchArguments = ["--taskify-ui-test-session", UUID().uuidString, "-ApplePersistenceIgnoreState", "YES"]
        app.launchEnvironment["TASKIFY_UI_TEST_SENT_BOARD"] = "1"
        app.launch()
        if !app.windows.firstMatch.waitForExistence(timeout: 3) {
            app.typeKey("n", modifierFlags: .command)
        }

        let chat = app.staticTexts["Chat"]
        XCTAssertTrue(chat.waitForExistence(timeout: 10))
        chat.click()
        let contact = app.staticTexts["Paste Test Contact"]
        XCTAssertTrue(contact.waitForExistence(timeout: 5))
        contact.click()

        XCTAssertTrue(app.staticTexts["SHARED BOARD"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Trip planning board"].exists)
        XCTAssertTrue(app.staticTexts["Sent"].exists)
        XCTAssertFalse(app.buttons["Join"].exists)
    }

    private func requireDevelopmentTeam() throws {
        var runner: SecStaticCode?
        let flags = SecCSFlags(rawValue: 0)
        XCTAssertEqual(SecStaticCodeCreateWithPath(Bundle.main.bundleURL as CFURL, flags, &runner), errSecSuccess)
        var signingInfo: CFDictionary?
        XCTAssertEqual(
            SecCodeCopySigningInformation(try XCTUnwrap(runner), SecCSFlags(rawValue: kSecCSSigningInformation), &signingInfo),
            errSecSuccess
        )
        let team = (signingInfo as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
        try XCTSkipUnless(team?.isEmpty == false, "AppIntentsTesting requires the app and test runner to share an Apple development team")
    }

    @available(macOS 27.0, *)
    private func waitForSpotlightTask(_ entity: AppEntityDefinition, present: Bool) async throws {
        let deadline = Date().addingTimeInterval(15)
        repeat {
            let matches = try await entity.spotlightQuery(Self.fixtureTaskTitle)
            if matches.isEmpty == !present { return }
            try await Task.sleep(for: .milliseconds(500))
        } while Date() < deadline
        XCTFail("Expected the fixture task to be \(present ? "present in" : "removed from") Spotlight")
    }

    private func assertPasteButtonEnabled(_ button: XCUIElement, in app: XCUIApplication) {
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            button.exists && button.isEnabled
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 5), .completed, app.debugDescription)
    }

    private static let onePixelPNG =
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
}
