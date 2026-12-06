import Darwin
import Foundation
import XCTest
@testable import Voice

/// The pure parts of the shared llama-server pool: flag handling, the T4 control line, the quick-polish scale,
/// the watchdog script, timings, and orphan cleanup (run in a temporary directory, never in the real VOICE/run).
final class SharedServerAndMultiModelTests: XCTestCase {

    func testWithoutSpeculationDropsSpecFlagsAndTheirValuesOnly() {
        let extra = ["-fa", "on", "--spec-type", "draft-mtp", "--spec-draft-n-max", "3", "--spec-draft-n-min", "0"]
        XCTAssertEqual(SharedLocalLlamaServer.withoutSpeculation(extra), ["-fa", "on"])
        XCTAssertEqual(SharedLocalLlamaServer.withoutSpeculation(SharedLocalLlamaServer.ngramSimpleArguments), [])
        XCTAssertEqual(SharedLocalLlamaServer.withoutSpeculation(["-fa", "on"]), ["-fa", "on"])
    }

    func testT4PromptDefaultsToCasualAndMapsPersonalityStyles() {
        XCTAssertEqual(WhisperNowTunedPolisher.t4Prompt("hello"),
                       "[Cleanup: light] [Styling: casual] [Structure: lists] [Context: general]\nhello")
        XCTAssertEqual(WhisperNowTunedPolisher.t4Styling("neutral"), "casual")
        XCTAssertEqual(WhisperNowTunedPolisher.t4Styling("verycasual"), "veryCasual")
        XCTAssertEqual(WhisperNowTunedPolisher.t4Styling("very-casual"), "veryCasual")
        XCTAssertEqual(WhisperNowTunedPolisher.t4Styling("excited"), "excited")
        XCTAssertEqual(WhisperNowTunedPolisher.t4Styling("formal"), "formal")
        XCTAssertEqual(WhisperNowTunedPolisher.t4Styling("something-else"), "casual")
    }

    func testT4ContextIsEmailOnlyForMailApps() {
        XCTAssertEqual(WhisperNowTunedPolisher.t4Context(nil), "general")
        XCTAssertEqual(WhisperNowTunedPolisher.t4Context("Mail — Inbox"), "email")
        XCTAssertEqual(WhisperNowTunedPolisher.t4Context("Slack"), "general")
    }

    func testQuickPolishScaleReachesTheQuickAdapterOnly() {
        func scale(_ list: [[String: Any]], id: Int) -> Double? {
            guard let row = list.first(where: { ($0["id"] as? Int) == id }), let value = row["scale"] else { return nil }
            return Double(String(describing: value))
        }
        let served: [WhisperNowTunedPolisher.DictationAdapter] = [.v3c, .t4]
        let quick = WhisperNowTunedPolisher.loraScales(served: served, adapter: nil, quickLoaded: true, quickScale: 8)
        XCTAssertEqual(scale(quick, id: 2), 8)
        let dictation = WhisperNowTunedPolisher.loraScales(served: served, adapter: .t4, quickLoaded: true, quickScale: 8)
        XCTAssertEqual(scale(dictation, id: 2), 0, "the quick adapter stays off for dictation, whatever its scale")
    }

    func testWatchdogScriptWritesThePidfileAndStopsTheChildOnTerm() {
        let script = SharedLocalLlamaServer.watchdogScript(flowPid: 4242, port: 8123)
        XCTAssertTrue(script.contains("trap cleanup EXIT TERM INT HUP"))
        XCTAssertTrue(script.contains("kill -TERM \"$child\""))
        XCTAssertTrue(script.contains("kill -KILL \"$child\""))
        XCTAssertTrue(script.contains("\"$VOICE_LLAMA_PIDFILE\""))
        XCTAssertTrue(script.contains("\"flowPid\":%s"))
        XCTAssertTrue(script.contains("kill -0 4242"), "the wrapper must notice when Flow is gone")
        XCTAssertTrue(script.contains(" 8123 "))
    }

    func testJSONStringQuotesAndEscapesModelPaths() {
        XCTAssertEqual(SharedLocalLlamaServer.jsonString("/a/b c.gguf"), "\"/a/b c.gguf\"")
        XCTAssertEqual(SharedLocalLlamaServer.jsonString("/a/\"q\".gguf"), "\"/a/\\\"q\\\".gguf\"")
    }

    func testTimingsParseFromAReplyAndFromTheLastStreamedChunk() throws {
        let reply = Data(#"{"choices":[{"message":{"content":"ok"}}],"timings":{"prompt_n":12,"cache_n":3,"predicted_n":40,"predicted_per_second":55.25}}"#.utf8)
        let timings = try XCTUnwrap(LlamaTimings.parse(reply: reply))
        XCTAssertEqual(timings.promptTokens, 12)
        XCTAssertEqual(timings.cachedTokens, 3)
        XCTAssertEqual(timings.predictedTokens, 40)
        XCTAssertEqual(timings.predictedPerSecond ?? 0, 55.25, accuracy: 0.001)
        XCTAssertNil(LlamaTimings.parse(reply: Data(#"{"choices":[]}"#.utf8)))

        var stream = StreamedReply()
        _ = stream.consume(#"data: {"choices":[{"delta":{"content":"hi"}}]}"#)
        XCTAssertNil(stream.timings)
        _ = stream.consume(#"data: {"choices":[{"delta":{},"finish_reason":"stop"}],"timings":{"prompt_n":5,"cache_n":0,"predicted_n":2}}"#)
        XCTAssertEqual(stream.timings?.predictedTokens, 2)
        XCTAssertEqual(stream.content, "hi")
    }

    func testReapRemovesPidfilesOfDeadFlowsAndLeavesLiveOnesAlone() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("llama-reap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        // Pids this high are never alive, so the orphan is only cleared from its pidfile.
        let dead = directory.appendingPathComponent("llama-opt1-2147483646-1.pid")
        try Data(#"{"flowPid":2147483646,"wrapperPid":2147483644,"childPid":2147483645,"port":8080,"model":"/m.gguf"}"#.utf8)
            .write(to: dead)
        // This test process is alive, so its pidfile is some running Flow's and must stay.
        let live = directory.appendingPathComponent("llama-review-\(getpid())-1.pid")
        try Data(#"{"flowPid":\#(getpid()),"wrapperPid":2147483644,"childPid":2147483645,"port":8081,"model":"/m.gguf"}"#.utf8)
            .write(to: live)
        // Unreadable pidfiles are skipped, not guessed at.
        let junk = directory.appendingPathComponent("llama-general-1-1.pid")
        try Data("not json".utf8).write(to: junk)

        XCTAssertEqual(SharedLocalLlamaServer.reapNow(in: directory), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dead.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: live.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: junk.path))
    }

    func testUnknownOrDeadPidsAreNotAlive() {
        XCTAssertTrue(SharedLocalLlamaServer.isAlive(getpid()))
        XCTAssertFalse(SharedLocalLlamaServer.isAlive(2147483646))
    }
}
