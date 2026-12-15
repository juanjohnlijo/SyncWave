import CoreAudio
import Foundation
import SyncCore

func fmtRate(_ r: Double) -> String { r.truncatingRemainder(dividingBy: 1000) == 0 ? "\(Int(r / 1000)) kHz" : String(format: "%.1f kHz", r / 1000) }

public enum PlaybackState: String, Sendable { case stopped, playing, paused }
public enum SourceMode: String, Sendable { case file, system }

/// Live state of one speaker for the UI.
public struct SpeakerStatus: Identifiable, Sendable {
    public var id: String { uid }
    public let uid: String
    public let name: String
    public let transport: Transport
    public let device: AudioDevice?      // nil when not currently connected
    public let settings: DeviceSettings
    public let running: Bool
    public let stats: SCOutputStats?
    public let compensationMs: Double
    public let accuracy: AccuracyEstimate
    public let error: String?
    public let signal: SignalPath
    public var connected: Bool { device?.isAlive ?? false }
}

/// A clip handed to the real-time thread; freed only after it has certainly played.
final class ClipBuffer {
    let ptr: UnsafeMutableBufferPointer<Float>
    let expires: Date
    init(_ samples: [Float], seconds: Double) {
        ptr = .allocate(capacity: max(1, samples.count))
        _ = ptr.initialize(from: samples)
        expires = Date().addingTimeInterval(seconds + 5)
    }
    deinit { ptr.deallocate() }
}

