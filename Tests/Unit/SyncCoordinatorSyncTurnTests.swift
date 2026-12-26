import Foundation
import SwiftData
import Testing

@testable import WorkoutTracker

/// A sync's Sheet read and Block replacement take one turn with the flushes. A flush alongside them
/// deletes the pending write that would have kept its Set logged in the cache.
@MainActor
struct SyncTurnTests {
    private let container: ModelContainer
    private let sheet = TurnSheet()
    private let sync: SyncCoordinator

    init() throws {
        container = try ModelContainer(
            for: Block.self,
            PendingWrite.self,
            WriteTargetAuditEntry.self,
            LastPerformedEntry.self,
            HistoryFillCursor.self,
            configurations: ModelConfiguration("sync-turn-\(UUID().uuidString)", isStoredInMemoryOnly: true)
        )
        sync = SyncCoordinator(client: sheet, context: container.mainContext)
    }

    @Test func aSetLoggedDuringASyncsReadStaysLoggedAndIsSentAfterIt() async throws {
        let answer = sheet.holdAnswer(to: "read Block 27")
        let syncing = Task { await sync.sync(spreadsheetId: "sid") }
        await answer.waitUntilHeld(orRecord: "The sync never read the tab")

        let flush = try await log("185x5@8", on: "Squat")
        await sheet.giveAnOverlapItsChance()
        #expect(sheet.calls == ["titles", "read Block 27"])
        answer.release()

        #expect(await syncing.value)
        await flush.value
        #expect(sheet.calls == ["titles", "read Block 27", "read Block 27", "write 185x5@8"])
        #expect(try loggedExercises() == ["Squat"])
        #expect(try sync.fetchPendingWriteRecords().isEmpty)
    }

    /// The sync's own flush goes first. The Set logged while it writes shares the next one.
    @Test func aSetLoggedDuringASyncsOwnFlushIsSentAfterTheSyncsRead() async throws {
        try queue("185x5@8", on: "Squat")
        let landed = sheet.holdAnswer(to: "write 185x5@8")
        let titles = sheet.holdAnswer(to: "titles")
        let syncing = Task { await sync.sync(spreadsheetId: "sid") }
        await landed.waitUntilHeld(orRecord: "The sync never flushed")

        let flush = try await log("135x5@7", on: "Bench Press")
        landed.release()
        await titles.waitUntilHeld(orRecord: "The sync never read the Sheet")
        await sheet.giveAnOverlapItsChance()
        titles.release()

        #expect(await syncing.value)
        await flush.value
        #expect(
            sheet.calls == [
                "read Block 27", "write 185x5@8", "titles", "read Block 27", "read Block 27", "write 135x5@7"
            ]
        )
        #expect(try loggedExercises() == ["Bench Press", "Squat"])
    }

    @Test func aSyncAskedForDuringAFlushReadsOnceThatFlushIsDone() async throws {
        let landed = sheet.holdAnswer(to: "write 185x5@8")
        let flush = try await log("185x5@8", on: "Squat")
        await landed.waitUntilHeld(orRecord: "The flush never wrote")

        let syncing = Task { await sync.sync(spreadsheetId: "sid") }
        await sheet.giveAnOverlapItsChance()
        #expect(sheet.calls == ["read Block 27", "write 185x5@8"])
        landed.release()

        await flush.value
        #expect(await syncing.value)
        #expect(sheet.calls == ["read Block 27", "write 185x5@8", "titles", "read Block 27"])
        #expect(try loggedExercises() == ["Squat"])
    }

    @Test func twoSyncsAtOnceReadOneAfterTheOther() async throws {
        let answer = sheet.holdAnswer(to: "read Block 27")
        let first = Task { await sync.sync(spreadsheetId: "sid") }
        await answer.waitUntilHeld(orRecord: "The first sync never read the tab")
        let second = Task { await sync.sync(spreadsheetId: "sid") }
        await sheet.giveAnOverlapItsChance()
        #expect(sheet.calls == ["titles", "read Block 27"])
        answer.release()

        #expect(await first.value)
        #expect(await second.value)
        #expect(sheet.calls == ["titles", "read Block 27", "titles", "read Block 27"])
        #expect(try container.mainContext.fetchCount(FetchDescriptor<Block>()) == 1)
        #expect(!sync.isSyncing)
    }

    /// No titles stands for a Sheet that cannot be reached.
    @Test(arguments: [nil, ["Intro"]] as [[String]?])
    func aSyncThatReadsNoBlockLetsTheWaitingFlushGo(titles: [String]?) async throws {
        sheet.titles = titles
        let answer = sheet.holdAnswer(to: "titles")
        let syncing = Task { await sync.sync(spreadsheetId: "sid") }
        await answer.waitUntilHeld(orRecord: "The sync never read the Sheet")
        let flush = try await log("185x5@8", on: "Squat")
        answer.release()

        #expect(await syncing.value == false)
        await flush.value
        #expect(sheet.calls == ["titles", "read Block 27", "write 185x5@8"])
        #expect(!sync.isSyncing)
    }

    @Test func aSetLoggedDuringTheExerciseHistoryFillIsSentWithoutWaitingForIt() async throws {
        sheet.titles = ["Block 26", "Block 27"]
        let index = LastPerformedLookupStore(context: container.mainContext)
        let filling = SyncCoordinator(
            client: sheet,
            context: container.mainContext,
            lastPerformed: index,
            historyFill: makeHistoryFill(client: sheet, context: container.mainContext, index: index)
        )
        let oldTab = sheet.holdAnswer(to: "read Block 26")
        #expect(await filling.sync(spreadsheetId: "sid"))
        await oldTab.waitUntilHeld(orRecord: "The fill never read the older tab")

        try queue("185x5@8", on: "Squat")
        let flush = Task { await filling.flushPending(spreadsheetId: "sid") }
        await waitUntil({ sheet.calls.last == "write 185x5@8" }, orRecord: "The flush waited for the fill")
        oldTab.release()
        await flush.value
        _ = await filling.inFlightHistoryFill?.value
    }

    private func queue(_ setLog: String, on exercise: String) throws {
        container.mainContext.insert(
            PendingWrite(
                session: SessionCoordinate(blockTab: "Block 27", address: SessionAddress(week: 1, day: 1)),
                dayNumbering: .headerNumber,
                exerciseName: exercise,
                setIndex: 0,
                column: .notes,
                operation: .upsert,
                valueToWrite: setLog,
                expectedCurrentValue: ""
            )
        )
        try container.mainContext.save()
    }

    /// Queues a Set Log and asks for its flush, as the stage does, and returns once it is asked for.
    private func log(_ setLog: String, on exercise: String) async throws -> Task<Void, Never> {
        try queue(setLog, on: exercise)
        var isAskedFor = false
        let flush = Task {
            isAskedFor = true
            await sync.flushPending(spreadsheetId: "sid")
        }
        await waitUntil({ isAskedFor }, orRecord: "The flush was never asked for")
        return flush
    }

    private func loggedExercises() throws -> [String] {
        try container.mainContext.fetch(FetchDescriptor<ExerciseSet>())
            .filter { $0.state == .logged }
            .compactMap { $0.exercise?.exerciseName.entered }
            .sorted()
    }
}

