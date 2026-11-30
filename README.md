<div align="center">

<img src="App/Assets.xcassets/AppIcon.appiconset/icon_128x128@2x.png" width="128" height="128" alt="SOS Mac app icon">

# SOS Mac

**Clean your Mac without losing a file you meant to keep.**

A native macOS cleaner. Every delete goes to the Trash, and no number on screen is made up.

[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-111827?logo=apple&logoColor=white)](#requirements)
[![Swift 6](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)](https://www.swift.org)
[![CI](https://github.com/phuongddx/sos-mac/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/phuongddx/sos-mac/actions/workflows/ci.yml)

<br>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/readme/dark-dashboard.png">
  <img src="docs/readme/light-dashboard.png" width="880" alt="SOS Mac dashboard: Smart Care, disk usage and every module, grouped into Clean, Manage, Speed and Protect">
</picture>

<sub>All screenshots use the app's built-in sample data. No real files, paths or apps are shown.</sub>

</div>

## How it's different

- **Everything goes to the Trash.** The only delete in the app is one call to `FileManager.trashItem(at:)` in [`Cleaner.swift`](Packages/CleanCore/Sources/CleanCore/Protocols/Cleaner.swift). There is no `removeItem` anywhere else, so anything you clean can be put back from the Trash. Protection quarantines threats in a folder you can restore from. It never deletes them.
- **No fake numbers.** If macOS doesn't provide a value through a public API, SOS Mac shows nothing for it. It doesn't estimate GPU load, read undocumented SMC sensors or invent a "health score". Folders that haven't been measured yet are shown as "at least".
- **You see everything first.** Scans never change anything. Nothing moves until you confirm, you can review and uncheck any item, and the copy of a duplicate it recommends keeping can't be selected.

## Features

| | Module | What it does |
|---|---|---|
| | **Dashboard** | Disk usage, live system readings and a way into every module |
| | **Smart Care** | Runs Junk & Cache, Duplicate Finder and a health check in one pass |
| **Clean** | **Junk & Cache** | Finds app caches, cache folders in Application Support and logs older than 7 days, from an explicit allowlist of locations |
| | **Duplicate Finder** | Exact copies (by content hash) and similar images (perceptual hash). Keeps the newest copy by date modified |
| | **Space Lens** | A treemap of what fills your disk, by folder or by type, that updates live while it's open |
| | **Cloud Cleanup** | Duplicates in local iCloud Drive files. Google Drive, Dropbox and OneDrive are in the engine but not set up in the app yet |
| **Manage** | **Uninstaller** | Removes an app together with its preferences, caches, logs and saved state |
| | **Updater** | Checks your installed apps' update feeds. Read-only: it never installs or changes anything |
| **Speed** | **Performance** | Live CPU, memory, load average and thermal state, plus a menu bar widget |
| **Protect** | **Protection** | Checks files against known threat hashes, with a built-in YARA engine (no rule set is bundled yet). Quarantine can be undone |

### Screenshots

<table>
  <tr>
    <td width="50%"><img src="docs/readme/dark-smartcare.png" alt="Smart Care results: junk and duplicate totals with a health check"><br><sub><b>Smart Care</b> shows junk, duplicates and a health check after one scan</sub></td>
    <td width="50%"><img src="docs/readme/dark-spacelens.png" alt="Space Lens treemap of a sample home folder"><br><sub><b>Space Lens</b> shows each folder sized by area, with a cleanup list</sub></td>
  </tr>
  <tr>
    <td><img src="docs/readme/dark-duplicates.png" alt="Duplicate Finder review with the newest copy marked Keep"><br><sub><b>Duplicate Finder</b> locks the newest copy as Keep</sub></td>
    <td><img src="docs/readme/dark-uninstaller.png" alt="Uninstaller review listing an app and its leftover files"><br><sub><b>Uninstaller</b> lists the app and every file it left behind</sub></td>
  </tr>
  <tr>
    <td><img src="docs/readme/dark-performance.png" alt="Performance screen with live CPU, memory and load average"><br><sub><b>Performance</b> shows readings exactly as macOS reports them</sub></td>
    <td><img src="docs/readme/dark-protection.png" alt="Protection results showing one known threat and two quarantined items"><br><sub><b>Protection</b> finds threats and quarantines them without deleting</sub></td>
  </tr>
</table>

Every screen in every state, in dark and light: [`docs/redesign/galleries`](docs/redesign/galleries/README.md).

## Two builds

SOS Mac builds from one source tree in two versions:

| | Direct download (DMG) | Mac App Store |
|---|---|---|
| Scheme | `SOSMac` | `SOSMacMAS` |
| Sandbox | Off. A privileged helper runs the few tasks that need root | On. You choose which folders it can access |
| System caches (`/Library/Caches`) | ✓ (via the helper) | — |
| Free up RAM, Flush DNS | ✓ (via the helper) | — |
| Cloud Cleanup | ✓ | — (not in v1) |
| Protection | Hash check + YARA engine, 6 locations | Built-in list of known threat hashes, 4 locations in your home folder |
| Purchases | License key (Paddle, not live yet) | StoreKit 2 |

Everything else is the same in both builds. The full list is in [`docs/mas/target.md`](docs/mas/target.md).

## Pricing

Scanning is free. Cleaning needs **SOS Mac Pro**: $29.99 once, or $19.99 a year. How it works: [`docs/mas/paywall.md`](docs/mas/paywall.md).

## Install

> [!NOTE]
> There is no public release yet. A Mac App Store version is coming soon, and the DMG download will come after it. Until then, build from source.

## Requirements

- macOS 14 Sonoma or later
- A Mac with Apple Silicon. Intel isn't supported yet, because Homebrew's `libyara` is arm64-only

## Build from source

You need Xcode with the macOS 27 SDK (CI uses Xcode 27), [XcodeGen](https://github.com/yonaskolb/XcodeGen) and [YARA](https://virustotal.github.io/yara/).

```bash
brew install xcodegen yara

# Generate the Xcode project. project.yml is the source of truth;
# regenerate after adding, removing or renaming files.
xcodegen generate

# Build the direct-download app, and the App Store app
xcodebuild build -scheme SOSMac    -configuration Debug
xcodebuild build -scheme SOSMacMAS -configuration Debug

# Test the engine (Swift Testing) and the app
(cd Packages/CleanCore && swift test)
xcodebuild test -scheme SOSMac -configuration Debug -destination 'platform=macOS'
```

You can also run `open SOSMac.xcodeproj` after generating. YARA and its dependencies are linked statically, so the app never loads Homebrew libraries at launch. [`Scripts/verify-gate.sh`](Scripts/verify-gate.sh) checks this before merge.

## Architecture

```
App/              SwiftUI app: one folder per module in Features/, shared UI in DesignSystem/
MenuBarHelper/    Menu bar widget, a separate embedded app
PrivilegedHelper/ Root XPC daemon (direct-download build only) with a fixed, validated set of operations
Packages/
  CleanCore/      The engine: scanners, cleaners, models. No UI dependencies
  TreemapKit/     Treemap layout for Space Lens, pure geometry
project.yml       XcodeGen manifest
```

- Each module has a `Scanner` in CleanCore. Anything that deletes goes through `Cleaner`, which only moves files to the Trash.
- Each screen's view model is a `Phase` state machine (for example `idle → scanning → results → review → cleaning → done`), and its view is built from the shared design system.
- The app never calls `sysctl`, IOKit or `Process` directly. All of that goes through CleanCore.

More detail: [`docs/system-architecture.md`](docs/system-architecture.md) · [`docs/code-standards.md`](docs/code-standards.md) · [`docs/codebase-summary.md`](docs/codebase-summary.md) · [`docs/project-roadmap.md`](docs/project-roadmap.md)

## CI

[GitHub Actions](.github/workflows/ci.yml) runs on every pull request and every push to `main`. It builds both schemes, checks that the App Store build has the App Sandbox entitlement, and runs the app tests and the CleanCore tests.

## License

Copyright © 2026 Next Labs. All rights reserved. There is no open-source license yet.
