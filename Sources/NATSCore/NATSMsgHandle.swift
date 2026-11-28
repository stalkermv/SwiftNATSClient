//
//  NATSMsgHandle.swift
//  SwiftNATSClient
//
//  Created by Valeriy Malishevskyi on 27.06.2025.
//

import CNATS
import Foundation

/// Owns a C NATS message and releases it when the handle is deinitialized.
public final class NATSMsgHandle {
    private let ptr: OpaquePointer

    /// Takes ownership of a message delivered by a subscription or returned by a request.
    public init(takingOwnershipOf ptr: OpaquePointer) {
        self.ptr = ptr
    }

    convenience init(subject: String, data: Data, headers: [String: [String]]) throws {
        guard let length = Int32(exactly: data.count) else {
            throw NATSError.publishFailed("Payload length exceeds the native message limit")
        }
        var pointer: OpaquePointer?
        let status = data.withUnsafeBytes { bytes in
            natsMsg_Create(&pointer, subject, nil, bytes.bindMemory(to: CChar.self).baseAddress, length)
        }
        guard status == NATS_OK, let pointer else {
            throw NATSError.publishFailed(String(cString: natsStatus_GetText(status)))
        }
        self.init(takingOwnershipOf: pointer)

        for (name, values) in headers where !values.isEmpty {
            guard !name.isEmpty, name.utf8.allSatisfy({ (0x21...0x7e).contains($0) && $0 != 0x3a }) else {
                throw NATSError.publishFailed("Header names must be nonempty printable ASCII without spaces or colons")
            }
            for value in values {
                guard value.utf8.allSatisfy({ $0 == 0x09 || ($0 >= 0x20 && $0 != 0x7f) }) else {
                    throw NATSError.publishFailed("Header values must be single lines without control characters other than tabs")
                }
                let status = natsMsgHeader_Add(pointer, name, value)
                guard status == NATS_OK else {
                    throw NATSError.publishFailed(String(cString: natsStatus_GetText(status)))
                }
            }
        }
    }

    deinit {
        natsMsg_Destroy(ptr)
    }

    func withPointer<Value>(_ body: (OpaquePointer) -> Value) -> Value {
        withExtendedLifetime(self) { body(ptr) }
    }

    /// The subject of the message.
    public var subject: String? {
        withPointer { pointer in
            natsMsg_GetSubject(pointer).map { String(cString: $0) }
        }
    }

    /// The optional subject to which a reply should be published.
    public var replyTo: String? {
        withPointer { pointer in
            guard let cstr = natsMsg_GetReply(pointer), cstr.pointee != 0 else { return nil }
            return String(cString: cstr)
        }
    }

    /// The data payload of the message.
    public var data: Data? {
        withPointer { pointer in
            guard let base = natsMsg_GetData(pointer) else { return nil }
            return Data(bytes: base, count: Int(natsMsg_GetDataLength(pointer)))
        }
    }

    /// Copies native header names and values while the C message is still alive.
    public var headers: [String: [String]] {
        withPointer { pointer in
            var keys: UnsafeMutablePointer<UnsafePointer<CChar>?>?
            var keyCount: Int32 = 0
            guard natsMsgHeader_Keys(pointer, &keys, &keyCount) == NATS_OK, let keys else { return [:] }
            // nats.c transfers the arrays, while their strings belong to the message.
            defer { free(keys) }

            var headers: [String: [String]] = [:]
            for index in 0..<Int(keyCount) {
                guard let key = keys[index] else { continue }
                var values: UnsafeMutablePointer<UnsafePointer<CChar>?>?
                var valueCount: Int32 = 0
                guard natsMsgHeader_Values(pointer, key, &values, &valueCount) == NATS_OK, let values else { continue }
                defer { free(values) }

                headers[String(cString: key)] = (0..<Int(valueCount)).map { offset in
                    values[offset].map { String(cString: $0) } ?? ""
                }
            }
            return headers
        }
    }
}
