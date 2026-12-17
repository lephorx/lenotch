import AppKit
import SwiftUI

/// Owns one screen’s notch panel, and opens/closes the
/// notch on hover or click, and when files are dragged onto it.
final class NotchWindowController {
    private let handlesMediaKeys: Bool
    private let panel: NotchPanel
    /// Separate panel for the camera popup to the right of the notch.
    private let mirrorPanel: NotchPanel
    /// Speech bubble below the notch for the hovered AI usage ring; never takes the mouse.
    private let tooltipPanel: NotchPanel
    private static let tooltipHeight: CGFloat = 320
    private let model: NotchViewModel
    private var monitors: [Any] = []
    /// Pointer-move monitors, installed only while needed (see `updateMoveMonitors`).
    private var moveMonitors: [Any] = []
    private var proximityTimer: Timer?
    /// One-shot monitors that restart the proximity checks on the next pointer move.
    private var wakeMonitors: [Any] = []
    private var lastPointerLocation = NSPoint(x: -1, y: -1)
    private var lastPointerMove: TimeInterval = 0
    private var pendingTransition: DispatchWorkItem?
    private var introEnd: DispatchWorkItem?
    /// Drag pasteboard change count at the last mouse down; a change while
    /// dragging means files (or other content) are being dragged.
    private var dragChangeCount = NSPasteboard(name: .drag).changeCount

    private static let closeDelay = 0.2
    private static let peekDuration = 3.0

    /// Opened with the keyboard shortcut: stays open until the shortcut, a click
    /// elsewhere, or the pointer entering and then leaving the notch.
    private var openedByKeyboard = false
    private var peekEnd: DispatchWorkItem?
    private let indicators = SystemIndicators()
    private let mediaKeys = MediaKeyTap()
    private let privacyMonitor = PrivacyMonitor()
    private let networkMonitor = NetworkMonitor()
    /// Waits for Accessibility to be allowed in System Settings, then starts the key tap.
    private var accessibilityWait: Timer?
    private var indicatorEnd: DispatchWorkItem?
    private var timerDoneEnd: DispatchWorkItem?
    private static let indicatorDuration = 1.6
    /// Horizontal finger travel (points) that counts as a tab swipe.
    private static let swipeThreshold: CGFloat = 60

    private var swipeDistance: CGFloat = 0
    private var verticalSwipeDistance: CGFloat = 0
    /// After a swipe closes the notch, hovering doesn't reopen it until the pointer
    /// has left the notch once.
    private var hoverOpenBlocked = false
    private var swipeHandled = false
    private var swipeAxis: Axis?
    private var axisTravel = CGSize.zero
    /// Travel (points) before a gesture's direction is decided.
    private static let axisLockDistance: CGFloat = 8
    private var lastScroll = Date.distantPast

