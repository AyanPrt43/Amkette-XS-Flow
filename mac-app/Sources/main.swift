import AppKit

@main
struct AmketteXSFlowApp {
    static func main() {
        let app = NSApplication.shared
        let delegate = MainActor.assumeIsolated { AppDelegate() }
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        app.run()
    }
}
