import Testing
@testable import BurrowCore

@Suite struct ReconnectPolicyTests {
    @Test func backoffDoublesUpToTheCap() {
        let delays = (1...10).map { ReconnectPolicy.delay(forAttempt: $0, maxSeconds: 60, jitter: false) }
        #expect(delays == [0, 1, 2, 4, 8, 16, 32, 60, 60, 60].map { Duration.seconds($0) })
    }

    @Test func smallCapIsRespected() {
        #expect(ReconnectPolicy.delay(forAttempt: 5, maxSeconds: 3, jitter: false) == .seconds(3))
        #expect(ReconnectPolicy.delay(forAttempt: 1000, maxSeconds: 60, jitter: false) == .seconds(60))
    }

    @Test func jitterStaysWithinTwentyPercentAndCap() {
        for _ in 0..<200 {
            let delay = ReconnectPolicy.delay(forAttempt: 4, maxSeconds: 60) // base 4s
            #expect(delay >= .milliseconds(3200) && delay <= .milliseconds(4800))
            #expect(ReconnectPolicy.delay(forAttempt: 20, maxSeconds: 60) <= .seconds(60))
        }
        #expect(ReconnectPolicy.delay(forAttempt: 1, maxSeconds: 60) == .zero)
    }

    @Test(arguments: [
        "Connection closed by 127.0.0.1 port 22",
        "ssh: connect to host 10.0.0.5 port 22: Connection refused",
        "ssh: connect to host db: Operation timed out",
        "ssh: Could not resolve hostname bastion: nodename nor servname provided, or not known",
        "Connection stopped responding",
        "Timed out connecting to box",
        "client_loop: send disconnect: Broken pipe",
    ])
    func networkTroubleIsRetried(reason: String) {
        #expect(ReconnectPolicy.isRetryable(reason))
    }

    @Test(arguments: [
        "Login cancelled",
        "Host key not trusted",
        "Authentication failed (deploy@db: Permission denied (publickey,password).)",
        "Host key verification failed. If the server's key changed on purpose, remove the old key with ssh-keygen -R <host>",
        "The host key changed since the last connection. This can mean an attack; …",
        "Couldn't run ssh: The file doesn't exist.",
    ])
    func loginProblemsAreNotRetried(reason: String) {
        #expect(!ReconnectPolicy.isRetryable(reason))
    }
}
