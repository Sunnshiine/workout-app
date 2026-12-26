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

/// What a save the context refuses leaves behind, and what the next write makes of it.
extension LastPerformedSnapshotRebuildTests {
    /// What a refused save left pending can still land with a later save, or a rollback can drop it.
    @Test(arguments: ["ingest", "edit", "retract"], [true, false])
    func aRefusedSaveLeavesTheSnapshotAndTheNextOneCatchesUp(refused: String, rollsBack: Bool) throws {
        let container = try refusableContainer()
        let context = container.mainContext
        let store = LastPerformedLookupStore(context: context)
        try store.ingest([entry("Squat", "185x5@8", on: Self.day(100), in: "Block 26 · W1 D1")])
        let before = store.snapshot

        let unsavable = refuse(in: context) {
            switch refused {
            case "ingest": try store.ingest([entry("Row", "95x8@8", on: Self.day(200), in: "Block 26 · W1 D1")])
            case "edit": try store.ingest([entry("Squat", "205x5@8", on: Self.day(200), in: "Block 26 · W1 D1")])
            default: try store.retract(enteredName: "Squat", source: "Block 26 · W1 D1")
            }
        }
        #expect(store.snapshot == before)
        #expect(store.entryCount(baseName: "Squat") == 1)
        #expect(store.entryCount(baseName: "Row") == 0)
        if rollsBack { context.rollback() } else { unsavable.parts = [UnsavableModelPart()] }

        try store.ingest([entry("Deadlift", "405x3@8", on: Self.day(300), in: "Block 26 · W1 D1")])
        try expectARebuild(store, over: container, excluding: Self.sessions[0], "after the refused \(refused), rolled back: \(rollsBack)")
        #expect(store.snapshot.lookup(for: "Deadlift")?.resultText == "405x3@8")
        let landed = ["ingest": "185x5@8", "edit": "205x5@8", "retract": nil][refused] ?? nil
        #expect(store.snapshot.lookup(for: "Squat")?.resultText == (rollsBack ? "185x5@8" : landed))
    }

    @Test func theOldValueLoggedAgainReplacesARefusedEdit() throws {
        let container = try refusableContainer()
        let store = LastPerformedLookupStore(context: container.mainContext)
        let squat = { entry("Squat", $0, on: Self.day(100), in: "Block 26 · W1 D1") }
        try store.ingest([squat("185x5@8")])
        let unsavable = refuse(in: container.mainContext) { try store.ingest([squat("205x5@8")]) }
        unsavable.parts = [UnsavableModelPart()]

        try store.ingest([squat("185x5@8")])

        #expect(try rows(in: container).map(\.resultText) == ["185x5@8"])
        #expect(store.snapshot.lookup(for: "Squat")?.resultText == "185x5@8")
    }

    @Test func aRetractShowsTheRefusedEntryItsSaveLands() throws {
        let container = try refusableContainer()
        let store = LastPerformedLookupStore(context: container.mainContext)
        try store.ingest([entry("Squat", "185x5@8", on: Self.day(100), in: "Block 26 · W1 D1")])
        let unsavable = refuse(in: container.mainContext) {
            try store.ingest([entry("Row", "95x8@8", on: Self.day(200), in: "Block 26 · W1 D1")])
        }
        unsavable.parts = [UnsavableModelPart()]

        try store.retract(enteredName: "Squat", source: "Block 26 · W1 D1")

        #expect(try rows(in: container).map(\.resultText) == ["95x8@8"])
        #expect(store.snapshot.lookup(for: "Row")?.resultText == "95x8@8")
        #expect(store.snapshot.lookup(for: "Squat") == nil)
    }

    /// The store then finds rows by predicate, which matches either spelling of a row not yet saved.
    @Test(arguments: [false, true])
    func twoSpellingsInOneBatchStayTwoEntriesAfterARefusedSave(ofThatBatch: Bool) throws {
        let container = try refusableContainer()
        let store = LastPerformedLookupStore(context: container.mainContext)
        let spellings = ["D\u{E9}velopp\u{E9}", "De\u{301}veloppe\u{301}"].map(ExerciseName.init(entered:))
        func batch(_ results: [String]) -> [LastPerformedEntry] {
            zip(spellings, results).map { entry($0, $1, on: Self.day(200), in: "Block 26 · W1 D2") }
        }
        let unsavable = refuse(in: container.mainContext) {
            try store.ingest(ofThatBatch ? batch(["85x5@8", "90x5@8"]) : [])
        }
        unsavable.parts = [UnsavableModelPart()]

        try store.ingest(batch(["95x5@8", "100x5@8"]))

        let stored = try rows(in: container)
        #expect(stored.map(\.resultText).sorted() == ["100x5@8", "95x5@8"])
        #expect(store.snapshot == LastPerformedLookupSnapshot(occurrences: stored))
    }
}

extension LastPerformedSnapshotRebuildTests {
    private func refusableContainer() throws -> ModelContainer {
        try ModelContainer(
            for: LastPerformedEntry.self,
            UnsavableModel.self,
            configurations: ModelConfiguration("refused-\(UUID().uuidString)", isStoredInMemoryOnly: true)
        )
    }

    /// Runs an operation whose save throws. Saves go on throwing until the returned model has a part.
    private func refuse(in context: ModelContext, _ operation: () throws -> Void) -> UnsavableModel {
        let unsavable = UnsavableModel()
        context.insert(unsavable)
        #expect(throws: (any Error).self) { try operation() }
        return unsavable
    }
}
