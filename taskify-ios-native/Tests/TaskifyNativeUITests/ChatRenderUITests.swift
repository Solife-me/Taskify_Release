import XCTest

/// An open conversation follows only chat state: task changes must not rebuild its timeline.
final class ChatRenderUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testTaskChangesDoNotRebuildAnOpenConversation() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_FIXTURE"] = "1"
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_PERF_PROBE"] = "1"
        app.launch()
        app.buttons["Chat"].firstMatch.tap()
        let contact = app.staticTexts["UI Test Contact"].firstMatch
        XCTAssertTrue(contact.waitForExistence(timeout: 10))
        contact.tap()

        let probe = app.staticTexts["perf-probe"]
        XCTAssertTrue(probe.waitForExistence(timeout: 30))
        print("[chat render] \(probe.label)")
        let rebuilds = probe.label.split(separator: " ").first
            .flatMap { Int($0.replacingOccurrences(of: "tasks=", with: "")) } ?? -1
        XCTAssertEqual(rebuilds, 0, "20 task writes rebuilt the open conversation \(rebuilds) times")
    }
}

extension ChatRenderUITests {
    func testLongMessageExpandsAndCollapsesInline() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_INITIAL_TAB"] = "chat"
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_FIXTURE"] = "1"
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_VARIABLE_HEIGHTS"] = "1"
        // Message 42 has twelve formatted paragraphs followed by one short message.
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_COUNT"] = "43"
        app.launch()
        openReceiveTestThread(in: app)

        let newest = app.staticTexts["Newest fixture message"].firstMatch
        XCTAssertTrue(newest.wait(for: \.isHittable, toEqual: true, timeout: 10))
        let previews = app.buttons.matching(identifier: "Show more")
        XCTAssertTrue(previews.firstMatch.waitForExistence(timeout: 5))
        let more = try XCTUnwrap(previews.allElementsBoundByIndex.last)
        XCTAssertTrue(more.isHittable)
        XCTAssertLessThan(more.frame.maxY, newest.frame.minY)
        let preview = XCTAttachment(screenshot: app.screenshot())
        preview.name = "Long message preview"
        preview.lifetime = .keepAlways
        add(preview)
        more.tap()

