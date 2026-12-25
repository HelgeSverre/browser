extension UnsafeMutablePointer<JSValue> {
    /// The object that the value is, without a reference of its own. It lives for as long
    /// as the value stays in this storage.
    @inline(__always)
    var unretainedObject: Unmanaged<JSObject>? {
        if case .object(let object) = pointee { return Unmanaged.passUnretained(object) }
        return nil
    }

    /// Whether the value holds no reference, so that it can be overwritten without releasing it.
    @inline(__always)
    var holdsPlainData: Bool {
        switch pointee {
        case .number, .undefined, .null, .boolean: return true
        default: return false
        }
    }

    @inline(__always)
    func store(_ value: JSValue) {
        if holdsPlainData { initialize(to: value) } else { pointee = value }
    }

    /// Ends the values of a run of registers, most of which hold plain data.
    @inline(__always)
    func deinitializeRegisters(count: Int) {
        for index in 0..<count where !(self + index).holdsPlainData {
            (self + index).deinitialize(count: 1)
        }
    }
}
