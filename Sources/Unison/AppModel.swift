import AppKit
import Combine
import Foundation
import SyncCore
import UnisonEngine

/// UI-facing state. Polls the engine ~15x/s for live stats (meters, sync error, drift).
@MainActor
final class AppModel: ObservableObject {
    let engine: SyncEngine
    let calibrator: Calibrator

    @Published var speakers: [SpeakerStatus] = []
    @Published var state: PlaybackState = .stopped
    @Published var mode: SourceMode = .file
    @Published var position: Double = 0
    @Published var fileInfo: FileInfo?
    @Published var global: GlobalSettings
    @Published var liveDelayMs: Double = 0
    @Published var calibrating = false
    @Published var calibrationProgress: Double = 0
    @Published var calibrationMessage: String?
    @Published var calibrationResults: [CalibrationResult] = []
    /// Last acoustic verification, only while it is still valid for the running streams.
    @Published var verification: SyncVerification?
    @Published var errorBanner: String?
    @Published var logs: [Log.Entry] = []
    @Published var scrubbing = false
    @Published var showAbout = false
    /// System Audio has delivered only digital silence for 10 s.
    @Published var liveSilent = false
    var toneDragging = false

    private var timer: Timer?
    private var tickCount = 0

    init() {
        engine = SyncEngine()
        calibrator = Calibrator(engine: engine)
        global = engine.settings.global
        let eng = engine
        AppDelegate.willTerminate = { MainActor.assumeIsolated { eng.stop(); eng.restoreDeviceRates() } }
        engine.onDevicesChanged = { [weak self] in Task { @MainActor in self?.refresh() } }
        engine.onStateChanged = { [weak self] in Task { @MainActor in self?.refresh() } }
        refresh()
        SystemProfile.current.log()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 15, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        timer?.tolerance = 0.01 // lets macOS coalesce wake-ups
    }

    /// True while some part of the window can be seen. When it is hidden, minimised or
    /// fully covered the UI is refreshed once a second instead of 15 times (the engine's
    /// housekeeping still runs every tick, so playback is unaffected).
    private var uiVisible: Bool { NSApp.occlusionState.contains(.visible) }
    /// Last time any playing speaker carried a non-zero sample.
    private var lastSoundAt = Date()

    private func poll() {
        engine.tick()
        tickCount += 1
        let playingLive = engine.mode == .system && engine.state == .playing
        if playingLive {
            if engine.speakerStatuses.contains(where: { ($0.stats?.peak_l ?? 0) > 0 || ($0.stats?.peak_r ?? 0) > 0 }) { lastSoundAt = Date() }
        } else { lastSoundAt = Date() }
        let silent = playingLive && Date().timeIntervalSince(lastSoundAt) > 10
        if silent != liveSilent { liveSilent = silent }
        guard uiVisible || tickCount % 15 == 0 else {
            if state != engine.state || mode != engine.mode { refresh() }
            return
        }
        // Meters move every tick; they have their own store so only the meters redraw.
        let fresh = sortedSpeakers()
        meters.update(fresh)
        // Everything else is republished only when something shown on screen changed
        // (values compared as displayed), so cards and the sidebar don't rebuild 15×/s.
        let key = fresh.map(Self.displayKey)
        if key != speakersKey { speakersKey = key; speakers = fresh }
        // Publish only real changes: every assignment to @Published redraws observers.
        if !scrubbing, position != engine.positionSeconds { position = engine.positionSeconds }
        if state != engine.state || mode != engine.mode { refresh() }
        if liveDelayMs != engine.liveDelayMs { liveDelayMs = engine.liveDelayMs }
        if tickCount % 8 == 0 {
            let l = Log.shared.snapshot()
            if l.count != logs.count || l.last?.date != logs.last?.date { logs = l }
            let v = engine.currentVerification
            if v != verification { verification = v }
        }
    }

    /// What a speaker card shows, rounded as displayed.
    private static func displayKey(_ s: SpeakerStatus) -> String {
        var k = "\(s.uid)|\(s.name)|\(s.connected)|\(s.running)|\(s.error ?? "")|\(String(format: "%.1f", s.compensationMs))|\(s.signal.headline)|\(s.signal.details.joined())|\(s.accuracy.plusMinusMs.map { String(format: "%.0f", $0) } ?? "-")|\(s.accuracy.basis.rawValue)|\(s.accuracy.note)"
        if let d = s.device { k += "|\(d.nominalRate)|\(String(format: "%.1f", d.reportedLatencyMs))|\(d.isHandsFreeProfile)|\(d.isDefaultOutput)" }
        if let st = s.stats {
            k += String(format: "|%d|%+.2f|%+.1f|%+.1f|%u|%u|%d|%d|%d", Int(st.state), st.error_ms, st.drift_ppm, st.correction_ppm, st.resyncs, st.underruns, st.tone_active ? 1 : 0, st.callbacks > 0 ? 1 : 0, Int(st.path))
        }
        return k + "|" + String(describing: s.settings)
    }
    private var speakersKey: [String] = []
    /// Level meters, published separately at the full tick rate.
    let meters = MeterStore()

