# JavaScript engine: implementation plan for #1656, #1657, #1658, #1659

Checked by reading the code at commit 127466197. Nothing was built or run for this plan. Sizes are counted from field layout. Every speed figure is a prediction unless it is quoted from #1534. Paths are relative to `Sources/JavaScript/`; line numbers drift after change 1.

## 0. Shared decisions

### 0.1 Design choices

| Topic | Decision | Reason |
|---|---|---|
| Prototype: in the shape or the object | In the object, as `prototypeRef: Unmanaged<JSObject>?` holding +1 | Shapes then hold no script object, so `CycleCollection` never sees them. A chain walk retains nothing. |
| Shape identity in caches | Process-unique `UInt32` ID, mirrored in the object as `shapeID` | Caches hold no references, are never cleared, and cannot match a recycled address. |
| Running out of IDs | The counter is an `Atomic<UInt64>`. Values past `UInt32.max - 1` become 0, which means uncacheable. Prune generations use a second counter with the same rule | A wrapped ID would let an old entry read a wrong slot. |
| Parent shape | Strong reference from child to parent. The table holds the child; the parent's transition entry is unmanaged | A child held by the host keeps its parents alive after shutdown. "No children" is then just "one reference". Release nests at most 256 small deinits. |
| Room for `shapeID` in an 80-byte object | Drop `graphPass`. An object is in the graph if `holders[graphPosition]` is that object | A stale or foreign position fails the check, so nothing needs clearing. |
| Slot storage | Raw `UnsafeMutablePointer<JSValue>` plus a `UInt8` size class, from change 1 on | Avoids a second rewrite in change 2. Change 1 uses malloc; change 2 adds free lists behind the same functions. |
| Elements | Stay `[JSValue]` | The stdlib interface treats `Array` storage as always native when the element is not a class, so `ContiguousArray` gains nothing here. |
| Accessors in slots | Two consecutive slots, getter then setter. Host accessors keep an index into a side array | Each slot is a plain `JSValue`, so collector, release and caches need one loop. |
| Read cache layout | Own-data hit held separately (`ownShape`, `ownSlot`), then one inline general entry, then three more on demand | An own hit is one 4-byte compare and one load. |
| Cache location | Trivial structs in memory owned by the code object. Change 1: chunked arena. Change 3: flat arrays indexed by operand | Fill and hit functions take a cache pointer, so they do not change in change 3. |
| `object.realm` | Stored field in change 1. Change 2 moves it to `shape.realm` (strong) | Needs the shutdown rule in 0.3. |
| Private names | `JSShapeKey` has a `.privateName` case from change 1, unused until change 4. Only names of class bodies move to slots. `JSHostSlot` values and host exception attributes stay in a dictionary in `extra` | `JSHostSlot` deletes entries (JSHostInterface.swift:335), which would turn wrappers into dictionaries. |
| Suspended frame | One type, `JSCoroutine` | Its function is `registers[-2]`. |
| Exception entry | One 24-byte struct with scope depth, strictness and kind | Int32 fields need no nesting limit or escape table. |
| Leaving the loop on suspension | `execute` returns normally; the caller reads `coroutine.state` | No extra result type in the hot function. |
| Bridge to the evaluator | `evaluate` and `evaluateCallee` in change 3, deleted in change 4 | One operation, one name. |
| Literal shapes | Built once, in change 1, as `JSLiteralPlan`, outside the node classes | Change 3 reuses it. |
| JSValue | Keep the enum (18 bytes, stride 24) | A 16-byte value is a separate decision after change 3, with a profile. Use `MemoryLayout<JSValue>.stride`; never write 24. |

### 0.2 Work left out because a later change deletes it
- No literal plan in the evaluator. Its sites use `reserveSlots` and `define`; change 4 compiles most of that code.
- No retain/release work in `CompiledCalls`, `CompiledExpressions` or `CompiledStatements`. Change 1 only replaces the `site:` argument with a cache pointer and adds about 20 lines to `JSObjectLiteral`.
- `initialRegExpProperties` and `initialMatchProperties` become fixed shapes. No template maps are kept.

### 0.3 Rules for all four changes
1. **Slot writes** go through `storeSlot`, `appendSlot` and `adoptSlots`. Change 2 adds its write barrier there only.
2. **Lookup state** (`shape`, `proxy`, `typedArray`, `hostProperties`, `usesIntrinsicPrototype` and, until change 2, `realm`) changes only through setters that call `refreshShapeID()`. `JSRealm.register` (Realm.swift:84) and the permanent objects in `JSInterpreter.init` assign `realm`, so both are covered.
3. **Release order:** move the old value out, store the new one, then release the old one. A release can run a chain of deinits.
4. **Borrowed references:** no pointer into slots, elements or bindings, and no unmanaged shape (`JSLiteralPlan.shape`, `JSWriteEntry.next`), is held across `step()`, a call or an allocation. Validate the generation after the last such point, immediately before use.
5. **Cycle reports:**
   - Each stored strong reference is reported once.
   - A copy-on-write container is claimed (`claimStorage()`) before its contents are reported, so it must be a `var` in its owner. This covers bound arguments, `JSFrameExtras.arguments` and async generator requests.
   - Shapes, tables, caches and constant pools hold no script object and are not reported.
   - Registers, scope and extras of a running frame are not reported, which makes them roots.
6. **Realm identity survives release.** An object of a dead context keeps its old realm, so a later context cannot adopt it (comment at Realm.swift:1). From change 2, `releaseReferences()` moves the object to `realm.shapes.emptyShape()`, never to a shape without a realm.
7. **Realm shutdown (change 2):** `shape.realm` is strong and the realm owns its shapes, which is a cycle. `releaseObjectGraph()` ends with `shapes.close()`, which drops every shape the table holds. After that `child(of:)` returns nil (the object becomes a dictionary) and `emptyShape()` creates unlisted shapes. The unmanaged child entries of a shape are not read once the table is closed.
8. **Exotic keys:**
   - A site whose fixed name satisfies `integerIndexedKey` (array indexes, `-0`, `NaN`, `Infinity` and other canonical numbers) never uses a name cache. Decide this once per site.
   - An integer key may use stored names only when `kindClass` is `.ordinary` or `.function`. `shapeID != 0` does not imply that.
9. **Thresholds** choose a representation only. No key count, depth or shape count makes an operation fail.
10. **Tests:** `agent/test <Suite>` per step. Run `agent/test -p JavaScriptTests` (includes the pinned Test262 corpus), `-p WebTests`, `-p BrowserTests` and `-p SourceIndependenceTests` once per branch. Format touched files only.
11. **Measurement:** three alternating release runs of base and branch on one idle Mac, `Benchmarks -f js.`, plus `agent/js-bench/compare.mjs`. Put our engine in the first column.

Package API that `Sources/Web` and `WebAssemblyBindings` use keeps its signatures: `hostState`, `dateValue`, `allowsPrivateElements`, `defineLiveProperties`, `defineNamedProperties`, `defineConstant`, `JSObject()`, `JSObject(prototype:)`, `JSHostSlot`, `visitCached`, `link`. The only addition is a defaulted parameter in change 4.

---

## 1. #1656 Shapes and inline caches

### 1.1 Data structures

```swift
// JSShape.swift (new)
struct JSPropertyAttributes: OptionSet {          // 1 byte
    let rawValue: UInt8
    static let writable = Self(rawValue: 1), enumerable = Self(rawValue: 2), configurable = Self(rawValue: 4)
    static let accessor = Self(rawValue: 8)       // slots: getter, setter; .object or .undefined
    static let host = Self(rawValue: 16)          // slot holds .number(index into HostProperties.accessors)
    static let lazy = Self(rawValue: 32)          // function length/name/prototype, not stored yet
    static let plain: Self = [.writable, .enumerable, .configurable]
}
enum JSShapeKey: Hashable { case string(JSString), symbol(JSSymbol), privateName(JSPrivateName) }
struct JSShapeProperty { var slot: UInt32; var sequence: Int32; var attributes: JSPropertyAttributes } // stride 12

/// Shared by one lineage of shapes and append-only there, or owned by one dictionary.
final class JSPropertyTable {
    var keys: ContiguousArray<JSShapeKey>             // separate, so reading a property never copies a key
    var properties: ContiguousArray<JSShapeProperty>
    var strings: FastStringMap<JSString, Int>         // key -> index
    var others: [JSShapeKey: Int]
    // Dictionary mode only:
    var freeSlots: [UInt32]; var removed: Int; var nextSequence: Int32
    var isOrdered: Bool                               // false once a reserved sequence is filled late
}

enum JSTransition: Hashable {
    case add(JSShapeKey, JSPropertyAttributes)
    case configure(index: Int32, JSPropertyAttributes)  // copies the table
    case integrity(JSIntegrity)                         // preventExtensions, seal, freeze; copies the table
}
enum JSKindClass: UInt8 { case ordinary, function, array, string, arguments, typedArray }
// `ordinary` covers every other kind, which store integer keys under their decimal spelling.

/// Process-wide. Returns 0 after the last 32-bit value. 0 and .max are never issued.
enum JSShapeIDs { static func next() -> UInt32; static func nextGeneration() -> UInt32 }

final class JSShape {
    fileprivate(set) var id: UInt32                   // 0: caches must not use it
    let table: JSPropertyTable
    private(set) var count: UInt32                    // visible entries of `table`
    private(set) var slotCount: UInt32
    struct Flags: OptionSet { let rawValue: UInt16 }  // dictionary, nonExtensible, mayHoldIndexKeys,
    var flags: Flags                                  // hasSymbols, hasPrivateNames, hasLazy,
                                                      // absenceObserved, allPlain, isDetachedRoot
    let kindClass: JSKindClass
    let depth: UInt16
    var observations: UInt8                           // dictionary IDs issued, stops at 255
    var quietLookups: UInt8                           // uncached lookups since the last change, stops at 255
    let parent: JSShape?                              // strong
    let transition: JSTransition?
    fileprivate var childCount: UInt32                // all; children with origin .data are also counted alone
    fileprivate var lastChild: Unmanaged<JSShape>?
    fileprivate var children: JSShapeChildren?        // allocated for the second child
    func index(of key: JSShapeKey) -> Int?            // one probe, then `index < count`
    func index(packed: PackedASCII) -> Int?
}
final class JSShapeChildren {
    var plainAdds: FastStringMap<JSString, JSShapeRef>
    var others: [JSTransition: Unmanaged<JSShape>]
}

final class JSShapeTable {                            // JSRealm.shapes
    private var all: [JSShape]                        // strong; a parent precedes its children
    private(set) var isOpen: Bool
    let generation: UnsafeMutablePointer<UInt32>      // a fresh process-wide value after each prune that frees
    func root(_: JSKindClass) -> JSShape
    let functionRoot, constructorRoot: JSShape        // lazy length, name[, prototype] at 0...2
    lazy var iteratorResult, matchResult, regExp: JSShape
    func child(of: JSShape, _: JSTransition) -> JSShape?   // nil: switch to a dictionary
    func makeDictionary(from: JSShape) -> JSShape
    func prune()
    /// id 0, for objects without a realm. Shared by all threads and never written.
    nonisolated(unsafe) static let detachedRoots: [JSShape]
}

// SlotBuffer.swift (new)
enum JSSlotBuffer {                                   // classes 2,3,4,6,8,12,16, then growth by 1.5
    static func sizeClass(for count: Int) -> UInt8    // 0 = no buffer
    static func capacity(of: UInt8) -> Int
    static func allocate(_: UInt8) -> UnsafeMutablePointer<JSValue>
    static func free(_: UnsafeMutablePointer<JSValue>, _: UInt8)
}

// JSObject: removes storage, symbolStorage, baseShapeID, nextSequence, lazyFunctionBits,
// lazyFunctionSequenceBase, extensible, supportsPackedLookup. `kind` becomes immutable (no caller sets it).
private(set) var shape: JSShape
private(set) var slots: UnsafeMutablePointer<JSValue>?
private(set) var slotClass: UInt8
private(set) var shapeID: UInt32                      // shape.id, or 0 when the object is uncacheable
private(set) var prototypeRef: Unmanaged<JSObject>?   // +1; `prototype` becomes computed

/// Fixed names come from source code or the engine. Data names come from computed keys or parsed data.
enum JSKeyOrigin { case fixed, data }

extension JSObject {                                  // the only access to stored properties
    func storedProperty(_: JSPropertyKey) -> JSProperty?
    func storedData(packed: PackedASCII) -> JSValue?
    func storeData(_: JSPropertyKey, packed: PackedASCII?, _: JSValue, origin: JSKeyOrigin) -> Bool
    func setStored(_: JSPropertyKey, _: JSProperty, sequence: Int32?, origin: JSKeyOrigin)
    func removeStored(_: JSPropertyKey)
    func forEachStored(_: (JSPropertyKey, JSProperty) throws -> Void) rethrows  // no private names
    var hasStoredNames: Bool { get }                  // string keys only, as `storage.isEmpty` tests today
    var hasStoredSymbols: Bool { get }
    var mayHoldIndexKeys: Bool { get }
    var storesIntegerNames: Bool { get }              // kindClass is .ordinary or .function
    func reserveSlots(_: Int); func useDictionaryProperties()
    func observedShapeID(absence: Bool) -> UInt32?    // nil: do not cache
    func storeSlot(_: Int, _: JSValue)
    func appendSlot(_: JSValue, moving next: JSShape)
    func adoptSlots(_: UnsafeMutablePointer<JSValue>, _ sizeClass: UInt8, shape: JSShape)
}

// PropertyCache.swift (new). Trivial types.
struct JSReadEntry {                                  // size 30, stride 32
    enum Kind: UInt8 { case none, data, getter, absent }   // `data` covers depth 0 and inherited
    var receiver: UInt32 = .max; var slot: UInt32 = 0
    var hops: (UInt32, UInt32, UInt32, UInt32, UInt32) = (0, 0, 0, 0, 0)
    var kind = Kind.none; var depth: UInt8 = 0
}
struct JSReadCache {                                  // stride 48
    var ownShape: UInt32 = .max; var ownSlot: UInt32 = 0
    var more: UnsafeMutablePointer<JSReadEntry>?      // three further ways, allocated when needed
    var first = JSReadEntry()
    var count: UInt8 = 0; var misses: UInt8 = 0       // when full, `misses` wrapping to 0 empties the ways
}
struct JSWriteEntry {
    enum Kind: UInt8 { case none, ownData, add, setter }
    var next: Unmanaged<JSShape>?                     // usable only if `generation` matches
    var receiver: UInt32 = .max; var slot: UInt32 = 0; var generation: UInt32 = 0
    var hops: (UInt32, UInt32, UInt32, UInt32, UInt32) = (0, 0, 0, 0, 0)
    var kind = Kind.none; var depth: UInt8 = 0        // top bit: the chain must end after the last hop
}
struct JSWriteCache {
    var ownShape: UInt32 = .max; var ownSlot: UInt32 = 0
    var more: UnsafeMutablePointer<JSWriteEntry>?; var first = JSWriteEntry()
    var count: UInt8 = 0; var misses: UInt8 = 0
}
struct JSLookupCache {                                // per interpreter: evaluator and megamorphic sites
    struct Line { var key: PackedASCII; var entry: JSReadEntry }   // stride 56
    let lines: UnsafeMutablePointer<Line>             // 512 lines, 28 KB, about today's size
}
final class JSPropertyCaches { /* chunked arena owned by JSCompiledFunction; deleted in change 3 */ }

// LiteralPlan.swift (new). Survives change 3.
struct JSLiteralPlan {                                // fixed, distinct, non-index keys, no __proto__,
    let keys: [JSString]                              // only .value properties
    var shape: Unmanaged<JSShape>?; var generation: UInt32
}
```

### 1.2 Behaviour
- **Transitions:** adding at the tip appends to the shared table. Adding at a branch copies the visible prefix once. Deleting the last-added key returns to the parent.
- **Dictionary mode** starts in any of these cases:
  - another key is deleted
  - the 129th named key, or an index key at 16 or more entries
  - a key of origin `.data` at 32 or more, or added to a shape that has 64 or more children made for `.data` keys and none for this key. Children from source code do not count. A refused key counts towards the next prune
  - depth above 256
  - the object has no realm, or the realm's table is closed
  - `useDictionaryProperties()` is called: permanent objects, `makeConstructor`, host interface prototypes, objects with lazy schemas, the global object
- **Origin `.data`:** computed member writes, `JSON.parse` (Intrinsics+JSON.swift:99), `Object.fromEntries`, grouping, object spread and rest, `Object.assign`, `super[key] = value`, the built-in functions that define or set a property by key, keys that pass through a proxy, structured clone, keyed iterator helpers. An array of records with equal keys still shares shapes through `lastChild`.
- **Dictionary IDs** are issued only when a cache wants to fill.
  - Delete, reconfigure and integrity change reset the ID. An add resets it only if absence was observed. A value write never does.
  - A new ID needs `quietLookups >= observations`. The first is immediate. A dictionary that keeps changing waits up to 255 lookups per ID, and one that settles becomes cacheable again. This matters for the global object, which changes often while a page loads.
