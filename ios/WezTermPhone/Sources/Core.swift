import Combine
import Foundation
import SwiftUI
import WeztermCore

struct PaneInfo: Decodable, Identifiable, Sendable {
    let pane: UInt64
    let workspace: String
    /// Remote tab id.
    let tab: UInt64
    let title: String
    /// URL path, still percent-encoded.
    let cwd: String?
    var id: UInt64 { pane }
}

/// The pane to show in a tab: the selected one while it is still in the tab,
/// else the tab's first pane. Nil when the tab has no panes.
func paneToShow(tab: UInt64, selected: UInt64?, panes: [PaneInfo]) -> UInt64? {
    let inTab = panes.filter { $0.tab == tab }
    return inTab.contains { $0.id == selected } ? selected : inTab.first?.id
}

/// Workspaces in the order the server lists them, each with its tabs.
/// A tab is represented by its first pane.
func groupByWorkspace(_ panes: [PaneInfo]) -> [(workspace: String, tabs: [PaneInfo])] {
    var groups: [(workspace: String, tabs: [PaneInfo])] = []
    for pane in panes {
        if let i = groups.firstIndex(where: { $0.workspace == pane.workspace }) {
            if !groups[i].tabs.contains(where: { $0.tab == pane.tab }) { groups[i].tabs.append(pane) }
        } else {
            groups.append((pane.workspace, [pane]))
        }
    }
    return groups
}

// Snapshot JSON from ios/core/src/snapshot.rs; field names match it.
struct Run: Decodable, Sendable {
    let t: String
    /// RGBA.
    let fg: UInt32
    let bg: UInt32
    /// Flags: bold 1, italic 2, underline 4, strike 8, wide 16, dim 32.
    let f: UInt8
}

struct Row: Decodable, Sendable {
    let runs: [Run]
}

enum CursorShape: String, Decodable, Sendable {
    case block, bar, underline
}

struct Cursor: Decodable, Sendable {
    let x: Int
    let y: Int64
    let shape: CursorShape
    let visible: Bool
}

struct Snapshot: Decodable, Sendable {
    let top: Int64
    let rows: [Row]
    let cursor: Cursor
    let cols: Int
    let viewport_rows: Int
    let scrollback_top: Int64
    let physical_top: Int64
    let alt_screen: Bool
    /// Default background, RGBA.
    let bg: UInt32
}

enum CoreEvent: Decodable, Equatable, Sendable {
    case connected
    case disconnected(String)
    case error(String)
    case prompt(id: UInt64, text: String, echo: Bool)
    case panesChanged
    case paneOutput(UInt64)
    /// A pane from a split or a new tab; the app shows it.
    case paneSpawned(pane: UInt64, tab: UInt64)

    private enum Key: String, CodingKey {
        case kind, reason, message, id, text, echo, pane, tab
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "connected": self = .connected
        case "disconnected": self = .disconnected(try c.decode(String.self, forKey: .reason))
        case "error": self = .error(try c.decode(String.self, forKey: .message))
        case "prompt":
            self = .prompt(
                id: try c.decode(UInt64.self, forKey: .id),
                text: try c.decode(String.self, forKey: .text),
                echo: try c.decode(Bool.self, forKey: .echo))
        case "panes_changed": self = .panesChanged
        case "pane_output": self = .paneOutput(try c.decode(UInt64.self, forKey: .pane))
        case "pane_spawned":
            self = .paneSpawned(
                pane: try c.decode(UInt64.self, forKey: .pane),
                tab: try c.decode(UInt64.self, forKey: .tab))
        case let kind:
            throw DecodingError.dataCorruptedError(
                forKey: .kind, in: c, debugDescription: "unknown event \(kind)")
        }
    }
}

enum ConnectionState: Equatable {
    case idle, connecting, connected
    case failed(String)
}

struct Prompt: Identifiable, Equatable {
    let id: UInt64
    let text: String
    let echo: Bool
}

/// Called by Rust on its executor or SSH prompt thread, maybe at the same time.
private func coreEventCallback(_ json: UnsafePointer<CChar>?, _ ctx: UnsafeMutableRawPointer?) {
    guard let json, let ctx,
        let event = try? JSONDecoder().decode(
            CoreEvent.self, from: Data(bytes: json, count: strlen(json)))
    else { return }
    let core = Unmanaged<Core>.fromOpaque(ctx).takeUnretainedValue()
    // DispatchQueue.main keeps the events in order.
    DispatchQueue.main.async { core.handle(event) }
}

/// Takes a string from the C API and frees it.
private func take(_ s: UnsafeMutablePointer<CChar>?) -> String? {
    guard let s else { return nil }
    defer { wt_free_string(s) }
    return String(cString: s)
}

@MainActor
final class Core: ObservableObject {
    @Published private(set) var state = ConnectionState.idle
    @Published private(set) var panes: [PaneInfo] = []
    @Published var prompt: Prompt?
    /// The open tab is the navigation state; openPane is the pane shown in it.
    @Published private(set) var openTab: UInt64?
    @Published var openPane: UInt64?
    @Published private(set) var publicKey: String?
    let paneOutput = PassthroughSubject<UInt64, Never>()
    /// Sends a prompt reply to Rust; nil text cancels. Tests replace it.
    var replyToPrompt: (UInt64, String?) -> Void = { id, text in
        if let text { wt_answer_prompt(id, text) } else { wt_cancel_prompt(id) }
    }

    /// Pings the Mac off the main thread (it blocks up to 3 s); nonzero means no answer.
    /// Tests replace it.
    var pingServer: @MainActor () async -> Int32 = {
        await Task.detached { wt_check_connection() }.value
    }

