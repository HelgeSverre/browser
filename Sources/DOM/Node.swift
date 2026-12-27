/// The namespace associated with an element node.
public enum NodeNamespace: Hashable, Sendable {
    case html
    case svg
    case mathML
    case other(String?)

    package init(uri: String?) {
        switch uri {
        case Self.html.uri: self = .html
        case Self.svg.uri: self = .svg
        case Self.mathML.uri: self = .mathML
        case "": self = .other(nil)
        default: self = .other(uri)
        }
    }

    package var uri: String? {
        switch self {
        case .html: "http://www.w3.org/1999/xhtml"
        case .svg: "http://www.w3.org/2000/svg"
        case .mathML: "http://www.w3.org/1998/Math/MathML"
        case .other(let uri): uri
        }
    }
}

package struct ShadowRootOptions {
    package enum Mode: String { case open, closed }
    package enum SlotAssignment: String { case named, manual }

    package let mode: Mode
    package var delegatesFocus = false
    package var serializable = false
    package var clonable = false
    package var slotAssignment: SlotAssignment = .named
    package var declarative = false

    package init(mode: Mode) {
        self.mode = mode
    }
}

/// A mutable node in a document tree.
///
/// Nodes carry tree data and event listeners. CSS, layout, paint and JavaScript
/// state belong to their own layers and reference this model through stable DOM
/// APIs as those layers are introduced.
public final class Node: DOMEventTarget {
    var nodeIteratorRegistrations: [ObjectIdentifier: NodeIteratorRegistration] = [:]
    var rangeRegistrations: [ObjectIdentifier: RangeRegistration] = [:]
    var suppressesRangeDataNotification = false

    public let tag: String
    public let namespace: NodeNamespace
    package var prefix: String?
    package var qualifiedName: String { prefix.map { $0 + ":" + tag } ?? tag }
    package let isElement: Bool
    private var storedAttributes: AttributeList
    package var attributeList: AttributeList {
        get { storedAttributes }
        _modify {
            defer { markChanged(affectingIDs: true, affectingNames: true) }
            yield &storedAttributes
        }
    }

    // Only documents keep an index. Arbitrary edits invalidate it, whereas a
    // known change to an unrelated attribute or an ID-free leaf can retain it.
    private var elementsByID: [DOMString: Node]?

    package internal(set) var namedAccessRevision: UInt64 = 0

    private func markChanged(affectingIDs: Bool, affectingNames: Bool) {
        guard let document = nodeDocument else { return }
        document.selectorRevision &+= 1
        if affectingIDs { document.elementsByID = nil }
        if affectingNames { document.namedAccessRevision &+= 1 }
    }

    package func elementByID(_ id: DOMString) -> Node? {
        guard id != "" else { return nil }
        if let elementsByID { return elementsByID[id] }
        let name = QualifiedName("id")
        var index: [DOMString: Node] = [:]
        var pending = Array(children.reversed())
        while let node = pending.popLast() {
            if node.isElement, let key = node.attributeList[dom: name], key != "" {
                if tag != "#document" {
                    if key == id { return node }
                } else if index[key] == nil {
                    index[key] = node
                }
            }
            if !node.children.isEmpty { pending.append(contentsOf: node.children.reversed()) }
        }
        if tag == "#document" { elementsByID = index }
        return index[id]
    }

    public var attributes: [String: String] {
        get { attributeList.values }
        set { attributeList.replace(with: newValue) }
    }
    package internal(set) var options: [Node] = []
    var selected = false {
        didSet {
            if selected != oldValue { formControlStateChanged() }
        }
    }
    var checkedState = CheckedState()
    var clickInProgress = false
    var resetInProgress = false
    var hasExplicitRadioOwners = false
    var selectionDirty = false
    var valueState: ControlValue?
    package var customValidity: DOMString = "" {
        didSet {
            if (oldValue == "") != (customValidity == "") { formControlStateChanged() }
        }
    }
    var selectionState: TextControlSelection?
    var dialogState: DialogState?
    var modalDialogs: [WeakNode] = []
    /// The document top layer is ordered by activation, independently of DOM
    /// tree order. Modal dialogs and fullscreen elements both participate.
    var topLayerNodes: [WeakNode] = []
    var isFullscreen = false
    package var designMode = false
    weak var storedFullscreenElement: Node?
    var popoverState: PopoverState?
    /// The popover under the pointer when its button went down.
    weak var pressedPopover: Node?
    /// The open dialog under the pointer when its button went down.
    weak var pressedDialog: Node?
    var dialogOpenings = 0
    var explicitReferences: [String: [WeakNode]] = [:]
    package var customElementState: CustomElementState?
    private var storedChildren: [Node] = []
    public var children: [Node] {
        get { storedChildren }
        _modify {
            defer {
                siblingCache = nil
                markChanged(affectingIDs: true, affectingNames: true)
            }
            yield &storedChildren
        }
    }
    private static func isWindowNamedTag(_ tag: String) -> Bool {
        switch tag {
        case "embed", "form", "frame", "iframe", "img", "object": true
        default: false
        }
    }
    private var mayContainNamedElement: Bool {
        guard isElement else { return false }
        if namespace == .html, !storedAttributes.entries.isEmpty,
            storedAttributes["id"] != nil
                || (Self.isWindowNamedTag(tag) && storedAttributes["name"] != nil)
        {
            return true
        }
        return storedChildren.contains { $0.isElement }
    }
    private var mayContainID: Bool {
        isElement
            && ((!storedAttributes.entries.isEmpty && storedAttributes["id"] != nil)
                || storedChildren.contains { $0.isElement })
    }

    private var siblingCache: SiblingCache?
    fileprivate var cachedElementIndex = -1
    fileprivate var cachedSameTypeIndex = -1
    public weak var parent: Node? {
        didSet {
            if let parent {
                let document = parent.nodeDocument
                if ownerDocument !== document { ownerDocument = document }
            }
        }
    }
    /// A parsed document's mode is fixed even if script removes or replaces its doctype.
    package var quirksMode = false
    package var documentCharset: String?
    /// When the server says the document last changed, in seconds since 1970.
    package var documentLastModified: Double?
    var xmlMetadata: XMLMetadata?
    package private(set) var templateContents: Node?
    package var nodeDocument: Node? { tag == "#document" ? self : ownerDocument }

