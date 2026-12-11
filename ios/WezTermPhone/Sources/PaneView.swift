import SwiftUI

/// One tab: shows one of its panes, with a selector at the bottom.
struct PaneView: View {
    @EnvironmentObject private var core: Core
    let tab: UInt64

    var body: some View {
        let tabPanes = core.panes.filter { $0.tab == tab }
        let info = tabPanes.first { $0.id == core.openPane }
        Group {
            if let pane = core.openPane {
                // A new view per pane: TerminalView is bound to one pane.
                TerminalRepresentable(core: core, pane: pane).id(pane)
            }
        }
        .navigationBarBackButtonHidden()
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("‹ \(info?.workspace ?? "") · \(info?.title ?? "")") { core.open(tab: nil) }
                    .lineLimit(1)
            }
        }
        .safeAreaInset(edge: .bottom) {
            PaneSelector(panes: tabPanes, selected: $core.openPane, add: core.splitPane)
        }
        .overlay { ConnectionOverlay(state: core.state) }
    }
}

/// Switches between the panes of the tab, or adds one.
private struct PaneSelector: View {
    let panes: [PaneInfo]
    @Binding var selected: UInt64?
    let add: () -> Void

    var body: some View {
        HStack {
            Picker("Pane", selection: $selected) {
                ForEach(Array(panes.enumerated()), id: \.element.id) { i, pane in
                    Text("\(i + 1)").accessibilityLabel("Pane \(i + 1)").tag(Optional(pane.id))
                }
            }
            .pickerStyle(.segmented)
            Button("New pane", systemImage: "plus", action: add)
                .labelStyle(.iconOnly)
        }
        .padding(.horizontal)
        .padding(.vertical, 4)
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
