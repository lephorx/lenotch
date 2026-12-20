import CoreAudio
import CoreMediaIO
import Foundation

/// Core Audio and CoreMediaIO property listeners, registered through the function-pointer
/// API. The block variants can't be removed from Swift: every call bridges the closure to
/// a new block, so the remove call never matches the add and each listener stays forever.
/// Create and change it on the main thread; `onChange` runs there too.
final class HardwareListeners {
    struct Target: Hashable {
        enum Kind { case audio, camera }

        let kind: Kind
        let object: UInt32
        let selector: UInt32
        let scope: UInt32
        let element: UInt32

        static func audio(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Target {
            Target(kind: .audio, object: object, selector: address.mSelector,
                   scope: address.mScope, element: address.mElement)
        }

        static func camera(_ object: CMIOObjectID, _ address: CMIOObjectPropertyAddress) -> Target {
            Target(kind: .camera, object: object, selector: address.mSelector,
                   scope: address.mScope, element: address.mElement)
        }
    }

    private final class WeakRef {
        weak var value: HardwareListeners?
        init(_ value: HardwareListeners) { self.value = value }
    }

    /// Callbacks carry an id instead of a pointer to the instance, and the id is only looked
    /// up here on the main thread: a callback that arrives after deinit finds nothing.
    private static var live: [Int: WeakRef] = [:]
    private static var lastID = 0

    private static let audioProc: AudioObjectPropertyListenerProc = { _, _, _, data in
        HardwareListeners.notify(data)
        return noErr
    }

    private static let cameraProc: CMIOObjectPropertyListenerProc = { _, _, _, data in
        HardwareListeners.notify(data)
        return noErr
    }

    private static func notify(_ data: UnsafeMutableRawPointer?) {
        let id = Int(bitPattern: data)
        DispatchQueue.main.async { live[id]?.value?.onChange() }
    }

    private let id: Int
    private let onChange: () -> Void
    private var targets: Set<Target> = []

    init(onChange: @escaping () -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))
        Self.lastID += 1
        id = Self.lastID
        self.onChange = onChange
        Self.live[id] = WeakRef(self)
    }

    deinit {
        // The last reference can go on another queue; removing listeners is thread-safe and
        // the registry entry is already dead (its weak reference is nil).
        for target in targets { remove(target) }
        let id = id
        if Thread.isMainThread {
            Self.live[id] = nil
        } else {
            DispatchQueue.main.async { Self.live[id] = nil }
        }
    }

    /// Listens to exactly `wanted`: removes the targets that aren't in it and adds the new ones.
    func set(_ wanted: Set<Target>) {
        dispatchPrecondition(condition: .onQueue(.main))
        // A failed removal stays in `targets`, so the next call tries again.
        for target in targets.subtracting(wanted) where remove(target) {
            targets.remove(target)
        }
        for target in wanted.subtracting(targets) where add(target) {
            targets.insert(target)
        }
    }

    private var clientData: UnsafeMutableRawPointer? { UnsafeMutableRawPointer(bitPattern: id) }

    private func add(_ target: Target) -> Bool {
        switch target.kind {
        case .audio:
            var address = AudioObjectPropertyAddress(mSelector: target.selector, mScope: target.scope, mElement: target.element)
            return AudioObjectAddPropertyListener(target.object, &address, Self.audioProc, clientData) == noErr
        case .camera:
            var address = CMIOObjectPropertyAddress(mSelector: target.selector, mScope: target.scope, mElement: target.element)
            return CMIOObjectAddPropertyListener(target.object, &address, Self.cameraProc, clientData) == noErr
        }
    }

    /// True when the listener is gone: removed now, or its device or process no longer exists
    /// and took its listeners with it.
    @discardableResult
    private func remove(_ target: Target) -> Bool {
        switch target.kind {
        case .audio:
            var address = AudioObjectPropertyAddress(mSelector: target.selector, mScope: target.scope, mElement: target.element)
            let status = AudioObjectRemovePropertyListener(target.object, &address, Self.audioProc, clientData)
            return status == noErr || status == kAudioHardwareBadObjectError
        case .camera:
            var address = CMIOObjectPropertyAddress(mSelector: target.selector, mScope: target.scope, mElement: target.element)
            let status = CMIOObjectRemovePropertyListener(target.object, &address, Self.cameraProc, clientData)
            return status == noErr || status == kCMIOHardwareBadObjectError
        }
    }
}
