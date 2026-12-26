import Foundation
import SwiftData

/// The historical Block tabs of one spreadsheet that the Exercise History fill has already ingested
/// (ADR-0012).
///
/// The index appends and a tab's every occurrence is ingested, so a tab read once has nothing new to
/// give, and the fill reads only the tabs this does not name. It lives in the same store as the
/// index, so the two are lost together.
@Model
final class HistoryFillCursor {
    @Attribute(.unique) var spreadsheetId: String
    /// The tab read last. This build never reads it, but the store cannot drop it: a build before
    /// `readTabs` requires it, and resumes a halted fill below it.
    private(set) var deepestIngestedTab: String
    private(set) var updatedAt: Date
    // Both nil on a cursor an earlier build wrote, which kept only the deepest tab.
    private var readTabsRaw: String?
    private var readByBuild: String?

    init(spreadsheetId: String, readTab tab: String, by build: BuildIdentity) {
        self.spreadsheetId = spreadsheetId
        deepestIngestedTab = tab
        updatedAt = .now
        readTabsRaw = tab
        readByBuild = build.compactLine
    }

    /// The tabs `build` ingested. A tab another build read counts as unread, because an app update
    /// can change what the parser finds in it.
    func readTabs(by build: BuildIdentity) -> [String] {
        guard readByBuild == build.compactLine else { return [] }
        return readTabsRaw?.split(separator: "\n").map(String.init) ?? []
    }

    func markRead(_ tab: String, by build: BuildIdentity) {
        keepRead(readTabs(by: build).filter { $0 != tab } + [tab], by: build)
        deepestIngestedTab = tab
    }

    func keepRead(_ tabs: [String], by build: BuildIdentity) {
        readTabsRaw = tabs.joined(separator: "\n")
        readByBuild = build.compactLine
        updatedAt = .now
    }
}
