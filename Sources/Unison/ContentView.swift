import SwiftUI
import UniformTypeIdentifiers
import UnisonEngine

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @State private var showLog = false

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 18) {
                header
                NowPlayingBar()
                if let e = model.errorBanner {
                    ErrorBanner(text: e) { model.errorBanner = nil }
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                speakerGrid
            }
            .animation(Motion.standard, value: model.errorBanner)
            .padding(.horizontal, 22)
            .padding(.top, 36)
            .padding(.bottom, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

            // Floating inspector, inset from the window edges like Apple's own apps.
            SyncPanel(showLog: $showLog)
                .frame(width: 330)
                .padding(.vertical, 10)
                .padding(.trailing, 10)
        }
        .background {
            ZStack {
                WindowBackdrop()
                Palette.black.opacity(0.88)
                AmbientBackground(energy: model.state == .playing ? 1 : 0)
            }
            .ignoresSafeArea()
        }
        .tint(Theme.accent)
        .preferredColorScheme(.dark)
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            guard let p = providers.first else { return false }
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                if let url { Task { @MainActor in model.load(url) } }
            }
            return true
        }
        .sheet(isPresented: $showLog) { LogView().environmentObject(model) }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 3) {
                Text("SyncWave").font(.system(size: 28, weight: .bold, design: .rounded))
                Text("\(model.activeSpeakers.count) of \(model.speakers.filter(\.connected).count) speakers active")
                    .font(.system(size: 12)).foregroundStyle(Theme.text2)
            }
            Spacer()
            QualityBadge(quality: model.quality, accuracy: model.groupAccuracyMs, active: model.activeSpeakers.count)
        }
    }

    private var speakerGrid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 300, maximum: 520), spacing: 18, alignment: .top)], alignment: .leading, spacing: 18) {
                ForEach(model.speakers) { s in SpeakerCard(speaker: s).transition(Motion.appear) }
            }
            // Speakers appearing, leaving or re-sorting (connect / disconnect / enable) glide.
            .animation(Motion.standard, value: model.speakerLayoutKey)
            .padding(.top, 2)
            .padding(.bottom, 12)
            if model.speakers.isEmpty {
                Text("No audio output devices found.").foregroundStyle(Theme.text2).padding(40)
            }
        }
        .scrollIndicators(.hidden)
        .scrollClipDisabled()   // let the glass edges and shadows render fully
    }
}

struct QualityBadge: View {
    let quality: SyncQuality
    let accuracy: Double?
    let active: Int
    var body: some View {
        HStack(spacing: 10) {
            Circle().fill(Theme.color(quality)).frame(width: 8, height: 8)
                .shadow(color: Theme.color(quality).opacity(0.8), radius: 4)
                .animation(Motion.quick, value: quality)
            VStack(alignment: .trailing, spacing: 1) {
                Text(active < 2 ? "Sync" : "Sync · \(quality.label)").font(.system(size: 12.5, weight: .semibold))
                Text(detail).font(.system(size: 11)).foregroundStyle(Theme.text2).monospacedDigit()
                    .contentTransition(.numericText())
                    .animation(Motion.quick, value: detail)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 9)
        .glassCapsule(tint: active >= 2 ? Theme.color(quality).opacity(0.25) : nil, interactive: true)
        .help(quality.explanation)
    }
    var detail: String {
        if active < 2 { return active == 0 ? "No speakers active" : "Single speaker" }
        guard let a = accuracy else { return "Accuracy unknown (manual)" }
        return String(format: "est. within ±%.0f ms", a)
    }
}

struct ErrorBanner: View {
    let text: String
    let dismiss: () -> Void
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.bad)
            Text(text).font(.system(size: 12)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button(action: dismiss) { Image(systemName: "xmark") }.buttonStyle(.plain).foregroundStyle(Theme.text2)
        }
        .glassPanel(cornerRadius: 16, tint: Theme.bad.opacity(0.25), padding: 12)
    }
}
