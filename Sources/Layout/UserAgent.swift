/// The default styles of HTML elements, from the files in `Styles`. Author declarations can override them.
///
/// Between rules of equal specificity the later file wins. Dialogs come first so that `[hidden]` also hides
/// an open popover.
let userAgentCSS = [
    PackageResources.dialogs_css,
    PackageResources.document_css,
    PackageResources.lists_css,
    PackageResources.text_css,
    PackageResources.tables_css,
    PackageResources.forms_css,
].map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n")

/// The default styles while scripts are enabled.
let scriptingUserAgentCSS =
    userAgentCSS + "\n" + String(decoding: PackageResources.noscript_css, as: UTF8.self)
