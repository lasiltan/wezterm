import UIKit
import WeztermCore

enum KeyBarKey {
    case esc, tab, ctrl, left, up, down, right
    case char(Character)
}

/// The sticky ctrl key of the key bar.
struct InputState {
    var ctrlArmed: Bool

    /// When ctrl is armed, a single character becomes a ctrl key press and
    /// disarms ctrl. Otherwise nil: the caller sends the text as it is.
    mutating func translate(_ text: String) -> [(key: UInt32, codepoint: UInt32, mods: UInt32)]? {
        guard ctrlArmed else { return nil }
        ctrlArmed = false
        guard text.unicodeScalars.count == 1, let c = text.unicodeScalars.first else { return nil }
        return [(UInt32(WT_KEY_CHAR), c.value, UInt32(WT_MOD_CTRL))]
    }
}

/// Keys the iOS keyboard lacks; shown above it as the input accessory view.
final class KeyBar: UIInputView {
    private static let keys: [(String, KeyBarKey)] = [
        ("esc", .esc), ("tab", .tab), ("ctrl", .ctrl),
        ("←", .left), ("↑", .up), ("↓", .down), ("→", .right),
        ("|", .char("|")), ("~", .char("~")), ("/", .char("/")), ("-", .char("-")),
    ]
    private var ctrlButton: UIButton?

    init(onKey: @escaping (KeyBarKey) -> Void) {
        super.init(frame: CGRect(x: 0, y: 0, width: 0, height: 44), inputViewStyle: .keyboard)
        let stack = UIStackView()
        stack.distribution = .fillEqually
        stack.spacing = 4
        for (title, key) in Self.keys {
            var config = UIButton.Configuration.gray()
            config.title = title
            config.contentInsets = .zero
            let button = UIButton(configuration: config, primaryAction: UIAction { _ in onKey(key) })
            if case .ctrl = key { ctrlButton = button }
            stack.addArrangedSubview(button)
        }
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: layoutMarginsGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func showCtrl(armed: Bool) {
        ctrlButton?.configuration = armed ? .filled() : .gray()
        ctrlButton?.configuration?.title = "ctrl"
        ctrlButton?.configuration?.contentInsets = .zero
    }
}
