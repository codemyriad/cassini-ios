import XCTest

/// The README's screenshots, taken by `scripts/screenshots.sh` on an iPhone and an iPad in light and dark. Every shot
/// starts from a named seed (`--seed`), under the UI-test launch's fixed clock (Thursday 8 October 2026, 09:41) and its
/// language and region (en_US, or `CASSINI_SCREENSHOT_LANGUAGE` / `CASSINI_SCREENSHOT_REGION`), and is attached under
/// the file name the script saves it as. The script sets the appearance and the status bar; the tests skip in an
/// ordinary run (`CASSINI_SCREENSHOTS` unset), so `scripts/test.sh` never changes the device under the other tests.
/// The order of Android's README comes first (library, read and listen, transcribing, name a speaker, settings), then
/// the iOS screens.
final class ScreenshotTests: XCTestCase {
    private static let fixture = "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"
    private static let processing = "CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC"

    private var environment: [String: String] { ProcessInfo.processInfo.environment }

    override func setUpWithError() throws {
        try XCTSkipUnless(environment["CASSINI_SCREENSHOTS"] == "1", "run by scripts/screenshots.sh")
        continueAfterFailure = false
    }

    // MARK: - iPhone, in the order of Android's README

    @MainActor func test01Library() throws {
        let app = try launchPhone(["--seed", "search"])
        XCTAssertTrue(row(app, "Notes from the design review").waitForExistence(within: 5))
        capture("01-library")
    }

    /// The fixture note with its word times (the reading seed), paused at the start with its first word active.
    @MainActor func test02ReadAndListen() throws {
        let app = try launchPhone(["--seed", "reading", "--open-fixture", Self.fixture])
        XCTAssertTrue(app.staticTexts["noteTitle"].waitForExistence(within: 10))
        waitForInitialPosition(app)
        capture("02-read-and-listen")
    }

    @MainActor func test03Transcribing() throws {
        let app = try launchPhone(["--seed", "processing", "--open-fixture", Self.processing])
        // Reports advance the injected uptime, so the compact strip's ETA follows the synthetic pace.
        let details = app.buttons["transcribingDetails"]
        XCTAssertTrue(details.wait(until: NSPredicate(format: "label CONTAINS %@", "min"), within: 15), details.label)
        XCTAssertTrue(element(app, containing: "agenda").waitForExistence(within: 10), "the draft so far shows")
        // The draft follows its end as it arrives; back at its start, its header shows under the status strip.
        let parts = app.descendants(matching: .any).matching(identifier: "draftTranscript")
        let header = parts.element(boundBy: 0)
        let viewport = app.scrollViews.containing(.any, identifier: "draftTranscript").firstMatch
        XCTAssertTrue(viewport.waitForExistence(within: 10))
        XCTAssertTrue(viewport.scroll(up: false, attempts: 3) {
            guard let frame = (try? header.snapshot())?.frame, !frame.isEmpty, !frame.isInfinite else { return false }
            // A static heading has no activation point; require full visibility inside the draft viewport.
            return viewport.frame.intersection(app.windows.firstMatch.frame).contains(frame)
        })
        capture("03-transcribing")
    }

    /// Name a speaker on the speakers seed: the second speaker is still "Speaker 2", and the saved voice "Sam Rivera"
    /// may be them.
    @MainActor func test04NameASpeaker() throws {
        let app = try launchPhone(["--seed", "speakers", "--open-fixture", Self.fixture])
        // The second passage is Speaker 2's.
        let header = app.buttons["speakerHeader-w1"]
        XCTAssertTrue(header.waitForExistence(within: 10))
        header.tap()
        let field = app.textFields["speakerNameField"]
        XCTAssertTrue(field.waitForExistence(within: 5))
        // Picking the likely saved voice fills in the name.
        let samRivera = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Sam Rivera")).firstMatch
        XCTAssertTrue(samRivera.waitForExistence(within: 5))
        samRivera.tap()
        XCTAssertTrue(field.wait(until: NSPredicate(format: "value == %@", "Sam Rivera"), within: 5))
        capture("04-name-a-speaker")
    }

