<p align="center">
  <img src="docs/icon.png" width="120" height="120" alt="SwapGuard’s blue shield with a pulse line">
</p>
<h1 align="center">SwapGuard</h1>

<p align="center">
  <a href="LICENSE"><img src="docs/license.svg" alt="MIT License" width="92" height="22"></a>
</p>

<p align="center"><strong>Track swap and memory growth from the macOS menu bar.</strong></p>

<p align="center">
  <strong><a href="https://github.com/cgdev115/SwapGuard/releases/download/v1.0/SwapGuard-v1.0-arm64.dmg">Download SwapGuard v1.0 (build 3) for Apple Silicon</a></strong> ·
  <a href="https://github.com/cgdev115/SwapGuard/releases/tag/v1.0">Release notes</a> ·
  <a href="https://github.com/cgdev115/SwapGuard/releases/download/v1.0/SwapGuard-v1.0-arm64.dmg.sha256">SHA-256 checksum</a>
</p>

SwapGuard helps you investigate a Mac that slows down after days of uptime. Follow the swap and compression charts, find the process whose memory footprint grew fastest, then inspect its parent and command line. Monitoring is read-only. SwapGuard never terminates a process or removes a snapshot automatically.

**Apple Silicon** · **macOS 13+** · **Swift, SwiftUI and AppKit** · **No third-party dependencies**