- **Uncacheable (`shapeID` 0):** proxy, `hostProperties.value != nil`, `usesIntrinsicPrototype`, no realm, or no IDs left. A lazy host schema alone is cacheable: materialize the key first, and never cache absence of an unresolved lazy key.
- **Inherited hit:** walk the live chain comparing `shapeID` with `hops`, then read the holder's current slot. `absent` and `add` also check that the chain still ends there. Five hops is a cache size; deeper chains take the general path.
- **`length` when filling:** refuse the entry if the receiver or any hop has `kindClass` `.array` or `.string`. Their `length` is computed in `ownProperty` (Object.swift:1251-1267), not stored. `Array.prototype` and `String.prototype` are such objects (Interpreter.swift:261-262), so `Object.create([])` is affected.
- **`add` entries** also need `object.realm === realm` when filled, and a table generation other than 0.
- **Arguments, string and typed-array objects** are cacheable by non-numeric name only.
- **Full caches:** a full cache goes through `JSLookupCache`. Every 256 misses its ways are emptied and filled again. Without that, shapes that a prune frees and the script rebuilds under new IDs would leave a site megamorphic for good.
- **`prune()`** walks `all` backwards and drops shapes that only the table references. It removes the shape from its parent's transitions first, and shortens a shared table when it drops its tip. It runs after a cycle pass and when shapes created reach `max(4096, live)`. The generation is a process-unique number, so code run by another realm's interpreter never matches a dead pointer.

### 1.3 Steps

1. **Put stored-property access behind methods.**
   - Files: Object, Interpreter, Intrinsics, Intrinsics+RegExp, Intrinsics+Collections, Evaluator, CompiledExpressions, CompiledVariables, ValueInspection, Inspection, Realm, CycleCollection, `JavaScriptTests.swift`.
   - Implement the extension over the current maps and make `storage` and `symbolStorage` private. `setIntegrity` keeps one `step()` per string key (Intrinsics.swift:655).
   - `isPlainArray` and `list(fromArrayLike:)` use `!hasStoredNames`. Symbols do not make an array non-plain today.
   - Check: JavaScriptTests; `rg` finds no direct use outside Object, ObjectRelease and CycleCollection.
2. **Add `JSShapeIDs`, `JSShape`, `JSPropertyTable`, `JSShapeTable` and `JSSlotBuffer`, unused.** New `ShapeTests.swift`.
   - Check: same key order gives the same shape; a branch does not see its sibling's keys; one prune frees a chain of 200; a held shape keeps its ancestors, also after `close()`; re-adding a pruned key copies no table; an exhausted counter gives 0 and refuses fills (inject the start value); a detached root stays unwritten when two threads create objects without a realm.
3. **Switch `JSObject` to shape plus slots.** The large step.
   - Files: Object, ObjectRelease, CycleCollection, Realm, Interpreter, JSHostInterface, Intrinsics, Intrinsics+RegExp, CompiledVariables.
   - Port `ownProperty`, `defineOwn`, `removeOwn`, `setArrayLength`, `sparsify`, `ownStringKeys`, lazy materialization, `releaseReferences`, `adopt` and `visitReferences`.
   - `register` swaps an empty detached root for the realm root and calls `refreshShapeID()`.
   - `JSRelease` entries that hold a raw buffer need an explicit destroy.
   - `fastGetElement`, `fastPutElement` and `getNamed` (Interpreter.swift:998, 1032, 807, 870, 924) replace `supportsPackedLookup` by a test for host storage plus `storesIntegerNames` where the key is an integer. A mapped arguments object stores a stale value, and the live one is in `parameterScope`.
   - In `appendsPlainly`, replace only the `IndexFreeStorage` comparison by `!mayHoldIndexKeys` on both prototypes. Keep its other tests: `arrayPrototype.elements` empty, the prototype links, extensibility, no host properties. `Array.prototype[3] = x` lives in `elements`, not in a shape.
   - The old member cache keeps working in this commit.
   - Check: JavaScriptTests, WebTests, SourceIndependenceTests. New tests: key order across names, symbols, lazy names and deletes; accessor to data and back; a cycle through an accessor pair is freed; a 50,000-link chain releases; `arguments[0]` mirrors its parameter both ways; `push` after `Array.prototype[n]` is a setter. Bytes for `{a,b,c}` below 745.
4. **Shape-keyed read caches and globals.**
   - Files: PropertyCache, CompiledExpressions, CompiledCalls, CompiledPatterns, CompiledVariables, CompiledFunction, FunctionCompiler, Interpreter, Evaluator, Object, Intrinsics, Intrinsics+RegExp.
   - Add `readNamed(object:name:cache:receiver:)`, `fillRead` and a miss counter. String and number bases look up with the prototype as receiver object.
   - Globals use `(globalObject.shapeID, slot)`, presence only.
   - Move `pristineArray`, RegExp `canMatch` and the `prototype` lookup of `new` to remembered `(shapeID, slot)`. The value is still compared.
   - The evaluator calls `getNamed(base, name, packed:)` through `JSLookupCache`.
   - Delete `MemberICEntry`, `ownEpochs`, `memberStructEpoch`, `protoHolderMask`, `currentNodeRaw`, every `invalidate*`, `clearMemberCache`, `inheritedArrayMethod` and `inheritedPrimitiveMember`.
   - Check: 1,000 objects of one shape at one site give at most 2 misses, for own, inherited and getter reads. After warming a site, test:
     - shadowing, delete, redefinition as accessor, a changed prototype value
     - `setPrototypeOf` in the middle of the chain, a key added to `Object.prototype` after an absent read
     - `length` on `{}` then `[]`, on `Object.create([])` and on `Object.create(new String("ab"))`
     - a host object read before and after `setGlobal`
     - a site that stays cached after ten forced prunes, and a global read that is cached again after 300 changes to the global object
5. **Write and transition caches.** `createDataProperty` calls `child(of:)` directly, with an origin. The slow path stays out of line.
   - Check: a setter or read-only property added to a prototype after a warm add; frozen receiver; `preventExtensions` between adds; add after a prune; strict write of `length` through `Object.create([])` when the array's length is read-only; a warm add on an object of another realm; strict TypeError text unchanged.
6. **Preallocation.**
   - `JSObjectLiteral` fills an exact buffer, then creates the object. The shape is read from the plan after the last operand, because operands can run a cycle pass or rewrite the plan. If the generation changed, rebuild the plan and keep the buffer.
   - On a throw, destroy the filled prefix. Values in a local buffer count as roots during a cycle pass. Set `homeObject` of methods after creation.
   - `JSFunctionNode.instanceSlots: UInt8` is a capacity hint for `construct`.
   - Iterator results, match results and `lastIndex` use fixed shapes.
   - Check: throw in mid-literal, recursive literal, a cycle pass and prune forced inside an operand, duplicate names, `__proto__`.
7. **Clean up and measure.** Delete the `JSProperty` extension of `FastStringMap` and its tests; scopes keep `FastStringMap`. Optional commit, only with a measured gain: `copyDataProperties` into an empty object reuses the source's shape if it is `allPlain`, of ordinary kind, extensible, not a dictionary and of the same realm.

### 1.4 Invariants
- `slots[0..<shape.slotCount]` are initialized whenever `slots != nil`. If `slots` is nil, `slotCount` is 0 or every entry is lazy.
- A shared shape and its visible prefix never change. One object owns each dictionary shape.
- A detached root is never observed, never gets children and is never written.
- `shapeID` is 0 or `shape.id`. Debug builds assert on every cache hit that the key still sits at that slot.
- Caches store locations, never values.
- Shape tables change only on the script thread. A deinit on another thread only releases its reference.
- `step()` is charged at the same places as before.

### 1.5 Measure
- `js.property-lookup`, `js.vec3-methods`, `js.construct-fields`. Add neutral benchmarks for one site over many objects, for an inherited host getter, and for a large `JSON.parse` in two forms: records with equal keys, and maps with distinct keys. The existing lookup benchmark reads only eight objects.
- Bytes for `{a,b,c}`, startup time of a context. On a script-heavy page: live shape count, misses, shapes rebuilt after a prune, and IDs used per minute.
- The numbers 16, 32, 64, 128 and 255 are starting values. Change them only from these measurements.

---

## 2. #1657 Objects, functions, scopes, reference counting

### 2.0 Finished code

Steps 1 to 12 are done. Sections 2.1 to 2.3 keep the plan; where the code differs, this table is right.

| Topic | Finished code | Reason |
|---|---|---|
| Native functions | `JSNativeFunction` is a final subclass of `JSFunction` with `callee`, `boundArguments` and `captures` in the object. `JSCallable` is gone | A record for each built-in made opening and closing a context slower. |
| Function that a script defines | `nodeRef` and `closureRef` are unmanaged, with one count each | A call reads them without counting. |
| Array length | In `JSDenseElements`, not in the object | Only arrays need it. |
| Flags | `Flags` has its own `contains` and `set` | The generic calls of `OptionSet` made debug builds slow, and all test bundles are debug builds. |
| Dates | `JSDate`, a subclass of `JSObject` with the time in it | A date needs no record and no registration. |
| Registered objects | The flag `registered` is separate from the realm, which comes from the shape | An object has a realm before it is registered, and may never be registered. |
| Lazy registration | It does not depend on the kind. An object registers when it first holds another one, gets an extra or builtin record, or is a native function. This only appends to the registry | Code that stores a value may hold computed positions, so storing must release nothing. Dead entries are dropped when an object is created. |
| When a pass is due | One counter in quarters: 1 for each object, 4 for each registration | Equals registrations plus a quarter of allocations. |
| Registry | `JSRegistry` in `Registry.swift`, raw storage with a recent window for objects and scopes. While it drops an entry it records which positions are empty | The end of a host object can start a pass or close the context at that point. |
| Cycle graph | A holder is a reference, a region and a kind. The registries hand over their references for the pass and get back those of the survivors | No entry is counted twice. |
| Closing a context | A closed realm registers nothing. A context that is closed during a pass is emptied after the pass | Nothing would empty its registry again, and an object keeps its realm. |
| Values of a closed context | Arrays, patterns, dates and errors keep their length, pattern, time and class. An object that never held another one can keep its primitive properties. A script function that was never registered can still be called by another context that got it from the host; its scopes are empty, so it finds no outer or global name | Finding these objects would need the registry that step 9 saves. `JSContext` refuses calls into a closed context. |
| Free lists | Buffers of up to 12 slots, at most 4,096 for each size and thread | More would pin the memory of a large graph. |
| Scopes | `JSScope` (`Scope.swift`) is one object and one slot buffer from the free lists. `JSBindings` and the shared `JSBindingNames` are in `ScopeBindings.swift`. `Activation` holds the receiver, function and `new.target`, `Extra` what few scopes have | A slot buffer that is used again costs less than a second kind of variable-size object. |
| Names in a scope | A name has a dense position in the shared list. A list with room for 8 names is searched from the start, a longer one has a hash index. The evaluator remembers the lists of functions and blocks | Most scopes are small, and comparing a few packed names costs less than a hash. |
| Own name of a function expression | Decided when the first function of the expression is made, from `JSFunctionNames`, and final for that expression | The code remembers how far away a name is. Compiling needs the analysis anyway, so the parser does no extra work. |
| Names in a parameter list | `JSNameAnalysis` visits them without the declarations of the body. If one names something that the body declares again, the function gets separate scopes | Otherwise the own name or an outer variable counts as unused. |
| Kept objects of `WeakRef` | Cleared when no job is queued: at the end of the outermost call or of the microtask checkpoint | An object without references is no longer kept alive by the registry. |

### 2.1 Data structures

```swift
public class JSObject {                               // not open; every member `final`
    struct Flags: OptionSet { let rawValue: UInt16 }  // lengthWritable, registered, holdsObjects, callable,
                                                      // constructsProxy, isFunctionObject, htmlDDA,
                                                      // usesIntrinsicPrototype, refusesPrivateElements,
                                                      // weakCollectionIsSet, permanent
    private final var storedKind: Kind                            // 16  1
    final var slotClass: UInt8                                    // 17  1
    final var flags: Flags                                        // 18  2
    private(set) final var shapeID: UInt32                        // 20  4
    private final var storedLength: UInt32                        // 24  4
    final var graphPosition: Int32                                // 28  4
    private(set) final var shape: JSShape                         // 32  8  strong
    private(set) final var prototypeRef: Unmanaged<JSObject>?     // 40  8  +1
    private(set) final var slots: UnsafeMutablePointer<JSValue>?  // 48  8
    private final var storedElements: [JSValue]                   // 56  8
    private(set) final var builtin: BuiltinSlots?                 // 64  8  adds regExp, typedArray, proxy
    final var extra: JSObjectExtra?                               // 72  8
}                                                                 // 80 bytes; today 384

final class JSObjectExtra {                           // private to one object and reported by it
    var hostProperties: JSObject.HostProperties?; var hostState: AnyObject?
    var primitive: JSValue?; var dateValue: Double?
    var hostSlots: [JSPrivateName: JSValue] = [:]     // JSHostSlot and host exception attributes
    var privateElements: [JSPrivateName: JSProperty] = [:]        // class names, until change 4
    var parameterScope: JSScope?; var mappedParameters: [Int: String] = [:]
    var homeObject: JSObject?; var functionName: JSString?; var nativeError: JSObject.NativeError?
}

final class JSFunction: JSObject {                    // 112 bytes, one allocation per closure
    final var node: JSFunctionNode?; final var closure: JSScope?  // closure is always registered
    final var native: JSNativeFunction?               // builtin, bound, host
    final var forwarding: Forwarding; final var builtinLength: UInt16
}
final class JSNativeFunction {
    enum Target { case builtin(JSBuiltinBody, constructs: Bool, initialName: String), host(String),
                  bound(JSObject, this: JSValue) }
    let target: Target
    var boundArguments: [JSValue]                     // `var`: the pass claims it before reporting
    var captures: (any JSReferenceHolder)?
}

extension JSObject {
    final var realm: JSRealm? { shape.realm }         // JSShape gains `private(set) var realm: JSRealm?`,
                                                      // reassigned only when a dictionary is adopted
    @inline(__always) final func noteStored(_ value: JSValue) {
        if case .object = value, !flags.contains(.holdsObjects) { beginHoldingObjects() }
    }
}

final class JSThreadHeap {                            // replaces JSRelease.Queue; same pthread key and fallback
    var draining: Bool
    var pendingObjects, pendingScopes: /* growable stack of Unmanaged, +1 each */
    var pendingExtras: [JSObjectExtra]; var pendingBuiltins: [JSObject.BuiltinSlots]
    var freeSlots: /* one intrusive list per small size class */
}

struct JSScope.Binding { var value: JSValue; var flags: BindingFlags }   // 48 -> 24 bytes; value at offset 0
final class JSScope {                                 // about 96 bytes, one malloc; no separate header
    // flags, scopeDepth, graphPosition, parent, varScopeRaw, layoutID, fixedLayout, fixedValues,
    // bindings, activation: JSActivation?, extra: JSScopeExtra?
}
final class JSActivation { var thisValue: JSValue?; var function, newTarget: JSObject? }
// JSScopeExtra: object, resources, importMeta, dynamicImportReferrer, privateNames, imports
```

- **Cycle graph:** `holders` becomes `ContiguousArray<Unmanaged<AnyObject>>` plus a tag byte and a region number per holder. An object or scope is a member if `position < count` and `holders[position]` is that object.
  - Enrolling takes +1 (`passRetained`), also for the calibration scope, which nothing else owns. That +1 is part of the baseline every count is compared with.
  - The pass reads `holders` after it has released garbage: the weak entries (CycleCollection.swift:334-339) and `survivors` (Realm.swift:215). So release all +1 only after `restore` has run for every realm.
  - Every retain count is read through one code path, whatever the tag.
- **Region of a holder:** an object's own realm decides it. A record or scope found during the visit takes the region of the holder that reported it, as now. The hold and the host cache of a holder follow from its region, not from a position range.
- **Lazy registration:** plain objects, arrays and user functions enter the registry when they first store an object in slots or elements. Everything else registers at birth, or when it gains a builtin or extra record. Every cycle still contains a registered holder, because prototype chains are acyclic and closure scopes are always registered.
- **Lazy `prototype` of functions:** the base depends on the node and on the interpreter's generator prototypes (Interpreter.swift:2075-2079), which `ownProperty` cannot reach. The realm therefore keeps `unowned(unsafe)` references to `Object.prototype` and both generator prototypes, set by the interpreter and cleared at shutdown. After shutdown an unmaterialized `prototype` reads as absent.

