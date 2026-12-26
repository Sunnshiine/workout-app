import Foundation
import os
import Testing

@testable import WorkoutTracker

@Suite struct ExerciseNameTests {
    @Test func aCadencePrefixSplitsOffTheBaseName() {
        let name = ExerciseName(entered: "2-3:1:0 BB RDL")

        #expect(name.entered == "2-3:1:0 BB RDL")
        #expect(name.base == "BB RDL")
        #expect(name.cadence == "2-3:1:0")
    }

    @Test func aRangeInEveryCadencePhaseStillSplits() {
        let name = ExerciseName(entered: "2-3:1-2:0-1 Paused Squat")

        #expect(name.base == "Paused Squat")
        #expect(name.cadence == "2-3:1-2:0-1")
    }

    @Test func aNameWithNoCadenceIsItsOwnBaseName() {
        let name = ExerciseName(entered: "Lateral Raises")

        #expect(name.base == "Lateral Raises")
        #expect(name.cadence == nil)
    }

    @Test func numbersThatAreNotACadenceStayInTheBaseName() {
        #expect(ExerciseName(entered: "3:1 Row").base == "3:1 Row")
        #expect(ExerciseName(entered: "2-3:1:0").base == "2-3:1:0")
        #expect(ExerciseName(entered: "2-3:1:0BB RDL").cadence == nil)
    }

    /// Text no coach is meant to type: entered, Cadence, Base Name. Digits and spaces are Unicode's,
    /// and the Base Name is one line.
    private static let unusualText: [(String, String?, String)] = [
        ("", nil, ""),
        (" ", nil, " "),
        ("3:1:0", nil, "3:1:0"),
        ("3:1:0 ", nil, "3:1:0 "),
        ("3:1:0  ", "3:1:0", " "),
        (" 3:1:0 Squat", nil, " 3:1:0 Squat"),
        ("3:1:0   Squat ", "3:1:0", "Squat "),
        ("3:1:0\tSquat", "3:1:0", "Squat"),
        ("3:1:0\nSquat", "3:1:0", "Squat"),
        ("3:1:0\r\nSquat", "3:1:0", "Squat"),
        ("3:1:0\u{00A0}Squat", "3:1:0", "Squat"),
        ("3:1:0\u{2003}Squat", "3:1:0", "Squat"),
        ("3:1:0\u{200B}Squat", nil, "3:1:0\u{200B}Squat"),
        ("3:1:0 Squat\nBelt", nil, "3:1:0 Squat\nBelt"),
        ("3:1:0 Squat\n", nil, "3:1:0 Squat\n"),
        ("\u{0663}:\u{0661}:\u{0660} Row", "\u{0663}:\u{0661}:\u{0660}", "Row"),
        ("\u{FF13}:1:0 Row", "\u{FF13}:1:0", "Row"),
        ("½:1:0 Row", "½:1:0", "Row"),
        ("2–3:1:0 Row", nil, "2–3:1:0 Row"),
        ("2-3-4:1:0 Row", nil, "2-3-4:1:0 Row"),
        ("3:1:0:1 Row", nil, "3:1:0:1 Row"),
        ("X:1:0 Row", nil, "X:1:0 Row"),
        ("12:10:11 Row", "12:10:11", "Row"),
        ("3:1:0 2:1:0 Row", "3:1:0", "2:1:0 Row"),
        ("3:1:0 👨‍👩‍👧 Cafe\u{0301} curl", "3:1:0", "👨‍👩‍👧 Cafe\u{0301} curl"),
        ("10 Rep Max", nil, "10 Rep Max")
    ]

    @Test(arguments: unusualText)
    func unusualTextSplitsTheSameWay(entered: String, cadence: String?, base: String) {
        let name = ExerciseName(entered: entered)

        #expect(name.entered == entered)
        #expect(name.cadence == cadence)
        #expect(Array(name.base.unicodeScalars) == Array(base.unicodeScalars))
    }

    @Test func aVeryLongNameSplitsWhole() {
        let long = String(repeating: "Squat ", count: 20_000)
        let digits = String(repeating: "1", count: 20_000)

        #expect(ExerciseName(entered: "3:1:0 " + long).base == long)
        #expect(ExerciseName(entered: long).base == long)
        #expect(ExerciseName(entered: "\(digits):1:0 Row").cadence == "\(digits):1:0")
        #expect(ExerciseName(entered: digits).cadence == nil)
    }

    /// The history fill splits names off the main actor while a sync splits them on it.
    @Test func namesSplitOnManyThreadsAtOnce() {
        let bases = OSAllocatedUnfairLock(initialState: [String?: String]())
        DispatchQueue.concurrentPerform(iterations: 256) { index in
            let name = ExerciseName(entered: "\(index):1:0 Lift \(index)")
            bases.withLock { $0[name.cadence] = name.base }
        }

        #expect(bases.withLock { $0 } == Dictionary(uniqueKeysWithValues: (0..<256).map { ("\($0):1:0", "Lift \($0)") }))
    }

    /// Identity reads the entered name, so the same lift under two Cadences is two Exercises: a
    /// queued write and an `exercise_history` entry each keep addressing the one they named.
    @Test func theSameBaseNameUnderAnotherCadenceIsAnotherName() {
        let slow = ExerciseName(entered: "3:1:0 Back Squat")
        let fast = ExerciseName(entered: "1:0:0 Back Squat")

        #expect(slow.base == fast.base)
        #expect(slow != fast)
        #expect(Set([slow, fast]).count == 2)
        #expect(slow == ExerciseName(entered: "3:1:0 Back Squat"))
    }

    @Test func onlyASpellingDifferenceBeyondCaseCountsAsADifferentName() {
        let viewed = ExerciseName(entered: "Bench Press")

        #expect(!ExerciseName(entered: "bench press").differsBeyondCase(from: viewed))
        #expect(!ExerciseName(entered: "3:1:0 Bench Press").differsBeyondCase(from: viewed))
        #expect(ExerciseName(entered: "Comp BP").differsBeyondCase(from: viewed))
    }
}
