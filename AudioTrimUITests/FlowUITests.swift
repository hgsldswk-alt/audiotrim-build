import XCTest

final class FlowUITests: XCTestCase {
    private enum StoreLanguage: String, CaseIterable {
        case english = "en", simplified = "zh-Hans", traditional = "zh-Hant", japanese = "ja"

        var locale: String {
            switch self {
            case .english: return "en_US"
            case .simplified: return "zh_CN"
            case .traditional: return "zh_TW"
            case .japanese: return "ja_JP"
            }
        }
    }

    private var app: XCUIApplication!
    private var sandbox = UUID()

    override func setUp() {
        continueAfterFailure = false
        sandbox = UUID()
        app = XCUIApplication()
    }

    private func launch(_ flags: [String] = [], language: StoreLanguage = .simplified,
                        reset: Bool = true, token: String? = nil) {
        app.launchArguments = ["-ui-testing", "-AppleLanguages", "(\(language.rawValue))",
                               "-AppleLocale", language.locale] + (reset ? ["-reset"] : []) + flags
        app.launchEnvironment["AUDIOTRIM_TEST_SANDBOX"] = sandbox.uuidString
        app.launchEnvironment["AUDIOTRIM_SELECTION"] = token
        app.launch()
    }

    private func button(_ id: String) -> XCUIElement { app.buttons[id].firstMatch }

    private func tap(_ id: String) {
        let element = button(id)
        XCTAssertTrue(element.waitForExistence(timeout: 15), id)
        for _ in 0..<4 {
            if element.isHittable { break }
            if let view = app.scrollViews.allElementsBoundByIndex.last { view.swipeUp() } else { app.swipeUp() }
        }
        XCTAssertTrue(element.isHittable, id)
        element.tap()
    }

