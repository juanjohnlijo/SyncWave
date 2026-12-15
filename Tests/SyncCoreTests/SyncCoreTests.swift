import XCTest
import Accelerate
import CoreAudio
@testable import SyncCore
@testable import UnisonEngine

// MARK: - Harness: simulates the HAL calling an output IOProc with exact timestamps.

var timebase: mach_timebase_info_data_t = { var t = mach_timebase_info_data_t(); mach_timebase_info(&t); return t }()
func nsToHost(_ ns: Int64) -> UInt64 { UInt64((Double(ns) * Double(timebase.denom) / Double(timebase.numer)).rounded()) }

func makeEngine(rate: Double, channels: [[Float]], capacity: UInt32 = 1 << 21) -> OpaquePointer {
    let e = sc_engine_create(capacity)!
    sc_engine_reset(e, rate, 0, UInt32(channels.count))
    write(e, channels)
    return e
}

func write(_ e: OpaquePointer, _ channels: [[Float]]) {
    var ptrs: [UnsafeMutablePointer<Float>] = channels.map { ch in
        let p = UnsafeMutablePointer<Float>.allocate(capacity: ch.count)
        p.initialize(from: ch, count: ch.count)
        return p
    }
    defer { ptrs.forEach { $0.deallocate() } }
    var cptrs = ptrs.map { UnsafePointer($0) }
    cptrs.withUnsafeMutableBufferPointer { sc_engine_write(e, $0.baseAddress!, UInt32(channels.count), UInt32(channels[0].count)) }
    _ = ptrs
}

/// A simulated device: N interleaved channels, own sample clock.
struct SimDevice {
    let out: OpaquePointer
    let channels: Int
    let frames: Int
    let actualRate: Double      // true crystal rate
    let reportedRS: Double      // HAL rate scalar estimate
    var framePos = 0.0
    var captured: [[Float]]
    private var buf: [Float]

    init(_ out: OpaquePointer, channels: Int = 2, frames: Int = 512, actualRate: Double, rateScalar: Double = 1.0) {
        self.out = out; self.channels = channels; self.frames = frames; self.actualRate = actualRate; self.reportedRS = rateScalar
        captured = Array(repeating: [], count: channels)
        buf = [Float](repeating: 0, count: frames * channels)
    }

    /// Render one buffer whose first frame goes to the hardware at host time `t0 + framePos/actualRate`.
    mutating func step(t0: Int64) {
        let host = t0 + Int64(framePos / actualRate * 1e9)
        let n = frames, ch = channels
        buf.withUnsafeMutableBytes { raw in
            var abl = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: UInt32(ch), mDataByteSize: UInt32(n * ch * 4), mData: raw.baseAddress))
            sc_output_render(out, nsToHost(host), reportedRS, &abl)
        }
        for c in 0..<ch { for i in 0..<n { captured[c].append(buf[i * ch + c]) } }
        framePos += Double(n)
    }
}

/// Least-squares sine fit at frequency f: (amplitude, residual RMS / amplitude in dB).
func sineFit(_ x: ArraySlice<Float>, f: Double, rate: Double) -> (amp: Double, residualDB: Double) {
    var sc = 0.0, ss = 0.0
    let n = Double(x.count)
    for (k, v) in x.enumerated() { let w = 2 * .pi * f * Double(k) / rate; sc += Double(v) * cos(w); ss += Double(v) * sin(w) }
    let a = 2 * sc / n, b = 2 * ss / n
    var resid = 0.0
    for (k, v) in x.enumerated() { let w = 2 * .pi * f * Double(k) / rate; let e = Double(v) - (a * cos(w) + b * sin(w)); resid += e * e }
    let amp = sqrt(a * a + b * b)
    return (amp, 10 * log10(resid / n / (amp * amp / 2)))
}

func sine(_ f: Double, rate: Double, seconds: Double, amp: Float = 0.5) -> [Float] {
    (0..<Int(rate * seconds)).map { amp * Float(sin(2 * .pi * f * Double($0) / rate)) }
}

// MARK: - Fidelity

