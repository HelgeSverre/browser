import CoreGraphics
import Foundation

// MARK: - Errors

/// Typed errors surfaced by an `AutomationBackend` and translated to CDP / WebDriver BiDi errors.
public enum AutomationError: Error, Sendable, Equatable {
    case targetNotFound(String)
    case frameNotFound(String)
    case userContextNotFound(String)
    case nodeNotFound(Int)
    case objectNotFound(String)
    case invalidParams(String)
    case unsupported(String)
    case evaluationFailed(String)
    case navigationFailed(String)
    case dialogNotOpen
    case internalError(String)

    /// JSON-RPC / CDP error code.
    public var cdpCode: Int {
        switch self {
        case .invalidParams, .userContextNotFound: -32602
        case .unsupported: -32601
        case .targetNotFound, .frameNotFound, .nodeNotFound, .objectNotFound, .dialogNotOpen: -32000
        case .evaluationFailed, .navigationFailed, .internalError: -32000
        }
    }

    /// W3C WebDriver BiDi error string.
    public var bidiError: String {
        switch self {
        case .targetNotFound, .frameNotFound: "no such frame"
        case .userContextNotFound: "no such user context"
        case .nodeNotFound: "no such node"
        case .objectNotFound: "no such handle"
        case .invalidParams: "invalid argument"
        case .unsupported: "unknown command"
        case .evaluationFailed: "javascript error"
        case .navigationFailed: "unknown error"
        case .dialogNotOpen: "no such alert"
        case .internalError: "unknown error"
        }
    }

    public var message: String {
        switch self {
        case .targetNotFound(let id): "Target not found: \(id)"
        case .frameNotFound(let id): "Frame not found: \(id)"
        case .userContextNotFound(let id): "Failed to find browser context for id \(id)"
        case .nodeNotFound(let id): "Node not found: \(id)"
        case .objectNotFound(let id): "Remote object not found: \(id)"
        case .invalidParams(let msg): msg
        case .unsupported(let msg): "Unsupported: \(msg)"
        case .evaluationFailed(let msg): msg
        case .navigationFailed(let msg): msg
        case .dialogNotOpen: "No JavaScript dialog is open"
        case .internalError(let msg): msg
        }
    }
}

// MARK: - Targets & Frames

public struct AutomationTargetInfo: Sendable, Equatable {
    public let id: String
    public let type: String
    public let title: String
    public let url: String
    public let attached: Bool
    public let openerId: String?
    public let browserContextId: String

    public init(
        id: String,
        type: String = "page",
        title: String,
        url: String,
        attached: Bool = false,
        openerId: String? = nil,
        browserContextId: String = "default"
    ) {
        self.id = id
        self.type = type
        self.title = title
        self.url = url
        self.attached = attached
        self.openerId = openerId
        self.browserContextId = browserContextId
    }
}

public struct AutomationFrameInfo: Sendable, Equatable {
    public let id: String
    public let parentId: String?
    public let loaderId: String?
    public let url: String
    public let name: String
    public let securityOrigin: String
    public let children: [AutomationFrameInfo]

    public init(
        id: String,
        parentId: String? = nil,
        loaderId: String? = nil,
        url: String,
        name: String = "",
        securityOrigin: String = "null",
        children: [AutomationFrameInfo] = []
    ) {
        self.id = id
        self.parentId = parentId
        self.loaderId = loaderId
        self.url = url
        self.name = name
        self.securityOrigin = securityOrigin
        self.children = children
    }
}

public struct AutomationNavigationEntry: Sendable, Equatable {
    public let id: Int
    public let url: String
    public let title: String

    public init(id: Int, url: String, title: String) {
        self.id = id
        self.url = url
        self.title = title
    }
}

public struct AutomationNavigationHistory: Sendable, Equatable {
    public let currentIndex: Int
    public let entries: [AutomationNavigationEntry]

    public init(currentIndex: Int, entries: [AutomationNavigationEntry]) {
        self.currentIndex = currentIndex
        self.entries = entries
    }
}

public struct AutomationNavigateResult: Sendable, Equatable {
    public let frameId: String
    public let loaderId: String
    public let url: String
    public let errorText: String?
    /// The response became a download, so the frame kept its document.
    public let isDownload: Bool

