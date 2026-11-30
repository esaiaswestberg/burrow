import Testing
@testable import BurrowCore

/// Prompt strings are copied from OpenSSH 10.3 output.
@Suite struct SSHPromptTests {
    @Test func unknownHostKey() {
        let text = """
            The authenticity of host '[127.0.0.1]:22999 ([127.0.0.1]:22999)' can't be established.
            ED25519 key fingerprint is: SHA256:iPdf2bLl0uNqXaXHDPUTOxJYvMOQP+Fuu62Qgf52TsM
            This key is not known by any other names.
            Are you sure you want to continue connecting (yes/no/[fingerprint])? \

            """
        #expect(SSHPrompt.classify(text, promptType: nil) == .hostKey(.init(
            host: "[127.0.0.1]:22999", keyType: "ED25519",
            fingerprint: "SHA256:iPdf2bLl0uNqXaXHDPUTOxJYvMOQP+Fuu62Qgf52TsM")))
    }

    @Test func olderHostKeyWordingWithoutColon() {
        let text = """
            The authenticity of host 'db.example.com (10.0.0.5)' can't be established.
            ECDSA key fingerprint is SHA256:abc123.
            Are you sure you want to continue connecting (yes/no/[fingerprint])?
            """
        guard case .hostKey(let question) = SSHPrompt.classify(text, promptType: nil) else {
            Issue.record("not recognized as a host key prompt")
            return
        }
        #expect(question.host == "db.example.com")
        #expect(question.keyType == "ECDSA")
        #expect(question.fingerprint == "SHA256:abc123.")
    }

    @Test(arguments: [
        ("Enter passphrase for key '/Users/me/.ssh/id_ed25519': ", "/Users/me/.ssh/id_ed25519"),
        // ssh cuts long paths short, without the closing quote.
        ("Enter passphrase for key '/private/tmp/claude-501/very/long/path-': ", "/private/tmp/claude-501/very/long/path-"),
    ])
    func passphrase(text: String, path: String) {
        #expect(SSHPrompt.classify(text, promptType: nil) == .passphrase(keyPath: path))
    }

    @Test(arguments: [
        ("deploy@10.0.4.12's password: ", "deploy@10.0.4.12"),
        ("(deploy@db.internal) Password: ", "deploy@db.internal"),
    ])
    func password(text: String, account: String) {
        #expect(SSHPrompt.classify(text, promptType: nil) == .password(account: account))
    }

    @Test func otherQuestionsAreKeyboardInteractive() {
        #expect(SSHPrompt.classify("Verification code: ", promptType: nil) == .keyboardInteractive("Verification code:"))
        #expect(SSHPrompt.classify("Duo two-factor login\n\nPasscode or option (1-3): ", promptType: nil)
            == .keyboardInteractive("Duo two-factor login\n\nPasscode or option (1-3):"))
    }

    @Test func promptTypeWins() {
        #expect(SSHPrompt.classify("Allow use of key id_ed25519?", promptType: "confirm") == .confirm("Allow use of key id_ed25519?"))
        #expect(SSHPrompt.classify("Touch your security key", promptType: "none") == .message("Touch your security key"))
    }

    @Test func onlyPasswordsAndPassphrasesCanBeSaved() {
        #expect(SSHPrompt.password(account: nil).secretKind == .password)
        #expect(SSHPrompt.passphrase(keyPath: nil).secretKind == .passphrase)
        #expect(SSHPrompt.keyboardInteractive("Code:").secretKind == nil)
        #expect(SSHPrompt.confirm("?").secretKind == nil)
    }
}
