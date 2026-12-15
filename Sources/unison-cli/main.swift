import Foundation
import UnisonEngine

// Headless driver for diagnostics:
//   unison-cli list
//   unison-cli play <file> [--seconds N] [--devices all|uid,uid]
//   unison-cli test [--devices ...]          sync click test
//   unison-cli calibrate [--devices ...] [--verify-only] [--repeat N --interval S]
//   unison-cli system [--seconds N]          system audio mode
let args = CommandLine.arguments.dropFirst()
let cmd = args.first ?? "list"
func opt(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), args.index(after: i) < args.endIndex else { return nil }
    return args[args.index(after: i)]
}
Log.shared.echoToStdout = args.contains("--verbose") || cmd != "list"

// Use a separate settings domain so the CLI does not disturb the app's saved setup,
// unless --app-settings is passed.
let store = args.contains("--app-settings") ? SettingsStore() : SettingsStore(defaults: UserDefaults(suiteName: "app.unison.cli")!)
let engine = SyncEngine(settings: store, followSyncWaveDevice: false)
store.updateGlobal { $0.matchDeviceRate = !args.contains("--no-rate-match") }

// Put back any device sample rate we changed, also on Ctrl-C.
signal(SIGINT, SIG_IGN)
let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
sigint.setEventHandler { engine.stop(); engine.restoreDeviceRates(); exit(130) }
sigint.resume()

func pump(_ seconds: Double, every: Double = 1.0, _ report: (() -> Void)? = nil) {
    let end = Date().addingTimeInterval(seconds)
    var next = Date()
    while Date() < end {
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        engine.tick()
        if Date() >= next { report?(); next = Date().addingTimeInterval(every) }
    }
}

func selectDevices() {
    let sel = opt("--devices") ?? "all"
    for d in engine.devices {
        let on = sel == "all" ? !d.isHandsFreeProfile : sel.split(separator: ",").contains { d.uid == $0 || d.name == $0 }
        engine.setEnabled(d.uid, on)
    }
    pump(0.5)
}

func report() {
    for s in engine.activeSpeakers {
        guard let st = s.stats else { continue }
        let state = ["idle", "locked", "converging", "UNDERRUN"][Int(st.state)]
        print(String(format: "  %-24@ %-10@ comp %7.1f ms  err %+7.3f ms  drift %+6.1f ppm  corr %+7.1f ppm  resync %d  underrun %d  peak %.2f",
                     s.name as NSString, state as NSString, s.compensationMs, st.error_ms, st.drift_ppm, st.correction_ppm, st.resyncs, st.underruns, max(st.peak_l, st.peak_r)))
        if args.contains("--path") { print("      path: \(s.signal.headline) — " + s.signal.details.joined(separator: "; ")) }
    }
}

switch cmd {
case "list":
    for d in engine.devices {
        let acc = AccuracyModel.estimate(device: d, settings: store.device(d.uid), autoSync: true)
        print("\(d.name)\n  uid: \(d.uid)\n  \(d.transport.label) (\(d.transport.connectionLabel)), \(d.outputChannels) ch @ \(Int(d.nominalRate)) Hz\(d.isDefaultOutput ? ", system default" : "")")
        print(String(format: "  reported latency %.1f ms, I/O ahead %.1f ms, accuracy ±%.0f ms (%@)", d.reportedLatencyMs, d.ioAheadMs, acc.plusMinusMs ?? -1, acc.note))
    }
    if let mic = DeviceEnumerator.calibrationMicrophone() { print("Calibration microphone: \(mic.name)") }
    let aggs = DeviceEnumerator.aggregateDevices()
    if !aggs.isEmpty { print("Ignored aggregate devices: \(aggs.joined(separator: ", "))") }
case "play":
    guard let path = args.dropFirst().first(where: { !$0.hasPrefix("--") }) else { print("usage: play <file>"); exit(1) }
    do { try engine.load(url: URL(fileURLWithPath: path)) } catch { print("error: \(error)"); exit(1) }
    selectDevices()
    if let v = opt("--volume").flatMap(Float.init) { engine.setMasterVolume(v) }
    if let s = opt("--seek").flatMap(Double.init) { engine.seek(to: s) }
    engine.play()
    let secs = Double(opt("--seconds") ?? "15") ?? 15
    pump(secs, every: 2) { print(String(format: "t=%.1fs", engine.positionSeconds)); report() }
    engine.stop()
case "test":
    selectDevices()
    engine.playSyncTest()
    pump(5)
case "calibrate":
    selectDevices()
    let cal = Calibrator(engine: engine)
    let repeats = Int(opt("--repeat") ?? "1") ?? 1
    let interval = Double(opt("--interval") ?? "30") ?? 30
    for rep in 0..<repeats {
    if rep > 0 {
        // keep streams open and play music in between, like a real session
        if engine.fileInfo != nil { engine.setMasterVolume(0.15); engine.play() }
        pump(interval)
        engine.pause()
        print("--- pass \(rep + 1) after \(Int(interval)) s more of continuous streaming")
    }
    var done = false
    cal.run(uids: engine.activeSpeakers.map(\.uid), verifyOnly: args.contains("--verify-only"), progress: { m, _ in print("… \(m)") }) { r in
        switch r {
        case .success(let rep):
            func f(_ v: Double?, _ p: String = "%+.2f ms") -> String { v.map { String(format: p, $0) } ?? "n/a" }
            for x in rep.results {
                print("\(x.name): measured \(f(x.residualMs)) ±\(f(x.standardErrorMs, "%.2f")) (\(x.validProbes)/\(x.totalProbes), spread \(f(x.spreadMs, "%.2f ms")), SNR \(f(x.snrDB, "%.0f dB"))) → verified \(f(x.verifiedResidualMs)) ±\(f(x.verifiedErrorMs, "%.2f")) after \(x.corrections) correction(s) — \(x.message)")
                let b = x.bands.map { "\($0.label) \(f($0.offsetMs))" }.joined(separator: ", ")
                if !b.isEmpty { print("   band arrival vs broadband: \(b)") }
            }
            if let v = rep.verification, v.entries.count >= 2 {
                print(String(format: "VERIFIED inter-speaker offset at the microphone: %.2f ± %.2f ms (1σ)", v.offsetMs, v.uncertaintyMs))
                print("   " + AcousticAnalysis.describe(offsetMs: v.offsetMs, uncertaintyMs: v.uncertaintyMs).joined(separator: "\n   "))
            }
        case .failure(let e): print("calibration failed: \(e)")
        }
        done = true
    }
    while !done { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
    }
    for s in engine.activeSpeakers { print(String(format: "%@: compensation now %.1f ms", s.name, s.compensationMs)) }
case "system":
    selectDevices()
    engine.setMode(.system)
    engine.play()
    pump(Double(opt("--seconds") ?? "10") ?? 10, every: 2) { report() }
    engine.stop()
default:
    print("commands: list | play <file> | test | calibrate | system   (options: --devices, --path, --no-rate-match, --app-settings)")
}
engine.stop()
engine.restoreDeviceRates()
