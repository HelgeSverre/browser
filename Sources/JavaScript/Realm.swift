import CoreFoundation
import Synchronization

/// One identity and strong registry per context. Objects retain this identity
/// so a stale callback cannot be reused by a later context.
final class JSRealm {
    /// Process-unique identifier for this realm, used to scope monotonic IDs such as rejection tokens.
    private static let nextRealmID = Atomic<UInt64>(1)
    let id: UInt64 = JSRealm.nextRealmID.wrappingAdd(1, ordering: .relaxed).newValue
    private var nextRejectionID: UInt64 = 0

    /// The fewest allocations between two cycle passes.
    static let minimumCollectionInterval = 16_384

    private struct FinalizationReference {
        weak var value: JSFinalizationRegistry?
    }

    /// The shapes that the objects of this realm share.
    let shapes = JSShapeTable()

    /// What the `prototype` object of a function inherits from, by the kind of function.
    struct PrototypeBases {
        unowned(unsafe) let ordinary: JSObject
        unowned(unsafe) let generator: JSObject
        unowned(unsafe) let asyncGenerator: JSObject
    }

    /// Set while the interpreter, which owns these objects, keeps them alive. Without them, a
    /// `prototype` that has not been created reads as absent.
    var prototypeBases: PrototypeBases?

    func prototypeBase(of node: JSFunctionNode) -> JSObject? {
        guard let prototypeBases else { return nil }
        guard node.isGenerator else { return prototypeBases.ordinary }
        return node.isAsync ? prototypeBases.asyncGenerator : prototypeBases.generator
    }

    private let objects = JSRegistry<JSObject>()
    private let scopes = JSRegistry<JSScope>()
    private var finalizationRegistries: [FinalizationReference] = []
    private var finalizationRegistryCompactionThreshold = 64
    private var deferredFinalizationSweep = false
    /// The registrations since the last cycle pass, and a quarter of the allocations, in quarters.
    private var quartersSinceCollection = 0
    /// The number of objects to create before the next search for dead entries.
    private var objectsUntilSearch = JSRealm.searchInterval
    /// A dead entry can keep any number of objects alive that are not registered. Searching this often
    /// lets their memory be used again while it is still in the cache.
    private static var searchInterval: Int { 1024 }
    private var collectionInterval = JSRealm.minimumCollectionInterval
    private(set) var collecting = false
    /// Set when the host has ended the context during a cycle pass.
    var isReleaseDue = false
    /// Set when the realm has begun to empty its objects. It registers nothing from then on, because
    /// nothing would empty its registry again, and an object keeps its realm.
    private var isClosed = false
    /// Set when the realm creates a `WeakRef`, whose turn-kept targets may outlive a mid-script pass.
    var hasWeakRefs = false
    fileprivate(set) var needsIdleCollection = false
    /// Whether no Swift `weak var` from `WeakRef` or `FinalizationRegistry` can reference objects in this
    /// realm, allowing uniquely referenced plain ordinary/array `JSObject` instances to be recycled.
    @inline(__always)
    var allowsObjectPooling: Bool {
        !hasWeakRefs && finalizationRegistries.isEmpty && !isClosed && !collecting
    }
    /// Per-realm pools of reset, uniquely owned objects. Cleared on `finishRegistration`
    /// and `releaseReferences` so no pooled object outlives a top-level call or keeps the realm alive.
    private static let maximumPoolSize = 4096
    private static let maximumSlotPoolSize = 2048
    private static let maximumFunctionPoolSize = 16_384
    private static let maximumCollectionPoolSize = 512
    private var ordinaryPool = RawObjectPool<JSObject>(maxCount: maximumPoolSize)
    private var ordinarySlotPool1 = RawObjectPool<JSObject>(maxCount: maximumSlotPoolSize)
    private var ordinarySlotPool2 = RawObjectPool<JSObject>(maxCount: maximumSlotPoolSize)
    private var ordinarySlotPool3 = RawObjectPool<JSObject>(maxCount: maximumSlotPoolSize)
    private var ordinarySlotPool4 = RawObjectPool<JSObject>(maxCount: maximumSlotPoolSize)
    private var ordinarySlotPool5 = RawObjectPool<JSObject>(maxCount: maximumSlotPoolSize)
    private var ordinarySlotPool6 = RawObjectPool<JSObject>(maxCount: maximumSlotPoolSize)
    private var arrayPool = RawObjectPool<JSObject>(maxCount: maximumPoolSize)
    private var functionPool = RawObjectPool<JSFunction>(maxCount: maximumFunctionPoolSize)
    private var classElementsPool = RawObjectPool<JSClassElements>(maxCount: maximumPoolSize)
    private var setCollectionPool = RawObjectPool<JSCollection>(maxCount: maximumCollectionPoolSize)
    private var mapCollectionPool = RawObjectPool<JSCollection>(maxCount: maximumCollectionPoolSize)

    /// Direct-mapped cache for single-key `copyStored` shape transitions (`{ a, ...rest }`),
    /// invalidated whenever `shapes.generation` advances or pools are cleared.
    struct CopyStoredEntry {
        var sourceShapeID: UInt32 = 0
        var generation: UInt32 = 0
        var excludedWord0: UInt64 = 0
        var excludedWord1: UInt64 = 0
        var excludedLength: UInt8 = 0
        var keptCount: UInt8 = 0
        var skippedMask: UInt64 = 0
        var targetShape: Unmanaged<JSShape>? = nil
    }
    private static let copyStoredCacheMask = 63
    private var copyStoredCache: UnsafeMutablePointer<CopyStoredEntry>? = nil

    deinit {
        copyStoredCache?.deallocate()
    }
    /// Whether `collectCycles` is currently staging unreachable poolable objects for reuse once
    /// `graph.releaseHolders()` drops the graph's references.
    private(set) var isRecyclingOnCollect = false
    private var stagedObjects = ContiguousArray<Unmanaged<JSObject>>()
    private var stagedClassElements = ContiguousArray<Unmanaged<JSClassElements>>()
    private var stagedOrdinaryCount = 0
    private var stagedArrayCount = 0
    private var stagedFunctionCount = 0
    /// Whether any object or scope has been registered since the last `dropDead()`.
    private var hasRegistrationsSinceDrop = false
    /// Recent class `(constructor, prototype)` pairs whose sole cycle is `constructor <-> prototype`,
    /// checked in small batches to reclaim dead short-lived classes without a full cycle pass.
    private struct ClassPair {
        let constructor: Unmanaged<JSObject>
        let prototype: Unmanaged<JSObject>
    }
    private static let recentClassPairBatch = 100
    private var recentClassPairs: ContiguousArray<ClassPair> = []
    private var sweepClassPairBuffer: ContiguousArray<ClassPair> = []
    private var sweepScopeBuffer: ContiguousArray<Unmanaged<JSScope>> = []
    private var sweepingClassPairs = false
    private var sweepingClosureCycles = false

    @inline(never)
    static func rawObjectRetainCount(_ ref: Unmanaged<JSFunction>) -> CFIndex {
        ref._withUnsafeGuaranteedRef { CFGetRetainCount($0) }
    }

