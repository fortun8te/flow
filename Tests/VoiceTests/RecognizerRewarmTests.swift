import XCTest
@testable import Voice

/// The warm-up decode that runs when the dictation key goes down after an idle spell.
final class RecognizerRewarmTests: XCTestCase {
    func testRewarmsOnlyWhenLoadedIdleAndNotDecoding() {
        XCTAssertTrue(TranscriptionService.shouldRewarm(loaded: true, active: 0, idleFor: 600, idle: 120))
        XCTAssertTrue(TranscriptionService.shouldRewarm(loaded: true, active: 0, idleFor: 120, idle: 120))
        // Dictating back to back: the model is already hot.
        XCTAssertFalse(TranscriptionService.shouldRewarm(loaded: true, active: 0, idleFor: 20, idle: 120))
        // A real clip is decoding: a warm-up would only queue behind it.
        XCTAssertFalse(TranscriptionService.shouldRewarm(loaded: true, active: 1, idleFor: 600, idle: 120))
        // Nothing loaded yet: prepare() does its own warm-up.
        XCTAssertFalse(TranscriptionService.shouldRewarm(loaded: false, active: 0, idleFor: 600, idle: 120))
    }

    func testRewarmWithoutAModelIsANoOp() {
        // Must not crash or throw before prepare() has run.
        TranscriptionService().rewarmIfIdle()
    }
}

/// Speculative decoding for the dictation cleanup server: lossless, optional, and skipped on old builds.
final class CleanupSpeculationTests: XCTestCase {
    private let key = SharedLocalLlamaServer.cleanupSpecTypeKey

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: key)
        super.tearDown()
    }

    func testFlagsAreWholePairsAndStripCleanly() {
        let flags = SharedLocalLlamaServer.cleanupNgramArguments
        XCTAssertEqual(flags.count % 2, 0)
        XCTAssertEqual(flags.first, "--spec-type")
        for (index, token) in flags.enumerated() {
            XCTAssertEqual(token.hasPrefix("--"), index % 2 == 0, "\(token) is out of place")
        }
        // The shared retry path drops every speculation flag and nothing else.
        XCTAssertEqual(SharedLocalLlamaServer.withoutSpeculation(["-c", "8192"] + flags + ["--no-webui"]),
                       ["-c", "8192", "--no-webui"])
    }

    func testSwitchedOffOrUnsupportedAddsNothing() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("spec-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func script(_ name: String, _ help: String) throws -> URL {
            let url = directory.appendingPathComponent(name)
            try "#!/bin/sh\necho '\(help)'\n".write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url
        }
        let new = try script("new", "--spec-type none,ngram-simple  --spec-ngram-simple-size-n N")
        let old = try script("old", "--draft N")
        XCTAssertEqual(SharedLocalLlamaServer.cleanupSpecArguments(binary: new), SharedLocalLlamaServer.cleanupNgramArguments)
        XCTAssertEqual(SharedLocalLlamaServer.cleanupSpecArguments(binary: old), [])
        UserDefaults.standard.set("none", forKey: key)
        XCTAssertEqual(SharedLocalLlamaServer.cleanupSpecArguments(binary: new), [])
    }
}
