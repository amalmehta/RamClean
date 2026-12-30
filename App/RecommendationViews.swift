import AppKit
import RamCleanCore
import SwiftUI
import UniformTypeIdentifiers

/// Which usage bar was clicked.
enum UsagePanel: String, Identifiable {
    case memory, cpu, disk
    var id: String { rawValue }
}

/// Popover for the Memory or CPU bar: Dock apps ranked by that resource, with RamClean's verdict and why.
struct AppRecommendations: View {
    @EnvironmentObject var model: AppModel
    var panel: UsagePanel

    var body: some View {
        let apps = model.assessments.filter { $0.group.kind == .app }
            .sorted { panel == .cpu ? $0.cpuAverage > $1.cpuAverage : $0.group.memoryBytes > $1.group.memoryBytes }
            .prefix(12)
        let dead = apps.filter(\.isSuggestable)
        VStack(alignment: .leading, spacing: 0) {
            header(dead: Array(dead))
            Divider()
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(Array(apps)) { a in
                        RecommendationRow(assessment: a, panel: panel)
                        Divider().opacity(0.5)
                    }
                }
            }
        }
        .frame(width: 540, height: 460)
    }

    private func header(dead: [Assessment]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(panel == .cpu ? "What's using CPU" : "What's using memory").font(.headline)
            if dead.isEmpty {
                Text("Nothing here looks like deadweight right now. The apps below are ranked by \(panel == .cpu ? "CPU" : "memory"), with why RamClean would keep them.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                let freed = dead.reduce(UInt64(0)) { $0 + $1.group.memoryBytes }
                Text("Recommended to quit: \(dead.map(\.group.name).joined(separator: ", ")). That frees about \(Format.bytes(freed)).")
                    .font(.callout)
            }
        }
        .padding(14)
    }
}

struct RecommendationRow: View {
    @EnvironmentObject var model: AppModel
    var assessment: Assessment
    var panel: UsagePanel

