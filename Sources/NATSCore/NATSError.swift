//
//  NATSError.swift
//  SwiftNATSClient
//
//  Created by Valeriy Malishevskyi on 27.06.2025.
//

/// Represents errors that can occur in the NATS client operations.
public enum NATSError: Error {
    case connectionFailed(String)
    case publishFailed(String)
    case subscribeFailed(String)
    case unknown(Int32)
}

/// Errors specific to Core NATS request/reply.
public enum NATSRequestError: Error, Equatable {
    /// No reply arrived within the request deadline.
    case timeout
    /// The server reported that the request subject had no subscribers.
    case noResponders
    /// The message supplied when responding has no reply subject.
    case missingReplySubject
}

/// Errors raised by bounded Core NATS subscriptions.
public enum NATSSubscriptionError: Error, Sendable, Equatable {
    /// The subscriber did not consume messages quickly enough to stay within its configured buffer.
    case slowConsumer(bufferSize: Int)
}