### 2.2 Steps

1. **Record the baseline.** Instructions and bytes for `{}`, `{x:1}`, `{a,b,c}`, `[i,i+1]`, a closure, and a literal with one method. Add neutral benchmarks for array literals and closures. The 6,000 instructions in #1534 could not be explained from the code, so record the real number first.
2. **Set `homeObject` and `scope.function` only for `node.usesFunctionObject`.**
   - Files: ListEvaluation:223, Classes:208 and 248, CompiledFunction:504, Interpreter:2349, 2479 and 2536.
   - Keep `usesArguments` and `derivedConstructor` where they are tested now. Class field and static block functions do run `finishDeclarations` (Parser+Declarations:322). Default constructors do not, but have no body.
   - Check: a literal with a method is freed without a cycle pass.
3. **Shrink `Binding` to 24 bytes.** Import targets move to a per-scope dictionary, claimed and reported once per entry. Files: Object, FastStringMap, Module, CycleCollection.
4. **`JSObjectExtra`, `Flags`, three more `BuiltinSlots` cases.** Old names stay as computed members, so other modules do not change. Setters for proxy, typed array and host properties call `refreshShapeID()`. `JSHostSlot` and the attributes of host exceptions (JavaScript.swift:738, 758) move to `hostSlots`; `privateGet` and `hostString` (ValueInspection.swift:131) read there too.
   - Check: JavaScriptTests, one full `swift build --build-tests`, WebTests.
5. **`JSFunction` and `JSNativeFunction`.** The class of an object is fixed at allocation, so every place that assigns `callable` later must decide first:
   - `makeFunction` (Interpreter.swift:2073), `makeBuiltin` (Intrinsics.swift:13), `bind` (Intrinsics.swift:791) and `setHostFunction` (JavaScript.swift:685) use a `JSFunction` initializer.
   - `functionPrototype` (Interpreter.swift:256) is allocated as `JSFunction`; its native part is installed later (Intrinsics.swift:176).
   - `JSObject(hostFunction:)` (Object.swift:977) becomes a factory. Only Object.swift calls it.
   - `makeProxy` (Intrinsics+Proxy.swift:400) stays a plain `JSObject`. Two flags hold what `.proxy(constructs:)` says today.
   - `callable` stays as a computed view for slow paths. `construct` and `define` read `node` and `closure` directly, so they stop copying the enum payload.
   - Check: Function, Proxy, bind and Reflect parts of Test262. A cycle through a bound argument is freed. A forced pass during the operands of a call to a bound function leaves its arguments intact. Disassembly shows no vtable call on `JSObject` members.
6. **80-byte layout.** Realm from the shape with the shutdown rule in 0.3, `UInt32` length, graph membership by position.
   - Check: realm tests; a stale object of an invalidated context is rejected by a new one; a host object made before `setGlobal` changes from the detached root to its realm's root.
7. **`JSThreadHeap` and the `holdsObjects` flag.** `noteStored` goes into the three slot writers, element writers and `makeArray`, and only sets the flag here.
   - A deinit frees in place if the flag is clear, there are no records, and the prototype is nil, permanent or not uniquely referenced. `JSFunction.closure` and `JSScope.parent` follow the same rule. Today's deinit has the prototype test too (Object.swift:946).
   - Otherwise only uniquely referenced children go on the stack, the prototype and the closure included.
   - Check: the six 50,000-link tests (JavaScriptTests, "releasing a long chain") on a small stack, including `Object.create(chain)` with empty objects, and a chain of closures. A debug assertion checks that no object value exists when the flag is clear.
8. **Cheaper registry and pass.** Raw registry storage, a recent window for scopes, tagged holders with the ownership rule in 2.1, region numbers, no `as?` casts.
   - Check: a pass that frees a WeakMap key together with its map, under `MallocScribble=1`.
9. **Lazy registration.**
   - `beginHoldingObjects` registers.
   - `visit`, `visitCached`, `link` and the key of `visit(_:heldFor:)` enroll an unregistered object if its realm is in the pass. `link` needs this for safety: a dropped link would let the pass free a live object. `visit` needs it because the object can hold a registered one through its prototype.
   - Cache eviction covers every holder with the cached mark, not only registered ranges, and asks the cache of the holder's region. Host caches do hold plain objects without records.
   - Collect when registrations plus a quarter of allocations reach the interval.
   - Shutdown empties registered objects only. State this in the comment of `releaseObjectGraph`: an object that never held another object can keep its primitive properties. `makeFunction` closures are emptied through their scopes.
   - Check: cycles through an element, setter, symbol key, own property of a closure, WeakMap key, static class field, and through a prototype whose instance is unregistered. An unregistered cached object of a held realm: not returned by the cache after it is freed, and no root while the hold is unreachable. A host-held `{a: 1}` after `invalidate()`: read, delete, write, then `setGlobal` in a new context. Then JavaScriptTests and WebTests with an interval of 64 and `MallocScribble=1`.
10. **Per-thread free lists for small slot buffers.** Keep only if `js.object-churn` gains at least 3%.
11. **One-allocation scopes with shared names.** `reference`, `record(of:)`, `layoutID(of:)`, `fixedBinding`, `install`, `copyBindings(of:)` and `recycleScopeIfUnregistered` keep their meaning, because change 3 depends on them. Records borrow their keys from the layout until a name is added or removed. Do not polish `JSEnvironmentName` beyond compiling.
    - Check: eval and `with` parts of Test262, generator tests, closure size at most 350 bytes. Drop the step if `js.captured-variables` or `js.tree-visitor` does not gain.
12. **No own-name scope when a named function expression does not use its name.** Drop it if `js.parse-expressions` slows.
13. **Measure and hand off.**

### 2.3 Invariants
- `holdsObjects` is sticky and set before the first object is stored.
- An object with a builtin or extra record is registered, unless its realm is closed.
- Dropping a registry entry can run code of the host, which can register objects, start a pass or close the context. A loop over a registry must expect all three.
- `extra`, `native` and `activation` are reported by their owner, not as shared holders.
- Retain counts are read after all enrollment. No registry, window or local array still holds a holder then, except the one +1 of the graph.
- Free lists are reached only through the current thread's heap. Registries change only on the script thread.
- `length`, `name` and `prototype` of a function enumerate first, in that order, even when materialized late.
- Objects now die at refcount zero. Any code that borrows an object must have an owner in a register, slot or callee.

### 2.4 Measure
- `{}` at most 192 bytes (80 expected), `js.object-churn`, `js.construct-fields`, `js.tree-visitor`, `js.collect-cycles`, peak memory of the churn workload.
- Host wrappers now need two allocations, so check memory on a DOM-heavy page.

**Baseline.** `node agent/js-bench/objects.mjs before=<shell>` prints both columns; its header describes the method. These are the numbers of the release shell of 40e8ade0c, which has shapes and slots, on an Apple silicon Mac. The 6,000 instructions in #1534 predate shapes: the shell of de3d58e2e takes 5,777 for `{x: 1}`.

| Value | Instructions to create and drop one | Bytes that one keeps allocated |
|---|---:|---:|
| `{}` | 2,298 | 362 |
| `{x: 1}` | 3,387 | 410 |
| `{a, b, c}` | 3,510 | 442 |
| `[i, i + 1]` | 4,040 | 442 |
| closure | 3,049 | 362 |
| literal with one method | 9,618 | 773 |

**Finished code**, same method and Mac:

| Value | Instructions to create and drop one | Bytes that one keeps allocated |
|---|---:|---:|
| `{}` | 1,363 | 80 |
| `{x: 1}` | 1,601 | 128 |
| `{a, b, c}` | 1,758 | 160 |
| `[i, i + 1]` | 2,962 | 160 |
| closure | 1,739 | 112 |
| closure with its own scope (10,672 and 1,013 before) | 4,666 | 267 |
| literal with one method | 4,680 | 250 |

Memory on a page with many host wrappers has not been measured.

---

## 3. #1658 Flat bytecode

### 3.0 Finished code

Steps 1 to 10 are done. Where the code differs from the sections below, this table is right. The tables of steps 4 to 8 describe those steps as they ended, when the tree compiler still ran beside the bytecode. The table of step 9 says what went with it, and the table of step 10 what was tuned after it. The table "After the review" says what a review of steps 5 to 10 changed, and the rows above it already say what the code does now.

| Topic | Finished code | Reason |
|---|---|---|
| Shared parts | `ValueStorage.swift`, `Arithmetic.swift`, `ElementAccess.swift`, `EnvironmentCache.swift`. They take registers, objects, scopes and cache pointers, never a node or a frame | The tree compiler used them too, until step 9. |
| `JSEnvironmentCache` | Holds the packed name itself, so a hit and a slot check read the cache only. The general lookup needs the `JSIdentifier` of the site, which stands behind the cache in `JSEnvironmentSite` | The name index of the plan would need a second table on every check. |
| Instruction table | `JSOpcode.format` in `Bytecode.swift`: the operand kinds of each opcode and whether the next instruction can run. `JSBytecodeAssembler.emit` checks its arguments against it, and `defect` and `disassembly` walk it | A new opcode is one enum case and one line. A new operand kind is one case that the disassembler and verifier must handle to compile. |
| Opcodes so far | Those of steps 4 to 8 | Others come with the step that runs them. |
| Fixed length | Every opcode has a fixed number of words. Anything of variable length is a register window (first register, count) or an index into a pool of the code | The loop and the code generator advance by a constant. |
| Flags in word 0 | Unused, and the verifier requires zero. A negated branch is an opcode of its own | The loop reads no second field to decide a branch. |
| Back edges | Only `loop` jumps back, and it charges at least one step. All other jumps go forward | No code can run for ever without charging. |
| `JSCode` | Superclass of `JSCompiledFunction` and `JSBytecode` with name, strictness and referrer. `JSFrame.code` has this type | `activeReferrer` and traces walk frames of both engines. |
| Frame region | `enter` puts its `JSFrame` there too, so all frames are in one place. `JSFrame` has only the fields that the tree uses. Step 4 adds the others | Unused fields would cost the tree path stores on every call. |
| Slots -2 and -1 | Bytecode always has both: they are the start of the call window. The tree has neither | The caller fills them anyway, so they cost a call nothing. |
| Region growth | `JSStackRegion` opens its address space in steps (1 MiB for registers, 256 KiB for frames). `endActivation` gives back all but the first step, with `MADV_FREE_REUSABLE` | The one limit check of a call also finds out how much memory was used. |
| Stack check | `enter` checks `NativeStackLimit.hasSpace`, which no longer makes its caller carry a stack protector | Calls execute no more instructions than before. |

Step 4:

| Topic | Finished code | Reason |
|---|---|---|
| Which engine runs a function | `node.compiled` is a `JSCode`. `compile` tries `JSBytecodeCompiler` first, and the tree compiler takes the function if that throws `unsupportedSyntax`. If the native stack is too short to compile, 4.0 step 5 says what happens. `JS_BYTECODE=0` in the environment turns the bytecode compiler off | |
| Supported so far | Every function except async functions, generators and functions with a direct `eval` or `with`. Derived constructors, `using` and the rest of the expressions came with 4.0 | #1659 removes the rest. |
| Constant operands | A distance in bytes, as for registers | The loop adds it without a multiplication. |
| `JSFrame.instruction` | The loop stores it only in the functions of `ExecuteSlowPaths.swift`, before anything that can throw, call or take a trace. `JSBytecode.sites` maps it to a source position | Number instructions store nothing in the frame. |
| `JSValueWords` in `ValueStorage.swift` | The payload and tag of a `JSValue`, which the loop reads and writes directly. A tag that is not exactly the one of a number goes to the slow path, which looks at the value itself. A test checks the layout | Reading the enum costs one instruction more for each operand, and storing it became a call. |
| `@_transparent` helpers | The helpers of the loop, `JSNumericOperation.apply` and `compare`, and `JSNumber.toInt32` | The optimizer stops inlining ordinary functions into one as long as `execute`, even with `@inline(__always)`. |
| Out-of-line helpers that `throw` without need | The functions that release or copy a value | The loop would save the error register around the call in the common path. |
| `toInt32` | The `fjcvtzs` instruction on arm64 | It does the whole conversion of the specification. |
| Conditions of loops | Compiled twice, in front of the loop and at its end | One jump for each iteration. |
| `++` and `--` with a result | `postIncrement` and `postDecrement` are opcodes | Three instructions otherwise. |
| Plain values | A register that holds a number, a Boolean, null or undefined is overwritten in the loop. `JSValueWords.isPlain` tests all four with one addition | Names and temporaries start as undefined, so the first store into each one was a call. |
| Chains | `||`, `&&`, `??`, `?:`, unary operators, assignments of names and conditions compile in loops, as `+` does, and so does the walk that finds the names. Members, calls and assignments of members followed after the review (below). Settled operands of equal operators in a row jump straight to the end of the row | Generated code has chains of thousands, and one native frame per link ran out of stack. |
| Charges | The charge of a call and of a loop clear the frames of an older error when they leave the loop, as every other slow path does | The error of a step limit named functions that had returned. |

The release assembly of `execute` has one jump table without a range check, no `swift_retain` or `swift_release`, and a native frame of 128 bytes. The debug build needs 10.7 KB, which matters where built-ins and getters call back. Common opcodes take 15 to 31 machine instructions on numbers, 6 of them for the dispatch: `add` 28, `addNumber` 24, `bitwiseAnd` 31, `move` 22, `increment` 16, `jumpIfNotLessNumber` 18, `loop` 15.

Decision point: `js.sum` takes 0.53 of its earlier time. Scripts with nested loops, floats, remainders and bit operations take 0.50 to 0.56 of the cycles of the tree, and fewer than qjs and node without its compilers. A call of a function with one operator takes about 9% more cycles than in the tree.

The benchmark `objects/property-writes` depends on where the native stack starts: one and the same binary took 909 or 1356 thousand cycles for a different length of its path. Compare shells with paths of equal length.

Step 5:

| Topic | Finished code | Reason |
|---|---|---|
| Slow paths | `ExecuteMembers.swift`. Each function stores the instruction, takes its operands from it and calls the function that the tree uses | |
| Tables of the code | `JSCodeTables` collects names, properties, literal plans, functions and regular expressions while compiling, and `JSBytecode` owns them as plain memory (`JSCodeTable`). The operand is an index | The loop reads none of them. |
| Caches | One read or write cache for each site, in two arrays of the code. The operand is a distance in bytes | The loop adds it without a multiplication. |
| Hits in the loop | `getNamed` and `setNamed` compare the shape with the first entry of the cache, for properties of the object itself. `getLength` reads the length of an array. `getElement` and `setElement` handle a number key of a dense array. A store in the loop replaces plain data with plain data. Everything else is a call, properties of prototypes included | |
| Canonical numbers | A fixed key such as `o['1']` compiles as an element with a constant key | Exotic objects answer it without a property, so no cache may hold it. |
| Array literals | Up to 32 values at a time move from a window of registers into the array. Spreads and holes have instructions of their own | A long literal needs few registers. |
| Object literals | With a `JSLiteralPlan`, all values move from a window into the slots at once. Otherwise each property is one instruction | |
| Operands of members | Used in place, as for operators. The object and key are copied if a later part can assign their name | |
| Key conversion | `toPropertyKey` runs once for `o[k] += 1` and for a computed key of a literal. It leaves numbers and strings alone | |
| Function literals | `newFunction` closes over the environment of the frame. | |

Step 6:

| Topic | Finished code | Reason |
|---|---|---|
| Instructions | `getVariable`, `setVariable`, `initializeVariable`, `typeOfVariable`, four updates, `resolveVariable`, `resolveAndGetVariable` and `setResolvedVariable` for names. `pushScope`, `popScope` and `copyScope` for records. `hoistFunction`, `getOuterThis` and `evaluate`. The slow paths are in `ExecuteEnvironment.swift` | |
| Sites | All uses of a name from the same innermost record share one `JSEnvironmentSite`, whose operand is a distance in bytes | They find the same binding, so one lookup serves all of them. |
| Names of the function itself | The compiler fills the cache with the distance and slot, because it lays out these records | The first use needs no lookup, and an `initializeVariable` can find a binding without a value. |
| Hits in the loop | A binding in a fixed slot, whatever the distance. Global names and all others are a call | |
| Resolved references | A register holds null (the cache finds the name), the number of links to the record, or undefined (no such name) | It needs no reference count and stays right if the frame is suspended. |
| When a reference is resolved first | Only for a name from outside of the function, and only if the value can run code | No code can add or remove a name of the function's own records. |
| `scopeDepth` | Counts the record of the function too. `enter` leaves all remaining records, after a return and after an error | One place releases them. |
| Record of a function | `JSBytecode.environment`. It holds `this` only if a closure or evaluated syntax reads it, and the function object only if the function uses `super` or `new.target` | A record without them needs no second object. |
| Leaving blocks | `break` and `continue` pop the records entered since their target. The verifier checks that all ways to an instruction have entered equally many | |
| `copyScope` | Does nothing if no closure holds the record | Nothing can tell the copy from the original. |
| Evaluated syntax | Gone since 4.0, with `evaluate` and `staysEvaluated` | Every expression has instructions. |

