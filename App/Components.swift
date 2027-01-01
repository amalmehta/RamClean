import AppKit
import RamCleanCore
import SwiftUI

/// Quits every app that looks like deadweight, after one confirmation. Shown for two or more.
struct QuitAllButton: View {
    @EnvironmentObject var model: AppModel
    var dead: [Assessment]

    var body: some View {
        let waiting = dead.filter { !model.quitting.contains($0.group.habitKey) }
        if waiting.count >= 2 {
            let total = waiting.reduce(UInt64(0)) { $0 + $1.group.memoryBytes }
            Button("Quit all \(waiting.count) · frees about \(Format.bytes(total))") { model.quitAll(waiting) }
                .controlSize(.small)
                .help("Quits every app RamClean thinks is deadweight, after asking once")
        }
    }
}

struct UsageBar: View {
    var title: String
    var value: Double // 0…1
    var detail: String
    var tint: Color
    /// Shown under the bar when it opens recommendations on click.
    var hint: String? = nil
    /// A warning on its own line under the detail (e.g. "Full in ~3 days at this rate"), in the bar's tint.
    var note: String? = nil
    /// The last few minutes, drawn softly behind.
    var trend: [RecentReadings.Point] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.headline)
                Spacer()
                // No rolling digits: with a live reading every 2 s they cost more than half of what the
                // window used (4.2 s of CPU per 30 s with them, 1.6 s without, in a probe, 2026-12-31).
                Text("\(Int((value * 100).rounded()))%").font(.title2.weight(.semibold)).monospacedDigit()
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(.quaternary)
                    Capsule().fill(tint.gradient).frame(width: max(6, geo.size.width * min(1, max(0, value))))
                }
            }
            .frame(height: 8)
            Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).monospacedDigit()
            if let note {
                Text(note).font(.caption.weight(.medium)).foregroundStyle(tint).lineLimit(1)
            }
            if let hint {
                Label(hint, systemImage: "chevron.right.circle").font(.caption.weight(.medium)).foregroundStyle(tint)
                    .labelStyle(TrailingIconLabel())
            }
        }
        .padding(14)
        .background { TrendGraph(points: trend, tint: tint).clipShape(RoundedRectangle(cornerRadius: 12)) }
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        .lively(value)
    }
}

struct AppIcon: View {
    var path: String?
    var size: CGFloat = 22
    /// Rows redraw on every check, so each app's icon is read from disk once, not each time.
    private static let cache = NSCache<NSString, NSImage>()

    static func icon(_ path: String) -> NSImage {
        if let cached = cache.object(forKey: path as NSString) { return cached }
        let image = NSWorkspace.shared.icon(forFile: path)
        cache.setObject(image, forKey: path as NSString)
        return image
    }

    var body: some View {
        Group {
            if let path {
                Image(nsImage: Self.icon(path))
                    .resizable()
            } else {
                Image(systemName: "terminal").resizable().scaledToFit().padding(3).foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
    }
}

struct VerdictBadge: View {
    var assessment: Assessment

    var body: some View {
        let (text, color, symbol) = style
        Label(text, systemImage: symbol)
            .font(.caption.weight(.medium))
            .lineLimit(1)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
            .help(help)
    }

    private var style: (String, Color, String) {
        switch assessment.verdict {
        case .deadweight: return ("Deadweight \(Int(assessment.score * 100))%", .orange, "moon.zzz.fill")
        case .keep: return ("Keep · \(Int(assessment.score * 100))%", .green, "checkmark.circle.fill")
        case .protected(.busy(let work)): return (work.text, .blue, BusyBadge.symbol(work))
        case .protected(let reason): return (reason.text, .secondary, "lock.fill")
        }
    }

    private var help: String {
        if case .protected(.busy(let work)) = assessment.verdict { return "Not suggested while it's busy. \(work.detail)" }
        let source = assessment.usedModel ? "rules of thumb blended with your trained model" : "rules of thumb (model not trained yet)"
        return "Deadweight score \(Int(assessment.score * 100))% from \(source)."
    }
}

/// The small "Busy" tag on an app the active-work check is holding back from suggestions.
struct BusyBadge: View {
    var work: ActiveWorkReason

    var body: some View {
        Text("Busy")
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(Color.blue.opacity(0.15), in: Capsule())
            .foregroundStyle(.blue)
            .help("\(work.text). \(work.detail) RamClean won't suggest quitting it until it's done.")
            .accessibilityLabel("Busy: \(work.text)")
    }

    static func symbol(_ work: ActiveWorkReason) -> String {
        switch work {
        case .building: return "hammer.fill"
        case .buildPaused: return "pause.circle.fill"
        case .agentRunning: return "terminal.fill"
        case .playingAudio: return "speaker.wave.2.fill"
        case .preventingSleep: return "cup.and.saucer.fill"
        }
    }
}

/// The small "Eased" tag on an app RamClean slowed down for burning CPU in the background.
struct EasedBadge: View {
    var name: String

    var body: some View {
        Text("Eased")
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(Color.teal.opacity(0.15), in: Capsule())
            .foregroundStyle(.teal)
            .help("\(name) was using a lot of CPU in the background, so it now runs behind everything else. It gets full speed back when you switch to it.")
            .accessibilityLabel("Eased: running at background priority")
    }
}

extension Assessment {
    /// What the active-work check found, when that's why it isn't suggested.
    var activeWork: ActiveWorkReason? {
        if case .protected(.busy(let work)) = verdict { return work }
        return nil
    }
}

extension Assessment {
    /// Whether to offer Quit: every app but RamClean and the parts of macOS that run your desktop.
    var canQuit: Bool { ProtectionRules.canQuit(group, selfBundleID: Bundle.main.bundleIdentifier) }

    var isProtected: Bool {
        if case .protected = verdict { return true }
        return false
    }
}

/// What you can do with a protected app: quit it anyway, or restart it if it has swelled.
struct ProtectedActions: View {
    @EnvironmentObject var model: AppModel
    var assessment: Assessment
    var source: String

    var body: some View {
        let g = assessment.group
        HStack(spacing: 6) {
            if let growth = model.grown[g.habitKey] { RestartButton(name: g.name, key: g.habitKey, growth: growth) }
            if assessment.canQuit {
                Button("Quit") { model.quit(key: g.habitKey, source: source) }.controlSize(.small)
                    .accessibilityLabel("Quit \(g.name)")
                    .help("Quit \(g.name). RamClean won't suggest it, but it's your call. Teaches it nothing.")
            }
        }
    }
}

/// Every app you can quit, biggest first, whatever RamClean thinks of it.
struct QuitAnyAppMenu: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        let apps = model.assessments.filter { $0.canQuit && !model.quitting.contains($0.group.habitKey) }
            .sorted { $0.group.memoryBytes > $1.group.memoryBytes }
        Menu("Quit any app") {
            section("Apps", apps.filter { $0.group.kind == .app })
            section("Menu bar and background apps", apps.filter { $0.group.kind == .menuBar })
        }
        .controlSize(.small).fixedSize()
        .disabled(apps.isEmpty)
        .help("Quit any app that's open, biggest first. It's asked to close normally, so it can offer to save.")
    }