    var body: some View {
        let g = assessment.group
        let key = g.habitKey
        HStack(alignment: .top, spacing: 10) {
            AppIcon(path: g.bundlePath, size: 26)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(g.name).font(.body.weight(.medium)).lineLimit(1)
                    if let work = assessment.activeWork { BusyBadge(work: work) }
                    Text(panel == .cpu ? "\(Int(assessment.cpuAverage.rounded()))% CPU" : Format.bytes(g.memoryBytes))
                        .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                }
                Text(((model.grown[key].map { [GrowthText.long($0)] } ?? []) + assessment.reasons).joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 6) {
                verdict
                if model.awaitingForceQuit.contains(key) {
                    Button("Force Quit", role: .destructive) { model.forceQuit(key: key) }.controlSize(.small)
                        .accessibilityLabel("Force Quit \(g.name)")
                } else if model.quitting.contains(key) {
                    QuittingLabel()
                } else if case .protected = assessment.verdict {
                    if let growth = model.grown[key] { RestartButton(name: g.name, key: key, growth: growth) }
                } else {
                    HStack(spacing: 6) {
                        Button("Quit") { model.quit(key: key, source: "recommendations") }.controlSize(.small)
                            .accessibilityLabel("Quit \(g.name)")
                        Button { model.keep(key: key, always: false, source: "recommendations") } label: { Image(systemName: "hand.thumbsup") }
                            .controlSize(.small).accessibilityLabel("Keep \(g.name)")
                    }
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
    }

    @ViewBuilder private var verdict: some View {
        switch assessment.verdict {
        case .deadweight: Label("Quit · \(Int(assessment.score * 100))%", systemImage: "moon.zzz.fill").foregroundStyle(.orange).font(.caption.weight(.semibold))
        case .keep: Label("Keep", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption.weight(.semibold))
        case .protected: Label("Protected", systemImage: "lock.fill").foregroundStyle(.secondary).font(.caption.weight(.semibold))
        }
    }
}

/// Popover for the Disk bar: rebuildable caches, large files and the Trash, each with Move to Trash
/// or, for tools that have one, their own cleanup command. Tick several (or "Select all safe")
/// and move them to the Trash together with one confirmation.
struct DiskRecommendations: View {
    @EnvironmentObject var model: AppModel
    @State private var pending: DiskItem?
    /// Paths ticked for moving to the Trash together.
    @State private var selected: Set<String> = []
    @State private var confirmSelected = false
    /// Set by clicking a category in "Where to win space": only that section is listed.
    @State private var onlyKind: DiskItem.Kind?
    @State private var pendingCleanup: DiskItem?
    @State private var pendingMove: (item: DiskItem, folder: URL, name: String)?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if let report = model.diskReport, let overview = model.diskOverview {
                if let last = model.lastTrashed { undoBanner(count: last.items.count, bytes: last.bytes) }
                ScrollView {
                    // Lazy: only the rows on screen are built, not all ~200.
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if let growth = model.diskGrowth, onlyKind == nil { GrowthSummary(growth: growth) }
                        SpaceSummary(overview: overview, only: $onlyKind) { row($0) }
                        ForEach(DiskItem.Kind.allCases.filter { onlyKind == nil || $0 == onlyKind }, id: \.self) { kind in
                            let items = overview.byKind[kind] ?? []
                            if !items.isEmpty {
                                sectionHeader(kind, items: items)
                                ForEach(items) { item in
                                    row(item)
                                    Divider().opacity(0.5)
                                }
                            }
                        }
                        if report.items.isEmpty && model.diskScanStep == nil {
                            Text("Nothing big to clear: no large caches, large files or Trash found.")
                                .foregroundStyle(.secondary).padding(14)
                        }
                    }
                    .padding(.bottom, 12)
                }
            } else {
                Spacer()
            }
            if !selectedItems.isEmpty { selectionBar }
        }
        .frame(width: 560, height: 560)
        // Drop ticks for anything that's gone (trashed, cleaned up, or missing from a new scan).
        .onChange(of: model.diskReport?.items.map(\.path)) { _, paths in
            selected.formIntersection(paths ?? [])
            // A category that's now empty (all cleared) shows everything again.
            if let only = onlyKind, model.diskOverview?.byKind[only]?.isEmpty ?? true { onlyKind = nil }
        }
        // Show the last results right away; refresh them in the background if they're over 30 minutes old.
        .onAppear {
            if let r = model.diskReport, Date().timeIntervalSince(r.scannedAt) < 30 * 60 { return }
            model.scanDisk()
        }
        .confirmationDialog(pending.map { "Move “\($0.name)” to the Trash?" } ?? "", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending) { item in
            let left = model.leftovers(of: [item])
            if !left.isEmpty {
                Button("Move App and Its Data to Trash", role: .destructive) { model.moveToTrash([item] + left) { error = $0 } }
            }
            Button(left.isEmpty ? "Move to Trash" : "Move Only the App", role: .destructive) { model.moveToTrash(item) { error = $0 } }
        } message: { item in
            Text(trashText(item, left: model.leftovers(of: [item])))
        }
        .confirmationDialog(pendingCleanup.map { "Run “\($0.cleanupCommandText ?? "")”?" } ?? "", isPresented: Binding(
            get: { pendingCleanup != nil }, set: { if !$0 { pendingCleanup = nil } }), presenting: pendingCleanup) { item in
            Button("Run", role: .destructive) { model.runCleanup(item) { error = $0 } }
        } message: { item in
            Text("Frees about \(Format.bytes(UInt64(max(0, item.bytes ?? 0)))). \(item.caution ?? item.reason). This deletes them for good; they don't go to the Trash.")
        }
        .confirmationDialog(pendingMove.map { "Move “\($0.item.name)” to \($0.name)?" } ?? "", isPresented: Binding(
            get: { pendingMove != nil }, set: { if !$0 { pendingMove = nil } })) {
            Button("Move") {
                if let m = pendingMove { model.move(m.item, to: m.folder) { error = $0 } }
                pendingMove = nil
            }
        } message: {
            if let m = pendingMove {
                Text("\(Format.bytes(UInt64(max(0, m.item.bytes ?? 0)))) will be copied to \(m.folder.path), then removed from this Mac once the copy is complete.")
            }
        }
        .confirmationDialog(selectedItems.count == 1 ? "Move “\(selectedItems[0].name)” to the Trash?" : "Move \(selectedItems.count) items to the Trash?",
                            isPresented: $confirmSelected) {
            let left = confirmSelected ? model.leftovers(of: selectedItems) : []
            if !left.isEmpty {
                Button("Move Items and App Data to Trash", role: .destructive) {
                    model.moveToTrash(selectedItems + left) { error = $0 }
                    selected.removeAll()
                }
            }
            Button(left.isEmpty ? "Move to Trash" : "Move Only the Items", role: .destructive) {
                model.moveToTrash(selectedItems) { error = $0 }
                selected.removeAll()
            }
        } message: {
            Text(confirmSelected ? trashText(selectedItems, left: model.leftovers(of: selectedItems)) : "")
        }
        .alert("That didn't work", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
    }

