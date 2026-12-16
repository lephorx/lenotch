import SwiftUI

/// Pulsing orange mic in the open notch's header while the microphone is on.
/// Clicking it opens the list of apps recording (`MicAppsList`).
struct MicAppsButton: View {
    let model: NotchViewModel
    @State private var isHovered = false

    var body: some View {
        Button {
            model.isMicListVisible.toggle()
        } label: {
            Image(systemName: "mic.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.orange)
                .symbolEffect(.pulse, options: .repeating, isActive: !model.isMicListVisible)
                .frame(width: 20, height: 20)
                .background(Circle().fill(.orange.opacity(model.isMicListVisible ? 0.3 : isHovered ? 0.22 : 0.14)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Apps using the microphone")
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.15), value: isHovered)
    }
}

/// Every app recording from the microphone; clicking one brings it to the front.
struct MicAppsList: View {
    let model: NotchViewModel

    private var glass: Bool { model.settings.appearance == .glass }

    var body: some View {
        let apps = model.privacy.micApps
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        VStack(alignment: .leading, spacing: 2) {
            Text("Using the microphone")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.5))
                .padding(.horizontal, 8)
                .padding(.bottom, 2)
            if apps.isEmpty {
                // macOS 14.0/14.1 only say that the mic is on, not who uses it.
                Text("An app")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.8))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
            } else {
                ScrollView(.vertical) {
                    VStack(spacing: 2) {
                        ForEach(apps, id: \.self) { MicAppRow(bundleID: $0) }
                    }
                }
                .scrollIndicators(.never)
                .frame(maxHeight: 112)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(8)
        .frame(width: 220, alignment: .leading)
        .background {
            if glass {
                Color.clear.notchGlass(true, in: shape, style: .frosted).allowsHitTesting(false)
            } else {
                shape.fill(Color(white: 0.1))
            }
        }
        .overlay(shape.strokeBorder(.white.opacity(0.1), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.5), radius: 10, y: 4)
    }
}

private struct MicAppRow: View {
    let bundleID: String
    @State private var isHovered = false

    var body: some View {
        let app = MicApp.resolve(bundleID)
        Button {
            if let url = app?.url { NSWorkspace.shared.openApplication(at: url, configuration: .init()) }
        } label: {
            HStack(spacing: 8) {
                Group {
                    if let app {
                        Image(nsImage: app.icon).resizable().interpolation(.high)
                    } else {
                        Image(systemName: "app.dashed")
                            .font(.system(size: 15))
                            .foregroundStyle(.white.opacity(0.5))
                    }
                }
                .frame(width: 22, height: 22)
                // Apps that can't be found show their identifier.
                Text(app?.name ?? bundleID)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                Circle().fill(.orange).frame(width: 6, height: 6)
            }
            .padding(.horizontal, 8)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(.white.opacity(isHovered && app?.url != nil ? 0.1 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(app?.url == nil)
        .onHover { isHovered = $0 }
    }
}

/// An installed app found by bundle identifier (or a command-line tool by its path),
/// with its name and a small icon. Only apps have a `url` to open.
struct MicApp: Identifiable {
    let id: String
    let name: String
    let url: URL?
    let icon: NSImage

    private static var cache: [String: MicApp?] = [:]

    static func resolve(_ bundleID: String) -> MicApp? {
        guard !bundleID.isEmpty else { return nil }
        if let cached = cache[bundleID] { return cached }
        var app: MicApp?
        if bundleID.hasPrefix("/") {
            app = MicApp(id: bundleID,
                         name: (bundleID as NSString).lastPathComponent,
                         url: nil,
                         icon: ImageDownsampling.icon(forFile: bundleID, points: 22))
        } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            let name = FileManager.default.displayName(atPath: url.path)
            app = MicApp(id: bundleID,
                         name: name.hasSuffix(".app") ? String(name.dropLast(4)) : name,
                         url: url,
                         icon: ImageDownsampling.icon(forFile: url.path, points: 22))
        }
        cache[bundleID] = app
        return app
    }
}
