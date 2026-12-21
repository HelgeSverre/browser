extension Command {
    /// Install as _<name> in a directory on zsh's fpath before running compinit.
    public var zshCompletion: String {
        let header = "#compdef " + name.prefix { $0.isLetter || $0.isNumber || "-_.".contains($0) }
        let locals = "local context state state_descr line\ntypeset -A opt_args"
        return [String(header), locals, completionBody].joined(separator: "\n") + "\n"
    }

    private var completionBody: String {
        var specs = options.flatMap { option in
            option.spellings.map { spelling in
                let label = "[\(field(option.help))]"
                let once = "(\(option.spellings.joined(separator: " ")))"
                switch option.kind {
                case .option(let valueName, let repeatable, let implicitValue):
                    let join = spelling.hasPrefix("--") ? (implicitValue == nil ? "=" : "=-") : "+"
                    return "\(repeatable ? "*" : once)\(spelling)\(join)\(label):\(field(valueName)):"
                case .values(let names):
                    return once + spelling + label + names.map { ":\(field($0)):_files" }.joined()
                default:
                    return spelling + label
                }
            }
        }
        var flags = "-s -S"
        for (index, parameter) in positionals.enumerated() {
            var slot = String(index + 1)
            if case .remaining(let passthrough) = parameter.kind {
                slot = "*"
                if passthrough { flags += " -A '-*'" }
            }
            specs.append("\(slot):\(field(parameter.name)):_files")
        }
        if !subcommands.isEmpty {
            specs.append("1:command:(\(subcommands.map(\.name).joined(separator: " ")))")
            specs.append("*::argument:->subcommand")
        }
        let arguments = specs.map(quote).joined(separator: " \\\n  ")
        var body = "_arguments \(flags) \\\n  \(arguments)"
        if !subcommands.isEmpty {
            body += " && return\n[[ $state == subcommand ]] || return 1\ncase $line[1] in"
            for child in subcommands {
                let lines = child.completionBody.split(separator: "\n").map { "    " + $0 }
                body += "\n  \(quote(child.name)))\n" + lines.joined(separator: "\n") + "\n    ;;"
            }
            body += "\nesac"
        }
        return body
    }

    // The shell reads quotes first. _arguments then interprets brackets and colons.
    private func quote(_ text: String) -> String {
        "'" + text.split(separator: "'", omittingEmptySubsequences: false).joined(separator: "'\\''") + "'"
    }

    private func field(_ text: String) -> String {
        text.reduce(into: "") { result, character in
            if "[]:\\".contains(character) { result.append("\\") }
            result.append(character)
        }
    }
}
