import Testing
import CoreGraphics
import Foundation
@testable import Voice

/// These replay that flood against the gate.
@Suite("Pill backdrop window-list gate", .serialized) @MainActor
struct PillBackdropListTests {
    struct FakeList: PillWindowList {
        var displayIDs: [CGDirectDisplayID]
        var windowCount: Int
        var pids: Set<pid_t>
        func includesProcess(_ pid: pid_t) -> Bool { pids.contains(pid) }
    }

    /// A fake ScreenCaptureKit: counts reads, how many ran at once, and whether each asked for every window.
    @MainActor final class FakeService {
        var displays: [CGDirectDisplayID] = [1]
        var selfOnScreen = true
        var reads: [Bool] = []
        var running = 0
        var mostAtOnce = 0
        var delay: Duration = .zero
        func read(onScreenOnly: Bool) async -> FakeList? {
            reads.append(onScreenOnly)
            running += 1
            mostAtOnce = max(mostAtOnce, running)
            if delay > .zero { try? await Task.sleep(for: delay) }
            running -= 1
            let mine: Set<pid_t> = onScreenOnly && !selfOnScreen ? [] : [42]
            return FakeList(displayIDs: displays, windowCount: onScreenOnly ? 40 : 5300, pids: mine)
        }
    }

    final class Clock { var t: CFTimeInterval = 1000 }

    private func gate(_ service: FakeService, _ clock: Clock, settle: CFTimeInterval = 1) -> PillWindowListGate<FakeList> {
        var rules = PillWindowListGate<FakeList>.Rules()
        rules.settle = settle
        return PillWindowListGate<FakeList>(rules: rules, pid: 42, now: { clock.t }) { onScreenOnly in
            await service.read(onScreenOnly: onScreenOnly)
        }
    }

    @Test("Pointer pauses on a screen the list lacks: a handful of reads in 80 s, not one per pause")
    func missingDisplayBacksOff() async {
        let service = FakeService(), clock = Clock()
        // The settled read after the change is real time; keep it out of this fake-clock run.
        let lists = gate(service, clock, settle: 60)
        await lists.read(reason: "warm")
        lists.displaysChanged()
        // The 12:00 incident: the pointer rests on display 2, which the list does not name, for 80 s.
        // The old code started a full read (about 1.9 s) on every pause; pauses came about every 0.5 s.
        var answered = 0
        for _ in 0..<160 {
            clock.t += 0.5
            if await lists.list(for: 2, reason: "anticipate") != nil { answered += 1 }
        }
        #expect(answered == 0)
        // 0 s, then the backoff (5, 10, 20, 40 s) after each fresh miss: at most 6 reads including the warm one.
        #expect(service.reads.count <= 6, "reads: \(service.reads.count)")
        #expect(service.reads.allSatisfy { $0 }, "every read is on-screen windows only")
        #expect(lists.backingOff(2))
    }

    @Test("Many callers while a read is in flight share it: one request at a time")
    func callersJoinTheReadInFlight() async {
        let service = FakeService(), clock = Clock()
        service.delay = .milliseconds(60)
        let lists = gate(service, clock)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<20 {
                group.addTask { @MainActor in _ = await lists.list(for: 1, reason: "start") }
            }
        }
        #expect(service.reads.count == 1)
        #expect(service.mostAtOnce == 1)
        #expect(lists.mostAtOnce == 1)
    }

    @Test("A list that names the display and this app is reused; no read")
    func keptListIsReused() async {
        let service = FakeService(), clock = Clock()
        let lists = gate(service, clock)
        _ = await lists.list(for: 1, reason: "start")
        for _ in 0..<50 {
            clock.t += 30
            #expect(await lists.list(for: 1, reason: "start") != nil)
        }
        #expect(service.reads.count == 1)
    }

    @Test("A burst of display changes reads once, after it settles")
    func displayChangesSettle() async throws {
        let service = FakeService(), clock = Clock()
        let lists = gate(service, clock, settle: 0.05)
        for _ in 0..<6 {
            lists.displaysChanged()
            clock.t += 3
        }
        try await Task.sleep(for: .milliseconds(250))
        #expect(service.reads.count == 1)
    }

    @Test("Reads never come closer than the minimum gap")
    func minimumGap() async {
        let service = FakeService(), clock = Clock()
        let lists = gate(service, clock)
        for _ in 0..<40 {
            lists.discard()
            clock.t += 0.25
            _ = await lists.read(reason: "recover")
        }
        // 10 s of asking every 0.25 s: one read per 2 s at most.
        #expect(service.reads.count <= 6, "reads: \(service.reads.count)")
    }

    @Test("An on-screen list without this app gets one all-windows read, then waits a minute")
    func fullReadIsRare() async {
        let service = FakeService(), clock = Clock()
        service.selfOnScreen = false
        let lists = gate(service, clock)
        for _ in 0..<60 {
            clock.t += 1
            _ = await lists.list(for: 1, reason: "start")
        }
        #expect(service.reads.filter { !$0 }.count == 1)
        #expect(service.reads.count <= 4, "reads: \(service.reads.count)")
    }

    @Test("A display that comes back after a change is served again")
    func displayReturns() async {
        let service = FakeService(), clock = Clock()
        let lists = gate(service, clock)
        clock.t += 10
        #expect(await lists.list(for: 2, reason: "anticipate") == nil)
        #expect(lists.backingOff(2))
        service.displays = [1, 2]
        lists.displaysChanged()
        clock.t += 3
        #expect(!lists.backingOff(2))
        #expect(await lists.list(for: 2, reason: "anticipate") != nil)
    }
}
