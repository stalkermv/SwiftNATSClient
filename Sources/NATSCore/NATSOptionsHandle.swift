//
//  NATSOptionsHandle.swift
//  SwiftNATSClient
//
//  Created by Valeriy Malishevskyi on 27.06.2025.
//

import CNATS
import Foundation

/// Handle for NATS options. Wraps the underlying C pointer and provides methods to set various options.
public final class NATSOptionsHandle {
    
    var ptr: OpaquePointer?
    private(set) var nKeyCredentials: NATSNKeyCredentials?
    
    public init() {
        natsOptions_Create(&ptr)
    }
    
    deinit {
        if let ptr = ptr { natsOptions_Destroy(ptr) }
    }
    
    public func setURL(_ url: String) {
        natsOptions_SetURL(ptr, url)
    }

    /// Enables TLS and optionally configures trusted CA and client certificate files.
    /// Hostname verification remains enabled by the native client defaults.
    ///
    /// - Parameters:
    ///   - caFile: PEM file containing additional trusted CA certificates. When omitted, the native TLS defaults are used.
    ///   - clientCertificateFile: PEM client certificate chain, which must be supplied with `clientPrivateKeyFile`.
    ///   - clientPrivateKeyFile: PEM client private key, which must be supplied with `clientCertificateFile`.
    /// - Throws: `NATSError.connectionFailed` when a client certificate pair is incomplete or a native TLS option fails.
    public func setTLS(
        caFile: String? = nil,
        clientCertificateFile: String? = nil,
        clientPrivateKeyFile: String? = nil
    ) throws {
        guard (clientCertificateFile == nil) == (clientPrivateKeyFile == nil) else {
            throw NATSError.connectionFailed("A TLS client certificate and private key must be provided together")
        }

        for path in [caFile, clientCertificateFile, clientPrivateKeyFile].compactMap({ $0 }) {
            guard !path.isEmpty, !path.utf8.contains(0) else {
                throw NATSError.connectionFailed("TLS file paths must be non-empty strings without null bytes")
            }
        }

        try checkTLSOption(natsOptions_SetSecure(ptr, true), operation: "enable TLS")
        if let caFile {
            try checkTLSOption(natsOptions_LoadCATrustedCertificates(ptr, caFile), operation: "load trusted CA certificates")
        }
        if let clientCertificateFile, let clientPrivateKeyFile {
            try checkTLSOption(
                natsOptions_LoadCertificatesChain(ptr, clientCertificateFile, clientPrivateKeyFile),
                operation: "load the client certificate chain"
            )
        }
    }

    private func checkTLSOption(_ status: natsStatus, operation: String) throws {
        guard status == NATS_OK else {
            let reason = String(cString: natsStatus_GetText(status))
            throw NATSError.connectionFailed("Could not \(operation): \(reason)")
        }
    }

    /// Configures servers in priority order. The native options copy the supplied URLs.
    public func setServerPool(_ urls: [String]) throws {
        guard !urls.isEmpty, let count = Int32(exactly: urls.count) else {
            throw NATSError.connectionFailed("The server pool must have between one and Int32.max URLs")
        }

        var allocatedURLs: [UnsafeMutablePointer<CChar>] = []
        defer { allocatedURLs.forEach { free($0) } }
        for url in urls {
            guard !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !url.utf8.contains(0) else {
                throw NATSError.connectionFailed("Server URLs must be non-empty strings without null bytes")
            }
            guard let copy = strdup(url) else {
                throw NATSError.connectionFailed("Could not allocate the server pool")
            }
            allocatedURLs.append(copy)
        }

        var nativeURLs: [UnsafePointer<CChar>?] = allocatedURLs.map { UnsafePointer($0) }
        let status = nativeURLs.withUnsafeMutableBufferPointer { buffer in
            natsOptions_SetServers(ptr, buffer.baseAddress, count)
        }
        guard status == NATS_OK else {
            let reason = String(cString: natsStatus_GetText(status))
            throw NATSError.connectionFailed("Could not set the server pool: \(reason)")
        }

        let orderingStatus = natsOptions_SetNoRandomize(ptr, true)
        guard orderingStatus == NATS_OK else {
            let reason = String(cString: natsStatus_GetText(orderingStatus))
            throw NATSError.connectionFailed("Could not set the server pool order: \(reason)")
        }
    }
    