The release build of `execute` still has a native frame of 128 bytes and calls no reference counting. The debug build needs 12.5 KB. Reads and writes of captured names in loops take 0.35 to 0.6 of the instructions of the tree, and a loop whose names a closure can capture takes a quarter if none is created. Calls of small functions still took about 10% more instructions than in the tree, until step 7.

Step 7:

| Topic | Finished code | Reason |
|---|---|---|
| Where | `ExecuteCalls.swift` has how a function is entered and left, the call instructions and `run`, which is `runCode` of the plan | |
| Window | `[function][this][arguments]`, and register 0 of the callee is the first argument. All registers below `frameStack.top` are initialized. A frame notes where its caller's registers ended (`callerTop`) | Arguments never move. A callee may overlap registers that its caller has used, which it sets to undefined. |
| Outer catch | `run` pushes a frame marked `isEntry`, calls `execute` and catches around it. On an error it notes the trace, unwinds to the frame of its caller and throws again | Step 8 finds the handlers of functions before the error gets here. |
| `execute` | Takes a frame and returns nothing: the result is in the register that the frame names. After every call and return it reads the frame, the registers and the tables again | The native frame of the release build is still 128 bytes. |
| Instructions | `call`, `callMethod`, `callWithSpread`, `applyElements`, `applyElementsTo` (for `Reflect.apply`), `construct`, `constructWithSpread`, `matchPattern`. Every instruction that can enter a function has four words (`JSBytecode.callLength`) | `leave` moves the caller to the next instruction without reading its opcode. |
| Plain entry | A `JSBytecode` knows when a call has only to fill registers: no record, no `arguments`, and strict or without `this`. `pushFrame` does that, and `prepareFrame` does the rest out of line | The common call has one test for all of it. |
| Function to code | `JSFunction.code` holds the bytecode after the first call | A call reads one field instead of function, syntax and compiled code. |
| Steps | The charge of the call and that of the function are one | Totals are the same as in the tree, except that `o.f?.()` and `match` with a literal pattern take one or two steps less. |
| Forwarded calls | A bound function, `call`, `apply` and `Reflect.apply` turn their window into that of the function they call. `f.apply(this, [a, b])` and `Reflect.apply(f, this, [a, b])` with the intrinsic functions make no array, and the elements of any other dense array go straight into the window. The window moves up by one register for `call` and `apply`, whose first argument becomes the receiver. Without an argument the function moves down by one instead | No native frame, and no list where the window can move. A receiver above the registers of the caller would stay there after the call, where nothing ends it. |
| Built-ins | Get their arguments in a pooled list, as before. `JSNativeFunction.body` is a field of its own, because reading it out of `Callee` copied the whole case. `array.push` of one value and `Math.max` of numbers need no list | |
| Callbacks | `callBack` calls a function from native code through a window, without a list. The iteration methods of arrays, `reduce` and `sort` use it, and read elements of dense arrays directly | These calls took most of their time to build lists. |
| `arguments` | The object is made from the window before the parameters are cleared. The shape for each small count is remembered, so all properties are stored at once | Defining each property took over 80% of such a call. |
| Derived constructors | See 4.0, step 4 | |
| `super.m()` and tagged templates | Instructions of their own since 4.0 | |
| Traces | A `JSTrace` holds one `JSCodeSites` and one instruction index for each function. The `stack` of an error is a lazy property (`JSErrorStack`), and its text is made on the first read | With a trace, runaway recursion took 180 ms and made a text of 12.5 MB. Now it takes 36 ms. `new Error()` below 100 calls takes 10 µs instead of 146 µs. |
| `ExecutionState.sourceDepth` | Not next to `frame` | A frame stores both next to each other. The compiler read them with one load, which had to wait for the store of `frame` before it. |
| Private names | Looked up by the string of the code, without a conversion to `String` | |
| Typed arrays | `getElement` and `setElement` read and write numbers without taking a reference to the object | The general way copied each operand, which made these loops slower than in the tree. |
| Calls from the tree | A small function that the tree calls cost about 225 instructions more than when it ran in the tree itself, and costs about 170 now | Functions with `switch` or `try` that call small functions in a loop are slower than before until step 8 compiles them. |

Step 7, the loop after a check of why calls were slower than in the tree. It replaces what the rows above and the steps before say about `execute`, its jump table and its native frame:

| Topic | Finished code | Reason |
|---|---|---|
| Cause, part 1 | The call and the return were long: a call of a function with one operator took 420 machine instructions, 129 of them in `call`, 135 in `leave` and its release, and 54 to copy the function into the window with counted references | Instruction counts were below the tree, so only cycles showed it. |
| Cause, part 2 | The `switch` loop had one indirect jump for all instructions, which the processor predicts badly as soon as different instructions follow each other. Kernels with the same count of machine instructions: 16 moves of one kind 239 M cycles, two kinds in turn 316 M, four 379 M, eight 414 M, sixteen 447 M. A toy interpreter in Swift takes 1.8 cycles for each instruction with one or two kinds, 4.0 with four and 4.8 with sixteen, and 1.75 for any mix when every instruction ends in its own jump | The compiler keeps one jump for a `switch` on arm64, whatever the options for duplicating the tail (`-tail-dup-pred-size`, `-tail-dup-succ-size`, `-tail-dup-indirect-size`). |
| Cause, part 3 | A return in a recursion is mispredicted, about 13 cycles each | Inherent while one loop runs all functions. It stays. |
| Dispatch | One function for each instruction (`run…` in `Execute.swift`). It ends by calling the function of the next instruction through `jsHandlers`, which the optimizer turns into a jump. `execute` only starts the chain | Each instruction has its own indirect jump. |
| Signature | `JSHandler` is `@convention(c)` and takes eight pointers: state, instruction, registers, frame, constants, read caches, variable caches, table | They stay in registers from one instruction to the next. Swift 6 rejects references to thin Swift functions. |
| No calls in a handler | A handler that makes a call that returns gets a native frame on every path. Everything that needs a call is in a function of its own that the handler jumps to: `runSlowly` (any instruction, through `perform`, which holds the old `switch` with the general functions), `runFrequentSlowly`, `runCallSlowly`, `runCopy`, `runClearingTarget`, `runClearingWindow`, `runGetLengthOver`, `runLeaving`. They read the frame again and jump on (`resume`) | The common handlers have no prologue: `add` 27 machine instructions, `addNumber` 23, `move` 23, `increment` 14, `jumpIfNotLessNumber` 19, `loop` 14, `return` 57, `call` 122. |
| No `throws` in a handler | An error goes to `ExecutionState.failure` and the chain ends. `execute` throws it | A throwing function cannot be left with a jump. |
| Handlers that convert to an integer | Not inlined into the C entry point | There the compiler calls the conversion instead of using its instruction, which makes a frame. |
| Merged functions | The slow functions that differ only in the function they call are one function with a `switch` | The linker merged them into one with a pointer parameter, and the call through it was no jump: a loop of built-in calls ended in a RangeError. |
| Check | `agent/js-tail-calls [<binary>]` lists every call from a handler that is no jump in a release build, and fails if there is one. If one is missed, the periodic check of the native stack in the loop charge ends the script with a RangeError | |
| Debug builds | No jumps there: a handler stores where to go on in `ExecutionState.resume` and returns, and `execute` loops. Debug frames: `execute` 640 bytes, `perform` 1.7 KB, `runSlowly` 256 bytes | The frame of the old `execute` was 13.8 KB. |
| Entering | `runCall` and `runCallMethod` enter a function with a plain entry themselves: one test of the code, the depth and the region, then stores into the frame in place (`JSFrame.start`), with no reference counted. The register for the value of the call is not touched before the function returns | It can be the register of a name, which keeps its value if the function throws. |
| Leaving | `runReturn` moves the value as plain memory when no register of the function holds a string or an object. `runLeaving` ends the others, also for a function that the tree or a built-in has started | |
| Function and receiver | Stay in the window after a call, also after a call of a built-in. A copy of a value onto itself does nothing (`JSValueWords.isSame`) | A loop that calls the same function or method counts no reference for it. |
| Verifier | The register for the value of a call lies below the arguments | The function may use the registers of the arguments. |
| A register that changes kind | An instruction that computes a number or a Boolean into a register with a string or an object jumps to `runClearingTarget` and runs again. `getLength` into the register of its array has `runGetLengthOver` | The general path for these was up to 340 machine instructions for each such instruction. |
| `ExecutionState` | New fields `interpreter`, `maximumCallDepth`, `handlers`, `failure`, `resume` | Handlers reach everything through the state. |

Step 8:

| Topic | Finished code | Reason |
|---|---|---|
| Where | `ExecuteCompletion.swift` has how an error finds its handler and how a `finally` block ends. `ExecuteIteration.swift` has the instructions for iteration, `for…in` and patterns, and the search in the table of a `switch`. The compiler has them under "Jumps out of statements", "Iteration", "Try", "Switch" and "Patterns" | |
| Instructions | `switchInteger`, `switchNumber`, `jumpIfNotUndefined`, `getIterator`, `iteratorNext`, `iteratorValue`, `iteratorRest`, `iteratorClose`, `forInStart`, `forInNext`, `requireObject`, `restObject`, `endFinally`. There is no `rethrow` and no `setCompletion`: a constant sets the completion, and comparisons with numbers read it behind `endFinally` | The loop has these instructions already. |
| Operand kinds | `pair`, two registers that follow each other, and `table`, a word of `JSBytecode.jumpTables` | The verifier checks both registers, and every distance of a table. |
| Handlers | `JSBytecode.handlers` is plain memory: the words of a range, a target, a register as an operand has it, the number of records at the target and a kind (`catch`, `finally`, `close`). It has no `strict`, which the code of the frame knows. The compiler adds a handler when its statement ends, so one inside of another one comes first, and the assembler leaves out a range without an instruction | |
| Where an error is caught | Not in a function around `execute` that enters the loop again. The general functions of the loop (`runSlowly`, `runFrequentSlowly`, `runCallSlowly`) caught the error of their instruction before, to end the chain. Now they ask `recover` for the frame that has a handler and go on there with a jump, as they go on after a call. A `throw` asks `raise` and throws no Swift error. `execute` ends only for an error that none of its functions handles, and `run` passes that on | No instruction has a handler either way, and `agent/js-tail-calls` checks the jump. Leaving and entering `execute` cost: a value that is thrown and caught one call up took 680 cycles and takes 220, which is what qjs takes. |
| Which frames | From the innermost one to the first one marked `isEntry`. A function that failed while a call entered it is marked `hasNotStarted`, and its handlers do not apply | The charge of a call belongs to no `try` block of the function that it enters. |
| Where the error happened | `recover` stores the instruction in the frame | The search does not rely on `begin` in every helper. |
| An error that no script observes | Runs no handler and closes no iterator, as before. If closing an iterator fails in that way, that error replaces the first one | |
| `finally` | Compiled once, with the two registers of the plan. 0 is the end of the `try` block and 1 an error. Every `return` or jump that passes through gets a number of that block from 2 on (`Detour.exits`). Behind `endFinally`, one comparison for each sends it on, which can be into the next `finally` block further out | |
| Errors in `finally` | `JSInterpreter.pendingErrors` has the error and its trace for each block that an error has entered, by frame and registers. `endFinally` throws it again with its type, so the host gets what it would get without the block. A value that a script threw has an entry without an error and comes from the register. The entries are in the order of their frames, with at most one for each block of a frame: an error that enters a block first drops the entries of frames above and the one of an earlier run of the same block. An entry also goes when its error is thrown again, with those behind it, and all go when the outermost call returns | A frame has no extras, and a block that a jump leaves says nothing. A loop that leaves blocks with `continue` or `break` would otherwise add entries for as long as it runs. The change that suspends frames has to move the entries of a frame with it. |
| Jumps out of statements | `enclosures` lists the targets, `finally` blocks and iterations around the code. `leave` walks outward. At the first `finally` block or iteration it jumps there, and the rest of the way is compiled behind that block or loop | Closing an iterator can throw. Behind the loop, no handler of the loop or of a statement in it covers the close, which is the rule of the plan for close handlers. |
| Iteration | Two registers: the iterator and its `next`. The first one is `undefined` once the iteration has ended or failed, and then nothing closes it. For an array that `pristineArray` accepts they hold the array and the index of the next element, in the bits of a number, and no iterator exists. `iteratorNext` and `iteratorValue` read a dense element in the loop. A `next` that is a number is stored as `undefined`, which fails in the same way when it is called | A loop over an array of numbers took 36 times as long in the tree. |
| Closing | A handler of the kind `close` covers the body of a `for…of` loop and the elements of an array pattern. The search for a handler closes the iteration and goes on, with the frames of the error put back behind a `return` of a script, which runs statements of its own. An iterator of an array has no `return` unless a script has added one to the three objects that it inherits from, whose shapes are remembered. Then a real iterator is made at the position and closed | |
| Steps | Each value of an iteration charges one step, as `iteratorStep` does. An array pattern over an unchanged array charged none in the tree and charges one for each element now | One rule for all iterations. |
| `return` of array iterators | A pattern over an unchanged array calls a `return` that a script has given the iterators of arrays. The tree and the evaluator skip it there | It is what the specification says, and one path. |
| `for…in` | `forInStart` stores an object without a prototype that holds the `JSPropertyEnumeration` (`JSObject.enumeration`). No script sees it | A register holds a value, and a frame that is suspended keeps it. |
| `JSPropertyEnumeration` | An object whose properties are all plain data lists its names from its shape, and needs no lookup for a name while it keeps that shape. A prototype without an enumerable name is not walked, and charges no steps. An array is listed in the general way, because its `length` is no name of its shape and still hides a `length` behind it. The set of names seen is only built if a later holder has enumerable names. The results are those of before, also where a loop deletes, adds or hides names | A loop over an object with four properties took 13,500 cycles and takes 2,500. Both engines and the evaluator share it. |
| Patterns | The target of an element is found before its value is read (`PatternTarget`), and a member target of `null` or `undefined` fails there, as in the evaluator. A default follows `jumpIfNotUndefined`. A value goes straight into the register of a name if nothing can read the name in between. The object for `...rest` gets the keys to leave out in a window. A register with a name that the pattern itself assigns is copied first | |
| `switch` | Tests that are all numbers make a table: `switchInteger` with an entry for each integer if the range is at most four times the tests plus 16, as in the tree, and else `switchNumber`, which searches sorted numbers. Other tests are compared in order with the branch instructions. The names of a `switch` live in a record, as in the tree | A jump can skip a declaration, so only the record knows whether it has run. |
| `catch` | The value arrives in the register of the parameter if that is a name in a register, and else in a temporary that the pattern takes apart | |
| Parameter lists | Not in the plan for this step: defaults, patterns and a rest parameter compile with the code for patterns. Each parameter has its argument in a register, a name has no value before its turn, and `JSBytecodeEntry.takesRest` makes the call collect the other arguments in an array. A list whose expressions could see that the body has names of its own (a closure, `arguments`, or a name that the body declares again) stays with the tree, which gives those functions records for everything | Functions with a default parameter that call small functions were slower than before, as those with `switch` and `try`. |
| Results of iterators | `iteratorStepValue` remembers where the results of an iterator have `done` and `value` (`ExecutionState.iteratorDone`, `iteratorValue`) | Two lookups by name for each value otherwise. |
| `catchValue` | Compares the type of the error with the two usual ones, a value that a script has thrown and an error of the engine, before it casts | A cast that fails is slow. An error of an instruction that is caught took 7% longer. |
| Strict equality | The branches on `===` and `!==` have a function of their own for values that are not two numbers (`runEqualSlowly`) | Strings are compared in most code, and the general function took 12% longer for them. |
| A copy of an object over itself | Goes on without the general copy | The function of a call in a loop is loaded again each time. |
| Tree compiler | The register for the value of a `return` is given out before the body is compiled. It used to be the one behind the names of the function, which is also the first name of a block, so a `finally` block read the value of the `return` in place of that name | Tests of this step compare the two engines. |
| Verifier | The range of a handler holds whole instructions, its target is one, its register or registers exist, and the records at the target agree with every other way there. A table is complete and jumps forward to instructions | |

After this step a function that the tree accepted and bytecode refused was one with a parameter list of the kind above. Step 9 compiles those.