    /// Removal preserves the node document. Insertion adopts the shadow-including
    /// subtree and moves template contents to the new document's inert owner.
    package weak var ownerDocument: Node? {
        didSet {
            guard oldValue !== ownerDocument else { return }
            if let oldValue, !oldValue.topLayerNodes.isEmpty { oldValue.reconcileModalDialogs() }
            if isElement && !storedAttributes.entries.isEmpty {
                ownerDocument?.didAdoptElement?(self)
            }
            if shadowOptions != nil { ownerDocument?.mayHaveShadowTrees = true }
            shadowRoot?.ownerDocument = ownerDocument
            if let templateContents { templateContents.ownerDocument = ownerDocument?.templateDocument }
            for child in children { child.ownerDocument = ownerDocument }
        }
    }

    private var isTemplateDocument = false
    private var inertDocument: Node?
    private var templateDocument: Node {
        if isTemplateDocument { return self }
        if let inertDocument { return inertDocument }
        let owner = Node(tag: "#document")
        owner.xmlMetadata = xmlMetadata
        owner.isTemplateDocument = true
        inertDocument = owner
        return owner
    }

    package var mutationRegistrations: [DOMMutationRegistration] = []
    /// Document-wide because a change can affect ancestors and siblings as well as descendants.
    package internal(set) var selectorRevision: UInt64 = 0
    package var selectorStateDidChange: ((_ requiresLayout: Bool) -> Void)?
    package var didRemoveSubtree: ((Node) -> Void)?
    package var didAdoptElement: ((Node) -> Void)?
    package var textSelectionDidChange: ((_ control: Node, _ explicit: Bool) -> Void)?
    package var queueToggleEvent: ((Node, ToggleKind, ToggleEventDetails) -> Void)?
    package var popoverFocus: PopoverFocus?
    package var performDialogCommand: ((_ dialog: Node, ButtonCommand, _ button: Node) -> Void)?
    package var resetCustomControl: ((Node) -> Void)?
    package var focusLabeledControl: ((Node) -> Void)?
    package var submitForm: ((Node, FormSubmissionTrigger) -> Void)?
    /// Called before a trusted event of this document is dispatched. The result runs after its listeners.
    package var measureDispatch: ((DOMEvent, Node) -> (() -> Void)?)?
    package var compilePattern: ((DOMString) -> ((DOMString) -> Bool)?)?
    package var isAbsoluteURL: ((String) -> Bool)?
    /// The fragment of a URL reference that resolves to this document, or nil for any other.
    package var sameDocumentFragment: ((String) -> String?)?
    private var customElementDefined = false

    /// DOM #concept-element-defined. Built-in elements are defined, while autonomous
    /// custom elements become defined only after their upgrade succeeds.
    package var matchesDefinedPseudoClass: Bool {
        guard isElement else { return false }
        guard namespace == .html, Self.isValidCustomElementName(tag) else { return true }
        return customElementDefined
    }

    package func markCustomElementDefined() {
        guard !customElementDefined else { return }
        customElementDefined = true
        invalidateSelectorState()
    }

    private func invalidateSelectorState(requiresLayout: Bool = true) {
        guard let document = nodeDocument else { return }
        document.selectorRevision &+= 1
        if root(composed: true) === document { document.selectorStateDidChange?(requiresLayout) }
    }

    // Tentative activation must already be visible to synchronous style and
    // geometry reads. Only committed changes invalidate the retained layout.
    package func formControlStateChanged(committed: Bool = true) {
        invalidateSelectorState(requiresLayout: committed)
    }

    /// The text, selection or marked range of a field changed. No other box depends on them, so
    /// the layout keeps its cascade and only shapes this field again.
    func textControlChanged() {
        guard isTextEntryControl else { return formControlStateChanged() }
        if let document = nodeDocument, root(composed: true) === document {
            document.changedElementStates.insert(.controlValue)
            document.editedTextControls.insert(ObjectIdentifier(self))
        }
        invalidateSelectorState(requiresLayout: false)
    }

    /// Element states that changed outside the pointer and focus paths, until a layout takes them.
    private var changedElementStates: UserActionState = []
    private var editedTextControls = Set<ObjectIdentifier>()

    package func takeChangedElementStates() -> UserActionState {
        defer { changedElementStates = [] }
        return changedElementStates
    }

    package func takeEditedTextControls() -> Set<ObjectIdentifier> {
        defer { editedTextControls = [] }
        return editedTextControls
    }

    /// A document's target element, which `:target` selects. Only navigation to a fragment sets it.
    package weak var targetElement: Node? {
        didSet {
            guard targetElement !== oldValue else { return }
            selectorRevision &+= 1
            changedElementStates.insert(.target)
            selectorStateDidChange?(false)
        }
    }

    /// Resolved media pseudo-class state. Unsynced HTML media elements default to `:paused`
    /// and mirror their `muted` content attribute until the media layer takes ownership.
    package var effectiveMediaPlaybackState: MediaPlaybackPseudoState {
        mediaPlaybackState ?? defaultMediaPlaybackState
    }

    /// Playback and audio pseudo-class state mirrored from `Sources/Web`.
    package var mediaPlaybackState: MediaPlaybackPseudoState? {
        didSet {
            let previous = oldValue ?? defaultMediaPlaybackState
            let current = mediaPlaybackState ?? defaultMediaPlaybackState
            guard previous != current, let document = nodeDocument else { return }
            document.selectorRevision &+= 1
            if root(composed: true) === document {
                document.changedElementStates.insert(.mediaState)
                document.selectorStateDidChange?(false)
            }
        }
    }

    private var defaultMediaPlaybackState: MediaPlaybackPseudoState {
        attributeList["muted"] != nil ? [.paused, .muted] : [.paused]
    }

    package var userActionState: UserActionState = [] {
        didSet {
            guard userActionState != oldValue, let document = nodeDocument else { return }
            document.selectorRevision &+= 1
            document.changedElementStates.formUnion(
                userActionState.symmetricDifference(oldValue).intersection([.interacted, .pickerOpen])
            )
            // Listeners can read geometry before the retained layout processes this action.
            document.selectorStateDidChange?(false)
        }
    }
    package weak var documentWindow: DOMEventTarget?
    /// HTML §4.12.1. Parser-created scripts start with this flag cleared.
    package enum ScriptState {
        case unprepared, parserInserted, parserStarted, started
    }
    package var scriptState: ScriptState = .unprepared
    package var hidesNonces = false
    private var nonceOverride: DOMString?

