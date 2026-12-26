import Foundation
import SwiftData
import Testing

@testable import WorkoutTracker

private func squatGrid(_ log: String) -> SheetGrid {
    historicalGrid(exerciseName: "Squat", log: log, date: "4/24/2026")
}

/// What one run asked the Sheet for, over a fresh fill, as a relaunch or the next sync makes one.
@MainActor
private func tabsRead(
    by request: ExerciseHistoryFill.Request,
    grids: [String: SheetGrid],
    container: ModelContainer,
    build: BuildIdentity = .current
) async -> [String] {
    let client = HistoryFillStubClient(titles: request.tabTitles, grids: grids)
    let fill = makeHistoryFill(
        client: client,
        context: container.mainContext,
        index: LastPerformedLookupStore(context: container.mainContext),
        build: build
    )
    _ = await fill.run(request)
    return await client.recorder.tabs()
}

/// Serves every tab of every spreadsheet, and holds the first read of each tab named in `holds`.
@MainActor
private final class HeldTabsClient: SheetsClient {
    private let grids: [String: SheetGrid]
    private let holds: [String: HeldCall]
    private(set) var reads: [String] = []

    /// Both keyed `spreadsheet/tab`.
    init(grids: [String: SheetGrid], holds: [String: HeldCall]) {
        self.grids = grids
        self.holds = holds
    }

    func listTabTitles(spreadsheetId: String) async throws -> [String] { [] }

    func fetchTabSnapshot(spreadsheetId: String, tabName: String) async throws -> SheetSnapshot {
        let key = "\(spreadsheetId)/\(tabName)"
        reads.append(key)
        await holds[key]?.hold()
        return SheetSnapshot(values: grids[key] ?? [])
    }

    func write(_ cells: [SheetCellWrite], spreadsheetId: String) async throws {}
}

// MARK: - Which tabs a later run reads

@MainActor
@Test func aBlockThatTurnsHistoricalIsReadOnce() async throws {
    let container = try makeHistoryFillContainer()
    let grids = ["Block 27": squatGrid("255x5@8"), "Block 26": squatGrid("245x5@8")]
    let before = squatRequest(titles: ["Block 26", "Block 27"])
    let after = squatRequest(titles: ["Block 26", "Block 27", "Block 28"], currentTab: "Block 28")

    #expect(await tabsRead(by: before, grids: grids, container: container) == ["Block 26"])
    #expect(await tabsRead(by: after, grids: grids, container: container) == ["Block 27"])
    #expect(await tabsRead(by: after, grids: grids, container: container) == [])
    let index = LastPerformedLookupStore(context: container.mainContext)
    #expect(index.entryCount(baseName: "Squat") == 2)
}

/// Block 28 is added, deleted, and added again, so Block 27 takes more Set Logs after its first read.
@MainActor
@Test func aReadTabThatTurnsCurrentIsReadAgainOnceItIsHistorical() async throws {
    let container = try makeHistoryFillContainer()
    let with28 = squatRequest(titles: ["Block 27", "Block 28"], currentTab: "Block 28")
    let without28 = squatRequest(titles: ["Block 27"])

    #expect(await tabsRead(by: with28, grids: ["Block 27": squatGrid("255x5@8")], container: container) == ["Block 27"])
    #expect(await tabsRead(by: without28, grids: [:], container: container) == [])
    #expect(await tabsRead(by: with28, grids: ["Block 27": squatGrid("265x5@8")], container: container) == ["Block 27"])
    let index = LastPerformedLookupStore(context: container.mainContext)
    #expect(index.snapshot.lookup(for: "Squat")?.resultText == "265x5@8")
}

@MainActor
@Test func aTabThatFillsANumberingGapIsTheOnlyOneRead() async throws {
    let container = try makeHistoryFillContainer()
    let gapped = squatRequest(titles: ["Block 24", "Block 26", "Block 27"])
    let filled = squatRequest(titles: ["Block 24", "Block 25", "Block 26", "Block 27"])

    #expect(await tabsRead(by: gapped, grids: [:], container: container) == ["Block 26", "Block 24"])
    #expect(await tabsRead(by: filled, grids: [:], container: container) == ["Block 25"])
}

@MainActor
@Test func aRenamedTabIsReadUnderItsNewTitle() async throws {
    let container = try makeHistoryFillContainer()
    let before = squatRequest(titles: ["Block 25", "Block 26", "Block 27"])
    let after = squatRequest(titles: ["Block 25", "Block - 26", "Block 27"])

    #expect(await tabsRead(by: before, grids: [:], container: container) == ["Block 26", "Block 25"])
    #expect(await tabsRead(by: after, grids: [:], container: container) == ["Block - 26"])
}