Step 9:

| Topic | Finished code | Reason |
|---|---|---|
| The list of refused functions | A debug build wrote down every function that the tree compiler took after the bytecode compiler had refused it, over JavaScriptTests, WebTests and all sections of `agent/js-bench`. All 656 were in JavaScriptTests and had one cause, the parameter lists that step 8 had left out. The `js.*` workloads have no such list. After the change the same run lists nothing | |
| The arguments object with parameter expressions | Its register lies behind the parameters and behind the array of a rest parameter. It never mirrors parameters, and it exists before the first expression of the list runs | The array and the object had the same register. |
| Functions that the list makes | Need nothing of their own: a name that one of them holds lives in the record of the function, without a value until its turn. That also holds for a parameter that the body declares again with `var`, which is one binding | |
| A body with a scope of its own | `JSFunctionNames.separatesBody`: the list uses a name from outside that the body declares again, a function of the list holds a name that the body declares again, or the body declares `arguments` with `let`, `const` or `class` beside the object. The analysis then gives the names of the body the identity `bodyScopeLayout()`. The compiler opens that scope behind the list (`enterBody`), with a record if a closure holds one of its names, and copies each parameter that the body declares again with `var` into the variable. Every other variable in a register starts as `undefined` there, because the list has used the register for temporary values. In every other function the list and the body share one scope, as before | Nothing but these three cases can tell the two scopes apart, and a second record for each call would slow the common function with a default value down. This is 4.3 step 5 without mapped arguments and `using`. |
| Variables of the function | `JSBlockEnvironment.holdsVariables` marks the record of such a body, so that a function declared in a block finds the variable it also assigns | `hoistFunction` looks for the record of the variables. |
| Deleted | `FunctionCompiler.swift`, `CompiledFunction.swift`, `CompiledExpressions.swift`, `CompiledStatements.swift`, `CompiledPatterns.swift`, `CompiledVariables.swift`, `CompiledCalls.swift`, `JSPropertyCaches` with its arena, `JSSourceSite`, `JSCode`, `ExecutionState.operand`, `JSFunctionNode.directCodeRaw`, `JS_BYTECODE` and `JSBytecodeCompiler.isEnabled` | |
| `JSCode` | Gone. `JSBytecode` has its fields, and `JSFrame.code` and `JSFunctionNode.compiled` have that type | One kind of compiled code is left. |
| `JSFrame` | Without `site`, `label` and `arguments`, 72 bytes instead of 96 | The tree alone used them. Recursion of plain functions now ends after 233,016 calls instead of 174,762. |
| What stays | `JSEnvironmentLayout` and `JSBlockEnvironment` (`EnvironmentLayout.swift`), `receiver`, `compiledCode(for:)` and `JSArgumentLists` (`ExecuteCalls.swift`) | Bytecode uses them. |
| A function that bytecode refuses | Runs in the evaluator of the syntax tree: async functions, generators, and functions with a direct `eval` or `with` | #1659 compiles them. |
| Position of evaluated syntax in a trace | The instruction that ran the syntax (`evaluate`, gone since 4.0) gave the position of a function that runs as bytecode | A frame has no site any more. This is what traces showed before, because they never read the site of a bytecode frame. |

Step 10:

| Topic | Finished code | Reason |
|---|---|---|
| Superinstructions | None. No pair of instructions was the cost of a section or workload that was slower than the tree. What was slow were general functions behind single instructions, which the rows below replace | The plan asks for a measured gain for each. |
| Reads of global variables | `getVariable` reads a data property of the global object itself in its function: the cache knows that the lookup from the record of the frame ends at the global object (`isGlobal`, the layout and the binding epoch), and `globalPlace` has the shape and the slot. `ExecutionState.globalObject` holds the object for it | A read took about 170 machine instructions in `getVariable` of `ExecuteEnvironment.swift`. |
| Assignments of global variables | `JSEnvironmentCache.globalWritePlace` has the shape and slot of the property as writable data (`locateWritableData`). `setVariable`, `setResolvedVariable` and the two increments store plain data over plain data in their function. Any other value goes through `storeGlobal` | An assignment searched the records and then the property by name each time, about 1,140 instructions against 210 in qjs. |
| References | A fourth kind beside null, a number of links and undefined: `true` is the global object, for a name that is a data property of the global object itself when it is resolved. `read` and `write` then use the places above, and fall back to the record of the global object if the property has changed in between | The reference stays plain data, and an assignment whose value deletes or redefines the property behaves as before. |
| Direct bodies of built-ins | `JSNativeFunction.direct` (`DirectBuiltins.swift`) is a C function that gets the arguments where they are, the register for the value and the interpreter. It returns false with nothing done for every call that it does not take. `runCallSlowly` tries it before the general call, charges the two steps of a call and makes no frame and no list. `Math.abs`, `floor`, `ceil`, `trunc`, `sqrt`, `round`, `sin`, `cos`, `log`, `exp`, `pow`, `atan2`, `imul`, `max` and `min` of two numbers, and `charCodeAt` have one | A built-in got a list of arguments and a result through a closure, about 900 instructions for `Math.imul`. |
| What a direct body may do | It runs no script, cannot fail, keeps no argument and stores plain data only. The call takes it only if the charge reaches no poll and the registers for the value and for a missing receiver hold plain data | The general call stays the one place for everything else. |
| Strings that are not ASCII | `charCodeAt` in its direct body and `getLength` ask `JSCodeUnitCache` for the string that it holds (`heldCodeUnit`, `heldCount`), which changes nothing in the cache. A string that is not held takes the general body, which decides when to hold it | `length` walked the text, and each `charCodeAt` took the general call. |
| Copies of objects | `copy` has two functions beside `runCopy`: `runCopyObject` for an object over plain data and `runCopyOverObject` for plain data over an object | These are the copies of a function that reads an object of the code around it: the read counts a reference, and the value computed from the object ends it. Each took about 75 instructions in `runCopy`. The kernel of `js.bytecode-switch` takes 11% fewer cycles with them. |
| Not done | A register between the arguments of a call and the temporary values of an argument, so that the function of a call inside an argument stays where it is: 3% slower on the kernel of `js.bytecode-switch`. An instruction that reads an element or a property of a variable without a copy of the object was not tried: it is sound only where the key cannot run code or fail | |

After the review of steps 5 to 10:

| Topic | Finished code | Reason |
|---|---|---|
| Chains of members and calls | `JSBytecodeCompiler.chain` lists the links of `a.b(c).d(e)` from the last to the first and compiles them in a loop, with the registers and source positions that nesting gave them. `callee` evaluates what a call starts from and `method` reads its function. A member or call that starts from anything else is compiled at once, and the links of longer chains share one list of the compiler. The walk that finds the names goes on in the object and in the function instead of nesting | One native frame for each link took about 3.6 KB in a release build, so a chain of 2,300 calls ended in a RangeError on 8 MB. The tree before #1658 ran 15,000. |
| Chains of assignments to members | `o.a = o.b = … = v` finds its targets in a loop and stores into them backwards. Whether the chain assigns the name of a register is found once for each register (`kept`), not once for each target | The nesting went from `operand` to `assign` without a check of the native stack and ended the process. Each target walked the rest of the chain, which made 2,000 targets take 270 ms. |
| `operand` | Checks the native stack. `operand(_:ahead:)` takes the one expression that runs before the operand is used | An assignment goes on from there without passing `value`. The list of `operand(_:before:)` was an array on the heap for each member where the optimizer could not keep it on the stack: 6,000 functions that run once took 5% more instructions, and take 1% more now. |
| Chains that still nest | `x += x += …`, `x ||= x ||= …`, `delete delete …`, assignments that take turns between names and members, and operators nested on the right such as `x + (x + (…))` | Generated code does not have them by the thousand. They end in a RangeError, 2,000 to 2,900 deep on 8 MB in a release build, where the tree before #1658 ran 9,000 to 20,000. |
| A name that an expression can assign | `assigns` walks the expressions that run before a register is used. Beyond 64 parts it goes on only for a name that the function assigns somewhere (`JSFunctionNames.assigned`) | Each level of `x + (x + (…))` or `o[o[…]]` walked all levels inside it: 2,000 levels took 129 ms to compile. |
| `delete` of an optional chain | `delete o?.a` and `delete o?.a?.b` delete, and give `true` without an object. The evaluator does the same | Both engines evaluated the chain and gave `true`. |
| A member of `null` or `undefined` | The TypeError does not convert a key that is an object to name it | The conversion ran `toString` of a script before the error. |
| A function in a block | Declares no variable of the function if a `let`, `const` or `class` of a block around it has its name, also where that declaration follows. The parser takes the variable back (`BlockState.hoistedFunctions`). It does declare one beside a catch parameter that is a plain name | The variable took the place of the later declaration in the record, as a binding with a value that can be assigned. |
| A function in a clause of a `switch` | The variable of the function with its name gets the function when the declaration is reached (`hoistIfDeclaration`, and `executeHoisting` in the evaluator). A block still does this at its start | The variable stayed `undefined` in both engines, and in the tree before #1658. |

Kernels of step 10, best of five runs, million cycles (million instructions):

| Kernel | Now | Step 9 | Tree | qjs | node --jitless |
|---|---:|---:|---:|---:|---:|
| Read of a global variable | 76 (374) | 110 (662) | 179 (1146) | 221 (515) | 166 (921) |
| Assignment of a number to a global variable | 64 (299) | 656 (3671) | 654 (3748) | 215 (468) | 140 (713) |
| `g++` and `h += i` on global variables | 69 (355) | 899 (5216) | 872 (4963) | 180 (419) | 195 (792) |
| Assignment of objects to a global variable | 359 (1754) | 927 (4880) | 720 (3962) | 147 (388) | 116 (548) |
| `Math.imul` | 238 (1470) | 604 (3166) | 685 (3742) | 473 (1629) | 275 (1648) |
| `charCodeAt` of an ASCII string | 483 (2635) | 789 (3841) | 804 (4163) | 503 (1895) | 295 (1680) |
| `charCodeAt` and `length` of a string that is not ASCII | 1277 (7055) | 2252 (10984) | 2121 (10990) | 1217 (4616) | 646 (4138) |
| The machine of `js.bytecode-switch` | 3908 (21231) | 4391 (22444) | 4155 (20998) | 3819 (14019) | 3354 (16775) |

What limits the rest:

- **Objects in registers.** A register owns what it holds, so each read of an object from a variable into a register counts a reference and each overwrite ends one. The machine of `js.bytecode-switch` does that for the array in `code[pc++]` and `regs[i]` and for the functions that take turns in one window, about a quarter of its instructions.
- **An object assigned to a global variable** takes the general function for the reference count and the registration of the global object.
- **Methods of strings.** `s.charCodeAt` finds the method through the prototype of strings in the general function for each call.

Kernels of step 8, best of five runs, million cycles (million instructions):

| Kernel | Step 8 | Step 7 | Tree | qjs | node --jitless |
|---|---:|---:|---:|---:|---:|
| `for…of` over an array of numbers | 103 (529) | 3442 (17766) | 3738 (18609) | 457 (2186) | 511 (2744) |
| `for…of` over an array of objects | 214 (1189) | 4715 (24299) | 5085 (25027) | 513 (2467) | 566 (2989) |
| `for…of` over `entries()` with a pattern | 970 (4782) | 1080 (5372) | 1131 (5595) | 312 (1824) | 321 (1448) |
| `for…of` over an iterator of a script | 538 (2555) | 605 (3040) | 581 (2949) | 328 (1782) | 220 (1110) |
| `for…in` over an object with four properties | 735 (3746) | 4048 (19213) | 4044 (19081) | 313 (1544) | 159 (766) |
| `switch` on integers | 249 (671) | 503 (2266) | 586 (2652) | 1400 (2768) | 620 (2877) |
| `switch` on strings | 289 (1682) | 434 (2568) | 467 (2692) | 750 (2163) | 303 (1738) |
| `===` on strings, `null` and `undefined` | 560 (2916) | 621 (3130) | 954 (4935) | 952 (2437) | 288 (1471) |
| `try` in a loop that throws nothing | 442 (2531) | 695 (4231) | 719 (4042) | 794 (2261) | 533 (2549) |
| A value thrown and caught one call up | 66 (323) | 203 (952) | 178 (837) | 67 (215) | 412 (1802) |
| An `Error` thrown and caught | 137 (630) | 172 (765) | 165 (751) | 132 (604) | 228 (1022) |
| A `TypeError` of an instruction, caught two calls up | 453 (2109) | 490 (2306) | 477 (2253) | 416 (2076) | 993 (5029) |
| Object and array patterns | 675 (3648) | 1902 (8423) | 1882 (8505) | 1926 (8506) | 1188 (6046) |
| `[a, b] = [b, a]` | 1775 (8784) | 4460 (21824) | 4625 (22370) | 1007 (5301) | 836 (4071) |
| Default parameters | 1777 (8589) | 5372 (25285) | 5391 (25181) | 1273 (5532) | 696 (3181) |
| A rest parameter and a call with spread | 2034 (9741) | 2275 (10798) | 8891 (39816) | 1144 (5342) | 414 (2112) |
| `{a, ...rest}` and `{...rest}` | 1808 (8555) | 1865 (8822) | 1895 (8950) | 477 (2674) | 165 (760) |

What limits the rest:

- **Iterators of scripts and of built-ins.** Each value is a call of `next` from native code and an object for the result. The loop does not enter `next` as it enters the function of a call instruction. `entries()` makes an array for each value on top.
- **`for…in`.** Each loop makes the object that enumerates and a list of the names.
- **Object rest and spread.** The time is in the copy of the properties, which both engines share.
- **An error of an instruction.** The time is in making the `Error` object with its message and trace, which both engines share.
- **Calls as arguments of calls.** `set(1, get(1) ^ get(2))` takes 7% more cycles than in the tree. The function of a call stays in its window (step 7), and the window of the next call or the registers of the function that is entered next lie over it. Each such call then ends the function it finds there in `runClearingWindow` and counts a reference again. Functions that call small closures in this way gain little from this step.
- **A parameter list that needs records of its own** still runs in the tree with its whole function.

Step 7 was measured on an M2 Max, best of five runs, million cycles (million instructions), tree before #1658 / step 7 as it was / step 7 at its end / qjs:

| Kernel | Tree | Step 7 before | Step 7 | qjs |
|---|---:|---:|---:|---:|
| Empty loop | 127 (808) | 89 (286) | 57 (246) | 293 (708) |
| Call of a function that adds | 281 (1856) | 329 (1548) | 189 (1057) | 460 (1551) |
| `fib` | 173 (915) | 213 (894) | 163 (851) | 181 (650) |
| Method call | 543 (3173) | 531 (2518) | 238 (1319) | 547 (1969) |
| Mixed arithmetic | 1126 (6891) | 450 (1819) | 271 (1549) | 1501 (3450) |
| Built-in method of a string | 723 (3915) | 882 (3830) | 734 (3607) | 556 (2076) |
| `Math.imul` | 685 (3743) | 707 (2997) | 607 (3140) | 536 (1783) |
| Function called from the tree | 281 (1856) | 403 (2431) | 377 (2363) | 459 (1551) |
| Closure made in a loop | 916 (4345) | 907 (4190) | 926 (4334) | 395 (2288) |

All 81 sections of `agent/js-bench`: 1.21 times the speed of the tree by cycles and 1.25 by instructions (step 7 before: 1.12 and 1.21). 33 sections take more than 5% fewer cycles and six take more: `numbers/number-text` 1.15, `strings/char-codes` 1.14, `strings/concatenate` 1.11, `classes/construct-derived` 1.08, `meta/indirect-eval-and-function` 1.08, `strings/json` 1.06. `calls/recursion` 0.92, `calls/plain-calls` 0.59, `calls/closures` 0.89, `classes/method-calls` 0.95, `classes/super-methods` 0.99. Against qjs: `plain-calls` 0.40, `recursion` 0.87, `call-apply-bind` 0.68, `closures` 1.03, `method-calls` 5.2.

What limits the rest:

- The six sections spend their time in calls of built-ins, string concatenation and comparisons of strings, which are the general functions in both engines. They take 3 to 7% more machine instructions than the tree: a built-in still gets a list, a read of a global name takes about 170 instructions, and a comparison of strings goes through `runSlowly`. `construct-derived` runs in the evaluator.
- `classes/method-calls` (5.2 times the cycles of qjs) iterates with `for…of`, which runs in the tree until step 8 and takes about 1,450 cycles for each element there, before and after. The same calls in a counted loop take 331 M cycles against 685 M in qjs. A closure made in every iteration of a loop takes as long as in the tree, in `makeFunction` and the environment record.
- A function that the tree calls costs about 30 cycles and 170 instructions more for each call than in the tree (`run`, `execute`, an entry frame). `js.bytecode-switch` 1.24, `js.bytecode-table` 1.18, `js.bytecode-traced` 1.26 and `js.tree-visitor` 1.10 of the tree are this case: their outer function has `switch`, `try` or a default parameter and runs in the tree until step 8. They were 1.68, 1.61, 1.65 and 1.12.
- The position of the native stack changes cycle counts of the same binary by up to 15% (the length of the environment moves it). Compare the best of runs with different lengths, as `agent/output/js-speed/best.py` does for several result files.