    public func setClosedCallback(_ cb: @escaping NATSConnectionHandler, closure: UnsafeMutableRawPointer?) {
        natsOptions_SetClosedCB(ptr, cb, closure)
    }
    
    public func setDisconnectedCallback(_ cb: @escaping NATSConnectionHandler, closure: UnsafeMutableRawPointer?) {
        natsOptions_SetDisconnectedCB(ptr, cb, closure)
    }
    
    public func setReconnectedCallback(_ cb: @escaping NATSConnectionHandler, closure: UnsafeMutableRawPointer?) {
        natsOptions_SetReconnectedCB(ptr, cb, closure)
    }
    
    public func setErrorCallback(_ cb: @escaping NATSErrorHandler, closure: UnsafeMutableRawPointer?) {
        natsOptions_SetErrorHandler(ptr, cb, closure)
    }
    
    public func setUserInfo(user: String, password: String) {
        natsOptions_SetUserInfo(ptr, user, password)
    }
    
    public func setToken(_ token: String) {
        natsOptions_SetToken(ptr, token)
    }

    public func setUserCredentialsFile(_ file: String) {
        natsOptions_SetUserCredentialsFromFiles(ptr, file, nil)
    }

    public func setAllowReconnect(_ allow: Bool) {
        natsOptions_SetAllowReconnect(ptr, allow)
    }

    /// Sets the maximum reconnect count accepted by the native client.
    /// - Throws: `NATSError.connectionFailed` if the count is out of range or the native setter rejects it.
    public func setMaxReconnects(_ max: Int) throws {
        guard let count = Int32(exactly: max) else {
            throw NATSError.connectionFailed("Max reconnects must fit in a 32-bit signed integer")
        }
        let status = natsOptions_SetMaxReconnect(ptr, count)
        guard status == NATS_OK else {
            let reason = String(cString: natsStatus_GetText(status))
            throw NATSError.connectionFailed("Could not set max reconnects: \(reason)")
        }
    }

    /// Sets the delay between reconnect attempts, in seconds. Fractional milliseconds are truncated.
    /// - Throws: `NATSError.connectionFailed` if the delay is invalid or the native setter rejects it.
    public func setReconnectWait(_ seconds: TimeInterval) throws {
        let delay = try NATSReconnectDelay(seconds)
        let status = natsOptions_SetReconnectWait(ptr, delay.milliseconds)
        guard status == NATS_OK else {
            let reason = String(cString: natsStatus_GetText(status))
            throw NATSError.connectionFailed("Could not set reconnect wait: \(reason)")
        }
    }

    /// Configure NKey authentication using an encoded user seed.
    public func setNKey(seed: String) throws {
        nKeyCredentials = try NATSNKeyCredentials(seed: seed, options: ptr)
    }
}

/// The C connection clones options and borrows the signing context on reconnect.
final class NATSNKeyCredentials {
    private let seed: UnsafeMutablePointer<CChar>

    init(seed: String, options: OpaquePointer?) throws {
        guard !seed.utf8.contains(0) else {
            throw NATSError.connectionFailed("Invalid NKey user seed")
        }
        var ownedSeed: UnsafeMutablePointer<CChar>?
        let status = swiftNATS_SetUserNKey(options, seed, &ownedSeed)
        guard status == NATS_OK, let ownedSeed else {
            let message = status == NATS_INVALID_ARG
                ? "Invalid NKey user seed"
                : "Unable to configure NKey authentication: \(String(cString: natsStatus_GetText(status)))"
            throw NATSError.connectionFailed(message)
        }
        self.seed = ownedSeed
    }

    deinit {
        swiftNATS_DestroyNKeySeed(seed)
    }
}

private struct NATSReconnectDelay {
    let milliseconds: Int64

    init(_ seconds: TimeInterval) throws {
        guard seconds >= 0,
              let milliseconds = Int64(exactly: (seconds * 1_000).rounded(.towardZero)) else {
            throw NATSError.connectionFailed("Reconnect wait must be finite, nonnegative, and fit in Int64 milliseconds")
        }
        self.milliseconds = milliseconds
    }
}
