import Foundation

/// Per-speaker settings, persisted by device UID (stable across reconnects/reboots).
public struct DeviceSettings: Equatable, Sendable {
    public var enabled = false
    public var volume: Float = 1.0
    public var muted = false
    /// User trim: positive = delay this speaker (it sounds later).
    public var userDelayMs: Double = 0
    /// Extra latency found by acoustic calibration, on top of the driver-reported latency.
    public var calibrationMs: Double?
    public var calibrationSpreadMs: Double?
    public var calibratedAt: Date?
    /// Driver-reported latency at calibration time; if it changes, calibration may be stale.
    public var reportedLatencyAtCalibrationMs: Double?
    /// Last acoustic verification of this speaker: remaining offset from its target and
    /// the standard error of that measurement (ms).
    public var verifiedResidualMs: Double?
    public var verifiedErrorMs: Double?
    public var verifiedAt: Date?
    public var lastKnownName: String?
    public var lastKnownTransport: Transport?
    /// The device's rate before Unison changed it, so it can be restored.
    public var originalRate: Double?
    public var rateSetByUnison: Double?
    /// This speaker's own tone, added per band on top of the general tone (off by default).
    public var tone = ToneSettings()
    public init() {}
}

public enum DriftCorrection: String, Codable, CaseIterable, Sendable {
    case gentle, normal, fast
    /// Steady-state drift-loop time constant (seconds). Slower = less jitter.
    public var slewSeconds: Double { switch self { case .gentle: 8; case .normal: 3; case .fast: 1 } }
    public var maxPPM: Double { switch self { case .gentle: 500; case .normal: 2000; case .fast: 5000 } }
    public var label: String { rawValue.capitalized }
}

public struct GlobalSettings: Equatable, Sendable {
    /// Unity by default: no digital attenuation unless the user asks for it.
    public var masterVolume: Float = 1.0
    /// Switch each speaker's hardware sample rate to the source rate when it supports it
    /// (avoids resampling). Original rates are restored when Unison quits.
    public var matchDeviceRate = true
    /// Automatic: compensate driver-reported latency + calibration. Manual: only user trims.
    public var autoSync = true
    /// Extra safety buffer for live system-audio mode (ms).
    public var liveBufferMs: Double = 60
    /// Extra pre-roll before the first sample is heard when starting playback (ms).
    public var startLeadMs: Double = 80
    public var driftCorrection: DriftCorrection = .normal
    /// Errors larger than this are corrected by re-locking instead of slewing.
    public var relockThresholdMs: Double = 8
    public var lastFilePath: String?
    /// Most recent acoustic verification of the speaker group.
    public var lastVerification: SyncVerification?
    public var profiles: [CalibrationProfile] = []
    public var tone = ToneSettings()
    /// Tone presets the user saved.
    public var tonePresets: [ToneSettings.Preset] = []
    public init() {}
}

/// Bass / mid / treble tone control. Off by default: the audio is untouched.
public struct ToneSettings: Codable, Equatable, Sendable {
    public var enabled = false
    public var bassDB: Float = 0
    public var midDB: Float = 0
    public var trebleDB: Float = 0
    /// Lower the level by the boost amount so boosts never clip.
    public var preventClipping = true
    public static let range: ClosedRange<Float> = -12...12
    public var isFlat: Bool { bassDB == 0 && midDB == 0 && trebleDB == 0 }
    public init() {}
    public init(enabled: Bool = true, bass: Float, mid: Float, treble: Float, preventClipping: Bool = true) {
        self.enabled = enabled; bassDB = bass; midDB = mid; trebleDB = treble; self.preventClipping = preventClipping
    }

    /// The preset last chosen (or saved). Kept when a slider is moved, so the panel can
    /// say "Rock (edited)". nil = never chosen.
    public var presetName: String?

