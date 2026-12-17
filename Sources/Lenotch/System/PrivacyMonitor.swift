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

    private var current = PrivacyActivity()
    /// Core Audio and CoreMediaIO report changes through property listeners, so nothing is
    /// polled: a change to any watched object schedules one re-read on the main thread.
    private var audioListeners: [(AudioObjectID, AudioObjectPropertyAddress)] = []
    private var cameraListeners: [(CMIOObjectID, CMIOObjectPropertyAddress)] = []
    private var isTickScheduled = false
    /// A slow re-read in case a listener is missed (e.g. a device added while asleep).
    private var safetyTimer: Timer?
    private lazy var audioBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.changed() }
    private lazy var cameraBlock: CMIOObjectPropertyListenerBlock = { [weak self] _, _ in self?.changed() }

    private func start() {
        rewatch()
        tick()
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in self?.changed() }
        timer.tolerance = 10
        RunLoop.main.add(timer, forMode: .common)
        safetyTimer = timer
    }

    private func stop() {
        safetyTimer?.invalidate()
        safetyTimer = nil
        unwatch()
        if !current.isEmpty {
            current = PrivacyActivity()
            onChange?(current)
        }
    }

    private func changed() {
        DispatchQueue.main.async { [weak self] in
            guard let self, isEnabled, !isTickScheduled else { return }
            isTickScheduled = true
            // Coalesces bursts (several processes starting at once) into one read.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self else { return }
                isTickScheduled = false
                guard isEnabled else { return }
                rewatch()
                tick()
            }
        }
    }

    /// Listens to the process list (or default input) and every audio process and camera, so
    /// newly started processes and devices are watched too.
    private func rewatch() {
        unwatch()
        let system = AudioObjectID(kAudioObjectSystemObject)
        if #available(macOS 14.2, *) {
            watchAudio(system, kAudioHardwarePropertyProcessObjectList)
            for process in Self.audioObjects(system, kAudioHardwarePropertyProcessObjectList) {
                watchAudio(process, kAudioProcessPropertyIsRunningInput)
            }
        } else {
            watchAudio(system, kAudioHardwarePropertyDefaultInputDevice)
            if let device = Self.defaultInputDevice() { watchAudio(device, kAudioDevicePropertyDeviceIsRunningSomewhere) }
        }
        let cameras = CMIOObjectID(kCMIOObjectSystemObject)
        watchCamera(cameras, CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices))
        for device in Self.cameraDevices() {
            watchCamera(device, CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere))
        }
    }

    private func watchAudio(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) {
        var address = Self.address(selector)
        if AudioObjectAddPropertyListenerBlock(object, &address, nil, audioBlock) == noErr {
            audioListeners.append((object, address))
        }
    }

    private func watchCamera(_ object: CMIOObjectID, _ selector: CMIOObjectPropertySelector) {
        var address = Self.cmioAddress(selector)
        if CMIOObjectAddPropertyListenerBlock(object, &address, nil, cameraBlock) == noErr {
            cameraListeners.append((object, address))
        }
    }

    private func unwatch() {
        for (object, address) in audioListeners {
            var address = address
            AudioObjectRemovePropertyListenerBlock(object, &address, nil, audioBlock)
        }
        for (object, address) in cameraListeners {
            var address = address
            CMIOObjectRemovePropertyListenerBlock(object, &address, nil, cameraBlock)
        }
        audioListeners = []
        cameraListeners = []
    }

    private static func audioObjects(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> [AudioObjectID] {
        var address = address(selector)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &objects) == noErr else { return [] }
        return objects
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
        let processes = audioObjects(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList)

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

    private static func defaultInputDevice() -> AudioObjectID? {
        var address = address(kAudioHardwarePropertyDefaultInputDevice)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown else { return nil }
        return device
    }

    private static func isDefaultInputRunning() -> Bool {
        defaultInputDevice().map { uint32($0, kAudioDevicePropertyDeviceIsRunningSomewhere) == 1 } ?? false
    }

    // MARK: - Camera

    private static func cmioAddress(_ selector: CMIOObjectPropertySelector) -> CMIOObjectPropertyAddress {
        CMIOObjectPropertyAddress(mSelector: selector,
                                  mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                                  mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
    }

    private static func cameraDevices() -> [CMIOObjectID] {
        let system = CMIOObjectID(kCMIOObjectSystemObject)
        var address = cmioAddress(CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices))
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var devices = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(system, &address, 0, nil, size, &used, &devices) == noErr else { return [] }
        return devices
    }

    private static func isCameraRunning() -> Bool {
        cameraDevices().contains { device in
            var running = cmioAddress(CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere))
            var value: UInt32 = 0
            var valueUsed: UInt32 = 0
            return CMIOObjectGetPropertyData(device, &running, 0, nil, UInt32(MemoryLayout<UInt32>.size),
                                             &valueUsed, &value) == noErr && value != 0
        }
    }
}
