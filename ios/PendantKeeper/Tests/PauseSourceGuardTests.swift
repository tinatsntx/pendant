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

    /// Idle Today leads with conversations. Resume must still work when the library cannot open.
    func testTodayShowsActivePrivacyOnlyAndArchiveKeepsControls() throws {
        let tab = try source("RecordingsTab.swift")
        XCTAssertTrue(tab.contains("PauseBar(openPauses: { path.append(Destination.pauses) })"))
        XCTAssertLessThan(try offset("RecentConversations(store:", in: tab), try offset("TodayAskEntry(privacyRevision:", in: tab))
        let bar = try section(source("PauseViews.swift"), from: "struct PauseBar: View {", to: "\n}\n")
        XCTAssertTrue(bar.contains("if state.runningPause != nil || state.marksProblem != nil || state.pauseProblem != nil {"))
        XCTAssertTrue(try source("KeeperViews.swift").contains("PausesView()"))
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
        XCTAssertTrue(running.contains("if pause.clockMoved(at: .now()) {"))
        XCTAssertEqual(occurrences(of: "if pause.clockChanged {", in: views), 1)
        // The screen under the bar fills the space, so the bar is at the top. Large text scrolls in a fixed height.
        XCTAssertTrue(views.contains("frame(maxWidth: .infinity, maxHeight: .infinity).safeAreaInset(edge: .top"))
        XCTAssertTrue(views.contains("if textSize.isAccessibilitySize {\n                ScrollView { content }.frame(height: 200)"))
        for text in ["PauseWording.partly", "PauseWording.margin", "PauseWording.flatBattery"] {
            XCTAssertTrue(views.contains("Text(\(text))"), text)
        }
        for claim in ["stops recording", "recording stopped", "recording is paused", "Recording paused", "Pause recording"] {
            XCTAssertFalse(views.localizedCaseInsensitiveContains(claim), claim)
        }
    }

    /// A sync asks memory whether to leave the Pendant's clock alone. The marks are read at launch, and again at an unlock if
    /// they couldn't be. Nothing watches the iPhone's clock.
    func testASyncAsksMemoryAboutTheClock() throws {
        let app = try source("PendantKeeperApp.swift")
        let launch = try section(app, from: "didFinishLaunchingWithOptions options", to: "\n    }\n")
        XCTAssertLessThan(try offset("let marks = KeeperAIState.shared\n        engine.leavesPendantClock = { marks.leavesPendantClock(settingTo: $0) }", in: launch),
                          try offset("engine.launch()", in: launch))
        let unlock = try section(app, from: "func applicationProtectedDataDidBecomeAvailable", to: "\n    }\n")
        XCTAssertLessThan(try offset("if !KeeperAIState.shared.privacyReadable { KeeperAIState.shared.reload() }", in: unlock),
                          try offset("engine.setProtectedDataAvailable(true)", in: unlock))
        let state = try source("KeeperHandoff.swift")
        // The time to be sent is the one judged, and until the marks are read the clock is left alone.
        XCTAssertTrue(try source("SyncEngine.swift").contains("if leavesPendantClock?(phone) == true {"))
        let ask = try section(state, from: "func leavesPendantClock(settingTo date: Date) -> Bool {", to: "\n    }\n")
        XCTAssertLessThan(try offset("guard marksRead else { return true }", in: ask),
                          try offset("runningPause?.clockMoved(at: PauseReading(date: date, uptime: PauseReading.now().uptime)) ?? false", in: ask))
        XCTAssertTrue(state.contains("private var marksRead = false"))
        // A failed read keeps the marks read before it, so a pause stays known while the iPhone is locked.
        XCTAssertTrue(state.contains("if let marks = loaded.marks {\n            self.marks = marks\n            marksRead = true\n"))
        XCTAssertEqual(occurrences(of: "marksRead = ", in: state), 2)
        for name in ["PendantKeeperApp.swift", "KeeperHandoff.swift", "AIServices.swift", "SyncEngine.swift", "PauseViews.swift"] {
            XCTAssertFalse(try source(name).contains("SystemClockDidChange"), name)
        }
    }

    /// Every screen that names a pause asks the marks the checks use.
    func testScreensAndChecksShareOnePause() throws {
        let state = try source("KeeperHandoff.swift")
        XCTAssertTrue(state.contains("services.pendingMarks.effective(marks).pauses(covering: span)"))
        XCTAssertTrue(state.contains("switches.runningPause(marks: marks, pending: services.pendingMarks)"))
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