    private func trashText(_ item: DiskItem, left: [DiskItem]) -> String {
        let size = Format.bytes(UInt64(max(0, item.bytes ?? 0)))
        var note = item.caution ?? item.reason
        if item.kind == .unusedApp, left.isEmpty { note = item.reason } // its caution is about data it doesn't have
        return "\(size). \(note). You can put it back from the Trash until you empty it." + leftoverText(left)
    }

    private func trashText(_ items: [DiskItem], left: [DiskItem]) -> String {
        let size = Format.bytes(UInt64(selectedBytes))
        var text = "Frees \(size) once you empty the Trash. You can put them back from the Trash until then."
        let cautions = items.compactMap { i in i.caution.map { "\(i.name) (\($0))" } }
        if !cautions.isEmpty { text += "\n\nCheck first: " + cautions.joined(separator: "; ") }
        return text + leftoverText(left)
    }

    /// Names what the apps keep in ~/Library, so it's clear what "and its data" means.
    private func leftoverText(_ left: [DiskItem]) -> String {
        guard !left.isEmpty else { return "" }
        let shown = left.prefix(8).map { "• " + $0.path.replacingOccurrences(of: NSHomeDirectory(), with: "~") }
        var text = "\n\nData found in ~/Library, including settings and anything saved only there:\n" + shown.joined(separator: "\n")
        if left.count > shown.count { text += "\n…and \(left.count - shown.count) more" }
        return text
    }

    /// Looked up by path, so ticking doesn't scan the whole list.
    private var selectedItems: [DiskItem] {
        guard let byPath = model.diskOverview?.byPath else { return [] }
        return selected.compactMap { byPath[$0] }.sorted { ($0.bytes ?? 0) > ($1.bytes ?? 0) }
    }
    private var selectedBytes: Int64 { selectedItems.reduce(0) { $0 + max(0, $1.bytes ?? 0) } }

    private func sectionHeader(_ kind: DiskItem.Kind, items: [DiskItem]) -> some View {
        let trashable = Set(items.filter(\.canTrash).map(\.path))
        return HStack {
            Text(kind.title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Spacer()
            if !trashable.isEmpty {
                let all = trashable.isSubset(of: selected)
                Button(all ? "Deselect all" : "Select all") {
                    if all { selected.subtract(trashable) } else { selected.formUnion(trashable) }
                }
                .buttonStyle(.link).font(.caption)
                .accessibilityLabel("\(all ? "Deselect" : "Select") all \(kind.shortTitle.lowercased())")
            }
        }
        .padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 4)
    }

