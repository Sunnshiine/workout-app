enum HotPathRegexesAreSharedElsewhere {
    static func literalOffTheHotPathsPasses(_ text: String) -> Bool {
        text.wholeMatch(of: /(\d+)/) != nil
    }
}
