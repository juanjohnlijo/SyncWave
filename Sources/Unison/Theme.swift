import AppKit
import SwiftUI
import UnisonEngine

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255, opacity: 1)
    }
}

/// The app palette: six blues on black. Nothing else.
enum Palette {
    static let navy = Color(hex: 0x03195B)      // deepest: depth, backgrounds
    static let royal = Color(hex: 0x0B2CB1)     // dark: gradients, tracks
    static let electric = Color(hex: 0x1951FC)  // primary interactive
    static let azure = Color(hex: 0x3781FC)     // secondary interactive
    static let sky = Color(hex: 0x77C1FC)       // highlights, positive states
    static let ice = Color(hex: 0xCBE9FD)       // subtle highlights, secondary text
    static let black = Color(hex: 0x000000)
}

/// Semantic colors. Status levels are told apart by brightness within the blue palette
/// (and always by their label text).
enum Theme {
    static let accent = Palette.electric
    static let text2 = Palette.ice.opacity(0.68)
    static let text3 = Palette.ice.opacity(0.42)
    static let stroke = Palette.azure.opacity(0.22)
    static let good = Palette.sky
    static let warn = Palette.azure
    static let bad = Palette.ice

    static func color(_ q: SyncQuality) -> Color {
        switch q {
        case .excellent: good
        case .good: accent
        case .fair: warn
        case .poor: bad
        case .unknown: text2
        }
    }
}

// MARK: - Motion

/// One set of timings for the whole app: critically damped (no bounce), short.
enum Motion {
    /// Layout changes: panels opening and closing, cards expanding, content swaps.
    static let standard = Animation.smooth(duration: 0.32)
    /// Small state changes: toggles, labels, colours.
    static let quick = Animation.smooth(duration: 0.2)
    /// Hover feedback.
    static let hover = Animation.easeOut(duration: 0.16)
    /// Content appearing or leaving: fade with a slight settle, never a jump.
    static let appear = AnyTransition.opacity.combined(with: .scale(scale: 0.985, anchor: .top))
}

/// Subtle edge highlight on hover (palette azure), animated.
/// Soft light falling on the top of a glass panel.
struct GlassSheen<S: InsettableShape>: View {
    let shape: S
    var body: some View {
        shape.fill(LinearGradient(colors: [Palette.ice.opacity(0.07), .clear], startPoint: .top, endPoint: .center))
            .allowsHitTesting(false)
    }
}

/// Thin specular edge: brighter on top, fading toward the bottom, like real glass.
struct GlassRim<S: InsettableShape>: View {
    let shape: S
    var body: some View {
        shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.22), Palette.ice.opacity(0.06), .white.opacity(0.04)],
                                          startPoint: .top, endPoint: .bottom), lineWidth: 0.75)
            .allowsHitTesting(false)
    }
}

struct HoverHighlight: ViewModifier {
    let cornerRadius: CGFloat
    @State private var hovering = false
    func body(content: Content) -> some View {
        content
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(LinearGradient(colors: [Palette.sky.opacity(hovering ? 0.45 : 0), Palette.azure.opacity(hovering ? 0.15 : 0)],
                                                 startPoint: .top, endPoint: .bottom), lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .shadow(color: Palette.azure.opacity(hovering ? 0.18 : 0), radius: 22, y: 10)
            .onHover { h in withAnimation(Motion.hover) { hovering = h } }
    }
}

extension View {
    func hoverHighlight(cornerRadius: CGFloat) -> some View { modifier(HoverHighlight(cornerRadius: cornerRadius)) }
}

// MARK: - Liquid Glass helpers (macOS 26+, frosted material fallback before that)

extension View {
    /// A floating glass panel.
    @ViewBuilder
    func glassPanel(cornerRadius: CGFloat = 22, tint: Color? = nil, padding: CGFloat = 16) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let padded = self.padding(padding)
        if #available(macOS 26, *) {
            padded
                .background(GlassSheen(shape: shape))
                .glassEffect(tint.map { Glass.regular.tint($0) } ?? .regular, in: shape)
                .overlay(GlassRim(shape: shape))
                .shadow(color: .black.opacity(0.22), radius: 16, y: 8)
        } else {
            padded
                .background(.regularMaterial, in: shape)
                .background(GlassSheen(shape: shape))
                .overlay(GlassRim(shape: shape))
                .shadow(color: .black.opacity(0.22), radius: 16, y: 8)
        }
    }

    /// Glass capsule for badges and status chips.
    @ViewBuilder
    func glassCapsule(tint: Color? = nil, interactive: Bool = false) -> some View {
        if #available(macOS 26, *) {
            var g = Glass.regular
            if let tint { g = g.tint(tint) }
            if interactive { g = g.interactive() }
            return AnyView(self.glassEffect(g, in: Capsule()))
        } else {
            return AnyView(self.background(.thinMaterial, in: Capsule()).overlay(Capsule().strokeBorder(Theme.stroke)))
        }
    }

    /// Standard glass button.
    @ViewBuilder
    func glassButton(prominent: Bool = false, tint: Color? = nil) -> some View {
        if #available(macOS 26, *) {
            if prominent { self.buttonStyle(.glassProminent).tint(tint ?? Theme.accent) }
            else { self.buttonStyle(.glass).tint(tint) }
        } else {
            if prominent { self.buttonStyle(.borderedProminent).tint(tint ?? Theme.accent) }
            else { self.buttonStyle(.bordered) }
        }
    }

    /// A round glass control (tinted when prominent) that reacts to presses.
    @ViewBuilder
    func glassCircle(tint: Color?, size: CGFloat) -> some View {
        let v = self.frame(width: size, height: size).contentShape(Circle())
        if #available(macOS 26, *) {
            v.glassEffect(tint.map { Glass.regular.tint($0).interactive() } ?? Glass.regular.interactive(), in: Circle())
        } else {
            v.background(tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.thinMaterial), in: Circle())
        }
    }

    /// Groups nearby glass shapes so they blend and morph together.
    @ViewBuilder
    func glassGroup(spacing: CGFloat = 8) -> some View {
        if #available(macOS 26, *) { GlassEffectContainer(spacing: spacing) { self } } else { self }
    }
}