/// A Sheet that answers from what it held when it was asked, however late the answer arrives.
@MainActor
private final class TurnSheet: SheetsClient {
    /// Nil fails the request.
    var titles: [String]? = ["Block 27"]
    private(set) var calls: [String] = []
    private var held: [String: HeldCall] = [:]
    private var grid = gridFromA1(
        [
            "C12": "Day 1", "S12": "Day 2", "AI12": "Day 3", "AX12": "Day 4",
            "D14": "Sets", "F14": "Reps", "H14": "Load", "K14": "Notes",
            "C15": "Squat", "D15": "1", "F15": "5",
            "C17": "Bench Press", "D17": "1", "F17": "5"
        ],
        rows: 24,
        cols: 60
    )

    /// Holds back the answer to the first such call, which the Sheet has already acted on.
    func holdAnswer(to call: String) -> HeldCall {
        let answer = HeldCall()
        held[call] = answer
        return answer
    }

    /// Lets a call that should be waiting its turn show itself. No event marks a call that never
    /// comes, so this runs its bound out when the code is right.
    func giveAnOverlapItsChance() async {
        let before = calls.count
        for _ in 0..<1_000 {
            if calls.count > before + 1 { return }
            await Task.yield()
        }
    }

    func listTabTitles(spreadsheetId: String) async throws -> [String] {
        let answer = titles
        await receive("titles")
        guard let answer else { throw URLError(.notConnectedToInternet) }
        return answer
    }

    func fetchTabSnapshot(spreadsheetId: String, tabName: String) async throws -> SheetSnapshot {
        let answer = SheetSnapshot(values: grid)
        await receive("read \(tabName)")
        return answer
    }

    func write(_ cells: [SheetCellWrite], spreadsheetId: String) async throws {
        for cell in cells { grid.write([[cell.value]], atRow: cell.row, col: cell.col) }
        await receive("write " + cells.map(\.value).joined(separator: ", "))
    }

    private func receive(_ call: String) async {
        calls.append(call)
        await held[call]?.hold()
    }
}
