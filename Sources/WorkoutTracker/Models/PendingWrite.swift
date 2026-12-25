import Foundation
import SwiftData

/// Which Exercise of a Session a Set belongs to, as the Sheet addresses it: its Entered Name and
/// how many Exercises above it in the Session share that name. The name alone is not enough, because
/// a coach can name a top single and its back-off Sets both `Back Squat` (#813).
///
/// It is declared beside `PendingWrite`, the model that persists it, so its init and `ordinal` stay
/// fileprivate. Other code takes one from `Exercise.reference(in:)` or from a queued write.
struct ExerciseReference: Hashable, Sendable {
    let name: ExerciseName
    fileprivate let ordinal: Int

    /// The Exercise as a conflict names it: numbered past the first of its name, so a missing second
    /// `Back Squat` is not reported as a missing `Back Squat` while the first is still there.
    var label: String {
        ordinal == 0 ? name.entered : "\(name.entered) number \(ordinal + 1)"
    }

    /// The Exercise anchor this names in `day`, or nil when the Day holds fewer Exercises of its name.
    /// It agrees with `Exercise.reference(in:)` because BlockBuilder sets an Exercise's `order` to its
    /// anchor's index in the Day, so change the two together.
    func anchor(in day: SheetLayoutDay) -> SheetLayoutExerciseAnchor? {
        let sameNamed = day.exerciseAnchors.filter { $0.name == name.entered }
        return sameNamed.indices.contains(ordinal) ? sameNamed[ordinal] : nil
    }

    /// A reference no Sheet read backs, for fixtures and tests. The `exercise_references_are_parsed`
    /// lint rule bans it everywhere else.
    static func unchecked(name: ExerciseName, ordinal: Int) -> ExerciseReference {
        ExerciseReference(name: name, ordinal: ordinal)
    }
}

extension Exercise {
    /// Counts by `order`, the Sheet's top-to-bottom order, which the Sheet layout's Exercise anchors
    /// follow too.
    @MainActor
    func reference(in session: Session) -> ExerciseReference {
        ExerciseReference(
            name: exerciseName,
            ordinal: session.exercises.count { $0.exerciseName == exerciseName && $0.order < order }
        )
    }
}

enum DayNumbering: String, Sendable {
    case headerNumber
    case legacyHeaderRank

    init(stored raw: String?) {
        self = raw.flatMap(Self.init(rawValue:)) ?? .legacyHeaderRank
    }
}

enum PendingWriteColumn: String, Codable, Sendable {
    case notes
    case lastSetRPE
    /// A Set Flag, whose value is its line. It goes to the Cell Note of the cell the Set's Set Log
    /// addresses, never into the cell's value.
    case setFlag
}

/// Which Sets a queued write's Set index counts among. The coach can change how many Sets come
/// before an added Drop, so its index alone cannot say whether it names a Drop or a counted Set.
enum SetIndexSpace: String, Sendable {
    /// The Sets the app read before it read added Drops, numbered as it numbered them then.
    case counted
    /// The added Drops, numbered after every counted Set.
    case addedDrops

    @MainActor
    init(of set: ExerciseSet) {
        self = set.isAddedDrop ? .addedDrops : .counted
    }
}

enum PendingWriteOperation: String, Codable, Sendable {
    case upsert
    case delete
}

enum PendingWriteStatus: String, Codable, Sendable {
    case pending
    case conflict
}

enum WriteTargetAuditStatus: String, Codable, Sendable {
    case succeeded
    case conflict
}

@Model
final class PendingWrite {
    @Attribute(.unique) var id: UUID
    var createdAt: Date
    // Shipped stores hold these attribute names.
    private var blockTab: String
    private var week: Int
    private var day: Int
    private var dayNumberingRaw: String?
    private var exerciseName: String
    // Nil on a write queued before #813, which named only the first Exercise of its name.
    private var exerciseOrdinalRaw: Int?
    var setIndex: Int
    // Nil on a write queued before the app read added Drops, all of which name counted Sets.
    var setIndexSpaceRaw: String?
    var columnRaw: String
    var operationRaw: String
    var valueToWrite: String?
    var expectedCurrentValue: String
    var statusRaw: String
    var retryCount: Int
    var lastError: String?

    var exercise: ExerciseReference {
        ExerciseReference(name: ExerciseName(entered: exerciseName), ordinal: exerciseOrdinalRaw ?? 0)
    }

    var column: PendingWriteColumn {
        get { PendingWriteColumn(rawValue: columnRaw) ?? .notes }
        set { columnRaw = newValue.rawValue }
    }

    var setIndexSpace: SetIndexSpace {
        setIndexSpaceRaw.flatMap(SetIndexSpace.init(rawValue:)) ?? .counted
    }

    /// The Set in `sets` this write was queued for: the one at its Set index, when that index still
    /// counts among the same Sets.
    @MainActor
    func queuedSet(in sets: [SetCoordinates.ID: ExerciseSet]) -> ExerciseSet? {
        sets[SetCoordinates.ID(self)].flatMap { SetIndexSpace(of: $0) == setIndexSpace ? $0 : nil }
    }

    var operation: PendingWriteOperation {
        get { PendingWriteOperation(rawValue: operationRaw) ?? .upsert }
        set { operationRaw = newValue.rawValue }
    }

    var status: PendingWriteStatus {
        get { PendingWriteStatus(rawValue: statusRaw) ?? .pending }
        set { statusRaw = newValue.rawValue }
    }