    let settings: Settings
    private var started = false
    private var checking = false
    /// Counts connection events, so a ping result that is older than one is dropped.
    private var connEpoch = 0

    private static let support = FileManager.default.urls(
        for: .applicationSupportDirectory, in: .userDomainMask)[0]
    private static let sshDir = support.appendingPathComponent("ssh")
    static let keyPath = sshDir.appendingPathComponent("id_ed25519").path
    static let knownHostsPath = sshDir.appendingPathComponent("known_hosts").path
    static let configDir = support.appendingPathComponent("wezterm")

    init(settings: Settings) {
        self.settings = settings
    }

    /// Starts the Rust runtime and makes the SSH key. Once per process.
    func start() {
        guard !started else { return }
        started = true
        let fm = FileManager.default
        for dir in [Self.sshDir, Self.configDir] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        // Retained for good: the runtime lives as long as the process.
        let ctx = Unmanaged.passRetained(self).toOpaque()
        if wt_start(Self.configDir.path, coreEventCallback, ctx) != 0 {
            state = .failed("Cannot start the WezTerm core")
            return
        }
        publicKey = take(wt_generate_key(Self.keyPath))
        // The key file is unreadable while the phone is locked.
        try? fm.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: Self.keyPath)
    }

    func connect() {
        guard started, !settings.host.isEmpty, state != .connecting else { return }
        state = .connecting
        // -1 means a connect is already running; its event will still come.
        wt_connect(
            settings.host, UInt16(clamping: settings.port), settings.user, Self.keyPath,
            Self.knownHostsPath, settings.remoteWeztermPath)
    }

    /// Pings the Mac; if it does not answer, the core reconnects in the background.
    /// At most one ping runs at a time.
    func checkConnection() {
        guard !checking else { return }
        checking = true
        let epoch = connEpoch
        Task {
            let rc = await pingServer()
            checking = false
            // A connection event during the ping (error, connected) is newer than this result.
            if rc != 0 && epoch == connEpoch && state == .connected { state = .connecting }
        }
    }

    /// Call when the app becomes active.
    func resume() async {
        switch state {
        case .connected: checkConnection()
        // A ping may have missed a drop that came while it ran; no-op during a real attach.
        case .connecting: checkConnection()
        case .idle, .failed: connect()
        }
    }

    func handle(_ event: CoreEvent) {
        switch event {
        case .connected, .disconnected, .error: connEpoch += 1
        default: break
        }
        switch event {
        case .connected:
            state = .connected
            refreshPanes()
        case .disconnected(let reason):
            // The core reconnects only after a failed ping; start it here.
            state = .connecting
            checkConnection()
        case .error(let message):
            state = .failed(message)
        case let .prompt(id, text, echo):
            prompt = Prompt(id: id, text: text, echo: echo)
        case .panesChanged:
            refreshPanes()
        case .paneOutput(let pane):
            paneOutput.send(pane)
        case let .paneSpawned(pane, tab):
            openTab = tab
            openPane = pane
        }
    }

    /// Opens the tab on its first pane; nil goes back to the list.
    func open(tab: UInt64?) {
        openTab = tab
        openPane = tab.flatMap { paneToShow(tab: $0, selected: nil, panes: panes) }
    }

    /// Splits the shown pane; the new pane is shown when the core reports it.
    func splitPane() {
        if let openPane { wt_split_pane(openPane) }
    }

    /// Opens a tab in the workspace; the app goes to it when the core reports it.
    func newTab(workspace: String) {
        wt_spawn_tab(workspace)
    }

    func answer(_ text: String) {
        guard let p = prompt else { return }
        prompt = nil
        replyToPrompt(p.id, text)
    }

    func cancelPrompt() {
        guard let p = prompt else { return }
        prompt = nil
        replyToPrompt(p.id, nil)
    }

    /// For the prompt sheet: any dismissal (swipe included) cancels a pending
    /// prompt, so the Rust prompt thread never waits forever.
    var promptBinding: Binding<Prompt?> {
        Binding(get: { self.prompt }, set: { if $0 == nil { self.cancelPrompt() } })
    }

    private func refreshPanes() {
        guard let json = take(wt_list_panes()),
            let list = try? JSONDecoder().decode([PaneInfo].self, from: Data(json.utf8))
        else { return }
        panes = list
        // Only a live link has a trustworthy pane list; keep the selection while it is down.
        guard state == .connected, let openTab else { return }
        openPane = paneToShow(tab: openTab, selected: openPane, panes: list)
        if openPane == nil { self.openTab = nil }
    }

    /// top < 0 is the live viewport. May return fewer rows than asked; nil for an unknown pane.
    func snapshot(pane: UInt64, top: Int64, rows: UInt32) -> Snapshot? {
        guard let json = take(wt_pane_snapshot(pane, top, rows)) else { return nil }
        return try? JSONDecoder().decode(Snapshot.self, from: Data(json.utf8))
    }

    func resize(pane: UInt64, cols: UInt32, rows: UInt32, pxW: UInt32, pxH: UInt32) {
        wt_pane_resize(pane, cols, rows, pxW, pxH)
    }

    /// key is a WT_KEY_* code, mods are WT_MOD_* bits.
    func key(pane: UInt64, key: UInt32, codepoint: UInt32 = 0, mods: UInt32 = 0) {
        wt_pane_key(pane, key, codepoint, mods)
    }

    func text(pane: UInt64, _ text: String) {
        wt_pane_text(pane, text)
    }

    func paste(pane: UInt64, _ text: String) {
        wt_pane_paste(pane, text)
    }

    /// lines > 0 scrolls up.
    func wheel(pane: UInt64, lines: Int32, col: UInt32, row: UInt32) {
        wt_pane_wheel(pane, lines, col, row)
    }
}
