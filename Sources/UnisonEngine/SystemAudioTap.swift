import CoreAudio
import Foundation
import SyncCore

/// Captures everything the Mac is playing (except Unison itself) with a Core Audio
/// process tap (macOS 14.2+), and mutes the original output so the system's own
/// playback does not double up with ours. Requires the "System Audio Recording" permission.
@available(macOS 14.2, *)
final class SystemAudioTap {
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private(set) var sampleRate: Double = 0
    private(set) var channels: Int = 2
    private(set) var bufferFrames: UInt32 = 512

    /// Creates the tap and reads its format. Call `start` after the engine is reset to that rate.
    func prepare() throws {
        let me = try Self.ownProcessObject()
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [me])
        desc.uuid = UUID()
        desc.name = "SyncWave System Audio"
        desc.isPrivate = true
        desc.muteBehavior = .mutedWhenTapped
        var tap = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateProcessTap(desc, &tap), "create system audio tap (check System Audio Recording permission)")
        tapID = tap
        let fmt = try CA.getThrowing(tap, kAudioTapPropertyFormat, initial: AudioStreamBasicDescription())
        sampleRate = fmt.mSampleRate
        channels = max(1, min(Int(fmt.mChannelsPerFrame), 8))

        let defaultOut = CA.get(CA.system, kAudioHardwarePropertyDefaultSystemOutputDevice, default: AudioObjectID(0))
        guard let outUID = CA.getString(defaultOut, kAudioDevicePropertyDeviceUID) else {
            throw CAError(status: -1, what: "find default output for the tap clock")
        }
        let aggUID = "app.unison.tap.\(UUID().uuidString)"
        let dict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "SyncWave Tap",
            kAudioAggregateDeviceUIDKey: aggUID,
            kAudioAggregateDeviceMainSubDeviceKey: outUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: desc.uuid.uuidString]],
        ]
        var agg = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateAggregateDevice(dict as CFDictionary, &agg), "create tap aggregate device")
        aggregateID = agg
        bufferFrames = CA.get(agg, kAudioDevicePropertyBufferFrameSize, default: UInt32(512))
        // The aggregate runs on its main sub-device's clock, and the (drift-compensated)
        // tap is delivered at the aggregate's rate, not at the tap format's rate.
        let aggRate: Float64 = CA.get(agg, kAudioDevicePropertyNominalSampleRate, default: Float64(0))
        if aggRate > 0 && abs(aggRate - sampleRate) > 0.5 {
            logInfo("tap", "System mix is \(Int(sampleRate)) Hz; macOS delivers it at the output device's \(Int(aggRate)) Hz")
            sampleRate = aggRate
        }
        logInfo("tap", "System audio tap ready: \(Int(sampleRate)) Hz, \(fmt.mChannelsPerFrame) ch, buffer \(bufferFrames)")
    }

    func start(engine: OpaquePointer) throws {
        var pid: AudioDeviceIOProcID?
        try check(AudioDeviceCreateIOProcID(aggregateID, sc_tap_ioproc_ptr(), UnsafeMutableRawPointer(engine), &pid), "create tap IOProc")
        procID = pid
        try check(AudioDeviceStart(aggregateID, pid), "start system audio capture")
    }

    func stop() {
        if aggregateID != kAudioObjectUnknown {
            if let p = procID {
                AudioDeviceStop(aggregateID, p)
                AudioDeviceDestroyIOProcID(aggregateID, p)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        procID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    deinit { stop() }

    static func ownProcessObject() throws -> AudioObjectID {
        var pid = getpid()
        var a = CA.addr(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var obj = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        try check(AudioObjectGetPropertyData(CA.system, &a, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &obj), "find own audio process")
        return obj
    }
}
