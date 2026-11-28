import Foundation
import NATSCore

final class SubscriptionDeliveryState: @unchecked Sendable {
    private let lock = NSLock()
    private var terminalFailure: NATSSubscriptionError?

    var failure: NATSSubscriptionError? {
        lock.withLock { terminalFailure }
    }

    func record(_ error: NATSSubscriptionError) {
        lock.withLock {
            if terminalFailure == nil { terminalFailure = error }
        }
    }
}

// The C closure carries an integer ID as an opaque value, never a Swift object
// address. Late callbacks can safely look up an ID after it has been removed.
final class SubscriptionRegistry: @unchecked Sendable {
    static let shared = SubscriptionRegistry()
    private let lock = NSLock()
    private var nextID: UInt = 1

    enum Continuation {
        case legacy(AsyncStream<NATSMessage>.Continuation)
        case bounded(
            AsyncThrowingStream<NATSMessage, any Error>.Continuation,
            bufferSize: Int,
            state: SubscriptionDeliveryState
        )
    }

    private var continuations: [UInt: Continuation] = [:]

    private init() {}

    func insert(_ continuation: AsyncStream<NATSMessage>.Continuation) -> UInt {
        insert(.legacy(continuation))
    }

    func insert(
        _ continuation: AsyncThrowingStream<NATSMessage, any Error>.Continuation,
        bufferSize: Int,
        state: SubscriptionDeliveryState
    ) -> UInt {
        insert(.bounded(continuation, bufferSize: bufferSize, state: state))
    }

    private func insert(_ continuation: Continuation) -> UInt {
        lock.withLock {
            let id = nextID
            nextID += 1
            continuations[id] = continuation
            return id
        }
    }

    func contains(_ id: UInt) -> Bool {
        lock.withLock { continuations[id] != nil }
    }

    @discardableResult
    func remove(_ id: UInt) -> Continuation? {
        lock.withLock { continuations.removeValue(forKey: id) }
    }

    func finish(_ id: UInt) {
        finish(id, throwing: nil)
    }

    func finish(_ id: UInt, throwing error: (any Error)? = nil) {
        guard let continuation = remove(id) else { return }
        switch continuation {
        case .legacy(let continuation):
            continuation.finish()
        case .bounded(let continuation, _, _):
            if let error {
                continuation.finish(throwing: error)
            } else {
                continuation.finish()
            }
        }
    }

    static let receiveMessage: NATSMsgHandler = { _, _, pointer, context in
        guard let pointer else { return }
        let message = NATSMsgHandle(takingOwnershipOf: pointer)
        guard let context,
              let subject = message.subject, let data = message.data else { return }
        shared.yield(
            NATSMessage(subject: subject, data: data, replyTo: message.replyTo, headers: message.headers),
            for: UInt(bitPattern: context)
        )
    }

    static let subscriptionCompleted: NATSSubscriptionCompletionHandler = { context in
        guard let context else { return }
        shared.finish(UInt(bitPattern: context))
    }

    private func yield(_ message: NATSMessage, for id: UInt) {
        guard let continuation = lock.withLock({ continuations[id] }) else { return }
        switch continuation {
        case .legacy(let continuation):
            continuation.yield(message)
        case .bounded(let continuation, let bufferSize, let state):
            let result = continuation.yield(message)
            if case .dropped = result {
                let error = NATSSubscriptionError.slowConsumer(bufferSize: bufferSize)
                state.record(error)
                finish(id, throwing: error)
            }
        }
    }
}
