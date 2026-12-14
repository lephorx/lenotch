import SwiftUI

/// Orange pill in the open notch's header while the microphone is on: a mic symbol,
/// the icons of the apps recording and the first one's name. Clicking it brings that
/// app to the front.
struct MicAppsBadge: View {
    let apps: [String]
    @State private var isHovered = false

    private var known: [MicApp] { apps.compactMap(MicApp.resolve) }

    var body: some View {
        let known = known
        Button {
            if let app = known.first { NSWorkspace.shared.openApplication(at: app.url, configuration: .init()) }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "mic.fill")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.orange)
                    .symbolEffect(.pulse, options: .repeating)
                if !known.isEmpty {
                    // Overlapping icons, at most three.
                    HStack(spacing: -5) {
                        ForEach(known.prefix(3)) { app in
                            Image(nsImage: app.icon).resizable().interpolation(.high)
                                .frame(width: 15, height: 15)
                        }
                    }
                }
                Text(label(known))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(isHovered ? 1 : 0.85))
                    .frame(maxWidth: 120, alignment: .leading)
                    .fixedSize()
            }
            .padding(.horizontal, 7)
            .frame(height: 20)
            .background(Capsule().fill(.orange.opacity(isHovered ? 0.3 : 0.2)))
            .overlay(Capsule().strokeBorder(.orange.opacity(0.45), lineWidth: 0.5))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Microphone in use by \(label(known))")
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.15), value: isHovered)
    }

    private func label(_ known: [MicApp]) -> String {
        // Apps that aren't installed normally (e.g. command-line tools) show their identifier.
        guard let first = known.first?.name ?? apps.first(where: { !$0.isEmpty }) else { return "Microphone" }
        let others = apps.count - 1
        return others > 0 ? "\(first) +\(others)" : first
    }
}

/// An installed app found by bundle identifier, with its name and a small icon.
struct MicApp: Identifiable {
    let id: String
    let name: String
    let url: URL
    let icon: NSImage

    private static var cache: [String: MicApp?] = [:]

    static func resolve(_ bundleID: String) -> MicApp? {
        guard !bundleID.isEmpty else { return nil }
        if let cached = cache[bundleID] { return cached }
        var app: MicApp?
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            let name = FileManager.default.displayName(atPath: url.path)
            app = MicApp(id: bundleID,
                         name: name.hasSuffix(".app") ? String(name.dropLast(4)) : name,
                         url: url,
                         icon: ImageDownsampling.icon(forFile: url.path, points: 15))
        }
        cache[bundleID] = app
        return app
    }
}