final class FidelityTests: XCTestCase {
    /// The clock master at the source rate must output the source samples bit-for-bit,
    /// in both channels, from the first sample of the track (no fade), even when its
    /// crystal is 100 ppm off and the HAL rate scalar is imperfect.
    func testClockMasterIsBitPerfect() {
        let rate = 48000.0
        var rng = SystemRandomNumberGenerator()
        let l = (0..<Int(rate * 6)).map { _ in Float.random(in: -1...1, using: &rng) }
        let r = (0..<Int(rate * 6)).map { _ in Float.random(in: -1...1, using: &rng) }
        let e = makeEngine(rate: rate, channels: [l, r])
        let o = sc_output_create(e, rate)!
        sc_output_set_master(o, true)
        sc_output_set_gain(o, 1)
        let t0: Int64 = 1_000_000_000_000
        sc_output_set_compensation_ns(o, 5_000_000)
        // let the gain settle at unity before playback, as a running device would
        var dev = SimDevice(o, actualRate: rate * (1 + 100e-6), rateScalar: 1 / (1 + 70e-6))
        for _ in 0..<200 { dev.step(t0: t0) }
        dev.captured = [[], []]
        sc_engine_start(e, 0, t0 + Int64(dev.framePos / dev.actualRate * 1e9) + 50_000_000)
        while dev.captured[0].count < Int(rate * 5) { dev.step(t0: t0) }

        guard let first = dev.captured[0].firstIndex(where: { $0 != 0 }) else { return XCTFail("no output") }
        var mismatches = 0, compared = 0
        for i in first..<dev.captured[0].count {
            let k = i - first
            guard k < l.count else { break }
            if dev.captured[0][i].bitPattern != l[k].bitPattern || dev.captured[1][i].bitPattern != r[k].bitPattern { mismatches += 1 }
            compared += 1
        }
        var st = SCOutputStats(); sc_output_get_stats(o, &st)
        print("bit-perfect: compared \(compared) stereo frames, \(mismatches) mismatches, path \(st.path)")
        XCTAssertEqual(mismatches, 0)
        XCTAssertGreaterThan(compared, Int(rate * 4))
        XCTAssertEqual(st.path, Int32(SC_PATH_BITPERFECT.rawValue))
    }

    /// A follower at the same nominal rate on a different crystal resamples by a few
    /// ppm. Its frequency response must be flat across the audio band.
    func testFollowerFrequencyResponse() {
        var worst = 0.0
        for (srcRate, devRate) in [(44100.0, 44100.0), (48000.0, 48000.0), (48000.0, 44100.0), (44100.0, 48000.0), (96000.0, 48000.0)] {
            for f in [20.0, 100, 1000, 5000, 10000, 15000, 18000, 20000] {
                let e = makeEngine(rate: srcRate, channels: [sine(f, rate: srcRate, seconds: 2.5)])
                let o = sc_output_create(e, devRate)!
                sc_output_set_gain(o, 1)
                let t0: Int64 = 2_000_000_000_000
                var dev = SimDevice(o, channels: 2, actualRate: devRate * (1 + 37e-6), rateScalar: 1 / (1 + 37e-6))
                for _ in 0..<100 { dev.step(t0: t0) }
                sc_engine_start(e, 0, t0 + Int64(dev.framePos / dev.actualRate * 1e9))
                while dev.captured[0].count < 100 * 512 + Int(devRate * 2) { dev.step(t0: t0) }
                let seg = dev.captured[0][(100 * 512 + Int(devRate * 0.5))..<(100 * 512 + Int(devRate * 2))]
                // the device runs 37 ppm fast, so the tone lands at f/(1+37e-6) in device samples
                let (amp, _) = sineFit(seg, f: f * srcRate / srcRate / (1 + 37e-6) * 1, rate: devRate)
                let db = 20 * log10(amp / 0.5)
                worst = max(worst, abs(db))
                if abs(db) > 0.01 { print("  \(Int(srcRate))→\(Int(devRate)) \(Int(f)) Hz: \(String(format: "%+.4f", db)) dB") }
                sc_output_destroy(o); sc_engine_destroy(e)
            }
        }
        print("frequency response: worst deviation \(String(format: "%.4f", worst)) dB (20 Hz – 20 kHz)")
        XCTAssertLessThan(worst, 0.02)
    }

