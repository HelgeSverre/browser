import AppKit
import UniformTypeIdentifiers
import Web

/// The context menu of a video or audio element of a page, described as an `NSMenu` for `KitMenu`.
///
/// The menu is built from the state the document reported when the page let the menu open, and it
/// leaves out what does not apply. Its commands go back to the document, which finds the element
/// again by identity and runs the same media operation as script would.
@MainActor
final class MediaMenu: NSObject {
    /// What the commands use outside the document.
    @MainActor
    struct Hooks {
        /// Where the copy commands write.
        var pasteboard: @MainActor () -> NSPasteboard = { .general }
        /// Saves the resource at an address as a file, through the tab's downloads.
        var save: @MainActor (URL, URL) -> Void = { _, _ in }
        /// The folder a save panel opens in.
        var saveFolder: @MainActor () -> URL? = { nil }
        /// Asks where to save a file, with a suggested name and a folder to start in, and answers
        /// nil when the user declines.
        var chooseFile: @MainActor (String, URL?, NSWindow?, @escaping @MainActor (URL?) -> Void) -> Void =
            Hooks.askForFile

        private static func askForFile(
            named name: String,
            in folder: URL?,
            window: NSWindow?,
            answer: @escaping @MainActor (URL?) -> Void
        ) {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = name
            panel.directoryURL = folder
            panel.canCreateDirectories = true
            let finish: @MainActor (NSApplication.ModalResponse) -> Void = {
                answer($0 == .OK ? panel.url : nil)
            }
            if let window {
                panel.beginSheetModal(for: window) { response in MainActor.assumeIsolated { finish(response) }
                }
            } else {
                panel.begin { response in MainActor.assumeIsolated { finish(response) } }
            }
        }
    }

    /// A command the document or the tab carries out.
    enum Command {
        case media(MediaCommand)
        case fullscreen
        case open(URL)
    }

    /// What a menu item does.
    private enum Choice {
        case send(Command)
        case save(URL)
        case copyAddress(URL)
        case frame(FrameUse)
    }

    private enum FrameUse {
        case copy, save
    }

    static let speeds: [(title: String, rate: Double)] = [
        ("0.5×", 0.5), ("0.75×", 0.75), ("Normal", 1), ("1.25×", 1.25), ("1.5×", 1.5), ("2×", 2),
    ]

    let target: ContextMenuTarget.MediaTarget
    private let hooks: Hooks
    private let send: (Command) -> Void
    /// What the picture asked from the document is for.
    private var frameUse: FrameUse?
    /// The window a save sheet attaches to.
    weak var window: NSWindow?

    init(_ target: ContextMenuTarget.MediaTarget, hooks: Hooks, send: @escaping (Command) -> Void) {
        self.target = target
        self.hooks = hooks
        self.send = send
    }

    var name: KitMenu.Name { target.element == .video ? .video : .audio }

    /// The items in their groups, with a separator between the groups that have any.
    func menu() -> NSMenu {
        let isVideo = target.element == .video
        let noun = isVideo ? "video" : "audio"
        var playback = [
            item(target.paused ? "Play" : "Pause", "play", .send(.media(.togglePlayback)), key: " "),
            item(target.muted ? "Unmute" : "Mute", "mute", .send(.media(.toggleMute)), key: "m"),
            item("Loop", "loop", .send(.media(.toggleLoop)), isOn: target.loop),
            item("Show controls", "controls", .send(.media(.toggleControls)), isOn: target.controls),
        ]
        if let rate = target.playbackRate { playback.append(speedItem(current: rate)) }

        var presentation: [NSMenuItem] = []
        if isVideo, target.isInPictureInPicture {
            presentation.append(
                item(
                    "Exit picture in picture",
                    "picture-in-picture",
                    .send(.media(.setPictureInPicture(false)))
                )
            )
        } else if isVideo, target.canEnterPictureInPicture {
            presentation.append(
                item("Picture in picture", "picture-in-picture", .send(.media(.setPictureInPicture(true))))
            )
        }
        if isVideo, target.canEnterFullscreen || target.isFullscreen {
            let title = target.isFullscreen ? "Exit full screen" : "Enter full screen"
            presentation.append(item(title, "fullscreen", .send(.fullscreen), key: "f"))
        }

        var source: [NSMenuItem] = []
        if target.canFetchSource, let url = target.source {
            source.append(item("Open \(noun) in new tab", "open", .send(.open(url))))
            if url.hasScheme(.http, .https) || url.isFileURL {
                source.append(item("Save \(noun) as…", "save", .save(url)))
            }
            source.append(item("Copy \(noun) address", "copy-address", .copyAddress(url)))
        }

        var frame: [NSMenuItem] = []
        if isVideo, target.hasFrame {
            frame = [
                item("Copy video frame", "copy-frame", .frame(.copy)),
                item("Save video frame as…", "save-frame", .frame(.save)),
            ]
        }

        let menu = NSMenu(title: name.label)
        for group in [playback, presentation, source, frame] where !group.isEmpty {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            for item in group { menu.addItem(item) }
        }
        return menu
    }

