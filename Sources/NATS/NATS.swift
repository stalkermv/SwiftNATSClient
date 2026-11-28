import Foundation
import Logging
import NATSCore
import ServiceLifecycle

public enum NATSConnectionReadinessError: Error, Sendable, Equatable {
    case invalidTimeout
    case timeout
    case closed
}

/// Errors reported by Core NATS request/reply operations.
public typealias NATSRequestError = NATSCore.NATSRequestError
/// Errors reported by bounded Core NATS subscriptions.
public typealias NATSSubscriptionError = NATSCore.NATSSubscriptionError

public final class NATSClient: Service, Sendable {
    public let configuration: NATSClientConfiguration
    private let lifecycle: Lifecycle

    public init(configuration: NATSClientConfiguration, logger: Logger? = nil) {
        self.configuration = configuration
        self.lifecycle = Lifecycle(configuration: configuration, logger: logger)
    }

    /// Runs the client until graceful shutdown or cancellation.
    public func run() async throws {
        let (stop, signalStop) = AsyncStream<ShutdownMode>.makeStream(bufferingPolicy: .bufferingNewest(1))
        try await withGracefulShutdownHandler(operation: {
            try await withTaskCancellationHandler(operation: {
                try await lifecycle.run(until: stop)
            }, onCancel: {
                signalStop.yield(.immediate)
                signalStop.finish()
            })
        }, onGracefulShutdown: {
            signalStop.yield(.graceful)
            signalStop.finish()
        })
    }

    /// Attempts to drain until the configured deadline and waits for the connection to close.
    public func triggerGracefulShutdown() async {
        await lifecycle.shutdown()
    }

    public func shutdown() async {
        await triggerGracefulShutdown()
    }

    /// Waits for the native connection to be ready while `run()` starts or reconnects.
    /// The positive timeout is in seconds and rounds up to whole milliseconds.
    /// Startup errors are propagated to the caller.
    public func waitUntilConnected(timeout: TimeInterval = 5.0) async throws {
        guard let milliseconds = Int32(exactly: (timeout * 1_000).rounded(.up)), milliseconds > 0 else {
            throw NATSConnectionReadinessError.invalidTimeout
        }

        let clock = ContinuousClock()
        let deadline = clock.now + .milliseconds(Int64(milliseconds))
        while clock.now < deadline {
            try Task.checkCancellation()
            let ready = try await lifecycle.isConnectionReady()
            try Task.checkCancellation()
            if ready && clock.now <= deadline { return }
            try await clock.sleep(until: min(deadline, clock.now + .milliseconds(10)))
        }
        try Task.checkCancellation()
        throw NATSConnectionReadinessError.timeout
    }

    public func publish(subject: String, data: Data) async throws {
        try await publish(subject: subject, data: data, headers: [:])
    }

    /// Publishes a payload with case-sensitive, potentially repeated header values.
    public func publish(subject: String, data: Data, headers: [String: [String]]) async throws {
        let connection = try await lifecycle.connection()
        try await connection.publish(subject: subject, data: data, headers: headers)
    }

    /// Waits for the server to process protocol commands queued before this call.
    /// The positive timeout is in seconds and rounds up to whole milliseconds.
    public func flush(timeout: TimeInterval = 2.0) async throws {
        guard let milliseconds = Int32(exactly: (timeout * 1_000).rounded(.up)), milliseconds > 0 else {
            throw NATSError.publishFailed("Flush timeout must be positive and fit in Int32 milliseconds")
        }
        try Task.checkCancellation()
        let connection = try await lifecycle.connection()
        let result = await connection.flush(timeout: milliseconds)
        try Task.checkCancellation()
        try result.get()
    }

    /// Sends a request and returns the first reply.
    /// A submitted native request runs until a reply, timeout, or connection closure.
    public func request(subject: String, data: Data, timeout: TimeInterval = 2.0) async throws -> NATSMessage {
        try await request(subject: subject, data: data, headers: [:], timeout: timeout)
    }

