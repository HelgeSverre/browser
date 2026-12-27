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
    static let webGL = schema([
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
    ])
}