/// The synchronization engine controller. Owns the shared timeline (SyncCore), one
/// OutputUnit per enabled speaker, and the active source (file decoder or system tap).
/// Main-thread API. Audio never passes through Swift on the real-time threads.
public final class SyncEngine {
    public let settings: SettingsStore
    let core: OpaquePointer
    public private(set) var devices: [AudioDevice] = []
    private var outputs: [String: OutputUnit] = [:]
    private var monitor: DeviceMonitor?
    private var decoder: FileDecoder?
    public private(set) var fileInfo: FileInfo?
    private var tapBox: AnyObject?
    /// True while relaying audio that apps play to the SyncWave device.
    public private(set) var liveViaDevice = false
    private var syncWaveWasDefault = false
    public private(set) var state: PlaybackState = .stopped
    public private(set) var mode: SourceMode = .file
    public private(set) var liveDelayMs: Double = 0
    private var liveExtraMs: Double = 0
    private var liveUnderrunBaseline: [String: UInt32] = [:]
    private var liveStarted = Date.distantPast
    private var clips: [ClipBuffer] = []
    private var stalled: Set<String> = []
    public var isCalibrating = false {
        didSet {
            // Calibration pauses playback; resume the relay if SyncWave is still the output.
            guard oldValue, !isCalibrating, initialized, followsSyncWaveDevice, SyncWaveDevice.isDefaultOutput, state != .playing else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self, !self.isCalibrating, self.state != .playing, SyncWaveDevice.isDefaultOutput else { return }
                logInfo("tap", "Calibration finished: resuming the SyncWave relay")
                if self.mode != .system { self.setMode(.system) }
                self.startSystemAudio()
            }
        }
    }
    public private(set) var lastError: String?

    public var onDevicesChanged: (() -> Void)?
    public var onStateChanged: (() -> Void)?

    /// Bass/mid/treble parameters read by every speaker's tone stage (same for all).
    private let toneParams: OpaquePointer = sc_tone_params_create()!

    public init(settings: SettingsStore = SettingsStore(), followSyncWaveDevice: Bool = true) {
        self.settings = settings
        let t = settings.global.tone
        sc_tone_params_set(toneParams, t.enabled, t.bassDB, t.midDB, t.trebleDB, t.preventClipping)
        self.followsSyncWaveDevice = followSyncWaveDevice
        guard let c = sc_engine_create(1 << 20) else { fatalError("Could not allocate audio engine") }
        core = c
        sc_engine_reset(core, 48000, 0, 2)
        refreshDevices()
        restoreDeviceRates() // after a crash: undo rate changes still recorded from last run
        monitor = DeviceMonitor { [weak self] in self?.refreshDevices() }
        if let p = settings.global.lastFilePath, FileManager.default.fileExists(atPath: p) {
            try? load(url: URL(fileURLWithPath: p))
        }
        initialized = true
        if followsSyncWaveDevice { followSyncWaveDefault() } // SyncWave already picked as the output
    }

    private var initialized = false
    /// The app follows the SyncWave device; the CLI opts out so it can be scripted.
    public var followsSyncWaveDevice: Bool

    deinit {
        stop()
        outputs.removeAll()       // streams stopped and tone stages freed first
        sc_engine_destroy(core)
        sc_tone_params_destroy(toneParams)
    }

    // MARK: Devices

    public func refreshDevices() {
        let list = DeviceEnumerator.outputDevices()
        let previous = Set(devices.map(\.uid))
        devices = list
        let present = Dictionary(uniqueKeysWithValues: list.map { ($0.uid, $0) })

        for d in list where !previous.contains(d.uid) {
            logInfo("devices", "Detected \(d.name) [\(d.transport.label)] \(Int(d.nominalRate)) Hz, reported latency \(String(format: "%.1f", d.reportedLatencyMs)) ms")
            let s = settings.device(d.uid)
            if s.lastKnownName != d.name || s.lastKnownTransport != d.transport {
                settings.update(d.uid) { $0.lastKnownName = d.name; $0.lastKnownTransport = d.transport }
            }
            if d.isHandsFreeProfile {
                logWarn("devices", "\(d.name) is in Bluetooth hands-free mode (\(Int(d.nominalRate)) Hz): audio quality is reduced. Something is using its microphone.")
            }
        }
        for uid in previous where present[uid] == nil {
            logWarn("devices", "\(settings.device(uid).lastKnownName ?? uid) disconnected")
        }
        // Tear down outputs whose device vanished or died.
        for (uid, out) in outputs where present[uid] == nil || present[uid]?.isAlive == false {
            out.stop()
            outputs[uid] = nil
        }
        // Start/update outputs for enabled, present devices.
        for d in list where d.isAlive && settings.device(d.uid).enabled {
            if let out = outputs[d.uid] {
                if out.device.latencyFrames != d.latencyFrames {
                    logInfo("devices", "\(d.name) latency changed: \(String(format: "%.1f → %.1f", out.device.reportedLatencyMs, d.reportedLatencyMs)) ms")
                }
                do { try out.update(device: d) } catch { lastError = "\(error)" }
            } else {
                startOutput(d)
            }
        }
        applyAllParameters()
        updateClockMaster()
        followSyncWaveDefault()
        onDevicesChanged?()
    }

    /// Picking SyncWave in Sound settings starts relaying right away; picking another
    /// output stops it (that audio no longer reaches SyncWave).
    private func followSyncWaveDefault() {
        let now = SyncWaveDevice.isDefaultOutput
        defer { if initialized { syncWaveWasDefault = now } }
        guard initialized, followsSyncWaveDevice, now != syncWaveWasDefault, !isCalibrating else { return }
        if now {
            logInfo("tap", "SyncWave selected as the Mac's sound output: relaying to your speakers")
            if state == .playing { stop() }
            if mode != .system { setMode(.system) }
            startSystemAudio()
        } else if liveViaDevice {
            logInfo("tap", "Sound output moved away from SyncWave: relay stopped")
            stop()
        }
    }

    private func startOutput(_ d: AudioDevice) {
        do {
            let out = try OutputUnit(device: d, engine: core, toneParams: toneParams)
            outputs[d.uid] = out
            applyParameters(uid: d.uid)
            try out.start()
            if previouslySeen(d.uid) { logInfo("devices", "\(d.name) connected and joined playback") }
        } catch {
            lastError = "\(d.name): \(error)"
        }
    }

    private var seenOnce: Set<String> = []
    private func previouslySeen(_ uid: String) -> Bool { !seenOnce.insert(uid).inserted }

    /// Known speakers: connected ones plus enabled ones that are currently missing.
    public var speakerStatuses: [SpeakerStatus] {
        var result: [SpeakerStatus] = devices.map { status(device: $0, uid: $0.uid) }
        let present = Set(devices.map(\.uid))
        for (uid, s) in settings.devices where s.enabled && !present.contains(uid) {
            result.append(status(device: nil, uid: uid))
        }
        return result
    }

    private func status(device: AudioDevice?, uid: String) -> SpeakerStatus {
        let s = settings.device(uid)
        let out = outputs[uid]
        let acc = device.map { AccuracyModel.estimate(device: $0, settings: s, autoSync: settings.global.autoSync, streamStartedAt: out?.streamStartedAt) }
            ?? AccuracyEstimate(plusMinusMs: nil, basis: .unavailable, note: "Disconnected")
        return SpeakerStatus(uid: uid, name: device?.name ?? s.lastKnownName ?? uid, transport: device?.transport ?? s.lastKnownTransport ?? .unknown,
                             device: device, settings: s, running: out?.running ?? false, stats: out?.running == true ? out?.stats : nil,
                             compensationMs: device.map { compensationMs($0, s) } ?? 0, accuracy: acc,
                             error: stalled.contains(uid) ? "Device stopped requesting audio" : out?.lastError,
                             signal: SignalPath.describe(device: device, settings: s, running: out?.running == true, stats: out?.running == true ? out?.stats : nil,
                                                         isMaster: clockMasterUID == uid, engine: self))
    }

    public var activeSpeakers: [SpeakerStatus] { speakerStatuses.filter { $0.running } }

    /// Estimated worst-case timing disagreement between active speakers.
    public var groupAccuracyMs: Double? {
        AccuracyModel.groupError(activeSpeakers.map(\.accuracy))
    }

    // MARK: Per-speaker controls

    public func setEnabled(_ uid: String, _ on: Bool) {
        settings.update(uid) { $0.enabled = on }
        if !on, let out = outputs[uid] {
            out.stop()
            outputs[uid] = nil
        }
        refreshDevices()
        // A speaker enabled mid-playback is matched now; otherwise play() does it.
        if on, mode == .file, let f = fileInfo, state == .playing { matchDeviceRates(f.sampleRate); updateClockMaster() }
        if mode == .system && state == .playing { updateLiveDelay() }
    }

    public func setVolume(_ uid: String, _ v: Float) { settings.update(uid) { $0.volume = v }; applyParameters(uid: uid) }
    public func setMuted(_ uid: String, _ m: Bool) { settings.update(uid) { $0.muted = m }; applyParameters(uid: uid) }
    public func setUserDelay(_ uid: String, _ ms: Double) {
        settings.update(uid) { $0.userDelayMs = ms }
        applyParameters(uid: uid)
        if mode == .system && state == .playing { updateLiveDelay() }
    }
    public func clearCalibration(_ uid: String) {
        settings.update(uid) {
            $0.calibrationMs = nil; $0.calibrationSpreadMs = nil; $0.calibratedAt = nil; $0.reportedLatencyAtCalibrationMs = nil
            $0.verifiedResidualMs = nil; $0.verifiedErrorMs = nil; $0.verifiedAt = nil
        }
        applyParameters(uid: uid)
    }

    /// Tone control: takes effect on every speaker within ~30 ms (smoothed, no clicks).
    /// `persist: false` while a slider is dragged (audio updates live, saved on release).
    public func setTone(_ t: ToneSettings, persist: Bool = true) {
        var t = t
        t.bassDB = min(max(t.bassDB, ToneSettings.range.lowerBound), ToneSettings.range.upperBound)
        t.midDB = min(max(t.midDB, ToneSettings.range.lowerBound), ToneSettings.range.upperBound)
        t.trebleDB = min(max(t.trebleDB, ToneSettings.range.lowerBound), ToneSettings.range.upperBound)
        let was = settings.global.tone
        if persist { settings.updateGlobal { $0.tone = t } }
        sc_tone_params_set(toneParams, t.enabled, t.bassDB, t.midDB, t.trebleDB, t.preventClipping)
        if was.enabled != t.enabled { logInfo("tone", t.enabled ? "Tone controls on" : "Tone controls off: bypassed") }
    }

    /// Save the current general gains as a preset (same name replaces it). Built-in
    /// names are refused. Returns false if refused.
    @discardableResult
    public func saveTonePreset(named raw: String) -> Bool {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !ToneSettings.isBuiltIn(name) else { return false }
        let t = settings.global.tone
        let p = ToneSettings.Preset(name: name, detail: "Saved preset", bass: t.bassDB, mid: t.midDB, treble: t.trebleDB)
        settings.updateGlobal { g in
            g.tonePresets.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            g.tonePresets.append(p)
            g.tone.presetName = name
        }
        logInfo("tone", String(format: "Saved tone preset “%@” (bass %+.1f, mid %+.1f, treble %+.1f dB)", name, p.bass, p.mid, p.treble))
        return true
    }

    public func deleteTonePreset(named name: String) {
        settings.updateGlobal { $0.tonePresets.removeAll { $0.name == name } }
    }

    /// One speaker's own tone, on top of the general tone. `persist: false` while dragging.
    public func setSpeakerTone(_ uid: String, _ t: ToneSettings, persist: Bool = true) {
        var t = t
        let r = ToneSettings.range
        t.bassDB = min(max(t.bassDB, r.lowerBound), r.upperBound)
        t.midDB = min(max(t.midDB, r.lowerBound), r.upperBound)
        t.trebleDB = min(max(t.trebleDB, r.lowerBound), r.upperBound)
        let was = settings.device(uid).tone
        if persist { settings.update(uid) { $0.tone = t } }
        outputs[uid]?.setSpeakerTone(t)
        if was.enabled != t.enabled { logInfo("tone", "\(outputs[uid]?.device.name ?? "Speaker") tone \(t.enabled ? "on" : "off")") }
    }

    public func setMasterVolume(_ v: Float) { settings.updateGlobal { $0.masterVolume = v }; applyAllParameters() }
    public func setAutoSync(_ on: Bool) {
        settings.updateGlobal { $0.autoSync = on }
        logInfo("sync", on ? "Automatic synchronization on" : "Manual synchronization: only your offsets are applied")
        applyAllParameters()
        if mode == .system && state == .playing { updateLiveDelay() }
    }
    public func updateGlobal(_ change: (inout GlobalSettings) -> Void) {
        settings.updateGlobal(change)
        applyAllParameters()
        if mode == .system && state == .playing { updateLiveDelay() }
    }

    func compensationMs(_ d: AudioDevice, _ s: DeviceSettings) -> Double {
        settings.global.autoSync ? d.reportedLatencyMs + (s.calibrationMs ?? 0) - s.userDelayMs : -s.userDelayMs
    }

    private func applyParameters(uid: String) {
        guard let out = outputs[uid] else { return }
        let s = settings.device(uid)
        let g = settings.global
        sc_output_set_compensation_ns(out.core, Int64(compensationMs(out.device, s) * 1e6))
        sc_output_set_gain(out.core, s.muted ? 0 : s.volume * g.masterVolume)
        sc_output_set_controller(out.core, g.driftCorrection.slewSeconds, g.driftCorrection.maxPPM, g.relockThresholdMs)
        out.setSpeakerTone(s.tone)
    }

    private func applyAllParameters() { for uid in outputs.keys { applyParameters(uid: uid) } }

    /// Force every output to re-lock to the timeline now.
    public func resynchronize() {
        logInfo("sync", "Resynchronizing all speakers")
        for out in outputs.values { try? out.reconfigure(force: true) }
        applyAllParameters()
        if mode == .system && state == .playing { liveExtraMs = 0; updateLiveDelay() }
    }

    // MARK: Source: files

    public func load(url: URL) throws {
        stop()
        stopSystemAudioIfNeeded()
        let dec: FileDecoder
        do { dec = try FileDecoder(url: url) } catch {
            lastError = "Cannot open \(url.lastPathComponent): \(error.localizedDescription)"
            logError("decoder", lastError!)
            throw error
        }
        decoder?.stop()
        decoder = dec
        fileInfo = dec.info
        mode = .file
        settings.updateGlobal { $0.lastFilePath = url.path }
        setSourceFormat(rate: dec.info.sampleRate, channels: dec.info.channelMap.count, downmix: dec.info.channelMap.downmixMatrix)
        restartDecoding(at: 0)
        logInfo("decoder", "Loaded \(dec.info.title) — \(dec.info.formatName), \(Int(dec.info.sampleRate)) Hz, \(dec.info.channels) ch, \(String(format: "%.1f", dec.info.duration)) s")
        onStateChanged?()
    }

    /// Configure the pipeline for a new source format. The ring always holds the
    /// source at its own rate and channel count; nothing is converted here.
    private func setSourceFormat(rate: Double, channels: Int, downmix: [Float]?) {
        let changed = sc_engine_src_rate(core) != rate || Int(sc_engine_channels(core)) != channels
        if changed { sc_engine_reset(core, rate, 0, UInt32(channels)) }
        if let m = downmix { m.withUnsafeBufferPointer { sc_engine_set_downmix(core, $0.baseAddress!) } }
        if changed {
            for out in outputs.values { try? out.reconfigure() }
            applyAllParameters()
        }
        updateClockMaster()
    }

    // MARK: Fidelity: sample-rate matching and clock master

    /// The speaker whose clock drives the timeline and which plays bit-perfect.
    public private(set) var clockMasterUID: String?

    /// Switch enabled speakers to the source's sample rate when the hardware supports it,
    /// so no resampling is needed. Original rates are restored by `restoreDeviceRates`.
    private func matchDeviceRates(_ rate: Double) {
        guard settings.global.matchDeviceRate, rate > 0 else { return }
        var changed: [AudioObjectID: Double] = [:]
        func liveRate(_ id: AudioObjectID) -> Double { CA.get(id, kAudioDevicePropertyNominalSampleRate, default: Float64(0)) }
        for d in devices where settings.device(d.uid).enabled && d.isAlive && abs(liveRate(d.objectID) - rate) > 0.5 {
            let current = liveRate(d.objectID)
            guard d.supports(rate: rate) else {
                logInfo("fidelity", "\(d.name) does not support \(fmtRate(rate)) (supports \(d.availableRates.map { fmtRate($0.upperBound) }.joined(separator: ", "))) — it will be resampled \(fmtRate(rate)) → \(fmtRate(d.nominalRate))")
                continue
            }
            do {
                if settings.device(d.uid).rateSetByUnison == nil { settings.update(d.uid) { $0.originalRate = current } }
                try CA.set(d.objectID, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, Float64(rate))
                settings.update(d.uid) { $0.rateSetByUnison = rate }
                changed[d.objectID] = rate
                logInfo("fidelity", "Switched \(d.name) from \(fmtRate(current)) to \(fmtRate(rate)) to match the source — no resampling")
            } catch {
                logWarn("fidelity", "Could not switch \(d.name) to \(fmtRate(rate)): \(error)")
            }
        }
        guard !changed.isEmpty else { return }
        // Wait for the hardware to settle on the new rate, then rebuild the outputs.
        let deadline = Date().addingTimeInterval(1.5)
        while Date() < deadline, changed.contains(where: { abs(CA.get($0.key, kAudioDevicePropertyNominalSampleRate, default: Float64(0)) - $0.value) > 0.5 }) {
            usleep(10_000)
        }
        refreshDevices()
    }

    /// Put back the sample rates Unison changed (only if nobody changed them since).
    /// Rate changes are applied asynchronously by the HAL, so this waits (up to 2 s) until
    /// each one is confirmed; otherwise a quitting process can leave a change half-done.
    public func restoreDeviceRates() {
        var pending: [(AudioObjectID, Double, String)] = []
        for (uid, s) in settings.devices {
            guard let set = s.rateSetByUnison, let orig = s.originalRate else { continue }
            if let d = devices.first(where: { $0.uid == uid }), abs(orig - set) > 0.5 {
                let now = CA.get(d.objectID, kAudioDevicePropertyNominalSampleRate, default: Float64(0))
                if abs(now - set) < 0.5 { // nobody else changed it since
                    if (try? CA.set(d.objectID, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, Float64(orig))) != nil {
                        pending.append((d.objectID, orig, d.name))
                    }
                }
            }
            settings.update(uid) { $0.rateSetByUnison = nil; $0.originalRate = nil }
        }
        let deadline = Date().addingTimeInterval(2)
        while !pending.isEmpty && Date() < deadline {
            pending.removeAll { p in
                guard abs(CA.get(p.0, kAudioDevicePropertyNominalSampleRate, default: Float64(0)) - p.1) < 0.5 else { return false }
                logInfo("fidelity", "Restored \(p.2) to \(fmtRate(p.1))")
                return true
            }
            if !pending.isEmpty { usleep(10_000) }
        }
        for p in pending { logWarn("fidelity", "\(p.2) did not confirm the restore to \(fmtRate(p.1))") }
    }

    public func setMatchDeviceRate(_ on: Bool) {
        settings.updateGlobal { $0.matchDeviceRate = on }
        if on, mode == .file, state == .playing, let f = fileInfo { matchDeviceRates(f.sampleRate) } else if !on { restoreDeviceRates() }
        updateClockMaster()
    }

    /// Choose the clock master: a running speaker at the source rate, preferring wired
    /// (stable, accurately reported) over wireless. In live mode the tap is the clock.
    private func updateClockMaster() {
        let rate = sc_engine_src_rate(core)
        let candidates = outputs.values.filter { $0.running && abs($0.device.nominalRate - rate) < 0.5 }
        func rank(_ o: OutputUnit) -> Int {
            var r = 0
            if o.device.transport.isWireless { r += 100 }
            if ![.builtIn, .usb, .pci, .thunderbolt, .fireWire].contains(o.device.transport) { r += 10 }
            if !o.device.isDefaultOutput { r += 1 }
            return r
        }
        let best = mode == .file ? candidates.min { (rank($0), $0.device.name) < (rank($1), $1.device.name) } : nil
        for o in outputs.values {
            sc_output_set_master(o.core, o === best)
            // Same hardware clock as the master: no drift to correct, so also bit-perfect.
            let sibling = best != nil && o !== best && o.device.clockDomain != 0
                && o.device.clockDomain == best!.device.clockDomain && abs(o.device.nominalRate - rate) < 0.5
            sc_output_set_clock_sibling(o.core, sibling)
            if sibling && best?.uid != clockMasterUID { logInfo("fidelity", "\(o.device.name) shares \(best!.device.name)'s hardware clock: bit-perfect too") }
        }
        if best?.uid != clockMasterUID {
            if let b = best { logInfo("fidelity", "Clock master: \(b.device.name) (bit-perfect at \(fmtRate(rate)))") }
            else if mode == .file && !outputs.isEmpty { logWarn("fidelity", "No speaker runs at the source rate \(fmtRate(rate)): every speaker is resampled") }
        }
        clockMasterUID = best?.uid
    }

    /// Stop the decoder, empty the ring at `frame`, decode ahead, and wait briefly for audio.
    private func restartDecoding(at frame: Int64) {
        guard let dec = decoder else { return }
        dec.stop()
        sc_engine_reset(core, dec.info.sampleRate, frame, UInt32(dec.info.channelMap.count))
        dec.start(engine: core, from: frame)
        let want = min(Int64(dec.info.sampleRate * 0.5), max(0, dec.info.frames - frame))
        let deadline = Date().addingTimeInterval(1.5)
        while sc_engine_write_head(core) - frame < want && sc_engine_end_frame(core) == Int64.max && Date() < deadline {
            usleep(2000)
        }
    }

    /// Time from "now" until the first sample can be heard on every active speaker.
    private func leadTimeNs() -> Int64 {
        var worst = 0.0
        for out in outputs.values where out.running {
            let comp = Double(sc_output_compensation_ns(out.core)) / 1e6
            worst = max(worst, comp + out.device.ioAheadMs)
        }
        return Int64(max(100, worst + settings.global.startLeadMs) * 1e6)
    }

    public func play() {
        guard !isCalibrating else { return }
        if mode == .system { startSystemAudio(); return }
        guard fileInfo != nil, state != .playing else { return }
        if outputs.values.allSatisfy({ !$0.running }) { logWarn("engine", "No speakers enabled — enable at least one") }
        // Switch hardware rates only when playback actually starts (loading a file
        // must not change other apps' audio), then pick the clock master.
        if let f = fileInfo { matchDeviceRates(f.sampleRate) }
        updateClockMaster()
        let now = sc_now_ns()
        let frame = Int64(sc_engine_position_at(core, now))
        if let f = fileInfo, frame >= f.frames { seek(to: 0) }
        let start = Int64(sc_engine_position_at(core, now))
        let lead = leadTimeNs()
        sc_engine_start(core, start, now + lead)
        state = .playing
        logInfo("engine", "Play from \(String(format: "%.2f", Double(start) / sc_engine_src_rate(core))) s, first sound in \(lead / 1_000_000) ms on all speakers")
        onStateChanged?()
    }

    public func pause() {
        guard state == .playing else { return }
        if mode == .system { stop(); return }
        let pos = sc_engine_pause(core, sc_now_ns())
        state = .paused
        logInfo("engine", "Paused at \(String(format: "%.2f", pos / sc_engine_src_rate(core))) s")
        onStateChanged?()
    }

    public func stop() {
        let wasPlaying = state == .playing
        if wasPlaying { _ = sc_engine_pause(core, sc_now_ns()); usleep(30_000) } // let outputs fade out
        if mode == .system { stopSystemAudioIfNeeded() }
        if mode == .file, decoder != nil { restartDecoding(at: 0) } else { sc_engine_reset(core, sc_engine_src_rate(core), 0, sc_engine_channels(core)) }
        if state != .stopped { logInfo("engine", "Stopped") }
        state = .stopped
        onStateChanged?()
    }

    public func seek(to seconds: Double) {
        guard mode == .file, let info = fileInfo else { return }
        let frame = Int64(max(0, min(seconds, info.duration)) * info.sampleRate)
        let wasPlaying = state == .playing
        if wasPlaying { _ = sc_engine_pause(core, sc_now_ns()); usleep(25_000) }
        restartDecoding(at: frame)
        if wasPlaying {
            sc_engine_start(core, frame, sc_now_ns() + leadTimeNs())
        } else if state == .stopped && frame > 0 {
            state = .paused
        }
        onStateChanged?()
    }

    public var positionSeconds: Double {
        let rate = sc_engine_src_rate(core)
        guard mode == .file, let info = fileInfo else { return 0 }
        return max(0, min(info.duration, sc_engine_position_at(core, sc_now_ns()) / rate))
    }

    // MARK: Source: system audio

    public func setMode(_ m: SourceMode) {
        guard m != mode else { return }
        stop()
        mode = m
        if m == .file, let info = fileInfo { setSourceFormat(rate: info.sampleRate, channels: info.channelMap.count, downmix: info.channelMap.downmixMatrix); restartDecoding(at: 0) }
        updateClockMaster()
        onStateChanged?()
    }

    public func startSystemAudio() {
        guard #available(macOS 14.2, *) else {
            lastError = "System audio capture needs macOS 14.2 or later"
            return
        }
        guard state != .playing else { return }
        decoder?.stop()
        // With SyncWave picked as the Mac's output, read the SyncWave device directly:
        // nothing to mute and no capture permission needed. Otherwise tap the system mix.
        let viaDevice = SyncWaveDevice.isDefaultOutput
        let tap: LiveSource = viaDevice ? SyncWaveDeviceSource() : SystemAudioTap()
        do {
            try tap.prepare()
            sc_engine_reset(core, tap.sampleRate, 0, UInt32(tap.channels))
            for out in outputs.values { try? out.reconfigure() }
            applyAllParameters()
            liveExtraMs = 0
            liveUnderrunBaseline = outputs.mapValues { $0.stats.underruns }
            liveStarted = Date()
            let d = computeLiveDelayMs(tapBufferMs: Double(tap.bufferFrames) / tap.sampleRate * 1000)
            liveDelayMs = d
            sc_engine_set_live(core, true, Int64(d * 1e6))
            sc_engine_start(core, 0, sc_now_ns() + Int64(d * 1e6))
            try tap.start(engine: core)
            // Starting a device can block for seconds; warm-up counts from when audio can flow.
            liveUnderrunBaseline = outputs.mapValues { $0.stats.underruns }
            liveStarted = Date()
            tapBox = tap
            mode = .system
            updateClockMaster()
            state = .playing
            lastError = nil
            liveViaDevice = viaDevice
            logInfo("tap", "Playing system audio from the \(tap.label) on \(outputs.count) speaker(s), end-to-end delay \(Int(d)) ms")
        } catch {
            tap.stop()
            sc_engine_set_live(core, false, 0)
            sc_engine_reset(core, sc_engine_src_rate(core), 0, sc_engine_channels(core))
            lastError = viaDevice
                ? "SyncWave device: \(error)"
                : "System audio: \(error). Allow SyncWave under System Settings › Privacy & Security › Screen & System Audio Recording."
            logError("tap", lastError!)
        }
        onStateChanged?()
    }

    private func stopSystemAudioIfNeeded() {
        guard let tap = tapBox else { return }
        sc_engine_set_live(core, false, 0)
        (tap as? LiveSource)?.stop()
        tapBox = nil
        liveViaDevice = false
        logInfo("tap", "System audio capture stopped")
    }

    private var tapBufferMs: Double {
        if let t = tapBox as? LiveSource, t.sampleRate > 0 { return Double(t.bufferFrames) / t.sampleRate * 1000 }
        return 12
    }

    private func computeLiveDelayMs(tapBufferMs: Double) -> Double {
        var worst = 0.0
        for out in outputs.values where out.running {
            worst = max(worst, Double(sc_output_compensation_ns(out.core)) / 1e6 + out.device.ioAheadMs)
        }
        return worst + tapBufferMs + settings.global.liveBufferMs + liveExtraMs
    }

    private func updateLiveDelay() {
        let d = computeLiveDelayMs(tapBufferMs: tapBufferMs)
        if abs(d - liveDelayMs) > 0.5 {
            liveDelayMs = d
            sc_engine_set_live_delay(core, Int64(d * 1e6))
            logInfo("tap", "Live delay now \(Int(d)) ms")
        }
    }

    // MARK: Housekeeping (call ~10x per second)

    public func tick() {
        let now = sc_now_ns()
        clips.removeAll { $0.expires < Date() }
        if mode == .file, state == .playing {
            let end = sc_engine_end_frame(core)
            if end != Int64.max, sc_engine_position_at(core, now) >= Double(end) + 0.1 * sc_engine_src_rate(core) {
                logInfo("engine", "Reached end of \(fileInfo?.title ?? "file")")
                stop()
            }
        }
        // Adaptive buffer in live mode: grow when any speaker starves.
        if mode == .system, state == .playing {
            // The first moments include the gap before the tap's first buffer: not real starvation.
            let warmingUp = Date().timeIntervalSince(liveStarted) < 1.5
            for (uid, out) in outputs where out.running {
                let u = out.stats.underruns
                if warmingUp { liveUnderrunBaseline[uid] = u; continue }
                if u > (liveUnderrunBaseline[uid] ?? 0) + 2 {
                    liveUnderrunBaseline[uid] = u
                    if liveExtraMs < 400 {
                        liveExtraMs += 20
                        logWarn("tap", "\(out.device.name) ran short of audio; raising live buffer by 20 ms")
                        updateLiveDelay()
                    }
                }
            }
        }
        // Detect stalled devices (e.g. Bluetooth link dropped without a disconnect event).
        for (uid, out) in outputs where out.running {
            let s = out.stats
            let stale = s.callbacks > 0 && now - s.last_callback_ns > 1_500_000_000
            if stale && !stalled.contains(uid) { stalled.insert(uid); logWarn("output", "\(out.device.name) stopped requesting audio") }
            if !stale && stalled.contains(uid) { stalled.remove(uid); logInfo("output", "\(out.device.name) resumed") }
        }
    }

    // MARK: Test signals

    /// Short chime on one speaker, timed through its compensation like real playback.
    public func playTest(_ uid: String) {
        guard let out = outputs[uid], out.running else { return }
        let rate = out.device.nominalRate
        let s = settings.device(uid)
        let clip = Signals.chime(rate: rate)
        let start = sc_now_ns() + sc_output_compensation_ns(out.core) + Int64((out.device.ioAheadMs + 40) * 1e6)
        schedule(out, clip, start: start, gain: max(0.15, s.volume * settings.global.masterVolume))
        logInfo("test", "Test tone on \(out.device.name)")
    }

    /// Click track on every active speaker at the same acoustic instants. In sync it
    /// sounds like one click; any echo/flam reveals residual offset.
    public func playSyncTest() {
        let active = outputs.values.filter(\.running)
        guard !active.isEmpty else { return }
        var worst = 0.0
        for out in active { worst = max(worst, Double(sc_output_compensation_ns(out.core)) / 1e6 + out.device.ioAheadMs) }
        let start = sc_now_ns() + Int64((worst + 120) * 1e6)
        for out in active {
            let s = settings.device(out.uid)
            schedule(out, Signals.clickTrack(rate: out.device.nominalRate), start: start, gain: max(0.15, s.volume * settings.global.masterVolume))
        }
        logInfo("test", "Sync click test on \(active.count) speakers")
    }

    func schedule(_ out: OutputUnit, _ samples: [Float], start: Int64, gain: Float) {
        let clip = ClipBuffer(samples, seconds: Double(samples.count) / out.device.nominalRate + Double(max(0, start - sc_now_ns())) / 1e9)
        clips.append(clip)
        sc_output_schedule_clip(out.core, clip.ptr.baseAddress, UInt32(clip.ptr.count), start, gain)
    }

    // MARK: Calibration support

    struct ProbeTarget {
        let uid: String
        let name: String
        let core: OpaquePointer
        let rate: Double
        let ioAheadMs: Double
        let compensationNs: Int64
    }

    func probeTargets(_ uids: [String]) -> [ProbeTarget] {
        uids.compactMap { uid in
            guard let o = outputs[uid], o.running else { return nil }
            return ProbeTarget(uid: uid, name: o.device.name, core: o.core, rate: o.device.nominalRate, ioAheadMs: o.device.ioAheadMs,
                               compensationNs: sc_output_compensation_ns(o.core))
        }
    }

    func retain(_ clip: ClipBuffer) { clips.append(clip) }

    /// Apply a measured residual: the probe, scheduled with compensation `compUsedMs`,
    /// was heard `residualMs` later than intended, so true latency = compUsed + residual.
    /// We store the part of it the driver does not report (calibration = true - reported),
    /// and reset the user's trim (it was compensating for what calibration now measures).
    func applyCalibration(uid: String, compUsedMs: Double, residualMs: Double, spreadMs: Double) {
        guard let d = devices.first(where: { $0.uid == uid }) else { return }
        settings.update(uid) {
            $0.calibrationMs = compUsedMs + residualMs - d.reportedLatencyMs
            $0.userDelayMs = 0
            $0.calibrationSpreadMs = spreadMs
            $0.calibratedAt = Date()
            $0.reportedLatencyAtCalibrationMs = d.reportedLatencyMs
            $0.verifiedResidualMs = nil // the correction changed: needs verifying again
            $0.verifiedErrorMs = nil
            $0.verifiedAt = nil
        }
        applyParameters(uid: uid)
    }

    /// Store an acoustic verification (called by the Calibrator on the main thread).
    func recordVerification(_ v: SyncVerification) {
        for e in v.entries {
            settings.update(e.uid) { $0.verifiedResidualMs = e.residualMs; $0.verifiedErrorMs = e.standardErrorMs; $0.verifiedAt = v.date }
        }
        settings.updateGlobal { $0.lastVerification = v }
    }

    /// The last verification, if it is still valid: same speakers active, none of their
    /// corrections changed since, and no stream restarted since (Bluetooth latency shifts).
    public var currentVerification: SyncVerification? {
        guard let v = settings.global.lastVerification else { return nil }
        let active = outputs.values.filter(\.running)
        guard active.count >= 1 else { return nil }
        for out in active {
            let s = settings.device(out.uid)
            guard let at = s.verifiedAt, abs(at.timeIntervalSince(v.date)) < 1, v.entries.contains(where: { $0.uid == out.uid }) else { return nil }
            if let started = out.streamStartedAt, started > at { return nil }
        }
        return v
    }

    // MARK: Calibration profiles

    public func saveProfile(name: String) {
        var entries: [String: CalibrationProfile.Entry] = [:]
        for out in outputs.values where out.running {
            let s = settings.device(out.uid)
            entries[out.uid] = .init(name: out.device.name, calibrationMs: s.calibrationMs, calibrationSpreadMs: s.calibrationSpreadMs,
                                     userDelayMs: s.userDelayMs, reportedLatencyMs: s.reportedLatencyAtCalibrationMs,
                                     verifiedResidualMs: s.verifiedResidualMs, verifiedErrorMs: s.verifiedErrorMs)
        }
        let p = CalibrationProfile(name: name, created: Date(), entries: entries, verification: currentVerification)
        settings.updateGlobal { g in g.profiles.removeAll { $0.name == name }; g.profiles.append(p) }
        logInfo("calibration", "Saved calibration profile “\(name)” for \(entries.count) speaker(s)")
    }

    /// Restore a profile's latencies and trims. Verification is not restored: it was true
    /// for the streams that were running then, so the speakers show as "calibrated, not verified".
    public func loadProfile(_ id: UUID) {
        guard let p = settings.global.profiles.first(where: { $0.id == id }) else { return }
        for (uid, e) in p.entries {
            settings.update(uid) {
                $0.calibrationMs = e.calibrationMs; $0.calibrationSpreadMs = e.calibrationSpreadMs; $0.userDelayMs = e.userDelayMs
                $0.reportedLatencyAtCalibrationMs = e.reportedLatencyMs; $0.calibratedAt = p.created
                $0.verifiedResidualMs = nil; $0.verifiedErrorMs = nil; $0.verifiedAt = nil
            }
            applyParameters(uid: uid)
        }
        if mode == .system && state == .playing { updateLiveDelay() }
        logInfo("calibration", "Loaded calibration profile “\(p.name)”")
        onDevicesChanged?()
    }

    public func deleteProfile(_ id: UUID) { settings.updateGlobal { $0.profiles.removeAll { $0.id == id } } }
}
