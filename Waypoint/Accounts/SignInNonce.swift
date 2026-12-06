import CryptoKit
import Foundation
import Security

/// A one-time nonce for an identity-token sign-in.
///
/// The provider (Apple or Google) is given the SHA-256 of `raw` and signs it into the ID token's
/// `nonce` claim; Supabase is given `raw`, hashes it and checks that it matches. A token lifted
/// from another app's sign-in, a log or a replay carries some other nonce (or none), so Supabase
/// refuses it: only a token minted for this very request turns into a session.
struct SignInNonce: Equatable, Sendable {
    let raw: String

    /// What goes to the provider: lowercase hex SHA-256 of `raw`.
    var hashed: String { Self.sha256(raw) }

    /// 32 characters from the system's secure random generator.
    static func make(length: Int = 32) -> SignInNonce {
        precondition(length > 0)
        let charset = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVXYZabcdefghijklmnopqrstuvwxyz-._")
        var bytes = [UInt8](repeating: 0, count: length)
        let status = SecRandomCopyBytes(kSecRandomDefault, length, &bytes)
        if status != errSecSuccess {
            // SecRandomCopyBytes doesn't fail in practice; if it ever did, fall back to the
            // system generator rather than a predictable value.
            var generator = SystemRandomNumberGenerator()
            bytes = (0..<length).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        }
        // 64 symbols: each byte's low six bits pick one with no modulo bias.
        return SignInNonce(raw: String(bytes.map { charset[Int($0) & 63] }))
    }

    static func sha256(_ input: String) -> String {
        SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
