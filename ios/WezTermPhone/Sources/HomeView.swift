import SwiftUI

struct HomeView: View {
    @EnvironmentObject private var core: Core
    @EnvironmentObject private var settings: Settings
    @State private var showSettings = false
    @State private var connectAfterSettings = false

    var body: some View {
        // openPane is the navigation state, so Core can see and change it.
        NavigationStack(path: Binding(
            get: { core.openPane.map { [$0] } ?? [] },
            set: { core.openPane = $0.last }
        )) {
            List {
                if case .failed(let message) = core.state {
                    Section {
                        Text(message)
                        Text("Is WezTerm open on the Mac?").foregroundStyle(.secondary)
                    }
                }
                ForEach(groupByWorkspace(core.panes), id: \.workspace) { group in
                    Section(group.workspace) {
                        ForEach(group.panes) { pane in
                            NavigationLink(value: pane.id) { PaneRow(pane: pane) }
                        }
                    }
                }
            }
            .navigationTitle("Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack {
                        Text("Mac").font(.headline)
                        Text(stateText).font(.caption).foregroundStyle(.secondary)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Settings", systemImage: "gearshape") { showSettings = true }
                }
            }
            .navigationDestination(for: UInt64.self) { id in
                // shortcut: placeholder until PaneView (Task 7).
                Text(core.panes.first { $0.id == id }?.title ?? "Pane \(id)")
            }
        }
        // Connect only once the Settings sheet is gone: a prompt sheet cannot
        // show while it is still up, and Rust would wait for the answer.
        .sheet(isPresented: $showSettings, onDismiss: {
            if connectAfterSettings {
                connectAfterSettings = false
                core.connect()
            }
        }) {
            SettingsView(onConnect: { connectAfterSettings = true })
        }
        .sheet(item: core.promptBinding) { PromptView(prompt: $0) }
        .onAppear { if settings.host.isEmpty { showSettings = true } }
    }

    private var stateText: String {
        switch core.state {
        case .idle: "not connected"
        case .connecting: "connecting…"
        case .connected: "connected"
        case .failed: "failed"
        }
    }
}

private struct PaneRow: View {
    let pane: PaneInfo

    var body: some View {
        HStack {
            Text(pane.title).lineLimit(1)
            if let cwd = pane.cwd {
                Text(cwd.removingPercentEncoding ?? cwd)
                    .lineLimit(1).truncationMode(.head).foregroundStyle(.secondary)
            }
        }
    }
}
