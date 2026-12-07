import Foundation

/// One Mac. Stored in UserDefaults.
@MainActor
final class Settings: ObservableObject {
    private let defaults: UserDefaults

    @Published var host: String { didSet { defaults.set(host, forKey: "host") } }
    @Published var port: Int { didSet { defaults.set(port, forKey: "port") } }
    @Published var user: String { didSet { defaults.set(user, forKey: "user") } }
    @Published var remoteWeztermPath: String {
        didSet { defaults.set(remoteWeztermPath, forKey: "remoteWeztermPath") }
    }
    @Published var fontSize: Double { didSet { defaults.set(fontSize, forKey: "fontSize") } }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        host = defaults.string(forKey: "host") ?? ""
        port = defaults.object(forKey: "port") as? Int ?? 22
        user = defaults.string(forKey: "user") ?? ""
        remoteWeztermPath =
            defaults.string(forKey: "remoteWeztermPath")
            ?? "/Applications/WezTerm.app/Contents/MacOS/wezterm"
        fontSize = defaults.object(forKey: "fontSize") as? Double ?? 13
    }
}
