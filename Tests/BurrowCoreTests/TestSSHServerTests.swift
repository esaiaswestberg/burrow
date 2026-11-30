import Foundation
import Testing
@testable import BurrowCore

/// The test server itself: integration tests run in parallel, and a server
/// that silently ends up talking to another test's sshd causes baffling hangs.
@Suite(.enabled(if: TestSSHServer.isAvailable, "needs /usr/sbin/sshd"))
struct TestSSHServerTests {
    @Test func startFailsWhenAnotherServerHasThePort() throws {
        let first = try TestSSHServer()
        #expect(throws: (any Error).self) { try TestSSHServer(port: first.port) }
    }
}
