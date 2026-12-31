import Foundation
import QuartzCore
import IOKit
import IOKit.hid

final class HIDMonitor {
    var onDevicesChanged: (([ConnectedMouseInfo]) -> Void)?
    var onMouseFirmwareModifierChanged: ((Bool) -> Void)?
    var onMouseThumbStateChanged: ((Bool, String) -> Void)?
    var onInputStatusChanged: ((IOReturn) -> Void)?

    private(set) var inputMonitorPermitted: Bool = false

    private var manager: IOHIDManager?
    private var connectedDevices: [ConnectedMouseInfo] = []

    private var inputThread: Thread?
    private var inputRunLoop: CFRunLoop?
    private var inputManager: IOHIDManager?

    private let stateLock = NSLock()
    private var knownMouseVPIDs = Set<String>()
    private var knownMouseVIDs = Set<Int>()
    private var knownMouseNames = Set<String>()
    private var heldGuiUsages = Set<UInt32>()
    private var activeThumbTokens = Set<String>()
    private var lastMouseThumbSignalTime: CFTimeInterval = 0
    private var batteryCache: [String: Int] = [:]
    private var batteryPollTimer: Timer?

    func start() {
        let hidManager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matching: [[String: Any]] = [
            [
                kIOHIDDeviceUsagePageKey as String: kHIDPage_GenericDesktop,
                kIOHIDDeviceUsageKey as String: kHIDUsage_GD_Mouse
            ],
            [
                kIOHIDDeviceUsagePageKey as String: kHIDPage_GenericDesktop,
                kIOHIDDeviceUsageKey as String: kHIDUsage_GD_Pointer
            ]
        ]
        IOHIDManagerSetDeviceMatchingMultiple(hidManager, matching as CFArray)

        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(hidManager, { context, _, _, _ in
            guard let context else { return }
            let monitor = Unmanaged<HIDMonitor>.fromOpaque(context).takeUnretainedValue()
            DispatchQueue.main.async {
                monitor.refreshDevices()
            }
        }, ctx)

        IOHIDManagerRegisterDeviceRemovalCallback(hidManager, { context, _, _, _ in
            guard let context else { return }
            let monitor = Unmanaged<HIDMonitor>.fromOpaque(context).takeUnretainedValue()
            DispatchQueue.main.async {
                monitor.refreshDevices()
            }
        }, ctx)

        IOHIDManagerScheduleWithRunLoop(hidManager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerOpen(hidManager, IOOptionBits(kIOHIDOptionsTypeNone))
        self.manager = hidManager
        refreshDevices()
        refreshAccessoryBatteryCacheAsync()
        startInputMonitor()

        batteryPollTimer?.invalidate()
        batteryPollTimer = Timer.scheduledTimer(withTimeInterval: 25.0, repeats: true) { [weak self] _ in
            self?.refreshAccessoryBatteryCacheAsync()
        }
    }

    func stop() {
        batteryPollTimer?.invalidate()
        batteryPollTimer = nil
        if let rl = inputRunLoop {
            CFRunLoopStop(rl)
            inputRunLoop = nil
        }
        inputThread = nil
        if let manager {
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            self.manager = nil
        }
    }

    func isMouseThumbActivityRecent(window: CFTimeInterval = 0.35) -> Bool {
        stateLock.lock()
        let guiHeld = !heldGuiUsages.isEmpty
        let dt = CACurrentMediaTime() - lastMouseThumbSignalTime
        stateLock.unlock()
        return guiHeld || dt < window
    }

    @discardableResult
    func scanNow() -> [ConnectedMouseInfo] {
        refreshAccessoryBatteryCacheAsync()
        refreshDevices()
        return connectedDevices
    }

    func currentPrimaryMouse() -> ConnectedMouseInfo? {
        return connectedDevices.first
    }

    private func refreshDevices() {
        guard let manager,
              let deviceSet = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> else {
            connectedDevices = []
            onDevicesChanged?([])
            return
        }

        var found: [ConnectedMouseInfo] = []
        var seenKeys = Set<String>()
        var vpids = Set<String>()
        var vids = Set<Int>()
        var rawNames = Set<String>()

        for device in deviceSet {
            if isInternalTrackpadOrVirtual(device) { continue }
            guard let info = extractDeviceInfo(device) else { continue }
            if info.vendorID != 0 || info.productID != 0 {
                vpids.insert("\(info.vendorID):\(info.productID)")
            }
            if info.vendorID != 0 && info.vendorID != 0x05AC {
                vids.insert(info.vendorID)
            }
            if let raw = strProp(device, kIOHIDProductKey)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty {
                rawNames.insert(raw)
            }
            let dedupKey = "\(info.vendorID)-\(info.productID)-\(info.transport)-\(info.name)"
            if seenKeys.contains(dedupKey) { continue }
            seenKeys.insert(dedupKey)
            found.append(info)
        }

        stateLock.lock()
        knownMouseVPIDs = vpids
        knownMouseVIDs = vids
        knownMouseNames = rawNames
        stateLock.unlock()

        // Prioritize Amkette XS Flow if multiple mice are plugged in
        found.sort { a, b in
            if a.isAmkette != b.isAmkette { return a.isAmkette }
            return a.name < b.name
        }

        connectedDevices = found
        onDevicesChanged?(found)
    }

    private func intProp(_ device: IOHIDDevice, _ key: String) -> Int? {
        guard let val = IOHIDDeviceGetProperty(device, key as CFString) else { return nil }
        return (val as? NSNumber)?.intValue
    }

    private func strProp(_ device: IOHIDDevice, _ key: String) -> String? {
        guard let val = IOHIDDeviceGetProperty(device, key as CFString) else { return nil }
        return val as? String
    }

    private func isInternalTrackpadOrVirtual(_ device: IOHIDDevice) -> Bool {
        if let builtIn = intProp(device, kIOHIDBuiltInKey), builtIn != 0 {
            return true
        }
        let transport = (strProp(device, kIOHIDTransportKey) ?? "").lowercased()
        if transport == "fifo" || transport == "spu" || transport.isEmpty {
            if let vid = intProp(device, kIOHIDVendorIDKey), vid == 0x05AC {
                return true
            }
        }
        let product = (strProp(device, kIOHIDProductKey) ?? "").lowercased()
        if product.contains("trackpad") || product.contains("internal") || product.contains("virtual") {
            return true
        }
        return false
    }

    private func extractDeviceInfo(_ device: IOHIDDevice) -> ConnectedMouseInfo? {
        let vid = intProp(device, kIOHIDVendorIDKey) ?? 0
        let pid = intProp(device, kIOHIDProductIDKey) ?? 0
        let rawName = (strProp(device, kIOHIDProductKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let manufacturer = (strProp(device, kIOHIDManufacturerKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawTransport = (strProp(device, kIOHIDTransportKey) ?? "USB").lowercased()

        let combined = "\(rawName) \(manufacturer)".lowercased()
        let isAmkette = combined.contains("amkette")
            || combined.contains("amk")
            || combined.contains("xs series")
            || combined.contains("xs flow")
            || vid == 0x25A7 // Common Areson / Amkette 2.4GHz HID controller VID
            || vid == 0x32C2 // AMK XS Flow1 BLE VID

        let transportLabel: String
        if rawTransport.contains("bluetooth") {
            transportLabel = "Bluetooth"
        } else if rawTransport.contains("usb") {
            if combined.contains("receiver") || combined.contains("dongle") || combined.contains("2.4g") || combined.contains("wireless") || vid == 0x25A7 {
                transportLabel = "USB Dongle (2.4GHz)"
            } else {
                transportLabel = "USB-C Cable"
            }
        } else {
            transportLabel = rawTransport.capitalized
        }

        let displayName: String
        if isAmkette {
            displayName = "Amkette XS Series Flow"
        } else if !rawName.isEmpty {
            displayName = rawName
        } else if !manufacturer.isEmpty {
            displayName = "\(manufacturer) Mouse"
        } else {
            displayName = "External HID Mouse"
        }

        let battery = readBatteryPercent(device)

        return ConnectedMouseInfo(
            name: displayName,
            transport: transportLabel,
            vendorID: vid,
            productID: pid,
            batteryPercent: battery,
            isAmkette: isAmkette
        )
    }

    private func readBatteryPercent(_ device: IOHIDDevice) -> Int? {
        if let pct = intProp(device, "BatteryPercent") {
            return max(0, min(100, pct))
        }
        let service = IOHIDDeviceGetService(device)
        if service != MACH_PORT_NULL {
            if let prop = IORegistryEntrySearchCFProperty(
                service,
                kIOServicePlane,
                "BatteryPercent" as CFString,
                kCFAllocatorDefault,
                IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
            ) as? NSNumber {
                return max(0, min(100, prop.intValue))
            }
        }

        let rawName = (strProp(device, kIOHIDProductKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let vid = intProp(device, kIOHIDVendorIDKey) ?? 0
        stateLock.lock()
        let snapshot = batteryCache
        stateLock.unlock()

        if !rawName.isEmpty, let exact = snapshot[rawName] {
            return exact
        }
        for (name, pct) in snapshot {
            if (!rawName.isEmpty && (name.contains(rawName) || rawName.contains(name)))
                || ((vid == 0x32C2 || vid == 0x25A7 || rawName.contains("amk") || rawName.contains("flow"))
                    && (name.contains("amk") || name.contains("flow") || name.contains("amkette")))
                || name.contains("mouse") {
                return pct
            }
        }
        return nil
    }

    func refreshAccessoryBatteryCacheAsync() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            proc.arguments = ["-g", "accps"]
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = Pipe()
            do {
                try proc.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                guard let output = String(data: data, encoding: .utf8) else { return }

                var parsed: [String: Int] = [:]
                for line in output.split(separator: "\n") {
                    let s = line.trimmingCharacters(in: .whitespaces)
                    guard s.hasPrefix("-") else { continue }
                    let body = String(s.dropFirst())
                    guard let idRange = body.range(of: " (id=") else { continue }
                    let accName = String(body[..<idRange.lowerBound]).trimmingCharacters(in: .whitespaces).lowercased()
                    guard let pctRange = body.range(of: #"\b(\d{1,3})%"#, options: .regularExpression) else { continue }
                    let numStr = body[pctRange].replacingOccurrences(of: "%", with: "")
                    if let pct = Int(numStr) {
                        parsed[accName] = max(0, min(100, pct))
                    }
                }

                self.stateLock.lock()
                let changed = (parsed != self.batteryCache)
                self.batteryCache = parsed
                self.stateLock.unlock()

                if changed {
                    DispatchQueue.main.async {
                        self.refreshDevices()
                    }
                }
            } catch {
                // Ignore transient pmset errors
            }
        }
    }

    // MARK: - Companion HID Input Monitor (Keyboard/Consumer/Vendor Collections on Mouse)

    func retryInputMonitorIfNeeded() {
        if !inputMonitorPermitted {
            if let rl = inputRunLoop {
                CFRunLoopStop(rl)
                inputRunLoop = nil
            }
            inputThread = nil
            startInputMonitor()
        }
    }

    private func startInputMonitor() {
        guard inputThread == nil else { return }
        let thread = Thread { [weak self] in
            guard let self, let rl = CFRunLoopGetCurrent() else { return }
            self.inputRunLoop = rl

            let hidMgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
            IOHIDManagerSetDeviceMatching(hidMgr, nil)

            let ctx = Unmanaged.passUnretained(self).toOpaque()
            IOHIDManagerRegisterInputValueCallback(hidMgr, { context, _, _, value in
                guard let context else { return }
                let monitor = Unmanaged<HIDMonitor>.fromOpaque(context).takeUnretainedValue()
                monitor.handleInputValue(value)
            }, ctx)

            IOHIDManagerScheduleWithRunLoop(hidMgr, rl, CFRunLoopMode.defaultMode.rawValue)
            let openRet = IOHIDManagerOpen(hidMgr, IOOptionBits(kIOHIDOptionsTypeNone))
            self.inputManager = hidMgr
            self.inputMonitorPermitted = (openRet == kIOReturnSuccess)
            DispatchQueue.main.async {
                self.onInputStatusChanged?(openRet)
            }

            CFRunLoopRun()

            IOHIDManagerUnscheduleFromRunLoop(hidMgr, rl, CFRunLoopMode.defaultMode.rawValue)
            IOHIDManagerClose(hidMgr, IOOptionBits(kIOHIDOptionsTypeNone))
            self.inputManager = nil
        }
        thread.qualityOfService = QualityOfService.userInteractive
        thread.name = "com.amkette.xsflow.hidinput"
        self.inputThread = thread
        thread.start()
    }

    private func isExternalMouseCollection(_ device: IOHIDDevice) -> Bool {
        if isInternalTrackpadOrVirtual(device) { return false }

        let vid = intProp(device, kIOHIDVendorIDKey) ?? 0
        let pid = intProp(device, kIOHIDProductIDKey) ?? 0
        if vid == 0x05AC { return false }

        let rawName = (strProp(device, kIOHIDProductKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let manufacturer = (strProp(device, kIOHIDManufacturerKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let combined = "\(rawName) \(manufacturer)"

        if combined.contains("amkette")
            || combined.contains("amk")
            || combined.contains("xs series")
            || combined.contains("xs flow")
            || vid == 0x25A7
            || vid == 0x32C2 {
            return true
        }

        stateLock.lock()
        let vpidMatch = (vid != 0 || pid != 0) && knownMouseVPIDs.contains("\(vid):\(pid)")
        let vidMatch = vid != 0 && knownMouseVIDs.contains(vid) && !rawName.contains("keyboard")
        let nameMatch = !rawName.isEmpty && knownMouseNames.contains(rawName)
        stateLock.unlock()

        if vpidMatch || nameMatch || vidMatch {
            return true
        }
        return rawName.contains("mouse") && !rawName.contains("keyboard")
    }

    private func updateThumbToken(_ token: String, down: Bool, sourceLabel: String) {
        stateLock.lock()
        let wasEmpty = activeThumbTokens.isEmpty
        if down {
            activeThumbTokens.insert(token)
            lastMouseThumbSignalTime = CACurrentMediaTime()
        } else {
            activeThumbTokens.remove(token)
        }
        let isEmpty = activeThumbTokens.isEmpty
        stateLock.unlock()

        if wasEmpty && !isEmpty {
            onMouseThumbStateChanged?(true, sourceLabel)
        } else if !wasEmpty && isEmpty {
            onMouseThumbStateChanged?(false, sourceLabel)
        }
    }

    private func logHidDebug(_ msg: String) {
        let line = String(format: "%.3f %@\n", CACurrentMediaTime(), msg)
        let path = "/tmp/amkette-hid.log"
        if let data = line.data(using: .utf8) {
            if let fh = FileHandle(forWritingAtPath: path) {
                fh.seekToEndOfFile()
                fh.write(data)
                fh.closeFile()
            } else {
                FileManager.default.createFile(atPath: path, contents: data)
            }
        }
    }

    private func handleInputValue(_ value: IOHIDValue) {
        let element = IOHIDValueGetElement(value)
        let device = IOHIDElementGetDevice(element)
        guard isExternalMouseCollection(device) else { return }

        let usagePage = IOHIDElementGetUsagePage(element)
        let usage = IOHIDElementGetUsage(element)
        let intVal = IOHIDValueGetIntegerValue(value)

        if !(usagePage == 0x01 && (usage == 0x30 || usage == 0x31 || usage == 0x38)) && !(usagePage == 0x0C && usage == 0x0238) && !(usagePage == 0x09 && usage >= 1 && usage <= 5) {
            logHidDebug("HID up=0x\(String(usagePage, radix: 16)) u=0x\(String(usage, radix: 16)) val=\(intVal)")
        }

        // Keyboard / Keypad collection on the mouse (Win+D / Win+Tab / F11 / any firmware key)
        if usagePage == UInt32(kHIDPage_KeyboardOrKeypad) {
            if usage == 0 || usage == 0xFFFFFFFF { return }
            if usage == 0xE3 || usage == 0xE7 {
                // Left/Right GUI (Win / Command) modifier from mouse firmware
                let pressed = intVal != 0
                stateLock.lock()
                if pressed {
                    heldGuiUsages.insert(usage)
                    lastMouseThumbSignalTime = CACurrentMediaTime()
                } else {
                    heldGuiUsages.remove(usage)
                }
                let anyHeld = !heldGuiUsages.isEmpty
                stateLock.unlock()
                onMouseFirmwareModifierChanged?(anyHeld)
                return
            }

            if usage >= 0x04 && usage <= 0xDF {
                updateThumbToken(
                    "k:\(usage)",
                    down: intVal != 0,
                    sourceLabel: "Mouse HID Key 0x\(String(usage, radix: 16, uppercase: true))"
                )
            }
            return
        }

        // Extra Mouse Buttons (Button 6+ on usagePage 0x09)
        if usagePage == UInt32(kHIDPage_Button) {
            if usage != 0xFFFFFFFF && usage >= 6 {
                updateThumbToken(
                    "b:\(usage)",
                    down: intVal != 0,
                    sourceLabel: "Mouse HID Button \(usage)"
                )
            }
            return
        }

        // Consumer Control (0x0C, ReportID=3): supports both array selector (usage 0xFFFFFFFF -> intVal) and discrete elements
        if usagePage == UInt32(kHIDPage_Consumer) {
            if usage == 0x0238 || usage == 0x01 || usage == 0 { return }
            if usage == 0xFFFFFFFF {
                if intVal > 0 && intVal != 0x0238 {
                    updateThumbToken(
                        "c:arr",
                        down: true,
                        sourceLabel: "Mouse Consumer 0x\(String(intVal, radix: 16, uppercase: true))"
                    )
                } else if intVal == 0 {
                    updateThumbToken("c:arr", down: false, sourceLabel: "Mouse Consumer")
                }
            } else {
                updateThumbToken(
                    "c:\(usage)",
                    down: intVal != 0,
                    sourceLabel: "Mouse Consumer 0x\(String(usage, radix: 16, uppercase: true))"
                )
            }
            return
        }

        // System Control (0x01, ReportID=4, usages 0x80..0xAF)
        if usagePage == UInt32(kHIDPage_GenericDesktop) && usage >= 0x80 && usage <= 0xAF {
            updateThumbToken(
                "s:\(usage)",
                down: intVal != 0,
                sourceLabel: "Mouse System Control 0x\(String(usage, radix: 16, uppercase: true))"
            )
            return
        }

        // Vendor-defined button reports (0xFF00+)
        let elemType = IOHIDElementGetType(element)
        if usagePage >= 0xFF00 && usage != 0 && usage != 0xFFFFFFFF && elemType == kIOHIDElementTypeInput_Button {
            updateThumbToken(
                "v:\(usagePage):\(usage)",
                down: intVal != 0,
                sourceLabel: "Mouse Vendor 0x\(String(usagePage, radix: 16, uppercase: true)):0x\(String(usage, radix: 16, uppercase: true))"
            )
        }
    }
}
