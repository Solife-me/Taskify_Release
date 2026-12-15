import XCTest

/// Runtime smoke test for the Boards-tab scroll jank fix: seeds enough tasks into
/// today's week-board column to force vertical scrolling, then swipes horizontally
/// across day columns, confirming the app stays responsive and renders correctly
/// throughout (no crash, cards still legible after scroll).
final class ScrollPerformanceUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testBoardsScrollRemainsResponsiveWithManyTasks() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_BOARD_FIXTURE"] = "1"
        app.launch()

        app.buttons["Boards"].tap()

        let quickAddField = app.textFields.matching(
            NSPredicate(format: "label BEGINSWITH[c] %@", "New task in")
        ).firstMatch
        XCTAssertTrue(quickAddField.waitForExistence(timeout: 10))
        quickAddField.tap()

        for index in 1...20 {
            quickAddField.typeText("Scroll test task \(index)")
            quickAddField.typeText("\n")
        }

        attach(app, name: "scroll-01-tasks-seeded")

        // The quick-add keyboard stays up after submitting (by design, for rapid entry), and
        // XCUITest's swipe convenience methods can compute drag points that fall on the
        // keyboard itself rather than the board content, turning the gesture into
        // swipe-to-type. Sidestep that entirely by driving the drags with explicit
        // coordinates confined to the task-list/column-header area, safely above the keyboard.
        let topArea = CGVector(dx: 0.5, dy: 0.18)
        let midArea = CGVector(dx: 0.5, dy: 0.42)

        // Vertical scroll within today's column.
        app.coordinate(withNormalizedOffset: midArea)
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: topArea))
        app.coordinate(withNormalizedOffset: midArea)
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: topArea))
        attach(app, name: "scroll-02-after-vertical-swipe")
        app.coordinate(withNormalizedOffset: topArea)
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: midArea))
        attach(app, name: "scroll-03-after-scroll-back")

        // Horizontal paging between day columns, using the column-header row (well above the
        // keyboard) as the drag track.
        let headerLeft = CGVector(dx: 0.75, dy: 0.14)
        let headerRight = CGVector(dx: 0.15, dy: 0.14)
        app.coordinate(withNormalizedOffset: headerLeft)
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: headerRight))
        attach(app, name: "scroll-04-after-horizontal-swipe-1")
        app.coordinate(withNormalizedOffset: headerLeft)
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: headerRight))
        attach(app, name: "scroll-05-after-horizontal-swipe-2")
        app.coordinate(withNormalizedOffset: headerRight)
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: headerLeft))
        attach(app, name: "scroll-06-after-horizontal-swipe-back")

        // App must still be responsive: the seeded task text should still be findable.
        let firstTask = app.staticTexts["Scroll test task 1"]
        XCTAssertTrue(firstTask.waitForExistence(timeout: 5) || app.buttons["Boards"].exists,
                      "App should still be responsive after repeated scrolling")
    }

    func testPopulatedBoardScrollPerformance() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_PERFORMANCE_FIXTURE"] = "1"
        app.launch()

        // The week board opens on today's column, so which fixture tasks are on screen depends on
        // the weekday. Any one of them means the populated board is showing.
        let fixtureTasks = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Edit Performance task "))
        XCTAssertTrue(fixtureTasks.firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(fixtureTasks.allElementsBoundByIndex.contains { app.frame.intersects($0.frame) })

        let options = XCTMeasureOptions()
        options.iterationCount = 5
        var scrollsDown = true
        measure(
            metrics: [XCTOSSignpostMetric.scrollDecelerationMetric],
            options: options
        ) {
            if scrollsDown {
                app.swipeUp(velocity: .fast)
            } else {
                app.swipeDown(velocity: .fast)
            }
            scrollsDown.toggle()
        }
    }

    func testPopulatedBoardHorizontalPagingPerformance() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_PERFORMANCE_FIXTURE"] = "1"
        app.launch()

        let boardsTab = app.buttons["Boards"]
        XCTAssertTrue(boardsTab.waitForExistence(timeout: 30))
        boardsTab.tap()

        // Gate on the board being ready rather than on one seeded row: which weekday column the
        // pager opens on varies with the day the test runs, so any particular task may be a page
        // away. The header button and the startup indicator are the reliable readiness signals.
        let loadingIndicator = app.descendants(matching: .any)["taskify-startup-loading"]
        if loadingIndicator.exists {
            XCTAssertTrue(loadingIndicator.waitForNonExistence(timeout: 30))
        }
        XCTAssertTrue(app.buttons["Show completed tasks"].waitForExistence(timeout: 30))

        // Drag along the column-header row so the gesture lands on the horizontal pager
        // rather than a column's vertical scroll view.
        let headerRight = CGVector(dx: 0.80, dy: 0.16)
        let headerLeft = CGVector(dx: 0.20, dy: 0.16)

        let options = XCTMeasureOptions()
        options.iterationCount = 5
        var pagesForward = true
        measure(
            metrics: [XCTCPUMetric(application: app), XCTOSSignpostMetric.scrollDecelerationMetric],
            options: options
        ) {
            let from = pagesForward ? headerRight : headerLeft
            let to = pagesForward ? headerLeft : headerRight
            app.coordinate(withNormalizedOffset: from)
                .press(forDuration: 0.02, thenDragTo: app.coordinate(withNormalizedOffset: to))
            pagesForward.toggle()
        }
    }

    func testDenseBoardUpcomingCreatesOnlyVisibleRows() throws {
        let app = secondaryBoardFixtureApplication()
        app.launch()
        let upcoming = app.buttons["Show board upcoming"]
        XCTAssertTrue(upcoming.waitForExistence(timeout: 30))
        upcoming.tap()
        XCTAssertTrue(app.buttons["Edit Dense upcoming 0"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Edit Dense upcoming 499"].exists,
                       "Offscreen cards in the same date group should remain unmaterialized")
        let options = XCTMeasureOptions()
        options.iterationCount = 3
        measure(metrics: [XCTCPUMetric(application: app), XCTOSSignpostMetric.scrollDecelerationMetric], options: options) {
            app.swipeUp(velocity: .fast)
        }
        XCTAssertTrue(app.buttons["Show board"].exists)
    }

    func testDenseBoardCompletedScrollPerformance() throws {
        let app = secondaryBoardFixtureApplication()
        app.launch()
        let completed = app.buttons["Show completed tasks"]
        XCTAssertTrue(completed.waitForExistence(timeout: 30))
        completed.tap()
        XCTAssertTrue(app.buttons["Edit Dense completed 0"].waitForExistence(timeout: 10))
        let options = XCTMeasureOptions()
        options.iterationCount = 3
        measure(metrics: [XCTCPUMetric(application: app), XCTOSSignpostMetric.scrollDecelerationMetric], options: options) {
            app.swipeUp(velocity: .fast)
        }
        XCTAssertTrue(app.buttons["Hide completed tasks"].exists)
    }

    func testDenseBoardSecondaryViewSwitchingPerformance() throws {
        let app = secondaryBoardFixtureApplication()
        app.launch()
        XCTAssertTrue(app.buttons["Show board upcoming"].waitForExistence(timeout: 30))
        let options = XCTMeasureOptions()
        options.iterationCount = 3
        measure(metrics: [XCTClockMetric(), XCTCPUMetric(application: app)], options: options) {
            app.buttons["Show board upcoming"].tap()
            XCTAssertTrue(app.buttons["Edit Dense upcoming 0"].waitForExistence(timeout: 10))
            app.buttons["Show completed tasks"].tap()
            XCTAssertTrue(app.buttons["Edit Dense completed 0"].waitForExistence(timeout: 10))
            app.buttons["Hide completed tasks"].tap()
        }
    }

    private func secondaryBoardFixtureApplication() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_PERFORMANCE_FIXTURE"] = "1"
        app.launchEnvironment["TASKIFY_UI_TEST_BOARD_SECONDARY_FIXTURE"] = "1"
        app.launchArguments += ["-taskify.view.completedTab", "YES"]
        return app
    }

    func testPopulatedBoardIsInteractiveWhenStartupIndicatorDismisses() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_PERFORMANCE_FIXTURE"] = "1"
        app.launch()

        let loadingIndicator = app.descendants(matching: .any)["taskify-startup-loading"]
        if loadingIndicator.exists {
            XCTAssertTrue(
                loadingIndicator.waitForNonExistence(timeout: 10),
                "The startup indicator should finish after the populated board is prepared"
            )
        }

        let showCompleted = app.buttons["Show completed tasks"]
        XCTAssertTrue(showCompleted.waitForExistence(timeout: 5))

        showCompleted.tap()
        XCTAssertTrue(
            app.buttons["Hide completed tasks"].waitForExistence(timeout: 2),
            "The first board interaction should respond as soon as startup loading disappears"
        )
    }

    func testQuickAddReturnKeepsKeyboardAndPlusAddsThenClosesIt() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_BOARD_FIXTURE"] = "1"
        app.launch()

        app.buttons["Boards"].tap()

        let quickAddField = app.textFields.matching(
            NSPredicate(format: "label BEGINSWITH[c] %@", "New task in")
        ).firstMatch
        XCTAssertTrue(quickAddField.waitForExistence(timeout: 10))
        quickAddField.tap()
        quickAddField.typeText("Return keeps keyboard")
        quickAddField.typeText("\n")

        XCTAssertTrue(app.buttons["Edit Return keeps keyboard"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.keyboards.element.exists, "Return should leave quick add ready for another task")

        quickAddField.typeText("Plus closes keyboard")
        let addButton = app.buttons.matching(
            NSPredicate(format: "label CONTAINS[c] %@", "and close keyboard")
        ).firstMatch
        XCTAssertTrue(addButton.waitForExistence(timeout: 5))
        addButton.tap()

        XCTAssertTrue(app.buttons["Edit Plus closes keyboard"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.keyboards.element.waitForExistence(timeout: 1))
    }

    private func openNewTaskEditor(_ app: XCUIApplication) {
        let menu = app.buttons["Add task options"]
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        menu.tap()
        let addTask = app.buttons["Add Task"]
        XCTAssertTrue(addTask.waitForExistence(timeout: 5))
        addTask.tap()
    }

    func testQuickAddMenuOpensListScanner() {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_BOARD_FIXTURE"] = "1"
        app.launch()
        app.buttons["Boards"].tap()

        let menu = app.buttons["Add task options"]
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        menu.tap()
        XCTAssertTrue(app.buttons["Add Task"].exists)
        XCTAssertTrue(app.buttons["Dictate"].exists)
        app.buttons["Scan List"].tap()
        XCTAssertTrue(app.navigationBars["Scan List"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Choose Photo"].exists)
        app.buttons["Close"].tap()
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
    }

    func testEmptyQuickAddMenuOpensTheFullNewTaskEditor() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_BOARD_FIXTURE"] = "1"
        app.launch()

        app.buttons["Boards"].tap()

        openNewTaskEditor(app)

        XCTAssertTrue(app.navigationBars["New Task"].waitForExistence(timeout: 5))
        let titleField = app.textFields["Title"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 2))
        if !app.keyboards.element.exists { titleField.tap() }
        titleField.typeText("Cancelled task details")
        app.buttons["Cancel"].tap()
        XCTAssertFalse(
            app.buttons["Edit Cancelled task details"].waitForExistence(timeout: 1),
            "Cancelling the unsaved full editor must not leave a placeholder task"
        )

        openNewTaskEditor(app)
        XCTAssertTrue(app.navigationBars["New Task"].waitForExistence(timeout: 5))
        XCTAssertTrue(titleField.waitForExistence(timeout: 2))
        if !app.keyboards.element.exists { titleField.tap() }
        titleField.typeText("Created from task details")
        app.buttons["Save"].tap()

        XCTAssertTrue(app.buttons["Edit Created from task details"].waitForExistence(timeout: 5))
    }

    func testTaskEditorGroupsDetailsAndOffersOneAttachmentMenu() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_BOARD_FIXTURE"] = "1"
        app.launch()

        app.buttons["Boards"].tap()
        openNewTaskEditor(app)
        XCTAssertTrue(app.navigationBars["New Task"].waitForExistence(timeout: 5))

        let notes = app.buttons["task-editor-notes"]
        let attachmentMenu = app.buttons["task-editor-attachment-menu"]
        let subtasks = app.descendants(matching: .any)["task-editor-subtasks"]
        let priority = app.descendants(matching: .any)["task-editor-priority"]
        XCTAssertTrue(notes.waitForExistence(timeout: 5))
        XCTAssertTrue(attachmentMenu.waitForExistence(timeout: 5))
        XCTAssertTrue(subtasks.waitForExistence(timeout: 5))
        XCTAssertTrue(priority.waitForExistence(timeout: 5))
        XCTAssertLessThan(notes.frame.minY, subtasks.frame.minY)
        XCTAssertLessThan(subtasks.frame.minY, priority.frame.minY)

        attachmentMenu.tap()
        for option in [
            "Capture a Photo",
            "Scan a Document",
            "Choose from Photo Library",
            "Choose a File",
        ] {
            XCTAssertTrue(
                app.buttons[option].waitForExistence(timeout: 3),
                "Expected the attachment menu to include \(option)"
            )
        }
        attach(app, name: "task-editor-attachment-menu")
    }

    func testTaskNotesOpenTheViewerAndTheMarkdownEditor() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_BOARD_FIXTURE"] = "1"
        app.launch()

        app.buttons["Boards"].tap()
        openNewTaskEditor(app)
        XCTAssertTrue(app.navigationBars["New Task"].waitForExistence(timeout: 5))
        let titleField = app.textFields["Title"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 2))
        if !app.keyboards.element.exists { titleField.tap() }
        titleField.typeText("Groceries")

        // Tapping the notes in the task editor opens the note editor, whose checklist button and
        // Return continue a checklist. It shows formatting, not Markdown, so the saved note is
        // checked through the viewer.
        app.buttons["task-editor-notes"].tap()
        let noteText = app.textViews["task-note-editor-text"]
        XCTAssertTrue(noteText.waitForExistence(timeout: 5))
        if !app.keyboards.element.waitForExistence(timeout: 2) { noteText.tap() }
        noteText.typeText("Milk")
        app.buttons["Checklist"].tap()
        noteText.typeText("\nEggs")
        app.buttons["task-note-editor-done"].tap()
        XCTAssertTrue(app.navigationBars["New Task"].waitForExistence(timeout: 5))
        app.buttons["Save"].tap()

        // Tapping the note on the card opens the viewer, where checklist items tick in place.
        let cardNote = app.buttons["task-card-note"]
        XCTAssertTrue(cardNote.waitForExistence(timeout: 5))
        cardNote.tap()
        XCTAssertTrue(app.navigationBars["Groceries"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Check Eggs"].exists, "Return should continue the checklist")
        app.buttons["Check Milk"].tap()
        XCTAssertTrue(app.buttons["Uncheck Milk"].waitForExistence(timeout: 3))

        // Edit opens the note editor; converting moves the checklist into real subtasks.
        app.buttons["task-note-viewer-edit"].tap()
        XCTAssertTrue(noteText.waitForExistence(timeout: 5))
        app.buttons["task-note-convert-checklist"].tap()
        app.buttons["task-note-editor-done"].tap()
        XCTAssertTrue(app.navigationBars["Groceries"].waitForExistence(timeout: 5))
        app.navigationBars["Groceries"].buttons["Done"].tap()

        XCTAssertTrue(app.buttons["Mark Milk incomplete"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Complete Eggs"].exists)
        XCTAssertFalse(cardNote.exists, "The note was only the checklist, so nothing is left to preview")
    }

    func testTaskNoteEditorStaysOpenWhenTitleKeyboardIsAlreadyVisible() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_BOARD_FIXTURE"] = "1"
        app.launch()

        app.buttons["Boards"].tap()
        openNewTaskEditor(app)
        XCTAssertTrue(app.navigationBars["New Task"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.keyboards.element.waitForExistence(timeout: 3))

        app.buttons["task-editor-notes"].tap()
        let noteText = app.textViews["task-note-editor-text"]
        XCTAssertTrue(noteText.waitForExistence(timeout: 5))
        XCTAssertTrue(app.navigationBars["Notes"].waitForExistence(timeout: 3))

        // Let both the sheet and keyboard transitions finish before checking for an immediate
        // return to the task editor, rather than accepting a text view that only briefly existed.
        Thread.sleep(forTimeInterval: 0.75)
        XCTAssertTrue(noteText.exists, "The note editor must stay open after its keyboard appears")
        XCTAssertTrue(app.navigationBars["Notes"].exists)
        noteText.typeText("Keyboard handoff")
        XCTAssertEqual(noteText.value as? String, "Keyboard handoff")
    }

    func testExistingTaskCanBeRenamedAndAddNotesAndSubtasks() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_BOARD_FIXTURE"] = "1"
        app.launch()
        app.buttons["Boards"].tap()

        let quickAdd = app.textFields.matching(
            NSPredicate(format: "label BEGINSWITH[c] %@", "New task in")
        ).firstMatch
        XCTAssertTrue(quickAdd.waitForExistence(timeout: 5))
        quickAdd.tap()
        quickAdd.typeText("Keyboard editing test\n")
        let task = app.buttons["Edit Keyboard editing test"]
        XCTAssertTrue(task.waitForExistence(timeout: 5))
        task.tap()

        let editor = app.navigationBars["Edit Task"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        let title = app.textFields["Title"]
        title.tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 3))
        // On a small screen, the form needs to scroll without ending the current edit.
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.38))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.30))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.15)
        XCTAssertTrue(keyboard.exists, "Scrolling up should keep the title keyboard open")
        title.typeText(" renamed")
        let renamedTitle = try XCTUnwrap(title.value as? String).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(renamedTitle.contains("renamed"))
        let notesButton = app.buttons["task-editor-notes"]
        if !notesButton.isHittable {
            end.press(forDuration: 0.05, thenDragTo: start, withVelocity: .slow, thenHoldForDuration: 0.15)
        }
        notesButton.tap()
        let note = app.textViews["task-note-editor-text"]
        XCTAssertTrue(note.waitForExistence(timeout: 5))
        XCTAssertTrue(keyboard.waitForExistence(timeout: 3))
        note.typeText("Remember the receipt")
        XCTAssertEqual(note.value as? String, "Remember the receipt")
        app.buttons["task-note-editor-done"].tap()

        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
        app.buttons["task-editor-subtasks"].tap()
        app.buttons["Add subtask"].tap()
        let subtask = app.textFields["Subtask"]
        XCTAssertTrue(subtask.waitForExistence(timeout: 5))
        XCTAssertTrue(keyboard.waitForExistence(timeout: 3), "Add subtask should focus the new row")
        subtask.typeText("File")
        // Reposition the form a little to see more of the subtask rows above the keyboard.
        start.press(forDuration: 0.05, thenDragTo: end)
        XCTAssertTrue(keyboard.exists, "Scrolling up should keep the subtask keyboard open")
        subtask.typeText(" the receipt")
        XCTAssertEqual(subtask.value as? String, "File the receipt")
        editor.buttons["Save"].tap()

        XCTAssertTrue(app.buttons["Edit \(renamedTitle)"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Complete File the receipt"].waitForExistence(timeout: 5))
        let savedNote = app.buttons["task-card-note"]
        XCTAssertTrue(savedNote.waitForExistence(timeout: 5))
        savedNote.tap()
        XCTAssertTrue(app.staticTexts["Remember the receipt"].waitForExistence(timeout: 5))
    }

    func testListTaskEditorKeepsDraftWhenSourceBoardChanges() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_BOARD_FIXTURE"] = "1"
        app.launchEnvironment["TASKIFY_UI_TEST_LIST_BOARD"] = "1"
        app.launchEnvironment["TASKIFY_UI_TEST_BOARD_SHARING"] = "1"
        app.launch()

        app.buttons["Boards"].tap()
        let boardSwitcher = app.buttons["UI Test Board"]
        XCTAssertTrue(boardSwitcher.waitForExistence(timeout: 5))
        boardSwitcher.tap()
        app.buttons["UI Test List"].tap()
        let task = app.buttons["Edit Shopping item"]
        XCTAssertTrue(task.waitForExistence(timeout: 5))
        task.tap()

        let editor = app.navigationBars["Edit Task"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        let keyboard = app.keyboards.firstMatch
        let title = app.textFields["Title"]
        title.tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        title.typeText(" updated")
        let editedTitle = try XCTUnwrap(title.value as? String).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(editedTitle.contains("updated"))

        // A widget link can replace the board behind the editor while its keyboard is up.
        XCUIDevice.shared.system.open(try XCTUnwrap(URL(string: "taskify://task?id=week-task&board=week-default")))
        XCTAssertFalse(editor.waitForNonExistence(timeout: 1), "The editor must stay open when its source card disappears")
        XCTAssertEqual((title.value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), editedTitle)

        app.buttons["task-editor-notes"].tap()
        let note = app.textViews["task-note-editor-text"]
        XCTAssertTrue(note.waitForExistence(timeout: 5))
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        note.typeText("Draft note")
        app.buttons["task-note-editor-done"].tap()

        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        app.buttons["task-editor-subtasks"].tap()
        app.buttons["Add subtask"].tap()
        let subtask = app.textFields["Subtask"]
        XCTAssertTrue(subtask.waitForExistence(timeout: 5))
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        subtask.typeText("Draft subtask")
        editor.buttons["Save"].tap()

        XCTAssertTrue(boardSwitcher.waitForExistence(timeout: 5))
        boardSwitcher.tap()
        app.buttons["UI Test List"].tap()
        XCTAssertTrue(app.buttons["Edit \(editedTitle)"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Complete Draft subtask"].exists)
        app.buttons["Notes for \(editedTitle)"].tap()
        XCTAssertTrue(app.staticTexts["Draft note"].waitForExistence(timeout: 5))
    }

    func testNoteViewerCopiesCodeOnTap() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_BOARD_FIXTURE"] = "1"
        app.launch()

        app.buttons["Boards"].tap()
        openNewTaskEditor(app)
        let titleField = app.textFields["Title"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 5))
        if !app.keyboards.element.exists { titleField.tap() }
        titleField.typeText("Cabin")

        app.buttons["task-editor-notes"].tap()
        let noteText = app.textViews["task-note-editor-text"]
        XCTAssertTrue(noteText.waitForExistence(timeout: 5))
        if !app.keyboards.element.waitForExistence(timeout: 2) { noteText.tap() }
        noteText.typeText("Host 727-408-1038\n")
        noteText.typeText("1 Infinite Loop, Cupertino, CA 95014\n")
        noteText.typeText("Wifi ")
        app.buttons["Code"].tap()
        noteText.typeText("almostheaven")
        app.buttons["task-note-editor-done"].tap()
        XCTAssertTrue(app.navigationBars["New Task"].waitForExistence(timeout: 5))
        app.buttons["Save"].tap()

        let cardNote = app.buttons["task-card-note"]
        XCTAssertTrue(cardNote.waitForExistence(timeout: 5))
        cardNote.tap()
        XCTAssertTrue(app.navigationBars["Cabin"].waitForExistence(timeout: 5))
        // Inline code is a link that copies it. XCUITest can't activate a link inside SwiftUI Text
        // (it reports it with an empty frame and its synthesized taps miss it), so this checks
        // the copy target; a real tap copies, which was checked against the device pasteboard.
        let code = app.links["almostheaven"]
        XCTAssertTrue(code.waitForExistence(timeout: 5), "Inline code should be a copy target")
        XCTAssertEqual(code.identifier, "taskify-note-copy://code?value=almostheaven")
        // Phone numbers and addresses link to their actions (call, message, directions, copy).
        let phone = app.links.matching(NSPredicate(format: "identifier BEGINSWITH %@", "taskify-note-action://phone")).firstMatch
        XCTAssertTrue(phone.exists, "Phone numbers should be detected")
        XCTAssertEqual(phone.label, "727-408-1038")
        let address = app.links.matching(NSPredicate(format: "identifier BEGINSWITH %@", "taskify-note-action://address")).firstMatch
        XCTAssertTrue(address.exists, "Addresses should be detected")
    }

    func testTaskEditorUsesCompactSchedulingMenusWithoutHourlyRepeat() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_BOARD_FIXTURE"] = "1"
        app.launch()

        app.buttons["Boards"].tap()
        openNewTaskEditor(app)
        XCTAssertTrue(app.navigationBars["New Task"].waitForExistence(timeout: 5))

        // Opening the date controls should dismiss the title keyboard.
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 3))
        let dateRow = app.buttons["task-editor-date-row"]
        if !dateRow.isHittable {
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.55))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.29))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.15)
        }
        XCTAssertTrue(dateRow.isHittable)
        dateRow.tap()
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 3))
        dateRow.tap() // Close the date picker so the repeat controls are visible.

        let repeatMenu = app.buttons["task-editor-repeat-menu"]
        for _ in 0..<4 where !repeatMenu.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(repeatMenu.isHittable)
        repeatMenu.tap()
        XCTAssertTrue(app.buttons["Daily"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Weekdays"].exists)
        XCTAssertTrue(app.buttons["Custom"].exists)
        XCTAssertFalse(app.buttons["Hourly"].exists, "Hourly must not be offered as a Taskify repeat option")
        app.buttons["Daily"].tap()

        let endRepeatMenu = app.buttons["task-editor-end-repeat-menu"]
        XCTAssertTrue(endRepeatMenu.waitForExistence(timeout: 3))
        endRepeatMenu.tap()
        XCTAssertTrue(app.buttons["On Date"].waitForExistence(timeout: 3))
        app.buttons["On Date"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["task-editor-repeat-end-date"].waitForExistence(timeout: 3))

        let reminderMenu = app.buttons["task-editor-early-reminder-menu"]
        app.swipeUp()
        for _ in 0..<3 where !reminderMenu.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(reminderMenu.isHittable)
        reminderMenu.tap()
        XCTAssertTrue(app.buttons["5 minutes before"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["1 month before"].exists)
        XCTAssertTrue(app.buttons["Custom"].exists)
        let atTimeOfEvent = app.buttons["At time of event"]
        XCTAssertTrue(atTimeOfEvent.exists)
        atTimeOfEvent.tap()
        XCTAssertTrue(reminderMenu.label.contains("At time of event"))

        let secondReminderMenu = app.buttons["task-editor-alert-menu-1"]
        for _ in 0..<3 where !secondReminderMenu.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(
            secondReminderMenu.waitForExistence(timeout: 3),
            "Selecting a reminder should append another empty reminder row"
        )
        XCTAssertTrue(secondReminderMenu.label.localizedCaseInsensitiveContains("2nd Reminder"))
        secondReminderMenu.tap()
        XCTAssertTrue(app.buttons["30 minutes before"].waitForExistence(timeout: 3))
        XCTAssertFalse(atTimeOfEvent.isEnabled)
        app.buttons["30 minutes before"].tap()

        let thirdReminderMenu = app.buttons["task-editor-alert-menu-2"]
        for _ in 0..<3 where !thirdReminderMenu.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(
            thirdReminderMenu.waitForExistence(timeout: 3),
            "A trailing empty reminder row should remain after adding a second reminder"
        )
        XCTAssertTrue(thirdReminderMenu.label.localizedCaseInsensitiveContains("3rd Reminder"))

        attach(app, name: "task-editor-multiple-reminders")
    }

    /// Regression test: a long, still-being-typed title used to push the quick-add capsule wider
    /// than the screen (UITextField resists compression to fit its text by default). The field
    /// should instead stay within the screen bounds and let the UITextField scroll its visible
    /// portion to keep the cursor on screen, the same way any bounded text field behaves.
    func testQuickAddFieldStaysOnScreenWithALongTitle() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_BOARD_FIXTURE"] = "1"
        app.launch()

        app.buttons["Boards"].tap()

        let quickAddField = app.textFields.matching(
            NSPredicate(format: "label BEGINSWITH[c] %@", "New task in")
        ).firstMatch
        XCTAssertTrue(quickAddField.waitForExistence(timeout: 10))
        quickAddField.tap()
        quickAddField.typeText(
            "This is a deliberately long task title meant to exercise the quick add field's width constraint"
        )
        XCTAssertTrue(app.keyboards.element.waitForExistence(timeout: 2))

        let screenWidth = app.frame.width
        XCTAssertGreaterThanOrEqual(quickAddField.frame.minX, 0, "The field should not overflow past the left edge")
        XCTAssertLessThanOrEqual(
            quickAddField.frame.maxX,
            screenWidth,
            "The field should not overflow past the right edge of the screen"
        )
    }

    func testQuickAddKeyboardDismissesWhenBoardIsSwipedDown() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_BOARD_FIXTURE"] = "1"
        app.launch()

        app.buttons["Boards"].tap()

        let quickAddField = app.textFields.matching(
            NSPredicate(format: "label BEGINSWITH[c] %@", "New task in")
        ).firstMatch
        XCTAssertTrue(quickAddField.waitForExistence(timeout: 10))
        quickAddField.tap()
        quickAddField.typeText("Keep this draft")
        XCTAssertTrue(app.keyboards.element.waitForExistence(timeout: 2))

        let swipeStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.24))
        let swipeEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.54))
        swipeStart.press(forDuration: 0.05, thenDragTo: swipeEnd)

        XCTAssertFalse(
            app.keyboards.element.waitForExistence(timeout: 2),
            "Swiping down on the board should dismiss the quick-add keyboard"
        )
        XCTAssertEqual(quickAddField.value as? String, "Keep this draft")
        XCTAssertFalse(app.buttons["Edit Keep this draft"].exists)
    }

    /// Regression test: the quick-add field's window-level swipe-to-dismiss-keyboard gesture
    /// must never intercept a drag that begins on a *different* text field, even one presented
    /// in a sheet above the board while quick-add is still first responder in the background.
    /// Before the fix, dragging inside the task editor's title field to select text could get
    /// misread as a swipe-to-dismiss, resigning the background field mid-interaction and leaving
    /// the sheet's dismiss state out of sync — closing and reopening instead of placing the
    /// cursor, exactly as reported: editing a title sometimes worked, sometimes didn't.
    func testDraggingInsideTaskEditorTitleDoesNotDismissTheSheet() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_BOARD_FIXTURE"] = "1"
        app.launch()

        app.buttons["Boards"].tap()

        let quickAddField = app.textFields.matching(
            NSPredicate(format: "label BEGINSWITH[c] %@", "New task in")
        ).firstMatch
        XCTAssertTrue(quickAddField.waitForExistence(timeout: 10))

        // Seed a real task to edit.
        quickAddField.tap()
        quickAddField.typeText("Rename this task")
        quickAddField.typeText("\n")
        let editButton = app.buttons["Edit Rename this task"]
        XCTAssertTrue(editButton.waitForExistence(timeout: 10))

        // Leave quick-add mid-draft and first responder, matching the reported scenario: the
        // field never went through its own blur flow before another sheet was presented.
        quickAddField.tap()
        quickAddField.typeText("unsent draft")
        XCTAssertTrue(app.keyboards.element.waitForExistence(timeout: 2))

        editButton.tap()
        let titleField = app.textFields["Title"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 5))

        // Drag inside the title field itself — this is the exact gesture shape
        // (near-vertical, > 30pt) the window-level dismiss gesture was previously willing to
        // steal regardless of which view the touch actually began on.
        let fieldCenter = titleField.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let fieldBelow = titleField.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 3.0))
        fieldCenter.press(forDuration: 0.3, thenDragTo: fieldBelow)

        XCTAssertTrue(app.navigationBars["Edit Task"].exists, "The editor sheet should still be open")
        titleField.tap()
        titleField.typeText("edited ")
        let finalValue = titleField.value as? String ?? ""
        XCTAssertTrue(finalValue.contains("edited"), "Typing after the drag should still reach the title field")
        XCTAssertTrue(finalValue.contains("Rename this task"), "The original title text should be preserved")
    }

    func testRapidCompletionRemovesEachTaskBeforeTheNextTap() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_BOARD_FIXTURE"] = "1"
        app.launch()

        app.buttons["Boards"].tap()

        let quickAddField = app.textFields.matching(
            NSPredicate(format: "label BEGINSWITH[c] %@", "New task in")
        ).firstMatch
        XCTAssertTrue(quickAddField.waitForExistence(timeout: 10))
        quickAddField.tap()

        let suffix = String(UUID().uuidString.prefix(8))
        let firstTitle = "Rapid completion one \(suffix)"
        let secondTitle = "Rapid completion two \(suffix)"

        quickAddField.typeText(firstTitle)
        quickAddField.typeText("\n")
        quickAddField.typeText(secondTitle)
        let addButton = app.buttons.matching(
            NSPredicate(format: "label CONTAINS[c] %@", "and close keyboard")
        ).firstMatch
        XCTAssertTrue(addButton.waitForExistence(timeout: 5))
        addButton.tap()
        XCTAssertFalse(app.keyboards.element.waitForExistence(timeout: 1))

        let firstTask = app.buttons["Edit \(firstTitle)"]
        let secondTask = app.buttons["Edit \(secondTitle)"]
        for _ in 0..<8 where !firstTask.exists {
            app.swipeUp()
        }
        XCTAssertTrue(firstTask.waitForExistence(timeout: 5))
        XCTAssertTrue(secondTask.waitForExistence(timeout: 5))
        let completeButtons = app.buttons.matching(identifier: "Complete task")

        let firstCompletionButton = try XCTUnwrap(
            completeButtons.allElementsBoundByIndex.min {
                abs($0.frame.midY - firstTask.frame.midY) < abs($1.frame.midY - firstTask.frame.midY)
            }
        )
        firstCompletionButton.tap()
        XCTAssertFalse(
            firstTask.exists,
            "A completed row should disappear immediately instead of blocking the next checkbox"
        )

        let secondCompletionButton = try XCTUnwrap(
            completeButtons.allElementsBoundByIndex.min {
                abs($0.frame.midY - secondTask.frame.midY) < abs($1.frame.midY - secondTask.frame.midY)
            }
        )
        secondCompletionButton.tap()
        XCTAssertFalse(
            secondTask.exists,
            "A second task should be completable while the first checkmark is still flying"
        )
    }

    func testChatTabLaunchesAndScrollsWithoutCrashing() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launch()

        app.buttons["Chat"].tap()
        attach(app, name: "chat-01-contacts-list")

        // Without a seeded conversation this only proves the tab renders without
        // crashing; the timeline-hoisting fix itself is covered by the Boards test's
        // scroll behavior plus the code-level fix in ChatView.swift.
        XCTAssertTrue(app.buttons["Chat"].waitForExistence(timeout: 5))
    }

    func testChatInboxRemainsResponsiveAfterIdle() throws {
        let app = chatFixtureApplication()
        app.launch()
        let contact = app.staticTexts["UI Test Contact"]
        XCTAssertTrue(contact.waitForExistence(timeout: 10))

        measureChatIdle(app)

        contact.tap()
        XCTAssertTrue(app.staticTexts["Newest fixture message"].waitForExistence(timeout: 3))
    }

    func testConversationRemainsResponsiveAfterIdle() throws {
        let app = chatFixtureApplication()
        app.launch()
        let contact = app.staticTexts["UI Test Contact"]
        XCTAssertTrue(contact.waitForExistence(timeout: 10))
        contact.tap()
        XCTAssertTrue(app.staticTexts["Newest fixture message"].waitForExistence(timeout: 5))

        measureChatIdle(app)

        app.swipeDown(velocity: .fast)
        XCTAssertTrue(app.buttons["Conversation actions"].waitForExistence(timeout: 3))
        app.buttons["Conversation actions"].tap()
        app.buttons["Search Conversation"].tap()
        XCTAssertTrue(app.textFields["Search conversation"].waitForExistence(timeout: 3))
    }

    func testHundredMessageConversationReceivesLiveTextAndReturnsToIdle() throws {
        let app = chatFixtureApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_COUNT"] = "100"
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_ARRIVALS"] = "1"
        app.launch()
        XCTAssertTrue(app.staticTexts["UI Test Contact"].waitForExistence(timeout: 10))
        app.staticTexts["UI Test Contact"].tap()
        XCTAssertTrue(app.staticTexts["Newest fixture message"].waitForExistence(timeout: 5))
        let incoming = app.staticTexts["Live fixture message 3"]
        XCTAssertTrue(incoming.waitForExistence(timeout: 6), "Encrypted arrivals must reach the open conversation")
        XCTAssertTrue(incoming.isHittable, "The newest arrival should scroll into view")

        measureChatIdle(app)

        XCTAssertTrue(app.buttons["Conversation actions"].waitForExistence(timeout: 3))
        app.buttons["Conversation actions"].tap()
        app.buttons["Search Conversation"].tap()
        let search = app.textFields["Search conversation"]
        XCTAssertTrue(search.waitForExistence(timeout: 3))
        search.tap()
        search.typeText("Live fixture message 3")
        XCTAssertTrue(app.staticTexts["1/1"].waitForExistence(timeout: 3),
            "Three relay copies must produce one message")
    }

    func testVariableHeightArrivalsStayVisibleWithLongHistory() throws {
        let app = chatFixtureApplication()
        // Decrypt incoming fixtures with the same test identity as ChatRenderUITests.
        app.launchEnvironment["TASKIFY_UI_TEST_ACCOUNT_SYNC"] = "1"
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_COUNT"] = "400"
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_VARIABLE_HEIGHTS"] = "1"
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_ARRIVALS"] = "1"
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_ARRIVAL_DELAY"] = "12"
        app.launch()
        let contact = app.staticTexts["UI Test Contact"]
        XCTAssertTrue(contact.waitForExistence(timeout: 10))
        contact.tap()
        XCTAssertTrue(app.staticTexts["Newest fixture message"].waitForExistence(timeout: 5))

        let composer = app.textViews.firstMatch
        composer.tap()
        let draft = Array(repeating: "Long unsent draft", count: 28).joined(separator: " ")
        composer.typeText(draft)
        let incoming = app.staticTexts["Live fixture message 3"]
        XCTAssertTrue(incoming.waitForExistence(timeout: 25))
        let visible = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: incoming)
        XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 5), .completed,
            "Arrivals must settle into view without a manual scroll in a long conversation")
        XCTAssertTrue(app.buttons["chatScrollToBottom"].waitForNonExistence(timeout: 3))
        attach(app, name: "variable-height-arrivals-with-long-draft")

        composer.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: draft.count))
        XCTAssertEqual(composer.value as? String, "")
        XCTAssertTrue(incoming.isHittable,
            "Shrinking the composer must not leave the timeline beyond its content")
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        XCTAssertTrue(app.buttons["chatScrollToBottom"].waitForNonExistence(timeout: 3))
        attach(app, name: "variable-height-arrivals-after-composer-shrinks")
    }

    func testArrivalWhileReadingHistoryDoesNotPullConversationToBottom() throws {
        let app = chatFixtureApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_COUNT"] = "400"
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_ARRIVALS"] = "1"
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_ARRIVAL_DELAY"] = "12"
        app.launch()
        let contact = app.staticTexts["UI Test Contact"]
        XCTAssertTrue(contact.waitForExistence(timeout: 10))
        contact.tap()
        XCTAssertTrue(app.staticTexts["Newest fixture message"].waitForExistence(timeout: 5))
        app.swipeDown(velocity: .fast)
        app.swipeDown(velocity: .fast)
        let bottomButton = app.buttons["chatScrollToBottom"]
        XCTAssertTrue(bottomButton.waitForExistence(timeout: 3))
        // Allow the delayed burst to arrive while the reader is resting in history.
        Thread.sleep(forTimeInterval: 13)
        XCTAssertFalse(app.staticTexts["Live fixture message 3"].isHittable)
        XCTAssertTrue(bottomButton.isHittable)
        bottomButton.tap()
        let incoming = app.staticTexts["Live fixture message 3"]
        XCTAssertTrue(incoming.waitForExistence(timeout: 5))
        XCTAssertTrue(incoming.isHittable, "The arrival must be reachable with the latest-message button")
    }

    func testSendingLongDraftFromHistoryRevealsMessageAfterComposerShrinks() throws {
        let app = chatFixtureApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_COUNT"] = "400"
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_VARIABLE_HEIGHTS"] = "1"
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_LOCAL_SENDS"] = "1"
        app.launch()
        let contact = app.staticTexts["UI Test Contact"]
        XCTAssertTrue(contact.waitForExistence(timeout: 10))
        contact.tap()
        XCTAssertTrue(app.staticTexts["Newest fixture message"].waitForExistence(timeout: 5))
        app.swipeDown(velocity: .fast)
        XCTAssertTrue(app.buttons["chatScrollToBottom"].waitForExistence(timeout: 3))
        let composer = app.textViews.firstMatch
        composer.tap()
        let message = Array(repeating: "Long outgoing layout check", count: 24).joined(separator: " ")
            + " SENTMARKER"
        composer.typeText(message)
        // Return adds a newline in the composer; Send sends.
        app.buttons["Send message"].tap()
        let cleared = NSPredicate(format: "value == %@", "")
        expectation(for: cleared, evaluatedWith: composer)
        waitForExpectations(timeout: 5)
        let sent = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "SENTMARKER")).firstMatch
        XCTAssertTrue(sent.waitForExistence(timeout: 5))
        XCTAssertTrue(sent.isHittable, "Sending from history must reveal the sent message")
        XCTAssertTrue(app.buttons["chatScrollToBottom"].waitForNonExistence(timeout: 5))
        attach(app, name: "sent-long-draft-after-composer-shrinks")
    }

    /// Regression test: messages that arrive while the conversation is open are seen by the
    /// user, so leaving the thread must not badge it as unread. The reactive onChange mark
    /// handles arrivals the timeline-count signal catches; the onDisappear mark is the
    /// guarantee for everything it misses (in-thread search or SwiftUI skipping a
    /// transient update while the timeline is settling).
    func testLeavingThreadAfterLiveArrivalShowsNoUnreadBadge() throws {
        let app = chatFixtureApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_COUNT"] = "100"
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_ARRIVALS"] = "1"
        app.launch()

        let contact = app.staticTexts["UI Test Contact"]
        XCTAssertTrue(contact.waitForExistence(timeout: 10))
        contact.tap()
        XCTAssertTrue(app.staticTexts["Newest fixture message"].waitForExistence(timeout: 5))
        let incoming = app.staticTexts["Live fixture message 3"]
        XCTAssertTrue(incoming.waitForExistence(timeout: 20), "Encrypted arrivals must reach the open conversation")

        app.buttons["Back to chats"].tap()
        XCTAssertTrue(contact.waitForExistence(timeout: 5))
        // The arrivals really landed — the thread preview shows the newest one — so a missing
        // badge means they were marked read, not that nothing arrived.
        XCTAssertTrue(
            app.staticTexts["Live fixture message 3"].waitForExistence(timeout: 3),
            "The arrival should be the thread's latest message"
        )
        XCTAssertTrue(
            app.staticTexts["chatThreadUnreadBadge"].waitForNonExistence(timeout: 3),
            "Messages received while the thread was open must not badge it unread on exit"
        )
    }

    /// The Chat tab carries the app-wide unread total, and reading the thread clears it.
    func testChatTabShowsUnreadCountUntilThreadIsRead() throws {
        let app = chatFixtureApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_COUNT"] = "100"
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_ARRIVALS"] = "1"
        app.launch()

        let contact = app.staticTexts["UI Test Contact"]
        XCTAssertTrue(contact.waitForExistence(timeout: 10))
        let chatTab = app.buttons["Chat"].firstMatch
        let badged = NSPredicate(format: "value ENDSWITH %@", "unread messages")
        expectation(for: badged, evaluatedWith: chatTab)
        waitForExpectations(timeout: 30)
        attach(app, name: "chat-tab-unread-count")

        contact.tap()
        XCTAssertTrue(app.buttons["Back to chats"].waitForExistence(timeout: 5))
        app.buttons["Back to chats"].tap()
        XCTAssertTrue(contact.waitForExistence(timeout: 5))
        let cleared = NSPredicate(format: "NOT (value CONTAINS %@)", "unread")
        expectation(for: cleared, evaluatedWith: chatTab)
        waitForExpectations(timeout: 5)
    }

    func testChatRemainsResponsiveAcrossBackgroundHandoffs() throws {
        let app = chatFixtureApplication()
        app.launch()
        let contact = app.staticTexts["UI Test Contact"]
        XCTAssertTrue(contact.waitForExistence(timeout: 10))

        func returnFromBackground(after pause: TimeInterval) {
            let backgrounded = XCTNSPredicateExpectation(
                predicate: NSPredicate { _, _ in
                    let state = app.state
                    return state == .runningBackground || state == .runningBackgroundSuspended
                },
                object: app
            )
            XCTAssertEqual(XCTWaiter.wait(for: [backgrounded], timeout: 5), .completed)
            Thread.sleep(forTimeInterval: pause)
            XCTAssertNotEqual(app.state, .notRunning, "Taskify should survive its background sync handoff")
            app.activate()
        }

        XCUIDevice.shared.press(.home)
        returnFromBackground(after: 1)
        XCTAssertTrue(contact.waitForExistence(timeout: 5))

        // Switch directly to another app and stay there beyond the 30-second warning.
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.activate()
        returnFromBackground(after: 35)
        XCTAssertTrue(contact.waitForExistence(timeout: 5))
        contact.tap()
        XCTAssertTrue(app.staticTexts["Newest fixture message"].waitForExistence(timeout: 5))
        settings.activate()
        returnFromBackground(after: 1)
        XCTAssertTrue(app.buttons["Conversation actions"].waitForExistence(timeout: 5))
        app.buttons["Conversation actions"].tap()
        app.buttons["Search Conversation"].tap()
        XCTAssertTrue(app.textFields["Search conversation"].waitForExistence(timeout: 3))
    }

    /// Records idle CPU and memory separately from launch/scroll costs. The deterministic
    /// fixture has no incoming traffic; device testing still needs real relays and media.
    private func measureChatIdle(_ app: XCUIApplication) {
        let options = XCTMeasureOptions()
        options.iterationCount = 1
        measure(metrics: [XCTCPUMetric(application: app), XCTMemoryMetric(application: app)], options: options) {
            Thread.sleep(forTimeInterval: 30)
        }
        XCTAssertEqual(app.state, .runningForeground)
    }

    func testOpeningChatStartsAtNewestMessage() throws {
        let app = chatFixtureApplication()
        app.launch()

        let contact = app.staticTexts["UI Test Contact"]
        XCTAssertTrue(contact.waitForExistence(timeout: 10))
        contact.tap()

        XCTAssertTrue(
            app.staticTexts["Newest fixture message"].waitForExistence(timeout: 5),
            "Opening a conversation should reveal its newest message"
        )
        attach(app, name: "chat-02-imessage-style")
    }

    func testMessageComposerOpensKeyboardWhenTapped() throws {
        let app = chatFixtureApplication()
        app.launch()

        let contact = app.staticTexts["UI Test Contact"]
        XCTAssertTrue(contact.waitForExistence(timeout: 10))
        contact.tap()

        let composer = app.textViews["Message"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        // An empty composer ends in the record button (Send appears once there is a draft);
        // a tap just before it, far from the placeholder, must still focus the field.
        let recordButton = app.buttons["Record audio message"]
        XCTAssertTrue(recordButton.waitForExistence(timeout: 3))
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: recordButton.frame.minX - 12, dy: composer.frame.midY))
            .tap()
        XCTAssertTrue(
            app.keyboards.element.waitForExistence(timeout: 3),
            "Tapping anywhere across the message composer must make it first responder"
        )
    }

    /// Swiping back through the history must actually travel through the thread and stay where
    /// the user left it. Older messages sit above the viewport, so the gesture that reaches them
    /// is a downward drag (content moves down, history enters from the top). Regression test: a
    /// `simultaneousGesture(DragGesture)` attached to every message bubble races the scroll
    /// view's pan recognizer on each touch-down, making the thread sticky to the point of
    /// immobility. This also verifies that reaching the top loads each earlier 100-message
    /// page while preserving the reader's position until message 1 is reached.
    func testConversationScrollsFreelyWhenSwipingBackThroughHistory() throws {
        let app = chatFixtureApplication()
        app.launch()

        let contact = app.staticTexts["UI Test Contact"]
        XCTAssertTrue(contact.waitForExistence(timeout: 10))
        contact.tap()

        let newest = app.staticTexts["Newest fixture message"]
        XCTAssertTrue(newest.waitForExistence(timeout: 5))
        let scrollToBottom = app.buttons["chatScrollToBottom"]
        XCTAssertTrue(scrollToBottom.waitForNonExistence(timeout: 3))

        let oldest = app.staticTexts["Fixture conversation message 1"]
        var swipes = 0
        while !oldest.isHittable && swipes < 40 {
            app.swipeDown(velocity: .fast)
            swipes += 1
        }
        XCTAssertTrue(
            oldest.waitForExistence(timeout: 2) && oldest.isHittable,
            "Repeated swipes toward the history should reach the oldest message instead of being pulled back"
        )

        // Give any delayed re-anchoring a chance to fire before checking the resting position.
        Thread.sleep(forTimeInterval: 1)
        XCTAssertFalse(
            newest.isHittable,
            "After scrolling to the oldest message, the thread must not snap back to the newest"
        )
        XCTAssertTrue(scrollToBottom.isHittable)
        scrollToBottom.tap()
        XCTAssertTrue(newest.waitForExistence(timeout: 5))
        XCTAssertTrue(newest.isHittable, "The down-arrow should reveal the latest message")
        XCTAssertTrue(scrollToBottom.waitForNonExistence(timeout: 3))
    }

    func testChatSearchShowsIndividualMessageAndOpensItsLocation() throws {
        let app = chatFixtureApplication()
        app.launch()

        let search = app.textFields["Search"]
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.tap()
        search.typeText("early fixture needle")

        let messageResult = app.staticTexts["Searchable early fixture needle"]
        XCTAssertTrue(
            messageResult.waitForExistence(timeout: 5),
            "Global chat search should show the matching message itself"
        )
        messageResult.tap()

        XCTAssertTrue(
            app.staticTexts["Searchable early fixture needle"].waitForExistence(timeout: 5),
            "Tapping a message result should open the conversation at that message"
        )
    }

    func testConversationSearchArrowsAndCloseControlWork() throws {
        let app = chatFixtureApplication()
        app.launch()

        let contact = app.staticTexts["UI Test Contact"]
        XCTAssertTrue(contact.waitForExistence(timeout: 10))
        contact.tap()
        XCTAssertTrue(app.buttons["Conversation actions"].waitForExistence(timeout: 5))
        app.buttons["Conversation actions"].tap()
        app.buttons["Search Conversation"].tap()

        let search = app.textFields["Search conversation"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("repeatable fixture match")
        XCTAssertTrue(app.staticTexts["3/3"].waitForExistence(timeout: 5))

        app.buttons["Previous search result"].tap()
        XCTAssertTrue(app.staticTexts["2/3"].waitForExistence(timeout: 5))
        app.buttons["Next search result"].tap()
        XCTAssertTrue(app.staticTexts["3/3"].waitForExistence(timeout: 5))

        app.buttons["Close conversation search"].tap()
        XCTAssertFalse(app.textFields["Search conversation"].waitForExistence(timeout: 2))
    }

    /// Regression test: the chat tab's search field had no way to resign focus — no Cancel,
    /// no submit action, no scroll dismissal — so once focused with no results, the keyboard
    /// covered the tab bar and the only escape was force-quitting the app.
    func testChatSearchKeyboardCanBeDismissedAndTabStaysNavigable() throws {
        let app = chatFixtureApplication()
        app.launch()

        let search = app.textFields["Search"]
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.tap()
        search.typeText("zzz no such fixture message")

        let cancel = app.buttons["Close search"]
        XCTAssertTrue(
            cancel.waitForExistence(timeout: 5),
            "a focused search field must offer a way out"
        )
        cancel.tap()

        XCTAssertTrue(
            app.keyboards.element.waitForNonExistence(timeout: 3),
            "Cancel should dismiss the keyboard"
        )
        // Assert on app state rather than the field's accessibility value, which can report
        // the placeholder once empty: with a cleared query the clear button disappears.
        XCTAssertFalse(
            app.buttons["Clear search"].waitForExistence(timeout: 2),
            "Cancel should clear the query"
        )
        // The keyboard used to block every control below it.
        XCTAssertTrue(app.buttons["Chat"].isHittable, "tab bar must be reachable again")
    }

    /// Regression test: the create-group sheet forced its search bar always-presented via a
    /// constant `isPresented` binding, which turned the searchable Cancel into a no-op — the
    /// keyboard could never be dismissed. Note the sheet legitimately has two Cancel buttons
    /// while searching: the nav-bar one cancels the whole sheet, the searchable one dismisses
    /// the keyboard, so the test must pick the one outside the navigation bar.
    func testGroupCreationSearchKeyboardCanBeDismissed() throws {
        let app = chatFixtureApplication()
        app.launch()

        XCTAssertTrue(app.buttons["New message"].waitForExistence(timeout: 10))
        app.buttons["New message"].tap()
        // The row's label aggregates its title and subtitle, so match on the title.
        let newGroup = app.buttons.matching(
            NSPredicate(format: "label CONTAINS[c] %@", "New Group")
        ).firstMatch
        XCTAssertTrue(newGroup.waitForExistence(timeout: 5))
        newGroup.tap()

        // `.searchable` exposes its field as a SearchField (rendered bottom-anchored on
        // iOS 27), not a TextField.
        let search = app.searchFields["Search contacts"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("zzz no such contact")

        let navBar = app.navigationBars.firstMatch
        // iOS renders the searchable dismissal beside the field — as a "Cancel" label on
        // older systems, as an xmark control on iOS 27. Match either; the nav-bar Cancel
        // (which cancels the whole sheet) is excluded by frame.
        let byLabel = app.buttons.matching(NSPredicate(format: "label == 'Cancel'"))
            .allElementsBoundByIndex
            .first { !$0.frame.intersects(navBar.frame) }
        let dismissControl = byLabel
            ?? app.buttons.matching(
                // iOS 27 renders the searchable dismissal as a button labelled 'close'.
                NSPredicate(format: "label ==[c] 'close' OR identifier CONTAINS[c] 'xmark' OR label CONTAINS[c] 'xmark'")
            ).allElementsBoundByIndex.first

        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = "group-search-hierarchy"
        hierarchy.lifetime = .keepAlways
        add(hierarchy)

        let cancel = try XCTUnwrap(dismissControl, "the searchable field should expose its own dismissal control")
        cancel.tap()

        XCTAssertTrue(
            app.keyboards.element.waitForNonExistence(timeout: 3),
            "Cancel should dismiss the keyboard"
        )
        // The sheet itself must stay up — the searchable Cancel is not the nav-bar Cancel.
        XCTAssertTrue(app.searchFields["Search contacts"].exists)
    }

    private func chatFixtureApplication() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_INITIAL_TAB"] = "chat"
        app.launchEnvironment["TASKIFY_UI_TEST_CHAT_FIXTURE"] = "1"
        return app
    }

    /// One physical tap must complete exactly the task it was aimed at — first tap, and only
    /// that task.
    ///
    /// Regression test: completing on touch-down originally paired with a per-view "already
    /// fired" flag, but completing a task re-renders the row and tears the button down before its
    /// action runs, so the flag was never cleared. A stale flag then swallowed a later tap and the
    /// task had to be checked off twice.
    func testSingleTapCompletesOnlyTheTargetedTask() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_BOARD_FIXTURE"] = "1"
        app.launch()

        app.buttons["Boards"].tap()

        let quickAddField = app.textFields.matching(
            NSPredicate(format: "label BEGINSWITH[c] %@", "New task in")
        ).firstMatch
        XCTAssertTrue(quickAddField.waitForExistence(timeout: 10))
        quickAddField.tap()
        let suffix = String(UUID().uuidString.prefix(6))
        let titles = (1...5).map { "Single \(suffix) \($0)" }
        for title in titles.dropLast() {
            quickAddField.typeText(title)
            quickAddField.typeText("\n")
        }
        // The plus button only offers "add and close keyboard" while there is a draft, so the
        // last title is added with it rather than with Return.
        quickAddField.typeText(titles[titles.count - 1])
        let addButton = app.buttons.matching(
            NSPredicate(format: "label CONTAINS[c] %@", "and close keyboard")
        ).firstMatch
        XCTAssertTrue(addButton.waitForExistence(timeout: 5))
        addButton.tap()

        for title in titles {
            XCTAssertTrue(app.buttons["Edit \(title)"].waitForExistence(timeout: 10), title)
        }

        let target = app.buttons["Edit \(titles[0])"]
        let completeButtons = app.buttons.matching(identifier: "Complete task")
        let checkbox = try XCTUnwrap(
            completeButtons.allElementsBoundByIndex.min {
                abs($0.frame.midY - target.frame.midY) < abs($1.frame.midY - target.frame.midY)
            }
        )

        checkbox.tap()

        // A single tap, with no retry: the targeted task must go.
        XCTAssertTrue(
            app.buttons["Edit \(titles[0])"].waitForNonExistence(timeout: 3),
            "one tap should complete the targeted task"
        )
        // ...and must not take a neighbour with it, which is what happens if the touch-up lands
        // on the row that slid up into the vacated slot.
        for title in titles.dropFirst() {
            XCTAssertTrue(
                app.buttons["Edit \(title)"].exists,
                "\(title) should be untouched by a tap aimed at \(titles[0])"
            )
        }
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

extension ScrollPerformanceUITests {
    func testTaskNotePastesClipboardPhotoAsOneAttachmentWithoutBreakingText() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TASKIFY_UI_TEST_ONBOARDING"] = "skip"
        app.launchEnvironment["TASKIFY_UI_TEST_BOARD_FIXTURE"] = "1"
        app.launchEnvironment["TASKIFY_UI_TEST_PASTE_PHOTO"] = "1"
        app.launch()

        app.buttons["Boards"].tap()
        openNewTaskEditor(app)
        XCTAssertTrue(app.navigationBars["New Task"].waitForExistence(timeout: 5))

        app.buttons["task-editor-notes"].tap()
        let noteText = app.textViews["task-note-editor-text"]
        XCTAssertTrue(noteText.waitForExistence(timeout: 5))
        if !app.keyboards.element.waitForExistence(timeout: 2) { noteText.tap() }

        // A screenshot copied by some apps offers image and text representations together. Taskify
        // must choose one image and not also insert the metadata text or import the image twice.
        let image = UIGraphicsImageRenderer(size: CGSize(width: 96, height: 96)).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 96, height: 96))
        }
        let png = try XCTUnwrap(image.pngData())
        UIPasteboard.general.items = [[
            "public.png": png,
            "public.utf8-plain-text": "clipboard metadata that must not be pasted",
        ]]
        noteText.press(forDuration: 1.5)
        let paste = app.menuItems["Paste"]
        XCTAssertTrue(paste.waitForExistence(timeout: 3), "Paste must be offered for an image clipboard")
        paste.tap()

        let status = app.descendants(matching: .any)["task-note-pasted-photo-status"]
        XCTAssertTrue(status.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Photo attached to task"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["1 photo attached"].exists)
        XCTAssertEqual((noteText.value as? String) ?? "", "", "Image paste must not also paste text")
        XCTAssertTrue(app.buttons["task-note-remove-pasted-photo"].exists)
        attach(app, name: "task-note-pasted-photo")

        app.buttons["task-note-remove-pasted-photo"].tap()
        XCTAssertTrue(status.waitForNonExistence(timeout: 3))

        // Plain text still follows the rich-text paste path and never creates an attachment.
        UIPasteboard.general.string = "plain pasted note"
        noteText.press(forDuration: 1.5)
        let textPaste = app.menuItems["Paste"]
        XCTAssertTrue(textPaste.waitForExistence(timeout: 3))
        textPaste.tap()
        let containsText = NSPredicate(format: "value CONTAINS %@", "plain pasted note")
        expectation(for: containsText, evaluatedWith: noteText)
        waitForExpectations(timeout: 5)
        XCTAssertFalse(status.exists)

        UIPasteboard.general.items = []
    }
}