@MainActor
@Test func aDeletedTabIsReadAgainWhenItComesBack() async throws {
    let container = try makeHistoryFillContainer()
    let whole = squatRequest(titles: ["Block 25", "Block 26", "Block 27"])
    let deleted = squatRequest(titles: ["Block 25", "Block 27"])

    #expect(await tabsRead(by: whole, grids: [:], container: container) == ["Block 26", "Block 25"])
    #expect(await tabsRead(by: deleted, grids: [:], container: container) == [])
    #expect(await tabsRead(by: whole, grids: [:], container: container) == ["Block 26"])
}

@MainActor
@Test func anExerciseTheCoachAddsLaterFindsItsHistoryInTabsAlreadyRead() async throws {
    let container = try makeHistoryFillContainer()
    let titles = ["Block 25", "Block 26", "Block 27"]
    let grids = [
        "Block 26": squatGrid("245x5@8"),
        "Block 25": historicalGrid(exerciseName: "Zercher Carry", log: "135x5@7", date: "4/17/2026")
    ]
    _ = await tabsRead(by: squatRequest(titles: titles), grids: grids, container: container)

    let withTheCarry = squatRequest(titles: titles, baseNames: ["Squat", "Zercher Carry"])

    #expect(await tabsRead(by: withTheCarry, grids: grids, container: container) == [])
    let index = LastPerformedLookupStore(context: container.mainContext)
    #expect(index.snapshot.lookup(for: "Zercher Carry")?.resultText == "135x5@7")
}

/// An app update can change what the parser finds in a tab, as #1245's Drop lines did.
@MainActor
@Test func anAppUpdateReadsEveryTabOnceMore() async throws {
    let container = try makeHistoryFillContainer()
    let request = squatRequest(titles: ["Block 25", "Block 26", "Block 27"])
    let earlier = BuildIdentity(info: ["CFBundleShortVersionString": "0.1245", "CFBundleVersion": "7"])
    let later = BuildIdentity(info: ["CFBundleShortVersionString": "0.1245", "CFBundleVersion": "8"])

    #expect(await tabsRead(by: request, grids: [:], container: container, build: earlier) == ["Block 26", "Block 25"])
    #expect(await tabsRead(by: request, grids: [:], container: container, build: later) == ["Block 26", "Block 25"])
    #expect(await tabsRead(by: request, grids: [:], container: container, build: later) == [])
}

/// The flush before a sync can fail while the read succeeds, so a retired Block's tab can be read
/// before its last Set Logs reach it.
@MainActor
@Test func aTabWithSetLogsStillQueuedIsReadAgainAfterTheyFlush() async throws {
    let container = try makeHistoryFillContainer()
    let request = squatRequest(titles: ["Block 25", "Block 26", "Block 27"])
    let write = PendingWrite(
        session: SessionCoordinate(blockTab: "Block 26", address: SessionAddress(week: 1, day: 1)),
        dayNumbering: .headerNumber,
        exerciseName: "Squat",
        setIndex: 0,
        column: .notes,
        operation: .upsert,
        valueToWrite: "255x5@8",
        expectedCurrentValue: "245x5@8"
    )
    container.mainContext.insert(write)
    try container.mainContext.save()

    let stale = await tabsRead(by: request, grids: ["Block 26": squatGrid("245x5@8")], container: container)
    #expect(stale == ["Block 26", "Block 25"])

    container.mainContext.delete(write)
    try container.mainContext.save()

    let flushed = await tabsRead(by: request, grids: ["Block 26": squatGrid("255x5@8")], container: container)
    #expect(flushed == ["Block 26"])
    #expect(await tabsRead(by: request, grids: [:], container: container) == [])
    let index = LastPerformedLookupStore(context: container.mainContext)
    #expect(index.snapshot.lookup(for: "Squat")?.resultText == "255x5@8")
}

/// A refused write stays queued until the athlete discards it, and no flush sends it.
@MainActor
@Test func aRefusedWriteDoesNotKeepItsTabUnread() async throws {
    let container = try makeHistoryFillContainer()
    let request = squatRequest(titles: ["Block 26", "Block 27"])
    let write = PendingWrite(
        session: SessionCoordinate(blockTab: "Block 26", address: SessionAddress(week: 1, day: 1)),
        dayNumbering: .headerNumber,
        exerciseName: "Squat",
        setIndex: 0,
        column: .notes,
        operation: .upsert,
        valueToWrite: "255x5@8",
        expectedCurrentValue: ""
    )
    write.markConflict("Expected '', found '245x5@8'")
    container.mainContext.insert(write)
    try container.mainContext.save()

    #expect(await tabsRead(by: request, grids: [:], container: container) == ["Block 26"])
    #expect(await tabsRead(by: request, grids: [:], container: container) == [])
}