    @inline(never)
    static func rawScopeRetainCount(_ ref: Unmanaged<JSScope>) -> CFIndex {
        ref._withUnsafeGuaranteedRef { CFGetRetainCount($0) }
    }

    @inline(never)
    private static func rawRetainCount(_ ref: Unmanaged<JSObject>) -> CFIndex {
        ref._withUnsafeGuaranteedRef { CFGetRetainCount($0) }
    }

    /// Calibrated `rawRetainCount` for a `JSObject` with exactly one strong reference.
    static let singleObjectRetainCount: CFIndex = {
        let probe = Unmanaged.passRetained(JSObject())
        defer { probe.release() }
        return rawRetainCount(probe)
    }()

    private static var singleRetainCount: CFIndex { singleObjectRetainCount }

    /// Calibrated `rawScopeRetainCount` for a `JSScope` with exactly one strong reference.
    static let singleScopeRetainCount: CFIndex = {
        let probe = Unmanaged.passRetained(JSScope(parent: nil))
        defer { probe.release() }
        return rawScopeRetainCount(probe)
    }()

    /// Cached 1-step shapes for class `prototype` (with `"constructor"`) and `constructor` (with
    /// `"prototype"`), valid while `shapes.generation.pointee == classShapesGeneration`.
    private var classShapesGeneration: UInt32 = 0
    private var cachedClassPrototypeShape: JSShape?
    private var cachedClassConstructorShape: JSShape?
    private var cachedClassPrototypeSlotClass: UInt8 = 0
    private var cachedClassConstructorSlotClass: UInt8 = 0

    /// Cached per-realm layout and shape plan for a `JSClassNode`. Cleared on `finishRegistration`,
    /// `collectCycles`, and `releaseReferences` so AST nodes never outlive an evaluation.
    final class ClassPlan {
        struct FastProtoMember {
            let kind: JSClassMember.Kind
            let node: Unmanaged<JSFunctionNode>
            let needsHomeObject: Bool
            let isSimpleFunction: Bool
        }
        struct FastInstanceField {
            let key: JSString
            let initializer: Unmanaged<JSFunctionNode>?
            let constant: JSValue
            let needsHomeObject: Bool
            let isSimpleFunction: Bool
        }
        struct FastStaticStep {
            let isBlock: Bool
            let key: JSString?
            let initializer: Unmanaged<JSFunctionNode>?
            let constant: JSValue
            let needsHomeObject: Bool
            let isSimpleFunction: Bool
        }

        let node: JSClassNode
        let prototypeSlotNeed: Int
        let staticSlotNeed: Int
        let prototypeSlotClass: UInt8
        let constructorSlotClass: UInt8
        let totalPrototypeSlots: UInt32
        let canFastPrototype: Bool
        let canFastClass: Bool
        let hasStaticWork: Bool
        let fastProtoMembers: [FastProtoMember]
        let fastInstanceFields: [FastInstanceField]
        let fastStaticSteps: [FastStaticStep]
        private var fastPrototypeGeneration: UInt32 = 0
        private var fastPrototypeShape: Unmanaged<JSShape>?
        var firstStaticFieldAddition = JSRememberedAddition()
        private var firstInstanceFieldGen: UInt32 = 0
        private var firstInstanceFieldAddition = JSRememberedAddition()

        @inline(__always)
        func instanceFieldAddition(for key: JSString, realm: JSRealm) -> JSRememberedAddition {
            let gen = realm.shapes.generation.pointee
            if firstInstanceFieldGen == gen, gen != 0 { return firstInstanceFieldAddition }
            return computeFirstInstanceFieldAddition(for: key, realm: realm, generation: gen)
        }

        @inline(never)
        private func computeFirstInstanceFieldAddition(
            for key: JSString,
            realm: JSRealm,
            generation: UInt32
        ) -> JSRememberedAddition {
            let root = realm.shapes.root(.ordinary)
            guard generation != 0, root.id != 0,
                let next = realm.shapes.child(of: root, .add(.string(key), .plain), origin: .fixed),
                !next.isDictionary
            else { return JSRememberedAddition() }
            let newGen = realm.shapes.generation.pointee
            guard newGen != 0 else { return JSRememberedAddition() }
            let addition = JSRememberedAddition(
                before: root.id,
                generation: newGen,
                after: .passUnretained(next)
            )
            firstInstanceFieldGen = newGen
            firstInstanceFieldAddition = addition
            return addition
        }

        init(node: JSClassNode) {
            self.node = node
            var protoSlots = 0
            var staticSlots = 0
            var hasStatic = false
            var fastProto = true
            var fastClass = true
            var seenProtoKeys: Set<JSString> = []
            var protoMembers: [FastProtoMember] = []
            var instanceFields: [FastInstanceField] = []
            var staticSteps: [FastStaticStep] = []
            for member in node.members {
                if member.privateName != nil { fastClass = false }
                if member.isStatic, member.kind == .field || member.kind == .staticBlock {
                    hasStatic = true
                }
                if member.kind == .staticBlock {
                    if fastClass {
                        let constant = member.fieldConstant
                        let body = constant == nil ? member.function : nil
                        staticSteps.append(
                            FastStaticStep(
                                isBlock: true,
                                key: nil,
                                initializer: body.map(Unmanaged.passUnretained),
                                constant: constant ?? .undefined,
                                needsHomeObject: body?.needsHomeObject ?? false,
                                isSimpleFunction: body.map {
                                    !$0.isAsync && !$0.isGenerator && !$0.hasPrototypeProperty
                                } ?? false
                            )
                        )
                    }
                    continue
                }
                guard member.privateName == nil else { continue }
                switch member.kind {
                case .getter, .setter:
                    if member.isStatic {
                        staticSlots += 2
                        fastClass = false
                    } else {
                        protoSlots += 2
                        if fastProto, case .fixed(let name) = member.key, name != "constructor",
                            let body = member.function, body.memberName != nil,
                            seenProtoKeys.insert(name).inserted
                        {
                            protoMembers.append(
                                FastProtoMember(
                                    kind: member.kind,
                                    node: .passUnretained(body),
                                    needsHomeObject: body.needsHomeObject,
                                    isSimpleFunction: !body.isAsync && !body.isGenerator
                                        && !body.hasPrototypeProperty
                                )
                            )
                        } else {
                            fastProto = false
                            fastClass = false
                        }
                    }
                case .method:
                    if member.isStatic {
                        staticSlots += 1
                        fastClass = false
                    } else {
                        protoSlots += 1
                        if fastProto, case .fixed(let name) = member.key, name != "constructor",
                            let body = member.function, body.memberName != nil,
                            seenProtoKeys.insert(name).inserted
                        {
                            protoMembers.append(
                                FastProtoMember(
                                    kind: .method,
                                    node: .passUnretained(body),
                                    needsHomeObject: body.needsHomeObject,
                                    isSimpleFunction: !body.isAsync && !body.isGenerator
                                        && !body.hasPrototypeProperty
                                )
                            )
                        } else {
                            fastProto = false
                            fastClass = false
                        }
                    }
                case .field:
                    if member.isStatic {
                        staticSlots += 1
                        if fastClass, case .fixed(let name) = member.key {
                            let constant = member.fieldConstant
                            let body = constant == nil ? member.function : nil
                            staticSteps.append(
                                FastStaticStep(
                                    isBlock: false,
                                    key: name,
                                    initializer: body.map(Unmanaged.passUnretained),
                                    constant: constant ?? .undefined,
                                    needsHomeObject: body?.needsHomeObject ?? false,
                                    isSimpleFunction: body.map {
                                        !$0.isAsync && !$0.isGenerator && !$0.hasPrototypeProperty
                                    } ?? false
                                )
                            )
                        } else {
                            fastClass = false
                        }
                    } else {
                        if fastClass, case .fixed(let name) = member.key {
                            let constant = member.fieldConstant
                            let body = constant == nil ? member.function : nil
                            instanceFields.append(
                                FastInstanceField(
                                    key: name,
                                    initializer: body.map(Unmanaged.passUnretained),
                                    constant: constant ?? .undefined,
                                    needsHomeObject: body?.needsHomeObject ?? false,
                                    isSimpleFunction: body.map {
                                        !$0.isAsync && !$0.isGenerator && !$0.hasPrototypeProperty
                                    } ?? false
                                )
                            )
                        } else {
                            fastClass = false
                        }
                    }
                case .staticBlock:
                    break
                }
            }
            if protoSlots == 0 {
                fastProto = false
                fastClass = false
            }
            self.prototypeSlotNeed = protoSlots
            self.staticSlotNeed = staticSlots
            self.totalPrototypeSlots = UInt32(1 + protoSlots)
            self.prototypeSlotClass = JSSlotBuffer.sizeClass(for: 1 + protoSlots)
            self.constructorSlotClass = JSSlotBuffer.sizeClass(for: 3 + staticSlots)
            self.canFastPrototype = fastProto
            self.canFastClass = fastProto && fastClass
            self.hasStaticWork = hasStatic
            self.fastProtoMembers = self.canFastClass ? protoMembers : []
            self.fastInstanceFields = self.canFastClass ? instanceFields : []
            self.fastStaticSteps = self.canFastClass ? staticSteps : []
        }

