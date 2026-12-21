import AppKit
import CoreAudio
import Foundation
import Web

/// Per-tab audio-output consent. Core Audio UIDs never enter the web realm:
/// each origin receives a fresh opaque identifier for the output it selected.
final class BrowserAudioOutput: @unchecked Sendable {
    private let lock = NSLock()
    private weak var tab: BrowserTab?
    private var granted: [String: [String: ScriptAudioOutputDevice]] = [:]
    private var generation = 0

    @MainActor init(tab: BrowserTab) { self.tab = tab }

    func audioOutputs(for origin: String) -> [ScriptAudioOutputDevice] {
        let permitted = lock.withLock { Array((granted[origin] ?? [:]).values) }
        guard !permitted.isEmpty else { return [] }
        let connected = Set(Self.outputDevices().map(\.uid))
        return permitted.filter { connected.contains($0.routingID) }
    }

    func requestAudioOutput(
        for origin: String,
        requestedDeviceID: String?,
        completion: @escaping @Sendable (Result<ScriptAudioOutputDevice, any Error>) -> Void
    ) {
        let generation = lock.withLock { self.generation }
        Task { @MainActor [weak self] in
            guard let self, self.isCurrent(generation), let window = (tab?.host as? BrowserWindow)?.window
            else {
                completion(.failure(ScriptAudioOutputError.notAllowed))
                return
            }
            let choices = Self.outputDevices()
            guard !choices.isEmpty else {
                completion(.failure(ScriptAudioOutputError.notFound))
                return
            }

            let popup = NSPopUpButton(frame: .zero, pullsDown: false)
            for choice in choices { popup.addItem(withTitle: choice.name) }
            if let requestedDeviceID,
                let known = lock.withLock({ granted[origin]?[requestedDeviceID] }),
                let index = choices.firstIndex(where: { $0.uid == known.routingID })
            {
                popup.selectItem(at: index)
            }
            let alert = NSAlert()
            alert.messageText = "Choose audio output for \(origin)"
            alert.informativeText = "This tab can play sound through the selected output device."
            alert.accessoryView = popup
            alert.addButton(withTitle: "Use Output")
            alert.addButton(withTitle: "Cancel")
            alert.beginSheetModal(for: window) { [weak self] response in
                guard let self, response == .alertFirstButtonReturn,
                    self.isCurrent(generation),
                    choices.indices.contains(popup.indexOfSelectedItem)
                else {
                    completion(.failure(ScriptAudioOutputError.aborted))
                    return
                }
                let selected = choices[popup.indexOfSelectedItem]
                guard let device = self.grant(selected, origin: origin, generation: generation) else {
                    completion(.failure(ScriptAudioOutputError.aborted))
                    return
                }
                completion(.success(device))
            }
        }
    }

    func routeAudioOutput(deviceID: String, origin: String) throws -> String {
        if deviceID.isEmpty { return "" }
        guard let route = lock.withLock({ granted[origin]?[deviceID]?.routingID }) else {
            throw ScriptAudioOutputError.notFound
        }
        guard Self.outputDevices().contains(where: { $0.uid == route }) else {
            throw ScriptAudioOutputError.notFound
        }
        return route
    }

    func revokeAll() {
        lock.withLock {
            generation &+= 1
            granted.removeAll()
        }
    }

    private func isCurrent(_ generation: Int) -> Bool {
        lock.withLock { self.generation == generation }
    }

    private func grant(_ choice: Device, origin: String, generation: Int) -> ScriptAudioOutputDevice? {
        lock.withLock {
            guard self.generation == generation else { return nil }
            if let existing = granted[origin]?.values.first(where: { $0.routingID == choice.uid }) {
                return existing
            }
            let value = ScriptAudioOutputDevice(
                deviceID: UUID().uuidString.lowercased(),
                groupID: UUID().uuidString.lowercased(),
                label: choice.name,
                routingID: choice.uid
            )
            granted[origin, default: [:]][value.deviceID] = value
            return value
        }
    }

    private struct Device {
        let uid: String
        let name: String
    }

    private static func outputDevices() -> [Device] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard
            AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size)
                == noErr
        else { return [] }
        var ids = Array(repeating: AudioDeviceID(), count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                0,
                nil,
                &size,
                &ids
            ) == noErr
        else { return [] }
        return ids.compactMap(device)
    }

    private static func device(_ id: AudioDeviceID) -> Device? {
        var streamAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var streamSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &streamAddress, 0, nil, &streamSize) == noErr,
            streamSize > 0,
            let uid = stringProperty(kAudioDevicePropertyDeviceUID, of: id),
            let name = stringProperty(kAudioObjectPropertyName, of: id)
        else { return nil }
        return Device(uid: uid, name: name)
    }

    private static func stringProperty(_ selector: AudioObjectPropertySelector, of id: AudioDeviceID)
        -> String?
    {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<CFString?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr,
            let value
        else { return nil }
        return value.takeRetainedValue() as String
    }
}
