import Foundation
import Synchronization
import Testing

@testable import JavaScript

@Suite("Object shapes and slot buffers")
struct ShapeTests {
    private static let accessor: JSPropertyAttributes = [.accessor, .enumerable, .configurable]

    private func key(_ name: String) -> JSShapeKey { .string(JSString(name)) }

    /// Adds plain properties, all of which must stay in shared shapes.
    private func shape(
        _ table: JSShapeTable,
        _ names: [String],
        from start: JSShape? = nil
    ) throws -> JSShape {
        var shape = start ?? table.root(.ordinary)
        for name in names { shape = try #require(table.child(of: shape, .add(key(name), .plain))) }
        return shape
    }

    private func names(_ shape: JSShape) -> [String] {
        var names: [String] = []
        shape.forEachProperty { key, _ in
            switch key {
            case .string(let name): names.append(name.text)
            case .symbol(let symbol): names.append(symbol.description)
            case .privateName(let name): names.append("#" + name.name)
            }
        }
        return names
    }

    private func property(_ shape: JSShape, _ name: String) throws -> JSShapeProperty {
        shape.property(at: try #require(shape.index(of: key(name))))
    }

    /// The slots that the properties of a shape use, each once.
    private func usedSlots(_ shape: JSShape) -> Set<UInt32> {
        var used: Set<UInt32> = []
        shape.forEachProperty { _, property in
            for slot in property.slot..<(property.slot + property.attributes.slotWidth) {
                #expect(slot < shape.slotCount)
                #expect(used.insert(slot).inserted, "two properties share slot \(slot)")
            }
        }
        return used
    }

    // MARK: Identities

    @Test func exhaustedCounterRefusesFills() throws {
        let ids = JSShapeIDCounter(last: .max - 2)
        #expect(ids.next() == UInt32.max - 1)
        #expect(ids.next() == 0)
        #expect(ids.next() == 0)

        let table = JSShapeTable(ids: ids, generations: JSShapeIDCounter(last: .max - 2))
        #expect(table.generation.pointee == UInt32.max - 1)
        var shared: JSShape? = try shape(table, ["a", "b"])
        #expect(shared?.id == 0)
        #expect(shared?.observedID(absence: false) == nil)
        #expect(try shape(table, ["a", "b"]) === shared)

        let dictionary = JSShapeTable.makeDictionary(from: try #require(shared))
        for _ in 0..<3 { #expect(dictionary.observedID(absence: false, ids: ids) == nil) }

        shared = nil
        table.prune()
        #expect(table.count == 0)
        #expect(table.generation.pointee == 0)
    }

    @Test func dictionaryIdentityFollowsChanges() throws {
        let table = JSShapeTable()
        let shared = try shape(table, ["a", "b"])
        #expect(shared.observedID(absence: true) == shared.id)

        let dictionary = JSShapeTable.makeDictionary(from: shared)
        #expect(dictionary.id == 0)
        let first = try #require(dictionary.observedID(absence: false))
        #expect(first != shared.id)
        #expect(dictionary.observedID(absence: false) == first)

        // Only a cache that relies on an absent key notices an addition.
        dictionary.add(key("c"), .plain)
        #expect(dictionary.id == first)
        #expect(dictionary.observedID(absence: true) == first)
        dictionary.add(key("d"), .plain)
        #expect(dictionary.id == 0)

        // One identity has been issued, so the next one waits for one refused lookup.
        #expect(dictionary.observedID(absence: false) == nil)
        let second = try #require(dictionary.observedID(absence: false))
        #expect(second != first)

        dictionary.configure(0, .plain)
        #expect(dictionary.id == second, "nothing changed")
        dictionary.configure(0, .enumerable)
        #expect(dictionary.id == 0)
        for _ in 0..<2 { #expect(dictionary.observedID(absence: false) == nil) }
        #expect(dictionary.observedID(absence: false) != nil)

        dictionary.remove(1)
        #expect(dictionary.id == 0)
        for _ in 0..<3 { #expect(dictionary.observedID(absence: false) == nil) }
        let last = try #require(dictionary.observedID(absence: false))

        dictionary.apply(.preventExtensions)
        #expect(dictionary.id == 0)
        for _ in 0..<4 { #expect(dictionary.observedID(absence: false) == nil) }
        let sealed = try #require(dictionary.observedID(absence: false))
        #expect(sealed != last)
        dictionary.apply(.preventExtensions)
        #expect(dictionary.id == sealed, "the level already held")
    }

    @Test("a dictionary that changed often waits a bounded number of lookups for an identity")
    func observationBackoffSaturates() throws {
        let dictionary = JSShapeTable.makeDictionary(from: JSShapeTable().root(.ordinary))
        dictionary.add(key("a"), .plain)
        func refusals() -> Int {
            var count = 0
            while dictionary.observedID(absence: false) == nil { count += 1 }
            return count
        }
        var waits: [Int] = []
        for round in 0..<300 {
            dictionary.configure(0, round.isMultiple(of: 2) ? .enumerable : .plain)
            waits.append(refusals())
        }
        #expect(waits == (0..<300).map { min($0, 255) })
    }

    // MARK: Shared shapes

    @Test func sameKeyOrderGivesSameShape() throws {
        let table = JSShapeTable()
        let first = try shape(table, ["a", "b", "a name longer than sixteen", "ø"])
        #expect(try shape(table, ["a", "b", "a name longer than sixteen", "ø"]) === first)
        #expect(try shape(table, ["b", "a", "a name longer than sixteen", "ø"]) !== first)
        #expect(names(first) == ["a", "b", "a name longer than sixteen", "ø"])
        #expect(first.slotCount == 4)
        #expect(first.flags == [.hasNames, .allPlain])
        for (index, name) in names(first).enumerated() {
            #expect(first.index(of: key(name)) == index)
            #expect(try property(first, name).slot == UInt32(index))
        }
        let packed = try #require("b".packedASCII)
        #expect(first.index(packed: packed) == 1)
        #expect(table.root(.ordinary).index(packed: packed) == nil)
        #expect(table.root(.array) !== table.root(.ordinary))

        let hidden = try #require(table.child(of: table.root(.ordinary), .add(key("a"), .writable)))
        #expect(hidden !== first.parent)
        #expect(!hidden.flags.contains(.allPlain))
    }

    @Test func stringSymbolAndPrivateKeysAreDistinct() throws {
        let table = JSShapeTable()
        let symbol = JSSymbol("x")
        let hidden = JSPrivateName("x")
        var shape = try shape(table, ["x"])
        shape = try #require(table.child(of: shape, .add(.symbol(symbol), .plain)))
        shape = try #require(table.child(of: shape, .add(.privateName(hidden), .writable)))
        #expect(shape.index(of: key("x")) == 0)
        #expect(shape.index(of: .symbol(symbol)) == 1)
        #expect(shape.index(of: .symbol(JSSymbol("x"))) == nil)
        #expect(shape.index(of: .privateName(hidden)) == 2)
        #expect(shape.flags == [.hasNames, .hasSymbols, .hasPrivateNames])
        #expect(!shape.flags.contains(.mayHoldIndexKeys))
        #expect(try self.shape(table, ["x", "7"]).flags.contains(.mayHoldIndexKeys))
    }

    @Test("a branch copies the keys it sees and does not see those of its sibling")
    func branches() throws {
        let table = JSShapeTable()
        let base = try shape(table, ["a", "b"])
        let first = try shape(table, ["c", "d"], from: base)
        let second = try shape(table, ["d", "c", "e"], from: base)
        #expect(first.table === base.table)
        #expect(second.table !== base.table)
        #expect(second.parent?.table === second.table, "the branch is copied once")

        #expect(base.index(of: key("c")) == nil)
        #expect(names(base) == ["a", "b"])
        #expect(names(first) == ["a", "b", "c", "d"])
        #expect(names(second) == ["a", "b", "d", "c", "e"])
        #expect(first.index(of: key("e")) == nil)
        #expect(try property(first, "c").slot == 2)
        #expect(try property(second, "c").slot == 3)
        #expect(try shape(table, ["c", "d"], from: base) === first)
        #expect(try shape(table, ["d", "c", "e"], from: base) === second)

        // The same key with other attributes is a branch too.
        let hidden = try #require(table.child(of: base, .add(key("c"), .writable)))
        #expect(try property(hidden, "c").attributes == .writable)
        #expect(try property(first, "c").attributes == .plain)
    }

    @Test func deletingTheLastKeyReturnsToTheParent() throws {
        let table = JSShapeTable()
        let base = try shape(table, ["a", "b"])
        let longer = try shape(table, ["c"], from: base)
        #expect(longer.parent(removing: 2) === base)
        #expect(longer.parent(removing: 1) == nil)
        #expect(try shape(table, ["c"], from: base) === longer)

        // The last transition did not add the key, so its parent still has it.
        let configured = try #require(table.child(of: longer, .configure(index: 2, .enumerable)))
        #expect(configured.parent(removing: 2) == nil)
        #expect(table.root(.ordinary).parent(removing: 0) == nil)
        #expect(table.functionRoot.parent(removing: 1) == nil)

        table.close()
        #expect(longer.parent(removing: 2) === base)
    }

    @Test func accessorTransitions() throws {
        let table = JSShapeTable()
        let base = try shape(table, ["a", "b", "c"])
        let changed = try #require(table.child(of: base, .configure(index: 1, Self.accessor)))
        #expect(changed.table !== base.table)
        #expect(try property(base, "b").attributes == .plain)
        #expect(names(changed) == ["a", "b", "c"])
        let pair = try property(changed, "b")
        #expect(pair.attributes == Self.accessor)
        #expect(pair.slot == 3)
        #expect(changed.slotCount == 5)
        #expect(!changed.flags.contains(.allPlain))
        #expect(usedSlots(changed) == [0, 2, 3, 4])
        #expect(table.child(of: base, .configure(index: 1, Self.accessor)) === changed)
        #expect(table.child(of: changed, .configure(index: 1, Self.accessor)) === changed)

        let restored = try #require(table.child(of: changed, .configure(index: 1, .plain)))
        #expect(restored.flags.contains(.allPlain))
        #expect(try property(restored, "b").slot == 5)
        #expect(names(restored) == ["a", "b", "c"])

        let hidden = try #require(table.child(of: base, .configure(index: 1, .writable)))
        #expect(try property(hidden, "b").slot == 1, "the width did not change")
        #expect(hidden.slotCount == 3)

        let added = try #require(table.child(of: base, .add(key("d"), Self.accessor)))
        #expect(added.slotCount == 5)
        #expect(try property(try shape(table, ["e"], from: added), "e").slot == 5)
    }

    @Test("integrity levels change public properties", arguments: [false, true])
    func integrity(inDictionary: Bool) throws {
        let table = JSShapeTable()
        var base = try shape(table, ["a"])
        base = try #require(table.child(of: base, .add(key("b"), Self.accessor)))
        base = try #require(table.child(of: base, .add(.privateName(JSPrivateName("c")), .plain)))
        func apply(_ integrity: JSIntegrity) throws -> JSShape {
            guard inDictionary else { return try #require(table.child(of: base, .integrity(integrity))) }
            let dictionary = JSShapeTable.makeDictionary(from: base)
            dictionary.apply(integrity)
            return dictionary
        }

        let closed = try apply(.preventExtensions)
        #expect(closed.flags.contains(.nonExtensible))
        #expect(closed.property(at: 0).attributes == .plain)
        #expect(closed.has(.preventExtensions) && !closed.has(.seal))
        let sealed = try apply(.seal)
        #expect(sealed.property(at: 0).attributes == [.writable, .enumerable])
        #expect(sealed.property(at: 1).attributes == [.accessor, .enumerable])
        #expect(sealed.has(.seal) && !sealed.has(.freeze))
        let frozen = try apply(.freeze)
        #expect(frozen.property(at: 0).attributes == .enumerable)
        #expect(frozen.property(at: 1).attributes == [.accessor, .enumerable])
        #expect(frozen.property(at: 2).attributes == .plain, "a private field stays writable")
        #expect(frozen.has(.freeze) && frozen.has(.seal) && frozen.has(.preventExtensions))

        #expect(!base.flags.contains(.nonExtensible))
        #expect(base.property(at: 0).attributes == .plain)
        #expect(names(frozen) == ["a", "b", "#c"])
        if !inDictionary {
            #expect(table.child(of: base, .integrity(.freeze)) === frozen)
            #expect(table.child(of: frozen, .integrity(.seal)) === frozen)
        }
    }

    @Test func fixedShapes() throws {
        let table = JSShapeTable()
        #expect(try shape(table, ["value", "done"]) === table.iteratorResult)
        #expect(names(table.matchResult) == ["index", "input", "groups"])
        #expect(table.matchResult.kindClass == .array)
        #expect(table.regExp.property(at: 0).attributes == .writable)
        let result = table.iteratorResult
        table.prune()
        #expect(table.iteratorResult === result)
        #expect(table.count == 6)

        #expect(names(table.functionRoot) == ["length", "name"])
        #expect(names(table.constructorRoot) == ["length", "name", "prototype"])
        #expect(table.constructorRoot.flags.contains(.hasLazy))
        // Creating the value keeps the place of the property.
        let created = try #require(table.child(of: table.functionRoot, .configure(index: 0, .configurable)))
        #expect(created.flags.contains(.hasLazy))
        let complete = try #require(table.child(of: created, .configure(index: 1, .configurable)))
        #expect(!complete.flags.contains(.hasLazy))
        #expect(names(complete) == ["length", "name"])
        #expect(complete.slotCount == 2)
    }

    // MARK: Pruning

    @Test func onePruneFreesAChain() throws {
        let table = JSShapeTable()
        let generation = table.generation.pointee
        weak var first: JSShape?
        weak var last: JSShape?
        do {
            var shape = try shape(table, ["first"])
            first = shape
            for index in 0..<99 { shape = try self.shape(table, ["k\(index)"], from: shape) }
            for index in 0..<100 {
                let attributes: JSPropertyAttributes = index.isMultiple(of: 2) ? .enumerable : .plain
                shape = try #require(table.child(of: shape, .configure(index: 0, attributes)))
            }
            last = shape
            table.prune()
            #expect(table.count == 200)
            #expect(table.generation.pointee == generation, "nothing was freed")
        }
        #expect(last != nil)
        table.prune()
        #expect(first == nil && last == nil)
        #expect(table.count == 0)
        #expect(table.generation.pointee != generation)
        #expect(table.root(.ordinary).table.keys.isEmpty)
    }

    @Test func addingAPrunedKeyCopiesNoTable() throws {
        let table = JSShapeTable()
        let base = try shape(table, ["a", "b"])
        for _ in 0..<3 {
            #expect(try shape(table, ["c", "d"], from: base).table === base.table)
            table.prune()
            #expect(table.count == 2)
            #expect(base.table.keys.count == 2)
            #expect(base.table.index(of: key("c")) == nil)
        }
        let other = try shape(table, ["e"], from: base)
        #expect(other.table === base.table)
        #expect(try property(other, "e").slot == 2)
    }

    @Test("a prune frees unused branches and leaves the others intact", arguments: [0, 1, 2, 3])
    func pruneWithBranches(kept: Int) throws {
        let table = JSShapeTable()
        let base = try shape(table, ["a"])
        let tails = [["b", "x"], ["c", "x"], ["d", "x"], ["e", "x"]]
        let survivor: JSShape
        do {
            let branches = try tails.map { try shape(table, $0, from: base) }
            #expect(table.count == 9)
            survivor = branches[kept]
        }
        table.prune()
        #expect(table.count == 3)
        #expect(names(survivor) == ["a"] + tails[kept])
        #expect(try shape(table, tails[kept], from: base) === survivor)
        #expect(names(base) == ["a"])

        // Freed branches can be made again, next to the one that stayed.
        for tail in tails {
            let shape = try shape(table, tail, from: base)
            #expect(names(shape) == ["a"] + tail)
            #expect(shape.property(at: 2).slot == 2)
        }
        #expect(names(survivor) == ["a"] + tails[kept])
        #expect(table.count == 9)
    }

    @Test func heldShapeKeepsItsAncestors() throws {
        let table = JSShapeTable()
        weak var ancestor: JSShape?
        var held: JSShape? = try shape(table, ["a", "b", "c"])
        ancestor = held?.parent?.parent
        table.prune()
        #expect(table.count == 3)
        #expect(ancestor != nil)

        table.close()
        let shape = try #require(held)
        #expect(!table.isOpen)
        #expect(table.generation.pointee == 0)
        #expect(table.count == 0)
        #expect(names(shape) == ["a", "b", "c"])
        #expect(ancestor.map(names) == ["a"])
        #expect(shape.parent?.parent === ancestor)
        // The table no longer owns the children, so neither an old nor a new transition is used.
        #expect(try table.child(of: #require(ancestor), .add(key("b"), .plain)) == nil)
        #expect(table.child(of: shape, .add(key("d"), .plain)) == nil)
        // A start still has no properties, but no cache may rely on it.
        #expect(names(table.root(.ordinary)).isEmpty)
        #expect(table.root(.ordinary).id == 0)
        #expect(table.functionRoot.id == 0)
        #expect(names(table.iteratorResult) == ["value", "done"])
        #expect(table.iteratorResult !== table.iteratorResult, "each object owns its dictionary")
        do {
            let dictionary = table.adding(key("d"), .plain, to: shape)
            #expect(dictionary.isDictionary)
            #expect(names(dictionary) == ["a", "b", "c", "d"])
        }
        withExtendedLifetime(shape) {}
        held = nil
    }

    @Test func closedTableFreesReleasedShapes() throws {
        weak var ancestor: JSShape?
        do {
            let table = JSShapeTable()
            let held = try shape(table, ["a", "b"])
            ancestor = held.parent
            table.close()
            table.prune()
            #expect(ancestor != nil)
            withExtendedLifetime(held) {}
        }
        #expect(ancestor == nil)
    }

    @Test func shapesOfDiscardedObjectsDoNotAccumulate() throws {
        let table = JSShapeTable()
        let held = try shape(table, ["held"])
        for index in 0..<10_000 {
            _ = try shape(table, ["k\(index)"], from: held)
            #expect(table.count <= JSShapeTable.minimumPruneInterval + 1)
        }
        #expect(names(held) == ["held"])
    }

    // MARK: Dictionaries

    @Test("a key that does not fit a shared shape starts a dictionary with the same slots")
    func dictionaryThresholds() throws {
        let table = JSShapeTable()
        let names = (0..<128).map { "k\($0)" }
        let widest = try shape(table, names)
        #expect(table.child(of: widest, .add(key("more"), .plain)) == nil)
        let dictionary = table.adding(key("more"), .plain, to: widest)
        #expect(dictionary.isDictionary)
        #expect(self.names(dictionary) == names + ["more"])
        #expect(usedSlots(dictionary) == Set(0..<129))
        #expect(table.adding(key("again"), .plain, to: dictionary) === dictionary)
        #expect(widest.index(of: key("more")) == nil)
        #expect(table.child(of: dictionary, .add(key("y"), .plain)) == nil)

        let fifteen = try shape(table, Array(names.prefix(15)))
        let sixteen = try #require(table.child(of: fifteen, .add(key("15"), .plain)))
        #expect(table.child(of: sixteen, .add(key("16"), .plain)) == nil)
        #expect(table.child(of: sixteen, .add(key("016"), .plain)) != nil, "not an array index")

        let thirtyOne = try shape(table, Array(names.prefix(31)))
        let thirtyTwo = try #require(table.child(of: thirtyOne, .add(key("k31"), .plain), origin: .data))
        #expect(table.child(of: thirtyTwo, .add(key("k32"), .plain), origin: .data) == nil)
        #expect(table.child(of: thirtyTwo, .add(key("k32"), .plain)) != nil)
    }

    @Test func manyChildrenRefuseNewDataKeys() throws {
        let table = JSShapeTable()
        let base = try shape(table, ["a"])
        let children = try (0..<64).map {
            try #require(table.child(of: base, .add(key("k\($0)"), .plain), origin: .data))
        }
        #expect(table.child(of: base, .add(key("other"), .plain), origin: .data) == nil)
        for (index, child) in children.enumerated() {
            #expect(table.child(of: base, .add(key("k\(index)"), .plain), origin: .data) === child)
        }
        #expect(table.child(of: base, .add(key("other"), .plain)) != nil)
    }

    @Test("parsed records share a shape however many shapes start with a key from source code")
    func fixedChildrenLeaveRoomForDataKeys() throws {
        let table = JSShapeTable()
        let root = table.root(.ordinary)
        let literals = try (0..<100).map { try shape(table, ["k\($0)"]) }
        func record() -> JSShape {
            ["id", "title", "price"].reduce(root) { table.adding(key($1), .plain, to: $0, origin: .data) }
        }
        let first = record()
        #expect(!first.isDictionary)
        #expect(record() === first)
        withExtendedLifetime(literals) {}
    }

    @Test("unused children stop refusing data keys after a bounded number of refusals")
    func refusedDataKeysStartAPrune() throws {
        let table = JSShapeTable()
        let base = try shape(table, ["a"])
        for index in 0..<64 {
            #expect(table.child(of: base, .add(key("k\(index)"), .plain), origin: .data) != nil)
        }
        var refusals = 0
        while table.child(of: base, .add(key("other"), .plain), origin: .data) == nil {
            refusals += 1
            try #require(refusals <= JSShapeTable.minimumPruneInterval)
        }
        #expect(refusals > 0)
        #expect(table.count == 2)

        // A prune takes the freed children off the count, so there is room for as many again.
        let children = (0..<63).map { table.child(of: base, .add(key("k\($0)"), .plain), origin: .data) }
        #expect(children.allSatisfy { $0 != nil })
    }

    @Test("a table leaves the shapes of another one alone")
    func shapesOfAnotherTable() throws {
        let (table, other) = (JSShapeTable(), JSShapeTable())
        let foreign = try shape(table, ["a"])
        try #require(other.child(of: foreign, .add(key("b"), .plain)) == nil)
        #expect(other.child(of: table.functionRoot, .configure(index: 0, .configurable)) == nil)
        let dictionary = other.adding(key("b"), .plain, to: foreign)
        #expect(dictionary.isDictionary)
        #expect(names(dictionary) == ["a", "b"])
        #expect(other.count == 0)
        other.close()

        let longer = try shape(table, ["b"], from: foreign)
        #expect(names(longer) == ["a", "b"])
        #expect(try shape(table, ["b"], from: foreign) === longer)
    }

    @Test func deepLineageStartsDictionary() throws {
        let table = JSShapeTable()
        var shape = try shape(table, ["a"])
        for index in 1..<256 {
            let attributes: JSPropertyAttributes = index.isMultiple(of: 2) ? .plain : .enumerable
            shape = try #require(table.child(of: shape, .configure(index: 0, attributes)))
        }
        #expect(table.child(of: shape, .configure(index: 0, .writable)) == nil)
        #expect(table.adding(key("b"), .plain, to: shape).isDictionary)
    }

    @Test func dictionaryReusesSlots() throws {
        let table = JSShapeTable()
        let base = try shape(table, ["a", "b", "c", "d"])
        let dictionary = JSShapeTable.makeDictionary(from: base)
        let removed = dictionary.remove(try #require(dictionary.index(of: key("b"))))
        #expect(removed.slot == 1)
        #expect(names(dictionary) == ["a", "c", "d"])
        #expect(dictionary.index(of: key("b")) == nil)
        #expect(dictionary.propertyCount == 3)
        #expect(names(base) == ["a", "b", "c", "d"])

        #expect(dictionary.add(key("b"), .plain).slot == 1)
        #expect(names(dictionary) == ["a", "c", "d", "b"], "a key that comes back is the newest")
        #expect(dictionary.slotCount == 4)

        let changed = dictionary.configure(try #require(dictionary.index(of: key("c"))), Self.accessor)
        #expect(changed.slot == 4)
        #expect(dictionary.slotCount == 6)
        #expect(names(dictionary) == ["a", "c", "d", "b"])
        #expect(dictionary.add(key("e"), .plain).slot == 2, "the data slot of c is free")
        #expect(usedSlots(dictionary) == Set(0..<6))
    }

    @Test func dictionaryReclaimsUnusedSlotsOfAShape() throws {
        let table = JSShapeTable()
        var shape = try shape(table, ["a", "b"])
        shape = try #require(table.child(of: shape, .configure(index: 0, Self.accessor)))
        shape = try #require(table.child(of: shape, .configure(index: 0, .plain)))
        #expect(shape.slotCount == 5)
        #expect(usedSlots(shape) == [1, 4])
        let dictionary = JSShapeTable.makeDictionary(from: shape)
        #expect(dictionary.add(key("c"), .plain).slot == 0)
        #expect(dictionary.add(key("d"), Self.accessor).slot == 2)
        #expect(dictionary.slotCount == 5)
        #expect(usedSlots(dictionary) == Set(0..<5))
    }

    @Test("a dictionary finds the keys it has at every size", arguments: [0, 3, 12])
    func dictionaryLookup(sharedCount: Int) throws {
        let table = JSShapeTable()
        let shared = try shape(table, (0..<sharedCount).map { "shared\($0)" })
        let dictionary = JSShapeTable.makeDictionary(from: shared)
        var expected = (0..<sharedCount).map { key("shared\($0)") }
        let added: [JSShapeKey] = (0..<12).map { index in
            switch index % 4 {
            case 0: key("k\(index)")
            case 1: key("a name longer than sixteen \(index)")
            case 2: .symbol(JSSymbol("s"))
            default: .privateName(JSPrivateName("p"))
            }
        }
        func check() throws {
            #expect(dictionary.propertyCount == expected.count)
            for key in added where !expected.contains(key) { #expect(dictionary.index(of: key) == nil) }
            for key in expected {
                let index = try #require(dictionary.index(of: key))
                #expect(dictionary.key(at: index) == key)
                guard case .string(let name) = key, let packed = name.packedASCII else { continue }
                #expect(dictionary.index(packed: packed) == index)
            }
            func has(_ isKind: (JSShapeKey) -> Bool) -> Bool { expected.contains(where: isKind) }
            #expect(
                dictionary.flags.contains(.hasNames) == has { if case .string = $0 { true } else { false } }
            )
            #expect(
                dictionary.flags.contains(.hasSymbols) == has { if case .symbol = $0 { true } else { false } }
            )
            #expect(
                dictionary.flags.contains(.hasPrivateNames)
                    == has { if case .privateName = $0 { true } else { false } }
            )
        }
        for key in added {
            dictionary.add(key, .plain)
            expected.append(key)
            try check()
            guard expected.count > 2 else { continue }
            // The key in the middle goes and comes back as the newest one.
            let moved = expected.remove(at: expected.count / 2)
            dictionary.remove(try #require(dictionary.index(of: moved)))
            try check()
            dictionary.add(moved, .plain)
            expected.append(moved)
        }
        for key in expected.shuffled() {
            dictionary.remove(try #require(dictionary.index(of: key)))
            expected.removeAll { $0 == key }
            try check()
        }
    }

    @Test("keys that come and go need no more slots, entries or sequences than are in use")
    func dictionaryChurnIsBounded() throws {
        let table = JSShapeTable()
        let dictionary = JSShapeTable.makeDictionary(from: try shape(table, ["a", "b", "c"]))
        for round in 0..<2_000 {
            let name = "k\(round)"
            dictionary.add(key(name), round.isMultiple(of: 3) ? Self.accessor : .plain)
            let index = try #require(dictionary.index(of: key(name)))
            // Changing between one slot and two must not leak either.
            dictionary.configure(index, round.isMultiple(of: 2) ? .plain : Self.accessor)
            dictionary.remove(try #require(dictionary.index(of: key(name))))
        }
        #expect(names(dictionary) == ["a", "b", "c"])
        #expect(dictionary.slotCount <= 10)
        #expect(dictionary.table.keys.count <= 16)
        #expect(dictionary.add(key("d"), .plain).sequence <= 16)
        #expect(usedSlots(dictionary).count == 4)
        for name in ["a", "b", "c", "d"] {
            let index = try #require(dictionary.index(of: key(name)))
            #expect(dictionary.table.keys[index] == key(name))
        }
    }

    @Test func reservedSequencesKeepTheirPlace() throws {
        let dictionary = JSShapeTable.makeDictionary(from: JSShapeTable().root(.ordinary))
        dictionary.add(key("a"), .plain)
        let base = dictionary.reserveSequences(2)
        dictionary.add(key("d"), .plain)
        #expect(dictionary.table.isOrdered)
        // Enough deletions to renumber what comes after the reserved places.
        for round in 0..<100 {
            dictionary.add(key("k\(round)"), .plain)
            dictionary.remove(try #require(dictionary.index(of: key("k\(round)"))))
        }
        dictionary.add(key("c"), .plain, sequence: base + 1)
        dictionary.add(key("b"), .plain, sequence: base)
        dictionary.add(key("e"), .plain)
        #expect(!dictionary.table.isOrdered)
        #expect(names(dictionary) == ["a", "b", "c", "d", "e"])
    }

    @Test func dictionaryFlagsFollowDeletion() throws {
        let symbol = JSSymbol("s")
        let dictionary = JSShapeTable.makeDictionary(from: JSShapeTable().root(.array))
        dictionary.add(key("3"), .plain)
        dictionary.add(.symbol(symbol), .plain)
        dictionary.add(.privateName(JSPrivateName("p")), .plain)
        #expect(
            dictionary.flags
                == [.dictionary, .allPlain, .mayHoldIndexKeys, .hasNames, .hasSymbols, .hasPrivateNames]
        )
        dictionary.remove(try #require(dictionary.index(of: key("3"))))
        #expect(dictionary.flags.isDisjoint(with: .hasNames))
        dictionary.remove(try #require(dictionary.index(of: .symbol(symbol))))
        #expect(dictionary.flags.isDisjoint(with: .hasSymbols))
        #expect(dictionary.flags.contains(.hasPrivateNames))
        // The empty string is a key like any other.
        dictionary.add(key(""), .plain)
        dictionary.remove(try #require(dictionary.index(of: key(""))))
        #expect(dictionary.index(of: key("")) == nil)
    }

    @Test func dictionaryFlagsFollowAttributes() throws {
        let table = JSShapeTable()
        let dictionary = JSShapeTable.makeDictionary(from: table.constructorRoot)
        #expect(dictionary.flags.contains(.hasLazy) && !dictionary.flags.contains(.allPlain))
        dictionary.configure(0, .plain)
        dictionary.configure(1, .plain)
        #expect(dictionary.flags.contains(.hasLazy) && !dictionary.flags.contains(.allPlain))
        dictionary.configure(2, .writable)
        #expect(!dictionary.flags.contains(.hasLazy) && !dictionary.flags.contains(.allPlain))
        dictionary.configure(2, .plain)
        #expect(dictionary.flags.contains(.allPlain))

        // Deleting the only property of a kind clears its flag as well.
        dictionary.add(key("a"), [.configurable, .lazy])
        #expect(dictionary.flags.contains(.hasLazy) && !dictionary.flags.contains(.allPlain))
        dictionary.remove(3)
        #expect(!dictionary.flags.contains(.hasLazy) && dictionary.flags.contains(.allPlain))

        dictionary.apply(.seal)
        #expect(!dictionary.flags.contains(.allPlain))
        for index in 0..<3 { dictionary.configure(index, .plain) }
        #expect(dictionary.flags.contains(.allPlain))
    }

    @Test(
        "changing the attributes of every key takes time in proportion to the keys",
        .timeLimit(.minutes(1))
    )
    func dictionaryAttributeChangesScale() throws {
        let dictionary = JSShapeTable.makeDictionary(from: JSShapeTable().root(.ordinary))
        for index in 0..<10_000 { dictionary.add(key("k\(index)"), .plain) }
        for index in 0..<10_000 { dictionary.configure(index, .enumerable) }
        #expect(dictionary.property(at: 9_999).attributes == .enumerable)
        #expect(!dictionary.flags.contains(.allPlain))
    }

    @Test func detachedRootsStayUnwritten() throws {
        let roots =
            JSShapeTable.detachedRoots + [
                JSShapeTable.detachedFunctionRoot, JSShapeTable.detachedConstructorRoot,
            ]
        let before = roots.map { ($0.flags, $0.count, $0.slotCount) }
        let failures = Atomic(0)
        DispatchQueue.concurrentPerform(iterations: 2) { thread in
            let table = JSShapeTable()
            for round in 0..<500 {
                for index in 0..<8 {
                    let root =
                        index < 6
                        ? JSShapeTable.detachedRoots[index]
                        : index == 6
                            ? JSShapeTable.detachedFunctionRoot : JSShapeTable.detachedConstructorRoot
                    let name = JSShapeKey.string(JSString("k\(thread)-\(round)"))
                    let refused =
                        root.observedID(absence: true) == nil && root.index(of: name) == nil
                        && table.child(of: root, .add(name, .plain)) == nil
                        && table.child(of: root, .integrity(.freeze)) == nil
                    let dictionary = table.adding(name, .plain, to: root)
                    let added = dictionary.index(of: name) == Int(root.count)
                    if !refused || !added || dictionary.observedID(absence: true) == nil {
                        failures.add(1, ordering: .relaxed)
                    }
                }
            }
        }
        #expect(failures.load(ordering: .relaxed) == 0)
        for (root, before) in zip(roots, before) {
            #expect(root.id == 0)
            #expect(root.flags == before.0 && root.count == before.1 && root.slotCount == before.2)
            #expect(root.observations == 0 && root.quietLookups == 0)
            #expect(root.table.keys.count == Int(before.1))
        }
        #expect(Array(roots.map(\.kindClass).prefix(6)) == JSKindClass.allCases)
    }

    // MARK: Slot buffers

    @Test func slotBufferClasses() {
        #expect((0...10).map { JSSlotBuffer.capacity(of: $0) } == [0, 2, 3, 4, 6, 8, 12, 16, 24, 36, 54])
        #expect(JSSlotBuffer.sizeClass(for: 0) == 0)
        for count in 1...5_000 {
            let sizeClass = JSSlotBuffer.sizeClass(for: count)
            #expect(JSSlotBuffer.capacity(of: sizeClass) >= count)
            #expect(JSSlotBuffer.capacity(of: sizeClass - 1) < count)
        }
    }

    @Test("the first buffer holds undefined in the slots of values that were not created")
    func firstSlotBufferIsInitialized() throws {
        let count = Int(JSShapeTable().functionRoot.slotCount)
        for _ in 0..<64 {
            // Leaves memory that is likely to be handed out next with other values in it.
            let used = JSSlotBuffer.allocate(3)
            used.initialize(repeating: .number(42), count: 4)
            JSSlotBuffer.destroy(used, 3, initialized: 4)

            var slots: UnsafeMutablePointer<JSValue>?
            var sizeClass: UInt8 = 0
            JSSlotBuffer.grow(&slots, &sizeClass, slotCount: count, toHold: count + 1)
            let buffer = try #require(slots)
            for index in 0..<count {
                guard case .undefined = buffer[index] else {
                    Issue.record("slot \(index) is not initialized")
                    return
                }
            }
            JSSlotBuffer.destroy(buffer, sizeClass, initialized: count)
        }
    }

    @Test func slotBufferGrowsAndFrees() throws {
        weak var first: JSObject?
        weak var last: JSObject?
        var slots: UnsafeMutablePointer<JSValue>?
        var sizeClass: UInt8 = 0
        do {
            let objects = (JSObject(), JSObject())
            (first, last) = objects
            for index in 0..<100 {
                JSSlotBuffer.grow(&slots, &sizeClass, slotCount: index, toHold: index + 1)
                let value: JSValue =
                    index == 0
                    ? .object(objects.0)
                    : index == 99 ? .object(objects.1) : .string("value \(index), kept on the heap")
                try #require(slots).advanced(by: index).initialize(to: value)
            }
        }
        let buffer = try #require(slots)
        #expect(sizeClass == JSSlotBuffer.sizeClass(for: 100))
        JSSlotBuffer.grow(&slots, &sizeClass, slotCount: 100, toHold: 100)
        #expect(slots == buffer, "the values fit")
        guard case .object(let stored) = buffer[0] else {
            Issue.record("slot 0 lost its value")
            return
        }
        #expect(stored === first)
        #expect((1..<99).allSatisfy { buffer[$0].description == "value \($0), kept on the heap" })
        #expect(last != nil)
        // Releases the values, not only the memory.
        JSSlotBuffer.destroy(buffer, sizeClass, initialized: 100)
        #expect(last == nil)
        withExtendedLifetime(stored) {}
    }
}