        let less = app.buttons["Show less"].firstMatch
        XCTAssertTrue(less.waitForExistence(timeout: 5))
        add(XCTAttachment(screenshot: app.screenshot()))
        XCTAssertFalse(newest.isHittable)
        for _ in 0..<8 {
            if less.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(less.isHittable)
        less.tap()
        XCTAssertTrue(newest.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(try XCTUnwrap(previews.allElementsBoundByIndex.last).isHittable)
    }

    func testHermesCommandApprovalButtonsSendDecisionAndCloseThePrompt() {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_INITIAL_TAB"] = "chat"
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_FIXTURE"] = "1"
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_LOCAL_SENDS"] = "1"
        app.launchEnvironment["TASKIFY_UI_TEST_HERMES_APPROVAL"] = "1"

        for (title, command) in [("Approve Once", "/approve"), ("Deny", "/deny")] {
            app.launch()
            let contact = app.staticTexts["UI Test Contact"].firstMatch
            XCTAssertTrue(contact.waitForExistence(timeout: 15))
            contact.tap()

            let button = app.buttons[title]
            XCTAssertTrue(button.waitForExistence(timeout: 10))
            XCTAssertTrue(app.buttons[title == "Approve Once" ? "Deny" : "Approve Once"].exists)
            button.tap()

            XCTAssertTrue(app.staticTexts[command].firstMatch.waitForExistence(timeout: 10))
            XCTAssertFalse(app.buttons["Approve Once"].exists)
            XCTAssertFalse(app.buttons["Deny"].exists)
            app.terminate()
        }
    }

    func testBotCallOpensConfirmation() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_FIXTURE"] = "1"
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_LOCAL_SENDS"] = "1"
        app.launchEnvironment["TASKIFY_UI_TEST_HERMES_MENU"] = "1"
        app.launchEnvironment["TASKIFY_UI_TEST_BOT_CALL"] = "1"
        app.launch()

        app.buttons["Chat"].firstMatch.tap()
        let contact = app.staticTexts["UI Test Contact"].firstMatch
        XCTAssertTrue(contact.waitForExistence(timeout: 10))
        contact.tap()

        let phone = app.buttons["chat.callBot"].firstMatch
        XCTAssertTrue(phone.waitForExistence(timeout: 5))
        let menu = app.buttons["Conversation actions"].firstMatch
        XCTAssertEqual(phone.frame.midY, menu.frame.midY, accuracy: 2)
        XCTAssertLessThanOrEqual(phone.frame.maxX, menu.frame.minX + 1)
        func capture(_ name: String) {
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        capture("chat-header")
        phone.tap()
        XCTAssertTrue(app.webViews.buttons["Start call"].firstMatch.waitForExistence(timeout: 10))
        capture("call-expanded")
        let option = app.webViews.checkBoxes.firstMatch
        if option.exists { option.tap() }
        app.webViews.buttons["Minimize call"].firstMatch.tap()
        let expand = app.webViews.buttons["Expand call"].firstMatch
        XCTAssertTrue(expand.waitForExistence(timeout: 5))
        capture("call-compact")
        app.buttons["Back to chats"].firstMatch.tap()
        let boards = app.buttons["Boards"].firstMatch
        XCTAssertTrue(boards.waitForExistence(timeout: 5))
        boards.tap()
        XCTAssertTrue(expand.waitForExistence(timeout: 5))
        expand.tap()
        XCTAssertTrue(app.webViews.buttons["Start call"].firstMatch.waitForExistence(timeout: 5))
        app.webViews.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(app.webViews.firstMatch.waitForNonExistence(timeout: 5))
    }

    func testHermesModelMenuUsesStockPreviewAndSwitchesModel() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_FIXTURE"] = "1"
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_LOCAL_SENDS"] = "1"
        app.launchEnvironment["TASKIFY_UI_TEST_HERMES_MENU"] = "1"
        app.launch()

        app.buttons["Chat"].firstMatch.tap()
        let contact = app.staticTexts["UI Test Contact"].firstMatch
        XCTAssertTrue(contact.waitForExistence(timeout: 10))
        contact.tap()

        XCTAssertTrue(app.staticTexts["Model configuration"].firstMatch.waitForExistence(timeout: 10))
        let nous = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "Nous Portal")
        ).firstMatch
        XCTAssertTrue(nous.waitForExistence(timeout: 5))
        nous.tap()
        XCTAssertTrue(app.staticTexts["Hermes listed 5 of 69 models."].firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Refresh"].exists)
        XCTAssertFalse(app.buttons["Switch to openai/gpt-6-astra"].exists)

        let model = app.buttons["Switch to anthropic/claude-opus-5.5"]
        XCTAssertTrue(model.waitForExistence(timeout: 10))
        model.tap()

        XCTAssertTrue(app.staticTexts["Current model"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["anthropic/claude-opus-5.5"].firstMatch.exists)
        XCTAssertFalse(
            app.staticTexts.matching(
                NSPredicate(format: "label CONTAINS %@", "List only the models available")
            ).firstMatch.exists
        )
        XCTAssertFalse(
            app.staticTexts.matching(
                NSPredicate(format: "label CONTAINS %@", #"{"provider":"nous""#)
            ).firstMatch.exists
        )
    }

    func testHermesModelSwitchCanBeRetriedWithoutConfirmation() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_FIXTURE"] = "1"
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_LOCAL_SENDS"] = "1"
        app.launchEnvironment["TASKIFY_UI_TEST_HERMES_MENU"] = "1"
        app.launchEnvironment["TASKIFY_UI_TEST_HERMES_NO_CONFIRMATION"] = "1"
        app.launch()
        app.buttons["Chat"].firstMatch.tap()
        let contact = app.staticTexts["UI Test Contact"].firstMatch
        XCTAssertTrue(contact.waitForExistence(timeout: 10))
        contact.tap()
        let nous = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Nous Portal")).firstMatch
        XCTAssertTrue(nous.waitForExistence(timeout: 5))
        nous.tap()
        let model = app.buttons["Switch to anthropic/claude-opus-5.5"]
        XCTAssertTrue(model.waitForExistence(timeout: 5))
        model.tap()
        XCTAssertFalse(model.isEnabled)
        let timeout = app.staticTexts["Hermes hasn’t confirmed the switch. Tap the model to retry."]
        XCTAssertTrue(timeout.waitForExistence(timeout: 19))
        XCTAssertTrue(model.isEnabled)
    }

    func testHermesSessionButtonSendsResumeCommand() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_FIXTURE"] = "1"
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_LOCAL_SENDS"] = "1"
        app.launchEnvironment["TASKIFY_UI_TEST_HERMES_SESSIONS"] = "1"
        app.launch()

        app.buttons["Chat"].firstMatch.tap()
        let contact = app.staticTexts["UI Test Contact"].firstMatch
        XCTAssertTrue(contact.waitForExistence(timeout: 10))
        contact.tap()

        let session = app.buttons["Resume session: Write comprehensive audit plan paper"]
        XCTAssertTrue(session.waitForExistence(timeout: 10))
        session.tap()

        XCTAssertTrue(
            app.staticTexts["/resume 20261109_013330_790ece03"].firstMatch.waitForExistence(timeout: 10)
        )
    }
}


