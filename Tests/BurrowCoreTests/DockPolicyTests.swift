import Testing
@testable import BurrowCore

@Suite struct DockPolicyTests {
    @Test func hiddenWhenNoWindowsVisible() {
        #expect(DockPolicy.policy(visibleWindowCount: 0) == .accessory)
    }

    @Test(arguments: [1, 2, 5])
    func shownWhileAnyWindowVisible(count: Int) {
        #expect(DockPolicy.policy(visibleWindowCount: count) == .regular)
    }

    @Test func negativeCountIsTreatedAsNoWindows() {
        #expect(DockPolicy.policy(visibleWindowCount: -1) == .accessory)
    }
}
