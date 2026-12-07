import SwiftUI

struct PaneView: View {
    @EnvironmentObject private var core: Core
    let pane: UInt64

    var body: some View {
        let info = core.panes.first { $0.id == pane }
        // While reconnecting, the pane list may be stale or the pane detached.
        let gone = shouldLeavePane(state: core.state, panes: core.panes, id: pane)
        TerminalRepresentable(core: core, pane: pane)
            .navigationBarBackButtonHidden()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("‹ \(info?.workspace ?? "") · \(info?.title ?? "")") { core.openPane = nil }
                        .lineLimit(1)
                }
            }
            .overlay { ConnectionOverlay(state: core.state) }
            .onChange(of: gone) { _, gone in
                if gone { core.openPane = nil }
            }
    }
}

/// Dims the last drawn frame while the connection is down.
private struct ConnectionOverlay: View {
    let state: ConnectionState

    var body: some View {
        if state != .connected {
            ZStack {
                Color.black.opacity(0.5)
                Text(message).padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            }
            .ignoresSafeArea()
        }
    }

    private var message: String {
        if case .failed(let reason) = state { return reason }
        return "Connecting…"
    }
}
