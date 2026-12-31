# Amkette XS Flow — Native macOS Mouse Companion

![macOS](https://img.shields.io/badge/macOS-13.0%2B%20Apple%20Silicon-000000?style=flat-square&logo=apple&logoColor=white)
![Swift](https://img.shields.io/badge/Swift-5%20(AppKit%20%2B%20IOKit%20%2B%20WebKit)-F05138?style=flat-square&logo=swift&logoColor=white)
![Theme](https://img.shields.io/badge/UI-Dark%20%26%20Light%20Glassmorphism-8b5cf6?style=flat-square)

A lightweight, native **macOS** companion app for the **Amkette XS Flow** mouse (and compatible HID mice), built in **Swift** using **AppKit**, **IOKit**, **CoreGraphics**, **ApplicationServices**, and **WKWebView** — with automatic device detection (2.4GHz USB dongle, Bluetooth, USB-C cable), per-app button remapping, smooth horizontal thumb-wheel scrolling, and battery telemetry.

---

## Download (v1.0.0)

Grab the standalone macOS Apple Silicon app from the **[v1.0.0 GitHub Release](https://github.com/AyanPrt43/Amkette-XS-Flow/releases/tag/v1.0.0)**:

| Platform | File | Size |
| --- | --- | --- |
| **macOS (Apple Silicon, macOS 13+)** | [`Amkette-XS-Flow-1.0.0-macOS-arm64.zip`](https://github.com/AyanPrt43/Amkette-XS-Flow/releases/download/v1.0.0/Amkette-XS-Flow-1.0.0-macOS-arm64.zip) | 3.0 MB |

> **Gatekeeper & Permissions:** Unzip, drag **Amkette XS Flow.app** into `/Applications`, and right-click → **Open** on first launch (ad-hoc signed). Grant **Accessibility** and **Bluetooth** permissions in *System Settings → Privacy & Security* to enable live button remapping and battery scanning.

---

## Live Screenshots

### Native macOS App — Auto-Detection & Scan Screen
![Amkette XS Flow Native App](docs/screenshots/desktop-app.png)

### Glassmorphism UI — Dark Theme
![Amkette XS Flow Dark Glass](docs/screenshots/desktop-dashboard-dark.png)

### Glassmorphism UI — Light Theme
![Amkette XS Flow Light Glass](docs/screenshots/desktop-dashboard-light.png)

---

## Key Features

- **Live HID Auto-Detection (`HIDMonitor.swift`):** Detects mice over **2.4GHz USB Dongle**, **Bluetooth**, or **USB-C Cable**, reading vendor/product IDs and battery percentage where reported.
- **Event Remapping Engine (`EventEngine.swift`):** Remap middle click, forward/back buttons, desktop/Mission Control button, and horizontal thumb-wheel scroll direction/speed.
- **Per-App Profiles (`Models.swift`):** Built-in presets for **Global**, **Chrome** (`⌘Click`, tab switching, `⌘L`), **Final Cut Pro** (Blade tool, timeline scrubbing, zoom, play/pause), and **Excel** (auto-scroll, sheet navigation), plus **custom app profiles** stored locally in `~/Library/Application Support/AmketteXSFlow/config.json`.
- **Precision & Smooth Scrolling:** Toggleable precision boost, pointer speed slider, vertical scroll direction, smooth scrolling, and adjustable thumb-wheel speed.
- **Dark & Light Glassmorphism UI:** Smooth dual-theme interface with interactive UI prototypes archived under `designs/`.

---

## Build from Source

Requires macOS 13+ (Apple Silicon) and Xcode Command Line Tools (`swiftc`).

```bash
git clone https://github.com/AyanPrt43/Amkette-XS-Flow.git
cd Amkette-XS-Flow
./mac-app/build.sh
open "Amkette XS Flow.app"
```

---

## Project Structure

```text
Amkette-XS-Flow/
├── mac-app/
│   ├── build.sh            # Compiles & ad-hoc signs Amkette XS Flow.app (arm64)
│   ├── Sources/
│   │   ├── main.swift
│   │   ├── AppDelegate.swift
│   │   ├── HIDMonitor.swift    # IOKit HID & Bluetooth detection + battery
│   │   ├── EventEngine.swift   # CoreGraphics / Accessibility event remapping
│   │   └── Models.swift        # AppConfig & per-app button profiles
│   └── Resources/
│       ├── Info.plist
│       ├── AppIcon.icns
│       └── index.html          # Glassmorphism WebKit UI
├── designs/                # Design iterations (Design-1, Design-2, Design-3, logi-glass)
├── docs/screenshots/       # Live screenshots
└── README.md
```

---

## Author

Built by **Ayan Pratap Sonker** ([@AyanPrt43](https://github.com/AyanPrt43)).
