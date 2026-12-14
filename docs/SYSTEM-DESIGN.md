# RamClean — System Design

RamClean is a native SwiftUI Mac app with a menu bar item, one main window and a Settings window. All of its logic lives in a Swift package, **RamCleanCore**, which has no UI code, so it can be tested with `swift test`. The app target is a thin layer on top: AppKit and SwiftUI, notifications, and the timer.

## Architecture

```mermaid
flowchart TB
    subgraph App["RamClean.app (App/)"]
        UI["SwiftUI views<br/>MainView · MenuBarView · SettingsView · FeedbackView"]
        AM["AppModel<br/>(MainActor, timer, workspace observers)"]
        NT["Notifier<br/>(UNUserNotificationCenter)"]
        UP["Updater<br/>(Sparkle 2)"]
    end
    subgraph Core["RamCleanCore (Swift package)"]
        PS["ProcessSampler<br/>libproc: memory footprint, CPU, TTY"]
        SS["SystemSampler<br/>vm stats, pressure, swap, CPU, disk"]
        AA["AudioActivity<br/>Core Audio process list"]
        GR["AppGrouper<br/>processes → apps (+ hosted terminal work)"]
        HS["HabitStore<br/>habits.json · events.jsonl"]
        PR["ProtectionRules"]
        FV["FeatureVector + HeuristicScorer"]
        DM["DeadweightModel<br/>Core ML scoring · training.jsonl"]
        TR["RamClean Trainer (own process)<br/>Create ML boosted trees → model.mlmodelc"]
        AS["Assessor + SuggestionPolicy + CPUHistory"]
        DS["DiskScanner<br/>caches · stale builds · unused apps ·<br/>old downloads · large files · Trash"]
        TM["ThresholdMonitor + AlertRecommender"]
        AC["AutoCleanPolicy + AutoCleanSummary"]
        LI["Licensing + LemonSqueezyClient<br/>trial clock · licence · ProductConfig"]
    end
    AM --> PS & SS & AA
    PS --> GR --> AS
    AA --> AS
    HS --> AS
    AS --> PR & FV & DM
    AM --> AS
    AM --> NT
    NT -- "Quit / Keep / Always keep / Force Quit" --> AM
    AM -- answers --> DM & HS
    DM -- "starts to train, loads what it saved" --> TR
    UI <--> AM
    AM -- "every sample" --> TM
    TM -- "alert: what to quit / clear / move" --> NT
    AM -- "every sample, if turned on" --> AC
    AC -- "quit idle deadweight · trash old build folders" --> AM
    AM -- "Disk bar clicked or disk alert" --> DS
    DS -- "items found so far" --> AM
    NSW["NSWorkspace<br/>activate · launch · terminate"] --> AM
    AM -- "before quit / trash / learn" --> LI
    LI -- "activate · validate · deactivate" --> LS[("Lemon Squeezy<br/>License API")]
    UP -- "appcast" --> FEED[("Update feed<br/>on the website")]
```

## Components

