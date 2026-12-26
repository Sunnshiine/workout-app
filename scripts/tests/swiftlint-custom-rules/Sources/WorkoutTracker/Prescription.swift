private nonisolated(unsafe) let sharedPattern = /(\d+)/
private nonisolated(unsafe) let sharedPatterns = [
    (/drop (\d+)%/.ignoresCase(), 1)
]

enum HotPathRegexesAreShared {
    static func literalArgumentIsFlagged(_ text: String) -> Bool {
        text.wholeMatch(of: /(\d+)/) != nil
    }

    static func unlabeledLiteralArgumentIsFlagged(_ text: String) -> Bool {
        text.contains(/\d/)
    }

    static func localLiteralIsFlagged(_ text: String) -> Bool {
        let digits = /(\d+)/
        return text.wholeMatch(of: digits) != nil
    }

    static func multiLineLocalLiteralIsFlagged(_ text: String) -> Bool {
        let digits =
            #/
            (\d+)
            /#
        return text.wholeMatch(of: digits) != nil
    }

    static func returnedLiteralIsFlagged() -> Regex<Substring> {
        return /\d+/
    }

    static func computedLiteralIsFlagged() -> Regex<Substring> {
        /\d+/
    }

    static func sharedRegexGivenOptionsPerCallIsFlagged(_ text: String) -> Bool {
        text.wholeMatch(of: sharedPattern.ignoresCase()) != nil
    }

    static func sharedRegexPasses(_ text: String) -> Bool {
        text.wholeMatch(of: sharedPattern) != nil
    }

    static func staticLetPasses(_ text: String) -> Bool {
        enum Shared {
            nonisolated(unsafe) static let digits = /\d+/.ignoresCase()
        }
        return text.contains(Shared.digits)
    }

    static func commentThatOpensABodyPasses(_ total: Int, _ count: Int) -> Int {
        // a comment that opens the body
        max(total / count, 1)
    }

    static func divisionPasses(_ total: Int, _ count: Int) -> Int {
        max(total / count, 1)
    }
}
