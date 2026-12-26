import Foundation
import GoogleSignIn

@MainActor
enum GoogleAuth {
    /// The app's one saved sign-in, which every token waits on. Nil under a fixture launch, which
    /// signs nobody in.
    static var saved: SavedSignIn?

    enum SignInOutcome {
        case signedIn
        /// An earlier tap's sign-in is still under way and will report for both.
        case alreadySigningIn
        case canceled
        case failed
    }

    static func signIn(presenting vc: UIViewController) async -> SignInOutcome {
        guard let saved else { return .failed }
        let outcome: SignInOutcome? = await saved.signIn {
            do {
                try await GIDSignIn.sharedInstance.signIn(
                    withPresenting: vc,
                    hint: nil,
                    additionalScopes: SavedSignIn.requiredScopes
                )
                return .signedIn
            } catch let error as GIDSignInError where error.code == .canceled {
                return .canceled
            } catch {
                return .failed
            }
        }
        return outcome ?? .alreadySigningIn
    }

    static func signOut() { GIDSignIn.sharedInstance.signOut() }

    /// A fresh access token, refreshing if needed.
    static func accessToken() async throws -> String {
        guard let saved else { throw SheetsError.notAuthorized }
        return try await saved.accessToken()
    }
}

@MainActor
final class GoogleSignInProvider: SignInProvider {
    private let google = GIDSignIn.sharedInstance

    var holdsSignIn: Bool { google.hasPreviousSignIn() }
    var isRestored: Bool { google.currentUser != nil }

    func restore() async throws -> [String] {
        try await google.restorePreviousSignIn().grantedScopes ?? []
    }

    func freshAccessToken() async throws -> String {
        guard let user = google.currentUser else { throw SheetsError.notAuthorized }
        return try await user.refreshTokensIfNeeded().accessToken.tokenString
    }

    func forget() { google.signOut() }
}