    /// A named set of the three gains. Built-in or saved by the user. Gains only: on/off
    /// and clipping protection stay as the user set them.
    public struct Preset: Codable, Identifiable, Equatable, Sendable {
        public var name: String
        public var detail: String
        public var bass: Float, mid: Float, treble: Float
        public var id: String { name }
        public init(name: String, detail: String = "", bass: Float, mid: Float, treble: Float) {
            self.name = name; self.detail = detail; self.bass = bass; self.mid = mid; self.treble = treble
        }
        public init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            name = try c.decode(String.self, forKey: .name)
            detail = try c.decodeIfPresent(String.self, forKey: .detail) ?? ""
            bass = try c.decodeIfPresent(Float.self, forKey: .bass) ?? 0
            mid = try c.decodeIfPresent(Float.self, forKey: .mid) ?? 0
            treble = try c.decodeIfPresent(Float.self, forKey: .treble) ?? 0
        }
        func matches(_ t: ToneSettings) -> Bool { bass == t.bassDB && mid == t.midDB && treble == t.trebleDB }
    }
    /// Built-in presets: bass / mid / treble in dB.
    public static let presets: [Preset] = [
        Preset(name: "Flat", detail: "No change", bass: 0, mid: 0, treble: 0),
        Preset(name: "Deep Bass", detail: "Big, low bass", bass: 7, mid: -1, treble: 2),
        Preset(name: "Bass Boost", detail: "More depth and weight", bass: 5, mid: 0, treble: 1),
        Preset(name: "Hip-Hop", detail: "Punchy bass, forward vocals", bass: 5, mid: 2, treble: 3),
        Preset(name: "EDM", detail: "Bass and sparkle", bass: 4, mid: 0, treble: 5),
        Preset(name: "Rock", detail: "Full guitars and drums", bass: 4, mid: 2, treble: 4),
        Preset(name: "Pop", detail: "Lively and balanced", bass: 3, mid: 2, treble: 3),
        Preset(name: "Vocal Clarity", detail: "Clearer voices", bass: -1, mid: 5, treble: 3),
        Preset(name: "Acoustic", detail: "Natural instruments", bass: 2, mid: 3, treble: 4),
        Preset(name: "Classical", detail: "Open and gentle", bass: 2, mid: 2, treble: 3),
        Preset(name: "Jazz", detail: "Warm and smooth", bass: 3, mid: 2, treble: 2),
        Preset(name: "Warm", detail: "Rich and relaxed", bass: 3, mid: 2, treble: -2),
        Preset(name: "Bright", detail: "Crisp and detailed", bass: -1, mid: 1, treble: 6),
        Preset(name: "Soft", detail: "Easy listening, less treble", bass: 2, mid: 1, treble: -3),
        Preset(name: "R&B", detail: "Smooth bass and vocals", bass: 4, mid: 2, treble: 2),
        Preset(name: "Cinematic", detail: "Big bass, clear detail", bass: 5, mid: 1, treble: 4),
    ]
    public static func isBuiltIn(_ name: String) -> Bool { presets.contains { $0.name.caseInsensitiveCompare(name) == .orderedSame } }

    /// The preset these gains are: the one last chosen if they still match it, else any
    /// preset (built-in first, then `custom`) with exactly these gains.
    public func activePreset(custom: [Preset] = []) -> Preset? {
        let all = Self.presets + custom
        if let n = presetName, let p = all.first(where: { $0.name == n }), p.matches(self) { return p }
        return all.first { $0.matches(self) }
    }
    /// What the panel shows: "Rock", "Rock (edited)" or "Custom".
    public func presetLabel(custom: [Preset] = []) -> String {
        if let p = activePreset(custom: custom) { return p.name }
        if let n = presetName, (Self.presets + custom).contains(where: { $0.name == n }) { return "\(n) (edited)" }
        return "Custom"
    }
    public func applying(_ p: Preset) -> ToneSettings {
        var t = self; t.bassDB = p.bass; t.midDB = p.mid; t.trebleDB = p.treble; t.presetName = p.name; return t
    }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        bassDB = try c.decodeIfPresent(Float.self, forKey: .bassDB) ?? 0
        midDB = try c.decodeIfPresent(Float.self, forKey: .midDB) ?? 0
        trebleDB = try c.decodeIfPresent(Float.self, forKey: .trebleDB) ?? 0
        preventClipping = try c.decodeIfPresent(Bool.self, forKey: .preventClipping) ?? true
        presetName = try c.decodeIfPresent(String.self, forKey: .presetName)
    }
}

/// Saved calibration for a listening position / set of speakers.
public struct CalibrationProfile: Codable, Equatable, Sendable, Identifiable {
    public struct Entry: Codable, Equatable, Sendable {
        public var name: String
        public var calibrationMs: Double?
        public var calibrationSpreadMs: Double?
        public var userDelayMs: Double
        public var reportedLatencyMs: Double?
        public var verifiedResidualMs: Double?
        public var verifiedErrorMs: Double?
    }
    public var id: UUID = UUID()
    public var name: String
    public var created: Date
    public var entries: [String: Entry]   // by device UID
    public var verification: SyncVerification?
}