| Component | Job |
|---|---|
| `ProcessSampler` | Lists every PID with `proc_listallpids`. For each one it reads `proc_pidinfo` (parent, uid, name, whether it has a terminal) and `proc_pid_rusage` (physical footprint, the same "Memory" number Activity Monitor shows; CPU time). CPU % is the CPU-time delta between samples. Processes owned by other users can't be read and are skipped. |
| `SystemSampler` | Memory used (app + wired + compressed, matching Activity Monitor), `kern.memorystatus_vm_pressure_level`, `vm.swapusage`, total CPU from host tick deltas, and free disk as `DiskFreeTracker` keeps it: `volumeAvailableCapacityForImportantUsage` (what Finder shows, ~22 ms of CPU) every 5 minutes, moved in between by the change in `statfs` free space (under 0.1 ms). |
| `AudioActivity` | Reads Core Audio's process objects (macOS 14+) and returns the PIDs currently playing audio. |
| `ActiveWork` | The active-work check, run once per sample on the sampling queue. Walks each app's process tree (its own processes and everything started under them) and calls it busy when a build tool there is working (compilers, `swift-frontend`, `xcodebuild`, `cargo`, `node` and the like at ≥ 10% CPU, or `docker-buildx` at any CPU), when a `claude` process in it has a child at ≥ 3% CPU, when it plays audio (Core Audio, plus `audio-out` power assertions, read straight from the power manager with `IOPMCopyAssertionsByProcess`, the list `pmset -g assertions` prints), or when it holds a sleep-prevention assertion. `ActiveWorkTracker` keeps an app busy for 2 minutes after the last sign, so the gaps between compile steps or songs don't count. |
| `AppGrouper` | Folds helpers into their app using the outermost `.app` in the executable path (every "Chrome Helper" becomes Chrome). Classifies each group as a Dock app, menu bar app, command-line tool or background process. For each non-shell terminal process (e.g. `claude`), it walks up the parent chain to the app hosting it (Terminal, iTerm, VS Code…) and records it as hosted work. |
| `HabitStore` | The habit log. It records time each app spends in front, per day, launches, when each app was last active, and your answer counts. It also appends a JSON-lines event diary. `habits.json` is written at most every 5 minutes (`saveEvery`), on the next check after an answer, and when RamClean quits or the Mac sleeps. Each check works out the 14 day keys once (`recentDays`) and passes them to `stats(for:now:days:)`. |
| `ProtectionRules` | Hard "never suggest" rules, checked before any score (see below). |
| `FeatureVector` | Twelve numbers plus the app ID describing an app at one moment: memory, average CPU, minutes idle, foreground minutes today, average per day over 14 days, days used out of 14, launches in 7 days, hour, weekend, playing audio, times kept, times quit. |
| `HeuristicScorer` | Rule-of-thumb deadweight score from 0 to 1. Idleness raises it (on a log scale from 15 minutes to 6 hours); daily use and many days used lower it; audio lowers it; your past answers about the app pull it toward them. |
| `DeadweightModel` | Keeps the answers (`training.jsonl`), loads the saved compiled model (`model.mlmodelc` + `model.json`, only if trained on exactly the current answers) and returns the probability of "deadweight" through Core ML. `train(helper:)` starts RamClean Trainer, waits (5-minute limit) and reloads. It doesn't link Create ML. |
| `Trainer` (RamCleanTraining) and RamClean Trainer | Create ML `MLBoostedTreeClassifier` (depth 4, 40 iterations) fitted on the answers plus their `_other` copies, compiled and saved through `DeadweightModel.saveTrained`. Runs only in the RamClean Trainer helper (bundled in `Contents/MacOS`) and in tests: Create ML keeps ~10 MB and 19 worker threads, one waking every 100 ms, for the life of any process that trains. |
| `Assessor` | For each group: features, protection, score, then a verdict of `protected(reason)`, `deadweight` or `keep`. |
| `SuggestionPolicy` | Decides whether to notify now, and about which app (the largest memory × score that passes the thresholds and cooldowns). |
| `CPUHistory` | Rolling average over the last 12 samples, so a single spike doesn't count as "busy". |
| `DiskScanner` | Read-only scan for space you could free. It measures a fixed list of rebuildable developer and tool caches, every child of `~/Library/Caches` over 500 MB and of `~/.cache` over 200 MB, simulators whose runtime is gone (`xcrun simctl list devices unavailable`), stale `node_modules` (up to `maxNodeModulesDepth` folders deep), files of 1 GB or more in your home folder (skipping `~/Library`, hidden folders, inside app bundles, and anything already listed), and the Trash. Each item gets a reason, an optional caution, a last-modified date, and either a "can trash" flag or the tool's own cleanup command. It reports items as each step finishes. |
| `DiskScanner` (stale and active rules) | Also finds build and dependency folders in code projects (found by marker files like `package.json` or `Cargo.toml`) with no changes for `activeDays` (30), apps in `/Applications` not opened in `staleDays` (90) by Spotlight's `kMDItemLastUsedDate`, and old big things in `~/Downloads`. Anything touched within `activeDays` counts as live work and is skipped: projects, build folders written to recently, and files opened or changed recently. Large files not opened in `staleDays` are tagged to move off the Mac. |
| Scan speed | Large files, code projects and `node_modules` come from one **home index**: **Spotlight** (`MDQuery`: `kMDItemFSSize ≥ 1 GB`, project marker file names, `node_modules`; three queries at once) when it's indexing the home folder, checked first by asking for `Desktop`, `Documents`, `Downloads` or `Library` (with indexing off Spotlight answers every query with nothing rather than failing). Otherwise one **walk** of the home folder finds all three in a single pass. **Independent steps run at the same time** (caches, unused apps, old downloads, Trash, simulators, and the home index followed by the build-folder check), and only large files wait for the rest. Old projects are checked in parallel, and one bulk read of each project folder rules out the ~85% with no build folder before any dates or git files are read. Folders are read with **`getattrlistbulk`**, one call per batch of directory entries, by **`walkFolders`**: a fixed pool of workers (one per core) sharing one list of folders still to read, each reusing one buffer. Folder sizes go through the same pool, every tree at once, so one huge tree is spread across all workers; files fall back to fts. **`ScanMemory`** (saved to `scan-memory.json`) keeps simctl's list of unavailable simulators until the Devices folder changes (about 0.5 s a scan), and the last walk's results for up to 6 hours: a refresh re-checks only what it found (removed files and folders drop out, large files get their current size and dates) instead of walking again, and new large files or projects show up after 6 hours or on Rescan. A walk that skipped Desktop, Documents and Downloads is never reused for a scan that reads them. **`SizeCache`** remembers each folder's size and modification time, so refreshes re-measure only what changed (for up to 6 hours; Rescan measures everything). It's saved to `sizes.json`, so a relaunch or reboot doesn't start from zero. Each cache appears in the list as soon as it's measured. The app keeps the last report in `disk-report.json`. |
| Disk popover | Starts with `DiskReport.totals` (space you could win per category, counting only actionable items) and `biggestWins()` (top 3 single items). Rows are in a `LazyVStack`, so only visible ones are built. Icons come from `DiskIcons`, one per file type (cached), with real icons only for apps and the Trash. While a scan streams in, the list redraws at most 4 times a second. |
| `ThresholdMonitor` | Watches memory %, CPU % and disk % used against your thresholds (85 / 97 / 99). CPU must stay over for 2 minutes. It reminds at most every 60 minutes while over, re-arms after dropping 3 points below the line, and supports per-resource snooze. |
| `AlertRecommender` | Writes each alert's title and text and picks its one-tap fix. Memory and CPU: idle unprotected apps (deadweight first), else the busiest app and why it's protected. Disk: the biggest rebuildable items, unused apps, and files to move. The fix is quitting the top app or trashing the biggest rebuildable item. |
| `Assessment.reasons` | Short "why" phrases for the recommendation lists: protection reason, idle time, daily use, CPU, and your past answers. |
| `QuitReason` | The one-sentence "why" on every quit suggestion, in the notification body and the main window row: idle time, memory and how fast it grew, your run of recent answers, and days used this week ("Idle 3 days, 2.1 GB, you quit it the last 4 times."). Capped at 80 characters so a notification stays within two lines. |
| `AppModel` | Runs the timer, credits foreground time, observes app launch, quit and activation, quits apps (`terminate`, then optionally `forceTerminate`), records answers, retrains the model in the background, and publishes state to SwiftUI. |
| `Notifier` | Notification categories with action buttons; routes taps back to `AppModel`. |
| `AutoCleanPolicy` | The optional automatic clean. `due` says when: every `autoCleanHours` (6) both halves; between runs, the app half every `appSweepMinutes` (15; trigger `memoryTight` instead of `appSweep` when `SuggestionPolicy.memoryIsTight`, which only changes the notice) and the disk half when `DiskHistory` forecasts the alert line within 3 days, at most hourly (`earlyGap`). `appsToQuit`: Dock apps with a `deadweight` verdict (so every protection already applies), out of front for `autoCleanIdleMinutes` (60) and at least `minAppMemoryMB`. `foldersToTrash`: the report's `safeToClear` build folders, each re-read and skipped if written to within `activeDays`. `AutoCleanClock` keeps the last run of each half (UserDefaults `RamCleanAutoCleanClock`). `AutoCleanSummary` writes the one notification. |
| `ProductConfig` | Every selling and update setting in one place: price, trial days, offline grace, re-check interval, checkout link, website, appcast URL, Lemon Squeezy store and product IDs. |
| `Licensing` | The trial clock and the activated licence, stored twice (Keychain and UserDefaults), and the state the UI shows: trial with days left, licensed, licensed offline (grace), expired, or "development copy" while `ProductConfig` has no store. |
| `LemonSqueezyClient` | Activate, validate and deactivate a key with Lemon Squeezy's public License API, through an `HTTPClient` protocol (a fake in tests). It tells "the server said no" apart from "couldn't reach the server", and refuses keys from any other store or product. |
| `Updater` | Starts Sparkle's standard updater with the feed from `ProductConfig`, only once both the feed and `SUPublicEDKey` are filled in. |

