import XCTest
@testable import Helium

final class CustomerMetadataSyncWorkerTests: XCTestCase {
    func testSerialSyncCoalescesToLatestBatchAndKeepsProviderOrder() async {
        let worker = CustomerMetadataSyncWorker()
        let started = expectation(description: "First Paddle sync started")
        let gate = Gate()
        let calls = Log<String>()
        let drain = worker.enqueue([
            {
                await calls.append("Paddle A started")
                started.fulfill()
                await gate.wait()
                await calls.append("Paddle A finished")
                return "partial"
            },
            { await calls.append("Stripe A"); return nil }
        ])
        guard await XCTWaiter.fulfillment(of: [started], timeout: 2) == .completed else {
            await gate.open()
            XCTFail("First sync did not start")
            return
        }

        worker.enqueue([{ await calls.append("Paddle B"); return nil }])
        worker.enqueue([
            { await calls.append("Paddle C"); return nil },
            { await calls.append("Stripe C"); return nil }
        ])
        await gate.open()
        await drain.value

        let values = await calls.values
        XCTAssertEqual(values, ["Paddle A started", "Paddle A finished", "Paddle C", "Stripe C"])
    }

    func testThrownAndIncompleteUpdatesUseCappedExponentialRetries() async {
        for status: String? in [nil, "partial", "failed"] {
            let calls = Log<String>()
            let delays = Log<UInt64>()
            let worker = CustomerMetadataSyncWorker(sleep: { await delays.append($0) })
            let drain = worker.enqueue([{
                await calls.append("sync")
                guard let status else { throw TestError.failed }
                return status
            }])
            await drain.value

            let attempts = await calls.values.count
            let retryDelays = await delays.values
            XCTAssertEqual(attempts, 3, "Status: \(status ?? "thrown error")")
            XCTAssertEqual(retryDelays, [500_000_000, 1_000_000_000])
        }
    }

    func testSuccessfulOrMissingStatusDoesNotRetry() async {
        let calls = Log<String>()
        let worker = CustomerMetadataSyncWorker(sleep: { _ in XCTFail("Unexpected retry") })
        let drain = worker.enqueue([
            { await calls.append("successful"); return "success" },
            { await calls.append("missing"); return nil }
        ])
        await drain.value

        let values = await calls.values
        XCTAssertEqual(values, ["successful", "missing"])
    }

    func testNewSyncCancelsBackoffAndSkipsSupersededRetry() async {
        let sleeping = expectation(description: "Retry entered backoff")
        let cancelled = expectation(description: "Backoff was cancelled")
        let newerSync = expectation(description: "Latest sync started")
        let calls = Log<String>()
        let worker = CustomerMetadataSyncWorker(sleep: { _ in
            sleeping.fulfill()
            do {
                try await Task.sleep(nanoseconds: 60_000_000_000)
            } catch {
                cancelled.fulfill()
                throw error
            }
        })
        let drain = worker.enqueue([{ await calls.append("A"); return "failed" }])
        guard await XCTWaiter.fulfillment(of: [sleeping], timeout: 2) == .completed else {
            XCTFail("Backoff did not start")
            return
        }

        worker.enqueue([{
            await calls.append("B")
            newerSync.fulfill()
            return nil
        }])
        guard await XCTWaiter.fulfillment(of: [cancelled, newerSync], timeout: 2, enforceOrder: true) == .completed else {
            XCTFail("A newer sync should cancel the backoff and start immediately")
            return
        }
        await drain.value
        let values = await calls.values
        XCTAssertEqual(values, ["A", "B"])
    }

    private enum TestError: Error {
        case failed
    }

    private actor Log<Value: Sendable> {
        private(set) var values: [Value] = []

        func append(_ value: Value) {
            values.append(value)
        }
    }

    private actor Gate {
        private var isOpen = false
        private var continuation: CheckedContinuation<Void, Never>?

        func wait() async {
            guard !isOpen else { return }
            await withCheckedContinuation { continuation = $0 }
        }

        func open() {
            isOpen = true
            continuation?.resume()
            continuation = nil
        }
    }
}
