import CryptoKit
import Foundation

/// A server-signed capability lease. Only the pinned verification key is shipped in the app.
struct MovieActivationGrant {
    enum Scope: String, Hashable {
        case projects, editing, media, export, agent
    }

    private struct Claims: Decodable {
        let v: Int
        let aud: String
        let device: String
        let iat: Int64
        let exp: Int64
        let scopes: [String]
    }

    private static let publicKey: Curve25519.Signing.PublicKey? = {
        guard let url = Bundle.main.url(forResource: "ActivationSigningPublicKey", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8),
              let bytes = decode(text.trimmingCharacters(in: .whitespacesAndNewlines)), bytes.count == 32 else { return nil }
        return try? Curve25519.Signing.PublicKey(rawRepresentation: bytes)
    }()

    private let scopes: Set<Scope>
    private let expiresAt: Date
    let deadline: ContinuousClock.Instant

    func permits(_ scope: Scope) -> Bool {
        scopes.contains(scope) && Date.now < expiresAt && ContinuousClock.now < deadline
    }

    static func verify(_ compact: String, token: String) -> Self? {
        guard let publicKey else { return nil }
        return verify(compact, token: token, publicKey: publicKey)
    }

    static func verify(_ compact: String, token: String, publicKey: Curve25519.Signing.PublicKey) -> Self? {
        guard compact.utf8.count <= 4096 else { return nil }
        let segments = compact.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count == 2, let payload = decode(String(segments[0])),
              let signature = decode(String(segments[1])), signature.count == 64,
              publicKey.isValidSignature(signature, for: Data(segments[0].utf8)),
              let claims = try? JSONDecoder().decode(Claims.self, from: payload),
              claims.v == 1, claims.aud == "aiyoumovie-desktop", claims.iat > 0,
              claims.exp > claims.iat, claims.exp - claims.iat <= 14_400 else { return nil }
        let device = SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
        let now = Date.now
        let expiresAt = Date(timeIntervalSince1970: TimeInterval(claims.exp))
        guard claims.device == device, TimeInterval(claims.iat) <= now.timeIntervalSince1970 + 60,
              expiresAt > now else { return nil }
        let scopes = Set(claims.scopes.compactMap(Scope.init(rawValue:)))
        return Self(scopes: scopes, expiresAt: expiresAt,
                    deadline: ContinuousClock.now.advanced(by: .seconds(expiresAt.timeIntervalSince(now))))
    }

    private static func decode(_ segment: String) -> Data? {
        guard !segment.isEmpty, segment.utf8.allSatisfy({
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }) else { return nil }
        let standard = segment.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padding = String(repeating: "=", count: (4 - standard.count % 4) % 4)
        return Data(base64Encoded: standard + padding)
    }
}
