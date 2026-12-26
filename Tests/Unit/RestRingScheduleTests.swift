import Foundation
import SwiftUI
import Testing

@testable import WorkoutTracker

private let start = Date(timeIntervalSinceReferenceDate: 813_000_000.123_456)
/// The centre line of the pill's 24 pt ring under its 3 pt stroke.
private let circumference = 21 * Double.pi

private func ring(
    _ duration: TimeInterval,
    displayScale: Double = 3,
    reduceMotion: Bool = false,
    startingAt start: Date = start
) -> RestRingSchedule {
    RestRingSchedule(
        interval: RestInterval(start: start, duration: duration, kind: .standard),
        circumference: circumference,
        displayScale: displayScale,
        reduceMotion: reduceMotion
    )
}

private func redraws(_ ring: RestRingSchedule, from date: Date = start) -> [Date] {
    Array(ring.entries(from: date, mode: .normal))
}

@Test(arguments: [
    // The shortest rest Settings allows, the standard rest, and the longest.
    (duration: 30.0, displayScale: 3.0, redraws: 211),
    (duration: 30.0, displayScale: 2.0, redraws: 151),
    (duration: 120.0, displayScale: 3.0, redraws: 241),
    (duration: 120.0, displayScale: 2.0, redraws: 241),
    (duration: 600.0, displayScale: 3.0, redraws: 601),
    (duration: 600.0, displayScale: 2.0, redraws: 601)
])
func restRingMovesItsTipAtMostOneDevicePixelARedraw(
    duration: TimeInterval,
    displayScale: Double,
    redraws count: Int
) {
    let ring = ring(duration, displayScale: displayScale)
    let dates = redraws(ring)
    let tips = dates.map { ring.interval.progressFraction(at: $0) * circumference * displayScale }

    #expect(dates.count == count)
    #expect(zip(tips, tips.dropFirst()).allSatisfy { $0 > $1 && $0 - $1 <= 1.001 })
    #expect(tips.first == circumference * displayScale)
    #expect(tips.last == 0)
}

@Test(arguments: [30.0, 120, 600], [false, true])
func restRingShowsItsArcOnEveryRedrawBeforeTheRestsEndAndNoneAtIt(
    duration: TimeInterval,
    reduceMotion: Bool
) {
    let ring = ring(duration, reduceMotion: reduceMotion)
    let dates = redraws(ring)
    let withArc = dates.filter { date in
        RestPillUrgencyCue(remaining: ring.interval.remaining(at: date), reduceMotion: reduceMotion)
            .showsRingArc
    }

    #expect(withArc == Array(dates.dropLast()))
    #expect(dates.last == ring.interval.end)
}

@Test(arguments: [30.0, 120, 600])
func restRingRedrawsOnEveryTickOfTheCountdown(duration: TimeInterval) {
    let dates = Set(redraws(ring(duration)))
    let ticks = (0...Int(duration)).map { start.addingTimeInterval(TimeInterval($0)) }

    #expect(ticks.allSatisfy(dates.contains))
}

@Test func restRingUnderReduceMotionRedrawsOnlyOnTheCountdownsTicks() {
    let ticks = (0...30).map { start.addingTimeInterval(TimeInterval($0)) }

    #expect(redraws(ring(30, reduceMotion: true)) == ticks)
}

@Test func restRingComingBackMidRestStartsOnTheStepAlreadyShowing() {
    let dates = redraws(ring(120), from: start.addingTimeInterval(60.7))

    #expect(dates.first == start.addingTimeInterval(60.5))
    #expect(dates.dropFirst().first == start.addingTimeInterval(61))
    #expect(dates.last == start.addingTimeInterval(120))
}

@Test func restRingStopsRedrawingOnceTheRestEnds() {
    let end = start.addingTimeInterval(120)

    #expect(redraws(ring(120), from: end) == [end])
    #expect(redraws(ring(120), from: end.addingTimeInterval(3_600)) == [end])
}

@Test func restRingOfARestartedRestStepsFromTheNewStart() {
    let restart = start.addingTimeInterval(10.3)
    let restarted = ring(120, startingAt: restart)

    #expect(restarted != ring(120))
    #expect(redraws(restarted, from: restart).prefix(2) == [restart, restart.addingTimeInterval(0.5)])
}

@Test func restRingOfAZeroNegativeOrTinyRestStillEnds() {
    let tinyEnd = start.addingTimeInterval(0.001)

    #expect(redraws(ring(0)) == [start])
    #expect(redraws(ring(-5)).count == 1)
    #expect(redraws(ring(0.001)) == [start, tinyEnd])
    #expect(redraws(ring(1)).count == 61)
}
