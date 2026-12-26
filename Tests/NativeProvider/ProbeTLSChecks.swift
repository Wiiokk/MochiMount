import Foundation

/// Uses the same read-only probe as a scheduled check. The listener accepts
/// connections on loopback only. No real account is involved.
@main
enum ProbeTLSChecks {
    static func main() async throws {
        let port = Int(CommandLine.arguments[1])!
        let mode = CommandLine.arguments[2]
        let target = URL(string: "https://127.0.0.1:\(port)/fixture")!
        do {
            _ = try await DAVProbe.check(endpoint: target, username: "fixture", password: "unused", timeout: 5)
            fatalError("A broken secure connection must never succeed")
        } catch let error as DAVProbeError {
            switch (mode, error) {
            case ("closed", .secureConnectionInterrupted),
                 ("closed", .network(NSURLErrorNetworkConnectionLost)):
                print("Interrupted TLS connection classified as a transport interruption")
            case ("untrusted", .network(let code))
                where [NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted,
                       NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateHasBadDate,
                       NSURLErrorServerCertificateNotYetValid].contains(code):
                print("URLSession refused the untrusted server certificate")
            default:
                fatalError("Unexpected result for \(mode) · \(error)")
            }
        }
    }
}
