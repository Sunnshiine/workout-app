import Foundation
import SwiftData
import Testing

@testable import WorkoutTracker

/// Pending in a context, this makes its `save()` throw until it is given a part.
@Model
final class UnsavableModel {
    @Relationship(minimumModelCount: 1, maximumModelCount: 4) var parts: [UnsavableModelPart] = []
    init() {}
}

@Model
final class UnsavableModelPart {
    init() {}
}

/// The store changes its snapshot in memory, one entry at a time. These hold that snapshot equal to
/// one built from every stored row, whatever order the writes came in.
@MainActor
@Suite struct LastPerformedSnapshotRebuildTests {
    private static let names: [ExerciseName] = [
        "Bench Press", "1:0:1 Bench Press", "Bench Presss", "Comp BP", "Squat", "3-0:1:0 Squat", "Leg Press or Hack Squat", "Hack Squat"
    ]
    /// Names no entry holds, for the second tier, the third, and no match.
    private static let unlogged: [ExerciseName] = ["5:1:0 Bench Press", "Bench Pres", "4:0:0 Hack Squats", "Leg Press", "Deadlift"]
    private static let sessions = ["Block 26", "Block 27"].flatMap { tab in
        (1...3).map { SessionCoordinate(blockTab: tab, address: SessionAddress(week: 1, day: $0)) }
    }
    private static let dates = [Date.distantPast, day(100), day(200), day(300)]

    @Test(arguments: [1, 2, 3, 5, 8, 13] as [UInt64])
    func everyOperationLeavesWhatAFullRebuildGives(seed: UInt64) throws {
        var generator = DifferentialStateTests.SplitMix64(seed: seed)
        let container = try inMemoryContainer()
        let store = LastPerformedLookupStore(context: container.mainContext)

        for step in 0..<40 {
            let stored = try rows(in: container)
            switch Int.random(in: 0..<10, using: &generator) {
            case 0..<4:
                let batch = (0..<Int.random(in: 1...6, using: &generator)).map { _ in drawn(using: &generator) }
                try store.ingest((batch + batch.prefix(Int.random(in: 0...1, using: &generator))).map(LastPerformedEntry.init))
            case 4:
                try store.ingest(stored.map(LastPerformedEntry.init))
            case 5..<8:
                guard let edited = stored.randomElement(using: &generator) else { continue }
                let new = drawn(using: &generator)
                try store.ingest([
                    entry(edited.exerciseName, new.resultText, on: new.performedOn, in: edited.source)
                ])
            default:
                let retracted = stored.randomElement(using: &generator) ?? drawn(using: &generator)
                try store.retract(enteredName: retracted.exerciseName.entered, source: retracted.source)
            }
            let excluded = Self.sessions[step % Self.sessions.count]
            try expectARebuild(store, over: container, excluding: excluded, "seed \(seed), step \(step)")
        }
        #expect(try !rows(in: container).isEmpty)
    }

    @Test func aTieInDateGoesToTheEntryIngestedLater() throws {
        let container = try inMemoryContainer()
        let store = LastPerformedLookupStore(context: container.mainContext)
        try store.ingest([entry("1:0:1 Squat", "185x5@8", on: .distantPast, in: "Block 26 · W1 D1")])
        try store.ingest([entry("Squat", "195x5@8", on: .distantPast, in: "Block 26 · W1 D2")])
        try store.ingest([entry("Squats", "205x5@8", on: .distantPast, in: "Block 26 · W1 D3")])

        // An edit keeps the entry's place in ingest order, so it does not start to win the tie.
        try store.ingest([entry("1:0:1 Squat", "190x5@8", on: .distantPast, in: "Block 26 · W1 D1")])

        #expect(store.snapshot.lookup(for: "3:0:0 Squat")?.resultText == "195x5@8")
        #expect(store.snapshot.lookup(for: "Squatz")?.resultText == "205x5@8")
        #expect(store.snapshot.history(for: "Squat").map(\.resultText) == ["190x5@8", "195x5@8", "205x5@8"])
        withExtendedLifetime(container) {}
    }

