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

private final class DocumentState {
    unowned(unsafe) var owner: Node?
    var elementsByID: [DOMString: Node]?
    var namedAccessRevision: UInt64 = 0
    var selectorRevision: UInt64 = 0
    var hasExplicitRadioOwners = false
    var modalDialogs: [WeakNode] = []
    var topLayerNodes: [WeakNode] = []
    var designMode = false
    weak var storedFullscreenElement: Node?
    weak var pressedPopover: Node?
    weak var pressedDialog: Node?
    var dialogOpenings = 0
    var quirksMode = false
    var documentCharset: String?
    var documentLastModified: Double?
    var isTemplateDocument = false
    var inertDocument: Node?
    var changedElementStates: UserActionState = []
    var editedTextControls = Set<ObjectIdentifier>()
    weak var targetElement: Node?
    weak var documentWindow: DOMEventTarget?
    var hidesNonces = false
    var mayHaveShadowTrees = false
    var selectorStateDidChange: ((_ requiresLayout: Bool) -> Void)?
    var didRemoveSubtree: ((Node) -> Void)?
    var didAdoptElement: ((Node) -> Void)?
    var textSelectionDidChange: ((_ control: Node, _ explicit: Bool) -> Void)?
    var queueToggleEvent: ((Node, ToggleKind, ToggleEventDetails) -> Void)?
    var popoverFocus: PopoverFocus?
    var performDialogCommand: ((_ dialog: Node, ButtonCommand, _ button: Node) -> Void)?
    var resetCustomControl: ((Node) -> Void)?
    var focusLabeledControl: ((Node) -> Void)?
    var submitForm: ((Node, FormSubmissionTrigger) -> Void)?
    var measureDispatch: ((DOMEvent, Node) -> (() -> Void)?)?
    var compilePattern: ((DOMString) -> ((DOMString) -> Bool)?)?
    var isAbsoluteURL: ((String) -> Bool)?
    var sameDocumentFragment: ((String) -> String?)?
    var signalSlotChange: ((Node) -> Void)?

    init(_ owner: Node) {
        self.owner = owner
    }
}

/// Packed per-node classification and tree-membership flags computed once at init
/// (except `isConnected` and `isInsideStyle`, which are maintained on attach/detach).
private struct NodeFlags: OptionSet {
    let rawValue: UInt16
    static let isElement = Self(rawValue: 1 << 0)
    static let isDocument = Self(rawValue: 1 << 1)
    static let isDocumentFragment = Self(rawValue: 1 << 2)
    static let isText = Self(rawValue: 1 << 3)
    static let isStyleElement = Self(rawValue: 1 << 4)
    static let isStyleSheetAffecting = Self(rawValue: 1 << 5)
    static let isOptionOrInput = Self(rawValue: 1 << 6)
    static let isWindowNamedTag = Self(rawValue: 1 << 7)
    static let needsConnectedPrep = Self(rawValue: 1 << 8)
    static let isConnected = Self(rawValue: 1 << 9)
    static let isInsideStyle = Self(rawValue: 1 << 10)
    static let isCharacterData = Self(rawValue: 1 << 11)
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
    private var flags: NodeFlags
    package var isElement: Bool { flags.contains(.isElement) }
    package var isDocument: Bool { flags.contains(.isDocument) }
    package var isText: Bool { flags.contains(.isText) }
    package var isCharacterData: Bool { flags.contains(.isCharacterData) }
    package var isConnected: Bool { flags.contains(.isConnected) }
    package var isStyleElement: Bool { flags.contains(.isStyleElement) }
    package var isInsideStyleElement: Bool { flags.contains(.isInsideStyle) }
    package var isStyleSheetAffectingTag: Bool { flags.contains(.isStyleSheetAffecting) }
    package var needsConnectedPrep: Bool { flags.contains(.needsConnectedPrep) }
    package var isWindowNamedTag: Bool { flags.contains(.isWindowNamedTag) }

    /// Inline primary JS wrapper cache owned by a single `ScriptBridge`.
    /// Both fields are cleared before the wrapper or bridge is released.
    package var primaryWrapperOwnerID: ObjectIdentifier?
    package unowned(unsafe) var primaryWrapperObject: AnyObject?

    private var documentState: DocumentState?
    private func ensureDocumentState() -> DocumentState {
        if let documentState { return documentState }
        let state = DocumentState(self)
        documentState = state
        return state
    }

    /// Non-owning handle to a document node without creating a Swift weak side-table on `Node`.
    package final class DocumentRef {
        private let state: DocumentState
        fileprivate init(_ state: DocumentState) { self.state = state }
        package var node: Node? { state.owner }
    }

    package func makeDocumentRef() -> DocumentRef {
        DocumentRef(ensureDocumentState())
    }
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
    private var elementsByID: [DOMString: Node]? {
        get { documentState?.elementsByID }
        set { ensureDocumentState().elementsByID = newValue }
    }

    package internal(set) var namedAccessRevision: UInt64 {
        get { documentState?.namedAccessRevision ?? 0 }
        set { ensureDocumentState().namedAccessRevision = newValue }
    }

