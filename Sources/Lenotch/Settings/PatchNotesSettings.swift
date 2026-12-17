import SwiftUI

/// Every version's notes, newest first, from the release-notes files bundled with the app
/// (so they show offline and match what's installed).
struct PatchNotesSettings: View {
    struct Release: Identifiable {
        let version: String
        let items: [String]
        var id: String { version }
    }

    private static let releases: [Release] = {
        guard let folder = Bundle.main.resourceURL?.appendingPathComponent("release-notes"),
              let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        else { return [] }
        return files
            .filter { $0.pathExtension == "md" && $0.lastPathComponent.hasPrefix("v") }
            .compactMap { file -> Release? in
                guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
                let items = text.components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { $0.hasPrefix("- ") || $0.hasPrefix("* ") }
                    .map { String($0.dropFirst(2)) }
                guard !items.isEmpty else { return nil }
                return Release(version: String(file.deletingPathExtension().lastPathComponent.dropFirst()), items: items)
            }
            .sorted { $0.version.compare($1.version, options: .numeric) == .orderedDescending }
    }()

    private var installed: String? { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String }

    var body: some View {
        Form {
            if Self.releases.isEmpty {
                Text("No patch notes in this build.").foregroundStyle(.secondary)
            }
            ForEach(Self.releases) { release in
                Section {
                    ForEach(Array(release.items.enumerated()), id: \.offset) { _, item in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Image(systemName: "sparkle")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Color.accentColor)
                            Text((try? AttributedString(markdown: item)) ?? AttributedString(item))
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                    }
                } header: {
                    HStack {
                        Text("Lenotch \(release.version)")
                        if release.version == installed {
                            Text("Installed")
                                .font(.system(size: 10, weight: .semibold))
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Capsule().fill(Color.accentColor.opacity(0.2)))
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}
