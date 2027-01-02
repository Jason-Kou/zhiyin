import Carbon
import XCTest
@testable import ZhiYin

@MainActor
final class SettingsAccessTests: XCTestCase {
    /// Kept for the whole run: the hotkey handler holds an unretained reference.
    private static let delegate = AppDelegate()

    private func settingsWindows() -> [NSWindow] {
        NSApp.windows.filter { $0.title == "ZhiYin Settings" && $0.isVisible }
    }

    /// The menu bar icon can be hidden behind the notch. Opening the app again
    /// must still reach Settings, including after the window was closed.
    func testReopenShowsSettings() throws {
        _ = NSApplication.shared
        let delegate = Self.delegate
        XCTAssertTrue(settingsWindows().isEmpty)

        for _ in 0..<2 {
            let app = delegate as NSApplicationDelegate
            _ = app.applicationShouldHandleReopen?(NSApp, hasVisibleWindows: true)
            let window = try XCTUnwrap(settingsWindows().first)
            XCTAssertEqual(settingsWindows().count, 1)
            window.close()
            XCTAssertTrue(settingsWindows().isEmpty)
        }
    }

    /// Delivers the event macOS sends when the registered keys are pressed.
    func testHotkeyShowsSettings() throws {
        _ = NSApplication.shared
        let delegate = Self.delegate
        delegate.registerSettingsHotkey()
        XCTAssertTrue(settingsWindows().isEmpty)

        var event: EventRef?
        CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), 0, 0, &event)
        XCTAssertEqual(SendEventToEventTarget(event, GetApplicationEventTarget()), noErr)

        try XCTUnwrap(settingsWindows().first).close()
    }
}