    @MainActor func test05Settings() throws {
        XCUIDevice.shared.orientation = .portrait
        let app = launch(["--seed", "library"])
        app.buttons["settingsButton"].tap()
        XCTAssertTrue(app.buttons["transcriptionRow"].waitForExistence(within: 5), "Settings shows")
        XCTAssertTrue(app.waitForSettingsPage("map"),
                      "Settings finishes loading model and language availability before capture")
        capture("05-settings")
    }

    @MainActor func test22TranscriptionSettings() throws {
        try captureSettingsPage("transcriptionRow", name: "22-transcription-settings", arguments: ["--d78", "--d78-capable"])
    }

    @MainActor func test23SpeakerSettings() throws {
        try captureSettingsPage("speakersRow", name: "23-speaker-settings")
    }

    @MainActor func test24AboutSettings() throws {
        try captureSettingsPage("aboutRow", name: "24-about-settings")
    }

    @MainActor func test25BackupSettings() throws {
        try captureSettingsPage("backupRow", name: "25-backup-settings")
    }

    @MainActor func test26BackupDetails() throws {
        let app = try launchPhone(["--seed", "voices"])
        app.buttons["settingsButton"].tap()
        XCTAssertTrue(app.waitForSettingsPage("map"))
        app.buttons["backupRow"].tap()
        XCTAssertTrue(app.waitForSettingsPage("backup"))
        let detail = app.buttons["backupInfoRow"]
        app.scroll { detail.exists && detail.isHittable }
        detail.tap()
        XCTAssertTrue(app.descendants(matching: .any)["backupInfo"].waitForExistence(within: 15))
        capture("26-backup-details")
    }

    @MainActor func test27BackupNotice() throws {
        let app = try launchPhone(["--seed", "library"])
        XCTAssertTrue(app.buttons["backupNoticeDismiss"].waitForExistence(within: 15))
        capture("27-backup-notice")
    }

    @MainActor func test28FirstRun() throws {
        XCUIDevice.shared.orientation = .portrait
        let app = launch([])
        XCTAssertTrue(app.staticTexts["heroTitle"].waitForExistence(within: 15))
        capture("28-first-run")
    }