        @inline(__always)
        func validFastPrototypeShape(generation: UInt32) -> JSShape? {
            guard fastPrototypeGeneration == generation, generation != 0, let shape = fastPrototypeShape
            else { return nil }
            return shape.takeUnretainedValue()
        }

        func cacheFastPrototypeShape(_ shape: JSShape, generation: UInt32) {
            guard generation != 0, !shape.isDictionary, shape.slotCount == totalPrototypeSlots else {
                return
            }
            fastPrototypeGeneration = generation
            fastPrototypeShape = .passUnretained(shape)
        }
    }

    private static let classPlanCacheMask = 63
    private var lastClassPlan: ClassPlan?
    private var classPlanCache: [ClassPlan?] = []

    @inline(__always)
    func classPlan(for node: JSClassNode) -> ClassPlan {
        if let last = lastClassPlan, last.node === node { return last }
        return lookupClassPlan(for: node)
    }

    @inline(never)
    private func lookupClassPlan(for node: JSClassNode) -> ClassPlan {
        if classPlanCache.isEmpty { classPlanCache = [ClassPlan?](repeating: nil, count: 64) }
        let slot = (Int(bitPattern: ObjectIdentifier(node)) >> 4) & Self.classPlanCacheMask
        if let existing = classPlanCache[slot], existing.node === node {
            lastClassPlan = existing
            return existing
        }
        let plan = ClassPlan(node: node)
        classPlanCache[slot] = plan
        lastClassPlan = plan
        return plan
    }

    private func clearClassPlans() {
        lastClassPlan = nil
        if !classPlanCache.isEmpty { classPlanCache.removeAll() }
    }

    @inline(__always)
    func classPrototypeShape() -> (shape: JSShape, slotClass: UInt8)? {
        guard classShapesGeneration == shapes.generation.pointee, let shape = cachedClassPrototypeShape else {
            return nil
        }
        return (shape, cachedClassPrototypeSlotClass)
    }

    @inline(__always)
    func classConstructorShape() -> (shape: JSShape, slotClass: UInt8)? {
        guard classShapesGeneration == shapes.generation.pointee, let shape = cachedClassConstructorShape
        else {
            return nil
        }
        return (shape, cachedClassConstructorSlotClass)
    }

    func cacheClassPrototypeShape(_ shape: JSShape, slotClass: UInt8) {
        guard !shape.isDictionary else { return }
        if classShapesGeneration != shapes.generation.pointee {
            classShapesGeneration = shapes.generation.pointee
            cachedClassConstructorShape = nil
        }
        cachedClassPrototypeShape = shape
        cachedClassPrototypeSlotClass = slotClass
    }

    func cacheClassConstructorShape(_ shape: JSShape, slotClass: UInt8) {
        guard !shape.isDictionary else { return }
        if classShapesGeneration != shapes.generation.pointee {
            classShapesGeneration = shapes.generation.pointee
            cachedClassPrototypeShape = nil
        }
        cachedClassConstructorShape = shape
        cachedClassConstructorSlotClass = slotClass
    }

    private func clearClassShapeCache() {
        cachedClassPrototypeShape = nil
        cachedClassConstructorShape = nil
        clearClassPlans()
    }

    /// Fast recycle path for a uniquely owned short-lived class static initializer/block function.
    @inline(__always)
    func recycleStaticInitializer(_ function: consuming JSObject) {
        var candidate = function
        guard isKnownUniquelyReferenced(&candidate), allowsObjectPooling, !functionPool.isFull,
            candidate.isPoolable, candidate.kind == .function
        else { return }
        let unmanaged = Unmanaged<JSFunction>.passRetained(unsafeDowncast(candidate, to: JSFunction.self))
        let heap = JSThreadHeap.unretained.takeUnretainedValue()
        unmanaged._withUnsafeGuaranteedRef { $0.resetSimpleFunctionForPool(heap) }
        guard allowsObjectPooling, !functionPool.isFull else { return unmanaged.release() }
        functionPool.pushUnmanaged(unmanaged)
    }

    /// Returns a monotonic non-zero identifier for tracking an unhandled promise rejection in this realm.
    @inline(__always)
    func allocateRejectionID() -> UInt64 {
        nextRejectionID &+= 1
        if nextRejectionID == 0 { nextRejectionID = 1 }
        return nextRejectionID
    }

    /// Recycles a uniquely owned, resettable ordinary, array, or non-native script function object into
    /// this realm's pool. Must only be called when the caller holds the sole strong reference (never from
    /// `deinit`).
    @inline(__always)
    func recycle(_ object: consuming JSObject) {
        recycleUnmanaged(.passRetained(object))
    }

    /// Zero-ARC version that takes ownership of `object` directly.
    @inline(__always)
    func recycleUnmanaged(_ object: Unmanaged<JSObject>) {
        guard allowsObjectPooling, object._withUnsafeGuaranteedRef({ $0.isPoolable }) else {
            return object.release()
        }
        let heap = JSThreadHeap.unretained.takeUnretainedValue()
        recyclePoolableUnmanaged(object, in: heap)
    }

