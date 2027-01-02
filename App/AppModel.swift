import AppKit
import Combine
import CoreGraphics
import os
import RamCleanCore
import SystemConfiguration

/// The running brain of the app: samples every few seconds, keeps the habit log,
/// scores apps, sends suggestions and carries out your answers.
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel(directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("RamClean", isDirectory: true))

    // Not `private` where App/AppModel+*.swift use it; views only read.

    // These change on every check. They only redraw the UI while some of it is on screen;
    // otherwise it catches up when it's next shown (`watchVisibility`).
    private(set) var system: SystemSnapshot? { willSet { uiWillChange() } }
    private(set) var assessments: [Assessment] = [] { willSet { uiWillChange() } }
    /// The menu bar item, always on screen, so it watches only what it shows.
    let menuBar = MenuBarStatus()
    /// Memory and CPU every 2 seconds while there's something on screen to show them.
    let live = LiveReadings()
    /// What just quit and the memory it gave back, for a few seconds.
    @Published private(set) var freed: Freed?
    private var freedClears: Task<Void, Never>?
    @Published private(set) var modelStatus = ModelStatus()
    @Published private(set) var events: [HabitEvent] = []
    @Published var awaitingForceQuit: Set<String> = []
    /// Apps asked to quit that haven't exited yet, so their Quit button can show progress.
    @Published var quitting: Set<String> = []
    /// Protected apps you chose to quit, with the memory each was using, until they exit.
    private var quitByChoice: [String: UInt64] = [:]
    /// Apps whose memory has swelled since they started, by key: restarting frees the growth.
    private(set) var grown: [String: MemoryGrowth.Growth] = [:] { willSet { if newValue != grown { uiWillChange() } } }
    /// Days until the disk reaches its alert line at the current rate, when it's shrinking.
    private(set) var diskFullInDays: Double? { willSet { if newValue != diskFullInDays { uiWillChange() } } }
    /// Suggestions and alerts are held until then (from the menu bar: a call, a presentation).
    @Published private(set) var pausedUntil: Date? = UserDefaults.standard.object(forKey: AppModel.pausedKey) as? Date
    var notificationsPaused: Bool { pausedUntil.map { $0 > Date() } ?? false }
    private static let pausedKey = "RamCleanNotificationsPausedUntil"
    @Published private(set) var isTraining = false
    /// When automatic cleans last ran (each half separately). Saved in UserDefaults.
    @Published var autoCleanClock: AutoCleanClock = AppModel.loadAutoCleanClock()
    /// The last automatic clean, for Undo (in the Activity Log, and on its notification): what it
    /// said, the folders it trashed and the apps it quit. Kept until Undo or Dismiss, through
    /// RamClean restarts too (undo.json, up to a week).
    @Published var lastAutoClean: AutoCleanUndo? {
        didSet { if lastAutoClean != oldValue { AutoCleanUndo.save(lastAutoClean, to: undoURL) } }
    }
    private var undoURL: URL { dataDirectory.appendingPathComponent("undo.json") }
    var autoCleaning = false
    /// The most memory each heavy app (a gigabyte or more) has been seen using, by key, so making
    /// room knows one when it opens. Saved in UserDefaults; only grows by 10% steps, so rarely written.
    var heavyPeakMB: [String: Double] = UserDefaults.standard.dictionary(forKey: AppModel.heavyPeakKey) as? [String: Double] ?? [:]
    static let heavyPeakKey = "RamCleanHeavyApps"
    /// Apps slowed down for burning CPU in the background (see `Ease`). Saved, so a crash can't
    /// leave one slowed for good.
    @Published var easeLedger = EaseLedger() {
        didSet { if easeLedger != oldValue { Self.saveEased(easeLedger) } }
    }
    /// Each automatically quit app's features at the moment it was quit, so reopening it soon
    /// after can teach the model "keep". In memory only: a RamClean restart forgets them.
    var autoQuitFeatures: [String: FeatureVector] = [:]
    static let autoCleanSource = "auto clean"
    static let autoCleanClockKey = "RamCleanAutoCleanClock"
    /// Called with the report when the disk scan now running (or the next one) finishes.
    var scanWaiters: [(DiskReport) -> Void] = []
    @Published var diskReport: DiskReport? {
        didSet { diskOverview = diskReport?.overview }
    }
    /// Totals, per-section lists and lookups for `diskReport`, worked out once per change.
    @Published private(set) var diskOverview: DiskReport.Overview?
    @Published var diskScanStep: String?
    /// What has been filling the disk, from the last two measurements of its folders.
    @Published var diskGrowth: DiskGrowth?
    var folderSizes: FolderSizeLog
    var measuringFolders = false
    /// When menu bar and background apps last ran, for telling unused apps apart.
    private(set) var backgroundApps: BackgroundAppLog
    private var lastForgot: Date?
    /// Items being moved to the Trash right now.
    @Published var trashingPaths: Set<String> = []
    /// The last batch moved to the Trash and where each one ended up, so it can be put back.
    @Published var lastTrashed: (items: [TrashedItem], bytes: Int64)?
    /// Paths being moved off the Mac right now.
    @Published var movingPaths: Set<String> = []
    /// Items whose cleanup command (brew cleanup, simctl delete unavailable) is running.
    @Published var cleaningPaths: Set<String> = []
    /// Set by "Show recommendations" on an alert; the Overview opens that bar's list.
    @Published var requestedPanel: UsagePanel?
    /// Set by tapping the weekly summary notification; the main window switches to that section.
    @Published var requestedSection: SidebarItem?
    /// Opens the main window; provided by a SwiftUI view that has `openWindow`.
    var openMainWindow: (() -> Void)?
    /// Opens Settings; provided by a SwiftUI view that has `openSettings`.
    var openSettings: (() -> Void)?
    @Published var settingsTab: SettingsTab = .general
    /// Trial, licensed, offline or expired. Watching always works; acting needs this to unlock.
    @Published var licence: LicenceState = .salesNotSetUp
    @Published var licenceRecord: LicenceRecord?
    /// Why the licence was removed at the last check (refunded, deactivated elsewhere), if it was.
    @Published var licenceProblem: String?
    @Published var prefs: Preferences {
        didSet {
            guard prefs != oldValue else { return }
            Self.savePrefs(prefs)
            thresholds.prefs = prefs
            buildCount.prefs = prefs
            if prefs.checkInterval != oldValue.checkInterval { scheduleTimer() }
            tick()
        }
    }

    let dataDirectory: URL
    let habitStore: HabitStore
    let model: DeadweightModel
    /// Apps RamClean quit, followed for 30 minutes to learn whether you wanted them back.
    let kills: KillLedger
    let notifier = Notifier()
    let licensing: Licensing
    /// Folder sizes remembered between disk scans (and app launches, via sizes.json), so
    /// refreshes only re-measure what changed.
    let sizeCache: SizeCache
    /// The last home-folder walk (used when Spotlight isn't indexing it) and simulator list, via scan-memory.json.
    let scanMemory: ScanMemory

    private var processSampler = ProcessSampler()
    private let runningApps = RunningAppList()
    private var systemSampler = SystemSampler()
    /// Lives on `samplingQueue` with the samplers.
    private var activeWork = ActiveWorkTracker()
    /// The builds working in the last check, for the "too many builds at once" alert.
    private var builds: [BuildJob] = [] {
        didSet {
            let extra = BuildPause.extras(builds, limit: Int(prefs.maxBuildsAtOnce)).count
            if extra != extraBuilds { extraBuilds = extra }
        }
    }
    /// How many of them are over the limit: what the menu bar's Pause button would stop. Only
    /// published when it changes, so a check doesn't redraw the panel for nothing.
    @Published private(set) var extraBuilds = 0
    /// Builds RamClean has paused and owes a restart; saved so a crash can't leave them stopped.
    @Published private(set) var pausedBuilds: [PausedBuild] = []
    /// Why notifications aren't reaching you, for the menu bar panel; nil when they are.
    @Published var notificationTrouble: NotificationTrouble?
    private let buildPauser = BuildPauser()
    private var pausedBuildsURL: URL { dataDirectory.appendingPathComponent("paused-builds.json") }
    private var cpuHistory = CPUHistory()
    private var memoryGrowth = MemoryGrowth()
    private var diskHistory: DiskHistory
    private var diskHistoryURL: URL { dataDirectory.appendingPathComponent("disk-history.json") }
    /// Apps being restarted: opened again as soon as they exit.
    var pendingRelaunch: Set<String> = []
    /// Since when nobody has been at the Mac; nil while someone is.
    var awaySince: Date?
    /// When each app was last restarted while you were away, so it's once a day at most.
    var awayRestarts: [String: Date] = UserDefaults.standard.dictionary(forKey: AppModel.awayRestartsKey) as? [String: Date] ?? [:]
    var awayRestarting = false
    /// Restarted since you left, for the one notice when you're back.
    var awayRestartsDone: [(name: String, freed: UInt64)] = []
    private static let lastForecastKey = "RamCleanLastDiskForecastAlert"
    private static let lastFastLossKey = "RamCleanLastFastDiskLossAlert"
    private var fastLossAlert = FastLossAlert()
    /// Reading every process, the system numbers and Core Audio takes 50–150 ms per check
    /// (nearly a second the first time), so it happens here rather than on the main thread.
    /// A check that's still running when the next is due is skipped, so a busy Mac only makes
    /// checks later, never pile up.
    /// Utility, not background: on a Mac with every core busy, macOS gives background work almost
    /// no time, so a check took minutes and no alert went out exactly when one was due
    /// (2026-12-31, under 7 builds). A check is short, so the higher priority costs little.
    private var samplingQueue = AppModel.makeSamplingQueue()
    private static func makeSamplingQueue() -> DispatchQueue { DispatchQueue(label: "com.amalmehta.RamClean.sampling", qos: .utility) }
    /// One check at a time, and a check that never comes back is given up on (`CheckGuard`).
    private var checkGuard = CheckGuard()
    /// Read on `samplingQueue`: audio changes are pushed to us, sleep assertions read once a minute.
    private let audio = AudioMonitor()
    private var assertions = AssertionCache()
    /// Checking one last time that an app isn't busy before suggesting it.
    private var confirming = false
    /// Held for as long as RamClean runs.
    private var awake: NSObjectProtocol?
    private var calm = false
    /// Far more wants the cores than there are: checks come less often, and measuring folders waits.
    private(set) var overload = OverloadWatch()
    private var memoryCritical = false
    /// Since when folders have been due for measuring, while an overload puts it off.
    var measureDueSince: Date?
    private var uiStale = false, wasVisible = false
    private var timer: Timer?
    private var checkEvery: TimeInterval = 15
    private var lastBeat = -TimeInterval.infinity
    /// Screen locked, display asleep, or another user switched in: checks relax to once a minute.
    private var screenLocked = false, screensAsleep = false, sessionInactive = false
    private var away: Bool { screenLocked || screensAsleep || sessionInactive }
    private var relief = ReliefSchedule(start: Date())
    private var pressureSource: DispatchSourceMemoryPressure?
    var frontmost: (key: String, name: String)?
    /// When each app was in front lately, so quitting one you weren't using teaches the model.
    private var foreground = ForegroundLog()
    /// Each app's most recent assessment, kept after it drops out of `assessments` so a quit
    /// can be learned from with the numbers it had while running.
    private var lastAssessed: [String: Assessment] = [:]
    /// Manual quits learned in the last half hour, flipped to "keep" if the app is reopened.
    private var recentManualQuits = RecentManualQuits()
    private var lastCredit = Date()
    private var lastNotified: [String: Date] = [:]
    private var lastAnyNotification: Date?
    private lazy var thresholds = ThresholdMonitor(prefs: prefs)
    private lazy var buildCount = BuildCountMonitor(prefs: prefs)
    /// The disk alert waits for a fresh scan so it can name what to clear.
    var diskAlertWaitingForScan = false
    private var observers: [NSObjectProtocol] = []
    private var started = false
    var checkingLicence = false
    var lastLicenceAlert = Date.distantPast

    /// The app uses `shared`; tests make their own with a temporary folder.
    init(directory: URL) {
        dataDirectory = directory
        habitStore = HabitStore(directory: dataDirectory)
        model = DeadweightModel(directory: dataDirectory)
        kills = KillLedger(directory: dataDirectory)
        // Two copies of the trial clock and licence, so deleting preferences doesn't reset the trial.
        // While RamClean is free there's no trial or licence to protect, so the keychain is left alone:
        // reading it made macOS ask for the login password whenever the app's signature changed
        // (every ad-hoc signed rebuild, and "Always Allow" only trusts the copy you clicked it for).
        let config = ProductConfig.ramClean
        licensing = Licensing(config: config,
                              stores: config.isFree ? [DefaultsStore()]
                                  : [KeychainStore(service: "com.amalmehta.RamClean.licence"), DefaultsStore()],
                              http: URLSessionHTTPClient(),
                              instanceName: SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "Mac")
        prefs = Self.loadPrefs()
        sizeCache = SizeCache(contentsOf: dataDirectory.appendingPathComponent("sizes.json"))
        scanMemory = ScanMemory(contentsOf: dataDirectory.appendingPathComponent("scan-memory.json"))
        try? FileManager.default.removeItem(at: dataDirectory.appendingPathComponent("home-walk.json")) // replaced by scan-memory.json
        diskHistory = DiskHistory(contentsOf: dataDirectory.appendingPathComponent("disk-history.json"))
        folderSizes = FolderSizeLog(contentsOf: dataDirectory.appendingPathComponent("folder-sizes.json"))
        backgroundApps = BackgroundAppLog(contentsOf: dataDirectory.appendingPathComponent("background-apps.json"), now: Date())
        diskGrowth = folderSizes.growth
        // Last disk scan, so "What to clear" opens instantly; it refreshes in the background.
        if let data = try? Data(contentsOf: dataDirectory.appendingPathComponent("disk-report.json")),
           let saved = try? HabitStore.decoder.decode(DiskReport.self, from: data) {
            diskReport = saved
        }
        lastAutoClean = AutoCleanUndo.load(from: dataDirectory.appendingPathComponent("undo.json"), now: Date())
        modelStatus = model.status
        events = habitStore.recentEvents
        licence = licensing.state()
        licenceRecord = licensing.record
    }

