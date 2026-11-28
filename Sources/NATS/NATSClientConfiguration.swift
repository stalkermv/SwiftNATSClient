//
//  NATSClientConfiguration.swift
//  SwiftNATSClient
//
//  Created by Valeriy Malishevskyi on 27.06.2025.
//

import Foundation

public enum NATSAuthMode: Sendable, Equatable {
    case none
    case userPassword(user: String, password: String)
    case token(String)
    case nkey(seed: String)
    case jwtCredsFile(file: String)
}

/// Explicit TLS settings for a NATS connection.
public struct NATSTLSConfiguration: Sendable {
    /// PEM file containing trusted CA certificates. Omit to use the native TLS defaults.
    public let caFile: String?
    /// PEM client certificate chain. Supply this together with `clientPrivateKeyFile` for mTLS.
    public let clientCertificateFile: String?
    /// PEM client private key. Supply this together with `clientCertificateFile` for mTLS.
    public let clientPrivateKeyFile: String?

    public init(
        caFile: String? = nil,
        clientCertificateFile: String? = nil,
        clientPrivateKeyFile: String? = nil
    ) {
        self.caFile = caFile
        self.clientCertificateFile = clientCertificateFile
        self.clientPrivateKeyFile = clientPrivateKeyFile
    }
}

public struct NATSClientConfiguration: Sendable {
    public let url: String
    /// Additional servers to try after the primary URL.
    public let fallbackServers: [String]
    public let reconnect: Bool
    /// Maximum reconnect count. When reconnect is enabled, `run()` rejects counts outside the native 32-bit range.
    public let maxReconnects: Int
    /// Delay in seconds between reconnect attempts. When reconnect is enabled, `run()` rejects invalid delays.
    public let reconnectWait: TimeInterval
    public let auth: NATSAuthMode
    /// Explicit TLS configuration. When `nil`, the native client selects TLS based on the server URLs.
    public let tls: NATSTLSConfiguration?
    /// Graceful drain deadline in seconds. It must be positive and fit in Int32 milliseconds.
    public let drainTimeout: TimeInterval
    
    public init(
        url: String = "nats://localhost:4222",
        fallbackServers: [String] = [],
        reconnect: Bool = true,
        maxReconnects: Int = 10,
        reconnectWait: TimeInterval = 2.0,
        auth: NATSAuthMode = .none,
        drainTimeout: TimeInterval = 5.0,
        tls: NATSTLSConfiguration? = nil
    ) {
        self.url = url
        self.fallbackServers = fallbackServers
        self.reconnect = reconnect
        self.maxReconnects = maxReconnects
        self.reconnectWait = reconnectWait
        self.auth = auth
        self.drainTimeout = drainTimeout
        self.tls = tls
    }
}