    /// Zero-ARC version reusing a caller-fetched `JSThreadHeap` to avoid per-object TLS lookups.
    @inline(__always)
    func recycleUnmanaged(_ object: Unmanaged<JSObject>, in heap: JSThreadHeap) {
        guard allowsObjectPooling, object._withUnsafeGuaranteedRef({ $0.isPoolable }) else {
            return object.release()
        }
        recyclePoolableUnmanaged(object, in: heap)
    }

    @inline(__always)
    private func isOrdinaryPoolFull(slotClass: UInt8) -> Bool {
        switch slotClass {
        case 1: ordinarySlotPool1.isFull
        case 2: ordinarySlotPool2.isFull
        case 3: ordinarySlotPool3.isFull
        case 4: ordinarySlotPool4.isFull
        case 5: ordinarySlotPool5.isFull
        case 6: ordinarySlotPool6.isFull
        default: ordinaryPool.isFull
        }
    }

    @inline(__always)
    private func pushOrdinaryPool(_ object: Unmanaged<JSObject>, slotClass: UInt8) {
        switch slotClass {
        case 1: ordinarySlotPool1.pushUnmanaged(object)
        case 2: ordinarySlotPool2.pushUnmanaged(object)
        case 3: ordinarySlotPool3.pushUnmanaged(object)
        case 4: ordinarySlotPool4.pushUnmanaged(object)
        case 5: ordinarySlotPool5.pushUnmanaged(object)
        case 6: ordinarySlotPool6.pushUnmanaged(object)
        default: ordinaryPool.pushUnmanaged(object)
        }
    }

    @inline(__always)
    private func popOrdinaryPool(slotClass: UInt8) -> Unmanaged<JSObject>? {
        switch slotClass {
        case 1: ordinarySlotPool1.popUnmanaged()
        case 2: ordinarySlotPool2.popUnmanaged()
        case 3: ordinarySlotPool3.popUnmanaged()
        case 4: ordinarySlotPool4.popUnmanaged()
        case 5: ordinarySlotPool5.popUnmanaged()
        case 6: ordinarySlotPool6.popUnmanaged()
        default: ordinaryPool.popUnmanaged()
        }
    }

    /// Credits `quartersSinceCollection` for recycled objects while keeping a 1/8 residual tick so
    /// long loops with an existing cycle still trigger collection within bounded allocations.
    @inline(__always)
    func creditRecycled(_ count: Int) {
        let credit = count - (count >> 3)
        if credit > 0 { quartersSinceCollection = max(0, quartersSinceCollection - credit) }
    }

    /// Fast-path helper to reset and push an ordinary object into its slot-class pool without
    /// holding an `inout` borrow across `resetOrdinaryForPool` (which can recursively recycle
    /// shallow child objects into the same pool).
    @inline(__always)
    private func recycleOrdinaryBySlotClass(_ object: Unmanaged<JSObject>, in heap: JSThreadHeap) {
        let sc = object._withUnsafeGuaranteedRef { $0.pooledTargetSlotClass }
        guard !isOrdinaryPoolFull(slotClass: sc) else { return object.release() }
        object._withUnsafeGuaranteedRef { $0.resetOrdinaryForPool(heap, recycleInto: self) }
        guard allowsObjectPooling, !isOrdinaryPoolFull(slotClass: sc) else { return object.release() }
        pushOrdinaryPool(object, slotClass: sc)
    }

    /// Fast registry-sweep recycle path. Caller already verified `allowsObjectPooling` and will
    /// call `heap.drainIfNeeded()` once after the sweep.
    @inline(__always)
    func recycleFromRegistry(_ object: Unmanaged<JSObject>, in heap: JSThreadHeap) {
        let kind: JSObject.Kind? = object._withUnsafeGuaranteedRef { $0.isPoolable ? $0.kind : nil }
        guard let kind else { return object.release() }
        switch kind {
        case .ordinary:
            recycleOrdinaryBySlotClass(object, in: heap)
        case .array:
            guard !arrayPool.isFull else { return object.release() }
            object._withUnsafeGuaranteedRef { $0.resetObjectFieldsForPool(heap, recycleInto: self) }
            guard allowsObjectPooling, !arrayPool.isFull else { return object.release() }
            arrayPool.pushUnmanaged(object)
        case .function:
            recycleShallowFunction(Unmanaged<JSFunction>.fromOpaque(object.toOpaque()), in: heap)
        default:
            object.release()
        }
    }

    /// Dedicated fast-path recycle for a uniquely owned, poolable script `JSFunction`.
    @inline(__always)
    func recycleShallowFunction(_ function: Unmanaged<JSFunction>, in heap: JSThreadHeap) {
        guard !functionPool.isFull else { return function.release() }
        var fastReset = false
        let refs = function._withUnsafeGuaranteedRef {
            fn -> (
                node: Unmanaged<JSFunctionNode>?, closure: Unmanaged<JSScope>?
            ) in
            let r = fn.takeScriptTarget()
            fn.forwarding = .none
            fastReset = fn.tryResetSimpleClosureForPool()
            return r
        }
        refs.node?.release()
        if let closure = refs.closure {
            if closure.isOnlyReference {
                if closure._withUnsafeGuaranteedRef({ !$0.hasResources }) {
                    heap.keepScopeUnmanagedNoDrain(closure)
                } else {
                    heap.discard(closure)
                }
            } else {
                closure.release()
            }
        }
        if !fastReset {
            function._withUnsafeGuaranteedRef { $0.resetObjectFieldsForPool(heap, recycleInto: self) }
        }
        guard allowsObjectPooling, !functionPool.isFull else { return function.release() }
        functionPool.pushUnmanaged(function)
    }

    @inline(__always)
    private func recyclePoolableUnmanaged(_ object: Unmanaged<JSObject>, in heap: JSThreadHeap) {
        let kind = object._withUnsafeGuaranteedRef { $0.kind }
        switch kind {
        case .ordinary:
            recycleOrdinaryBySlotClass(object, in: heap)
            heap.drainIfNeeded()
        case .array:
            guard !arrayPool.isFull else { return object.release() }
            object._withUnsafeGuaranteedRef { $0.resetForPool(heap, recycleInto: self) }
            guard allowsObjectPooling, !arrayPool.isFull else { return object.release() }
            arrayPool.pushUnmanaged(object)
        case .function:
            recycleShallowFunction(Unmanaged<JSFunction>.fromOpaque(object.toOpaque()), in: heap)
            heap.drainIfNeeded()
        default:
            object.release()
        }
    }

