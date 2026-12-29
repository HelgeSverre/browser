import AppKit
import Networking

/// A server asked who the user is.
struct IdentityRequest: Equatable, Sendable {
    let url: URL
    /// The server's words, which may be empty.
    let message: String
}

/// What the user has to answer before a page can load.
enum ServerQuestion: Equatable, Sendable {
    case changedCertificate(ServerCertificateChanged)
    case exposedIdentity(IdentityWouldBeExposed)
    case identity(IdentityRequest)
    case login(LoginRequired)
    case verifyServer(FileServerTrustRequired, retry: URL, download: Bool)
    case blocked(ContentBlocked)
}

struct LoginChoice: Equatable, Sendable {
    let login: ServerLogin
    let isSaved: Bool
}

struct IdentityChoice: Equatable, Sendable {
    enum Identity: Equatable, Sendable {
        case existing(ClientIdentity.ID)
        case new(name: String)
    }

    let identity: Identity
    let onWholeServer: Bool
}

/// The sheets for questions about servers. Each calls back once, and canceling changes nothing.
@MainActor
struct ServerPrompts {
    typealias Answer<Value> = @MainActor (Value) -> Void

    var trust: (ServerCertificateChanged, NSWindow, @escaping Answer<Bool>) -> Void = {
        change,
        window,
        answer in
        ServerPrompts.confirm(
            "The identity of “\(change.host)” has changed",
            """
            Its certificate is not the one from your earlier visits, which was valid until \
            \(change.expected.expires.formatted(date: .abbreviated, time: .omitted)). The owner may have \
            replaced it, or someone may be intercepting the connection. Nothing was sent.
            """,
            action: "Trust New Certificate",
            in: window,
            answer: answer
        )
    }

    var verifyServer: (FileServerTrustRequired, NSWindow, @escaping Answer<Bool>) -> Void = {
        request,
        window,
        answer in
        let previous = request.expected.map { "Previous SHA-256\n\($0)\n\n" } ?? ""
        ServerPrompts.confirm(
            request.localizedDescription,
            """
            \(previous)Presented SHA-256
            \(request.presented)

            Check the fingerprint with the server administrator before trusting it. No password was sent.
            """,
            action: "Trust Server",
            in: window,
            answer: answer
        )
    }

    var expose: (IdentityWouldBeExposed, NSWindow, @escaping Answer<Bool>) -> Void = {
        exposure,
        window,
        answer in
        ServerPrompts.confirm(
            "“\(exposure.host)” cannot keep your identity private",
            """
            The server did not accept the current version of encryption. With the older one, anyone on the \
            network can see which identity you use. Nothing was sent.
            """,
            action: "Send Identity Anyway",
            in: window,
            answer: answer
        )
    }

    /// Names the list whose rule stopped a page. True to open the page anyway.
    var continueToBlocked: (ContentBlocked, String, NSWindow, @escaping Answer<Bool>) -> Void = {
        blocked,
        list,
        window,
        answer in
        ServerPrompts.confirm(
            "The adblocker stopped “\(blocked.url.host(percentEncoded: false) ?? "")”",
            """
            A rule in \(list) matches this page:

            \(blocked.rule.text)

            If you continue, nothing is blocked on this site until you quit Browser.
            """,
            action: "Continue to Site",
            in: window,
            answer: answer
        )
    }

    /// The identities come with the request, the one used before first.
    var identify: (IdentityRequest, [ClientIdentity], NSWindow, @escaping Answer<IdentityChoice?>) -> Void = {
        request,
        identities,
        window,
        answer in
        let host = request.url.host(percentEncoded: false) ?? ""
        let form = IdentityForm(identities)
        let alert = NSAlert()
        alert.messageText = "“\(host)” asks who you are"
        alert.informativeText =
            (request.message.isEmpty ? "" : "The server says: “\(request.message)”\n\n")
            + "An identity lets the server recognize you on later visits. It sees the name you choose."
        alert.accessoryView = form
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { answer($0 == .alertFirstButtonReturn ? form.choice : nil) }
    }

