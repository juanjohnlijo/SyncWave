// Renders the DMG window background (640×400 pt, 1× and 2×) into Resources/DMG/.
//   swift scripts/make-dmg-background.swift
// Icon positions used by make-dmg.sh: SyncWave.app at (160, 200), Applications at (480, 200).
import SwiftUI
import AppKit

func c(_ hex: UInt32) -> Color { Color(red: Double(hex >> 16 & 255) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255) }
let navy = c(0x03195B), royal = c(0x0B2CB1), electric = c(0x1951FC), azure = c(0x3781FC), sky = c(0x77C1FC), ice = c(0xCBE9FD)

struct Background: View {
    var body: some View {
        ZStack {
            LinearGradient(colors: [navy, .black], startPoint: .top, endPoint: .bottom)
            RadialGradient(colors: [electric.opacity(0.35), .clear], center: UnitPoint(x: 0.5, y: 0.5), startRadius: 0, endRadius: 330)
            // soft glow behind the two icons
            ForEach([160.0, 480.0], id: \.self) { x in
                Circle().fill(azure.opacity(0.16)).frame(width: 170, height: 170).blur(radius: 30).position(x: x, y: 200)
            }
            // Finder draws icon names in dark text it won't let us restyle: give them a light pill.
            ForEach([(160.0, 92.0), (480.0, 112.0)], id: \.0) { x, w in
                Capsule().fill(ice.opacity(0.88)).frame(width: w, height: 21)
                    .shadow(color: electric.opacity(0.4), radius: 8)
                    .position(x: x, y: 278)
            }
            VStack(spacing: 3) {
                Text("SyncWave").font(.system(size: 26, weight: .semibold)).foregroundStyle(.white)
                Text("One Sound. Every Speaker.").font(.system(size: 13, weight: .medium))
                    .foregroundStyle(LinearGradient(colors: [sky, azure], startPoint: .leading, endPoint: .trailing))
            }
            .position(x: 320, y: 56)
            // arrow from the app to Applications
            Path { p in p.move(to: CGPoint(x: 250, y: 200)); p.addLine(to: CGPoint(x: 382, y: 200)) }
                .stroke(LinearGradient(colors: [sky.opacity(0.2), sky], startPoint: .leading, endPoint: .trailing),
                        style: StrokeStyle(lineWidth: 3, lineCap: .round, dash: [2, 9]))
            Path { p in p.move(to: CGPoint(x: 376, y: 190)); p.addLine(to: CGPoint(x: 390, y: 200)); p.addLine(to: CGPoint(x: 376, y: 210)) }
                .stroke(sky, style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
            VStack(spacing: 6) {
                Text("Drag SyncWave onto the Applications folder")
                    .font(.system(size: 13.5, weight: .semibold)).foregroundStyle(ice)
                Text("Then open SyncWave from Applications. No other installation is needed.")
                    .font(.system(size: 11)).foregroundStyle(ice.opacity(0.7))
                Text("Blocked on first open? System Settings › Privacy & Security › Open Anyway")
                    .font(.system(size: 10)).foregroundStyle(sky.opacity(0.8))
                    .multilineTextAlignment(.center).frame(width: 520)
            }
            .position(x: 320, y: 340)
            Text("Built by Juan").font(.system(size: 9.5, weight: .medium)).foregroundStyle(sky.opacity(0.55))
                .position(x: 320, y: 384)
        }
        .frame(width: 640, height: 400)
    }
}

@MainActor func render() {
let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Resources/DMG")
for scale in [1.0, 2.0] {
    let r = ImageRenderer(content: Background())
    r.scale = scale
    guard let cg = r.cgImage else { fatalError("render failed") }
    let rep = NSBitmapImageRep(cgImage: cg)
    rep.size = NSSize(width: 640, height: 400) // 72 dpi at 1×, 144 at 2×
    let name = scale == 1 ? "background.png" : "background@2x.png"
    try! rep.representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent(name))
    print("wrote \(name) \(cg.width)×\(cg.height)")
}
}
MainActor.assumeIsolated { render() }
