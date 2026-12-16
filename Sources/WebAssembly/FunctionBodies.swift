public enum WebAssemblyFunctionBodyError: Error, Sendable, Equatable {
    case functionAndCodeCountMismatch(functionCount: Int, codeCount: Int)
    case bodySizeExceedsRemaining(expected: Int, remaining: Int)
    case localCountExceedsLimit(actual: UInt64, limit: Int)
    case totalLocalCountOverflow(actual: UInt64)
}

public struct WebAssemblyLocalRun: Sendable, Equatable {
    public let count: UInt32
    public let type: WebAssemblyValueType
}

public struct WebAssemblyFunctionBody: Sendable, Equatable {
    private let parameters: [WebAssemblyValueType]
    public let locals: [WebAssemblyLocalRun]
    private let localRunEnds: [UInt32]
    public let expressionRange: Range<Int>
    public let localCount: UInt64

    public var parameterCount: Int { parameters.count }

    /// Looks up a parameter by its parameter-space index.
    public func parameter(at index: UInt32) -> WebAssemblyValueType? {
        guard let index = Int(exactly: index), parameters.indices.contains(index) else { return nil }
        return parameters[index]
    }

    /// Looks up a declared local by its local-space index, excluding parameters.
    public func local(at index: UInt32) -> WebAssemblyValueType? {
        guard index < localCount else { return nil }
        // Zero-length runs can have the same exclusive end as their predecessor.
        var lower = 0
        var upper = localRunEnds.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if index < localRunEnds[middle] {
                upper = middle
            } else {
                lower = middle + 1
            }
        }
        return locals[lower].type
    }

    /// Looks up a local index in the combined parameter and declared-local space.
    public func valueType(at index: UInt32) -> WebAssemblyValueType? {
        let index = UInt64(index)
        let parameterCount = UInt64(parameters.count)
        if index < parameterCount { return parameters[Int(index)] }
        guard let localIndex = UInt32(exactly: index - parameterCount) else { return nil }
        return local(at: localIndex)
    }

    init(
        parameters: [WebAssemblyValueType],
        locals: [WebAssemblyLocalRun],
        expressionRange: Range<Int>,
        localCount: UInt64
    ) {
        self.parameters = parameters
        self.locals = locals
        var end: UInt32 = 0
        localRunEnds = locals.map { run in
            end += run.count
            return end
        }
        self.expressionRange = expressionRange
        self.localCount = localCount
    }
}

public struct WebAssemblyFunctionBodies: Sendable, Equatable {
    public let functions: [WebAssemblyFunctionBody]
}

extension WebAssemblyModule {
    /// Decodes defined function bodies without copying their instruction bytes.
    public func decodeFunctionBodies(
        using declarations: WebAssemblyDeclarations
    ) throws -> WebAssemblyFunctionBodies {
        var functions: [WebAssemblyFunctionBody] = []
        for section in sections where section.id == .code {
            var reader = BinaryReader(bytes: bytes, range: section.payloadRange)
            let count = Int(try reader.readUnsignedLEB32(or: .truncatedSectionContents))
            guard count <= limits.maximumVectorLength else {
                throw WebAssemblyBinaryError.vectorLengthExceedsLimit(
                    actual: count,
                    limit: limits.maximumVectorLength
                )
            }
            guard count <= reader.remaining else { throw WebAssemblyBinaryError.truncatedSectionContents }
            guard count == declarations.definedFunctionTypeIndices.count else {
                throw WebAssemblyFunctionBodyError.functionAndCodeCountMismatch(
                    functionCount: declarations.definedFunctionTypeIndices.count,
                    codeCount: count
                )
            }
            functions.reserveCapacity(count)
            for typeIndex in declarations.definedFunctionTypeIndices {
                guard let typeIndex = Int(exactly: typeIndex),
                    declarations.functionTypes.indices.contains(typeIndex)
                else {
                    throw WebAssemblyBinaryError.invalidTypeIndex(typeIndex)
                }
                functions.append(
                    try reader.readFunctionBody(
                        parameters: declarations.functionTypes[typeIndex].parameters,
                        typeCount: declarations.functionTypes.count,
                        limits: limits
                    )
                )
            }
            guard reader.isAtEnd else {
                throw WebAssemblyBinaryError.sectionPayloadHasTrailingBytes(section.id)
            }
        }
        guard functions.count == declarations.definedFunctionTypeIndices.count else {
            throw WebAssemblyFunctionBodyError.functionAndCodeCountMismatch(
                functionCount: declarations.definedFunctionTypeIndices.count,
                codeCount: functions.count
            )
        }
        return WebAssemblyFunctionBodies(functions: functions)
    }
}

extension BinaryReader {
    fileprivate mutating func readFunctionBody(
        parameters: [WebAssemblyValueType],
        typeCount: Int,
        limits: WebAssemblyDecodingLimits
    ) throws -> WebAssemblyFunctionBody {
        let size = Int(try readUnsignedLEB32(or: .truncatedSectionContents))
        guard size <= remaining else {
            throw WebAssemblyFunctionBodyError.bodySizeExceedsRemaining(
                expected: size,
                remaining: remaining
            )
        }
        let bodyRange = offset..<(offset + size)
        offset = bodyRange.upperBound
        var body = BinaryReader(bytes: bytes, range: bodyRange)
        let locals = try body.readVector(limits: limits) { reader in
            let count = try reader.readUnsignedLEB32(or: .truncatedSectionContents)
            let type = try reader.readValueType()
            if case .reference(let reference) = type, case .indexed(let index) = reference.heapType {
                guard index < typeCount else { throw WebAssemblyBinaryError.invalidTypeIndex(index) }
            }
            return WebAssemblyLocalRun(count: count, type: type)
        }

        var localCount: UInt64 = 0
        for run in locals {
            let (total, overflow) = localCount.addingReportingOverflow(UInt64(run.count))
            guard !overflow, total <= UInt64(limits.maximumVectorLength) else {
                throw WebAssemblyFunctionBodyError.localCountExceedsLimit(
                    actual: overflow ? UInt64.max : total,
                    limit: limits.maximumVectorLength
                )
            }
            localCount = total
        }
        let (totalCount, overflow) = localCount.addingReportingOverflow(UInt64(parameters.count))
        guard !overflow, totalCount <= UInt64(UInt32.max) else {
            throw WebAssemblyFunctionBodyError.totalLocalCountOverflow(
                actual: overflow ? UInt64.max : totalCount
            )
        }
        return WebAssemblyFunctionBody(
            parameters: parameters,
            locals: locals,
            expressionRange: body.offset..<body.end,
            localCount: localCount
        )
    }
}