    /// HTML §2.5.6. The IDL setter updates only the internal nonce. A later
    /// content attribute mutation makes that attribute authoritative again.
    package var cryptographicNonce: DOMString {
        get { nonceOverride ?? attributeList[dom: QualifiedName("nonce")] ?? "" }
        set { nonceOverride = newValue }
    }

    package func hideNonce() {
        guard namespace == .html || namespace == .svg || namespace == .mathML,
            let value = attributeList["nonce"], !value.isEmpty
        else { return }
        let original = cryptographicNonce
        updateAttribute(QualifiedName("nonce"), value: "")
        cryptographicNonce = original
    }
    package var forceAsync = false
    /// First character after the opening tag of a parser-inserted raw text element.
    package var sourceStart: (line: Int, column: Int)?

    override func eventParent(for event: DOMEvent, originRoot: Node?) -> DOMEventTarget? {
        if shadowOptions != nil {
            return event.composed || self !== originRoot ? documentFragmentHost : nil
        }
        if let parent { return assignedSlot ?? parent }
        return event.type == "load" ? nil : documentWindow
    }

    /// Scalar projection for parsers, layout and rendering.
    public var data: String {
        get { domData.text }
        set { domData = .unicode(newValue) }
    }

    package var domData: DOMString {
        didSet {
            if isText, let parent, parent.tag == "textarea", parent.valueState == nil {
                parent.clampTextSelection()
            }
            if !suppressesRangeDataNotification {
                notifyRangesDidReplaceData(
                    offset: 0,
                    count: oldValue.utf16Count,
                    replacementLength: domData.utf16Count
                )
            }
            if oldValue != domData { nodeDocument?.selectorRevision &+= 1 }
            queueMutation(DOMMutation(type: .characterData, target: self, oldValue: oldValue))
        }
    }

    public convenience init(
        tag: String,
        namespace: NodeNamespace = .html,
        attributes: [String: String] = [:],
        data: String = ""
    ) {
        self.init(tag: tag, namespace: namespace, attributes: AttributeList(attributes), data: data)
    }

    package convenience init(
        tag: String,
        namespace: NodeNamespace = .html,
        attributes: AttributeList,
        data: String = ""
    ) {
        self.init(tag: tag, namespace: namespace, attributes: attributes, domData: .unicode(data))
    }

    package init(
        tag: String,
        namespace: NodeNamespace = .html,
        attributes: AttributeList = AttributeList(),
        domData: DOMString
    ) {
        self.tag = tag
        self.namespace = namespace
        self.isElement = !tag.hasPrefix("#")
        self.storedAttributes = attributes
        self.domData = domData
        super.init()
        checkedState.checked = namespace == .html && tag == "input" && attributes["checked"] != nil
        selected = namespace == .html && tag == "option" && attributes["selected"] != nil
        if namespace == .html, tag == "template" {
            let content = Node.documentFragment()
            content.documentFragmentHost = self
            templateContents = content
        }
    }

    deinit {
        // ARC would otherwise destroy a deep tree recursively. Release only
        // uniquely owned subtrees here. A surviving child keeps its entire tree.
        guard !children.isEmpty || shadowRoot != nil || templateContents != nil else { return }
        var pending: [Node] = []
        func enqueueChildren(of node: Node) {
            if !node.children.isEmpty {
                pending.append(contentsOf: node.children)
                node.children = []
            }
            if let root = node.shadowRoot {
                pending.append(root)
                node.shadowRoot = nil
            }
            if let contents = node.templateContents {
                pending.append(contents)
                node.templateContents = nil
            }
        }
        enqueueChildren(of: self)
        while var child = pending.popLast() {
            if isKnownUniquelyReferenced(&child) { enqueueChildren(of: child) }
        }
    }

    public subscript(attribute: String) -> String? {
        attributeList[attributeKey(attribute)]
    }

    private func attributeKey(_ name: String) -> String {
        usesHTMLCasing ? name.asciiLowercased : name
    }

    /// The image used as the replaced content of an HTML element.
    package var imageSource: String? {
        guard namespace == .html else { return nil }
        let source: String? =
            switch tag {
            case "img": self["src"]
            case "input" where self["type"]?.lowercased() == "image": self["src"]
            case "object": objectImageSource
            case "video": self["poster"]
            default: nil
            }
        return source?.isEmpty == false ? source : nil
    }

    /// SVG 2 §16.1.6. The deprecated attribute applies only without the current one.
    package var svgReference: String? {
        self["href"] ?? attributeList[QualifiedName("href", namespace: QualifiedName.xlink)]
    }

    /// The image that an SVG `image` element shows, or that a `feImage` element names by
    /// something other than a fragment of the document.
    package var svgImageSource: String? {
        guard namespace == .svg, let source = svgReference, !source.isEmpty else { return nil }
        switch tag {
        case "image": return source
        case "feImage", "feimage": return source.hasPrefix("#") ? nil : source
        default: return nil
        }
    }

    // Network-backed objects resolve their representation from the response.
    // Local images continue through the ordinary image loader.
    package enum ObjectRepresentation { case local, pending, fallback, image, document }
    package var objectRepresentation: ObjectRepresentation = .local
    package struct HidingReasons: OptionSet, Sendable {
        package let rawValue: UInt8
        package init(rawValue: UInt8) { self.rawValue = rawValue }

        /// What the element would show was not loaded.
        package static let blockedContent = HidingReasons(rawValue: 1)
        /// A rule outside the style sheets selected the element.
        package static let rule = HidingReasons(rawValue: 2)
    }

    /// Why the user's side hides this element, whatever the page's styles say.
    package var hidingReasons: HidingReasons = [] {
        didSet { if hidingReasons != oldValue { nodeDocument?.selectorRevision &+= 1 } }
    }
    private var objectImageSource: String? {
        guard objectRepresentation == .local, let data = self["data"] else { return nil }
        if let type = self["type"], !type.isEmpty, !type.lowercased().hasPrefix("image/") { return nil }
        let header = data.prefix(11).lowercased()
        if header.hasPrefix("data:"), !header.hasPrefix("data:image/") { return nil }
        return data
    }

