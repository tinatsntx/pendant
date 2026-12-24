import Foundation
import XCTest

/// Regression guards on Pause's app code, which can't be compiled or run on Linux. Its rules are in PendantModels
/// (`PrivatePauseTests`). These read the source and fail if a tap stops going through the marks' one queue, if Today loses
/// the button, if the screen stops saying that the Pendant keeps recording, or if a pause is removed without asking.
final class PauseSourceGuardTests: XCTestCase {
    private func source(_ name: String) throws -> String {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("App").appendingPathComponent(name)
        return try String(contentsOf: app, encoding: .utf8).replacingOccurrences(of: "\r\n", with: "\n")
    }

    private func section(_ text: String, from start: String, to end: String,
                         file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let lower = try XCTUnwrap(text.range(of: start), "Missing \(start)", file: file, line: line)
        let upper = try XCTUnwrap(text.range(of: end, range: lower.upperBound..<text.endIndex), "Missing \(end)", file: file, line: line)
        return String(text[lower.lowerBound..<upper.lowerBound])
    }

    private func offset(_ needle: String, in text: String, file: StaticString = #filePath, line: UInt = #line) throws -> Int {
        let range = try XCTUnwrap(text.range(of: needle), "Missing \(needle)", file: file, line: line)
        return text.distance(from: text.startIndex, to: range.lowerBound)
    }

    private func occurrences(of needle: String, in text: String) -> Int { text.components(separatedBy: needle).count - 1 }

    /// Pause, Resume and removing a pause use the same queue, write and derived-text removal as the Private switches, and a
    /// running pause is let go of only once its end is written.
    func testEveryPauseChangeGoesThroughTheMarksQueue() throws {
        let state = try source("KeeperHandoff.swift")
        for (name, call) in [("func pause() {", "switches.pause(at: now, marks: marks, pending: services.pendingMarks)"),
                             ("func resume() {", "switches.resume(at: now, marks: marks, pending: services.pendingMarks)")] {
            let body = try section(state, from: name, to: "\n    }\n")
            XCTAssertTrue(body.contains("privacyReadable, pauseTaps.accept(at: now)"), name)
            XCTAssertLessThan(try offset(call, in: body), try offset("changePause(change)", in: body), name)
        }
        XCTAssertTrue(state.contains("changeMark(.pause, value: change.starts, hold: nil, pause: change) { library in try change.write(to: library) }"))
        XCTAssertTrue(state.contains("changeMark(.finishedPause(pause), value: false, hold: nil) { library in try library.removePause(pause) }"))
        let change = try section(state, from: "private func changeMark(", to: "\n    }\n")
        let write = try offset("let failure = await Self.write(edit, to: library)", in: change)
        let written = try offset("switches.written(number, value, subject, failure: failure)", in: change)
        let finish = try offset("if let pause { switches.finish(pause, failure: failure, pending: services.pendingMarks) }", in: change)
        XCTAssertLessThan(write, written)
        XCTAssertLessThan(written, finish)
        XCTAssertLessThan(finish, try offset("reload()", in: change))
        XCTAssertTrue(change.contains("if pause != nil {"), "a pause's holds are never replaced or released at the tap")
    }

    /// The button is at the top of Today, also while the recording library can't open: a pause needs no archive.
    func testTodayAlwaysHasPause() throws {
        let tab = try source("RecordingsTab.swift")
        XCTAssertLessThan(try offset("PauseBar(openPauses: { path.append(Destination.pauses) })", in: tab),
                          try offset("TodayAskEntry(privacyRevision:", in: tab))
        XCTAssertTrue(tab.contains("KeeperLibraryUnavailable()\n                    .pauseBar(shown: section == .today)"))
        XCTAssertTrue(tab.contains("transcriptsUnavailable\n                    .pauseBar(shown: true)"))
        XCTAssertTrue(tab.contains("case .pauses:\n                            PausesView()"))
        XCTAssertEqual(occurrences(of: ".pauseBar(shown: tab == .today)", in: try source("PendantKeeperApp.swift")), 3)
    }

