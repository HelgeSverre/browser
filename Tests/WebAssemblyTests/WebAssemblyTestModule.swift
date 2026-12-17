import WebAssembly

func unsignedLEB(_ value: UInt64) -> [UInt8] {
    var value = value
    var bytes: [UInt8] = []
    repeat {
        var byte = UInt8(value & 0x7f)
        value >>= 7
        if value != 0 { byte |= 0x80 }
        bytes.append(byte)
    } while value != 0
    return bytes
}

func wasmCode(_ bodies: [[UInt8]]) -> [UInt8] {
    unsignedLEB(UInt64(bodies.count)) + bodies.flatMap { unsignedLEB(UInt64($0.count)) + $0 }
}

func wasmTestModule(_ sections: [(UInt8, [UInt8])]) throws -> WebAssemblyValidatedModule {
    var bytes: [UInt8] = [0, 0x61, 0x73, 0x6d, 1, 0, 0, 0]
    for (id, payload) in sections { bytes += [id] + unsignedLEB(UInt64(payload.count)) + payload }
    return try WebAssemblyModule(bytes: bytes).validate()
}
