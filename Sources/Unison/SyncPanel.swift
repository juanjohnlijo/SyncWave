import SwiftUI
import UnisonEngine

struct SyncPanel: View {
    @EnvironmentObject var model: AppModel
    @Binding var showLog: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Synchronization").font(.system(size: 17, weight: .semibold))
                    Spacer()
                    AboutButton()
                }
                .padding(.top, 22)
                modeSection
                fidelitySection
                ToneSection()
                calibrationSection
                if !model.warnings.isEmpty { warningsSection.transition(Motion.appear) }
                bufferSection
                limitsSection
                Button { showLog = true } label: { Label("Show log", systemImage: "list.bullet.rectangle") }
                    .glassButton().controlSize(.small)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 24)
            .animation(Motion.standard, value: model.warnings)
            .animation(Motion.standard, value: model.calibrating)
            .animation(Motion.standard, value: model.calibrationResults.map(\.id))
            .animation(Motion.standard, value: model.verification)
        }
        .scrollIndicators(.hidden)
        .scrollClipDisabled(false)
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .glassPanel(cornerRadius: 28, padding: 0)
    }

    private var modeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel(text: "Mode")
            Toggle(isOn: Binding(get: { model.global.autoSync }, set: { model.setAutoSync($0) })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Automatic synchronization").font(.system(size: 12.5, weight: .medium))
                    Text(model.global.autoSync ? "Compensates driver latency + measured latency." : "Manual: only your delay trims are applied.")
                        .font(.system(size: 11)).foregroundStyle(Theme.text2)
                }
            }
            .toggleStyle(.switch).controlSize(.small)
            Text(model.activeSpeakers.count < 2 ? "Enable two or more speakers to play in sync." : model.quality.explanation)
                .font(.system(size: 11)).foregroundStyle(model.activeSpeakers.count < 2 ? Theme.text2 : Theme.color(model.quality))
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button { model.syncTest() } label: { Label("Sync test", systemImage: "metronome") }
                    .help("Eight clicks on every speaker at the same moment. In sync they sound like one click.")
                Button { model.resync() } label: { Label("Resync", systemImage: "arrow.triangle.2.circlepath") }
                    .help("Restart every speaker's stream and re-lock it to the timeline")
            }
            .glassButton().controlSize(.small)
            .disabled(model.activeSpeakers.isEmpty)
        }
    }

    @State private var naming = false
    @State private var profileName = ""

    private var calibrationSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel(text: "Latency calibration")
            Text("Each speaker plays short sweeps; the Mac's microphone measures when they actually arrive, the correction is applied, then every speaker is measured again to verify it (about 10 s per speaker). Keep the room quiet and the speakers within a few metres of the Mac.")
                .font(.system(size: 11)).foregroundStyle(Theme.text2).fixedSize(horizontal: false, vertical: true)
            Button { model.calibrate() } label: {
                Label(model.calibrating ? "Calibrating…" : "Calibrate all speakers", systemImage: "waveform.badge.mic")
                    .frame(maxWidth: .infinity)
            }
            .glassButton(prominent: true)
            .controlSize(.large)
            .disabled(model.calibrating || model.activeSpeakers.isEmpty)
            HStack {
                Button { model.calibrate(verifyOnly: true) } label: { Label("Verify sync", systemImage: "checkmark.seal") }
                    .help("Measure how well the speakers line up right now, without recalibrating. Corrects only a speaker that is measurably off.")
                    .disabled(model.calibrating || model.activeSpeakers.isEmpty)
                Menu {
                    Button("Save current calibration…") { profileName = ""; naming = true }
                        .disabled(model.activeSpeakers.isEmpty)
                    if !model.global.profiles.isEmpty {
                        Divider()
                        ForEach(model.global.profiles) { p in
                            Button("Load “\(p.name)” (\(p.entries.count) speakers)") { model.loadProfile(p.id) }
                        }
                        Divider()
                        Menu("Delete") {
                            ForEach(model.global.profiles) { p in Button(p.name) { model.deleteProfile(p.id) } }
                        }
                    }
                } label: { Label("Profiles", systemImage: "person.crop.square.badge.camera") }
                    .menuStyle(.button).fixedSize()
                    .help("Save calibrations for different listening positions or speaker setups")
            }
            .glassButton().controlSize(.small)
            .alert("Save calibration profile", isPresented: $naming) {
                TextField("Name, e.g. Sofa", text: $profileName)
                Button("Save") { if !profileName.trimmingCharacters(in: .whitespaces).isEmpty { model.saveProfile(profileName.trimmingCharacters(in: .whitespaces)) } }
                Button("Cancel", role: .cancel) {}
            } message: { Text("Stores each active speaker's measured latency and trim. Calibrate with the Mac at that listening position first.") }
            if model.calibrating {
                ProgressView(value: model.calibrationProgress).tint(Theme.accent)
                    .animation(Motion.quick, value: model.calibrationProgress)
                    .transition(.opacity)
            }
            if let m = model.calibrationMessage {
                Text(m).font(.system(size: 11)).foregroundStyle(Theme.text2)
                    .contentTransition(.opacity)
                    .animation(Motion.quick, value: m)
            }
            verificationSummary
            ForEach(model.calibrationResults) { r in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Image(systemName: r.ok ? "checkmark.circle.fill" : "xmark.circle.fill").foregroundStyle(r.ok ? Theme.good : Theme.bad)
                        Text(r.name).font(.system(size: 11.5, weight: .medium)).lineLimit(1)
                        Spacer()
                        if let v = r.verifiedResidualMs { Text("verified " + fmtMs(v, sign: true)).font(.system(size: 11)).monospacedDigit() }
                        else if let v = r.residualMs { Text(fmtMs(v, sign: true)).font(.system(size: 11)).monospacedDigit() }
                    }
                    Text(resultDetail(r))
                        .font(.system(size: 10.5)).foregroundStyle(Theme.text3).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func resultDetail(_ r: CalibrationResult) -> String {
        guard r.ok else { return r.message }
        var parts: [String] = []
        if let m = r.residualMs {
            parts.append(String(format: "measured %+.2f ms ± %.2f (%d/%d probes, SNR %.0f dB)", m, r.standardErrorMs ?? 0, r.validProbes, r.totalProbes, r.snrDB ?? 0))
        }
        if let v = r.verifiedResidualMs {
            parts.append(String(format: "after %d correction%@: %+.2f ms ± %.2f", r.corrections, r.corrections == 1 ? "" : "s", v, r.verifiedErrorMs ?? 0))
        }
        if r.message != "OK" { parts.append(r.message) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var verificationSummary: some View {
        if let v = model.verification, v.entries.count >= 2 {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Circle().fill(Theme.color(SyncQuality.from(ms: v.offsetMs + 2 * v.uncertaintyMs))).frame(width: 7, height: 7)
                    Text(String(format: "Measured: speakers within %.2f ± %.2f ms", v.offsetMs, v.uncertaintyMs))
                        .font(.system(size: 12, weight: .semibold)).monospacedDigit()
                }
                Text("Verified acoustically \(v.date.formatted(.relative(presentation: .named))); ± is one standard error.")
                    .font(.system(size: 10.5)).foregroundStyle(Theme.text3)
                ForEach(AcousticAnalysis.describe(offsetMs: v.offsetMs, uncertaintyMs: v.uncertaintyMs) + AcousticAnalysis.bandNotes(v), id: \.self) { line in
                    Text("• " + line).font(.system(size: 10.5)).foregroundStyle(Theme.text2).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 2)
        } else if model.activeSpeakers.count >= 2, model.global.lastVerification != nil, !model.calibrating {
            Text("Not verified for the current streams (a speaker restarted or was recalibrated since). Timing figures are estimates until you press Verify sync.")
                .font(.system(size: 10.5)).foregroundStyle(Theme.text3).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var warningsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel(text: "Attention")
            ForEach(model.warnings, id: \.self) { w in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(Theme.warn).font(.system(size: 11))
                    Text(w).font(.system(size: 11)).foregroundStyle(Theme.text2).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    // MARK: Audio quality

    private var fidelitySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel(text: "Audio quality")
            if model.mode == .system {
                Text("Source: the macOS system mix (already mixed and volume-scaled by macOS).")
                    .font(.system(size: 11)).foregroundStyle(Theme.text2).fixedSize(horizontal: false, vertical: true)
            } else if let f = model.fileInfo {
                HStack(spacing: 5) {
                    Pill(text: f.isLossy ? "Lossy source" : "Lossless", color: f.isLossy ? Theme.warn : Theme.good)
                    Pill(text: f.bitDepth > 0 ? "\(f.bitDepth)-bit" : f.formatName)
                    Pill(text: String(format: "%g kHz", f.sampleRate / 1000))
                    Pill(text: f.channelMap.layoutName)
                }
                if f.isLossy {
                    Text("The file itself is compressed (\(f.formatName)). SyncWave plays exactly what the decoder produces and cannot restore what the encoder removed.")
                        .font(.system(size: 10.5)).foregroundStyle(Theme.text3).fixedSize(horizontal: false, vertical: true)
                }
            }
            let active = model.speakers.filter { $0.running }
            if !active.isEmpty {
                let perfect = active.filter { $0.signal.grade == .bitPerfect }.count
                let worst = active.map(\.signal.grade).max() ?? .idle
                HStack(spacing: 6) {
                    Circle().fill(SpeakerCard.color(worst)).frame(width: 7, height: 7)
                    Text(model.state == .playing
                         ? "\(perfect) of \(active.count) speakers bit-perfect"
                         : "Quality is shown per speaker during playback")
                        .font(.system(size: 11.5))
                }
            }
            Toggle(isOn: Binding(get: { model.global.matchDeviceRate }, set: { model.setMatchDeviceRate($0) })) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Match speaker sample rate").font(.system(size: 12))
                    Text("Switches each speaker to the file's rate when it can, so nothing is resampled. Rates are restored when SyncWave quits.")
                        .font(.system(size: 10.5)).foregroundStyle(Theme.text3).fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(.switch).controlSize(.small)
        }
    }

    private var bufferSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionLabel(text: "Buffering")
            sliderRow("Start pre-roll", value: model.global.startLeadMs, range: 20...500, unit: "ms",
                      help: "Extra time before the first sound so every speaker starts on the same sample.") { v in model.updateGlobal { $0.startLeadMs = v } }
            sliderRow("Live safety buffer", value: model.global.liveBufferMs, range: 20...500, unit: "ms",
                      help: "System-audio mode only: headroom against dropouts. Grows automatically if a speaker starves.") { v in model.updateGlobal { $0.liveBufferMs = v } }
            sliderRow("Re-lock threshold", value: model.global.relockThresholdMs, range: 2...40, unit: "ms",
                      help: "Timing errors above this are fixed instantly (tiny click suppressed); smaller ones are slewed inaudibly.") { v in model.updateGlobal { $0.relockThresholdMs = v } }
            VStack(alignment: .leading, spacing: 4) {
                Text("Drift correction").font(.system(size: 11.5)).foregroundStyle(Theme.text2)
                Picker("", selection: Binding(get: { model.global.driftCorrection }, set: { v in model.updateGlobal { $0.driftCorrection = v } })) {
                    ForEach(DriftCorrection.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden()
            }
        }
    }

    private func sliderRow(_ title: String, value: Double, range: ClosedRange<Double>, unit: String, help: String, set: @escaping (Double) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title).font(.system(size: 11.5)).foregroundStyle(Theme.text2)
                Spacer()
                Text("\(Int(value)) \(unit)").font(.system(size: 11)).monospacedDigit()
            }
            Slider(value: Binding(get: { value }, set: { set($0.rounded()) }), in: range).tint(Palette.azure).controlSize(.small)
        }
        .help(help)
    }

    private var limitsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionLabel(text: "What to expect")
            Group {
                Text("• Wired + wired: within ~1 ms. Driver latencies are accurate and clocks are tracked continuously.")
                Text("• Bluetooth: macOS under-reports codec delay (here by 166 ms). Calibration measures and verifies it. Measured here, Bluetooth speakers also jump by ~11 ms between two latency states on their own; such a speaker is aligned to the middle (about ±6 ms, heard as one source). Reconnecting can shift latency by up to 22 ms: press Verify sync afterwards.")
                Text("• System-audio mode adds the slowest speaker's latency (~250 ms with Bluetooth), so video lip-sync will be off.")
                Text("• Calibration aligns sound at the Mac's microphone; sound travels ~2.9 ms per metre.")
                Text("• Quality: one speaker (the clock master) and any speaker on the same hardware clock get the original samples. Others are drift-corrected by a few ppm, measured as THD+N ≤ −137 dB and flat to ±0.001 dB up to 20 kHz.")
                Text("• Bluetooth always re-encodes audio with a lossy codec (AAC or SBC). That loss happens in macOS and the headset, not in SyncWave, and it cannot be avoided.")
            }
            .font(.system(size: 10.5)).foregroundStyle(Theme.text3).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Bass / mid / treble. Real filters on every speaker (see sc_tone.h); bypassed when off or flat.
