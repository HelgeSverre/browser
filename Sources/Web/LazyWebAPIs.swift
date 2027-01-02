import JavaScript

/// Process-wide immutable key tables for lazily installed Web IDL interfaces and globals.
/// Order within each schema matches the original eager installation order so
/// `Object.getOwnPropertyNames(window)` and `Navigator.prototype` order remain identical.
enum LazyWebAPIs {
    private static func schema(_ names: [String]) -> JSLazyPropertySchema {
        JSLazyPropertySchema(names.map { JSString($0) })
    }

    // MARK: - WebGlobals (Window + Worker)

    static let crypto = schema(["Crypto", "crypto"])
    static let subtleCrypto = schema(["CryptoKey", "SubtleCrypto"])
    static let cacheStorage = schema(["Cache", "CacheStorage", "caches"])
    static let scheduler = schema([
        "TaskPriorityChangeEvent",
        "TaskSignal",
        "TaskController",
        "Scheduler",
        "scheduler",
    ])
    static let fileReader = schema(["FileReader"])
    static let fileReaderWorker = schema(["FileReaderSync", "FileReader"])
    static let indexedDB = schema([
        "IDBVersionChangeEvent",
        "IDBKeyRange",
        "IDBRecord",
        "IDBRequest",
        "IDBOpenDBRequest",
        "IDBDatabase",
        "IDBTransaction",
        "IDBObjectStore",
        "IDBIndex",
        "IDBCursor",
        "IDBCursorWithValue",
        "IDBFactory",
        "indexedDB",
    ])
    static let notifications = schema(["Notification"])
    static let speechSynthesis = schema([
        "SpeechSynthesisVoice",
        "SpeechSynthesisEvent",
        "SpeechSynthesisErrorEvent",
        "SpeechSynthesisUtterance",
        "SpeechSynthesis",
        "speechSynthesis",
    ])

    // MARK: - Navigator sub-interfaces

    static let navigatorUAData = schema(["NavigatorUAData"])
    static let permissions = schema(["PermissionStatus", "Permissions"])
    static let locks = schema(["Lock", "LockManager"])
    static let storageManager = schema([
        "FileSystemHandle",
        "FileSystemDirectoryHandle",
        "FileSystemFileHandle",
        "FileSystemWritableFileStream",
        "StorageManager",
    ])
    static let mediaCapabilities = schema(["MediaCapabilities"])
    static let plugins = schema(["Plugin", "MimeType", "PluginArray", "MimeTypeArray"])
    static let insecureGeolocation = schema(["GeolocationPositionError", "Geolocation"])
    static let geolocation = schema([
        "GeolocationPositionError",
        "GeolocationCoordinates",
        "GeolocationPosition",
        "Geolocation",
    ])
    static let userActivation = schema(["UserActivation"])

    // MARK: - Window subsystems

