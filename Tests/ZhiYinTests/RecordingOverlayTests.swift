import XCTest
@testable import ZhiYin

@MainActor
final class RecordingOverlayTests: XCTestCase {
    /// The window is kept after dismissal, so a state with a repeating
    /// animation would keep rendering off screen and use CPU while idle.
    func testDismissedOverlayLeavesAnimatedStates() async throws {
        let overlay = RecordingOverlayController()
        let model = try XCTUnwrap(
            Mirror(reflecting: overlay).descendant("viewModel") as? RecordingOverlayViewModel)
        overlay.show(engine: .funasr)
        guard case .recording = model.state else { return XCTFail("Expected recording, got \(model.state)") }

        overlay.dismiss()
        for _ in 0..<100 {
            if case .hidden = model.state { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("Still \(model.state) after dismissal")
    }
}
