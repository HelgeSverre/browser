import AppKit
import Commands
import Interface

// Shows every interface component in every state, dark and light side by side.
//
//   Gallery [--board <name>] opens a window, on the named board
//   Gallery --render <dir>  writes one PNG per board
//   Gallery --probe <dir>   writes one JSON file of region measurements per board

let options: GalleryOptions
do {
    guard let parsed = try GalleryOptions.parse(Array(CommandLine.arguments.dropFirst())) else {
        print(GalleryOptions.command.help)
        exit(0)
    }
    options = parsed
} catch {
    FileHandle.standardError.write(Data(error.diagnostic.utf8))
    exit(2)
}

func prepareDirectory(_ path: String) -> URL {
    let url = URL(fileURLWithPath: path, isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    } catch {
        FileHandle.standardError.write(
            Data("cannot create \(url.path): \(error.localizedDescription)\n".utf8)
        )
        exit(1)
    }
    return url
}

let renderDirectory = options.renderDirectory.map(prepareDirectory)
let probeDirectory = options.probeDirectory.map(prepareDirectory)
let application = NSApplication.shared

if renderDirectory != nil || probeDirectory != nil {
    var failures = 0
    for board in Board.all {
        guard let (bitmap, measurements) = BoardView(board).measure() else {
            FileHandle.standardError.write(Data("cannot render \(board.name)\n".utf8))
            exit(1)
        }
        do {
            if let renderDirectory, let png = bitmap.representation(using: .png, properties: [:]) {
                let file = renderDirectory.appending(path: board.name + ".png")
                try png.write(to: file)
                print(file.path)
            }
            if let probeDirectory {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let file = probeDirectory.appending(path: board.name + ".json")
                try encoder.encode(measurements).write(to: file)
                let off = measurements.filter { $0.delta > 2 }
                failures += off.count
                print("\(file.path): \(measurements.count) regions, \(off.count) off by more than 2")
                for measurement in off {
                    print(
                        "  \(measurement.name): expected \(measurement.expected), measured \(measurement.measured)"
                    )
                }
            }
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
    exit(failures == 0 ? 0 : 1)
}

@MainActor
final class GalleryWindow: NSObject, NSApplicationDelegate {
    private let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 2 * Board.halfWidth, height: 800),
        styleMask: [.titled, .closable, .miniaturizable, .resizable],
        backing: .buffered,
        defer: false
    )
    private let chrome = ThemeRoot()
    private let scroll = NSScrollView()
    private var board: Board
    private var accent = Hue.blue
    private var boardButtons: [Button] = []

    init(board: Board) {
        self.board = board
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let content = NSView(frame: window.contentLayoutRect)
        chrome.frame = NSRect(x: 0, y: content.bounds.height - 48, width: content.bounds.width, height: 48)
        chrome.autoresizingMask = [.width, .minYMargin]
        scroll.frame = NSRect(x: 0, y: 0, width: content.bounds.width, height: content.bounds.height - 48)
        scroll.autoresizingMask = [.width, .height]
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        content.addSubview(scroll)
        content.addSubview(chrome)

        var x: CGFloat = 16
        func add(_ view: NSView, gap: CGFloat) {
            let size = view.fittingSize
            view.frame = NSRect(
                x: x,
                y: ((48 - size.height) / 2).rounded(),
                width: size.width,
                height: size.height
            )
            chrome.addSubview(view)
            x += size.width + gap
        }
        for board in Board.all {
            let button = Button(board.name.capitalized, kind: .quiet, size: .medium)
            button.onPress = { [weak self] in self?.show(board) }
            boardButtons.append(button)
            add(button, gap: 6)
        }
        x += 18
        for hue in Hue.allCases {
            let pill = Pill("\(hue)".capitalized, hue: hue, variant: .solid)
            pill.onPress = { [weak self] in
                self?.accent = hue
                (self?.scroll.documentView as? BoardView)?.accent = hue
                self?.chrome.accent = hue
            }
            add(pill, gap: 6)
        }

        window.title = "Interface gallery"
        window.contentView = content
        window.center()
        show(board)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func show(_ board: Board) {
        self.board = board
        for (button, candidate) in zip(boardButtons, Board.all) {
            button.kind = candidate.name == board.name ? .secondary : .quiet
        }
        scroll.documentView = BoardView(board, accent: accent)
        scroll.documentView?.scroll(.zero)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

let initialBoard = Board.all.first { $0.name == options.board } ?? Board.all[0]
let delegate = GalleryWindow(board: initialBoard)
application.setActivationPolicy(.regular)
application.delegate = delegate
application.run()
