import AppKit
import XCTest
@testable import ZhiYin

/// Drives the press/release state logic directly: no event tap, key events or microphone.
@MainActor
final class HotkeyManagerTests: XCTestCase {
    private var events: [String] = []

    private func makeManager() -> HotkeyManager {
        let manager = HotkeyManager(
            onStart: { [weak self] in self?.events.append("start") },
            onStop: { [weak self] in self?.events.append("stop") },
            listens: false
        )
        manager.onStartAIReply = { [weak self] in self?.events.append("startAI") }
        manager.onStopAIReply = { [weak self] in self?.events.append("stopAI") }
        return manager
    }

    private func press(_ manager: HotkeyManager, for duration: TimeInterval) {
        manager.handleKeyDown()
        manager.handleKeyUp(pressDuration: duration)
    }

    /// Callbacks are dispatched to the main queue; let the queued ones run.
    private func deliveredEvents() -> [String] {
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 1)
        return events
    }

    /// Uses the real menu action. Without a recorder or transcriber attached,
    /// the app only changes state. The stop callback is counted, not performed.
    func testMenuActionTellsHotkeyManagerAboutStart() {
        _ = NSApplication.shared
        let app = AppDelegate()
        let manager = makeManager()
        app.hotkeyManager = manager
        SpeechEngines.shared.serverReady = true
        defer {
            SpeechEngines.shared.serverReady = false
            SpeechEngines.shared.setBusy(false)
        }
        app.toggleRecording()
        NSApp.windows.forEach { $0.orderOut(nil) }  // Keep the overlay off screen
        press(manager, for: 0.1)
        XCTAssertEqual(deliveredEvents(), ["stop"])
    }

    func testQuickTapStopsMenuStartedRecording() {
        let manager = makeManager()
        manager.notifyRecordingStarted()
        press(manager, for: 0.1)
        XCTAssertEqual(deliveredEvents(), ["stop"])
        // Both sides are idle again, so the next tap starts a new recording.
        press(manager, for: 0.1)
        XCTAssertEqual(deliveredEvents(), ["stop", "start"])
    }

    func testLongPressStopsMenuStartedRecordingOnce() {
        let manager = makeManager()
        manager.notifyRecordingStarted()
        press(manager, for: 1)
        XCTAssertEqual(deliveredEvents(), ["stop"])
    }

    func testAIHotkeyLeavesMenuStartedRecordingStoppable() {
        let manager = makeManager()
        manager.notifyRecordingStarted()
        manager.handleAIKeyDown()
        press(manager, for: 0.1)
        XCTAssertEqual(deliveredEvents(), ["stop"])
    }

    func testTapStartsAgainAfterMenuStartedRecordingEndsElsewhere() {
        let manager = makeManager()
        manager.notifyRecordingStarted()
        manager.notifyRecordingStopped()
        press(manager, for: 0.1)
        XCTAssertEqual(deliveredEvents(), ["start"])
    }

    func testHotkeyStartedRecordingsAreUnchanged() {
        let manager = makeManager()
        press(manager, for: 0.1)
        XCTAssertEqual(deliveredEvents(), ["start"])
        press(manager, for: 0.1)
        XCTAssertEqual(deliveredEvents(), ["start", "stop"])

        events = []
        press(manager, for: 1)
        XCTAssertEqual(deliveredEvents(), ["start", "stop"])

        events = []
        manager.handleAIKeyDown()
        manager.handleAIKeyDown()
        XCTAssertEqual(deliveredEvents(), ["startAI", "stopAI"])
    }
}