#if DEBUG
    /// For the page tests: shows these instead of what's running on this Mac.
    func show(_ s: SystemSnapshot, _ apps: [Assessment], diskFullInDays days: Double?) {
        system = s; assessments = apps; diskFullInDays = days
        for i in 0..<30 {
            var then = s
            then.usedMemory = s.usedMemory - UInt64(29 - i) << 27
            then.cpuPercent = s.cpuPercent + Double(i * 7 % 20)
            live.note(then, at: Date().addingTimeInterval(Double(i - 29) * 6))
        }
        freed = Freed(names: ["Preview"], bytes: 1 << 30)
    }

    func show(builds jobs: [BuildJob]) { builds = jobs }
#endif

    func start() {
        guard !started else { return }
        started = true
        notifier.onAction = { [weak self] action, info in self?.handle(action, info: info) }
        notifier.setUp()
        notifier.onTrouble = { [weak self] in self?.notificationTrouble = $0 }
        if let closed = CloseReport.take(from: dataDirectory) {
            habitStore.log(.reopened, key: "com.amalmehta.RamClean", name: "RamClean", detail: closed.reason, at: closed.date)
            refreshEvents()
        }
        restoreLeftoverEase()
        resumeAllBuilds() // anything a crash left paused
        observeWorkspace()
        observePresence()
        watchVisibility()
        watchMemoryPressure()
        if let app = NSWorkspace.shared.frontmostApplication {
            frontmost = (Self.key(app), Self.name(app))
            foreground.activated(Self.key(app), at: Date())
        }
        // The model trained last time is reused when there are no new answers since.
        if model.restoredFromDisk { modelStatus = model.status } else { retrain() }
        removeRestartsOnce()
        // Hidden, RamClean would be put in App Nap: lowest priority and late timers, so on a busy Mac
        // checks came minutes apart. The Mac can still sleep.
        awake = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                      reason: "Watching memory")
        tick()
        scheduleTimer()
        observers.append(NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.scheduleTimer() }
        })
    }

    /// In Low Power Mode or while you're away, checks at most once a minute. The timer has 10%
    /// tolerance so macOS can fire it together with other wake-ups (`CheckSchedule`).
    private func scheduleTimer() {
        timer?.invalidate()
        let schedule = CheckSchedule(every: prefs.checkInterval, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled, away: away,
                                     calm: calm && !uiVisible, overloaded: overload.isOverloaded && !memoryCritical)
        checkEvery = schedule.interval
        beat()
        let t = Timer(timeInterval: schedule.interval, repeats: true) { [weak self] _ in
            // Straight from the timer, not in a task: those wait while one of RamClean's own
            // questions is on screen, and that isn't a freeze.
            MainActor.assumeIsolated { self?.beat() }
            Task { @MainActor in self?.tick() }
        }
        t.tolerance = schedule.tolerance
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Tells the Keeper the main thread is alive.
    private func beat() {
        let now = ProcessInfo.processInfo.systemUptime
        // A second's slack, as timers don't fire on the dot.
        guard started, now - lastBeat >= Heartbeat.spacing - 1 else { return }
        lastBeat = now
        Heartbeat(pid: getpid(), at: now, every: checkEvery).save(in: dataDirectory)
    }

    /// Follows whether anyone is at the Mac. Coming back reschedules and checks at once, so
    /// what you see is fresh.
    private func observePresence() {
        func on(_ center: NotificationCenter, _ name: Notification.Name, _ change: @escaping @MainActor (AppModel) -> Void) {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let wasAway = self.away
                    change(self)
                    guard self.away != wasAway else { return }
                    self.awaySince = self.away ? Date() : nil
                    self.scheduleTimer()
                    if !self.away { self.announceAwayRestarts(); self.tick() }
                }
            })
        }
        let ws = NSWorkspace.shared.notificationCenter, dist = DistributedNotificationCenter.default()
        on(ws, NSWorkspace.screensDidSleepNotification) { $0.screensAsleep = true }
        on(ws, NSWorkspace.screensDidWakeNotification) { $0.screensAsleep = false }
        on(ws, NSWorkspace.sessionDidResignActiveNotification) { $0.sessionInactive = true }
        on(ws, NSWorkspace.sessionDidBecomeActiveNotification) { $0.sessionInactive = false }
        on(dist, Notification.Name("com.apple.screenIsLocked")) { $0.screenLocked = true }
        on(dist, Notification.Name("com.apple.screenIsUnlocked")) { $0.screenLocked = false }
    }

    /// When macOS says memory is short, hand RamClean's free pages back straight away: a memory
    /// cleaner shouldn't sit on memory it isn't using. (macOS's malloc may already do some of
    /// this itself on a warning; doing it again is cheap and harmless.)
    private func watchMemoryPressure() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        source.setEventHandler { [weak self] in
            MemoryFootprint.returnFreePages()
            // Checks may be 30 s apart when things were calm; they aren't now.
            Task { @MainActor in
                guard let self else { return }
                self.setPace(calm: false, nil)
                self.tick()
            }
        }
        source.activate()
        pressureSource = source
    }

    /// Reschedules only on a change. While memory is critical an overload doesn't slow the checks:
    /// running out is worse than the little each one costs.
    private func setPace(calm nowCalm: Bool, _ s: SystemSnapshot?) {
        let wasSlowed = overload.isOverloaded && !memoryCritical
        if let s {
            overload.update(loadPerCore: Ease.loadPerCore() ?? 0)
            memoryCritical = s.pressure == .critical
        }
        guard nowCalm != calm || (overload.isOverloaded && !memoryCritical) != wasSlowed else { return }
        calm = nowCalm
        scheduleTimer()
    }

    // MARK: - Redrawing only what's seen

    /// One of RamClean's windows, or the menu bar panel, is at least partly on screen.
    private var uiVisible: Bool {
        NSApp.windows.contains { $0.isVisible && $0.occlusionState.contains(.visible) && !$0.className.contains("StatusBar") }
    }

    private func uiWillChange() {
        if uiVisible { objectWillChange.send() } else { uiStale = true }
    }

    /// Each time RamClean loses focus, AppKit draws a full-size picture of its window to show at the
    /// next launch: 9.6 MB, kept by malloc afterwards. The window fills with live data at once, so the
    /// picture isn't worth it. Its place and size still restore. Covers every window, not just the one
    /// that changed: a window restored behind other apps at login gets no notice of its own.
    private static func stopWindowPictures() { NSApp.windows.forEach { $0.disableSnapshotRestoration() } }

    /// Catches the UI up, and checks at once, when a window or the menu bar panel comes on screen.
    private func watchVisibility() {
        Self.stopWindowPictures()
        for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didBecomeKeyNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    Self.stopWindowPictures()
                    guard let self else { return }
                    let visible = self.uiVisible
                    if visible != self.wasVisible {
                        self.wasVisible = visible
                        if !visible { self.relief.windowClosed(now: Date()) }
                        if self.calm { self.scheduleTimer() }
                    }
                    if visible { self.notifier.checkAllowed() }
                    self.live.run(visible)
                    guard visible, self.uiStale else { return }
                    self.uiStale = false
                    self.objectWillChange.send()
                    self.tick()
                }
            })
        }
    }

    // MARK: - Sampling

    /// Samples on `samplingQueue`, then judges the results on the main thread. A check that
    /// arrives while one is still sampling is skipped, unless that one has been gone so long it
    /// must be stuck: then it's left behind and this one reads with everything new, since the
    /// stuck one may be holding any of the old readers or their queue.
    func tick() {
        let check: Int
        switch checkGuard.start(uptime: ProcessInfo.processInfo.systemUptime) {
        case .wait: return
        case .go(let id): check = id
        case .replace(let id):
            check = id
            Self.checkLog.error("A check didn't come back; starting again without it (\(self.checkGuard.givenUp, privacy: .public) so far, next wait \(Int(self.checkGuard.wait), privacy: .public) s)")
            samplingQueue = Self.makeSamplingQueue()
            systemSampler = SystemSampler(); processSampler = ProcessSampler()
            activeWork = ActiveWorkTracker(); assertions = AssertionCache()
        }
        let running = runningApps.list()
        if backgroundApps.note(running.filter { !$0.isRegular }.compactMap(\.bundleID), at: Date()) {
            backgroundApps.save(to: dataDirectory.appendingPathComponent("background-apps.json"))
        }
        let systemSampler = systemSampler, processSampler = processSampler, activeWork = activeWork, audioMonitor = audio, assertions = assertions
        let pausedPIDs = Set(pausedBuilds.map(\.pid))
        samplingQueue.async {
            audioMonitor.warm() // answers while the processes are read
            let snapshot = systemSampler.sample()
            let tree = ProcessTree(processSampler.sample())
            let groups = AppGrouper.group(tree, apps: running)
            let now = Date()
            let audio = audioMonitor.pids(now: now)
            let onCall = CallHold.app(recording: audioMonitor.micPids(), groups: groups)
            // Which apps are mid-build, running an agent, playing sound or keeping the Mac awake:
            // worked out here, once per check, so judging on the main thread only looks it up.
            var found = activeWork.update(groups: groups, tree: tree, assertions: assertions.latest(now: now),
                                          audioPIDs: audio, now: now)
            BuildPause.markBusy(&found, groups: groups, tree: tree, paused: pausedPIDs)
            let busy = found
            let builds = BuildLoad.builds(in: tree)
            Task { @MainActor in
                guard self.checkGuard.finish(check) else { return } // given up on: this is old
                self.builds = builds
                self.tendPausedBuilds()
                self.assess(snapshot, groups, audio: audio, busy: busy, onCall: onCall)
                Self.clearFinishedObjects()
            }
        }
    }

    /// AppKit empties the main thread's autorelease pool only after handling an event. RamClean runs
    /// from timers, often with nobody clicking in it, so finished objects piled up: about 2 MB for
    /// every 10 times the window was shown. An event that means nothing makes AppKit empty it.
    private static func clearFinishedObjects() {
        guard let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                             windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) else { return }
        NSApp.postEvent(event, atStart: false)
    }

    private func assess(_ snapshot: SystemSnapshot, _ groups: [AppGroup], audio: Set<Int32>, busy: [String: ActiveWorkReason],
                        onCall: String? = nil) {
        let now = Date()
        // Always updated, so turning the setting on mid-call doesn't restart the two hours.
        let held = callHold.update(micInUse: onCall != nil, now: now)
        let holder = prefs.holdQuestionsOnCalls && held ? onCall : nil
        if holder != heldForCall { heldForCall = holder } // only on a change, so the panel isn't redrawn each check
        creditForeground(now: now)
        let averages = cpuHistory.record(groups, now: now)
        let assessor = Assessor(prefs: prefs, frontmostKey: frontmost?.key, selfBundleID: Bundle.main.bundleIdentifier,
                                audioPIDs: audio, activeWork: busy, cpuAverages: averages,
                                unsettled: cpuHistory.unsettled, now: now)
        let store = habitStore, model = model
        let days = store.recentDays(now)
        let result = assessor.assess(groups, stats: { store.stats(for: $0, now: now, days: days) }, score: { model.score($0) })

        system = snapshot
        menuBar.update(snapshot)
        live.note(snapshot)
        setPace(calm: CheckSchedule.isCalm(snapshot, prefs: prefs), snapshot)
        assessments = result
        // Only Dock apps: a quit is learned from only for those, and every other group (hundreds of
        // background processes) was copied in on each check and never taken out.
        for a in result where a.group.kind == .app { lastAssessed[a.group.habitKey] = a }
        noteHeavyApps(result)
        // A "Quit?" already on screen is wrong once the app gets busy: take it back.
        let busyKeys = result.compactMap { a -> String? in
            guard case .protected(.busy) = a.verdict, lastNotified[a.group.habitKey] != nil else { return nil }
            return a.group.habitKey
        }
        if !busyKeys.isEmpty { notifier.withdraw(busyKeys.map { "suggest-\($0)" }) }
        memoryGrowth.record(groups, now: now)
        grown = Dictionary(groups.compactMap { g in memoryGrowth.growth(of: g, now: now).map { (g.habitKey, $0) } },
                           uniquingKeysWith: { a, _ in a })
        if diskHistory.record(free: snapshot.diskFree, at: now) { diskHistory.save(to: diskHistoryURL) }
        let floor = Int64(Double(snapshot.diskTotal) * (1 - prefs.diskAlertUsedPercent / 100))
        diskFullInDays = diskHistory.daysUntil(free: floor, now: now)
        measureFoldersIfDue(free: snapshot.diskFree, now: now)
        forgetGoneAppsIfDue(now: now)
        if !notificationsPaused, !holdingForCall, !checkFastDiskLoss(snapshot, now: now) { checkDiskForecast(snapshot, now: now) }
        for (r, outcome) in kills.expire(now: now) { resolve(r, outcome, at: now) }
        learnSettledQuits(now: now)
        habitStore.saveIfDue(now: now)
        if logCanBeTidied { habitStore.tidyLogIfDue(now: now) }
        if relief.due(now: now) {
            // A little later, so what `clearFinishedObjects` frees after this check goes back too.
            DispatchQueue.global(qos: .background).asyncAfter(deadline: .now() + 2) { MemoryFootprint.returnFreePages() }
        }

        checkEase(result, now: now)
        if pausedUntil.map({ $0 <= now }) ?? false { resumeNotifications() }
        guard !notificationsPaused else { return }
        if !holdingForCall { checkWeeklySummary(now: now) }
        let policy = SuggestionPolicy(prefs: prefs)
        if !holdingForCall, !confirming, let pick = policy.pick(from: result, system: snapshot, lastNotified: lastNotified,
                                  lastAnyNotification: lastAnyNotification, history: { store.suggestionHistory(for: $0) },
                                  ignoredInARow: SuggestionPolicy.ignoredInARow(habitStore.recentEvents),
                                  eased: easeLedger.keys, now: now) {
            confirmThenSuggest(pick)
        }
        checkThresholds(snapshot, result, now: now)
        checkAutoClean(snapshot, result, now: now)
        checkAwayRestart(result, now: now)
        checkStuck(result, now: now)
        updateLicence()
    }

    func pauseNotifications(for seconds: TimeInterval) {
        pausedUntil = Date().addingTimeInterval(seconds)
        UserDefaults.standard.set(pausedUntil, forKey: Self.pausedKey)
    }

    func resumeNotifications() {
        pausedUntil = nil
        UserDefaults.standard.removeObject(forKey: Self.pausedKey)
    }

    /// Credits the frontmost app with the time since the last tick — but only while
    /// you're actually at the Mac (input in the last 2 minutes).
    private func creditForeground(now: Date) {
        defer { lastCredit = now }
        guard let f = frontmost else { return }
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        guard idle < 120 else { return }
        habitStore.creditForeground(key: f.key, name: f.name, seconds: min(now.timeIntervalSince(lastCredit), 120), at: now)
    }

    /// Saves the habit log now, with usage time up to this moment. On quit and before sleep,
    /// since between those it's only written every few minutes.
    func saveHabits() {
        creditForeground(now: Date())
        habitStore.save()
    }

    private func observeWorkspace() {
        let nc = NSWorkspace.shared.notificationCenter
        observers.append(nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveHabits() }
        })
        func app(_ n: Notification) -> NSRunningApplication? { n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication }
        observers.append(nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let a = app(n) else { return }
            Task { @MainActor in
                guard let self else { return }
                self.creditForeground(now: Date())
                self.frontmost = (Self.key(a), Self.name(a))
                self.endEase(Self.key(a))
                self.foreground.activated(Self.key(a), at: Date())
                self.habitStore.markActive(key: Self.key(a), name: Self.name(a), at: Date())
            }
        })
        observers.append(nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let a = app(n) else { return }
            Task { @MainActor in self?.launched(a) }
        })
        observers.append(nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let a = app(n) else { return }
            Task { @MainActor in
                guard let self else { return }
                let key = Self.key(a)
                // Asked before the lines below clear RamClean's own bookkeeping for this quit.
                self.learnFromManualQuit(a, key: key)
                self.exited(key, name: Self.name(a))
                if a.activationPolicy == .regular, !TestBuild.isOne(path: a.bundleURL?.path) {
                    self.habitStore.noteClosed(key: key, at: Date())
                    self.habitStore.log(.terminated, key: key, name: Self.name(a), at: Date())
                    self.refreshEvents()
                }
            }
        })
    }

    /// An app is gone: finish whatever RamClean was doing about it.
    private func exited(_ key: String, name: String) {
        if pendingRelaunch.remove(key) != nil { relaunch(key: key) }
        let wasQuitting = quitting.remove(key) != nil
        if awaitingForceQuit.remove(key) != nil || wasQuitting { appExited(key) }
        // Its "Quit?" and "didn't quit" notifications are moot now, however it quit.
        notifier.withdraw(["suggest-\(key)", "force-\(key)"])
        // An automatic clean sends one notice for everything it did, not one per app.
        if let r = kills.noteTerminated(key: key, at: Date()), r.source != Self.autoCleanSource {
            announceQuit(r)
            showFreed(name, r.memoryBytes ?? 0)
        }
        if let memory = quitByChoice.removeValue(forKey: key) {
            habitStore.log(.quitByChoice, key: key, name: name, bytes: memory, at: Date())
            refreshEvents()
            showFreed(name, memory)
        }
    }

    /// Several quits close together add up in one note.
    private func showFreed(_ name: String, _ bytes: UInt64) {
        freed = Freed(names: (freed?.names ?? []) + [name], bytes: (freed?.bytes ?? 0) + bytes)
        freedClears?.cancel()
        freedClears = Task {
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { freed = nil }
        }
    }

    /// You quit an app yourself (Cmd-Q, the Dock) that you weren't using and RamClean doesn't
    /// protect: that's a "deadweight" answer, learned from with its last numbers.
    private func learnFromManualQuit(_ a: NSRunningApplication, key: String) {
        let now = Date()
        defer {
            foreground.forget(key)
            lastAssessed[key] = nil
        }
        let last = lastAssessed[key]
        let byRamClean = quitting.contains(key) || awaitingForceQuit.contains(key) || pendingRelaunch.contains(key)
            || quitByChoice[key] != nil
            || kills.pending.contains { $0.key == key }
        let alwaysKept = prefs.alwaysKeep.contains(key) || prefs.matches(prefs.alwaysKeep, a.bundleIdentifier)
        guard ManualQuit.shouldLearn(isRegular: a.activationPolicy == .regular, quitByRamClean: byRamClean,
                                     alwaysKept: alwaysKept, verdict: last?.verdict,
                                     wasInUse: foreground.wasInUse(key, at: now)),
              let features = last?.features,
              !TestBuild.isOne(path: a.bundleURL?.path), habitStore.launches(of: key, on: now) < TestBuild.launchesPerDay,
              !ManualQuit.learnedToday(key, in: model.examples, now: now),
              licensing.state().unlocksActions // like a tapped answer, but never asks for a licence
        else { return }
        recentManualQuits.quit(TrainingExample(date: now, features: features, label: .deadweight, source: ManualQuit.source))
    }

    /// Learns from your own quits once they've lasted longer than a restart would.
    private func learnSettledQuits(now: Date) {
        let settled = recentManualQuits.settled(at: now)
        guard !settled.isEmpty else { return }
        settled.forEach(model.add)
        modelStatus = model.status
        scheduleRetrain()
    }

    /// Answers learned from quitting apps yourself, for the Model tab.
    var manualQuitAnswers: Int { model.count(source: ManualQuit.source) }

    private func launched(_ a: NSRunningApplication) {
        guard a.activationPolicy == .regular else { return }
        let key = Self.key(a), name = Self.name(a), now = Date()
        notifier.withdraw(["quit-done-\(key)"]) // nothing left to relaunch
        // One you're building opens over and over: not logged, and no sign you wanted the app back.
        guard !TestBuild.isOne(path: a.bundleURL?.path) else { return }
        habitStore.recordLaunch(key: key, name: name, at: now)
        if let hit = kills.noteLaunch(key: key, at: now) { resolve(hit.record, hit.outcome, at: now) }
        // Reopened soon after you quit it yourself: you wanted it, so that answer becomes "keep".
        // Within a couple of minutes it was only a restart, and nothing is learned.
        learnSettledQuits(now: now)
        makeRoom(for: key, name: name, bundleID: a.bundleIdentifier, now: now)
        if let quitAt = recentManualQuits.reopened(key, at: now),
           model.relabelLatest(key: key, since: quitAt, to: .keep, source: ManualQuit.reopenedSource) {
            modelStatus = model.status
            scheduleRetrain()
        }
        refreshEvents()
    }

    /// A kill's 30-minute window has closed (or you reopened the app sooner): log how it
    /// went, and if you wanted it back, flip that answer to "keep" so the model learns.
    private func resolve(_ r: KillRecord, _ outcome: KillOutcome, at now: Date) {
        let automatic = r.source == Self.autoCleanSource
        let next = KillFollowUp(r, outcome, automatic: automatic, now: now)
        let features = automatic ? autoQuitFeatures.removeValue(forKey: r.key) : nil
        if next.lesson == .keep {
            habitStore.recordDecision(next.kind, key: r.key, name: r.name, detail: next.detail, at: now)
        } else {
            habitStore.log(next.kind, key: r.key, name: r.name, detail: next.detail, at: now)
        }
        let asked = r.killedAt.addingTimeInterval(-60)
        var learned = false
        switch next.lesson {
        case .none: break
        case .takeBack: learned = model.removeLatest(key: r.key, since: asked, label: .deadweight)
        case .keep where automatic:
            // The quit itself was never an answer, so this is a new one. Staying closed teaches
            // nothing: the model never trains on its own picks.
            if let features {
                model.add(TrainingExample(date: now, features: features, label: .keep, source: Self.autoCleanSource))
                learned = true
            }
        case .keep: learned = model.relabelLatest(key: r.key, since: asked, to: .keep)
        }
        if learned {
            modelStatus = model.status
            scheduleRetrain()
        }
        refreshEvents()
    }

    private func announceQuit(_ r: KillRecord) {
        var body = r.memoryBytes.map { "Freed about \(Format.bytes($0)). " } ?? ""
        body += "Changed your mind? Relaunch it."
        notifier.quitDone(key: r.key, name: r.name, body: body)
    }

    // MARK: - Suggestions and answers

    /// Audio and sleep assertions may be up to a minute old, so look once more before asking.
    private func confirmThenSuggest(_ a: Assessment) {
        confirming = true
        Task {
            let busy = await isBusyNow(a.group.pids)
            confirming = false
            if busy { assertions.invalidate(); return } // the next check marks it busy
            guard !notificationsPaused, !holdingForCall, !Self.runningApps(a.group.habitKey).isEmpty else { return }
            suggest(a, now: Date())
        }
    }

    func isBusyNow(_ pids: [Int32]) async -> Bool {
        let audio = audio
        return await Task.detached(priority: .utility) { BusyNow.isBusy(pids: pids, audio: audio.fresh()) }.value
    }

    private func suggest(_ a: Assessment, now: Date) {
        lastNotified[a.group.habitKey] = now
        lastAnyNotification = now
        // Just the reason, so the body stays within two lines.
        let body = QuitReason.text(for: a, growth: grown[a.group.habitKey], now: now)
        notifier.suggest(key: a.group.habitKey, name: a.group.name, body: body)
        habitStore.recordSuggestion(key: a.group.habitKey, name: a.group.name, detail: "score \(Int(a.score * 100))%, \(Format.bytes(a.group.memoryBytes))", at: now)
        refreshEvents()
    }

    private static let log = Logger(subsystem: "com.amalmehta.RamClean", category: "notifications")
    private static let checkLog = Logger(subsystem: "com.amalmehta.RamClean", category: "checks")

    func handle(_ action: Notifier.Action, info: [AnyHashable: Any]) {
        // Kept by macOS for a few days (`log show`): almost no suggestion is answered from its own
        // buttons, and this tells a press that never arrives from one nobody makes.
        Self.log.notice("Notification action \(action.rawValue, privacy: .public)")
        let key = info["key"] as? String ?? ""
        let resource = (info["resource"] as? String).flatMap(Resource.init(rawValue:))
        switch action {
        case .quit: quit(key: key, source: "notification")
        case .keep: keep(key: key, always: false, source: "notification")
        case .alwaysKeep: keep(key: key, always: true, source: "notification")
        case .forceQuit: forceQuit(key: key)
        case .relaunch: relaunch(key: key)
        case .alertFix: applyAlertFix(info)
        case .buildsResume: resumeAllBuilds()
        case .autoCleanUndo:
            let hadClean = lastAutoClean != nil
            if let problem = undoAutoClean() { notifier.problem(hadClean ? "Couldn't put everything back" : "Nothing to undo", problem) }
        case .autoCleanReview:
            openMainWindow?()
            NSApp.activate(ignoringOtherApps: true)
            requestedSection = .activity
        case .alertShow: if let resource { showRecommendations(resource) }
        case .alertSnooze:
            if let resource {
                thresholds.snooze(resource, until: Date().addingTimeInterval(3600))
                if resource == .cpu { buildCount.snooze(until: Date().addingTimeInterval(3600)) }
                habitStore.log(.thresholdAlert, key: resource.rawValue, name: resource.title, detail: "snoozed for an hour", at: Date())
                refreshEvents()
            }
        case .open:
            if let resource {
                showRecommendations(resource)
            } else if key == Notifier.weeklyKey {
                openMainWindow?()
                NSApp.activate(ignoringOtherApps: true)
                requestedSection = .thisWeek
            } else {
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    private static let restartsRemovedKey = "RamCleanRestartAnswersRemoved"
    /// The log keeps its old launches until they've been used to tell restarts apart.
    private var logCanBeTidied: Bool { UserDefaults.standard.bool(forKey: Self.restartsRemovedKey) }

    /// Once: takes out answers learned from apps you only restarted, then retrains (`RestartCleanup`).
    private func removeRestartsOnce() {
        guard !logCanBeTidied else { return removeTestBuildsOnce() }
        let directory = dataDirectory, model = model
        Task {
            await Task.detached(priority: .utility) { model.removeRestarts(events: HabitStore.allEvents(in: directory)) }.value
            UserDefaults.standard.set(true, forKey: Self.restartsRemovedKey)
            removeTestBuildsOnce()
            modelStatus = model.status
            if !model.reload() { retrain() }
        }
    }

    /// Once: takes out answers picked up from apps you were building (`TestBuild`), then retrains.
    private func removeTestBuildsOnce() {
        let done = "RamCleanTestBuildAnswersRemoved"
        guard !UserDefaults.standard.bool(forKey: done) else { return }
        let store = habitStore
        let dropped = model.removeTestBuilds { store.launches(of: $0, on: $1) }
        UserDefaults.standard.set(true, forKey: done)
        modelStatus = model.status
        if dropped > 0 { retrain() }
    }

    /// Once a day, forgets the usage of apps that haven't run for a while and aren't on this Mac
    /// anymore (`HabitStore.idleApps`): deleted apps and old builds of your own.
    private func forgetGoneAppsIfDue(now: Date) {
        if let last = lastForgot, (0..<86_400).contains(now.timeIntervalSince(last)) { return }
        lastForgot = now
        let idle = habitStore.idleApps(now: now)
        guard !idle.isEmpty else { return }
        Task {
            let gone = await Task.detached(priority: .utility) {
                idle.filter { key in
                    if key.hasPrefix("/") { return !FileManager.default.fileExists(atPath: key) }
                    return !NSWorkspace.shared.urlsForApplications(withBundleIdentifier: key)
                        .contains { !TestBuild.isOne(path: $0.path) && !$0.path.contains("/.Trash/") }
                }
            }.value
            habitStore.forgetGone(gone)
        }
    }

    // MARK: - Threshold alerts

    private func checkThresholds(_ s: SystemSnapshot, _ list: [Assessment], now: Date) {
        for r in thresholds.update(s, now: now) {
            switch r {
            case .memory: sendAlert(AlertRecommender.memory(s, list, grown: grown))
            case .cpu:
                // Folders are read only now, for the few builds the alert names.
                let content = AlertRecommender.cpu(s, list, builds: BuildLoad.withDetails(builds),
                                                   buildLimit: Int(prefs.maxBuildsAtOnce), eased: easeLedger.keys)
                if content.action?.kind == .pauseBuilds {
                    // The same alert the build count sends: once between them.
                    guard !buildCount.tooSoon(now: now) else { continue }
                    buildCount.noteAlert(now: now)
                }
                sendAlert(content)
            case .disk:
                switch DiskAlertSource.choose(scannedAt: diskReport?.scannedAt, scanning: diskScanStep != nil, now: now) {
                case .current: sendAlert(AlertRecommender.disk(s, diskReport, growth: diskGrowth))
                case .savedThenRescan:
                    sendAlert(AlertRecommender.disk(s, diskReport?.droppingMissing(), growth: diskGrowth))
                    scanDisk(byUser: false)
                case .waitForScan:
                    diskAlertWaitingForScan = true
                    scanDisk(byUser: false)
                }
            }
        }
        // Too many builds alerts on the count alone: CPU hovering at its line never gets there.
        if buildCount.update(builds: builds.count, now: now),
           let content = AlertRecommender.tooManyBuilds(s, BuildLoad.withDetails(builds), limit: Int(prefs.maxBuildsAtOnce)) {
            sendAlert(content)
        }
    }

    /// Warns when free space is going within hours, naming what grew once that's been measured.
    /// True when it did, so the slower forecast doesn't say the same again.
    private func checkFastDiskLoss(_ s: SystemSnapshot, now: Date) -> Bool {
        let loss = diskHistory.fastLoss(free: s.diskFree, now: now)
        let measured = loss.map { l in !measuringFolders && folderSizes.latest.map { $0 >= l.since } ?? false } ?? false
        let last = UserDefaults.standard.object(forKey: Self.lastFastLossKey) as? Date
        // Over its line the disk has its own alert.
        let enabled = prefs.alertsEnabled && !thresholds.isOver(.disk, s) && !thresholds.isSnoozed(.disk, now: now)
        guard fastLossAlert.isDue(enabled: enabled, loss: loss, measured: measured, lastSent: last, now: now), let loss else { return false }
        UserDefaults.standard.set(now, forKey: Self.lastFastLossKey)
        UserDefaults.standard.set(now, forKey: Self.lastForecastKey)
        sendAlert(AlertRecommender.diskFastLoss(s, diskReport?.droppingMissing(), growth: measured ? diskGrowth : nil, loss: loss, now: now))
        return true
    }

    /// Warns, at most once a day, when the disk will reach its alert line within three days at
    /// the current rate, naming what to clear from the last scan, before it's an emergency.
    private func checkDiskForecast(_ s: SystemSnapshot, now: Date) {
        let last = UserDefaults.standard.object(forKey: Self.lastForecastKey) as? Date
        guard DiskForecastAlert.isDue(enabled: prefs.alertsEnabled, fullInDays: diskFullInDays, lastSent: last, now: now),
              let days = diskFullInDays, let loss = diskHistory.lossPerDay(now: now) else { return }
        UserDefaults.standard.set(now, forKey: Self.lastForecastKey)
        sendAlert(AlertRecommender.diskForecast(s, diskReport?.droppingMissing(), growth: diskGrowth, days: days, lossPerDay: loss))
        if diskReport.map({ now.timeIntervalSince($0.scannedAt) > 6 * 3600 }) ?? true { scanDisk(byUser: false) }
    }

    func sendAlert(_ content: AlertContent) {
        notifier.alert(content)
        lastAnyNotification = Date()
        habitStore.log(.thresholdAlert, key: content.resource.rawValue, name: content.title, detail: content.body, at: Date())
        refreshEvents()
    }

    // MARK: - Pausing builds

    /// The "Pause N builds" button, on the alert and in the menu bar: stops the newest builds
    /// over the limit, as of the last check.
    func pauseExtraBuilds() {
        let now = Date()
        let stopped = stopExtraBuilds(now: now)
        guard let stopped else {
            notifier.problem("Couldn't pause builds", "RamClean couldn't save which ones it would stop, so it left them running. Your disk may be full.")
            return
        }
        guard !stopped.isEmpty else {
            notifier.problem("Nothing to pause", "No more builds than your limit are running now.")
            return
        }
        let notice = BuildPause.pausedNotice(stopped)
        notifier.buildsPaused(notice)
        habitStore.log(.thresholdAlert, key: Resource.cpu.rawValue, name: notice.title, detail: notice.body, at: now)
        refreshEvents()
    }

    /// Remembers them and stops them, with no notice. Returns the ones that were stopped, or nil
    /// when they couldn't be remembered, and so were left running.
    func stopExtraBuilds(now: Date) -> [PausedBuild]? {
        let extras = BuildPause.extras(BuildLoad.withDetails(builds), limit: Int(prefs.maxBuildsAtOnce))
        guard let stopped = BuildPause.pause(extras, with: buildPauser, alreadyPaused: pausedBuilds, savedTo: pausedBuildsURL, now: now) else { return nil }
        guard !stopped.isEmpty else { return [] }
        pausedBuilds += stopped
        builds.removeAll { b in stopped.contains { $0.pid == b.pid } }
        return stopped
    }

    /// Each check: continues what's left of builds that have ended, and one paused build once
    /// fewer than the limit are working.
    private func tendPausedBuilds() {
        guard !pausedBuilds.isEmpty else { return }
        let due = BuildPause.toResume(pausedBuilds, working: builds.count, limit: Int(prefs.maxBuildsAtOnce),
                                      isAlive: buildPauser.isAlive)
        guard !due.isEmpty else { return }
        for b in due { buildPauser.resume(b) }
        pausedBuilds.removeAll { due.contains($0) }
        BuildPause.save(pausedBuilds, to: pausedBuildsURL)
        if pausedBuilds.isEmpty { notifier.withdrawBuildsPaused() }
    }

    /// Continues every paused build now: the Resume button, quitting RamClean, and at launch
    /// for any a crash left stopped.
    func resumeAllBuilds() {
        for b in pausedBuilds + BuildPause.load(from: pausedBuildsURL) { buildPauser.resume(b) }
        pausedBuilds = []
        BuildPause.save([], to: pausedBuildsURL)
        notifier.withdrawBuildsPaused()
    }

    /// The one-tap fix from an alert: quit the top app, or trash the biggest rebuildable cache.
    private func applyAlertFix(_ info: [AnyHashable: Any]) {
        guard let kind = (info["fixKind"] as? String).flatMap(AlertAction.Kind.init(rawValue:)),
              let target = info["fixTarget"] as? String else { return }
        switch kind {
        case .quit: quit(key: target, source: "alert")
        case .restart: restart(key: target)
        case .pauseBuilds: pauseExtraBuilds()
        case .trash:
            let item = diskReport?.items.first { $0.path == target }
                ?? DiskItem(name: (target as NSString).lastPathComponent, path: target, bytes: nil, kind: .cache, reason: "")
            moveToTrash(item) { error in if let error { self.notifier.problem("Couldn't move \(item.name) to the Trash", error) } }
        }
    }

    func showRecommendations(_ r: Resource) {
        openMainWindow?()
        NSApp.activate(ignoringOtherApps: true)
        requestedPanel = UsagePanel(rawValue: r.rawValue)
    }

    /// Asks the app to quit normally, so it can save or prompt. Apps with unsaved changes, or
    /// the one you're using, need a confirmation first. The unsaved check runs off the main
    /// thread, and the quit request goes out before any bookkeeping.
    ///
    /// Works for protected apps too: protection limits what RamClean suggests, not what you do.
    /// Quitting one teaches nothing, since you may well need it again later.
    func quit(key: String, source: String) {
        let apps = Self.runningApps(key)
        guard !apps.isEmpty, !quitting.contains(key), allowed("Quitting apps") else { return }
        let name = Self.name(apps[0])
        let pids = apps.map(\.processIdentifier), front = apps.contains(where: \.isActive)
        let assessment = assessments.first { $0.group.habitKey == key }
        var protection: ProtectionReason?
        if case .protected(let reason) = assessment?.verdict { protection = reason }
        // Tapping Quit on a notification answers its suggestion, whatever the app has done since.
        let byChoice = protection != nil && source != "notification" && source != "alert"
        quitting.insert(key)
        Task {
            let unsaved = await Self.anyUnsavedDocuments(pids)
            if let risk = QuitRisk.reason(unsaved: unsaved, front: front, protection: protection), !confirmQuit(name: name, reason: risk) {
                quitting.remove(key)
                lastNotified[key] = Date()
                return
            }
            let apps = Self.runningApps(key)
            guard !apps.isEmpty else { quitting.remove(key); return }
            if byChoice {
                quitByChoice[key] = assessment?.group.memoryBytes ?? 0
                apps.forEach { $0.terminate() }
                watchQuit(key: key, name: name, pids: pids)
                return
            }
            apps.forEach { $0.terminate() }

            let now = Date()
            let memory = assessments.first { $0.group.habitKey == key }?.group.memoryBytes
            kills.recordKill(KillRecord(key: key, name: name, killedAt: now, source: source, memoryBytes: memory))
            record(key: key, label: .deadweight, source: source)
            habitStore.recordDecision(.quitBySuggestion, key: key, name: name, detail: "from \(source)", bytes: memory, at: now)
            refreshEvents()
            watchQuit(key: key, name: name, pids: pids)
        }
    }

    /// Quits several apps after one confirmation that names them and what they'd free.
    func quitAll(_ apps: [Assessment]) {
        guard !apps.isEmpty, allowed("Quitting apps") else { return }
        let total = apps.reduce(UInt64(0)) { $0 + $1.group.memoryBytes }
        let alert = NSAlert()
        alert.messageText = "Quit \(apps.count) apps?"
        alert.informativeText = apps.map(\.group.name).joined(separator: ", ")
            + ".\n\nThat frees about \(Format.bytes(total)). Each is asked to quit normally, so it can offer to save first."
        alert.addButton(withTitle: "Quit \(apps.count) Apps")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        for a in apps { quit(key: a.group.habitKey, source: "quit all") }
    }

    /// Quits the app and opens it again once it has exited, to free the memory it has built
    /// up. Unlike Quit, this isn't a "deadweight" answer, so nothing is learned from it.
    func restart(key: String) {
        let apps = Self.runningApps(key)
        guard !apps.isEmpty, !quitting.contains(key), allowed("Restarting apps") else { return }
        let name = Self.name(apps[0])
        let pids = apps.map(\.processIdentifier), front = apps.contains(where: \.isActive)
        let freed = grown[key]?.freed
        quitting.insert(key)
        Task {
            let unsaved = await Self.anyUnsavedDocuments(pids)
            if let risk = QuitRisk.reason(unsaved: unsaved, front: front), !confirmQuit(name: name, reason: risk, restarting: true) {
                quitting.remove(key)
                return
            }
            let apps = Self.runningApps(key)
            guard !apps.isEmpty else { quitting.remove(key); return }
            pendingRelaunch.insert(key)
            apps.forEach { $0.terminate() }
            habitStore.log(.restarted, key: key, name: name,
                           detail: freed.map { "to free about \(Format.bytes($0)) it had built up" }, at: Date())
            refreshEvents()
            watchQuit(key: key, name: name, pids: pids)
        }
    }

    /// Offers Force Quit once the app has stopped answering for a few seconds in a row, or
    /// after `forceQuitAfterSeconds` at the latest, instead of always waiting the full time.
    private func watchQuit(key: String, name: String, pids: [pid_t]) {
        var watch = ForceQuitWatch(asked: Date(), after: prefs.forceQuitAfterSeconds)
        Task {
            while true {
                try? await Task.sleep(for: .seconds(1))
                guard quitting.contains(key) else { return }
                if Self.runningApps(key).isEmpty { finishIfUnannounced(key, name: name); return }
                let responding = !(await Self.isUnresponsive(pids))
                if watch.offer(responding: responding, now: Date()) { break }
            }
            quitting.remove(key)
            awaitingForceQuit.insert(key)
            notifier.offerForceQuit(key: key, name: name)
        }
    }

    /// macOS doesn't announce menu bar apps quitting, so when the notice hasn't come a few
    /// seconds after an app exited, do what it would have done.
    private func finishIfUnannounced(_ key: String, name: String) {
        Task {
            try? await Task.sleep(for: .seconds(2))
            guard Self.runningApps(key).isEmpty, quitting.contains(key) || quitByChoice[key] != nil else { return }
            exited(key, name: name)
        }
    }

    /// The app is gone: drop it from the lists now, and re-measure memory a moment later
    /// (once the system has reclaimed it) rather than waiting for the next check.
    private func appExited(_ key: String) {
        assessments.removeAll { $0.group.habitKey == key }
        Task {
            try? await Task.sleep(for: .seconds(1))
            tick()
        }
    }

    func forceQuit(key: String) {
        let apps = Self.runningApps(key)
        kills.markForced(key: key)
        apps.forEach { $0.forceTerminate() }
        awaitingForceQuit.remove(key)
        stuckWatch.remove(key)
        if let name = apps.first.map(Self.name) {
            habitStore.log(.forceQuit, key: key, name: name, at: Date())
            refreshEvents()
            finishIfUnannounced(key, name: name)
        }
    }

    /// Reopens an app RamClean quit, by its bundle ID (or path, for apps without one).
    func relaunch(key: String) {
        let name = habitStore.habits[key]?.name ?? key
        if AppKey.project(bundlePath: key) != nil {
            notifier.problem("Couldn't relaunch \(name)", "It's a development build. Start it again from its project.")
            return
        }
        guard let url = key.hasPrefix("/") ? URL(fileURLWithPath: key) : NSWorkspace.shared.urlForApplication(withBundleIdentifier: key) else {
            notifier.problem("Couldn't relaunch \(name)", "RamClean can't find the app anymore.")
            return
        }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            guard let error else { return }
            Task { @MainActor in self.notifier.problem("Couldn't relaunch \(name)", error.localizedDescription) }
        }
    }

    private func confirmQuit(name: String, reason: String, restarting: Bool = false) -> Bool {
        let verb = restarting ? "Restart" : "Quit"
        let alert = NSAlert()
        alert.messageText = "\(verb) \(name)?"
        alert.informativeText = "\(reason) RamClean will ask it to quit normally, so it can offer to save first\(restarting ? ", then open it again" : "")."
        alert.addButton(withTitle: verb)
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Checks every process of the app at once, off the main thread.
    nonisolated static func anyUnsavedDocuments(_ pids: [pid_t]) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            for pid in pids { group.addTask { hasUnsavedDocuments(pid) } }
            return await group.contains(true)
        }
    }

    /// True when any of the app's windows shows unsaved changes. Needs Accessibility access;
    /// without it RamClean can't tell, and the app's own save prompt is the backstop. A hung
    /// app counts as clean: it times out once rather than once per window.
    nonisolated static func hasUnsavedDocuments(_ pid: pid_t) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, axTimeout)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return false }
        return windows.contains { w in
            AXUIElementSetMessagingTimeout(w, axTimeout)
            var edited: CFTypeRef?
            return AXUIElementCopyAttributeValue(w, kAXEditedAttribute as CFString, &edited) == .success && (edited as? Bool) == true
        }
    }

    /// True when every process of the app fails to answer Accessibility within `axTimeout`:
    /// it's hung, not waiting on a save dialog. False when RamClean lacks Accessibility access.
    nonisolated static func isUnresponsive(_ pids: [pid_t]) async -> Bool {
        guard AXIsProcessTrusted(), !pids.isEmpty else { return false }
        return await withTaskGroup(of: Bool.self) { group in
            for pid in pids {
                group.addTask {
                    let app = AXUIElementCreateApplication(pid)
                    AXUIElementSetMessagingTimeout(app, axTimeout)
                    var role: CFTypeRef?
                    return AXUIElementCopyAttributeValue(app, kAXRoleAttribute as CFString, &role) == .cannotComplete
                }
            }
            return await group.allSatisfy { $0 }
        }
    }

    /// Apps that have stopped responding by themselves (see `checkStuck`).
    var stuckWatch = StuckWatch()
    /// Questions wait while a Dock app is using the microphone (see `CallHold`).
    var callHold = CallHold()
    /// The app whose microphone use is holding questions now, for the menu bar panel to name.
    @Published var heldForCall: String?
    var holdingForCall: Bool { heldForCall != nil }
    var stuckChecking = false

    private nonisolated static let axTimeout: Float = 0.25

    func keep(key: String, always: Bool, source: String) {
        let name = assessments.first { $0.group.habitKey == key }?.group.name ?? habitStore.habits[key]?.name ?? key
        // "Always keep" is a protection setting and works without a licence; learning from it doesn't.
        let learns = always ? licensing.state().unlocksActions : allowed("Learning from your answers")
        if always, !prefs.alwaysKeep.contains(key) { prefs.alwaysKeep.append(key) }
        lastNotified[key] = Date()
        guard learns else { return }
        record(key: key, label: .keep, source: source)
        habitStore.recordDecision(always ? .alwaysKept : .kept, key: key, name: name, detail: "from \(source)", at: Date())
        refreshEvents()
    }

    func record(key: String, label: Label, source: String) {
        guard let a = assessments.first(where: { $0.group.habitKey == key }) else { return }
        model.add(TrainingExample(date: Date(), features: a.features, label: label, source: source))
        modelStatus = model.status
        scheduleRetrain()
    }

    private var retrainScheduled = false

    private var lastTrained: Date?

    /// Retrains later, once, however many answers arrive meanwhile (`TrainingSchedule`).
    private func scheduleRetrain() {
        guard !retrainScheduled else { return }
        retrainScheduled = true
        let delay = TrainingSchedule.delay(answers: model.examples.count, lastTrained: lastTrained, now: Date())
        Task {
            try? await Task.sleep(for: .seconds(delay))
            retrainScheduled = false
            retrain(qos: .background)
        }
    }

    /// Learns from your answers again. Quick, but it reads them all, so off the main thread.
    func retrain(qos: DispatchQoS.QoSClass = .utility) {
        isTraining = true
        lastTrained = Date()
        let model = model
        DispatchQueue.global(qos: qos).async {
            let status = model.train()
            DispatchQueue.main.async {
                self.modelStatus = status
                self.isTraining = false
            }
        }
    }

    /// "Wrong? Reset this app": forgets every answer about it, here and in the model, so it is
    /// judged by rules of thumb again and relearned from your next answers.
    func resetApp(key: String, name: String) {
        let dropped = model.forget(key: key)
        habitStore.forget(key: key, name: name, at: Date())
        habitStore.save()
        modelStatus = model.status
        refreshEvents()
        if dropped > 0 { retrain() }
    }

    // MARK: - This week

    /// Adds up a week of the habit log. Goes through the whole events file, so it runs off the main thread.
    func weeklySummary(_ interval: DateInterval) async -> WeeklySummary {
        let directory = dataDirectory
        return await Task.detached(priority: .utility) {
            WeeklySummary.make(events: HabitStore.summaryEvents(in: directory), interval: interval)
        }.value
    }

    private static let weeklySentKey = "RamCleanWeeklySummarySentAt"
    private var sendingWeekly = false

    /// On Monday morning, sends a summary of last week (skipped when nothing happened).
    private func checkWeeklySummary(now: Date) {
        guard prefs.weeklySummaryEnabled, !sendingWeekly else { return }
        let defaults = UserDefaults.standard
        // The first check only starts the clock, so installing or updating doesn't send one right away.
        guard let lastSent = defaults.object(forKey: Self.weeklySentKey) as? Date else {
            defaults.set(now, forKey: Self.weeklySentKey)
            return
        }
        guard WeeklySummary.notificationDue(now: now, lastSent: lastSent) else { return }
        sendingWeekly = true
        Task {
            let summary = await weeklySummary(WeeklySummary.week(before: now))
            sendingWeekly = false
            defaults.set(now, forKey: Self.weeklySentKey)
            if !summary.isEmpty { notifier.weekly(summary.notificationText) }
        }
    }

    func resetModel() {
        model.reset()
        modelStatus = model.status
    }

    func clearHabits() {
        habitStore.clear()
        kills.clear()
        events = []
    }

    func refreshEvents() { events = habitStore.recentEvents }

    // MARK: - Helpers

    static func key(_ app: NSRunningApplication) -> String {
        AppKey.key(bundleID: app.bundleIdentifier, bundlePath: app.bundleURL?.path) ?? "pid:\(app.processIdentifier)"
    }

    static func name(_ app: NSRunningApplication) -> String {
        AppKey.name(app.localizedName ?? "", bundleID: app.bundleIdentifier, bundlePath: app.bundleURL?.path)
    }

    static func runningApps(_ key: String) -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter { Self.key($0) == key && !$0.isTerminated }
    }

    private static let prefsKey = "RamCleanPreferences"
    private static func loadPrefs() -> Preferences {
        guard let data = UserDefaults.standard.data(forKey: prefsKey) else { return Preferences() }
        if let p = try? JSONDecoder().decode(Preferences.self, from: data) { return p }
        // Your settings and always-keep list, unreadable: kept, as the next change saves over them.
        UserDefaults.standard.set(data, forKey: prefsKey + ".damaged")
        return Preferences()
    }
    private static func savePrefs(_ p: Preferences) {
        if let data = try? JSONEncoder().encode(p) { UserDefaults.standard.set(data, forKey: prefsKey) }
    }
}