    public init(
        frameId: String,
        loaderId: String,
        url: String,
        errorText: String? = nil,
        isDownload: Bool = false
    ) {
        self.frameId = frameId
        self.loaderId = loaderId
        self.url = url
        self.errorText = errorText
        self.isDownload = isDownload
    }

    /// Chrome reports the navigation as aborted, because the frame keeps its document.
    package static func download(frameId: String, loaderId: String, url: URL) -> Self {
        Self(
            frameId: frameId,
            loaderId: loaderId,
            url: url.absoluteString,
            errorText: "net::ERR_ABORTED",
            isDownload: true
        )
    }
}

public enum AutomationWaitUntil: String, Sendable, Equatable {
    case none
    case interactive
    case complete
}

// MARK: - Layout, Screenshots & Window Bounds

public struct AutomationLayoutMetrics: Sendable, Equatable {
    public let viewportWidth: Double
    public let viewportHeight: Double
    public let contentWidth: Double
    public let contentHeight: Double
    public let scrollX: Double
    public let scrollY: Double
    public let scale: Double

    public init(
        viewportWidth: Double,
        viewportHeight: Double,
        contentWidth: Double,
        contentHeight: Double,
        scrollX: Double = 0,
        scrollY: Double = 0,
        scale: Double = 1
    ) {
        self.viewportWidth = viewportWidth
        self.viewportHeight = viewportHeight
        self.contentWidth = contentWidth
        self.contentHeight = contentHeight
        self.scrollX = scrollX
        self.scrollY = scrollY
        self.scale = scale
    }
}

public struct AutomationScreenshotOptions: Sendable, Equatable {
    public enum Format: String, Sendable, Equatable {
        case png
        case jpeg
    }

    public var format: Format
    public var quality: Int?
    public var fullPage: Bool
    public var clip: CGRect?
    public var scale: Double?

    public init(
        format: Format = .png,
        quality: Int? = nil,
        fullPage: Bool = false,
        clip: CGRect? = nil,
        scale: Double? = nil
    ) {
        self.format = format
        self.quality = quality
        self.fullPage = fullPage
        self.clip = clip
        self.scale = scale
    }
}

public struct AutomationWindowBounds: Sendable, Equatable {
    public var left: Int
    public var top: Int
    public var width: Int
    public var height: Int
    public var windowState: String

    public init(
        left: Int = 0,
        top: Int = 0,
        width: Int = 1280,
        height: Int = 800,
        windowState: String = "normal"
    ) {
        self.left = left
        self.top = top
        self.width = width
        self.height = height
        self.windowState = windowState
    }
}

// MARK: - Runtime & Scripts

public struct AutomationRemoteObject: Sendable, Equatable {
    public let type: String
    public let subtype: String?
    public let className: String?
    public let value: JSONValue?
    public let unserializableValue: String?
    public let description: String?
    public let objectId: String?

    public init(
        type: String,
        subtype: String? = nil,
        className: String? = nil,
        value: JSONValue? = nil,
        unserializableValue: String? = nil,
        description: String? = nil,
        objectId: String? = nil
    ) {
        self.type = type
        self.subtype = subtype
        self.className = className
        self.value = value
        self.unserializableValue = unserializableValue
        self.description = description
        self.objectId = objectId
    }

    public static let undefined = AutomationRemoteObject(type: "undefined")
    public static let null = AutomationRemoteObject(type: "object", subtype: "null", value: .null)
}

public struct AutomationCallArgument: Sendable, Equatable {
    public let value: JSONValue?
    public let unserializableValue: String?
    public let objectId: String?

    public init(value: JSONValue? = nil, unserializableValue: String? = nil, objectId: String? = nil) {
        self.value = value
        self.unserializableValue = unserializableValue
        self.objectId = objectId
    }
}

public struct AutomationPropertyDescriptor: Sendable, Equatable {
    public let name: String
    public let value: AutomationRemoteObject?
    public let writable: Bool
    public let configurable: Bool
    public let enumerable: Bool
    public let isOwn: Bool

    public init(
        name: String,
        value: AutomationRemoteObject?,
        writable: Bool = true,
        configurable: Bool = true,
        enumerable: Bool = true,
        isOwn: Bool = true
    ) {
        self.name = name
        self.value = value
        self.writable = writable
        self.configurable = configurable
        self.enumerable = enumerable
        self.isOwn = isOwn
    }
}

public struct AutomationExceptionDetails: Sendable, Equatable {
    public let text: String
    public let lineNumber: Int
    public let columnNumber: Int
    public let url: String?
    public let exception: AutomationRemoteObject?

