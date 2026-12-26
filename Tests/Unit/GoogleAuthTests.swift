import AppAuthCore
import GoogleSignIn
import Testing

@testable import WorkoutTracker

/// `Sources/` cannot import Google's SDK, so it spells the errors that sign the athlete out.
@Test func theErrorsThatSignTheAthleteOutAreTheOnesGooglesSDKThrows() {
    #expect(SavedSignIn.revoked.domain == OIDOAuthTokenErrorDomain)
    #expect(SavedSignIn.revoked.code == OIDErrorCodeOAuthToken.invalidGrant.rawValue)
    #expect(SavedSignIn.noneHeld.domain == GIDSignInError.errorDomain)
    #expect(SavedSignIn.noneHeld.code == GIDSignInError.hasNoAuthInKeychain.rawValue)
}