    private func speedItem(current: Double) -> NSMenuItem {
        let parent = NSMenuItem(title: "Playback speed", action: nil, keyEquivalent: "")
        parent.setAccessibilityIdentifier("speed")
        parent.subtitle = Self.speeds.first { $0.rate == current }?.title ?? Self.factor(current) + "×"
        let submenu = NSMenu(title: parent.title)
        for speed in Self.speeds {
            submenu.addItem(
                item(
                    speed.title,
                    Self.factor(speed.rate),
                    .send(.media(.setPlaybackRate(speed.rate))),
                    isOn: speed.rate == current
                )
            )
        }
        parent.submenu = submenu
        return parent
    }

    /// A rate in digits, such as "1.25".
    private static func factor(_ rate: Double) -> String {
        rate.formatted(.number.precision(.fractionLength(0...2)).locale(Locale(identifier: "en_US_POSIX")))
    }

    /// An item of the menu. `key` is the key that does the same on the focused element; the menu
    /// only shows it.
    private func item(
        _ title: String,
        _ identifier: String,
        _ choice: Choice,
        key: String = "",
        isOn: Bool = false
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(choose(_:)), keyEquivalent: key)
        item.keyEquivalentModifierMask = []
        item.target = self
        item.representedObject = choice
        item.state = isOn ? .on : .off
        item.setAccessibilityIdentifier(identifier)
        return item
    }

    @objc private func choose(_ sender: NSMenuItem) {
        guard let choice = sender.representedObject as? Choice else { return }
        switch choice {
        case .send(let command):
            send(command)
        case .save(let url):
            let save = hooks.save
            hooks.chooseFile(sourceFilename, hooks.saveFolder(), window) { file in
                if let file { save(url, file) }
            }
        case .copyAddress(let url):
            let pasteboard = hooks.pasteboard()
            pasteboard.clearContents()
            pasteboard.setString(url.absoluteString, forType: .string)
        case .frame(let use):
            frameUse = use
            send(.media(.captureFrame))
        }
    }

    /// The document answered a request for the picture the video shows, with a PNG, or with nil
    /// when the video has none any more.
    func finishFrame(_ png: Data?) {
        guard let use = frameUse else { return }
        frameUse = nil
        guard let png else { return }
        switch use {
        case .copy:
            let pasteboard = hooks.pasteboard()
            pasteboard.clearContents()
            pasteboard.setData(png, forType: .png)
        case .save:
            hooks.chooseFile(frameFilename, hooks.saveFolder(), window) { url in
                guard let url else { return }
                do {
                    try png.write(to: url, options: .atomic)
                } catch {
                    NSApplication.shared.presentError(error)
                }
            }
        }
    }

    /// The name of the source file, or the kind of element for a source that names no file.
    private var sourceFilename: String {
        let name = target.source?.lastPathComponent ?? ""
        return name.isEmpty || name == "/" ? (target.element == .video ? "Video" : "Audio") : name
    }

    /// The name of the source file without its extension, or "Video frame" for a source that
    /// names no file.
    private var frameFilename: String {
        var name = ""
        if let source = target.source, source.hasScheme(.http, .https, .file) {
            name = source.deletingPathExtension().lastPathComponent
        }
        return (name.isEmpty || name == "/" ? "Video frame" : name) + ".png"
    }
}