    /// Recycles a uniquely owned shallow poolable object without draining `heap`, for nested reuse
    /// while resetting a container object's slots. Caller must ensure `object.isShallow &&
    /// object.hasNoStoredValues && object.isPoolable && object.realm === self`.
    @inline(__always)
    func recycleShallow(_ object: Unmanaged<JSObject>, in heap: JSThreadHeap) {
        let kind = object._withUnsafeGuaranteedRef { $0.kind }
        switch kind {
        case .ordinary:
            recycleOrdinaryBySlotClass(object, in: heap)
        case .array:
            guard !arrayPool.isFull else { return object.release() }
            object._withUnsafeGuaranteedRef { $0.resetObjectFieldsForPool(heap, recycleInto: self) }
            guard allowsObjectPooling, !arrayPool.isFull else { return object.release() }
            arrayPool.pushUnmanaged(object)
        case .function:
            recycleShallowFunction(Unmanaged<JSFunction>.fromOpaque(object.toOpaque()), in: heap)
        default:
            object.release()
        }
    }

    @inline(__always)
    private func popAnyOrdinaryPool() -> Unmanaged<JSObject>? {
        if let ref = ordinaryPool.popUnmanaged() { return ref }
        if let ref = ordinarySlotPool1.popUnmanaged() { return ref }
        if let ref = ordinarySlotPool2.popUnmanaged() { return ref }
        if let ref = ordinarySlotPool3.popUnmanaged() { return ref }
        if let ref = ordinarySlotPool4.popUnmanaged() { return ref }
        if let ref = ordinarySlotPool5.popUnmanaged() { return ref }
        if let ref = ordinarySlotPool6.popUnmanaged() { return ref }
        return nil
    }

    @inline(__always)
    func takeOrdinaryObject(
        prototype: JSObject?,
        shape: JSShape,
        slots: UnsafeMutablePointer<JSValue>? = nil,
        slotClass: UInt8 = 0
    ) -> JSObject? {
        guard let object = popAnyOrdinaryPool()?.takeRetainedValue() else { return nil }
        object.reinitFromPool(prototype: prototype, shape: shape, slots: slots, slotClass: slotClass)
        return object
    }

    /// Pops a pooled ordinary object and returns both the owned `Unmanaged<JSObject>` and an
    /// uninitialized slot buffer of `slotClass`, reusing a retained slot buffer when available.
    @inline(__always)
    func takeOrdinaryObjectWithSlotsUnmanaged(
        prototype: JSObject?,
        shape: JSShape,
        slotClass: UInt8
    ) -> (object: Unmanaged<JSObject>, slots: UnsafeMutablePointer<JSValue>)? {
        guard let ref = popOrdinaryPool(slotClass: slotClass) ?? popAnyOrdinaryPool() else {
            return nil
        }
        let buffer = ref._withUnsafeGuaranteedRef {
            $0.reinitFromPoolWithSlots(prototype: prototype, shape: shape, slotClass: slotClass)
        }
        return (ref, buffer)
    }

    /// Fast accounting path for a freshly reinitialized pooled ordinary object already in this realm.
    @inline(__always)
    func addPooledOrdinary(_ object: Unmanaged<JSObject>, hasObjects: Bool) {
        quartersSinceCollection += 1
        objectsUntilSearch -= 1
        if objectsUntilSearch < 0 { dropDead() }
        if hasObjects {
            if !isClosed {
                object._withUnsafeGuaranteedRef { $0.markHoldsObjectsAndRegistered() }
                hasRegistrationsSinceDrop = true
                quartersSinceCollection += 4
                objects.append(object.retain())
                if objects.isWindowFull { objectsUntilSearch = 0 }
            } else {
                object._withUnsafeGuaranteedRef { $0.markHoldsObjectsAndRegister(in: self) }
            }
        }
    }

    @inline(__always)
    func lookupCopyStoredPlan(
        sourceShapeID: UInt32,
        excluded: PackedASCII
    ) -> (targetShape: JSShape, skippedMask: UInt64, keptCount: UInt8)? {
        guard let cache = copyStoredCache else { return nil }
        let idx = (Int(sourceShapeID) ^ excluded.hash) & Self.copyStoredCacheMask
        let entry = (cache + idx).pointee
        guard entry.sourceShapeID == sourceShapeID,
            entry.generation == shapes.generation.pointee,
            entry.excludedWord0 == excluded.word0,
            entry.excludedWord1 == excluded.word1,
            entry.excludedLength == excluded.length,
            let target = entry.targetShape
        else { return nil }
        return (target.takeUnretainedValue(), entry.skippedMask, entry.keptCount)
    }

    @inline(__always)
    func storeCopyStoredPlan(
        sourceShapeID: UInt32,
        excluded: PackedASCII,
        targetShape: JSShape,
        skippedMask: UInt64,
        keptCount: UInt8
    ) {
        let cache: UnsafeMutablePointer<CopyStoredEntry>
        if let existing = copyStoredCache {
            cache = existing
        } else {
            let allocated = UnsafeMutablePointer<CopyStoredEntry>.allocate(
                capacity: Self.copyStoredCacheMask + 1
            )
            allocated.initialize(repeating: CopyStoredEntry(), count: Self.copyStoredCacheMask + 1)
            copyStoredCache = allocated
            cache = allocated
        }
        let idx = (Int(sourceShapeID) ^ excluded.hash) & Self.copyStoredCacheMask
        (cache + idx).pointee = CopyStoredEntry(
            sourceShapeID: sourceShapeID,
            generation: shapes.generation.pointee,
            excludedWord0: excluded.word0,
            excludedWord1: excluded.word1,
            excludedLength: excluded.length,
            keptCount: keptCount,
            skippedMask: skippedMask,
            targetShape: .passUnretained(targetShape)
        )
    }

    @inline(__always)
    func takeCollection(isSet: Bool, initialCapacity: Int = 0) -> JSCollection {
        if let collection = isSet ? setCollectionPool.pop() : mapCollectionPool.pop() {
            collection.prepareForReuse(initialCapacity: initialCapacity)
            return collection
        }
        return JSCollection(isSet: isSet, initialCapacity: initialCapacity)
    }

    @inline(__always)
    func recycleCollectionUnmanaged(_ collection: Unmanaged<JSCollection>, in heap: JSThreadHeap) {
        let isSet = collection._withUnsafeGuaranteedRef { $0.isSet }
        let full = isSet ? setCollectionPool.isFull : mapCollectionPool.isFull
        guard allowsObjectPooling, !full else { return collection.release() }
        collection._withUnsafeGuaranteedRef { $0.resetForPool(heap, recycleInto: self) }
        guard allowsObjectPooling else { return collection.release() }
        if isSet {
            guard !setCollectionPool.isFull else { return collection.release() }
            setCollectionPool.pushUnmanaged(collection)
        } else {
            guard !mapCollectionPool.isFull else { return collection.release() }
            mapCollectionPool.pushUnmanaged(collection)
        }
    }

    @inline(__always)
    func takeArrayObject(prototype: JSObject, shape: JSShape) -> JSObject? {
        guard let object = arrayPool.pop() else { return nil }
        object.reinitFromPool(prototype: prototype, shape: shape)
        return object
    }

    @inline(__always)
    func takeFunction(
        _ node: JSFunctionNode,
        closure: JSScope,
        prototype: JSObject,
        shape: JSShape
    ) -> JSFunction? {
        guard let function = functionPool.pop() else { return nil }
        function.reinitFromPool(node, closure: closure, prototype: prototype, shape: shape)
        return function
    }