struct ToneSection: View {
    @EnvironmentObject var model: AppModel
    @State private var naming = false
    @State private var presetName = ""

    var body: some View {
        let t = model.tone
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                SectionLabel(text: "Tone")
                Spacer()
                Toggle("", isOn: Binding(get: { t.enabled }, set: { v in var n = t; n.enabled = v; model.setTone(n) }))
                    .toggleStyle(.switch).labelsHidden().controlSize(.small)
                    .help(t.enabled ? "Turn tone controls off (bypassed completely)" : "Turn tone controls on")
            }
            if t.enabled {
                VStack(alignment: .leading, spacing: 9) {
                    presetRow(t)
                    band("Bass", "Depth and weight · shelf below 120 Hz", t.bassDB) { n, v in n.bassDB = v }
                    band("Mid", "Vocals and body · around 1 kHz", t.midDB) { n, v in n.midDB = v }
                    band("Treble", "Brightness and detail · shelf above 6 kHz", t.trebleDB) { n, v in n.trebleDB = v }
                    HStack {
                        Toggle(isOn: Binding(get: { t.preventClipping }, set: { v in var n = t; n.preventClipping = v; model.setTone(n) })) {
                            Text("Prevent clipping").font(.system(size: 11.5))
                        }
                        .toggleStyle(.switch).controlSize(.mini)
                        .help("Lowers the level by the largest boost, so boosted bands can never clip. Off: loud tracks may clip when boosted.")
                        Spacer()
                        Button("Reset to Flat") { model.glideTone(to: t.applying(ToneSettings.presets[0])) }
                            .glassButton().controlSize(.small)
                            .disabled(t.isFlat)
                    }
                    Text(t.isFlat ? "Flat: bypassed, the audio is untouched. Each speaker can also have its own tone (in its card)." :
                         String(format: "Applied identically on every speaker, with no added delay.%@", t.preventClipping && model.toneHeadroomDB < -0.05 ? String(format: " Level lowered %.1f dB to prevent clipping.", -model.toneHeadroomDB) : ""))
                        .font(.system(size: 10.5)).foregroundStyle(Theme.text3).fixedSize(horizontal: false, vertical: true)
                        .contentTransition(.opacity)
                }
                .transition(Motion.appear)
            }
        }
        .animation(Motion.standard, value: t.enabled)
        .animation(Motion.quick, value: t.isFlat)
    }

    private func presetRow(_ t: ToneSettings) -> some View {
        let custom = model.global.tonePresets
        let active = t.activePreset(custom: custom)
        let label = t.presetLabel(custom: custom)
        func item(_ p: ToneSettings.Preset) -> some View {
            Button { model.glideTone(to: t.applying(p)) } label: {
                let text = String(format: "%@  ·  %+g / %+g / %+g", p.name, p.bass, p.mid, p.treble)
                if active == p { Label(text, systemImage: "checkmark") } else { Text(text) }
            }
            .help(p.detail)
        }
        return HStack(spacing: 8) {
            Text("Preset").font(.system(size: 11.5)).foregroundStyle(Theme.text2)
            Menu {
                Section("Built-in (bass / mid / treble dB)") { ForEach(ToneSettings.presets) { item($0) } }
                if !custom.isEmpty { Section("Your presets") { ForEach(custom) { item($0) } } }
                Divider()
                Button("Save Current as Preset…") { presetName = active == nil && t.presetName.map(ToneSettings.isBuiltIn) == false ? (t.presetName ?? "") : ""; naming = true }
                    .disabled(t.isFlat)
                if !custom.isEmpty {
                    Menu("Delete Preset") { ForEach(custom) { p in Button(p.name, role: .destructive) { model.deleteTonePreset(p.name) } } }
                }
            } label: {
                Text(label).font(.system(size: 11.5, weight: .medium))
                    .contentTransition(.opacity)
            }
            .menuStyle(.button).buttonStyle(.plain).fixedSize()
            .padding(.horizontal, 10).padding(.vertical, 4).glassCapsule(tint: Palette.azure.opacity(0.15))
            .help("Choose a preset. Moving a slider afterwards marks it as edited; save it as your own preset to keep it.")
            .animation(Motion.quick, value: label)
            Spacer()
        }
        .alert("Save tone preset", isPresented: $naming) {
            TextField("Name, e.g. Living room", text: $presetName)
            Button("Save") { model.saveTonePreset(presetName) }
                .disabled(presetName.trimmingCharacters(in: .whitespaces).isEmpty || ToneSettings.isBuiltIn(presetName.trimmingCharacters(in: .whitespaces)))
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(String(format: "Saves bass %+.1f, mid %+.1f, treble %+.1f dB. A name you already used is replaced; built-in names can't be reused.", t.bassDB, t.midDB, t.trebleDB))
        }
    }

    private func band(_ name: String, _ help: String, _ value: Float, _ set: @escaping (inout ToneSettings, Float) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text(name).font(.system(size: 12, weight: .medium)).frame(width: 46, alignment: .leading)
                Slider(value: Binding(get: { Double(value) }, set: { v in
                    var n = model.tone
                    set(&n, Float((v * 2).rounded() / 2)) // 0.5 dB steps, exact 0 dB detent
                    model.setTone(n, persist: false)
                }), in: Double(ToneSettings.range.lowerBound)...Double(ToneSettings.range.upperBound)) { editing in
                    if editing { model.stopToneGlide() }
                    model.toneDragging = editing
                    if !editing { model.setTone(model.tone) } // save on release
                }
                .tint(Palette.azure).controlSize(.small)
                Text(value == 0 ? "0 dB" : String(format: "%+.1f dB", value))
                    .font(.system(size: 11)).monospacedDigit().frame(width: 52, alignment: .trailing)
                    .contentTransition(.numericText())
                Button { var n = model.tone; set(&n, 0); model.setTone(n) } label: {
                    Image(systemName: "arrow.counterclockwise").font(.system(size: 10))
                }
                .buttonStyle(.plain).foregroundStyle(value == 0 ? Theme.text3.opacity(0.4) : Theme.text2)
                .disabled(value == 0).help("Reset \(name.lowercased()) to 0 dB")
            }
            Text(help).font(.system(size: 10)).foregroundStyle(Theme.text3).padding(.leading, 54)
        }
    }
}

struct LogView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Log").font(.headline)
                Spacer()
                Button("Copy") {
                    let text = model.logs.map { "\($0.date.formatted(date: .omitted, time: .standard)) [\($0.level.rawValue)] \($0.category): \($0.message)" }.joined(separator: "\n")
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding()
            Divider()
            ScrollViewReader { proxy in
                List(model.logs) { e in
                    HStack(alignment: .top, spacing: 8) {
                        Text(e.date.formatted(date: .omitted, time: .standard)).foregroundStyle(Theme.text3)
                        Text(e.category).foregroundStyle(color(e.level)).frame(width: 80, alignment: .leading)
                        Text(e.message).textSelection(.enabled)
                    }
                    .font(.system(size: 11, design: .monospaced))
                    .id(e.id)
                }
                .onAppear { if let l = model.logs.last { proxy.scrollTo(l.id, anchor: .bottom) } }
            }
        }
        .frame(width: 760, height: 460)
    }
    func color(_ l: Log.Level) -> Color {
        switch l { case .error: Theme.bad; case .warning: Theme.warn; case .info: Theme.accent; case .debug: Theme.text3 }
    }
}