    @Test func anEntryMovedToAnOlderDateUncoversTheNextNewest() throws {
        let container = try inMemoryContainer()
        let store = LastPerformedLookupStore(context: container.mainContext)
        try store.ingest([entry("Squat", "185x5@8", on: Self.day(100), in: "Block 26 · W1 D1")])
        try store.ingest([entry("Squat", "205x5@8", on: Self.day(200), in: "Block 26 · W1 D2")])

        try store.ingest([entry("Squat", "205x5@8", on: Self.day(50), in: "Block 26 · W1 D2")])

        #expect(store.snapshot.lookup(for: "Squat")?.resultText == "185x5@8")
        #expect(store.snapshot.history(for: "Squat").map(\.resultText) == ["185x5@8", "205x5@8"])
        withExtendedLifetime(container) {}
    }

    @Test func aRetractedEntryUncoversTheNextNewest() throws {
        let container = try inMemoryContainer()
        let store = LastPerformedLookupStore(context: container.mainContext)
        try store.ingest([entry("Squat", "185x5@8", on: Self.day(100), in: "Block 26 · W1 D1")])
        try store.ingest([entry("Squat", "205x5@8", on: Self.day(200), in: "Block 26 · W1 D2")])

        try store.retract(enteredName: "Squat", source: "Block 26 · W1 D2")
        #expect(store.snapshot.lookup(for: "Squat")?.resultText == "185x5@8")

        try store.retract(enteredName: "Squat", source: "Block 26 · W1 D1")
        #expect(store.snapshot.lookup(for: "Squat") == nil)
        #expect(store.entryCount(baseName: "Squat") == 0)
        withExtendedLifetime(container) {}
    }

    /// The dedup key compares byte for byte (`ExerciseName`), and Swift's `==` on text does not.
    @Test func twoSpellingsOfOneAccentStayTwoEntries() throws {
        let container = try inMemoryContainer()
        let store = LastPerformedLookupStore(context: container.mainContext)
        let composed = ExerciseName(entered: "D\u{E9}velopp\u{E9}")
        let decomposed = ExerciseName(entered: "De\u{301}veloppe\u{301}")
        try store.ingest([entry(composed, "95x5@8", on: Self.day(100), in: "Block 26 · W1 D1")])
        try store.ingest([entry(decomposed, "100x5@8", on: Self.day(100), in: "Block 26 · W1 D1")])

        try store.ingest([entry(composed, "105x5@8", on: Self.day(100), in: "Block 26 · W1 D1")])

        #expect(try rows(in: container).map(\.resultText) == ["105x5@8", "100x5@8"])
        #expect(store.snapshot.history(for: composed).map(\.resultText) == ["105x5@8", "100x5@8"])

        try store.ingest([composed, decomposed].map { entry($0, "110x5@8", on: Self.day(200), in: "Block 26 · W1 D2") })
        #expect(try rows(in: container).count == 4)
    }

    /// The work an ingest does, seen from outside: a row of another Exercise that only a read of the
    /// whole table could find stays unread.
    @Test func anIngestReadsNoRowItDoesNotChange() throws {
        let container = try inMemoryContainer()
        let store = LastPerformedLookupStore(context: container.mainContext)
        container.mainContext.insert(entry("Deadlift", "405x3@8", on: Self.day(100), in: "Block 26 · W1 D1"))
        try container.mainContext.save()

        try store.ingest([entry("Squat", "185x5@8", on: Self.day(100), in: "Block 26 · W1 D1")])
        try store.ingest([entry("Squat", "190x5@8", on: Self.day(100), in: "Block 26 · W1 D1")])
        try store.retract(enteredName: "Squat", source: "Block 26 · W1 D1")

        #expect(store.snapshot.lookup(for: "Deadlift") == nil)
        withExtendedLifetime(container) {}
    }