    @inline(__always)
    func takeFunction(
        _ node: JSFunctionNode,
        closure: JSScope,
        prototype: JSObject,
        shapes: JSShapeTable
    ) -> JSFunction? {
        guard let function = functionPool.pop() else { return nil }
        function.reinitFromPool(node, closure: closure, prototype: prototype, shapes: shapes)
        return function
    }

    @inline(__always)
    func takeClassElements() -> JSClassElements {
        classElementsPool.pop() ?? JSClassElements()
    }

    @inline(__always)
    func recycleClassElementsUnmanaged(_ elements: Unmanaged<JSClassElements>) {
        guard allowsObjectPooling, !classElementsPool.isFull else { return elements.release() }
        classElementsPool.pushUnmanaged(elements)
    }

    /// Records a newly linked class `(constructor, prototype)` pair for fast dead-pair reclamation.
    @inline(__always)
    func trackClassPair(_ constructor: JSObject, _ prototype: JSObject) {
        guard allowsObjectPooling, !sweepingClassPairs, constructor.isRegistered, prototype.isRegistered
        else { return }
        if recentClassPairs.count >= Self.recentClassPairBatch {
            sweepRecentClassPairs(keepTrailing: true)
        }
        recentClassPairs.append(
            ClassPair(constructor: .passRetained(constructor), prototype: .passRetained(prototype))
        )
    }

    private func clearRecentClassPairs() {
        guard !recentClassPairs.isEmpty else { return }
        var pairs = ContiguousArray<ClassPair>()
        swap(&pairs, &recentClassPairs)
        for pair in pairs {
            pair.constructor.release()
            pair.prototype.release()
        }
    }

    @inline(never)
    private func sweepRecentClassPairs(keepTrailing: Bool) {
        guard !sweepingClassPairs, !recentClassPairs.isEmpty else { return }
        sweepingClassPairs = true
        defer { sweepingClassPairs = false }
        swap(&sweepClassPairBuffer, &recentClassPairs)
        let trailing: ClassPair? =
            if keepTrailing && sweepClassPairBuffer.count > 1 { sweepClassPairBuffer.removeLast() } else {
                nil
            }
        if let trailing { recentClassPairs.append(trailing) }
        guard allowsObjectPooling else {
            for pair in sweepClassPairBuffer {
                pair.constructor.release()
                pair.prototype.release()
            }
            sweepClassPairBuffer.removeAll(keepingCapacity: true)
            return
        }
        let expectedRetainCount = Self.singleRetainCount + 2
        let heap = JSThreadHeap.unretained.takeUnretainedValue()
        var reclaimedPairs = 0
        for pair in sweepClassPairBuffer {
            let isDeadPair =
                allowsObjectPooling
                && Self.rawRetainCount(pair.constructor) == expectedRetainCount
                && Self.rawRetainCount(pair.prototype) == expectedRetainCount
                && pair.constructor._withUnsafeGuaranteedRef { ctor in
                    pair.prototype._withUnsafeGuaranteedRef { proto in
                        ctor.isClassConstructorPairCandidate(linking: proto)
                            && proto.isClassPrototypePairCandidate(linking: ctor)
                    }
                }
            if isDeadPair {
                pair.prototype._withUnsafeGuaranteedRef { $0.breakDeadClassObject(heap, recycleInto: self) }
                pair.constructor._withUnsafeGuaranteedRef { $0.breakDeadClassObject(heap, recycleInto: self) }
                reclaimedPairs += 1
            }
            pair.constructor.release()
            pair.prototype.release()
        }
        sweepClassPairBuffer.removeAll(keepingCapacity: true)
        if reclaimedPairs > 0 {
            heap.drainIfNeeded()
            let dropped = dropDeadReturningDropped()
            // `dropDead()` already credits entries dropped from the recent window; only add the
            // difference for any reclaimed pair that had already settled outside that window.
            let extra = max(0, reclaimedPairs * 8 - dropped.objects * 4)
            if extra > 0 { quartersSinceCollection = max(0, quartersSinceCollection - extra) }
        }
    }

    func clearObjectPools() {
        ordinaryPool.clear()
        ordinarySlotPool1.clear()
        ordinarySlotPool2.clear()
        ordinarySlotPool3.clear()
        ordinarySlotPool4.clear()
        ordinarySlotPool5.clear()
        ordinarySlotPool6.clear()
        arrayPool.clear()
        functionPool.clear()
        classElementsPool.clear()
        setCollectionPool.clear()
        mapCollectionPool.clear()
        if let cache = copyStoredCache {
            cache.initialize(repeating: CopyStoredEntry(), count: Self.copyStoredCacheMask + 1)
        }
    }

    private func beginCollectRecycling(inScript: Bool, hasHostCache: Bool) {
        if inScript && !hasHostCache && !hasWeakRefs && finalizationRegistries.isEmpty && !isClosed
            && !isReleaseDue
        {
            isRecyclingOnCollect = true
            stagedOrdinaryCount = 0
            stagedArrayCount = 0
            stagedFunctionCount = 0
        }
    }

    @inline(__always)
    func stageObjectForPool(_ object: JSObject) {
        switch object.kind {
        case .ordinary:
            guard stagedOrdinaryCount < Self.maximumPoolSize else { return }
            stagedOrdinaryCount += 1
            stagedObjects.append(.passRetained(object))
        case .array:
            guard stagedArrayCount < Self.maximumPoolSize else { return }
            stagedArrayCount += 1
            stagedObjects.append(.passRetained(object))
        case .function:
            guard stagedFunctionCount < Self.maximumFunctionPoolSize else { return }
            stagedFunctionCount += 1
            stagedObjects.append(.passRetained(object))
        default:
            break
        }
    }

    @inline(__always)
    func stageClassElementsForPool(_ elements: JSClassElements) {
        guard stagedClassElements.count < Self.maximumPoolSize else { return }
        stagedClassElements.append(.passRetained(elements))
    }

    private func finishCollectRecycling() {
        isRecyclingOnCollect = false
        let canKeep = !hasWeakRefs && finalizationRegistries.isEmpty && !isClosed && !isReleaseDue
        if !stagedClassElements.isEmpty {
            for elements in stagedClassElements {
                if canKeep && !classElementsPool.isFull && elements.isOnlyReference {
                    classElementsPool.pushUnmanaged(elements)
                } else {
                    elements.release()
                }
            }
            stagedClassElements.removeAll(keepingCapacity: true)
        }
        if !stagedObjects.isEmpty {
            for object in stagedObjects {
                if canKeep && object.isOnlyReference {
                    let kind = object._withUnsafeGuaranteedRef { $0.kind }
                    switch kind {
                    case .ordinary where !ordinaryPool.isFull:
                        object._withUnsafeGuaranteedRef { $0.detachForPoolAfterCollection() }
                        ordinaryPool.pushUnmanaged(object)
                    case .array where !arrayPool.isFull:
                        object._withUnsafeGuaranteedRef { $0.detachForPoolAfterCollection() }
                        arrayPool.pushUnmanaged(object)
                    case .function where !functionPool.isFull:
                        let fn = Unmanaged<JSFunction>.fromOpaque(object.toOpaque())
                        fn._withUnsafeGuaranteedRef { $0.detachForPoolAfterCollection() }
                        functionPool.pushUnmanaged(fn)
                    default:
                        object.release()
                    }
                } else {
                    object.release()
                }
            }
            stagedObjects.removeAll(keepingCapacity: true)
        }
    }

