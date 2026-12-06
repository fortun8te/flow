import Foundation

/// All Opt+1 producers on the shared Ornith server use the same allowance.
actor TypoFixSlots {
    nonisolated let limit: Int
    private var active = 0
    private var queue: [(id: UUID, resume: CheckedContinuation<Bool, Never>)] = []

    init(limit: Int) { self.limit = limit }

    static func run<Value>(_ slots: TypoFixSlots?, operation: () async -> Value?) async -> Value? {
        guard let slots else { return await operation() }
        return await slots.run(operation)
    }

    private func run<Value>(_ operation: () async -> Value?) async -> Value? {
        guard !Task.isCancelled else { return nil }
        if active == limit {
            let id = UUID()
            let admitted = await withTaskCancellationHandler {
                await withCheckedContinuation { queue.append((id, $0)) }
            } onCancel: {
                Task { await self.cancel(id) }
            }
            guard admitted else { return nil }
        } else {
            active += 1
        }
        defer {
            if queue.isEmpty { active -= 1 }
            else { queue.removeFirst().resume.resume(returning: true) }
        }
        guard !Task.isCancelled else { return nil }
        return await operation()
    }

    private func cancel(_ id: UUID) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        queue.remove(at: index).resume.resume(returning: false)
    }
}
