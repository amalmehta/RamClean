import RamCleanCore
import SwiftUI

/// Memory and CPU every 2 seconds, only while a window or the menu bar panel is on screen, so the
/// bars move as your Mac does. What to suggest is still decided by the slower full checks. Apart
/// from `AppModel`, so a new reading redraws the bars and not every list.
@MainActor
final class LiveReadings: ObservableObject {
    static let every: TimeInterval = 2
    private(set) var latest: SystemSnapshot?
    private(set) var recent = RecentReadings()
    private var timer: Timer?
    // Its own: CPU use is measured since a sampler's last look, and the checks need theirs steady.
    private let sampler = SystemSampler()
    private let queue = DispatchQueue(label: "RamClean.live", qos: .utility)

    /// `s` with the newest memory and CPU figures.
    func over(_ s: SystemSnapshot) -> SystemSnapshot {
        guard let latest else { return s }
        var out = s
        out.usedMemory = latest.usedMemory; out.compressedMemory = latest.compressedMemory
        out.swapUsed = latest.swapUsed; out.pressure = latest.pressure; out.cpuPercent = latest.cpuPercent
        return out
    }

    /// A full check's reading. Keeps the graph going while nothing is on screen.
    func note(_ s: SystemSnapshot, at now: Date = Date()) {
        if timer == nil { recent.add(s, at: now) }
    }

    func run(_ on: Bool) {
        guard on != (timer != nil) else { return }
        timer?.invalidate()
        timer = nil
        guard on else { latest = nil; return }
        let sampler = sampler
        queue.async { _ = sampler.sample(disk: false) } // where CPU use is counted from
        let t = Timer(timeInterval: Self.every, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.read() } }
        t.tolerance = 0.3
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func read() {
        let sampler = sampler
        queue.async {
            let s = sampler.sample(disk: false)
            Task { @MainActor in
                guard self.timer != nil else { return }
                self.objectWillChange.send()
                self.latest = s
                self.recent.add(s, at: Date())
            }
        }
    }
}

/// Draws its content again with each live reading.
struct WithLive<Content: View>: View {
    @ObservedObject var live: LiveReadings
    @ViewBuilder var content: (LiveReadings) -> Content
    var body: some View { content(live) }
}

/// The last few minutes as a soft shape behind a bar.
struct TrendShape: Shape {
    var points: [RecentReadings.Point]

    func path(in r: CGRect) -> Path {
        guard points.count > 1 else { return Path() }
        let spots = points.map { CGPoint(x: r.minX + r.width * $0.x, y: r.maxY - r.height * $0.y) }
        var p = Path()
        p.addLines(spots)
        p.addLine(to: CGPoint(x: spots.last!.x, y: r.maxY))
        p.addLine(to: CGPoint(x: spots[0].x, y: r.maxY))
        p.closeSubpath()
        return p
    }
}

struct TrendGraph: View {
    var points: [RecentReadings.Point]
    var tint: Color

    var body: some View {
        // No outline: it would run through the words in front.
        TrendShape(points: points)
            .fill(LinearGradient(colors: [tint.opacity(0.2), tint.opacity(0.04)], startPoint: .top, endPoint: .bottom))
            .accessibilityHidden(true)
    }
}

/// Memory that came back when apps quit, shown for a few seconds.
struct Freed: Equatable {
    var names: [String]
    var bytes: UInt64
    var text: String {
        let who = names.count > 2 ? "\(names.count) apps" : names.joined(separator: " and ")
        return bytes > 0 ? "\(who) quit · about \(Format.bytes(bytes)) freed" : "\(who) quit"
    }
}

/// The view it's in animates it coming and going, with `.lively(model.freed)`.
struct FreedNote: View {
    var freed: Freed

    var body: some View {
        Label(freed.text, systemImage: "checkmark.circle.fill")
            .font(.callout.weight(.medium)).foregroundStyle(.green).monospacedDigit()
            .contentTransition(.numericText())
            .lineLimit(1)
            .padding(.horizontal, 12).padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            .transition(.move(edge: .top).combined(with: .opacity))
    }
}

/// Animates changes to `value`, unless Reduce Motion is on in System Settings.
private struct Lively<V: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var still
    var value: V
    func body(content: Content) -> some View { content.animation(still ? nil : .snappy(duration: 0.4), value: value) }
}

/// A row that lights up under the pointer, and fades back while its app is quitting.
private struct LivelyRow: ViewModifier {
    @State private var over = false
    var leaving: Bool
    func body(content: Content) -> some View {
        content
            .background(Color.primary.opacity(over ? 0.05 : 0), in: RoundedRectangle(cornerRadius: 8))
            .opacity(leaving ? 0.55 : 1)
            .onHover { over = $0 }
            .lively(over)
            .lively(leaving)
    }
}

extension View {
    func lively<V: Equatable>(_ value: V) -> some View { modifier(Lively(value: value)) }
    func livelyRow(leaving: Bool) -> some View { modifier(LivelyRow(leaving: leaving)) }
}