    /// Whether enough has been allocated since the last cycle pass to justify another. Only what is
    /// registered can be part of a cycle, but a cycle can keep any number of other objects alive.
    var isDueForCollection: Bool { quartersSinceCollection >= collectionInterval * 4 }

    init() { shapes.enter(self) }

    /// Fast accounting path for a fresh object already created with `realm.shapes` that needs no registration.
    @inline(__always)
    func addUnregisteredObject() {
        quartersSinceCollection += 1
        objectsUntilSearch -= 1
        if objectsUntilSearch < 0 { dropDead() }
    }

    /// Makes a new object one of this realm. It is registered now or when it first needs to be.
    ///
    /// This can release other objects.
    @inline(__always)
    func add(_ object: JSObject) {
        object.enter(self)
        quartersSinceCollection += 1
        objectsUntilSearch -= 1
        if objectsUntilSearch < 0 { dropDead() }
        if object.needsRegistration { object.registerInRealm() }
    }

    @inline(never)
    private func dropDead() {
        _ = dropDeadReturningDropped()
    }

    @inline(never)
    private func dropDeadReturningDropped() -> (objects: Int, scopes: Int) {
        objectsUntilSearch = Self.searchInterval
        hasRegistrationsSinceDrop = false
        let heap = JSThreadHeap.unretained.takeUnretainedValue()
        // The functions go first, because they hold scopes. Defer settling `objects` until after
        // any isolated closure-cycle sweep so objects kept alive only by a broken scope are dropped
        // in the recent window instead of aging into the settled region.
        let willSweepScopes = allowsObjectPooling && !sweepingClosureCycles && scopes.hasRecentEntries
        var droppedObjects = objects.dropRecent(allowSettle: !willSweepScopes, realm: self, heap: heap)
        var droppedScopes = scopes.dropRecent(heap: heap)
        if willSweepScopes {
            var brokeAny = false
            if scopes.hasRecentEntries {
                sweepingClosureCycles = true
                scopes.snapshotRecent(
                    where: { $0.canFormIsolatedClosureCycle },
                    into: &sweepScopeBuffer
                )
                let count = sweepScopeBuffer.count
                if count > 0 {
                    for index in 0..<count {
                        let scopeRef = sweepScopeBuffer[index]
                        if allowsObjectPooling,
                            scopeRef._withUnsafeGuaranteedRef({
                                $0.tryBreakIsolatedClosureCycle(in: self, heap: heap, callerRetains: 1)
                            })
                        {
                            brokeAny = true
                        }
                        scopeRef.release()
                    }
                    sweepScopeBuffer.removeAll(keepingCapacity: true)
                    if brokeAny {
                        heap.drainIfNeeded()
                        droppedObjects += objects.dropRecent(realm: self, heap: heap)
                        droppedScopes += scopes.dropRecent(heap: heap)
                    }
                }
                sweepingClosureCycles = false
            }
            if !brokeAny && objects.isWindowFull {
                objects.settleRecent(realm: self, heap: heap)
            }
        }
        // Credit 4 quarters per dropped registration plus 87.5% of the per-object allocation tick
        // for dropped objects so short-lived loops do not thrash `collectCycles`.
        let credit = (droppedObjects + droppedScopes) * 4 + (droppedObjects - (droppedObjects >> 3))
        if credit > 0 { quartersSinceCollection = max(0, quartersSinceCollection - credit) }
        return (droppedObjects, droppedScopes)
    }

    /// Only `JSObject.registerInRealm` calls this, for an object that is not registered yet.
    func register(_ object: JSObject) {
        assert(object.realm === self && !object.isRegistered)
        guard !isClosed else { return }
        object.markRegistered()
        hasRegistrationsSinceDrop = true
        quartersSinceCollection += 4
        objects.append(.passRetained(object))
        if objects.isWindowFull { objectsUntilSearch = 0 }
    }

    func add(_ scope: JSScope) {
        // This can run code of the host, so it comes first.
        if scopes.isWindowFull {
            let heap = JSThreadHeap.unretained.takeUnretainedValue()
            // Sweep dead recent objects first so dead closures release their scopes before
            // `scopes.dropRecent()` settles survivors (matching `dropDeadReturningDropped()`).
            var droppedObjects = 0
            if objects.hasRecentEntries {
                droppedObjects = objects.dropRecent(allowSettle: false, realm: self, heap: heap)
            }
            let droppedScopes = scopes.dropRecent(heap: heap)
            objectsUntilSearch = Self.searchInterval
            let credit =
                (droppedObjects + droppedScopes) * 4 + (droppedObjects - (droppedObjects >> 3))
            if credit > 0 { quartersSinceCollection = max(0, quartersSinceCollection - credit) }
        }
        guard !scope.registeredInRealm, !isClosed else { return }
        scope.registeredInRealm = true
        hasRegistrationsSinceDrop = true
        quartersSinceCollection += 4
        scopes.append(.passRetained(scope))
    }

    func finishRegistration(queuedJobsRemain: Bool = false) {
        clearRecentClassPairs()
        clearClassPlans()
        if hasRegistrationsSinceDrop || !finalizationRegistries.isEmpty || hasWeakRefs {
            dropDead()
        }
        clearObjectPools()
        if !finalizationRegistries.isEmpty {
            compactFinalizationRegistries()
            // The next ordinary job can observe a WeakRef, but cleanup callbacks
            // wait for the queue to drain. Keep dropping recent allocations above.
            deferredFinalizationSweep = queuedJobsRemain && !hasWeakRefs
            if !deferredFinalizationSweep { sweepForFinalization() }
        }
    }

    private func sweepForFinalization() {
        deferredFinalizationSweep = false
        guard !finalizationRegistries.isEmpty,
            hasWeakRefs || finalizationRegistries.contains(where: { $0.value?.hasRegistrations == true })
        else { return }
        objects.compact()
        scopes.compact()
    }

    func registerFinalizationRegistry(_ registry: JSFinalizationRegistry) {
        finalizationRegistries.append(FinalizationReference(value: registry))
        if finalizationRegistries.count > finalizationRegistryCompactionThreshold {
            compactFinalizationRegistries()
        }
    }

    var pendingFinalizationCount: Int {
        guard !finalizationRegistries.isEmpty else { return 0 }
        // A limited or reentrant checkpoint can ask before the queue drains.
        if deferredFinalizationSweep { sweepForFinalization() }
        var count = 0
        for entry in finalizationRegistries {
            if let registry = entry.value, registry.cleanupCallback != nil {
                count += registry.deadCellCount
            }
        }
        return count
    }