    /// When `dayNumbering` is `.legacyHeaderRank`, its Day is a header rank, so it names a Session
    /// only where `namesOneSession(on:)` holds.
    var recordedSession: SessionCoordinate {
        SessionCoordinate(blockTab: blockTab, address: SessionAddress(week: week, day: day))
    }

    var dayNumbering: DayNumbering {
        DayNumbering(stored: dayNumberingRaw)
    }

    func namesOneSession(on layout: SheetLayout) -> Bool {
        switch dayNumbering {
        case .headerNumber: true
        case .legacyHeaderRank: layout.rankAndNumberAgree(week: week, rank: day)
        }
    }

    func overlays(on layout: SheetLayout) -> Bool {
        switch dayNumbering {
        case .headerNumber: namesOneSession(on: layout)
        case .legacyHeaderRank: namesOneSession(on: layout) && status == .pending
        }
    }

    init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        session: SessionCoordinate,
        dayNumbering: DayNumbering,
        exercise: ExerciseReference,
        setIndex: Int,
        setIndexSpace: SetIndexSpace? = nil,  // default: nil names a counted Set, as every write queued before Drops did
        column: PendingWriteColumn,
        operation: PendingWriteOperation,
        valueToWrite: String?,
        expectedCurrentValue: String
    ) {
        self.id = id
        self.createdAt = createdAt
        self.blockTab = session.blockTab
        self.week = session.address.week
        self.day = session.address.day
        self.dayNumberingRaw = dayNumbering.rawValue
        self.exerciseName = exercise.name.entered
        self.exerciseOrdinalRaw = exercise.ordinal
        self.setIndex = setIndex
        self.setIndexSpaceRaw = setIndexSpace?.rawValue
        self.columnRaw = column.rawValue
        self.operationRaw = operation.rawValue
        self.valueToWrite = valueToWrite
        self.expectedCurrentValue = expectedCurrentValue
        self.statusRaw = PendingWriteStatus.pending.rawValue
        self.retryCount = 0
        self.lastError = nil
    }

    func markConflict(_ message: String) {
        status = .conflict
        lastError = message
    }

    static func lastSetRPERefusal(pairedWith setLogRefusal: String) -> String {
        "Last Set RPE was not written because the paired Set Log failed: \(setLogRefusal)"
    }

    /// Refused because the Sheet had no row to hold this Set's log, so no cell's value was ever
    /// compared with the expected one. The refusal tells the athlete to add a row and sync again,
    /// which only works if the next flush tries the write again. A Last Set RPE write refused with
    /// its Set Log comes back with it. The stored message is the only record a write parked by an
    /// older build has.
    var awaitsASetRow: Bool {
        let refusals = [
            SheetWriterError.headerNotesBlockSetRow(exercise: exercise, setIndex: setIndex),
            SheetWriterError.setRowNotFound(exercise: exercise, setIndex: setIndex)
        ].compactMap(\.errorDescription)
        return refusals.contains { refusal in
            switch column {
            case .notes: lastError == refusal
            // The athlete raises a refused flag again, and that queues it afresh.
            case .setFlag: false
            case .lastSetRPE:
                lastError == Self.lastSetRPERefusal(pairedWith: "\(exercise.name.entered): \(refusal)")
            }
        }
    }

    func requeue() {
        status = .pending
        lastError = nil
    }
}

@Model
final class WriteTargetAuditEntry {
    static let limit = 100

    @Attribute(.unique) var id: UUID
    var createdAt: Date
    // Shipped stores hold these attribute names.
    private var blockTab: String
    private var week: Int
    private var day: Int
    var exerciseName: String
    var setIndex: Int
    var columnRaw: String
    var selectedA1Target: String?
    var rowScanDetails: String
    var expectedCurrentValue: String
    var currentValue: String?
    var valueCheckOutcome: String
    var finalStatusRaw: String
    var message: String?

    var column: PendingWriteColumn {
        get { PendingWriteColumn(rawValue: columnRaw) ?? .notes }
        set { columnRaw = newValue.rawValue }
    }

    var finalStatus: WriteTargetAuditStatus {
        get { WriteTargetAuditStatus(rawValue: finalStatusRaw) ?? .conflict }
        set { finalStatusRaw = newValue.rawValue }
    }

    var recordedSession: SessionCoordinate {
        SessionCoordinate(blockTab: blockTab, address: SessionAddress(week: week, day: day))
    }

    init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        recordedSession: SessionCoordinate,
        exerciseName: String,
        setIndex: Int,
        column: PendingWriteColumn,
        selectedA1Target: String?,
        rowScanDetails: String,
        expectedCurrentValue: String,
        currentValue: String?,
        valueCheckOutcome: String,
        finalStatus: WriteTargetAuditStatus,
        message: String?
    ) {
        self.id = id
        self.createdAt = createdAt
        self.blockTab = recordedSession.blockTab
        self.week = recordedSession.address.week
        self.day = recordedSession.address.day
        self.exerciseName = exerciseName
        self.setIndex = setIndex
        self.columnRaw = column.rawValue
        self.selectedA1Target = selectedA1Target
        self.rowScanDetails = rowScanDetails
        self.expectedCurrentValue = expectedCurrentValue
        self.currentValue = currentValue
        self.valueCheckOutcome = valueCheckOutcome
        self.finalStatusRaw = finalStatus.rawValue
        self.message = message
    }
}
