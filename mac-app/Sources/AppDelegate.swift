import Foundation
import AppKit
import WebKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, WKScriptMessageHandler, WKNavigationDelegate {
    private var window: NSWindow!
    private var webView: WKWebView!
    private var visualEffectView: NSVisualEffectView!
    private var statusItem: NSStatusItem!
    private var remapMenuItem: NSMenuItem!

    private var config = AppConfig.load()
    private let hidMonitor = HIDMonitor()
    private var eventEngine: EventEngine!
    private var lastDevices: [ConnectedMouseInfo] = []
    private var webReady = false
    private var allowTerminate = false
    private var lastWindowCloseTime: CFTimeInterval = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        ProcessInfo.processInfo.disableAutomaticTermination("Keep Amkette mouse remapping active in background")
        ProcessInfo.processInfo.disableSuddenTermination()

        setupAppMenu()
        setupStatusItem()
        setupWindowAndWebView()

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.allowTerminate = true
            }
        }

        eventEngine = EventEngine(config: config)
        eventEngine.onHidEvent = { [weak self] line in
            self?.pushJS("window.__nativeBridge && window.__nativeBridge.onHidEvent(\(self?.jsonString(line) ?? "\"\""))")
        }
        eventEngine.onPermissionChanged = { [weak self] _ in
            self?.pushPermissionState()
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.eventEngine.recheckPermissions()
                self?.hidMonitor.refreshAccessoryBatteryCacheAsync()
            }
        }

        hidMonitor.onDevicesChanged = { [weak self] devices in
            guard let self else { return }
            self.lastDevices = devices
            self.pushDeviceUpdate(devices)
        }
        hidMonitor.onMouseFirmwareModifierChanged = { [weak self] held in
            self?.eventEngine.setMouseFirmwareModifierHeld(held)
        }
        hidMonitor.onMouseThumbStateChanged = { [weak self] down, source in
            self?.eventEngine.handleDesktopPhysicalStateChanged(down: down, source: source)
        }
        hidMonitor.onInputStatusChanged = { [weak self] _ in
            DispatchQueue.main.async {
                self?.pushPermissionState()
            }
        }
        eventEngine.isMouseThumbActivityRecent = { [weak self] in
            self?.hidMonitor.isMouseThumbActivityRecent() ?? false
        }
        eventEngine.isHIDInputPermitted = { [weak self] in
            self?.hidMonitor.inputMonitorPermitted ?? false
        }
        eventEngine.onRecheckHID = { [weak self] in
            self?.hidMonitor.retryInputMonitorIfNeeded()
        }

        hidMonitor.start()
        eventEngine.start()
        loadUI()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if allowTerminate {
            eventEngine?.stop()
            hidMonitor.stop()
            return .terminateNow
        }

        // Allow system shutdown / restart / logout AppleEvents to terminate cleanly
        if let appleEvent = NSAppleEventManager.shared().currentAppleEvent,
           let reasonDesc = appleEvent.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason)) {
            let reason = reasonDesc.typeCodeValue
            let systemReasons: [OSType] = [
                OSType(kAELogOut),
                OSType(kAEReallyLogOut),
                OSType(kAERestart),
                OSType(kAEShutDown)
            ]
            if systemReasons.contains(reason) {
                allowTerminate = true
                eventEngine?.stop()
                hidMonitor.stop()
                return .terminateNow
            }
        }

        // Ignore external "Quit on Close" triggers (e.g. Vorssaint) and stay running cleanly in the menu bar
        hideToBackground()
        return .terminateCancel
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // Keep running cleanly in the menu bar + background so remappings continue working
        hideToBackground()
        return false
    }

    private func hideToBackground() {
        lastWindowCloseTime = CACurrentMediaTime()
        window?.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
    }

    private func setupAppMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Open Amkette XS Flow", action: #selector(showWindow), keyEquivalent: "o")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "Hide Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appMenu.addItem(withTitle: "Quit Amkette XS Flow", action: #selector(quitFromMenu), keyEquivalent: "q")
        appItem.submenu = appMenu

        // Enable standard Cmd+C / Cmd+V / Cmd+X / Cmd+A inside WebView inputs
        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu

        NSApp.mainMenu = mainMenu
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let btn = statusItem.button {
            if let img = NSImage(systemSymbolName: "computermouse.fill", accessibilityDescription: "Amkette XS Flow") {
                img.isTemplate = true
                btn.image = img
            } else {
                btn.title = "XS"
            }
        }
        let menu = NSMenu()
        menu.addItem(withTitle: "Open Amkette XS Flow", action: #selector(showWindow), keyEquivalent: "")
        remapMenuItem = NSMenuItem(
            title: config.remappingEnabled ? "Active: Remapping On" : "Paused: Remapping Off",
            action: #selector(toggleRemappingFromMenu),
            keyEquivalent: ""
        )
        menu.addItem(remapMenuItem)
        menu.addItem(withTitle: "Scan for Mouse", action: #selector(scanFromMenu), keyEquivalent: "")
        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: "Quit Background App", action: #selector(quitFromStatusBar), keyEquivalent: "")
        statusItem.menu = menu
    }

    @objc private func showWindow() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    @objc private func toggleRemappingFromMenu() {
        config.remappingEnabled.toggle()
        config.save()
        eventEngine.config = config
        remapMenuItem.title = config.remappingEnabled ? "Active: Remapping On" : "Paused: Remapping Off"
    }

    @objc private func scanFromMenu() {
        showWindow()
        let devices = hidMonitor.scanNow()
        pushDeviceUpdate(devices)
    }

    @objc private func quitFromMenu() {
        // Block automated Quit-on-Close triggers (AXPress or synthesized Cmd+Q immediately after closing window)
        let justClosed = (CACurrentMediaTime() - lastWindowCloseTime) < 1.5
        if !justClosed, let ev = NSApp.currentEvent, ev.type == .keyDown || ev.type == .leftMouseUp || ev.type == .leftMouseDown {
            allowTerminate = true
            eventEngine.stop()
            hidMonitor.stop()
            NSApp.terminate(nil)
        } else {
            hideToBackground()
        }
    }

    @objc private func quitFromStatusBar() {
        allowTerminate = true
        eventEngine.stop()
        hidMonitor.stop()
        NSApp.terminate(nil)
    }

    private func setupWindowAndWebView() {
        let rect = NSRect(x: 0, y: 0, width: 1060, height: 680)
        window = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.center()
        window.minSize = NSSize(width: 780, height: 600)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isOpaque = false
        window.backgroundColor = .clear
        window.isReleasedWhenClosed = false
        window.delegate = self
        applyWindowAppearance()

        visualEffectView = NSVisualEffectView(frame: rect)
        visualEffectView.autoresizingMask = [.width, .height]
        visualEffectView.blendingMode = .behindWindow
        visualEffectView.material = .underWindowBackground
        visualEffectView.state = .active

        let contentController = WKUserContentController()
        contentController.add(self, name: "nativeBridge")

        let wkConfig = WKWebViewConfiguration()
        wkConfig.websiteDataStore = .nonPersistent()
        wkConfig.userContentController = contentController
        wkConfig.preferences.setValue(true, forKey: "developerExtrasEnabled")

        webView = WKWebView(frame: rect, configuration: wkConfig)
        webView.autoresizingMask = [.width, .height]
        webView.setValue(false, forKey: "drawsBackground")
        webView.navigationDelegate = self

        visualEffectView.addSubview(webView)
        window.contentView = visualEffectView
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func applyWindowAppearance() {
        window?.appearance = NSAppearance(named: config.theme == "light" ? .aqua : .darkAqua)
    }

    private func loadUI() {
        if let url = Bundle.main.url(forResource: "index", withExtension: "html") {
            webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        } else {
            // Fallback for running unbundled binary directly in development
            let devPath = "/Users/ayan/Documents/Mouse App/mac-app/Resources/index.html"
            let url = URL(fileURLWithPath: devPath)
            webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        webReady = true
        sendInitialState()
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "nativeBridge",
              let dict = message.body as? [String: Any],
              let action = dict["action"] as? String else { return }

        switch action {
        case "ready":
            webReady = true
            sendInitialState()

        case "scanMouse":
            let devices = hidMonitor.scanNow()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                self?.pushDeviceUpdate(devices, explicitScan: true)
            }

        case "saveConfig":
            if let payload = dict["config"] as? [String: Any] {
                mergeConfig(payload)
            }

        case "requestPermissions":
            eventEngine.requestPermissions()

        case "recheckPermissions":
            eventEngine.recheckPermissions()

        case "openPrivacySettings":
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
            }

        case "openInputMonitoringSettings":
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
                NSWorkspace.shared.open(url)
            }

        case "relaunchApp":
            allowTerminate = true
            let appPath = Bundle.main.bundlePath
            let task = Process()
            task.launchPath = "/usr/bin/open"
            task.arguments = ["-n", appPath]
            try? task.run()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                NSApp.terminate(nil)
            }

        case "addAppPicker":
            openAddAppDialog()

        case "dragWindow":
            if let event = NSApp.currentEvent {
                window.performDrag(with: event)
            }

        case "forgetMouse":
            config.mouseAdded = false
            config.onboardCompleted = false
            config.save()
            eventEngine.config = config
            pushDeviceUpdate(hidMonitor.scanNow(), explicitScan: false)

        default:
            break
        }
    }

    private func mergeConfig(_ dict: [String: Any]) {
        if let v = dict["theme"] as? String {
            config.theme = v
            applyWindowAppearance()
        }
        if let v = dict["mouseAdded"] as? Bool { config.mouseAdded = v }
        if let v = dict["onboardCompleted"] as? Bool { config.onboardCompleted = v }
        if let v = dict["precisionBoost"] as? Bool { config.precisionBoost = v }
        if let v = dict["pointerSpeed"] as? Int { config.pointerSpeed = v }
        if let v = dict["vertDir"] as? String { config.vertDir = v }
        if let v = dict["smoothScroll"] as? Bool { config.smoothScroll = v }
        if let v = dict["thumbSpeed"] as? Int { config.thumbSpeed = v }
        if let v = dict["thumbDir"] as? String { config.thumbDir = v }
        if let v = dict["profile"] as? String { config.profile = v }
        if let profilesDict = dict["profiles"] as? [String: [String: String]] {
            config.profiles = profilesDict
        }
        if let customRaw = dict["customApps"] as? [[String: Any]] {
            var rebuilt: [CustomAppProfile] = []
            for item in customRaw {
                if let id = item["id"] as? String,
                   let name = item["name"] as? String,
                   let bid = item["bundleIdentifier"] as? String,
                   let mappings = item["mappings"] as? [String: String] {
                    rebuilt.append(CustomAppProfile(id: id, name: name, bundleIdentifier: bid, mappings: mappings))
                }
            }
            config.customApps = rebuilt
        }

        config.save()
        eventEngine.config = config
    }

    private func openAddAppDialog() {
        let panel = NSOpenPanel()
        panel.title = "Choose Application for Custom Mouse Profile"
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false

        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            let bundle = Bundle(url: url)
            let bid = bundle?.bundleIdentifier ?? ""
            let appName = url.deletingPathExtension().lastPathComponent
            let cleanId = "app_\(abs((bid.isEmpty ? appName : bid).hashValue))"
            let baseMappings = self.config.profiles["global"] ?? AppConfig.default.profiles["global"]!

            let custom = CustomAppProfile(id: cleanId, name: appName, bundleIdentifier: bid, mappings: baseMappings)
            if let existingIdx = self.config.customApps.firstIndex(where: { $0.bundleIdentifier == bid && !bid.isEmpty }) {
                self.config.customApps[existingIdx].name = appName
            } else {
                self.config.customApps.append(custom)
            }
            self.config.profile = custom.id
            self.config.save()
            self.eventEngine.config = self.config

            if let data = try? JSONEncoder().encode(custom),
               let json = String(data: data, encoding: .utf8) {
                self.pushJS("window.__nativeBridge && window.__nativeBridge.onAppAdded(\(json))")
            }
        }
    }

    private func sendInitialState() {
        guard webReady else { return }
        let encoder = JSONEncoder()
        let configJSON = (try? String(data: encoder.encode(config), encoding: .utf8)) ?? "{}"
        let devicesJSON = (try? String(data: encoder.encode(lastDevices), encoding: .utf8)) ?? "[]"
        let d = eventEngine.permissionDetails()
        pushJS("window.__nativeBridge && window.__nativeBridge.init({ config: \(configJSON), devices: \(devicesJSON), permissionsGranted: \(d.granted ? "true" : "false"), permissionDetails: { granted: \(d.granted), ax: \(d.ax), listen: \(d.listen), tapRunning: \(d.tapRunning), hidOpen: \(d.hidOpen), fullTap: \(d.fullTap) } })")
    }

    private func pushPermissionState() {
        guard webReady else { return }
        let d = eventEngine.permissionDetails()
        pushJS("window.__nativeBridge && window.__nativeBridge.onPermissionChanged({ granted: \(d.granted), ax: \(d.ax), listen: \(d.listen), tapRunning: \(d.tapRunning), hidOpen: \(d.hidOpen), fullTap: \(d.fullTap) })")
    }

    private func pushDeviceUpdate(_ devices: [ConnectedMouseInfo], explicitScan: Bool = false) {
        guard webReady else { return }
        let devicesJSON = (try? String(data: JSONEncoder().encode(devices), encoding: .utf8)) ?? "[]"
        pushJS("window.__nativeBridge && window.__nativeBridge.onDevicesChanged(\(devicesJSON), \(explicitScan ? "true" : "false"))")
    }

    private func pushJS(_ script: String) {
        DispatchQueue.main.async { [weak self] in
            self?.webView?.evaluateJavaScript(script, completionHandler: nil)
        }
    }

    private func jsonString(_ str: String) -> String {
        guard let data = try? JSONEncoder().encode(str),
              let out = String(data: data, encoding: .utf8) else {
            return "\"\""
        }
        return out
    }
}
