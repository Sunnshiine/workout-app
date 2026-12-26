import Foundation
import Testing

@testable import WorkoutTracker

private let offline = NSError(domain: "org.openid.appauth.general", code: -5)
private let revoked = NSError(domain: "org.openid.appauth.oauth_token", code: -10)
private let noneHeld = NSError(domain: "com.google.GIDSignIn", code: -4)

/// The phone at launch: what an earlier launch left in the keychain and the store, and a Google that
/// answers as each test scripts it.
@MainActor
private struct Launch {
    let google: ScriptedGoogle
    let sheet: TokenGatedSheetsClient
    let app: WorkoutApplication
    let saved: SavedSignIn
    var settings: SettingsStore { app.settings }

    init(_ google: ScriptedGoogle, choosingSheet: Bool = true) async throws {
        self.google = google
        sheet = TokenGatedSheetsClient()
        app = try WorkoutApplication(
            environment: AppEnvironment(
                storage: .inMemory,
                dictationRecords: .inMemory,
                sheetsClient: sheet,
                defaults: .inMemory(),
                now: { Date(timeIntervalSince1970: 1_780_000_000) }
            )
        )
        if choosingSheet {
            _ = try await app.selectSpreadsheet(id: "FIXTURE", title: "Fixture Training Log")
        }
        saved = SavedSignIn(provider: google, settings: app.settings)
        sheet.signIn = saved
    }

    func log(set index: Int) throws {
        let exercise = ExerciseAddress(session: SessionAddress(week: 1, day: 1), order: 0)
        _ = try app.log(SetAddress(exercise: exercise, index: index), setLog: "235x5@7")
    }

    func queuedWrites() throws -> Int { try app.sync.fetchPendingWriteRecords().count }
}

@MainActor
@Test func theFirstScreenComesFromWhatThePhoneHoldsAndAsksNobody() async throws {
    let signedIn = try await Launch(ScriptedGoogle(holding: true))
    #expect(signedIn.settings.isConfigured, "the Session shows before Google answers")
    #expect(signedIn.google.restores == 0)

    let neverSignedIn = try await Launch(ScriptedGoogle(holding: false, answering: [.failure(noneHeld)]))
    #expect(!neverSignedIn.settings.isConfigured)
    await neverSignedIn.saved.restore()
    #expect(!neverSignedIn.settings.isSignedIn)

    let noSheet = try await Launch(ScriptedGoogle(holding: true), choosingSheet: false)
    #expect(!noSheet.settings.isConfigured)
    #expect(OnboardingStep(isSignedIn: noSheet.settings.isSignedIn, showsURLFallback: false) == .sheetPicker)
}

@MainActor
@Test func aLaunchAfterSignOutShowsOnboarding() async throws {
    let launch = try await Launch(ScriptedGoogle(holding: true))
    await launch.saved.restore()
    try await launch.app.connection.signOut()
    launch.google.forget()

    let relaunched = SavedSignIn(provider: launch.google, settings: launch.settings)
    #expect(!launch.settings.isConfigured)
    launch.google.answers = [.failure(noneHeld)]
    await relaunched.restore()
    #expect(!launch.settings.isConfigured)
}

@MainActor
@Test(arguments: [
    Result<[String], NSError>.failure(revoked),
    .success(["https://www.googleapis.com/auth/spreadsheets"])
])
func aSignInGoogleTurnsDownShowsOnboardingAndLosesNothing(answer: Result<[String], NSError>) async throws {
    let launch = try await Launch(ScriptedGoogle(holding: true, answering: [answer]))
    try launch.log(set: 0)
    #expect(launch.settings.isConfigured)

    await launch.app.sync.flushPending(spreadsheetId: "FIXTURE")

    #expect(!launch.settings.isConfigured)
    #expect(!launch.google.holdsSignIn, "the next launch opens on onboarding")
    #expect(launch.settings.spreadsheetId == "FIXTURE")
    #expect(try launch.queuedWrites() == 1)
    #expect(launch.sheet.written.isEmpty)

    launch.google.answers = [.success(SavedSignIn.requiredScopes)]
    _ = await launch.saved.signIn { try? await launch.google.restore() }
    launch.settings.isSignedIn = true
    await launch.app.sync.flushPending(spreadsheetId: "FIXTURE")
    #expect(launch.sheet.written == ["235x5@7"])
}