    @MainActor func test31FirstRunLargestText() throws {
        XCUIDevice.shared.orientation = .portrait
        let app = launch(["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        XCTAssertTrue(app.staticTexts["heroTitle"].waitForExistence(within: 15))
        _ = app.scrolledLibraryElement(app.staticTexts["heroPrivacy"], description: "first-run privacy")
        capture("31-first-run-largest-text")
    }

    @MainActor func test29VoicesQuestion() throws {
        let app = try launchPhone(["--seed", "speakers", "--open-fixture", Self.fixture, "--ask-voices"])
        XCTAssertTrue(app.staticTexts["voicesQuestionTitle"].waitForExistence(within: 15))
        let footer = app.staticTexts["voicesQuestionChangeLater"]
        var previous: CGRect?
        XCTAssertTrue(poll(within: 15) {
            guard let frame = (try? footer.snapshot())?.frame, app.frame.contains(frame) else { return false }
            defer { previous = frame }
            return frame == previous
        })
        capture("29-voices-question")
    }

    @MainActor func test30ModelDownload() throws {
        let app = try launchPhone(["--seed", "library", "--open-fixture", "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB",
                                   "--models-missing", "--parakeet"])
        XCTAssertTrue(app.buttons["Transcribe"].waitForExistence(within: 15))
        app.buttons["Transcribe"].tap()
        XCTAssertTrue(app.staticTexts["modelDownloadTitle"].waitForExistence(within: 15))
        let primary = app.buttons["modelDownloadPrimary"]
        var previous: CGRect?
        XCTAssertTrue(poll(within: 15) {
            guard primary.exists, primary.isHittable,
                  let frame = (try? primary.snapshot())?.frame, app.frame.contains(frame) else { return false }
            defer { previous = frame }
            return frame == previous
        })
        capture("30-model-download")
    }

    @MainActor func test32LibraryLargestText() throws {
        let app = try launchPhone(["--seed", "search"] + Self.largestText)
        // The top row: at this size the older ones are below the fold.
        XCTAssertTrue(row(app, "A quieter kind of productivity").waitForExistence(within: 15))
        capture("32-library-largest-text")
    }

    @MainActor func test33ReadAndListenLargestText() throws {
        let app = try launchPhone(["--seed", "brandSpeakers", "--open-fixture", Self.fixture] + Self.largestText)
        XCTAssertTrue(app.staticTexts["noteTitle"].waitForExistence(within: 15))
        waitForInitialPosition(app)
        capture("33-read-and-listen-largest-text")
    }

    /// The long-press menu of a meeting in the Library.
    @MainActor func test34MeetingLongPressMenu() throws {
        let app = try launchPhone(["--seed", "brandSpeakers"])
        let note = row(app, "Community garden planning")
        XCTAssertTrue(note.waitForExistence(within: 15))
        note.press(forDuration: 1)
        captureSettledMenu("34-meeting-long-press-menu", app)
    }

    /// The "…" menu (Share and more) of an open meeting with named speakers.
    @MainActor func test35MeetingMoreMenu() throws {
        let app = try launchPhone(["--seed", "brandSpeakers", "--open-fixture", Self.fixture])
        XCTAssertTrue(app.staticTexts["noteTitle"].waitForExistence(within: 10))
        waitForInitialPosition(app)
        app.buttons["noteActions"].tap()
        captureSettledMenu("35-meeting-more-menu", app)
    }

    private static let largestText = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]

    /// Waits for an open menu (its Export item) to stop moving, then captures it.
    @MainActor private func captureSettledMenu(_ name: String, _ app: XCUIApplication) {
        let item = app.buttons["exportOpen"]
        var last: CGRect?
        XCTAssertTrue(poll(within: 15) {
            guard item.exists && item.isHittable else { return false }
            let frame = item.frame
            defer { last = frame }
            return frame == last
        }, "the menu has settled")
        capture(name)
    }

    @MainActor private func captureSettingsPage(_ id: String, name: String, arguments: [String] = []) throws {
        let app = try launchPhone(["--seed", "voices"] + arguments)
        app.buttons["settingsButton"].tap()
        let button = app.buttons[id]
        app.scroll { button.exists && button.isHittable && app.frame.contains(button.frame) }
        XCTAssertTrue(button.waitForExistence(within: 15))
        let mapTitle = app.navigationBars.firstMatch.identifier
        button.tap()
        let page = String(id.dropLast(3))
        // The localized destination title must replace Settings before capture.
        XCTAssertTrue(app.navigationBars.matching(NSPredicate(format: "identifier != %@", mapTitle))
            .firstMatch.waitForExistence(within: 15))
        XCTAssertTrue(app.waitForSettingsPage(page))
        capture(name)
    }

    // MARK: - iPhone, iOS screens

    /// The fake microphone of the recording seed, held at 24:07 after 7 s of speech-like levels.
    @MainActor func test06Recording() throws {
        let app = try launchPhone(["--seed", "recording", "--capture-held"])
        app.buttons["recordButton"].tap()
        XCTAssertTrue(app.buttons["pauseResumeRecording"].waitForEnabled(within: 8))
        // The timer's value is spoken in the app's language: "24 minutes, 7 seconds".
        let held = NSPredicate(format: "value BEGINSWITH '24 ' AND value CONTAINS ' 7 '")
        XCTAssertTrue(app.staticTexts["recordingTimer"].wait(until: held, within: 10), "the capture holds")
        capture("06-recording")
    }

    @MainActor func test07Search() throws {
        let app = try launchPhone(["--seed", "search"])
        let search = app.textFields["librarySearch"]
        search.tap()
        // Search on the keyboard submits the query and hides the keyboard while keeping results open.
        search.typeText("Thursday\n")
        XCTAssertTrue(row(app, "Garden plans for the spring").waitForExistence(within: 5))
        XCTAssertTrue(row(app, "Notes from the design review").waitForNonExistence(within: 5))
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(within: 5))
        capture("07-search")
    }

