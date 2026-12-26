import Foundation
import Observation
import SwiftData

/// The single interface onto the Last Performed owner (PRD #330): ingest evidence and count
/// coverage. Callers — the Exercise History fill, in particular — hold this one seam rather than a
/// bare `ModelContext`, so ingest can refresh the display snapshot as part of the same operation
/// and the write→refresh pairing cannot drift.
@MainActor
protocol LastPerformedIndexing {
    /// Append-only ingest that also refreshes the published display snapshot in the same operation.
    func ingest(_ entries: [LastPerformedEntry]) throws
    /// Number of stored entries whose Cadence-stripped base name matches — the coverage-fill
    /// counting unit (ADR-0012).
    func entryCount(baseName: String) -> Int
    /// Deletes the entry a live edit wrote once its Session holds no Logged Set of that Exercise,
    /// the one exception to append-only (ADR-0018).
    func retract(enteredName: String, source: String) throws
}

@MainActor
struct NoopLastPerformedIndex: LastPerformedIndexing {
    func ingest(_ entries: [LastPerformedEntry]) throws {}
    func entryCount(baseName: String) -> Int { 0 }
    func retract(enteredName: String, source: String) throws {}
}

/// The single Last Performed owner: it owns the persisted index and the published display snapshot,
/// and it is the one interface for ingest, entry-count coverage, and lookup (PRD #330). Ingesting
/// evidence and refreshing the snapshot the display reads are one operation, so no caller has to
/// remember to pair them.
///
/// The table is read whole once, at init. From then on a write reads and changes only its own rows,
/// in the store and in the snapshot, so a logged Set does not pay for the athlete's whole history.
/// That holds only while this store is the table's one writer.
@MainActor
@Observable
final class LastPerformedLookupStore: LastPerformedIndexing {
    private(set) var snapshot: LastPerformedLookupSnapshot = .empty
    private let context: ModelContext
    /// The stored row behind each snapshot row, by `Row.order`.
    @ObservationIgnored private var rowIDs: [PersistentIdentifier] = []
    /// The snapshot may not match the table, because a read or a save failed. The next write then
    /// looks its rows up in the table and rebuilds the snapshot from it.
    @ObservationIgnored private var needsRebuild = false

    init(context: ModelContext) {
        self.context = context
        rebuild()
    }

    /// Append-only ingest (ADR-0012), deduped on (`enteredName`, `source`), then refresh the snapshot.
    ///
    /// A Session that already has an entry is refreshed in place — this keeps re-ingesting
    /// the same tab idempotent and lets the in-progress current Session's entry track live
    /// logging — while a new Session appends a fresh row. `source` is the dedup key because
    /// unparseable dates degrade to `.distantPast` and cannot distinguish Sessions. Refreshing the
    /// display snapshot is part of the same operation so the write→refresh pairing cannot drift.
    func ingest(_ entries: [LastPerformedEntry]) throws {
        var written: [EntryKey: LastPerformedEntry] = [:]
        for entry in entries {
            let occurrence = entry.occurrence
            let key = EntryKey(name: occurrence.exerciseName, source: occurrence.source)
            if written[key] == nil, isInStep(occurrence, for: key) { continue }
            written[key] = write(entry, over: written[key] ?? storedEntry(for: key))
        }
        try save()
        publish(written)
    }

    /// Number of snapshot entries under this Base Name, the coverage-fill counting unit (ADR-0012).
    /// An entry a refused save left pending counts once a later write lands it. Coverage counts by
    /// base name (not Movement level), which may over-fetch a tab Movement matching didn't need —
    /// accepted, erring toward more data on device (#357).
    func entryCount(baseName: String) -> Int { snapshot.entryCount(baseName: baseName) }

    func retract(enteredName: String, source: String) throws {
        let key = EntryKey(name: ExerciseName(entered: enteredName), source: source)
        guard let existing = storedEntry(for: key) else { return }
        context.delete(existing)
        try save()
        if needsRebuild {
            rebuild()
        } else if let row = row(for: key) {
            snapshot.apply(removing: [row], inserting: [])
        }
    }
}

