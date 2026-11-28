import Foundation
import NATS
import NATSCore
import Testing

struct TLSIntegrationTests {
    @Test
    func highLevelConfigurationConnectsWithTrustedCA() async throws {
        try await NATSTestServer.withRunningServer(authorization: .anonymous, tls: .server) { server in
            let client = NATSClient(configuration: .init(
                url: server.clientURL.absoluteString,
                reconnect: false,
                tls: NATSTLSConfiguration(caFile: TLSFixtures.caCertificate)
            ))
            let runTask = Task { try await client.run() }

            try await waitFor("connect to the TLS test server") {
                let state = await client.connectionState
                if state == .failed { throw IntegrationTestError.clientConnectionFailed }
                return state == .connected
            }

            await client.shutdown()
            try await runTask.value
            #expect(await client.connectionState == .closed)
        }
    }

    @Test
    func rejectsUntrustedCAsAndMismatchedHostnames() async throws {
        try await NATSTestServer.withRunningServer(authorization: .anonymous, tls: .server) { server in
            let trustedOptions = try options(
                url: server.clientURL.absoluteString,
                caFile: TLSFixtures.caCertificate
            )
            let trustedConnection = NATSConnectionHandle()
            try trustedConnection.connect(options: trustedOptions)
            #expect(trustedConnection.isConnected)
            trustedConnection.close()

            let untrustedOptions = try options(
                url: server.clientURL.absoluteString,
                caFile: TLSFixtures.untrustedCACertificate
            )
            #expect(throws: NATSError.self) {
                try NATSConnectionHandle().connect(options: untrustedOptions)
            }

            var mismatchedURL = URLComponents(url: server.clientURL, resolvingAgainstBaseURL: false)!
            mismatchedURL.host = "localhost"
            let hostnameOptions = try options(
                url: mismatchedURL.url!.absoluteString,
                caFile: TLSFixtures.caCertificate
            )
            #expect(throws: NATSError.self) {
                try NATSConnectionHandle().connect(options: hostnameOptions)
            }
        }
    }

    @Test
    func mutualTLSRequiresAndAcceptsClientCertificate() async throws {
        try await NATSTestServer.withRunningServer(
            authorization: .anonymous,
            tls: .requireClientCertificate
        ) { server in
            let clientOptions = try options(
                url: server.clientURL.absoluteString,
                caFile: TLSFixtures.caCertificate,
                clientCertificateFile: TLSFixtures.clientCertificate,
                clientPrivateKeyFile: TLSFixtures.clientPrivateKey
            )
            let connection = NATSConnectionHandle()
            try connection.connect(options: clientOptions)
            #expect(connection.isConnected)
            connection.close()

            let missingClientCertificate = try options(
                url: server.clientURL.absoluteString,
                caFile: TLSFixtures.caCertificate
            )
            #expect(throws: NATSError.self) {
                try NATSConnectionHandle().connect(options: missingClientCertificate)
            }
        }
    }

    @Test
    func rejectsIncompleteClientCertificatePairAndNativeOptionErrors() {
        let certificateOnly = NATSOptionsHandle()
        #expect(throws: NATSError.self) {
            try certificateOnly.setTLS(clientCertificateFile: TLSFixtures.clientCertificate)
        }

        let keyOnly = NATSOptionsHandle()
        #expect(throws: NATSError.self) {
            try keyOnly.setTLS(clientPrivateKeyFile: TLSFixtures.clientPrivateKey)
        }

        let missingCA = NATSOptionsHandle()
        #expect(throws: NATSError.self) {
            try missingCA.setTLS(caFile: "/missing/swiftnats-test-ca.pem")
        }
    }

    private func options(
        url: String,
        caFile: String,
        clientCertificateFile: String? = nil,
        clientPrivateKeyFile: String? = nil
    ) throws -> NATSOptionsHandle {
        let options = NATSOptionsHandle()
        options.setURL(url)
        try options.setTLS(
            caFile: caFile,
            clientCertificateFile: clientCertificateFile,
            clientPrivateKeyFile: clientPrivateKeyFile
        )
        return options
    }
}
