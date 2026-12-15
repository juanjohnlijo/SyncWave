import Accelerate
import AVFoundation
import CoreAudio
import Foundation
import SyncCore

/// Arrival time of one frequency band of the probe, relative to the broadband arrival.
public struct BandDelay: Sendable, Codable, Equatable {
    public let label: String
    public let lo: Double, hi: Double
    /// ms later (+) or earlier (−) than the speaker's broadband arrival; nil = not measured.
    public let offsetMs: Double?
}

public struct CalibrationResult: Identifiable, Sendable {
    public var id: String { uid }
    public let uid: String
    public let name: String
    /// Measurement pass: how much later than predicted the probe was heard (ms), robust median.
    public let residualMs: Double?
    public let spreadMs: Double?
    /// Standard error of that median (ms), from the probe-to-probe scatter.
    public let standardErrorMs: Double?
    public let snrDB: Double?
    public let validProbes: Int
    public let totalProbes: Int
    public let message: String
    public let bands: [BandDelay]
    /// Verification: after correction, how far from its target this speaker was still heard.
    public let verifiedResidualMs: Double?
    public let verifiedErrorMs: Double?
    /// Corrections applied in total (measurement + re-verification).
    public let corrections: Int
    public var ok: Bool { residualMs != nil || verifiedResidualMs != nil }
}

/// The measured (not estimated) relative timing of the speakers at the microphone.
public struct SyncVerification: Sendable, Codable, Equatable {
    public struct Entry: Sendable, Codable, Equatable {
        public let uid: String
        public let name: String
        public let residualMs: Double
        public let standardErrorMs: Double
        public let bands: [BandDelay]
        /// Half the range this speaker's latency was measured to jump or wander over
        /// during the session (ms). Included in `standardErrorMs`.
        public var instabilityMs: Double? = nil
    }
    public let date: Date
    public let entries: [Entry]
    /// Largest arrival difference between any two verified speakers (ms).
    public var offsetMs: Double {
        guard let a = entries.map(\.residualMs).max(), let b = entries.map(\.residualMs).min() else { return 0 }
        return a - b
    }
    /// 1-sigma uncertainty of `offsetMs`, from the two extreme speakers' standard errors.
    public var uncertaintyMs: Double {
        guard let hi = entries.max(by: { $0.residualMs < $1.residualMs }),
              let lo = entries.min(by: { $0.residualMs < $1.residualMs }) else { return 0 }
        return (hi.standardErrorMs * hi.standardErrorMs + lo.standardErrorMs * lo.standardErrorMs).squareRoot()
    }
}

public struct CalibrationReport: Sendable {
    public let results: [CalibrationResult]
    public let verification: SyncVerification?
}

public enum CalibrationError: Error, CustomStringConvertible {
    case noMicrophone, micDenied, busy, noSpeakers, captureFailed(String), silent
    public var description: String {
        switch self {
        case .noMicrophone: "No suitable microphone found. Calibration uses the built-in or a USB microphone (never a Bluetooth mic, which would switch the headset to low-quality hands-free mode)."
        case .micDenied: "Microphone access is denied. Allow SyncWave in System Settings › Privacy & Security › Microphone."
        case .busy: "Calibration is already running."
        case .noSpeakers: "Enable at least one speaker to calibrate."
        case .captureFailed(let s): "Microphone capture failed: \(s)"
        case .silent: "The microphone recorded silence. Check microphone permission and input volume."
        }
    }
}