    @MainActor func test08RecentlyDeleted() throws {
        let app = try launchPhone(["--seed", "trash"])
        app.openRecentlyDeleted()
        XCTAssertTrue(app.staticTexts["Old interview draft"].waitForExistence(within: 5))
        capture("08-recently-deleted")
    }

    @MainActor func test09SavedVoices() throws {
        let app = try launchPhone(["--seed", "voices"])
        app.buttons["settingsButton"].tap()
        XCTAssertTrue(app.buttons["transcriptionRow"].waitForExistence(within: 5), "Settings shows")
        let savedVoices = app.buttons["savedVoicesRow"]
        app.scroll(attempts: 6) { savedVoices.exists && savedVoices.isHittable }
        savedVoices.tap()
        XCTAssertTrue(element(app, containing: "Giulia Conti").waitForExistence(within: 5))
        capture("09-saved-voices")
    }

    @MainActor func test10NoteExport() throws {
        let app = try launchPhone(["--seed", "reading", "--open-fixture", Self.fixture])
        XCTAssertTrue(app.staticTexts["noteTitle"].waitForExistence(within: 10))
        app.buttons["Share and more"].tap()
        app.buttons["exportOpen"].tapWhenSettled()
        XCTAssertTrue(app.buttons["exportConfirm"].waitForExistence(within: 15))
        XCTAssertTrue(app.buttons["exportChoice-markdown"].waitForExistence(within: 15))
        XCTAssertFalse(app.buttons["exportMoreFormats"].exists)
        captureExportMenu("10-note-export", app)
        let vtt = app.buttons["exportChoice-vtt"]
        XCTAssertTrue(app.collectionViews["exportFormats"].scroll(attempts: 4) { vtt.exists })
    }

    @MainActor func test11LibraryExport() throws {
        let app = try launchPhone(["--seed", "reading"])
        let note = row(app, "A quieter kind of productivity")
        XCTAssertTrue(note.waitForExistence(within: 5))
        note.press(forDuration: 1)
        app.buttons["exportOpen"].tapWhenSettled()
        captureExportMenu("11-library-export", app)
    }

