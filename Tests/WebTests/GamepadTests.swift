import Foundation
import Networking
import Testing

@testable import Web

struct GamepadTests {
    private let session = BrowserSession()

    private func reading(_ device: Int, pressed: Bool = false, axes: [Double] = [0, 0]) -> GamepadReading {
        GamepadReading(
            device: device,
            name: "Pad \(device)",
            isStandard: true,
            buttons: [.init(isPressed: pressed), .init(isPressed: false, isTouched: true, value: 0.25)],
            axes: axes
        )
    }

    private func makePage(_ script: String, devices: GamepadDevices) -> Page {
        let page = Page(
            html: "<script>\(script)</script>",
            url: URL(string: "https://example.org/")!
        )
        page.gamepads = devices
        return page
    }

    private func evaluate(_ script: String, on page: Page) async throws -> String {
        while try await page.runDueTask(session: session) != nil {}
        _ = try await page.evaluateConsole(
            "document.title = \(script)",
            in: page.console,
            session: session
        )
        return page.title
    }

    @Test func aGamepadAppearsWithItsFirstButtonPress() async throws {
        let devices = GamepadDevices()
        let page = makePage(
            """
            const log = [];
            const before = navigator.getGamepads();
            log.push(Array.isArray(before) && before.length === 0);
            ongamepadconnected = event => log.push([event.type, event instanceof GamepadEvent, event.isTrusted,
              event.gamepad === navigator.getGamepads()[event.gamepad.index], event.gamepad.id]);
            addEventListener("gamepaddisconnected", ({ gamepad }) => log.push([gamepad.index, gamepad.connected]));
            const describe = pad => pad && [pad.id, pad.index, pad.connected, pad.mapping, pad.axes,
              pad.buttons.map(({ pressed, touched, value }) => [pressed, touched, value])];
            const list = () => JSON.stringify(navigator.getGamepads().map(describe));
            """,
            devices: devices
        )
        defer { page.close() }
        try await page.prepare(session: session)

        devices.update(reading(1, axes: [0.5, 0]))
        #expect(try await evaluate("list() + log", on: page) == "[]true")

        devices.update(reading(1, pressed: true, axes: [0.5, -1]))
        #expect(
            try await evaluate("list() + log.splice(0).slice(1)", on: page)
                == "[[\"Pad 1\",0,true,\"standard\",[0.5,-1],[[true,true,1],[false,true,0.25]]]]"
                + "gamepadconnected,true,true,true,Pad 1"
        )

        // Later controllers need no press of their own, and a gap keeps its index.
        devices.update(reading(2))
        #expect(try await evaluate("log.splice(0)", on: page).hasSuffix("Pad 2"))
        devices.disconnect(1)
        #expect(
            try await evaluate(
                "navigator.getGamepads().map(pad => pad && pad.index) + '|' + log.splice(0)",
                on: page
            )
                == ",1|0,false"
        )
        devices.update(reading(3))
        #expect(try await evaluate("navigator.getGamepads().map(pad => pad.id)", on: page) == "Pad 3,Pad 2")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func aGamepadKeepsItsObjectsWhileItsStateChanges() async throws {
        let devices = GamepadDevices()
        devices.update(reading(1, pressed: true))
        let page = makePage(
            """
            const pad = navigator.getGamepads()[0];
            const { axes, buttons, timestamp } = pad;
            const button = buttons[0];
            const frozen = Object.isFrozen(axes) && Object.isFrozen(buttons);
            const same = pad.axes === axes && pad.buttons === buttons;
            """,
            devices: devices
        )
        defer { page.close() }
        try await page.prepare(session: session)
        devices.update(reading(1, axes: [0, 1]))
        #expect(
            try await evaluate(
                """
                [frozen, same, navigator.getGamepads()[0] === pad, pad.buttons === buttons, button.pressed, button.value,
                  axes, pad.axes, pad.timestamp >= timestamp]
                """,
                on: page
            ) == "true,true,true,true,false,0,0,0,0,1,true"
        )
        #expect(page.diagnostics.isEmpty)
    }

    /// A hidden document reports disconnected controllers only.
    @Test func aHiddenDocumentReceivesNoInput() async throws {
        let devices = GamepadDevices()
        let page = makePage("navigator.getGamepads()", devices: devices)
        defer { page.close() }
        try await page.prepare(session: session)
        page.updateVisibility(hidden: true)
        devices.update(reading(1, pressed: true))
        #expect(try await evaluate("navigator.getGamepads().length", on: page) == "0")
        page.updateVisibility(hidden: false)
        #expect(try await evaluate("navigator.getGamepads().length", on: page) == "1")
    }

    @Test func aPermissionsPolicyCanRefuseGamepads() async throws {
        let url = URL(string: "https://example.org/")!
        let page = Page(
            html:
                "<script>try { navigator.getGamepads() } catch (error) { document.title = error.name }</script>",
            url: url
        )
        defer { page.close() }
        page.gamepads = GamepadDevices()
        try await page.prepare(
            response: Response(
                data: Data(),
                url: url,
                status: 200,
                mimeType: "text/html",
                headers: ["Permissions-Policy": ["gamepad=()"]]
            ),
            hintContainer: ClientHintPolicy(url: url, permissionsPolicy: []).container(allow: nil, src: url),
            session: session,
            viewport: nil,
            screen: nil,
            network: DocumentNetwork(navigation: nil),
            timeOrigin: .now
        )
        #expect(page.title == "SecurityError")
    }

    @Test func gamepadInterfacesValidateTheirArguments() async throws {
        let page = makePage(
            """
            const names = [() => new Gamepad(), () => new GamepadButton(), () => new GamepadEvent("a"),
              () => new GamepadEvent("a", {}), () => new GamepadEvent("a", { gamepad: {} })].map(action => {
                try { action(); return "none"; } catch (error) { return error.name; }
              });
            document.title = names;
            """,
            devices: GamepadDevices()
        )
        defer { page.close() }
        try await page.prepare(session: session)
        #expect(page.title == Array(repeating: "TypeError", count: 5).joined(separator: ","))
    }
}
