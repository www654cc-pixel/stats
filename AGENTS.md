# AGENTS.md

Personal fork of [exelban/stats](https://github.com/exelban/stats) (macOS menu bar
system monitor). Custom work is maintained on branch `master` (consolidated on
2026-09-04 from `feature/perf-optimizations`, which was deleted after the
fast-forward merge; `origin/master` now carries the full fork history),
rebased/re-applied on top of upstream releases (last base: post-v3.0.26,
upstream cb9317e2, merged 2026-11-13 on `merge/upstream-2026-11`). The user runs
this build daily on an Apple Silicon M5 MacBook, macOS 27, system language zh-Hans.

## Custom features (not in upstream)

All are part of the "Combined modules" single-icon dashboard: the menu bar collapses
to one icon (`CombinedModules_icon` store key) showing live system power; clicking it
opens a wide overview panel (`Popup` in `Stats/Views/CombinedView.swift`).

- **Dashboard vs upstream display picker**: upstream added a "Menu bar" picker
  (`CombinedModules_display`: widgets / app icon / bars / rings / dial). The
  fork's "Single icon" switch (`CombinedModules_icon`) takes precedence: while
  it is on, `CombinedView` shows the live power icon + overview panel and the
  picker, spacing, separator and "combined details" rows are hidden. The
  picker applies only when the switch is off. Popups are non-activating
  `NSPanel`s (upstream #3619); the dashboard panel is borderless.
- **Overview panel** (`Stats/Views/CombinedView.swift`): a single-page ~972 pt
  dashboard — top bar (title), six metric tiles, the power
  card beside the world clock, the calendar beside the 2x2 quota grid, and a
  full-width proxy card. No pages, no scrolling: everything is visible at once.
  The transparent borderless popup has no outer glass container: primary data
  surfaces use native `.regular` Liquid Glass, secondary controls use `.clear`,
  and a fixed 22 pt corner radius keeps the visual hierarchy consistent.
  Activity Monitor and Settings actions live in the power card header.
- **Power card** (`Stats/Views/PowerFlowPortal.swift`): the system-power hero —
  total watts, live charger input with the negotiated PD tier, battery level bar
  with health text in the column, and a CPU/GPU/display/other breakdown —
  alongside a charge-status chip and a lid sleep-avoidance toggle that only
  enables on external power (backed by the event-driven `StatsLidSleepGuard`
  helper binary in `LidSleepGuard/main.m`, using IOKit/kqueue instead of a
  polling shell script). The top CPU process sits in the battery caption's
  tooltip (via libproc `proc_pid_rusage`, not `top`).
- **Proxy panel** (`Stats/Views/ProxyPortal.swift`): mihomo REST API at
  `127.0.0.1:9090`, node switching, latency, live speed. Auto-hides when unreachable.
- **China holiday calendar** (`Stats/Views/ChinaHolidays.swift` +
  `CalendarPortal.swift`): the month grid marks statutory days off and shifted
  workdays from the State Council schedule — 放假 days get a red 休 badge (the
  festival name on the first day of the run), 补班 days a 班 one and a workday
  digit colour. The card's footer keeps a countdown to the next stretch of days
  off on the right ("距中秋节 13 天", "国庆节 剩 3 天" while it runs), looking
  into the next year when necessary and showing nothing while the schedule is
  unknown. The "今年假期" button opens a popover listing the current calendar
  year's holiday intervals that have not yet ended, including an interval
  already in progress; on 2026-11-23 that list is empty and does not include
  2027's 元旦. 2024-2027 are embedded in the binary; any other year is fetched
  on demand from the holiday-cn dataset (jsDelivr mirror, raw GitHub fallback)
  and cached in `~/Library/Application Support/Stats/china-holidays/`.
- **Cross-module snapshots**: modules expose latest values to the Stats app target via
  protocols in `Kit/module/portal.swift` (`CombinedCPUPortal`, `CombinedRAMPortal`,
  `CombinedSensorsPortal` + `PowerFlowReading`). The Stats app target does NOT link
  the SMC framework — SMC data must flow through the Sensors module portal.

## M5 / macOS 27 hardware quirks (measured on this machine)

- **IOReport "Energy Model" mJ channels are dead** (`CPU Energy`, `ECPU`, `PCPU`,
  `ANE`, `DRAM`, …): delta is 0 even under load. Only the nJ `GPU Energy` channel is
  live. Upstream's "CPU Power" sensor therefore reads 0 W on M5.
- **Workaround**: SMC supply rails, added as sensors in `Modules/Sensors/values.swift`:
  `PP0b` = CPU cluster rail ("CPU Rail"), `PP1b` = GPU rail ("GPU Rail"), `PBLR` =
  display backlight ("Display"). `PowerFlowPortal` falls back to the rail when the
  IOReport reading is < 0.05 W. `PHPC` ≈ whole compute complex (CPU+GPU+uncore) — too
  coarse for attribution. `PSTR` = system total, `PDTR` = DC-in (often reads 0).
- Battery: signed charge/discharge watts come from IOKit `Amperage` × `Voltage`
  (`PPBR`'s sign is unreliable). Health = `BatteryData.NominalChargeCapacity /
  DesignCapacity` (`AppleRawMaxCapacity` does not exist on M5). Charge-limit SMC keys
  (`CHWA`/`CH0B`/`CH0C`/`BCLM`) do not exist on M5 — charge control would need a
  privileged helper; deliberately not implemented.

## Build & install (no Apple Developer identity — ad-hoc signing)

```bash
xcodebuild build -project Stats.xcodeproj -scheme Stats -configuration Release \
  -derivedDataPath /tmp/StatsRelease \
  CODE_SIGN_IDENTITY="-" CODE_SIGN_STYLE=Manual PROVISIONING_PROFILE_SPECIFIER="" \
  CODE_SIGNING_REQUIRED=YES CODE_SIGNING_ALLOWED=YES
osascript -e 'quit app "Stats"'
rm -rf /Applications/Stats.app
cp -R /tmp/StatsRelease/Build/Products/Release/Stats.app /Applications/Stats.app
# WidgetsExtension crashes under ad-hoc signing (Team-ID library validation) — remove it:
rm -rf /Applications/Stats.app/Contents/PlugIns/WidgetsExtension.appex
codesign --force --deep --sign - /Applications/Stats.app
open /Applications/Stats.app
```

Enable the installed app at login through its own `SMAppService.mainApp` context:

```bash
osascript -e 'quit app "Stats"'
/Applications/Stats.app/Contents/MacOS/Stats --enable-launch-at-login >/tmp/stats-launch.log 2>&1 &
```

The same mechanism can be disabled with `--disable-launch-at-login`. Verify the
registration with `sfltool dumpbtm` and search for `eu.exelban.Stats` — at least
one `2.eu.exelban.Stats` item must show `Disposition: [enabled, ...]`. Repeated
reinstalls leave stale records: older ones may show `[disabled, ...]` (upstream's
official Team RP2S87B72W signature) alongside the operative ad-hoc one, and BTM
marks a freshly-registered duplicate as disabled when an enabled record already
exists — that is expected; what matters is that one enabled record for
`/Applications/Stats.app` exists.

**Pitfall — duplicate menu bar icons**: two Stats *processes* means two login
mechanisms are both firing. SMAppService is the only supported one. A hand-made
legacy LaunchAgent (`~/Library/LaunchAgents/eu.exelban.Stats.launcher.plist`,
created 2026-07-22 during debugging) caused duplicates after every login/wake;
it was disabled 2026-07-29 (renamed to `.disabled`). If duplicates reappear,
check `launchctl list | grep -i stats` for anything besides the
`application.eu.exelban.Stats.*` entry.

Build-only check: same command with `-configuration Debug CODE_SIGNING_ALLOWED=NO
CODE_SIGNING_REQUIRED=NO`. The built-in updater is disabled on this machine
(`update-interval = Never`) because an official update would overwrite the fork.

## Conventions

- Commit style: conventional (`feat:`, `fix(Module):`), English.
- New source files must be registered in `Stats.xcodeproj/project.pbxproj` (follow the
  `ProxyPortal.swift` entries as a template for the four required sections).
- User-facing strings go through `localizedString()`; add keys to at least
  `en.lproj` and `zh-Hans.lproj` `Localizable.strings` (the user sees zh-Hans).
