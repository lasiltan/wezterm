import SwiftUI
import UIKit

struct SettingsView: View {
    @EnvironmentObject private var core: Core
    @EnvironmentObject private var settings: Settings
    @Environment(\.dismiss) private var dismiss
    /// Called before dismissing; the caller connects once the sheet is gone.
    let onConnect: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("Mac") {
                    TextField("Host", text: $settings.host)
                        .textContentType(.URL).keyboardType(.URL)
                    TextField("Port", value: $settings.port, format: .number.grouping(.never))
                        .keyboardType(.numberPad)
                    TextField("User", text: $settings.user)
                    TextField("Mac WezTerm path", text: $settings.remoteWeztermPath)
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                Section("Look") {
                    Stepper(
                        "Font size \(Int(settings.fontSize))", value: $settings.fontSize, in: 8...32)
                }
                Section {
                    Text(core.publicKey ?? "No key").font(.caption.monospaced()).textSelection(.enabled)
                    Button("Copy") { UIPasteboard.general.string = core.publicKey }
                        .disabled(core.publicKey == nil)
                } header: {
                    Text("Public key")
                } footer: {
                    Text("Add it to ~/.ssh/authorized_keys on the Mac.")
                }
                Button("Connect") {
                    onConnect()
                    dismiss()
                }
                .disabled(settings.host.isEmpty || settings.user.isEmpty)
            }
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}