    /// A conservative document flag. Adoption of a shadow root sets it on
    /// the destination as well, even when its host is still detached.
    private(set) var mayHaveShadowTrees = false
    package private(set) var shadowRoot: Node?
    package private(set) var shadowOptions: ShadowRootOptions?
    var slotAssignments: SlotAssignments?
    package var signalSlotChange: ((Node) -> Void)?
    package weak var documentFragmentHost: Node?
    package static func documentFragment() -> Node { Node(tag: "#document-fragment") }
    package var isDocumentFragment: Bool { tag == "#document-fragment" }
    package var isParentNode: Bool { isElement || tag == "#document" || isDocumentFragment }

    /// DOM §4.2.2. Only shadow trees participate in composed traversal.
    /// Other hosted fragments still participate in cycle checks.
    package func root(composed: Bool) -> Node {
        var node = self
        while let next = node.parent
            ?? (composed && node.shadowOptions != nil ? node.documentFragmentHost : nil)
        {
            node = next
        }
        return node
    }

    package func attachShadow(_ options: ShadowRootOptions) -> Node? {
        guard namespace == .html, isValidShadowHostName else { return nil }
        if let existing = shadowRoot {
            guard !options.declarative, var existingOptions = existing.shadowOptions,
                existingOptions.declarative, existingOptions.mode == options.mode
            else { return nil }
            _ = try? existing.insertChildren([], at: .replaceAll)
            existingOptions.declarative = false
            existing.shadowOptions = existingOptions
            nodeDocument?.selectorRevision &+= 1
            return existing
        }
        let root = Node.documentFragment()
        root.shadowOptions = options
        root.ownerDocument = ownerDocument
        root.documentFragmentHost = self
        shadowRoot = root
        nodeDocument?.selectorRevision &+= 1
        return root
    }

    /// DOM §4.9 and HTML §4.13.3, valid custom element names.
    private var isValidShadowHostName: Bool {
        switch tag {
        case "article", "aside", "blockquote", "body", "div", "footer", "h1", "h2", "h3", "h4", "h5", "h6",
            "header", "main", "nav", "p", "section", "span":
            return true
        default: return Self.isValidCustomElementName(tag)
        }
    }

    package static func isValidCustomElementName(_ tag: String) -> Bool {
        switch tag {
        case "annotation-xml", "color-profile", "font-face", "font-face-src", "font-face-uri",
            "font-face-format", "font-face-name", "missing-glyph":
            return false
        default:
            guard let first = tag.utf8.first, (97...122).contains(first), tag.utf8.contains(45) else {
                return false
            }
            return !tag.utf8.contains { (65...90).contains($0) || Self.invalidNameByte($0) }
        }
    }

    package enum InsertionError: Error {
        case hierarchyRequest
        case notFound
    }

    package enum ChildInsertion {
        case prepend
        case before(Node?)
        case replace(Node)
        case replaceAll

        package func removedChildren(of parent: Node) -> [Node] {
            switch self {
            case .prepend, .before: []
            case .replace(let child): [child]
            case .replaceAll: parent.children
            }
        }

        fileprivate func reference(in children: [Node]) -> Node? {
            switch self {
            case .prepend: children.first
            case .before(let sibling): sibling
            case .replace(let child): child.nextSibling
            case .replaceAll: nil
            }
        }
    }

    /// DOM §4.2.6. Plan the contents of the temporary fragment without
    /// moving anything. A fragment contributes its children only once and
    /// excludes any that earlier arguments already moved out of it.
    private static func insertionNodes(_ nodes: [Node]) -> [Node] {
        guard nodes.count > 1 else {
            if let first = nodes.first, first.isDocumentFragment { return first.children }
            return nodes
        }
        var moved = Set<ObjectIdentifier>()
        var additions: [Node] = []
        var repeated = false
        for node in nodes {
            let first = moved.insert(ObjectIdentifier(node)).inserted
            if node.isDocumentFragment {
                guard first else { continue }
                for child in node.children where moved.insert(ObjectIdentifier(child)).inserted {
                    additions.append(child)
                }
            } else {
                if !first { repeated = true }
                additions.append(node)
            }
        }
        // A repeated node finishes at the position of its last occurrence.
        guard repeated else { return additions }
        moved.removeAll(keepingCapacity: true)
        return additions.reversed().filter { moved.insert(ObjectIdentifier($0)).inserted }.reversed()
    }

    /// Include hosts of both shadow roots and template contents in cycle checks.
    package func isHostIncludingInclusiveAncestor(of node: Node) -> Bool {
        if self === node { return true }
        if storedChildren.isEmpty, shadowRoot == nil, templateContents == nil { return false }
        var ancestor = node.parent ?? node.documentFragmentHost
        while let current = ancestor {
            if current === self { return true }
            ancestor = current.parent ?? current.documentFragmentHost
        }
        return false
    }

    /// DOM §4.2.3 pre-insertion validity without mutating the tree.
    package func validatePreInsertion(_ node: Node, before child: Node?) throws(InsertionError) {
        guard isParentNode, !node.isHostIncludingInclusiveAncestor(of: self) else {
            throw .hierarchyRequest
        }
        if let child, child.parent !== self { throw .notFound }
        if tag != "#document", !node.isDocumentFragment {
            guard node.tag != "#document", node.tag != "#doctype" else { throw .hierarchyRequest }
            return
        }
        let additions = Self.insertionNodes([node])
        let acceptsDoctype = tag == "#document"
        guard
            additions.allSatisfy({
                $0.tag != "#document" && ($0.tag != "#doctype" || acceptsDoctype)
            })
        else {
            throw .hierarchyRequest
        }
        if tag == "#document" {
            var result = children
            if let existing = result.firstIndex(where: { $0 === node }) {
                result.remove(at: existing)
            }
            let index = child.flatMap { c in result.firstIndex { $0 === c } } ?? result.endIndex
            result.insert(contentsOf: additions, at: index)
            var hasDoctype = false
            var hasElement = false
            for entry in result {
                if entry.isText { throw .hierarchyRequest }
                if entry.tag == "#doctype" {
                    guard !hasDoctype, !hasElement else { throw .hierarchyRequest }
                    hasDoctype = true
                } else if entry.isElement {
                    guard !hasElement else { throw .hierarchyRequest }
                    hasElement = true
                }
            }
        }
    }

