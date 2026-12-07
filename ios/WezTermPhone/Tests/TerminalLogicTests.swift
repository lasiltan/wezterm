import XCTest
@testable import WezTermPhone

final class TerminalLogicTests: XCTestCase {
    func testGridSizeFloorsAndHasMinimum() {
        let cell = CellMetrics(width: 8, height: 16, ascent: 12)
        let big = gridSize(view: CGSize(width: 390, height: 600), metrics: cell)
        XCTAssertEqual(big.cols, 48)
        XCTAssertEqual(big.rows, 37)
        let tiny = gridSize(view: CGSize(width: 20, height: 20), metrics: cell)
        XCTAssertEqual(tiny.cols, 10)
        XCTAssertEqual(tiny.rows, 4)
    }

    func testCtrlIsStickyForOneKey() throws {
        var input = InputState(ctrlArmed: true)
        let keys = try XCTUnwrap(input.translate("c"))
        XCTAssertEqual(keys.count, 1)
        XCTAssertEqual(keys[0].key, 0)
        XCTAssertEqual(keys[0].codepoint, 99)
        XCTAssertEqual(keys[0].mods, 4)
        XCTAssertFalse(input.ctrlArmed)
        XCTAssertNil(input.translate("d"))
    }

    /// Each grapheme sits on its own cell, so text cannot drift off the grid.
    func testGlyphsSitOnCellColumns() {
        let row = Row(runs: [
            Run(t: "界", fg: 0, bg: 0, f: 16),
            Run(t: "x", fg: 0, bg: 0, f: 0),
            Run(t: "->==", fg: 0, bg: 0, f: 1),
        ])
        XCTAssertEqual(glyphColumns(row), [[0], [2], [3, 4, 5, 6]])
    }

    func testCursorShapeDecodes() throws {
        let shape = try JSONDecoder().decode(CursorShape.self, from: Data(#""bar""#.utf8))
        XCTAssertEqual(shape, .bar)
    }
}