    var logIn: (LoginRequired, NSWindow, @escaping Answer<LoginChoice?>) -> Void = {
        request,
        window,
        answer in
        let form = LoginForm(user: request.user)
        let alert = NSAlert()
        alert.messageText = "Log in to “\(request.host)”"
        alert.informativeText = request.message.map { "The server says: “\($0)”" } ?? ""
        alert.accessoryView = form
        alert.addButton(withTitle: "Log In")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = form.firstField
        alert.beginSheetModal(for: window) { answer($0 == .alertFirstButtonReturn ? form.choice : nil) }
    }

    /// True to stop using the identity at this address.
    var stopUsing: (ClientIdentity, URL, NSWindow, @escaping Answer<Bool>) -> Void = {
        identity,
        url,
        window,
        answer in
        ServerPrompts.confirm(
            "“\(url.host(percentEncoded: false) ?? "")” knows you as “\(identity.name)”",
            "If you stop using this identity here, it stays in Settings and you can choose it again.",
            action: "Stop Using Here",
            in: window,
            answer: answer
        )
    }

    private static func confirm(
        _ title: String,
        _ detail: String,
        action: String,
        in window: NSWindow,
        answer: @escaping Answer<Bool>
    ) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: action).hasDestructiveAction = true
        alert.beginSheetModal(for: window) { answer($0 == .alertSecondButtonReturn) }
    }
}

/// Asks for a user name and password, and whether to save them.
@MainActor
final class LoginForm: NSStackView {
    private let user = NSTextField()
    private let password = NSSecureTextField()
    private let save = NSButton(checkboxWithTitle: "Save password", target: nil, action: nil)

    init(user name: String?) {
        super.init(frame: NSRect(x: 0, y: 0, width: 280, height: 104))
        user.stringValue = name ?? ""
        user.placeholderString = "User name"
        user.setAccessibilityLabel("User name")
        password.placeholderString = "Password"
        password.setAccessibilityLabel("Password")
        user.nextKeyView = password
        let note = NSTextField(labelWithString: "Saved passwords use Keychain encryption.")
        note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        note.textColor = .secondaryLabelColor
        orientation = .vertical
        alignment = .leading
        for view in [user, password, save, note] { addArrangedSubview(view) }
        for field in [user, password] {
            field.widthAnchor.constraint(equalToConstant: 280).isActive = true
        }
    }

    required init?(coder: NSCoder) { nil }

    var firstField: NSView { user.stringValue.isEmpty ? user : password }

    var choice: LoginChoice {
        LoginChoice(
            login: ServerLogin(user: user.stringValue, password: password.stringValue),
            isSaved: save.state == .on
        )
    }
}

/// Chooses an identity or names a new one, and where it is used.
@MainActor
final class IdentityForm: NSStackView {
    private let identities: [ClientIdentity]
    private let chooser = NSPopUpButton()
    private let name = NSTextField()
    private let place = NSPopUpButton()

    init(_ identities: [ClientIdentity]) {
        self.identities = identities
        super.init(frame: NSRect(x: 0, y: 0, width: 280, height: 96))
        // Add to the menu itself: a pop-up button drops an earlier item with the same title.
        for title in identities.map(\.name) + ["New Identity"] {
            chooser.menu?.addItem(NSMenuItem(title: title, action: nil, keyEquivalent: ""))
        }
        chooser.selectItem(at: 0)
        chooser.target = self
        chooser.action = #selector(menuChanged)
        chooser.setAccessibilityLabel("Identity")
        name.placeholderString = "Name the server will see"
        name.setAccessibilityLabel("Name of the new identity")
        place.addItems(withTitles: ["Use on this page and those below it", "Use on the whole server"])
        place.setAccessibilityLabel("Where to use the identity")
        orientation = .vertical
        alignment = .leading
        for view in [chooser, name, place] {
            addArrangedSubview(view)
            view.widthAnchor.constraint(equalToConstant: 280).isActive = true
        }
        menuChanged()
    }

    required init?(coder: NSCoder) { nil }

    private var selected: ClientIdentity? {
        identities.indices.contains(chooser.indexOfSelectedItem)
            ? identities[chooser.indexOfSelectedItem] : nil
    }

    @objc private func menuChanged() { name.isEnabled = selected == nil }

    var choice: IdentityChoice {
        let typed = name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return IdentityChoice(
            identity: selected.map { .existing($0.id) } ?? .new(name: typed.isEmpty ? "Anonymous" : typed),
            onWholeServer: place.indexOfSelectedItem == 1
        )
    }
}
