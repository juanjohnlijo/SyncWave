import CoreAudio
import Foundation
import SyncCore

/// One physical output device driven by its own HAL IOProc (real-time render in SyncCore).
final class OutputUnit {
    let uid: String
    private(set) var device: AudioDevice
    let core: OpaquePointer
    private var procID: AudioDeviceIOProcID?
    private(set) var running = false
    private(set) var lastError: String?
    private let engine: OpaquePointer
    /// (device rate, source rate) the resampling kernel was built for.
    private var kernelRates: (Double, Double)
    /// When the HAL stream last (re)started. Bluetooth latency can shift by a few ms on
    /// every restart, so a calibration older than this is less certain.
    private(set) var streamStartedAt: Date?

    /// Tone-control filter state for this speaker (shared parameters, own filter memory).
    private let tone: OpaquePointer?
    /// This speaker's own gains, added to the general ones inside `tone`.
    private let localTone: OpaquePointer?

    init(device: AudioDevice, engine: OpaquePointer, toneParams: OpaquePointer? = nil) throws {
        guard let o = sc_output_create(engine, device.nominalRate) else { throw CAError(status: -1, what: "allocate output") }
        tone = toneParams.flatMap { sc_tone_create($0, device.nominalRate) }
        localTone = tone != nil ? sc_tone_params_create() : nil
        if let tone, let localTone { sc_tone_set_local(tone, localTone) }
        if let tone { sc_output_set_tone(o, tone) } // before the stream starts
        self.uid = device.uid
        self.device = device
        self.core = o
        self.engine = engine
        self.kernelRates = (device.nominalRate, sc_engine_src_rate(engine))
    }

    deinit {
        stop()
        sc_output_destroy(core)
        if let tone { sc_tone_destroy(tone) }
        if let localTone { sc_tone_params_destroy(localTone) }
    }

    /// Any thread; glides in over ~30 ms.
    func setSpeakerTone(_ t: ToneSettings) {
        if let localTone { sc_tone_params_set(localTone, t.enabled, t.bassDB, t.midDB, t.trebleDB, false) }
    }

    var stats: SCOutputStats {
        var s = SCOutputStats()
        sc_output_get_stats(core, &s)
        return s
    }

    func start() throws {
        guard !running else { return }
        do {
            try ensureFloatFormat()
            var pid: AudioDeviceIOProcID?
            try check(AudioDeviceCreateIOProcID(device.objectID, sc_output_ioproc_ptr(), UnsafeMutableRawPointer(core), &pid),
                      "create IOProc for \(device.name)")
            procID = pid
            try check(AudioDeviceStart(device.objectID, pid), "start \(device.name)")
            running = true
            streamStartedAt = Date()
            lastError = nil
            logInfo("output", "Started \(device.name) @ \(Int(device.nominalRate)) Hz, \(device.outputChannels) ch, reported latency \(String(format: "%.1f", device.reportedLatencyMs)) ms, buffer \(device.bufferFrames) frames")
        } catch {
            lastError = "\(error)"
            logError("output", "Could not start \(device.name): \(error)")
            teardownProc()
            throw error
        }
    }

    func stop() {
        guard procID != nil else { return }
        if running { AudioDeviceStop(device.objectID, procID) }
        teardownProc()
        if running { logInfo("output", "Stopped \(device.name)") }
        running = false
    }

    private func teardownProc() {
        if let p = procID { AudioDeviceDestroyIOProcID(device.objectID, p) }
        procID = nil
    }

    /// Rebuild for a changed device (new object ID after reconnect, new sample rate, ...).
    func update(device new: AudioDevice) throws {
        let needsRestart = new.objectID != device.objectID || new.nominalRate != device.nominalRate
        let wasRunning = running
        if needsRestart { stop() }
        device = new
        if needsRestart {
            sc_output_configure(core, new.nominalRate)
            kernelRates = (new.nominalRate, sc_engine_src_rate(engine))
            if wasRunning { try start() }
        }
    }

    /// Source sample-rate changed: rebuild the resampling kernel (requires a stop).
    /// When neither rate changed, the stream keeps running: restarting it would only
    /// re-roll a Bluetooth speaker's latency and invalidate its calibration.
    /// `force` (Resync) restarts regardless.
    func reconfigure(force: Bool = false) throws {
        let src = sc_engine_src_rate(engine)
        if !force && kernelRates.0 == device.nominalRate && kernelRates.1 == src { return }
        let wasRunning = running
        stop()
        sc_output_configure(core, device.nominalRate)
        kernelRates = (device.nominalRate, src)
        if wasRunning { try start() }
    }

    /// The IOProc reads/writes the stream's *virtual* format; we render Float32.
    private func ensureFloatFormat() throws {
        let streams = CA.getArray(device.objectID, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, of: AudioStreamID.self)
        for s in streams {
            var fmt = CA.get(s, kAudioStreamPropertyVirtualFormat, default: AudioStreamBasicDescription())
            let isFloat32 = fmt.mFormatID == kAudioFormatLinearPCM && (fmt.mFormatFlags & kAudioFormatFlagIsFloat) != 0 && fmt.mBitsPerChannel == 32
            if isFloat32 { continue }
            logWarn("output", "\(device.name) stream uses \(fmt.mBitsPerChannel)-bit \(fourCC(fmt.mFormatID)); switching to Float32")
            let ch = fmt.mChannelsPerFrame
            fmt.mFormatID = kAudioFormatLinearPCM
            fmt.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
            fmt.mBitsPerChannel = 32
            fmt.mBytesPerFrame = 4 * ch
            fmt.mFramesPerPacket = 1
            fmt.mBytesPerPacket = 4 * ch
            try CA.set(s, kAudioStreamPropertyVirtualFormat, kAudioObjectPropertyScopeGlobal, fmt)
        }
    }
}
