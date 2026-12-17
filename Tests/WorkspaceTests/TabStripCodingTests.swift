import Foundation
import Testing
import Workspace

/// A tab entry as a saved session holds it, in the group numbered `group`.
private func entry(_ number: Int, _ group: Int? = nil, pinned: Bool = false) -> String {
    let membership = group.map { #","group":"\#(uuid($0, group: true).uuidString)""# } ?? ""
    return #"{"id":"\#(uuid(number).uuidString)"\#(membership)\#(pinned ? #","isPinned":true"# : "")}"#
}

/// A group as a saved session holds it.
private func savedGroup(_ number: Int, _ name: String, collapsed: Bool = false) -> String {
    #"{"id":"\#(uuid(number, group: true).uuidString)","name":"\#(name)","color":"teal","isCollapsed":\#(collapsed)}"#
}

private func saved(_ tabs: [String], _ groups: [String] = [], selected: Int? = nil) -> String {
    let selection = selected.map { #","selected":"\#(uuid($0).uuidString)""# } ?? ""
    return
        #"{"tabs":[\#(tabs.joined(separator: ","))],"groups":[\#(groups.joined(separator: ","))]\#(selection)}"#
}

private func decode<Value: Decodable>(_ type: Value.Type = Value.self, _ json: String) throws -> Value {
    try JSONDecoder().decode(Value.self, from: Data(json.utf8))
}

private func encode(_ value: some Encodable) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return String(decoding: try encoder.encode(value), as: UTF8.self)
}

@Suite("Saving and restoring strips")
struct TabStripCodingTests {
    @Test(
        "a strip survives a round trip unchanged",
        arguments: ["", "1*", "1 A[2 3*] B{4 5} 6 C[7]", "(1 2*) 3 A{4}"]
    )
    func roundTrip(layout: String) throws {
        let original = strip(layout)
        #expect(try decode(TabStrip.self, try encode(original)) == original)
    }

    @Test("ids encode as bare UUID strings and the output is stable")
    func format() throws {
        let id = uuid(1).uuidString
        #expect(try encode(strip("1*")) == #"{"groups":[],"selected":"\#(id)","tabs":[{"id":"\#(id)"}]}"#)
        let bytes = try encode(strip("1 A[2* 3] B{4}"))
        #expect(try encode(try decode(TabStrip.self, bytes)) == bytes)
        // Only a pinned tab says so, so a strip without one saves as it did before pinning.
        let second = uuid(2).uuidString
        #expect(
            try encode(strip("(1*) 2"))
                == #"{"groups":[],"selected":"\#(id)","tabs":[{"id":"\#(id)","isPinned":true},{"id":"\#(second)"}]}"#
        )
    }

    @Test("a window snapshot survives a round trip, with and without optional fields")
    func snapshotRoundTrip() throws {
        let snapshot = WindowSnapshot(
            strip: strip("(1) A[2*]"),
            pages: [
                SavedTab(id: tab(1), url: URL(string: "https://example.org/a"), title: "First"),
                SavedTab(id: tab(2), url: nil, title: "New Tab"),
            ],
            frame: [10, 20, 800, 600]
        )
        #expect(try decode(WindowSnapshot.self, try encode(snapshot)) == snapshot)
        let bare = WindowSnapshot(strip: TabStrip(), pages: [], frame: nil)
        #expect(try decode(WindowSnapshot.self, try encode(bare)) == bare)
    }

    @Test(
        "decoding repairs a strip that breaks the invariants",
        arguments: [
            // A group's members after its first run become loose tabs.
            (saved([entry(1, 1), entry(2), entry(3, 1)], [savedGroup(1, "A")], selected: 1), "A[1*] 2 3"),
            (
                saved(
                    [entry(1, 1), entry(2, 2), entry(3, 1), entry(4, 2)],
                    [savedGroup(1, "A"), savedGroup(2, "B")]
                ),
                "A[1*] B[2] 3 4"
            ),
            // A tab naming a group that does not exist is loose.
            (saved([entry(1, 9), entry(2)], selected: 2), "1 2*"),
            // A selection that is missing or names no tab falls on the first visible tab.
            (saved([entry(1), entry(2)], selected: 7), "1* 2"),
            (saved([entry(1), entry(2)]), "1* 2"),
            (saved([entry(1, 1), entry(2)], [savedGroup(1, "A", collapsed: true)]), "A{1} 2*"),
            (saved([entry(1, 1)], [savedGroup(1, "A", collapsed: true)]), "A[1*]"),
            (saved([], selected: 1), ""),
            // A selected tab hidden in a collapsed group stays selected and the group expands.
            (saved([entry(1, 1), entry(2)], [savedGroup(1, "A", collapsed: true)], selected: 1), "A[1*] 2"),
            // Groups without members are dropped, duplicates keep their first entry, and groups
            // are reordered by their first member.
            (saved([entry(1, 1)], [savedGroup(1, "A"), savedGroup(2, "B")]), "A[1*]"),
            (saved([entry(1), entry(2), entry(1, 1)], [savedGroup(1, "A")], selected: 1), "1* 2"),
            (saved([entry(1, 1)], [savedGroup(1, "A"), savedGroup(1, "B")]), "A[1*]"),
            (saved([entry(1, 2), entry(2, 1)], [savedGroup(1, "A"), savedGroup(2, "B")]), "B[1*] A[2]"),
            // Entries saved before pinning, like every one above, are unpinned. A pinned tab after
            // an unpinned one is unpinned, and a pinned tab leaves its group, which goes when that
            // leaves it empty.
            (saved([entry(1, pinned: true), entry(2), entry(3, pinned: true)]), "(1*) 2 3"),
            (saved([entry(1), entry(2, pinned: true)], selected: 2), "1 2*"),
            (
                saved([entry(1, 1, pinned: true), entry(2, 1)], [savedGroup(1, "A")], selected: 2),
                "(1) A[2*]"
            ),
            (saved([entry(1, 1, pinned: true)], [savedGroup(1, "A", collapsed: true)]), "(1*)"),
        ]
    )
    func repair(json: String, expected: String) throws {
        let strip = try decode(TabStrip.self, json)
        #expect(render(strip) == expected)
        #expect(violations(of: strip) == [])
    }

    @Test("a snapshot repairs its strip when it loads")
    func snapshotRepair() throws {
        let json =
            #"{"strip":\#(saved([entry(1, 1), entry(2), entry(3, 1)], [savedGroup(1, "A")], selected: 5)),"pages":[]}"#
        let snapshot = try decode(WindowSnapshot.self, json)
        #expect(render(snapshot.strip) == "A[1*] 2 3")
        #expect(snapshot.frame == nil)
    }

    @Test("a group with an odd field keeps the rest of the window")
    func lenientGroup() throws {
        let id = uuid(1, group: true).uuidString
        let group = try decode(TabGroup.self, #"{"id":"\#(id)","color":"magenta"}"#)
        #expect(group == TabGroup(id: GroupID(raw: uuid(1, group: true)), name: "", color: .blue))
        let strip = try decode(
            TabStrip.self,
            #"{"tabs":[\#(entry(1, 1))],"groups":[{"id":"\#(id)","name":"A"}]}"#
        )
        #expect(render(strip) == "A[1*]")
    }

    @Test("a strip without its tab list is rejected, so the store can quarantine the file")
    func missingTabs() {
        #expect(throws: DecodingError.self) { try decode(TabStrip.self, #"{"groups":[]}"#) }
    }
}
