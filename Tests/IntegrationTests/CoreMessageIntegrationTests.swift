import Foundation
import NATS
import Testing

struct CoreMessageIntegrationTests {
    @Test
    func testAsyncSubscriptionIsReadyBeforeItReturns() async throws {
        try await NATSTestServer.withRunningServer { server in
            try await withConnectedClient(server) { client in
                let subject = "test.natsclient.subscription.ready.\(UUID().uuidString)"
                let messages = try await client.subscribe(subject: subject, queueGroup: nil)

                // No monitor polling or second flush: return means the broker has processed SUB.
                try await client.publish(subject: subject, data: Data("ready".utf8))
                let received = try await firstMessage(from: messages)
                #expect(received.string == "ready")
            }
        }
    }

    @Test
    func testQueueGroupDistributesEachMessageToOneSubscriber() async throws {
        try await NATSTestServer.withRunningServer { server in
            try await withConnectedClient(server) { firstClient in
                try await withConnectedClient(server) { secondClient in
                    let subject = "test.natsclient.subscription.queue.\(UUID().uuidString)"
                    let queueGroup = "workers-\(UUID().uuidString)"
                    let first = try await firstClient.subscribe(
                        subject: subject, queueGroup: queueGroup, bufferSize: 128
                    )
                    let second = try await secondClient.subscribe(
                        subject: subject, queueGroup: queueGroup, bufferSize: 128
                    )
                    let expected = Set((0..<40).map { "message-\($0)" })
                    let collector = QueueGroupMessageCollector(expected: expected)

                    for message in expected {
                        try await firstClient.publish(subject: subject, data: Data(message.utf8))
                    }

                    try await withThrowingTaskGroup(of: Void.self) { consumers in
                        consumers.addTask {
                            var iterator = first.makeAsyncIterator()
                            while let message = try await iterator.next() {
                                if await collector.receive(message, from: "first") { return }
                            }
                        }
                        consumers.addTask {
                            var iterator = second.makeAsyncIterator()
                            while let message = try await iterator.next() {
                                if await collector.receive(message, from: "second") { return }
                            }
                        }
                        consumers.addTask {
                            try await Task.sleep(for: .seconds(5))
                            throw IntegrationTestError.timedOut("receive all queue group messages")
                        }

                        _ = try await consumers.next()
                        consumers.cancelAll()
                    }

                    let summary = await collector.summary()
                    #expect(summary.received == expected)
                    #expect(summary.duplicateCount == 0)
                    #expect(summary.consumerCounts["first", default: 0] > 0)
                    #expect(summary.consumerCounts["second", default: 0] > 0)
                }
            }
        }
    }

    @Test
    func testBoundedSubscriptionReportsSlowConsumerOverflow() async throws {
        try await NATSTestServer.withRunningServer { server in
            try await withConnectedClient(server) { client in
                let subject = "test.natsclient.subscription.overflow.\(UUID().uuidString)"
                let messages = try await client.subscribe(subject: subject, queueGroup: nil, bufferSize: 1)

                // Fill and overflow the one-message buffer before starting an iterator.
                for index in 0..<32 {
                    try await client.publish(subject: subject, data: Data("message-\(index)".utf8))
                }
                try await client.flush()
                try await Task.sleep(for: .milliseconds(100))

                var iterator = messages.makeAsyncIterator()
                #expect(try await iterator.next()?.string == "message-0")
                do {
                    _ = try await iterator.next()
                    Issue.record("Expected the stream to fail after its bounded buffer overflowed")
                } catch let error as NATSSubscriptionError {
                    #expect(error == .slowConsumer(bufferSize: 1))
                }
            }
        }
    }

