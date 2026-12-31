import Foundation
import AppKit
import CoreGraphics
import ApplicationServices
import IOKit
import IOKit.hidsystem

final class EventEngine {
    private let syntheticTag: Int64 = 0x414D4B54 // 'AMKT'

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var secondarySessionTap: CFMachPort?
    private var secondaryRunLoopSource: CFRunLoopSource?
    private var usingSessionFallback: Bool = false

    private var activeBundleID: String = ""
    private var activeAppName: String = ""
    private var lastThumbStepTime: CFTimeInterval = 0
    private var permissionPollTimer: Timer?

    private let thumbLock = NSLock()
    private var mouseFirmwareGuiHeld: Bool = false
    private var mouseFirmwareGuiTime: CFTimeInterval = 0
    private var lastDesktopTriggerTime: CFTimeInterval = 0
    private var lastCommandDownTime: CFTimeInterval = 0
    private var wasCommandHeld: Bool = false
    private var lastControlDownTime: CFTimeInterval = 0
    private var wasControlHeld: Bool = false
    private var lastSwallowedKeyCode: Int64 = -1
    private var lastSwallowedKeyTime: CFTimeInterval = 0
    private var swallowedKeyHeld: Bool = false
    private var physicalDesktopDown: Bool = false
    private var physicalLastDownTime: CFTimeInterval = 0
    private var physicalLastUpTime: CFTimeInterval = 0
    private var middleDownPoint: CGPoint = .zero
    private var middleDidDrag: Bool = false

    private enum DesktopGestureState {
        case idle
        case firstDown
        case waitingSecondPress
        case secondDown
        case heldConsumed
    }

    private var desktopGestureState: DesktopGestureState = .idle
    private var desktopHoldWorkItem: DispatchWorkItem?
    private var desktopDoubleTapWorkItem: DispatchWorkItem?
    private let desktopDoubleTapWindow: TimeInterval = 0.28
    private let desktopHoldThreshold: TimeInterval = 0.40

    var config: AppConfig {
        didSet {
            applySystemPointerSettings()
        }
    }

    var onHidEvent: ((String) -> Void)?
    var onPermissionChanged: ((Bool) -> Void)?
    var isMouseThumbActivityRecent: (() -> Bool)?
    var isHIDInputPermitted: (() -> Bool)?
    var onRecheckHID: (() -> Void)?

    func setMouseFirmwareModifierHeld(_ held: Bool) {
        thumbLock.lock()
        mouseFirmwareGuiHeld = held
        if held {
            mouseFirmwareGuiTime = CACurrentMediaTime()
        }
        thumbLock.unlock()
    }

