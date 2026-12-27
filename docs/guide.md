# Using PaneDock

[Back to the README](../README.md)

## Install for everyday use

The [quick build](../README.md#try-it) works without a signing certificate. A new ad hoc build may require Accessibility approval again. If you have an Apple Development identity, use the same one for each install.

Run the following from a Git checkout. Choose your signing identity from the first command and substitute its fingerprint in the second. Quit any running copy of PaneDock before installing.

```sh
security find-identity -v -p codesigning
git config --local panedock.signIdentity "<certificate fingerprint>"
Scripts/build.sh --install
open ~/Applications/PaneDock.app
```

The installer stages, signs and verifies the app before replacing the copy in `~/Applications`. Your signing key stays in Keychain. From a source archive without Git metadata, use `SIGN_IDENTITY="<certificate fingerprint>" Scripts/build.sh --install` instead.

## Switch windows

Click a window to raise it or restore it from the minimized state. Turn on **Click Active Window to Minimize** if you want a second click on the focused window to minimize it. Middle-click any window button to close it. A mint underline marks the active window. A white dot means an app is running, even if it has no visible windows (hidden, closed last window, or on another Space). Minimized windows have dimmed icons and gray dashes.

Hover over a button for its title and badge count. **Icons Only** numbers windows belonging to the same app. The labeled layout numbers windows with identical titles. Drag files from Finder onto any icon to open them in that app.

Right-click or Control-click for **New Window**, **Minimize**, **Close Window**, **Hide / Show**, **Quit** (Option-click for **Force Quit**), or pinning options. Close Window uses the selected window’s close button, so the app can ask you to save. Finder has no Quit command.

## Pins and order

PaneDock imports Finder and your Apple Dock favorites at launch, including macOS **Apps** (launched directly via Spotlight so Dock restarts never break it). Restart PaneDock to pick up changes to the Apple Dock. **Pinned Apps** lets you toggle those entries and see your own additions.

Choose **Pin to PaneDock** on a window to keep a launcher when its last window closes. **Unpin from PaneDock** on a window or launcher leaves open windows available. Running regular apps without visible windows keep their launch-order slot until terminated; background system agents are excluded. Pinning requires a launchable macOS app with a bundle identifier. These choices only affect PaneDock.

| App Order | What goes where |
| --- | --- |
| macOS Dock Order | Finder first, then enabled pins in Dock order. Extra windows sit beside their app. Unpinned apps follow in launch order. |
| Alphabetical | Launchers and open windows sort together by app name. |
| Launchers First | Apps without visible windows sit on the left. Open apps follow in launch order. |
| Custom | Drag an icon past a neighbor and release it to save your layout. Release away from the bar to cancel. |

**Order Windows by Position** is on by default. Windows of the same app fill that app’s slots from the leftmost display to the rightmost, even when the bar appears on only one display. A window spanning displays belongs to the one containing more of it. On each display, window centers sort left to right, then top to bottom. Moving a window updates its number after the drag ends. Switching tabs or focusing a window keeps the order. Minimized windows keep their last known position.

Turn off **Order Windows by Position** to arrange individual windows of the same app by hand. Each drag switches to **Custom**. You can switch to another mode and return to your saved layout. PaneDock saves an app identifier for each slot. After a restart, windows from the same app fill their slots from left to right. Apps without a bundle identifier keep their position for the session.

Use **Icon Size** for 24 to 60 point icons and **Spacing** for Tight, Standard or Roomy gaps. Switch on **Frosted Glass** for a translucent backdrop, **Show Notification Badges** to mirror Dock badges, **Show on All Displays** (with optional **Show Each Display’s Windows**), or **Launch at Login**. On a crowded bar, use the arrows or scroll horizontally/vertically over the bar to page through windows, and the ellipsis for more launchers.

## What changes on your Mac

**Hide macOS Dock** turns on auto-hide and sets a long reveal delay across displays. PaneDock saves the prior values and restarts the Dock to apply the change. It leaves your Apple Dock pins alone. Uncheck this option, hide the bar or quit PaneDock normally to restore the previous settings.

**Reserve Space for Maximized Windows** adjusts resizable maximized and full-height tiled windows (such as halves and thirds) on a display showing the bar so they sit directly above the bottom-docked shelf. Dialogs, minimized windows and native full-screen windows are skipped, and the bar auto-hides on displays with a full-screen window. A window may briefly overlap the bar before a resize settles. Apps that enforce minimum sizes can still overlap it.

**Accessibility** lets PaneDock read window metadata, raise and close individual windows, and change eligible window sizes. Preferences stay on the Mac and include pin names, app identifiers, app paths, layout settings and a backup of the two Dock settings. PaneDock does not store window titles or capture your screen.

## Troubleshooting

- **No bar after granting access.** Quit and reopen the same copy. If it still requests access, click **Show This Copy in Finder**, remove the old entry in Accessibility settings, drag in the current app and enable it.
- **Missing or stale window.** Choose **Refresh Windows**. Rapid title changes are batched for three seconds. Utility panels, windows on other Spaces and apps with incomplete Accessibility support can be absent.
- **A beep or extra windows came forward.** A beep means PaneDock could not complete or confirm the action. Apps can impose their own window ordering, particularly with dialogs and full-screen windows.
- **Apple Dock stayed hidden after a crash.** Reopen PaneDock and choose **Quit PaneDock** from the menu bar to restore the saved settings.

## Uninstall

Choose **Quit PaneDock** before deleting the app. Check that the Apple Dock behaves as before. Remove PaneDock from **System Settings → Privacy & Security → Accessibility** if desired.
