import Foundation

/// Test and measurement signals, generated at the device's own sample rate.
public enum Signals {
    /// Two-partial bell, 0.5 s.
    public static func chime(rate: Double) -> [Float] {
        let n = Int(rate * 0.5)
        return (0..<n).map { i in
            let t = Double(i) / rate
            let env = min(1, t / 0.004) * exp(-t * 7)
            return Float(0.35 * env * (sin(2 * .pi * 880 * t) + 0.5 * sin(2 * .pi * 1318.5 * t)))
        }
    }

    /// Eight short clicks, 0.5 s apart. Perfect sync = single clicks; offset = flam/echo.
    public static func clickTrack(rate: Double, count: Int = 8, interval: Double = 0.5) -> [Float] {
        let n = Int(rate * interval * Double(count))
        var out = [Float](repeating: 0, count: n)
        let clickLen = Int(rate * 0.004)
        for c in 0..<count {
            let start = Int(Double(c) * interval * rate)
            for i in 0..<clickLen where start + i < n {
                let t = Double(i) / rate
                let w = 0.5 - 0.5 * cos(2 * .pi * Double(i) / Double(clickLen))
                out[start + i] = Float(0.7 * w * sin(2 * .pi * 2500 * t))
            }
        }
        return out
    }

    /// Exponential sine sweep used as the calibration probe. Its autocorrelation is a
    /// sharp peak, so arrival time can be found to a fraction of a millisecond even
    /// through small laptop speakers or Bluetooth codecs.
    public static func chirp(rate: Double, f0: Double = 500, f1: Double = 7000, duration: Double = 0.15, quadrature: Bool = false, amplitude: Double = 0.5) -> [Float] {
        let n = Int(rate * duration)
        let k = log(f1 / f0)
        let fade = Int(Double(n) * 0.08)
        return (0..<n).map { i in
            let t = Double(i) / rate
            let phase = 2 * .pi * f0 * duration / k * (exp(t / duration * k) - 1)
            var w = 1.0
            if i < fade { w = 0.5 - 0.5 * cos(.pi * Double(i) / Double(fade)) }
            if i >= n - fade { w = 0.5 - 0.5 * cos(.pi * Double(n - 1 - i) / Double(fade)) }
            return Float(amplitude * w * (quadrature ? cos(phase) : sin(phase)))
        }
    }

    /// Calibration probe: a 0.4 s, 200 Hz–8 kHz sweep at −3 dBFS. Against the earlier
    /// 0.15 s, 500 Hz–7 kHz probe it has 3.2× the time-bandwidth product (+5 dB matched-
    /// filter gain) and +3 dB level, and covers the low band where speaker DSP and bass
    /// ports add their own delay.
    public static let probeF0 = 200.0, probeF1 = 8000.0, probeDuration = 0.4
    public static func probe(rate: Double, quadrature: Bool = false) -> [Float] {
        chirp(rate: rate, f0: probeF0, f1: probeF1, duration: probeDuration, quadrature: quadrature, amplitude: 0.7)
    }
    /// Sample range of the probe that sweeps through [lo, hi] Hz.
    public static func probeBand(rate: Double, lo: Double, hi: Double) -> Range<Int> {
        let k = log(probeF1 / probeF0), n = Double(Int(rate * probeDuration))
        let a = Int(n * log(lo / probeF0) / k), b = Int(n * log(hi / probeF0) / k)
        return max(0, a)..<min(Int(n), b)
    }
}
