import Foundation
import SwiftData
import Testing

@testable import WorkoutTracker

/// Every log asks for a flush of its own, and a slow sign-in or network holds them all at once.
@MainActor
struct OverlappingFlushTests {
    private let sheet = HeldReadSheetsClient()
    private let app: WorkoutApplication

    init() async throws {
        app = try WorkoutApplication(
            environment: AppEnvironment(
                storage: .inMemory,
                dictationRecords: .inMemory,
                sheetsClient: sheet,
                defaults: .inMemory(),
                now: { Date(timeIntervalSince1970: 1_780_000_000) }
            )
        )
        _ = try await app.selectSpreadsheet(id: "FIXTURE", title: "Fixture Training Log")
    }

    @Test func setsLoggedWhileAFlushIsHeldEachReachTheSheetOnce() async throws {
        sheet.holdNextRead()
        let first = try await logSetAndHoldItsFlush()
        let later = try [1, 2].map { index in
            try log("235x5@7", set: index)
            return Task { await app.sync.flushPending(spreadsheetId: "FIXTURE") }
        }
        let headless = Task { _ = try await app.flush() }
        await Task.yield()

        sheet.release()
        await first.value
        for flush in later { await flush.value }
        try await headless.value

        #expect(sheet.reads == 2, "the three later requests share one flush")
        #expect(Set(sheet.written).count == sheet.written.count, "each list is written once")
        #expect(try await setLogs() == "235x5@7, 235x5@7, 235x5@7")
        #expect(try app.sync.fetchPendingWriteRecords().isEmpty)
        #expect(app.sync.outcome == .clear)
    }

    @Test func aSetLoggedWhileAFlushIsHeldWaitsForItAndNeedsNoOtherRequest() async throws {
        sheet.holdNextRead()
        let first = try await logSetAndHoldItsFlush()
        try log("235x5@7", set: 1)
        let second = Task { await app.sync.flushPending(spreadsheetId: "FIXTURE") }
        await Task.yield()
        #expect(app.sync.isSyncing)

        sheet.release()
        await first.value
        await second.value

        #expect(try await setLogs() == "235x5@7, 235x5@7")
        #expect(!app.sync.isSyncing)
    }

    /// The Back Squat's Notes cell, which holds the Set Logs of all its Sets.
    private func setLogs() async throws -> String? {
        try await app.sheet(tab: nil).cells["K15"]
    }

    private func logSetAndHoldItsFlush() async throws -> Task<Void, Never> {
        try log("235x5@7", set: 0)
        let flush = Task { await app.sync.flushPending(spreadsheetId: "FIXTURE") }
        await sheet.waitUntilHeld()
        return flush
    }

    private func log(_ setLog: String, set index: Int) throws {
        let session = SessionAddress(week: 1, day: 1)
        _ = try app.log(SetAddress(exercise: ExerciseAddress(session: session, order: 0), index: index), setLog: setLog)
    }
}

@MainActor
private final class HeldReadSheetsClient: SheetsClient {
    private let workbook = LocalWorkbookSheetsClient(workbook: WorkbookScenario.freshBlock.workbook())
    private var held = HeldCall(parks: 0)
    private(set) var reads = 0
    private(set) var written: [String] = []

    /// Holds the next read of a tab and counts reads from there.
    func holdNextRead() {
        held = HeldCall()
        reads = 0
    }

    func waitUntilHeld() async {
        await held.waitUntilHeld(orRecord: "The flush never read the Sheet")
    }

    func release() { held.release() }

    func listTabTitles(spreadsheetId: String) async throws -> [String] {
        try await workbook.listTabTitles(spreadsheetId: spreadsheetId)
    }

    func listSpreadsheets(pageToken: String?) async throws -> SpreadsheetListPage {
        try await workbook.listSpreadsheets(pageToken: pageToken)
    }

    func fetchTabSnapshot(spreadsheetId: String, tabName: String) async throws -> SheetSnapshot {
        reads += 1
        await held.hold()
        return try await workbook.fetchTabSnapshot(spreadsheetId: spreadsheetId, tabName: tabName)
    }

    func write(_ cells: [SheetCellWrite], spreadsheetId: String) async throws {
        written += cells.map(\.value)
        try await workbook.write(cells, spreadsheetId: spreadsheetId)
    }
}