Recursion of plain functions ends after 174,762 calls on any native stack, including one of 512 KB, because the region for frames is full. Recursion through `map`, getters, proxies and `toString` still uses the native stack and ends in a RangeError at about the depth of the tree (249, 330, 167 and 267 on 512 KB).

An operand kind that the remaining groups need, one word: a small immediate for a resume point.

### 3.1 Data structures

```swift
// Bytecode.swift. Words are Int32. Word 0: opcode in the low byte, flags above. One word per operand.
// Register operands are byte offsets scaled by the assembler. Jumps are word distances from the instruction.
enum JSOpcode: UInt8 { /* 3.2 */ }                    // exhaustive switch without a default case;
                                                      // decoded with unsafeBitCast, checked by the debug verifier
enum JSCodeKind: UInt8 { case function, derivedConstructor, asyncFunction, generator, asyncGenerator, script, module }

final class JSBytecode {                              // owned by JSFunctionNode
    let words: UnsafeMutablePointer<Int32>
    let constants: UnsafeMutablePointer<JSValue>      // primitives only, never objects
    let readCaches: UnsafeMutablePointer<JSReadCache>
    let writeCaches: UnsafeMutablePointer<JSWriteCache>
    let environmentCaches: UnsafeMutablePointer<JSEnvironmentCache>
    let registerCount, parameterCount, entryCost: Int32
    let flags: Flags                                  // strict, arrow, needsReceiver, needsArguments, hasEnvironment
    let kind: JSCodeKind
    // Cold: name, environment, handlers, positions, sites, names, switches, jumpTables, blocks,
    //       functions, regExps, literals: [JSLiteralPlan], evaluated, callee texts
}
struct JSExceptionHandler {                           // 24 bytes, innermost first
    enum Kind: UInt8 { case `catch`, finally, close }
    var start, end, target, valueRegister, scopeDepth: Int32
    var kind: Kind; var strict: Bool
}
struct JSPositionEntry { var word: Int32; var site: Int32 }

struct JSEnvironmentCache {                           // trivial form of JSEnvironmentName.Cache
    var fixedStart, startLayout, targetLayout, generalLayout: UnsafeMutableRawPointer?
    var epoch, generalEpoch: UInt64
    var distance, slot, name: Int32
    var globalShape, globalSlot: UInt32
}

// Frame.swift
struct JSFrame {                                      // plain memory, stride 104
    var registers: UnsafeMutablePointer<JSValue>      // [-2] function, [-1] this, parameters, locals, temporaries
    var pc: UnsafePointer<Int32>                      // start of the running instruction
    var constants: UnsafePointer<JSValue>
    var readCaches: UnsafeMutablePointer<JSReadCache>
    var code: Unmanaged<JSBytecode>
    var scope: UnsafeMutableRawPointer                // JSScope.reference
    var caller: JSFramePointer?
    var top: UnsafeMutablePointer<JSValue>            // first free slot of the region
    var result: UnsafeMutablePointer<JSValue>?        // in the caller; nil discards
    var extras: Unmanaged<JSFrameExtras>?             // +1
    var coroutine: Unmanaged<JSCoroutine>?            // change 4; the resumer holds it
    var sourceDepth, scopeDepth: Int32
    var resumeWords: UInt8
    var flags: Flags                                  // entry, construct, callerStrict, heapRegisters
}
/// What a `finally` that is running has to rethrow, beside the value in its register.
struct JSPendingError {
    let register: Int32
    let failure: (any Error)?                         // nil for JSThrow, which is rebuilt from the register
    let frames: [JSSourceFrame]
}
final class JSFrameExtras {
    var arguments: [JSValue] = []; var newTarget: JSObject?
    var position: JSSourcePosition?                   // of evaluated syntax now running
    var pendingErrors: [JSPendingError] = []
}
struct JSFrameStack { /* one mmap region for registers, one for frames; never moves */ }

extension JSInterpreter {
    func runCode(_: JSBytecode, node: JSFunctionNode, closure: JSScope, function: JSObject?, this: JSValue,
                 _ arguments: [JSValue], newTarget: JSObject?) throws -> JSValue
    @inline(never) func execute(from entry: JSFramePointer) throws -> JSValue
}
```

**Region sizes.** `maximumCallDepth` defaults to `.max`, and today only the native stack ends runaway recursion. Heap frames remove that end, so the regions raise the RangeError. State this at the constants.
- Reserve address space only: 512 MiB for registers and 16 MiB for frames (about 174,000 calls). Untouched pages cost no memory.
- Today a frame that does not fit the 32,768-value stack gets its own allocation, so only the native stack limits depth: 14,335 calls whatever the register count. A 1,000-register function needs 344 MB at that depth, which 512 MiB covers.
- Give pages back with `madvise` when idle after heavy use.

### 3.2 Instruction groups
- **Moves:** constants, `undefined`, `null`, `true`, `false`, `move`, `take`, uninitialized and constant-assignment errors.
- **Environment:** get, set, init and update through a cache; `resolveEnv` and `setEnvResolved`; `pushScope`, `popScope`, `copyScope`; function hoisting.
- **Arithmetic and comparison:** register and number-constant forms.
- **Branches:** compare-and-branch in both forms; a negated branch negates the result, never the operator (NaN). `loop distance cost`.
- **Switch:** integer table, constant dictionary, or strict-equality chain.
- **Members:** `getNamed`, `getThisNamed`, `getLength`, `setNamed`, elements, `getMethod`, private access, delete, `toPropertyKey`.
- **Calls:** `call`, `callVoid`, `callMethod`, spread, `callApplyElements`, `matchPattern`, `construct`, `return`.
- **Literals:** `newObject`, `newObjectFromPlan`, `defineField`, computed fields, accessors, object spread, arrays, functions, RegExp, templates.
- **Iteration and patterns:** `getIterator`, `iteratorNext`, value, rest, three close forms, `forInStart`, `forInNext`.
- **Exceptions:** `throw`, `rethrow`, `setCompletion`, `endFinally`.
- **Bridge (removed in change 4):** `evaluate`, `evaluateCallee`.

`callMethod` reads the callee before the arguments, so emit it only when every argument is a constant or register. Otherwise emit `getMethod`, arguments, `call`.

### 3.3 Rules for the loop and calls
- **`execute` locals:** pc, registers, frame, state, constants, caches. No `JSValue` local, existential, array or `defer`. Tag tests go through pointers. Copies of values that can hold references, error construction and class calls live in `@inline(never)` helpers that take register pointers and return `Void`, `Bool` or a raw pointer.
- **Calls:** the caller's window is the start of the callee's registers. The callee's slot -2 keeps function, node, code and closure alive. Every slot of a live frame is initialized. A return leaves the caller's part of the window `.undefined`.
- **Native re-entry** remains for getters, conversions, callbacks of built-ins, proxies and class constructors with fields.
- **Native stack:** `enter` compares the address of its on-stack frame with the limit today (CompiledFunction.swift:381-385). Heap frames have no such address. Check the stack explicitly at each `runCode` entry and before each native call from `execute`, after the arguments are evaluated, which is where today's checks are. The check in `step()` stays.
- **Exceptions:** helpers throw Swift errors and one `catch` calls the unwinder. `catchValue` runs at most once per error; nil means no catch, finally or close runs. The unwinder carries the original error with its value through all frames of one `execute`. An unhandled error leaves as the original Swift error, because `hostError(for:)` and redaction depend on its type (Interpreter.swift:513).
- **Finally:** compiled once. Registers `(kind, value)` are adjacent, value second. Kinds: 0 normal, 1 throw, 2 return, 3+n jump target n. Kind 1 has an entry in `pendingErrors`. `endFinally` rethrows its failure, or `JSThrow` with the register's value. Any other exit from the finally block drops the entry. A catchable error other than `JSThrow` holds no script object, so the pass needs no report for it.
- **Operands in place:** if a later sibling assigns a register name, move it to a temporary first. Unknown syntax counts as assigning everything.
- **Steps:** entry charges 1 plus unconditional statements, a back edge charges 1 plus the loop's statements, and each call or construct charges 2.
  - Charge before the group has any effect. If `remaining < cost`, throw the budget error without running the group.
  - Run the periodic guards if the charge crosses a multiple of 64, and the interruption test if it crosses a multiple of 256.
- **Cycle passes** run only in a charge or in a built-in that calls `step()`.

### 3.4 Steps

1. **Extract reusable parts.** `ValueStorage.swift` (register pointer helpers), `EnvironmentCache.swift` (struct plus functions; `JSEnvironmentName` becomes a thin owner), slow arithmetic on register pointers, `readElement` and `writeElement`. No behaviour change.
2. **Instruction set, assembler, disassembler, debug verifier.** One table drives all three. The verifier rejects words that are not opcodes. New `BytecodeTests.swift`.
3. **Frame stack.** Replace `JSRegisterStack`. The tree path reserves there too, so both engines can call each other. `JSFrame` keeps `site` during the transition. Add the explicit native stack checks.
4. **Straight-line code, locals, loops.** `BytecodeCompiler.swift`, `Execute.swift`, `ExecuteSlowPaths.swift`. Unsupported syntax falls back to the tree compiler.
   - Add a debug setting that turns the bytecode compiler off. Run JavaScriptTests with it on and off in steps 4 to 8, so that no result depends on which engine took a function.
   - Read the release assembly of `execute` once: jump table present, no range check or trap branch for the opcode, no `swift_retain` in hot cases, native frame size noted.
   - Change step charging in one commit of its own, for the tree path too if its totals differ. Tests with small budgets: `JavaScriptTests.swift:117, 946, 1007, 1173, 1248`, `LanguageSemanticsTests.swift:877, 901`, and in WebTests `ScriptWebAssemblyTests.swift:113`, `URLTests.swift:239`, `DedicatedWorkerRuntimeTests.swift:116`. Explain each new total.
   - **Decision point:** if `js.sum` is not clearly faster, stop and fix the loop before adding opcodes.
5. **Members, elements, literals.** Reuses change 1's caches and `JSLiteralPlan` unchanged. Every put goes through the slot writers, which contain the barrier.
6. **Environments, closures, per-iteration copies.** The frame owns one reference to its current scope exactly while `scopeDepth > 0`.
7. **Calls and construct without native recursion.**
   - Forwarded calls move the window. The called bound function stays in its register while its argument list is copied. Built-ins use the pooled argument list.
   - `nestedEvaluationOnSmallStack` (JavaScriptTests:692) expects a RangeError from 1,000 nested calls, which now succeed. Make it recurse without end.
   - Check: depth of a function with 10 and with 1,000 locals, directly and through `map`; recursion through a getter, a proxy trap and `toString` ends in a RangeError on a 512 KB stack.
   - Measure the RangeError path with source tracking: each captured trace copies every frame and builds the full text. If it costs too much, store `(code, word)` pairs and build the text on first read.
8. **Switch, try, iteration, destructuring.** A close handler never covers `next()` or its own close call. Test each completion in `try` against each completion in `finally`, nested, and an interrupted budget. Test that a host exception and a native TypeError that pass through `finally` reach the host with their original type, with and without redaction.
9. **Delete the tree compiler.** First, a debug run over tests and benchmarks must list no function that the tree accepts and bytecode refuses. Then delete FunctionCompiler, CompiledFunction, CompiledExpressions, CompiledStatements, CompiledPatterns, CompiledVariables, CompiledCalls, `JSPropertyCaches` and the debug setting.
10. **Superinstructions, only with a measured gain.** Count opcode pairs in a debug build and try one candidate at a time.

Keep the period with two compilers (steps 4 to 9) short: a language fix in that time needs both.

### 3.5 Invariants
- `registers[-2 ..< registerCount]` of a live frame are initialized. Memory from the innermost `top` up is not.
- `frame.pc` is stored before any helper that can throw, run script or read a trace.
- Copy the source before releasing the destination; they can be the same register.
- A register pointer survives re-entry. A pointer into object, element or scope storage does not.
- `state.frame`, `callDepth` and `strict` have their old values when `runCode` returns or throws.
- Compiler stack exhaustion is a RangeError for that call and never marks the function as uncompilable. Unsupported syntax is a separate outcome.

### 3.6 Measure
- `js.sum`, `js.bytecode-switch`, `js.bytecode-table`, `js.captured-variables`, all others for regressions.
- Recursion depth against 14,335; resident memory and time of runaway recursion; native frame of `execute` in debug and release; step totals on the benchmark sources; compile time on large scripts.

---

## 4. #1659 Coverage

### 4.0 Finished code

Steps 1 to 10 of 4.3 are done, and step 13 with them. This section says how the code works where it differs from 4.1 to 4.4, and replaces older statements there.

Steps 1 and 2, benchmarks and expressions:

| Topic | Finished code | Reason |
|---|---|---|
| Benchmarks | `collections/yield-star-chain`, `async/async-no-await`, `calls/top-level-loop` and `classes/fields-and-super` in `agent/js-bench/language.js`. The generator loop and the await loop are `collections/generators` and `async/await-loop` | Those two existed. |
| Outcome of a function | `JSBytecodeCompiler.compile` throws `Failure.unsupported(JSEvaluatorReason)`, and `JSFunctionNode.evaluatorReason` keeps it. The cases left after step 8 are `directEval` and `with`. The test `forms` lists every form of a function with its reason, or none | The plan names only the cases that remain after step 12. Each step takes one away. |
| `staysEvaluated` | Gone since step 4, with the opcode `evaluate` | `super()` was the last expression without instructions. |
| `new.target` | A constructor that uses it has a register for it (`JSBytecodeEntry.newTargetRegister`), filled after the frame is entered. An arrow function reads it from the function around it with `getOuterNewTarget` | A register costs a function without it nothing. |
| `super.a` and `super[k]` | `getSuperBase` finds the prototype of the home object after the key and before the value. `getSuperNamed` reads through a cache like `getNamed`, with the receiver in an operand of its own. `getSuper` and `setSuper` are the general functions | The standard fixes this order. Methods read far more names of `super` than they assign. |
| Tagged templates | A template is a link in a chain of members and calls. `templateObject` puts the array of strings in the first argument, from the table `templates` | They need no call instruction of their own. |
| Assignment to a call | Runs the call and throws with `throwReferenceError` | The evaluator did this. |
| Compile time | The instructions for `super` are emitted by functions of their own (`readSuper`, `superReference`) | In the functions that all members go through, the list of operands no longer fitted on the stack: 1,500 machine instructions for each member that is compiled. |

Step 3, classes and private names:

| Topic | Finished code | Reason |
|---|---|---|
| `JSPrivateName` | A struct around a `JSSymbol` that no script can get hold of | A record can hold it as a value, so a private name is a binding like any other. |
| Names of the bindings | `#x`, and a short number instead of a name that is not ASCII or too long for a slot (`JSIdentifier(privateName:)`) | Every private name has a fixed slot, and none can meet a name of a script. |
| Record of a class | `JSClassNode.environment` describes the name of the class and the private names. Each record gets new private names when it is made (`JSScope.install`). A class whose members use none of these names has no record | Both engines make the same record, so the methods of an evaluated class find the names by distance and index too. |
| Class definition | A window with the constructor, the prototype and the computed keys. `beginClass` takes the superclass from the first register, `classKey` converts a key, and `finishClass` makes the members in native code for both engines | `finishClass` needs all keys, and the registers keep them alive. |
| Strict code | `setStrict` stands around a superclass or a key that calls or assigns, in a function that is not strict. A handler of the function sets the mode of the function again | The mode is state of the interpreter. Most classes have only literal keys and a name as the superclass. |
| Private elements | Slots under `.privateName` keys: a field is writable, a method is not, an accessor has two slots. None is enumerable, so `allPlain` is gone and listing, copying, freezing and `hasStoredNames` pass over them | |
| Access | `getPrivate`, `setPrivate` and `hasPrivate` find the name through the environment cache, compare it with the name that the site saw last and the shape with the one the object had last, and use the slot. Accessors, methods as targets and missing names take the general function | One site can serve several evaluations of a class, and one object can have the names of two of them, so the shape alone does not say which slot is meant. |
| Fields | A field whose initializer is a literal has a value instead of a function. Every field and private method remembers the shape before and after it (`JSRememberedAddition`), like the cache of an assignment that adds a property | Each new object looked up a transition for each field, and called a function for each. |
| Names of methods | `JSFunctionNode.memberName` has the name of a method whose key is not computed, and the constructor's name. The `name` property stays lazy | Naming a method took a record on the heap for each function. |
| Direct `eval` | Looks through the names of a record only if the record holds a symbol | It asked every name of every record around it. |

