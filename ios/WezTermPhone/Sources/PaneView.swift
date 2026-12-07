import SwiftUI

struct PaneView: View {
    @EnvironmentObject private var core: Core
    let pane: UInt64

    var body: some View {
        let info = core.panes.first { $0.id == pane }
        TerminalRepresentable(core: core, pane: pane)
            .navigationBarBackButtonHidden()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("‹ \(info?.workspace ?? "") · \(info?.title ?? "")") { core.openPane = nil }
                        .lineLimit(1)
                }
            }
            .onChange(of: info == nil) { _, gone in
                if gone { core.openPane = nil }
            }
    }
}
