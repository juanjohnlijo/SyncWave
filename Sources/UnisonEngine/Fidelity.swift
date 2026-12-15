import Foundation
import SyncCore

/// What happens to the audio on its way to one speaker, stated plainly.
public struct SignalPath: Sendable {
    public enum Grade: Int, Sendable, Comparable {
        case bitPerfect = 0      // samples delivered unmodified
        case transparent = 1     // drift-correction resampling, measured below audibility
        case resampled = 2       // rate conversion between different sample rates
        case lossyLink = 3       // the transport itself is lossy (Bluetooth)
        case degraded = 4        // hands-free profile etc.
        case idle = 5
        public static func < (a: Grade, b: Grade) -> Bool { a.rawValue < b.rawValue }
    }
    public let grade: Grade
    public let headline: String
    public let details: [String]

    // Figures measured by the test suite (Tests/SyncCoreTests, FidelityTests).
    public static let measuredFlatness = "±0.001 dB to 20 kHz"
    public static let measuredResidual = "THD+N ≤ −137 dB"

    static func describe(device: AudioDevice?, settings: DeviceSettings, running: Bool, stats: SCOutputStats?, isMaster: Bool, engine: SyncEngine) -> SignalPath {
        // Before playback the path is not decided yet (play() matches rates first).
        guard let d = device, running, engine.state == .playing || engine.state == .paused else { return SignalPath(grade: .idle, headline: "Not playing", details: []) }
        let srcRate = sc_engine_src_rate(engine.core)
        let srcCh = Int(sc_engine_channels(engine.core))
        let live = engine.mode == .system
        var details: [String] = []
        var grade: Grade

        let sameRate = abs(d.nominalRate - srcRate) < 0.5
        if live {
            grade = sameRate ? .transparent : .resampled
            details.append(sameRate ? "Follows the system mix clock with sub-ppm resampling (\(measuredFlatness), \(measuredResidual))"
                                    : "Resampled \(fmtRate(srcRate)) → \(fmtRate(d.nominalRate)) (192-tap sinc, \(measuredResidual))")
        } else if sameRate && isMaster {
            grade = .bitPerfect
            details.append("Clock master: original samples at \(fmtRate(srcRate)), unmodified")
        } else if sameRate, let st = stats, st.clock_sibling, !st.sibling_fallback {
            grade = .bitPerfect
            details.append("Shares the clock master's hardware clock: original samples at \(fmtRate(srcRate)), unmodified, aligned to the nearest sample")
        } else if sameRate, let st = stats, st.sibling_fallback {
            grade = .transparent
            details.append("Reports the master's clock domain, but drift was measured, so it is resampled by a few ppm (\(measuredFlatness), \(measuredResidual))")
        } else if sameRate {
            grade = .transparent
            details.append("Follows its own clock by resampling a few ppm (\(measuredFlatness), \(measuredResidual)). Only one speaker can be the bit-perfect clock master.")
        } else {
            grade = .resampled
            let why: String
            if !d.supports(rate: srcRate) { why = "this device does not support \(fmtRate(srcRate))" }
            else if !engine.settings.global.matchDeviceRate { why = "sample-rate matching is off" }
            else { why = "switching the device rate did not take effect" }
            details.append("Resampled \(fmtRate(srcRate)) → \(fmtRate(d.nominalRate)) because \(why) (192-tap sinc, \(measuredResidual))")
        }

        let devCh = d.outputChannels
        let chName = ChannelMap.name(srcCh)
        if devCh == 1 { details.append("Mono device: channels are summed"); grade = max(grade, .resampled) }
        else if srcCh == 1 { details.append("Mono source on both channels") }
        else if devCh >= srcCh { details.append("\(chName.capitalized), every channel untouched") }
        else { details.append("\(chName) → stereo downmix (ITU-R BS.775), device has \(devCh) channels") }

        let tone = engine.settings.global.tone
        let own = settings.tone
        if stats?.tone_active == true {
            let gb = tone.enabled ? tone.bassDB : 0, gm = tone.enabled ? tone.midDB : 0, gt = tone.enabled ? tone.trebleDB : 0
            let ob = own.enabled ? own.bassDB : 0, om = own.enabled ? own.midDB : 0, ot = own.enabled ? own.trebleDB : 0
            let src = tone.enabled && own.enabled && !own.isFlat ? "general + this speaker" : own.enabled && !own.isFlat ? "this speaker only" : "general"
            details.append(String(format: "Tone controls (%@): bass %+.1f, mid %+.1f, treble %+.1f dB (64-bit biquads, no added delay)%@", src,
                                  max(-18, min(18, gb + ob)), max(-18, min(18, gm + om)), max(-18, min(18, gt + ot)),
                                  tone.preventClipping ? "; level lowered by the boost so it cannot clip" : ""))
            if grade == .bitPerfect { grade = .transparent }
        } else if tone.enabled || own.enabled {
            details.append("Tone controls on but flat: bypassed, samples untouched")
        }
        let gain = settings.muted ? 0 : settings.volume * engine.settings.global.masterVolume
        if gain == 1 { details.append("Unity gain: no digital volume") }
        else if gain == 0 { details.append("Muted") }
        else {
            details.append(String(format: "Digital volume %.1f dB (exact in 32-bit float; set 100%% and use the speaker's own volume for full DAC resolution)", 20 * log10(Double(gain))))
            if grade == .bitPerfect { grade = .transparent }
        }

        if d.isHandsFreeProfile {
            grade = .degraded
            details.append("Bluetooth hands-free mode (\(fmtRate(d.nominalRate))): heavily reduced quality. Another app is using this headset's microphone.")
        } else if d.transport.isBluetooth {
            grade = max(grade, .lossyLink)
            details.append("Bluetooth re-encodes audio with a lossy codec (AAC or SBC, chosen by macOS) before sending it. SyncWave cannot bypass this.")
        } else if d.transport == .builtIn && d.name.localizedCaseInsensitiveContains("speaker") {
            details.append("macOS applies Apple's speaker tuning (EQ and driver protection) to built-in speakers after SyncWave. No app can bypass it.")
        } else if d.transport == .airPlay {
            details.append("AirPlay transport and its encoding are handled by macOS")
        }

        let headline: String
        switch grade {
        case .bitPerfect: headline = "Bit-perfect"
        case .transparent: headline = sameRate ? "Drift-corrected" : "Transparent"
        case .resampled: headline = sameRate ? "Processed" : "Resampled \(fmtRate(srcRate)) → \(fmtRate(d.nominalRate))"
        case .lossyLink: headline = "Lossy Bluetooth link"
        case .degraded: headline = "Degraded (hands-free)"
        case .idle: headline = "Not playing"
        }
        return SignalPath(grade: grade, headline: headline, details: details)
    }
}