## Main flows

**Each check** (every 15 seconds by default):
1. Credit the frontmost app with the time since the last check. This only counts if there was keyboard or mouse input in the last 2 minutes.
2. Sample processes and system stats, group the processes, and update CPU averages.
3. For each group, `Assessor` builds features from `HabitStore`. It checks `ProtectionRules`, then scores the app with the heuristic blended with the model.
4. `SuggestionPolicy.pick` runs. If it returns an app, `Notifier` sends "Quit X?" and the event is logged.
5. The disk check runs, with at most one warning a day.

**Protection order** (first match wins): command-line tool → background process → menu bar app (unless included) → RamClean itself → macOS system app or path → always-keep list → busy (active-work check: building, Claude Code running tasks, playing audio, keeping the Mac awake) → frontmost → hosting terminal work (e.g. `claude` in Terminal) → busy work tool (average CPU ≥ 15%) → used within 20 minutes (shown as "still learning" if RamClean has never seen the app in front).

**Answer → learning:**
- **Quit:** records a `deadweight` example with the app's current features, logs it, calls `terminate()`, and offers Force Quit if the app is still running after N seconds.
- **Keep / Always keep:** records a `keep` example. "Always keep" also adds the app to the list.
- **Regret:** if an app RamClean quit is opened again within 30 minutes, its latest example is relabelled `keep`.
- **Manual quits** (`ManualQuit.swift`): when you quit a Dock app yourself (Cmd-Q, the Dock) that RamClean wasn't quitting, isn't on your always-keep list and doesn't always protect (system, itself, busy, terminal work, menu-bar and background apps), and you hadn't had it in front in the last minute, its last assessed features are saved as a `deadweight` example with source `manual quit`. A stretch in front under 10 seconds that ends in the quit doesn't count as use: that's switching to it to press Cmd-Q. At most one per app per day, so quitting the same apps every evening doesn't bury the "keep" answers, which only come from taps. Reopening it within 30 minutes relabels it `keep`, like a regret. The Model tab counts them; Reset this app and Reset model remove them.
- After every answer the model retrains, 15 seconds later, in the RamClean Trainer helper; RamClean waits on a background queue and loads the saved model when the helper exits (about a second with 400 answers).

