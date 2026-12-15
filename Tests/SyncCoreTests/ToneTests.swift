import XCTest
@testable import SyncCore
import UnisonEngine

/// Three-band tone control: measured on real processed samples, not on the design.
final class ToneTests: XCTestCase {
    func make(_ rate: Double, _ b: Float, _ m: Float, _ t: Float, enabled: Bool = true, headroom: Bool = false) -> (OpaquePointer, OpaquePointer) {
        let p = sc_tone_params_create()!
        sc_tone_params_set(p, enabled, b, m, t, headroom)
        let s = sc_tone_create(p, rate)!
        return (p, s)
    }
    func run(_ s: OpaquePointer, _ chans: inout [[Float]]) -> Bool {
        // Planar buffer owned here, so the pointers stay valid during the call.
        let n = chans[0].count, nch = chans.count
        let buf = UnsafeMutablePointer<Float>.allocate(capacity: n * nch)
        defer { buf.deallocate() }
        for c in 0..<nch { chans[c].withUnsafeBufferPointer { (buf + c * n).update(from: $0.baseAddress!, count: n) } }
        let ptrs = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: nch)
        defer { ptrs.deallocate() }
        var any = false
        var off = 0
        while off < n {
            let len = min(512, n - off)
            for c in 0..<nch { ptrs[c] = buf + c * n + off }
            if sc_tone_process(s, ptrs, UInt32(nch), UInt32(len)) { any = true }
            off += len
        }
        for c in 0..<nch { chans[c] = Array(UnsafeBufferPointer(start: buf + c * n, count: n)) }
        return any
    }
    func sine(_ f: Double, _ rate: Double, _ secs: Double, amp: Double = 0.5) -> [Float] {
        (0..<Int(rate * secs)).map { Float(amp * sin(2 * .pi * f * Double($0) / rate)) }
    }
    /// Steady-state gain (dB) and phase (rad) of a processed sine vs the input sine.
    func gainPhase(_ y: [Float], _ f: Double, _ rate: Double, skip: Int) -> (Double, Double) {
        var si = 0.0, co = 0.0
        let n = y.count - skip
        for i in skip..<y.count { let w = 2 * .pi * f * Double(i) / rate; si += Double(y[i]) * sin(w); co += Double(y[i]) * cos(w) }
        let amp = 2 * (si * si + co * co).squareRoot() / Double(n)
        return (20 * log10(amp / 0.5), atan2(co, si))
    }

    func testDisabledAndFlatAreBitExactBypass() {
        let rate = 48000.0
        var x = [sine(997, rate, 1), sine(3000, rate, 1)]
        let orig = x
        let (p1, s1) = make(rate, 9, -4, 6, enabled: false, headroom: true)
        XCTAssertFalse(run(s1, &x))
        let (p2, s2) = make(rate, 0, 0, 0, enabled: true, headroom: true)
        XCTAssertFalse(run(s2, &x))
        XCTAssertEqual(x, orig, "bypass must not alter a single sample")
        print("tone bypass: disabled and flat both bit-exact (0 of \(x[0].count * 2) samples changed)")
        [s1, s2].forEach { sc_tone_destroy($0) }; [p1, p2].forEach { sc_tone_params_destroy($0) }
    }

    func testBandsMeasuredAndIndependent() {
        let rate = 48000.0
        let probes: [Double] = [40, 120, 1000, 6000, 15000]
        var lines: [String] = []
        for (band, gains) in [("bass", (Float(12), Float(0), Float(0))), ("bass", (-12, 0, 0)), ("mid", (0, 12, 0)), ("mid", (0, -12, 0)),
                              ("treble", (0, 0, 12)), ("treble", (0, 0, -12))] as [(String, (Float, Float, Float))] {
            var row: [String] = []
            for f in probes {
                let (p, s) = make(rate, gains.0, gains.1, gains.2)
                var x = [sine(f, rate, 1.0)]
                _ = run(s, &x)
                let (g, _) = gainPhase(x[0], f, rate, skip: Int(rate * 0.5))
                let design = sc_tone_response_db(rate, gains.0, gains.1, gains.2, false, f)
                XCTAssertEqual(g, design, accuracy: 0.01, "measured vs design at \(f) Hz")
                row.append(String(format: "%5.0f Hz %+6.2f", f, g))
                sc_tone_destroy(s); sc_tone_params_destroy(p)
            }
            lines.append("\(band) \(String(format: "%+3.0f", gains.0 + gains.1 + gains.2)) dB: " + row.joined(separator: " | "))
        }
        // Independence: each band barely moves the others' centres.
        XCTAssertLessThan(abs(sc_tone_response_db(rate, 12, 0, 0, false, 1000)), 0.6)
        XCTAssertLessThan(abs(sc_tone_response_db(rate, 0, 0, 12, false, 1000)), 0.6)
        XCTAssertLessThan(abs(sc_tone_response_db(rate, 0, 12, 0, false, 40)), 0.6)
        XCTAssertGreaterThan(sc_tone_response_db(rate, 12, 0, 0, false, 40), 11.5)
        XCTAssertEqual(sc_tone_response_db(rate, 0, 12, 0, false, 1000), 12, accuracy: 0.01)
        XCTAssertGreaterThan(sc_tone_response_db(rate, 0, 0, 12, false, 15000), 11.5)
        print("tone response (measured):\n  " + lines.joined(separator: "\n  "))
    }

    func testHeadroomPreventsClipping() {
        let rate = 44100.0
        let (p, s) = make(rate, 12, 12, 12, headroom: true)
        var x = [sine(60, rate, 1.0, amp: 0.999), sine(1000, rate, 1.0, amp: 0.999)]
        _ = run(s, &x)
        let peak = x.flatMap { $0 }.map(abs).max()!
        print(String(format: "headroom: all +12 dB, full-scale input, output peak %.4f (headroom %.2f dB)", peak, sc_tone_headroom_db(rate, 12, 12, 12)))
        XCTAssertLessThanOrEqual(peak, 1.0)
        sc_tone_destroy(s); sc_tone_params_destroy(p)
    }

    func testDistortionAndNoise() {
        let rate = 48000.0
        let (p, s) = make(rate, 6, -3, 6)
        var x = [sine(997, rate, 2.0)]
        _ = run(s, &x)
        let tail = Array(x[0][Int(rate * 0.5)..<(Int(rate * 0.5) + 65536)])
        let thdn = Analysis.thdn(tail, rate: rate, tone: 997)
        print(String(format: "tone THD+N (+6/-3/+6 dB, 997 Hz): %.1f dB", thdn))
        XCTAssertLessThan(thdn, -130)
        sc_tone_destroy(s); sc_tone_params_destroy(p)
    }

    /// No look-ahead or buffering: the impulse response starts at sample 0. The only delay
    /// is minimum-phase group delay, which is identical for every speaker.
    func testLatency() {
        var report: [String] = []
        for rate in [44100.0, 48000.0] {
            let (p, s) = make(rate, 12, 12, 12)
            // settle the smoothed gains first
            var warm = [[Float](repeating: 0, count: Int(rate))]
            _ = run(s, &warm)
            var imp = [[Float](repeating: 0, count: 4096)]
            imp[0][0] = 1
            _ = run(s, &imp)
            XCTAssertNotEqual(imp[0][0], 0, "output must respond in the same sample")
            var gd: [String] = []
            for f in [60.0, 1000.0, 10000.0] {
                let df = 1.0
                var phases: [Double] = []
                for ff in [f - df, f + df] {
                    let (p2, s2) = make(rate, 12, 12, 12)
                    var x = [sine(ff, rate, 2.0)]
                    _ = run(s2, &x)
                    phases.append(gainPhase(x[0], ff, rate, skip: Int(rate)).1)
                    sc_tone_destroy(s2); sc_tone_params_destroy(p2)
                }
                var dphi = phases[1] - phases[0]
                while dphi > .pi { dphi -= 2 * .pi }
                while dphi < -.pi { dphi += 2 * .pi }
                let delayMs = -dphi / (2 * .pi * 2 * df) * 1000
                gd.append(String(format: "%.0f Hz %.3f ms", f, delayMs))
            }
            report.append("\(Int(rate)) Hz, all +12 dB: first output sample \(imp[0][0] != 0 ? "0" : "late"); group delay " + gd.joined(separator: ", "))
            sc_tone_destroy(s); sc_tone_params_destroy(p)
        }
        print("tone latency:\n  " + report.joined(separator: "\n  "))
    }

    /// Moving a slider during playback: smoothed, so no step (click) in the waveform.
    func testParameterChangeIsSmooth() {
        let rate = 48000.0
        let p = sc_tone_params_create()!
        sc_tone_params_set(p, true, 0, 0, 0, true)
        let s = sc_tone_create(p, rate)!
        var x = [sine(80, rate, 1.0)]
        let half = x[0].count / 2
        var a = [Array(x[0][..<half])], b = [Array(x[0][half...])]
        _ = run(s, &a)
        sc_tone_params_set(p, true, 12, 0, 0, true) // jump the slider 0 → +12 dB
        _ = run(s, &b)
        x = [a[0] + b[0]]
        var maxStep: Float = 0
        for i in 1..<x[0].count { maxStep = max(maxStep, abs(x[0][i] - x[0][i - 1])) }
        let steady = Float(2 * Double.pi * 80 / rate) * 0.5 * pow(10, 12 / 20) // largest step of the final sine
        print(String(format: "slider jump 0→+12 dB mid-playback: max sample step %.5f (steady +12 dB sine %.5f)", maxStep, steady))
        XCTAssertLessThan(maxStep, steady * 1.05)
        sc_tone_destroy(s); sc_tone_params_destroy(p)
    }

    func testCPU() {
        let rate = 48000.0
        let (p, s) = make(rate, 6, 3, -4)
        var x = [sine(440, rate, 10), sine(660, rate, 10)]
        let t0 = Date()
        _ = run(s, &x)
        let dt = Date().timeIntervalSince(t0)
        print(String(format: "tone CPU: 10 s stereo 48 kHz in %.1f ms (%.3f%% of one core)", dt * 1000, dt / 10 * 100))
        sc_tone_destroy(s); sc_tone_params_destroy(p)
    }
}

