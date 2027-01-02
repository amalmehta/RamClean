import RamCleanCore
import SwiftUI

struct MenuBarView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let apps = model.assessments.filter { $0.group.kind == .app }
        let dead = apps.filter(\.isSuggestable)
        VStack(alignment: .leading, spacing: 12) {
            if let s = model.system {
                WithLive(live: model.live) { live in
                    let s = live.over(s)
                    UsageBar(title: "Memory", value: s.memoryUsedFraction,
                             detail: "\(Format.bytes(s.usedMemory)) of \(Format.bytes(s.totalMemory)) · pressure \(s.pressure.label)",
                             tint: memoryTint(s), trend: live.recent.points(\.memory))
                }
                // Disk only earns a line here when it needs attention: filling within a week, or near its alert line.
                let used = (1 - s.diskFreeFraction) * 100
                if (model.diskFullInDays ?? .infinity) <= 7 || used >= model.prefs.diskAlertUsedPercent - 5 {
                    UsageBar(title: "Disk", value: 1 - s.diskFreeFraction,
                             detail: "\(Format.bytes(UInt64(max(0, s.diskFree)))) free"
                                + (model.diskFullInDays.map { " · full in ~\(max(1, Int($0.rounded()))) days at this rate" } ?? ""),
                             tint: .red)
                }
            }
            if let freed = model.freed { FreedNote(freed: freed) }
            // What it did today without asking, so silent work isn't invisible.
            if let did = QuietWork.today(model.events, now: Date()) {
                Label(did, systemImage: "sparkles")
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(3).fixedSize(horizontal: false, vertical: true)
            }
            if let app = model.heldForCall {
                Label(CallHold.note(app), systemImage: "mic.fill")
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    .help("\"Quit…?\", the weekly summary, the disk forecast and stopped-responding notices wait until the microphone is let go, for two hours at most. Alerts that the Mac is struggling still come. Turn this off in Settings → General.")
            }
            if let trouble = model.notificationTrouble {
                HStack(alignment: .firstTextBaseline) {
                    Label(trouble.text, systemImage: "bell.slash")
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("Open Settings…") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") { NSWorkspace.shared.open(url) }
                    }
                    .controlSize(.small)
                    .accessibilityLabel("Open notification settings")
                }
            }
            let swollen = apps.filter { model.grown[$0.group.habitKey] != nil && !model.quitting.contains($0.group.habitKey) }
                .sorted { model.grown[$0.group.habitKey]!.freed > model.grown[$1.group.habitKey]!.freed }
            if !swollen.isEmpty {
                Text("Restart to free memory").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(swollen.prefix(3)) { a in
                    let g = model.grown[a.group.habitKey]!
                    HStack(spacing: 8) {
                        AppIcon(path: a.group.bundlePath, size: 18)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(a.group.name).lineLimit(1)
                            Text(GrowthText.short(g)).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        RestartButton(name: a.group.name, key: a.group.habitKey, growth: g)
                    }
                }
            }
            Text(dead.isEmpty ? "Biggest apps" : "Looks like deadweight").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ForEach((dead.isEmpty ? Array(apps.prefix(5)) : Array(dead.prefix(5)))) { a in
                HStack(spacing: 8) {
                    AppIcon(path: a.group.bundlePath, size: 18)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(a.group.name).lineLimit(1)
                        Text(caption(a)).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    Text(Format.bytes(a.group.memoryBytes)).font(.caption).monospacedDigit()
                    if model.quitting.contains(a.group.habitKey) {
                        QuittingLabel()
                    } else if a.canQuit {
                        Button("Quit") { model.quit(key: a.group.habitKey, source: "menu bar") }.controlSize(.small)
                            .accessibilityLabel("Quit \(a.group.name)")
                    }
                }
                .livelyRow(leaving: model.quitting.contains(a.group.habitKey))
            }
            HStack {
                QuitAllButton(dead: dead)
                Spacer(minLength: 0)
                QuitAnyAppMenu()
            }
            Divider()
            // Here as well as on the alert, whose banner is gone in seconds.
            if model.extraBuilds > 0 {
                Button("\(BuildPause.buttonLabel(model.extraBuilds)) over your limit of \(Int(model.prefs.maxBuildsAtOnce))", systemImage: "hammer.fill") { model.pauseExtraBuilds() }
                    .buttonStyle(OrangeButtonStyle())
                    .help("Stops the newest builds where they are, so the ones closest to finishing get the Mac. RamClean starts them again one at a time as the others finish.")
            }
            if !model.pausedBuilds.isEmpty {
                Button("Resume \(model.pausedBuilds.count) paused build\(model.pausedBuilds.count == 1 ? "" : "s")") { model.resumeAllBuilds() }
                    .buttonStyle(.borderless)
                    .help("RamClean paused these because too many builds were running together. It starts them again one at a time as the others finish; this starts them all now.")
            }
            if let until = model.pausedUntil, model.notificationsPaused {
                Button("Resume notifications (paused until \(until.formatted(date: .omitted, time: .shortened)))") { model.resumeNotifications() }
                    .buttonStyle(.borderless)
            } else {
                Button("Pause notifications for 1 hour") { model.pauseNotifications(for: 3600) }
                    .buttonStyle(.borderless)
                    .help("Hold suggestions and alerts, say during a call or a presentation")
            }
            LicenceBadge()
            HStack {
                Button("Open RamClean") {
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                }
                Spacer()
                SettingsLink { Image(systemName: "gearshape") }.help("Settings").accessibilityLabel("Settings")
                Button { AlwaysOpen.shared.quitOnPurpose() } label: { Image(systemName: "power") }
                    .help(AlwaysOpen.shared.isOn ? "Quit RamClean until you open it or log in again" : "Quit RamClean")
                    .accessibilityLabel("Quit RamClean")
            }
            .buttonStyle(.borderless)
        }
        .padding(14)
        .lively(model.freed)
        .frame(width: 340)
    }

    private func caption(_ a: Assessment) -> String {
        switch a.verdict {
        case .protected(let r): return r.text
        case .deadweight: return "Idle \(Format.duration(minutes: a.features.minutesSinceActive)) · deadweight \(Int(a.score * 100))%"
        case .keep: return "Keep · score \(Int(a.score * 100))%"
        }
    }
}

/// Filled orange. A prominent button tinted `.orange` comes out pure red in the menu bar panel,
/// whose see-through background shifts system colors, and grey in an inactive window.
private struct OrangeButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(Color(.sRGB, red: 0, green: 0, blue: 0))
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(Color(.sRGB, red: 1, green: 0.62, blue: 0.1), in: RoundedRectangle(cornerRadius: 6))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}