    @discardableResult
    package func insertChildren(_ nodes: [Node], at position: ChildInsertion = .before(nil))
        throws(InsertionError) -> [Node]
    {
        // A direct insertion does not need to plan a temporary fragment
        // or collect the replaced children. Keep document projection and
        // adoption of an existing child on the general path below.
        if case .before(let sibling) = position, tag != "#document", nodes.count == 1,
            let child = nodes.first, !child.isDocumentFragment, child.parent == nil
        {
            try validatePreInsertion(child, before: sibling)
            insertDetached(nodes, before: sibling)
            return nodes
        }
        // DOM §4.2.3 checks cycles before the reference child's parentage.
        guard isParentNode, !nodes.contains(where: { $0.isHostIncludingInclusiveAncestor(of: self) })
        else { throw .hierarchyRequest }
        if case .before(let sibling?) = position, sibling.parent !== self { throw .notFound }
        if case .replace(let child) = position, child.parent !== self { throw .notFound }
        let additions = Self.insertionNodes(nodes)
        let acceptsDoctype = tag == "#document" && nodes.count == 1
        guard
            additions.allSatisfy({
                $0.tag != "#document" && ($0.tag != "#doctype" || acceptsDoctype)
            })
        else {
            throw .hierarchyRequest
        }
        if tag == "#document" {
            var result = children
            // Multiple arguments first move into a temporary fragment.
            // Validate the projected document without detaching them yet.
            if nodes.count > 1 {
                let moved = Set(nodes.map(ObjectIdentifier.init))
                result.removeAll { moved.contains(ObjectIdentifier($0)) }
            }
            let index: Int
            switch position {
            case .prepend, .before:
                let reference = position.reference(in: result)
                index = reference.flatMap { node in result.firstIndex { $0 === node } } ?? result.endIndex
            case .replace(let child):
                guard let slot = result.firstIndex(where: { $0 === child }) else { throw .notFound }
                result.remove(at: slot)
                index = slot
            case .replaceAll:
                result = []
                index = 0
            }
            result.insert(contentsOf: additions, at: index)
            var hasDoctype = false
            var hasElement = false
            for node in result {
                if node.isText { throw .hierarchyRequest }
                if node.tag == "#doctype" {
                    guard !hasDoctype, !hasElement else { throw .hierarchyRequest }
                    hasDoctype = true
                } else if node.isElement {
                    guard !hasElement else { throw .hierarchyRequest }
                    hasElement = true
                }
            }
        }
        for child in nodes {
            if child.isDocumentFragment {
                child.updateChildren(adding: [], removing: child.children)
            } else if nodes.count > 1 {
                child.parent?.remove(child)
            }
        }
        // Prepend targets the first child left after the moves. A single node
        // inserted before itself still moves through removal and reinsertion.
        let reference = position.reference(in: children)
        let next = reference === nodes.first ? reference?.nextSibling : reference
        var removed = position.removedChildren(of: self)
        var previous: Node?
        if case .replace(let child) = position, nodes.count == 1, let replacement = nodes.first {
            // DOM replace captures both neighbors before adopting a single
            // node. Adoption may itself remove a sibling or the target.
            previous = child.previousSibling
            replacement.parent?.remove(replacement)
            if replacement === child { removed = [] }
        }
        updateChildren(adding: additions, removing: removed, before: next, previousSibling: previous)
        return additions
    }

    /// Appends a child, moving it from its prior parent when necessary.
    /// Returns false when the operation would introduce a tree cycle.
    @discardableResult
    public func append(_ child: Node) -> Bool {
        if child.isDocumentFragment || isDocumentFragment {
            do {
                try insertChildren([child])
                return true
            } catch {
                return false
            }
        }
        guard !child.isHostIncludingInclusiveAncestor(of: self) else { return false }
        updateChildren(adding: [child])
        return true
    }

    /// Queue one destination record while preserving removals from other parents.
    private func updateChildren(
        adding added: [Node],
        removing removed: [Node] = [],
        before next: Node? = nil,
        previousSibling: Node? = nil
    ) {
        guard !removed.isEmpty || !added.isEmpty else { return }
        for child in removed.reversed() {
            if let index = children.lastIndex(where: { $0 === child }) { detachChild(at: index) }
        }
        for child in added { child.parent?.remove(child) }
        insertDetached(added, removing: removed, before: next, previousSibling: previousSibling)
    }

    private func insertDetached(
        _ added: [Node],
        removing removed: [Node] = [],
        before next: Node?,
        previousSibling: Node? = nil
    ) {
        let index = next.flatMap { sibling in children.firstIndex { $0 === sibling } } ?? children.endIndex
        let previous = previousSibling ?? (index == 0 ? nil : children[index - 1])
        let appendCache = (removed.isEmpty && next == nil) ? siblingCache : nil
        let baseIndex = children.count
        if added.count == 1 {
            let child = added[0]
            child.parent = self
            storedChildren.insert(child, at: index)
        } else if !added.isEmpty {
            for child in added { child.parent = self }
            storedChildren.insert(contentsOf: added, at: index)
        }
        siblingCache = nil
        let affectsIDs = added.contains { $0.mayContainID }
        let affectsNames = added.contains { $0.mayContainNamedElement }
        markChanged(affectingIDs: affectsIDs, affectingNames: affectsNames)
        if let cache = appendCache {
            cache.appendElements(added, baseIndex: baseIndex)
            siblingCache = cache
        }
        notifyRangesDidInsert(at: index, count: added.count)
        slotChildrenChanged()
        if affectsIDs || added.contains(where: { $0.isOptionOrInput })
            || removed.contains(where: { $0.mayAffectControls })
        {
            updateOptions(adding: added, removing: removed)
            updateRadioGroups(adding: added, removing: removed)
        }
        queueMutation(
            DOMMutation(
                type: .childList,
                target: self,
                addedNodes: added,
                removedNodes: removed,
                previousSibling: previous,
                nextSibling: next
            )
        )
        if let document = nodeDocument, document.hidesNonces, root(composed: true) === document {
            var connected = added
            while let node = connected.popLast() {
                node.hideNonce()
                connected.append(contentsOf: node.children)
                if let shadow = node.shadowRoot { connected.append(shadow) }
            }
        }
    }

