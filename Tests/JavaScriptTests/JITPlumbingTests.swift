import Darwin
import ObjectiveC
import Testing

@testable import JavaScript

@Suite("JIT plumbing", .serialized)
struct JITPlumbingTests {
    private func checkFieldRange(
        _ name: String,
        offset: Int,
        size: Int,
        alignment: Int,
        start: Int = 0,
        limit: Int
    ) {
        #expect(offset >= start, "\(name) offset \(offset) < \(start)")
        #expect(offset + size <= limit, "\(name) end \(offset + size) > \(limit)")
        #expect(offset.isMultiple(of: alignment), "\(name) offset \(offset) misaligned for \(alignment)")
    }

    private func checkNoOverlap(_ ranges: [(name: String, range: Range<Int>)]) {
        for i in 0..<ranges.count {
            for j in (i + 1)..<ranges.count {
                #expect(
                    !ranges[i].range.overlaps(ranges[j].range),
                    "\(ranges[i].name) \(ranges[i].range) overlaps \(ranges[j].name) \(ranges[j].range)"
                )
            }
        }
    }

    @Test("ExecutionState offsets match live memory reads and writes")
    func executionStateOffsets() {
        let offsets = JSJITOffsets.shared.executionState
        let size = MemoryLayout<JSInterpreter.ExecutionState>.size
        let state = UnsafeMutablePointer<JSInterpreter.ExecutionState>.allocate(capacity: 1)
        state.initialize(to: JSInterpreter.ExecutionState())
        defer {
            state.pointee.frameStack.deallocate()
            state.deinitialize(count: 1)
            state.deallocate()
        }
        let raw = UnsafeMutableRawPointer(state)

        checkFieldRange(
            "stepsRemaining",
            offset: offsets.stepsRemaining,
            size: MemoryLayout<Int>.size,
            alignment: MemoryLayout<Int>.alignment,
            limit: size
        )
        checkFieldRange(
            "callDepth",
            offset: offsets.callDepth,
            size: MemoryLayout<Int>.size,
            alignment: MemoryLayout<Int>.alignment,
            limit: size
        )
        checkFieldRange(
            "strict",
            offset: offsets.strict,
            size: MemoryLayout<Bool>.size,
            alignment: MemoryLayout<Bool>.alignment,
            limit: size
        )
        checkFieldRange(
            "frameStack",
            offset: offsets.frameStack,
            size: MemoryLayout<JSFrameStack>.size,
            alignment: MemoryLayout<JSFrameStack>.alignment,
            limit: size
        )
        checkFieldRange(
            "frame",
            offset: offsets.frame,
            size: MemoryLayout<JSFramePointer?>.size,
            alignment: MemoryLayout<JSFramePointer?>.alignment,
            limit: size
        )
        checkFieldRange(
            "maximumCallDepth",
            offset: offsets.maximumCallDepth,
            size: MemoryLayout<Int>.size,
            alignment: MemoryLayout<Int>.alignment,
            limit: size
        )
        checkFieldRange(
            "sourceDepth",
            offset: offsets.sourceDepth,
            size: MemoryLayout<Int>.size,
            alignment: MemoryLayout<Int>.alignment,
            limit: size
        )
        checkFieldRange(
            "bindingEpoch",
            offset: offsets.bindingEpoch,
            size: MemoryLayout<UInt64>.size,
            alignment: MemoryLayout<UInt64>.alignment,
            limit: size
        )
        checkFieldRange(
            "interpreter",
            offset: offsets.interpreter,
            size: MemoryLayout<Unmanaged<JSInterpreter>?>.size,
            alignment: MemoryLayout<Unmanaged<JSInterpreter>?>.alignment,
            limit: size
        )
        checkFieldRange(
            "globalObject",
            offset: offsets.globalObject,
            size: MemoryLayout<Unmanaged<JSObject>?>.size,
            alignment: MemoryLayout<Unmanaged<JSObject>?>.alignment,
            limit: size
        )
        checkFieldRange(
            "failure",
            offset: offsets.failure,
            size: MemoryLayout<(any Error)?>.size,
            alignment: MemoryLayout<(any Error)?>.alignment,
            limit: size
        )

        raw.storeBytes(of: 0x0123_4567, toByteOffset: offsets.stepsRemaining, as: Int.self)
        #expect(state.pointee.stepsRemaining == 0x0123_4567)

        raw.storeBytes(of: 42, toByteOffset: offsets.callDepth, as: Int.self)
        #expect(state.pointee.callDepth == 42)

        raw.storeBytes(of: 19, toByteOffset: offsets.sourceDepth, as: Int.self)
        #expect(state.pointee.sourceDepth == 19)

        raw.storeBytes(of: UInt64(777), toByteOffset: offsets.bindingEpoch, as: UInt64.self)
        #expect(state.pointee.bindingEpoch == 777)

        raw.storeBytes(of: true, toByteOffset: offsets.strict, as: Bool.self)
        #expect(state.pointee.strict == true)

        let fakeFrame = JSFramePointer(bitPattern: 0x1000_2000)
        raw.storeBytes(of: fakeFrame, toByteOffset: offsets.frame, as: JSFramePointer?.self)
        #expect(state.pointee.frame == fakeFrame)

        raw.storeBytes(of: 999, toByteOffset: offsets.maximumCallDepth, as: Int.self)
        #expect(state.pointee.maximumCallDepth == 999)

        state.pointee.failure = JSError.type("boom")
        let loadedFailure = (raw + offsets.failure).load(as: (any Error)?.self)
        #expect(loadedFailure as? JSError == .type("boom"))
        state.pointee.failure = nil

        let fsOffsets = JSJITOffsets.shared.frameStack
        let fsRaw = raw + offsets.frameStack
        let oldTop = fsRaw.load(fromByteOffset: fsOffsets.registersTop, as: UnsafeMutableRawPointer.self)
        #expect(oldTop == UnsafeMutableRawPointer(state.pointee.frameStack.top))
        let sentinelTop = UnsafeMutableRawPointer(bitPattern: 0x2000_3000)!
        fsRaw.storeBytes(
            of: sentinelTop,
            toByteOffset: fsOffsets.registersTop,
            as: UnsafeMutableRawPointer.self
        )
        #expect(UnsafeMutableRawPointer(state.pointee.frameStack.top) == sentinelTop)
        fsRaw.storeBytes(of: oldTop, toByteOffset: fsOffsets.registersTop, as: UnsafeMutableRawPointer.self)
        _ = fsRaw.load(fromByteOffset: fsOffsets.registersEnd, as: UnsafeMutableRawPointer.self)
        _ = fsRaw.load(fromByteOffset: fsOffsets.framesTop, as: UnsafeMutableRawPointer.self)
        _ = fsRaw.load(fromByteOffset: fsOffsets.framesEnd, as: UnsafeMutableRawPointer.self)
    }

    @Test("JSFrame offsets match live memory reads and writes")
    func frameOffsets() throws {
        let context = JSContext()
        defer { context.invalidate() }
        guard case .object(let fn) = try context.evaluate("(function f() { return 1; })") else {
            Issue.record("expected function")
            return
        }
        let code = try JSBytecodeCompiler.compile(
            fn.scriptFunction!.node.takeUnretainedValue(),
            stackLimit: context.interpreter.executionState.pointee.stackLimit
        )
        let offsets = JSJITOffsets.shared.frame
        #expect(offsets.stride == MemoryLayout<JSFrame>.stride)

        var dummyValue = JSValue.undefined
        var dummyWord: Int32 = 0
        var scopeRaw = UnsafeMutableRawPointer(bitPattern: 0x3000_4000)!
        let frame = JSFramePointer.allocate(capacity: 1)
        defer { frame.deallocate() }
        withUnsafeMutablePointer(to: &dummyValue) { valuePtr in
            withUnsafePointer(to: &dummyWord) { wordPtr in
                frame.start(
                    Unmanaged.passUnretained(code),
                    at: wordPtr,
                    registers: valuePtr,
                    scope: scopeRaw,
                    flags: .isEntry,
                    callerIsStrict: true,
                    callerStep: 5,
                    callerTop: valuePtr,
                    result: valuePtr,
                    caller: nil,
                    sourceDepth: 7
                )
                frame.pointee.scopeDepth = 3
                let raw = UnsafeMutableRawPointer(frame)
                #expect(
                    raw.load(fromByteOffset: offsets.registers, as: UnsafeMutablePointer<JSValue>.self)
                        == valuePtr
                )
                #expect(raw.load(fromByteOffset: offsets.scope, as: UnsafeMutableRawPointer.self) == scopeRaw)
                #expect(
                    raw.load(fromByteOffset: offsets.instruction, as: UnsafePointer<Int32>?.self) == wordPtr
                )
                #expect(raw.load(fromByteOffset: offsets.scopeDepth, as: Int32.self) == 3)
                #expect(
                    raw.load(fromByteOffset: offsets.flags, as: UInt16.self) == JSFrame.Flags.isEntry.rawValue
                )
                #expect(raw.load(fromByteOffset: offsets.callerIsStrict, as: Bool.self) == true)
                #expect(raw.load(fromByteOffset: offsets.callerStep, as: UInt8.self) == 5)
                #expect(
                    raw.load(fromByteOffset: offsets.callerTop, as: UnsafeMutablePointer<JSValue>?.self)
                        == valuePtr
                )
                #expect(
                    raw.load(fromByteOffset: offsets.result, as: UnsafeMutablePointer<JSValue>.self)
                        == valuePtr
                )
                #expect(
                    raw.load(fromByteOffset: offsets.code, as: Unmanaged<JSBytecode>.self)
                        .takeUnretainedValue()
                        === code
                )
                #expect(raw.load(fromByteOffset: offsets.caller, as: JSFramePointer?.self) == nil)
                #expect(raw.load(fromByteOffset: offsets.sourceDepth, as: Int.self) == 7)

                raw.storeBytes(of: Int32(9), toByteOffset: offsets.scopeDepth, as: Int32.self)
                #expect(frame.pointee.scopeDepth == 9)
                raw.storeBytes(of: Int(11), toByteOffset: offsets.sourceDepth, as: Int.self)
                #expect(frame.pointee.sourceDepth == 11)
                scopeRaw = UnsafeMutableRawPointer(bitPattern: 0x3000_5000)!
                raw.storeBytes(of: scopeRaw, toByteOffset: offsets.scope, as: UnsafeMutableRawPointer.self)
                #expect(frame.pointee.scope == scopeRaw)
            }
        }
    }

    @Test("JSValueWords, caches, and JSDenseElements offsets match live memory")
    func valueCacheAndElementsOffsets() {
        let vw = JSJITOffsets.shared.valueWords
        #expect(vw.stride == 16)
        #expect(MemoryLayout<JSValueWords>.size == 15)
        var value = JSValue.number(3.25)
        withUnsafeMutablePointer(to: &value) { ptr in
            let raw = UnsafeMutableRawPointer(ptr)
            #expect(raw.load(fromByteOffset: vw.payload, as: Double.self) == 3.25)
            #expect(raw.load(fromByteOffset: vw.tag, as: UInt8.self) == JSValueWords.numberTag)
            raw.storeBytes(of: Double(99.5), toByteOffset: vw.payload, as: Double.self)
            #expect(ptr.words.pointee.payload == 99.5)
            raw.storeBytes(of: UInt32(0x1122_3344), toByteOffset: vw.upper, as: UInt32.self)
            raw.storeBytes(of: UInt16(0x5566), toByteOffset: vw.high, as: UInt16.self)
            #expect(ptr.words.pointee.upper == 0x1122_3344)
            #expect(ptr.words.pointee.high == 0x5566)
        }

        let rc = JSJITOffsets.shared.readCache
        var readCache = JSReadCache()
        withUnsafeMutablePointer(to: &readCache) { ptr in
            let raw = UnsafeMutableRawPointer(ptr)
            raw.storeBytes(of: UInt32(123), toByteOffset: rc.ownShape, as: UInt32.self)
            raw.storeBytes(of: UInt32(7), toByteOffset: rc.ownSlot, as: UInt32.self)
            #expect(ptr.pointee.ownShape == 123)
            #expect(ptr.pointee.ownSlot == 7)
            var entry = JSReadEntry()
            entry.receiver = 88
            entry.slot = 3
            entry.kind = .data
            entry.depth = 1
            entry.hops = (99, 0, 0, 0, 0)
            ptr.pointee.add(entry)
            #expect(raw.load(fromByteOffset: rc.first + rc.entryReceiver, as: UInt32.self) == 88)
            #expect(raw.load(fromByteOffset: rc.first + rc.entrySlot, as: UInt32.self) == 3)
            #expect(
                raw.load(fromByteOffset: rc.first + rc.entryKind, as: UInt8.self)
                    == JSReadEntry.Kind.data.rawValue
            )
            #expect(raw.load(fromByteOffset: rc.first + rc.entryDepth, as: UInt8.self) == 1)
            #expect(raw.load(fromByteOffset: rc.first + rc.entryHops, as: UInt32.self) == 99)
        }
        var readEntry = JSReadEntry()
        withUnsafeMutablePointer(to: &readEntry) { ptr in
            let raw = UnsafeMutableRawPointer(ptr)
            raw.storeBytes(of: UInt32(55), toByteOffset: rc.entryReceiver, as: UInt32.self)
            raw.storeBytes(of: UInt32(9), toByteOffset: rc.entrySlot, as: UInt32.self)
            raw.storeBytes(of: UInt32(77), toByteOffset: rc.entryHops, as: UInt32.self)
            raw.storeBytes(of: JSReadEntry.Kind.data.rawValue, toByteOffset: rc.entryKind, as: UInt8.self)
            raw.storeBytes(of: UInt8(2), toByteOffset: rc.entryDepth, as: UInt8.self)
            #expect(ptr.pointee.receiver == 55)
            #expect(ptr.pointee.slot == 9)
            #expect(ptr.pointee.hops.0 == 77)
            #expect(ptr.pointee.kind == .data)
            #expect(ptr.pointee.depth == 2)
        }

        let wc = JSJITOffsets.shared.writeCache
        var writeCache = JSWriteCache()
        withUnsafeMutablePointer(to: &writeCache) { ptr in
            let raw = UnsafeMutableRawPointer(ptr)
            raw.storeBytes(of: UInt32(321), toByteOffset: wc.ownShape, as: UInt32.self)
            raw.storeBytes(of: UInt32(11), toByteOffset: wc.ownSlot, as: UInt32.self)
            #expect(ptr.pointee.ownShape == 321)
            #expect(ptr.pointee.ownSlot == 11)
        }
        var writeEntry = JSWriteEntry()
        withUnsafeMutablePointer(to: &writeEntry) { ptr in
            let raw = UnsafeMutableRawPointer(ptr)
            raw.storeBytes(of: UInt32(12), toByteOffset: wc.entryGeneration, as: UInt32.self)
            raw.storeBytes(of: UInt32(34), toByteOffset: wc.entryReceiver, as: UInt32.self)
            raw.storeBytes(of: UInt32(5), toByteOffset: wc.entrySlot, as: UInt32.self)
            raw.storeBytes(of: UInt32(99), toByteOffset: wc.entryHops, as: UInt32.self)
            raw.storeBytes(of: JSWriteEntry.Kind.setter.rawValue, toByteOffset: wc.entryKind, as: UInt8.self)
            raw.storeBytes(of: UInt8(3), toByteOffset: wc.entryDepth, as: UInt8.self)
            raw.storeBytes(of: true, toByteOffset: wc.entryEndsChain, as: Bool.self)
            #expect(ptr.pointee.generation == 12)
            #expect(ptr.pointee.receiver == 34)
            #expect(ptr.pointee.slot == 5)
            #expect(ptr.pointee.hops.0 == 99)
            #expect(ptr.pointee.kind == .setter)
            #expect(ptr.pointee.depth == 3)
            #expect(ptr.pointee.endsChain == true)
            _ = raw.load(fromByteOffset: wc.entryNext, as: Unmanaged<JSShape>?.self)
        }

        let de = JSJITOffsets.shared.denseElements
        var elements = JSDenseElements(holes: 17)
        withUnsafeMutablePointer(to: &elements) { ptr in
            let raw = UnsafeMutableRawPointer(ptr)
            #expect(raw.load(fromByteOffset: de.storedLength, as: UInt32.self) == 17)
            #expect(
                raw.load(fromByteOffset: de.storage, as: UnsafeMutablePointer<JSValue>?.self) == nil
            )
            raw.storeBytes(of: UInt32(25), toByteOffset: de.storedLength, as: UInt32.self)
            #expect(ptr.pointee.length == 25)
        }
        #expect(de.headerCount == 0)
        #expect(de.headerVacant == 4)
        #expect(de.headerCapacity == 8)
        #expect(de.headerSizeClass == 12)
    }

    @Test("Class offsets for JSObject, JSFunction, and JSBytecode match live instances")
    func classOffsets() throws {
        let context = JSContext()
        defer { context.invalidate() }

        // JSObject
        let objOffsets = JSJITOffsets.shared.object
        let proto = context.interpreter.makeObject()
        let obj = context.interpreter.makeObject(prototype: proto)
        obj.defineOwn("a", JSProperty(slot: .data(.number(10))))
        let objBase = Unmanaged.passUnretained(obj).toOpaque()
        checkFieldRange(
            "JSObject.kind",
            offset: objOffsets.kind,
            size: 1,
            alignment: 1,
            start: 16,
            limit: objOffsets.instanceSize
        )
        checkFieldRange(
            "JSObject.shapeID",
            offset: objOffsets.shapeID,
            size: MemoryLayout<UInt32>.size,
            alignment: MemoryLayout<UInt32>.alignment,
            start: 16,
            limit: objOffsets.instanceSize
        )
        checkFieldRange(
            "JSObject.slots",
            offset: objOffsets.slots,
            size: MemoryLayout<UnsafeMutablePointer<JSValue>?>.size,
            alignment: MemoryLayout<UnsafeMutablePointer<JSValue>?>.alignment,
            start: 16,
            limit: objOffsets.instanceSize
        )
        checkFieldRange(
            "JSObject.elements",
            offset: objOffsets.elements,
            size: MemoryLayout<JSDenseElements>.size,
            alignment: MemoryLayout<JSDenseElements>.alignment,
            start: 16,
            limit: objOffsets.instanceSize
        )
        checkFieldRange(
            "JSObject.flags",
            offset: objOffsets.flags,
            size: MemoryLayout<UInt16>.size,
            alignment: MemoryLayout<UInt16>.alignment,
            start: 16,
            limit: objOffsets.instanceSize
        )
        checkFieldRange(
            "JSObject.prototypeRef",
            offset: objOffsets.prototypeRef,
            size: MemoryLayout<Unmanaged<JSObject>?>.size,
            alignment: MemoryLayout<Unmanaged<JSObject>?>.alignment,
            start: 16,
            limit: objOffsets.instanceSize
        )
        checkNoOverlap([
            ("kind", objOffsets.kind..<(objOffsets.kind + 1)),
            ("shapeID", objOffsets.shapeID..<(objOffsets.shapeID + 4)),
            ("slots", objOffsets.slots..<(objOffsets.slots + 8)),
            ("elements", objOffsets.elements..<(objOffsets.elements + MemoryLayout<JSDenseElements>.size)),
            ("flags", objOffsets.flags..<(objOffsets.flags + 2)),
            ("prototypeRef", objOffsets.prototypeRef..<(objOffsets.prototypeRef + 8)),
        ])
        #expect(objBase.load(fromByteOffset: objOffsets.kind, as: UInt8.self) != objOffsets.kindArray)
        #expect(objBase.load(fromByteOffset: objOffsets.kind, as: UInt8.self) != objOffsets.kindFunction)
        #expect(objBase.load(fromByteOffset: objOffsets.shapeID, as: UInt32.self) == obj.shapeID)
        #expect(
            objBase.load(fromByteOffset: objOffsets.prototypeRef, as: Unmanaged<JSObject>?.self)?
                .takeUnretainedValue() === proto
        )
        let slotsPtr = objBase.load(fromByteOffset: objOffsets.slots, as: UnsafeMutablePointer<JSValue>?.self)
        #expect(slotsPtr != nil)
        let initialFlags = objBase.load(fromByteOffset: objOffsets.flags, as: UInt16.self)
        #expect((initialFlags & JSObject.Flags.holdsObjects.rawValue) == 0)
        obj.defineOwn("b", JSProperty(slot: .data(.object(proto))))
        let updatedFlags = objBase.load(fromByteOffset: objOffsets.flags, as: UInt16.self)
        #expect((updatedFlags & JSObject.Flags.holdsObjects.rawValue) != 0)
        #expect((updatedFlags & JSObject.Flags.registered.rawValue) != 0)
        let arr = context.interpreter.makeArray([.number(1), .number(2), .number(3)])
        let arrBase = Unmanaged.passUnretained(arr).toOpaque()
        #expect(arrBase.load(fromByteOffset: objOffsets.kind, as: UInt8.self) == objOffsets.kindArray)
        let arrElementsLen = arrBase.load(
            fromByteOffset: objOffsets.elements + JSJITOffsets.shared.denseElements.storedLength,
            as: UInt32.self
        )
        #expect(arrElementsLen == 3)

        // JSFunction & JSNativeFunction
        guard case .object(let fnObj) = try context.evaluate("(function sample(x) { return x + 1; })") else {
            Issue.record("expected function")
            return
        }
        let fn = try #require(fnObj as? JSFunction)
        let code = try JSBytecodeCompiler.compile(
            fnObj.scriptFunction!.node.takeUnretainedValue(),
            stackLimit: context.interpreter.executionState.pointee.stackLimit
        )
        fn.code = Unmanaged.passUnretained(code)
        let fnOffsets = JSJITOffsets.shared.function
        let fnBase = Unmanaged.passUnretained(fn).toOpaque()
        #expect(fnBase.load(fromByteOffset: objOffsets.kind, as: UInt8.self) == objOffsets.kindFunction)
        #expect(fnBase.load(fromByteOffset: fnOffsets.isNative, as: Bool.self) == false)
        checkFieldRange(
            "JSFunction.code",
            offset: fnOffsets.code,
            size: 8,
            alignment: 8,
            start: objOffsets.instanceSize,
            limit: fnOffsets.instanceSize
        )
        checkFieldRange(
            "JSFunction.closureRef",
            offset: fnOffsets.closureRef,
            size: 8,
            alignment: 8,
            start: objOffsets.instanceSize,
            limit: fnOffsets.instanceSize
        )
        checkFieldRange(
            "JSFunction.isNative",
            offset: fnOffsets.isNative,
            size: 1,
            alignment: 1,
            start: objOffsets.instanceSize,
            limit: fnOffsets.instanceSize
        )
        checkNoOverlap([
            ("code", fnOffsets.code..<(fnOffsets.code + 8)),
            ("closureRef", fnOffsets.closureRef..<(fnOffsets.closureRef + 8)),
            ("isNative", fnOffsets.isNative..<(fnOffsets.isNative + 1)),
        ])
        guard case .object(let sqrtObj) = try context.evaluate("Math.sqrt") else {
            Issue.record("expected Math.sqrt")
            return
        }
        let sqrtBase = Unmanaged.passUnretained(sqrtObj).toOpaque()
        #expect(sqrtBase.load(fromByteOffset: objOffsets.kind, as: UInt8.self) == objOffsets.kindFunction)
        #expect(sqrtBase.load(fromByteOffset: fnOffsets.isNative, as: Bool.self) == true)
        #expect(sqrtBase.load(fromByteOffset: fnOffsets.nativeDirect, as: JSDirectBody?.self) != nil)
        #expect(
            fnBase.load(fromByteOffset: fnOffsets.code, as: Unmanaged<JSBytecode>?.self)?
                .takeUnretainedValue() === code
        )
        #expect(
            fnBase.load(fromByteOffset: fnOffsets.closureRef, as: Unmanaged<JSScope>?.self)?
                .takeUnretainedValue() === fn.closure
        )

        // JSBytecode
        let bcOffsets = JSJITOffsets.shared.bytecode
        let bcBase = Unmanaged.passUnretained(code).toOpaque()
        checkNoOverlap([
            ("words", bcOffsets.words..<(bcOffsets.words + 8)),
            ("constants", bcOffsets.constants..<(bcOffsets.constants + 8)),
            ("readCaches", bcOffsets.readCaches..<(bcOffsets.readCaches + 8)),
            ("writeCaches", bcOffsets.writeCaches..<(bcOffsets.writeCaches + 8)),
            ("variables", bcOffsets.variables..<(bcOffsets.variables + 8)),
            ("registerCount", bcOffsets.registerCount..<(bcOffsets.registerCount + 8)),
            ("parameterCount", bcOffsets.parameterCount..<(bcOffsets.parameterCount + 8)),
            ("entrySteps", bcOffsets.entrySteps..<(bcOffsets.entrySteps + 8)),
            ("isCalledPlainly", bcOffsets.isCalledPlainly..<(bcOffsets.isCalledPlainly + 1)),
            (
                "isCalledPlainlyOnObjects",
                bcOffsets.isCalledPlainlyOnObjects..<(bcOffsets.isCalledPlainlyOnObjects + 1)
            ),
            ("strict", bcOffsets.strict..<(bcOffsets.strict + 1)),
            ("callCount", bcOffsets.callCount..<(bcOffsets.callCount + 4)),
            ("jitEntry", bcOffsets.jitEntry..<(bcOffsets.jitEntry + 8)),
            ("jitOffsets", bcOffsets.jitOffsets..<(bcOffsets.jitOffsets + 8)),
            ("jitAttempted", bcOffsets.jitAttempted..<(bcOffsets.jitAttempted + 1)),
        ])
        #expect(
            bcBase.load(fromByteOffset: bcOffsets.words, as: UnsafeMutablePointer<Int32>.self) == code.words
        )
        #expect(
            bcBase.load(fromByteOffset: bcOffsets.constants, as: UnsafeMutablePointer<JSValue>.self)
                == code.constants
        )
        #expect(
            bcBase.load(fromByteOffset: bcOffsets.readCaches, as: UnsafeMutablePointer<JSReadCache>.self)
                == code.readCaches.start
        )
        #expect(
            bcBase.load(fromByteOffset: bcOffsets.writeCaches, as: UnsafeMutablePointer<JSWriteCache>.self)
                == code.writeCaches.start
        )
        #expect(
            bcBase.load(
                fromByteOffset: bcOffsets.variables,
                as: UnsafeMutablePointer<JSEnvironmentSite>.self
            ) == code.variables.start
        )
        #expect(bcBase.load(fromByteOffset: bcOffsets.registerCount, as: Int.self) == code.registerCount)
        #expect(bcBase.load(fromByteOffset: bcOffsets.parameterCount, as: Int.self) == code.parameterCount)
        #expect(bcBase.load(fromByteOffset: bcOffsets.entrySteps, as: Int.self) == code.entrySteps)
        #expect(bcBase.load(fromByteOffset: bcOffsets.isCalledPlainly, as: Bool.self) == code.isCalledPlainly)
        #expect(
            bcBase.load(fromByteOffset: bcOffsets.isCalledPlainlyOnObjects, as: Bool.self)
                == code.isCalledPlainlyOnObjects
        )
        #expect(bcBase.load(fromByteOffset: bcOffsets.strict, as: Bool.self) == code.strict)
        bcBase.storeBytes(of: UInt32(42), toByteOffset: bcOffsets.callCount, as: UInt32.self)
        #expect(code.callCount == 42)
        let fakeEntry = UnsafeRawPointer(bitPattern: 0xDEAD_BEE0)
        bcBase.storeBytes(of: fakeEntry, toByteOffset: bcOffsets.jitEntry, as: UnsafeRawPointer?.self)
        #expect(code.jitEntry == fakeEntry)
        code.jitEntry = nil
        bcBase.storeBytes(of: true, toByteOffset: bcOffsets.jitAttempted, as: Bool.self)
        #expect(code.jitAttempted == true)
        code.jitAttempted = false
        let fakeOffsets = UnsafeMutablePointer<UInt32>(bitPattern: 0xCAFE_BAB0)
        bcBase.storeBytes(
            of: fakeOffsets,
            toByteOffset: bcOffsets.jitOffsets,
            as: UnsafeMutablePointer<UInt32>?.self
        )
        #expect(code.jitOffsets == fakeOffsets)
        code.jitOffsets = nil

        // JSScope, JSScope.Binding, and JSEnvironmentCache
        let scopeOffsets = JSJITOffsets.shared.scope
        let parentScope = JSScope(parent: nil)
        let childScope = JSScope(parent: parentScope)
        let layoutToken = JSLayoutToken()
        let tokenRaw = Unmanaged.passUnretained(layoutToken).toOpaque()
        childScope.layoutID = tokenRaw
        childScope.bindings["x"] = JSScope.Binding(value: .number(77), mutable: true)
        childScope.fixLayout()
        let childBase = Unmanaged.passUnretained(childScope).toOpaque()
        #expect(
            childBase.load(fromByteOffset: scopeOffsets.parentRef, as: Unmanaged<JSScope>?.self)?
                .takeUnretainedValue() === parentScope
        )
        #expect(
            childBase.load(fromByteOffset: scopeOffsets.layoutID, as: UnsafeMutableRawPointer?.self)
                == tokenRaw
        )
        #expect(childBase.load(fromByteOffset: scopeOffsets.bindingsIsFixed, as: Bool.self) == true)
        let bindingsPtr = childBase.load(
            fromByteOffset: scopeOffsets.bindingsValues,
            as: UnsafeMutablePointer<JSScope.Binding>?.self
        )
        #expect(bindingsPtr != nil)
        let bindOffsets = JSJITOffsets.shared.binding
        #expect(bindOffsets.value == 0)
        #expect(bindOffsets.flags == 15)
        #expect(bindOffsets.stride == 16)
        if let bindingsPtr {
            let bindRaw = UnsafeRawPointer(bindingsPtr)
            #expect(bindRaw.load(fromByteOffset: bindOffsets.value, as: Double.self) == 77)
            let flagsByte = bindRaw.load(fromByteOffset: bindOffsets.flags, as: UInt8.self)
            #expect((flagsByte & 3) == 3)
        }

        let envOffsets = JSJITOffsets.shared.environmentCache
        var envCache = JSEnvironmentCache(
            "x".packedASCII!,
            from: layoutToken,
            to: layoutToken,
            distance: 2,
            slot: 5
        )
        withUnsafeMutablePointer(to: &envCache) { ptr in
            let raw = UnsafeMutableRawPointer(ptr)
            #expect(
                raw.load(fromByteOffset: envOffsets.fixedStart, as: UnsafeMutableRawPointer?.self) == tokenRaw
            )
            #expect(
                raw.load(fromByteOffset: envOffsets.targetLayout, as: UnsafeMutableRawPointer?.self)
                    == tokenRaw
            )
            #expect(raw.load(fromByteOffset: envOffsets.distance, as: Int32.self) == 2)
            #expect(raw.load(fromByteOffset: envOffsets.slot, as: Int32.self) == 5)
            #expect(raw.load(fromByteOffset: envOffsets.isGlobal, as: Bool.self) == false)
        }
    }

    @Test("JSJITMode parses environment and respects explicit overrides")
    func jitModeEnvironmentAndOverrides() {
        let saved = getenv("BROWSER_JS_JIT").map { String(cString: $0) }
        defer {
            JSJITMode.setDefault(nil)
            if let saved {
                setenv("BROWSER_JS_JIT", saved, 1)
            } else {
                unsetenv("BROWSER_JS_JIT")
            }
        }

        unsetenv("BROWSER_JS_JIT")
        JSJITMode.setDefault(nil)
        #expect(JSJITMode.defaultFromEnvironment == .auto)
        #expect(JSExecutionLimits().jitMode == .auto)

        setenv("BROWSER_JS_JIT", "off", 1)
        #expect(JSJITMode.defaultFromEnvironment == .off)
        #expect(JSContext().interpreter.jitMode == .off)
        #expect(JSContext(limits: JSExecutionLimits(jitMode: .force)).interpreter.jitMode == .force)
        #expect(JSContext(limits: JSExecutionLimits(jitMode: .auto)).interpreter.jitMode == .auto)

        setenv("BROWSER_JS_JIT", "  FORCE ", 1)
        #expect(JSJITMode.defaultFromEnvironment == .force)

        setenv("BROWSER_JS_JIT", "invalid", 1)
        #expect(JSJITMode.defaultFromEnvironment == .auto)

        JSJITMode.setDefault(.off)
        #expect(JSJITMode.default == .off)
        #expect(JSContext().interpreter.jitMode == .off)
        #expect(JSContext(limits: JSExecutionLimits(jitMode: .force)).interpreter.jitMode == .force)
    }

    @Test("JSJITRuntime performOne, chargeSteps, and compileIfHot round-trip cleanly")
    func runtimeBridgeRoundTrip() throws {
        var limits = JSExecutionLimits(maximumSteps: 500)
        limits.jitMode = .auto
        let context = JSContext(limits: limits)
        defer { context.invalidate() }
        let interpreter = context.interpreter
        let state = interpreter.executionState
        state.pointee.interpreter = Unmanaged.passUnretained(interpreter)
        state.pointee.globalObject = Unmanaged.passUnretained(interpreter.globalObject)
        state.pointee.stepsRemaining = 500

        // Run a function with arithmetic, catch recovery, and return via performOne.
        guard
            case .object(let fnObj) = try context.evaluate(
                "(function f(a, b) { try { throw a + b; } catch (e) { return e * 2; } })"
            )
        else {
            Issue.record("expected function")
            return
        }
        let code = try JSBytecodeCompiler.compile(
            fnObj.scriptFunction!.node.takeUnretainedValue(),
            stackLimit: interpreter.executionState.pointee.stackLimit
        )
        let regs = try state.pointee.frameStack.reserve(code.registerCount + 2)
        regs[0] = .object(fnObj)
        regs[1] = .undefined
        regs[2] = .number(10)
        regs[3] = .number(11)
        let resultPtr = UnsafeMutablePointer<JSValue>.allocate(capacity: 1)
        resultPtr.initialize(to: .undefined)
        defer {
            resultPtr.deinitialize(count: 1)
            resultPtr.deallocate()
        }
        let frame = try state.pointee.frameStack.push()
        let entryPC = UnsafePointer(code.words)
        let savedFrame = state.pointee.frame
        do {
            frame.start(
                Unmanaged.passUnretained(code),
                at: entryPC,
                registers: regs + 2,
                scope: interpreter.globalScope.reference,
                flags: .isEntry,
                callerIsStrict: false,
                callerTop: regs,
                result: resultPtr,
                caller: nil,
                sourceDepth: 0
            )
            state.pointee.frame = frame

            #expect(
                JSJITRuntime.shared.compileIfHot(
                    UnsafeMutableRawPointer(state),
                    Unmanaged.passUnretained(code).toOpaque()
                ) == nil
            )

            var currentFrame: UnsafeMutableRawPointer? = UnsafeMutableRawPointer(frame)
            var currentPC: UnsafePointer<Int32>? = entryPC
            var outFrame: UnsafeMutableRawPointer?
            var outPC: UnsafePointer<Int32>?
            var steps = 0
            while let f = currentFrame, let pc = currentPC {
                let keepGoing = JSJITRuntime.shared.performOne(
                    UnsafeMutableRawPointer(state),
                    f,
                    pc,
                    &outFrame,
                    &outPC
                )
                steps += 1
                #expect(steps < 100)
                if !keepGoing {
                    #expect(outFrame == nil)
                    #expect(outPC == nil)
                    break
                }
                currentFrame = outFrame
                currentPC = outPC
            }
            #expect(state.pointee.failure == nil)
            if case .number(let number) = resultPtr.pointee {
                #expect(number == 42)
            } else {
                Issue.record("expected 42, got \(resultPtr.pointee)")
            }

            // chargeSteps succeeds under budget, then fails on exhaustion.
            let frame2 = try? state.pointee.frameStack.push()
            guard let frame2 else {
                Issue.record("failed to push frame")
                return
            }
            let regs2 = try? state.pointee.frameStack.reserve(code.registerCount + 2)
            guard let regs2 else {
                Issue.record("failed to reserve regs")
                return
            }
            frame2.start(
                Unmanaged.passUnretained(code),
                at: entryPC,
                registers: regs2 + 2,
                scope: interpreter.globalScope.reference,
                flags: .isEntry,
                callerIsStrict: false,
                callerTop: regs2,
                result: resultPtr,
                caller: nil,
                sourceDepth: 0
            )
            state.pointee.frame = frame2
            state.pointee.stepsRemaining = 10
            let ok = JSJITRuntime.shared.chargeSteps(
                UnsafeMutableRawPointer(state),
                UnsafeMutableRawPointer(frame2),
                entryPC,
                3,
                &outFrame,
                &outPC
            )
            #expect(ok)
            #expect(state.pointee.stepsRemaining == 7)

            let exhausted = JSJITRuntime.shared.chargeSteps(
                UnsafeMutableRawPointer(state),
                UnsafeMutableRawPointer(frame2),
                entryPC,
                100,
                &outFrame,
                &outPC
            )
            #expect(!exhausted)
            #expect(state.pointee.failure as? JSError != nil)
            state.pointee.failure = nil

            // chargeLoop returns true under budget, false with nil outFrame on exhaustion.
            state.pointee.stepsRemaining = 100
            let loopOk = JSJITRuntime.shared.chargeLoop(
                UnsafeMutableRawPointer(state),
                UnsafeMutableRawPointer(frame2),
                entryPC,
                4,
                &outFrame,
                &outPC
            )
            #expect(loopOk)
            #expect(state.pointee.stepsRemaining == 96)

            outFrame = UnsafeMutableRawPointer(frame2)
            outPC = entryPC
            let loopExhausted = JSJITRuntime.shared.chargeLoop(
                UnsafeMutableRawPointer(state),
                UnsafeMutableRawPointer(frame2),
                entryPC,
                500,
                &outFrame,
                &outPC
            )
            #expect(!loopExhausted)
            #expect(outFrame == nil)
            #expect(outPC == nil)
            #expect(state.pointee.failure as? JSError != nil)
            state.pointee.failure = nil

            // copyValueSlow preserves byte 15 on JSScope.Binding across object/string/plain copies.
            let objA = interpreter.makeObject()
            let objB = interpreter.makeObject()
            var binding = JSScope.Binding(value: .number(1), mutable: true)
            let expectedFlags = binding.flags.rawValue
            var srcObjA = JSValue.object(objA)
            var srcObjB = JSValue.object(objB)
            var srcStr = JSValue.string(JSString("a long heap-allocated string value for copyValueSlow"))
            var srcNum = JSValue.number(99.5)
            withUnsafeMutablePointer(to: &binding) { bindPtr in
                let dstRaw = UnsafeMutableRawPointer(bindPtr)
                withUnsafePointer(to: &srcObjA) {
                    JSJITRuntime.shared.copyValueSlow(dstRaw, UnsafeRawPointer($0))
                }
                #expect(bindPtr.pointee.flags.rawValue == expectedFlags)
                withUnsafePointer(to: &srcObjA) {
                    JSJITRuntime.shared.copyValueSlow(dstRaw, UnsafeRawPointer($0))
                }
                #expect(bindPtr.pointee.flags.rawValue == expectedFlags)
                withUnsafePointer(to: &srcObjB) {
                    JSJITRuntime.shared.copyValueSlow(dstRaw, UnsafeRawPointer($0))
                }
                #expect(bindPtr.pointee.flags.rawValue == expectedFlags)
                withUnsafePointer(to: &srcStr) {
                    JSJITRuntime.shared.copyValueSlow(dstRaw, UnsafeRawPointer($0))
                }
                #expect(bindPtr.pointee.flags.rawValue == expectedFlags)
                withUnsafePointer(to: &srcNum) {
                    JSJITRuntime.shared.copyValueSlow(dstRaw, UnsafeRawPointer($0))
                }
                #expect(bindPtr.pointee.flags.rawValue == expectedFlags)
                if case .number(let n) = bindPtr.pointee.value {
                    #expect(n == 99.5)
                } else {
                    Issue.record("expected 99.5 after copyValueSlow")
                }
            }

            // compileIfHot compiles once callCount reaches jitThreshold.
            state.pointee.jitThreshold = 2
            code.callCount = 0
            code.jitAttempted = false
            code.jitEntry = nil
            #expect(
                JSJITRuntime.shared.compileIfHot(
                    UnsafeMutableRawPointer(state),
                    Unmanaged.passUnretained(code).toOpaque()
                ) == nil
            )
            let compiledEntry = JSJITRuntime.shared.compileIfHot(
                UnsafeMutableRawPointer(state),
                Unmanaged.passUnretained(code).toOpaque()
            )
            #if arch(arm64) && os(macOS)
                #expect(compiledEntry != nil)
                #expect(code.jitEntry == compiledEntry)
            #endif

            state.pointee.frame = savedFrame
        }
    }
}
