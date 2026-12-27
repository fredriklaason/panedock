# Measuring responsiveness

PaneDock receives workspace and Accessibility notifications. It queries apps independently and removes closed windows directly from notifications. During setup it checks for permission every 1.5 seconds. After authorization it uses bounded retries for slow launches and failed observer registration.

When an app reports a new window, PaneDock checks its Accessibility subrole off the main thread. Only standard windows and dialogs can get an early button. This keeps temporary panels from resizing the bar while still letting real windows appear before PaneDock finishes reading sibling windows. Finder, Siri and Spotlight wait for the full window list to filter Quick Look and the Apps grid. PaneDock confirms that a window is still present before acting on an early click or close. Apps without usable creation events still use normal discovery.

Title notifications are batched per app for three seconds. PaneDock reads only the changed titles on a separate queue. In Icons Only mode this updates the hover label and accessibility text without repainting the icon. Opening, closing and focusing windows bypass the title delay. If an app misses a window notification, title changes alone won't rediscover that window. The next refresh of that app can pick it up. Changing Spaces, waking the Mac or choosing **Refresh Windows** triggers a full scan.

Click feedback fades on the button’s layer while PaneDock sends the action. The button keeps its position and the active underline follows confirmed focus. Small pointer movements are allowed during a click. Reordering starts only on a drag event.

If a window detail request times out while the app still lists the window, PaneDock keeps its previous button and retries that app once after 350 ms. A newer refresh supersedes the retry. Cached frames can keep windows in order, but PaneDock waits for fresh geometry before resizing them. A close notification or a window missing from the list still removes the button immediately.

## Run the probes

Build PaneDock first to create the `.build` directory. Run these checks individually with the installed bar visible, spare room for one more window button (five for the multi-window opening probe) and no other window changes. The test app takes focus and closes only its own windows.

```sh
swiftc -O Scripts/MeasureWindows.swift -o .build/MeasureWindows
.build/MeasureWindows
.build/MeasureWindows --many
swiftc -O Scripts/MeasureTitles.swift -o .build/MeasureTitles
.build/MeasureTitles "$(pgrep -x PaneDock)"
.build/MeasureTitles "$(pgrep -x PaneDock)" --many
```

The first probe opens and closes 30 unpinned AppKit windows in one process with animations disabled. With `--many`, it keeps four sibling windows open and adds a 4 ms delay to each sibling’s Accessibility title response. This simulates a slow app. It samples WindowServer metadata on a separate queue. It measures both request-to-bar latency and the difference between the first observed change in window visibility and the first change in bar width. Zero means the two changes appeared in one sample. Negative means the bar changed first. These are estimates of window geometry timing, not physical display timestamps. The sample interval shows how much resolution the probe actually achieved.

The title probe changes one window's title 200 times at 20 Hz. With `--many`, it opens 12 background windows and changes one title 600 times at the same rate. The probe prints PaneDock's CPU time for each 100 changes and a total that includes a 3.3-second settling period. It also counts Accessibility title reads per window, with the changing window first. Compare the same mode across builds. Other apps can affect CPU time, and other Accessibility clients can read the test windows too.

For idle CPU, read `ps -p "$(pgrep -x PaneDock)" -o time=` twice, 90 seconds apart, without running either probe or interacting with the bar. Divide the increase in seconds by 90 and multiply by 100 for the percentage of one core.

## Measure memory

Run this probe alongside the installed app. It samples memory from a separate process for the requested number of seconds.

```sh
swiftc -O Scripts/MeasureMemory.swift -o .build/MeasureMemory
.build/MeasureMemory "$(pgrep -x PaneDock)" 60
```

Compare physical footprint after the same sequence of actions on each build. Include opening the settings menu, hovering over icons and switching windows. Resident memory also counts pages macOS can reclaim or share. The lifetime peak goes back to app launch, so a peak already present in the first sample may predate the test. The probe checks every 50 ms and prints once a second and whenever it sees a new peak. A short spike can end between samples.
