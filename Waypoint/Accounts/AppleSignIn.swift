import AuthenticationServices
import Foundation
import UIKit

/// Turns Apple's authorization result into our `Account`.
///
/// Sign in with Apple is genuinely usable with no server: `ASAuthorizationAppleIDCredential` comes
/// back signed by Apple and carries a stable per-team user identifier. What it can't do without a
/// server is *prove* anything — the identity token has to be verified against Apple's public keys
/// somewhere we control before it means more than "this device said so". Until then this is a
/// local identity, which is exactly what `AccountStore` treats it as.
enum AppleSignIn {
    static func account(from authorization: ASAuthorization) -> Account? {
        guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential else {
            return nil
        }
        return Account(
            id: credential.user,
            provider: .apple,
            // Apple sends name and email only on the very first authorization for an Apple ID and
            // never again — not even after signing out and back in. Storing whatever arrives, and
            // tolerating nil forever after, is the documented behaviour rather than a gap.
            displayName: credential.fullName.flatMap {
                PersonNameComponentsFormatter().string(from: $0).nilIfEmpty
            },
            email: credential.email
        )
    }

    /// Asks Apple to confirm the person once more and hands back a fresh authorization code,
    /// which the `delete-account` server function exchanges to revoke Kova's access with Apple
    /// (Apple asks apps that offer account deletion to revoke their tokens). Codes are single-use
    /// and last five minutes, so it's fetched right at the moment of deletion. Throws if the
    /// person cancels, which cancels the deletion with it.
    @MainActor
    static func freshAuthorizationCode() async throws -> String {
        let request = ASAuthorizationAppleIDProvider().createRequest()
        let controller = ASAuthorizationController(authorizationRequests: [request])
        let delegate = CodeDelegate()
        controller.delegate = delegate
        // Without an anchor the sheet has no window to present over, and with a CarPlay scene
        // connected the system could pick the car's.
        controller.presentationContextProvider = delegate
        let authorization: ASAuthorization = try await withCheckedThrowingContinuation { continuation in
            delegate.continuation = continuation
            controller.performRequests()
        }
        // Keeps the controller and its delegate alive until Apple answers: nothing else holds
        // the controller, and it only holds the delegate weakly.
        withExtendedLifetime((controller, delegate)) {}
        guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
              let data = credential.authorizationCode,
              let code = String(data: data, encoding: .utf8) else {
            throw ASAuthorizationError(.failed)
        }
        return code
    }

    @MainActor
    private final class CodeDelegate: NSObject, ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
        var continuation: CheckedContinuation<ASAuthorization, Error>?

        func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
            PhoneWindow.key ?? ASPresentationAnchor()
        }

        func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
            continuation?.resume(returning: authorization)
            continuation = nil
        }

        func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: Error) {
            continuation?.resume(throwing: error)
            continuation = nil
        }
    }
}

/// The phone's own key window. `connectedScenes` also holds the CarPlay scenes, which are not
/// window scenes: taking the first foreground scene and then casting it found nothing whenever a
/// car was connected and came first.
enum PhoneWindow {
    @MainActor
    static var key: UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first { $0.activationState == .foregroundInactive }
        return scene?.windows.first(where: \.isKeyWindow) ?? scene?.windows.first
    }
}
