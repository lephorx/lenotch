import AppKit
import SwiftUI

/// Which build this is: the stable release or Lenotch Nightly (built from `dev`).
/// Nightly is a separate app (its own bundle ID, settings, permissions and update
/// feed) and looks night-themed: moon and stars, indigo and violet accents.
enum Channel {
    static let isNightly = Bundle.main.infoDictionary?["LenotchChannel"] as? String == "nightly"

    static let stableBundleID = "com.lephorx.Lenotch"
    static let nightlyBundleID = "com.lephorx.Lenotch.nightly"

    static var appName: String { isNightly ? "Lenotch Nightly" : "Lenotch" }

    /// Where Nightly is downloaded (and where Nightly users find the stable app again).
    static let nightlyPage = URL(string: "https://github.com/lephorx/lenotch/releases/tag/nightly")!
    static let stablePage = URL(string: "https://github.com/lephorx/lenotch/releases/latest")!

    /// Nightly's colours: deep indigo into violet, with a pale lavender for text and glows.
    static let indigo = Color(red: 0.35, green: 0.33, blue: 0.95)
    static let violet = Color(red: 0.66, green: 0.42, blue: 1.0)
    static let lavender = Color(red: 0.80, green: 0.76, blue: 1.0)

    /// Accent for buttons, badges and selections: the system accent in the stable app.
    static var accent: Color { isNightly ? violet : .accentColor }

    /// Gradient for the logo and the "Nightly" badge.
    static let nightGradient = LinearGradient(colors: [lavender, violet, indigo],
                                              startPoint: .topLeading, endPoint: .bottomTrailing)

    /// Only one Lenotch can own the notch: launching one channel quits the other.
    static func quitOtherChannel() {
        let other = isNightly ? stableBundleID : nightlyBundleID
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: other) {
            app.terminate()
        }
    }
}

/// Small "Nightly" capsule shown next to the app's name.
struct NightlyBadge: View {
    var size: CGFloat = 11

    var body: some View {
        HStack(spacing: size * 0.3) {
            Image(systemName: "moon.stars.fill")
            Text("Nightly")
        }
        .font(.system(size: size, weight: .semibold, design: .rounded))
        .foregroundStyle(.white)
        .padding(.horizontal, size * 0.7)
        .padding(.vertical, size * 0.25)
        .background(Capsule().fill(Channel.nightGradient))
    }
}
