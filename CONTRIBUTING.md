# Contributing to PaneDock

The quickest way to help is to find a window PaneDock handles poorly. Include the macOS and app versions, the order of the windows before the click and what happened afterward. Use example window names and redact private information.

## Work locally

Open `Package.swift` in Xcode or use a terminal from the repository root. You need macOS 14 or newer and a Swift 5.10 or newer toolchain. Some tests create AppKit panels and require a logged-in desktop with Finder running.

```sh
swift test
Scripts/build.sh
```

The build produces `dist/PaneDock.app`. Quit an existing copy before running a different build. Launching the app with Accessibility enabled can change Dock settings and resize windows. See the [user guide](docs/guide.md#what-changes-on-your-mac) for details.

## Where to start

| Change | Files in [Sources/PaneDock](Sources/PaneDock) |
| --- | --- |
| App lifecycle, settings and workspace notifications | `App.swift` |
| Accessibility reads, events and window selection | `WindowMonitor.swift`, `Windows.swift` |
| Buttons, spacing, hover labels and menus | `Bar.swift`, `Layout.swift`, `HoverLabel.swift`, `TileMenu.swift` |
| Pins and drag ordering | `PinnedApps.swift`, `AppOrder.swift`, `CustomOrder.swift` |
| Maximized windows and Apple Dock preferences | `WindowFitter.swift`, `SystemDock.swift` |

Keep Accessibility calls to other apps off the main thread. A stalled app should never hold up another app’s window updates. Prefer event notifications over recurring scans. Tests that change settings should use an isolated defaults suite.

## Before opening a pull request

Keep the change focused. Add a regression test for a bug fix and include the checks you ran. Run `swift test` and `Scripts/build.sh`. The macOS workflow runs these on pull requests and pushes to main. The following checks are local and depend on what changed.

### Window selection

Run `Scripts/check-focus.sh` on a quiet desktop. It briefly takes focus and opens three overlapping windows in two disposable processes. It checks stacking order, keyboard focus, minimized windows, closing one background window, rejecting a stale close action and quitting the other test app. The fixture operates on its own windows.

For a real app check, put two Finder windows behind a window from another app. Click the rear Finder window in PaneDock. It should get keyboard focus while the other Finder window stays behind the intervening app. Repeat with a minimized window.

### Signing

For signing or installation changes, [configure a development identity](docs/guide.md#install-for-everyday-use), build the app and run `Scripts/check-signing.sh dist/PaneDock.app`. The script changes the version of a temporary copy, signs it again and checks the original designated requirement. Keep certificates, keys and signing settings out of commits.

### Responsiveness

Run the [measurement probes](docs/performance.md) on the same Mac and layout before and after a performance change. Report sample counts, median and slow cases. Separate the time spent opening the window from the delay until its button appears.