// MARK: - Window background

/// Makes the window translucent: the desktop blurs through behind the glass.
struct WindowBackdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .underWindowBackground
        v.blendingMode = .behindWindow
        v.state = .followsWindowActiveState
        return v
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// Soft drifting color fields behind the glass, brighter while audio is playing.
struct AmbientBackground: View {
    var energy: Double
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20, paused: energy == 0)) { tl in
            let t = tl.date.timeIntervalSinceReferenceDate
            Canvas { ctx, size in
                let blobs: [(Color, Double, Double, Double)] = [
                    (Palette.electric, 0.18, 0.22, 0.00),
                    (Palette.royal, 0.78, 0.30, 2.10),
                    (Palette.navy, 0.55, 0.88, 4.20),
                    (Palette.azure, 0.12, 0.85, 1.30),
                ]
                let base = scheme == .dark ? 0.30 : 0.22
                for (color, x, y, phase) in blobs {
                    let dx = sin(t * 0.07 + phase) * 0.06, dy = cos(t * 0.05 + phase) * 0.06
                    let r = min(size.width, size.height) * (0.55 + 0.08 * energy)
                    let c = CGPoint(x: (x + dx) * size.width, y: (y + dy) * size.height)
                    let rect = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
                    ctx.fill(Path(ellipseIn: rect), with: .radialGradient(
                        Gradient(colors: [color.opacity(base + 0.15 * energy), color.opacity(0)]),
                        center: c, startRadius: 0, endRadius: r))
                }
            }
        }
        .animation(.easeInOut(duration: 0.8), value: energy)
    }
}

// MARK: - Small components

struct Pill: View {
    let text: String
    var color: Color = Theme.text2
    var filled = false
    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 8).padding(.vertical, 3)
            .foregroundStyle(filled ? Palette.navy : color)
            .background(Capsule().fill(filled ? color : color.opacity(0.14)))
    }
}

struct SectionLabel: View {
    let text: String
    var body: some View {
        Text(text.uppercased())
            .font(.system(size: 10.5, weight: .semibold))
            .tracking(0.8)
            .foregroundStyle(Theme.text2)
    }
}

/// Peak meter with smooth decay.
struct LevelMeter: View {
    let level: Float
    var body: some View {
        GeometryReader { g in
            let db = 20 * log10(max(level, 1e-4))
            let frac = CGFloat(max(0, min(1, (db + 54) / 54)))
            ZStack(alignment: .leading) {
                Capsule().fill(Palette.navy.opacity(0.6))
                Capsule()
                    .fill(LinearGradient(colors: [Palette.royal, Theme.accent, frac > 0.92 ? Palette.ice : Palette.sky],
                                         startPoint: .leading, endPoint: .trailing))
                    .frame(width: max(0, g.size.width * frac))
                    .animation(.linear(duration: 0.07), value: frac)
            }
        }
        .frame(height: 4)
    }
}

struct InfoRow: View {
    let label: String
    let value: String
    var valueColor: Color = .primary
    var help: String? = nil
    var body: some View {
        HStack {
            Text(label).foregroundStyle(Theme.text2)
            Spacer()
            Text(value).foregroundStyle(valueColor).monospacedDigit()
        }
        .font(.system(size: 11.5))
        .help(help ?? "")
    }
}

func fmtTime(_ s: Double) -> String {
    guard s.isFinite else { return "0:00" }
    let t = Int(s.rounded(.down))
    return String(format: "%d:%02d", t / 60, t % 60)
}

func fmtMs(_ v: Double, sign: Bool = false) -> String {
    String(format: sign ? "%+.1f ms" : "%.1f ms", v)
}