    /// Opens the real destructive confirmation without accepting it or deleting anything.
    @MainActor func test12DeleteDialog() throws {
        let app = try launchPhone(["--seed", "trash"])
        app.openRecentlyDeleted()
        XCTAssertTrue(app.staticTexts["Old interview draft"].waitForExistence(within: 5))
        app.buttons["Empty"].tapWhenSettled()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(within: 5))
        XCTAssertTrue(alert.buttons["Delete"].exists)
        capture("12-delete-dialog")
        alert.buttons["Cancel"].tapWhenSettled()
        XCTAssertTrue(app.staticTexts["Old interview draft"].waitForExistence(within: 5))
    }

    @MainActor func test13ErrorLine() throws {
        let app = try launchPhone(["--seed", "brandSpeakers", "--open-fixture", "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF"])
        XCTAssertTrue(app.staticTexts["noteTitle"].waitForExistence(within: 10))
        let failure = app.descendants(matching: .any)["banner.TX_FAILED"]
        XCTAssertTrue(failure.waitForExistence(within: 10), "the real failed-note banner shows its error line")
        capture("13-error-line")
    }

    @MainActor func test14SuccessBadge() throws {
        let app = try launchPhone(["--seed", "brandSpeakers"])
        let completed = row(app, "Community garden planning")
        XCTAssertTrue(completed.waitForExistence(within: 5))
        XCTAssertTrue(completed.wait(until: NSPredicate(format: "label CONTAINS[c] 'transcribed'"), within: 5),
                      "the completed row retains its spoken state without a visual done chip")
        capture("14-success-badge")
    }

    @MainActor func test15SevenSpeakerMeeting() throws {
        let app = try launchPhone(["--seed", "brandSpeakers", "--open-fixture", Self.fixture])
        XCTAssertTrue(app.staticTexts["noteTitle"].waitForExistence(within: 10))
        waitForInitialPosition(app)
        XCTAssertTrue(app.buttons["headerSpeaker-brand-0"].waitForExistence(within: 5))
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "headerSpeaker-")).count, 7)
        capture("15-seven-speaker-meeting")
    }

    /// The actual Speakers sheet shows an unnamed first speaker reserving slot zero, plus six named speakers.
    @MainActor func test16SevenSpeakerColours() throws {
        let app = try launchPhone(["--seed", "brandSpeakers", "--open-fixture", Self.fixture])
        app.openNoteSpeakers()
        XCTAssertTrue(app.buttons["speaker-brand-0"].waitForExistence(within: 5))
        let last = app.buttons["speaker-brand-6"]
        XCTAssertTrue(app.scroll(attempts: 6) { last.exists && last.isHittable })
        XCTAssertTrue(app.buttons["speaker-brand-0"].isHittable, "all seven speaker rows fit together")
        capture("16-seven-speaker-colours")
    }

    @MainActor private func captureExportMenu(_ name: String, _ app: XCUIApplication) {
        let item = app.buttons["exportChoice-cassiniFile"]
        var last: CGRect?
        XCTAssertTrue(poll(within: 15) {
            guard item.exists && item.isHittable else { return false }
            let frame = item.frame
            defer { last = frame }
            return frame == last
        }, "the export sheet has settled")
        capture(name)
    }

    @MainActor func test17StatusBadges() throws {
        let app = try launchPhone(["--badge-gallery"])
        XCTAssertTrue(app.descendants(matching: .any)["badge-gallery-8"].waitForExistence(within: 15))
        capture("17-status-badges")
    }

    @MainActor func test18MeetingFind() throws {
        let app = try launchPhone(["--seed", "reading", "--open-fixture", Self.fixture])
        waitForInitialPosition(app)
        app.buttons["searchTranscript"].tap()
        let field = app.textFields["transcriptSearch"]
        XCTAssertTrue(field.waitForExistence(within: 5))
        field.typeText("attention")
        XCTAssertTrue(app.staticTexts["searchCounter"].wait(until: NSPredicate(format: "label == '1 of 1'"), within: 5))
        capture("18-meeting-find")
    }

    @MainActor func test19MeetingScrolled() throws {
        let app = try launchPhone(["--seed", "long", "--open-fixture", "11111111-1111-1111-1111-111111111111"])
        waitForInitialPosition(app)
        let compact = app.staticTexts["noteCompactTitle"]
        XCTAssertTrue(app.scroll(attempts: 8) {
            compact.exists && compact.isHittable && !app.staticTexts["noteTitle"].isHittable
        })
        XCTAssertEqual(compact.label, "Three hour workshop")
        capture("19-meeting-scrolled")
    }

    @MainActor func test20LibraryScrolled() throws {
        let app = try launchPhone(["--seed", "statuses"] + DeviceUnderTest.workingSpeech)
        let search = app.textFields["librarySearch"]
        XCTAssertTrue(search.waitForExistence(within: 15))
        let searchFrame = search.frame
        _ = app.scrolledLibraryRow("Quiet room")
        XCTAssertTrue(app.windows.firstMatch.frame.contains(search.frame), "the pinned field stays fully visible")
        XCTAssertEqual(search.frame, searchFrame, "the search capsule stays pinned while the list scrolls")
        capture("20-library-scrolled")
    }

    @MainActor func test21OneSpeakerRow() throws {
        let app = try launchPhone(["--seed", "oneSpeaker"])
        let solo = row(app, "Solo planning")
        XCTAssertTrue(solo.waitForExistence(within: 15))
        XCTAssertTrue(solo.wait(until: NSPredicate(format: "label CONTAINS[c] 'transcribed' AND label CONTAINS '1 speaker'"), within: 5))
        capture("21-one-speaker-row")
    }

    // MARK: - iPad

    @MainActor func testSplitViewLandscape() throws {
        let app = try launchPad(orientation: .landscapeLeft)
        capture("01-split-landscape")
        XCTAssertTrue(app.textFields["librarySearch"].isHittable, "the library shows beside the note")
    }

    @MainActor func testSplitViewPortrait() throws {
        let app = try launchPad(orientation: .portrait)
        capture("02-split-portrait")
        XCTAssertTrue(app.staticTexts["noteTitle"].isHittable)
    }

    // MARK: - Helpers

    /// The launch arguments of the language and region the screenshots are taken in.
    private var localeArguments: [String] {
        let language = environment["CASSINI_SCREENSHOT_LANGUAGE"] ?? "en"
        let region = environment["CASSINI_SCREENSHOT_REGION"] ?? "en_US"
        return ["-AppleLanguages", "(\(language))", "-AppleLocale", region]
    }

    @MainActor private func launch(_ arguments: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--reset-test-data"] + arguments + localeArguments
        app.launchAndWait()
        // One wait for either screen: waiting for the Library first cost a fixture launch its whole limit.
        // First run hides librarySearch until the first meeting exists, showing heroTitle instead.
        let search = app.textFields["librarySearch"], hero = app.staticTexts["heroTitle"], title = app.staticTexts["noteTitle"]
        XCTAssertTrue(poll(within: max(15, uiWaitFloor)) {
            search.exists || hero.exists || title.exists || app.descendants(matching: .any)["badgeGallery"].exists
        })
        return app
    }

    @MainActor private func launchPhone(_ arguments: [String]) throws -> XCUIApplication {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "an iPhone screenshot")
        XCUIDevice.shared.orientation = .portrait
        return launch(arguments)
    }

    /// The fixture note beside the Library, whose reading seed fills the sidebar, paused at its start.
    @MainActor private func launchPad(orientation: UIDeviceOrientation) throws -> XCUIApplication {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "an iPad screenshot")
        XCUIDevice.shared.orientation = orientation
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        let app = launch(["--seed", "reading", "--open-fixture", Self.fixture])
        XCTAssertTrue(app.staticTexts["noteTitle"].waitForExistence(within: 10))
        XCTAssertTrue(row(app, "Garden plans for the spring").waitForExistence(within: 5))
        waitForInitialPosition(app)
        return app
    }

    @MainActor private func waitForInitialPosition(_ app: XCUIApplication) {
        // Capturing just after tapping skipForward caught its transient pressed tint. Use an untouched player.
        let position = app.descendants(matching: .any)["playbackPosition"]
        XCTAssertTrue(position.wait(until: NSPredicate(format: "value BEGINSWITH %@", "00:00"), within: 5))
    }

    @MainActor private func row(_ app: XCUIApplication, _ title: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
    }

    @MainActor private func element(_ app: XCUIApplication, containing text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    /// The whole screen, status bar included, under the name `scripts/screenshots.sh` saves it as. A landscape
    /// screenshot comes as portrait pixels with an orientation tag, which is drawn into the pixels here so the saved
    /// PNG is landscape whatever reads or strips its metadata.
    @MainActor private func capture(_ name: String) {
        let attachment = XCTAttachment(image: upright(XCUIScreen.main.screenshot().image))
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func upright(_ image: UIImage) -> UIImage {
        guard image.imageOrientation != .up else { return image }
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        return UIGraphicsImageRenderer(size: image.size, format: format).image { _ in image.draw(at: .zero) }
    }
}
