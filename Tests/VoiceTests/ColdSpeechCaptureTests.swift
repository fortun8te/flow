import XCTest
@testable import Voice

final class ColdSpeechCaptureTests: XCTestCase {
    @MainActor func testInstalledModelLoadingAdmitsRepeatedPressesAndAnImmediateStop() async throws {
        let speech = TranscriptionService()
        speech.modelState = .loading
        XCTAssertTrue(speech.admitRetainedCapture())
        try await speech.start()
        XCTAssertTrue(speech.admitRetainedCapture())
        _ = await speech.stop()
        XCTAssertFalse(speech.isReady)
    }

    @MainActor func testFailedOrDownloadingModelDoesNotAdmitANewRecording() {
        let speech = TranscriptionService()
        speech.modelState = .error("Could not load")
        XCTAssertFalse(speech.admitRetainedCapture())
        speech.modelState = .downloading(progress: 0.3)
        XCTAssertFalse(speech.admitRetainedCapture())
    }
}
