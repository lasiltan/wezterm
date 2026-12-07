import SwiftUI

/// Answers an SSH prompt: a host key to trust, or a password.
struct PromptView: View {
    @EnvironmentObject private var core: Core
    let prompt: Prompt
    @State private var input = ""

    var body: some View {
        NavigationStack {
            Form {
                Text(prompt.text).font(.body.monospaced())
                if isHostKey {
                    Button("Trust") { core.answer("y") }
                } else {
                    Group {
                        if prompt.echo {
                            TextField("Answer", text: $input)
                        } else {
                            SecureField("Password", text: $input)
                        }
                    }
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit { core.answer(input) }
                    Button("OK") { core.answer(input) }
                }
            }
            .navigationTitle(isHostKey ? "Trust this host?" : "SSH")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { core.cancelPrompt() }
                }
            }
        }
    }

    /// wezterm-ssh asks "Enter [y/n]>" after showing the host key fingerprint.
    private var isHostKey: Bool { prompt.text.contains("[y/n]") }
}
