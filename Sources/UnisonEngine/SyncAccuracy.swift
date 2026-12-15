import Foundation

/// Honest estimate of how well a speaker can be aligned, from what we actually know.
public struct AccuracyEstimate: Sendable {
    public enum Basis: String, Sendable { case measured, reported, manual, unavailable }
    /// ± error of this device's acoustic timing (ms).
    public let plusMinusMs: Double?
    public let basis: Basis
    public let note: String
}

public enum SyncQuality: Sendable {
    case excellent, good, fair, poor, unknown
    public var label: String {
        switch self {
        case .excellent: "Excellent"
        case .good: "Good"
        case .fair: "Fair"
        case .poor: "Poor"
        case .unknown: "Unknown"
        }
    }
    public var explanation: String {
        switch self {
        case .excellent: "Under 5 ms between speakers: perceived as one source."
        case .good: "Under 15 ms: no audible echo; speakers far apart may sound slightly wider."
        case .fair: "15–35 ms: no distinct echo, but sound may be smeared or 'roomy'."
        case .poor: "Over 35 ms: a distinct echo is likely. Calibrate the wireless speakers."
        case .unknown: "Manual mode: accuracy depends on your offsets. Use the sync test to judge by ear."
        }
    }
    public static func from(ms: Double?) -> SyncQuality {
        guard let ms else { return .unknown }
        if ms < 5 { return .excellent }
        if ms < 15 { return .good }
        if ms < 35 { return .fair }
        return .poor
    }
}

public enum AccuracyModel {
    public static func estimate(device: AudioDevice, settings: DeviceSettings, autoSync: Bool, streamStartedAt: Date? = nil) -> AccuracyEstimate {
        guard autoSync else { return AccuracyEstimate(plusMinusMs: nil, basis: .manual, note: "Manual offsets only") }
        if let rep = settings.reportedLatencyAtCalibrationMs, settings.calibrationMs != nil, abs(rep - device.reportedLatencyMs) > 2 {
            return AccuracyEstimate(plusMinusMs: (settings.calibrationSpreadMs ?? 0) / 2 + 15, basis: .measured,
                                    note: "Driver latency changed since calibration — recalibrate")
        }
        // Verified acoustically and the stream has not restarted since: a measured figure.
        if let r = settings.verifiedResidualMs, let se = settings.verifiedErrorMs, let at = settings.verifiedAt,
           streamStartedAt.map({ $0 <= at }) ?? true {
            return AccuracyEstimate(plusMinusMs: abs(r) + 2 * se, basis: .measured,
                                    note: String(format: "Verified at the microphone: %+.2f ms ± %.2f", r, se))
        }
        if let spread = settings.calibrationSpreadMs, settings.calibrationMs != nil {
            // Bluetooth latency re-rolls when its stream restarts: measured here 2–3 ms on
            // ZEB-ASTRA 35 and 22 ms on Zebronics (15 Dec 2026). ±10 ms is an estimate.
            let restarted = settings.verifiedAt != nil || (streamStartedAt.map { s in settings.calibratedAt.map { s > $0 } ?? false } ?? false)
            if device.transport.isWireless {
                return AccuracyEstimate(plusMinusMs: max(1.0, spread / 2 + 10.0), basis: .measured,
                                        note: restarted ? "Calibrated; stream restarted since (±10 ms estimated) — Verify sync to measure"
                                                        : "Calibrated, not yet verified (±10 ms estimated)")
            }
            return AccuracyEstimate(plusMinusMs: max(0.5, spread / 2 + 0.5), basis: .measured, note: "Calibrated acoustically")
        }
        switch device.transport {
        case .builtIn, .pci, .thunderbolt, .fireWire:
            return AccuracyEstimate(plusMinusMs: 1, basis: .reported, note: "Wired: driver latency is reliable")
        case .usb:
            return AccuracyEstimate(plusMinusMs: 2, basis: .reported, note: "USB: driver latency usually reliable")
        case .hdmi, .displayPort:
            return AccuracyEstimate(plusMinusMs: 25, basis: .reported, note: "Displays/TVs add unreported processing delay — calibrate")
        case .bluetooth, .bluetoothLE:
            return AccuracyEstimate(plusMinusMs: 45, basis: .reported, note: "Bluetooth codec/buffer delay is not reported accurately — calibrate")
        case .airPlay:
            return AccuracyEstimate(plusMinusMs: 80, basis: .reported, note: "AirPlay buffering varies — calibrate")
        default:
            return AccuracyEstimate(plusMinusMs: 20, basis: .reported, note: "Unknown transport")
        }
    }

