// Renders the Lenotch app icon (1024×1024) from the white logo.
// Run: ./scripts/make_icon.sh
import AppKit
import SwiftUI

/// macOS icon grid: an 824-pt rounded square centred on a 1024 canvas.
struct IconView: View {
    let logo: NSImage
    /// Lenotch Nightly: a night sky with stars and a crescent moon, violet logo glow.
    var nightly = false

    var body: some View {
        let tile = RoundedRectangle(cornerRadius: 185, style: .continuous)
        ZStack {
            tile.fill(LinearGradient(colors: nightly
                                        ? [Color(red: 0.16, green: 0.10, blue: 0.38), Color(red: 0.03, green: 0.02, blue: 0.10)]
                                        : [Color(red: 0.11, green: 0.13, blue: 0.19), Color(red: 0.02, green: 0.03, blue: 0.05)],
                                     startPoint: .top, endPoint: .bottom))
            // Soft light behind the logo.
            tile.fill(RadialGradient(colors: [(nightly ? Color(red: 0.62, green: 0.45, blue: 1) : .white).opacity(nightly ? 0.28 : 0.14), .clear],
                                     center: UnitPoint(x: 0.54, y: 0.58), startRadius: 0, endRadius: 430))
            if nightly {
                ForEach(Self.stars.indices, id: \.self) { i in
                    let star = Self.stars[i]
                    Circle().fill(.white.opacity(star.2 > 9 ? 0.95 : 0.7))
                        .frame(width: star.2, height: star.2)
                        .shadow(color: .white.opacity(0.9), radius: star.2 * 0.8)
                        .position(x: star.0 * 824, y: star.1 * 824)
                }
                // Crescent moon, top right.
                Circle().fill(LinearGradient(colors: [.white, Color(red: 0.82, green: 0.78, blue: 1)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 150, height: 150)
                    .mask {
                        ZStack {
                            Rectangle()
                            Circle().frame(width: 130, height: 130).offset(x: 46, y: -34).blendMode(.destinationOut)
                        }
                        .compositingGroup()
                    }
                    .shadow(color: Color(red: 0.8, green: 0.75, blue: 1).opacity(0.9), radius: 30)
                    .position(x: 650, y: 210)
            }
            // The notch, flush with the top edge.
            NotchOutline()
                .fill(.black)
                .frame(width: 400, height: 96)
                .frame(maxHeight: .infinity, alignment: .top)
            Image(nsImage: logo)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(height: 400)
                .colorMultiply(nightly ? Color(red: 0.88, green: 0.84, blue: 1) : .white)
                .shadow(color: (nightly ? Color(red: 0.62, green: 0.42, blue: 1) : .white).opacity(nightly ? 0.7 : 0.35), radius: 36)
                // An L's weight sits bottom-left, so nudge it up and right to look centred.
                .offset(x: 36, y: 14)
        }
        .frame(width: 824, height: 824)
        .clipShape(tile)
        .shadow(color: .black.opacity(0.35), radius: 18, y: 10)
        .frame(width: 1024, height: 1024)
    }
}

extension IconView {
    /// (x, y, size) of the stars, in tile units; kept clear of the notch, logo and moon.
    static let stars: [(CGFloat, CGFloat, CGFloat)] = [
        (0.12, 0.20, 10), (0.20, 0.36, 6), (0.09, 0.55, 7), (0.16, 0.80, 9), (0.32, 0.90, 6),
        (0.62, 0.88, 7), (0.86, 0.78, 10), (0.92, 0.52, 6), (0.58, 0.14, 6), (0.34, 0.20, 5),
        (0.93, 0.33, 7),
    ]
}

/// Notch with flared top corners and rounded bottom corners.
struct NotchOutline: Shape {
    func path(in rect: CGRect) -> Path {
        let ear: CGFloat = 26, corner: CGFloat = 44, k: CGFloat = 0.5523
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addCurve(to: CGPoint(x: rect.minX + ear, y: rect.minY + ear),
                   control1: CGPoint(x: rect.minX + ear * k, y: rect.minY),
                   control2: CGPoint(x: rect.minX + ear, y: rect.minY + ear * (1 - k)))
        p.addLine(to: CGPoint(x: rect.minX + ear, y: rect.maxY - corner))
        p.addCurve(to: CGPoint(x: rect.minX + ear + corner, y: rect.maxY),
                   control1: CGPoint(x: rect.minX + ear, y: rect.maxY - corner * (1 - k)),
                   control2: CGPoint(x: rect.minX + ear + corner * (1 - k), y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.maxX - ear - corner, y: rect.maxY))
        p.addCurve(to: CGPoint(x: rect.maxX - ear, y: rect.maxY - corner),
                   control1: CGPoint(x: rect.maxX - ear - corner * (1 - k), y: rect.maxY),
                   control2: CGPoint(x: rect.maxX - ear, y: rect.maxY - corner * (1 - k)))
        p.addLine(to: CGPoint(x: rect.maxX - ear, y: rect.minY + ear))
        p.addCurve(to: CGPoint(x: rect.maxX, y: rect.minY),
                   control1: CGPoint(x: rect.maxX - ear, y: rect.minY + ear * (1 - k)),
                   control2: CGPoint(x: rect.maxX - ear * k, y: rect.minY))
        p.closeSubpath()
        return p
    }
}

@main
struct MakeIcon {
    @MainActor static func main() {
        let args = CommandLine.arguments
        guard args.count >= 3, let logo = NSImage(contentsOfFile: args[1]) else {
            print("usage: make_icon <logo.png> <out.png> [--nightly]")
            exit(1)
        }
        let renderer = ImageRenderer(content: IconView(logo: logo, nightly: args.contains("--nightly")))
        renderer.scale = 1
        guard let cgImage = renderer.cgImage,
              let png = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]) else { exit(1) }
        try! png.write(to: URL(fileURLWithPath: args[2]))
    }
}