@MainActor
@Test(arguments: [
    offline,
    NSError(domain: "org.openid.appauth.general", code: -6),
    NSError(domain: "org.openid.appauth.oauth_token", code: -7),
    NSError(domain: "org.openid.appauth.oauth_token", code: -0xF000),
    NSError(domain: "com.google.GIDSignIn", code: -2),
    NSError(domain: "org.openid.appauth.general", code: -10)
])
func aFailureThatMayPassKeepsTheSessionAndTheSignIn(failure: NSError) async throws {
    let launch = try await Launch(ScriptedGoogle(holding: true, answering: [.failure(failure)]))

    await launch.saved.restore()

    #expect(launch.settings.isConfigured)
    #expect(launch.google.holdsSignIn)
    await #expect(throws: failure) { try await launch.saved.accessToken() }
}

@MainActor
@Test func aSetLoggedOfflineReachesTheSheetOnceTheNetworkReturnsWithoutARelaunch() async throws {
    let google = ScriptedGoogle(holding: true, answering: [.failure(offline), .failure(offline), .success(SavedSignIn.requiredScopes)])
    let launch = try await Launch(google)
    await launch.saved.restore()
    try launch.log(set: 0)
    await launch.app.sync.flushPending(spreadsheetId: "FIXTURE")
    #expect(try launch.queuedWrites() == 1)

    #expect(await launch.app.connection.syncNow() == .synced)
    await launch.app.sync.flushPending(spreadsheetId: "FIXTURE")

    #expect(launch.sheet.written == ["235x5@7"])
    #expect(try launch.queuedWrites() == 0)
    #expect(google.restores == 3)
}

@MainActor
@Test func setsLoggedDuringTheLaunchRestoreAreEachSentOnceItAnswers() async throws {
    let launch = try await Launch(ScriptedGoogle(holding: true))
    let restore = try await launch.heldRestore()
    let flushes = try [0, 1, 2].map { index in
        try launch.log(set: index)
        return Task { await launch.app.sync.flushPending(spreadsheetId: "FIXTURE") }
    }
    await Task.yield()
    #expect(try launch.queuedWrites() == 4, "three Set Logs and the Last Set RPE")
    #expect(launch.sheet.written.isEmpty)

    launch.google.held.release()
    await restore.value
    for flush in flushes { await flush.value }

    #expect(Set(launch.sheet.written).count == launch.sheet.written.count, "each list is written once")
    #expect(try await launch.app.sheet(tab: nil).cells["K15"] == "235x5@7, 235x5@7, 235x5@7")
    #expect(try launch.queuedWrites() == 0)
    #expect(launch.app.sync.outcome == .clear)
    #expect(launch.google.restores == 1)
}

@MainActor
@Test func overlappingRestoresAskGoogleOnce() async throws {
    let launch = try await Launch(ScriptedGoogle(holding: true))
    let first = try await launch.heldRestore()
    let second = Task { await launch.saved.restore() }
    let token = Task { try await launch.saved.accessToken() }
    await Task.yield()

    launch.google.held.release()
    await first.value
    await second.value

    #expect(try await token.value == "token")
    #expect(launch.google.restores == 1)
}

@MainActor
@Test(arguments: [Result<[String], NSError>.success(SavedSignIn.requiredScopes), .failure(offline)])
func signOutDuringARestoreIsNotUndoneByItsAnswer(answer: Result<[String], NSError>) async throws {
    let launch = try await Launch(ScriptedGoogle(holding: true, answering: [answer]))
    let restore = try await launch.heldRestore()
    try await launch.app.connection.signOut()
    launch.google.forget()

    launch.google.held.release()
    await restore.value

    #expect(!launch.settings.isSignedIn)
    #expect(!launch.google.holdsSignIn, "the answer saved the sign-in again")
    #expect(!launch.google.isRestored)
}