    @Test func aRowDeletedBehindTheStoreIsIngestedAgain() throws {
        let container = try inMemoryContainer()
        let store = LastPerformedLookupStore(context: container.mainContext)
        try store.ingest([
            entry("Squat", "185x5@8", on: Self.day(100), in: "Block 26 · W1 D1"),
            entry("Deadlift", "405x3@8", on: Self.day(100), in: "Block 26 · W1 D1")
        ])
        try container.mainContext.delete(model: LastPerformedEntry.self)
        try container.mainContext.save()

        try store.ingest([entry("Squat", "190x5@8", on: Self.day(100), in: "Block 26 · W1 D1")])

        try expectARebuild(store, over: container, excluding: Self.sessions[0], "after the delete")
        #expect(store.snapshot.lookup(for: "Squat")?.resultText == "190x5@8")
        #expect(store.snapshot.lookup(for: "Deadlift") == nil)
    }

    @Test func observersHearOnlyAnOperationThatChangesTheSnapshot() throws {
        let container = try inMemoryContainer()
        let store = LastPerformedLookupStore(context: container.mainContext)
        func notifications(_ operation: () throws -> Void) rethrows -> Int {
            let changes = ObservedChanges()
            changes.watch { _ = store.snapshot }
            try operation()
            return changes.fired
        }
        let squat = { entry("Squat", $0, on: Self.day(100), in: "Block 26 · W1 D1") }

        #expect(try notifications { try store.ingest([squat("185x5@8"), entry("Row", "95x8", on: Self.day(1), in: "x")]) } == 1)
        #expect(try notifications { try store.ingest([squat("185x5@8")]) } == 0)
        #expect(try notifications { try store.ingest([squat("190x5@8"), squat("185x5@8")]) } == 0)
        #expect(try notifications { try store.ingest([]) } == 0)
        #expect(try notifications { try store.ingest([squat("190x5@8")]) } == 1)
        #expect(try notifications { try store.retract(enteredName: "Squat", source: "Block 27 · W1 D1") } == 0)
        #expect(try notifications { try store.retract(enteredName: "Squat", source: "Block 26 · W1 D1") } == 1)
        withExtendedLifetime(container) {}
    }

    /// What a refused save left pending can still land with a later save, or a rollback can drop it.
    @Test(arguments: ["ingest", "edit", "retract"], [true, false])
    func aRefusedSaveLeavesTheSnapshotAndTheNextOneCatchesUp(refused: String, rollsBack: Bool) throws {
        let container = try ModelContainer(
            for: LastPerformedEntry.self,
            UnsavableModel.self,
            configurations: ModelConfiguration("refused-\(UUID().uuidString)", isStoredInMemoryOnly: true)
        )
        let context = container.mainContext
        let store = LastPerformedLookupStore(context: context)
        try store.ingest([entry("Squat", "185x5@8", on: Self.day(100), in: "Block 26 · W1 D1")])
        let before = store.snapshot

        let unsavable = UnsavableModel()
        context.insert(unsavable)
        #expect(throws: (any Error).self) {
            switch refused {
            case "ingest": try store.ingest([entry("Row", "95x8@8", on: Self.day(200), in: "Block 26 · W1 D1")])
            case "edit": try store.ingest([entry("Squat", "205x5@8", on: Self.day(200), in: "Block 26 · W1 D1")])
            default: try store.retract(enteredName: "Squat", source: "Block 26 · W1 D1")
            }
        }
        #expect(store.snapshot == before)
        if rollsBack { context.rollback() } else { unsavable.parts = [UnsavableModelPart()] }