// MARK: - Halts

/// A resume point that kept only the deepest tab read would put Block 27 above it and never read it.
@MainActor
@Test func aBlockThatTurnsHistoricalAfterAHaltIsNotSkipped() async throws {
    let container = try makeHistoryFillContainer()
    let titles = ["Block 24", "Block 25", "Block 26", "Block 27"]
    let dropped = HistoryFillStubClient(titles: titles, grids: [:], unreadableTabs: ["Block 25"])
    let fill = makeHistoryFill(
        client: dropped,
        context: container.mainContext,
        index: LastPerformedLookupStore(context: container.mainContext)
    )
    let outcome = await fill.run(squatRequest(titles: titles))
    #expect(outcome == .halted(tab: "Block 25", reason: .unreadable, tabsIngested: 1))

    let next = squatRequest(titles: titles + ["Block 28"], currentTab: "Block 28")

    #expect(await tabsRead(by: next, grids: [:], container: container) == ["Block 27", "Block 25", "Block 24"])
    #expect(await tabsRead(by: next, grids: [:], container: container) == [])
}

/// As when the CLI prints a sync's result and exits. A fetch on a context whose container is gone
/// traps, so without the fill's hold on it this ends the test process.
@MainActor
@Test func aFillThatOutlivesItsApplicationStillHasAStore() async throws {
    let titles = ["Block 26", "Block 27"]
    let client = HistoryFillStubClient(titles: titles, grids: ["Block 26": squatGrid("245x5@8")])
    let fill = try {
        let container = try makeHistoryFillContainer()
        return withExtendedLifetime(container) {
            let context = container.mainContext
            return makeHistoryFill(client: client, context: context, index: LastPerformedLookupStore(context: context))
        }
    }()

    #expect(await fill.run(squatRequest(titles: titles)) == .tabsExhausted(tabsIngested: 1))
}

// MARK: - Two spreadsheets

/// An entry's `source` names no spreadsheet, so the second one's Block 26 lands on the first's.
@MainActor
@Test func switchingSpreadsheetsAndBackRestoresTheFirstOnesHistory() async throws {
    let container = try makeHistoryFillContainer()
    let titles = ["Block 26", "Block 27"]
    let mine = squatRequest(titles: titles)
    let theirs = squatRequest(titles: titles, spreadsheetId: "other")
    let index = LastPerformedLookupStore(context: container.mainContext)

    _ = await tabsRead(by: mine, grids: ["Block 26": squatGrid("245x5@8")], container: container)
    #expect(await tabsRead(by: theirs, grids: ["Block 26": squatGrid("95x5@8")], container: container) == ["Block 26"])
    #expect(try storedReadTabs(in: container.mainContext) == nil)
    #expect(await tabsRead(by: mine, grids: ["Block 26": squatGrid("245x5@8")], container: container) == ["Block 26"])

    #expect(index.entryCount(baseName: "Squat") == 1)
    let restored = LastPerformedLookupStore(context: container.mainContext)
    #expect(restored.snapshot.lookup(for: "Squat")?.resultText == "245x5@8")
}

/// The sync ingests the other spreadsheet's current tab before the fill finds nothing to scan.
@MainActor
@Test func aSpreadsheetWithNoHistoricalTabsStillCostsTheFirstOneItsReadTabs() async throws {
    let container = try makeHistoryFillContainer()
    let mine = squatRequest(titles: ["Block 26", "Block 27"])
    let theirs = squatRequest(titles: ["Block 26"], currentTab: "Block 26", spreadsheetId: "other")

    _ = await tabsRead(by: mine, grids: [:], container: container)
    #expect(await tabsRead(by: theirs, grids: [:], container: container) == [])

    #expect(await tabsRead(by: mine, grids: [:], container: container) == ["Block 26"])
}

