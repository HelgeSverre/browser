public enum WebAssemblyStreamingError: Error {
    case alreadyFinished
}

/// Feed each chunk once, then finish at EOF. A failure ends this stream.
/// Retain the module bytes for data ranges, respecting any caller-specified size limit.
public struct WebAssemblyStreamingDecoder: Sendable {
    private var bytes: [UInt8] = []
    private var framing: ModuleFraming
    private var pending: WebAssemblySection?
    private var validation: ModuleValidation
    private var terminalError: (any Error)?

    public var validatedFunctionCount: Int { validation.functions.count }

    public init(
        limits: WebAssemblyDecodingLimits = .default,
        validationLimits: WebAssemblyValidationLimits = .init(),
        isCancelled: @escaping @Sendable () -> Bool = { Task.isCancelled }
    ) {
        framing = ModuleFraming(limits: limits)
        validation = ModuleValidation(limits: limits, budget: validationLimits, isCancelled: isCancelled)
    }

    public mutating func append(_ chunk: some Collection<UInt8>) throws {
        if let terminalError { throw terminalError }
        do {
            if validation.isCancelled() { throw CancellationError() }
            let (size, overflow) = bytes.count.addingReportingOverflow(chunk.count)
            if overflow {
                throw WebAssemblyBinaryError.moduleSizeExceedsLimit(
                    actual: .max,
                    limit: framing.limits.maximumModuleSize
                )
            }
            try framing.checkSize(size)
            try validation.checkLimits()
            bytes.append(contentsOf: chunk)
            while true {
                if pending == nil { pending = try framing.readSection(in: bytes, final: false) }
                guard let section = pending else { break }
                let complete = section.payloadRange.upperBound <= bytes.count
                if complete || section.id == .code {
                    try validation.consume(section, in: bytes)
                }
                guard complete else { break }
                pending = nil
            }
        } catch {
            terminalError = error
            throw error
        }
    }

    public mutating func finish() throws -> WebAssemblyValidatedModule {
        try append([])
        terminalError = WebAssemblyStreamingError.alreadyFinished
        _ = try framing.readSection(in: bytes, final: true)
        return try validation.finish(module: WebAssemblyModule(bytes: bytes, framing: framing))
    }
}
