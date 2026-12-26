import DOM
import HTML
import Testing

@Suite struct HTMLSerializerTests {
    @Test func serializationLimitsAccountForExpandedBytesAndNesting() throws {
        let element = Node(tag: "p")
        element.textContent = "é&"
        #expect(try HTMLSerializer.serialize(element, includingElement: false, maximumBytes: 7) == "é&amp;")
        #expect(throws: HTMLSerializer.LimitExceeded.self) {
            try HTMLSerializer.serialize(element, includingElement: false, maximumBytes: 6)
        }

        element.children = Array(repeating: Node(tag: "#text"), count: 65_537)
        element.children.append(Node(tag: "#text", data: "end"))
        #expect(try HTMLSerializer.serialize(element, includingElement: false, maximumBytes: 3) == "end")

        // Direct DOM storage can bypass insertion validation.
        element.children = [element]
        defer { element.children.removeAll() }
        #expect(throws: HTMLSerializer.LimitExceeded.self) {
            try HTMLSerializer.serialize(element, includingElement: true, maximumBytes: .max)
        }
    }

    @Test func shadowRootSerializationRespectsOptionsAndNesting() throws {
        let container = Node(tag: "div")
        let host = Node(tag: "section")
        _ = container.append(host)
        var options = ShadowRootOptions(mode: .open)
        options.serializable = true
        options.delegatesFocus = true
        options.clonable = true
        options.slotAssignment = .manual
        let shadow = try #require(host.attachShadow(options))
        let innerHost = Node(tag: "aside")
        let closedShadow = try #require(innerHost.attachShadow(ShadowRootOptions(mode: .closed)))
        closedShadow.textContent = "secret"
        _ = shadow.append(innerHost)
        let light = Node(tag: "span")
        light.textContent = "light"
        _ = host.append(light)

        // Default excludes all shadow roots.
        #expect(
            try HTMLSerializer.serialize(container, includingElement: false)
                == "<section><span>light</span></section>"
        )

        // serializableShadowRoots emits only serializable shadow roots (not the non-serializable closed child).
        let serializableHTML = try HTMLSerializer.serialize(
            container,
            includingElement: false,
            serializableShadowRoots: true
        )
        #expect(
            serializableHTML
                == #"<section><template shadowrootmode="open" shadowrootdelegatesfocus="" shadowrootserializable="" shadowrootslotassignment="manual" shadowrootclonable=""><aside></aside></template><span>light</span></section>"#
        )

        // Explicit shadowRoots includes closed nested root alongside serializable outer root.
        let explicitHTML = try HTMLSerializer.serialize(
            container,
            includingElement: false,
            serializableShadowRoots: true,
            shadowRoots: [ObjectIdentifier(closedShadow)]
        )
        #expect(
            explicitHTML
                == #"<section><template shadowrootmode="open" shadowrootdelegatesfocus="" shadowrootserializable="" shadowrootslotassignment="manual" shadowrootclonable=""><aside><template shadowrootmode="closed">secret</template></aside></template><span>light</span></section>"#
        )

        // Calling on the host itself with includingElement: false still serializes its shadow root (HTML §13.3 step 4).
        #expect(
            try HTMLSerializer.serialize(host, includingElement: false, serializableShadowRoots: true)
                == #"<template shadowrootmode="open" shadowrootdelegatesfocus="" shadowrootserializable="" shadowrootslotassignment="manual" shadowrootclonable=""><aside></aside></template><span>light</span>"#
        )
    }
}
