import RamCleanCore
import SwiftUI

enum SidebarItem: String, CaseIterable, Identifiable {
    case overview = "Overview", thisWeek = "This Week", habits = "Habits", activity = "Activity Log", model = "Model"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .overview: return "gauge.with.dots.needle.50percent"
        case .thisWeek: return "calendar"
        case .habits: return "chart.bar.xaxis"
        case .activity: return "list.bullet.rectangle"
        case .model: return "brain"
        }
    }
}

struct MainView: View {
    @EnvironmentObject var model: AppModel
    @State private var section: SidebarItem = .overview
    @State private var showFeedback = false
    /// The first time the window opens: Open at login, notifications and Accessibility in one place.
    @State private var showSetup = !SetupView.isDone

    var body: some View {
        NavigationSplitView {
            List(SidebarItem.allCases, selection: $section) { s in
                Label(s.rawValue, systemImage: s.symbol).tag(s)
                    .help("\(s.rawValue) (⌘\(SidebarItem.allCases.firstIndex(of: s)! + 1))")
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 180)
            .safeAreaInset(edge: .bottom) {
                // Small, out-of-the-way feedback tab, under the trial status while there is one.
                VStack(alignment: .leading, spacing: 8) {
                    LicenceBadge()
                    Button { showFeedback = true } label: {
                        Label("Feedback", systemImage: "bubble.left").font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
        } detail: {
            Group {
                switch section {
                case .overview: OverviewView()
                case .thisWeek: ThisWeekView()
                case .habits: HabitsView()
                case .activity: ActivityView()
                case .model: ModelView()
                }
            }
            .navigationTitle(section.rawValue)
            .toolbar {
                ToolbarItemGroup {
                    Button { StableOrder.overview.invalidate(); model.tick() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                        .keyboardShortcut("r")
                        .help("Check now (⌘R)")
                    SettingsLink { Label("Settings", systemImage: "gearshape") }
                        .help("Settings (⌘,)")
                }
            }
        }
        .background {
            // ⌘1–⌘5 switch sections, like the sidebar.
            ForEach(Array(SidebarItem.allCases.enumerated()), id: \.element) { i, item in
                Button(item.rawValue) { section = item }
                    .keyboardShortcut(KeyEquivalent(Character(String(i + 1))))
                    .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
            }
        }
        .sheet(isPresented: $showFeedback) { FeedbackView() }
        .sheet(isPresented: $showSetup) { SetupView() }
        // "Show recommendations" on an alert lands on the Overview with that bar's list open.
        .onChange(of: model.requestedPanel) { _, p in if p != nil { section = .overview } }
        // The Monday summary notification lands on This Week.
        .onChange(of: model.requestedSection, initial: true) { _, s in
            guard let s else { return }
            section = s
            model.requestedSection = nil
        }
    }
}

struct OverviewView: View {
    @EnvironmentObject var model: AppModel
    @State private var showOthers = false
    @State private var order = StableOrder.overview
    @State private var panel: UsagePanel?
    @State private var filter = ""

    var body: some View {
        let match = { (a: Assessment) in filter.isEmpty || a.group.name.localizedCaseInsensitiveContains(filter) }
        let apps = order.arrange(model.assessments.filter { $0.group.kind == .app }).filter(match)
        let others = model.assessments.filter { $0.group.kind != .app }.filter(match)
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                gauges
                if let freed = model.freed { FreedNote(freed: freed) }
                summary(apps)
                VStack(spacing: 0) {
                    ForEach(apps) { a in
                        VStack(spacing: 0) {
                            AppRow(assessment: a)
                            Divider().opacity(0.5)
                        }
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .lively(apps.map(\.id))
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
                // Rows don't reshuffle under the pointer, so a click always hits the app you aimed at.
                .onHover { order.frozen = $0 }

                DisclosureGroup(isExpanded: $showOthers) {
                    VStack(spacing: 0) {
                        ForEach(others.prefix(40)) { a in
                            AppRow(assessment: a)
                            Divider().opacity(0.5)
                        }
                    }
                } label: {
                    Text("Menu bar apps, command-line tools and background processes (\(others.count)) — shown, not suggested")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding(20)
            .lively(model.freed)
        }
        .onAppear(perform: takeRequestedPanel)
        .onChange(of: model.requestedPanel) { _, _ in takeRequestedPanel() }
        // ⌘F. A filter also opens the background list, so a helper process can be found by name.
        .searchable(text: $filter, placement: .toolbar, prompt: "Filter apps")
        .onChange(of: filter) { _, f in if !f.isEmpty { showOthers = true } }
    }

    private func takeRequestedPanel() {
        guard let p = model.requestedPanel else { return }
        model.requestedPanel = nil
        panel = nil
        DispatchQueue.main.async { panel = p }
    }

    @ViewBuilder private var gauges: some View {
        if let s = model.system {
            // Each bar opens recommendations: what to quit (memory, CPU) or what to clear (disk).
            HStack(spacing: 12) {
                bar(.memory, "Memory", WithLive(live: model.live) { live in
                    let s = live.over(s)
                    UsageBar(title: "Memory", value: s.memoryUsedFraction,
                             detail: "\(Format.bytes(s.usedMemory)) of \(Format.bytes(s.totalMemory)) · pressure \(s.pressure.label) · swap \(Format.bytes(s.swapUsed))",
                             tint: memoryTint(s), hint: "What to quit", trend: live.recent.points(\.memory))
                })
                bar(.cpu, "CPU", WithLive(live: model.live) { live in
                    UsageBar(title: "CPU", value: live.over(s).cpuPercent / 100, detail: "All cores", tint: .blue, hint: "What's busy",
                             trend: live.recent.points(\.cpu))
                })
                bar(.disk, "Disk used", UsageBar(title: "Disk used", value: 1 - s.diskFreeFraction,
                         detail: "\(Format.bytes(UInt64(max(0, s.diskFree)))) free of \(Format.bytes(UInt64(max(0, s.diskTotal))))",
                         tint: (1 - s.diskFreeFraction) * 100 >= model.prefs.diskAlertUsedPercent - 5 ? .red : .purple, hint: diskHint,
                         note: model.diskFullInDays.flatMap { days in
                             let d = max(1, Int(days.rounded()))
                             return days <= 30 ? "Full in ~\(d) day\(d == 1 ? "" : "s") at this rate" : nil
                         }))
            }
        } else {
            ProgressView().frame(maxWidth: .infinity)
        }
    }

    /// Says up front how much the last scan found to win back, so the card is worth clicking.
    private var diskHint: String {
        let wins = model.diskOverview?.winBytes ?? 0
        return wins >= 1_073_741_824 ? "Clear up to \(Format.bytes(UInt64(wins)))" : "What to clear"
    }

    private func bar(_ p: UsagePanel, _ title: String, _ content: some View) -> some View {
        // Reset first, then open on the next run loop: if a popover was dismissed without
        // clearing its state, a click still reopens it instead of doing nothing.
        Button {
            panel = nil
            DispatchQueue.main.async { panel = p }
        } label: { content.contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .help(p == .disk ? "Show caches and large files you could clear" : "Show recommendations")
            .accessibilityLabel("\(title) recommendations")
            .popover(isPresented: Binding(get: { panel == p }, set: { if !$0 { panel = nil } }), arrowEdge: .bottom) {
                Group {
                    if p == .disk { DiskRecommendations() } else { AppRecommendations(panel: p) }
                }
                .environmentObject(model)
            }
    }

    private func summary(_ apps: [Assessment]) -> some View {
        let dead = apps.filter(\.isSuggestable)
        let reclaim = dead.reduce(UInt64(0)) { $0 + $1.group.memoryBytes }
        return HStack {
            Image(systemName: dead.isEmpty ? "checkmark.seal.fill" : "moon.zzz.fill")
                .foregroundStyle(dead.isEmpty ? .green : .orange)
            if dead.isEmpty {
                Text("Nothing looks like deadweight right now.")
            } else {
                Text("\(dead.count) app\(dead.count == 1 ? "" : "s") look\(dead.count == 1 ? "s" : "") like deadweight\(dead.count == 1 ? " — quitting would free about \(Format.bytes(reclaim))" : "").")
            }
            QuitAllButton(dead: dead)
            Spacer()
            Text(model.modelStatus.isTrained ? "Model: trained on \(model.modelStatus.examples) answers" : "Model: learning (\(model.modelStatus.examples) answers so far)")
                .font(.caption).foregroundStyle(.secondary)
        }
        .font(.callout)
    }
}

struct AppRow: View {
    @EnvironmentObject var model: AppModel
    var assessment: Assessment

    var body: some View {
        let g = assessment.group
        HStack(spacing: 12) {
            AppIcon(path: g.bundlePath)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(g.name).lineLimit(1)
                    if let work = assessment.activeWork { BusyBadge(work: work) }
                    if model.easeLedger.keys.contains(g.habitKey) { EasedBadge(name: g.name) }
                }
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1).help(subtitle)
            }
            Spacer(minLength: 12)
            Text(Format.bytes(g.memoryBytes)).monospacedDigit().contentTransition(.numericText()).lively(g.memoryBytes).frame(width: 80, alignment: .trailing)
            Text("\(Int(assessment.cpuAverage.rounded()))%").monospacedDigit().foregroundStyle(.secondary).frame(width: 44, alignment: .trailing)
            VerdictBadge(assessment: assessment).frame(width: 230, alignment: .leading)
            actions.frame(width: 120, alignment: .trailing)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .livelyRow(leaving: model.quitting.contains(g.habitKey))
    }

    private var subtitle: String {
        let f = assessment.features
        if assessment.isSuggestable && assessment.group.kind == .app {
            return QuitReason.text(for: assessment, growth: model.grown[assessment.group.habitKey])
        }
        if assessment.group.kind == .commandLine || assessment.group.kind == .background {
            return "\(assessment.group.pids.count) process\(assessment.group.pids.count == 1 ? "" : "es")"
        }
        var parts = [assessment.everActive
            ? "last used \(Format.duration(minutes: f.minutesSinceActive)) ago"
            : "not used since RamClean started watching"]
        if f.avgDailyMinutes14d >= 1 { parts.append("\(Int(f.avgDailyMinutes14d)) min/day") }
        if assessment.group.pids.count > 1 { parts.append("\(assessment.group.pids.count) processes") }
        if let g = model.grown[assessment.group.habitKey] { parts.insert(GrowthText.short(g), at: 0) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var actions: some View {
        let key = assessment.group.habitKey
        if model.awaitingForceQuit.contains(key) {
            Button("Force Quit", role: .destructive) { model.forceQuit(key: key) }.controlSize(.small)
                .accessibilityLabel("Force Quit \(assessment.group.name)")
        } else if model.quitting.contains(key) {
            QuittingLabel()
        } else if assessment.isProtected {
            ProtectedActions(assessment: assessment, source: "window").frame(minHeight: 1)
        } else {
            HStack(spacing: 6) {
                Button("Quit") { model.quit(key: key, source: "window") }
                    .controlSize(.small)
                    .accessibilityLabel("Quit \(assessment.group.name)")
                    .help("Quit \(assessment.group.name) and teach RamClean it was deadweight")
                Button { model.keep(key: key, always: false, source: "window") } label: { Image(systemName: "hand.thumbsup") }
                    .controlSize(.small)
                    .accessibilityLabel("Keep \(assessment.group.name)")
                    .help("Keep it — teaches RamClean this app is worth keeping")
            }
        }
    }
}

/// Keeps row order steady so a click always lands on the app you aimed at: rows
/// re-sort by memory at most once a minute, never while the pointer is over the
/// list, and right away when you press Refresh. New apps go to the end until then.
/// A class, so updating it during a render doesn't trigger another render.
final class StableOrder {
    static let overview = StableOrder()
    var frozen = false
    private var ids: [String] = []
    private var sortedAt = Date.distantPast

    func invalidate() { sortedAt = .distantPast }

    func arrange(_ items: [Assessment], now: Date = Date()) -> [Assessment] {
        if !frozen, ids.isEmpty || now.timeIntervalSince(sortedAt) >= 60 {
            ids = items.map(\.id)
            sortedAt = now
            return items
        }
        let rank = Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        return items.enumerated()
            .sorted { (rank[$0.element.id] ?? Int.max, $0.offset) < (rank[$1.element.id] ?? Int.max, $1.offset) }
            .map(\.element)
    }
}
