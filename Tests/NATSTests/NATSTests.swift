import Testing
import Foundation
import NATSCore
import NATS

struct NATSTests {
    @Test
    func readinessTimesOutIfRunDoesNotStart() async {
        let client = NATSClient(configuration: .init())
        await #expect(throws: NATSConnectionReadinessError.timeout) {
            try await client.waitUntilConnected(timeout: 0.02)
        }
    }

    @Test
    func readinessObservesCancellation() async {
        let client = NATSClient(configuration: .init())
        let waiter = Task { try await client.waitUntilConnected() }
        waiter.cancel()
        await #expect(throws: CancellationError.self) { try await waiter.value }
    }

    @Test
    func readinessReportsAClosedClient() async {
        let client = NATSClient(configuration: .init())
        await client.shutdown()
        await #expect(throws: NATSConnectionReadinessError.closed) {
            try await client.waitUntilConnected()
        }
    }

    @Test(arguments: [0.0, -1.0, Double.nan, Double.infinity, Double(Int32.max) / 1_000 + 1])
    func rejectsInvalidFlushTimeout(seconds: TimeInterval) async {
        let client = NATSClient(configuration: .init())

        await #expect {
            try await client.flush(timeout: seconds)
        } throws: { error in
            guard case NATSError.publishFailed(let reason) = error else { return false }
            return reason.hasPrefix("Flush timeout")
        }
    }

    @Test(arguments: [Int.min, Int.max].filter { Int32(exactly: $0) == nil })
    func reportsOutOfRangeMaxReconnectsWhenClientStarts(maxReconnects: Int) async {
        let client = NATSClient(configuration: .init(maxReconnects: maxReconnects))

        await #expect {
            try await client.run()
        } throws: { error in
            guard case NATSError.connectionFailed(let reason) = error else { return false }
            return reason.hasPrefix("Max reconnects")
        }
        #expect(await client.connectionState == .failed)
    }

    @Test(arguments: [Int(Int32.min), -1, 0, Int(Int32.max)])
    func acceptsInRangeMaxReconnects(maxReconnects: Int) throws {
        try NATSOptionsHandle().setMaxReconnects(maxReconnects)
    }

    @Test
    func reportsInvalidReconnectWaitWhenClientStarts() async {
        let client = NATSClient(configuration: .init(reconnectWait: .nan))

        await #expect {
            try await client.run()
        } throws: { error in
            guard case NATSError.connectionFailed(let reason) = error else { return false }
            return reason.hasPrefix("Reconnect wait")
        }
        #expect(await client.connectionState == .failed)
    }

    @Test(arguments: [-1.0, -0.0001, Double.nan, Double.infinity, -Double.infinity, Double(Int64.max) / 1_000])
    func rejectsInvalidReconnectWait(seconds: TimeInterval) {
        #expect(throws: NATSError.self) {
            try NATSOptionsHandle().setReconnectWait(seconds)
        }
    }

    @Test(arguments: [0.0, 0.0001, 0.5, 2.0])
    func acceptsValidReconnectWait(seconds: TimeInterval) throws {
        try NATSOptionsHandle().setReconnectWait(seconds)
    }
}
