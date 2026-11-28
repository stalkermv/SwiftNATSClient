import Foundation

enum TLSFixtures {
    static let caCertificate = path("ca", extension: "crt")
    static let untrustedCACertificate = path("wrong-ca", extension: "crt")
    static let serverCertificate = path("server", extension: "crt")
    static let serverPrivateKey = path("server", extension: "key")
    static let clientCertificate = path("client", extension: "crt")
    static let clientPrivateKey = path("client", extension: "key")

    private static func path(_ name: String, extension fileExtension: String) -> String {
        Bundle.module.url(forResource: name, withExtension: fileExtension, subdirectory: "Fixtures")!.path
    }
}