/// The tone stage inside the real render path (simulated HAL devices).
final class ToneRenderTests: XCTestCase {
    /// Tone attached but off, or on and flat: the clock master stays bit-perfect.
    func testBypassKeepsMasterBitPerfect() {
        for (enabled, label) in [(false, "off"), (true, "on, flat")] {
            let rate = 48000.0
            var rng = SystemRandomNumberGenerator()
            let l = (0..<Int(rate * 4)).map { _ in Float.random(in: -1...1, using: &rng) }
            let r = (0..<Int(rate * 4)).map { _ in Float.random(in: -1...1, using: &rng) }
            let e = makeEngine(rate: rate, channels: [l, r])
            let o = sc_output_create(e, rate)!
            let p = sc_tone_params_create()!
            sc_tone_params_set(p, enabled, 0, 0, 0, true)
            let tone = sc_tone_create(p, rate)!
            sc_output_set_tone(o, tone)
            sc_output_set_master(o, true)
            sc_output_set_gain(o, 1)
            let t0: Int64 = 1_000_000_000_000
            sc_output_set_compensation_ns(o, 5_000_000)
            var dev = SimDevice(o, actualRate: rate, rateScalar: 1)
            for _ in 0..<200 { dev.step(t0: t0) }
            dev.captured = [[], []]
            sc_engine_start(e, 0, t0 + Int64(dev.framePos / dev.actualRate * 1e9) + 50_000_000)
            while dev.captured[0].count < Int(rate * 3) { dev.step(t0: t0) }
            let first = dev.captured[0].firstIndex { $0 != 0 }!
            var mism = 0
            for i in first..<dev.captured[0].count where i - first < l.count {
                if dev.captured[0][i].bitPattern != l[i - first].bitPattern || dev.captured[1][i].bitPattern != r[i - first].bitPattern { mism += 1 }
            }
            var st = SCOutputStats(); sc_output_get_stats(o, &st)
            print("tone \(label) in render: \(mism) mismatched frames, path \(st.path == Int32(SC_PATH_BITPERFECT.rawValue) ? "bit-perfect" : "\(st.path)"), tone_active \(st.tone_active)")
            XCTAssertEqual(mism, 0)
            XCTAssertFalse(st.tone_active)
            sc_output_destroy(o); sc_tone_destroy(tone); sc_tone_params_destroy(p); sc_engine_destroy(e)
        }
    }

