import AppKit
import BurrowCore

/// Shows ssh's questions (password, passphrase, 2FA code, unknown host key)
/// as small panels, one at a time, and hands the answers back.
@MainActor
final class PromptWindowController: NSObject, PromptPresenter, NSWindowDelegate {
    private struct Pending {
        var request: PromptRequest
        var continuation: CheckedContinuation<PromptReply, Never>
    }

    private var queue: [Pending] = []
    private var current: (pending: Pending, panel: NSPanel, field: NSTextField?, save: NSButton?)?

    func present(_ request: PromptRequest) async -> PromptReply {
        await withCheckedContinuation { continuation in
            queue.append(Pending(request: request, continuation: continuation))
            showNext()
        }
    }

    private func showNext() {
        guard current == nil, !queue.isEmpty else { return }
        let pending = queue.removeFirst()
        let content = Content(pending.request)

        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 200),
                            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = content.windowTitle
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.level = .floating

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)

        let header = NSStackView()
        header.orientation = .horizontal
        header.spacing = 12
        header.alignment = .top
        let icon = NSImageView(image: NSImage(systemSymbolName: content.symbol, accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 28, weight: .regular)
        icon.contentTintColor = content.tint
        header.addArrangedSubview(icon)

        let text = NSStackView()
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 6
        let title = NSTextField(wrappingLabelWithString: content.title)
        title.font = .boldSystemFont(ofSize: NSFont.systemFontSize + 1)
        text.addArrangedSubview(title)
        for paragraph in content.paragraphs {
            let label = NSTextField(wrappingLabelWithString: paragraph)
            label.preferredMaxLayoutWidth = 340
            text.addArrangedSubview(label)
        }
        if let fingerprint = content.fingerprint {
            let label = NSTextField(wrappingLabelWithString: fingerprint)
            label.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            label.isSelectable = true
            label.preferredMaxLayoutWidth = 340
            text.addArrangedSubview(label)
        }
        if let footnote = content.footnote {
            let label = NSTextField(wrappingLabelWithString: footnote)
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            label.textColor = .secondaryLabelColor
            label.preferredMaxLayoutWidth = 340
            text.addArrangedSubview(label)
        }
        header.addArrangedSubview(text)
        stack.addArrangedSubview(header)

        var field: NSTextField?
        if content.needsText {
            let input: NSTextField = content.secure ? NSSecureTextField() : NSTextField()
            input.placeholderString = content.placeholder
            input.widthAnchor.constraint(equalToConstant: 340).isActive = true
            input.target = self
            input.action = #selector(submit)
            field = input
            stack.addArrangedSubview(indented(input))
        }

        var save: NSButton?
        if pending.request.canSave {
            let checkbox = NSButton(checkboxWithTitle: "Save in Keychain", target: nil, action: nil)
            checkbox.state = .on
            save = checkbox
            stack.addArrangedSubview(indented(checkbox))
        }

        let buttons = NSStackView()
        buttons.orientation = .horizontal
        buttons.spacing = 8
        let cancel = NSButton(title: content.cancelTitle, target: self, action: #selector(cancel))
        cancel.keyEquivalent = "\u{1b}"
        let confirm = NSButton(title: content.confirmTitle, target: self, action: #selector(submit))
        confirm.keyEquivalent = "\r"
        buttons.addArrangedSubview(NSView())
        buttons.addArrangedSubview(cancel)
        buttons.addArrangedSubview(confirm)
        stack.addArrangedSubview(buttons)
        buttons.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true

        panel.contentView = stack
        panel.setContentSize(stack.fittingSize)
        panel.center()

        current = (pending, panel, field, save)
        WindowPresence.shared.opened(panel)
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
        if let field { panel.makeFirstResponder(field) }
    }

    /// Lines a control up with the text column (icon width + spacing).
    private func indented(_ view: NSView) -> NSView {
        let row = NSStackView(views: [view])
        row.edgeInsets = NSEdgeInsets(top: 0, left: 46, bottom: 0, right: 0)
        return row
    }

    @objc private func submit() {
        guard let current else { return }
        let answer: String
        switch current.pending.request.prompt {
        case .hostKey, .confirm: answer = "yes"
        default: answer = current.field?.stringValue ?? ""
        }
        finish(PromptReply(answer: answer, save: current.save?.state == .on))
    }

    @objc private func cancel() {
        finish(.cancel)
    }

    /// The close button counts as cancel.
    func windowWillClose(_ notification: Notification) {
        guard let current, current.panel === notification.object as? NSPanel else { return }
        WindowPresence.shared.closed(current.panel)
        let pending = current.pending
        self.current = nil
        pending.continuation.resume(returning: .cancel)
        showNext()
    }

    private func finish(_ reply: PromptReply) {
        guard let current else { return }
        self.current = nil
        current.panel.delegate = nil
        current.panel.close()
        WindowPresence.shared.closed(current.panel)
        current.pending.continuation.resume(returning: reply)
        showNext()
    }
}

/// The words and controls for one prompt.
private struct Content {
    var windowTitle: String
    var symbol: String
    var tint: NSColor = .controlAccentColor
    var title: String
    var paragraphs: [String] = []
    var fingerprint: String?
    var footnote: String?
    var needsText = true
    var secure = true
    var placeholder = ""
    var confirmTitle = "Continue"
    var cancelTitle = "Cancel"

    init(_ request: PromptRequest) {
        let name = request.machine.name
        let retry = request.isRetry ? "That didn't work. " : ""
        windowTitle = "Burrow: \(name)"
        switch request.prompt {
        case .password(let account):
            symbol = "key.fill"
            title = "Password for \(name)"
            paragraphs = ["\(retry)Enter the password for \(account ?? "this server") to connect."]
            placeholder = "Password"
        case .passphrase(let keyPath):
            symbol = "key.horizontal.fill"
            title = "Unlock your SSH key"
            // ssh cuts long paths short, so prefer the key file from the config.
            var configured: String?
            if case .manual(let host) = request.machine.source { configured = host.identityFile }
            let key = (configured ?? keyPath).map { "\"\(($0 as NSString).abbreviatingWithTildeInPath)\"" } ?? "your SSH key"
            paragraphs = ["\(retry)Enter the passphrase for \(key) to connect to \(name)."]
            placeholder = "Passphrase"
        case .hostKey(let question):
            symbol = "exclamationmark.shield.fill"
            tint = .systemOrange
            title = "Trust \(question.host)?"
            paragraphs = [
                "This is the first connection to \(question.host) (\(name)), so its identity can't be confirmed yet. "
                    + "Compare this fingerprint with one from the server's administrator:",
            ]
            fingerprint = "\(question.keyType)  \(question.fingerprint)"
            let knownHosts = request.machine.options.first { $0.key.lowercased() == "userknownhostsfile" }?.value
            footnote = knownHosts.map { "Trusting it adds the key to \(($0 as NSString).abbreviatingWithTildeInPath)." }
                ?? "Trusting it adds the key to your known_hosts file, which Terminal's ssh uses too."
            needsText = false
            confirmTitle = "Trust and Connect"
            cancelTitle = "Don't Trust"
        case .confirm(let text):
            symbol = "questionmark.circle.fill"
            title = "\(name) asks"
            paragraphs = [text]
            needsText = false
            confirmTitle = "Yes"
            cancelTitle = "No"
        case .message(let text):
            symbol = "info.circle.fill"
            title = name
            paragraphs = [text]
            needsText = false
            confirmTitle = "OK"
        case .keyboardInteractive(let text):
            symbol = "lock.shield.fill"
            title = "\(name) asks"
            paragraphs = [retry.isEmpty ? text : "\(retry)\(text)"]
            // Codes are easier to type when visible; anything password-like stays hidden.
            let lower = text.lowercased()
            secure = lower.contains("password") || lower.contains("pin") || lower.contains("passphrase")
            placeholder = secure ? "" : "Code"
        }
    }
}
