import Foundation

/// Wire format between the `burrow-askpass` helper (run by ssh) and the app.
/// One JSON object per line over a Unix socket: the helper sends a request,
/// the app answers with a response, and the connection closes.
public enum AskpassMessage {
    /// Environment variables Burrow sets on every ssh it starts.
    public static let socketEnvironmentKey = "BURROW_ASKPASS_SOCKET"
    public static let tokenEnvironmentKey = "BURROW_ASKPASS_TOKEN"

    public struct Request: Codable, Sendable, Equatable {
        /// Identifies which ssh connection is asking (one token per master).
        public var token: String
        /// ssh's prompt text, passed as argv[1].
        public var prompt: String
        /// `SSH_ASKPASS_PROMPT`: unset for questions, "confirm" for yes/no,
        /// "none" for messages that need no answer.
        public var promptType: String?

        public init(token: String, prompt: String, promptType: String?) {
            self.token = token
            self.prompt = prompt
            self.promptType = promptType
        }
    }

    public struct Response: Codable, Sendable, Equatable {
        /// Printed to ssh on stdout. nil means the user cancelled.
        public var answer: String?

        public init(answer: String?) {
            self.answer = answer
        }
    }
}
