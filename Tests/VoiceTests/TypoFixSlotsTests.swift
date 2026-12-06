import XCTest
@testable import Voice

private actor FixtureServer {
    var running = 0
    var started: [Int] = []
    var peak = 0
    var held = [CheckedContinuation<Void, Never>]()
    var released = false

    func request(_ id: Int, hold: Bool = false) async -> Int {
        running += 1
        peak = max(peak, running)
        started.append(id)
        if hold && !released { await withCheckedContinuation { held.append($0) } }
        else { try? await Task.sleep(nanoseconds: UInt64(1 + id % 4) * 1_000_000) }
        running -= 1
        return id
    }

    func release() {
        released = true
        let pending = held
        held.removeAll()
        pending.forEach { $0.resume() }
    }

    func waitForStarts(_ count: Int) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while started.count < count && ContinuousClock.now < deadline {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return started.count >= count
    }
}

final class TypoFixSlotsTests: XCTestCase {
    func testLateAskGetsThirdSlotAndCancelledCorrectionDoesNotReachServer() async {
        let server = FixtureServer()
        let slots = TypoFixSlots(limit: 2)
        // One prefix warm-up and one running Opt+1 correction share the allowance.
        let warm = Task { await TypoFixSlots.run(slots) { await server.request(0, hold: true) } }
        let edit = Task { await TypoFixSlots.run(slots) { await server.request(1, hold: true) } }
        let full = await server.waitForStarts(2)
        XCTAssertTrue(full)
        let cancelled = Task { await TypoFixSlots.run(slots) { await server.request(99) } }
        let anotherEdit = Task { await TypoFixSlots.run(slots) { await server.request(3) } }
        try? await Task.sleep(nanoseconds: 20_000_000)
        let early = await server.started
        XCTAssertEqual(Set(early), [0, 1])
        cancelled.cancel()
        let ask = Task { await server.request(2, hold: true) }
        let admitted = await server.waitForStarts(3)
        XCTAssertTrue(admitted)
        let beforeRelease = await server.started
        XCTAssertEqual(beforeRelease.last, 2)
        await server.release()
        let abandoned = await cancelled.value
        XCTAssertNil(abandoned)
        _ = await (warm.value, edit.value, ask.value, anotherEdit.value)
        let started = await server.started
        let peak = await server.peak
        XCTAssertEqual(started.count, 4)
        XCTAssertEqual(peak, 3)
    }

    func testCancellingAnActiveJobReleasesItsSlot() async {
        let server = FixtureServer()
        let slots = TypoFixSlots(limit: 1)
        let active = Task {
            await TypoFixSlots.run(slots) { () -> Int? in
                _ = await server.request(0)
                do { try await Task.sleep(for: .seconds(20)) }
                catch { return nil }
                return 0
            }
        }
        let began = await server.waitForStarts(1)
        XCTAssertTrue(began)
        let queued = Task { await TypoFixSlots.run(slots) { await server.request(1) } }
        active.cancel()
        let recovered = await server.waitForStarts(2)
        XCTAssertTrue(recovered)
        queued.cancel()
        let abandoned = await active.value
        XCTAssertNil(abandoned)
        _ = await queued.value
    }

    func testManyFencedSegmentsKeepOrderAcrossTwoSlots() async {
        let input = (0..<12).map { "paragraph \($0)\n```\nliteral \($0)\n```\n" }.joined()
        let chunks = TypoFixModel.chunks(input)
        let slots = TypoFixSlots(limit: 2)
        let server = FixtureServer()
        let result = await withTaskGroup(of: (Int, String).self) { group in
            for (index, chunk) in chunks.enumerated() {
                group.addTask {
                    if chunk.passthrough || chunk.body.isEmpty { return (index, chunk.lead + chunk.body + chunk.trail) }
                    let value = await TypoFixSlots.run(slots) { await server.request(index) }
                    return (index, chunk.lead + (value == index ? chunk.body.uppercased() : "?") + chunk.trail)
                }
            }
            var output = Array(repeating: "", count: chunks.count)
            for await (index, value) in group { output[index] = value }
            return output.joined()
        }
        let count = await server.started.count
        let peak = await server.peak
        XCTAssertEqual(count, 12)
        XCTAssertEqual(peak, 2)
        XCTAssertEqual(result, input.replacingOccurrences(of: "paragraph", with: "PARAGRAPH"))
    }
}