    /// THD+N of the resampler (AES17-style: FFT, ±20 Hz notch around the tone, 10 Hz–20 kHz),
    /// plus residual timing jitter, for drift correction and for rate conversion.
    /// Host timestamps are quantized to the real 41.7 ns tick, as on Apple Silicon.
    func testResamplerTHDNAndJitter() {
        var worstTHDN = -1000.0, worstJitter = 0.0
        for (srcRate, devRate) in [(44100.0, 44100.0), (48000.0, 48000.0), (48000.0, 44100.0), (44100.0, 48000.0), (96000.0, 44100.0)] {
            for f in [997.0, 6000, 15000] {
                let e = makeEngine(rate: srcRate, channels: [sine(f, rate: srcRate, seconds: 23)])
                let o = sc_output_create(e, devRate)!
                sc_output_set_controller(o, DriftCorrection.normal.slewSeconds, DriftCorrection.normal.maxPPM, 8)
                let t0: Int64 = 3_000_000_000_000
                var dev = SimDevice(o, actualRate: devRate * (1 - 53e-6), rateScalar: 1 / (1 - 13e-6)) // HAL estimate 40 ppm off
                for _ in 0..<100 { dev.step(t0: t0) }
                sc_engine_start(e, 0, t0 + Int64(dev.framePos / dev.actualRate * 1e9))
                while dev.captured[0].count < 100 * 512 + Int(devRate * 22.5) { dev.step(t0: t0) }
                let begin = 100 * 512 + Int(devRate * 20) // steady state: acquisition + glide (7.5 s) + integrator settling
                let seg = Array(dev.captured[0][begin..<(begin + 65536)])
                let ftone = f / (1 - 53e-6)
                let thdn = Analysis.thdn(seg, rate: devRate, tone: ftone)
                let jit = Analysis.jitterNs(Array(dev.captured[0][begin..<(begin + Int(devRate * 1.5))]), rate: devRate, tone: ftone)
                print("  \(Int(srcRate))→\(Int(devRate)) \(Int(f)) Hz: THD+N \(String(format: "%.1f", thdn)) dB, jitter \(String(format: "%.2f", jit)) ns rms")
                worstTHDN = max(worstTHDN, thdn); worstJitter = max(worstJitter, jit)
                sc_output_destroy(o); sc_engine_destroy(e)
            }
        }
        // Instrument floor: the same analysis on an ideal float sine, no engine involved.
        let ref = sine(997, rate: 44100, seconds: 2)
        let floorTHDN = Analysis.thdn(Array(ref[0..<65536]), rate: 44100, tone: 997)
        let floorJit = Analysis.jitterNs(Array(ref[0..<Int(44100 * 1.5)]), rate: 44100, tone: 997)
        print("analyzer floor on an ideal source sine: THD+N \(String(format: "%.1f", floorTHDN)) dB, jitter \(String(format: "%.3f", floorJit)) ns")
        print("resampler THD+N worst \(String(format: "%.1f", worstTHDN)) dB; timing jitter worst \(String(format: "%.2f", worstJitter)) ns rms")
        XCTAssertLessThan(worstTHDN, -135)   // analyzer floor is −138.7 dB
        XCTAssertLessThan(worstJitter, 1)
    }

    /// The resampler must stay far inside the real-time budget.
    func testResamplerCPUCost() {
        let e = makeEngine(rate: 44100, channels: [sine(997, rate: 44100, seconds: 31), sine(500, rate: 44100, seconds: 31)])
        let t = Date()
        let o = sc_output_create(e, 48000)!
        let build = Date().timeIntervalSince(t)
        let t0: Int64 = 1_000_000_000_000
        var dev = SimDevice(o, actualRate: 48000 * (1 + 30e-6), rateScalar: 1)
        sc_engine_start(e, 0, t0)
        let r = Date()
        while dev.captured[0].count < 48000 * 30 { dev.step(t0: t0) }
        let secs = Date().timeIntervalSince(r)
        print(String(format: "resampler cost: 30 s of stereo 44.1→48 kHz in %.3f s (%.0f× real time, %.2f%% of one core); kernel build %.0f ms", secs, 30 / secs, secs / 30 * 100, build * 1000))
        XCTAssertLessThan(secs / 30, 0.02)
    }

    /// Downsampling must reject content above the new Nyquist instead of folding it back.
    func testAliasRejection() {
        let srcRate = 48000.0, devRate = 44100.0
        let e = makeEngine(rate: srcRate, channels: [sine(23000, rate: srcRate, seconds: 2.5)])
        let o = sc_output_create(e, devRate)!
        sc_output_set_gain(o, 1)
        let t0: Int64 = 4_000_000_000_000
        var dev = SimDevice(o, actualRate: devRate)
        for _ in 0..<100 { dev.step(t0: t0) }
        sc_engine_start(e, 0, t0 + Int64(dev.framePos / devRate * 1e9))
        while dev.captured[0].count < 100 * 512 + Int(devRate * 2) { dev.step(t0: t0) }
        let seg = dev.captured[0][(100 * 512 + Int(devRate * 0.5))...]
        let rms = sqrt(seg.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(seg.count))
        let db = 20 * log10(rms / (0.5 / sqrt(2)))
        print("alias rejection: a 23 kHz tone resampled 48 → 44.1 kHz leaves \(String(format: "%.1f", db)) dB")
        XCTAssertLessThan(db, -125)
    }