    public init(
        text: String,
        lineNumber: Int = 0,
        columnNumber: Int = 0,
        url: String? = nil,
        exception: AutomationRemoteObject? = nil
    ) {
        self.text = text
        self.lineNumber = lineNumber
        self.columnNumber = columnNumber
        self.url = url
        self.exception = exception
    }
}

public struct AutomationEvalResult: Sendable, Equatable {
    public let result: AutomationRemoteObject
    public let exceptionDetails: AutomationExceptionDetails?

    public init(result: AutomationRemoteObject, exceptionDetails: AutomationExceptionDetails? = nil) {
        self.result = result
        self.exceptionDetails = exceptionDetails
    }
}

// MARK: - DOM & Box Model

public struct AutomationDOMNode: Sendable, Equatable {
    public let nodeId: Int
    public let backendNodeId: Int
    public let nodeType: Int
    public let nodeName: String
    public let localName: String
    public let nodeValue: String
    public let childNodeCount: Int
    public let children: [AutomationDOMNode]?
    public let attributes: [String]
    public let documentURL: String?
    public let frameId: String?

    public init(
        nodeId: Int,
        backendNodeId: Int,
        nodeType: Int,
        nodeName: String,
        localName: String,
        nodeValue: String,
        childNodeCount: Int,
        children: [AutomationDOMNode]? = nil,
        attributes: [String] = [],
        documentURL: String? = nil,
        frameId: String? = nil
    ) {
        self.nodeId = nodeId
        self.backendNodeId = backendNodeId
        self.nodeType = nodeType
        self.nodeName = nodeName
        self.localName = localName
        self.nodeValue = nodeValue
        self.childNodeCount = childNodeCount
        self.children = children
        self.attributes = attributes
        self.documentURL = documentURL
        self.frameId = frameId
    }
}

public struct AutomationBoxModel: Sendable, Equatable {
    /// 8-element `[x1, y1, x2, y2, x3, y3, x4, y4]` quads in CSS pixels.
    public let content: [Double]
    public let padding: [Double]
    public let border: [Double]
    public let margin: [Double]
    public let width: Int
    public let height: Int

    public init(
        content: [Double],
        padding: [Double],
        border: [Double],
        margin: [Double],
        width: Int,
        height: Int
    ) {
        self.content = content
        self.padding = padding
        self.border = border
        self.margin = margin
        self.width = width
        self.height = height
    }

    public static func fromRect(_ rect: CGRect) -> AutomationBoxModel {
        let quad = [
            Double(rect.minX), Double(rect.minY),
            Double(rect.maxX), Double(rect.minY),
            Double(rect.maxX), Double(rect.maxY),
            Double(rect.minX), Double(rect.maxY),
        ]
        return AutomationBoxModel(
            content: quad,
            padding: quad,
            border: quad,
            margin: quad,
            width: Int(rect.width.rounded()),
            height: Int(rect.height.rounded())
        )
    }
}

public enum AutomationNodeLocator: Sendable, Equatable {
    case css(String)
    case xpath(String)
    case innerText(String, ignoreCase: Bool, matchType: String)
    case accessibility(name: String?, role: String?)
}

// MARK: - Accessibility

public struct AutomationAXProperty: Sendable, Equatable {
    public let name: String
    public let type: String
    public let value: JSONValue

    public init(name: String, type: String, value: JSONValue) {
        self.name = name
        self.type = type
        self.value = value
    }
}

public struct AutomationAXNode: Sendable, Equatable {
    public let nodeId: String
    public let ignored: Bool
    public let ignoredReasons: [AutomationAXProperty]
    public let role: String
    public let name: String?
    public let nameSource: String?
    public let description: String?
    public let value: String?
    public let properties: [AutomationAXProperty]
    public let parentId: String?
    public let childIds: [String]
    public let backendDOMNodeId: Int?
    public let frameId: String?

