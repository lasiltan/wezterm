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
             {"pane":5,"workspace":"default","tab":12,"title":"nvim","cwd":null}]
            """)
        XCTAssertEqual(panes.map(\.id), [3, 5])
        XCTAssertEqual(panes[0].cwd, "/Users/me/dev%20x")
        XCTAssertEqual(panes[1].tab, 12)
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

    func testDecodesPaneSpawnedEvent() throws {
        XCTAssertEqual(
            try decode(CoreEvent.self, #"{"kind":"pane_spawned","pane":9,"tab":4}"#),
            .paneSpawned(pane: 9, tab: 4))
    }

    @MainActor
    func testPaneSpawnedOpensItsTabAndPane() {
        let core = Core(settings: Settings())
        core.handle(.paneSpawned(pane: 9, tab: 4))
        XCTAssertEqual(core.openTab, 4)
        XCTAssertEqual(core.openPane, 9)
    }

    /// (workspace, tab, pane)
    private func panes(_ list: [(String, UInt64, UInt64)]) -> [PaneInfo] {
        list.map { PaneInfo(pane: $0.2, workspace: $0.0, tab: $0.1, title: "t", cwd: nil) }
    }

    func testHomeListsTabsByWorkspaceInServerOrder() {
        let groups = groupByWorkspace(panes([("b", 10, 1), ("a", 20, 2), ("b", 10, 4), ("b", 30, 3)]))
        XCTAssertEqual(groups.map(\.workspace), ["b", "a"])
        // A tab is listed once, as its first pane.
        XCTAssertEqual(groups[0].tabs.map(\.id), [1, 3])
        XCTAssertEqual(groups[1].tabs.map(\.id), [2])
    }

    func testPaneToShowKeepsSelectionInTabElseFirstPane() {
        let list = panes([("w", 10, 1), ("w", 10, 2), ("w", 20, 3)])
        XCTAssertEqual(paneToShow(tab: 10, selected: nil, panes: list), 1)
        XCTAssertEqual(paneToShow(tab: 10, selected: 2, panes: list), 2)
        XCTAssertEqual(paneToShow(tab: 10, selected: 3, panes: list), 1)  // other tab
        XCTAssertEqual(paneToShow(tab: 10, selected: 9, panes: list), 1)  // closed pane
        XCTAssertNil(paneToShow(tab: 99, selected: 1, panes: list))
    }

    @MainActor
    func testDisconnectedEventSetsConnectingAndKeepsOpenPane() async {
        let core = Core(settings: Settings())
        var pings = 0
        let pinged = expectation(description: "ping")
        core.pingServer = { pings += 1; pinged.fulfill(); return -1 }
        core.openPane = 7
        core.handle(.disconnected("x"))
        core.handle(.disconnected("y"))
        await fulfillment(of: [pinged], timeout: 2)
        await Task.yield()
        XCTAssertEqual(core.state, .connecting)
        XCTAssertEqual(core.openPane, 7)
        XCTAssertEqual(pings, 1)
    }

    @MainActor
    func testPingDoesNotOverwriteFailed() async {
        let core = Core(settings: Settings())
        let pinged = expectation(description: "ping")
        core.pingServer = { pinged.fulfill(); return -1 }
        core.handle(.disconnected("x"))
        core.handle(.error("bad key"))
        await fulfillment(of: [pinged], timeout: 2)
        await Task.yield()
        XCTAssertEqual(core.state, .failed("bad key"))
    }

    @MainActor
    func testPanesChangedAfterDisconnectKeepsOpenPane() {
        let core = Core(settings: Settings())
        core.pingServer = { 0 }
        core.openPane = 7
        core.handle(.disconnected("lost"))
        core.handle(.panesChanged)
        XCTAssertNotEqual(core.state, .connected)
        XCTAssertEqual(core.openPane, 7)
    }

    @MainActor
    func testConnectedDuringPingIsNotOverwritten() async {
        let core = Core(settings: Settings())
        core.handle(.connected)
        let release = expectation(description: "ping started")
        var cont: CheckedContinuation<Int32, Never>?
        core.pingServer = { await withCheckedContinuation { c in cont = c; release.fulfill() } }
        core.checkConnection()
        await fulfillment(of: [release], timeout: 2)
        core.handle(.connected)  // reconnect finished before the ping result arrived
        cont?.resume(returning: -1)
        await Task.yield(); await Task.yield()
        XCTAssertEqual(core.state, .connected)
    }
}