        try store.ingest([entry("Deadlift", "405x3@8", on: Self.day(300), in: "Block 26 · W1 D1")])
        try expectARebuild(store, over: container, excluding: Self.sessions[0], "after the refused \(refused), rolled back: \(rollsBack)")
        #expect(store.snapshot.lookup(for: "Deadlift")?.resultText == "405x3@8")
        let landed = ["ingest": "185x5@8", "edit": "205x5@8", "retract": nil][refused] ?? nil
        #expect(store.snapshot.lookup(for: "Squat")?.resultText == (rollsBack ? "185x5@8" : landed))
    }

    /// The same equality through the paths the app writes by, on the one context they share.
    @Test func everyWayTheAppWritesLeavesWhatARebuildGives() async throws {
        let container = try ModelContainer(
            for: Block.self,
            PendingWrite.self,
            WriteTargetAuditEntry.self,
            LastPerformedEntry.self,
            HistoryFillCursor.self,
            UnsavableModel.self,
            configurations: ModelConfiguration("app-writes-\(UUID().uuidString)", isStoredInMemoryOnly: true)
        )
        let context = container.mainContext
        let client = HistoryFillStubClient(
            titles: ["Block 24", "Block 25", "Block 26", "Block 27"],
            grids: [
                "Block 24": historicalGrid(exerciseName: "Back Squat", log: "225x5@8", date: "4/3/2026"),
                "Block 25": historicalGrid(exerciseName: "1:0:1 Back Squat", log: "235x5@8", date: "4/10/2026"),
                "Block 26": historicalGrid(exerciseName: "Back Squat", log: "245x5@8", date: "4/10/2026"),
                "Block 27": try #require(WorkbookScenario.freshBlock.workbook().tabs["Block 27"]).snapshot.values
            ]
        )
        let index = LastPerformedLookupStore(context: context)
        let workout = WorkoutStore(context: context, defaults: .inMemory(), lastPerformed: index)
        let sync = SyncCoordinator(
            client: client,
            context: context,
            lastPerformed: index,
            historyFill: makeHistoryFill(client: client, context: context, index: index)
        )
        func firstSets() throws -> [ExerciseSet] {
            let session = try #require(workout.block?.session(at: SessionAddress(week: 1, day: 1)))
            let squat = try #require(session.exercises.first { $0.exerciseName == "Back Squat" })
            return squat.sets.sorted { $0.index < $1.index }
        }
        func latest() -> String? { index.snapshot.lookup(for: "Back Squat")?.resultText }
        func syncAndFill() async {
            #expect(await sync.sync(spreadsheetId: "sid"))
            _ = await sync.inFlightHistoryFill?.value
            workout.reload()
        }

        let session = SessionCoordinate(blockTab: "Block 27", address: SessionAddress(week: 1, day: 1))
        await syncAndFill()
        try expectARebuild(index, over: container, excluding: session, "history fill")
        #expect(index.entryCount(baseName: "Back Squat") == 3)

        var sets = try firstSets()
        try workout.log(sets[0], as: SetLog(weight: .pounds(255), reps: 5, rpe: .eight))
        try expectARebuild(index, over: container, excluding: session, "log")
        #expect(index.entryCount(baseName: "Back Squat") == 4)

        try workout.log(sets[0], as: SetLog(weight: .pounds(265), reps: 5, rpe: .nine))
        try expectARebuild(index, over: container, excluding: session, "edit")
        #expect(latest() == "265x5@9")

        try workout.skip(sets[1])
        try expectARebuild(index, over: container, excluding: session, "skip")

        await syncAndFill()
        try expectARebuild(index, over: container, excluding: session, "sync over queued writes")
        #expect(index.entryCount(baseName: "Back Squat") == 4)

        sets = try firstSets()
        try workout.deleteLog(for: sets[0])
        try expectARebuild(index, over: container, excluding: session, "clear, which retracts")
        #expect(index.entryCount(baseName: "Back Squat") == 3)

        let unsavable = UnsavableModel()
        context.insert(unsavable)
        let before = index.snapshot
        #expect(throws: (any Error).self) {
            try workout.log(sets[0], as: SetLog(weight: .pounds(275), reps: 5, rpe: .nine))
        }
        #expect(index.snapshot == before)
        unsavable.parts = [UnsavableModelPart()]
        try workout.log(sets[0], as: SetLog(weight: .pounds(285), reps: 5, rpe: .nine))
        try expectARebuild(index, over: container, excluding: session, "log after a refused save")
        #expect(latest()?.contains("285x5@9") == true)
    }
}