    // Options and radio inputs can change selection. An element with an
    // ID can also change which form owns a radio elsewhere in the document.
    private var isOptionOrInput: Bool { tag == "option" || tag == "input" }
    private var mayAffectControls: Bool { isOptionOrInput || mayContainID }

    private func detachChild(at index: Int) {
        let child = children[index]
        child.installTransientMutationRegistrations(from: self)
        prepareToRemove(child)
        notifyRangesWillRemove(child, at: index)
        storedChildren.remove(at: index)
        siblingCache = nil
        markChanged(affectingIDs: child.mayContainID, affectingNames: child.mayContainNamedElement)
        child.parent = nil
        nodeDocument?.didRemoveSubtree?(child)
        if let document = nodeDocument, !document.topLayerNodes.isEmpty { document.reconcileModalDialogs() }
        // A replacement first removes its children. Clamp before the new text arrives.
        if tag == "textarea", valueState == nil { clampTextSelection() }
    }

    /// Removes an immediate child and clears its parent pointer.
    @discardableResult
    public func remove(_ child: Node) -> Bool {
        let index: Int
        if storedChildren.last === child {
            index = storedChildren.count - 1
        } else {
            guard let found = storedChildren.firstIndex(where: { $0 === child }) else { return false }
            index = found
        }
        let previous = index > 0 ? children[index - 1] : nil
        let next = children.indices.contains(index + 1) ? children[index + 1] : nil
        detachChild(at: index)
        slotChildrenChanged()
        if child.mayAffectControls {
            let removed = [child]
            updateOptions(adding: [], removing: removed)
            updateRadioGroups(adding: [], removing: removed)
        }
        queueMutation(
            DOMMutation(
                type: .childList,
                target: self,
                removedNodes: [child],
                previousSibling: previous,
                nextSibling: next
            )
        )
        return true
    }

    /// DOM §4.5. Supplying even an empty title creates a Text node.
    package static func htmlDocument(title: String?) -> Node {
        let document = Node(tag: "#document")
        let html = Node(tag: "html")
        let head = Node(tag: "head")
        document.append(Node(tag: "#doctype", data: "html"))
        document.append(html)
        html.append(head)
        if let title {
            let element = Node(tag: "title")
            head.append(element)
            element.append(Node(tag: "#text", data: title))
        }
        html.append(Node(tag: "body"))
        return document
    }

    package enum CreationError: String, Error {
        case invalidCharacter = "InvalidCharacterError"
        case namespace = "NamespaceError"
        case notSupported = "NotSupportedError"
    }

    /// DOM §1.4. Both namespace-aware constructors split at the first colon.
    package static func validatedName(
        _ name: String,
        namespace: String?,
        attribute: Bool
    ) throws(CreationError) -> QualifiedName {
        var prefix: String?
        var localName = name
        if let colon = name.utf8.firstIndex(of: 58) {
            let before = name.utf8[..<colon]
            guard !before.isEmpty, !before.contains(where: invalidNameByte) else { throw .invalidCharacter }
            prefix = String(decoding: before, as: UTF8.self)
            localName = String(decoding: name.utf8[name.utf8.index(after: colon)...], as: UTF8.self)
        }
        guard attribute ? isValidAttributeName(localName) : isValidElementName(localName)
        else { throw .invalidCharacter }
        let result = QualifiedName(localName, namespace: namespace, prefix: prefix)
        let declaresNamespace = name == "xmlns" || prefix == "xmlns"
        if prefix != nil && result.namespace == nil
            || prefix == "xml" && namespace != QualifiedName.xml
            || declaresNamespace != (namespace == QualifiedName.xmlns)
        {
            throw .namespace
        }
        return result
    }

    package func createElement(named name: String, namespace: NodeNamespace? = nil) throws(CreationError)
        -> Node
    {
        let parts: QualifiedName
        if let namespace {
            parts = try Self.validatedName(name, namespace: namespace.uri, attribute: false)
        } else {
            guard Self.isValidElementName(name) else { throw .invalidCharacter }
            parts = QualifiedName(isHTMLDocument ? name.asciiLowercased : name)
        }
        let defaultNamespace: NodeNamespace = isHTMLDocument || contentType == .xhtml ? .html : .other(nil)
        let node = Node(tag: parts.localName, namespace: namespace ?? defaultNamespace)
        node.ownerDocument = self
        node.prefix = parts.prefix
        node.forceAsync = node.namespace == .html && node.tag == "script"
        return node
    }

    private static func isValidElementName(_ name: String) -> Bool {
        guard let first = name.utf8.first else { return false }
        switch first {
        case 65...90, 97...122:
            return !name.utf8.contains(where: invalidNameByte)
        case 58, 95, 128...255:
            return name.utf8.dropFirst().allSatisfy { byte in
                switch byte {
                case 45, 46, 48...58, 65...90, 95, 97...122, 128...255: true
                default: false
                }
            }
        default: return false
        }
    }

    private static func invalidNameByte(_ byte: UInt8) -> Bool {
        switch byte {
        case 0, 9, 10, 12, 13, 32, 47, 62: true
        default: false
        }
    }

    package static func isValidAttributeName(_ name: String) -> Bool {
        !name.isEmpty && !name.utf8.contains(where: { $0 == 61 || Self.invalidNameByte($0) })
    }

    package func attribute(qualified name: String) -> AttributeList.Entry? {
        attributeList.first(qualified: attributeKey(name))
    }

    // IDL reflectors address the null namespace even when the same qualified
    // name occurs earlier in a different namespace.
    @discardableResult
    package func setAttribute(_ name: String, value: String) -> Bool {
        guard Self.isValidAttributeName(name) else { return false }
        return updateAttribute(QualifiedName(attributeKey(name)), value: .unicode(value))
    }