    /// Stereo stays stereo: a signal only in the left channel must leave the right
    /// channel exactly silent, on both the bit-perfect and the resampled path.
    func testChannelSeparation() {
        for master in [true, false] {
            let rate = 44100.0
            let e = makeEngine(rate: rate, channels: [sine(1000, rate: rate, seconds: 2), [Float](repeating: 0, count: Int(rate * 2))])
            let o = sc_output_create(e, rate)!
            sc_output_set_master(o, master)
            let t0: Int64 = 5_000_000_000_000
            var dev = SimDevice(o, actualRate: rate * (1 + 20e-6), rateScalar: 1 / (1 + 20e-6))
            sc_engine_start(e, 0, t0 + 20_000_000)
            while dev.captured[0].count < Int(rate * 1.5) { dev.step(t0: t0) }
            let maxR = dev.captured[1].map { abs($0) }.max()!
            let maxL = dev.captured[0].map { abs($0) }.max()!
            print("channel separation (\(master ? "master" : "follower")): L peak \(maxL), R peak \(maxR)")
            XCTAssertGreaterThan(maxL, 0.4)
            XCTAssertEqual(maxR, 0)
        }
    }

    /// 5.1 source: a 6-channel device gets all 6 channels bit-exact; a stereo device gets
    /// the ITU downmix (centre and surrounds at −3 dB, LFE omitted).
    func testMultichannelMapping() {
        let rate = 48000.0, n = Int(rate * 2)
        let values: [Float] = [0.1, 0.2, 0.3, 0.4, 0.05, 0.06]  // L R C LFE Ls Rs
        let chans = values.map { [Float](repeating: $0, count: n) }
        let e = makeEngine(rate: rate, channels: chans)
        let fmt = AVAudioFormat(standardFormatWithSampleRate: rate, channelLayout: AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_MPEG_5_1_A)!)
        let map = ChannelMap(format: fmt)
        map.downmixMatrix.withUnsafeBufferPointer { sc_engine_set_downmix(e, $0.baseAddress!) }

        let o6 = sc_output_create(e, rate)!, o2 = sc_output_create(e, rate)!
        sc_output_set_master(o6, true)
        let t0: Int64 = 6_000_000_000_000
        var d6 = SimDevice(o6, channels: 6, actualRate: rate), d2 = SimDevice(o2, channels: 2, actualRate: rate)
        sc_engine_start(e, 0, t0 + 20_000_000)
        while d6.captured[0].count < Int(rate) { d6.step(t0: t0); d2.step(t0: t0) }
        let mid = Int(rate * 0.8)
        for c in 0..<6 { XCTAssertEqual(d6.captured[c][mid].bitPattern, values[c].bitPattern, "channel \(c)") }
        let h: Float = 0.70710678
        let expL = values[0] + h * values[2] + h * values[4], expR = values[1] + h * values[2] + h * values[5]
        print("5.1 → stereo: L \(d2.captured[0][mid]) (expected \(expL)), R \(d2.captured[1][mid]) (expected \(expR))")
        XCTAssertEqual(d2.captured[0][mid], expL, accuracy: 1e-5)
        XCTAssertEqual(d2.captured[1][mid], expR, accuracy: 1e-5)
    }
}

// MARK: - Synchronization

final class SyncCoreTests: XCTestCase {
    func ramp(_ frames: Int) -> [Float] { (0..<frames).map { Float($0) / Float(frames) } }

    /// Followers at different latencies and rates play the same source frame at the
    /// same acoustic instant as the clock master.
    func testFollowersAlignWithClockMaster() {
        let srcRate = 48000.0, total = 48000 * 10
        let e = makeEngine(rate: srcRate, channels: [ramp(total)])
        let master = sc_output_create(e, 48000)!       // wired, 5 ms, crystal +40 ppm
        let bt = sc_output_create(e, 44100)!           // bluetooth, 248 ms, crystal -60 ppm
        let usb = sc_output_create(e, 48000)!          // usb, 3 ms, crystal +150 ppm
        sc_output_set_master(master, true)
        let lat: [Int64] = [5_000_000, 248_000_000, 3_000_000]
        for (o, l) in zip([master, bt, usb], lat) { sc_output_set_compensation_ns(o, l); sc_output_set_gain(o, 1) }
        let t0: Int64 = 7_000_000_000_000
        var devs = [SimDevice(master, actualRate: 48000 * (1 + 40e-6), rateScalar: 1 / (1 + 40e-6)),
                    SimDevice(bt, actualRate: 44100 * (1 - 60e-6), rateScalar: 1 / (1 - 60e-6)),
                    SimDevice(usb, actualRate: 48000 * (1 + 150e-6), rateScalar: 1 / (1 + 150e-6))]
        let startHost = t0 + 300_000_000
        sc_engine_start(e, 0, startHost)
        // interleave callbacks in host-time order, as real devices would
        let end = t0 + 8_000_000_000
        while true {
            let next = devs.indices.min { devs[$0].framePos / devs[$0].actualRate < devs[$1].framePos / devs[$1].actualRate }!
            if t0 + Int64(devs[next].framePos / devs[next].actualRate * 1e9) > end { break }
            devs[next].step(t0: t0)
        }
        // For each device: which source frame is heard at acoustic time T?
        func heardFrame(_ d: SimDevice, latency: Int64, at T: Int64) -> Double {
            let idx = Int((Double(T - latency - t0) / 1e9) * d.actualRate)
            return Double(d.captured[0][idx]) * Double(total)
        }
        var worstMs = 0.0
        for k in 0..<50 {
            let T = t0 + 2_000_000_000 + Int64(k) * 100_000_000
            let ref = heardFrame(devs[0], latency: lat[0], at: T)
            for i in 1...2 {
                worstMs = max(worstMs, abs(heardFrame(devs[i], latency: lat[i], at: T) - ref) / srcRate * 1000)
            }
        }
        print("followers vs clock master: worst offset \(String(format: "%.4f", worstMs)) ms (incl. 1-sample measurement quantization)")
        XCTAssertLessThan(worstMs, 0.05)
    }