    init(media: NowPlayingService, settings: AppSettings, battery: BatteryMonitor, shelf: ShelfStore,
         visualizer: AudioVisualizer, screen: NSScreen, handlesMediaKeys: Bool, openSettings: @escaping () -> Void) {
        self.handlesMediaKeys = handlesMediaKeys
        let geometry = NotchGeometry(screen: screen)
        model = NotchViewModel(geometry: geometry, media: media, settings: settings,
                               battery: battery, shelf: shelf, visualizer: visualizer,
                               openSettings: openSettings)
        panel = NotchPanel(contentRect: geometry.windowFrame)
        panel.contentView = NotchHostingView(rootView: NotchView(model: model))
        panel.ignoresMouseEvents = true
        panel.orderFrontRegardless()

        mirrorPanel = NotchPanel(contentRect: geometry.mirrorWindowFrame(openWidth: geometry.openSize.width))
        mirrorPanel.contentView = NotchHostingView(rootView: MirrorPopup(model: model))
        mirrorPanel.ignoresMouseEvents = true
        mirrorPanel.orderFrontRegardless()

        tooltipPanel = NotchPanel(contentRect: NSRect(x: 0, y: 0, width: UsageTooltip.width, height: Self.tooltipHeight))
        tooltipPanel.contentView = NotchHostingView(rootView: UsageTooltip(model: model))
        tooltipPanel.ignoresMouseEvents = true
        tooltipPanel.orderFrontRegardless()
        model.onUsageHoverChange = { [weak self] in self?.positionTooltip() }
        model.onOpenSizeChange = { [weak self] in self?.positionMirror() }

        indicators.onChange = { [weak self] indicator in
            DispatchQueue.main.async { self?.showIndicator(indicator) }
        }
        privacyMonitor.onChange = { [weak self] activity in self?.model.privacy = activity }
        networkMonitor.onChange = { [weak self] speed in self?.model.network = speed }
        model.timer.onFinish = { [weak self] in self?.timerFinished() }
        model.onStopAlarm = { [weak self] in self?.stopAlarm() }
        mediaKeys.onKey = { [weak self] key, fine in self?.handleMediaKey(key, fine: fine) ?? false }
        followIndicatorSettings()
        installMouseMonitors()
        #if DEBUG
        installDebugHooks()
        #endif
    }

    deinit {
        monitors.forEach(NSEvent.removeMonitor)
        moveMonitors.forEach(NSEvent.removeMonitor)
        wakeMonitors.forEach(NSEvent.removeMonitor)
        proximityTimer?.invalidate()
        accessibilityWait?.invalidate()
        mediaKeys.stop()
        model.camera.stop()
        model.timer.cancel()
        alarmSound?.stop()
        indicators.watchesVolume = false
        indicators.watchesBrightness = false
        privacyMonitor.isEnabled = false
        networkMonitor.isEnabled = false
        pendingTransition?.cancel()
        introEnd?.cancel()
        peekEnd?.cancel()
        indicatorEnd?.cancel()
        timerDoneEnd?.cancel()
        panel.orderOut(nil)
        mirrorPanel.orderOut(nil)
        tooltipPanel.orderOut(nil)
    }

    /// Puts the usage bubble just below the open notch, centred on the hovered ring.
    private func positionTooltip() {
        guard let hover = model.usageHover else { return }
        let screen = model.geometry.screenFrame
        let notchBottom = screen.maxY - model.currentSize.height
        let ringX = panel.frame.minX + hover.anchorX
        let x = min(max(ringX - UsageTooltip.width / 2, screen.minX + 8), screen.maxX - UsageTooltip.width - 8)
        tooltipPanel.setFrame(NSRect(x: x, y: notchBottom - 2 - Self.tooltipHeight,
                                     width: UsageTooltip.width, height: Self.tooltipHeight), display: true)
    }

    func relayout(on screen: NSScreen) {
        model.geometry = NotchGeometry(screen: screen)
        panel.setFrame(model.geometry.windowFrame, display: true)
        positionMirror()
        positionTooltip()
    }

    /// Keeps the camera popup just right of the open notch, whose width depends on the page.
    private func positionMirror() {
        mirrorPanel.setFrame(model.geometry.mirrorWindowFrame(openWidth: model.openWidth), display: true)
    }

    // MARK: - Mouse