    static let popStateEvent = schema(["PopStateEvent"])
    static let history = schema(["History", "history"])
    static let navigation = schema([
        "NavigationHistoryEntry",
        "NavigationDestination",
        "NavigateEvent",
        "NavigationCurrentEntryChangeEvent",
        "NavigationTransition",
        "NavigationPrecommitController",
        "NavigationActivation",
        "Navigation",
        "navigation",
    ])
    static let mediaSource = schema([
        "MediaSource",
        "SourceBuffer",
        "SourceBufferList",
    ])
    static let gamepads = schema([
        "Gamepad",
        "GamepadButton",
        "GamepadEvent",
    ])
    static let midi = schema([
        "MIDIAccess", "MIDIInputMap", "MIDIOutputMap", "MIDIPort", "MIDIInput", "MIDIOutput",
        "MIDIConnectionEvent", "MIDIMessageEvent",
    ])
    static let mediaSession = schema([
        "MediaMetadata",
        "MediaSession",
    ])
    static let mediaStreams = schema([
        "MediaStreamTrack",
        "MediaStream",
    ])
    static let mediaStreamsWithError = schema([
        "OverconstrainedError",
        "MediaStreamTrack",
        "MediaStream",
    ])
    static let mediaStreamTrackEvent = schema(["MediaStreamTrackEvent"])
    static let canvasCapture = schema(["CanvasCaptureMediaStreamTrack"])
    static let audioWorklet = schema(["Worklet", "AudioWorklet", "AudioWorkletNode"])
    static let webAudio = schema([
        "AudioBuffer",
        "PeriodicWave",
        "OfflineAudioCompletionEvent",
        "AudioSinkInfo",
        "AudioParam",
        "AudioListener",
        "AudioNode",
        "AudioScheduledSourceNode",
        "AudioDestinationNode",
        "MediaStreamAudioDestinationNode",
        "MediaElementAudioSourceNode",
        "MediaStreamAudioSourceNode",
        "GainNode",
        "ChannelMergerNode",
        "ConstantSourceNode",
        "OscillatorNode",
        "AudioBufferSourceNode",
        "ChannelSplitterNode",
        "DynamicsCompressorNode",
        "BiquadFilterNode",
        "IIRFilterNode",
        "AnalyserNode",
        "WaveShaperNode",
        "DelayNode",
        "StereoPannerNode",
        "PannerNode",
        "ConvolverNode",
        "BaseAudioContext",
        "AudioContext",
        "OfflineAudioContext",
    ])
    static let mediaDevices = schema([
        "MediaDeviceInfo",
        "InputDeviceInfo",
        "MediaDevices",
    ])
    static let cookieStore = schema([
        "CookieChangeEvent",
        "CookieStore",
        "cookieStore",
    ])
    static let clipboard = schema([
        "ClipboardItem",
        "ClipboardChangeEvent",
        "Clipboard",
    ])
    static let wakeLock = schema([
        "WakeLockSentinel",
        "WakeLock",
    ])
    static let domParser = schema([
        "XMLSerializer",
        "DOMParser",
    ])
    static let textTracks = schema([
        "TextTrackCue",
        "VTTCue",
        "VTTRegion",
        "TextTrackCueList",
        "TextTrack",
        "TextTrackList",
    ])
    static let screen = schema([
        "ScreenOrientation",
        "Screen",
        "screen",
    ])
    static let webRTC = schema([
        "RTCSessionDescription",
        "RTCIceCandidate",
        "RTCPeerConnectionIceEvent",
        "RTCPeerConnectionIceErrorEvent",
        "RTCDataChannel",
        "RTCIceTransport",
        "RTCDtlsTransport",
        "RTCSctpTransport",
        "RTCDataChannelEvent",
        "RTCTrackEvent",
        "RTCDTMFToneChangeEvent",
        "RTCDTMFSender",
        "RTCRtpSender",
        "RTCRtpReceiver",
        "RTCRtpTransceiver",
        "RTCStatsReport",
        "RTCCertificate",
        "RTCErrorEvent",
        "RTCPeerConnection",
    ])
    static let webRTCWithError = schema([
        "RTCSessionDescription",
        "RTCIceCandidate",
        "RTCPeerConnectionIceEvent",
        "RTCPeerConnectionIceErrorEvent",
        "RTCDataChannel",
        "RTCIceTransport",
        "RTCDtlsTransport",
        "RTCSctpTransport",
        "RTCDataChannelEvent",
        "RTCTrackEvent",
        "RTCDTMFToneChangeEvent",
        "RTCDTMFSender",
        "RTCRtpSender",
        "RTCRtpReceiver",
        "RTCRtpTransceiver",
        "RTCStatsReport",
        "RTCCertificate",
        "RTCError",
        "RTCErrorEvent",
        "RTCPeerConnection",
    ])
    static let webGLNames = [
        "WebGLObject",
        "WebGLBuffer",
        "WebGLFramebuffer",
        "WebGLProgram",
        "WebGLRenderbuffer",
        "WebGLShader",
        "WebGLTexture",
        "WebGLUniformLocation",
        "WebGLActiveInfo",
        "WebGLShaderPrecisionFormat",
        "WebGLVertexArrayObject",
        "WebGLQuery",
        "WebGLSampler",
        "WebGLSync",
        "WebGLTransformFeedback",
        "WebGLRenderingContext",
        "WebGL2RenderingContext",
    ]
    static let webGL = schema(webGLNames)
    static let canvasWindowNames =
        ["Path2D", "ImageData"] + webGLNames
        + [
            "TextMetrics",
            "CanvasPattern",
            "CanvasGradient",
            "CanvasRenderingContext2D",
            "OffscreenCanvasRenderingContext2D",
            "ImageBitmapRenderingContext",
            "OffscreenCanvas",
        ]

    // MARK: - Core ScriptBridge / WebGlobals subsystems

    /// A lazy global schema paired with its ordered names so Web code can dispatch
    /// by index without accessing `JSLazyPropertySchema.keys` across modules.
    struct Group {
        let names: [String]
        let schema: JSLazyPropertySchema