    /// A follower whose crystal is 300 ppm off (and whose HAL rate scalar is 40 ppm
    /// wrong) must stay locked: error must not accumulate.
    func testDriftDoesNotAccumulate() {
        let e = makeEngine(rate: 48000, channels: [ramp(48000 * 30)])
        let o = sc_output_create(e, 48000)!
        let t0: Int64 = 8_000_000_000_000
        sc_engine_start(e, 0, t0 + 100_000_000)
        var dev = SimDevice(o, frames: 256, actualRate: 48000 * (1 + 300e-6), rateScalar: 1 / (1 + 260e-6))
        var st = SCOutputStats()
        while dev.framePos < dev.actualRate * 25 { dev.step(t0: t0) }
        sc_output_get_stats(o, &st)
        print("drift after 25 s: error \(st.error_ms) ms, resyncs \(st.resyncs), correction \(st.correction_ppm) ppm")
        XCTAssertLessThan(abs(st.error_ms), 0.05)
        XCTAssertEqual(st.resyncs, 0)
    }

    /// A Bluetooth stack suddenly adding 40 ms of buffering shows up as a timestamp
    /// jump; the follower must re-lock instead of drifting away.
    func testRelockAfterTimestampJump() {
        let e = makeEngine(rate: 48000, channels: [ramp(48000 * 10)])
        let o = sc_output_create(e, 48000)!
        let t0: Int64 = 9_000_000_000_000
        sc_engine_start(e, 0, t0)
        var dev = SimDevice(o, actualRate: 48000)
        for i in 0..<300 {
            if i == 150 { dev.framePos += 0.040 * 48000 }
            dev.step(t0: t0)
        }
        var st = SCOutputStats(); sc_output_get_stats(o, &st)
        XCTAssertEqual(st.resyncs, 1)
        XCTAssertLessThan(abs(st.error_ms), 0.05)
    }

    /// A scheduled clip must start exactly at its acoustic start time given compensation.
    func testClipTiming() {
        let e = sc_engine_create(1 << 16)!
        sc_engine_reset(e, 48000, 0, 2)
        let o = sc_output_create(e, 48000)!
        sc_output_set_compensation_ns(o, 150_000_000)
        let clip = [Float](repeating: 1, count: 100)
        let t0: Int64 = 5_000_000_000_000
        clip.withUnsafeBufferPointer { p in
            sc_output_schedule_clip(o, p.baseAddress, 100, t0 + 160_000_000, 1)
            var dev = SimDevice(o, frames: 1024, actualRate: 48000)
            dev.step(t0: t0)
            XCTAssertEqual(dev.captured[0].firstIndex { $0 > 0.5 }, 480) // 10 ms at 48 kHz
        }
    }
}

final class CalibrationAnalysisTests: XCTestCase {
    /// A chirp in noise plus a louder late reflection: the detector must return the direct path.
    func testArrivalDetection() {
        let rate = 48000.0
        let ref = Signals.chirp(rate: rate), refQ = Signals.chirp(rate: rate, quadrature: true)
        var sig = [Float](repeating: 0, count: 40000)
        var rng = SystemRandomNumberGenerator()
        for i in sig.indices { sig[i] = Float.random(in: -0.02...0.02, using: &rng) }
        let ip = 12345
        for (k, v) in ref.enumerated() where ip + k < sig.count { sig[ip + k] += 0.3 * v }
        for (k, v) in ref.enumerated() where ip + 240 + k < sig.count { sig[ip + 240 + k] += 0.45 * v }
        let (lag, snr) = Calibrator.findArrival(signal: sig, reference: ref, quadrature: refQ)!
        print("detected lag \(lag) (true \(ip)), SNR \(snr) dB")
        XCTAssertEqual(lag, Double(ip), accuracy: 1.0)
        XCTAssertGreaterThan(snr, 12)
    }
}