@MainActor
@Test func aFillLeftReadingWhenTheSpreadsheetSwitchesIngestsNothingMore() async throws {
    let container = try makeHistoryFillContainer()
    let held = HeldCall()
    let client = HeldTabsClient(
        grids: ["sid/Block 26": squatGrid("245x5@8"), "other/Block 26": squatGrid("95x5@8")],
        holds: ["sid/Block 26": held]
    )
    let index = LastPerformedLookupStore(context: container.mainContext)
    let fill = makeHistoryFill(client: client, context: container.mainContext, index: index)
    let titles = ["Block 25", "Block 26", "Block 27"]

    let first = Task { await fill.run(squatRequest(titles: titles)) }
    await held.waitUntilHeld(orRecord: "the first fill never read Block 26")
    let second = await fill.run(squatRequest(titles: titles, spreadsheetId: "other"))
    held.release()

    #expect(await first.value == .superseded(tabsIngested: 0))
    #expect(second == .tabsExhausted(tabsIngested: 2))
    #expect(client.reads == ["sid/Block 26", "other/Block 26", "other/Block 25"])
    #expect(index.snapshot.lookup(for: "Squat")?.resultText == "95x5@8")
    #expect(try storedReadTabs(in: container.mainContext) == nil)
    #expect(try storedReadTabs(in: container.mainContext, spreadsheetId: "other") == ["Block 26", "Block 25"])
}

@MainActor
@Test func twoOverlappingSyncsLoseNoTabAndTheLaterOneKeepsItsProgress() async throws {
    let container = try makeHistoryFillContainer()
    let firstHold = HeldCall()
    let secondHold = HeldCall()
    let client = HeldTabsClient(
        grids: ["sid/Block 26": squatGrid("245x5@8"), "sid/Block 25": squatGrid("235x5@8"), "sid/Block 24": squatGrid("225x5@8")],
        holds: ["sid/Block 25": firstHold, "sid/Block 24": secondHold]
    )
    let index = LastPerformedLookupStore(context: container.mainContext)
    let fill = makeHistoryFill(client: client, context: container.mainContext, index: index)
    let request = squatRequest(titles: ["Block 24", "Block 25", "Block 26", "Block 27"])

    let first = Task { await fill.run(request) }
    await firstHold.waitUntilHeld(orRecord: "the first fill never read Block 25")
    let second = Task { await fill.run(request) }
    await secondHold.waitUntilHeld(orRecord: "the second fill never read Block 24")
    firstHold.release()

    #expect(await first.value == .superseded(tabsIngested: 1))
    #expect(fill.progress == ExerciseHistoryFill.Progress(tab: "Block 25", tabsCompleted: 1, tabsToScan: 2))
    secondHold.release()
    #expect(await second.value == .tabsExhausted(tabsIngested: 2))
    #expect(fill.progress == nil)
    #expect(client.reads == ["sid/Block 26", "sid/Block 25", "sid/Block 25", "sid/Block 24"])
    #expect(index.entryCount(baseName: "Squat") == 3)
    #expect(try storedReadTabs(in: container.mainContext) == ["Block 26", "Block 25", "Block 24"])
}

// MARK: - Upgrade

private enum SchemaWithDeepestTabAlone: VersionedSchema {
    static var versionIdentifier: Schema.Version { Schema.Version(1, 0, 0) }
    static var models: [any PersistentModel.Type] { [HistoryFillCursor.self] }

    @Model
    final class HistoryFillCursor {
        @Attribute(.unique) var spreadsheetId: String
        var deepestIngestedTab: String
        var updatedAt: Date

        init(spreadsheetId: String, deepestIngestedTab: String) {
            self.spreadsheetId = spreadsheetId
            self.deepestIngestedTab = deepestIngestedTab
            updatedAt = Date(timeIntervalSinceReferenceDate: 100)
        }
    }
}

/// An earlier build's cursor says nothing about which parser read the tabs above it.
@MainActor
@Test func aStoreAnEarlierBuildHaltedInOpensAndReadsEveryTabOnce() async throws {
    try await withOnDiskStoreFile { url in
        do {
            let schema = Schema(versionedSchema: SchemaWithDeepestTabAlone.self)
            let earlier = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url))
            earlier.mainContext.insert(
                SchemaWithDeepestTabAlone.HistoryFillCursor(spreadsheetId: "sid", deepestIngestedTab: "Block 26")
            )
            try earlier.mainContext.save()
        }

        let container = try ModelContainer(
            for: WorkoutApplication.schema,
            configurations: ModelConfiguration(schema: WorkoutApplication.schema, url: url)
        )
        #expect(try storedReadTabs(in: container.mainContext) == [])
        let request = squatRequest(titles: ["Block 25", "Block 26", "Block 27"])

        #expect(await tabsRead(by: request, grids: [:], container: container) == ["Block 26", "Block 25"])
        #expect(await tabsRead(by: request, grids: [:], container: container) == [])
    }
}
