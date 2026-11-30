import XCTest

/// Drives the real app on real focus-pull footage. Fixtures come from `STACKANT_FIXTURES`
/// (default /private/tmp/gui; tests skip when they are missing). Each test works on its own copy.
///
///     cd /private/tmp/gui && mkdir -p src batch frames
///     cp ".../Vid_26-04-22 151120.mp4" src/A.mp4      # 935 frames, 1920x1080
///     ffmpeg -i src/A.mp4 -t 10 -c copy batch/A10.mp4
///     ffmpeg -i ".../Vid_26-04-22 152302.mp4" -t 10 -c copy batch/B10.mp4
///     cd frames && ffmpeg -i ".../Vid_26-04-22 152302.mp4" -vf "select='not(mod(n\,10))'" \
///         -fps_mode vfr -start_number 0 frame_%05d.tif   # 77 YCbCr TIFFs, the Python app's format
@MainActor
final class StackAntUITests: XCTestCase {
    private var app: XCUIApplication!
    private var work: URL!
    /// The app's temp folder: the same per-user folder as this unsandboxed runner's.
    private let tempRoot = FileManager.default.temporaryDirectory
    private var preexistingDirs: Set<String> = []

    private static let fixtures = URL(
        fileURLWithPath: ProcessInfo.processInfo.environment["STACKANT_FIXTURES"] ?? "/private/tmp/gui",
        isDirectory: true)

    override func setUp() async throws {
        continueAfterFailure = false
        let fm = FileManager.default
        work = Self.fixtures.appending(path: "ui/\(name.filter { $0.isLetter || $0.isNumber })-\(UUID().uuidString.prefix(6))")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        app?.terminate()
        if let work { try? FileManager.default.removeItem(at: work) }
    }

    // MARK: Helpers