        init(_ names: [String]) {
            self.names = names
            self.schema = JSLazyPropertySchema(names.map { JSString($0) })
        }

        subscript(_ index: Int) -> String { names[index] }
    }

    static let webAssembly = schema(["WebAssembly"])
    static let domMatrixWindow = Group([
        "DOMMatrixReadOnly",
        "DOMMatrix",
        "SVGMatrix",
        "WebKitCSSMatrix",
    ])
    static let domMatrixWorker = Group([
        "DOMMatrixReadOnly",
        "DOMMatrix",
    ])
    static let reporting = Group([
        "ReportBody",
        "CSPViolationReportBody",
        "Report",
        "ReportingObserver",
    ])
    static let svgValues = [
        "SVGNumber", "SVGLength", "SVGAngle", "SVGTransform", "SVGPreserveAspectRatio", "SVGUnitTypes",
        "SVGLengthList", "SVGNumberList", "SVGPointList", "SVGTransformList", "SVGStringList",
        "SVGAnimatedString", "SVGAnimatedNumber", "SVGAnimatedInteger", "SVGAnimatedBoolean",
        "SVGAnimatedEnumeration",
        "SVGAnimatedLength", "SVGAnimatedAngle", "SVGAnimatedLengthList", "SVGAnimatedNumberList",
        "SVGAnimatedTransformList", "SVGAnimatedRect", "SVGAnimatedPreserveAspectRatio",
    ]
    static let streams = schema([
        "CountQueuingStrategy",
        "ByteLengthQueuingStrategy",
        "ReadableStreamDefaultController",
        "ReadableStreamBYOBRequest",
        "ReadableByteStreamController",
        "ReadableStream",
        "ReadableStreamDefaultReader",
        "ReadableStreamBYOBReader",
        "WritableStreamDefaultController",
        "WritableStream",
        "WritableStreamDefaultWriter",
        "TransformStreamDefaultController",
        "TransformStream",
        "CompressionStream",
        "DecompressionStream",
    ])
    static let textEncodingStreams = schema([
        "TextEncoderStream",
        "TextDecoderStream",
    ])
    static let animations = Group([
        "AnimationEffect",
        "KeyframeEffect",
        "Animation",
        "CSSAnimation",
        "CSSTransition",
    ])
    static let performanceWindow = Group([
        "PerformanceEntry",
        "PerformanceMeasure",
        "PerformanceMark",
        "PerformanceServerTiming",
        "PerformanceResourceTiming",
        "PerformanceNavigationTiming",
        "PerformancePaintTiming",
        "VisibilityStateEntry",
        "PerformanceEventTiming",
        "LargestContentfulPaint",
        "Performance",
        "performance",
        "PerformanceTiming",
        "PerformanceNavigation",
        "EventCounts",
        "PerformanceObserver",
        "PerformanceObserverEntryList",
    ])
    static let performanceWorker = Group([
        "PerformanceEntry",
        "PerformanceMeasure",
        "PerformanceMark",
        "PerformanceServerTiming",
        "PerformanceResourceTiming",
        "Performance",
        "performance",
        "PerformanceObserver",
        "PerformanceObserverEntryList",
    ])
    static let windowEvents = Group([
        "FormDataEvent",
        "SubmitEvent",
        "HashChangeEvent",
        "StorageEvent",
        "DataTransferItem",
        "DataTransferItemList",
        "DataTransfer",
        "ClipboardEvent",
        "UIEvent",
        "FocusEvent",
        "CompositionEvent",
        "KeyboardEvent",
        "InputEvent",
        "MouseEvent",
        "DragEvent",
        "PointerEvent",
        "WheelEvent",
        "AnimationEvent",
        "TransitionEvent",
        "AnimationPlaybackEvent",
        "MediaQueryListEvent",
        "ToggleEvent",
        "CommandEvent",
        "WebGLContextEvent",
        "PageTransitionEvent",
        "PageSwapEvent",
        "PageRevealEvent",
        "BeforeUnloadEvent",
    ])
    static let cssStyleDeclaration = schema(["CSSStyleDeclaration"])
    static let cssRules = Group([
        "CSSRule",
        "CSSGroupingRule",
        "CSSStyleRule",
        "CSSNestedDeclarations",
        "CSSFontFaceDescriptors",
        "CSSFontFaceRule",
        "CSSFontFeatureValuesMap",
        "CSSFontFeatureValuesRule",
        "CSSCounterStyleRule",
        "CSSPageRule",
        "CSSMarginRule",
        "CSSLayerBlockRule",
        "CSSScopeRule",
        "CSSStartingStyleRule",
        "CSSPositionTryDescriptors",
        "CSSPositionTryRule",
        "CSSNamespaceRule",
        "CSSLayerStatementRule",
        "CSSPropertyRule",
        "MediaList",
        "CSSConditionRule",
        "CSSSupportsRule",
        "CSSMediaRule",
        "CSSImportRule",
        "CSSContainerRule",
        "CSSKeyframeRule",
        "CSSKeyframesRule",
        "CSSRuleList",
        "StyleSheetList",
    ])
    static let cssAndStyleSheets = Group([
        "CSS",
        "CSSStyleValue",
        "CSSKeywordValue",
        "CSSImageValue",
        "CSSNumericValue",
        "CSSUnitValue",
        "CSSMathValue",
        "CSSMathSum",
        "CSSMathProduct",
        "CSSMathNegate",
        "CSSMathInvert",
        "CSSMathMin",
        "CSSMathMax",
        "CSSMathClamp",
        "CSSNumericArray",
        "CSSUnparsedValue",
        "CSSVariableReferenceValue",
        "CSSTransformValue",
        "CSSTransformComponent",
        "CSSTranslate",
        "CSSRotate",
        "CSSScale",
        "CSSSkew",
        "CSSSkewX",
        "CSSSkewY",
        "CSSPerspective",
        "CSSMatrixComponent",
        "CSSPositionValue",
        "CSSColorValue",
        "CSSColor",
        "CSSRGB",
        "CSSHSL",
        "CSSHWB",
        "CSSLab",
        "CSSLCH",
        "CSSOKLab",
        "CSSOKLCH",
        "Highlight",
        "HighlightRegistry",
        "StyleSheet",
        "CSSStyleSheet",
    ])
    static let stylePropertyMaps = Group([
        "StylePropertyMapReadOnly",
        "StylePropertyMap",
    ])
    static let tokenList = schema(["DOMTokenList"])
    static let timeRanges = schema(["TimeRanges"])
    static let mediaError = schema(["MediaError"])
    static let videoPlaybackQuality = schema(["VideoPlaybackQuality"])
    static let pip = Group([
        "PictureInPictureWindow",
        "PictureInPictureEvent",
    ])
    static let styleAndMedia = Group(
        ["CSSStyleDeclaration"]
            + cssRules.names
            + cssAndStyleSheets.names
            + stylePropertyMaps.names
            + ["DOMTokenList", "TimeRanges", "MediaError", "VideoPlaybackQuality"]
            + pip.names
    )
    static let fetchExtras = Group([
        "WebSocket",
        "EventSource",
        "XMLHttpRequestEventTarget",
        "XMLHttpRequestUpload",
        "XMLHttpRequest",
    ])
}

