import SwiftUI

/// Outline of the Lenotch "L" logo (Resources/logo-white.png), in unit coordinates.
struct LogoShape: Shape {
    static let aspectRatio: CGFloat = 223.0 / 256.0

    private static let points: [CGPoint] = [
        CGPoint(x: 0, y: 0.2367),
        CGPoint(x: 0.3433, y: 0),
        CGPoint(x: 0.3433, y: 0.7432),
        CGPoint(x: 1, y: 0.7432),
        CGPoint(x: 0.6866, y: 1),
        CGPoint(x: 0.054, y: 1),
        CGPoint(x: 0, y: 0.9557),
    ]

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.addLines(Self.points.map { CGPoint(x: rect.minX + $0.x * rect.width, y: rect.minY + $0.y * rect.height) })
        path.closeSubpath()
        return path
    }
}

/// The app logo. In glass mode the logo itself is clear Liquid Glass in the
/// logo's outline, like the playback icons; otherwise the white logo, tinted
/// with `color` (the song's colour) when given.
struct AppLogo: View {
    let height: CGFloat
    let glass: Bool
    /// White mixed into the glass, for the selected state.
    var highlight: Double = 0
    /// Recolours the image logo (black mode), keeping its facet shading.
    var color: Color? = nil

    static let image: NSImage? = {
        let url = Bundle.main.url(forResource: "logo-white", withExtension: "png")
            ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("Resources/logo-white.png")
        return NSImage(contentsOf: url)
    }()

    var body: some View {
        let size = CGSize(width: height * LogoShape.aspectRatio, height: height)
        Group {
            if glass {
                GlassIcon(shape: LogoShape(), size: size, highlight: highlight,
                          tint: Channel.isNightly ? Channel.violet.opacity(0.35 + highlight) : nil)
            } else if let image = Self.image {
                // The white logo's grey facets keep their shading when multiplied by a colour.
                if color == nil && Channel.isNightly {
                    Image(nsImage: image).resizable()
                        .overlay { Rectangle().fill(Channel.nightGradient).blendMode(.multiply) }
                        .mask(Image(nsImage: image).resizable())
                } else {
                    Image(nsImage: image).resizable()
                        .colorMultiply(color ?? .white)
                }
            } else {
                Image(systemName: "music.note").resizable().aspectRatio(contentMode: .fit)
            }
        }
        .frame(width: size.width, height: size.height)
    }
}

extension LogoShape {
    /// The logo as a template image for the menu bar (tinted by macOS).
    /// Nightly adds a small four-point star at the top right.
    static func menuBarImage(height: CGFloat = 15, nightly: Bool = false) -> NSImage {
        let logoWidth = (height * aspectRatio).rounded(.up)
        let size = NSSize(width: logoWidth + (nightly ? 5 : 0), height: height)
        let image = NSImage(size: size, flipped: true) { _ in
            NSColor.black.setFill()
            let logo = CGRect(x: 0, y: 0, width: height * aspectRatio, height: height)
            NSBezierPath(cgPath: LogoShape().path(in: logo).cgPath).fill()
            if nightly {
                // Sparkle: a star with concave sides, centred above the L's foot.
                let c = CGPoint(x: size.width - 3, y: 3), r: CGFloat = 3, k: CGFloat = 0.9
                let star = NSBezierPath()
                star.move(to: CGPoint(x: c.x, y: c.y - r))
                star.curve(to: CGPoint(x: c.x + r, y: c.y), controlPoint1: CGPoint(x: c.x + r * (1 - k), y: c.y - r * (1 - k)), controlPoint2: CGPoint(x: c.x + r * (1 - k), y: c.y - r * (1 - k)))
                star.curve(to: CGPoint(x: c.x, y: c.y + r), controlPoint1: CGPoint(x: c.x + r * (1 - k), y: c.y + r * (1 - k)), controlPoint2: CGPoint(x: c.x + r * (1 - k), y: c.y + r * (1 - k)))
                star.curve(to: CGPoint(x: c.x - r, y: c.y), controlPoint1: CGPoint(x: c.x - r * (1 - k), y: c.y + r * (1 - k)), controlPoint2: CGPoint(x: c.x - r * (1 - k), y: c.y + r * (1 - k)))
                star.curve(to: CGPoint(x: c.x, y: c.y - r), controlPoint1: CGPoint(x: c.x - r * (1 - k), y: c.y - r * (1 - k)), controlPoint2: CGPoint(x: c.x - r * (1 - k), y: c.y - r * (1 - k)))
                star.fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}