    /// Two speakers on different clocks and rates with the same tone settings: same
    /// processed sound, same timing as with tone off (the timing math never sees it).
    func testToneIsIdenticalAndTimingUnchanged() {
        func run(tone on: Bool) -> (gains: [[Double]], offsetMs: Double, errMs: [Float], resyncs: [UInt32]) {
            let src = 48000.0, secs = 6.0
            let x = (0..<Int(src * secs)).map { i -> Float in
                let t = Double(i) / src
                return Float(0.25 * sin(2 * .pi * 100 * t) + 0.25 * sin(2 * .pi * 3000 * t))
            }
            let e = makeEngine(rate: src, channels: [x, x])
            let p = sc_tone_params_create()!
            sc_tone_params_set(p, on, 6, 0, -6, false)
            let a = sc_output_create(e, 48000)!, b = sc_output_create(e, 44100)!
            let ta = sc_tone_create(p, 48000)!, tb = sc_tone_create(p, 44100)!
            sc_output_set_tone(a, ta); sc_output_set_tone(b, tb)
            sc_output_set_master(a, true)
            for o in [a, b] { sc_output_set_compensation_ns(o, 20_000_000); sc_output_set_gain(o, 1) }
            let t0: Int64 = 3_000_000_000_000
            var devs = [SimDevice(a, actualRate: 48000 * (1 + 30e-6), rateScalar: 1 / (1 + 30e-6)),
                        SimDevice(b, actualRate: 44100 * (1 - 80e-6), rateScalar: 1 / (1 - 80e-6))]
            sc_engine_start(e, 0, t0 + 200_000_000)
            let end = t0 + Int64(5.5e9)
            while true {
                let k = devs.indices.min { devs[$0].framePos / devs[$0].actualRate < devs[$1].framePos / devs[$1].actualRate }!
                if t0 + Int64(devs[k].framePos / devs[k].actualRate * 1e9) > end { break }
                devs[k].step(t0: t0)
            }
            // Fit both tones on each device over the same host-time window: amplitude and
            // phase at host time T (heard time = T + 20 ms on both).
            let T = t0 + 3_000_000_000
            var gains: [[Double]] = [], phase100: [Double] = []
            for d in devs {
                let i0 = Int(Double(T - t0) / 1e9 * d.actualRate)
                let n = Int(d.actualRate * 1.0)
                let tStart = Double(i0) / d.actualRate - Double(T - t0) / 1e9
                var g: [Double] = []
                for f in [100.0, 3000.0] {
                    var s = 0.0, c = 0.0
                    for k in 0..<n { let w = 2 * .pi * f * (tStart + Double(k) / d.actualRate); s += Double(d.captured[0][i0 + k]) * sin(w); c += Double(d.captured[0][i0 + k]) * cos(w) }
                    g.append(20 * log10(2 * (s * s + c * c).squareRoot() / Double(n) / 0.25))
                    if f == 100 { phase100.append(atan2(c, s)) }
                }
                gains.append(g)
            }
            var dphi = phase100[1] - phase100[0]
            while dphi > .pi { dphi -= 2 * .pi }; while dphi < -.pi { dphi += 2 * .pi }
            var sa = SCOutputStats(), sb = SCOutputStats(); sc_output_get_stats(a, &sa); sc_output_get_stats(b, &sb)
            [a, b].forEach { sc_output_destroy($0) }; [ta, tb].forEach { sc_tone_destroy($0) }; sc_tone_params_destroy(p); sc_engine_destroy(e)
            return (gains, abs(dphi) / (2 * .pi * 100) * 1000, [sa.error_ms, sb.error_ms], [sa.resyncs, sb.resyncs])
        }
        let off = run(tone: false), on = run(tone: true)
        print(String(format: "tone off: 48k speaker 100 Hz %+.2f / 3 kHz %+.2f dB, 44.1k speaker %+.2f / %+.2f dB, offset between speakers %.4f ms, resyncs %@",
                     off.gains[0][0], off.gains[0][1], off.gains[1][0], off.gains[1][1], off.offsetMs, "\(off.resyncs)"))
        print(String(format: "tone on (bass +6, treble -6): 48k speaker %+.2f / %+.2f dB, 44.1k speaker %+.2f / %+.2f dB, offset between speakers %.4f ms, resyncs %@",
                     on.gains[0][0], on.gains[0][1], on.gains[1][0], on.gains[1][1], on.offsetMs, "\(on.resyncs)"))
        XCTAssertEqual(on.gains[0][0], on.gains[1][0], accuracy: 0.02, "both speakers get the same bass")
        XCTAssertEqual(on.gains[0][1], on.gains[1][1], accuracy: 0.02, "both speakers get the same treble")
        XCTAssertEqual(on.gains[0][0] - off.gains[0][0], sc_tone_response_db(48000, 6, 0, -6, false, 100), accuracy: 0.02)
        XCTAssertEqual(on.gains[0][1] - off.gains[0][1], sc_tone_response_db(48000, 6, 0, -6, false, 3000), accuracy: 0.02)
        XCTAssertLessThan(on.offsetMs, 0.02, "tone must not offset one speaker against another")
        XCTAssertEqual(on.resyncs, off.resyncs)
    }
}