    private func installMouseMonitors() {
        let events: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: events, handler: { [weak self] event in
            self?.handle(event.type)
        }) {
            monitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: events, handler: { [weak self] event in
            self?.handle(event.type)
            return event
        }) {
            monitors.append(local)
        }
        startProximityChecks()
        updateMoveMonitors()
        // Scroll events only reach the panel while the notch is open and under the pointer.
        if let scroll = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel, handler: { [weak self] event in
            self?.handleSwipe(event) ?? event
        }) {
            monitors.append(scroll)
        }
        // Right-clicking the AI Usage tab fetches fresh readings.
        if let rightClick = NSEvent.addLocalMonitorForEvents(matching: .rightMouseDown, handler: { [weak self] event in
            guard let self, event.window === self.panel, self.model.state == .open,
                  self.model.visiblePage == .aiUsage, !self.model.isTimerPanelVisible else { return event }
            self.model.refreshUsage()
            return nil
        }) {
            monitors.append(rightClick)
        }
    }

    /// Checks whether the pointer is near the notch 10× a second while it moves. Once it has
    /// been still for a second the checks stop, and the next move (one event) starts them again.
    private func startProximityChecks() {
        wakeMonitors.forEach(NSEvent.removeMonitor)
        wakeMonitors = []
        guard proximityTimer == nil else { return }
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.updateMoveMonitors() }
        timer.tolerance = 0.03
        RunLoop.main.add(timer, forMode: .common)
        proximityTimer = timer
    }

    private func pauseProximityChecks() {
        proximityTimer?.invalidate()
        proximityTimer = nil
        // Installed move monitors restart the checks themselves.
        guard wakeMonitors.isEmpty, moveMonitors.isEmpty else { return }
        let wake = { [weak self] in
            guard let self, !wakeMonitors.isEmpty else { return }
            lastPointerMove = ProcessInfo.processInfo.systemUptime
            startProximityChecks()
            updateMoveMonitors()
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved, handler: { _ in wake() }) {
            wakeMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved, handler: { event in wake(); return event }) {
            wakeMonitors.append(local)
        }
    }

    /// Every pointer move on any screen is a window-server event to receive and decode, which
    /// was most of Lenotch's idle CPU. Moves are only subscribed to while they matter: the notch
    /// is open, a hover/close is pending, or the pointer is near the notch.
    private func updateMoveMonitors() {
        let wantedAnyway = model.state == .open || pendingTransition != nil
        let location = NSEvent.mouseLocation
        let now = ProcessInfo.processInfo.systemUptime
        // Stillness comes from the pointer's own position, not CGEventSource's idle time:
        // that counter isn't reliable on every Mac, and when it read "idle" the checks
        // never ran, so hovering stopped opening the notch (v2.18).
        if location != lastPointerLocation {
            lastPointerLocation = location
            lastPointerMove = now
        }
        let near = model.geometry.rect(for: model.currentSize).insetBy(dx: -80, dy: -80).contains(location)
        let wanted = near || wantedAnyway
        defer {
            // Nothing changes while the pointer is still (the hover logic only ever followed
            // moves). Decided after the monitors are updated: pausing while move monitors exist
            // relies on them to restart the checks, so they must not be removed afterwards.
            if now - lastPointerMove > 1, pendingTransition == nil { pauseProximityChecks() }
        }
        if wanted, moveMonitors.isEmpty {
            if let global = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved, handler: { [weak self] event in
                self?.pointerMoved(event.type)
            }) {
                moveMonitors.append(global)
            }
            if let local = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved, handler: { [weak self] event in
                self?.pointerMoved(event.type)
                return event
            }) {
                moveMonitors.append(local)
            }
            // The pointer may have reached the notch and stopped before the monitor existed.
            handle(.mouseMoved)
        } else if !wanted, !moveMonitors.isEmpty {
            moveMonitors.forEach(NSEvent.removeMonitor)
            moveMonitors = []
            // Same as a move outside the hot zone.
            hoverOpenBlocked = false
        }
    }

    private func pointerMoved(_ type: NSEvent.EventType) {
        lastPointerMove = ProcessInfo.processInfo.systemUptime
        if proximityTimer == nil { startProximityChecks() }
        handle(type)
    }

    // MARK: - Swipe between tabs

    /// Two-finger horizontal swipes (trackpad or Magic Mouse) switch tabs, once per gesture.
    /// Returns nil when the event was used for a swipe.
    /// Two-finger swipes on the open notch: sideways switches tabs, up closes it.
    private func handleSwipe(_ event: NSEvent) -> NSEvent? {
        guard event.window === panel, model.state == .open else { return event }
        #if DEBUG
        if debugHoldOpen { return event }
        #endif
        // Over the calendar, scrolling scrolls it (day strip, month, events) and never
        // switches tabs; a full shelf scrolls sideways too (about five files fit).
        // Frames are checked by position, since hover doesn't reliably reach this panel.
        let point = panel.contentView.map { $0.convert(event.locationInWindow, from: nil) } ?? .zero
        let overCalendar = model.calendarFrame?.contains(point) ?? false
        guard !overCalendar else { return event }
        let overEventList = model.eventListFrame?.contains(point) ?? false
        let canSwitchTabs = model.pages.count > 1 && !overCalendar
            && !(model.visiblePage == .shelf && model.shelf.items.count > 5)
        let canClose = !overEventList
        // Ignore the inertia that keeps scrolling after the fingers lift.
        guard event.momentumPhase.isEmpty else { return swipeHandled ? nil : event }

        let now = Date()
        if event.phase.contains(.began) || (event.phase.isEmpty && now.timeIntervalSince(lastScroll) > 0.35) {
            swipeDistance = 0
            verticalSwipeDistance = 0
            swipeHandled = false
            swipeAxis = nil
            axisTravel = .zero
        }
        lastScroll = now

        // Each gesture counts for one direction only, chosen from its first few points of
        // travel, so a slightly diagonal vertical scroll can't add up to a tab switch.
        if swipeAxis == nil {
            axisTravel.width += abs(event.scrollingDeltaX)
            axisTravel.height += abs(event.scrollingDeltaY)
            guard max(axisTravel.width, axisTravel.height) > Self.axisLockDistance else {
                return swipeHandled ? nil : event
            }
            swipeAxis = axisTravel.width > axisTravel.height * 1.5 ? .horizontal : .vertical
        }

        // Normalise to finger movement regardless of the natural scrolling setting
        // (right and up are positive).
        let inverted = event.isDirectionInvertedFromDevice
        if swipeAxis == .horizontal {
            guard canSwitchTabs else { return event }
            swipeDistance += inverted ? event.scrollingDeltaX : -event.scrollingDeltaX
        } else {
            guard canClose else { return event }
            verticalSwipeDistance += inverted ? -event.scrollingDeltaY : event.scrollingDeltaY
        }

        if !swipeHandled, verticalSwipeDistance > Self.swipeThreshold {
            swipeHandled = true
            // Fingers moving up close the notch, like flicking it back into the menu bar.
            cancelPending()
            setState(.closed)
            hoverOpenBlocked = true
            NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
            return nil
        }

        if !swipeHandled, abs(swipeDistance) > Self.swipeThreshold {
            swipeHandled = true
            // Fingers moving left bring in the next tab, like paging.
            model.selectPage(offset: swipeDistance < 0 ? 1 : -1)
            NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
            return nil
        }
        return swipeHandled ? nil : event
    }

    /// Plays the logo intro in the notch.
    func playIntro() {
        guard !model.isShowingIntro else { return }
        hideAppearancePreview()
        setState(.closed)
        cancelPending()
        peekEnd?.cancel()
        model.isPeeking = false
        panel.ignoresMouseEvents = true
        introEnd?.cancel()
        model.introGeneration = UUID()
        model.isShowingIntro = true
        // SwiftUI may cancel the view's animation task during a rapid replay or
        // window change. Never leave an expanded, noninteractive notch behind.
        let generation = model.introGeneration
        let end = DispatchWorkItem { [weak self] in
            guard let self, self.model.introGeneration == generation else { return }
            self.model.isShowingIntro = false
            self.introEnd = nil
        }
        introEnd = end
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: end)
    }

    func showAppearancePreview() {
        guard !model.isShowingIntro else { return }
        cancelPending()
        setState(.closed)
        peekEnd?.cancel()
        model.isPeeking = false
        model.isShowingAppearancePreview = true
        panel.ignoresMouseEvents = true
    }

    func hideAppearancePreview() {
        guard model.isShowingAppearancePreview else { return }
        model.isShowingAppearancePreview = false
        panel.ignoresMouseEvents = true
    }

    /// Keyboard shortcut: opens or closes the notch wherever the pointer is.
    func toggleOpen() {
        guard !model.isShowingIntro, !model.isShowingAppearancePreview else { return }
        cancelPending()
        if model.state == .open {
            setState(.closed)
        } else {
            openedByKeyboard = true
            setState(.open)
        }
    }

    /// Keyboard shortcut: closes an open notch and briefly shows the current
    /// song, or hides the peek if it's already showing.
    func peek() {
        if model.isPeeking {
            peekEnd?.cancel()
            model.isPeeking = false
            return
        }
        guard !model.isShowingIntro, !model.isShowingAppearancePreview,
              model.media.track != nil else { return }
        if model.state == .open {
            cancelPending()
            setState(.closed)
            // A pointer still over the notch must not reopen it over the peek.
            hoverOpenBlocked = true
        }
        peekEnd?.cancel()
        model.isPeeking = true
        let end = DispatchWorkItem { [weak self] in self?.model.isPeeking = false }
        peekEnd = end
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.peekDuration, execute: end)
    }

    /// Starts or stops watching volume and brightness as their switches change.
    private func followIndicatorSettings() {
        let settings = model.settings
        withObservationTracking {
            indicators.watchesVolume = settings.showVolumeIndicator
            indicators.watchesBrightness = settings.showBrightnessIndicator
            mediaKeys.handlesVolume = handlesMediaKeys && settings.hideSystemIndicator && settings.showVolumeIndicator
            mediaKeys.handlesBrightness = handlesMediaKeys && settings.hideSystemIndicator && settings.showBrightnessIndicator
            updateMediaKeyTap()
            privacyMonitor.isEnabled = settings.showPrivacyIndicator || settings.showMicApps
            networkMonitor.isEnabled = settings.showNetworkSpeed
        } onChange: { [weak self] in
            DispatchQueue.main.async { self?.followIndicatorSettings() }
        }
    }

    private func updateMediaKeyTap() {
        let wanted = mediaKeys.handlesVolume || mediaKeys.handlesBrightness
        guard wanted else {
            mediaKeys.stop()
            accessibilityWait?.invalidate()
            accessibilityWait = nil
            return
        }
        guard !mediaKeys.start(), accessibilityWait == nil else { return }
        accessibilityWait = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
            guard let self, self.mediaKeys.start() else { return }
            timer.invalidate()
            self.accessibilityWait = nil
        }
    }

    /// A volume or brightness key taken over from macOS. Steps match macOS: 16 per
    /// full range, or 64 with Option+Shift.
    private func handleMediaKey(_ key: MediaKeyTap.Key, fine: Bool) -> Bool {
        let step = fine ? 1.0 / 64 : 1.0 / 16
        return switch key {
        case .volumeUp: indicators.adjustVolume(by: step)
        case .volumeDown: indicators.adjustVolume(by: -step)
        case .mute: indicators.toggleMute()
        case .brightnessUp: indicators.adjustBrightness(by: step)
        case .brightnessDown: indicators.adjustBrightness(by: -step)
        }
    }

    /// Volume or brightness beside the closed notch; hides shortly after the last change.
    private func showIndicator(_ indicator: SystemIndicator) {
        guard model.state == .closed, !model.isShowingIntro, !model.isShowingAppearancePreview else { return }
        model.indicator = indicator
        indicatorEnd?.cancel()
        let end = DispatchWorkItem { [weak self] in self?.model.indicator = nil }
        indicatorEnd = end
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.indicatorDuration, execute: end)
    }

    private var alarmSound: NSSound?
    private static let alarmDuration = 10.0

    /// Like iOS: the notch folds down with the timer symbol, 0:00 and an X. The alarm
    /// rings for 10 seconds (unless the timer was silent) or until the X is clicked.
    private func timerFinished() {
        guard !model.isShowingIntro, !model.isShowingAppearancePreview else { return }
        if model.state == .open {
            cancelPending()
            setState(.closed)
        }
        peekEnd?.cancel()
        model.isPeeking = false
        model.isTimerFinished = true
        // The X has to be clickable in the closed notch; transparent areas still pass clicks through.
        panel.ignoresMouseEvents = false
        alarmSound?.stop()
        if !model.timer.lastWasSilent, let sound = NSSound(named: "Glass")?.copy() as? NSSound {
            sound.loops = true
            sound.play()
            alarmSound = sound
        }
        timerDoneEnd?.cancel()
        let end = DispatchWorkItem { [weak self] in self?.stopAlarm() }
        timerDoneEnd = end
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.alarmDuration, execute: end)
    }

    private func stopAlarm() {
        timerDoneEnd?.cancel()
        alarmSound?.stop()
        alarmSound = nil
        guard model.isTimerFinished else { return }
        model.isTimerFinished = false
        panel.ignoresMouseEvents = model.state == .closed
        // A pointer still over the notch shouldn't open it right after the card folds up.
        hoverOpenBlocked = true
    }

    /// Shows the new song in the closed notch, if turned on. Unlike the shortcut it
    /// never closes an open notch, and a showing peek just stays up longer.
    func peekForTrackChange() {
        guard model.settings.peekOnTrackChange, model.state == .closed,
              !model.isShowingIntro, !model.isShowingAppearancePreview,
              model.media.track != nil else { return }
        peekEnd?.cancel()
        model.isPeeking = true
        let end = DispatchWorkItem { [weak self] in self?.model.isPeeking = false }
        peekEnd = end
        DispatchQueue.main.asyncAfter(deadline: .now() + model.settings.trackPeekDuration, execute: end)
    }

    private func handle(_ type: NSEvent.EventType) {
        guard !model.isShowingIntro, !model.isShowingAppearancePreview else { return }
        let location = NSEvent.mouseLocation
        let geometry = model.geometry
        let settings = model.settings

        if type == .leftMouseDown {
            dragChangeCount = NSPasteboard(name: .drag).changeCount
        }

        switch model.state {
        case .closed:
            // While the alarm rings the card stays down; only its X (or the timeout) ends it.
            if model.isTimerFinished { return }
            // Grow the hot zone a little so the very top edge of the screen counts.
            let hotZone = geometry.rect(for: model.currentSize).insetBy(dx: -6, dy: -2)
            guard hotZone.contains(location) else {
                cancelPending()
                hoverOpenBlocked = false
                return
            }

            if type == .leftMouseDragged, isDraggingContent, settings.openShelfOnDrag, settings.showsShelfTab {
                cancelPending()
                model.selectedPage = .shelf
                setState(.open)
            } else if settings.openMode == .click {
                if type == .leftMouseDown { setState(.open) }
            } else if type == .mouseMoved, !hoverOpenBlocked {
                schedule(after: settings.hoverDelay) { [weak self] in self?.setState(.open) }
            }

        case .open:
            #if DEBUG
            if debugHoldOpen { return }
            #endif
            let area = geometry.rect(for: model.currentSize).insetBy(dx: -8, dy: -8)
            // The camera popup counts as part of the notch while it's showing.
            let overMirror = model.isMirrorVisible
                && geometry.mirrorWindowFrame(openWidth: model.openWidth).insetBy(dx: -8, dy: -8).contains(location)
            // Stay open while a button is held, so scrubbing and drags in and out don't cut off.
            let buttonHeld = NSEvent.pressedMouseButtons & 1 != 0
            let inside = area.contains(location) || overMirror
            if openedByKeyboard {
                // Keep it open until the pointer has been inside once, or the user clicks elsewhere.
                if inside {
                    openedByKeyboard = false
                } else if type == .leftMouseDown {
                    openedByKeyboard = false
                    setState(.closed)
                }
                return
            }
            if inside || model.isInteracting || buttonHeld {
                cancelPending()
            } else {
                schedule(after: Self.closeDelay) { [weak self] in self?.setState(.closed) }
            }
        }
    }

    private var isDraggingContent: Bool {
        NSPasteboard(name: .drag).changeCount != dragChangeCount
    }

    private func setState(_ state: NotchViewModel.State) {
        guard model.state != state else { return }
        model.state = state
        panel.ignoresMouseEvents = state == .closed
        if state == .open {
            peekEnd?.cancel()
            model.isPeeking = false
            stopAlarm()
            indicatorEnd?.cancel()
            model.indicator = nil
        } else {
            openedByKeyboard = false
            model.setUsageHover(nil)
            model.isTimerPanelVisible = false
            model.isMicListVisible = false
        }
        if state == .closed, model.isMirrorVisible {
            // The camera closes together with the notch.
            model.toggleMirror()
        }
        if state == .open {
            positionMirror()
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
    }

    private func schedule(after delay: TimeInterval, _ action: @escaping () -> Void) {
        guard pendingTransition == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            self?.pendingTransition = nil
            action()
        }
        pendingTransition = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func cancelPending() {
        pendingTransition?.cancel()
        pendingTransition = nil
    }

    #if DEBUG
    private var debugHoldOpen = false

    /// Debug builds only: drive the notch from the command line while testing by
    /// writing `open`, `hold` (open and stay open), `release`, `mirror` or `close` into LENOTCH_DEBUG_DIR/lenotch-cmd.txt.
    /// The resulting state is written to lenotch-debug.txt next to it.
    private func installDebugHooks() {
        guard let dir = ProcessInfo.processInfo.environment["LENOTCH_DEBUG_DIR"] else { return }
        let command = dir + "/lenotch-cmd.txt", output = dir + "/lenotch-debug.txt"
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            if let text = try? String(contentsOfFile: command, encoding: .utf8) {
                try? FileManager.default.removeItem(atPath: command)
                let parts = text.split(separator: " ").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                switch parts.first ?? "" {
                case "snap":
                    self.debugSnapshot(self.panel, to: dir + "/snap-notch.png")
                    self.debugSnapshot(self.mirrorPanel, to: dir + "/snap-mirror.png")
                    self.debugSnapshot(self.tooltipPanel, to: dir + "/snap-tooltip.png")
                case "click" where parts.count == 3:
                    // Point in the notch panel, measured from its top-left corner.
                    if let x = Double(parts[1]), let y = Double(parts[2]) { self.debugClick(x: x, y: y) }
                case "hit" where parts.count == 3:
                    if let x = Double(parts[1]), let y = Double(parts[2]), let content = self.panel.contentView {
                        let point = NSPoint(x: x, y: self.panel.frame.height - y)
                        let hit = content.hitTest(content.convert(point, from: nil))
                        var chain: [String] = []
                        var view = hit
                        while let current = view { chain.append(String(describing: type(of: current))); view = current.superview }
                        NSLog("Lenotch debug: hit (\(x), \(y)) -> \(chain.joined(separator: " < "))")
                    }
                case "privacy" where parts.count >= 2:
                    // Fakes mic/camera use: privacy mic|cam|both|off [bundleID]
                    let kind = parts[1]
                    // Several apps: comma-separated bundle IDs.
                    self.model.privacy = PrivacyActivity(micApps: parts.count > 2 ? parts[2].split(separator: ",").map(String.init) : [],
                                                         isMicOn: kind == "mic" || kind == "both",
                                                         isCameraOn: kind == "cam" || kind == "both")
                case "timer" where parts.count == 2:
                    // Starts a timer of N seconds.
                    if let seconds = Double(parts[1]) { self.model.timer.start(seconds, silent: self.model.settings.timerSilent) }
                case "miclist":
                    self.model.isMicListVisible.toggle()
                case "timerpanel":
                    self.model.isTimerPanelVisible.toggle()
                case "mediakey" where parts.count == 2:
                    // Runs a taken-over key: volup, voldown, mute, brightup, brightdown.
                    let keys: [String: MediaKeyTap.Key] = ["volup": .volumeUp, "voldown": .volumeDown, "mute": .mute,
                                                           "brightup": .brightnessUp, "brightdown": .brightnessDown]
                    if let key = keys[parts[1]] { NSLog("Lenotch debug: mediakey \(parts[1]) -> \(self.handleMediaKey(key, fine: false))") }
                case "page" where parts.count == 2:
                    if let index = Int(parts[1]), self.model.pages.indices.contains(index) {
                        self.model.selectedPage = self.model.pages[index]
                    }
                case "snapwin" where parts.count >= 2:
                    // Snapshot another window by (part of) its title, e.g. "snapwin Welcome".
                    let title = parts.dropFirst().joined(separator: " ")
                    if let window = NSApp.windows.first(where: { $0.title.contains(title) }) {
                        self.debugSnapshot(window, to: dir + "/snap-window.png")
                    }
                case "automation" where parts.count >= 2:
                    // "automation com.spotify.client [ask]": logs macOS's answer (OSStatus).
                    let id = parts[1]
                    NSLog("automation \(id) checking (ask: \(parts.count > 2))")
                    AutomationAccess.shared.check(id, ask: parts.count > 2) { NSLog("automation \(id) -> \($0)") }
                case "intro": self.playIntro()
                case "peek": self.peek()
                case "settings":
                    // "settings music" opens a specific page (closing an open window first).
                    if parts.count == 2, let page = SettingsSection(rawValue: parts[1]) {
                        SettingsView.initialSection = page
                        NSApp.windows.first { $0.identifier?.rawValue == "settings" }?.close()
                    }
                    self.model.openSettings()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                        if let window = NSApp.windows.first(where: { $0.identifier?.rawValue == "settings" }) {
                            self.debugSnapshot(window, to: dir + "/snap-settings.png")
                        }
                    }
                case "usagehover" where parts.count == 3:
                    if let x = Double(parts[2]) { self.model.setUsageHover(UsageHover(id: parts[1], anchorX: x)) }
                case "toggle": self.toggleOpen()
                case "open": self.setState(.open)
                case "hold": self.debugHoldOpen = true; self.setState(.open)
                case "release": self.debugHoldOpen = false
                case "mirror": self.model.toggleMirror()
                case "close": self.setState(.closed)
                default: break
                }
            }
            let page = self.model.visiblePage.rawValue
            let status = "state=\(self.model.state) intro=\(self.model.isShowingIntro) page=\(page)/\(self.model.pages.count) mirror=\(self.model.isMirrorVisible) camera=\(self.model.camera.status) keytap=\(self.mediaKeys.isRunning) network=\(String(describing: self.model.network)) privacy=\(self.model.privacy) proximity=\(self.proximityTimer != nil) move=\(self.moveMonitors.count) wake=\(self.wakeMonitors.count)\n"
            try? status.write(toFile: output, atomically: true, encoding: .utf8)
        }
    }

    private func debugSnapshot(_ window: NSWindow, to path: String) {
        guard let image = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(window.windowNumber),
                                                  [.boundsIgnoreFraming, .bestResolution]),
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return }
        try? png.write(to: URL(fileURLWithPath: path))
    }

    private func debugClick(x: Double, y: Double) {
        // Queue a press and, a moment later, a release, like a real click.
        let point = NSPoint(x: x, y: panel.frame.height - y)
        func post(_ type: NSEvent.EventType) {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: panel.windowNumber, context: nil, eventNumber: 0,
                                                 clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) else { return }
            NSApp.postEvent(event, atStart: false)
        }
        post(.leftMouseDown)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { post(.leftMouseUp) }
    }
    #endif

}