    /// Worst-case disagreement between any two active speakers.
    public static func groupError(_ estimates: [AccuracyEstimate]) -> Double? {
        guard estimates.count >= 2 else { return estimates.first?.plusMinusMs.map { _ in 0 } }
        var vals: [Double] = []
        for e in estimates { guard let v = e.plusMinusMs else { return nil }; vals.append(v) }
        let sorted = vals.sorted(by: >)
        return sorted[0] + sorted[1]
    }
}

/// What a measured inter-speaker offset means acoustically. Based on the precedence
/// effect (fusion of a delayed copy into one source) and two-source comb filtering.
/// Phase is never inverted or "corrected": with separated speakers, the comb pattern
/// depends on where the listener sits, which no single delay can fix everywhere.
public enum AcousticAnalysis {
    public static func describe(offsetMs: Double, uncertaintyMs: Double) -> [String] {
        let worst = offsetMs + 2 * uncertaintyMs
        var out: [String] = []
        let perception: String
        switch worst {
        case ..<1: perception = "Heard as one source: under 1 ms the ear fuses both speakers into a single image."
        case ..<5: perception = "Heard as one source (precedence effect), the image pulled slightly toward the earlier speaker."
        case ..<15: perception = "Fused into one sound for music; sharp clicks may sound faintly doubled, and the sound is wider."
        case ..<35: perception = "No distinct echo on music, but drums and transients are smeared. Recalibrate."
        default: perception = "A distinct echo is likely. Recalibrate, or check that the speaker's latency is stable."
        }
        out.append(perception)
        if offsetMs >= 0.05 {
            let notch = 1 / (2 * offsetMs / 1000)
            out.append(String(format: "Where both speakers are equally loud, this offset puts comb-filter notches from %@ and every %@ above. Room reflections smear them; moving 10 cm toward one speaker changes the offset by up to 0.3 ms.",
                              hz(notch), hz(2 * notch)))
        }
        out.append("Measured at the Mac's microphone. Elsewhere, each metre of path difference adds 2.9 ms.")
        return out
    }

    /// Frequency-dependent delay: does any band disagree between speakers more than the
    /// broadband alignment? (Speaker DSP, crossovers and bass ports delay bands differently.)
    public static func bandNotes(_ v: SyncVerification) -> [String] {
        guard v.entries.count >= 2 else { return [] }
        var out: [String] = []
        let broad = v.offsetMs
        for (k, label) in ["Bass (200–700 Hz)", "Mids (0.7–2.5 kHz)", "Treble (2.5–8 kHz)"].enumerated() {
            let arrivals = v.entries.compactMap { e -> Double? in
                guard k < e.bands.count, let o = e.bands[k].offsetMs else { return nil }
                return e.residualMs + o
            }
            guard arrivals.count == v.entries.count, let a = arrivals.max(), let b = arrivals.min() else { continue }
            if a - b > broad + 1 {
                out.append(String(format: "%@: speakers differ by %.1f ms, more than overall (%.1f ms). The speakers' own processing delays this band differently; one delay per speaker cannot align every band, so SyncWave aligns the broadband arrival that the ear uses for timing.", label, a - b, broad))
            }
        }
        return out
    }

    private static func hz(_ f: Double) -> String { f >= 1000 ? String(format: "%.1f kHz", f / 1000) : String(format: "%.0f Hz", f) }
}
