import Foundation

struct CustomAppProfile: Codable, Equatable {
    var id: String
    var name: String
    var bundleIdentifier: String
    var mappings: [String: String]
}

struct ConnectedMouseInfo: Codable, Equatable {
    var name: String
    var transport: String       // "USB Dongle (2.4GHz)" | "Bluetooth" | "USB-C Cable"
    var vendorID: Int
    var productID: Int
    var batteryPercent: Int?
    var isAmkette: Bool
}

struct AppConfig: Codable {
    var theme: String
    var mouseAdded: Bool
    var onboardCompleted: Bool
    var remappingEnabled: Bool
    var precisionBoost: Bool
    var pointerSpeed: Int
    var vertDir: String
    var smoothScroll: Bool
    var thumbSpeed: Int
    var thumbDir: String
    var profile: String
    var profiles: [String: [String: String]]
    var customApps: [CustomAppProfile]

    static let `default` = AppConfig(
        theme: "dark",
        mouseAdded: false,
        onboardCompleted: false,
        remappingEnabled: true,
        precisionBoost: true,
        pointerSpeed: 50,
        vertDir: "Standard",
        smoothScroll: true,
        thumbSpeed: 140,
        thumbDir: "Default",
        profile: "global",
        profiles: [
            "global": [
                "middle": "New Tab",
                "switch": "2.4GHz / BT 1–3",
                "dpi": "400–3200 DPI",
                "forward": "Forward",
                "back": "Back",
                "desktop": "Mission Control",
                "sidescroll": "Horizontal scroll"
            ],
            "chrome": [
                "middle": "New Tab (⌘Click)",
                "switch": "2.4GHz / BT 1–3",
                "dpi": "400–3200 DPI",
                "forward": "Forward (⌘])",
                "back": "Back (⌘[)",
                "desktop": "Address Bar (⌘L)",
                "sidescroll": "Navigate between tabs"
            ],
            "fcp": [
                "middle": "Blade Tool (B)",
                "switch": "2.4GHz / BT 1–3",
                "dpi": "400–3200 DPI",
                "forward": "Zoom In (⌘+)",
                "back": "Zoom Out (⌘-)",
                "desktop": "Play / Pause",
                "sidescroll": "Scrub Timeline"
            ],
            "excel": [
                "middle": "Auto-Scroll",
                "switch": "2.4GHz / BT 1–3",
                "dpi": "400–3200 DPI",
                "forward": "Next Sheet",
                "back": "Prev Sheet",
                "desktop": "Show Desktop",
                "sidescroll": "Horizontal scroll"
            ]
        ],
        customApps: []
    )

    static var configURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("AmketteXSFlow", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("config.json")
    }

    static func load() -> AppConfig {
        guard let data = try? Data(contentsOf: configURL),
              let decoded = try? JSONDecoder().decode(AppConfig.self, from: data) else {
            return .default
        }
        return decoded
    }

    func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(self) {
            try? data.write(to: AppConfig.configURL, options: .atomic)
        }
    }
}