Step 4, derived constructors and `super()`:

| Topic | Finished code | Reason |
|---|---|---|
| `super()` | `getSuperConstructor` reads the superclass before the arguments, `superCall` and `superCallWithSpread` construct for the `new.target` in the second register of the window, and `bindThis` stores the object and initializes the fields of the class. In an arrow function `bindOuterThis` does it for the constructor around it | The object stays in a register that a handler cannot see until `this` has it. The standard reads the superclass first. V8 reads it after the arguments, which shows if an argument changes the prototype of the class. |
| Entering | `construct` enters a derived constructor like any other, without an object. The frame flag `isDerived` says so, and `isNewTarget` that the constructor is its own `new.target` | A chain of classes takes no native stack. |
| `this` | In the register of the receiver, or in the record of the function if an arrow function uses it. `checkThis` stands before a use only where `canLackThis` holds: until a `super()` that is a statement of the body itself | Most constructors start with it, so their code has no checks. |
| Default constructor | `forwardingConstructor`: one `superCall`. `forward` moves the arguments behind the window of the superclass and enters both | They need no list and no iteration, as the standard says. |
| Returning | `leaveConstructor` moves `this` into the result without counting a reference. `constructed` handles a derived constructor with other results. Its errors belong to the caller, so the frame flag `ignoresHandlers` hides the handlers of the constructor | |
| Adding a property | `setNamed` tries the first entry of its site in place (`addProperty`), before the general assignment | Constructors mostly add properties, and with the general path each one took a function with its own frame. |
| The evaluator | Keeps its own path for a derived constructor with a direct `eval` or `with` | Step 11. |

Step 5, environments, arguments, `using` and nesting:

| Topic | Finished code | Reason |
|---|---|---|
| Parameter and body environments | Finished in 3.0 | |
| Mapped arguments | The object mirrors parameters only if the difference can show: a parameter is assigned or declared again, or the object is used in another way than `arguments[k]` and `arguments.length` as values (`JSFunctionNames.exposesArguments`). `JSFunctionNode.mirroredParameters` keeps the list of names for all calls | A mirrored parameter needs a record and a lookup by name. Reading arguments is what most functions do. One case differs from the standard: an accessor that a script puts on `Object.prototype` under an index and that `arguments[k]` reaches gets an object whose parameters are not mirrored. |
| `Object.freeze(arguments)` | A mapped object takes the general path of `setIntegrity` | It froze the value that the parameter had at the call. This is older than the bytecode. |
| `using` | Each resource has two registers, for the value and its method. `getDisposer` finds the method. The scope is compiled like a `try` with a `finally` block whose code is `dispose`, which calls the methods from the last to the first and joins their errors | Every way out of the scope goes through the block already. `Resources.swift` serves evaluated code. |
| Nesting | `compile` tries the stack of the thread first. If that is too short, `compileWithLargeStack` compiles the function again on a thread with 64 MB while the caller waits (`withNativeStack`). Chains of operators with the nesting on the left stay iterative | The plan wanted an explicit stack for lists. Expressions, patterns, statements and classes all nest in each other, so every function of the compiler would need that stack, and all code would pay for the few functions that nest deeply. Now the parser decides alone what is accepted: 7,680 nested arrays on 8 MB instead of 4,224, 9,344 calls instead of 2,016, 7,808 operators with the nesting on the right instead of 1,472. On the 512 KB of a worker it is 376, 464 and 384 instead of 204, 98 and 70. |

Step 6, generators:

| Topic | Finished code | Reason |
|---|---|---|
| Registers | `JSCoroutine` keeps the registers in a buffer only while the function is stopped. `suspend` moves the live ones out as plain memory, and `enter` moves them back to the top of the frame stack. `yield` and `await` say how many are live | The plan let the frame run on heap registers. Then every call would have to move its window to the stack, and the frame would need two kinds of register addresses. Moving a handful of registers costs less than the rest of a resumption. |
| Frame | Has a field for the coroutine, which counts a reference, and the flag `isCoroutine`. There is no `JSFrameExtras`. Pending errors of `finally` blocks move with `take` and `restorePendingErrors` | |
| `createGenerator` | Stands behind the initialization of the parameters. It makes the generator object, moves the registers to the coroutine and returns the object to the caller | Errors in the parameters belong to the call. |
| Ways to go on | `yield` has the distance to the way out for `return`, where the compiler has emitted an ordinary `return`. `next` goes on behind the instruction, and `throw` raises the value at the instruction itself | `finally` blocks, scopes and iterators are left by the code that any `return` uses. |
| `yield*` | One instruction, `yieldStar`, which runs again for each resumption with the operation in `JSCoroutine.operation`. `getIterator` opens the iteration, so an array has none of its own until `return` or `throw` looks for its methods | |
| Resumption without a native call (step 13) | A call of the intrinsic `next`, `for-of`, a pattern and `yield*` enter the generator as a frame of the same run. `return` and `throw` do so too when a `yield*` passes them on. The instruction of the caller says what `deliver` does with the value: a loop gets it directly, `next()` gets a result object, and an outer `yield*` passes it on | A generator loop makes no result objects, and a chain of `yield*` takes no native stack in any direction. |
| Opening the iteration of a generator | `plainNext` finds that a generator, its prototype and the intrinsic ones have only the intrinsic methods, and remembers the four shapes | The two lookups and the call of `[Symbol.iterator]` were a fifth of the time of a loop over a new generator. |
| Leaving a pattern | A `return` through a `yield` in a pattern closes the iterations of the patterns around it (enclosure `pattern`) | Before generators, no `return` could start inside a pattern. |
| Functions in blocks | Reach the variable of the function around them at the declaration instead of at the start of the block | The standard says so. It was the only known difference from node in this area. |

Step 7, async functions:

| Topic | Finished code | Reason |
|---|---|---|
| Start | An async function runs in an ordinary frame. The first `await` makes the coroutine and the promise. Without one `returnAsync` makes a settled promise, and `reject` a rejected one | |
| `await` | `resume(coroutine, when:)` adds one reaction whose handler is `.resume(coroutine)`, or for a settled promise the job `JSJob.resume` at once. A value that is no object takes the job without a promise. The job goes on through `settle`. The order of the jobs is that of the standard | No function objects, and no promise for the result of `then`. |
| The constructor of a promise | `promiseResolve` reads `constructor` from a remembered slot of the intrinsic prototype, if the promise has no properties and inherits from it | |
| Errors | `handlerFrame` rejects the promise of an async function when none of its handlers applies, and goes on with the caller if the function has never stopped. Errors that no script can catch end the coroutine and leave through every frame | |
| Unhandled rejections | The list of the host is searched from the end | A promise is mostly handled right after its rejection. |
| `awaitValue` for native code | In `Intrinsics+Promise.swift`. The evaluator and `Array.fromAsync` use it | |
| Cycles | A coroutine reports what it holds in every state except `running`, where the frame has it. Coroutines and scopes pass on what they release, so a chain of 300,000 waiting functions is freed without deep recursion | |

Step 8, async generators, `for await` and `await using`:

| Topic | Finished code | Reason |
|---|---|---|
| Async generators | A `JSCoroutine` with `requests`, the calls of `next`, `return` and `throw` that have no answer yet. While it runs, a request only joins the list. `yieldAsync` settles the promise of the oldest one and goes on with the next, or stops the generator | Settling a promise can run a script that makes another request, so the generator counts as running until it has stopped. |
| A generator that has ended | State `draining`: it answers what is left one by one. For a `return` it waits for the value and goes on in a job, without a frame | |
| `return` into a stopped generator | The compiler emits an `await` of the value on the way out behind the `yield`, in the same handler ranges, as 4.2 says | |
| `yield*` in an async generator | A loop of `delegate`, `await`, `iteratorResult` and `yieldAsync`. The register of the operation says which method `delegate` calls | Each of its waits is an ordinary `await`. |
| `for await` | `getAsyncIterator`, `asyncNext`, `await`, `iteratorResult`, and on the way out `asyncClose`, `await`, `checkClosed` | |
| A synchronous source of `for await` | `JSObject.synchronousIterator` marks the wrapper around it. The loop waits for the value itself and makes no result object and no function | The value of the source is what the promise of the wrapper would settle with. The order of the jobs stays the same. |
| `await using` | A `finally` block with a loop: `disposeNext` disposes of resources until there is something to wait for. Each resource has a third register that says whether its method returns that. An error in the `await` arrives at a handler with `disposalFailed`, which joins it to an earlier one | |
| Closing a synchronous source | It is closed when the promise of one of its values rejects, which node does not do yet | The current standard says so. |

Steps 9 and 10, scripts, indirect `eval` and modules:

| Topic | Finished code | Reason |
|---|---|---|
| Form of a program | `JSProgramNode.function` makes an arrow function of the statements, with `JSProgramCode`: whether the last value is wanted, the names that the record of a module already has, and the functions that an `eval` puts on the global object. It is compiled and called like any other function | One path for code. `this` comes from the record around it. |
| Variables | `var` and functions of a script stay properties of the global object, and top-level `let`, `const` and classes are in the record of the global scope. Names of blocks and loops are in registers | Other scripts see the first two. |
| Layout of the global scope | Fixed again after each script has added its names, with `JSScope.fixLayout`. Slots stay where they are | Reads of a top-level `let` in functions and scripts take the direct path of `getVariable`. |
| Value of the last statement | A register (`completion`), only if the caller wants it. A statement with a body starts with `undefined`, a `finally` block keeps the value of the `try` unless a jump leaves it, and a jump out of a labelled statement keeps the value from before it. `JSContext.evaluate` has `wantsValue`, which script elements, nested scripts and workers turn off. A module returns the value only to `JSModuleGraph.evaluate` | |
| Functions that an `eval` declares in blocks | `hoistGlobalFunction` | There is no local variable for them. |
| Modules | The record gets its layout at the end of linking, when all names and imports are there. Top-level `await` makes the module an async function, whose promise the graph observes | |
| Imports | `JSEnvironmentCache` remembers the record and the slot of the module that has the variable, for the layout from which it was read. The importing module holds that record | An import is an entry without a value in its own record, and following it by name took most of the time of a call to an imported function. |
| Known difference | A script that only mentions the name `eval` counts as one with a direct `eval` and stays with the evaluator until step 11 | |
| Constants and names of a function | The assembler compares the first twelve one by one and makes a table only for more. Its lists get their buffers when they are first used, and `finish` does not copy them | Most of the time of compiling a short script was dictionaries and copies. |

Kernels, best of five runs, million cycles (million instructions). `Before` is the shell before this change:

| Kernel | Now | Before | qjs |
|---|---:|---:|---:|
| `super.a` | 447 (2424) | 730 (3867) | 490 (1753) |
| `super[k]` | 403 (2092) | 493 (2698) | 329 (1122) |
| `super.m()` | 652 (3376) | 1444 (6882) | 679 (2740) |
| `super.a = v` | 1271 (6390) | 1565 (7992) | 421 (1643) |
| `new.target` in a constructor | 1391 (6812) | 2091 (9587) | 793 (3739) |
| `new.target` in an arrow function | 404 (2315) | 1479 (6760) | 619 (2018) |
| Tagged template | 235 (1384) | 2695 (14287) | 426 (1375) |
| Read of `this.#x` | 120 (682) | 1228 (5651) | 582 (1569) |
| `this.#x = v` with a number | 107 (557) | 3343 (19312) | 586 (1480) |
| `this.#x++` | 163 (897) | 4563 (24371) | 691 (1990) |
| Call of a private method | 205 (1126) | 1554 (7301) | 582 (2186) |
| Read of a private getter | 694 (4150) | 1279 (6208) | 395 (1464) |
| `#x in o` | 121 (627) | 1759 (8215) | 703 (1820) |
| New object with two public fields | 804 (3761) | 1498 (6873) | 673 (3055) |
| New object with two private fields | 798 (3806) | 3303 (15660) | 622 (2990) |
| The same, assigned by the constructor too | 830 (3965) | 4984 (23059) | 734 (3306) |
| New object with a private method | 1029 (5079) | 2914 (14171) | 634 (3127) |
| Class with a constructor and two methods | 966 (4515) | 1643 (7231) | 391 (2110) |
| Class with a private field, and an object of it | 2223 (9933) | 2531 (11015) | 498 (2592) |
| Class with computed keys | 1393 (6210) | 1502 (6755) | 432 (2325) |
| Class with a superclass | 826 (3916) | 1369 (6178) | 290 (1533) |
| `new` with `super()` and an assignment | 925 (4747) | 3299 (16186) | 658 (2888) |
| `new` with default constructors | 794 (4058) | 1245 (6350) | 499 (2278) |
| `new` with `super()` and fields | 1081 (5318) | 3738 (17775) | 954 (4095) |
| `new` with a default constructor and fields | 1040 (5057) | 2111 (10132) | 849 (3866) |
| Four classes that extend each other | 1261 (6670) | 6384 (30735) | 1055 (3884) |
| `super(...list)` | 2398 (12239) | 4489 (22179) | 1105 (5906) |
| `super()` in an arrow function | 2586 (12751) | 5098 (22979) | 1106 (5695) |
| Class that extends `Array` | 481 (2305) | 1358 (6347) | 289 (1325) |
| Class that extends none | 705 (3566) | 795 (3803) | 451 (2188) |
| `using` in a block | 471 (2494) | 1747 (8120) | none |
| `for (using x of list)` | 305 (1603) | 2703 (12387) | none |
| `arguments.length` | 817 (3830) | 3919 (19013) | 353 (1717) |
| `arguments[k]` | 904 (4251) | 4047 (19611) | 366 (1765) |
| `arguments[k] = v` with parameters | 2838 (13258) | 5125 (24202) | 378 (1788) |
| `arguments` and an assigned parameter | 2003 (9283) | 4081 (19640) | 377 (1781) |
| Default value of a parameter | 486 (2226) | 489 (2224) | 562 (2094) |
| Parameter list and body with scopes of their own | 1180 (5664) | 1174 (5639) | 742 (3406) |
| `for-of` over a generator, 5 million values | 720 (3942) | 58141 (287052) | 925 (3264) |
| `g.next().value`, 2 million calls | 1126 (5507) | 24246 (110952) | 929 (4434) |
| Pipeline of four generators | 602 (2971) | 31203 (137732) | 491 (2000) |
| `yield*` over generators | 538 (2983) | 16068 (71183) | 753 (3613) |
| `yield*` over arrays | 529 (2555) | 2920 (12473) | 544 (3007) |
| `[Symbol.iterator]` as a generator method, four values per loop | 2235 (11460) | 66212 (293975) | 1392 (5483) |
| A new generator with one value, 1 million | 1366 (6799) | 9232 (40584) | 641 (3099) |
| A new generator that delegates and is left by `break` | 3666 (17538) | 27555 (113776) | 1951 (10407) |
| `[...g()]` and `const [a, b] = g()` | 1297 (6156) | 24741 (109815) | 621 (2849) |
| Async function that never awaits, 1 million calls | 1022 (4987) | 7693 (32807) | 1072 (6579) |
| `await` of a number | 258 (1414) | 22021 (99897) | 1366 (8324) |
| `await` of a settled promise | 361 (1928) | 18194 (83341) | 423 (2469) |
| `await` of the call of an async function that awaits too, 500,000 | 1472 (7282) | 19486 (86364) | 1428 (8546) |
| `await` of the call of an async function that does not await | 1292 (6118) | 25639 (115957) | 1525 (8981) |
| `await` of a call that throws, in `try` | 1676 (5516) | 16722 (73713) | 920 (5274) |
| `for await` over an async generator, 300,000 values | 1035 (5129) | 10749 (45935) | 1054 (6324) |
| `await g.next()` on an async generator | 1052 (5182) | 13537 (59652) | 1060 (6331) |
| `for await` over an array | 1162 (5783) | 7188 (32311) | 1036 (6173) |
| `yield*` in an async generator, 150,000 values | 1095 (5372) | 6660 (29717) | 843 (5056) |
| `for await` over an object with an async `next` | 617 (2976) | 5347 (24240) | 577 (3214) |
| A new async generator with one value, 100,000 | 964 (4661) | 7043 (30399) | 699 (4148) |
| `await using` in a block, 200,000 | 351 (1648) | 6248 (29668) | none |
| Loop at the top level, `let` in a block, 20 million rounds | 827 (2738) | 9985 (53784) | 2612 (6222) |
| Loop at the top level, top-level `let`, 6 million | 359 (1695) | 2858 (16115) | 798 (1947) |
| Loop at the top level, top-level `var`, 6 million | 463 (2426) | 6510 (32517) | 772 (1961) |
| `for-of` at the top level | 236 (1380) | 3266 (14999) | 345 (1178) |
| Indirect `eval` of a loop | 2373 (10589) | 2587 (12778) | 895 (3075) |
| Indirect `eval` of `1 + n`, 150,000 | 2313 (11257) | 1460 (7274) | 439 (2204) |
| Indirect `eval` of three declarations and a call, 60,000 | 6773 (22407) | 4308 (15455) | 925 (3306) |
| Calls of a function of a module that changes its `let`, 4 million | 534 (2259) | 2789 (12970) | 767 (2378) |
| Calls of imported functions at the top level, 2 million | 451 (2295) | 3872 (16625) | 529 (1511) |
| The same with a class, in a function | 1631 (6688) | 2740 (11202) | 1308 (4372) |
| `await` at the top level of a module, 1 million | 356 (1564) | 25279 (110642) | 1665 (8893) |

