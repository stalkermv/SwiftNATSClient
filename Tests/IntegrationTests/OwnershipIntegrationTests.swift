import Foundation
import NATS
import NATSCore
import Testing

struct OwnershipIntegrationTests {
    @Test
    func testGracefulShutdownDrainsMessagesPendingAtTheBroker() async throws {
        try await withinDeadline("deliver pending messages during graceful shutdown") {
            try await NATSTestServer.withRunningServer { server in
                let client = makeClient(server)
                try await withThrowingTaskGroup(of: Void.self) { service in
                    service.addTask { try await client.run() }
                    try await waitForConnection(client)

                    let subject = "test.natsclient.drain.\(UUID().uuidString)"
                    let payloads = (0..<8).map { Data("pending \($0)".utf8) }
                    let messages = client.subscribe(subject: subject)
                    try await server.waitForSubscription(to: subject)

                    try await server.withPausedBroker {
                        // Publish and drain share a TCP connection. The broker will process PUBs before UNSUB.
                        for payload in payloads {
                            try await client.publish(subject: subject, data: payload)
                        }
                        service.addTask { await client.shutdown() }
                        try await waitFor("begin draining", timeout: .seconds(2)) {
                            let state = await client.connectionState
                            try #require(state != .closed)
                            return state == .closing
                        }
                    }

                    var received: [Data] = []
                    for await message in messages {
                        #expect(message.subject == subject)
                        received.append(message.data)
                    }
                    #expect(received == payloads)
                    try await service.waitForAll()
                    #expect(await client.connectionState == .closed)
                }
            }
        }
    }

    @Test
    func testGracefulShutdownClosesWhenBrokerDoesNotRespond() async throws {
        try await withinDeadline("close the connection after the drain deadline") {
            try await NATSTestServer.withRunningServer { server in
                let client = makeClient(server, drainTimeout: 0.5)
                try await withThrowingTaskGroup(of: Void.self) { service in
                    service.addTask { try await client.run() }
                    try await waitForConnection(client)

                    let subject = "test.natsclient.drain.timeout.\(UUID().uuidString)"
                    let messages = client.subscribe(subject: subject)
                    try await server.waitForSubscription(to: subject)

                    try await server.withPausedBroker {
                        let clock = ContinuousClock()
                        let start = clock.now
                        service.addTask { await client.shutdown() }
                        try await waitFor("close while the broker cannot respond", timeout: .seconds(3)) {
                            await client.connectionState == .closed
                        }
                        #expect(start.duration(to: clock.now) >= .milliseconds(300))
                    }

                    var iterator = messages.makeAsyncIterator()
                    #expect(await iterator.next() == nil)
                    try await service.waitForAll()
                }
            }
        }
    }

    @Test
    func testConcurrentShutdownFinishesActiveSubscription() async throws {
        try await withinDeadline("close the connection and subscription under load") {
            try await NATSTestServer.withRunningServer { server in
                let client = makeClient(server)
                try await withThrowingTaskGroup(of: Void.self) { service in
                    service.addTask { try await client.run() }
                    try await waitForConnection(client)

                    let subject = "test.natsclient.shutdown.\(UUID().uuidString)"
                    let data = Data("shutdown".utf8)
                    let messages = client.subscribe(subject: subject)
                    try await server.waitForSubscription(to: subject)
                    try await client.publish(subject: subject, data: data)
                    var iterator = messages.makeAsyncIterator()
                    let initialMessage = try #require(await iterator.next())
                    #expect(initialMessage.data == data)

                    try await withThrowingTaskGroup(of: Void.self) { operations in
                        operations.addTask {
                            for _ in 0..<256 {
                                do {
                                    try await client.publish(subject: subject, data: data)
                                } catch is NATSError {
                                    return
                                }
                            }
                        }
                        operations.addTask { await client.shutdown() }
                        operations.addTask { await client.triggerGracefulShutdown() }
                        try await operations.waitForAll()
                    }

                    while await iterator.next() != nil {}
                    try await service.waitForAll()
                    #expect(await client.connectionState == .closed)
                }
            }
        }
    }

    @Test
    func testCancelledRunClosesTheConnection() async throws {
        try await withinDeadline("close the connection after canceling run") {
            try await NATSTestServer.withRunningServer { server in
                let client = makeClient(server)
                let run = Task { try await client.run() }
                defer { run.cancel() }

                try await waitForConnection(client)
                run.cancel()
                await #expect(throws: CancellationError.self) { try await run.value }
                #expect(await client.connectionState == .closed)
            }
        }
    }

    @Test
    func testCancelledAwaitedSubscriptionCleansUpWhenShutdownRacesFlush() async throws {
        try await withinDeadline("clean up a cancelled subscription while shutdown races its flush") {
            try await NATSTestServer.withRunningServer { server in
                let client = makeClient(server, drainTimeout: 0.5)
                try await withThrowingTaskGroup(of: Void.self) { service in
                    service.addTask { try await client.run() }
                    try await waitForConnection(client)

                    try await server.withPausedBroker {
                        let subject = "test.natsclient.subscribe.flush-race.\(UUID().uuidString)"
                        let subscribing = Task {
                            try await client.subscribe(
                                subject: subject,
                                queueGroup: nil,
                                bufferSize: 1,
                                readinessTimeout: 5
                            )
                        }

                        // Allow SUB to be queued and the positive-timeout PING/PONG flush to block.
                        try await Task.sleep(for: .milliseconds(200))
                        subscribing.cancel()
                        service.addTask { await client.shutdown() }
                        try await waitFor("close while subscribe flush is pending", timeout: .seconds(3)) {
                            await client.connectionState == .closed
                        }

                        await #expect(throws: CancellationError.self) {
                            _ = try await subscribing.value
                        }
                    }

                    try await service.waitForAll()
                    #expect(await client.connectionState == .closed)
                }
            }
        }
    }
}

private func makeClient(_ server: NATSTestServer, drainTimeout: TimeInterval = 5) -> NATSClient {
    NATSClient(configuration: .init(
        url: server.clientURL.absoluteString,
        auth: .userPassword(user: NATSTestServer.user, password: NATSTestServer.password),
        drainTimeout: drainTimeout
    ))
}

private func waitForConnection(_ client: NATSClient) async throws {
    try await waitFor("connect the NATS client") {
        let state = await client.connectionState
        if state == .failed || state == .closed { throw IntegrationTestError.clientConnectionFailed }
        return state == .connected
    }
}

private func withinDeadline(
    _ operationDescription: String,
    operation: @escaping @Sendable () async throws -> Void
) async throws {
    try await withThrowingTaskGroup(of: Void.self) { tasks in
        tasks.addTask(operation: operation)
        tasks.addTask {
            try await Task.sleep(for: .seconds(10))
            throw IntegrationTestError.timedOut(operationDescription)
        }
        defer { tasks.cancelAll() }
        _ = try await tasks.next()
    }
}