final class SpeakerToneTests: XCTestCase {
    func gain(_ s: OpaquePointer, f: Double, rate: Double) -> Double {
        var x = (0..<Int(rate)).map { Float(0.25 * sin(2 * .pi * f * Double($0) / rate)) }
        x.withUnsafeMutableBufferPointer { b in
            var off = 0
            while off < b.count {
                var p: UnsafeMutablePointer<Float>? = b.baseAddress! + off
                let len = min(512, b.count - off)
                withUnsafeMutablePointer(to: &p) { pp in pp.withMemoryRebound(to: UnsafeMutablePointer<Float>.self, capacity: 1) { _ = sc_tone_process(s, $0, 1, UInt32(len)) } }
                off += len
            }
        }
        var si = 0.0, co = 0.0
        let skip = Int(rate / 2)
        for i in skip..<x.count { let w = 2 * .pi * f * Double(i) / rate; si += Double(x[i]) * sin(w); co += Double(x[i]) * cos(w) }
        return 20 * log10(2 * (si * si + co * co).squareRoot() / Double(x.count - skip) / 0.25)
    }

    /// Speaker A gets its own +6 dB bass on top of the general +3; speaker B only the general.
    func testSpeakerGainsAddToGeneral() {
        let rate = 48000.0
        let g = sc_tone_params_create()!, la = sc_tone_params_create()!, lb = sc_tone_params_create()!
        sc_tone_params_set(g, true, 3, 0, 0, false)
        sc_tone_params_set(la, true, 6, 0, -4, false)
        sc_tone_params_set(lb, false, 9, 9, 9, false)   // off: must have no effect
        let a = sc_tone_create(g, rate)!, b = sc_tone_create(g, rate)!
        sc_tone_set_local(a, la); sc_tone_set_local(b, lb)
        let a40 = gain(a, f: 40, rate: rate), a15k = gain(a, f: 15000, rate: rate)
        let b40 = gain(b, f: 40, rate: rate), b15k = gain(b, f: 15000, rate: rate)
        print(String(format: "speaker tone: A (general +3 bass, own +6 bass / -4 treble) 40 Hz %+.2f, 15 kHz %+.2f dB; B (general only, own off) 40 Hz %+.2f, 15 kHz %+.2f dB", a40, a15k, b40, b15k))
        XCTAssertEqual(a40, sc_tone_response_db(rate, 9, 0, -4, false, 40), accuracy: 0.02)
        XCTAssertEqual(a15k, sc_tone_response_db(rate, 9, 0, -4, false, 15000), accuracy: 0.02)
        XCTAssertEqual(b40, sc_tone_response_db(rate, 3, 0, 0, false, 40), accuracy: 0.02)
        XCTAssertEqual(b15k, 0, accuracy: 0.02)
        [a, b].forEach { sc_tone_destroy($0) }; [g, la, lb].forEach { sc_tone_params_destroy($0) }
    }

