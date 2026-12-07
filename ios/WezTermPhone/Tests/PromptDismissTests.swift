import XCTest
@testable import WezTermPhone

@MainActor
final class PromptDismissTests: XCTestCase {
    private var replies: [(UInt64, String?)] = []

    private func makeCore() -> Core {
        let core = Core(settings: Settings())
        core.replyToPrompt = { [unowned self] id, text in replies.append((id, text)) }
        core.handle(.prompt(id: 9, text: "Password:", echo: false))
        return core
    }

    func testDismissingPendingPromptCancelsOnce() {
        let core = makeCore()
        let binding = core.promptBinding
        binding.wrappedValue = nil
        binding.wrappedValue = nil
        XCTAssertNil(core.prompt)
        XCTAssertEqual(replies.count, 1)
        XCTAssertEqual(replies.first?.0, 9)
        XCTAssertNil(replies.first?.1)
    }

    func testDismissAfterAnswerDoesNotCancel() {
        let core = makeCore()
        core.answer("secret")
        core.promptBinding.wrappedValue = nil
        XCTAssertEqual(replies.count, 1)
        XCTAssertEqual(replies.first?.1, "secret")
    }
}
