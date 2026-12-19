# Release verification

Run these commands from the source directory on a Mac with Xcode and an active graphical session.

```sh
./scripts/swift test
./scripts/build
plutil -lint dist/SwapGuard.app/Contents/Info.plist
codesign --verify --strict dist/SwapGuard.app
./scripts/check-memory
```

## Physical memory budget

The acceptance threshold is strictly below **30,000,000 bytes**. The test measures the same optimized binary that runs from the menu bar. It samples current physical footprint and the kernel's lifetime high-water mark using proc_pid_rusage. The latter includes spikes between samples. RSS includes shared mappings and is measured separately by the smoke check.

The script prepares 30,240 chart samples and a day of five-minute process checkpoints in an isolated temporary directory. SwapGuard verifies it loaded at least 288 time buckets for the seven-day chart. It clicks the CoreSimulator card, opens the system details, filters processes, inspects its own command, visits the growth screen and opens Settings 12 times across four groups. It uses the actual controls, edits a threshold by keyboard and another by stepping, cancels, navigates back, closes the panel directly from Settings and checks the footprint again after closing. The run spans another scheduled poll. A nonzero exit means the budget was exceeded or the test did not complete.

Run `dist/SwapGuard.app/Contents/MacOS/SwapGuard --memory-test` for the same interactions with a fresh database. Neither path changes saved thresholds, grants notification permissions, registers a login item, signals processes, shuts down simulators or thins snapshots. The test suppresses report watching and notification delivery. A pass covers the exercised workflow. It cannot guarantee a fixed memory ceiling across all displays, process counts, macOS versions and uptimes.

## Functional checks

Unit tests use synthetic fixtures and temporary databases. Coverage includes binary-size parsing, compressor counters, identity reuse, rate windows, alert escalation, diagnostic report handling, retention, chart extrema, export, draft editing and explicit preference saves. The export test writes to a temporary folder. Destructive actions require separate, deliberate manual testing in an appropriate environment.

For a local comparison with the system tools, run `dist/SwapGuard.app/Contents/MacOS/SwapGuard --check`. Keep the output local because it includes the current process list.