extension JSContext {
    /// Installs a host interface prototype and constructor onto a detached staging object
    /// so lazy creation triggered while wrapping a host object never overwrites or
    /// resurrects a deleted or redefined global binding.
    func makeLazyHostInterface(
        _ name: String,
        length: Int = 0,
        inheriting parent: JSObject? = nil,
        configure: (JSHostInterface) -> Void = { _ in }
    ) -> JSObject {
        let staging = (try? makeObject()) ?? makeHostObject(prototype: globalObject)
        let interface = installHostInterface(
            name,
            length: length,
            inheriting: parent,
            on: staging
        ) { _, _ in
            throw JSError.type("\(name) cannot be constructed directly")
        }
        configure(interface)
        return interface.prototype
    }

    /// Variant for constructible lazy host interfaces built on a detached staging object.
    func makeLazyHostInterface(
        _ name: String,
        length: Int,
        inheriting parent: JSObject? = nil,
        initialize: @escaping (JSObject, [JSValue]) throws -> Void
    ) -> JSHostInterface {
        let staging = (try? makeObject()) ?? makeHostObject(prototype: globalObject)
        return installHostInterface(
            name,
            length: length,
            inheriting: parent,
            on: staging,
            initialize: initialize
        )
    }

    /// Exposes a lazily built interface's constructor on the global object.
    /// Only call from inside a `defineLazyGlobals` installer so deleted or
    /// redefined globals are never overwritten.
    func exposeLazyGlobal(_ name: String, for prototype: JSObject) {
        installGlobalAlias(name, for: prototype)
    }
}
