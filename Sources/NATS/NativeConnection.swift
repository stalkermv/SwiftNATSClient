import Dispatch
import Foundation
import NATSCore

// The handle is initialized before publication and never reconnected manually.
// While work is in flight its closure retains this wrapper. nats.c serializes
// operations on a connected handle, including close versus a blocking request.
final class NativeConnection: @unchecked Sendable {
    enum Readiness: Sendable {
        case connected
        case waiting
        case closed
    }

    private static let connectQueue = DispatchQueue(label: "SwiftNATSClient.connect", attributes: .concurrent)
    private static let requestQueue = DispatchQueue(label: "SwiftNATSClient.request", attributes: .concurrent)
    private let controlQueue = DispatchQueue(label: "SwiftNATSClient.connection")
    private let handle: NATSConnectionHandle
    private let drainTimeout: Int64

    private init(_ handle: NATSConnectionHandle, drainTimeout: Int64) {
        self.handle = handle
        self.drainTimeout = drainTimeout
    }

    static func connect(configuration: NATSClientConfiguration) async throws -> NativeConnection {
        let seconds = configuration.drainTimeout
        guard seconds > 0, let milliseconds = Int32(exactly: (seconds * 1_000).rounded(.up)) else {
            throw NATSError.connectionFailed("Drain timeout must be finite, positive, and fit in Int32 milliseconds")
        }

        return try await connectQueue.submit {
            Result {
                let options = NATSOptionsHandle()
                if configuration.fallbackServers.isEmpty {
                    options.setURL(configuration.url)
                } else {
                    try options.setServerPool([configuration.url] + configuration.fallbackServers)
                }
                options.setAllowReconnect(configuration.reconnect)
                if configuration.reconnect {
                    try options.setMaxReconnects(configuration.maxReconnects)
                    try options.setReconnectWait(configuration.reconnectWait)
                }
                if let tls = configuration.tls {
                    try options.setTLS(
                        caFile: tls.caFile,
                        clientCertificateFile: tls.clientCertificateFile,
                        clientPrivateKeyFile: tls.clientPrivateKeyFile
                    )
                }

                switch configuration.auth {
                case .none:
                    break
                case .userPassword(let user, let password):
                    options.setUserInfo(user: user, password: password)
                case .token(let token):
                    options.setToken(token)
                case .nkey(let seed):
                    try options.setNKey(seed: seed)
                case .jwtCredsFile(let file):
                    options.setUserCredentialsFile(file)
                }

                let handle = NATSConnectionHandle()
                try handle.connect(options: options)
                return NativeConnection(handle, drainTimeout: Int64(milliseconds))
            }
        }.get()
    }

    func close() async {
        await controlQueue.submit { self.handle.close() }
    }

    func readiness() async -> Readiness {
        await Self.requestQueue.submit {
            if self.handle.isClosed { return .closed }
            return self.handle.isConnected ? .connected : .waiting
        }
    }

    func drain() async throws {
        try Task.checkCancellation()
        let clock = ContinuousClock()
        let deadline = clock.now + .milliseconds(drainTimeout)
        try await controlQueue.submit {
            Result { try self.handle.startDrain(timeout: self.drainTimeout) }
        }.get()

        // The native call starts a background drain. Polling uses the existing
        // connection handle for ownership and runs only during shutdown.
        while await controlQueue.submit({ self.handle.isClosed }) == false {
            let now = clock.now
            guard now < deadline else { throw NATSError.connectionFailed("Timed out draining the connection") }
            try await clock.sleep(until: min(deadline, now + .milliseconds(10)))
        }
    }

    func publish(subject: String, data: Data, headers: [String: [String]]) async throws {
        try await controlQueue.submit {
            Result { try self.handle.publish(subject: subject, data: data, headers: headers) }
        }.get()
    }

    func flush(timeout: Int32) async -> Result<Void, any Error> {
        await Self.requestQueue.submit {
            Result { try self.handle.flush(timeout: timeout) }
        }
    }

    func request(
        subject: String, data: Data, headers: [String: [String]], timeout: Int64
    ) async -> Result<NATSMessage, any Error> {
        await Self.requestQueue.submit {
            Result {
                let message = try self.handle.request(subject: subject, data: data, headers: headers, timeout: timeout)
                return NATSMessage(
                    subject: message.subject ?? subject, data: message.data ?? Data(),
                    replyTo: message.replyTo, headers: message.headers
                )
            }
        }
    }

    func subscribe(subject: String, queueGroup: String? = nil, id: UInt) async throws -> NativeSubscription {
        try await controlQueue.submit {
            Result {
                let opaqueID = UnsafeMutableRawPointer(bitPattern: id)
                let subscription: NATSSubscriptionHandle
                if let queueGroup {
                    subscription = try self.handle.queueSubscribe(
                        subject: subject,
                        queue: queueGroup,
                        callback: SubscriptionRegistry.receiveMessage,
                        closure: opaqueID
                    )
                } else {
                    subscription = try self.handle.subscribe(
                        subject: subject,
                        callback: SubscriptionRegistry.receiveMessage,
                        closure: opaqueID
                    )
                }
                try subscription.setCompletionCallback(SubscriptionRegistry.subscriptionCompleted, closure: opaqueID)
                return NativeSubscription(subscription, queue: self.controlQueue)
            }
        }.get()
    }
}

final class NativeSubscription: @unchecked Sendable {
    private let subscription: NATSSubscriptionHandle
    private let queue: DispatchQueue

    init(_ subscription: NATSSubscriptionHandle, queue: DispatchQueue) {
        self.subscription = subscription
        self.queue = queue
    }

    func unsubscribe() async {
        _ = await queue.submit { try? self.subscription.unsubscribe() }
    }
}

private extension DispatchQueue {
    func submit<Value: Sendable>(_ work: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            async { continuation.resume(returning: work()) }
        }
    }
}
