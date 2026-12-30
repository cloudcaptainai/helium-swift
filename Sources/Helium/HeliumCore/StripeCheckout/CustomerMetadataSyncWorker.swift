import Foundation

final class CustomerMetadataSyncWorker: @unchecked Sendable {
    typealias Sync = @Sendable () async throws -> String?
    typealias Sleep = @Sendable (UInt64) async throws -> Void

    private let sleep: Sleep
    private let lock = NSLock()
    private var pending: [Sync]?
    private var drainTask: Task<Void, Never>?
    private var retrySleep: Task<Void, Error>?

    init(sleep: @escaping Sleep = { try await Task.sleep(nanoseconds: $0) }) {
        self.sleep = sleep
    }

    @discardableResult
    func enqueue(_ syncs: [Sync]) -> Task<Void, Never> {
        let (runningTask, retry) = lock.withLock { () -> (Task<Void, Never>, Task<Void, Error>?) in
            pending = syncs
            if let drainTask { return (drainTask, retrySleep) }
            let task = Task { await self.drain() }
            drainTask = task
            return (task, nil)
        }
        retry?.cancel()
        return runningTask
    }

    private func takePending() -> [Sync]? {
        lock.withLock {
            guard let pending else {
                drainTask = nil
                return nil
            }
            self.pending = nil
            return pending
        }
    }

    private func drain() async {
        while let syncs = takePending() {
            for sync in syncs {
                await run(sync)
            }
        }
    }

    private func run(_ sync: Sync) async {
        for attempt in 0..<3 {
            guard lock.withLock({ pending == nil }) else { return }
            do {
                let status = try await sync()
                guard status == "partial" || status == "failed" else { return }
            } catch {
                // Thrown requests and incomplete subscription updates use the same retry budget.
            }

            guard attempt < 2 else { return }
            let delay = 500_000_000 << attempt
            let retry = lock.withLock { () -> Task<Void, Error>? in
                guard pending == nil else { return nil }
                let task = Task { [sleep = self.sleep] in try await sleep(UInt64(delay)) }
                retrySleep = task
                return task
            }
            guard let retry else { return }
            let result = await retry.result
            lock.withLock { retrySleep = nil }
            guard case .success = result else { return }
        }
    }
}