    public init(
        nodeId: String,
        ignored: Bool = false,
        ignoredReasons: [AutomationAXProperty] = [],
        role: String,
        name: String? = nil,
        nameSource: String? = nil,
        description: String? = nil,
        value: String? = nil,
        properties: [AutomationAXProperty] = [],
        parentId: String? = nil,
        childIds: [String] = [],
        backendDOMNodeId: Int? = nil,
        frameId: String? = nil
    ) {
        self.nodeId = nodeId
        self.ignored = ignored
        self.ignoredReasons = ignoredReasons
        self.role = role
        self.name = name
        self.nameSource = nameSource
        self.description = description
        self.value = value
        self.properties = properties
        self.parentId = parentId
        self.childIds = childIds
        self.backendDOMNodeId = backendDOMNodeId
        self.frameId = frameId
    }
}

// MARK: - Input

public struct AutomationModifiers: OptionSet, Sendable, Equatable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    /// Matches CDP modifier bitmask: Alt=1, Ctrl=2, Meta/Command=4, Shift=8.
    public static let alt = AutomationModifiers(rawValue: 1)
    public static let control = AutomationModifiers(rawValue: 2)
    public static let meta = AutomationModifiers(rawValue: 4)
    public static let shift = AutomationModifiers(rawValue: 8)
}

public struct AutomationMouseEvent: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case moved = "mouseMoved"
        case pressed = "mousePressed"
        case released = "mouseReleased"
        case wheel = "mouseWheel"
    }

    public var kind: Kind
    public var x: Double
    public var y: Double
    public var button: String
    public var buttons: Int
    public var clickCount: Int
    public var deltaX: Double
    public var deltaY: Double
    public var modifiers: AutomationModifiers

    public init(
        kind: Kind,
        x: Double,
        y: Double,
        button: String = "none",
        buttons: Int = 0,
        clickCount: Int = 1,
        deltaX: Double = 0,
        deltaY: Double = 0,
        modifiers: AutomationModifiers = []
    ) {
        self.kind = kind
        self.x = x
        self.y = y
        self.button = button
        self.buttons = buttons
        self.clickCount = clickCount
        self.deltaX = deltaX
        self.deltaY = deltaY
        self.modifiers = modifiers
    }
}

public struct AutomationKeyEvent: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case rawKeyDown
        case keyDown
        case keyUp
        case char
    }

    public var kind: Kind
    public var key: String
    public var code: String
    public var text: String
    public var windowsVirtualKeyCode: Int
    public var modifiers: AutomationModifiers
    public var isRepeat: Bool

    public init(
        kind: Kind,
        key: String = "",
        code: String = "",
        text: String = "",
        windowsVirtualKeyCode: Int = 0,
        modifiers: AutomationModifiers = [],
        isRepeat: Bool = false
    ) {
        self.kind = kind
        self.key = key
        self.code = code
        self.text = text
        self.windowsVirtualKeyCode = windowsVirtualKeyCode
        self.modifiers = modifiers
        self.isRepeat = isRepeat
    }
}

// MARK: - Emulation, Cookies, Network, Console & Dialogs

public struct AutomationViewportOverride: Sendable, Equatable {
    public var width: Int
    public var height: Int
    public var deviceScaleFactor: Double
    public var mobile: Bool

    public init(width: Int, height: Int, deviceScaleFactor: Double = 1, mobile: Bool = false) {
        self.width = width
        self.height = height
        self.deviceScaleFactor = deviceScaleFactor
        self.mobile = mobile
    }
}

public struct AutomationEmulatedMedia: Sendable, Equatable {
    public var media: String?
    public var features: [String: String]

    public init(media: String? = nil, features: [String: String] = [:]) {
        self.media = media
        self.features = features
    }
}

public struct AutomationGeolocation: Sendable, Equatable {
    public var latitude: Double
    public var longitude: Double
    public var accuracy: Double

    public init(latitude: Double, longitude: Double, accuracy: Double = 1) {
        self.latitude = latitude
        self.longitude = longitude
        self.accuracy = accuracy
    }
}

public struct AutomationCookie: Sendable, Equatable {
    public var name: String
    public var value: String
    public var domain: String
    public var path: String
    public var expires: Double
    public var httpOnly: Bool
    public var secure: Bool
    public var session: Bool
    public var sameSite: String?

    public init(
        name: String,
        value: String,
        domain: String,
        path: String = "/",
        expires: Double = -1,
        httpOnly: Bool = false,
        secure: Bool = false,
        session: Bool = true,
        sameSite: String? = nil
    ) {
        self.name = name
        self.value = value
        self.domain = domain
        self.path = path
        self.expires = expires
        self.httpOnly = httpOnly
        self.secure = secure
        self.session = session
        self.sameSite = sameSite
    }
}