    @ViewBuilder private func section(_ title: String, _ apps: [Assessment]) -> some View {
        if !apps.isEmpty {
            Section(title) {
                ForEach(apps) { a in
                    Button("\(a.group.name) · \(Format.bytes(a.group.memoryBytes))") { model.quit(key: a.group.habitKey, source: "menu bar") }
                }
            }
        }
    }
}

struct TrailingIconLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) { configuration.title; configuration.icon }
    }
}

func memoryTint(_ s: SystemSnapshot?) -> Color {
    guard let s else { return .accentColor }
    switch s.pressure {
    case .critical: return .red
    case .warning: return .orange
    case .normal: return s.memoryUsedFraction > 0.85 ? .orange : .accentColor
    }
}

/// Stands in for an app's Quit button while it's shutting down.
struct QuittingLabel: View {
    var body: some View {
        HStack(spacing: 5) {
            ProgressView().controlSize(.mini)
            Text("Quitting…").font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// Restarts an app that has swelled since it started: frees the growth, keeps the app.
struct RestartButton: View {
    @EnvironmentObject var model: AppModel
    var name: String
    var key: String
    var growth: MemoryGrowth.Growth

    var body: some View {
        Button("Restart") { model.restart(key: key) }
            .controlSize(.small)
            .accessibilityLabel("Restart \(name)")
            .help("Quit \(name) and open it again, freeing about \(Format.bytes(growth.freed)) it has built up. Not counted as deadweight.")
    }
}

enum GrowthText {
    static func short(_ g: MemoryGrowth.Growth) -> String {
        "grew \(Format.bytes(g.from)) → \(Format.bytes(g.to))"
    }
    static func long(_ g: MemoryGrowth.Growth) -> String {
        "Grew from \(Format.bytes(g.from)) to \(Format.bytes(g.to)) since \(g.since.formatted(date: .omitted, time: .shortened)); restarting frees about \(Format.bytes(g.freed))"
    }
}


/// A small "Free trial: 5 days left" / "Trial ended" link to the Licence settings. Hidden once
/// licensed, and in a development copy.
struct LicenceBadge: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        switch model.licence {
        case .licensed, .salesNotSetUp, .free:
            EmptyView()
        default:
            Button { model.showLicenceSettings() } label: {
                Label(model.licence.title, systemImage: Self.symbol(model.licence)).font(.caption)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(Self.tint(model.licence))
            .help("Licence settings")
        }
    }

    static func symbol(_ s: LicenceState) -> String {
        switch s {
        case .trial: return "clock"
        case .licensed: return "checkmark.seal.fill"
        case .offlineGrace: return "wifi.slash"
        case .expired: return "lock.fill"
        case .salesNotSetUp: return "hammer"
        case .free: return "gift"
        }
    }

    static func tint(_ s: LicenceState) -> Color {
        switch s {
        case .licensed: return .green
        case .expired: return .orange
        default: return .secondary
        }
    }
}
