# Swift NATS Client

The Swift NATS Client library provides a modern, idiomatic, async/await-based API for [NATS](https://nats.io) messaging, inspired by swift-kafka-client and leveraging [Swift's concurrency features](https://docs.swift.org/swift-book/LanguageGuide/Concurrency.html). This package wraps the native [CNATS](https://github.com/nats-io/nats.c) C library.

The Core NATS beta uses Swift 6.4.1 and declares macOS 13 as its minimum macOS deployment target. CI covers Ubuntu 24.04 and arm64 macOS with Xcode 27. Public APIs can change before 1.0.

## Adding SwiftNATSClient as a Dependency

To use the `NATS` library in a SwiftPM project, add the following line to the dependencies in your `Package.swift` file:

```swift
.package(url: "https://github.com/stalkermv/SwiftNATSClient", branch: "main")
```

Include `"NATS"` as a dependency for your executable target:

```swift
.target(name: "<target>", dependencies: [
    .product(name: "NATS", package: "SwiftNATSClient"),
]),
```

Finally, add `import NATS` to your source code.

## Usage

You can run the client in a structured task or add it to a Swift Service Lifecycle `ServiceGroup`. [ServiceGroup documentation](https://swiftpackageindex.com/swift-server/swift-service-lifecycle/main/documentation/servicelifecycle/servicegroup)

### Connect, Publish, Subscribe

Start `run()` or the `ServiceGroup`, then call `waitUntilConnected()` to wait for a usable connection. The method also waits during native reconnects. It throws when the timeout expires, the client closes, or the connection attempt fails.

```swift
import Foundation
import NATS

let client = NATSClient(configuration: .init())

try await withThrowingTaskGroup(of: Void.self) { tasks in
    tasks.addTask { try await client.run() }
    try await client.waitUntilConnected()

    let subject = "demo.subject"
    let messages = try await client.subscribe(subject: subject, queueGroup: nil, bufferSize: 32)
    try await client.publish(subject: subject, data: Data("hello NATS".utf8))

    for try await message in messages {
        print(message.string ?? "")
        break
    }

    await client.shutdown()
    try await tasks.waitForAll()
}
```

### Authentication

NATS supports several authentication mechanisms. You can configure them via `NATSClientConfiguration`:

```swift
// Username/Password
let config = NATSClientConfiguration(auth: .userPassword(user: "app", password: "app"))

// Token
let config = NATSClientConfiguration(auth: .token("mytoken"))

// NKey/JWT credentials file
let config = NATSClientConfiguration(auth: .jwtCredsFile(file: "/path/to/user.creds"))
```

For a standalone NKey user seed, use `.nkey(seed:)`.

### TLS

Supply `tls` to require TLS and configure trusted CA certificates. For mutual TLS, provide the PEM client certificate chain and private key together. Server certificate and hostname verification are enabled.

```swift
let config = NATSClientConfiguration(
    url: "tls://broker.example:4222",
    tls: .init(
        caFile: "/path/to/ca.pem",
        clientCertificateFile: "/path/to/client.pem",
        clientPrivateKeyFile: "/path/to/client-key.pem"
    )
)
```

### Request, reply, and headers

Supply `[String: [String]]` headers when publishing or requesting. Incoming messages expose their headers and the optional `replyTo` subject. A responder can use that subject through `respond(to:data:headers:)`.

Start the responder and confirm its subscription before sending requests.

```swift
let requests = try await client.subscribe(subject: "service.echo", queueGroup: "echo-workers")
for try await request in requests {
    try await client.respond(to: request, data: request.data, headers: request.headers)
}
```

From a requester, await the first response.

```swift
let reply = try await client.request(
    subject: "service.echo",
    data: Data("hello".utf8),
    headers: ["Trace-ID": ["example"]],
    timeout: 2
)
```

`NATSRequestError.noResponders` indicates that the server found no subscriber for the request. `NATSRequestError.timeout` means no reply arrived before the deadline.

### Server failover

Set `fallbackServers` to supply alternate servers. The client tries the primary URL first, followed by the configured fallbacks. With reconnect enabled, it restores existing subscriptions when it connects to another server.

```swift
let config = NATSClientConfiguration(
    url: "nats://primary.example:4222",
    fallbackServers: ["nats://backup.example:4222"]
)
```

After publishing, call `try await client.flush()` when you need the broker to confirm it processed the queued protocol commands.

### Confirmed subscriptions and queue groups

For a subscription that must be ready before it returns, use the bounded async API. It waits for the broker to process `SUB` (or queue `SUB`) and buffers up to the configured number of messages. If the consumer falls behind and the buffer fills, iteration throws `NATSSubscriptionError.slowConsumer` after buffered messages are delivered.

```swift
let stream = try await client.subscribe(
    subject: "orders.created",
    queueGroup: "order-workers",
    bufferSize: 128
)

for try await message in stream {
    await process(message)
}
```

Pass `queueGroup: nil` for a regular subscription. The existing non-throwing `subscribe(subject:)` API remains available.

### Graceful shutdown

`shutdown()` and ServiceLifecycle graceful shutdown drain the native connection before closing it. Active subscriptions can receive pending messages during drain. Set `drainTimeout` in seconds to change the default five-second deadline. The client closes the connection if drain times out. Cancelling the task running `run()` closes the connection immediately.

## CNATS

This package depends on [the `nats.c` library](https://github.com/nats-io/nats.c), included as a submodule.

### Dependencies

The build uses OpenSSL 3 and discovers it through `pkg-config`.

```bash
# Debian and Ubuntu
sudo apt-get install libssl-dev pkg-config

# macOS
brew install openssl@3 pkgconf
export PKG_CONFIG_PATH="$(brew --prefix openssl@3)/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
```

## Development Setup

Use the Swift toolchain pinned in `.swift-version`. If you use Swiftly, install it with `swiftly install 6.4.1`.

```bash
git submodule update --init --recursive
swift test
swift test -c release
```

The integration tests launch their own broker. They look for `nats-server` on `PATH` or use the binary specified by `NATS_SERVER_PATH`. CI uses NATS Server 2.11.8. On macOS, `brew install nats-server` provides a broker for local testing.

Run `bash Scripts/smoke-consumer.sh` to build and run a temporary SwiftPM executable that imports `NATS` from the current Git revision.

## License

Licensed under Apache License v2.0. See [LICENSE](LICENSE).
