import Combine
import SwiftUI
import UIKit
import WeztermCore

/// Draws one remote pane and sends it the keys typed.
final class TerminalView: UIView, UIKeyInput {
    private let core: Core
    private let pane: UInt64
    private let fonts: TerminalFonts
    private let metrics: CellMetrics
    private var input = InputState(ctrlArmed: false)
    private var snap: Snapshot?
    private var grid = (cols: 0, rows: 0)
    /// First stable row shown; -1 follows the live bottom.
    private var top: Int64 = -1
    private var dirty = true
    private var displayLink: CADisplayLink?
    private var outputSub: AnyCancellable?
    private var stateSub: AnyCancellable?
    private var panRemainder: CGFloat = 0
    private let editMenu = UIEditMenuInteraction(delegate: nil)
    private lazy var keyBar = KeyBar { [weak self] in self?.press($0) }

    // UITextInputTraits: a terminal wants the keys as typed.
    var autocorrectionType = UITextAutocorrectionType.no
    var autocapitalizationType = UITextAutocapitalizationType.none
    var smartQuotesType = UITextSmartQuotesType.no
    var smartDashesType = UITextSmartDashesType.no
    var spellCheckingType = UITextSpellCheckingType.no

    init(core: Core, pane: UInt64) {
        self.core = core
        self.pane = pane
        fonts = TerminalFonts(size: core.settings.fontSize)
        metrics = cellMetrics(font: fonts.regular)
        super.init(frame: .zero)
        backgroundColor = .black
        contentMode = .redraw
        outputSub = core.paneOutput.filter { $0 == pane }.sink { [weak self] _ in
            // Core sends on the main queue.
            MainActor.assumeIsolated { self?.markDirty() }
        }
        // Redraw once after a reconnect; the frame was kept while disconnected.
        stateSub = core.$state.filter { $0 == .connected }.sink { [weak self] _ in
            MainActor.assumeIsolated { self?.markDirty() }
        }
        addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(pan)))
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tap)))
        addGestureRecognizer(UILongPressGestureRecognizer(target: self, action: #selector(longPress)))
        addInteraction(editMenu)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        displayLink?.invalidate()  // it retains self
        displayLink = nil
        guard window != nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
        markDirty()
        becomeFirstResponder()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // The first layout pass can be zero-sized; do not shrink the Mac pane for it.
        guard !bounds.isEmpty else { return }
        let size = gridSize(view: bounds.size, metrics: metrics)
        guard size != grid else { return }
        grid = size
        let scale = window?.screen.scale ?? 2
        core.resize(
            pane: pane, cols: UInt32(size.cols), rows: UInt32(size.rows),
            pxW: UInt32(bounds.width * scale), pxH: UInt32(bounds.height * scale))
        markDirty()
    }

    private func markDirty() {
        dirty = true
        displayLink?.isPaused = false
    }

    /// At most one snapshot and redraw per frame.
    @objc private func tick(_ link: CADisplayLink) {
        link.isPaused = true
        // Keep the last frame while disconnected; the state sink marks dirty on reconnect.
        guard dirty, grid.rows > 0, core.state == .connected else { return }
        dirty = false
        guard let s = core.snapshot(pane: pane, top: top, rows: UInt32(grid.rows)) else {
            // Pop only if the refreshed pane list no longer has the remote pane.
            if shouldLeavePane(state: core.state, panes: core.panes, id: pane) { core.openPane = nil }
            return
        }
        snap = s
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let snap, let ctx = UIGraphicsGetCurrentContext() else { return }
        drawSnapshot(snap, in: ctx, fonts: fonts, metrics: metrics)
    }

    // MARK: Scrolling

    @objc private func pan(_ g: UIPanGestureRecognizer) {
        if g.state == .began { panRemainder = 0 }
        guard g.state == .changed, let snap else { return }
        panRemainder += g.translation(in: self).y
        g.setTranslation(.zero, in: self)
        // Dragging down shows older lines.
        let lines = Int(panRemainder / metrics.height)
        guard lines != 0 else { return }
        panRemainder -= CGFloat(lines) * metrics.height
        if snap.alt_screen {
            let p = g.location(in: self)
            core.wheel(
                pane: pane, lines: Int32(lines),
                col: UInt32(max(0, p.x / metrics.width)), row: UInt32(max(0, p.y / metrics.height)))
        } else {
            let current = top < 0 ? snap.physical_top : top
            let new = min(max(current - Int64(lines), snap.scrollback_top), snap.physical_top)
            top = new == snap.physical_top ? -1 : new
            markDirty()
        }
    }

    // MARK: Input

    @objc private func tap() { becomeFirstResponder() }

    /// The menu asks canPerformAction, which allows only Paste.
    @objc private func longPress(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began else { return }
        becomeFirstResponder()
        editMenu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: g.location(in: self)))
    }

    override var canBecomeFirstResponder: Bool { true }
    override var inputAccessoryView: UIView? { keyBar }
    var hasText: Bool { true }  // so deleteBackward always arrives

    func insertText(_ text: String) {
        if text == "\n" {
            input.ctrlArmed = false
            send(key: WT_KEY_ENTER)
        } else if let keys = input.translate(text) {
            scrollToBottom()
            for k in keys { core.key(pane: pane, key: k.key, codepoint: k.codepoint, mods: k.mods) }
        } else {
            scrollToBottom()
            core.text(pane: pane, text)
        }
        keyBar.showCtrl(armed: input.ctrlArmed)
    }

    func deleteBackward() { send(key: WT_KEY_BACKSPACE) }

    private func send(key: Int, codepoint: UInt32 = 0, mods: UInt32 = 0) {
        scrollToBottom()
        core.key(pane: pane, key: UInt32(key), codepoint: codepoint, mods: mods)
    }

    /// Typing while scrolled back jumps to the live bottom, as WezTerm does.
    private func scrollToBottom() {
        guard top >= 0 else { return }
        top = -1
        markDirty()
    }

    private func press(_ key: KeyBarKey) {
        switch key {
        case .esc: send(key: WT_KEY_ESCAPE)
        case .tab: send(key: WT_KEY_TAB)
        case .left: send(key: WT_KEY_LEFT)
        case .up: send(key: WT_KEY_UP)
        case .down: send(key: WT_KEY_DOWN)
        case .right: send(key: WT_KEY_RIGHT)
        case .ctrl:
            input.ctrlArmed.toggle()
            keyBar.showCtrl(armed: input.ctrlArmed)
        case .char(let c): insertText(String(c))
        }
    }

    override func paste(_ sender: Any?) {
        guard let text = UIPasteboard.general.string else { return }
        scrollToBottom()
        core.paste(pane: pane, text)
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        action == #selector(paste(_:)) ? UIPasteboard.general.hasStrings : false
    }

    // MARK: Hardware keyboard

    private static let specialKeys: [UIKeyboardHIDUsage: Int] = [
        .keyboardUpArrow: WT_KEY_UP, .keyboardDownArrow: WT_KEY_DOWN,
        .keyboardLeftArrow: WT_KEY_LEFT, .keyboardRightArrow: WT_KEY_RIGHT,
        .keyboardEscape: WT_KEY_ESCAPE, .keyboardTab: WT_KEY_TAB,
        .keyboardHome: WT_KEY_HOME, .keyboardEnd: WT_KEY_END,
        .keyboardPageUp: WT_KEY_PAGE_UP, .keyboardPageDown: WT_KEY_PAGE_DOWN,
        .keyboardF1: WT_KEY_F1, .keyboardF2: WT_KEY_F1 + 1, .keyboardF3: WT_KEY_F1 + 2,
        .keyboardF4: WT_KEY_F1 + 3, .keyboardF5: WT_KEY_F1 + 4, .keyboardF6: WT_KEY_F1 + 5,
        .keyboardF7: WT_KEY_F1 + 6, .keyboardF8: WT_KEY_F1 + 7, .keyboardF9: WT_KEY_F1 + 8,
        .keyboardF10: WT_KEY_F1 + 9, .keyboardF11: WT_KEY_F1 + 10, .keyboardF12: WT_KEY_F12,
    ]

    private static func mods(_ flags: UIKeyModifierFlags) -> UInt32 {
        var m = 0
        if flags.contains(.shift) { m |= WT_MOD_SHIFT }
        if flags.contains(.alternate) { m |= WT_MOD_ALT }
        if flags.contains(.control) { m |= WT_MOD_CTRL }
        if flags.contains(.command) { m |= WT_MOD_SUPER }
        return UInt32(m)
    }

    /// Plain characters fall through to insertText; Cmd shortcuts (paste) to UIKit.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var rest = Set<UIPress>()
        for press in presses {
            guard let key = press.key, !key.modifierFlags.contains(.command) else {
                rest.insert(press)
                continue
            }
            let mods = Self.mods(key.modifierFlags)
            if let code = Self.specialKeys[key.keyCode] {
                send(key: code, mods: mods)
            } else if key.modifierFlags.contains(.control) || key.modifierFlags.contains(.alternate),
                key.charactersIgnoringModifiers.unicodeScalars.count == 1,
                let c = key.charactersIgnoringModifiers.unicodeScalars.first
            {
                send(key: WT_KEY_CHAR, codepoint: c.value, mods: mods)
            } else {
                rest.insert(press)
            }
        }
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }
}

struct TerminalRepresentable: UIViewRepresentable {
    let core: Core
    let pane: UInt64

    func makeUIView(context: Context) -> TerminalView { TerminalView(core: core, pane: pane) }
    func updateUIView(_ view: TerminalView, context: Context) {}
}
