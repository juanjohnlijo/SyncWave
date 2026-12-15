import CoreAudio
import Foundation

public enum Transport: String, Codable, Sendable {
    case builtIn, usb, bluetooth, bluetoothLE, hdmi, displayPort, airPlay, thunderbolt, pci, fireWire, aggregate, virtual, unknown

    init(code: UInt32) {
        switch code {
        case kAudioDeviceTransportTypeBuiltIn: self = .builtIn
        case kAudioDeviceTransportTypeUSB: self = .usb
        case kAudioDeviceTransportTypeBluetooth: self = .bluetooth
        case kAudioDeviceTransportTypeBluetoothLE: self = .bluetoothLE
        case kAudioDeviceTransportTypeHDMI: self = .hdmi
        case kAudioDeviceTransportTypeDisplayPort: self = .displayPort
        case kAudioDeviceTransportTypeAirPlay: self = .airPlay
        case kAudioDeviceTransportTypeThunderbolt: self = .thunderbolt
        case kAudioDeviceTransportTypePCI: self = .pci
        case kAudioDeviceTransportTypeFireWire: self = .fireWire
        case kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeAutoAggregate: self = .aggregate
        case kAudioDeviceTransportTypeVirtual: self = .virtual
        default: self = .unknown
        }
    }

    public var isWireless: Bool { self == .bluetooth || self == .bluetoothLE || self == .airPlay }
    public var isBluetooth: Bool { self == .bluetooth || self == .bluetoothLE }

    public var label: String {
        switch self {
        case .builtIn: "Built-in"
        case .usb: "USB"
        case .bluetooth: "Bluetooth"
        case .bluetoothLE: "Bluetooth LE"
        case .hdmi: "HDMI"
        case .displayPort: "DisplayPort"
        case .airPlay: "AirPlay"
        case .thunderbolt: "Thunderbolt"
        case .pci: "PCI"
        case .fireWire: "FireWire"
        case .aggregate: "Aggregate"
        case .virtual: "Virtual"
        case .unknown: "Other"
        }
    }

    /// Wired = shares (or is slaved to) a wired clock path whose latency CoreAudio reports accurately.
    public var connectionLabel: String { isWireless ? "Wireless" : "Wired" }
}

/// A snapshot of one output-capable audio device.
public struct AudioDevice: Identifiable, Hashable, Sendable {
    public var id: String { uid }
    public let objectID: AudioObjectID
    public let uid: String
    public let name: String
    public let manufacturer: String
    public let transport: Transport
    public let outputChannels: Int
    public let inputChannels: Int
    public let nominalRate: Double
    public let availableRates: [ClosedRange<Double>]
    /// Device + stream latency (frames), output scope, as reported by the driver.
    public let latencyFrames: UInt32
    public let safetyOffsetFrames: UInt32
    public let bufferFrames: UInt32
    public let isAlive: Bool
    public let isDefaultOutput: Bool
    /// Devices with the same non-zero clock domain run from the same hardware clock.
    public let clockDomain: UInt32

    public var reportedLatencyMs: Double { nominalRate > 0 ? Double(latencyFrames) / nominalRate * 1000 : 0 }
    /// How far ahead of "now" the HAL asks us for audio (buffer + safety offset).
    public var ioAheadMs: Double { nominalRate > 0 ? Double(bufferFrames + safetyOffsetFrames) / nominalRate * 1000 : 0 }
    /// A Bluetooth headset in hands-free (HFP) mode runs at 8–24 kHz with much worse quality.
    public func supports(rate: Double) -> Bool { availableRates.contains { $0.contains(rate) } }
    public var isHandsFreeProfile: Bool { transport.isBluetooth && nominalRate > 0 && nominalRate <= 24000 }

    static func read(_ id: AudioObjectID, defaultOutput: AudioObjectID) -> AudioDevice? {
        let outCh = CA.channelCount(id, scope: kAudioObjectPropertyScopeOutput)
        guard outCh > 0, let uid = CA.getString(id, kAudioDevicePropertyDeviceUID) else { return nil }
        let out = kAudioObjectPropertyScopeOutput
        let rate = CA.get(id, kAudioDevicePropertyNominalSampleRate, default: Float64(0))
        let ranges = CA.getArray(id, kAudioDevicePropertyAvailableNominalSampleRates, of: AudioValueRange.self)
        let devLat = CA.get(id, kAudioDevicePropertyLatency, out, default: UInt32(0))
        let streams = CA.getArray(id, kAudioDevicePropertyStreams, out, of: AudioStreamID.self)
        let streamLat = streams.first.map { CA.get($0, kAudioStreamPropertyLatency, default: UInt32(0)) } ?? 0
        return AudioDevice(
            objectID: id,
            uid: uid,
            name: CA.getString(id, kAudioObjectPropertyName) ?? "Unknown device",
            manufacturer: CA.getString(id, kAudioObjectPropertyManufacturer) ?? "",
            transport: Transport(code: CA.get(id, kAudioDevicePropertyTransportType, default: UInt32(0))),
            outputChannels: outCh,
            inputChannels: CA.channelCount(id, scope: kAudioObjectPropertyScopeInput),
            nominalRate: rate,
            availableRates: ranges.map { min($0.mMinimum, $0.mMaximum)...max($0.mMinimum, $0.mMaximum) },
            latencyFrames: devLat + streamLat,
            safetyOffsetFrames: CA.get(id, kAudioDevicePropertySafetyOffset, out, default: UInt32(0)),
            bufferFrames: CA.get(id, kAudioDevicePropertyBufferFrameSize, out, default: UInt32(512)),
            isAlive: CA.get(id, kAudioDevicePropertyDeviceIsAlive, default: UInt32(1)) != 0,
            isDefaultOutput: id == defaultOutput,
            clockDomain: CA.get(id, kAudioDevicePropertyClockDomain, default: UInt32(0))
        )
    }
}

