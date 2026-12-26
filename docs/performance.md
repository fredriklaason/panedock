# Measuring responsiveness

PaneDock receives workspace and Accessibility notifications. It queries apps independently, combines bursts of title changes and removes closed windows directly from notifications. During setup it checks for permission every 1.5 seconds. After authorization it uses bounded retries for slow launches and failed observer registration. Changing Spaces, waking the Mac or choosing **Refresh Windows** triggers a full scan.

## Run the probes

Build PaneDock first to create the `.build` directory. Run these checks individually with the installed bar visible, spare room for one more window button and no other window changes. The test app takes focus and closes only its own windows.

```sh
swiftc -O Scripts/MeasureWindows.swift -o .build/MeasureWindows
.build/MeasureWindows
swiftc -O Scripts/MeasureTitles.swift -o .build/MeasureTitles
.build/MeasureTitles "$(pgrep -x PaneDock)"
```

The first probe opens and closes 30 unpinned AppKit windows in one process with animations disabled. It samples WindowServer metadata on a separate queue. It measures both request-to-bar latency and the difference between the first observed change in window visibility and the first change in bar width. Zero means the two changes appeared in one sample. Negative means the bar changed first. These are estimates of window geometry timing, not physical display timestamps. The sample interval shows how much resolution the probe actually achieved.

The second probe changes its title 200 times at 20 Hz. Subtract the first cumulative CPU time from the second to get CPU cost during the changes and a 1.3-second settling period. For idle CPU, read `ps -p "$(pgrep -x PaneDock)" -o time=` twice, 90 seconds apart, without running either probe or interacting with the bar. Divide the increase in seconds by 90 and multiply by 100 for the percentage of one core.