    /// General off and speaker flat or off: bit-exact bypass. Speaker on with general off: it works alone.
    func testSpeakerOnlyAndBypass() {
        let rate = 44100.0
        let g = sc_tone_params_create()!, l = sc_tone_params_create()!
        sc_tone_params_set(g, false, 5, 5, 5, true)
        sc_tone_params_set(l, true, 0, 0, 0, false)
        let t = sc_tone_create(g, rate)!
        sc_tone_set_local(t, l)
        var x: [Float] = (0..<4096).map { Float(sin(Double($0) * 0.1)) * 0.5 }
        let orig = x
        let r = x.withUnsafeMutableBufferPointer { b -> Bool in
            var p: UnsafeMutablePointer<Float>? = b.baseAddress
            return withUnsafeMutablePointer(to: &p) { pp in pp.withMemoryRebound(to: UnsafeMutablePointer<Float>.self, capacity: 1) { sc_tone_process(t, $0, 1, 4096) } }
        }
        XCTAssertFalse(r); XCTAssertEqual(x, orig)
        sc_tone_params_set(g, false, 5, 5, 5, false) // general off, clipping protection off
        sc_tone_params_set(l, true, 0, 6, 0, false)
        let m = gain(t, f: 1000, rate: rate)
        print(String(format: "speaker tone alone (general off, own mid +6): 1 kHz %+.2f dB", m))
        XCTAssertEqual(m, 6, accuracy: 0.05)
        sc_tone_destroy(t); sc_tone_params_destroy(g); sc_tone_params_destroy(l)
    }
}