/// The running apps as plain values for grouping. AppKit forgets what it knows about every app
/// each time the run loop turns, so reading even one detail of each of 103 apps on every check
/// took 14 ms on the main thread (2026-12-31). The list is kept instead: macOS says which apps
/// opened and closed, and only those are read. Everything is read again once a minute
/// (`RunningAppCache.refreshEvery`), which is how an app that gains or loses its Dock icon while
/// running is noticed.
@MainActor
final class RunningAppList {
    private var cache = RunningAppCache()
    private var watch: NSKeyValueObservation?

    init() {
        watch = NSWorkspace.shared.observe(\.runningApplications, options: [.new, .old]) { [weak self] _, change in
            let kind = change.kind, added = change.newValue ?? [], gone = change.oldValue ?? []
            // AppKit sends these on the main thread; anything else just asks for a full read.
            guard Thread.isMainThread else {
                Task { @MainActor in self?.cache.invalidate() }
                return
            }
            MainActor.assumeIsolated {
                guard let self else { return }
                switch kind {
                case .insertion: for app in added { self.cache.add(Self.info(app)) }
                case .removal: for app in gone { self.cache.remove(pid: app.processIdentifier) }
                default: self.cache.invalidate()
                }
            }
        }
    }

    func list(now: Date = Date()) -> [RunningAppInfo] {
        if cache.needsRefresh(now: now) {
            cache.replace(NSWorkspace.shared.runningApplications.map(Self.info), now: now)
        }
        return cache.apps
    }

