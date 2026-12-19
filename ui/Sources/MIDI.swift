import CoreMIDI
import Foundation

/// A MIDI device as shown in the "Notes from" menu.
struct MIDIPortInfo: Identifiable, Hashable {
    let id: MIDIUniqueID
    let name: String
}

/// One channel message (note on, note off, pedal, pitch bend…) with the host
/// time it happened at. A host time of 0 means "now" when sending.
struct RawMIDIEvent: Sendable {
    let host: UInt64
    let status: UInt8
    let data1: UInt8
    let data2: UInt8
}

/// Talks to CoreMIDI: listens to one source for the notes being played, and
/// sends notes back to that device so the synth can play an edited part.
final class MIDIIO {
    private var client = MIDIClientRef()
    private var inPort = MIDIPortRef()
    private var outPort = MIDIPortRef()
    private var connected = MIDIEndpointRef()

    /// Incoming messages. Called on the main queue, in the order they arrived.
    var onEvents: (([RawMIDIEvent]) -> Void)?
    /// A device was plugged in or removed. Called on the main queue.
    var onSetupChange: (() -> Void)?

    init() {
        MIDIClientCreateWithBlock("FM Recorder" as CFString, &client) { [weak self] _ in
            DispatchQueue.main.async { self?.onSetupChange?() }
        }
        MIDIInputPortCreateWithProtocol(client, "Notes in" as CFString, ._1_0, &inPort) { [weak self] list, _ in
            let now = mach_absolute_time()
            var events: [RawMIDIEvent] = []
            for packet in list.unsafeSequence() {
                let stamp = packet.pointee.timeStamp == 0 ? now : packet.pointee.timeStamp
                var skip = 0
                for word in packet.words() {
                    if skip > 0 {
                        skip -= 1
                        continue
                    }
                    // The top four bits say what kind of message this word starts.
                    switch word >> 28 {
                    case 0x2:  // a MIDI 1.0 channel message: status, data, data
                        events.append(RawMIDIEvent(
                            host: stamp,
                            status: UInt8((word >> 16) & 0xFF),
                            data1: UInt8((word >> 8) & 0x7F),
                            data2: UInt8(word & 0x7F)))
                    case 0x3, 0x4: skip = 1  // two-word messages we don't use
                    case 0x5: skip = 3       // four-word messages we don't use
                    default: break
                    }
                }
            }
            if !events.isEmpty {
                DispatchQueue.main.async { self?.onEvents?(events) }
            }
        }
        MIDIOutputPortCreate(client, "Notes out" as CFString, &outPort)
    }

    // MARK: Devices

    func sources() -> [MIDIPortInfo] {
        (0..<MIDIGetNumberOfSources()).map { Self.info(MIDIGetSource($0)) }
    }

    /// Listens to this source only. Pass nil to stop listening.
    func connect(_ id: MIDIUniqueID?) {
        if connected != 0 {
            MIDIPortDisconnectSource(inPort, connected)
            connected = 0
        }
        guard let id, let source = Self.source(with: id) else { return }
        if MIDIPortConnectSource(inPort, source, nil) == noErr { connected = source }
    }

    /// The input of the same device a source belongs to, so notes can be sent
    /// back to the synth they came from.
    func destination(matching id: MIDIUniqueID?) -> MIDIEndpointRef? {
        guard let id, let source = Self.source(with: id) else { return nil }
        let destinations = (0..<MIDIGetNumberOfDestinations()).map { MIDIGetDestination($0) }

        if let device = Self.device(of: source),
           let match = destinations.first(where: { Self.device(of: $0) == device }) {
            return match
        }
        let name = Self.info(source).name
        return destinations.first { Self.info($0).name == name }
    }

    private static func source(with id: MIDIUniqueID) -> MIDIEndpointRef? {
        (0..<MIDIGetNumberOfSources()).map { MIDIGetSource($0) }.first { info($0).id == id }
    }

    private static func device(of endpoint: MIDIEndpointRef) -> MIDIDeviceRef? {
        var entity = MIDIEntityRef()
        guard MIDIEndpointGetEntity(endpoint, &entity) == noErr else { return nil }
        var device = MIDIDeviceRef()
        guard MIDIEntityGetDevice(entity, &device) == noErr else { return nil }
        return device
    }

    private static func info(_ endpoint: MIDIEndpointRef) -> MIDIPortInfo {
        var id: MIDIUniqueID = 0
        MIDIObjectGetIntegerProperty(endpoint, kMIDIPropertyUniqueID, &id)
        var name: Unmanaged<CFString>?
        MIDIObjectGetStringProperty(endpoint, kMIDIPropertyDisplayName, &name)
        return MIDIPortInfo(id: id, name: (name?.takeRetainedValue() as String?) ?? "MIDI device")
    }

    // MARK: Sending

    /// Sends messages to a device. Ones with a host time in the future are
    /// held by CoreMIDI and delivered then.
    func send(_ events: [RawMIDIEvent], to destination: MIDIEndpointRef) {
        for event in events {
            var list = MIDIEventList()
            let packet = MIDIEventListInit(&list, ._1_0)
            var word = 0x2000_0000 | UInt32(event.status) << 16 | UInt32(event.data1) << 8 | UInt32(event.data2)
            _ = MIDIEventListAdd(&list, MemoryLayout<MIDIEventList>.size, packet, event.host, 1, &word)
            MIDISendEventList(outPort, destination, &list)
        }
    }

    /// Releases the given notes once everything already queued (up to
    /// `lastQueued`) has gone out.
    ///
    /// This deliberately doesn't use MIDIFlushOutput to cancel queued
    /// messages: on a virtual device that call delivers a System Reset, and a
    /// synth that received one could drop back to its power-on state.
    func silence(_ destination: MIDIEndpointRef, sounding: Set<UInt16>, after lastQueued: UInt64) {
        guard !sounding.isEmpty else { return }
        let when = max(mach_absolute_time(), lastQueued) + 1
        var events = sounding.map { key in
            RawMIDIEvent(host: when, status: 0x80 | UInt8(key >> 8), data1: UInt8(key & 0x7F), data2: 0)
        }
        // "All notes off" on every channel that was used, as a backstop.
        for channel in Set(sounding.map { UInt8($0 >> 8) }) {
            events.append(RawMIDIEvent(host: when, status: 0xB0 | channel, data1: 123, data2: 0))
        }
        send(events, to: destination)
    }
}
