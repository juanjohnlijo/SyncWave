import CoreAudio
import Foundation
import SyncCore

/// Where live (system) audio comes from.
protocol LiveSource: AnyObject {
    var sampleRate: Double { get }
    var channels: Int { get }
    var bufferFrames: UInt32 { get }
    var label: String { get }
    func prepare() throws
    func start(engine: OpaquePointer) throws
    func stop()
}

@available(macOS 14.2, *)
extension SystemAudioTap: LiveSource {
    var label: String { "system audio tap" }
}

/// The "SyncWave" virtual audio device installed by Driver/ (scripts/install-driver.sh).
/// Apps play into its output; it loops the audio, unmodified, to its input, which this
/// source reads.
public enum SyncWaveDevice {
    public static let uid = "app.unison.SyncWaveDevice"

    public static var objectID: AudioObjectID? {
        CA.getArray(CA.system, kAudioHardwarePropertyDevices, of: AudioObjectID.self)
            .first { CA.getString($0, kAudioDevicePropertyDeviceUID) == uid }
    }
    public static var isInstalled: Bool { objectID != nil }
    public static var isDefaultOutput: Bool {
        guard let id = objectID else { return false }
        return CA.get(CA.system, kAudioHardwarePropertyDefaultOutputDevice, default: AudioObjectID(0)) == id
    }
}

final class SyncWaveDeviceSource: LiveSource {
    private var deviceID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private(set) var sampleRate: Double = 0
    private(set) var channels: Int = 2
    private(set) var bufferFrames: UInt32 = 512
    var label: String { "SyncWave device" }

    func prepare() throws {
        guard let id = SyncWaveDevice.objectID else { throw CAError(status: -1, what: "find the SyncWave device (is the driver installed?)") }
        deviceID = id
        sampleRate = CA.get(id, kAudioDevicePropertyNominalSampleRate, default: Float64(48000))
        channels = max(1, min(CA.channelCount(id, scope: kAudioObjectPropertyScopeInput), 8))
        bufferFrames = CA.get(id, kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeInput, default: UInt32(512))
        logInfo("tap", "SyncWave device ready: \(Int(sampleRate)) Hz, \(channels) ch, buffer \(bufferFrames)")
    }

    func start(engine: OpaquePointer) throws {
        var pid: AudioDeviceIOProcID?
        try check(AudioDeviceCreateIOProcID(deviceID, sc_tap_ioproc_ptr(), UnsafeMutableRawPointer(engine), &pid), "create SyncWave device IOProc")
        procID = pid
        try check(AudioDeviceStart(deviceID, pid), "start SyncWave device capture")
    }

    func stop() {
        if let p = procID {
            AudioDeviceStop(deviceID, p)
            AudioDeviceDestroyIOProcID(deviceID, p)
        }
        procID = nil
    }
}
