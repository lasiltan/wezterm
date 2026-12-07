import XCTest
@testable import WezTermPhone

final class CoreDecodingTests: XCTestCase {
    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }

    func testDecodesPromptEvent() throws {
        let event = try decode(
            CoreEvent.self,
            #"{"kind":"prompt","id":7,"text":"SHA256:x\nEnter [y/n]> ","echo":true}"#)
        XCTAssertEqual(event, .prompt(id: 7, text: "SHA256:x\nEnter [y/n]> ", echo: true))
    }

    func testDecodesPaneList() throws {
        let panes = try decode([PaneInfo].self, """
            [{"pane":3,"workspace":"default","tab":0,"title":"zsh","cwd":"/Users/me/dev%20x"},
             {"pane":5,"workspace":"default","tab":1,"title":"nvim","cwd":null}]
            """)
        XCTAssertEqual(panes.map(\.id), [3, 5])
        XCTAssertEqual(panes[0].cwd, "/Users/me/dev%20x")
        XCTAssertEqual(panes[1].tab, 1)
        XCTAssertNil(panes[1].cwd)
    }

    func testDecodesSnapshot() throws {
        let snap = try decode(Snapshot.self, """
            {"top":10,"rows":[{"runs":[{"t":"hi","fg":4278190335,"bg":255,"f":1}]}],
             "cursor":{"x":2,"y":10,"shape":"bar","visible":true},
             "cols":80,"viewport_rows":24,"scrollback_top":0,"physical_top":10,"alt_screen":false,"bg":505294591}
            """)
        XCTAssertEqual(snap.rows.count, 1)
        XCTAssertEqual(snap.rows[0].runs[0].t, "hi")
        XCTAssertEqual(snap.rows[0].runs[0].fg, 0xff0000ff)
        XCTAssertEqual(snap.cursor.shape, .bar)
        XCTAssertEqual(snap.viewport_rows, 24)
        XCTAssertFalse(snap.alt_screen)
        XCTAssertEqual(snap.bg, 0x1e1e2eff)
    }

    func testHomeGroupsPanesByWorkspaceInServerOrder() {
        let panes = [("b", 1), ("a", 2), ("b", 3)].map {
            PaneInfo(pane: UInt64($0.1), workspace: $0.0, tab: 0, title: "t", cwd: nil)
        }
        let groups = groupByWorkspace(panes)
        XCTAssertEqual(groups.map(\.workspace), ["b", "a"])
        XCTAssertEqual(groups[0].panes.map(\.id), [1, 3])
        XCTAssertEqual(groups[1].panes.map(\.id), [2])
    }
}