/// An input device usable for acoustic calibration.
public struct InputDevice: Hashable, Sendable {
    public let objectID: AudioObjectID
    public let uid: String
    public let name: String
    public let transport: Transport
    public let nominalRate: Double
    public let latencyFrames: UInt32
}

public enum DeviceEnumerator {
    /// All devices with output channels, excluding our own private devices and
    /// aggregates (a Multi-Output aggregate would double-play through its members).
    public static func outputDevices() -> [AudioDevice] {
        let def = CA.get(CA.system, kAudioHardwarePropertyDefaultOutputDevice, default: AudioObjectID(0))
        return CA.getArray(CA.system, kAudioHardwarePropertyDevices, of: AudioObjectID.self)
            .compactMap { AudioDevice.read($0, defaultOutput: def) }
            .filter { $0.transport != .aggregate && !$0.uid.hasPrefix("app.unison") }
    }

    public static func aggregateDevices() -> [String] {
        CA.getArray(CA.system, kAudioHardwarePropertyDevices, of: AudioObjectID.self)
            .filter { Transport(code: CA.get($0, kAudioDevicePropertyTransportType, default: UInt32(0))) == .aggregate }
            .compactMap { CA.getString($0, kAudioObjectPropertyName) }
            .filter { !$0.hasPrefix("Unison") && !$0.hasPrefix("SyncWave") }
    }

    public static func inputDevices() -> [InputDevice] {
        CA.getArray(CA.system, kAudioHardwarePropertyDevices, of: AudioObjectID.self).compactMap { id in
            guard CA.channelCount(id, scope: kAudioObjectPropertyScopeInput) > 0,
                  let uid = CA.getString(id, kAudioDevicePropertyDeviceUID) else { return nil }
            let inS = kAudioObjectPropertyScopeInput
            let streams = CA.getArray(id, kAudioDevicePropertyStreams, inS, of: AudioStreamID.self)
            let sl = streams.first.map { CA.get($0, kAudioStreamPropertyLatency, default: UInt32(0)) } ?? 0
            return InputDevice(objectID: id, uid: uid, name: CA.getString(id, kAudioObjectPropertyName) ?? "?",
                               transport: Transport(code: CA.get(id, kAudioDevicePropertyTransportType, default: UInt32(0))),
                               nominalRate: CA.get(id, kAudioDevicePropertyNominalSampleRate, default: Float64(0)),
                               latencyFrames: CA.get(id, kAudioDevicePropertyLatency, inS, default: UInt32(0)) + sl)
        }
    }

    /// The best microphone for calibration. Never a Bluetooth mic: opening one forces
    /// the headset into hands-free mode, which changes its output latency and quality.
    public static func calibrationMicrophone() -> InputDevice? {
        let inputs = inputDevices().filter { !$0.transport.isBluetooth && $0.transport != .aggregate && $0.transport != .virtual }
        // Prefer the Mac's own microphone over a headset mic on the headphone jack
        // (which also reports as built-in but sits next to one speaker).
        let builtIn = inputs.filter { $0.transport == .builtIn }
        return builtIn.first { !$0.name.localizedCaseInsensitiveContains("external") }
            ?? builtIn.first ?? inputs.first { $0.transport == .usb } ?? inputs.first
    }
}

/// Watches the HAL for device arrivals/removals and property changes.
public final class DeviceMonitor {
    private var watched: [AudioObjectID] = []
    private let queue = DispatchQueue.main
    private let onChange: () -> Void
    private var systemBlock: AudioObjectPropertyListenerBlock?
    private var deviceBlock: AudioObjectPropertyListenerBlock?
    private var pending = false

    static let deviceSelectors: [AudioObjectPropertySelector] = [
        kAudioDevicePropertyDeviceIsAlive, kAudioDevicePropertyNominalSampleRate, kAudioDevicePropertyLatency,
        kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyBufferFrameSize, kAudioDevicePropertySafetyOffset,
    ]

    public init(onChange: @escaping () -> Void) {
        self.onChange = onChange
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.coalesce() }
        systemBlock = block
        deviceBlock = block
        for sel in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultInputDevice] {
            var a = CA.addr(sel)
            AudioObjectAddPropertyListenerBlock(CA.system, &a, queue, block)
        }
        rewatch()
    }

    /// Several notifications usually arrive together (e.g. a Bluetooth connect);
    /// handle them once after they settle.
    private func coalesce() {
        guard !pending else { return }
        pending = true
        queue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { return }
            self.pending = false
            self.rewatch()
            self.onChange()
        }
    }

    private func rewatch() {
        guard let block = deviceBlock else { return }
        for id in watched {
            for sel in Self.deviceSelectors {
                var a = CA.addr(sel, sel == kAudioDevicePropertyLatency || sel == kAudioDevicePropertyStreamConfiguration ? kAudioObjectPropertyScopeOutput : kAudioObjectPropertyScopeGlobal)
                AudioObjectRemovePropertyListenerBlock(id, &a, queue, block)
            }
        }
        watched = CA.getArray(CA.system, kAudioHardwarePropertyDevices, of: AudioObjectID.self)
        for id in watched {
            for sel in Self.deviceSelectors {
                var a = CA.addr(sel, sel == kAudioDevicePropertyLatency || sel == kAudioDevicePropertyStreamConfiguration ? kAudioObjectPropertyScopeOutput : kAudioObjectPropertyScopeGlobal)
                AudioObjectAddPropertyListenerBlock(id, &a, queue, block)
            }
        }
    }
}