/// Google's SDK keeps one completion, so a second sign-in would leave the first waiting forever.
@MainActor
@Test func connectTappedAgainWhileARestoreHangsSignsInOnce() async throws {
    let launch = try await Launch(ScriptedGoogle(holding: true, answering: [.failure(revoked)]))
    let restore = try await launch.heldRestore()
    var presented = 0
    let taps = (1...3).map { tap in
        let connect = Task {
            await launch.saved.signIn {
                presented += 1
                return tap
            }
        }
        return connect
    }
    await Task.yield()
    #expect(presented == 0)

    launch.google.held.release()
    await restore.value
    #expect(await taps[0].value == 1)
    #expect(await taps[1].value == nil)
    #expect(await taps[2].value == nil)
    #expect(presented == 1)
    #expect(await launch.saved.signIn { 4 } == 4, "Connect works again after a sign-in ends")
}

@MainActor
@Test func theAthletesOwnSignInWaitsForTheRestoreAndKeepsOthersFromStarting() async throws {
    let launch = try await Launch(ScriptedGoogle(holding: true, answering: [.failure(revoked)]))
    let restore = try await launch.heldRestore()
    let sheetIsUp = HeldCall()
    var presented = false
    let signIn = Task {
        await launch.saved.signIn {
            presented = true
            await sheetIsUp.hold()
            launch.google.signInCompleted()
            launch.settings.isSignedIn = true
        }
    }
    await Task.yield()
    #expect(!presented)

    launch.google.held.release()
    await restore.value
    await sheetIsUp.waitUntilHeld(orRecord: "The sign-in never showed")
    await #expect(throws: SheetsError.notAuthorized) { try await launch.saved.accessToken() }
    #expect(launch.google.restores == 1, "a restore now would take the sign-in's answer")
    sheetIsUp.release()
    _ = await signIn.value

    #expect(launch.settings.isSignedIn)
    #expect(try await launch.saved.accessToken() == "token")
}

/// The press's flush waits for the restore the launch began, asks for none of its own, and holds the
/// run no longer than any other flush.
@MainActor
@Test func aSetSaidWhileTheLaunchRestoreRunsIsSentOnceItAnswers() async throws {
    let press = try await PressDuringTheRestore()
    let run = Task { await press.harness.background.run() }
    let clock = press.harness.clock
    await clock.waitUntilSleeping(until: clock.now + VoiceActivity.frameDuration, orRecord: "It never started listening")
    clock.advance(by: SetDictation.silenceWindow)
    await clock.waitUntilSleeping(until: clock.now + HeadlessWrites.flushWait, orRecord: "The flush never waited")
    clock.advance(by: HeadlessWrites.flushWait)

    #expect(await run.value == .logged(SetLog(weight: .pounds(235), reps: 5, rpe: .seven), at: ActiveSetID(exerciseOrder: 0, setIndex: 0)))
    #expect(try press.harness.app.sync.fetchPendingWriteRecords().count == 1)

    await press.googleAnswers()
    _ = await press.harness.background.flushing?.value
    try press.expectOneSetLogSent()
}

@MainActor
@Test func aChipPressedWhileTheLaunchRestoreRunsIsSentOnceItAnswers() async throws {
    let press = try await PressDuringTheRestore()
    let chips = press.harness.chips
    let run = Task { await chips.logSet(setIdentity: press.harness.identity(), reps: 5, rpe: "7") }
    await waitUntil({ press.harness.app.sync.isSyncing }, orRecord: "The press never flushed")
    #expect(press.sheet.written.isEmpty)

    await press.googleAnswers()
    let clock = press.harness.clock
    await clock.waitUntilSleeping(until: clock.now + LockScreenPress.readbackHold, orRecord: "The readback never held")
    clock.advance(by: LockScreenPress.readbackHold)
    _ = await run.value
    try press.expectOneSetLogSent()
}

@MainActor
private struct PressDuringTheRestore {
    let harness: BackgroundDictationHarness
    let sheet = TokenGatedSheetsClient()
    private let google = ScriptedGoogle(holding: true)
    private let restore: Task<Void, Never>

