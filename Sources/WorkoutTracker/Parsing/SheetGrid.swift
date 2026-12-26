import Foundation

typealias SheetGrid = [[String]]

private nonisolated(unsafe) let a1CellPattern = /([A-Z]+)([1-9][0-9]*)/

/// A Sheet row hidden by the user or by a filter (ADR-0003: hidden rows are never write targets).
public struct SheetRowVisibility: Sendable, Equatable, Codable {
    public let hiddenByUser: Bool
    public let hiddenByFilter: Bool

    public init(hiddenByUser: Bool = false, hiddenByFilter: Bool = false) {
        self.hiddenByUser = hiddenByUser
        self.hiddenByFilter = hiddenByFilter
    }

    var isVisible: Bool {
        !hiddenByUser && !hiddenByFilter
    }
}

struct SheetSnapshot: Sendable, Equatable {
    let values: SheetGrid
    let rowVisibility: [Int: SheetRowVisibility]
    let cellNotes: [String: String]

    init(values: SheetGrid, rowVisibility: [Int: SheetRowVisibility] = [:]) {
        self.init(values: values, rowVisibility: rowVisibility, cellNotes: [:])
    }

    init(values: SheetGrid, rowVisibility: [Int: SheetRowVisibility], cellNotes: [String: String]) {
        self.values = values
        self.rowVisibility = rowVisibility
        self.cellNotes = cellNotes
    }

    func replacingValues(_ values: SheetGrid) -> SheetSnapshot {
        SheetSnapshot(values: values, rowVisibility: rowVisibility, cellNotes: cellNotes)
    }

    func replacingCellNote(_ text: String, row: Int, col: Int) -> SheetSnapshot {
        var cellNotes = cellNotes
        cellNotes[indexToA1(row: row, col: col)] = text
        return SheetSnapshot(values: values, rowVisibility: rowVisibility, cellNotes: cellNotes)
    }

    func cellNote(row: Int, col: Int) -> String {
        cellNotes[indexToA1(row: row, col: col)] ?? ""
    }

    func isRowVisible(_ row: Int) -> Bool {
        rowVisibility[row]?.isVisible ?? true
    }

    var sparseCells: [String: String] {
        var cells: [String: String] = [:]
        for (row, rowValues) in values.enumerated() {
            for (col, value) in rowValues.enumerated() where !value.isEmpty {
                cells[indexToA1(row: row, col: col)] = value
            }
        }
        return cells
    }

    var hiddenRowsByNumber: [Int: SheetRowVisibility] {
        Dictionary(uniqueKeysWithValues: rowVisibility.map { ($0.key + 1, $0.value) })
    }
}

public func isA1CellReference(_ reference: String) -> Bool {
    a1CellIndex(reference) != nil
}

/// The zero-based row and column an A1 cell reference names, or nil when it is not one ("K15" is (14, 10)).
///
/// Uppercase only: callers that accept user input fold case at their own boundary.
func a1CellIndex(_ reference: String) -> (row: Int, col: Int)? {
    guard let match = reference.wholeMatch(of: a1CellPattern), let rowNumber = Int(match.2) else {
        return nil
    }
    var colNumber = 0
    for byte in match.1.utf8 {
        colNumber = colNumber * 26 + Int(byte - 64)  // A=1
    }
    return (row: rowNumber - 1, col: colNumber - 1)
}

extension Array where Element == [String] {
    func cell(row: Int, col: Int) -> String {
        guard row >= 0, row < count, col >= 0, col < self[row].count else { return "" }
        return self[row][col]
    }

    /// Writes a block of rows at `row`/`col`, growing the grid to reach it.
    ///
    /// New rows arrive empty and only a written row is padded. The grid stays as ragged as the Sheet
    /// it mirrors, so a row nobody wrote keeps its own length.
    mutating func write(_ rows: [[String]], atRow row: Int, col: Int) {
        for (rowOffset, values) in rows.enumerated() {
            let rowIndex = row + rowOffset
            if rowIndex >= count {
                append(contentsOf: Self(repeating: [], count: rowIndex - count + 1))
            }
            let requiredCols = col + values.count
            if requiredCols > self[rowIndex].count {
                self[rowIndex].append(contentsOf: [String](repeating: "", count: requiredCols - self[rowIndex].count))
            }
            for (colOffset, value) in values.enumerated() {
                self[rowIndex][col + colOffset] = value
            }
        }
    }
}

func columnName(_ zeroBasedColumn: Int) -> String {
    let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
    var value = zeroBasedColumn + 1
    var result = ""
    while value > 0 {
        let remainder = (value - 1) % 26
        result.insert(letters[remainder], at: result.startIndex)
        value = (value - 1) / 26
    }
    return result
}

func indexToA1(row: Int, col: Int) -> String {
    "\(columnName(col))\(row + 1)"
}

func gridFromA1(_ cells: [String: String], rows: Int, cols: Int) -> SheetGrid {
    var grid = SheetGrid(repeating: [String](repeating: "", count: cols), count: rows)
    for (a1, value) in cells {
        guard let index = a1CellIndex(a1), index.row < rows, index.col < cols else { continue }
        grid[index.row][index.col] = value
    }
    return grid
}

func quotedSheetName(_ name: String) -> String {
    "'\(name.replacingOccurrences(of: "'", with: "''"))'"
}

func singleCellRange(tabName: String, row: Int, col: Int) -> String {
    "\(quotedSheetName(tabName))!\(indexToA1(row: row, col: col))"
}