/// Acoustic latency calibration with verification.
///
/// 1. Measure: each speaker in turn plays sweep probes scheduled to be *heard* at time P
///    (using its current compensation). A host-timestamped microphone records them and a
///    matched filter finds when each really arrived. The robust median of the differences
///    is the latency the driver did not report (Bluetooth codec/buffer, speaker DSP …).
/// 2. Apply it.
/// 3. Verify: measure every speaker again with the new compensation. A residual larger
///    than the measurement noise is corrected and verified once more.
///
/// Every speaker is measured through the same microphone, so the microphone's own
/// unknown delay is common to all and cancels for relative sync. Alignment is exact at
/// the microphone position; elsewhere each metre of path difference adds ~2.9 ms.
public final class Calibrator {
    public let measureProbes = 4
    public let verifyProbes = 3
    public let maxVerifyPasses = 2
    /// Probe spacing: the 0.4 s sweep plus 0.65 s for the room to decay.
    let probeInterval = 1.05
    static let bands: [(String, Double, Double)] = [("Bass", 200, 700), ("Mid", 700, 2500), ("Treble", 2500, 8000)]
    private unowned let engine: SyncEngine

    public init(engine: SyncEngine) { self.engine = engine }

    /// Main thread. `verifyOnly` skips the measurement pass: it checks the current sync
    /// and only corrects a speaker that is measurably off.
    public func run(uids: [String], verifyOnly: Bool = false, progress: @escaping (String, Double) -> Void,
                    completion: @escaping (Result<CalibrationReport, CalibrationError>) -> Void) {
        guard !engine.isCalibrating else { completion(.failure(.busy)); return }
        guard let mic = DeviceEnumerator.calibrationMicrophone() else { completion(.failure(.noMicrophone)); return }
        if engine.state == .playing { engine.pause() }
        if !engine.settings.global.autoSync { engine.setAutoSync(true) }
        let targets = engine.probeTargets(uids)
        guard !targets.isEmpty else { completion(.failure(.noSpeakers)); return }
        engine.isCalibrating = true
        let finish: (Result<CalibrationReport, CalibrationError>) -> Void = { [weak self] r in
            DispatchQueue.main.async {
                guard let self else { return }
                if case .success(let rep) = r, let v = rep.verification { self.engine.recordVerification(v) }
                self.engine.isCalibrating = false
                completion(r)
            }
        }
        requestMicAccess { granted in
            guard granted else { finish(.failure(.micDenied)); return }
            DispatchQueue.global(qos: .userInitiated).async {
                finish(self.session(mic: mic, targets: targets, verifyOnly: verifyOnly) { msg, frac in DispatchQueue.main.async { progress(msg, frac) } })
            }
        }
    }

