import Foundation
import SwiftUI

/// The Google SDK's calls that a saved sign-in needs. Every decision about their answers is
/// `SavedSignIn`'s.
@MainActor
protocol SignInProvider: AnyObject {
    /// Whether the phone holds a sign-in. It asks no network.
    var holdsSignIn: Bool { get }
    /// Whether the held sign-in is loaded, so a token can be asked for.
    var isRestored: Bool { get }
    /// Loads the held sign-in, refreshing its token when it is about to expire, and returns the
    /// scopes it was granted. Google's SDK keeps one completion for a restore and a sign-in alike, so
    /// a second call of either while a restore runs leaves the first caller waiting forever.
    func restore() async throws -> [String]
    func freshAccessToken() async throws -> String
    func forget()
}

/// The Google sign-in the phone kept from an earlier launch. The app opens on it at once and asks
/// Google about it behind the Session, so a slow or missing network never shows onboarding. Only
/// Google turning the sign-in down does.
@MainActor
final class SavedSignIn {
    nonisolated static let requiredScopes = [
        "https://www.googleapis.com/auth/spreadsheets",
        "https://www.googleapis.com/auth/drive.metadata.readonly"
    ]

    private enum Answer {
        case restored
        case refused
        case unreachable(any Error)
    }

    private let provider: any SignInProvider
    private let settings: SettingsStore
    private var restoring: Task<Answer, Never>?
    private var isSigningIn = false

    init(provider: any SignInProvider, settings: SettingsStore) {
        self.provider = provider
        self.settings = settings
        settings.isSignedIn = provider.holdsSignIn
    }

    func restore() async {
        _ = await answer()
    }

    /// A fresh access token, once the restore in flight answers. A restore that found no network is
    /// asked again here, so the next sync or log after the network returns needs no relaunch.
    func accessToken() async throws -> String {
        switch await answer() {
        case .restored: return try await provider.freshAccessToken()
        case .refused: throw SheetsError.notAuthorized
        case .unreachable(let error): throw error
        }
    }

    /// Runs the athlete's own sign-in once no restore can answer in its place. Nil means one was
    /// already under way, as when Connect is tapped again while it waits, and that one goes on alone.
    func signIn<Outcome>(_ present: () async -> Outcome) async -> Outcome? {
        guard !isSigningIn else { return nil }
        isSigningIn = true
        defer { isSigningIn = false }
        _ = await restoring?.value
        return await present()
    }

    private func answer() async -> Answer {
        if let restoring { return await restoring.value }
        if provider.isRestored { return .restored }
        guard !isSigningIn else { return .refused }
        let run = Task { await self.run() }
        restoring = run
        return await run.value
    }

    private func run() async -> Answer {
        defer { restoring = nil }
        let wasSignedIn = settings.isSignedIn
        let answer = await askProvider()
        // A restore that answers after Sign Out saves the sign-in again, so it is forgotten again.
        guard settings.isSignedIn == wasSignedIn else {
            provider.forget()
            return .refused
        }
        switch answer {
        case .restored, .unreachable:
            show(isSignedIn: true)
        case .refused:
            if provider.holdsSignIn { provider.forget() }
            show(isSignedIn: false)
        }
        return answer
    }

    private func askProvider() async -> Answer {
        do {
            let granted = try await provider.restore()
            return Set(Self.requiredScopes).isSubset(of: granted) ? .restored : .refused
        } catch {
            return Self.isRefusal(error) ? .refused : .unreachable(error)
        }
    }

    /// The athlete did nothing here, so it must not animate. Only their own actions (a sheet commit,
    /// a manual sign-in, Sign Out) play the onboarding handoff.
    private func show(isSignedIn: Bool) {
        guard settings.isSignedIn != isSignedIn else { return }
        withTransaction(\.disablesAnimations, true) {
            settings.isSignedIn = isSignedIn
        }
    }
}

extension SavedSignIn {
    /// The two answers that say the sign-in itself is gone: Google revoked or expired it, or the phone
    /// holds none. Any other failure may pass, so it signs nobody out.
    nonisolated static let revoked = (domain: "org.openid.appauth.oauth_token", code: -10)
    nonisolated static let noneHeld = (domain: "com.google.GIDSignIn", code: -4)

    private static func isRefusal(_ error: any Error) -> Bool {
        let error = error as NSError
        return [revoked, noneHeld].contains { $0 == (error.domain, error.code) }
    }
}
