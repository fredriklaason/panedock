<p align="center">
  <img src="docs/images/panedock.png" width="104" height="104" alt="">
</p>

<h1 align="center">PaneDock</h1>

<p align="center"><strong>The ungrouped Dock for macOS.</strong></p>

<p align="center">macOS 14+ · Swift &amp; AppKit · <a href="LICENSE">MIT</a></p>

![PaneDock with three Finder windows. Projects is active between Downloads and Screenshots.](docs/images/windows.png)

Three Finder windows. You want **Projects**. Click **Projects**.

PaneDock is a native Mac dock that gives each window its own button. Bring one window forward while the others stay put.

## Make it yours

- **Drag windows into place.** PaneDock remembers your app layout. Windows of the same app follow their screen positions by default, so Chrome 1 is on the left and Chrome 2 is on the right.
- **Pin the apps you reach for.** Start with your existing Dock favorites. Right-click any app to pin it, open a new window, hide, close or quit — and drop files onto an icon to open them in that app. Running apps without visible windows stay reachable until you quit them.
- **Go compact.** Switch on **Icons Only** for numbered windows, optional **Frosted Glass**, and **Notification Badges** mirrored from the macOS Dock. Hover for the full title or middle-click a window to close it.
- **Docked flush at the bottom.** PaneDock sits cleanly against the bottom edge with rounded top corners, auto-hides for full-screen apps, fits maximized and full-height tiled windows directly above it, and can show on every display (or each display's own windows).

<p align="center">
  <img src="docs/images/icons.png" width="436" alt="Icons Only mode with three numbered Finder windows and the second one active">
</p>

## Try it

With Xcode installed, run these commands from the project folder.

```sh
Scripts/build.sh
open dist/PaneDock.app
```

1. Enable PaneDock in **System Settings → Privacy & Security → Accessibility**.
2. Open two Finder windows, put another app in front, then click just one Finder window in PaneDock.
3. Use the three-pane menu bar icon to adjust size, spacing, order and displays.

> [!IMPORTANT]
> By default, PaneDock hides the Apple Dock and resizes eligible maximized windows. The Dock briefly restarts. Turn either feature off in the menu bar. **Quit PaneDock** restores your previous Dock settings.

The quick build uses ad hoc signing by default. For everyday use, [install with a consistent signing identity](docs/guide.md#install-for-everyday-use) to keep Accessibility access across rebuilds.

## Under the hood

PaneDock listens for macOS window and workspace events with GPU-composited layers and deduplicated icons. Once authorized, it runs **no recurring window scan** (optional notification badges read Dock status labels on a coalesced low-priority timer). It reads window titles locally, never saves them, and needs no screen recording permission. There are no third-party package dependencies.

Some apps manage their own window order or expose only part of their window list. [See the guide](docs/guide.md) for window controls, limitations and recovery steps.

## Contribute

Found an app that behaves differently? A short set of steps with the app and macOS versions helps us reproduce it. See [Contributing](CONTRIBUTING.md) to run the tests, check focus behavior or measure responsiveness.