    private func firstButton(withPrefix prefix: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix)).firstMatch
    }

    private func shot(_ name: String) throws {
        let screenshot = app.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let path = ProcessInfo.processInfo.environment["SHOTS_DIR"]
            ?? ProcessInfo.processInfo.environment["TEST_RUNNER_SHOTS_DIR"] {
            let directory = URL(fileURLWithPath: path, isDirectory: true)
            if (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil {
                try? screenshot.pngRepresentation.write(to: directory.appendingPathComponent(name + ".png"))
            }
        }
    }

    private func openDraft() {
        let draft = firstButton(withPrefix: "home.draft.")
        XCTAssertTrue(draft.waitForExistence(timeout: 12))
        draft.tap()
        XCTAssertTrue(app.staticTexts["editor.title"].waitForExistence(timeout: 12))
    }

    func testColdStartAndRecord() {
        launch(language: .english)
        XCTAssertTrue(button("home.import").waitForExistence(timeout: 12))
        XCTAssertTrue(button("home.video").exists)
        tap("home.record")
        XCTAssertTrue(app.staticTexts["record.timer"].waitForExistence(timeout: 8))
        tap("record.stop")
        XCTAssertTrue(app.staticTexts["editor.title"].waitForExistence(timeout: 15))
        tap("editor.export")
        XCTAssertTrue(app.staticTexts["result.saved"].waitForExistence(timeout: 20))
    }

    func testDeniedMicrophoneLeavesFileImportAvailable() {
        launch(["-mic-denied"], language: .english)
        tap("home.record")
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 10))
        alert.buttons["OK"].firstMatch.tap()
        XCTAssertTrue(button("home.import").isHittable)
        XCTAssertTrue(button("home.video").isHittable)
    }

    func testOpenFilePresetUndoTimeAndPersistence() {
        launch(["-open-fixture"])
        let value = app.staticTexts["editor.duration"]
        XCTAssertTrue(value.waitForExistence(timeout: 15))
        XCTAssertEqual(value.label, "48.20")
        tap("editor.preset.both")
        XCTAssertEqual(value.label, "46.20")
        tap("editor.undo")
        XCTAssertEqual(value.label, "48.20")
        tap("editor.time")
        let start = app.textFields["time.start"]
        XCTAssertTrue(start.waitForExistence(timeout: 8))
        start.tap()
        if let text = start.value as? String { start.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: text.count)) }
        start.typeText("2")
        tap("time.apply")
        XCTAssertEqual(value.label, "46.20")
        tap("editor.home")
        app.terminate()
        launch(reset: false)
        openDraft()
        XCTAssertEqual(value.label, "46.20")
    }

    func testWaveHandleAndPreview() {
        launch(["-open-fixture"], language: .english)
        let start = app.staticTexts["editor.start"]
        XCTAssertTrue(start.waitForExistence(timeout: 15))
        let thumb = app.descendants(matching: .any)["wave.start"].firstMatch
        XCTAssertTrue(thumb.waitForExistence(timeout: 8))
        let origin = thumb.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        origin.press(forDuration: 0.1, thenDragTo: origin.withOffset(CGVector(dx: 58, dy: 0)))
        XCTAssertNotEqual(start.label, "00:00.00")
        tap("editor.preview")
        XCTAssertTrue(button("editor.preview").exists)
        tap("editor.undo")
        XCTAssertEqual(start.label, "00:00.00")
    }

    func testWaveSeekWhilePlayingAndPausedAndStopsAtSelectionEnd() {
        launch(["-open-fixture"], language: .english)
        let timeline = app.descendants(matching: .any)["wave.timeline"].firstMatch
        let playhead = app.descendants(matching: .any)["wave.playhead"].firstMatch
        let preview = button("editor.preview")
        XCTAssertTrue(timeline.waitForExistence(timeout: 15))

        func seek(_ offset: Double) {
            timeline.coordinate(withNormalizedOffset: CGVector(dx: CGFloat(offset), dy: 0.5)).tap()
        }
        func position() -> Double {
            let time = (playhead.value as? String)?.split(separator: ":") ?? []
            return time.reduce(0) { $0 * 60 + (Double($1) ?? 0) }
        }
        func waitForPreview(_ label: String, timeout: TimeInterval = 3) -> Bool {
            let check = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", label), object: preview)
            return XCTWaiter.wait(for: [check], timeout: timeout) == .completed
        }

        seek(0.25)
        XCTAssertTrue((8...17).contains(position()))
        preview.tap()
        XCTAssertTrue(waitForPreview("Pause"))
        XCTAssertGreaterThanOrEqual(position(), 8)
        seek(0.72)
        XCTAssertGreaterThan(position(), 30)
        XCTAssertEqual(preview.label, "Pause")
        preview.tap()
        XCTAssertTrue(waitForPreview("Preview selection"))
        seek(0.4)
        XCTAssertTrue((14...25).contains(position()))
        preview.tap()
        XCTAssertTrue(waitForPreview("Pause"))
        XCTAssertLessThan(position(), 28)
        preview.tap()
        XCTAssertTrue(waitForPreview("Preview selection"))

        tap("editor.time")
        let start = app.textFields["time.start"]
        XCTAssertTrue(start.waitForExistence(timeout: 8))
        start.tap()
        if let value = start.value as? String {
            start.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: value.count))
        }
        start.typeText("44")
        tap("time.apply")
        XCTAssertEqual(position(), 44, accuracy: 0.01)
        preview.tap()
        XCTAssertTrue(waitForPreview("Pause"))
        XCTAssertTrue(waitForPreview("Preview selection", timeout: 8))
    }

    func testZoomedWaveformCanJumpToEitherOffscreenEndpoint() {
        launch(["-open-fixture"], language: .english)
        tap("wave.zoomIn")
        tap("wave.zoomIn")
        tap("wave.jumpStart")
        XCTAssertTrue(app.descendants(matching: .any)["wave.start"].firstMatch.waitForExistence(timeout: 8))
        tap("wave.jumpEnd")
        XCTAssertTrue(app.descendants(matching: .any)["wave.end"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["wave.level"].exists)
    }

    func testCanExportAndReadWAVHistoryAfterRelaunch() {
        launch(["-open-fixture"])
        XCTAssertTrue(app.staticTexts["editor.title"].waitForExistence(timeout: 15))
        tap("editor.format")
        tap("format.wav")
        XCTAssertTrue(app.staticTexts["result.saved"].waitForExistence(timeout: 20))
        tap("result.close")
        tap("editor.home")
        app.terminate()
        launch(reset: false)
        openDraft()
        tap("editor.more")
        tap("editor.history")
        let wav = firstButton(withPrefix: "history.file.")
        XCTAssertTrue(wav.waitForExistence(timeout: 8))
        wav.tap()
        XCTAssertTrue(app.staticTexts["result.saved"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["result.saved"].label.contains("WAV"))
        tap("result.close")
        tap("editor.export")
        XCTAssertTrue(app.staticTexts["result.saved"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["result.saved"].label.contains("M4A"))
    }

    func testSplitAndBatch() {
        launch(["-open-fixture"], language: .english)
        XCTAssertTrue(app.staticTexts["editor.title"].waitForExistence(timeout: 15))
        tap("editor.split")
        tap("split.add")
        tap("split.export")
        let count = app.staticTexts["results.count"]
        XCTAssertTrue(count.waitForExistence(timeout: 25))
        XCTAssertEqual(count.label, "Files exported: 2")
        let outputs = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "results.open."))
        XCTAssertEqual(outputs.count, 2)
        XCTAssertTrue(button("results.shareAll").exists)
        outputs.firstMatch.tap()
        XCTAssertTrue(app.staticTexts["result.saved"].waitForExistence(timeout: 8))
        tap("result.back")
        XCTAssertTrue(count.waitForExistence(timeout: 8))
        tap("results.close")
        tap("editor.home")
        tap("home.batch")
        let item = firstButton(withPrefix: "batch.draft.")
        XCTAssertTrue(item.waitForExistence(timeout: 8))
        item.tap()
        tap("batch.export")
        XCTAssertTrue(app.staticTexts["result.saved"].waitForExistence(timeout: 25))
    }

    func testPartialBatchKeepsSuccessfulFilesAndSingleRetryRestoresEntireResult() {
        launch(["-partial-export"], language: .english)
        tap("home.jobs")
        let first = firstButton(withPrefix: "job.open.")
        XCTAssertTrue(first.waitForExistence(timeout: 12))
        XCTAssertTrue(firstButton(withPrefix: "job.share.").exists)
        first.tap()
        XCTAssertTrue(app.staticTexts["result.saved"].waitForExistence(timeout: 8))
        tap("result.back")
        let retry = firstButton(withPrefix: "job.retry.")
        XCTAssertTrue(retry.waitForExistence(timeout: 8))
        tap(retry.identifier)
        let count = app.staticTexts["results.count"]
        XCTAssertTrue(count.waitForExistence(timeout: 25))
        XCTAssertEqual(count.label, "Files exported: 2")
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "results.open.")).count, 2)
    }

    func testMultiselectImportKeepsFilesAsSeparateDrafts() {
        launch(["-merge-fixture"], language: .english)
        tap("home.import")
        XCTAssertTrue(firstButton(withPrefix: "home.draft.").waitForExistence(timeout: 15))
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "home.draft.")).count, 2)
        tap("home.batch")
        let drafts = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "batch.draft."))
        XCTAssertTrue(drafts.firstMatch.waitForExistence(timeout: 8))
        for draft in drafts.allElementsBoundByIndex { tap(draft.identifier) }
        tap("batch.export")
        let count = app.staticTexts["results.count"]
        XCTAssertTrue(count.waitForExistence(timeout: 25))
        XCTAssertEqual(count.label, "Files exported: 2")
        XCTAssertTrue(button("results.shareAll").exists)
    }

    func testSelectionRoundTripCreatesIndependentDraft() {
        launch(["-fixture", "-code"], token: "fixture")
        XCTAssertTrue(app.staticTexts["code.range"].waitForExistence(timeout: 18))
        tap("code.apply")
        XCTAssertEqual(app.staticTexts["editor.duration"].label, "46.20")
        tap("editor.home")
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "home.draft.")).count, 2)
    }

    func testBadSelectionCodeShowsError() {
        launch(["-fixture", "-code"], language: .english, token: "Instructions\nAudioTrim AC1:invalid")
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 15))
        XCTAssertTrue(alert.staticTexts["This selection code or file is invalid or from a newer version."].exists)
        alert.buttons["OK"].firstMatch.tap()
        XCTAssertEqual(app.staticTexts["editor.duration"].label, "48.20")
    }

    func testMergeDemoAudioAndExport() throws {
        launch(["-merge-fixture"], language: .english)
        tap("home.merge")
        XCTAssertTrue(app.staticTexts["merge.title"].waitForExistence(timeout: 15))
        let opening = app.staticTexts["Opening.wav"]
        let interview = app.staticTexts["Interview.wav"]
        XCTAssertTrue(opening.exists)
        XCTAssertTrue(interview.exists)
        XCTAssertLessThan(opening.frame.midY, interview.frame.midY)
        XCTAssertEqual(app.staticTexts["merge.duration"].label, "00:08.00")

        tap("merge.reorder")
        let first = app.cells.containing(.staticText, identifier: "Opening.wav").firstMatch
        let handle = first.buttons.matching(NSPredicate(format: "label BEGINSWITH[c] %@", "Reorder")).firstMatch
        let start = handle.exists ? handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            : first.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5))
        let distance = interview.frame.maxY + 16 - opening.frame.midY
        start.press(forDuration: 0.25, thenDragTo: start.withOffset(CGVector(dx: 0, dy: distance)))
        if interview.frame.midY >= opening.frame.midY {
            let again = handle.exists ? handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                : first.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5))
            again.press(forDuration: 1.0, thenDragTo: again.withOffset(CGVector(dx: 0, dy: interview.frame.maxY + 24 - opening.frame.midY)))
        }
        tap("merge.reorder")
        XCTAssertLessThan(interview.frame.midY, opening.frame.midY)

        tap("0.5")
        XCTAssertEqual(app.staticTexts["merge.duration"].label, "00:08.50")
        try shot("paid-02-merge")
        tap("merge.export")
        let saved = app.staticTexts["result.saved"]
        XCTAssertTrue(saved.waitForExistence(timeout: 25))
        XCTAssertTrue(saved.label.contains("M4A"))
        XCTAssertTrue(button("result.share").exists)
    }

    func testRemoveMiddleNudgeUndoAndSearchForExport() {
        launch(["-open-fixture"], language: .english)
        XCTAssertTrue(app.staticTexts["editor.title"].waitForExistence(timeout: 15))
        tap("editor.removeMiddle")
        let prior = app.staticTexts["editor.start"].label
        tap("editor.start.forward")
        XCTAssertNotEqual(app.staticTexts["editor.start"].label, prior)
        tap("editor.undo")
        XCTAssertEqual(app.staticTexts["editor.start"].label, prior)
        tap("editor.preview")
        XCTAssertTrue(button("editor.preview").waitForExistence(timeout: 8))
        tap("editor.export")
        XCTAssertTrue(app.staticTexts["result.saved"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["result.size"].exists)
        tap("result.close")
        tap("editor.home")
        tap("home.catalog")
        let search = app.textFields["catalog.search"]
        XCTAssertTrue(search.waitForExistence(timeout: 8))
        search.tap()
        search.typeText("M4A")
        let original = firstButton(withPrefix: "catalog.original.")
        XCTAssertTrue(original.waitForExistence(timeout: 8))
        tap(original.identifier)
        XCTAssertTrue(app.staticTexts["editor.title"].waitForExistence(timeout: 8))
    }

    func testReceivedRecipeAddsAnotherEntryAndCanBeUsed() {
        launch(["-open-fixture", "-recipe-fixture", "-open-recipe"], language: .english)
        XCTAssertTrue(button("recipe.add").waitForExistence(timeout: 20))
        tap("recipe.add")
        XCTAssertTrue(button("recipe.import").waitForExistence(timeout: 10))
        let recipes = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "recipe.share."))
        XCTAssertEqual(recipes.count, 3)
        tap("recipes.close")
        XCTAssertTrue(app.staticTexts["editor.title"].waitForExistence(timeout: 15))
        tap("editor.myTrim")
        let item = firstButton(withPrefix: "recipe.use.")
        XCTAssertTrue(item.waitForExistence(timeout: 10))
        tap(item.identifier)
        XCTAssertEqual(app.staticTexts["editor.duration"].label, "46.20")
    }

    func testSavedRingtonePresetMakesThirtySecondCopy() {
        launch(["-open-fixture", "-recipe-fixture"], language: .english)
        XCTAssertTrue(app.staticTexts["editor.title"].waitForExistence(timeout: 15))
        tap("editor.format")
        tap("format.recipes")
        let item = firstButton(withPrefix: "recipe.use.")
        XCTAssertTrue(item.waitForExistence(timeout: 10))
        tap(item.identifier)
        tap("editor.export")
        XCTAssertTrue(app.staticTexts["result.saved"].waitForExistence(timeout: 25))
        tap("result.ringtoneCard")
        XCTAssertTrue(button("card.share").waitForExistence(timeout: 10))
    }

    func testReviewIsRequestedAfterSuccessfulEditAndOnlyOncePerVersion() {
        launch(["-open-fixture", "-verify-review"], language: .english)
        XCTAssertTrue(app.staticTexts["editor.title"].waitForExistence(timeout: 15))
        let review = app.staticTexts["debug.reviewAttempt"]
        XCTAssertFalse(review.exists)
        tap("editor.removeMiddle")
        tap("editor.export")
        XCTAssertTrue(app.staticTexts["result.saved"].waitForExistence(timeout: 25))
        XCTAssertFalse(review.exists)
        tap("result.close")
        XCTAssertFalse(review.exists)
        tap("editor.home")
        XCTAssertTrue(review.waitForExistence(timeout: 8))
        XCTAssertEqual(review.label, "1")
        app.terminate()
        launch(["-verify-review"], language: .english, reset: false)
        XCTAssertTrue(button("home.import").waitForExistence(timeout: 8))
        let appeared = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true"), object: review)
        XCTAssertEqual(XCTWaiter.wait(for: [appeared], timeout: 2), .timedOut)
    }

    func testStoreScreenshots() throws {
        for language in StoreLanguage.allCases {
            launch(["-fixture", "-recipe-fixture"], language: language)
            let prefix = "store-\(language.rawValue)-"
            XCTAssertTrue(firstButton(withPrefix: "home.draft.").waitForExistence(timeout: 15))
            try shot(prefix + "02-home")
            openDraft()
            tap("editor.preset.both")
            XCTAssertEqual(app.staticTexts["editor.duration"].label, "46.20")
            try shot(prefix + "01-quick-trim")
            tap("wave.zoomIn")
            XCTAssertTrue(app.staticTexts["wave.level"].waitForExistence(timeout: 8))
            try shot(prefix + "03-waveform")
            tap("editor.export")
            XCTAssertTrue(app.staticTexts["result.saved"].waitForExistence(timeout: 25))
            try shot(prefix + "04-export")
            tap("result.card")
            XCTAssertTrue(app.staticTexts["card.title"].waitForExistence(timeout: 12))
            try shot(prefix + "05-share-card")
            tap("card.close")
            tap("wave.zoomOut")
            tap("editor.preset.all")
            tap("editor.removeMiddle")
            XCTAssertFalse(button("editor.loopStart").exists)
            app.scrollViews.firstMatch.swipeDown()
            try shot(prefix + "06-remove-middle")
            tap("editor.home")
            tap("home.recipes")
            XCTAssertTrue(firstButton(withPrefix: "recipe.share.").waitForExistence(timeout: 12))
            try shot(prefix + "07-my-presets")
            app.terminate()
        }
    }
}
