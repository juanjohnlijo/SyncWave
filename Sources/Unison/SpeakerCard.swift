import SwiftUI
import SyncCore
import UnisonEngine

struct SpeakerCard: View {
    @EnvironmentObject var model: AppModel
    let speaker: SpeakerStatus
    @State private var delayText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if speaker.settings.enabled && speaker.connected {
                VStack(alignment: .leading, spacing: 14) {
                    Divider().opacity(0.5)
                    controls
                    Divider().opacity(0.5)
                    timing
                    syncStatus
                    speakerTone
                    signalPath
                    actions
                }
                .transition(Motion.appear)
            } else if !speaker.connected {
                Text("Disconnected — will rejoin automatically when it reconnects.")
                    .font(.system(size: 11.5)).foregroundStyle(Theme.text2)
                    .transition(.opacity)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .topLeading)
        .glassPanel(cornerRadius: 24, tint: speaker.running ? Theme.accent.opacity(0.07) : nil, padding: 18)
        .hoverHighlight(cornerRadius: 24)
        .opacity(speaker.connected ? 1 : 0.6)
        .animation(Motion.standard, value: speaker.settings.enabled)
        .animation(Motion.standard, value: speaker.connected)
        .animation(Motion.quick, value: speaker.running)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 18))
                .symbolRenderingMode(.hierarchical)
                .frame(width: 42, height: 42)
                .foregroundStyle(speaker.running ? Theme.accent : Theme.text2)
                .glassCapsule(tint: speaker.running ? Theme.accent.opacity(0.2) : nil)
            VStack(alignment: .leading, spacing: 4) {
                Text(speaker.name).font(.system(size: 14, weight: .semibold)).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                // One line when there is room, two when the card is narrow (never overflows).
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 5) { transportPill; ratePill }
                    VStack(alignment: .leading, spacing: 4) { transportPill; ratePill }
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 6) {
                Toggle("", isOn: Binding(get: { speaker.settings.enabled }, set: { model.setEnabled(speaker.uid, $0) }))
                    .toggleStyle(.switch).labelsHidden().controlSize(.small)
                    .help(speaker.settings.enabled ? "Remove from playback" : "Add to playback")
                HStack(spacing: 4) {
                    Circle().fill(connectionColor).frame(width: 6, height: 6)
                    Text(connectionText).font(.system(size: 10.5)).foregroundStyle(Theme.text2).lineLimit(1).fixedSize()
                }
            }
        }
    }

    private var transportPill: some View {
        Pill(text: speaker.transport.isWireless ? "\(speaker.transport.label) · Wireless" : "\(speaker.transport.label) · Wired",
             color: speaker.transport.isWireless ? Theme.warn : Theme.accent)
    }
    private var ratePill: some View {
        HStack(spacing: 5) {
            if let d = speaker.device { Pill(text: "\(String(format: "%g", d.nominalRate / 1000)) kHz") }
            if speaker.device?.isDefaultOutput == true {
                Image(systemName: "star.fill").font(.system(size: 8)).foregroundStyle(Theme.text3).help("System default output")
            }
        }
    }

    private var icon: String {
        let n = speaker.name.lowercased()
        switch speaker.transport {
        case .builtIn: return n.contains("macbook") ? "laptopcomputer" : "speaker.wave.2.fill"
        case .bluetooth, .bluetoothLE:
            if n.contains("airpods") { return "airpodspro" }
            if n.contains("head") || n.contains("buds") || n.contains("phone") { return "headphones" }
            return "hifispeaker.fill"
        case .usb: return "cable.connector"
        case .hdmi, .displayPort: return "tv"
        case .airPlay: return "airplayaudio"
        default: return "speaker.fill"
        }
    }

    private var connectionColor: Color {
        if !speaker.connected { return Theme.bad }
        if speaker.error != nil { return Theme.warn }
        return speaker.running ? Theme.good : Theme.text3
    }
    private var connectionText: String {
        if !speaker.connected { return "Disconnected" }
        if speaker.error != nil { return "Stalled" }
        return speaker.running ? "Active" : "Connected"
    }

    // MARK: Volume & delay

    private var controls: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Button { model.setMuted(speaker.uid, !speaker.settings.muted) } label: {
                    Image(systemName: speaker.settings.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .frame(width: 18)
                        .foregroundStyle(speaker.settings.muted ? Theme.bad : Theme.text2)
                }
                .buttonStyle(.plain).help(speaker.settings.muted ? "Unmute" : "Mute")
                Slider(value: Binding(get: { Double(speaker.settings.volume) }, set: { model.setVolume(speaker.uid, Float($0)) }), in: 0...1)
                    .tint(Theme.accent)
                Text("\(Int(speaker.settings.volume * 100))%").font(.system(size: 11)).monospacedDigit().foregroundStyle(Theme.text2).frame(width: 34, alignment: .trailing)
            }
            SpeakerMeters(uid: speaker.uid, meters: model.meters)
            HStack(spacing: 8) {
                Text("Delay trim").font(.system(size: 11.5)).foregroundStyle(Theme.text2)
                    .help("Positive values make this speaker sound later. Use it for speaker placement or fine-tuning by ear.")
                Slider(value: Binding(get: { speaker.settings.userDelayMs }, set: { model.setUserDelay(speaker.uid, ($0 * 2).rounded() / 2) }), in: -250...500)
                    .tint(Palette.azure)
                Stepper("", value: Binding(get: { speaker.settings.userDelayMs }, set: { model.setUserDelay(speaker.uid, $0) }), step: 1).labelsHidden()
                Text(fmtMs(speaker.settings.userDelayMs, sign: true)).font(.system(size: 11)).monospacedDigit().frame(width: 62, alignment: .trailing)
            }
        }
    }

    // MARK: Timing breakdown

    private var timing: some View {
        VStack(spacing: 5) {
            if model.global.autoSync, let d = speaker.device {
                InfoRow(label: "Driver-reported latency", value: fmtMs(d.reportedLatencyMs),
                        help: "What macOS says this device adds. Accurate for wired devices; Bluetooth usually under-reports.")
                InfoRow(label: "Measured extra latency",
                        value: speaker.settings.calibrationMs.map { fmtMs($0, sign: true) } ?? "Not calibrated",
                        valueColor: speaker.settings.calibrationMs == nil ? (speaker.transport.isWireless ? Theme.warn : Theme.text3) : .primary,
                        help: speaker.settings.calibratedAt.map { "Calibrated \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "Run calibration to measure it with the microphone.")
            }
            InfoRow(label: "Total compensation", value: fmtMs(speaker.compensationMs), valueColor: Theme.accent,
                    help: "Audio is sent to this speaker this much earlier, so it is heard at the same moment as the others.")
        }
    }

    // MARK: Live sync status

    // MARK: This speaker's own tone (added on top of the general tone)

    @State private var showTone = false
    /// Value while a slider is being dragged; nil otherwise.
    @State private var liveTone: ToneSettings?

    private var speakerTone: some View {
        let t = liveTone ?? speaker.settings.tone
        let general = model.tone
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text("Tone").font(.system(size: 11.5)).foregroundStyle(Theme.text2)
                Spacer()
                if t.enabled && !t.isFlat {
                    Pill(text: [("B", t.bassDB), ("M", t.midDB), ("T", t.trebleDB)].filter { $0.1 != 0 }
                            .map { "\($0.0) \(String(format: "%+g", $0.1))" }.joined(separator: " · "), color: Palette.azure)
                        .transition(.opacity)
                }
                Toggle("", isOn: Binding(get: { t.enabled }, set: { v in
                    var n = t; n.enabled = v; liveTone = n; model.setSpeakerTone(speaker.uid, n)
                    if v { withAnimation(Motion.standard) { showTone = true } }
                }))
                .toggleStyle(.switch).labelsHidden().controlSize(.mini)
                .help(t.enabled ? "Turn this speaker's own tone off" : "Give this speaker its own bass, mid and treble, on top of the general tone")
                Button { withAnimation(Motion.standard) { showTone.toggle() } } label: {
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(showTone ? 90 : 0))
                }
                .buttonStyle(.plain).foregroundStyle(Theme.text2).help("This speaker's own tone")
            }
            if showTone {
                VStack(alignment: .leading, spacing: 6) {
                    speakerBand("Bass", t.bassDB, enabled: t.enabled) { $0.bassDB = $1 }
                    speakerBand("Mid", t.midDB, enabled: t.enabled) { $0.midDB = $1 }
                    speakerBand("Treble", t.trebleDB, enabled: t.enabled) { $0.trebleDB = $1 }
                    HStack {
                        Text(!t.enabled ? "Off: this speaker uses the general tone only." :
                             general.enabled ? "Added to the general tone (\(general.presetLabel(custom: model.global.tonePresets)))." : "General tone is off: only this speaker's tone applies.")
                            .font(.system(size: 10)).foregroundStyle(Theme.text3).fixedSize(horizontal: false, vertical: true)
                            .contentTransition(.opacity)
                        Spacer()
                        Button("Reset") { var n = t; n.bassDB = 0; n.midDB = 0; n.trebleDB = 0; liveTone = n; model.setSpeakerTone(speaker.uid, n) }
                            .buttonStyle(.plain).font(.system(size: 10.5)).foregroundStyle(t.isFlat ? Theme.text3.opacity(0.5) : Theme.text2)
                            .disabled(t.isFlat).help("Set this speaker's bass, mid and treble to 0 dB")
                    }
                }
                .transition(Motion.appear)
            }
        }
        .animation(Motion.quick, value: t.enabled)
        .animation(Motion.quick, value: t.isFlat)
        .onChange(of: speaker.settings.tone) { liveTone = nil }
    }

    private func speakerBand(_ name: String, _ value: Float, enabled: Bool, _ set: @escaping (inout ToneSettings, Float) -> Void) -> some View {
        HStack(spacing: 8) {
            Text(name).font(.system(size: 11)).frame(width: 40, alignment: .leading)
            Slider(value: Binding(get: { Double(value) }, set: { v in
                var n = liveTone ?? speaker.settings.tone
                set(&n, Float((v * 2).rounded() / 2))  // 0.5 dB steps, exact 0 dB detent
                liveTone = n
                model.setSpeakerTone(speaker.uid, n, persist: false)
            }), in: Double(ToneSettings.range.lowerBound)...Double(ToneSettings.range.upperBound)) { editing in
                if !editing, let n = liveTone { model.setSpeakerTone(speaker.uid, n) } // save on release; cleared when the saved value arrives
            }
            .tint(Palette.azure).controlSize(.mini)
            Text(value == 0 ? "0 dB" : String(format: "%+.1f dB", value))
                .font(.system(size: 10.5)).monospacedDigit().frame(width: 48, alignment: .trailing)
                .contentTransition(.numericText())
            Button { var n = liveTone ?? speaker.settings.tone; set(&n, 0); liveTone = n; model.setSpeakerTone(speaker.uid, n) } label: {
                Image(systemName: "arrow.counterclockwise").font(.system(size: 9))
            }
            .buttonStyle(.plain).foregroundStyle(value == 0 ? Theme.text3.opacity(0.4) : Theme.text2)
            .disabled(value == 0).help("Reset \(name.lowercased()) to 0 dB")
        }
        .opacity(enabled ? 1 : 0.45)
        .disabled(!enabled)
    }

    // MARK: Signal path (what happens to the audio on its way to this speaker)

    @State private var showPath = false

    private var signalPath: some View {
        let sp = speaker.signal
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text("Audio quality").font(.system(size: 11.5)).foregroundStyle(Theme.text2)
                Spacer()
                Pill(text: sp.headline, color: Self.color(sp.grade), filled: sp.grade == .bitPerfect)
                if !sp.details.isEmpty {
                    Button { withAnimation(Motion.standard) { showPath.toggle() } } label: {
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                            .rotationEffect(.degrees(showPath ? 90 : 0))
                    }
                    .buttonStyle(.plain).foregroundStyle(Theme.text2).help("What happens to the audio on its way to this speaker")
                }
            }
            if showPath {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(sp.details, id: \.self) { line in
                        Text("• " + line).font(.system(size: 10.5)).foregroundStyle(Theme.text2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .transition(.opacity)
            }
        }
        .help(sp.details.joined(separator: "\n"))
    }

    static func color(_ g: SignalPath.Grade) -> Color {
        switch g {
        case .bitPerfect: Theme.good
        case .transparent: Theme.accent
        case .resampled, .lossyLink: Theme.warn
        case .degraded: Theme.bad
        case .idle: Theme.text2
        }
    }

    private var syncStatus: some View {
        let st = speaker.stats
        let state = Int(st?.state ?? 0)
        let (label, color): (String, Color) = {
            guard model.state == .playing else { return ("Ready", Theme.text2) }
            switch state {
            case 1: return ("Locked", Theme.good)
            case 2: return ("Converging", Theme.warn)
            case 3: return ("Underrun", Theme.bad)
            default: return ("Idle", Theme.text2)
            }
        }()
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Pill(text: label, color: color, filled: label == "Locked")
                if model.state == .playing, let st {
                    Text(String(format: "timeline error %+.2f ms", st.error_ms)).font(.system(size: 10.5)).monospacedDigit().foregroundStyle(Theme.text2)
                }
                Spacer()
                accuracyPill
            }
            if let st, st.callbacks > 0 {
                let drift = stat("Clock drift", String(format: "%+.1f ppm", st.drift_ppm), "This device's clock vs the Mac's; continuously compensated by resampling.")
                let corr = stat("Correction", String(format: "%+.1f ppm", st.correction_ppm), "Extra rate trim the controller is applying right now.")
                let relock = stat("Re-locks", "\(st.resyncs)", "Times the speaker jumped back onto the timeline (e.g. Bluetooth buffer changes).")
                let under = stat("Underruns", "\(st.underruns)", "Callbacks where audio was not ready in time.")
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { drift; corr; relock; under }
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                        GridRow { drift; corr }
                        GridRow { relock; under }
                    }
                }
            }
            Text(speaker.accuracy.note).font(.system(size: 10.5)).foregroundStyle(Theme.text3)
        }
    }

    private var accuracyPill: some View {
        let a = speaker.accuracy
        let text: String = a.plusMinusMs.map { String(format: "±%.0f ms", $0) } ?? (a.basis == .manual ? "Manual" : "—")
        let color: Color = {
            guard let v = a.plusMinusMs else { return Theme.text2 }
            return v <= 5 ? Theme.good : v <= 15 ? Theme.accent : v <= 30 ? Theme.warn : Theme.bad
        }()
        return Pill(text: text, color: color).help("Estimated timing accuracy (\(a.basis.rawValue))")
    }

    private func stat(_ title: String, _ value: String, _ help: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.system(size: 9.5)).foregroundStyle(Theme.text3)
            Text(value).font(.system(size: 11)).monospacedDigit()
        }
        .help(help)
    }

    // MARK: Actions

    private var actions: some View {
        HStack(spacing: 8) {
            Button { model.test(speaker.uid) } label: { Label("Test", systemImage: "bell") }
                .help("Play a short chime on this speaker only")
            Button { model.calibrate([speaker.uid]) } label: { Label("Calibrate", systemImage: "waveform.badge.mic") }
                .disabled(model.calibrating)
                .help("Measure this speaker's real latency with the Mac's microphone")
            Spacer()
            if speaker.settings.calibrationMs != nil {
                Button("Reset") { model.clearCalibration(speaker.uid) }
                    .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Theme.text3)
                    .help("Forget the measured latency for this speaker")
            }
        }
        .controlSize(.small)
        .glassButton()
    }
}

/// The two level meters of one speaker; observes only the meter store.
struct SpeakerMeters: View {
    let uid: String
    @ObservedObject var meters: MeterStore
    var body: some View {
        let lv = meters.levels[uid] ?? .init(l: 0, r: 0)
        VStack(spacing: 3) {
            LevelMeter(level: lv.l)
            LevelMeter(level: lv.r)
        }
    }
}