final class CalibrationUpgradeTests: XCTestCase {
    /// Speaker as quiet as Zebronics was (old probe below the 12 dB gate): the new probe
    /// must be detected, accurately, where the old one is not.
    func testProbeDetectsQuietSpeaker() {
        let rate = 44100.0
        var rng = SystemRandomNumberGenerator()
        func trial(_ ref: [Float], _ q: [Float], level: Float, ip: Int) -> (Double, Double) {
            var sig = [Float](repeating: 0, count: Int(rate * 1.2))
            for i in sig.indices { sig[i] = Float.random(in: -0.05...0.05, using: &rng) }
            for (k, v) in ref.enumerated() where ip + k < sig.count { sig[ip + k] += level * v }
            return Calibrator.findArrival(signal: sig, reference: ref, quadrature: q, rate: rate)!
        }
        let oldI = Signals.chirp(rate: rate), oldQ = Signals.chirp(rate: rate, quadrature: true)
        let newI = Signals.probe(rate: rate), newQ = Signals.probe(rate: rate, quadrature: true)
        var oldSNR: [Double] = [], newSNR: [Double] = [], newErr: [Double] = []
        for t in 0..<6 {
            let ip = 9000 + 37 * t
            oldSNR.append(trial(oldI, oldQ, level: 0.004, ip: ip).1)
            let (lag, snr) = trial(newI, newQ, level: 0.004, ip: ip)
            newSNR.append(snr); newErr.append(abs(lag - Double(ip)) / rate * 1000)
        }
        let o = oldSNR.sorted()[3], n = newSNR.sorted()[3]
        print(String(format: "quiet speaker: old probe SNR %.1f dB (median of 6), new probe SNR %.1f dB, new timing error max %.3f ms", o, n, newErr.max()!))
        XCTAssertLessThan(o, 12)
        XCTAssertGreaterThan(n, 12)
        XCTAssertLessThan(newErr.max()!, 0.1)
    }

    /// Band slices of the sweep recover a band delay (speaker DSP delaying the bass).
    func testBandDelayMeasured() {
        let rate = 48000.0
        let refs = Calibrator.references(rate: rate)
        let probe = refs.i
        let bass = Signals.probeBand(rate: rate, lo: 200, hi: 700)
        let delay = 144 // 3 ms
        var sig = [Float](repeating: 0, count: 60000)
        let ip = 20000
        for (k, v) in probe.enumerated() { sig[ip + k + (k < bass.upperBound ? delay : 0)] += 0.3 * v }
        let (lag, _) = Calibrator.findArrival(signal: sig, reference: refs.i, quadrature: refs.q, rate: rate)!
        var measured: [Double] = []
        for (range, bi, bq) in refs.bands {
            let expect = Int(lag) + range.lowerBound
            let a = expect - 1920, b = expect + 1920 + bi.count
            let (bl, _) = Calibrator.findArrival(signal: Array(sig[a..<b]), reference: bi, quadrature: bq, rate: rate)!
            measured.append((Double(a) + bl - Double(range.lowerBound) - Double(ip)) / rate * 1000)
        }
        print(String(format: "band arrivals vs true start: bass %+.2f, mid %+.2f, treble %+.2f ms (bass delayed 3.00 ms)", measured[0], measured[1], measured[2]))
        XCTAssertEqual(measured[0], 3.0, accuracy: 0.25)
        XCTAssertEqual(measured[1], 0, accuracy: 0.1)
        XCTAssertEqual(measured[2], 0, accuracy: 0.1)
    }

    func testRobustRejectsOutlier() {
        let r = Calibrator.robust([10.1, 10.3, 9.9, 31.0])!
        XCTAssertEqual(r.kept, 3)
        XCTAssertEqual(r.median, 10.1, accuracy: 1e-9)
        XCTAssertLessThan(r.se, 0.2)
    }

