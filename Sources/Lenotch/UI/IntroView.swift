import SwiftUI

/// First-launch intro inside the notch: the logo drops down from behind the
/// hardware notch, the name slides in, a shine sweeps across, then it all
/// shrinks away and `onFinish` closes the notch.
struct IntroView: View {
    let notchHeight: CGFloat
    let onFinish: () -> Void

    @State private var logoDropped = false
    @State private var glowing = false
    @State private var showTitle = false
    @State private var shine = false
    @State private var leaving = false
    @State private var starsOut = false
    @State private var twinkle = false
    @State private var moonUp = false

    private static let logoHeight: CGFloat = 54

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: notchHeight)
            HStack(spacing: 14) {
                logo
                VStack(alignment: .leading, spacing: 4) {
                    Text("Lenotch")
                        .font(.system(size: 30, weight: .bold, design: .rounded))
                        .foregroundStyle(Channel.isNightly
                                         ? AnyShapeStyle(LinearGradient(colors: [.white, Channel.lavender],
                                                                        startPoint: .top, endPoint: .bottom))
                                         : AnyShapeStyle(.white))
                    if Channel.isNightly {
                        NightlyBadge(size: 11)
                            .scaleEffect(showTitle ? 1 : 0.6, anchor: .leading)
                    }
                }
                .opacity(showTitle ? 1 : 0)
                .blur(radius: showTitle ? 0 : 8)
                .offset(x: showTitle ? 0 : -14)
            }
            .scaleEffect(leaving ? 0.7 : 1)
            .opacity(leaving ? 0 : 1)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background { if Channel.isNightly { nightSky } }
        .task { await play() }
    }

    /// Nightly: stars fade in and twinkle, and a crescent moon rises in the corner.
    private var nightSky: some View {
        GeometryReader { proxy in
            ZStack {
                RadialGradient(colors: [Channel.indigo.opacity(0.35), .clear],
                               center: UnitPoint(x: 0.5, y: 0.65), startRadius: 0,
                               endRadius: proxy.size.width * 0.55)
                    .opacity(starsOut && !leaving ? 1 : 0)
                ForEach(Self.stars.indices, id: \.self) { i in
                    let star = Self.stars[i]
                    Circle()
                        .fill(i % 3 == 0 ? Channel.lavender : .white)
                        .frame(width: star.size, height: star.size)
                        .shadow(color: .white.opacity(0.8), radius: star.size)
                        .position(x: star.x * proxy.size.width,
                                  y: notchHeight * 0.6 + star.y * (proxy.size.height - notchHeight * 0.6))
                        .opacity(starsOut && !leaving ? (twinkle == (i % 2 == 0) ? 1 : 0.25) : 0)
                        .animation(.easeInOut(duration: 0.7 + Double(i % 4) * 0.25)
                                    .repeatForever(autoreverses: true)
                                    .delay(Double(i % 5) * 0.12), value: twinkle)
                }
                Image(systemName: "moon.fill")
                    .font(.system(size: 22, weight: .regular))
                    .foregroundStyle(LinearGradient(colors: [.white, Channel.lavender],
                                                    startPoint: .topLeading, endPoint: .bottomTrailing))
                    .rotationEffect(.degrees(-25))
                    .shadow(color: Channel.lavender.opacity(0.9), radius: 10)
                    .position(x: proxy.size.width * 0.88,
                              y: moonUp ? notchHeight + 22 : proxy.size.height + 30)
                    .opacity(leaving ? 0 : 1)
            }
        }
        .allowsHitTesting(false)
    }

    private struct Star { let x, y, size: CGFloat }

    /// Fixed positions (unit coordinates) so the sky looks the same each time.
    private static let stars: [Star] = [
        (0.06, 0.20, 2.0), (0.14, 0.72, 1.5), (0.22, 0.35, 2.5), (0.30, 0.88, 1.5),
        (0.38, 0.12, 1.5), (0.47, 0.80, 2.0), (0.57, 0.22, 1.5), (0.66, 0.90, 2.0),
        (0.72, 0.40, 1.5), (0.80, 0.70, 2.5), (0.94, 0.55, 1.5), (0.10, 0.48, 1.5),
        (0.62, 0.60, 1.5), (0.27, 0.60, 2.0),
    ].map { Star(x: $0.0, y: $0.1, size: $0.2) }

    @ViewBuilder
    private var logo: some View {
        let size = CGSize(width: Self.logoHeight * LogoShape.aspectRatio, height: Self.logoHeight)
        Group {
            if let image = AppLogo.image {
                AppLogo(height: Self.logoHeight, glass: false)
                    .overlay {
                        // Shine band sweeping across, limited to the logo's shape.
                        GeometryReader { proxy in
                            LinearGradient(colors: [.clear, (Channel.isNightly ? Channel.lavender : .white).opacity(0.75), .clear],
                                           startPoint: .leading, endPoint: .trailing)
                                .frame(width: proxy.size.width * 0.5)
                                .rotationEffect(.degrees(20))
                                .offset(x: shine ? proxy.size.width * 1.2 : -proxy.size.width * 0.7)
                        }
                        .mask(Image(nsImage: image).resizable())
                        .blendMode(.plusLighter)
                    }
            } else {
                LogoShape().fill(.white)
            }
        }
        .frame(width: size.width, height: size.height)
        .shadow(color: (Channel.isNightly ? Channel.violet : .white).opacity(glowing ? 0.7 : 0),
                radius: glowing ? 16 : 4)
        // Starts hidden above, behind the hardware notch, tilted.
        .offset(y: logoDropped ? 0 : -(notchHeight + Self.logoHeight + 20))
        .rotationEffect(.degrees(logoDropped ? 0 : -14))
    }

    private func play() async {
        // The view can disappear mid-replay; canceled sleeps must not advance
        // its animation or close a newer intro.
        if Channel.isNightly {
            withAnimation(.easeOut(duration: 0.8)) { starsOut = true }
            withAnimation(.spring(response: 1.1, dampingFraction: 0.8)) { moonUp = true }
            twinkle = true
        }
        guard (try? await Task.sleep(for: .milliseconds(380))) != nil else { return }
        withAnimation(.spring(response: 0.55, dampingFraction: 0.55)) { logoDropped = true }
        guard (try? await Task.sleep(for: .milliseconds(320))) != nil else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        withAnimation(.easeOut(duration: 0.6)) { glowing = true }
        guard (try? await Task.sleep(for: .milliseconds(200))) != nil else { return }
        withAnimation(.spring(response: 0.5, dampingFraction: 0.8)) { showTitle = true }
        withAnimation(.easeInOut(duration: 0.9).delay(0.25)) { shine = true }
        guard (try? await Task.sleep(for: .milliseconds(1600))) != nil else { return }
        withAnimation(.easeIn(duration: 0.3)) {
            leaving = true
            glowing = false
        }
        guard (try? await Task.sleep(for: .milliseconds(260))) != nil else { return }
        onFinish()
    }
}