    /// Sends a request with headers and returns the first reply.
    /// - Throws: `NATSRequestError.timeout` or `NATSRequestError.noResponders` when applicable.
    public func request(
        subject: String, data: Data, headers: [String: [String]], timeout: TimeInterval = 2.0
    ) async throws -> NATSMessage {
        let connection = try await lifecycle.connection()
        guard timeout >= 0, let milliseconds = Int64(exactly: (timeout * 1_000).rounded(.towardZero)) else {
            throw NATSError.publishFailed("Request timeout must be finite, nonnegative, and fit in Int64 milliseconds")
        }
        try Task.checkCancellation()
        let result = await connection.request(subject: subject, data: data, headers: headers, timeout: milliseconds)
        try Task.checkCancellation()
        return try result.get()
    }

    /// Sends a reply to the reply subject supplied with the original request.
    public func respond(to request: NATSMessage, data: Data, headers: [String: [String]] = [:]) async throws {
        guard let replyTo = request.replyTo, !replyTo.isEmpty else { throw NATSRequestError.missingReplySubject }
        try await publish(subject: replyTo, data: data, headers: headers)
    }

    public func subscribe(subject: String) -> AsyncCancelOnGracefulShutdownSequence<AsyncStream<NATSMessage>> {
        let lifecycle = self.lifecycle
        let messages = AsyncStream<NATSMessage> { continuation in
            let id = SubscriptionRegistry.shared.insert(continuation)
            continuation.onTermination = { [weak lifecycle] _ in
                SubscriptionRegistry.shared.remove(id)
                Task { await lifecycle?.unsubscribe(id) }
            }
            Task { await lifecycle.subscribe(subject: subject, id: id) }
        }

        return messages.cancelOnGracefulShutdown()
    }

    /// Creates a bounded Core NATS subscription and waits for the broker to process its SUB.
    ///
    /// The broker flush confirms the subscription is active before this method returns.
    /// Messages are buffered oldest-first up to `bufferSize`; when the buffer is full, the
    /// subscription terminates with `NATSSubscriptionError.slowConsumer` after buffered messages
    /// have been delivered. Pass `nil` for `queueGroup` to create an ordinary subscription.
    ///
    /// - Parameters:
    ///   - subject: Subject to subscribe to.
    ///   - queueGroup: Optional queue group name for load-balanced delivery.
    ///   - bufferSize: Maximum number of messages waiting for the consumer. Must be positive.
    ///   - readinessTimeout: Maximum time to wait for the broker's flush confirmation.
    public func subscribe(
        subject: String,
        queueGroup: String?,
        bufferSize: Int = 256,
        readinessTimeout: TimeInterval = 2.0
    ) async throws -> AsyncThrowingStream<NATSMessage, any Error> {
        guard bufferSize > 0 else {
            throw NATSError.subscribeFailed("Subscription buffer size must be positive")
        }
        if let queueGroup, queueGroup.isEmpty {
            throw NATSError.subscribeFailed("Queue group name must not be empty")
        }
        guard let timeout = Int32(exactly: (readinessTimeout * 1_000).rounded(.up)), timeout > 0 else {
            throw NATSError.subscribeFailed("Subscription readiness timeout must be positive and fit in Int32 milliseconds")
        }
        try Task.checkCancellation()

        let (messages, continuation) = AsyncThrowingStream<NATSMessage, any Error>.makeStream(
            bufferingPolicy: .bufferingOldest(bufferSize)
        )
        let lifecycle = self.lifecycle
        let deliveryState = SubscriptionDeliveryState()
        let id = SubscriptionRegistry.shared.insert(continuation, bufferSize: bufferSize, state: deliveryState)
        continuation.onTermination = { [weak lifecycle] _ in
            SubscriptionRegistry.shared.remove(id)
            Task { await lifecycle?.unsubscribe(id) }
        }

        do {
            try await lifecycle.subscribe(
                subject: subject,
                queueGroup: queueGroup,
                id: id,
                readinessTimeout: timeout,
                deliveryState: deliveryState
            )
            if let failure = deliveryState.failure { throw failure }
            try Task.checkCancellation()
            return messages
        } catch {
            let surfacedError = deliveryState.failure ?? error
            SubscriptionRegistry.shared.finish(id)
            await lifecycle.unsubscribe(id)
            throw surfacedError
        }
    }

    public enum ClientState: Sendable, Equatable {
        case idle
        case connecting
        case connected
        case closing
        case closed
        case failed
    }

    public var connectionState: ClientState {
        get async { await lifecycle.connectionState }
    }

    enum ShutdownMode: Sendable {
        case graceful
        case immediate
    }
}