    /// After a Move to Trash: what went, with Undo, until the next scan.
    private func undoBanner(count: Int, bytes: Int64) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "trash").foregroundStyle(.secondary)
            Text("Moved \(count == 1 ? "1 item" : "\(count) items") (\(Format.bytes(UInt64(bytes)))) to the Trash. Empty it in Finder to free the space.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("Undo") { model.undoTrash { error = $0 } }.controlSize(.small)
                .keyboardShortcut("z", modifiers: .command)
                .help("Put \(count == 1 ? "it" : "them") back where \(count == 1 ? "it was" : "they were")")
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(Color.accentColor.opacity(0.08))
    }

    /// Pinned under the list while anything is ticked.
    private var selectionBar: some View {
        let chosen = selectedItems
        let bytes = chosen.reduce(Int64(0)) { $0 + max(0, $1.bytes ?? 0) }
        return VStack(spacing: 0) {
            Divider()
            HStack(spacing: 10) {
                Text("\(chosen.count) selected · \(Format.bytes(UInt64(bytes)))")
                    .font(.callout.weight(.medium)).monospacedDigit()
                Spacer()
                Button("Clear Selection") { selected.removeAll() }.controlSize(.small)
                Button("Move to Trash", role: .destructive) { confirmSelected = true }
                    .buttonStyle(.borderedProminent).tint(.red).controlSize(.small)
                    .keyboardShortcut(.delete, modifiers: .command)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
        }
        .background(.bar)
    }

    private func row(_ item: DiskItem) -> DiskRow {
        DiskRow(item: item, moving: model.movingPaths.contains(item.path), cleaning: model.cleaningPaths.contains(item.id),
                trashing: model.trashingPaths.contains(item.path),
                selected: item.canTrash ? Binding(get: { selected.contains(item.path) },
                                                  set: { if $0 { selected.insert(item.path) } else { selected.remove(item.path) } }) : nil,
                onTrash: { pending = item }, onCleanup: { pendingCleanup = item },
                onMove: { folder, name in pendingMove = (item, folder, name) })
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text("What you could clear").font(.headline)
                if let r = model.diskReport {
                    Text("About \(Format.bytes(UInt64(r.reclaimableBytes))) can go to the Trash. Space comes back when you empty it."
                         + (r.commandBytes > 0 ? " \(Format.bytes(UInt64(r.commandBytes))) more with the tools' own cleanup commands." : ""))
                        .font(.callout)
                    Text("Scanned \(r.scannedAt.formatted(.relative(presentation: .named))). RamClean never empties the Trash, and runs a cleanup command only when you ask.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let step = model.diskScanStep {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(model.diskReport == nil || model.diskReport!.scannedAt > Date().addingTimeInterval(-5)
                             ? "Scanning \(step)… results appear below as they're found"
                             : "Updating: checking \(step)…")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 6) {
                Button("Rescan") { model.scanDisk(fresh: true) }.disabled(model.diskScanStep != nil)
                    .help("Look for new files and measure everything again from scratch")
                if let o = model.diskOverview, !o.safeToClear.isEmpty {
                    let safe = Set(o.safeToClear.map(\.path))
                    if safe.isSubset(of: selected) {
                        Button("Deselect Safe") { selected.subtract(safe) }.controlSize(.small)
                    } else {
                        Button("Select All Safe (\(Format.bytes(UInt64(o.safeBytes))))") { selected.formUnion(safe) }
                            .controlSize(.small)
                            .help("Ticks every cache and old build folder that comes back on its own and has nothing to check first")
                    }
                }
            }
        }
        .padding(14)
    }
}

/// The folders that have grown most lately: the answer to "where did my space go?".
struct GrowthSummary: View {
    var growth: DiskGrowth

    var body: some View {
        if !growth.items.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Grew since \(growth.since.formatted(.relative(presentation: .named)))").font(.callout.weight(.semibold))
                ForEach(growth.items.prefix(5)) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("+\(Format.bytes(UInt64(item.bytes)))").monospacedDigit().foregroundStyle(.red)
                            .frame(width: 76, alignment: .trailing)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.name).lineLimit(1).truncationMode(.middle)
                            Text(item.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                                .font(.caption2).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer(minLength: 8)
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)]) }
                            .controlSize(.small).buttonStyle(.link)
                            .accessibilityLabel("Show \(item.name) in Finder")
                    }
                    .font(.callout)
                }
            }
            .padding(14)
            Divider()
        }
    }
}