    @Test
    func testPublishPreservesRepeatedHeadersAndPayload() async throws {
        try await NATSTestServer.withRunningServer { server in
            try await withConnectedClient(server) { client in
                let subject = "test.natsclient.headers.\(UUID().uuidString)"
                let data = Data([0x00, 0x80, 0xff])
                let headers = ["X-Trace": ["first", "second"], "x-trace": ["separate"], "X-Empty": [""]]
                let messages = client.subscribe(subject: subject)
                try await server.waitForSubscription(to: subject)

                await #expect(throws: (any Error).self) {
                    try await client.publish(subject: subject, data: data, headers: ["Invalid:Name": ["value"]])
                }
                await #expect(throws: (any Error).self) {
                    try await client.publish(subject: subject, data: data, headers: ["X-Trace": ["first\r\nsecond"]])
                }
                try await client.publish(subject: subject, data: data, headers: headers)

                let received = try await firstMessage(from: messages)
                #expect(received.subject == subject)
                #expect(received.data == data)
                #expect(received.replyTo == nil)
                #expect(received.headers == headers)
            }
        }
    }

    @Test
    func testRequestAndResponsePreserveHeadersAcrossConnections() async throws {
        try await NATSTestServer.withRunningServer { server in
            try await withConnectedClient(server) { requester in
                try await withConnectedClient(server) { responder in
                    let subject = "test.natsclient.echo.\(UUID().uuidString)"
                    let requestData = Data([0x00, 0x80, 0xff])
                    let requestHeaders = ["X-Request": ["one", "two"]]
                    let responseData = Data("response".utf8)
                    let responseHeaders = ["X-Response": ["one", "two"]]
                    let requests = responder.subscribe(subject: subject)
                    try await server.waitForSubscription(to: subject)

                    async let response = requester.request(subject: subject, data: requestData, headers: requestHeaders)
                    let request = try await firstMessage(from: requests)
                    #expect(request.subject == subject)
                    #expect(request.data == requestData)
                    #expect(request.headers == requestHeaders)
                    let replyTo = try #require(request.replyTo)

                    try await responder.respond(to: request, data: responseData, headers: responseHeaders)
                    let reply = try await response
                    #expect(reply.subject == replyTo)
                    #expect(reply.data == responseData)
                    #expect(reply.headers == responseHeaders)
                    #expect(reply.replyTo == nil)
                }
            }
        }
    }

    @Test
    func testRequestAndRespondReportTypedErrors() async throws {
        try await NATSTestServer.withRunningServer { server in
            try await withConnectedClient(server) { client in
                let subject = "test.natsclient.silent.\(UUID().uuidString)"
                await #expect(throws: NATSRequestError.noResponders) {
                    _ = try await client.request(subject: subject, data: Data())
                }

                let subscription = client.subscribe(subject: subject)
                defer { withExtendedLifetime(subscription) {} }
                try await server.waitForSubscription(to: subject)
                await #expect(throws: NATSRequestError.timeout) {
                    _ = try await client.request(subject: subject, data: Data(), timeout: 0.1)
                }

                await #expect(throws: NATSRequestError.missingReplySubject) {
                    try await client.respond(to: NATSMessage(subject: subject, data: Data()), data: Data())
                }
            }
        }
    }

    private func withConnectedClient(_ server: NATSTestServer, _ body: (NATSClient) async throws -> Void) async throws {
        let client = NATSClient(configuration: .init(
            url: server.clientURL.absoluteString,
            auth: .userPassword(user: NATSTestServer.user, password: NATSTestServer.password)
        ))

        try await withThrowingTaskGroup(of: Void.self) { tasks in
            tasks.addTask { try await client.run() }
            try await waitFor("connect the client") {
                let state = await client.connectionState
                if state == .failed || state == .closed { throw IntegrationTestError.clientConnectionFailed }
                return state == .connected
            }
            try await body(client)
            await client.shutdown()
            try await tasks.waitForAll()
        }
    }

    private func firstMessage<Messages: AsyncSequence & Sendable>(from messages: Messages) async throws -> NATSMessage
    where Messages.Element == NATSMessage {
        try await withThrowingTaskGroup(of: NATSMessage.self) { tasks in
            tasks.addTask {
                var iterator = messages.makeAsyncIterator()
                let message = try await iterator.next()
                return try #require(message)
            }
            tasks.addTask {
                try await Task.sleep(for: .seconds(4))
                throw IntegrationTestError.timedOut("receive the published message")
            }
            defer { tasks.cancelAll() }
            return try #require(try await tasks.next())
        }
    }
}

private actor QueueGroupMessageCollector {
    private let expected: Set<String>
    private var messages: [String: String] = [:]
    private var duplicateCount = 0
    private var consumerCounts: [String: Int] = [:]

    init(expected: Set<String>) {
        self.expected = expected
    }

    func receive(_ message: NATSMessage, from consumer: String) -> Bool {
        guard let value = message.string else { return false }
        if messages.updateValue(consumer, forKey: value) != nil {
            duplicateCount += 1
        }
        consumerCounts[consumer, default: 0] += 1
        return Set(messages.keys).isSuperset(of: expected)
    }

    func summary() -> (received: Set<String>, duplicateCount: Int, consumerCounts: [String: Int]) {
        (Set(messages.keys), duplicateCount, consumerCounts)
    }
}