    /// Per-block timestamps follow the microphone's real clock (here 60 ppm fast) and
    /// survive a dropped block; first_ns + k/rate does not.
    func testCaptureTimeMapping() {
        let rate = 48000.0, block = 512
        let cap = sc_capture_create(UInt32(rate * 40), rate)!
        defer { sc_capture_destroy(cap) }
        sc_capture_arm(cap)
        let proc = sc_capture_ioproc_ptr()
        let truePeriod = 1e9 / (rate * (1 + 60e-6))   // ns per sample
        let t0: Int64 = sc_now_ns()
        var buf = [Float](repeating: 0, count: block)
        var written = 0
        for k in 0..<(Int(rate * 30) / block) {
            if k == 1000 { continue } // the HAL dropped this input block
            let tns = Double(t0) + Double(k * block) * truePeriod
            var ts = AudioTimeStamp()
            ts.mHostTime = nsToHost(Int64(tns)); ts.mFlags = [.hostTimeValid]
            buf.withUnsafeMutableBytes { raw in
                var abl = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(block * 4), mData: raw.baseAddress))
                var outABL = AudioBufferList(mNumberBuffers: 0, mBuffers: AudioBuffer())
                _ = proc(0, &ts, &abl, &ts, &outABL, &ts, UnsafeMutableRawPointer(cap))
            }
            written += block
        }
        // Sample at capture index i (after the drop) was taken at block k = i/512 + 1.
        let i = written - 100
        let trueNs = Double(t0) + Double(i + block) * truePeriod
        let mapped = sc_capture_time_ns(cap, Double(i))
        let naive = Double(sc_capture_first_ns(cap)) + Double(i) / rate * 1e9
        print(String(format: "capture timing after 30 s: per-block mapping error %.3f ms, naive error %.3f ms", abs(mapped - trueNs) / 1e6, abs(naive - trueNs) / 1e6))
        XCTAssertLessThan(abs(mapped - trueNs), 50_000)     // < 0.05 ms (host-tick rounding)
        XCTAssertGreaterThan(abs(naive - trueNs), 1_000_000) // naive is > 1 ms off
    }
}

import AVFoundation

enum Analysis {
    /// THD+N in dB relative to the tone: 4-term Blackman-Harris window, FFT, everything
    /// in 10 Hz–20 kHz except ±20 Hz around the tone counts as noise + distortion.
    static func thdn(_ x: [Float], rate: Double, tone: Double) -> Double {
        let n = x.count
        let log2n = vDSP_Length(log2(Double(n)))
        // Kaiser window, beta 20: sidelobes far below -150 dB, so window leakage cannot
        // masquerade as distortion (a 4-term Blackman-Harris floors out near -100 dB).
        func i0(_ x: Double) -> Double { var s = 1.0, t = 1.0; for k in 1..<200 { t *= (x / 2) * (x / 2) / Double(k * k); s += t; if t < 1e-20 * s { break } }; return s }
        let beta = 20.0, i0b = i0(beta)
        var w = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let r = 2 * Double(i) / Double(n - 1) - 1
            w[i] = Float(i0(beta * sqrt(max(0, 1 - r * r))) / i0b)
        }
        var xw = [Float](repeating: 0, count: n)
        vDSP_vmul(x, 1, w, 1, &xw, 1, vDSP_Length(n))
        let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
        defer { vDSP_destroy_fftsetup(setup) }
        var re = [Float](repeating: 0, count: n / 2), im = [Float](repeating: 0, count: n / 2)
        var power = [Double](repeating: 0, count: n / 2)
        re.withUnsafeMutableBufferPointer { rp in im.withUnsafeMutableBufferPointer { ip in
            var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
            xw.withUnsafeBufferPointer { xp in
                xp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2)) }
            }
            vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
            for k in 0..<n / 2 { power[k] = Double(rp[k]) * Double(rp[k]) + Double(ip[k]) * Double(ip[k]) }
        } }
        let bin = rate / Double(n)
        var sig = 0.0, noise = 0.0
        for k in 1..<n / 2 {
            let f = Double(k) * bin
            if abs(f - tone) <= 20 { sig += power[k] }
            else if f >= 10 && f <= 20000 { noise += power[k] }
        }
        return 10 * log10(noise / sig)
    }

    /// RMS timing error of the tone (ns): phase from Hann-windowed 4096-sample blocks
    /// (50 % overlap; the window removes the bias of non-integer cycle counts), trend removed.
    static func jitterNs(_ x: [Float], rate: Double, tone: Double) -> Double {
        let block = 4096
        let hann = (0..<block).map { 0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(block - 1)) }
        var phases: [Double] = []
        var i = 0
        while i + block <= x.count {
            var c = 0.0, s = 0.0
            for k in 0..<block {
                let w = 2 * Double.pi * tone * Double(i + k) / rate
                let v = Double(x[i + k]) * hann[k]
                c += v * cos(w); s += v * sin(w)
            }
            phases.append(atan2(c, s))
            i += block / 2
        }
        for k in 1..<phases.count { while phases[k] - phases[k - 1] > .pi { phases[k] -= 2 * .pi }; while phases[k] - phases[k - 1] < -.pi { phases[k] += 2 * .pi } }
        let m = Double(phases.count)
        let xs = (0..<phases.count).map(Double.init)
        let mx = xs.reduce(0, +) / m, my = phases.reduce(0, +) / m
        var sxy = 0.0, sxx = 0.0
        for k in 0..<phases.count { sxy += (xs[k] - mx) * (phases[k] - my); sxx += (xs[k] - mx) * (xs[k] - mx) }
        let slope = sxy / sxx
        var r = 0.0
        for k in 0..<phases.count { let d = phases[k] - (my + slope * (xs[k] - mx)); r += d * d }
        return sqrt(r / m) / (2 * .pi * tone) * 1e9
    }
}

