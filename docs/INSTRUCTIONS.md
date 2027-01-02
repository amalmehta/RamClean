# RamClean — Setup, Run and Use

## Requirements

- macOS 14 (Sonoma) or later
- Xcode 16 or later (built and tested with Xcode 26.5 on macOS 26.6)
- [xcodegen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`

## Build and run

```bash
./scripts/build.sh
```

```bash
open build/RamClean.app
```

The script generates `RamClean.xcodeproj` from `project.yml`, builds a Release copy and puts it at `build/RamClean.app`.

To install it and have it stay open, run this instead. It puts RamClean in `/Applications` (replacing the copy there), opens it and turns on **Always open**:

```bash
./scripts/build.sh --install
```

### Keep Accessibility access across rebuilds

If you have an Apple Development certificate (Xcode makes one when you sign in), the build script signs with it and access is kept. Without one, each build is signed ad hoc, which gives it a new identity, so macOS forgets that you allowed RamClean Accessibility access and the Settings row goes back to "Allow Accessibility…". To stop that, make a signing certificate once. The build script uses it automatically when it's there.

1. Open Keychain Access and choose **Keychain Access › Certificate Assistant › Create a Certificate…**.
2. Name it exactly `RamClean Development`, set **Identity Type** to **Self Signed Root** and **Certificate Type** to **Code Signing**, then click **Create**.
3. Rebuild with `./scripts/build.sh`. It prints "Signing with RamClean Development".
4. Allow Accessibility for RamClean once more. From then on it stays allowed after rebuilds.

It builds only for this Mac's chip, which compiles half as much; add `--universal` for a copy that runs on both Apple silicon and Intel (`release.sh` always builds both). To rebuild and swap in the new copy in one step, use `./scripts/build.sh --run`. It quits any RamClean that's running (including an older copy opened at login) and opens the new build. If the build fails, the script stops and leaves `build/RamClean.app` as it was.

To work on it in Xcode instead, run `xcodegen generate` and open `RamClean.xcodeproj`.

The first build downloads [Sparkle](https://sparkle-project.org) (auto-updates) through Swift Package Manager, so it needs an internet connection once.

To build the signed, notarized DMG you sell, see `./scripts/release.sh` and [GO-LIVE.md](GO-LIVE.md).

The first time it runs, a short **Set up RamClean** sheet offers Always open (RamClean only learns while it's running), shows whether notifications are on, and offers Accessibility access for spotting unsaved changes. All three are in Settings later. macOS also asks whether RamClean may send notifications. Click **Allow**, or suggestions can only appear in the window and the menu bar. You can change this later in System Settings → Notifications → RamClean.

## Run the tests

```bash
cd RamCleanCore && swift test
```

To time a real disk scan of your home folder, step by step:

```bash
cd RamCleanCore && RAMCLEAN_BENCH=1 swift test --filter ScanBenchmark
```

The 347 core tests (5 opt-in benchmarks are skipped) cover easing (which apps are slowed, that they stay eased while slowed, and when they're restored), automatic cleaning (when it runs, making room when a heavy app opens, which apps and folders it may touch, its notification, and that its quits never count as your answers), licensing against a fake licence server (trial, activation, offline grace, refunds, deactivation), process grouping (helpers, and Claude Code inside Terminal), every protection rule, the habit log, the rule-of-thumb score, training (including apps it has never seen and the "regret" relabel), the notification policy (thresholds and cooldowns), loading preferences, the disk scanner on a fake home folder (including stale projects, unused apps and old downloads, and never active work), threshold alerts (sustain, repeat, recovery, snooze) and their recommendation text, the "why" text for each app, and a live smoke test of the samplers on this Mac.

To check every page of the app with sample data (it reads what each page shows, without running RamClean):

```bash
./scripts/test-pages.sh
```

## Using it

**Always open.** With this on (setup sheet, or Settings → General), a small helper called RamClean Keeper opens RamClean at login, and again within seconds if it crashes or something else closes it, including Quit in the Dock. ⌘Q only closes the windows. To really quit, use the power button in the menu bar panel or ⌥⌘Q: it then stays closed until you open it or log in again. RamClean has to be in an Applications folder. If it keeps failing to start, the Keeper waits longer between tries, up to 5 minutes. To see what it did: If RamClean stops responding for 10 minutes (20 on an overloaded Mac), the helper closes it and opens it again. The Activity Log says each time why it had closed.

```bash
log show --last 1d --info --predicate 'subsystem == "com.amalmehta.RamClean"'
```

**Menu bar.** The chip icon shows how much memory is in use. Click it to see memory, the apps that look like deadweight (or the biggest apps when nothing does), a **Quit** button for each, and links to the window and Settings.

**Threshold alerts.** RamClean notifies you when:
- memory is at least **85%** used and macOS says it's short, or it's **95%** used (or pressure is critical)
- CPU stays at **97%** or more for **2 minutes**
- the disk is **99%** full, or 10 GB or more (and 30% of what was free) has gone within four hours and the rest would go within twelve

Each alert names what to do: the idle apps to quit (with how much they'd free), the busiest app if nothing is idle, or what to clear on disk.

**Too many builds at once.** When more than **3** builds have been running together for a minute, RamClean alerts whatever the CPU reading is (builds fighting over the cores keep CPU hovering around its line, so the CPU alert alone often never fires). The alert has one button, **Pause N builds**, and stays quiet for at least 10 minutes after each one. If the CPU alert fires first while that many builds are running, quitting an idle app wouldn't help, so it says the same thing instead, and names the projects that are building ("SparkForge ×3, RamClean ×2, Ridge Run"). A build is `xcodebuild`, Xcode's own build service, `swift build` or `swift test`, `cargo`, `make`, `ninja`, `cmake` or `bazel`, together with the compilers it started, while it's using at least 10% of a core. Change the limit in Settings → Thresholds.

The alert's **Pause N builds** button, also in the menu bar panel whenever more builds are running than your limit, stops the newest builds over the limit where they are; the ones that started first, and are closest to finishing, keep going. A paused build isn't ended: it keeps its place and carries on from the same point. RamClean starts paused builds again one at a time as the running ones finish. **Resume now** on the "Paused N builds" notice, or **Resume N paused builds** in the menu bar, starts them all at once. They also start again whenever RamClean quits, and when it next opens if it crashed, so nothing stays paused for good. While a build is paused, anything waiting for it waits too, and a tool with its own time limit (a Claude Code command, a CI script) may give up on it.

Disk advice covers rebuildable caches, build files in projects you've stopped working on, apps you haven't opened in months, and old big files to move to an external drive.

Alert buttons:
- **The top fix:** "Quit Spotify", or "Trash uv" for the biggest rebuildable cache. It's always recoverable; a quit is polite first, then Force Quit is offered.
- **Show recommendations:** opens RamClean on that bar's list.
- **Snooze 1 hour.**

While a resource stays over its line, you're reminded at most once an hour. After it drops back below, the next crossing alerts right away. All of these limits are under Settings → Thresholds → Alerts.

**Click a bar for recommendations.** The three bars at the top of the Overview are buttons:

- **Memory → What to quit:** your Dock apps ranked by memory. Each shows RamClean's call (Quit, Keep or Protected), the reasons ("Idle 3 h · Rarely used (1 of 14 days) · You quit it 2× before"), and Quit / Keep buttons. The header names the apps it recommends quitting and how much memory that frees.
- **CPU → What's busy:** the same list ranked by CPU.
- **Disk → What to clear:** the Disk card says how much the last scan found to clear ("Clear up to 124 GB") and, on its own line, when the disk will be full at the current rate. Click it and the list opens instantly with the last scan's results. At the top, **Grew since…** names the folders that got bigger since about a day before, once RamClean has measured them twice. Below it, **Where to win space** shows how much each kind of thing could free (a coloured bar plus totals: caches, old project builds, unused apps, old downloads, big files to move, Trash) and the **three biggest single wins**, each with its buttons, so you see where the space is without scrolling. If they're more than 30 minutes old, a fresh scan runs in the background and replaces them when done. Refreshes reuse sizes of folders that haven't changed (remembered across relaunches), so they take a few seconds; **Rescan** looks for new files and measures everything from scratch (around 10 s). On the very first scan, results appear as each part finishes. It covers:
  - **Rebuildable caches:** app caches in `~/Library/Caches` over 500 MB and in `~/.cache`, Xcode build data, archives and device support, simulator caches, simulators whose runtime is no longer installed, the Homebrew cache, and npm, Yarn, pnpm, Gradle and Cargo caches.
  - **Build files in projects you've stopped working on:** `node_modules`, `.venv`, `target`, `.build`, `build`, `dist` and similar, in code projects with no changes for 30 days. `node_modules` folders up to 8 folders deep in your home folder (outside `~/Library` and hidden folders) are found this way too, even without other project files. Each says how to get it back (e.g. `npm install`). One inside another git checkout that has no git of its own, like the `node_modules` Emscripten's SDK keeps in `~/emsdk/upstream/emscripten`, is part of a tool rather than a project, so it's listed with a caution and never ticked by Select All Safe or cleaned automatically.

  Every item shows its size and when it was last modified (or opened, for files).
  - **Apps you don't use anymore:** apps in `/Applications` you haven't opened in 90 days, by Spotlight's record. Apple apps, running apps, your always-keep apps and work tools are never listed.
  - **Old downloads:** things in `~/Downloads` over 50 MB you haven't opened in 90 days.
  - **Large files:** files of 1 GB or more in your home folder (outside `~/Library`). Ones not opened in 90 days are tagged **Move off this Mac**.
  - **Trash:** how much space it holds.

  **Active work is never suggested.** Projects with changes in the last 30 days, build folders being written to (a build in progress), and files opened or changed in the last 30 days are skipped. Both day counts are in Settings → Thresholds → What counts as unused.

  Buttons:
  - **Show one kind:** click a category under **Where to win space** (Caches, Old project builds…) to list only that kind; click it again or **Show All** for everything.
  - **Clear several at once:** click a row (or its box) to tick it, use **Select all** on a section, or **Select All Safe** at the top, which ticks every cache and old build folder that comes back on its own and has nothing to check first. A bar at the bottom shows how many are ticked and their total size; **Move to Trash** (⌘⌫) moves them all after one confirmation, which names anything with a warning. Afterwards a bar says what went, with **Undo** (⌘Z) to put it all back, until the next scan. The Trash row grows by what you moved.
  - **Move to Trash** (or **Uninstall** for an app) asks you first; anything moved can be put back from the Trash until you empty it.
  - **Clean Up** runs the tool's own command instead, where one exists: `xcrun simctl delete unavailable` for unavailable simulators, `brew cleanup --prune=all` for the Homebrew cache. It names the command and asks you first; this space doesn't go through the Trash. If Homebrew isn't installed, its cache gets Move to Trash instead.
  - **Move to…** (large files and downloads) lists any connected external drives with their free space, plus **Choose a folder…**. RamClean checks there's room, copies the file, and removes it from the Mac only once the copy succeeded.
  - **Uninstall** (unused apps) moves the app to the Trash. If it left data in `~/Library`, RamClean lists it and offers to move that too; Undo puts it all back.
  - **Show in Finder.**

  RamClean never empties the Trash, and deletes nothing permanently except through a Clean Up command you confirm. Every move and cleanup is written to the habit log. Items to double-check (like Xcode archives, or an app's leftover settings) carry an orange note. While Docker is running, its build cache and unused images are listed with a **Clean Up** button; containers and volumes are never touched. The Docker disk image itself and the Trash are advice only. The first scan may make macOS ask for access to Desktop, Documents, Downloads or an external drive; RamClean only reads sizes there.

**Clean up automatically (off until you turn it on).** Settings → General → **Clean up automatically**. With nobody asked, RamClean:
- **every 15 minutes, quits apps marked deadweight** (score at or above your threshold, 70%) that you haven't had in front for 1 hour (**Quit apps idle for**: 30 minutes, 1 hour or 2 hours), use at least 400 MB, and have no unsaved changes. A shorter wait frees memory sooner; a longer one quits fewer apps you were about to come back to. Protected apps (in front, playing audio, building, running Claude, always keep, work tools that are busy) are never touched. Apps are asked to quit politely, as with Quit.
- **every 6 hours (**Clear old build folders every**: 6, 8 or 12), moves build folders of projects untouched for 30 days to the Trash**: the same ones **Select All Safe** ticks under "Build files in projects you've stopped working on". Each folder is checked again just before; one written to since is left alone. Caches, downloads, apps and large files are never cleaned automatically.

**Making room.** When you open a heavy app (a work tool such as Xcode, or any app RamClean has seen use 1 GB or more) while memory is at least 65% used (15 points under the suggest line) or macOS reports pressure, the app sweep runs right then instead of up to 15 minutes later, so the room is there before the new app needs it. It also takes smaller idle deadweight apps, down to 100 MB, since several add up. Everything else is the same: the same idle wait, every protection, the unsaved-changes check, and one notice ("Made room for Xcode. Quit Slack…") with Undo. At most once every 10 minutes.

The folders are cleared sooner when the disk is on course to fill within 3 days (at most hourly). When memory is tight (80% or macOS reports pressure) the app sweep's notice says so. Each clean that did something sends a notification saying what ("Freed 2.9 GB of memory and 1.4 GB of disk") with **Undo**, which reopens the apps and puts the folders back, and **Review**, which opens the Activity Log. The same **Undo** sits in a bar at the top of the Activity Log until you use it or click **Dismiss**, so it works even if macOS doesn't pass the notification's button press on to RamClean. Later cleans join that bar rather than replace it, so its **Undo** covers every clean since you last undid or dismissed it. A run that finds nothing stays quiet. Nothing runs while notifications are paused from the menu bar.

**Fewer questions.** While Clean up automatically is on, RamClean doesn't send a "Quit X?" notification about an app the sweep will quit anyway (a Dock app of 400 MB or more marked deadweight): it's quit once it has been idle long enough, with Undo. It's still asked about when macOS reports memory pressure, since an answer then frees memory sooner. Smaller apps burning CPU, and menu bar apps if you include them, are still asked about, because the sweep never takes them. Every deadweight app keeps its **Quit** button in the menu bar panel and the window. Good to know: an app the sweep keeps skipping (unsaved changes, or busy at that moment) is then neither quit nor asked about until memory pressure.

How it learns: an automatic quit isn't your answer, so it doesn't teach the model "deadweight" (otherwise the model would grow more sure of its own guesses). Reopening an app within 30 minutes of an automatic quit, or tapping Undo, counts as **keep**, so a wrong quit makes the next one less likely.

Good to know: without Accessibility access RamClean can't see unsaved changes; the app's own "Save changes?" prompt is then the backstop, and the app stays open. Projects in Desktop, Documents or Downloads are only searched once you've opened the Disk list yourself, since that may raise a macOS permission prompt. Undo works for a week, even if RamClean restarts; after that, folders are still in the Trash (Put Back in Finder).

**Ease apps that are busy in the background (off until you turn it on).** Settings → General → **Ease apps that are busy in the background**. An app you haven't used for 20 minutes that averages 60% CPU or more (the same line as "Or idle app CPU at least" under Thresholds) isn't asked about anymore. RamClean moves it to macOS's background priority instead: it keeps running, with its windows and tabs as they are, but behind everything you're doing (on the efficiency cores on Apple silicon; lowest priority and slower disk access on Intel). The moment you switch to it, it gets full speed back. It's also restored when it starts playing audio or building, when you add it to always keep, when you turn the setting off, and when RamClean quits.

On battery, in Low Power Mode, or when macOS reports the Mac is running hot, the line is half as high (30% with the default), since background work then costs battery or heat. An app eased that way stays eased after you plug in, until you switch to it.

Nothing is quit, so there's no notification and nothing to undo. A CPU alert doesn't offer to quit an eased app either: it's already behind everything else. The app shows an **Eased** tag in the Overview and a line in the Activity Log. While the Mac is overloaded (the 1-minute load average is at least twice the number of cores) RamClean eases nothing and gives eased apps their speed back, because at background priority they would then get almost no time at all; easing returns once the load is under 1.5 per core. Good to know: short of that, an eased app does its background work slowly. If an app should always run at full speed in the background (a render, a virtual machine), add it to the always-keep list. Apps that are building, playing audio, keeping the Mac awake, running a command in a terminal, or busy work tools are never eased.

**Restart swollen apps while I'm away (off until you turn it on).** Settings → General. RamClean already spots apps whose memory has grown by 1 GB or more and at least doubled since they started, and offers **Restart**. With this on it does that itself once the screen has been locked or asleep for 10 minutes: the app is asked to quit and opened again when it has exited, so you come back to the same app using less. Only apps with a Keep verdict qualify; never the app left in front, one used in the last 20 minutes, a busy one, one with unsaved changes, or one on your always-keep list, and each app at most once a day. When you're back, one notification says what was restarted and how much it freed.

It only runs when the restart costs you nothing:
- macOS must reopen an app's windows: turn **off** "Close windows when quitting an application" in System Settings → Desktop & Dock. While that's on, Settings says "Not running yet".
- RamClean needs Accessibility access, to see unsaved changes.

Good to know: browsers and some other apps decide for themselves what to reopen (Chrome's "Continue where you left off", Safari's "Safari opens with"), so check those, or add the app to always keep. An app that doesn't exit within a minute (it's showing a prompt) is left open.

**Tell me when an app stops responding (off until you turn it on).** Settings → General. A background app that hasn't answered for 3 minutes (the spinning beachball) gets one notification, "Mail has stopped responding", with a **Force Quit** button. RamClean never force quits by itself: that loses unsaved work, and an app busy with a long export looks the same as a stuck one. The notification goes away if the app recovers, and you're told about the same app at most every 6 hours. It needs Accessibility access, skips the app in front (you can see that one), and checks nothing while the Mac is overloaded, when every app answers late.

**Hold questions while I'm on a call (on).** Settings → General. While a Dock app is using the microphone (a call in Zoom or a browser, a recording), RamClean doesn't send "Quit…?", the weekly summary, the disk forecast or a stopped-responding notice. Each comes once the microphone is let go, if it's still true. While they're held, the menu bar panel says so and names the app ("Holding questions while Zoom uses the microphone"). One stretch of microphone use holds them for at most two hours, so an app that never lets go of the microphone can't silence RamClean. Not held: alerts that memory, CPU or disk has crossed your line, automatic cleans and their notice, and answers to something you did.

**What it did today.** The menu bar panel has one line for what RamClean did today without asking, for example "Today: eased Chrome and Slack · quit 2 idle apps (2 GB) · restarted Mail while you were away". It's not shown on a day it did nothing. The Activity Log has the details.

**Live bars.** While a RamClean window or the menu bar panel is open, Memory and CPU update every 2 seconds, with the last 3 minutes drawn behind them. When an app quits, its row slides away and a note says about how much memory came back. With Reduce Motion on (System Settings → Accessibility → Motion or Display), nothing animates.

**Overview window.** Shows memory, CPU and disk use, and every Dock app with its memory, its CPU (averaged over the last few checks) and RamClean's verdict:

- **Deadweight NN%** (orange). RamClean thinks you could quit it.
- **Keep · NN%** (green). Not idle enough or used often enough to suggest.
- **Busy** (blue tag by the name, with the reason). Never suggested while it lasts: it's building (a compiler or bundler is working under it), Claude Code inside it is running tasks, it's playing audio, or it's keeping the Mac awake. It stays busy for 2 minutes after the last sign, and any "Quit?" notification about it is taken back.
- **Lock + reason** (gray). Protected and never suggested: you're using it, it's running a command in a terminal (like `claude`), it's a busy work tool, it's on your always-keep list, it's part of macOS, or RamClean is still learning about it. You can still quit it yourself.

**Quit** asks the app to quit politely. If it's still running after 8 seconds (you can change this), RamClean offers **Force Quit**. The 👍 button means "keep this". Both buttons are answers the model learns from.

**You can quit any app, protected or not.** Protection only limits what RamClean suggests or does by itself. Every app has a **Quit** button in the Overview (menu bar apps are in the list at the bottom, and ⌘F finds one by name), and **Quit any app** in the menu bar panel lists everything open, biggest first. RamClean asks first if the app has unsaved changes, is in front, or is in the middle of something, like a build or a terminal running `claude`; then it does what you say. Quitting a protected app teaches the model nothing. The exceptions are RamClean itself (use its power button), the parts of macOS that run your desktop, like Finder and the Dock, and command-line tools and background processes, which aren't apps.

Rows stay in place while the pointer is over the list, and re-sort by memory at most once a minute or when you click **Refresh**, so a click never lands on the wrong app.

Menu bar apps, command-line tools and background processes are listed in a collapsed section. They're shown, but never suggested.

**Notifications.** A notification is sent when memory is at least 80% used (or memory pressure is elevated) and an app of 400 MB or more scores at least 70%. An app idling at 60%+ CPU also triggers one. Buttons: **Quit**, **Keep running**, **Always keep**. RamClean sends at most one notification every 10 minutes and asks about the same app at most every 4 hours. Suggestions you don't answer are spaced out: the wait doubles each time for that app (up to a week), and for all of them after every three in a row (up to 4 hours). Answering, or quitting the app, starts afresh. Threshold alerts (above) cover a full disk, and other resources crossing their lines.

**Habits.** Shows how long each app is in front while you're at the Mac (time only counts when there's been input in the last 2 minutes), averaged over 14 days, plus your Kept / Quit / Reopened counts.

**Activity Log.** A diary of launches, quits, suggestions and your answers.

**Model.** Shows the model's training state, how many answers it has (and how many came from quitting apps yourself), how much of the score it controls, and your recent answers. Buttons: **Retrain now** and **Reset model…**.

**Settings (⌘,)**
- **General:** always open, notifications on/off, test notification, **Clean up automatically**, **Ease apps that are busy in the background**, **Restart swollen apps while I'm away**, how long an app must sit idle, how often build folders are cleared, check interval, Force Quit delay.
- **Thresholds:** when to suggest apps (memory trigger, minimum app size, CPU hog level, deadweight score, cooldowns), threshold alerts (memory, CPU and how long, how many builds at once, disk, reminder interval), and what counts as unused (not opened for N days) versus active work (touched within N days).
- **Protection:** recent-use window, busy work tools and their CPU level, menu bar utilities, always-keep list, and the editable list of work tools (bundle IDs; `com.jetbrains.*` matches a prefix).
- **Data:** where data lives, Show in Finder, clear habit history, reset preferences.
- **Licence:** trial days left, licensed, licensed offline, or expired; **Buy**; paste a licence key and **Activate**; **Check Now** and **Deactivate on This Mac…**. General also has **Check for Updates…** and automatic update checks (also in the RamClean menu).

**Trial and licence.** Every feature works for 14 days from the first launch. After that RamClean keeps watching memory, CPU and disk, shows its recommendations and sends alerts, but quitting and restarting apps, moving files to the Trash or off the Mac, and learning from your Keep and Quit answers need a licence ($5, once). Trying one of those shows **Buy** and **Enter Licence Key…**. The sidebar and the menu bar show the trial's days left. A licensed copy checks its key about once a day and keeps working offline for 14 days. Until the store is set up in `ProductConfig.swift` (see [GO-LIVE.md](GO-LIVE.md)), Settings → Licence says "Development copy" and nothing is locked.

**Feedback.** Use the small **Feedback** link at the bottom of the sidebar. Entries are saved to `feedback.jsonl` in the data folder.

## Where your data lives

Everything stays in `~/Library/Application Support/RamClean/`. The only things sent anywhere are the licence check (the key and this Mac's name, to Lemon Squeezy) and the update check.

| File | What it holds |
|---|---|
| `habits.json` | Seconds in front per app per day, launches, last active, your answer counts (60 days kept) |
| `events.jsonl` | Activity log, one JSON event per line (apps opening and closing are kept 14 days, suggestions and alerts 90; your answers stay) |
| `undo.json` | The last automatic clean, so Undo still works after a restart |
| `paused-builds.json` | Builds RamClean has paused, so they can be started again after a crash; removed when none are paused |
| `training.jsonl` | Your answers: each app's features at that moment and Quit / Keep |
| `meta.json` | When RamClean started watching |
| `disk-report.json` | The last disk scan, so "What to clear" opens instantly |
| `scan-memory.json` | What the last walk of your home folder found (used when Spotlight isn't indexing it) and the last list of unavailable simulators, so refreshes don't redo them |
| `heartbeat` | A sign of life about once a minute, so RamClean Keeper can tell if RamClean has frozen |
| `last-close.json`, `quit-note` | Why RamClean last closed without you quitting it, until it's in the Activity Log |
| `notification-errors.log` | Notifications macOS refused, if any |
| `….damaged-….json` | A file RamClean couldn't read, kept in case you want it back |
| `folder-sizes.json` | How big your biggest folders were on the last few days, to name what grew |
| `package-sizes.json` | Remembered sizes of installed packages and git data, so measuring is faster |
| `background-apps.json` | When menu bar and background apps last ran |
| `sizes.json` | Remembered folder sizes, so refreshes (even after a relaunch) only re-measure what changed |
| `feedback.jsonl` | Feedback you've written |

Preferences live in `UserDefaults` (domain `com.amalmehta.RamClean`). The trial start and licence are in the Keychain (service `com.amalmehta.RamClean.licence`), with a copy in the same `UserDefaults` domain. While RamClean is free (`ProductConfig.isFree`) only the `UserDefaults` copy is used and the Keychain isn't touched.
