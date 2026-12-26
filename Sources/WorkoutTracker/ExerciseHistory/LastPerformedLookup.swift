import Foundation

/// One resolved Last Performed line: the matched occurrence (PRD #330's canonical evidence) plus
/// the tier-3 annotation. `resultText` / `sourceText` / `performedOn` are read straight off the
/// occurrence — no parallel copy — so the display projection cannot drift from the stored evidence.
struct LastPerformedLookupEntry: Equatable, Sendable {
    /// The matched Last Performed occurrence.
    let occurrence: LastPerformedOccurrence
    /// The matched entry's own entered name — non-nil only for a tier-3 (Movement-level)
    /// match, where the line labels itself *as "…"* because the history was logged under a
    /// differently-spelled name (ADR-0013). A lookup-result concern, not a property of the
    /// occurrence itself.
    var matchedName: String?

    init(occurrence: LastPerformedOccurrence, matchedName: String? = nil) {
        self.occurrence = occurrence
        self.matchedName = matchedName
    }

    var resultText: String { occurrence.resultText }
    var sourceText: String { occurrence.source }
    var performedOn: Date { occurrence.performedOn }
}

/// Every Exercise History entry on device, held so that one changed entry costs the entries of its own
/// Exercise rather than the athlete's whole history.
struct LastPerformedLookupSnapshot: Sendable {
    static let empty = LastPerformedLookupSnapshot(occurrences: [])

    /// One occurrence and its place in row order, which settles a tie in date.
    struct Row: Sendable {
        let order: Int
        let occurrence: LastPerformedOccurrence

        /// The recency rule, stated once: the newest Session wins, and a tie goes to the later row.
        fileprivate func isNewer(than other: Row) -> Bool {
            (occurrence.performedOn, order) > (other.occurrence.performedOn, other.order)
        }
    }

    /// Keyed by Base Name, each list newest first and never empty.
    private var rowsByBaseName: [String: [Row]] = [:]
    private var excludedSources: Set<String> = []

    /// `occurrences` in row order.
    init(occurrences: [LastPerformedOccurrence]) {
        for (order, occurrence) in occurrences.enumerated() {
            rowsByBaseName[occurrence.exerciseName.base, default: []].append(Row(order: order, occurrence: occurrence))
        }
        for baseName in rowsByBaseName.keys {
            rowsByBaseName[baseName, default: []].sort { $0.isNewer(than: $1) }
        }
    }

    init(entries: [LastPerformedEntry]) {
        self.init(occurrences: entries.map(\.occurrence))
    }

    func excluding(session: SessionCoordinate) -> LastPerformedLookupSnapshot {
        var others = self
        others.excludedSources.insert(session.storageValue)
        return others
    }

    /// The three-tier Last Performed ladder (ADR-0013), most comparable first:
    /// (1) the same Entered Name, Cadence included, (2) the same Base Name, then (3) the same
    /// Movement, firing only where the line would otherwise be blank. This is the single owner of
    /// the ladder (PRD #330).
    func lookup(for name: ExerciseName) -> LastPerformedLookupEntry? {
        let sameBaseName = rowsByBaseName[name.base, default: []]
        let sameEnteredName = sameBaseName.first { $0.occurrence.exerciseName == name && isIncluded($0) }
        if let match = sameEnteredName ?? sameBaseName.first(where: isIncluded) {
            return LastPerformedLookupEntry(occurrence: match.occurrence)
        }
        return movementMatch(for: name)
    }

    /// The Exercise History sheet's data source: every occurrence that is the same Movement as the
    /// viewed Exercise (ADR-0013), newest first. The sheet always matches at
    /// Movement level regardless of which Last Performed tier produced the line. Fully offline — a
    /// filter over the in-memory snapshot, no fetch.
    func history(for name: ExerciseName) -> [LastPerformedOccurrence] {
        rowLists(sameMovementAs: name)
            .flatMap { $0.filter(isIncluded) }
            .sorted { ($1.occurrence.performedOn, $0.order) < ($0.occurrence.performedOn, $1.order) }
            .map(\.occurrence)
    }

    /// Tier 3: compare the anchor against each distinct Base Name on device (a few hundred at most),
    /// returning the newest same-Movement occurrence annotated with its own name.
    private func movementMatch(for name: ExerciseName) -> LastPerformedLookupEntry? {
        rowLists(sameMovementAs: name)
            .compactMap { $0.first(where: isIncluded) }
            .max { $1.isNewer(than: $0) }
            .map { LastPerformedLookupEntry(occurrence: $0.occurrence, matchedName: $0.occurrence.exerciseName.base) }
    }

    private func rowLists(sameMovementAs name: ExerciseName) -> [[Row]] {
        rowsByBaseName.values.filter { rows in
            rows.first.map { name.isSameMovement(as: $0.occurrence.exerciseName) } ?? false
        }
    }

    private func isIncluded(_ row: Row) -> Bool { !excludedSources.contains(row.occurrence.source) }
}

/// Equal when both hold the same occurrences in the same row order, however many rows were retracted
/// on the way there.
extension LastPerformedLookupSnapshot: Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.occurrences == rhs.occurrences }

    private var occurrences: [LastPerformedOccurrence] {
        rowsByBaseName.values.joined().filter(isIncluded).sorted { $0.order < $1.order }.map(\.occurrence)
    }
}

extension LastPerformedLookupSnapshot {
    func entryCount(baseName: String) -> Int { rowsByBaseName[baseName, default: []].count(where: isIncluded) }

    /// The row with this Entered Name and `source`, the ADR-0012 dedup key, compared byte for byte as
    /// the store compares them. The earliest, should the store hold the key twice.
    func row(named name: ExerciseName, source: String) -> Row? {
        rowsByBaseName[name.base, default: []]
            .filter {
                $0.occurrence.source.utf8.elementsEqual(source.utf8)
                    && $0.occurrence.exerciseName.entered.utf8.elementsEqual(name.entered.utf8)
            }
            .min { $0.order < $1.order }
    }

    /// One mutation however many rows change, so a store that publishes this publishes once.
    mutating func apply(removing removed: [Row], inserting inserted: [Row]) {
        for row in removed { remove(row) }
        for row in inserted { insert(row) }
    }

    private mutating func remove(_ row: Row) {
        let baseName = row.occurrence.exerciseName.base
        rowsByBaseName[baseName]?.removeAll { $0.order == row.order }
        if rowsByBaseName[baseName, default: []].isEmpty { rowsByBaseName[baseName] = nil }
    }

    private mutating func insert(_ row: Row) {
        let baseName = row.occurrence.exerciseName.base
        // Ends its read of the list before the insert, which would otherwise copy the list.
        let index = rowsByBaseName[baseName, default: []].firstIndex { row.isNewer(than: $0) }
        rowsByBaseName[baseName, default: []].insert(row, at: index ?? rowsByBaseName[baseName, default: []].endIndex)
    }
}
