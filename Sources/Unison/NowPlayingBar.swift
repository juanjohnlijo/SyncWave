import SwiftUI
import UnisonEngine

struct NowPlayingBar: View {
    @EnvironmentObject var model: AppModel
    @State private var scrubValue: Double = 0

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 14) {
                Picker("", selection: Binding(get: { model.mode }, set: { model.setMode($0) })) {
                    Label("File", systemImage: "music.note").tag(SourceMode.file)
                    Label("System Audio", systemImage: "macwindow").tag(SourceMode.system)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 230)

                if model.mode == .file {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.fileInfo?.title ?? "No file loaded").font(.system(size: 13.5, weight: .semibold)).lineLimit(1)
                        Text(fileDetail).font(.system(size: 11)).foregroundStyle(Theme.text2).lineLimit(1)
                    }
                    .transition(.opacity)
                    Spacer()
                    Button { model.openFile() } label: { Label("Open…", systemImage: "folder") }
                        .glassButton()
                        .transition(.opacity)
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Everything your Mac plays").font(.system(size: 13.5, weight: .semibold))
                        Text(model.state == .playing
                             ? String(format: "Live%@ · end-to-end delay %.0f ms (needed to cover the slowest speaker)", model.liveViaDevice ? " from the SyncWave output" : "", model.liveDelayMs)
                             : model.syncWaveDeviceSelected ? "SyncWave is your Mac's sound output — press Play to relay it"
                             : "Press Play to relay all system audio (the original output is muted meanwhile), or pick SyncWave in Sound settings")
                            .font(.system(size: 11)).foregroundStyle(Theme.text2).lineLimit(1)
                            .contentTransition(.opacity)
                    }
                    .transition(.opacity)
                    Spacer()
                }
            }
            .animation(Motion.standard, value: model.mode)

            HStack(spacing: 16) {
                HStack(spacing: 10) {
                    let canPlay = !(model.mode == .file && model.fileInfo == nil) && !model.calibrating
                    Button { model.togglePlay() } label: {
                        Image(systemName: model.state == .playing ? "pause.fill" : "play.fill")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundStyle(Palette.ice)
                            .contentTransition(.symbolEffect(.replace))
                            .glassCircle(tint: Theme.accent.opacity(canPlay ? 0.9 : 0.35), size: 50)
                            .animation(Motion.quick, value: model.state)
                            .animation(Motion.quick, value: canPlay)
                    }
                    .buttonStyle(.plain)
                    .disabled(!canPlay)
                    .help(model.state == .playing ? "Pause (Space)" : "Play (Space)")

                    Button { model.stop() } label: {
                        Image(systemName: "stop.fill").font(.system(size: 13))
                            .foregroundStyle(model.state == .stopped ? Theme.text3 : Color.primary)
                            .glassCircle(tint: nil, size: 36)
                            .animation(Motion.quick, value: model.state)
                    }
                    .buttonStyle(.plain)
                    .disabled(model.state == .stopped)
                }
                .glassGroup(spacing: 12)

                if model.mode == .file {
                    Text(fmtTime(model.scrubbing ? scrubValue : model.position)).font(.system(size: 11.5)).monospacedDigit().foregroundStyle(Theme.text2).frame(width: 40, alignment: .trailing)
                    Slider(value: Binding(get: { model.scrubbing ? scrubValue : model.position },
                                          set: { scrubValue = $0 }),
                           in: 0...max(1, model.fileInfo?.duration ?? 1)) { editing in
                        if editing { scrubValue = model.position; model.scrubbing = true }
                        else { model.seek(scrubValue); model.scrubbing = false }
                    }
                    .tint(Theme.accent)
                    .disabled(model.fileInfo == nil)
                    Text(fmtTime(model.fileInfo?.duration ?? 0)).font(.system(size: 11.5)).monospacedDigit().foregroundStyle(Theme.text2).frame(width: 40, alignment: .leading)
                } else {
                    Spacer()
                }

                HStack(spacing: 8) {
                    Image(systemName: "speaker.fill").font(.system(size: 11)).foregroundStyle(Theme.text2)
                    Slider(value: Binding(get: { Double(model.global.masterVolume) }, set: { model.setMaster(Float($0)) }), in: 0...1)
                        .tint(Palette.azure)
                        .frame(width: 120)
                    Image(systemName: "speaker.wave.3.fill").font(.system(size: 11)).foregroundStyle(Theme.text2)
                }
                .help("Master volume")
            }
        }
        .glassPanel(cornerRadius: 26, padding: 18)
    }

    var fileDetail: String {
        guard let f = model.fileInfo else { return "Open or drop an MP3, AAC/M4A, FLAC, ALAC, WAV or AIFF file" }
        return "\(f.formatName) · \(String(format: "%.1f", f.sampleRate / 1000)) kHz · \(f.channels == 1 ? "mono" : f.channels == 2 ? "stereo" : "\(f.channels) ch")"
    }
}