[Installation](#installation) · [Build from source](#build-from-source) · [Investigate memory growth](#investigate-memory-growth) · [CoreSimulator](#reading-the-coresimulator-card) · [Alert thresholds](#alert-thresholds) · [Privacy](#privacy-and-local-storage) · [Testing](#testing)

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/dashboard-dark.png">
    <img src="docs/screenshots/dashboard-light.png" width="560" alt="SwapGuard dashboard showing 12.4 GB of swap, 24-hour trends and active UI tests with 5.3 GB of CoreSimulator footprint and 22.6 GB of RSS.">
  </picture>
  <br>
  <em>All screenshots use simulated system readings, processes and commands.</em>
</p>

## Installation

Requires an **Apple Silicon Mac running macOS 13 or later**. The DMG includes the compiled app. You do not need Xcode to run the monitor.

1. [Download the v1.0 DMG](https://github.com/cgdev115/SwapGuard/releases/download/v1.0/SwapGuard-v1.0-arm64.dmg) and open it in Finder.
2. Quit any running copy of SwapGuard. Drag **SwapGuard.app** onto the **Applications** shortcut in the disk image. Choose **Replace** if you're updating. Your thresholds and local history stay in place.
3. Eject the **SwapGuard** disk image, then open **SwapGuard** from Applications.

> [!IMPORTANT]
> **macOS may block the first launch.** This build uses ad hoc signing and has no Apple notarization. If macOS says it cannot verify the developer, dismiss the alert. Only if you trust the download, go to **System Settings → Privacy & Security**, find SwapGuard, choose **Open Anyway** and confirm. If macOS reports damage or malware, stop. See [Apple’s guidance for opening downloaded apps](https://support.apple.com/en-us/102445).

<details>
<summary>Verify the download with SHA-256 (optional)</summary>

Download the [checksum file](https://github.com/cgdev115/SwapGuard/releases/download/v1.0/SwapGuard-v1.0-arm64.dmg.sha256) alongside the DMG. If both files are in Downloads, run the following in Terminal.

```sh
cd "$HOME/Downloads"
shasum -a 256 -c SwapGuard-v1.0-arm64.dmg.sha256
```

Expect `SwapGuard-v1.0-arm64.dmg: OK`. If the checksum fails, discard the download.

</details>

### Set up the menu bar

Look for a colored dot and a swap reading such as `2.4G`. SwapGuard runs without a Dock icon. Click the reading to open the dashboard.

- Choose **Enable Alerts** to request macOS notifications. If you previously denied access, open **System Settings → Notifications → SwapGuard**.
- Turn on **Settings → Launch at Login** after installing the app in its permanent location. Approve the login item in System Settings if prompted.
- Edit the warning and critical limits in **Settings**, then choose **Save Thresholds**. Closing the panel discards unsaved threshold edits.

## Investigate memory growth

SwapGuard samples the system every 20 seconds. The menu bar shows the highest active severity in green, yellow or red. Process scans pause while the display sleeps.

1. **Check the trend.** Switch between **24h** and **7d** to compare swap used, compressed RAM and free disk space. Click the top readings for VM counters, load averages, uptime and local Time Machine snapshot count.
2. **Find the process.** Use **Top Memory Hogs** for the largest physical footprints or **Fastest Growing** for increases in MB/hour over 1, 6 or 24 hours. A dash means a reading or matching baseline is unavailable.
3. **Inspect the parent and arguments.** Filter **All Processes** by name, parent or PID. Select a row to see the command line, resident memory (RSS), physical footprint and growth over each interval.

The dashboard groups `bun`, `node`, CoreSimulator, Codex, Claude, ChatGPT and Google Drive. Each growth comparison matches both PID and process start time so a reused PID cannot inherit another process's history.

### Trace a growing Node.js process

In this example, eight `node` processes are running. **Fastest Growing** puts PID 4821 at the top. Its footprint grew by **1.5 GB in six hours**, averaging **256 MB per hour**. Select that row to see which script is running. Here, `npm run dev` started `index-worker.js` in watch mode.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/growth-dark.png">
    <img src="docs/screenshots/growth-light.png" width="390" alt="Fastest Growing ranks the Node.js worker first at 256 MB per hour, followed by bun at 104 MB per hour.">
  </picture>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/inspector-dark.png">
    <img src="docs/screenshots/inspector-light.png" width="390" alt="Process details for PID 4821 show a 3.2 GB footprint, 1.3 GB of RSS, growth over three intervals and the command that runs index-worker.js.">
  </picture>
</p>

> **Why compare footprint and RSS?** A process can retain a large memory allocation while macOS compresses its pages and its RSS falls. Footprint helps reveal that pattern. Sustained growth is a reason to investigate, but it cannot establish a leak or predict a kernel panic on its own.

### Reading the CoreSimulator card

In the dashboard above, 215 simulator processes report **22.6 GB of RSS** but only **5.3 GB of physical footprint**. RSS can count shared pages repeatedly. SwapGuard uses footprint for the simulator warning. When a process has no footprint reading, SwapGuard substitutes that process's RSS and labels the total as an estimate.

Click **CoreSimulator** to see processes in footprint order. Open **Details** to see how much counts toward the warning while a device is excluded.

| Activity | How SwapGuard handles it |
| --- | --- |
| **UI tests active** | A simulator app with a `-Runner` executable is present. The associated device's process tree remains visible and is excluded from the size warning. Other devices and host services still count. |
| **Settling** | The device gets a two-minute grace period after boot and after the last observed test runner. |
| **App running** | An installed simulator app is present. Its device counts toward the size limit after settling. |
| **Idle growth** | The same idle process gained at least 256 MB of footprint across three consecutive rising five-minute intervals. The warning identifies the process and PID for investigation. |

Test detection is a heuristic. A runner can remain open between tests, and a short test can finish between polls. Sleep, a sampling gap over 90 seconds or a process restart resets the idle growth check. System pressure, swap and disk alerts stay active throughout.

## Alert thresholds

| Reading | Warning | Critical |
| --- | ---: | ---: |
| Swap used | Above 8 GB | Above 20 GB |
| Swapfile count | Above 15 | Above 40 |
| Free space on the Data volume | Below 50 GB | Below 25 GB |
| macOS memory pressure | Warn | Critical |
| Individual `bun` or `node` process | Above 2 GB | — |
| CoreSimulator footprint | Above 4 GB outside UI tests and settling | — |
| Idle simulator process | At least 256 MB of sustained footprint growth over 15 minutes | — |

The dashboard uses binary units for MB and GB. Individual `bun` and `node` alerts use the larger of RSS and available physical footprint. Repeated alerts have a 30-minute cooldown by default. Escalations bypass it.

SwapGuard watches the system and user diagnostic report folders. New Jetsam and kernel panic reports trigger critical alerts. Two crashes of the same runtime (`node` or `bun`) within 15 minutes trigger a warning. A Jetsam report's largest process may differ from the process macOS terminated.

## Manual actions

| Action | Effect |
| --- | --- |
| **Export 24h** | Writes a timestamped folder containing `metrics.jsonl` and `processes.json` to the Desktop. |
| **Terminate Process** | Shows the command for confirmation, rechecks the process identity and sends `SIGTERM`. A process can ignore this request. |
| **Stop Simulators** | After confirmation, runs `xcrun simctl shutdown all`. Requires Xcode and also stops devices running tests. |
| **Thin Snapshots** | After confirmation, asks Time Machine to reclaim up to 50 GB. Local restore points can be permanently removed. |

## Privacy and local storage

SwapGuard has no telemetry or network requests. It stores seven days of system readings and the six largest processes per sample in `~/Library/Application Support/SwapGuard/metrics.db`. Five-minute process checkpoints support the growth comparisons. Time Machine snapshot counts refresh every 15 minutes.

Command lines are read on inspection and confirmation. They are excluded from history and exports. **Review exports and screenshots before sharing them.** Exports include process names and PIDs, and a command shown on screen may contain credentials. macOS can restrict access to some processes and reports.

## Build from source

You need an Apple Silicon Mac running macOS 13 or later, Git and Xcode with Swift 5.9 or newer. Open Xcode once to finish setup. The build uses the active Xcode toolchain.

```sh
git clone https://github.com/cgdev115/SwapGuard.git
cd SwapGuard
./scripts/build
```

The script compiles an optimized release, renders the shield icon, assembles `dist/SwapGuard.app` and verifies its signature. It uses ad hoc signing for local use by default. To use your own signing identity, set `SIGN_IDENTITY` before running the script.

### Install your local build

Quit any running copy of SwapGuard before updating. These commands install the app in your home folder without administrator privileges.

```sh
mkdir -p "$HOME/Applications"
ditto dist/SwapGuard.app "$HOME/Applications/SwapGuard.app"
open "$HOME/Applications/SwapGuard.app"
```

To try the app without installing it, run `open dist/SwapGuard.app` instead.

## Testing

Run these checks from the repository root. The memory test needs a logged-in graphical session.

```sh
./scripts/swift test
./scripts/build
./scripts/check-memory
```

The memory test loads seven days of synthetic chart history, exercises the dashboard and opens Settings 12 times. It fails if the kernel reports a lifetime peak physical footprint of 30,000,000 bytes or more. See [Verification.md](Verification.md) for the test scope and limitations.

The app uses Mach and libproc through a small C interface. SwiftUI bindings manage threshold edits, and the AppKit dashboard renders into a shared display buffer. The panel uses one backing pixel per point to limit graphics memory, so text may appear softer on Retina displays.

## License

SwapGuard is available under the [MIT License](LICENSE). Copyright © 2026 cgdev115.

The disk image includes `LICENSE.txt` beside the app. The installed copy keeps the same file in `SwapGuard.app/Contents/Resources/`.