extension ChatRenderUITests {
    func testCommandMenuSendsOnTapAndOpensRequiredArgumentsInComposer() {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_INITIAL_TAB"] = "chat"
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_FIXTURE"] = "1"
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_LOCAL_SENDS"] = "1"
        app.launchEnvironment["TASKIFY_UI_TEST_HERMES_MENU"] = "1"
        app.launch()

        let contact = app.staticTexts["UI Test Contact"].firstMatch
        XCTAssertTrue(contact.waitForExistence(timeout: 15))
        contact.tap()
        let commands = app.buttons["Commands"]
        XCTAssertTrue(commands.waitForExistence(timeout: 5))
        commands.tap()
        let status = app.buttons["Send command status"]
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        status.tap()
        XCTAssertTrue(app.staticTexts["/status"].firstMatch.waitForExistence(timeout: 5))

        let composer = app.textViews.firstMatch
        composer.tap()
        composer.typeText("/qu")
        let queue = app.buttons["Insert command queue"]
        XCTAssertTrue(queue.waitForExistence(timeout: 5))
        queue.tap()
        XCTAssertEqual(composer.value as? String, "/queue ")
        XCTAssertFalse(app.staticTexts["/queue"].exists)
    }

    func testBoundSessionButtonKeepsTheActionOutOfChat() {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_INITIAL_TAB"] = "chat"
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_FIXTURE"] = "1"
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_LOCAL_SENDS"] = "1"
        app.launchEnvironment["TASKIFY_UI_TEST_HERMES_SESSIONS"] = "1"
        app.launchEnvironment["TASKIFY_UI_TEST_HERMES_BOUND_SESSIONS"] = "1"
        app.launch()

        let contact = app.staticTexts["UI Test Contact"].firstMatch
        XCTAssertTrue(contact.waitForExistence(timeout: 15))
        contact.tap()
        let session = app.buttons["Resume session: Write comprehensive audit plan paper"]
        XCTAssertTrue(session.waitForExistence(timeout: 10))
        session.tap()
        let sent = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Sent"), object: session)
        XCTAssertEqual(XCTWaiter.wait(for: [sent], timeout: 5), .completed)
        XCTAssertFalse(app.staticTexts["/resume 20261109_013330_790ece03"].exists)
    }
}


extension ChatRenderUITests {
    func testReceiveRendersWhileThreadIsOpen() {
        let app = chatReceiveApplication(initialTab: "chat", onStartup: false, delay: "3")
        app.launch()
        let startedAt = ProcessInfo.processInfo.systemUptime
        openReceiveTestThread(in: app)
        XCTAssertTrue(app.textViews.firstMatch.waitForExistence(timeout: 2))
        XCTAssertFalse(app.staticTexts["Live fixture message 3"].exists)
        assertReceiveTestMessageRenders(in: app, state: "thread open", startedAt: startedAt)
    }

    func testReceiveRendersAfterOpeningThreadFromAnotherTab() {
        let app = chatReceiveApplication(initialTab: "upcoming", onStartup: true, delay: "0")
        app.launch()
        XCTAssertTrue(app.buttons["Chat"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(app.textViews.firstMatch.exists)
        XCTAssertFalse(app.staticTexts["Live fixture message 3"].exists)
        let startedAt = ProcessInfo.processInfo.systemUptime
        app.buttons["Chat"].firstMatch.tap()
        // The list preview confirms the encrypted message arrived before the thread opened.
        XCTAssertTrue(app.staticTexts["Live fixture message 3"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(app.textViews.firstMatch.exists)
        openReceiveTestThread(in: app)
        assertReceiveTestMessageRenders(in: app, state: "app open", startedAt: startedAt)
    }

    func testReceiveRendersAfterColdLaunchToChat() {
        let app = chatReceiveApplication(initialTab: "chat", onStartup: true, delay: "0")
        app.terminate()
        XCTAssertEqual(app.state, .notRunning)
        let startedAt = ProcessInfo.processInfo.systemUptime
        app.launch()
        openReceiveTestThread(in: app)
        assertReceiveTestMessageRenders(in: app, state: "cold launch", startedAt: startedAt)
    }

    private func chatReceiveApplication(initialTab: String, onStartup: Bool, delay: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_ACCOUNT_SYNC"] = "1"
        app.launchEnvironment["TASKIFY_INITIAL_TAB"] = initialTab
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_FIXTURE"] = "1"
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_COUNT"] = "100"
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_ARRIVALS"] = "1"
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_ARRIVAL_DELAY"] = delay
        if onStartup { app.launchEnvironment["TASKIFY_UI_TEST_CHAT_ARRIVALS_ON_STARTUP"] = "1" }
        return app
    }

    private func openReceiveTestThread(in app: XCUIApplication) {
        let contact = app.staticTexts["UI Test Contact"].firstMatch
        XCTAssertTrue(contact.waitForExistence(timeout: 10))
        contact.tap()
    }

    private func assertReceiveTestMessageRenders(in app: XCUIApplication, state: String, startedAt: Double) {
        XCTAssertTrue(app.textViews.firstMatch.waitForExistence(timeout: 5))
        let message = app.staticTexts["Live fixture message 3"].firstMatch
        let visible = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: message)
        XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 10), .completed)
        let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
        print("[chat render] \(state) \(Int(elapsed * 1000)) ms")
    }
}