    @discardableResult
    package func removeAttribute(_ name: String) -> Bool {
        updateAttribute(QualifiedName(attributeKey(name)), value: nil)
    }

    @discardableResult
    package func updateAttribute(_ name: QualifiedName, value: DOMString?) -> Bool {
        let oldValue = attributeList[dom: name]
        guard value != nil || oldValue != nil else { return false }
        storedAttributes[dom: name] = value
        markChanged(
            affectingIDs: name.localName == "id" && name.namespace == nil,
            affectingNames: name.namespace == nil && namespace == .html
                && (name.localName == "id" || (name.localName == "name" && Self.isWindowNamedTag(tag)))
        )
        if name.namespace == nil {
            let key = name.localName
            if key == "slot" { parent?.shadowRoot?.assignSlots() }
            if key == "name" && tag == "slot" { root(composed: false).assignSlots() }
            if key == "async", oldValue == nil { forceAsync = false }
            if key == "nonce" { nonceOverride = nil }
            if key == "open", value == nil, isHTMLDialog {
                clearModalState()
                dialogState?.previouslyFocused = nil
            }
            if key == "open", oldValue == nil, isHTMLDialog { recordDialogOpening() }
            if key == "open", isHTMLDetails {
                detailsOpenAttributeChanged(wasOpen: oldValue != nil)
            }
            if key == "name", isHTMLDetails, self["open"] != nil {
                enforceExclusiveDetailsGroup()
            }
            if !explicitReferences.isEmpty { explicitReferences[key] = nil }
            if key == "popover" { popoverAttributeChanged(from: oldValue?.text) }
            let presenceChanged = oldValue == nil || value == nil
            selectionAttributeChanged(key, presenceChanged: presenceChanged)
            inputAttributeChanged(key, presenceChanged: presenceChanged)
        }
        queueMutation(DOMMutation(type: .attributes, target: self, attribute: name, oldValue: oldValue))
        if name.namespace == nil { valueAttributeChanged(name.localName, oldValue: oldValue?.text) }
        return true
    }

    /// The DOM child text content includes only direct Text children, in tree order.
    package var childTextContent: String { domChildTextContent.text }

    package var domChildTextContent: DOMString {
        var result = DOMString.Builder()
        for child in children where child.isText { result.append(child.domData) }
        return result.value
    }

    /// The concatenated text descendants. Setting it replaces existing children
    /// with one text node, matching the useful DOM-facing `textContent` shape.
    public var textContent: String {
        get { domTextContent.text }
        set { domTextContent = .unicode(newValue) }
    }

    package var domTextContent: DOMString {
        get {
            if isCharacterData {
                return domData
            }
            if children.count == 1, let child = children.first, child.isText { return child.domData }
            var result = DOMString.Builder()
            var pending = Array(children.reversed())
            while let node = pending.popLast() {
                if node.isText {
                    result.append(node.domData)
                } else if !node.children.isEmpty {
                    pending.append(contentsOf: node.children.reversed())
                }
            }
            return result.value
        }
        set {
            if isCharacterData {
                domData = newValue
                return
            }
            updateChildren(
                adding: newValue == "" ? [] : [Node(tag: "#text", domData: newValue)],
                removing: children
            )
        }
    }

    /// Every descendant in document order, excluding this node.
    public var descendants: [Node] {
        descendants(through: \.children)
    }

    /// Visit the roots and their shadow-including subtrees in tree order.
    /// A host's shadow tree precedes its light children, regardless of slot assignment.
    package static func forEachShadowIncluding(_ roots: [Node], _ visit: (Node) -> Void) {
        if roots.count == 1, let root = roots.first, root.children.isEmpty, root.shadowRoot == nil {
            visit(root)
            return
        }
        var pending = Array(roots.reversed())
        while let node = pending.popLast() {
            visit(node)
            if !node.children.isEmpty { pending.append(contentsOf: node.children.reversed()) }
            if let shadow = node.shadowRoot { pending.append(shadow) }
        }
    }

    package var flatTreeDescendants: [Node] {
        descendants(through: \.flatTreeChildren)
    }

    private func descendants(through childrenOf: (Node) -> [Node]) -> [Node] {
        var result: [Node] = []
        var pending = Array(childrenOf(self).reversed())
        while let node = pending.popLast() {
            result.append(node)
            pending.append(contentsOf: childrenOf(node).reversed())
        }
        return result
    }

    private func ensureElementSiblingCache() -> SiblingCache {
        if let cache = siblingCache { return cache }
        var indices: [Int] = []
        indices.reserveCapacity(children.count)
        for i in children.indices {
            let child = children[i]
            if child.isElement {
                child.cachedElementIndex = indices.count
                indices.append(i)
            }
        }
        let cache = SiblingCache(elementIndices: indices)
        siblingCache = cache
        return cache
    }

    private func ensureSameTypeCache(_ cache: SiblingCache) -> [NodeTypeKey: Int] {
        if let counts = cache.typeCounts { return counts }
        var counts: [NodeTypeKey: Int] = [:]
        for childIndex in cache.elementIndices {
            let child = children[childIndex]
            let key = NodeTypeKey(namespace: child.namespace, tag: child.tag)
            let position = counts[key, default: 0]
            child.cachedSameTypeIndex = position
            counts[key] = position + 1
        }
        cache.typeCounts = counts
        return counts
    }

    /// Selectors §14.3–4 counts inclusive element siblings from the requested end in O(1) amortized time.
    package func elementSiblingPosition(reversed: Bool, sameType: Bool, limit: Int64) -> Int64? {
        guard let parent else { return 1 }
        let cache = parent.ensureElementSiblingCache()
        let position = cachedElementIndex
        guard position >= 0, position < cache.elementIndices.count,
            parent.children[cache.elementIndices[position]] === self
        else { return nil }
        if !sameType {
            let index = Int64(reversed ? cache.elementIndices.count - position : position + 1)
            return index <= limit ? index : nil
        }
        let counts = parent.ensureSameTypeCache(cache)
        let total = counts[NodeTypeKey(namespace: namespace, tag: tag)] ?? 0
        let index = Int64(reversed ? total - cachedSameTypeIndex : cachedSameTypeIndex + 1)
        return index <= limit ? index : nil
    }