    private func fixture(_ path: String, as name: String? = nil) throws -> URL {
        let source = Self.fixtures.appending(path: path)
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw XCTSkip("Missing fixture \(source.path)")
        }
        let target = work.appending(path: name ?? source.lastPathComponent)
        try FileManager.default.copyItem(at: source, to: target)
        return target
    }

    private func launch(input: URL? = nil, appearance: String = "light", extra: [String] = []) {
        app = XCUIApplication()
        var args = ["-StackAntUITest", "YES", "-ApplePersistenceIgnoreState", "YES", "-StackAntAppearance", appearance]
        if let input { args += ["-StackAntUITestInput", input.path] }
        app.launchArguments = args + extra
        preexistingDirs = Set(stackDirs())
        app.launch()
        app.activate()
    }

    private func element(_ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    private func button(_ id: String) -> XCUIElement {
        app.buttons[id].firstMatch
    }

    @discardableResult
    private func wait(_ timeout: TimeInterval, _ what: String, file: StaticString = #filePath, line: UInt = #line,
                      until condition: @escaping () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        dumpState(what)
        XCTFail("Timed out after \(Int(timeout)) s waiting for \(what)", file: file, line: line)
        return false
    }

    /// Accessibility tree and work-folder listing at a failure, kept outside the deleted work folder.
    private func dumpState(_ what: String) {
        let dir = Self.fixtures.appending(path: "dumps", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let listing = (FileManager.default.enumerator(atPath: work.path)?.allObjects as? [String] ?? []).prefix(50)
        let text = "waiting for: \(what)\nwork: \(listing.joined(separator: "\n"))\n\n\(app.debugDescription)"
        try? text.write(to: dir.appending(path: "\(name.filter { $0.isLetter }).txt"), atomically: true, encoding: .utf8)
        try? XCUIScreen.main.screenshot().pngRepresentation
            .write(to: dir.appending(path: "\(name.filter { $0.isLetter }).png"))
    }

    private func waitForReady(_ timeout: TimeInterval = 240) {
        let stack = button("toolbar.stack")
        XCTAssertTrue(stack.waitForExistence(timeout: timeout), "scores never arrived")
        wait(30, "Stack enabled") { stack.isEnabled }
    }

    /// Clicks `target` until `condition` holds. The view HUD morphs in on glass when a result
    /// appears and a click during the morph can miss; re-clicking a segment is idempotent, so a
    /// retry replaces a fixed sleep that was either too short or wasted time.
    private func click(_ target: XCUIElement, until what: String, timeout: TimeInterval = 30,
                       file: StaticString = #filePath, line: UInt = #line, condition: @escaping () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if target.exists && target.isHittable { target.click() }
            let retry = Date().addingTimeInterval(2)
            while Date() < min(retry, deadline) {
                if condition() { return }
                RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            }
        }
        wait(0.5, what, file: file, line: line, until: condition)
    }

    private var previewLabel: String {
        let image = element("preview.image")
        return image.exists ? image.label : ""
    }

    private func keptCount() -> (kept: Int, total: Int)? {
        let text = element("inspector.keptCount")
        guard text.exists else { return nil }
        let raw = (text.value as? String).flatMap { $0.isEmpty ? nil : $0 } ?? text.label
        let parts = raw.split(separator: " ")
        guard parts.count == 3, let k = Int(parts[0]), let t = Int(parts[2]) else { return nil }
        return (k, t)
    }

    private func stackDirs() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: tempRoot.path)) ?? []
        return names.filter { $0.hasPrefix("stackant_") && !preexistingDirs.contains($0) }
    }

    // MARK: (a) video → extract → stack → export

    func testVideoExtractStackExport() throws {
        let video = try fixture("src/A.mp4")
        launch(input: video)

        let extract = button("toolbar.extract")
        XCTAssertTrue(extract.waitForExistence(timeout: 30))
        extract.click()
        waitForReady()
        let counts = try XCTUnwrap(keptCount())
        XCTAssertEqual(counts.total, 935)
        XCTAssertGreaterThan(counts.kept, 0)

        button("toolbar.stack").click()
        wait(240, "the Pyramid result") { self.previewLabel == "Stacked result, Pyramid" }
        XCTAssertTrue(element("preview.resultFrameToggle").exists)

        let export = button("toolbar.export")
        wait(30, "Export enabled") { export.isEnabled }
        export.click()
        let tif = work.appending(path: "A_stacked.tif"), jpg = work.appending(path: "A_stacked.jpg")
        wait(60, "exported files") {
            FileManager.default.fileExists(atPath: tif.path) && FileManager.default.fileExists(atPath: jpg.path)
        }
        XCTAssertTrue(element("preview.status.reveal").waitForExistence(timeout: 10))
        let size = try FileManager.default.attributesOfItem(atPath: tif.path)[.size] as? Int ?? 0
        XCTAssertGreaterThan(size, 1920 * 1080 * 6, "16-bit RGB TIFF expected")
    }

    // MARK: (b) Compare + A/B toggle

    func testCompareRunsBothMethodsAndToggles() throws {
        let video = try fixture("src/A.mp4")
        launch(input: video)
        XCTAssertTrue(button("toolbar.extract").waitForExistence(timeout: 30))
        button("toolbar.extract").click()
        waitForReady()

        let compare = button("toolbar.compare")
        wait(30, "Compare enabled (focus-stack found)") { compare.isEnabled }
        compare.click()
        let picker = element("preview.methodPicker")
        XCTAssertTrue(picker.waitForExistence(timeout: 600), "Compare produced fewer than two results")
        wait(30, "Pyramid shown first") { self.previewLabel == "Stacked result, Pyramid" }

        click(picker.radioButtons["focus-stack"], until: "focus-stack result") {
            self.previewLabel == "Stacked result, focus-stack"
        }
        click(picker.radioButtons["Pyramid"], until: "back to Pyramid") { self.previewLabel == "Stacked result, Pyramid" }

        let toggle = element("preview.resultFrameToggle")
        click(toggle.radioButtons["Frame"], until: "input frame") { self.previewLabel.hasPrefix("Input frame ") }
        XCTAssertFalse(element("preview.methodPicker").exists, "method picker belongs to results only")
        click(toggle.radioButtons["Result"], until: "result again") { self.previewLabel == "Stacked result, Pyramid" }
    }

    // MARK: (c) Cancel during extraction

    func testCancelDuringExtractionRecovers() throws {
        let video = try fixture("src/A.mp4")
        launch(input: video)
        let extract = button("toolbar.extract")
        XCTAssertTrue(extract.waitForExistence(timeout: 30))
        extract.click()
        let cancel = button("toolbar.cancel")
        XCTAssertTrue(cancel.waitForExistence(timeout: 10))
        wait(10, "a work folder") { !self.stackDirs().isEmpty }
        cancel.click()

        XCTAssertTrue(extract.waitForExistence(timeout: 30), "Extract not reachable after Cancel")
        wait(10, "Extract enabled") { extract.isEnabled }
        XCTAssertFalse(button("toolbar.stack").exists)
        wait(15, "work folders removed") { self.stackDirs().isEmpty }

        // And the pipeline still works after the cancelled run.
        extract.click()
        waitForReady()
        XCTAssertEqual(keptCount()?.total, 935)
    }

    // MARK: (d) folder of ffmpeg YCbCr TIFFs

    func testYCbCrTIFFFolderLoadsAndStacks() throws {
        let folder = try fixture("frames", as: "frames")
        launch(input: folder)
        waitForReady()
        let counts = try XCTUnwrap(keptCount())
        XCTAssertEqual(counts.total, 77)
        XCTAssertGreaterThan(counts.kept, 0)
        wait(30, "a frame preview") { self.previewLabel.hasPrefix("Input frame ") }

        button("toolbar.stack").click()
        wait(240, "the Pyramid result") { self.previewLabel == "Stacked result, Pyramid" }
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Unreadable'")).firstMatch.exists)

        let toggle = element("preview.resultFrameToggle")
        click(toggle.radioButtons["Frame"], until: "input frame after toggling") { self.previewLabel.hasPrefix("Input frame ") }
        click(toggle.radioButtons["Result"], until: "result after toggling back") {
            self.previewLabel == "Stacked result, Pyramid"
        }

        // The HUD sits on glass; its buttons must still take clicks.
        let zoomOut = button("preview.zoomOut")
        XCTAssertFalse(zoomOut.isEnabled)
        click(button("preview.zoomIn"), until: "Zoom Out enabled after zooming in", timeout: 10) { zoomOut.isEnabled }
        click(button("preview.zoomFit"), until: "Zoom Out disabled at fit", timeout: 10) { !zoomOut.isEnabled }
    }

    // MARK: (e) Batch survives closing its window

    private var batchWindowQuery: XCUIElementQuery {
        app.windows.matching(NSPredicate(format: "title == 'Batch' OR identifier BEGINSWITH 'batch'"))
    }

    func testBatchKeepsRunningWhenWindowCloses() throws {
        let folder = work.appending(path: "batch", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["A10.mp4", "B10.mp4"] {
            let source = Self.fixtures.appending(path: "batch/\(name)")
            guard FileManager.default.fileExists(atPath: source.path) else { throw XCTSkip("Missing fixture \(source.path)") }
            try FileManager.default.copyItem(at: source, to: folder.appending(path: name))
        }
        launch(extra: ["-StackAntUITestBatchFolder", folder.path])

        app.typeKey("b", modifierFlags: [.command, .shift])
        let batchWindow = batchWindowQuery.firstMatch
        XCTAssertTrue(batchWindow.waitForExistence(timeout: 10))
        let run = batchWindow.buttons["batch.run"]
        XCTAssertTrue(run.waitForExistence(timeout: 10))
        wait(10, "Run enabled") { run.isEnabled }
        run.click()
        XCTAssertTrue(batchWindow.buttons["batch.cancel"].waitForExistence(timeout: 10), "batch did not start")

        batchWindow.typeKey("w", modifierFlags: .command)
        wait(10, "Batch window closed") { !self.batchWindowQuery.firstMatch.exists }

        RunLoop.current.run(until: Date().addingTimeInterval(2))
        app.typeKey("b", modifierFlags: [.command, .shift])
        let reopened = batchWindowQuery.firstMatch
        XCTAssertTrue(reopened.waitForExistence(timeout: 10))
        XCTAssertTrue(reopened.staticTexts["batch.row.A10.mp4"].exists || reopened.descendants(matching: .any)["batch.row.A10.mp4"].exists,
                      "queue lost after reopening")

        let outputs = ["A10_stacked.tif", "A10_stacked.jpg", "B10_stacked.tif", "B10_stacked.jpg"]
            .map { folder.appending(path: $0).path }
        wait(400, "both videos exported") { outputs.allSatisfy { FileManager.default.fileExists(atPath: $0) } }
        XCTAssertTrue(reopened.buttons["batch.run"].waitForExistence(timeout: 30), "batch never finished")
        for name in ["A10.mp4", "B10.mp4"] {
            let status = reopened.descendants(matching: .any)["batch.status.\(name)"].firstMatch
            XCTAssertTrue(status.exists)
            XCTAssertTrue(status.label.contains("Done") || status.debugDescription.contains("Done"),
                          "\(name): \(status.debugDescription)")
        }
    }

    // MARK: (g) Quit while a batch runs

    func testQuitDuringBatchAsksThenCancelsAndCleansUp() throws {
        let folder = work.appending(path: "batch", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["A10.mp4", "B10.mp4"] {
            let source = Self.fixtures.appending(path: "batch/\(name)")
            guard FileManager.default.fileExists(atPath: source.path) else { throw XCTSkip("Missing fixture \(source.path)") }
            try FileManager.default.copyItem(at: source, to: folder.appending(path: name))
        }
        launch(extra: ["-StackAntUITestBatchFolder", folder.path])

        app.typeKey("b", modifierFlags: [.command, .shift])
        let batchWindow = batchWindowQuery.firstMatch
        XCTAssertTrue(batchWindow.waitForExistence(timeout: 10))
        let run = batchWindow.buttons["batch.run"]
        XCTAssertTrue(run.waitForExistence(timeout: 10))
        wait(10, "Run enabled") { run.isEnabled }
        run.click()
        XCTAssertTrue(batchWindow.buttons["batch.cancel"].waitForExistence(timeout: 10), "batch did not start")
        wait(30, "a batch work folder") { !self.stackDirs().isEmpty }

        app.typeKey("q", modifierFlags: .command)
        let keep = app.buttons["Keep Running"].firstMatch
        XCTAssertTrue(keep.waitForExistence(timeout: 10), "no confirmation before quitting a running batch")
        keep.click()
        XCTAssertFalse(keep.waitForExistence(timeout: 2))
        XCTAssertNotEqual(app.state, .notRunning)
        XCTAssertTrue(batchWindow.buttons["batch.cancel"].exists, "Keep Running stopped the batch")

        app.typeKey("q", modifierFlags: .command)
        let quit = app.buttons["Quit and Cancel Batch"].firstMatch
        XCTAssertTrue(quit.waitForExistence(timeout: 10))
        quit.click()
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 60), "app did not quit after cancelling the batch")
        wait(10, "batch work folders removed on quit") { self.stackDirs().isEmpty }
        let partial = (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?
            .filter { $0.contains(".part.") } ?? []
        XCTAssertEqual(partial, [], "partial outputs left next to the videos")
    }

    // MARK: (f) manual toggle changes the kept count

    func testManualFrameToggleChangesKeptCount() throws {
        let folder = try fixture("frames", as: "frames")
        launch(input: folder)
        waitForReady()
        let before = try XCTUnwrap(keptCount())

        let row = button("frame.toggle.0")
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        let wasKept = row.label == "Kept"
        row.click()
        wait(10, "kept count to change") { self.keptCount()?.kept == before.kept + (wasKept ? -1 : 1) }
        XCTAssertEqual(button("frame.toggle.0").label, wasKept ? "Rejected" : "Kept")

        let reset = button("sidebar.resetOverrides")
        XCTAssertTrue(reset.waitForExistence(timeout: 5))
        reset.click()
        wait(10, "kept count restored") { self.keptCount()?.kept == before.kept }
        XCTAssertFalse(button("sidebar.resetOverrides").exists)
    }

    // MARK: Screenshots (only with STACKANT_SCREENSHOTS=1)

    func testWindowScreenshots() throws {
        guard ProcessInfo.processInfo.environment["STACKANT_SCREENSHOTS"] == "1" else {
            throw XCTSkip("Set STACKANT_SCREENSHOTS=1 (TEST_RUNNER_STACKANT_SCREENSHOTS=1) to write screenshots")
        }
        for appearance in ["light", "dark"] {
            let folder = work.appending(path: "shot-\(appearance)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let video = Self.fixtures.appending(path: "src/A.mp4")
            guard FileManager.default.fileExists(atPath: video.path) else { throw XCTSkip("Missing fixture \(video.path)") }
            let input = folder.appending(path: "Camponotus.mp4")
            try FileManager.default.copyItem(at: video, to: input)
            launch(input: input, appearance: appearance)
            XCTAssertTrue(button("toolbar.extract").waitForExistence(timeout: 30))
            button("toolbar.extract").click()
            waitForReady()
            button("frame.toggle.3").click()
            button("toolbar.stack").click()
            wait(240, "the Pyramid result") { self.previewLabel == "Stacked result, Pyramid" }
            RunLoop.current.run(until: Date().addingTimeInterval(1.5))  // let the HUD finish morphing in
            let png = app.windows.firstMatch.screenshot().pngRepresentation
            try png.write(to: Self.fixtures.appending(path: "app-\(appearance).png"))
            app.terminate()
        }
    }
}
