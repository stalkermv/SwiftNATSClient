import Foundation
import NATS
import Testing

struct CoreMessageIntegrationTests {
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