public final class SettingsStore {
    private let defaults: UserDefaults
    public private(set) var global: GlobalSettings
    public private(set) var devices: [String: DeviceSettings]

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let dec = JSONDecoder()
        global = defaults.data(forKey: "global").flatMap { try? dec.decode(GlobalSettings.self, from: $0) } ?? GlobalSettings()
        devices = defaults.data(forKey: "devices").flatMap { try? dec.decode([String: DeviceSettings].self, from: $0) } ?? [:]
    }

    public func device(_ uid: String) -> DeviceSettings { devices[uid] ?? DeviceSettings() }

    public func update(_ uid: String, _ change: (inout DeviceSettings) -> Void) {
        var s = device(uid)
        change(&s)
        devices[uid] = s
        save()
    }

    public func updateGlobal(_ change: (inout GlobalSettings) -> Void) {
        change(&global)
        save()
    }

    private func save() {
        let enc = JSONEncoder()
        if let d = try? enc.encode(global) { defaults.set(d, forKey: "global") }
        if let d = try? enc.encode(devices) { defaults.set(d, forKey: "devices") }
    }
}

// Tolerant decoding: settings saved by older versions lack newer keys.
extension GlobalSettings: Codable {
    enum CodingKeys: String, CodingKey { case masterVolume, matchDeviceRate, autoSync, liveBufferMs, startLeadMs, driftCorrection, relockThresholdMs, lastFilePath, lastVerification, profiles, tone, tonePresets }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        self.init()
        masterVolume = try c.decodeIfPresent(Float.self, forKey: .masterVolume) ?? masterVolume
        matchDeviceRate = try c.decodeIfPresent(Bool.self, forKey: .matchDeviceRate) ?? matchDeviceRate
        autoSync = try c.decodeIfPresent(Bool.self, forKey: .autoSync) ?? autoSync
        liveBufferMs = try c.decodeIfPresent(Double.self, forKey: .liveBufferMs) ?? liveBufferMs
        startLeadMs = try c.decodeIfPresent(Double.self, forKey: .startLeadMs) ?? startLeadMs
        driftCorrection = try c.decodeIfPresent(DriftCorrection.self, forKey: .driftCorrection) ?? driftCorrection
        relockThresholdMs = try c.decodeIfPresent(Double.self, forKey: .relockThresholdMs) ?? relockThresholdMs
        lastFilePath = try c.decodeIfPresent(String.self, forKey: .lastFilePath)
        lastVerification = try? c.decodeIfPresent(SyncVerification.self, forKey: .lastVerification)
        profiles = (try? c.decodeIfPresent([CalibrationProfile].self, forKey: .profiles)) ?? []
        tone = (try? c.decodeIfPresent(ToneSettings.self, forKey: .tone)) ?? ToneSettings()
        tonePresets = (try? c.decodeIfPresent([ToneSettings.Preset].self, forKey: .tonePresets)) ?? []
    }
}

extension DeviceSettings: Codable {
    enum CodingKeys: String, CodingKey { case enabled, volume, muted, userDelayMs, calibrationMs, calibrationSpreadMs, calibratedAt, reportedLatencyAtCalibrationMs, verifiedResidualMs, verifiedErrorMs, verifiedAt, lastKnownName, lastKnownTransport, originalRate, rateSetByUnison, tone }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        self.init()
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        volume = try c.decodeIfPresent(Float.self, forKey: .volume) ?? 1
        muted = try c.decodeIfPresent(Bool.self, forKey: .muted) ?? false
        userDelayMs = try c.decodeIfPresent(Double.self, forKey: .userDelayMs) ?? 0
        calibrationMs = try c.decodeIfPresent(Double.self, forKey: .calibrationMs)
        calibrationSpreadMs = try c.decodeIfPresent(Double.self, forKey: .calibrationSpreadMs)
        calibratedAt = try c.decodeIfPresent(Date.self, forKey: .calibratedAt)
        reportedLatencyAtCalibrationMs = try c.decodeIfPresent(Double.self, forKey: .reportedLatencyAtCalibrationMs)
        verifiedResidualMs = try c.decodeIfPresent(Double.self, forKey: .verifiedResidualMs)
        verifiedErrorMs = try c.decodeIfPresent(Double.self, forKey: .verifiedErrorMs)
        verifiedAt = try c.decodeIfPresent(Date.self, forKey: .verifiedAt)
        lastKnownName = try c.decodeIfPresent(String.self, forKey: .lastKnownName)
        lastKnownTransport = try c.decodeIfPresent(Transport.self, forKey: .lastKnownTransport)
        originalRate = try c.decodeIfPresent(Double.self, forKey: .originalRate)
        rateSetByUnison = try c.decodeIfPresent(Double.self, forKey: .rateSetByUnison)
        tone = (try? c.decodeIfPresent(ToneSettings.self, forKey: .tone)) ?? ToneSettings()
    }
}