    func takeNextFinalizationCleanup() -> (callback: JSObject, heldValue: JSValue)? {
        guard !finalizationRegistries.isEmpty else { return nil }
        var hasDeadEntries = false
        for entry in finalizationRegistries {
            guard let registry = entry.value else {
                hasDeadEntries = true
                continue
            }
            guard let callback = registry.cleanupCallback else { continue }
            if let heldValue = registry.takeDeadCellHeldValue() {
                if hasDeadEntries { compactFinalizationRegistries() }
                return (callback, heldValue)
            }
        }
        if hasDeadEntries { compactFinalizationRegistries() }
        return nil
    }

    private func compactFinalizationRegistries() {
        finalizationRegistries.removeAll { $0.value == nil }
        finalizationRegistryCompactionThreshold = max(64, finalizationRegistries.count * 2)
    }

    /// Claim only previously unowned host values. Mark before descending
    /// to handle cyclic graphs without recursion or evaluating getters.
    @discardableResult
    func adopt(_ value: JSValue) -> JSValue {
        guard case .object(let root) = value, root.realm == nil else { return value }
        var pending = [root]
        while let object = pending.popLast() {
            guard object.realm == nil else { continue }
            add(object)
            guard object.holdsObjects else { continue }
            for case .object(let element) in object.elements.buffer { pending.append(element) }
            for case .object(let child) in object.storedValues { pending.append(child) }
        }
        return value
    }

    /// Frees the objects and scopes that only reference cycles keep alive.
    ///
    /// Anything the embedding application, a queued job or a running call still holds stays
    /// intact, together with everything reachable from it. The next pass waits until as many
    /// allocations have been made as survived this one, so the work stays proportional to them.
    @discardableResult
    func collectCycles(in interpreter: JSInterpreter, cache: (any JSHostObjectCache)?) -> JSCycleCollection {
        guard !collecting else { return JSCycleCollection(examined: 0, reclaimed: 0) }
        var parts = [CollectedRealm(interpreter: interpreter, cache: cache)]
        for held in cache?.heldRealms() ?? [] where held.context.canCollectCycles {
            parts.append(
                CollectedRealm(
                    interpreter: held.context.interpreter,
                    cache: held.context.hostObjectCache,
                    held: held
                )
            )
        }
        for part in parts {
            part.realm.clearRecentClassPairs()
            part.realm.clearClassPlans()
            part.realm.clearObjectPools()
        }
        for part in parts { part.realm.collecting = true }
        for part in parts { part.prepare() }
        var graph = JSReferenceGraph(registeredCount: parts.reduce(0) { $0 + $1.count })
        for index in parts.indices { parts[index].enroll(in: &graph) }
        for part in parts { if let hold = part.held?.hold { graph.setHold(hold, of: part.region) } }
        for part in parts {
            part.realm.beginCollectRecycling(
                inScript: part.interpreter.activations > 0,
                hasHostCache: part.cache != nil
            )
        }
        let outcome = graph.releaseUnreachable()
        // The graph keeps every holder until each registry has got back those that stay.
        for part in parts { part.restore(from: &graph) }
        graph.releaseHolders()
        for part in parts { part.realm.finishCollectRecycling() }
        for part in parts {
            part.realm.shapes.prune()
            if !graph.isOpen(part.region) { part.held?.close() }
        }
        collectionInterval = max(JSRealm.minimumCollectionInterval, outcome.examined - outcome.reclaimed)
        for part in parts { part.realm.collecting = false }
        for part in parts where part.realm.isReleaseDue {
            part.realm.isReleaseDue = false
            part.interpreter.releaseObjectGraph()
        }
        return outcome
    }

    /// Counts the objects of a realm that this one now keeps alive as its own allocations.
    func countAllocations(of other: JSRealm) {
        quartersSinceCollection += (other.objects.count + other.scopes.count) * 4
    }

    /// One realm's share of a cycle pass.
    private struct CollectedRealm {
        let interpreter: JSInterpreter
        let cache: (any JSHostObjectCache)?
        var held: JSHeldRealm?
        /// The number that the graph gives the realm.
        private(set) var region: Int32 = 0
        /// The positions of the registered objects and scopes in the graph.
        private var objects = 0..<0
        private var scopes = 0..<0

        init(interpreter: JSInterpreter, cache: (any JSHostObjectCache)?, held: JSHeldRealm? = nil) {
            self.interpreter = interpreter
            self.cache = cache
            self.held = held
        }

        var realm: JSRealm { interpreter.realm }
        /// The registered holders and the roots of the interpreter.
        var count: Int { realm.objects.count + realm.scopes.count + 32 }

        func prepare() {
            // An in-script pass preserves the turn's kept objects (WeakRef / FinalizationRegistry).
            // Revisit those roots at the usual outermost boundary only when this realm uses them,
            // avoiding an immediate redundant full pass at settle() when nothing was turn-pinned.
            realm.needsIdleCollection =
                interpreter.activations > 0
                && (realm.hasWeakRefs || !realm.finalizationRegistries.isEmpty)
            if realm.hasWeakRefs || !realm.finalizationRegistries.isEmpty {
                realm.objects.compact()
                realm.scopes.compact()
            } else {
                realm.objects.dropRecent()
                realm.scopes.dropRecent()
            }
        }

        /// The registries hand over their references, so that the graph has the only one that the realm
        /// holds.
        mutating func enroll(in graph: inout JSReferenceGraph) {
            region = graph.addRegion(realm, cache: cache)
            for object in interpreter.permanentObjects { graph.enroll(.passRetained(object), in: region) }
            graph.enroll(.passRetained(interpreter.globalObjectScope), in: region)
            graph.enroll(.passRetained(interpreter.globalScope), in: region)
            let firstObject = graph.holderCount
            realm.objects.removeAll { graph.enroll($0, in: region) }
            let firstScope = graph.holderCount
            realm.scopes.removeAll { graph.enroll($0, in: region) }
            objects = firstObject..<firstScope
            scopes = firstScope..<graph.holderCount
        }

        func restore(from graph: inout JSReferenceGraph) {
            graph.moveObjects(in: objects) { realm.objects.append($0) }
            graph.moveScopes(in: scopes) { realm.scopes.append($0) }
            realm.objects.settle()
            realm.scopes.settle()
            realm.quartersSinceCollection = 0
        }
    }

    /// Empties everything that the realm has registered, which breaks every reference cycle.
    func releaseReferences() {
        isClosed = true
        clearRecentClassPairs()
        clearObjectPools()
        clearClassShapeCache()
        finalizationRegistries.removeAll()
        var liveObjects = ContiguousArray<Unmanaged<JSObject>>()
        var liveScopes = ContiguousArray<Unmanaged<JSScope>>()
        liveObjects.reserveCapacity(objects.count)
        liveScopes.reserveCapacity(scopes.count)
        objects.removeAll { liveObjects.append($0) }
        scopes.removeAll { liveScopes.append($0) }
        for object in liveObjects { object._withUnsafeGuaranteedRef { $0.releaseReferences() } }
        for scope in liveScopes { scope._withUnsafeGuaranteedRef { $0.releaseReferences() } }
        for object in liveObjects { object.release() }
        for scope in liveScopes { scope.release() }
    }
}