    private var activeDocumentState: DocumentState? {
        flags.contains(.isDocument) ? documentState : ownerDocumentState
    }

    var mayHaveDocumentShadowTrees: Bool {
        if let state = activeDocumentState {
            return state.mayHaveShadowTrees
        }
        return shadowRoot != nil || shadowOptions != nil || treeParent != nil || externalParent != nil
    }

    private func markChanged(affectingIDs: Bool, affectingNames: Bool) {
        guard let state = activeDocumentState else { return }
        state.selectorRevision &+= 1
        if affectingIDs { state.elementsByID = nil }
        if affectingNames { state.namedAccessRevision &+= 1 }
    }

    package func isOwnedBy(_ document: Node) -> Bool {
        if flags.contains(.isDocument) { return self === document }
        guard let state = ownerDocumentState else { return false }
        return state === document.documentState
    }

    package func elementByID(_ id: DOMString) -> Node? {
        guard id != "" else { return nil }
        if let elementsByID = documentState?.elementsByID { return elementsByID[id] }
        let name = QualifiedName("id")
        var index: [DOMString: Node] = [:]
        var pending = Array(storedChildren.reversed())
        while let node = pending.popLast() {
            if node.isElement, let key = node.storedAttributes[dom: name], key != "" {
                if !flags.contains(.isDocument) {
                    if key == id { return node }
                } else if index[key] == nil {
                    index[key] = node
                }
            }
            if !node.storedChildren.isEmpty { pending.append(contentsOf: node.storedChildren.reversed()) }
        }
        if flags.contains(.isDocument) { ensureDocumentState().elementsByID = index }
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
    var hasExplicitRadioOwners: Bool {
        get { documentState?.hasExplicitRadioOwners ?? false }
        set { ensureDocumentState().hasExplicitRadioOwners = newValue }
    }
    var selectionDirty = false
    var valueState: ControlValue?
    package var customValidity: DOMString = "" {
        didSet {
            if (oldValue == "") != (customValidity == "") { formControlStateChanged() }
        }
    }
    var selectionState: TextControlSelection?
    var dialogState: DialogState?
    var modalDialogs: [WeakNode] {
        get { documentState?.modalDialogs ?? [] }
        _modify { yield &ensureDocumentState().modalDialogs }
    }
    /// The document top layer is ordered by activation, independently of DOM
    /// tree order. Modal dialogs and fullscreen elements both participate.
    var topLayerNodes: [WeakNode] {
        get { documentState?.topLayerNodes ?? [] }
        _modify { yield &ensureDocumentState().topLayerNodes }
    }
    var isFullscreen = false
    package var designMode: Bool {
        get { documentState?.designMode ?? false }
        set { ensureDocumentState().designMode = newValue }
    }
    var storedFullscreenElement: Node? {
        get { documentState?.storedFullscreenElement }
        set { ensureDocumentState().storedFullscreenElement = newValue }
    }
    var popoverState: PopoverState?
    /// The popover under the pointer when its button went down.
    var pressedPopover: Node? {
        get { documentState?.pressedPopover }
        set { ensureDocumentState().pressedPopover = newValue }
    }
    /// The open dialog under the pointer when its button went down.
    var pressedDialog: Node? {
        get { documentState?.pressedDialog }
        set { ensureDocumentState().pressedDialog = newValue }
    }
    var dialogOpenings: Int {
        get { documentState?.dialogOpenings ?? 0 }
        set { ensureDocumentState().dialogOpenings = newValue }
    }
    var explicitReferences: [String: [WeakNode]] = [:]
    package var customElementState: CustomElementState?
    private var storedChildren: [Node] = []
    public var children: [Node] {
        get { storedChildren }
        _modify {
            for child in storedChildren where child.treeParent === self {
                child.treeParent = nil
                child.externalParent = self
            }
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
    private struct SubtreeEffects: OptionSet {
        let rawValue: UInt8
        static let ids = Self(rawValue: 1 << 0)
        static let names = Self(rawValue: 1 << 1)
        static let controls = Self(rawValue: 1 << 2)
    }

    /// Computes whether this element subtree contains any ID attribute, HTML
    /// window-named element, or option/input control in a single iterative pass.
    /// Avoids allocating for leaf and single-level subtrees.
    private func subtreeEffects() -> SubtreeEffects {
        guard flags.contains(.isElement) else { return [] }
        var effects: SubtreeEffects = []
        @inline(__always)
        func inspect(_ node: Node) {
            if node.flags.contains(.isOptionOrInput) { effects.insert(.controls) }
            guard !node.storedAttributes.entries.isEmpty else { return }
            if node.storedAttributes["id"] != nil {
                effects.insert(.ids)
                if node.namespace == .html { effects.insert(.names) }
            } else if node.namespace == .html, node.flags.contains(.isWindowNamedTag),
                node.storedAttributes["name"] != nil
            {
                effects.insert(.names)
            }
        }
        inspect(self)
        if effects == [.ids, .names, .controls] || storedChildren.isEmpty { return effects }
        var pending: [Node] = []
        for child in storedChildren where child.flags.contains(.isElement) {
            inspect(child)
            if effects == [.ids, .names, .controls] { return effects }
            if !child.storedChildren.isEmpty { pending.append(child) }
        }
        while let current = pending.popLast() {
            for child in current.storedChildren where child.flags.contains(.isElement) {
                inspect(child)
                if effects == [.ids, .names, .controls] { return effects }
                if !child.storedChildren.isEmpty { pending.append(child) }
            }
        }
        return effects
    }

    private var siblingCache: SiblingCache?
    var cachedChildIndex = -1
    fileprivate var cachedElementIndex = -1
    fileprivate var cachedSameTypeIndex = -1

    /// O(1) validated lookup of `child` inside `storedChildren`, checking the cached
    /// index and ±1 neighbors before falling back to a linear scan.
    func childIndex(of child: Node) -> Int? {
        let count = storedChildren.count
        guard count > 0 else { return nil }
        let hint = child.cachedChildIndex
        if hint >= 0 && hint < count && storedChildren[hint] === child {
            return hint
        }
        let next = hint + 1
        if next >= 0 && next < count && storedChildren[next] === child {
            child.cachedChildIndex = next
            return next
        }
        let prev = hint - 1
        if prev >= 0 && prev < count && storedChildren[prev] === child {
            child.cachedChildIndex = prev
            return prev
        }
        if storedChildren[count - 1] === child {
            child.cachedChildIndex = count - 1
            return count - 1
        }
        guard let found = storedChildren.firstIndex(where: { $0 === child }) else { return nil }
        child.cachedChildIndex = found
        return found
    }

    private unowned(unsafe) var treeParent: Node?
    private weak var externalParent: Node?
    public var parent: Node? {
        get { treeParent ?? externalParent }
        set {
            treeParent = nil
            externalParent = newValue
            if let parent = newValue {
                let targetState = parent.nodeDocumentState
                if ownerDocumentState !== targetState { setOwnerDocumentState(targetState) }
                if parent.isConnected != isConnected { propagateConnected(parent.isConnected) }
                let insideStyle = parent.isInsideStyleElement || isStyleElement
                if insideStyle != isInsideStyleElement { propagateInsideStyle(insideStyle) }
            } else {
                if isConnected && !isDocument { propagateConnected(false) }
                if isInsideStyleElement && !isStyleElement { propagateInsideStyle(false) }
            }
        }
    }

    private func setTreeParent(_ parent: Node) {
        externalParent = nil
        treeParent = parent
        let targetState = parent.nodeDocumentState
        if ownerDocumentState !== targetState {
            setOwnerDocumentState(targetState)
        }
        if parent.isConnected != isConnected {
            propagateConnected(parent.isConnected)
        }
        if parent.isInsideStyleElement && !isInsideStyleElement {
            propagateInsideStyle(true)
        } else if !parent.isInsideStyleElement && isInsideStyleElement && !isStyleElement {
            propagateInsideStyle(false)
        }
    }

    private func clearTreeParent() {
        treeParent = nil
        externalParent = nil
        if isConnected && !isDocument {
            propagateConnected(false)
        }
        if isInsideStyleElement && !isStyleElement {
            propagateInsideStyle(false)
        }
    }

    private func propagateConnected(_ connected: Bool) {
        guard isConnected != connected else { return }
        if connected { flags.insert(.isConnected) } else { flags.remove(.isConnected) }
        if storedChildren.isEmpty && shadowRoot == nil { return }
        if storedChildren.count == 1 && shadowRoot == nil {
            let only = storedChildren[0]
            if only.storedChildren.isEmpty && only.shadowRoot == nil {
                if connected { only.flags.insert(.isConnected) } else { only.flags.remove(.isConnected) }
                return
            }
        }
        var pending = storedChildren
        if let shadowRoot { pending.append(shadowRoot) }
        while let node = pending.popLast() {
            if connected { node.flags.insert(.isConnected) } else { node.flags.remove(.isConnected) }
            if !node.storedChildren.isEmpty { pending.append(contentsOf: node.storedChildren) }
            if let shadow = node.shadowRoot { pending.append(shadow) }
        }
    }

    private func propagateInsideStyle(_ inside: Bool) {
        guard isInsideStyleElement != inside else { return }
        if inside { flags.insert(.isInsideStyle) } else { flags.remove(.isInsideStyle) }
        if storedChildren.isEmpty { return }
        var pending = storedChildren
        while let node = pending.popLast() {
            if !inside && node.isStyleElement { continue }
            if inside { node.flags.insert(.isInsideStyle) } else { node.flags.remove(.isInsideStyle) }
            if !node.storedChildren.isEmpty { pending.append(contentsOf: node.storedChildren) }
        }
    }

    /// A parsed document's mode is fixed even if script removes or replaces its doctype.
    package var quirksMode: Bool {
        get { documentState?.quirksMode ?? false }
        set { ensureDocumentState().quirksMode = newValue }
    }
    package var documentCharset: String? {
        get { documentState?.documentCharset }
        set { ensureDocumentState().documentCharset = newValue }
    }
    /// When the server says the document last changed, in seconds since 1970.
    package var documentLastModified: Double? {
        get { documentState?.documentLastModified }
        set { ensureDocumentState().documentLastModified = newValue }
    }
    var xmlMetadata: XMLMetadata?
    package private(set) var templateContents: Node?
    package var nodeDocument: Node? { isDocument ? self : ownerDocumentState?.owner }
    private var nodeDocumentState: DocumentState? {
        isDocument ? ensureDocumentState() : ownerDocumentState
    }

    private var ownerDocumentState: DocumentState?

    /// Removal preserves the node document. Insertion adopts the shadow-including
    /// subtree and moves template contents to the new document's inert owner.
    package var ownerDocument: Node? {
        get { ownerDocumentState?.owner }
        set { setOwnerDocumentState(newValue?.ensureDocumentState()) }
    }

    private func setOwnerDocumentState(_ newState: DocumentState?) {
        let oldValue = ownerDocumentState?.owner
        let newValue = newState?.owner
        ownerDocumentState = newState
        guard oldValue !== newValue else { return }
        if let oldValue, let state = oldValue.documentState, !state.topLayerNodes.isEmpty {
            oldValue.reconcileModalDialogs()
        }
        if isElement && !storedAttributes.entries.isEmpty {
            newValue?.didAdoptElement?(self)
        }
        if shadowOptions != nil { newValue?.mayHaveShadowTrees = true }
        shadowRoot?.setOwnerDocumentState(newState)
        if let templateContents {
            templateContents.setOwnerDocumentState(newValue?.templateDocument.ensureDocumentState())
        }
        for child in storedChildren { child.setOwnerDocumentState(newState) }
    }

    private var isTemplateDocument: Bool {
        get { documentState?.isTemplateDocument ?? false }
        set { ensureDocumentState().isTemplateDocument = newValue }
    }
    private var inertDocument: Node? {
        get { documentState?.inertDocument }
        set { ensureDocumentState().inertDocument = newValue }
    }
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
    package internal(set) var selectorRevision: UInt64 {
        get { documentState?.selectorRevision ?? 0 }
        set { ensureDocumentState().selectorRevision = newValue }
    }
    package var selectorStateDidChange: ((_ requiresLayout: Bool) -> Void)? {
        get { documentState?.selectorStateDidChange }
        set { ensureDocumentState().selectorStateDidChange = newValue }
    }
    package var didRemoveSubtree: ((Node) -> Void)? {
        get { documentState?.didRemoveSubtree }
        set { ensureDocumentState().didRemoveSubtree = newValue }
    }
    package var didAdoptElement: ((Node) -> Void)? {
        get { documentState?.didAdoptElement }
        set { ensureDocumentState().didAdoptElement = newValue }
    }
    package var textSelectionDidChange: ((_ control: Node, _ explicit: Bool) -> Void)? {
        get { documentState?.textSelectionDidChange }
        set { ensureDocumentState().textSelectionDidChange = newValue }
    }
    package var queueToggleEvent: ((Node, ToggleKind, ToggleEventDetails) -> Void)? {
        get { documentState?.queueToggleEvent }
        set { ensureDocumentState().queueToggleEvent = newValue }
    }
    package var popoverFocus: PopoverFocus? {
        get { documentState?.popoverFocus }
        set { ensureDocumentState().popoverFocus = newValue }
    }
    package var performDialogCommand: ((_ dialog: Node, ButtonCommand, _ button: Node) -> Void)? {
        get { documentState?.performDialogCommand }
        set { ensureDocumentState().performDialogCommand = newValue }
    }
    package var resetCustomControl: ((Node) -> Void)? {
        get { documentState?.resetCustomControl }
        set { ensureDocumentState().resetCustomControl = newValue }
    }
    package var focusLabeledControl: ((Node) -> Void)? {
        get { documentState?.focusLabeledControl }
        set { ensureDocumentState().focusLabeledControl = newValue }
    }
    package var submitForm: ((Node, FormSubmissionTrigger) -> Void)? {
        get { documentState?.submitForm }
        set { ensureDocumentState().submitForm = newValue }
    }
    /// Called before a trusted event of this document is dispatched. The result runs after its listeners.
    package var measureDispatch: ((DOMEvent, Node) -> (() -> Void)?)? {
        get { documentState?.measureDispatch }
        set { ensureDocumentState().measureDispatch = newValue }
    }
    package var compilePattern: ((DOMString) -> ((DOMString) -> Bool)?)? {
        get { documentState?.compilePattern }
        set { ensureDocumentState().compilePattern = newValue }
    }
    package var isAbsoluteURL: ((String) -> Bool)? {
        get { documentState?.isAbsoluteURL }
        set { ensureDocumentState().isAbsoluteURL = newValue }
    }
    /// The fragment of a URL reference that resolves to this document, or nil for any other.
    package var sameDocumentFragment: ((String) -> String?)? {
        get { documentState?.sameDocumentFragment }
        set { ensureDocumentState().sameDocumentFragment = newValue }
    }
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
        if isConnected && root(composed: true) === document {
            document.selectorStateDidChange?(requiresLayout)
        }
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
        if let document = nodeDocument, isConnected && root(composed: true) === document {
            document.changedElementStates.insert(.controlValue)
            document.editedTextControls.insert(ObjectIdentifier(self))
        }
        invalidateSelectorState(requiresLayout: false)
    }

    /// Element states that changed outside the pointer and focus paths, until a layout takes them.
    private var changedElementStates: UserActionState {
        get { documentState?.changedElementStates ?? [] }
        set { ensureDocumentState().changedElementStates = newValue }
    }
    private var editedTextControls: Set<ObjectIdentifier> {
        get { documentState?.editedTextControls ?? [] }
        _modify { yield &ensureDocumentState().editedTextControls }
    }

    package func takeChangedElementStates() -> UserActionState {
        guard let state = documentState else { return [] }
        defer { state.changedElementStates = [] }
        return state.changedElementStates
    }

    package func takeEditedTextControls() -> Set<ObjectIdentifier> {
        guard let state = documentState else { return [] }
        defer { state.editedTextControls = [] }
        return state.editedTextControls
    }

    /// A document's target element, which `:target` selects. Only navigation to a fragment sets it.
    package var targetElement: Node? {
        get { documentState?.targetElement }
        set {
            let state = ensureDocumentState()
            guard state.targetElement !== newValue else { return }
            state.targetElement = newValue
            state.selectorRevision &+= 1
            state.changedElementStates.insert(.target)
            state.selectorStateDidChange?(false)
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
            if isConnected && root(composed: true) === document {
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
    package var documentWindow: DOMEventTarget? {
        get { documentState?.documentWindow }
        set { ensureDocumentState().documentWindow = newValue }
    }
    /// HTML §4.12.1. Parser-created scripts start with this flag cleared.
    package enum ScriptState {
        case unprepared, parserInserted, parserStarted, started
    }
    package var scriptState: ScriptState = .unprepared
    package var hidesNonces: Bool {
        get { documentState?.hidesNonces ?? false }
        set { ensureDocumentState().hidesNonces = newValue }
    }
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
            if oldValue != domData { activeDocumentState?.selectorRevision &+= 1 }
            if DOMMutationRegistration.hasObservers {
                queueMutation(DOMMutation(type: .characterData, target: self, oldValue: oldValue))
            }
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

    package convenience init(
        tag: String,
        namespace: NodeNamespace = .html,
        attributes: AttributeList = AttributeList(),
        domData: DOMString
    ) {
        self.init(
            tag: tag,
            namespace: namespace,
            attributes: attributes,
            domData: domData,
            ownerDocumentState: nil
        )
    }

    /// Fast path for creating a `#text` or `#comment` node owned by a document.
    package convenience init(characterDataTag tag: String, domData: DOMString, ownerDocument: Node?) {
        self.init(
            tag: tag,
            namespace: .html,
            attributes: AttributeList(),
            domData: domData,
            ownerDocumentState: ownerDocument?.ensureDocumentState()
        )
    }

    private static func computeFlags(tag: String, namespace: NodeNamespace) -> NodeFlags {
        if tag.utf8.first == 35 {  // '#'
            switch tag {
            case "#text", "#cdata-section": return [.isText, .isCharacterData]
            case "#comment", "#processing-instruction": return [.isCharacterData]
            case "#document": return [.isDocument, .isConnected]
            case "#document-fragment": return [.isDocumentFragment]
            default: return []
            }
        }
        var result: NodeFlags = [.isElement]
        switch tag {
        case "style":
            if namespace == .html || namespace == .svg {
                result.formUnion([.isStyleElement, .isStyleSheetAffecting, .isInsideStyle])
            }
        case "link", "base":
            if namespace == .html { result.insert(.isStyleSheetAffecting) }
        case "option", "input":
            result.insert(.isOptionOrInput)
        case "embed", "form", "frame", "iframe", "img", "object":
            if namespace == .html { result.insert(.isWindowNamedTag) }
        case "script", "video", "dialog":
            result.insert(.needsConnectedPrep)
        default:
            break
        }
        return result
    }

    private init(
        tag: String,
        namespace: NodeNamespace,
        attributes: AttributeList,
        domData: DOMString,
        ownerDocumentState: DocumentState?
    ) {
        self.tag = tag
        self.namespace = namespace
        let computed = Self.computeFlags(tag: tag, namespace: namespace)
        self.flags = computed
        self.storedAttributes = attributes
        self.domData = domData
        self.ownerDocumentState = ownerDocumentState
        super.init()
        if !computed.contains(.isElement) {
            if computed.contains(.isDocument) {
                self.documentState = DocumentState(self)
            }
            return
        }
        if namespace == .html {
            if !attributes.entries.isEmpty {
                if tag == "input", attributes["checked"] != nil { checkedState.checked = true }
                if tag == "option", attributes["selected"] != nil { selected = true }
            }
            if tag == "template" {
                let content = Node.documentFragment()
                content.documentFragmentHost = self
                if let owner = ownerDocumentState?.owner {
                    content.ownerDocumentState = owner.templateDocument.ensureDocumentState()
                }
                templateContents = content
            }
        }
    }

    deinit {
        documentState?.owner = nil
        // Clear non-owning parent pointers for any surviving children first so
        // unowned(unsafe) treeParent can never dangle after this node is freed.
        for child in storedChildren where child.treeParent === self {
            child.treeParent = nil
            if child.isConnected { child.propagateConnected(false) }
            if child.isInsideStyleElement && !child.isStyleElement { child.propagateInsideStyle(false) }
        }
        // ARC would otherwise destroy a deep tree recursively. Release only
        // uniquely owned subtrees here. A surviving child keeps its entire tree.
        guard !storedChildren.isEmpty || shadowRoot != nil || templateContents != nil else { return }
        var pending: [Node] = []
        func enqueueChildren(of node: Node) {
            if !node.storedChildren.isEmpty {
                for child in node.storedChildren where child.treeParent === node {
                    child.treeParent = nil
                }
                pending.append(contentsOf: node.storedChildren)
                node.storedChildren = []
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
        guard !storedAttributes.entries.isEmpty else { return nil }
        return storedAttributes[attributeKey(attribute)]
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
    var mayHaveShadowTrees: Bool {
        get { documentState?.mayHaveShadowTrees ?? false }
        set { ensureDocumentState().mayHaveShadowTrees = newValue }
    }
    package private(set) var shadowRoot: Node?
    package private(set) var shadowOptions: ShadowRootOptions?
    var slotAssignments: SlotAssignments?
    package var signalSlotChange: ((Node) -> Void)? {
        get { documentState?.signalSlotChange }
        set { ensureDocumentState().signalSlotChange = newValue }
    }
    package weak var documentFragmentHost: Node?
    package static func documentFragment() -> Node { Node(tag: "#document-fragment") }
    package var isDocumentFragment: Bool { flags.contains(.isDocumentFragment) }
    package var isParentNode: Bool {
        !flags.intersection([.isElement, .isDocument, .isDocumentFragment]).isEmpty
    }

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
        if isConnected { root.propagateConnected(true) }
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
        if shadowRoot == nil, templateContents == nil {
            if storedChildren.isEmpty { return false }
            if storedChildren.count == 1, !storedChildren[0].isParentNode { return false }
        }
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

    /// Fast single-node insertion for a detached non-fragment child into a non-document parent.
    /// Avoids allocating intermediate `[Node]` arrays on the common `appendChild`/`insertBefore` path.
    package func insertSingleDetachedChild(_ child: Node, before sibling: Node?) throws(InsertionError) {
        guard isParentNode, !child.isHostIncludingInclusiveAncestor(of: self) else {
            throw .hierarchyRequest
        }
        if let sibling, sibling.parent !== self { throw .notFound }
        guard child.tag != "#document", child.tag != "#doctype" else { throw .hierarchyRequest }
        let index: Int
        if let sibling {
            index = childIndex(of: sibling) ?? storedChildren.endIndex
        } else {
            index = storedChildren.endIndex
        }
        let previous = index == 0 ? nil : storedChildren[index - 1]
        let appendCache = (sibling == nil) ? siblingCache : nil
        let baseIndex = storedChildren.count
        child.setTreeParent(self)
        if index == baseIndex {
            storedChildren.append(child)
        } else {
            storedChildren.insert(child, at: index)
        }
        child.cachedChildIndex = index
        siblingCache = nil
        let effects = child.subtreeEffects()
        markChanged(affectingIDs: effects.contains(.ids), affectingNames: effects.contains(.names))
        if let cache = appendCache {
            cache.appendElement(child, at: baseIndex)
            siblingCache = cache
        }
        if !rangeRegistrations.isEmpty {
            notifyRangesDidInsert(at: index, count: 1)
        }
        slotChildrenChanged()
        if !effects.intersection([.ids, .controls]).isEmpty {
            let added = [child]
            updateOptions(adding: added, removing: [])
            updateRadioGroups(adding: added, removing: [])
        }
        if DOMMutationRegistration.hasObservers {
            queueMutation(
                DOMMutation(
                    type: .childList,
                    target: self,
                    addedNodes: [child],
                    removedNodes: [],
                    previousSibling: previous,
                    nextSibling: sibling
                )
            )
        }
        if let state = activeDocumentState, state.hidesNonces, isConnected {
            var connected = [child]
            while let node = connected.popLast() {
                node.hideNonce()
                if !node.storedChildren.isEmpty { connected.append(contentsOf: node.storedChildren) }
                if let shadow = node.shadowRoot { connected.append(shadow) }
            }
        }
    }

    func appendClonedChild(_ child: Node) {
        child.setTreeParent(self)
        child.cachedChildIndex = storedChildren.count
        storedChildren.append(child)
    }

    func removeMovedChild(at index: Int) {
        let child = storedChildren.remove(at: index)
        child.treeParent = nil
        child.externalParent = nil
        siblingCache = nil
        let effects = child.subtreeEffects()
        markChanged(affectingIDs: effects.contains(.ids), affectingNames: effects.contains(.names))
    }

    func insertMovedChild(_ child: Node, at index: Int) {
        child.setTreeParent(self)
        if index == storedChildren.count {
            storedChildren.append(child)
        } else {
            storedChildren.insert(child, at: index)
        }
        child.cachedChildIndex = index
        siblingCache = nil
        let effects = child.subtreeEffects()
        markChanged(affectingIDs: effects.contains(.ids), affectingNames: effects.contains(.names))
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
            try insertSingleDetachedChild(child, before: sibling)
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
        var removedEffects: SubtreeEffects = []
        for child in removed.reversed() {
            if let index = children.lastIndex(where: { $0 === child }) {
                removedEffects.formUnion(detachChild(at: index))
            }
        }
        for child in added { child.parent?.remove(child) }
        insertDetached(
            added,
            removing: removed,
            removedEffects: removedEffects,
            before: next,
            previousSibling: previousSibling
        )
    }

    private func insertDetached(
        _ added: [Node],
        removing removed: [Node] = [],
        removedEffects: SubtreeEffects = [],
        before next: Node?,
        previousSibling: Node? = nil
    ) {
        let index = next.flatMap { childIndex(of: $0) } ?? storedChildren.endIndex
        let previous = previousSibling ?? (index == 0 ? nil : storedChildren[index - 1])
        let appendCache = (removed.isEmpty && next == nil) ? siblingCache : nil
        let baseIndex = storedChildren.count
        if added.count == 1 {
            let child = added[0]
            child.setTreeParent(self)
            if index == baseIndex {
                storedChildren.append(child)
            } else {
                storedChildren.insert(child, at: index)
            }
            child.cachedChildIndex = index
        } else if !added.isEmpty {
            for (offset, child) in added.enumerated() {
                child.setTreeParent(self)
                child.cachedChildIndex = index + offset
            }
            if index == baseIndex {
                storedChildren.append(contentsOf: added)
            } else {
                storedChildren.insert(contentsOf: added, at: index)
            }
        }
        siblingCache = nil
        var addedEffects: SubtreeEffects = []
        for node in added {
            addedEffects.formUnion(node.subtreeEffects())
            if addedEffects == [.ids, .names, .controls] { break }
        }
        markChanged(
            affectingIDs: addedEffects.contains(.ids),
            affectingNames: addedEffects.contains(.names)
        )
        if let cache = appendCache {
            cache.appendElements(added, baseIndex: baseIndex)
            siblingCache = cache
        }
        if !rangeRegistrations.isEmpty {
            notifyRangesDidInsert(at: index, count: added.count)
        }
        slotChildrenChanged()
        if !addedEffects.union(removedEffects).intersection([.ids, .controls]).isEmpty {
            updateOptions(adding: added, removing: removed)
            updateRadioGroups(adding: added, removing: removed)
        }
        if DOMMutationRegistration.hasObservers {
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
        }
        if let document = nodeDocument, document.hidesNonces, isConnected {
            var connected = added
            while let node = connected.popLast() {
                node.hideNonce()
                if !node.storedChildren.isEmpty { connected.append(contentsOf: node.storedChildren) }
                if let shadow = node.shadowRoot { connected.append(shadow) }
            }
        }
    }

    // Options and radio inputs can change selection. An element with an
    // ID can also change which form owns a radio elsewhere in the document.
    private var isOptionOrInput: Bool { flags.contains(.isOptionOrInput) }

    @discardableResult
    private func detachChild(at index: Int) -> SubtreeEffects {
        let child = storedChildren[index]
        if DOMMutationRegistration.hasObservers {
            child.installTransientMutationRegistrations(from: self)
        }
        if DOMNodeIterator.hasIterators {
            prepareToRemove(child)
        }
        if DOMRange.hasLiveRanges {
            notifyRangesWillRemove(child, at: index)
        }
        storedChildren.remove(at: index)
        siblingCache = nil
        let effects = child.subtreeEffects()
        markChanged(affectingIDs: effects.contains(.ids), affectingNames: effects.contains(.names))
        child.clearTreeParent()
        if let state = activeDocumentState {
            state.didRemoveSubtree?(child)
            if !state.topLayerNodes.isEmpty { state.owner?.reconcileModalDialogs() }
        }
        // A replacement first removes its children. Clamp before the new text arrives.
        if tag == "textarea", valueState == nil { clampTextSelection() }
        return effects
    }

    /// Removes an immediate child and clears its parent pointer.
    @discardableResult
    public func remove(_ child: Node) -> Bool {
        guard let index = childIndex(of: child) else { return false }
        let previous = index > 0 ? storedChildren[index - 1] : nil
        let next = index + 1 < storedChildren.count ? storedChildren[index + 1] : nil
        let effects = detachChild(at: index)
        slotChildrenChanged()
        if !effects.intersection([.ids, .controls]).isEmpty {
            let removed = [child]
            updateOptions(adding: [], removing: removed)
            updateRadioGroups(adding: [], removing: removed)
        }
        if DOMMutationRegistration.hasObservers {
            queueMutation(
                DOMMutation(
                    type: .childList,
                    target: self,
                    removedNodes: [child],
                    previousSibling: previous,
                    nextSibling: next
                )
            )
        }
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
        let node = Node(
            tag: parts.localName,
            namespace: namespace ?? defaultNamespace,
            attributes: AttributeList(),
            domData: "",
            ownerDocumentState: ensureDocumentState()
        )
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
        updateAttributeReturningOld(name, value: value).changed
    }

    @discardableResult
    package func updateAttributeReturningOld(_ name: QualifiedName, value: DOMString?)
        -> (changed: Bool, oldValue: DOMString?)
    {
        let (changed, oldValue) = storedAttributes.update(dom: name, to: value)
        guard changed else { return (false, nil) }
        let isNullNS = name.namespace == nil
        let key = name.localName
        markChanged(
            affectingIDs: isNullNS && key == "id",
            affectingNames: isNullNS && namespace == .html
                && (key == "id" || (key == "name" && Self.isWindowNamedTag(tag)))
        )
        if isNullNS {
            switch key {
            case "slot":
                parent?.shadowRoot?.assignSlots()
            case "name":
                if tag == "slot" { root(composed: false).assignSlots() }
                if isHTMLDetails, self["open"] != nil { enforceExclusiveDetailsGroup() }
            case "async":
                if oldValue == nil { forceAsync = false }
            case "nonce":
                nonceOverride = nil
            case "open":
                if isHTMLDialog {
                    if value == nil {
                        clearModalState()
                        dialogState?.previouslyFocused = nil
                    } else if oldValue == nil {
                        recordDialogOpening()
                    }
                }
                if isHTMLDetails {
                    detailsOpenAttributeChanged(wasOpen: oldValue != nil)
                }
            case "popover":
                popoverAttributeChanged(from: oldValue?.text)
            case "id":
                inputAttributeChanged(key, presenceChanged: oldValue == nil || value == nil)
            default:
                break
            }
            if !explicitReferences.isEmpty { explicitReferences[key] = nil }
            if namespace == .html {
                if tag == "select" || tag == "option" {
                    selectionAttributeChanged(key, presenceChanged: oldValue == nil || value == nil)
                } else if tag == "input" {
                    if key != "id" {
                        inputAttributeChanged(key, presenceChanged: oldValue == nil || value == nil)
                    }
                }
            }
        }
        if DOMMutationRegistration.hasObservers {
            queueMutation(DOMMutation(type: .attributes, target: self, attribute: name, oldValue: oldValue))
        }
        if isNullNS, namespace == .html, tag == "input" {
            valueAttributeChanged(key, oldValue: oldValue?.text)
        }
        return (true, oldValue)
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
        guard !storedChildren.isEmpty else { return [] }
        var result: [Node] = []
        result.reserveCapacity(storedChildren.count)
        var pending: [Node] = []
        pending.reserveCapacity(storedChildren.count)
        var i = storedChildren.count
        while i > 0 {
            i -= 1
            pending.append(storedChildren[i])
        }
        while let node = pending.popLast() {
            result.append(node)
            let children = node.storedChildren
            if !children.isEmpty {
                var j = children.count
                while j > 0 {
                    j -= 1
                    pending.append(children[j])
                }
            }
        }
        return result
    }

    /// Visits every element descendant in document order without materializing
    /// an array of all descendants. The caller must not mutate the tree.
    package func forEachElementDescendant(_ body: (Node) -> Void) {
        var stack: [(children: [Node], index: Int)] = []
        var children = storedChildren
        var index = 0
        while true {
            if index < children.count {
                let child = children[index]
                index += 1
                if child.flags.contains(.isElement) {
                    body(child)
                    let grandchildren = child.storedChildren
                    if !grandchildren.isEmpty {
                        if index < children.count {
                            stack.append((children, index))
                        }
                        children = grandchildren
                        index = 0
                    }
                }
            } else if let frame = stack.popLast() {
                children = frame.children
                index = frame.index
            } else {
                break
            }
        }
    }

    /// Returns the first element descendant in document order matching `predicate`,
    /// without materializing the entire descendant array or copying flat child lists.
    package func firstElementDescendant(where predicate: (Node) -> Bool) -> Node? {
        var stack: [(children: [Node], index: Int)] = []
        var children = storedChildren
        var index = 0
        while true {
            if index < children.count {
                let child = children[index]
                index += 1
                if child.flags.contains(.isElement) {
                    if predicate(child) { return child }
                    let grandchildren = child.storedChildren
                    if !grandchildren.isEmpty {
                        if index < children.count {
                            stack.append((children, index))
                        }
                        children = grandchildren
                        index = 0
                    }
                }
            } else if let frame = stack.popLast() {
                children = frame.children
                index = frame.index
            } else {
                return nil
            }
        }
    }

    /// Returns all element descendants in document order matching `predicate`,
    /// skipping non-element nodes and avoiding copying flat child lists.
    package func matchingElementDescendants(where predicate: (Node) -> Bool) -> [Node] {
        var result: [Node] = []
        forEachElementDescendant { node in
            if predicate(node) { result.append(node) }
        }
        return result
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

    func appendElement(_ child: Node, at childIndex: Int) {
        guard child.isElement else { return }
        child.cachedElementIndex = elementIndices.count
        elementIndices.append(childIndex)
        if var counts = typeCounts {
            let key = NodeTypeKey(namespace: child.namespace, tag: child.tag)
            let position = counts[key, default: 0]
            child.cachedSameTypeIndex = position
            counts[key] = position + 1
            typeCounts = counts
        }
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
