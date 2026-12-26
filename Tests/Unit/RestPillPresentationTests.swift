import Foundation
import Testing

@testable import WorkoutTracker

@Test func restPillPresentationNamesTheRestKindInTheVoiceOverLabel() {
    let presentation = RestPillPresentation(kind: .superset, remaining: 83)

    #expect(presentation.countdownText == "1:23")
    #expect(presentation.accessibilityLabel == "Superset rest, 1 minute 23 seconds remaining")
}

@Test func restPillPresentationHoldsItsDigitsForTheWholeSecond() {
    #expect(RestPillPresentation(kind: .standard, remaining: 60).countdownText == "1:00")
    #expect(RestPillPresentation(kind: .standard, remaining: 59.5).countdownText == "1:00")
}

@Test func restPillPresentationSpeaksEveryPluralizationOfTheRemainingDuration() {
    func label(remaining: TimeInterval) -> String {
        RestPillPresentation(kind: .standard, remaining: remaining).accessibilityLabel
    }

    #expect(label(remaining: 0) == "Rest, 0 seconds remaining")
    #expect(label(remaining: 61) == "Rest, 1 minute 1 second remaining")
    #expect(label(remaining: 60) == "Rest, 1 minute remaining")
    #expect(label(remaining: 1) == "Rest, 1 second remaining")
    #expect(label(remaining: 150) == "Rest, 2 minutes 30 seconds remaining")
    #expect(label(remaining: 120) == "Rest, 2 minutes remaining")
    #expect(label(remaining: 2) == "Rest, 2 seconds remaining")
}

@Test func restPillPresentationOfAnExpiredRestReadsZero() {
    #expect(RestPillPresentation(kind: .standard, remaining: -1).countdownText == "0:00")
}