**Automatic clean** (off by default): at the end of each check, if `AutoCleanPolicy.due` returns a plan, `AppModel` quits the picked apps one by one (skipping any now in front or with unsaved changes; `terminate()`, no Force Quit follow-up) and logs each as `autoQuit`; folders it moves are logged as `autoTrashed` ("Moved to Trash automatically" in the Activity Log), which the weekly summary counts like any other move. For the disk half it registers a waiter and starts a background `scanDisk(byUser: false)` (about a second as a refresh), then trashes `foldersToTrash` through the same code as Move to Trash. One notification follows, with **Undo** (put the folders back, relaunch the apps) and **Review** (Activity Log); the per-app "Quit X" notices are suppressed. What it did is kept as `AppModel.lastAutoClean`, which the Activity Log shows as a bar with **Undo** and **Dismiss**; a later clean is folded into it (apps and folders added, text rewritten for the total) rather than replacing it, since app sweeps run every 15 minutes and would otherwise wipe an earlier clean's Undo: in testing, macOS didn't deliver the notification's button presses to the app, so Undo can't depend on them. Undoing the same batch from the Disk list clears the folder half of it. Learning: the quit is followed in `KillLedger` like any other, but `resolveAutoQuit` adds a training example only on a reopen within 30 minutes (`keep`, from the features saved at quit time; logged `autoReopened`). Staying closed adds nothing.

**Threshold alerts:** every check feeds the system numbers into `ThresholdMonitor`. For each resource it reports, `AlertRecommender` writes the notification.

The disk alert uses a scan from the last 6 hours, or starts one and sends the alert when it finishes. The notification's fix button is re-registered with its current label ("Quit Spotify") just before sending. Tapping it quits the app (polite first) or trashes the cache. **Show recommendations** opens the window on that bar's popover; **Snooze** silences the resource for an hour.

**Move to…:** for large files and old downloads. It lists external, writable, browsable volumes plus a folder picker, checks the destination has room, then calls `FileManager.moveItem`. Across drives that's a copy followed by removing the original, so a failed copy leaves the original where it was. The move is logged as `movedOffMac`.

**Recommendations (clicking a bar):** Memory and CPU show Dock apps ranked by that resource with their verdict, reasons, and Quit / Keep buttons; those buttons feed the model exactly like notification answers do. Disk runs `DiskScanner` on a background queue, and its results stream into the popover. **Move to Trash** asks first, then calls `FileManager.trashItem` (recoverable), logs a `movedToTrash` event and refreshes. Ticked items go the same way in one batch (`moveToTrash(_ items:done:)`), off the main thread so a big batch doesn't freeze the window: each is trashed and logged, failures are collected into one message, and the report is saved and refreshed once. The Trash row grows by what went in (`trashChanged`), so the list stays right without a rescan. **Undo** moves the last batch back from where `trashItem` put it and logs `putBack`, which This Week subtracts. The popover reads totals, per-section lists and lookups from `DiskReport.Overview`, worked out once per change of the report rather than on every redraw. **Clean Up** (items with a cleanup command) also asks first, runs the command off the main thread via `ToolRunner` (10-minute limit) and logs a `cleanedUp` event.

**Scoring blend:** `score = w × model + (1 − w) × heuristic`, where `w = min(0.85, answers / 40)`.

The model trains only once there are at least 8 answers, with at least 3 quits and 3 keeps; until then `w = 0`. With 20 or more answers, every fifth answer is held out to report accuracy, then the model is retrained on all of them.

## Selling, licensing and updates

**States.** `Licensing.state()` works from two stored dates and the licence record:

```mermaid
flowchart LR
    S{Store IDs in ProductConfig?} -- no --> D[Development copy<br/>nothing locked]
    S -- yes --> K{Licence on this Mac?}
    K -- no --> T{Within 14 days of first launch?}
    T -- yes --> TR[Trial · N days left]
    T -- no --> E1[Expired: trial over]
    K -- yes --> G{Last good check within 14 days?}
    G -- no --> E2[Expired: check overdue]
    G -- yes --> O{Last check failed?}
    O -- no --> L[Licensed]
    O -- yes --> OG[Licensed offline · N days left]
```

