//
//  NATSMessage.swift
//  SwiftNATSClient
//
//  Created by Valeriy Malishevskyi on 27.06.2025.
//

import Foundation

public struct NATSMessage: Sendable {
    public let subject: String
    public let data: Data
    public let replyTo: String?

    /// Case-sensitive header names with their values in wire order.
    public let headers: [String: [String]]

    public init(subject: String, data: Data, replyTo: String? = nil) {
        self.init(subject: subject, data: data, replyTo: replyTo, headers: [:])
    }

    public init(subject: String, data: Data, replyTo: String? = nil, headers: [String: [String]]) {
        self.subject = subject
        self.data = data
        self.replyTo = replyTo
        self.headers = headers
    }
    
    /// Returns the message data as a UTF-8 string, if possible.
    public var string: String? {
        String(data: data, encoding: .utf8)
    }
}