struct DiskRow: View {
    var item: DiskItem
    var moving: Bool
    var cleaning: Bool
    var trashing = false
    /// Ticked to move to the Trash with others; nil when RamClean doesn't trash this kind.
    var selected: Binding<Bool>?
    var onTrash: () -> Void
    var onCleanup: () -> Void
    var onMove: (URL, String) -> Void

    private var canMove: Bool { item.kind == .largeFile || item.kind == .oldDownload }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Group {
                if let selected {
                    Toggle("", isOn: selected).toggleStyle(.checkbox).labelsHidden()
                        .accessibilityLabel("Select \(item.name)")
                } else {
                    Color.clear
                }
            }
            .frame(width: 16, height: 26)
            Image(nsImage: DiskIcons.icon(for: item)).resizable().frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.name).font(.body.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    Text(item.bytes.map { Format.bytes(UInt64(max(0, $0))) } ?? "size unknown")
                        .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                    if item.suggestMove {
                        Text("Move off this Mac").font(.caption2.weight(.semibold)).padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.blue.opacity(0.15), in: Capsule()).foregroundStyle(.blue)
                    }
                }
                Text(item.reason).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let command = item.cleanupCommandText {
                    Text("Clean Up runs: \(command)").font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                if let c = item.caution {
                    Label(c, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(item.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                    .font(.caption2).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                if let d = item.lastModified ?? item.lastOpened {
                    Text("\(item.lastModified != nil ? "Modified" : "Opened") \(d.formatted(date: .abbreviated, time: .omitted))")
                        .font(.caption2).foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 6) {
                if moving || cleaning || trashing {
                    HStack(spacing: 4) {
                        ProgressView().controlSize(.small)
                        Text(moving ? "Moving…" : cleaning ? "Cleaning…" : "To Trash…").font(.caption)
                    }
                } else {
                    if canMove { moveMenu }
                    if let command = item.cleanupCommandText {
                        Button("Clean Up", action: onCleanup).controlSize(.small)
                            .help("Runs \(command)")
                            .accessibilityLabel("Clean up \(item.name) with \(command)")
                    }
                    if item.canTrash {
                        Button(item.kind == .unusedApp ? "Uninstall" : "Move to Trash", action: onTrash).controlSize(.small)
                            .accessibilityLabel("Move \(item.name) to Trash")
                    }
                }
                Button(item.kind == .trash ? "Open Trash" : "Show in Finder") {
                    let url = URL(fileURLWithPath: item.path)
                    if item.kind == .trash { NSWorkspace.shared.open(url) } else { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
                .controlSize(.small).buttonStyle(.link)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        // Clicking anywhere on a trashable row ticks it; the buttons keep their own clicks.
        .background(selected?.wrappedValue == true ? Color.accentColor.opacity(0.1) : .clear)
        .contentShape(Rectangle())
        .onTapGesture { selected?.wrappedValue.toggle() }
    }

    /// Asks where to move it: any connected external drive, or a folder you pick.
    private var moveMenu: some View {
        Menu("Move to…") {
            let drives = AppModel.externalVolumes()
            if drives.isEmpty {
                Text("No external drive connected")
            } else {
                Section("External drives") {
                    ForEach(drives, id: \.url) { d in
                        Button("\(d.name) (\(Format.bytes(UInt64(max(0, d.free)))) free)") { onMove(d.url, d.name) }
                    }
                }
            }
            Divider()
            Button("Choose a folder…") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.canCreateDirectories = true
                panel.prompt = "Move Here"
                panel.message = "Choose where to move \(item.name)"
                if panel.runModal() == .OK, let url = panel.url { onMove(url, url.lastPathComponent) }
            }
        }
        .controlSize(.small)
        .fixedSize()
        .accessibilityLabel("Move \(item.name) to another drive or folder")
    }
}

/// The answer up front: how much space each kind of thing could free, and the biggest single wins.
/// Clicking a category lists only that kind below; clicking it again (or Show All) lists everything.
struct SpaceSummary<Row: View>: View {
    var overview: DiskReport.Overview
    @Binding var only: DiskItem.Kind?
    @ViewBuilder var row: (DiskItem) -> Row

    var body: some View {
        let totals = overview.totals
        let sum = max(1, overview.winBytes)
        if !totals.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Where to win space: \(Format.bytes(UInt64(sum)))").font(.subheadline.weight(.semibold))
                    Spacer()
                    if only != nil { Button("Show All") { only = nil }.buttonStyle(.link).font(.caption) }
                }
                GeometryReader { geo in
                    HStack(spacing: 2) {
                        ForEach(totals, id: \.kind) { t in
                            Rectangle().fill(t.kind.color).opacity(only == nil || only == t.kind ? 1 : 0.3)
                                .frame(width: max(4, (geo.size.width - CGFloat(totals.count) * 2) * CGFloat(t.bytes) / CGFloat(sum)))
                        }
                    }
                }
                .frame(height: 10)
                .clipShape(Capsule())
                .accessibilityHidden(true)
                LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)], spacing: 4) {
                    ForEach(totals, id: \.kind) { t in
                        Button { only = only == t.kind ? nil : t.kind } label: {
                            HStack(spacing: 6) {
                                Circle().fill(t.kind.color).frame(width: 8, height: 8)
                                Text(t.kind.shortTitle).font(.caption)
                                Text(Format.bytes(UInt64(t.bytes))).font(.caption.weight(.semibold)).monospacedDigit()
                            }
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(only == t.kind ? t.kind.color.opacity(0.18) : .clear, in: Capsule())
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .help(only == t.kind ? "Show everything" : "Show only \(t.kind.shortTitle.lowercased())")
                        .accessibilityLabel("\(t.kind.shortTitle), \(Format.bytes(UInt64(t.bytes)))")
                        .accessibilityAddTraits(only == t.kind ? .isSelected : [])
                    }
                }
                if only == nil {
                    Text("Biggest single wins").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 4)
                }
            }
            .padding(.horizontal, 14).padding(.top, 12)
            if only == nil { ForEach(overview.biggestWins) { item in row(item) } }
            Divider()
        }
    }
}