Expired copies keep sampling, scoring, recommending and alerting. Quitting and restarting apps, moving files to the Trash or off the Mac, and learning from Keep and Quit answers go through `AppModel.allowed(_:)`, which shows "needs a licence" with **Buy** and **Enter Licence Key…** instead. "Always keep" still adds the app to the list (it's a protection), but isn't learned from.

**Checks.** At launch and then every 24 hours a licensed copy validates its key; after a failed check it retries hourly. Network errors, timeouts, rate limiting (429) and server errors (5xx) count as offline and start the grace period. A clear "no" (refunded, disabled, deactivated from Lemon Squeezy's dashboard, or another product's key) removes the licence and says why in Settings → Licence.

**Release.** `scripts/release.sh` archives Release with the hardened runtime, re-signs Sparkle's helpers, RamClean Trainer and then the app with the Developer ID certificate, notarizes and staples the app, then builds, signs, notarizes and staples a DMG. It refuses to start without the certificate and notary profile, or while `ProductConfig` still has placeholders.

## Where data lives

- `~/Library/Application Support/RamClean/`: `habits.json`, `events.jsonl`, `training.jsonl`, `meta.json`, `feedback.jsonl`. See [INSTRUCTIONS.md](INSTRUCTIONS.md#where-your-data-lives).
- `UserDefaults` key `RamCleanPreferences`: the whole `Preferences` struct as JSON. Decoding fills in defaults for missing keys, so a new setting never wipes the old ones.
- Trial clock and licence: Keychain items under service `com.amalmehta.RamClean.licence` (`trialStart`, `lastSeen`, `licence`), mirrored in `UserDefaults` keys `RamCleanLicensing.*`. While `ProductConfig.isFree` is on, only the `UserDefaults` copy is used: nothing to protect, and no Keychain prompts.
- The trained model lives only in memory. It's rebuilt from `training.jsonl` at launch, which takes about a second.

## Key decisions and trade-offs

- **Create ML boosted trees, not a hand-written model.** You chose this. It handles mixed numeric and categorical features and nonlinear rules like "idle *and* rarely used". The costs: it's less explainable than logistic regression, and it links the CreateML framework.
- **The app ID is a model feature, with an `_other` copy.** Create ML refuses categories it hasn't seen, so every answer is also trained as `_other`, and unseen apps are scored as `_other`. The model learns both "you always keep Spotify" and a general pattern.
- **Rules of thumb first, model later.** A model trained on three answers is noise. The blend ramps up trust as answers accumulate, and protections always override the score.
- **Never suggest command-line tools or background processes.** Killing a terminal process can lose work (an idle Claude Code session still holds its conversation), and launchd restarts most agents anyway. Instead, the app hosting them is protected.
- **"Busy" is judged by CPU, and only for work tools.** A browser tab burning CPU while you're away is exactly the deadweight to catch. Xcode or Claude at high CPU is working. The work-tool list is editable.
- **Quit politely first.** `terminate()` lets apps save or prompt. Force Quit is a separate, explicit second step.
- **Idle time for apps never seen in front counts from when RamClean started watching**, not "forever". Otherwise a fresh install would flag every app as deadweight.
- **Stable row order.** Rows re-sort at most once a minute and never under the pointer. Found in testing: re-sorting between aiming and clicking made a click hit a neighbouring app.
- **Regular app with a Dock icon, plus a menu bar item.** This makes ⌘, and the main window behave normally. A menu-bar-only (`LSUIElement`) build would be a small change.
- **Disk: Move to Trash, or the tool's own command.** Folders only ever go to the Trash. Where trashing a folder would confuse its tool, the tool's official command is offered instead (`xcrun simctl delete unavailable`, since trashing simulator folders behind `simctl`'s back corrupts Xcode's device list; `brew cleanup --prune=all`). Every action is confirmed and logged. Only rebuildable caches are labelled safe; large files are listed with what they look like, and you decide.
- **Active work is off-limits by recency, not guesswork.** A project, build folder or file touched in the last 30 days is never suggested, so a project being built or a document you're editing never shows up. The trade-off: a project paused for 29 days isn't flagged yet.
- **Unused apps rely on Spotlight's last-used date.** Apps with no record are left alone rather than guessed at, and Apple apps are never listed.
- **One-tap fixes stay recoverable.** A notification can quit an app (politely) or trash a *rebuildable* item. Uninstalling apps, trashing downloads and moving files always happen in the window, with a confirmation.
- **Spotlight first for the home folder, a fast walk otherwise.** Spotlight answers in under a second and also finds big bundles (VMs, Final Cut libraries) the walk skips. The trade-off: folders Spotlight doesn't index (excluded in System Settings, or external) aren't searched while it's on. Without indexing, the walk covers the home folder (outside `~/Library`, `~/Applications`, hidden folders, packages and build output) in about 7 s for 1.75 million entries. FileManager's enumerator took 118 s for the same walk plus 26 s for a second one for `node_modules`. Splitting the work per folder with nested `concurrentPerform` took 30–50 s on a busy Mac; the shared worker pool made it 7 s, and sizing 179 GB of caches and downloads went from 2.1–2.8 s to 1.6 s.
- **Clear several at once, but only what you tick.** "Select All Safe" ticks only rebuildable caches and build folders with no caution; large files, downloads, apps and items with a caution are never ticked for you. One confirmation covers the batch and names the items with cautions.
- **Stale-while-refreshing.** The popover always opens with the last results and refreshes in the background when they're over 30 minutes old, keeping the old list on screen until the new one is complete. Measured on this Mac (24 GB of caches, about 200 results):

  | Version | Cold first scan | Warm first scan | Refresh |
  |---|---|---|---|
  | Walking the home folder | over 10 min | | |
  | Spotlight + fts | 37 s | 12.7 s | 12.7 s |
  | Concurrent steps + getattrlistbulk + SizeCache | 37 s | 10.8 s | 2.8 s |
  | + sizes saved across launches, results streamed | 37 s | 11.4 s (caches appear from the start) | 2.8–3.1 s, **also right after a relaunch** (was ~11.4 s) |
  | Spotlight not indexing: walk with a shared worker pool (2026-10-25, load average 25–50) | | 8–10 s, 164 items (was 3.3 s finding no large files or projects, or ~2.5 min walking) | 7.5–8.6 s (the walk runs each time) |
  | + last walk remembered (`ScanMemory`) | | 10.5 s | 1.2 s, 1.5 s right after a relaunch |
  | + simulator list remembered, build folders alongside the other steps, one read per project | | | **0.8 s**, 0.5 s right after a relaunch |

  Tried and dropped: measuring folders biggest-first by their last known size. Alternating runs showed no difference (5.46 s vs 5.61 s, within noise), because big folders are already split across threads.

  A cold scan is bound by disk reads, so parallelism barely helps there; the size memory is what makes refreshes and alert-triggered scans fast.
- **A responsive Disk popover.** Measured: looking up each row's own file icon took 1.7 s on the main thread for 181 rows, and was repeated (0.15 s) on every redraw; cached per-type icons take 3 ms. Together with lazy rows and throttled redraws, the popover opens in well under a second.
- **Disk scan on demand.** The scan reads a lot of files, so it runs only when you open the Disk popover or press Rescan, never on the timer.
- **Automatic clean acts only on what it would already suggest, with stricter rules, and stays opt-in.** The owner asked for cleaning every 6–12 hours plus early runs when an overload is coming (2026-11-20). Apps need a deadweight verdict *and* 2 hours out of front *and* no unsaved changes; disk is limited to old projects' build folders, which come back with a build and go to the Trash. Trade-off the owner named: freed memory versus losing your place in an app (windows, tabs) when a quit is wrong; the idle rule, the unsaved check and Undo keep that rare and cheap.
- **Apps are swept every 15 minutes after a 1-hour idle wait (2026-12-07), folders stay on 6 hours.** The owner asked for the clean to be "far more proactive". The idle wait, not the schedule, is what protects you, so the schedule for apps went as short as is useful (a sweep is only a filter over the list each check already builds; 15 minutes batches quits into few notices) and the wait was set from the owner's own 399 Quit/Keep answers: a quit was regretted (app reopened within 30 minutes) in about 1 of 3 answers at 20–45 minutes idle, 3 of 16 at 45–60, and 2 of 27 at 60–120. One hour halves the wait at a regret rate close to the old one's; 30 minutes and 2 hours stay one click away in Settings. That rests on a small sample of one person's answers, before the deadweight verdict filters anything, so the regret rate of actual automatic quits (`autoReopened` in the habit log) is the number to check. Build folders untouched for 30 days don't change by the hour and each run starts a disk scan, so they keep the 6-hour cycle. Saved settings still at the old 120-minute default move to 60 once (`Preferences.revision`); a value someone picks stays.
- **Profile RamClean itself before tuning it (2026-12-07).** A cleaner that costs a steady 2.5% of a core undercuts its own pitch. A 45-second `sample` of the running app put about 85% of its own work in one place: `AppModel.assess` sorted the 215 tracked apps with a comparator that called `HabitStore.stats` for both sides, rebuilding 14 dates and date strings each time (about 46,000 date strings per check). Now each app's average is worked out once and the 14 day keys once per check. Two smaller costs went with it: `pmset` was started every check (5,760 launches a day; now `IOPMCopyAssertionsByProcess`, checked against `pmset` by a live test), and `habits.json` (100 KB) was rewritten about every 30 s for a few changed numbers (now every 5 minutes, on the next check after an answer, and on quit and sleep). Trade-off: a crash can lose up to 5 minutes of usage time, never an answer more than one check old. Measured on the built app: 3.02 s of CPU per 120 s before, 2.21 s after (2.5% → 1.8% of a core). That's a 27% cut, smaller than "85%" suggested, because that figure counted only samples in RamClean's own code, not the system frameworks it calls.
- **Training runs in a helper process; disk scans hand memory back (2026-12-07).** RamClean's footprint grew from about 67 MB to 107 MB over 6 hours. It wasn't a leak (`leaks`: 20 KB, all inside system frameworks). Two measured causes. (1) Training: a scratch program training on the owner's 413 answers went from 3.5 MB to 13 MB and stayed there whether it kept Create ML's live model or reloaded the compiled one. A sample of the app showed Create ML left 19 worker threads behind, one (`turi::hundredms_timer`) waking every 100 ms. Linking Create ML without training costs only ~0.8 MB, so the fix is not to train inside RamClean: the RamClean Trainer helper trains, saves and exits (0.4 s and 19 MB peak for 414 answers), and RamClean loads the saved model as it already did after a relaunch. If answers arrive mid-training, the saved model's digest doesn't match, RamClean keeps the current model, and the next scheduled retrain picks them up. (2) Disk scans: in a test process, three real scans took the footprint from 4 MB to 23 MB, and it stayed there after the results were dropped; `malloc_zone_pressure_relief` brought it to 10 MB. RamClean now calls that (`MemoryFootprint.returnFreePages`) after every scan. Result: a fresh build sits at 47 MB with 6 threads, against 67 MB and 25+ threads for the previous one. The longer-run footprint hasn't been watched yet.
- **Free disk space: the costly figure every 5 minutes (2026-12-14).** `volumeAvailableCapacityForImportantUsage` is what Finder shows (it counts space macOS can purge), but asking for it cost about 22 ms of CPU each time on this Intel Mac, a third of a check's sampling; `statfs` free space costs under 0.1 ms. `DiskFreeTracker` reads the costly figure every 5 minutes and in between adds the change in `statfs` free space, so a big download or an emptied Trash still shows on the next check. Benchmark (`SampleBenchmark`, release build): the system sample went from ~25 ms of CPU to ~0. Trade-off: space macOS purges by itself shows up within 5 minutes rather than 15 seconds.
- **Development builds are for this Mac's chip only (2026-12-07).** `build.sh` compiled both architectures every time. An incremental build after changing one core file took 49 s native-only against 83 s universal (single runs on this Intel Mac, other work running). Switching between the two costs a fuller rebuild (101 s), since the build settings change. `--universal` still makes a two-chip copy, and `release.sh` always builds both.
- **A package inside another checkout isn't a project of its own.** Testing on the owner's Mac (2026-11-24), the automatic clean picked `~/emsdk/upstream/emscripten/node_modules`: Emscripten's own dependencies, which its compiler needs. `DiskScanner.enclosingRepo` flags any package or project folder that has no `.git` but sits inside one (a repo at the home folder doesn't count), and its build folders get a caution, so they stay listed but aren't "safe". Cost: a vendored package or a monorepo subfolder without its own git isn't cleaned automatically either.
- **The model never trains on its own automatic picks.** Recording each automatic quit as "deadweight" would make the model more confident in whatever it already believed (a feedback loop). So automatic quits aren't answers: they don't count in Kept/Quit, and only a reopen (a clear "that was wrong") is learned, as keep. The cost: automatic cleaning teaches the model less than your own taps do.
- **Early runs are rate-limited per half.** A Mac that stays at 85% would otherwise be cleaned every 15 seconds; an hour between early runs leaves time for the habit log and you to react.
- **Sold directly, not on the Mac App Store.** App Store apps must be sandboxed, and a sandboxed app can't quit other apps ([Apple DTS](https://developer.apple.com/forums/thread/768174)) or read their processes. So RamClean is Developer ID signed, notarized, and sold through a merchant of record. Local builds stay ad-hoc signed without the hardened runtime; `release.sh` adds both, plus the Apple Events entitlement that quitting other apps needs under the hardened runtime.
- **Lemon Squeezy as merchant of record.** It and Paddle both charge 5% + $0.50 and handle worldwide tax, refunds and receipts. Lemon Squeezy's License API is public (no secret key in the app) and does activations per Mac, so no licence server of our own is needed.
- **$5 once, 14-day full trial, then monitoring stays free.** The owner set $5 on 2026-10-22 so it's easy for anyone to get; it's also sold from amalmehta.github.io/PortfolioWebsite. The first price was $14.99, just above iStat Menus 7 ($11.99 once) and well under CleanMyMac's subscription. At $5, Lemon Squeezy's 5% + $0.50 leaves about $4.25 a sale. Keeping monitoring free after the trial means an expired copy is still useful and the upgrade prompt appears exactly when you try to act.
- **Trial clock in two places.** The earliest trial start found in the Keychain or UserDefaults wins and is written back to the other, so deleting preferences (or the Keychain item) doesn't reset it. The latest time seen is kept as well, so turning the clock back doesn't add days. Determined people can still delete both; that's an accepted cost of no account and no server.
- **Offline is not a refusal.** A licence keeps working for 14 days since the last good check, so a laptop on a plane or behind a captive portal never locks. Only an explicit "no" from Lemon Squeezy removes it.
- **Nothing locks until the store is set up.** With a store ID of 0, every copy is a "development copy", so the owner's builds never lock while setting up, and `release.sh` refuses to ship that state.
- **Sparkle 2 for updates,** pinned to an exact version in `project.yml`. Updates are EdDSA-signed; the updater stays off until a public key and feed are configured, so a development build never shows an updater error. No system profile is sent.

## Testing

- `RamCleanCore/Tests`: 133 XCTest cases (4 of them opt-in benchmarks, skipped by default). `AutoCleanTests` and `testAutoCleanTrashesOnlyOldProjectsBuildFolders` cover the automatic clean: off by default, the 6-hour schedule, the 15-minute app sweep (and its tight-memory label), early disk-forecast runs and their hourly limit, moving the old 2-hour idle default to 1 hour once, which apps qualify (idle, size, verdict, kind), which folders (safe, still there, not written to since, not inside another git checkout), the notification text, and that automatic quits never count as your answers in the habit log or This Week; plus an end-to-end run on a sample home folder (scan → pick → move, leaving active projects, caches and large files). The 12 licensing tests use a fake HTTP client and in-memory stores: the trial counting down and expiring, deleting one copy of the trial clock, turning the clock back, nothing locking before the store is set up, activation (form fields sent, key trimmed, stored in both copies), refusals (another product's key, activation limit, unknown key), offline grace then expiry then recovery, server errors counting as offline, a refunded key being removed, deactivation online and offline, a hand-edited future licence record, and the status text. The others cover threshold alerts (memory crossing, hourly repeat, recovery re-arm, CPU sustain and reset, snooze, off switch), alert recommendation text and fixes, stale projects, unused apps and old downloads versus active work (fresh projects, builds in progress, recently opened files), the disk scanner on a fake home folder (caches, thresholds, `~/Library` skipped, no duplicates, Trash), cache naming, durations, reason text,  grouping, protection rules, the habit log and its persistence, the heuristic, Create ML training and prediction (unseen apps, regret relabel), manual-quit learning (when a quit counts, the in-front check, one per app per day, reopening flips it to keep, forget and reset), the notification policy, CPU averaging, preference decoding, and a live sampler smoke test.
- Manual end-to-end test on this Mac (macOS 26.6, Intel, 32 GB): live grouping and verdicts were checked, and quitting from the window was exercised. That covered the log event, the training example, terminate, and relaunch → regret relabel to `keep`. Screenshots in `docs/images` are from that run.
- Not automatically tested: the automatic clean running inside the app (quitting real apps, the notification's Undo and Review; the Activity Log's Undo was checked by hand on 2026-11-24), the SwiftUI views, notification button taps, Force Quit follow-ups, real calls to Lemon Squeezy, Sparkle updates, and `release.sh` past its checks (it needs a Developer ID certificate). [GO-LIVE.md](GO-LIVE.md#6-a-test-release-end-to-end) has the manual test.

## Known limits

- Only processes owned by your user are measured; root daemons are invisible without privileges.
- Footprint memory double-counts nothing, but shared memory isn't split. An app's number is what quitting it roughly frees, not an exact figure.
- "Playing audio" depends on Core Audio's process list and coreaudiod's power assertions. Apps that play audio some other way might not be detected.
- "Keeping the Mac awake" trusts the app's assertion. Some apps hold one for as long as they run (Electron apps can hold `NoIdleSleepAssertion` for days), so those are never suggested while they do.
- A process that starts and exits between two samples is never seen. New processes get their average CPU over their short life, and busy apps stay busy for 2 minutes, which covers most builds.
- Idle detection uses system-wide input, so time in front is credited while you're at the Mac even if you're only reading.
- The notification's fix-button label is shared by all alert notifications, so if two alerts with fixes are on screen, the older one's button shows the newer label. Tapping it still acts on its own app or cache.
- Folders named `build`, `dist` or `target` aren't searched for large files, even outside code projects.
- An app's leftover data in `~/Library` isn't removed when you uninstall it from RamClean.
- Measuring the Trash needs Full Disk Access, which RamClean doesn't ask for, so its size may show as "unknown".
- Sizing big cache and `node_modules` folders still means touching every file in them, so a cold first scan takes around 40 s (longer on a busy Mac); the saved report hides that wait.
- Remembered sizes notice changes only directly inside each measured folder; a cache that grows deep inside shows its new size within 6 hours or on Rescan. Files inside `~/Library` (e.g. Mail, Messages attachments, Docker disk images) aren't listed except through the cache rules.
- Moving a cache folder for a running app to the Trash is usually fine, but the app may recreate it immediately.
- Notifications need the app to stay running (it keeps running in the menu bar when the window is closed). There's no launch-at-login yet.
- The automatic clean only runs while RamClean is open (turn on Open at login). Its Undo is held in memory, so after a RamClean restart folders have to be put back from the Trash in Finder. Without Accessibility it can't see unsaved changes, so an app may be left showing its own save prompt.
- Feedback is saved locally only; there's no place to send it yet.
- The licence check runs in the app, so a patched copy can skip it. That's normal for a $15 one-time app; there's no server-side unlock to protect.
- Ad-hoc local builds look like a new app to the Keychain after each rebuild, so with the licence on (`isFree` off) macOS may ask to let RamClean read its trial and licence items, and **Always Allow** only trusts that one build. Developer ID builds don't ask. While RamClean is free it doesn't read the Keychain, so nothing asks.
- After the trial, notifications still suggest apps to quit; tapping Quit then explains the licence instead of quitting.