    private func requestMicAccess(_ done: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: done(true)
        case .notDetermined: AVCaptureDevice.requestAccess(for: .audio) { ok in DispatchQueue.main.async { done(ok) } }
        default: done(false)
        }
    }

    // MARK: Session

    private struct Shot { let heardAtNs: Int64; let compMs: Double }
    struct Estimate {
        let medianMs: Double, seMs: Double, spreadMs: Double, kept: Int, total: Int, bestSNR: Double?
        let bands: [BandDelay]
        var probes: String = ""
        /// Absolute latency each good probe implies (compensation used + residual), ms.
        var absolutes: [Double] = []
    }

    private final class Recorder {
        let cap: OpaquePointer
        let rate: Double
        let inLatNs: Double
        init(cap: OpaquePointer, rate: Double, inLatNs: Double) { self.cap = cap; self.rate = rate; self.inLatNs = inLatNs }
        var length: Int { Int(sc_capture_length(cap)) }
        /// Host time at which capture sample `i` reached the microphone.
        func acousticTime(_ i: Double) -> Double { sc_capture_time_ns(cap, i) - inLatNs }
        /// Capture index heard at host time `t` (inverse of acousticTime).
        func index(at t: Double) -> Double {
            var i = max(0, (t - acousticTime(0)) / 1e9 * rate)
            for _ in 0..<3 { i += (t - acousticTime(i)) / 1e9 * rate }
            return i
        }
    }

    private func session(mic: InputDevice, targets: [SyncEngine.ProbeTarget], verifyOnly: Bool,
                         progress: (String, Double) -> Void) -> Result<CalibrationReport, CalibrationError> {
        let micRate = mic.nominalRate > 0 ? mic.nominalRate : 48000
        let perSpeaker = (verifyOnly ? 0 : measureProbes) + verifyProbes * maxVerifyPasses
        let totalSec = Double(targets.count * perSpeaker) * (probeInterval + 0.4) + 6
        guard let cap = sc_capture_create(UInt32(micRate * totalSec), micRate) else { return .failure(.captureFailed("allocation")) }
        defer { sc_capture_destroy(cap) }
        var procID: AudioDeviceIOProcID?
        do {
            try check(AudioDeviceCreateIOProcID(mic.objectID, sc_capture_ioproc_ptr(), UnsafeMutableRawPointer(cap), &procID), "create mic IOProc")
            sc_capture_arm(cap)
            try check(AudioDeviceStart(mic.objectID, procID), "start \(mic.name)")
        } catch {
            if let p = procID { AudioDeviceDestroyIOProcID(mic.objectID, p) }
            return .failure(.captureFailed("\(error)"))
        }
        defer {
            sc_capture_disarm(cap)
            AudioDeviceStop(mic.objectID, procID)
            AudioDeviceDestroyIOProcID(mic.objectID, procID!)
        }
        let rec = Recorder(cap: cap, rate: micRate, inLatNs: Double(mic.latencyFrames) / micRate * 1e9)
        logInfo("calibration", "Recording with \(mic.name) @ \(Int(micRate)) Hz; \(verifyOnly ? "verifying" : "measuring") \(targets.count) speaker(s)")
        usleep(300_000) // let the input settle
        guard rec.length > 0 else { return .failure(.captureFailed("no input received from \(mic.name)")) }

        let clips = Dictionary(uniqueKeysWithValues: targets.map { t -> (String, ClipBuffer) in
            let c = ClipBuffer(Signals.probe(rate: t.rate), seconds: totalSec)
            engine.retain(c)
            return (t.uid, c)
        })
        let steps = Double(targets.count * ((verifyOnly ? 0 : measureProbes) + verifyProbes))
        var step = 0.0
        var lastHeard: Int64 = 0

        /// Play `count` probes on one speaker, sequentially, and return when they will be heard.
        func play(_ t: SyncEngine.ProbeTarget, count: Int, verb: String) -> [Shot] {
            var shots: [Shot] = []
            let clip = clips[t.uid]!
            for k in 0..<count {
                progress("\(verb) \(t.name) (\(k + 1)/\(count))", min(1, step / steps))
                let compMs = Double(sc_output_compensation_ns(t.core)) / 1e6
                let lead = max(150, compMs + t.ioAheadMs + 60)
                let heardAt = max(lastHeard + Int64(probeInterval * 1e9), sc_now_ns() + Int64(lead * 1e6))
                // The previous probe on this output must have finished rendering first.
                let waitRender = lastHeard + Int64(Signals.probeDuration * 1e9) + 20_000_000 - sc_now_ns()
                if waitRender > 0 { usleep(UInt32(waitRender / 1000)) }
                sc_output_schedule_clip(t.core, clip.ptr.baseAddress, UInt32(clip.ptr.count), heardAt, 1.0)
                shots.append(Shot(heardAtNs: heardAt, compMs: compMs))
                lastHeard = heardAt
                step += 1
                let until = heardAt - Int64(lead * 1e6) + 200_000_000
                let w = until - sc_now_ns()
                if w > 0 { usleep(UInt32(w / 1000)) }
            }
            return shots
        }
        func finishSpeaker(_ t: SyncEngine.ProbeTarget) {
            // Wait until the last probe has played on this output, then release it.
            let w = lastHeard + Int64((Signals.probeDuration + 0.05) * 1e9) - sc_now_ns()
            if w > 0 { usleep(UInt32(w / 1000)) }
            sc_output_schedule_clip(t.core, nil, 0, 0, 0)
        }
        func waitRecorded() {
            // Analysis window reaches 0.45 s past the expected arrival, plus the probe.
            let until = lastHeard + Int64((0.45 + Signals.probeDuration + 0.15) * 1e9) + Int64(rec.inLatNs)
            let w = until - sc_now_ns()
            if w > 0 { usleep(UInt32(w / 1000)) }
        }

        var results: [String: (first: Estimate?, verify: Estimate?, corrections: Int, msg: String)] = [:]
        for t in targets { results[t.uid] = (nil, nil, 0, "") }
        var absolutesBy: [String: [Double]] = [:]

        // 1. Measurement pass.
        if !verifyOnly {
            var shotsBy: [String: [Shot]] = [:]
            for t in targets { shotsBy[t.uid] = play(t, count: measureProbes, verb: "Measuring"); finishSpeaker(t) }
            waitRecorded()
            if let e = silentCheck(cap) { return .failure(e) }
            for t in targets {
                let est = analyze(rec, shotsBy[t.uid]!, t.name)
                results[t.uid]!.first = est
                absolutesBy[t.uid, default: []] += est?.absolutes ?? []
                if let est {
                    apply(t, est)
                    results[t.uid]!.corrections += 1
                    logInfo("calibration", "\(t.name): heard \(fmt(est.medianMs)) ms vs prediction (±\(fmt2(est.seMs)) ms s.e., \(est.kept)/\(est.total) probes, spread \(fmt2(est.spreadMs)) ms, SNR \(Int(est.bestSNR ?? 0)) dB) probes [\(est.probes)]")
                } else {
                    results[t.uid]!.msg = unheardMessage(rec, shotsBy[t.uid]!, t.name)
                }
            }
        }

        // 2. Verification passes (speakers that were heard, or all in verify-only mode).
        var pending = targets.filter { verifyOnly || results[$0.uid]!.first != nil }
        for pass in 0..<maxVerifyPasses where !pending.isEmpty {
            var shotsBy: [String: [Shot]] = [:]
            for t in pending { shotsBy[t.uid] = play(t, count: verifyProbes, verb: pass == 0 ? "Verifying" : "Re-verifying"); finishSpeaker(t) }
            waitRecorded()
            if verifyOnly && pass == 0, let e = silentCheck(cap) { return .failure(e) }
            var again: [SyncEngine.ProbeTarget] = []
            for t in pending {
                guard let est = analyze(rec, shotsBy[t.uid]!, t.name) else {
                    if results[t.uid]!.verify == nil { results[t.uid]!.msg = unheardMessage(rec, shotsBy[t.uid]!, t.name) }
                    continue
                }
                results[t.uid]!.verify = est
                absolutesBy[t.uid, default: []] += est.absolutes
                let tolerance = max(0.5, 3 * est.seMs)
                logInfo("calibration", "\(t.name): verification \(pass + 1) residual \(fmt(est.medianMs)) ms ±\(fmt2(est.seMs)) (tolerance \(fmt2(tolerance))) probes [\(est.probes)]")
                if abs(est.medianMs) > tolerance && pass + 1 < maxVerifyPasses {
                    apply(t, est)
                    results[t.uid]!.corrections += 1
                    again.append(t)
                }
            }
            pending = again
            if !again.isEmpty { step = max(0, step - Double(again.count * verifyProbes)) } // progress for the extra pass
        }
        progress("Analyzing", 1)
        if sc_capture_glitches(cap) > 0 { logWarn("calibration", "Microphone input had \(sc_capture_glitches(cap)) dropouts; timing was taken from per-block timestamps") }

        var out: [CalibrationResult] = []
        var entries: [SyncVerification.Entry] = []
        for t in targets {
            var r = results[t.uid]!
            // How much did this speaker's true latency move during the session? Use values
            // confirmed by a second probe within 1.5 ms (a lone probe may be a misdetection).
            let absList = absolutesBy[t.uid] ?? []
            let supported = absList.filter { a in absList.filter { Swift.abs($0 - a) <= 1.5 }.count >= 2 }
            var instability = 0.0
            var unstable = false
            if let lo = supported.min(), let hi = supported.max(), r.verify != nil {
                instability = (hi - lo) / 2
                if hi - lo > 3 {
                    // Latency jumps between states: chasing the last one moves the error
                    // around. Align to the middle of the measured range instead.
                    unstable = true
                    let mid = (lo + hi) / 2
                    let now = Double(sc_output_compensation_ns(t.core)) / 1e6
                    DispatchQueue.main.sync { engine.applyCalibration(uid: t.uid, compUsedMs: now, residualMs: mid - now, spreadMs: hi - lo) }
                    r.corrections += 1
                    r.msg = String(format: "Latency jumped between %.1f and %.1f ms during calibration (Bluetooth buffer changing state). Aligned to the middle: expect up to ±%.1f ms at any moment.", lo, hi, instability)
                    logWarn("calibration", "\(t.name): \(r.msg)")
                }
            }
            let first = r.first, ver = r.verify
            var msg = r.msg
            if msg.isEmpty {
                if let v = ver, abs(v.medianMs) > max(0.5, 3 * v.seMs) {
                    msg = "Still \(fmt2(abs(v.medianMs))) ms off after \(r.corrections) corrections: this speaker's latency is not stable between probes"
                } else if let e = ver ?? first, e.spreadMs > 6 {
                    msg = "Inconsistent probes (spread \(fmt2(e.spreadMs)) ms): noisy room or varying Bluetooth buffering"
                } else if ver == nil {
                    msg = "Measured, but verification could not hear it"
                } else { msg = "OK" }
            }
            let bands = (first ?? ver)?.bands ?? []
            out.append(CalibrationResult(uid: t.uid, name: t.name, residualMs: first?.medianMs, spreadMs: (first ?? ver)?.spreadMs,
                                         standardErrorMs: first?.seMs, snrDB: (first ?? ver)?.bestSNR,
                                         validProbes: (first ?? ver)?.kept ?? 0, totalProbes: (first ?? ver)?.total ?? measureProbes,
                                         message: msg, bands: bands, verifiedResidualMs: ver?.medianMs, verifiedErrorMs: ver?.seMs,
                                         corrections: r.corrections))
            if let v = ver {
                var e = SyncVerification.Entry(uid: t.uid, name: t.name, residualMs: unstable ? 0 : v.medianMs,
                                               standardErrorMs: (v.seMs * v.seMs + instability * instability).squareRoot(), bands: v.bands)
                e.instabilityMs = instability
                entries.append(e)
            }
        }
        let verification = entries.isEmpty ? nil : SyncVerification(date: Date(), entries: entries)
        if let v = verification, entries.count >= 2 {
            logInfo("calibration", "Verified at the microphone: speakers within \(fmt2(v.offsetMs)) ± \(fmt2(v.uncertaintyMs)) ms")
        }
        return .success(CalibrationReport(results: out, verification: verification))
    }

    private func apply(_ t: SyncEngine.ProbeTarget, _ est: Estimate) {
        let compMs = Double(sc_output_compensation_ns(t.core)) / 1e6
        DispatchQueue.main.sync {
            engine.applyCalibration(uid: t.uid, compUsedMs: compMs, residualMs: est.medianMs, spreadMs: est.spreadMs)
        }
    }

    private func silentCheck(_ cap: OpaquePointer) -> CalibrationError? {
        let len = Int(sc_capture_length(cap))
        guard len > 0 else { return .captureFailed("no input received") }
        var peak: Float = 0
        vDSP_maxmgv(sc_capture_data(cap), 1, &peak, vDSP_Length(len))
        return peak > 1e-5 ? nil : .silent
    }

    private func unheardMessage(_ rec: Recorder, _ shots: [Shot], _ name: String) -> String {
        let snr = shots.compactMap { probeArrival(rec, $0)?.snr }.max() ?? 0
        let m = "Could not hear this speaker clearly (best SNR \(Int(snr)) dB, needs 12). Raise its volume or move it closer to the Mac's microphone."
        logWarn("calibration", "\(name): \(m)")
        return m
    }

    // MARK: Analysis

    private static var refCache: [Double: (i: [Float], q: [Float], bands: [(Range<Int>, [Float], [Float])])] = [:]
    private static let cacheLock = NSLock()
    static func references(rate: Double) -> (i: [Float], q: [Float], bands: [(Range<Int>, [Float], [Float])]) {
        cacheLock.lock(); defer { cacheLock.unlock() }
        if let r = refCache[rate] { return r }
        let i = Signals.probe(rate: rate), q = Signals.probe(rate: rate, quadrature: true)
        let bands = Self.bands.map { (_, lo, hi) -> (Range<Int>, [Float], [Float]) in
            let r = Signals.probeBand(rate: rate, lo: lo, hi: hi)
            let fade = Int(rate * 0.005)
            func slice(_ x: [Float]) -> [Float] {
                var s = Array(x[r])
                for k in 0..<min(fade, s.count / 2) {
                    let w = Float(0.5 - 0.5 * cos(Double.pi * Double(k) / Double(fade)))
                    s[k] *= w; s[s.count - 1 - k] *= w
                }
                return s
            }
            return (r, slice(i), slice(q))
        }
        let v = (i, q, bands)
        refCache[rate] = v
        return v
    }

    struct Arrival { let residualMs: Double; let snr: Double; let bands: [Double?] }

    /// One probe: residual (heard − scheduled), SNR, and each band's arrival vs broadband.
    private func probeArrival(_ rec: Recorder, _ shot: Shot) -> Arrival? {
        let refs = Self.references(rate: rec.rate)
        let center = rec.index(at: Double(shot.heardAtNs))
        let lo = Int(center - 0.30 * rec.rate), hi = Int(center + 0.45 * rec.rate) + refs.i.count
        guard lo >= 0, hi <= rec.length else { return nil }
        let window = Array(UnsafeBufferPointer(start: sc_capture_data(rec.cap) + lo, count: hi - lo))
        guard let (lag, snr) = Self.findArrival(signal: window, reference: refs.i, quadrature: refs.q, rate: rec.rate) else { return nil }
        let arrivalNs = rec.acousticTime(Double(lo) + lag)
        var bands: [Double?] = []
        for (range, bi, bq) in refs.bands {
            // Search ±40 ms around where this band of the sweep should be.
            let expect = Int(lag) + range.lowerBound
            let a = max(0, expect - Int(0.04 * rec.rate)), b = min(window.count, expect + Int(0.04 * rec.rate) + bi.count)
            guard b - a > bi.count, let (bl, bs) = Self.findArrival(signal: Array(window[a..<b]), reference: bi, quadrature: bq, rate: rec.rate), bs >= 10 else {
                bands.append(nil); continue
            }
            bands.append((Double(a) + bl - Double(range.lowerBound) - lag) / rec.rate * 1000)
        }
        return Arrival(residualMs: (arrivalNs - Double(shot.heardAtNs)) / 1e6, snr: snr, bands: bands)
    }

    private func analyze(_ rec: Recorder, _ shots: [Shot], _ name: String) -> Estimate? {
        var good: [Arrival] = []
        var bestSNR: Double?
        var absolutes: [Double] = []
        for s in shots {
            guard let a = probeArrival(rec, s) else { continue }
            if a.snr >= 12 { absolutes.append(s.compMs + a.residualMs) }
            bestSNR = max(bestSNR ?? a.snr, a.snr)
            logDebug("calibration", "\(name) probe: residual \(String(format: "%+.2f", a.residualMs)) ms, SNR \(String(format: "%.1f", a.snr)) dB")
            if a.snr >= 12 { good.append(a) }
        }
        guard let r = Self.robust(good.map(\.residualMs)) else { return nil }
        let bands = Self.bands.enumerated().map { (k, b) -> BandDelay in
            let vals = good.compactMap { $0.bands[k] }
            let m = Self.robust(vals)
            return BandDelay(label: b.0, lo: b.1, hi: b.2, offsetMs: (m?.kept ?? 0) >= 2 ? m!.median : nil)
        }
        let list = good.map { String(format: "%+.2f@%.0fdB", $0.residualMs, $0.snr) }.joined(separator: " ")
        return Estimate(medianMs: r.median, seMs: r.se, spreadMs: r.spread, kept: r.kept, total: shots.count, bestSNR: bestSNR, bands: bands, probes: list, absolutes: absolutes)
    }

    /// Median with outlier rejection (> max(1.5 ms, 3·MAD) from the median) and its
    /// standard error (floored at 0.05 ms: sub-sample interpolation limit at 48 kHz).
    static func robust(_ xs: [Double]) -> (median: Double, se: Double, spread: Double, kept: Int)? {
        guard xs.count >= 2 else { return nil }
        func median(_ v: [Double]) -> Double {
            let s = v.sorted(), n = s.count
            return n % 2 == 1 ? s[n / 2] : 0.5 * (s[n / 2 - 1] + s[n / 2])
        }
        let m0 = median(xs)
        let mad = 1.4826 * median(xs.map { abs($0 - m0) })
        let kept = xs.filter { abs($0 - m0) <= max(1.5, 3 * mad) }
        guard kept.count >= 2 else { return nil }
        let m = median(kept)
        let mean = kept.reduce(0, +) / Double(kept.count)
        let sd = (kept.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(kept.count - 1)).squareRoot()
        return (m, max(0.05, sd / Double(kept.count).squareRoot()), kept.max()! - kept.min()!, kept.count)
    }

    /// Analytic matched filter (in-phase + quadrature references give a smooth envelope
    /// without carrier ripple). Returns the fractional sample lag of the earliest strong
    /// arrival and the envelope peak-to-RMS ratio in dB.
    static func findArrival(signal: [Float], reference: [Float], quadrature: [Float], rate: Double = 48000) -> (Double, Double)? {
        let m = reference.count
        guard signal.count > m, quadrature.count == m else { return nil }
        let lags = signal.count - m + 1
        var ci = [Float](repeating: 0, count: lags), cq = [Float](repeating: 0, count: lags)
        vDSP_conv(signal, 1, reference, 1, &ci, 1, vDSP_Length(lags), vDSP_Length(m))
        vDSP_conv(signal, 1, quadrature, 1, &cq, 1, vDSP_Length(lags), vDSP_Length(m))
        var env = [Float](repeating: 0, count: lags)
        vDSP_vdist(ci, 1, cq, 1, &env, 1, vDSP_Length(lags)) // sqrt(ci^2 + cq^2)
        var maxV: Float = 0
        var maxI: vDSP_Length = 0
        vDSP_maxvi(env, 1, &maxV, &maxI, vDSP_Length(lags))
        var rms: Float = 0
        vDSP_rmsqv(env, 1, &rms, vDSP_Length(lags))
        guard maxV > 0, rms > 0 else { return nil }
        // Direct sound arrives first; a reflection may be stronger. Take the earliest
        // local peak above half the maximum within 15 ms before the global maximum, and
        // well clear of the noise (6× the median envelope ≈ 7σ for Gaussian noise, so a
        // noise lobe is never mistaken for the direct sound at low SNR).
        var sortedEnv = env
        vDSP_vsort(&sortedEnv, vDSP_Length(lags), 1)
        let floor = 6 * sortedEnv[lags / 2]
        let win = Int(rate * 0.015)
        var best = Int(maxI)
        var i = max(1, Int(maxI) - win)
        while i < Int(maxI) {
            if env[i] >= max(0.5 * maxV, floor) && env[i] >= env[i - 1] && env[i] >= env[i + 1] { best = i; break }
            i += 1
        }
        var frac = 0.0
        if best > 0 && best < lags - 1 {
            let a = Double(env[best - 1]), b = Double(env[best]), c = Double(env[best + 1])
            let d = a - 2 * b + c
            if abs(d) > 1e-12 { frac = 0.5 * (a - c) / d }
        }
        return (Double(best) + frac, 20 * log10(Double(maxV / rms)))
    }
}

private func fmt(_ v: Double) -> String { String(format: "%+.2f", v) }
private func fmt2(_ v: Double) -> String { String(format: "%.2f", v) }
