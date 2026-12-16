import AppKit
import CoreAudio
import CoreMediaIO

/// Which apps are using the microphone, and whether a camera is on, like macOS's
/// orange and green dots. Reading this doesn't need any permission.
struct PrivacyActivity: Equatable {
    /// Bundle identifiers of apps recording from a microphone (may be empty when
    /// the mic is on but the app can't be told, e.g. on macOS 14.0/14.1).
    var micApps: [String] = []
    var isMicOn = false
    var isCameraOn = false

    var isEmpty: Bool { !isMicOn && !isCameraOn }
}

final class PrivacyMonitor {
    var onChange: ((PrivacyActivity) -> Void)?
    var isEnabled = false {
        didSet {
            guard isEnabled != oldValue else { return }
            if isEnabled { start() } else { stop() }
        }
    }

    private var timer: Timer?
    private var current = PrivacyActivity()

    /// Polled once a second; there's no single notification for "any app started recording".
    private func start() {
        tick()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
        if !current.isEmpty {
            current = PrivacyActivity()
            onChange?(current)
        }
    }

    private func tick() {
        var activity = PrivacyActivity()
        if #available(macOS 14.2, *) {
            activity.micApps = Self.appsRecording()
            activity.isMicOn = !activity.micApps.isEmpty
        } else {
            activity.isMicOn = Self.isDefaultInputRunning()
        }
        activity.isCameraOn = Self.isCameraRunning()
        guard activity != current else { return }
        current = activity
        onChange?(activity)
    }

    // MARK: - Microphone

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private static func uint32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = address(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    @available(macOS 14.2, *)
    private static func appsRecording() -> [String] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var processes = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &processes) == noErr else { return [] }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        var apps: [String] = []
        for process in processes where uint32(process, kAudioProcessPropertyIsRunningInput) == 1 {
            // Lenotch's own audio tap (the visualizer) doesn't count.
            let pid = uint32(process, kAudioProcessPropertyPID).map { pid_t($0) }
            if pid == ownPID { continue }
            var bundleAddress = Self.address(kAudioProcessPropertyBundleID)
            var bundleID: Unmanaged<CFString>?
            var bundleSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            var id = AudioObjectGetPropertyData(process, &bundleAddress, 0, nil, &bundleSize, &bundleID) == noErr
                ? bundleID?.takeRetainedValue() as String? : nil
            let path = pid.flatMap(executablePath)
            // Processes without a bundle ID: take the app around the executable, if any.
            if id?.isEmpty ?? true, let path { id = enclosingAppID(path) }
            // Apple's background services (e.g. CoreSpeech listening for "Hey Siri" whenever
            // a sound plays, historicalaudiod) don't get macOS's orange dot either; Apple
            // apps like FaceTime do.
            if let id, !id.isEmpty {
                if id.hasPrefix("com.apple."),
                   NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) == nil { continue }
            } else if path.map(isSystemPath) ?? true {
                continue
            }
            // Command-line tools without a bundle are listed by their executable's path.
            let app = id.flatMap { $0.isEmpty ? nil : appBundleID($0) } ?? path ?? ""
            if !apps.contains(app) { apps.append(app) }
        }
        return apps
    }

    private static func executablePath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    private static func isSystemPath(_ path: String) -> Bool {
        ["/System/", "/usr/", "/bin/", "/sbin/", "/Library/Apple/"].contains { path.hasPrefix($0) }
    }

    /// The bundle ID of the outermost `.app` containing `path` (e.g. a helper inside an app).
    private static func enclosingAppID(_ path: String) -> String? {
        guard let range = path.range(of: ".app/") else { return nil }
        return Bundle(path: String(path[..<range.lowerBound]) + ".app")?.bundleIdentifier
    }

    private static var appIDs: [String: String] = [:]

    /// The app a process belongs to: helpers (e.g. `com.google.Chrome.helper`) map to
    /// their parent app, so each app is listed once. Unknown IDs stay as they are.
    private static func appBundleID(_ id: String) -> String {
        if let known = appIDs[id] { return known }
        var parts = id.split(separator: ".")
        var result = id
        while parts.count >= 2 {
            let candidate = parts.joined(separator: ".")
            if NSWorkspace.shared.urlForApplication(withBundleIdentifier: candidate) != nil {
                result = candidate
                break
            }
            parts.removeLast()
        }
        appIDs[id] = result
        return result
    }

    private static func isDefaultInputRunning() -> Bool {
        var address = address(kAudioHardwarePropertyDefaultInputDevice)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr
        else { return false }
        return uint32(device, kAudioDevicePropertyDeviceIsRunningSomewhere) == 1
    }

    // MARK: - Camera

    private static func cmioAddress(_ selector: CMIOObjectPropertySelector) -> CMIOObjectPropertyAddress {
        CMIOObjectPropertyAddress(mSelector: selector,
                                  mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                                  mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
    }

    private static func isCameraRunning() -> Bool {
        let system = CMIOObjectID(kCMIOObjectSystemObject)
        var address = cmioAddress(CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices))
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return false }
        var devices = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(system, &address, 0, nil, size, &used, &devices) == noErr else { return false }
        return devices.contains { device in
            var running = cmioAddress(CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere))
            var value: UInt32 = 0
            var valueUsed: UInt32 = 0
            return CMIOObjectGetPropertyData(device, &running, 0, nil, UInt32(MemoryLayout<UInt32>.size),
                                             &valueUsed, &value) == noErr && value != 0
        }
    }
}