final class ClockSiblingTests: XCTestCase {
    /// Two devices on one hardware clock (e.g. built-in speakers + headphone jack):
    /// both play the original samples, aligned to the timeline.
    func testSiblingIsBitPerfectAndAligned() {
        let rate = 48000.0
        var rng = SystemRandomNumberGenerator()
        let l = (0..<Int(rate * 8)).map { _ in Float.random(in: -1...1, using: &rng) }
        let e = makeEngine(rate: rate, channels: [l, l])
        let m = sc_output_create(e, rate)!, s = sc_output_create(e, rate)!
        sc_output_set_master(m, true); sc_output_set_clock_sibling(s, true)
        sc_output_set_compensation_ns(m, 2_000_000); sc_output_set_compensation_ns(s, 5_100_000)
        let t0: Int64 = 11_000_000_000_000
        let clock = rate * (1 + 6e-6)  // one crystal, 6 ppm fast vs host
        var dm = SimDevice(m, actualRate: clock, rateScalar: 1 / (1 + 6e-6)), ds = SimDevice(s, actualRate: clock, rateScalar: 1 / (1 + 6e-6))
        ds.framePos = 137 // different phase of the callback cycle
        for _ in 0..<100 { dm.step(t0: t0); ds.step(t0: t0) } // devices run before playback; gain settles
        dm.captured = [[], []]; ds.captured = [[], []]
        let pre = dm.framePos
        sc_engine_start(e, 0, t0 + Int64(pre / clock * 1e9) + 50_000_000)
        while ds.captured[0].count < Int(rate * 6) { dm.step(t0: t0); ds.step(t0: t0) }
        var st = SCOutputStats(); sc_output_get_stats(s, &st)
        // which source frame does each device play at the same acoustic instant?
        guard let fm = dm.captured[0].firstIndex(where: { $0 != 0 }), let fs = ds.captured[0].firstIndex(where: { $0 != 0 }) else { return XCTFail("silent") }
        var mismatches = 0
        for k in 0..<Int(rate * 4) where ds.captured[0][fs + k].bitPattern != l[k].bitPattern { mismatches += 1 }
        // acoustic time of first sample: device time + latency
        let tm = (Double(fm) + pre) / clock + 0.002, ts = (Double(fs) + pre + 137) / clock + 0.0051
        print(String(format: "clock sibling: path %d, fallback %d, %d mismatches, offset to master %.1f µs, resyncs %d", st.path, st.sibling_fallback ? 1 : 0, mismatches, (ts - tm) * 1e6, st.resyncs))
        XCTAssertEqual(st.path, Int32(SC_PATH_BITPERFECT.rawValue))
        XCTAssertFalse(st.sibling_fallback)
        XCTAssertEqual(mismatches, 0)
        XCTAssertLessThan(abs(ts - tm), 1.0 / rate) // within one sample
    }

    /// A device that claims the master's clock domain but drifts must fall back to
    /// resampling and stay in sync.
    func testFalseSiblingFallsBackToResampling() {
        let rate = 48000.0, total = Int(rate * 30)
        let e = makeEngine(rate: rate, channels: [(0..<total).map { Float($0) / Float(total) }])
        let m = sc_output_create(e, rate)!, s = sc_output_create(e, rate)!
        sc_output_set_master(m, true); sc_output_set_clock_sibling(s, true)
        let t0: Int64 = 12_000_000_000_000
        var dm = SimDevice(m, actualRate: rate), ds = SimDevice(s, actualRate: rate * (1 + 20e-6), rateScalar: 1 / (1 + 20e-6))
        sc_engine_start(e, 0, t0 + 50_000_000)
        while ds.captured[0].count < Int(rate * 25) { dm.step(t0: t0); ds.step(t0: t0) }
        var st = SCOutputStats(); sc_output_get_stats(s, &st)
        print("false sibling: fallback \(st.sibling_fallback), path \(st.path), error \(st.error_ms) ms")
        XCTAssertTrue(st.sibling_fallback)
        XCTAssertEqual(st.path, Int32(SC_PATH_RESAMPLED.rawValue))
        XCTAssertLessThan(abs(st.error_ms), 0.01)
    }
}