    /// Before and during a pause the screen says the Pendant keeps recording, and shows how long and any failure.
    func testTheScreenSaysThePendantKeepsRecording() throws {
        let views = try source("PauseViews.swift")
        let controls = try section(views, from: "struct PauseControls: View {", to: "\n}\n")
        XCTAssertTrue(controls.contains("Text(PauseWording.before)"))
        let running = try section(controls, from: "private func running(", to: "\n    }")
        XCTAssertTrue(running.contains("Text(PauseWording.keepsRecording)"))
        XCTAssertTrue(running.contains("PauseWording.length(pause.duration(at: .now()))"))
        XCTAssertTrue(running.contains("if let problem = state.pauseProblem {"))
        // The buttons stack when they don't fit, and there is none while Resume is being saved.
        XCTAssertLessThan(try offset("ViewThatFits(in: .horizontal)", in: running), try offset("TimelineView", in: running))
        let buttons = try section(controls, from: "private var buttons", to: "\n    }")
        XCTAssertLessThan(try offset("if state.pauseEnding {", in: buttons), try offset("Button(\"Resume\"", in: buttons))
        XCTAssertEqual(occurrences(of: "Text(PauseWording.keepsRecording)", in: views), 1)
        // A changed clock is explained while the pause runs and in the list.
        XCTAssertEqual(occurrences(of: "Label(PauseWording.clockChanged", in: views), 2)
        XCTAssertEqual(occurrences(of: "if pause.clockChanged {", in: views), 2)
        // The screen under the bar fills the space, so the bar is at the top. Large text scrolls in a fixed height.
        XCTAssertTrue(views.contains("frame(maxWidth: .infinity, maxHeight: .infinity).safeAreaInset(edge: .top"))
        XCTAssertTrue(views.contains("if textSize.isAccessibilitySize {\n            ScrollView { content }.frame(height: 200)"))
        for text in ["PauseWording.partly", "PauseWording.margin", "PauseWording.flatBattery"] {
            XCTAssertTrue(views.contains("Text(\(text))"), text)
        }
        for claim in ["stops recording", "recording stopped", "recording is paused", "Recording paused", "Pause recording"] {
            XCTAssertFalse(views.localizedCaseInsensitiveContains(claim), claim)
        }
    }

    /// The iPhone's clock is read at launch, on each return to the foreground, when it is changed, and before Keeper sets the
    /// Pendant's clock. The reading never waits for a file.
    func testTheClockIsReadWheneverItCanMatter() throws {
        let app = try source("PendantKeeperApp.swift")
        let launch = try section(app, from: "didFinishLaunchingWithOptions options", to: "\n    }\n")
        XCTAssertLessThan(try offset("        readPauseClock()\n", in: launch), try offset("engine.launch()", in: launch))
        XCTAssertTrue(launch.contains("[UIApplication.willEnterForegroundNotification, .NSSystemClockDidChange]"))
        XCTAssertTrue(launch.contains("engine.willSetPendantClock = { KeeperPrivacy.shared?.readClock() }"))
        XCTAssertTrue(app.contains("@objc nonisolated private func readPauseClock() { KeeperPrivacy.shared?.readClock() }"))
        let read = try section(try source("AIServices.swift"), from: "func readClock() {", to: "\n    }\n")
        XCTAssertLessThan(try offset("pendingMarks.note(.now())", in: read), try offset("Task.detached", in: read))
        XCTAssertLessThan(try offset("Task.detached", in: read), try offset("savePauseClock(", in: read))
    }

    /// Every screen that names a pause asks the marks the checks use.
    func testScreensAndChecksShareOnePause() throws {
        let state = try source("KeeperHandoff.swift")
        XCTAssertTrue(state.contains("services.pendingMarks.effective(marks).pauses(covering: span)"))
        XCTAssertTrue(state.contains("switches.runningPause(marks: marks, pending: services.pendingMarks)"))
        XCTAssertTrue(state.contains("let covers = value || pause?.stretch.clockChanged == true"))
    }

    /// A finished pause is removed only from the question that says what it uncovers.
    func testRemovingAPauseAsksFirst() throws {
        let views = try source("PauseViews.swift")
        XCTAssertEqual(occurrences(of: "removePause(", in: views), 1)
        let dialog = try section(views, from: ".confirmationDialog(\"Remove this pause?\"", to: "\n        }\n    }\n")
        XCTAssertTrue(dialog.contains("state.removePause(pause)"))
        XCTAssertTrue(dialog.contains("PauseWording.removeWarning"))
    }

    /// A day's or recording's switch can be off while a pause keeps it Private. The section says why.
    func testThePrivateSwitchExplainsAPause() throws {
        let views = try source("HandoffViews.swift")
        let mark = try section(views, from: "struct PrivateMarkSection: View {", to: "\n}\n")
        XCTAssertTrue(mark.contains("let pauses = state.pauses(covering: span)"))
        XCTAssertTrue(mark.contains("PauseWording.covering(isDay: isDay,"))
        XCTAssertTrue(try source("RecordingsTab.swift").contains("range: recording.archiveRange, span: recording.wallClockSpan"))
    }

    /// No pause time reaches a log or the diagnostic report.
    func testPauseTimesAreNeverLogged() throws {
        let views = try source("PauseViews.swift")
        for word in ["NSLog", "print(", "os_log", "Logger(", "AILog"] { XCTAssertFalse(views.contains(word), word) }
        for name in ["DiagnosticsView.swift", "SyncEngine.swift", "KeeperAutomation.swift"] {
            let text = try source(name)
            for word in ["runningPause", "finishedPauses", "PrivateStretch"] { XCTAssertFalse(text.contains(word), "\(name) names \(word)") }
        }
    }
}