    init() async throws {
        harness = try await BackgroundDictationHarness(hearing: ["235 for 5 at 7"], sheet: sheet)
        let saved = SavedSignIn(provider: google, settings: harness.app.settings)
        sheet.signIn = saved
        google.held = HeldCall()
        restore = Task { await saved.restore() }
        await google.held.waitUntilHeld(orRecord: "Google was never asked")
    }

    func googleAnswers() async {
        google.held.release()
        await restore.value
    }

    func expectOneSetLogSent() throws {
        #expect(sheet.written == ["235x5@7"])
        #expect(try harness.app.sync.fetchPendingWriteRecords().isEmpty)
        #expect(google.restores == 1)
    }
}

/// A press can launch the app before the phone's first unlock, when the keychain reads as empty.
@MainActor
@Test func aSignInTheKeychainHidAtLaunchComesBackOnTheNextRestore() async throws {
    let launch = try await Launch(ScriptedGoogle(holding: false, answering: [.failure(noneHeld), .success(SavedSignIn.requiredScopes)]))
    await launch.saved.restore()
    #expect(!launch.settings.isConfigured)
    #expect(launch.google.forgets == 0, "forgetting would drop the sign-in the phone still holds")

    await launch.saved.restore()
    #expect(launch.settings.isConfigured)
}

extension Launch {
    /// A launch restore Google has yet to answer.
    fileprivate func heldRestore() async throws -> Task<Void, Never> {
        google.held = HeldCall()
        let restore = Task { await saved.restore() }
        await google.held.waitUntilHeld(orRecord: "Google was never asked")
        return restore
    }
}

/// Google's SDK as GoogleSignIn 8.0.0 behaves: a restore that succeeds saves the sign-in again, even
/// after a sign-out, and one that fails leaves it held.
@MainActor
final class ScriptedGoogle: SignInProvider {
    private(set) var holdsSignIn: Bool
    private(set) var isRestored = false
    private(set) var restores = 0
    private(set) var forgets = 0
    /// Its last answer repeats.
    var answers: [Result<[String], NSError>]
    var held = HeldCall(parks: 0)

    init(holding: Bool, answering answers: [Result<[String], NSError>] = [.success(SavedSignIn.requiredScopes)]) {
        holdsSignIn = holding
        self.answers = answers
    }

    func restore() async throws -> [String] {
        restores += 1
        let answer = answers.count > 1 ? answers.removeFirst() : answers[0]
        await held.hold()
        let scopes = try answer.get()
        signInCompleted()
        return scopes
    }

    func signInCompleted() {
        holdsSignIn = true
        isRestored = true
    }

    func freshAccessToken() async throws -> String {
        guard isRestored else { throw SheetsError.notAuthorized }
        return "token"
    }

    func forget() {
        forgets += 1
        holdsSignIn = false
        isRestored = false
    }
}

/// The local workbook behind the token every live request asks for first.
@MainActor
final class TokenGatedSheetsClient: SheetsClient {
    /// Nil lets the test's own setup read the workbook before the launch.
    var signIn: SavedSignIn?
    private(set) var written: [String] = []
    private let workbook = LocalWorkbookSheetsClient(workbook: WorkbookScenario.freshBlock.workbook())

    func listTabTitles(spreadsheetId: String) async throws -> [String] {
        _ = try await signIn?.accessToken()
        return try await workbook.listTabTitles(spreadsheetId: spreadsheetId)
    }

    func listSpreadsheets(pageToken: String?) async throws -> SpreadsheetListPage {
        _ = try await signIn?.accessToken()
        return try await workbook.listSpreadsheets(pageToken: pageToken)
    }

    func fetchTabSnapshot(spreadsheetId: String, tabName: String) async throws -> SheetSnapshot {
        _ = try await signIn?.accessToken()
        return try await workbook.fetchTabSnapshot(spreadsheetId: spreadsheetId, tabName: tabName)
    }

    func write(_ cells: [SheetCellWrite], spreadsheetId: String) async throws {
        _ = try await signIn?.accessToken()
        written += cells.map(\.value)
        try await workbook.write(cells, spreadsheetId: spreadsheetId)
    }
}
