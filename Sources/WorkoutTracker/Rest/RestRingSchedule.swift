import SwiftUI

/// When the rest pill's ring redraws. A frame costs far more than the arc it moves, so the ring steps
/// only as often as its tip needs to move at most one device pixel a step. The steps divide each second
/// evenly from the rest's start, so one of them always lands on the countdown's tick and shares its
/// frame. The last entry is the rest's end, where the redraws stop. `TimelineView` does not draw that
/// entry, so the countdown's own tick at zero takes the arc away (`RestPillUrgencyCue.showsRingArc`).
struct RestRingSchedule: TimelineSchedule, Equatable {
    /// The display's own rate, which only a rest too short to choose in Settings would reach.
    private static let maximumStepsPerSecond = 60.0

    let interval: RestInterval
    let stepsPerSecond: Double

    init(interval: RestInterval, circumference: Double, displayScale: Double, reduceMotion: Bool) {
        self.interval = interval
        guard !reduceMotion, interval.duration > 0 else {
            stepsPerSecond = 1
            return
        }
        let pixelsPerSecond = circumference * displayScale / interval.duration
        stepsPerSecond = min(Self.maximumStepsPerSecond, max(1, pixelsPerSecond.rounded(.up)))
    }

    /// Starts on the step already showing at `startDate`, so a ring that comes back mid-rest is right
    /// on its first frame.
    func entries(from startDate: Date, mode: TimelineScheduleMode) -> some Sequence<Date> {
        let first = step(at: startDate, rounded: .down)
        let last = step(at: interval.end, rounded: .up)
        return (first...last).lazy.map { step in
            min(interval.end, interval.start.addingTimeInterval(Double(step) / stepsPerSecond))
        }
    }

    private func step(at date: Date, rounded rule: FloatingPointRoundingRule) -> Int {
        Int(max(0, interval.elapsed(at: date) * stepsPerSecond).rounded(rule))
    }
}
