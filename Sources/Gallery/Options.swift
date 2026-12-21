import Commands

struct GalleryOptions {
    var board: String?
    var renderDirectory: String?
    var probeDirectory: String?

    private static let boardOption = Option<String>(
        "board",
        valueName: "name",
        help: "Open the window on the named board."
    )
    private static let renderOption = Option<String>(
        "render",
        valueName: "dir",
        help: "Write one PNG per board to this directory."
    )
    private static let probeOption = Option<String>(
        "probe",
        valueName: "dir",
        help: "Write one JSON file of region measurements per board to this directory."
    )

    static let command = Command(
        "Gallery",
        summary: "Show interface components in every state, dark and light side by side.",
        parameters: [boardOption, renderOption, probeOption]
    )

    /// Returns nil when help was requested.
    static func parse(_ arguments: [String]) throws(CommandError) -> GalleryOptions? {
        let parsed = try command.parse(arguments)
        if parsed.helpRequested { return nil }
        return GalleryOptions(
            board: parsed[boardOption],
            renderDirectory: parsed[renderOption],
            probeDirectory: parsed[probeOption]
        )
    }
}
