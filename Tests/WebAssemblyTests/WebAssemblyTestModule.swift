import WebAssembly

// The small test modules use one-byte LEB128 lengths.
func wasmCode(_ bodies: [[UInt8]]) -> [UInt8] {
    [UInt8(bodies.count)] + bodies.flatMap { [UInt8($0.count)] + $0 }
}

func wasmTestModule(_ sections: [(UInt8, [UInt8])]) throws -> WebAssemblyValidatedModule {
    var bytes: [UInt8] = [0, 0x61, 0x73, 0x6d, 1, 0, 0, 0]
    for (id, payload) in sections { bytes += [id, UInt8(payload.count)] + payload }
    return try WebAssemblyModule(bytes: bytes).validate()
}