    private static func info(_ app: NSRunningApplication) -> RunningAppInfo {
        RunningAppInfo(pid: app.processIdentifier, bundleID: app.bundleIdentifier, name: app.localizedName ?? "",
                       bundlePath: app.bundleURL?.path, isRegular: app.activationPolicy == .regular)
    }
}

/// What the menu bar item shows. Changes only when that does.
///
/// SwiftUI builds the item and draws its icon. The percentage is written straight onto the item's
/// button: having SwiftUI redraw its label for each new number cost 7–9 ms on the main thread, and
/// setting the button's title costs about 4.5 (2026-12-31). SwiftUI clears that title whenever it
/// redraws the label (the icon changing, say), so the title is watched and put back. If the button
/// can't be found, SwiftUI draws the number as it always did.
@MainActor
final class MenuBarStatus: ObservableObject {
    /// Not published: when the button shows it, SwiftUI has nothing to redraw.
    private(set) var percent = 0
    @Published private(set) var tight = false
    /// True while the number is written on the button, so the label leaves it out.
    @Published private(set) var writesNumber = false

    private weak var button: NSStatusBarButton?
    private var watch: NSKeyValueObservation?

    var text: String { "\(percent)%" }

    func update(_ s: SystemSnapshot) {
        let p = Int(s.memoryUsedFraction * 100), t = s.pressure != .normal
        if button == nil { adopt() }
        if p != percent {
            if !writesNumber { objectWillChange.send() }
            percent = p
        }
        if t != tight { tight = t }
        write()
    }

