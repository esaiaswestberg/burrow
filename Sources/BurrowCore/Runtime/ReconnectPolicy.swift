/// When and whether Burrow reconnects a machine on its own.
public enum ReconnectPolicy {
    /// Wait before reconnect attempt `attempt` (1-based): right away, then
    /// 1, 2, 4, 8… seconds up to `maxSeconds`, with ±20% jitter so many
    /// machines don't retry in lockstep.
    public static func delay(forAttempt attempt: Int, maxSeconds: Int, jitter: Bool = true) -> Duration {
        guard attempt > 1 else { return .zero }
        let exponent = min(attempt - 2, 30)
        let base = Double(min(maxSeconds, 1 << exponent))
        let factor = jitter ? Double.random(in: 0.8...1.2) : 1
        return .milliseconds(Int(min(Double(maxSeconds), base * factor) * 1000))
    }

    /// Failures that retrying won't fix without the user: they'd just ask for
    /// a login again in a loop, or repeat a refusal. Network trouble, timeouts
    /// and dropped connections are retried.
    public static func isRetryable(_ reason: String) -> Bool {
        let permanent = [
            "Login cancelled",
            "Host key not trusted",
            "Authentication failed",
            "Permission denied",
            "Host key verification failed",
            "host key changed",
            "Couldn't run ssh",
            "isn't a directory owned by you",
        ]
        return !permanent.contains { reason.localizedCaseInsensitiveContains($0) }
    }
}