extension LastPerformedSnapshotRebuildTests {
    private static func day(_ offset: Double) -> Date { Date(timeIntervalSinceReferenceDate: offset * 86_400) }

    private func entry(_ name: ExerciseName, _ resultText: String, on date: Date, in source: String) -> LastPerformedEntry {
        LastPerformedEntry(exerciseName: name, resultText: resultText, performedOn: date, source: source)
    }

    private func drawn(using generator: inout DifferentialStateTests.SplitMix64) -> LastPerformedOccurrence {
        LastPerformedOccurrence(
            exerciseName: Self.names.randomElement(using: &generator)!,
            resultText: "\(Int.random(in: 100...400, using: &generator))x5@8",
            performedOn: Self.dates.randomElement(using: &generator)!,
            source: Self.sessions.randomElement(using: &generator)!.storageValue
        )
    }

    private func inMemoryContainer() throws -> ModelContainer {
        try ModelContainer(
            for: LastPerformedEntry.self,
            configurations: ModelConfiguration("rebuild-\(UUID().uuidString)", isStoredInMemoryOnly: true)
        )
    }

    /// Every saved row, in the order a launch reads them.
    private func rows(in container: ModelContainer) throws -> [LastPerformedOccurrence] {
        try ModelContext(container).fetch(FetchDescriptor<LastPerformedEntry>()).map(\.occurrence)
    }

    /// Holds the store to a second store opened on the same rows, and both to the ladder, the sheet's
    /// order, and the exclusion read off the rows by plain scans.
    private func expectARebuild(
        _ store: LastPerformedLookupStore,
        over container: ModelContainer,
        excluding session: SessionCoordinate,
        _ step: Comment
    ) throws {
        let stored = try rows(in: container)
        let others = stored.filter { $0.source != session.storageValue }
        let excluding = store.snapshot.excluding(session: session)
        #expect(store.snapshot == LastPerformedLookupStore(context: ModelContext(container)).snapshot, step)
        #expect(excluding == LastPerformedLookupSnapshot(occurrences: others), step)

        let names = Set(stored.map(\.exerciseName))
        for baseName in Set(names.map(\.base)) {
            #expect(store.entryCount(baseName: baseName) == stored.count { $0.exerciseName.base == baseName }, step)
        }
        for name in names.union(Self.unlogged) {
            let movement = names.filter(name.isSameMovement(as:))
            #expect(store.snapshot.lookup(for: name) == ladder(for: name, movement: movement, over: stored), step)
            #expect(excluding.lookup(for: name) == ladder(for: name, movement: movement, over: others), step)
            #expect(store.snapshot.history(for: name) == newestFirst(stored.filter { movement.contains($0.exerciseName) }), step)
        }
    }

    private func newestFirst(_ rows: [LastPerformedOccurrence]) -> [LastPerformedOccurrence] {
        rows.enumerated()
            .sorted { ($1.element.performedOn, $0.offset) < ($0.element.performedOn, $1.offset) }
            .map(\.element)
    }

    private func ladder(
        for name: ExerciseName,
        movement: Set<ExerciseName>,
        over rows: [LastPerformedOccurrence]
    ) -> LastPerformedLookupEntry? {
        func newest(where isMatch: (ExerciseName) -> Bool) -> LastPerformedOccurrence? {
            rows.filter { isMatch($0.exerciseName) }.reduce(nil) { best, row in
                guard let best, best.performedOn > row.performedOn else { return row }
                return best
            }
        }
        if let exact = newest(where: { $0 == name }) { return LastPerformedLookupEntry(occurrence: exact) }
        if let base = newest(where: { $0.base == name.base }) { return LastPerformedLookupEntry(occurrence: base) }
        return newest(where: movement.contains).map {
            LastPerformedLookupEntry(occurrence: $0, matchedName: $0.exerciseName.base)
        }
    }
}