final class TonePresetTests: XCTestCase {
    /// The built-in presets carry exactly the specified gains.
    func testBuiltInPresetValues() {
        let spec: [(String, Float, Float, Float)] = [
            ("Flat", 0, 0, 0), ("Deep Bass", 7, -1, 2), ("Bass Boost", 5, 0, 1), ("Hip-Hop", 5, 2, 3),
            ("EDM", 4, 0, 5), ("Rock", 4, 2, 4), ("Pop", 3, 2, 3), ("Vocal Clarity", -1, 5, 3),
            ("Acoustic", 2, 3, 4), ("Classical", 2, 2, 3), ("Jazz", 3, 2, 2), ("Warm", 3, 2, -2),
            ("Bright", -1, 1, 6), ("Soft", 2, 1, -3), ("R&B", 4, 2, 2), ("Cinematic", 5, 1, 4)]
        XCTAssertEqual(ToneSettings.presets.map(\.name), spec.map(\.0))
        for (p, s) in zip(ToneSettings.presets, spec) { XCTAssertEqual([p.bass, p.mid, p.treble], [s.1, s.2, s.3], p.name) }
    }

    /// Each preset, run through the real filters on full-scale signals with clipping
    /// protection on: measured response matches the design and nothing clips.
    func testPresetsMeasuredAndNeverClip() {
        let rate = 48000.0
        var lines: [String] = []
        for p in ToneSettings.presets {
            let par = sc_tone_params_create()!
            sc_tone_params_set(par, true, p.bass, p.mid, p.treble, true)
            var peak: Float = 0, worstErr = 0.0
            for f in [40.0, 120, 1000, 6000, 15000] {
                let t = sc_tone_create(par, rate)!
                var x = (0..<Int(rate / 2)).map { Float(sin(2 * .pi * f * Double($0) / rate)) } // full scale
                x.withUnsafeMutableBufferPointer { b in
                    var ptr: UnsafeMutablePointer<Float>? = b.baseAddress
                    withUnsafeMutablePointer(to: &ptr) { pp in pp.withMemoryRebound(to: UnsafeMutablePointer<Float>.self, capacity: 1) { _ = sc_tone_process(t, $0, 1, UInt32(b.count)) } }
                }
                peak = max(peak, x.map(abs).max()!)
                let tail = x[(x.count / 2)...]
                var si = 0.0, co = 0.0
                for (k, v) in tail.enumerated() { let w = 2 * .pi * f * Double(k + x.count / 2) / rate; si += Double(v) * sin(w); co += Double(v) * cos(w) }
                let got = 20 * log10(2 * (si * si + co * co).squareRoot() / Double(tail.count))
                worstErr = max(worstErr, abs(got - sc_tone_response_db(rate, p.bass, p.mid, p.treble, true, f)))
                sc_tone_destroy(t)
            }
            sc_tone_params_destroy(par)
            lines.append(String(format: "%@ peak %.4f, headroom %.2f dB, response error %.3f dB", p.name, peak, sc_tone_headroom_db(rate, p.bass, p.mid, p.treble), worstErr))
            XCTAssertLessThanOrEqual(peak, 1.0, p.name)
            XCTAssertLessThan(worstErr, 0.05, p.name)
        }
        print("presets:\n  " + lines.joined(separator: "\n  "))
    }

