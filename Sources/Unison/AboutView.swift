import SwiftUI

/// Small "About" button, top-right of the window.
struct AboutButton: View {
    @EnvironmentObject var model: AppModel
    @State private var hovering = false
    var body: some View {
        Button { model.showAbout = true } label: {
            Label("About", systemImage: "info.circle")
                .font(.system(size: 11, weight: .medium))
                .labelStyle(.titleAndIcon)
                .padding(.horizontal, 9).padding(.vertical, 4)
                .foregroundStyle(hovering ? Palette.ice : Theme.text2)
                .glassCapsule(tint: Palette.azure.opacity(hovering ? 0.22 : 0.1))
        }
        .buttonStyle(.plain)
        .onHover { h in withAnimation(Motion.hover) { hovering = h } }
        .help("About SyncWave")
    }
}

/// Short About panel.
struct AboutView: View {
    @Environment(\.dismiss) private var dismiss
    private static let instagram = URL(string: "https://www.instagram.com/juan_jjl_/")!
    private let features = [
        ("hifispeaker.2.fill", "Multi-speaker audio playback"),
        ("antenna.radiowaves.left.and.right", "Bluetooth and wired speaker support"),
        ("timer", "Audio synchronization and latency compensation"),
        ("speaker.wave.2.fill", "Individual speaker volume controls"),
        ("slider.vertical.3", "Bass, Mid and Treble controls"),
        ("music.note.list", "Custom sound presets"),
    ]

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
                        .frame(width: 22, height: 22)
                        .foregroundStyle(Theme.text2)
                        .glassCapsule()
                }
                .buttonStyle(.plain).keyboardShortcut(.cancelAction).help("Close")
            }
            Image(nsImage: NSApp.applicationIconImage)
                .resizable().interpolation(.high).frame(width: 64, height: 64)
                .shadow(color: Palette.electric.opacity(0.45), radius: 14, y: 4)
            Text("SyncWave").font(.system(size: 22, weight: .semibold)).padding(.top, 10)
            Text("One Sound. Every Speaker.")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(LinearGradient(colors: [Palette.sky, Palette.azure], startPoint: .leading, endPoint: .trailing))
                .padding(.top, 2)
            if let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                Text("Version \(v)").font(.system(size: 10)).foregroundStyle(Theme.text3).padding(.top, 4)
            }
            Text("A multi-speaker audio application that lets you play the same audio through multiple connected speakers with synchronized playback.")
                .font(.system(size: 11.5)).foregroundStyle(Theme.text2)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                .padding(.top, 14)
            VStack(alignment: .leading, spacing: 7) {
                ForEach(features, id: \.1) { icon, text in
                    HStack(spacing: 9) {
                        Image(systemName: icon).font(.system(size: 10.5)).foregroundStyle(Palette.azure).frame(width: 16)
                        Text(text).font(.system(size: 11.5))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Palette.electric.opacity(0.08)))
            .overlay(GlassRim(shape: RoundedRectangle(cornerRadius: 14, style: .continuous)))
            .padding(.top, 14)

            Divider().opacity(0.4).padding(.vertical, 14)
            VStack(spacing: 5) {
                Text("Built by Juan")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(LinearGradient(colors: [Palette.ice, Palette.sky], startPoint: .leading, endPoint: .trailing))
                    .padding(.horizontal, 12).padding(.vertical, 4)
                    .background(Capsule().fill(Palette.azure.opacity(0.14)))
                    .overlay(Capsule().strokeBorder(Palette.sky.opacity(0.25), lineWidth: 0.75))
                HStack(spacing: 4) {
                    Text("Instagram:").foregroundStyle(Theme.text3)
                    Link("@juan_jjl_", destination: Self.instagram)
                        .foregroundStyle(Palette.azure)
                        .modifier(LinkPointer())
                        .help("instagram.com/juan_jjl_")
                }
                .font(.system(size: 11))
            }
        }
        .padding(.horizontal, 22).padding(.top, 12).padding(.bottom, 20)
        .frame(width: 340)
        .background(LinearGradient(colors: [Palette.navy, .black], startPoint: .top, endPoint: .bottom))
        .overlay(GlassSheen(shape: Rectangle()))
    }
}

/// Pointing-hand cursor over the link (macOS 15+; older systems keep the arrow).
private struct LinkPointer: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15, *) { content.pointerStyle(.link) } else { content }
    }
}