public struct AutomationConsoleMessage: Sendable, Equatable {
    public let level: String
    public let text: String
    public let timestamp: Double
    public let url: String?
    public let line: Int
    public let column: Int
    public let args: [AutomationRemoteObject]
    public let source: String

    public init(
        level: String,
        text: String,
        timestamp: Double,
        url: String? = nil,
        line: Int = 0,
        column: Int = 0,
        args: [AutomationRemoteObject] = [],
        source: String = "console-api"
    ) {
        self.level = level
        self.text = text
        self.timestamp = timestamp
        self.url = url
        self.line = line
        self.column = column
        self.args = args
        self.source = source
    }
}

public struct AutomationNetworkRecord: Sendable, Equatable {
    /// The number of a request in the log of its page. Request IDs are `<target>.<number>`.
    package static func number(_ requestId: String) -> UInt64? {
        requestId.split(separator: ".").last.flatMap { UInt64($0) }
    }

    public let requestId: String
    public let frameId: String
    public let url: String
    public let method: String
    public let resourceType: String
    public let timestamp: Double
    public let requestHeaders: [String: String]
    public let status: Int?
    public let statusText: String?
    public let responseHeaders: [String: String]
    public let mimeType: String?
    public let encodedDataLength: Int
    public let errorText: String?

    public init(
        requestId: String,
        frameId: String,
        url: String,
        method: String,
        resourceType: String = "Other",
        timestamp: Double,
        requestHeaders: [String: String] = [:],
        status: Int? = nil,
        statusText: String? = nil,
        responseHeaders: [String: String] = [:],
        mimeType: String? = nil,
        encodedDataLength: Int = 0,
        errorText: String? = nil
    ) {
        self.requestId = requestId
        self.frameId = frameId
        self.url = url
        self.method = method
        self.resourceType = resourceType
        self.timestamp = timestamp
        self.requestHeaders = requestHeaders
        self.status = status
        self.statusText = statusText
        self.responseHeaders = responseHeaders
        self.mimeType = mimeType
        self.encodedDataLength = encodedDataLength
        self.errorText = errorText
    }
}

public struct AutomationDialog: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case alert
        case confirm
        case prompt
        case beforeunload
    }

    public let kind: Kind
    public let message: String
    public let defaultPrompt: String
    public let url: String

    public init(kind: Kind, message: String, defaultPrompt: String = "", url: String = "") {
        self.kind = kind
        self.message = message
        self.defaultPrompt = defaultPrompt
        self.url = url
    }
}

// MARK: - Asynchronous Events

public enum AutomationEvent: Sendable, Equatable {
    case targetCreated(AutomationTargetInfo)
    case targetDestroyed(targetId: String)
    case targetInfoChanged(AutomationTargetInfo)
    case navigationStarted(targetId: String, frameId: String, url: String, navigationId: String)
    case frameNavigated(targetId: String, frame: AutomationFrameInfo)
    case domContentLoaded(targetId: String, frameId: String, url: String, timestamp: Double)
    case loadEventFired(targetId: String, frameId: String, url: String, timestamp: Double)
    case lifecycleEvent(targetId: String, frameId: String, loaderId: String, name: String, timestamp: Double)
    case executionContextCreated(
        targetId: String,
        contextId: Int,
        frameId: String,
        origin: String,
        name: String
    )
    case executionContextDestroyed(targetId: String, contextId: Int)
    case consoleMessage(targetId: String, message: AutomationConsoleMessage)
    case exceptionThrown(targetId: String, timestamp: Double, details: AutomationExceptionDetails)
    case networkRequestWillBeSent(targetId: String, record: AutomationNetworkRecord)
    case networkResponseReceived(targetId: String, record: AutomationNetworkRecord)
    case networkLoadingFinished(
        targetId: String,
        requestId: String,
        timestamp: Double,
        encodedDataLength: Int
    )
    case networkLoadingFailed(targetId: String, requestId: String, timestamp: Double, errorText: String)
    case dialogOpening(targetId: String, dialog: AutomationDialog)
    case dialogClosed(targetId: String, accepted: Bool, userInput: String?)
    /// `navigationId` names the navigation that led to the file, if a client can know it.
    case downloadStarted(
        targetId: String,
        frameId: String,
        navigationId: String?,
        id: String,
        url: String,
        filename: String
    )
    case downloadChanged(AutomationDownload)
}