300,000 async calls that wait at the same time, each with an array, take 306 MB instead of 772 MB, and 2,668 instead of 12,159 million cycles.

What limits the rest:

- **Defining a class** takes 2.5 to 4.5 times as long as in qjs. In a loop that defines a class with a private field and drops it, 43% of the time goes to the cycle pass, because the constructor and the prototype hold each other, and 17% to new shapes: a private name is new for each evaluation, so no shape is found again. A class with a static private element takes 14% longer to define than before for this reason, and accesses are 7 to 31 times as fast.
- **Creating an instance** takes 1.1 to 1.6 times as long as in qjs. An empty instance is already 1.6 times as slow, which is the object itself, and an initializer that is not a literal is a call through native code.
- **Constructors with `super()`** take 1.1 to 1.6 times as long as in qjs. A class that extends none already takes 1.6 times as long, and a profile of it shows reference counting and allocation at the top. `super(...list)` and `super()` in an arrow function take 2.2 to 2.3 times as long: one makes a list, the other a function and a record.
- **Arguments objects** take 2.3 to 2.5 times as long as in qjs if nothing is mirrored, and 5 to 7.5 times if it is. The mirrored case also makes a record for the parameters.
- **Private accessors** call their function through native code, like accessors of properties.
- **Assignments to `super.a`** take the general path with a receiver. They are rare.
- **Creating a generator** takes twice as long as in qjs. It is three allocations, for the object, the coroutine and the registers, and an entry in the list of the realm, because a stopped function can be part of a cycle. A profile shows reference counting and `malloc` at the top. This also decides spread, patterns and short loops over new generators.
- **`next()` called by a script** takes 1.2 times as long, for the result object. A loop makes none.
- **A pipeline of generators** takes 1.2 times as long. About a quarter of the time is the two copies of the registers and the code that enters and leaves a frame. Resuming on registers in the heap would save the copies.
- **Async generators** take 1.0 to 1.4 times as long as in qjs with fewer instructions. A new one is the slowest, for the same reason as a generator.
- **An indirect `eval` of a line or two** takes 1.5 to 1.6 times as long as before this change, 2 to 5 microseconds more, because its code is compiled and then runs once. A third of the time of the call is the compiler, and the profile of that has only small allocations left. An `eval` with a loop, or with functions that are called more than once, is faster than before.
- **Errors that go through `await`** take 1.8 times as long, with the same number of instructions. The list of unhandled rejections holds promises weakly, and the functions of the Swift runtime for weak references are at the top of a profile.

Sections of `agent/js-bench` that changed, best of six rounds at two positions of the native stack, thousand cycles (thousand instructions):

| Section | Now | Before | qjs |
|---|---:|---:|---:|
| `classes/private-fields` | 611 (3221) | 3184 (15636) | 728 (2776) |
| `classes/fields-and-super` | 679 (3319) | 2554 (11629) | 621 (2824) |
| `classes/construct-derived` | 1144 (5623) | 2858 (13400) | 751 (3414) |
| `classes/super-methods` | 621 (3445) | 1282 (6218) | 705 (3040) |
| `newer/using-declarations` | 357 (1628) | 743 (3319) | none |
| `calls/tagged-templates` | 1249 (6658) | 2437 (12711) | 825 (3980) |
| `classes/method-calls` | 306 (1690) | 380 (1994) | 402 (1746) |
| `classes/define-classes` | 1408 (6082) | 1691 (7231) | 473 (2357) |
| `classes/prototypes` | 1280 (6883) | 1382 (7071) | 563 (2687) |
| `collections/generators` | 210 (1205) | 9057 (45693) | 230 (964) |
| `collections/generator-pipeline` | 172 (810) | 6938 (31526) | 195 (684) |
| `collections/yield-star-chain` | 590 (2803) | 4643 (19660) | 452 (1660) |
| `async/async-sync-body` | 188 (702) | 42430 (245298) | 815 (2271) |
| `async/async-no-await` | 980 (4972) | 7921 (36143) | 1174 (6848) |
| `async/await-loop` | 493 (2437) | 9776 (46411) | 607 (3620) |
| `async/await-values` | 134 (836) | 12732 (60345) | 844 (5033) |
| `async/async-errors` | 608 (2634) | 7956 (34419) | 640 (3208) |
| `async/async-generators` | 6442 (29174) | 7566 (33567) | 786 (4838) |
| `async/promise-chains` | 2583 (12362) | 2616 (12529) | 568 (3278) |

The rows down to `classes/prototypes` were measured after step 5, the others after step 7. The other sections are within 5% of the shell before this change, except `objects/computed-keys`, which took 8% more cycles in one round with fewer instructions. Over all sections we take 1.30 times the cycles of qjs, 1.96 times before this change, and 3.05 times those of node --jitless. 36 of 83 sections are at least level with qjs. `async/async-generators` waits for step 8. `async/promise-chains` is the time of `then` itself, whose reactions are calls through native code.

Scripts that run once, whole load, million instructions, now and before: 6,000 functions in a function 6254 and 6470, the same at the top level 6084 and 6250, 3,000 classes in functions 3691 and 3674, 6,000 async functions that are called once 7514 and 7487. The lists of the assembler start with room for a function of a usual size, which took 2 to 4% off, and cycles follow the instructions within the noise.

6,000 generators that run once take 6563 instead of 5631 million instructions. Compiling one takes about three times the instructions of running its body once in the tree, and it takes a few more runs to pay for that. The evaluator would have to stay to avoid this. About a quarter of the time of the compiler goes to `JSFunctionNames`, which hashes every name of a function.

### 4.1 Data structures

```swift
enum JSResumeMode: UInt8 { case next, `throw`, `return` }

/// A detached frame, and the record behind a generator object. While it runs, the frame owns
/// scope and extras, and frame.registers points at `registers`.
final class JSCoroutine: JSReferenceHolder {
    enum State: UInt8 { case start, yielded, awaiting, awaitingReturn, executing, completed }
    let code: JSBytecode
    private(set) var registers: UnsafeMutablePointer<JSValue>?   // -2..<registerCount, own allocation
    private var scope: JSScope?                                  // nil at scopeDepth 0 and while executing
    private var extras: JSFrameExtras?
    var promise: JSObject?                                       // async function or module; made lazily
    var queue: JSAsyncGeneratorQueue?
    var resumeWord, nextWord, resumeRegister, scopeDepth: Int32
    var state: State; var strict: Bool
    // Reports promise and queue in every state. Reports registers, scope, extras.arguments and
    // extras.newTarget once each, except in .executing and .completed. Claims extras.arguments first.
}
final class JSAsyncGeneratorQueue: JSReferenceHolder { /* requests (claimed before reporting), head, draining */ }

enum JSReactionHandler { case none, function(JSValue), resume(JSCoroutine) }  // JSPromiseReaction.handler
enum JSEvaluatorReason: UInt8, CaseIterable { case directEval, with, evalSource }
enum JSCompileOutcome { case code(JSBytecode), evaluate(JSEvaluatorReason), stackExhausted }
```

`JSPromiseReaction.visitReferences` reports `.function` as a value and `.resume` through `visit(record:)`. As a value, the coroutine would be missed and count as held from outside.

Added opcodes:
- **Coroutines:** `createGenerator`, `yield`, `yieldRaw`, `yieldDelegate`, `await`, `delegateCall`, `returnGenerator`, `returnAsync`, `returnAsyncGenerator`, `returnDerived`
- **Classes and super:** `checkThis`, `getSuperConstructor`, `superCall`, `superCallSpread`, `getSuper`, `setSuper`, `newTarget`, `beginClass`, `classKey`, `finishClass`, `setStrict`, indexed private access
- **The rest:** `getAsyncIterator`, `disposeStep`, `templateObject`, `dynamicImport`, `importMeta`, `initGlobalLexical`, `getImport`, `setResult`, dynamic name operations, `pushWith`, `directEval`

### 4.2 Behaviour
- **Detaching:** a call starts as an ordinary frame. The first suspension moves registers, scope and extras to a `JSCoroutine`, leaves the caller's part of the window `.undefined`, writes the promise or iterator to the caller and continues there. Later suspensions copy nothing. An async function that never awaits allocates no coroutine.
- **Resuming:** `next` stores the value and continues at `nextWord`. `throw` enters exception dispatch at `resumeWord`. `return` continues at the instruction after the yield, where the compiler emitted a return path, so finally, close and disposal run through one path. Calls from a frame with heap registers move their window to the stack region.
- **`return` into an async generator:** the emitted return path starts with an `await` of the value inside the same handler ranges as the yield. A rejection is then thrown at the yield, as Generator.swift:130-134 does now. A source-level `return` gets its await from the parser (Parser+Statements.swift:152), so the compiler adds none there. `yield*` passes `return` to the delegate, and awaits the value itself only when the delegate has no `return` method.
- **Uncaught throw in an async function:** the unwinder checks `code.kind` only after no handler was found, rejects the promise, and continues the caller normally if the frame had never suspended. Uncatchable errors propagate.
- **Await:** a reaction resumes the coroutine directly, with no function objects. One job for a settled native promise or a plain value, in the same queue position as now, still subject to `maximumQueuedJobs`.
- **Derived constructors:** `this` starts undefined, which means uninitialized. The parent is read before the arguments and checked after them. Return checks run after the frame is popped.
- **Private names of classes** move from `extra.privateElements` to slots under `.privateName` keys.
  - They are allowed on non-extensible objects and on proxies.
  - `ownPropertyKeys`, `forEachStored`, `hasStoredNames`, integrity changes and inspection skip them, so an array subclass with a private field stays a plain array.
  - Adding one clears `allPlain`. Otherwise `{...instance}` could reuse the shape and pass `#x in`.
- **Completion values:** `run(_:)` always returns one (Interpreter.swift:488), and the shell, tests and `evaluateInput` use it. The compiler cannot see who does. The package form of `evaluate` gets `wantsCompletion: Bool = true`. Only script elements and worker scripts pass false. Modules never need one; eval always does.
- **Dynamic scope:** `with` and direct eval stay evaluated in synchronous code. Async and generator bodies that contain them compile in a mode where every name lives in records. Otherwise `Async.swift` could not be deleted.

### 4.3 Steps

1. **Benchmarks and fallback report.** Generator loop, `yield*` chain, await loop, async function without await, top-level loop, class with fields and `super()`. A test lists every function form with its outcome.
2. **Remaining expressions:** tagged templates, spread, super members, `new.target`, private access, dynamic import, `import.meta`, identifier delete, and the matching assignment targets. Shrink `staysEvaluated` as each lands.
3. **Class definitions and private names.** `finishClass` stays native and shared with the evaluator. Private names become (distance, index), and private fields and methods move to slots. All uses are in Classes.swift; `hostSlots` stays as it is.
   - Check: `{...instance}` and `Object.assign` copy no private field; `Object.freeze` leaves private fields writable; `push` on an array subclass with a private field; a private field on a frozen object and on a proxy.
4. **Derived constructors and `super()`,** including inside arrows and try/finally.
5. **Parameter and body environments,** mapped arguments, synchronous `using`, and nested lists and binary chains compiled with an explicit stack.
6. **`JSCoroutine` and synchronous generators,** with `yield*`.
7. **Async functions and direct await reactions.** Move `awaitValue` to Intrinsics+Promise; `Array.fromAsync` still uses it. Report `.resume` as a record in the same commit.
   - Check: `async () => { const p = new Promise(() => {}); await p }` is freed by a pass. The local is needed, because without it reference counting alone frees the call.
8. **Async generators, `for await`, `await using`.**
   - Check: `return(Promise.reject(x))` into a yield inside try/catch and try/finally, before start and after completion; `return` through `yield*` to a delegate with and without `return`.
9. **Top-level scripts and indirect eval,** with `wantsCompletion`.
10. **Modules and top-level await.** Fix the module scope's layout only after its last binding exists.
11. **Dynamic-names mode.** This must land before step 12.
12. **Delete the old paths:** Async.swift, `JSGeneratorExecution`, `JSGeneratorReturn`, `startAsyncUser`, `runUserWithScope`, the generator branches of `runUserImpl`, `staysEvaluated`, `isCompilable`, and the bridge opcodes.
13. **Direct generator resume from `for-of`, spread and `yield*`,** only when the captured `next` is the realm's intrinsic, and only with a measured gain.

Checks for steps 6 to 10:
- The cycle tests for suspended bodies (JavaScriptTests from line 1328), with a forced pass between and during transitions.
- Tests for `return` and `throw` through nested finally, close inside a loop, and a yield inside finally, also while a native error is pending there.
- A job-order test that interleaves await of a value, a promise, a thenable and `return promise`.
- A completion-value table.
- The Test262 directories for each form.

### 4.4 Invariants
- Registers, scope and extras have one owner: the frame while `.executing`, the coroutine otherwise. Transitions move, never copy.
- The resumer holds the coroutine until its frame is popped. A resume counts against `callDepth` and the native stack limit.
- A yielded or awaited temporary is moved out, so its value is not kept alive.
- A failure in `next`, `done` or `value` never closes the iterator. Every other abrupt exit closes it once.
- Budget, interruption and host errors run no handler and complete the coroutine.
- Parameter errors reject for async functions and throw for generators and async generators.
- Only `JSEvaluatorReason` cases reach the evaluator after step 12, and a test asserts it.

### 4.5 Measure
- The new benchmarks from step 1, total load time of a large run-once script, and memory of many pending async calls.
- The final `agent/js-bench/compare.mjs` table against the other engines.

---

## 5. Review first
1. **1.3 step 3:** raw buffers in the release queue, integer keys on exotic objects, and any missed `refreshShapeID()`. A wrong slot read is memory-unsafe in release builds.
2. **1.3 steps 4 to 6:** `length` on exotic hops, and unmanaged shapes used after code has run.
3. **2.2 steps 7 to 9:** a clear `holdsObjects` flag with an object stored leaks and recurses. Holders released too early are read after free. A dropped host link, or a cached object that is not evicted, exposes an emptied object.
4. **2.2 step 6:** realm shutdown and stale objects of an invalidated context.
5. **3.4 step 4:** assembly and native frame size of `execute`.
6. **3.4 steps 7 and 8:** window ownership, handler ranges, pending errors, operands reassigned by a sibling.
7. **4.3 steps 6 to 8:** cycle reports in every coroutine state.

## 6. Open questions

Only a measurement can settle these:

| Question | Measurement | Decides |
|---|---|---|
| Are 16, 32, 64, 128 and 255 good thresholds? | Live shapes, misses and time on the two `JSON.parse` forms and a script-heavy page, with each number halved and doubled | 1.2 |
| How fast do shape IDs run out? | IDs used per minute on a script-heavy page and in a loop that adds, reads and deletes a key | If a day of use could reach 2^32, raise the wait for a new dictionary ID |
| Do shapes rebuilt after each prune cost much? | Shapes rebuilt and misses per pass in `js.object-churn` | If so, drop a shape only after two prunes without use |
| What are the 6,000 instructions per object? | Instruction count per object from 2.2 step 1, with a profile | Order of 2.2 steps 4 to 9 |
| Do slot free lists, one-allocation scopes and the missing own-name scope pay? | The benchmarks named in 2.2 steps 10 to 12 | Keep or drop each step |
| Does the opcode switch compile without range checks? | Release assembly in 3.4 step 4 | If not, fill the enum to 256 cases and compare again |
| Are 512 MiB and 16 MiB right? | Depth, resident memory and time of runaway recursion with 10 and 1,000 locals | Region sizes |
| Is a 16-byte `JSValue` worth it? | Copy and memory share in a profile after change 3 | A separate issue |

One decision for the integrator: #1659 says only `with` and direct eval stay evaluated. This plan keeps that for synchronous code and compiles suspendable bodies that contain them. Record it in the issue.