    private static let digits = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)

    /// Finds the button SwiftUI made for the menu bar item and takes over its text.
    func adopt() {
        guard button == nil else { return }
        func find(_ view: NSView?) -> NSStatusBarButton? {
            guard let view else { return nil }
            if let found = view as? NSStatusBarButton { return found }
            for sub in view.subviews { if let found = find(sub) { return found } }
            return nil
        }
        let found = NSApp.windows.lazy.filter { $0.className.contains("StatusBar") }.compactMap { find($0.contentView) }.first
        guard let found else {
            watch = nil
            if writesNumber { writesNumber = false }   // the button went away: SwiftUI draws the number again
            return
        }
        button = found
        found.imagePosition = .imageLeading
        found.font = Self.digits
        watch = found.observe(\.title) { [weak self] _, _ in
            // SwiftUI just redrew its label and cleared the number. Put it back once it's finished.
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.write() } }
        }
        writesNumber = true
        write()
    }

    private func write() {
        guard let button else { return }
        let wanted = text
        // SwiftUI puts its own font back when it redraws the label, and the item then changes width
        // with the digits (67-70 points seen, 2026-12-31).
        if button.font != Self.digits { button.font = Self.digits }
        if button.title != wanted { button.title = wanted }
    }
}

enum Format {
    static func bytes(_ b: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(b), countStyle: .memory)
    }
    static func duration(minutes m: Double) -> String { HumanFormat.duration(minutes: m) }
}