extension LastPerformedLookupStore {
    /// The ADR-0012 dedup key. SQLite compares it byte for byte, where Swift's `==` would merge two
    /// spellings of one accent.
    private struct EntryKey: Hashable {
        let name: ExerciseName
        let source: String

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.name.entered.utf8.elementsEqual(rhs.name.entered.utf8) && lhs.source.utf8.elementsEqual(rhs.source.utf8)
        }
    }

    private func row(for key: EntryKey) -> LastPerformedLookupSnapshot.Row? {
        snapshot.row(named: key.name, source: key.source)
    }

    /// Whether the table already holds exactly this occurrence, so there is nothing to write.
    private func isInStep(_ occurrence: LastPerformedOccurrence, for key: EntryKey) -> Bool {
        !needsRebuild && row(for: key)?.occurrence == occurrence
    }

    private func write(_ entry: LastPerformedEntry, over existing: LastPerformedEntry?) -> LastPerformedEntry {
        guard let existing else {
            context.insert(entry)
            return entry
        }
        existing.baseName = entry.baseName
        existing.resultText = entry.resultText
        existing.performedOn = entry.performedOn
        return existing
    }

    /// Reads one row by its id, or none when the snapshot knows the table holds no such entry.
    private func storedEntry(for key: EntryKey) -> LastPerformedEntry? {
        if !needsRebuild {
            guard let row = row(for: key) else { return nil }
            let id = rowIDs[row.order]
            if let entry = entries(where: #Predicate { $0.persistentModelID == id }).first { return entry }
            needsRebuild = true
        }
        let (enteredName, source) = (key.name.entered, key.source)
        // Among unsaved rows the predicate compares as Swift's `==` does, so it can match both spellings.
        return entries(where: #Predicate { $0.enteredName == enteredName && $0.source == source })
            .first { EntryKey(name: ExerciseName(entered: $0.enteredName), source: $0.source) == key }
    }

    private func entries(where predicate: Predicate<LastPerformedEntry>) -> [LastPerformedEntry] {
        (try? context.fetch(FetchDescriptor(predicate: predicate))) ?? []
    }

    /// A refused save leaves its changes pending in the context, where a later save can still land
    /// them and a rollback can drop them, so the snapshot stays as it was until the next write.
    private func save() throws {
        do {
            try context.save()
        } catch {
            needsRebuild = true
            throw error
        }
    }

    /// Changes the snapshot in one mutation, and not at all when nothing in it differs, so its
    /// observers hear one change or none.
    private func publish(_ written: [EntryKey: LastPerformedEntry]) {
        guard !needsRebuild else { return rebuild() }
        var stored: [(row: LastPerformedLookupSnapshot.Row, occurrence: LastPerformedOccurrence)] = []
        var appended: [LastPerformedEntry] = []
        for (key, entry) in written {
            if let row = row(for: key) { stored.append((row, entry.occurrence)) } else { appended.append(entry) }
        }
        let edited = stored.filter { $0.row.occurrence != $0.occurrence }
        var inserted = edited.map { LastPerformedLookupSnapshot.Row(order: $0.row.order, occurrence: $0.occurrence) }
        // One save numbers its new rows in an order of its own, which is the order a launch reads them in.
        for entry in appended.sorted(by: { $0.persistentModelID < $1.persistentModelID }) {
            inserted.append(.init(order: rowIDs.count, occurrence: entry.occurrence))
            rowIDs.append(entry.persistentModelID)
        }
        guard !inserted.isEmpty else { return }
        snapshot.apply(removing: edited.map(\.row), inserting: inserted)
    }

    private func rebuild() {
        let entries = try? context.fetch(FetchDescriptor<LastPerformedEntry>())
        needsRebuild = entries == nil
        rowIDs = (entries ?? []).map(\.persistentModelID)
        snapshot = LastPerformedLookupSnapshot(entries: entries ?? [])
    }
}