extension DiskItem.Kind {
    var shortTitle: String {
        switch self {
        case .cache: return "Caches"
        case .buildArtifact: return "Old project builds"
        case .unusedApp: return "Unused apps"
        case .oldDownload: return "Old downloads"
        case .largeFile: return "Big files to move"
        case .trash: return "Trash"
        case .leftover: return "App leftovers"
        }
    }

    var color: Color {
        switch self {
        case .cache: return .orange
        case .buildArtifact: return .purple
        case .unusedApp: return .pink
        case .oldDownload: return .teal
        case .largeFile: return .blue
        case .trash: return .gray
        case .leftover: return .pink
        }
    }
}

/// Row icons without a per-file lookup: one icon per file type, cached, and real icons only
/// for apps and the Trash. Looking up every file's own icon took 1.7 s on the main thread for
/// ~180 rows; this takes a few milliseconds.
@MainActor
enum DiskIcons {
    private static var cache: [String: NSImage] = [:]

    static func icon(for item: DiskItem) -> NSImage {
        let key: String
        switch item.kind {
        case .unusedApp: key = item.path
        case .trash: key = "trash"
        case .largeFile, .oldDownload:
            let ext = (item.path as NSString).pathExtension.lowercased()
            key = ext.isEmpty ? "folder" : "ext:" + ext
        case .cache, .buildArtifact, .leftover: key = "folder"
        }
        if let hit = cache[key] { return hit }
        let image: NSImage
        if key == "folder" {
            image = NSWorkspace.shared.icon(for: .folder)
        } else if key.hasPrefix("ext:") {
            image = NSWorkspace.shared.icon(for: UTType(filenameExtension: String(key.dropFirst(4))) ?? .data)
        } else {
            image = NSWorkspace.shared.icon(forFile: item.path)
        }
        cache[key] = image
        return image
    }
}