    func handleDesktopPhysicalStateChanged(down: Bool, source: String) {
        guard config.mouseAdded && config.remappingEnabled else { return }

        thumbLock.lock()
        if down {
            if physicalDesktopDown {
                thumbLock.unlock()
                return
            }
            physicalDesktopDown = true
        } else {
            if !physicalDesktopDown {
                thumbLock.unlock()
                return
            }
            physicalDesktopDown = false
        }
        thumbLock.unlock()

        debugLog("PHYS \(down ? "DOWN" : "UP") src=\(source)")

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if down {
                self.processDesktopGestureDown(source: source)
            } else {
                self.processDesktopGestureUp(source: source)
            }
        }
    }

    private func debugLog(_ msg: String) {
        let line = String(format: "%.3f %@\n", CACurrentMediaTime(), msg)
        let path = "/tmp/amkette-hid.log"
        if let data = line.data(using: .utf8) {
            if FileManager.default.fileExists(atPath: path) {
                if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                   let size = attrs[.size] as? NSNumber, size.intValue > 100_000 {
                    try? FileManager.default.removeItem(atPath: path)
                }
                if let fh = FileHandle(forWritingAtPath: path) {
                    fh.seekToEndOfFile()
                    fh.write(data)
                    fh.closeFile()
                    return
                }
            }
            FileManager.default.createFile(atPath: path, contents: data)
        }
    }

    private func isScreenshotMapping(_ action: String) -> Bool {
        return action == "Screenshot (⌘⇧4)" || action == "Screenshot"
    }

    private func cancelDesktopGestureTimers() {
        desktopHoldWorkItem?.cancel()
        desktopHoldWorkItem = nil
        desktopDoubleTapWorkItem?.cancel()
        desktopDoubleTapWorkItem = nil
    }

    private func processDesktopGestureDown(source: String) {
        guard config.mouseAdded && config.remappingEnabled else {
            cancelDesktopGestureTimers()
            desktopGestureState = .idle
            return
        }

        let action = actionForButtonKey("desktop")
        guard isScreenshotMapping(action) else {
            cancelDesktopGestureTimers()
            desktopGestureState = .idle
            if action.isEmpty {
                notifyHid("\(source) • Unassigned")
                return
            }
            executeAction(action)
            notifyHid("\(source) → \(action)")
            return
        }

        switch desktopGestureState {
        case .idle, .heldConsumed:
            cancelDesktopGestureTimers()
            desktopGestureState = .firstDown
            let holdItem = DispatchWorkItem { [weak self] in
                guard let self, self.desktopGestureState == .firstDown else { return }
                self.desktopGestureState = .heldConsumed
                self.desktopHoldWorkItem = nil
                self.launchScreenshot(
                    interactive: true,
                    toClipboard: false,
                    gestureLabel: "\(source) [Single Hold] → Portion Saved"
                )
            }
            desktopHoldWorkItem = holdItem
            DispatchQueue.main.asyncAfter(deadline: .now() + desktopHoldThreshold, execute: holdItem)

        case .waitingSecondPress:
            desktopDoubleTapWorkItem?.cancel()
            desktopDoubleTapWorkItem = nil
            desktopHoldWorkItem?.cancel()
            desktopGestureState = .secondDown
            let holdItem = DispatchWorkItem { [weak self] in
                guard let self, self.desktopGestureState == .secondDown else { return }
                self.desktopGestureState = .heldConsumed
                self.desktopHoldWorkItem = nil
                self.launchScreenshot(
                    interactive: false,
                    toClipboard: false,
                    gestureLabel: "\(source) [Double Hold] → Full Screen Saved"
                )
            }
            desktopHoldWorkItem = holdItem
            DispatchQueue.main.asyncAfter(deadline: .now() + desktopHoldThreshold, execute: holdItem)

        case .firstDown, .secondDown:
            break
        }
    }

    private func processDesktopGestureUp(source: String) {
        desktopHoldWorkItem?.cancel()
        desktopHoldWorkItem = nil

        let action = actionForButtonKey("desktop")
        guard isScreenshotMapping(action) else {
            cancelDesktopGestureTimers()
            desktopGestureState = .idle
            return
        }

        switch desktopGestureState {
        case .firstDown:
            desktopGestureState = .waitingSecondPress
            let tapItem = DispatchWorkItem { [weak self] in
                guard let self, self.desktopGestureState == .waitingSecondPress else { return }
                self.desktopGestureState = .idle
                self.desktopDoubleTapWorkItem = nil
                self.launchScreenshot(
                    interactive: true,
                    toClipboard: true,
                    gestureLabel: "\(source) [Single Click] → Portion Clipboard"
                )
            }
            desktopDoubleTapWorkItem = tapItem
            DispatchQueue.main.asyncAfter(deadline: .now() + desktopDoubleTapWindow, execute: tapItem)

        case .secondDown:
            desktopGestureState = .idle
            launchScreenshot(
                interactive: false,
                toClipboard: true,
                gestureLabel: "\(source) [Double Tap] → Full Screen Clipboard"
            )

        case .heldConsumed:
            desktopGestureState = .idle

        case .idle, .waitingSecondPress:
            break
        }
    }

    init(config: AppConfig) {
        self.config = config
        updateFrontmostApp()
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.updateFrontmostApp()
        }
    }

    deinit {
        stop()
    }

    func permissionDetails() -> (granted: Bool, ax: Bool, listen: Bool, tapRunning: Bool, hidOpen: Bool, fullTap: Bool) {
        let ax = AXIsProcessTrusted()
        let listen: Bool
        if #available(macOS 10.15, *) {
            listen = CGPreflightListenEventAccess()
        } else {
            listen = true
        }
        let tapRunning = (eventTap != nil) && CGEvent.tapIsEnabled(tap: eventTap!)
        let hidOpen = isHIDInputPermitted?() ?? listen
        let fullTap = tapRunning && (!usingSessionFallback || secondarySessionTap != nil)
        return (tapRunning || ax, ax, listen, tapRunning, hidOpen, fullTap)
    }

    func hasPermissions() -> Bool {
        return permissionDetails().granted
    }

    func recheckPermissions() {
        onRecheckHID?()
        let ax = AXIsProcessTrusted()
        let listen: Bool
        if #available(macOS 10.15, *) {
            listen = CGPreflightListenEventAccess()
        } else {
            listen = true
        }
        if eventTap == nil && (ax || listen) {
            startTap()
        } else if usingSessionFallback && listen {
            // Upgrade to full cghidEventTap once Input Monitoring becomes allowed
            startTap()
        }
        onPermissionChanged?(hasPermissions())
    }

    func requestPermissions() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        if #available(macOS 10.15, *) {
            _ = CGRequestListenEventAccess()
        }
        startPermissionWatcher()
    }

    private func startPermissionWatcher() {
        permissionPollTimer?.invalidate()
        permissionPollTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            self.recheckPermissions()
            if self.eventTap != nil {
                timer.invalidate()
                self.permissionPollTimer = nil
            }
        }
    }

    func start() {
        applySystemPointerSettings()
        recheckPermissions()
        if eventTap == nil {
            startPermissionWatcher()
        }
    }

    func stop() {
        permissionPollTimer?.invalidate()
        permissionPollTimer = nil
        if let src = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
            runLoopSource = nil
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            eventTap = nil
        }
        if let src2 = secondaryRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src2, .commonModes)
            secondaryRunLoopSource = nil
        }
        if let tap2 = secondarySessionTap {
            CGEvent.tapEnable(tap: tap2, enable: false)
            secondarySessionTap = nil
        }
        usingSessionFallback = false
    }

    func restartTapIfNeeded() {
        if hasPermissions() && eventTap == nil {
            startTap()
        }
    }

    private func startTap() {
        stop()
        let fullMask: CGEventMask =
            (1 << CGEventType.otherMouseDown.rawValue) |
            (1 << CGEventType.otherMouseUp.rawValue) |
            (1 << CGEventType.otherMouseDragged.rawValue) |
            (1 << CGEventType.scrollWheel.rawValue) |
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue)
        let mouseOnlyMask: CGEventMask =
            (1 << CGEventType.otherMouseDown.rawValue) |
            (1 << CGEventType.otherMouseUp.rawValue) |
            (1 << CGEventType.otherMouseDragged.rawValue) |
            (1 << CGEventType.scrollWheel.rawValue)
        let sessionKeyMask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue)

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let tapCallback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let engine = Unmanaged<EventEngine>.fromOpaque(userInfo).takeUnretainedValue()
            return engine.handleTapEvent(type: type, event: event)
        }

        if let fullTap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: fullMask,
            callback: tapCallback,
            userInfo: refcon
        ) {
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, fullTap, 0)
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            CGEvent.tapEnable(tap: fullTap, enable: true)
            self.eventTap = fullTap
            self.runLoopSource = source
            self.usingSessionFallback = false
            onPermissionChanged?(true)
            return
        }

        guard let mouseTap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mouseOnlyMask,
            callback: tapCallback,
            userInfo: refcon
        ) else {
            onPermissionChanged?(false)
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, mouseTap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: mouseTap, enable: true)
        self.eventTap = mouseTap
        self.runLoopSource = source

        // Accessibility-only fallback: install a session tap for Win+D / F11 / Win+Tab mouse firmware keys
        if let sessionTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: sessionKeyMask,
            callback: tapCallback,
            userInfo: refcon
        ) {
            let src2 = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, sessionTap, 0)
            CFRunLoopAddSource(CFRunLoopGetMain(), src2, .commonModes)
            CGEvent.tapEnable(tap: sessionTap, enable: true)
            self.secondarySessionTap = sessionTap
            self.secondaryRunLoopSource = src2
            self.usingSessionFallback = true
        }
        onPermissionChanged?(true)
    }

    private func updateFrontmostApp() {
        if let app = NSWorkspace.shared.frontmostApplication {
            activeBundleID = app.bundleIdentifier ?? ""
            activeAppName = app.localizedName ?? ""
        }
    }

    private func resolvedProfileKey() -> String {
        for custom in config.customApps {
            if !custom.bundleIdentifier.isEmpty && custom.bundleIdentifier == activeBundleID {
                return custom.id
            }
        }
        let bid = activeBundleID.lowercased()
        let name = activeAppName.lowercased()
        if bid.contains("chrome") || name.contains("chrome") { return "chrome" }
        if bid.contains("finalcut") || bid.contains("premiere") || name.contains("final cut") || name.contains("premiere") { return "fcp" }
        if bid.contains("excel") || name.contains("excel") { return "excel" }
        return "global"
    }

    private func actionForButtonKey(_ key: String) -> String {
        let pKey = resolvedProfileKey()
        if let custom = config.customApps.first(where: { $0.id == pKey }),
           let mapped = custom.mappings[key] {
            return mapped
        }
        if let profileMap = config.profiles[pKey], let mapped = profileMap[key] {
            return mapped
        }
        return config.profiles["global"]?[key] ?? ""
    }

    private func handleTapEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            if let tap2 = secondarySessionTap {
                CGEvent.tapEnable(tap: tap2, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        if event.getIntegerValueField(.eventSourceUserData) == syntheticTag {
            return Unmanaged.passUnretained(event)
        }

        guard config.mouseAdded && config.remappingEnabled else {
            return Unmanaged.passUnretained(event)
        }

        if type == .flagsChanged {
            let flags = event.flags
            let now = CACurrentMediaTime()
            let cmdHeld = flags.contains(.maskCommand)
            let ctrlHeld = flags.contains(.maskControl)
            thumbLock.lock()
            if cmdHeld && !wasCommandHeld {
                lastCommandDownTime = now
            }
            wasCommandHeld = cmdHeld
            if ctrlHeld && !wasControlHeld {
                lastControlDownTime = now
            }
            wasControlHeld = ctrlHeld
            thumbLock.unlock()
            return Unmanaged.passUnretained(event)
        }

        if type == .otherMouseDown || type == .otherMouseUp || type == .otherMouseDragged {
            let btnNum = event.getIntegerValueField(.mouseEventButtonNumber)
            guard let controlKey = buttonControlKey(for: btnNum) else {
                return Unmanaged.passUnretained(event)
            }
            let action = actionForButtonKey(controlKey)
            if shouldPassThrough(action: action, rawButton: btnNum) {
                if type == .otherMouseDown {
                    notifyHid("Button \(btnNum) • \(action) (Pass-through)")
                }
                return Unmanaged.passUnretained(event)
            }

            // Middle scroll-wheel button: always pass raw events through for click+drag helpers (e.g. Vorssaint Switch Spaces),
            // and fire our mapped middle-click action on release only when it was a pure click without dragging.
            if controlKey == "middle" {
                switch type {
                case .otherMouseDown:
                    thumbLock.lock()
                    middleDownPoint = event.location
                    middleDidDrag = false
                    thumbLock.unlock()
                    return Unmanaged.passUnretained(event)
                case .otherMouseDragged:
                    let loc = event.location
                    thumbLock.lock()
                    if !middleDidDrag {
                        let dist = hypot(loc.x - middleDownPoint.x, loc.y - middleDownPoint.y)
                        if dist > 6.0 {
                            middleDidDrag = true
                        }
                    }
                    thumbLock.unlock()
                    return Unmanaged.passUnretained(event)
                case .otherMouseUp:
                    thumbLock.lock()
                    let dragged = middleDidDrag
                    middleDidDrag = false
                    thumbLock.unlock()
                    if !dragged {
                        if action == "New Tab (⌘Click)" {
                            performCommandClick(at: event.location)
                        } else {
                            executeAction(action)
                        }
                        notifyHid("Button \(btnNum) Click → \(action)")
                    } else {
                        notifyHid("Button \(btnNum) Drag → Pass-through")
                    }
                    return Unmanaged.passUnretained(event)
                default:
                    return Unmanaged.passUnretained(event)
                }
            }

            if controlKey == "desktop" {
                if type == .otherMouseDown || type == .otherMouseUp {
                    handleDesktopPhysicalStateChanged(down: type == .otherMouseDown, source: "Button \(btnNum)")
                }
                return nil
            }

            if type == .otherMouseDown {
                executeAction(action)
                notifyHid("Button \(btnNum) → \(action)")
            }
            return nil // Consume raw non-middle button event
        }

        if type == .keyDown || type == .keyUp {
            if let intercepted = handlePossibleMouseFirmwareKeyEvent(type: type, event: event) {
                return intercepted
            }
            return nil
        }

        if type == .scrollWheel {
            return handleScrollEvent(event)
        }

        return Unmanaged.passUnretained(event)
    }

    private func handlePossibleMouseFirmwareKeyEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags
        let now = CACurrentMediaTime()

        // Swallow matching keyUp for an intercepted firmware shortcut
        if type == .keyUp {
            thumbLock.lock()
            let matchUp = swallowedKeyHeld && (keyCode == lastSwallowedKeyCode)
            if matchUp {
                swallowedKeyHeld = false
            }
            thumbLock.unlock()
            if matchUp {
                if !(isHIDInputPermitted?() ?? false) {
                    handleDesktopPhysicalStateChanged(down: false, source: "Show Desktop Btn (key \(keyCode))")
                }
                return nil
            }
        }

        // Amkette & Windows-ergonomic mice commonly emit Win+D (⌘+D / Ctrl+D), Win+Tab (⌘+Tab), F11, or Win+M
        let isCandidateThumbCombo =
            (keyCode == 2 && (flags.contains(.maskCommand) || flags.contains(.maskControl))) || // D + Cmd/Ctrl
            (keyCode == 48 && flags.contains(.maskCommand)) || // Tab + Cmd
            (keyCode == 46 && flags.contains(.maskCommand)) || // M + Cmd
            (keyCode == 103) // F11

        func checkMouseOrigin() -> Bool {
            thumbLock.lock()
            let held = mouseFirmwareGuiHeld || (CACurrentMediaTime() - mouseFirmwareGuiTime) < 0.35
            thumbLock.unlock()
            return held || (isMouseThumbActivityRecent?() ?? false)
        }

        let hidAllowed = isHIDInputPermitted?() ?? false
        var isFromMouse = checkMouseOrigin()
        if !isFromMouse && isCandidateThumbCombo && hidAllowed {
            // Brief 2.5ms yield in case IOHIDManager background thread is processing the same HID packet concurrently
            usleep(2500)
            isFromMouse = checkMouseOrigin()
        }

        // When Input Monitoring is not yet allowed for IOHIDManager, use sub-35ms macro chord timing heuristic for Win+D/Win+Tab/F11
        if !isFromMouse && !hidAllowed && isCandidateThumbCombo && type == .keyDown {
            thumbLock.lock()
            let cmdDt = now - lastCommandDownTime
            thumbLock.unlock()
            if (keyCode == 103) || (flags.contains(.maskCommand) && cmdDt < 0.038) {
                isFromMouse = true
            }
        }

        guard isFromMouse else {
            return Unmanaged.passUnretained(event)
        }

        thumbLock.lock()
        lastSwallowedKeyCode = keyCode
        lastSwallowedKeyTime = now
        if type == .keyDown {
            swallowedKeyHeld = true
        }
        thumbLock.unlock()

        if type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
            if !hidAllowed {
                handleDesktopPhysicalStateChanged(down: true, source: "Show Desktop Btn (key \(keyCode))")
            }
        }
        return nil // Swallow firmware keystroke so Cmd+D / F11 does not hit the active app
    }

    private func buttonControlKey(for buttonNumber: Int64) -> String? {
        switch buttonNumber {
        case 2: return "middle"
        case 3: return "back"
        case 4: return "forward"
        case 5...16: return "desktop"
        default: return nil
        }
    }

    private func shouldPassThrough(action: String, rawButton: Int64) -> Bool {
        if action.isEmpty { return true }
        if rawButton == 2 && (action == "Middle Click" || action.caseInsensitiveCompare("None") == .orderedSame) {
            return true
        }
        if rawButton == 3 && action == "Back" { return true }
        if rawButton == 4 && action == "Forward" { return true }
        return false
    }

    private func handleScrollEvent(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        // Leave macOS built-in trackpad two-finger/momentum gestures untouched
        let scrollPhase = event.getIntegerValueField(.scrollWheelEventScrollPhase)
        let momentumPhase = event.getIntegerValueField(.scrollWheelEventMomentumPhase)
        if scrollPhase != 0 || momentumPhase != 0 {
            return Unmanaged.passUnretained(event)
        }

        let axis1 = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
        let ptDelta1 = event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)
        let fpt1 = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)

        let axis2 = event.getIntegerValueField(.scrollWheelEventDeltaAxis2)
        let ptDelta2 = event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2)
        let fpt2 = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2)

        // Vertical scroll wheel: Standard (macOS default) vs Inverted (Windows scroll direction) + Smooth boost
        if axis1 != 0 || ptDelta1 != 0 || abs(fpt1) > 0.001 {
            let invertV: Double = (config.vertDir == "Inverted") ? -1.0 : 1.0
            let smoothScale: Double = config.smoothScroll ? 1.15 : 1.0
            let mult = invertV * smoothScale
            if invertV < 0 || smoothScale != 1.0 {
                let newFpt = fpt1 * mult
                event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: newFpt)

                let scaledPt = Int64((Double(ptDelta1) * mult).rounded())
                if ptDelta1 != 0 {
                    event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: scaledPt != 0 ? scaledPt : (ptDelta1 > 0 ? 1 : -1) * Int64(invertV))
                } else if axis1 != 0 {
                    let fallbackPt = Int64((Double(axis1) * 10.0 * mult).rounded())
                    event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: fallbackPt)
                }

                let scaledAxis = Int64((Double(axis1) * mult).rounded())
                if axis1 != 0 {
                    event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: scaledAxis != 0 ? scaledAxis : (axis1 > 0 ? 1 : -1) * Int64(invertV))
                }
            }
        }

        // Horizontal thumb scroll wheel
        if axis2 != 0 || ptDelta2 != 0 || abs(fpt2) > 0.001 {
            let rawDir = abs(fpt2) > 0.001 ? fpt2 : (ptDelta2 != 0 ? Double(ptDelta2) : Double(axis2))
            let dirSign: Double = (config.thumbDir == "Inverted") ? -1.0 : 1.0
            let signedDir = rawDir * dirSign
            let action = actionForButtonKey("sidescroll")

            if action == "Horizontal scroll" || action.isEmpty {
                let speedMult = (Double(config.thumbSpeed) / 100.0) * dirSign
                event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: fpt2 * speedMult)
                if ptDelta2 != 0 {
                    let newPt2 = Int64((Double(ptDelta2) * speedMult).rounded())
                    event.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: newPt2 != 0 ? newPt2 : (ptDelta2 > 0 ? 1 : -1) * Int64(dirSign))
                }
                if axis2 != 0 {
                    let newInt2 = Int64((Double(axis2) * speedMult).rounded())
                    event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: newInt2 != 0 ? newInt2 : (axis2 > 0 ? 1 : -1) * Int64(dirSign))
                }
                return Unmanaged.passUnretained(event)
            } else {
                // Step-throttled remapped thumb wheel actions
                let now = CACurrentMediaTime()
                let interval = (action == "Scrub Timeline") ? 0.055 : 0.115
                if now - lastThumbStepTime >= interval {
                    lastThumbStepTime = now
                    let positive = signedDir > 0
                    switch action {
                    case "Zoom in/out":
                        sendKey(keyCode: positive ? 24 : 27, flags: .maskCommand) // Cmd+= / Cmd+-
                    case "Volume up/down":
                        sendMediaKey(keyType: positive ? 0 : 1) // Sound Up / Down
                    case "Navigate between tabs":
                        var flags: CGEventFlags = .maskControl
                        if !positive { flags.insert(.maskShift) }
                        sendKey(keyCode: 48, flags: flags) // Ctrl+Tab / Ctrl+Shift+Tab
                    case "Scrub Timeline":
                        sendKey(keyCode: positive ? 124 : 123, flags: []) // Right / Left arrow
                    default:
                        executeAction(action)
                    }
                    notifyHid("Thumb Wheel → \(action)")
                }
                return nil
            }
        }

        return Unmanaged.passUnretained(event)
    }

    func applySystemPointerSettings() {
        // Adjust macOS HID Mouse Acceleration natively using IOHIDLib
        let handle = NXOpenEventStatus()
        guard handle != 0 else { return }
        defer { NXCloseEventStatus(handle) }

        if config.precisionBoost {
            // Smooth curve scaling between 0.15 and 3.0 around 50% -> ~0.875
            let t = Double(max(10, min(100, config.pointerSpeed)) - 10) / 90.0
            let accel = 0.25 + t * 2.55
            IOHIDSetAccelerationWithKey(handle, kIOHIDMouseAccelerationType as CFString, accel)
        } else {
            // Linear raw feel (macOS negative value disables curve acceleration)
            IOHIDSetAccelerationWithKey(handle, kIOHIDMouseAccelerationType as CFString, -1.0)
        }
    }

    private func notifyHid(_ message: String) {
        DispatchQueue.main.async { [weak self] in
            self?.onHidEvent?(message)
        }
    }

    private func executeAction(_ action: String) {
        switch action {
        case "None", "none", "No Action", "Disabled", "":
            return
        case "Mission Control":
            DispatchQueue.main.async {
                NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Mission Control.app"))
            }
        case "Show Desktop":
            sendKey(keyCode: 103, flags: [], tap: .cgSessionEventTap) // F11 Show Desktop
        case "App Exposé":
            sendKey(keyCode: 125, flags: .maskControl, tap: .cgSessionEventTap) // Ctrl+Down
        case "Spotlight (⌘Space)":
            sendKey(keyCode: 49, flags: .maskCommand, tap: .cgSessionEventTap)
        case "Screenshot (⌘⇧4)", "Screenshot":
            launchInteractiveScreenshot()
        case "New Tab":
            sendKey(keyCode: 17, flags: .maskCommand) // Cmd+T
        case "Copy (⌘C)", "Copy":
            sendKey(keyCode: 8, flags: .maskCommand) // Cmd+C
        case "Paste (⌘V)", "Paste":
            sendKey(keyCode: 9, flags: .maskCommand) // Cmd+V
        case "Undo":
            sendKey(keyCode: 6, flags: .maskCommand) // Cmd+Z
        case "Redo":
            sendKey(keyCode: 6, flags: [.maskCommand, .maskShift]) // Cmd+Shift+Z
        case "Forward", "Forward (⌘])":
            sendKey(keyCode: 30, flags: .maskCommand) // Cmd+]
        case "Back", "Back (⌘[)":
            sendKey(keyCode: 33, flags: .maskCommand) // Cmd+[
        case "Address Bar (⌘L)":
            sendKey(keyCode: 37, flags: .maskCommand) // Cmd+L
        case "Zoom In (⌘+)":
            sendKey(keyCode: 24, flags: .maskCommand)
        case "Zoom Out (⌘-)":
            sendKey(keyCode: 27, flags: .maskCommand)
        case "Volume up":
            sendMediaKey(keyType: 0)
        case "Volume down":
            sendMediaKey(keyType: 1)
        case "Play / Pause":
            sendMediaKey(keyType: 16)
        case "Blade Tool (B)":
            sendKey(keyCode: 11, flags: [])
        case "Next Sheet":
            sendKey(keyCode: 121, flags: .maskControl) // Ctrl+PageDown
        case "Prev Sheet":
            sendKey(keyCode: 116, flags: .maskControl) // Ctrl+PageUp
        default:
            executeCustomShortcutString(action)
        }
    }

    private func performCommandClick(at point: CGPoint) {
        let src = CGEventSource(stateID: .hidSystemState)
        if let down = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
           let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) {
            down.flags = .maskCommand
            up.flags = .maskCommand
            down.setIntegerValueField(.eventSourceUserData, value: syntheticTag)
            up.setIntegerValueField(.eventSourceUserData, value: syntheticTag)
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
    }

    private func launchInteractiveScreenshot() {
        launchScreenshot(interactive: true, toClipboard: false, gestureLabel: "Screenshot → Saved")
    }

    private func launchScreenshot(interactive: Bool, toClipboard: Bool, gestureLabel: String) {
        DispatchQueue.global(qos: .userInitiated).async {
            var args: [String] = []
            if interactive {
                args.append("-i")
            }

            if toClipboard {
                args.append("-c")
            } else {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
                let stamp = formatter.string(from: Date())

                let docsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                    ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents")
                let screenshotsDir = docsURL.appendingPathComponent("Screenshots", isDirectory: true)
                try? FileManager.default.createDirectory(at: screenshotsDir, withIntermediateDirectories: true)

                var outURL = screenshotsDir.appendingPathComponent("Screenshot \(stamp).png")
                var index = 1
                while FileManager.default.fileExists(atPath: outURL.path) {
                    outURL = screenshotsDir.appendingPathComponent("Screenshot \(stamp) (\(index)).png")
                    index += 1
                }
                args.append(outURL.path)
            }

            self.debugLog("EXEC screencapture " + args.joined(separator: " "))
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            proc.arguments = args
            if interactive {
                self.notifyHid(gestureLabel)
            } else {
                proc.terminationHandler = { _ in
                    self.notifyHid(gestureLabel)
                }
            }
            do {
                try proc.run()
            } catch {
                DispatchQueue.main.async {
                    self.sendKey(keyCode: interactive ? 21 : 20, flags: [.maskCommand, .maskShift], tap: .cgSessionEventTap)
                }
            }
        }
    }

    private func sendKey(keyCode: CGKeyCode, flags: CGEventFlags, tap: CGEventTapLocation = .cghidEventTap) {
        let src = CGEventSource(stateID: .hidSystemState)
        if let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
           let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) {
            down.flags = flags
            up.flags = flags
            down.setIntegerValueField(.eventSourceUserData, value: syntheticTag)
            up.setIntegerValueField(.eventSourceUserData, value: syntheticTag)
            down.post(tap: tap)
            up.post(tap: tap)
        }
    }

    private func sendMediaKey(keyType: Int32) {
        func post(down: Bool) {
            let flags = NSEvent.ModifierFlags(rawValue: down ? 0xa00 : 0xb00)
            let data1 = Int((Int32(keyType) << 16) | (down ? 0xa00 : 0xb00))
            if let ev = NSEvent.otherEvent(
                with: .systemDefined,
                location: .zero,
                modifierFlags: flags,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                subtype: 8,
                data1: data1,
                data2: -1
            )?.cgEvent {
                ev.setIntegerValueField(.eventSourceUserData, value: syntheticTag)
                ev.post(tap: .cghidEventTap)
            }
        }
        post(down: true)
        post(down: false)
    }

    private func executeCustomShortcutString(_ raw: String) {
        var cleaned = raw
        if cleaned.hasPrefix("Shortcut (") && cleaned.hasSuffix(")") {
            cleaned = String(cleaned.dropFirst(10).dropLast())
        }
        let tokens = cleaned.replacingOccurrences(of: " ", with: "").split(separator: "+").map { String($0) }
        guard let last = tokens.last, let code = keyCodeForToken(last) else { return }
        var flags: CGEventFlags = []
        for tok in tokens.dropLast() {
            if tok.contains("⌘") { flags.insert(.maskCommand) }
            if tok.contains("⌃") { flags.insert(.maskControl) }
            if tok.contains("⌥") { flags.insert(.maskAlternate) }
            if tok.contains("⇧") { flags.insert(.maskShift) }
        }
        sendKey(keyCode: code, flags: flags)
    }

    private func keyCodeForToken(_ token: String) -> CGKeyCode? {
        let map: [String: CGKeyCode] = [
            "A": 0, "S": 1, "D": 2, "F": 3, "H": 4, "G": 5, "Z": 6, "X": 7, "C": 8, "V": 9,
            "B": 11, "Q": 12, "W": 13, "E": 14, "R": 15, "Y": 16, "T": 17, "1": 18, "2": 19,
            "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28,
            "0": 29, "]": 30, "O": 31, "U": 32, "[": 33, "I": 34, "P": 35, "L": 37, "J": 38,
            "K": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "N": 45, "M": 46, ".": 47,
            "SPACE": 49, "TAB": 48, "ENTER": 36, "RETURN": 36, "ESCAPE": 53,
            "ARROWLEFT": 123, "ARROWRIGHT": 124, "ARROWDOWN": 125, "ARROWUP": 126
        ]
        return map[token.uppercased()]
    }
}