    func refresh() {
        speakers = sortedSpeakers()
        speakersKey = speakers.map(Self.displayKey)
        meters.update(speakers)
        state = engine.state
        mode = engine.mode
        fileInfo = engine.fileInfo
        global = engine.settings.global
        if !toneDragging { tone = global.tone }
        verification = engine.currentVerification
        if let e = engine.lastError, e != errorBanner { errorBanner = e }
    }

    private func sortedSpeakers() -> [SpeakerStatus] {
        engine.speakerStatuses.sorted { a, b in
            if a.connected != b.connected { return a.connected }
            if a.settings.enabled != b.settings.enabled { return a.settings.enabled }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    // MARK: Derived

    var activeSpeakers: [SpeakerStatus] { speakers.filter(\.running) }
    /// Changes only when cards appear, leave, reorder or open/close (not on meter ticks).
    var speakerLayoutKey: [String] { speakers.map { "\($0.uid)|\($0.connected)|\($0.settings.enabled)" } }
    var groupAccuracyMs: Double? { engine.groupAccuracyMs }
    var quality: SyncQuality {
        guard activeSpeakers.count >= 2 else { return activeSpeakers.isEmpty ? .unknown : .excellent }
        guard global.autoSync else { return .unknown }
        // A valid acoustic verification of every active speaker beats any estimate.
        if let v = verification, Set(v.entries.map(\.uid)).isSuperset(of: activeSpeakers.map(\.uid)) {
            return SyncQuality.from(ms: v.offsetMs + 2 * v.uncertaintyMs)
        }
        guard let g = groupAccuracyMs else { return .unknown }
        if g < 5 { return .excellent }
        if g < 15 { return .good }
        if g < 35 { return .fair }
        return .poor
    }

    var warnings: [String] {
        var w: [String] = []
        let active = activeSpeakers
        for s in speakers where s.device?.isHandsFreeProfile == true {
            w.append("\(s.name) is in Bluetooth hands-free mode (\(Int(s.device!.nominalRate / 1000)) kHz, low quality). An app is using its microphone — choose a different input device in System Settings › Sound.")
        }
        if active.count >= 2 && global.autoSync {
            for s in active where s.transport.isWireless && s.settings.calibrationMs == nil {
                w.append("\(s.name) is not calibrated. Bluetooth/AirPlay delay is under-reported by the driver (often by 100+ ms), so you will hear an echo until you calibrate.")
            }
        }
        for s in active where s.accuracy.note.contains("changed") { w.append("\(s.name): \(s.accuracy.note).") }
        if active.filter({ $0.transport.isBluetooth }).count >= 2 {
            w.append("Several Bluetooth speakers share the Mac's radio. Each has its own independent buffer, so dropouts or small timing jumps are more likely. Wired speakers give the tightest sync.")
        }
        for s in active where s.error != nil { w.append("\(s.name): \(s.error!)") }
        for s in speakers where s.settings.enabled && !s.connected { w.append("\(s.name) is disconnected. It will rejoin automatically when it reconnects.") }
        if liveSilent && !liveViaDevice {
            w.append("No sound is coming in from System Audio. If something is playing, check that SyncWave is allowed in System Settings › Privacy & Security › Screen & System Audio Recording (macOS gives SyncWave silence when it is not).")
        }
        if SystemProfile.current.translated { w.append("SyncWave is running under Rosetta. Quit it, choose Get Info on SyncWave in Applications and untick “Open using Rosetta” for lower CPU use.") }
        if !global.autoSync { w.append("Manual mode: driver latency and calibration are ignored. Set each speaker's delay by ear with the sync test.") }
        return w
    }

    // MARK: Actions

    func openFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { load(url) }
    }

    func load(_ url: URL) {
        do { try engine.load(url: url); errorBanner = nil } catch { errorBanner = engine.lastError ?? "\(error)" }
        refresh()
    }

    func togglePlay() {
        if engine.state == .playing { engine.pause() } else { engine.play() }
        refresh()
    }
    func stop() { engine.stop(); refresh() }
    func seek(_ s: Double) { engine.seek(to: s); refresh() }
    func setMode(_ m: SourceMode) { engine.setMode(m); refresh() }

    func setEnabled(_ uid: String, _ on: Bool) { engine.setEnabled(uid, on); refresh() }
    func setVolume(_ uid: String, _ v: Float) { engine.setVolume(uid, v) }
    func setMuted(_ uid: String, _ m: Bool) { engine.setMuted(uid, m) }
    func setUserDelay(_ uid: String, _ ms: Double) { engine.setUserDelay(uid, ms) }
    func clearCalibration(_ uid: String) { engine.clearCalibration(uid) }
    func test(_ uid: String) { engine.playTest(uid) }
    func syncTest() { engine.playSyncTest() }
    func resync() { engine.resynchronize() }

    func setMaster(_ v: Float) { engine.setMasterVolume(v); global = engine.settings.global }
    func setAutoSync(_ on: Bool) { engine.setAutoSync(on); global = engine.settings.global }
    var liveViaDevice: Bool { engine.liveViaDevice }
    var syncWaveDeviceSelected: Bool { SyncWaveDevice.isDefaultOutput }
    func setMatchDeviceRate(_ on: Bool) { engine.setMatchDeviceRate(on); global = engine.settings.global; refresh() }
    /// Live tone value (follows slider drags; the engine saves it on release).
    @Published var tone = ToneSettings()
    /// Level reduction that prevents clipping for the current gains (dB, <= 0).
    var toneHeadroomDB: Double { tone.enabled && tone.preventClipping ? sc_tone_headroom_db(48000, tone.bassDB, tone.midDB, tone.trebleDB) : 0 }
    func setTone(_ t: ToneSettings, persist: Bool = true) {
        tone = t
        engine.setTone(t, persist: persist)
        if persist { global = engine.settings.global }
    }
    private var toneGlide: Timer?
    /// Move the sliders (and the audio) to `target` over `duration`, ease-in-out.
    /// The DSP also smooths every step, so nothing clicks; the final value is saved.
    func glideTone(to target: ToneSettings, duration: Double = 0.35) {
        toneGlide?.invalidate()
        let from = tone, start = Date()
        guard duration > 0, from.enabled else { setTone(target); return }
        toneDragging = true  // the settings poll must not overwrite values mid-glide
        toneGlide = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                let x = min(1, Date().timeIntervalSince(start) / duration)
                let e = Float(x < 0.5 ? 2 * x * x : 1 - pow(-2 * x + 2, 2) / 2)
                if x >= 1 { timer.invalidate(); self.toneGlide = nil; self.toneDragging = false; self.setTone(target); return }
                var n = target
                n.bassDB = from.bassDB + (target.bassDB - from.bassDB) * e
                n.midDB = from.midDB + (target.midDB - from.midDB) * e
                n.trebleDB = from.trebleDB + (target.trebleDB - from.trebleDB) * e
                self.setTone(n, persist: false)
            }
        }
    }
    func stopToneGlide() { toneGlide?.invalidate(); toneGlide = nil }

    @discardableResult
    func saveTonePreset(_ name: String) -> Bool {
        let ok = engine.saveTonePreset(named: name)
        global = engine.settings.global; tone = global.tone
        return ok
    }
    func deleteTonePreset(_ name: String) { engine.deleteTonePreset(named: name); global = engine.settings.global; tone = global.tone }
    /// One speaker's own tone. While dragging (`persist: false`) only the audio follows.
    func setSpeakerTone(_ uid: String, _ t: ToneSettings, persist: Bool = true) {
        engine.setSpeakerTone(uid, t, persist: persist)
    }
    func updateGlobal(_ change: (inout GlobalSettings) -> Void) { engine.updateGlobal(change); global = engine.settings.global }

    func calibrate(_ uids: [String]? = nil, verifyOnly: Bool = false) {
        let targets = uids ?? activeSpeakers.map(\.uid)
        calibrating = true
        calibrationProgress = 0
        calibrationMessage = "Preparing microphone…"
        calibrationResults = []
        calibrator.run(uids: targets, verifyOnly: verifyOnly, progress: { [weak self] msg, frac in
            self?.calibrationMessage = msg
            self?.calibrationProgress = frac
        }) { [weak self] result in
            guard let self else { return }
            self.calibrating = false
            switch result {
            case .success(let rep):
                let r = rep.results
                self.calibrationResults = r
                let failed = r.filter { !$0.ok }
                let what = verifyOnly ? "Verified" : "Calibrated and verified"
                self.calibrationMessage = failed.isEmpty ? "\(what) \(r.count) speaker\(r.count == 1 ? "" : "s")" : "\(what) \(r.count - failed.count) of \(r.count) speakers"
            case .failure(let e):
                self.calibrationMessage = nil
                self.errorBanner = e.description
            }
            self.refresh()
        }
    }

    func saveProfile(_ name: String) { engine.saveProfile(name: name); refresh() }
    func loadProfile(_ id: UUID) { engine.loadProfile(id); calibrationResults = []; refresh() }
    func deleteProfile(_ id: UUID) { engine.deleteProfile(id); refresh() }
}

/// Output peak levels per speaker. Separate from AppModel so a meter update redraws only
/// the meters, not every view that observes the model.
@MainActor
final class MeterStore: ObservableObject {
    struct Level: Equatable { var l: Float; var r: Float }
    @Published private(set) var levels: [String: Level] = [:]
    func update(_ speakers: [SpeakerStatus]) {
        var n: [String: Level] = [:]
        for s in speakers { n[s.uid] = Level(l: s.stats?.peak_l ?? 0, r: s.stats?.peak_r ?? 0) }
        if n != levels { levels = n }
    }
}