    /// The position among the inclusive element siblings that `matches` accepts, or nil when this
    /// element is not one of them. `filter` identifies the predicate. One pass over the siblings
    /// serves them all until the document changes, unless `caches` is false.
    package func elementSiblingPosition(
        reversed: Bool,
        filter: AnyObject,
        caches: Bool,
        matches: (Node) -> Bool
    ) -> Int64? {
        guard let parent else { return matches(self) ? 1 : nil }
        let cache = parent.ensureElementSiblingCache()
        let index = cachedElementIndex
        guard index >= 0, index < cache.elementIndices.count,
            parent.children[cache.elementIndices[index]] === self
        else { return nil }
        let siblings = parent.children
        func accepts(_ position: Int) -> Bool { matches(siblings[cache.elementIndices[position]]) }
        guard caches, let revision = nodeDocument?.selectorRevision else {
            guard accepts(index) else { return nil }
            let others = reversed ? (index + 1)..<cache.elementIndices.count : 0..<index
            return Int64(others.count(where: accepts) + 1)
        }
        if cache.filteredRevision != revision {
            cache.filtered.removeAll()
            cache.filteredRevision = revision
        }
        let known = cache.filtered.first { $0.filter === filter }?.counts
        let counts: [Int]
        if let known {
            counts = known
        } else {
            // Each entry counts the accepted siblings before that position.
            counts = cache.elementIndices.indices.reduce(into: [0]) { counts, position in
                counts.append(counts[position] + (accepts(position) ? 1 : 0))
            }
            // A script can parse the same selector for each call, so drop those that are gone.
            cache.filtered.removeAll { $0.filter == nil }
            cache.filtered.append(FilteredSiblings(filter: filter, counts: counts))
        }
        guard counts[index + 1] > counts[index] else { return nil }
        return Int64(reversed ? counts[counts.count - 1] - counts[index] : counts[index + 1])
    }

    package var isOnlyElementChild: Bool {
        guard let parent else { return true }
        let cache = parent.ensureElementSiblingCache()
        if cache.elementIndices.isEmpty { return true }
        return cache.elementIndices.count == 1 && parent.children[cache.elementIndices[0]] === self
    }

    package var isOnlyElementOfType: Bool {
        guard let parent else { return true }
        let cache = parent.ensureElementSiblingCache()
        let counts = parent.ensureSameTypeCache(cache)
        let count = counts[NodeTypeKey(namespace: namespace, tag: tag)] ?? 0
        if count == 0 { return true }
        guard count == 1 else { return false }
        let position = cachedElementIndex
        return position >= 0 && position < cache.elementIndices.count
            && parent.children[cache.elementIndices[position]] === self
    }

    package func fastPreviousElementSibling() -> Node? {
        guard let parent else { return nil }
        let cache = parent.ensureElementSiblingCache()
        let position = cachedElementIndex
        guard position > 0, position < cache.elementIndices.count,
            parent.children[cache.elementIndices[position]] === self
        else { return nil }
        return parent.children[cache.elementIndices[position - 1]]
    }

    package func fastNextElementSibling() -> Node? {
        guard let parent else { return nil }
        let cache = parent.ensureElementSiblingCache()
        let position = cachedElementIndex
        guard position >= 0, position + 1 < cache.elementIndices.count,
            parent.children[cache.elementIndices[position]] === self
        else { return nil }
        return parent.children[cache.elementIndices[position + 1]]
    }

    package func forEachPreviousElementSibling(_ visit: (Node) -> Bool) {
        guard let parent else { return }
        let cache = parent.ensureElementSiblingCache()
        let position = cachedElementIndex
        guard position > 0, position < cache.elementIndices.count,
            parent.children[cache.elementIndices[position]] === self
        else { return }
        var index = position - 1
        while index >= 0 {
            if !visit(parent.children[cache.elementIndices[index]]) { return }
            index -= 1
        }
    }

    package func forEachNextElementSibling(_ visit: (Node) -> Bool) {
        guard let parent else { return }
        let cache = parent.ensureElementSiblingCache()
        let position = cachedElementIndex
        guard position >= 0, position + 1 < cache.elementIndices.count,
            parent.children[cache.elementIndices[position]] === self
        else { return }
        var index = position + 1
        let count = cache.elementIndices.count
        while index < count {
            if !visit(parent.children[cache.elementIndices[index]]) { return }
            index += 1
        }
    }
}

private struct NodeTypeKey: Hashable {
    let namespace: NodeNamespace
    let tag: String
}

private struct FilteredSiblings {
    weak var filter: AnyObject?
    let counts: [Int]
}

private final class SiblingCache {
    var elementIndices: [Int]
    var typeCounts: [NodeTypeKey: Int]?
    var filtered: [FilteredSiblings] = []
    var filteredRevision: UInt64 = 0

    init(elementIndices: [Int]) {
        self.elementIndices = elementIndices
    }

    func appendElements(_ added: [Node], baseIndex: Int) {
        for offset in added.indices {
            let child = added[offset]
            guard child.isElement else { continue }
            child.cachedElementIndex = elementIndices.count
            elementIndices.append(baseIndex + offset)
            if var counts = typeCounts {
                let key = NodeTypeKey(namespace: child.namespace, tag: child.tag)
                let position = counts[key, default: 0]
                child.cachedSameTypeIndex = position
                counts[key] = position + 1
                typeCounts = counts
            }
        }
    }
}

func isHTMLSpace(_ byte: UInt8) -> Bool {
    switch byte {
    case 9, 10, 12, 13, 32: true
    default: false
    }
}

extension String {
    package var asciiLowercased: String {
        guard utf8.contains(where: { (65...90).contains($0) }) else { return self }
        return String(decoding: utf8.map { (65...90).contains($0) ? $0 + 32 : $0 }, as: UTF8.self)
    }

    /// Infra's "strip and collapse ASCII whitespace": each run of ASCII whitespace becomes one space and
    /// none is left at either end. It splits scalars, because CR LF is a single `Character`.
    /// https://infra.spec.whatwg.org/#strip-and-collapse-ascii-whitespace
    package var asciiWhitespaceCollapsed: String {
        unicodeScalars.split { " \t\n\r\u{c}".unicodeScalars.contains($0) }.map(String.init).joined(
            separator: " "
        )
    }
}