    func testPresetLabelAndApplying() {
        let rock = ToneSettings.presets.first { $0.name == "Rock" }!
        var t = ToneSettings(enabled: false, bass: 1, mid: 1, treble: 1, preventClipping: false).applying(rock)
        XCTAssertEqual(t.presetLabel(), "Rock")
        XCTAssertFalse(t.enabled); XCTAssertFalse(t.preventClipping) // presets change gains only
        t.midDB = 3
        XCTAssertEqual(t.presetLabel(), "Rock (edited)")
        t.midDB = 2
        XCTAssertEqual(t.presetLabel(), "Rock")
        // Pop and a saved preset with the same gains: the one chosen is shown
        let mine = ToneSettings.Preset(name: "Mine", bass: 3, mid: 2, treble: 3)
        let pop = ToneSettings.presets.first { $0.name == "Pop" }!
        XCTAssertEqual(t.applying(mine).presetLabel(custom: [mine]), "Mine")
        XCTAssertEqual(t.applying(pop).presetLabel(custom: [mine]), "Pop")
        XCTAssertEqual(ToneSettings(bass: 1.5, mid: 0, treble: 0).presetLabel(), "Custom")
        XCTAssertTrue(ToneSettings.isBuiltIn("rock")); XCTAssertFalse(ToneSettings.isBuiltIn("Mine"))
    }

    /// Saved presets round-trip; settings saved before presets existed still load.
    func testSavedPresetsPersist() throws {
        var g = GlobalSettings()
        g.tonePresets = [ToneSettings.Preset(name: "Living room", detail: "Saved preset", bass: 2.5, mid: -1, treble: 3)]
        g.tone = g.tone.applying(g.tonePresets[0])
        let back = try JSONDecoder().decode(GlobalSettings.self, from: JSONEncoder().encode(g))
        XCTAssertEqual(back.tonePresets, g.tonePresets)
        XCTAssertEqual(back.tone.presetName, "Living room")
        let old = try JSONDecoder().decode(GlobalSettings.self, from: #"{"masterVolume":1,"tone":{"enabled":true,"bassDB":2}}"#.data(using: .utf8)!)
        XCTAssertEqual(old.tonePresets, []); XCTAssertNil(old.tone.presetName); XCTAssertEqual(old.tone.bassDB, 2)
    }

    /// Settings saved before per-speaker tone existed still load, with tone off.
    func testOldSpeakerSettingsLoad() throws {
        let old = #"{"enabled":true,"volume":0.8,"muted":false,"userDelayMs":2}"#.data(using: .utf8)!
        let s = try JSONDecoder().decode(DeviceSettings.self, from: old)
        XCTAssertTrue(s.enabled); XCTAssertEqual(s.volume, 0.8)
        XCTAssertEqual(s.tone, ToneSettings())
        var n = s; n.tone = ToneSettings(bass: -3, mid: 2, treble: 4)
        XCTAssertEqual(try JSONDecoder().decode(DeviceSettings.self, from: JSONEncoder().encode(n)).tone, n.tone)
    }
}
