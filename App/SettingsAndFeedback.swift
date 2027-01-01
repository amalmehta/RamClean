import AppKit
import RamCleanCore
import ServiceManagement
import SwiftUI

enum SettingsTab: Hashable { case general, thresholds, protection, data, licence }

struct SettingsView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        TabView(selection: $model.settingsTab) {
            GeneralSettings().tabItem { Label("General", systemImage: "gearshape") }.tag(SettingsTab.general)
            ThresholdSettings().tabItem { Label("Thresholds", systemImage: "slider.horizontal.3") }.tag(SettingsTab.thresholds)
            ProtectionSettings().tabItem { Label("Protection", systemImage: "lock.shield") }.tag(SettingsTab.protection)
            DataSettings().tabItem { Label("Data", systemImage: "externaldrive") }.tag(SettingsTab.data)
            if !model.licensing.config.isFree {  // no licence to show while RamClean is free
                LicenceSettings().tabItem { Label("Licence", systemImage: "key") }.tag(SettingsTab.licence)
            }
        }
        .frame(width: 560, height: 470)
    }
}

private struct GeneralSettings: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject private var updater = Updater.shared
    /// Re-checked every second while Settings is showing, so the row flips to "On" as soon as you
    /// grant access.
    @State private var trusted = AXIsProcessTrusted()
    @ObservedObject private var alwaysOpen = AlwaysOpen.shared
    private let recheck = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
    /// The timer outlives a closed Settings window, so each tick asks whether it is on screen.
    @State private var window = WindowProbe.Box()

    var body: some View {
        Form {
            AlwaysOpenToggle()
            if alwaysOpen.status == .requiresApproval {
                LabeledContent("macOS needs your OK to open RamClean at login") {
                    Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() }
                }
            }
            if let problem = alwaysOpen.problem {
                Text(problem).font(.caption).foregroundStyle(.red)
            }
            Text("Opens RamClean at login, and again within seconds if it crashes or something else closes it, including Quit in the Dock. ⌘Q only closes its windows. To really quit, use the power button in the menu bar panel or ⌥⌘Q; it then stays closed until you open it or log in again.")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("Send notifications suggesting apps to quit", isOn: $model.prefs.notificationsEnabled)
            Toggle("Send a summary of last week on Monday mornings", isOn: $model.prefs.weeklySummaryEnabled)
            Button("Send a test notification") { model.notifier.sendTest() }
            Toggle("Clean up automatically", isOn: $model.prefs.autoCleanEnabled)
            if model.prefs.autoCleanEnabled {
                Picker("Quit apps idle for", selection: $model.prefs.autoCleanIdleMinutes) {
                    ForEach([30.0, 60, 120], id: \.self) { Text(Format.duration(minutes: $0)).tag($0) }
                }
                Picker("Clear old build folders every", selection: $model.prefs.autoCleanHours) {
                    ForEach([6.0, 8, 12], id: \.self) { Text("\(Int($0)) hours").tag($0) }
                }
                if let last = [model.autoCleanClock.lastScheduled, model.autoCleanClock.lastApps, model.autoCleanClock.lastDisk].compactMap({ $0 }).max() {
                    LabeledContent("Last clean") {
                        TimelineView(.periodic(from: .now, by: 60)) { _ in Text(last, format: .relative(presentation: .named)) }
                    }
                }
            }
            Text("Every 15 minutes, quits apps marked deadweight that you haven't used for \(Format.duration(minutes: model.prefs.autoCleanIdleMinutes)) and that have no unsaved changes. A shorter wait frees memory sooner; a longer one quits fewer apps you were coming back to. Every \(Int(model.prefs.autoCleanHours)) hours, or sooner if the disk is on course to fill within 3 days, it also moves build folders of projects untouched for \(Int(model.prefs.activeDays)) days to the Trash. A notification says what it did, and Undo is on it and at the top of the Activity Log. While this is on, RamClean doesn't send \"Quit?\" notifications about apps it will quit this way, unless macOS says memory is short; they stay in the menu bar panel with a Quit button.")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("Ease apps that are busy in the background", isOn: $model.prefs.easeEnabled)
            Text("An app you haven't used for \(Format.duration(minutes: model.prefs.recentUseMinutes)) that averages \(Int(model.prefs.cpuHogPercent))% CPU or more (half that on battery, in Low Power Mode or when the Mac is running hot) is moved behind everything else instead of being asked about: it keeps its windows as they are and gets full speed back the moment you switch to it. While the Mac is overloaded (twice as much wanting to run as it has cores) nothing is eased and eased apps get their speed back, since they would otherwise get almost no time at all; short of that, an eased app's background work (a sync, a download) can still be slow. Apps that are building, playing audio, keeping the Mac awake or on your always-keep list are left alone. Nothing is quit, so there's no notification; the Activity Log says what was eased.")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("Restart swollen apps while I'm away", isOn: $model.prefs.restartSwollenWhileAway)
            Text("When the screen has been locked or asleep for 10 minutes, an app you keep whose memory has grown by 1 GB or more (and at least doubled) is quit and opened again, so you come back to the same app, lighter. Never an app with unsaved changes, one that's busy, the one left in front, or one on your always-keep list; each app at most once a day. A notification says what was restarted when you're back.")
                .font(.caption).foregroundStyle(.secondary)
            if model.prefs.restartSwollenWhileAway && (!AppModel.macKeepsWindows || !trusted) {
                Text(!AppModel.macKeepsWindows
                     ? "Not running yet: macOS is set to close an app's windows when it quits, so a restarted app would come back empty. Turn off \"Close windows when quitting an application\" in System Settings → Desktop & Dock. Browsers also need their own \"reopen tabs\" setting."
                     : "Not running yet: it needs Accessibility access (below) to see unsaved changes.")
                    .font(.caption).foregroundStyle(.orange)
            }
            Toggle("Tell me when an app stops responding", isOn: $model.prefs.noticeStuckApps)
            Text("An app in the background that hasn't answered for 3 minutes gets one notification with a Force Quit button, so you find out when it happens rather than when you next need the app. RamClean never force quits by itself, since that loses unsaved work. The notification goes away if the app recovers. Nothing is checked while the Mac is overloaded, when every app answers late.")
                .font(.caption).foregroundStyle(.secondary)
            if model.prefs.noticeStuckApps && !trusted {
                Text("Not running yet: it needs Accessibility access (below) to ask apps whether they're answering.")
                    .font(.caption).foregroundStyle(.orange)
            }
            Toggle("Hold questions while I'm on a call", isOn: $model.prefs.holdQuestionsOnCalls)
            Text("While an app is using the microphone (a call, a recording), RamClean doesn't ask \"Quit…?\", and the weekly summary, the disk forecast and stopped-responding notices wait too. They come once the microphone is let go, if they're still true; after two hours of one stretch they come anyway. Alerts that the Mac is struggling right now, and answers to something you did, aren't held.")
                .font(.caption).foregroundStyle(.secondary)
            Picker("Check every", selection: $model.prefs.checkInterval) {
                ForEach([5.0, 10, 15, 30, 60, 120], id: \.self) { Text("\(Int($0)) seconds").tag($0) }
            }
            Text("In Low Power Mode, and while you're away (screen locked or display asleep), RamClean checks at most once a minute.").font(.caption).foregroundStyle(.secondary)
            Picker("Offer Force Quit after", selection: $model.prefs.forceQuitAfterSeconds) {
                ForEach([5.0, 8, 10, 15, 30], id: \.self) { Text("\(Int($0)) seconds").tag($0) }
            }
            Text("RamClean asks apps to quit politely first. If one is still running after this long, it offers Force Quit (which loses unsaved work).")
                .font(.caption).foregroundStyle(.secondary)
            LabeledContent("Spot unsaved changes before quitting") {
                if trusted {
                    Text("On").foregroundStyle(.secondary)
                } else {
                    Button("Allow Accessibility…") {
                        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
                    }
                }
            }
            Text("RamClean always asks before quitting the app you're using. With Accessibility access it also asks before quitting an app with unsaved documents.")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("Check for updates automatically", isOn: Binding(get: { updater.automaticallyChecks }, set: { updater.automaticallyChecks = $0 }))
                .disabled(!updater.isConfigured)
            LabeledContent(updater.isConfigured ? "Updates are signed and checked against RamClean's update feed" : "Updates aren't set up in this copy yet") {
                Button("Check for Updates…") { updater.checkForUpdates() }.disabled(!updater.canCheck)
            }
            if model.licensing.config.supportReady {
                Section {
                    LabeledContent("RamClean is free, with nothing locked") {
                        Button("Pay What You Want…") { NSWorkspace.shared.open(model.licensing.config.supportURL) }
                    }
                    Text("If it saves you time, you can pay what you like, from $0. Paying changes nothing in the app.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .background(WindowProbe(box: window))
        .onReceive(recheck) { _ in
            guard window.isShowing else { return }
            let now = AXIsProcessTrusted()
            if now != trusted { trusted = now }
            alwaysOpen.refresh()
        }
    }
}

/// Tells a view whether the window it sits in is on screen.
private struct WindowProbe: NSViewRepresentable {
    final class Box {
        weak var view: NSView?
        var isShowing: Bool { view?.window?.isVisible == true }
    }

    let box: Box

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        box.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { box.view = view }
}

private struct ThresholdSettings: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Form {
            Section("When to suggest") {
                slider("Memory used at least", $model.prefs.memoryTriggerPercent, 50...95, 5, "%")
                slider("App uses at least", $model.prefs.minAppMemoryMB, 100...3000, 100, " MB")
                slider("Or idle app CPU at least", $model.prefs.cpuHogPercent, 20...200, 10, "%")
                slider("Deadweight score at least", Binding(get: { model.prefs.deadweightThreshold * 100 },
                                                            set: { model.prefs.deadweightThreshold = $0 / 100 }), 50...95, 5, "%")
            }
            Section("How often") {
                slider("Ask about the same app at most every", $model.prefs.cooldownHours, 1...24, 1, " h")
                slider("At most one suggestion every", $model.prefs.minMinutesBetweenNotifications, 1...60, 1, " min")
            }
            Section {
                Text("Suggestions you don't answer are spaced out: longer each time for the same app, and for all of them after a few in a row. Answering one, or quitting the app, starts afresh.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Alerts: notify with what to quit, clear or move") {
                Toggle("Alert when memory, CPU or disk crosses its threshold", isOn: $model.prefs.alertsEnabled)
                slider("Memory used at least", $model.prefs.memoryAlertPercent, 50...99, 1, "%")
                Text("…and macOS says memory is short, or it's \(Int(ThresholdMonitor.nearlyFull))% used. A Mac can sit well above this line with memory to spare.")
                    .font(.caption).foregroundStyle(.secondary)
                slider("CPU at least", $model.prefs.cpuAlertPercent, 50...100, 1, "%")
                LabeledContent("…for at least") {
                    Stepper("\(Int(model.prefs.cpuAlertMinutes)) min", value: $model.prefs.cpuAlertMinutes, in: 1...15)
                }
                LabeledContent("Builds at once, at most") {
                    Stepper("\(Int(model.prefs.maxBuildsAtOnce))", value: $model.prefs.maxBuildsAtOnce, in: 1...16)
                }
                Text("With more builds than this running together, the CPU alert names the projects that are building instead of apps to quit.")
                    .font(.caption).foregroundStyle(.secondary)
                slider("Disk used at least", $model.prefs.diskAlertUsedPercent, 80...100, 1, "%")
                Picker("While still over, remind every", selection: $model.prefs.alertRepeatMinutes) {
                    ForEach([15.0, 30, 60, 120, 240], id: \.self) { Text($0 < 60 ? "\(Int($0)) min" : "\(Int($0 / 60)) h").tag($0) }
                }
            }
            Section("What counts as unused") {
                LabeledContent("Not opened for") {
                    Stepper("\(Int(model.prefs.staleDays)) days", value: $model.prefs.staleDays, in: 30...365, step: 15)
                }
                LabeledContent("Active work if touched within") {
                    Stepper("\(Int(model.prefs.activeDays)) days", value: $model.prefs.activeDays, in: 7...90, step: 7)
                }
                Text("Apps, downloads and big files you haven't opened in that long are suggested for removal or moving off the Mac. Projects and files changed recently, and build folders being written to, are never suggested.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func slider(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>, _ step: Double, _ unit: String) -> some View {
        LabeledContent(title) {
            HStack {
                Slider(value: value, in: range, step: step).frame(width: 180)
                Text("\(Int(value.wrappedValue))\(unit)").monospacedDigit().frame(width: 64, alignment: .trailing)
            }
        }
    }
}

private struct ProtectionSettings: View {
    @EnvironmentObject var model: AppModel
    @State private var newWorkTool = ""

    var body: some View {
        Form {
            Section("Never suggest") {
                slider
                Toggle("Apps that are busy working (Xcode building, Claude generating, …)", isOn: $model.prefs.protectBusyWorkTools)
                LabeledContent("Busy means CPU above") {
                    Stepper("\(Int(model.prefs.busyCPUPercent))%", value: $model.prefs.busyCPUPercent, in: 5...100, step: 5)
                }
                Toggle("Menu bar utilities", isOn: Binding(get: { !model.prefs.includeMenuBarApps }, set: { model.prefs.includeMenuBarApps = !$0 }))
                Text("Apps playing audio, the app in front, terminals running a command, and macOS itself are always protected.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Always keep") {
                if model.prefs.alwaysKeep.isEmpty { Text("Tap “Always keep” on a notification to add an app here.").foregroundStyle(.secondary) }
                ForEach(model.prefs.alwaysKeep, id: \.self) { id in
                    HStack {
                        Text(model.habitStore.habits[id]?.name ?? id)
                        Text(id).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button { model.prefs.alwaysKeep.removeAll { $0 == id } } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless)
                    }
                }
            }
            Section("Work tools (bundle IDs; * matches a prefix)") {
                ForEach(model.prefs.workTools, id: \.self) { id in
                    HStack {
                        Text(id).font(.callout.monospaced())
                        Spacer()
                        Button { model.prefs.workTools.removeAll { $0 == id } } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless)
                    }
                }
                HStack {
                    TextField("com.example.App", text: $newWorkTool).onSubmit(addWorkTool)
                    Button("Add", action: addWorkTool).disabled(newWorkTool.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                Button("Restore defaults") { model.prefs.workTools = Preferences.defaultWorkTools }
            }
        }
        .formStyle(.grouped)
    }

    private var slider: some View {
        LabeledContent("Apps used in the last") {
            Stepper("\(Int(model.prefs.recentUseMinutes)) min", value: $model.prefs.recentUseMinutes, in: 0...240, step: 5)
        }
    }

    private func addWorkTool() {
        let id = newWorkTool.trimmingCharacters(in: .whitespaces)
        guard !id.isEmpty, !model.prefs.workTools.contains(id) else { return }
        model.prefs.workTools.append(id)
        newWorkTool = ""
    }
}

private struct DataSettings: View {
    @EnvironmentObject var model: AppModel
    @State private var confirmClear = false

    var body: some View {
        Form {
            Section("Stored on this Mac only") {
                LabeledContent("Folder", value: model.dataDirectory.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                Text("habits.json (usage per app per day), events.jsonl (activity log), training.jsonl (your answers), feedback.jsonl.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([model.dataDirectory]) }
            }
            Section {
                Button("Clear habit history…", role: .destructive) { confirmClear = true }
                Button("Reset preferences to defaults") { model.prefs = Preferences() }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Delete all recorded habits and the activity log?", isPresented: $confirmClear) {
            Button("Clear history", role: .destructive) { model.clearHabits() }
        }
    }
}

/// Trial days left, licensed, offline or expired; Buy; and the licence key.
private struct LicenceSettings: View {
    @EnvironmentObject var model: AppModel
    @State private var key = ""
    @State private var message: String?
    @State private var busy = false
    @State private var confirmDeactivate = false
    @State private var deactivateFailed = false

    var body: some View {
        let state = model.licence, config = model.licensing.config
        Form {
            Section {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: LicenceBadge.symbol(state)).font(.title).foregroundStyle(LicenceBadge.tint(state))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(state.title).font(.headline)
                        Text(state.detail(config)).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if !state.isLicensed {
                    Button("Buy \(config.name) – \(config.price)") { model.buy() }.buttonStyle(.borderedProminent)
                }
                if let problem = model.licenceProblem {
                    Text(problem).font(.callout).foregroundStyle(.orange)
                }
            }
            if let r = model.licenceRecord {
                Section("Licence key") {
                    LabeledContent("Key", value: r.maskedKey)
                    if let email = r.customerEmail { LabeledContent("Registered to", value: email) }
                    LabeledContent("Last checked", value: r.lastValidated.formatted(date: .abbreviated, time: .shortened))
                    HStack {
                        Button("Check Now") { run { await model.checkLicence(); return nil } }
                        Spacer()
                        Button("Deactivate on This Mac…") { confirmDeactivate = true }
                    }
                    .disabled(busy)
                    if deactivateFailed {
                        Button("Remove the Key from This Mac Anyway", role: .destructive) {
                            model.forgetLicence()
                            deactivateFailed = false
                            message = nil
                        }
                    }
                    Text("Deactivating frees this Mac's activation, so you can use the key on another Mac.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Section("Licence key") {
                    TextField("Key", text: $key, prompt: Text("Paste the key from your receipt email"))
                        .font(.body.monospaced())
                        .onSubmit(activate)
                    Button("Activate", action: activate).disabled(busy || key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Text("Activating sends the key and this Mac's name to Lemon Squeezy, the licence server. RamClean re-checks the key about once a day and keeps working offline for \(config.offlineGraceDays) days.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if busy { ProgressView().controlSize(.small) }
            if let message { Text(message).font(.callout).foregroundStyle(.red) }
            Link("Website, privacy and refunds", destination: config.websiteURL).font(.caption)
        }
        .formStyle(.grouped)
        .confirmationDialog("Deactivate RamClean on this Mac?", isPresented: $confirmDeactivate) {
            Button("Deactivate", role: .destructive) {
                run {
                    let error = await model.deactivateLicence()
                    deactivateFailed = error != nil
                    return error
                }
            }
        } message: {
            Text("Quitting apps, clearing space and learning will need a licence again on this Mac.")
        }
    }

    private func activate() {
        let k = key
        run {
            let error = await model.activateLicence(k)
            if error == nil { key = "" }
            return error
        }
    }

    private func run(_ work: @escaping @MainActor () async -> String?) {
        busy = true
        message = nil
        Task {
            message = await work()
            busy = false
        }
    }
}

struct FeedbackView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var kind = "Idea"
    @State private var text = ""
    @State private var saved = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Feedback").font(.title2.weight(.semibold))
            Picker("", selection: $kind) {
                ForEach(["Idea", "Wrong suggestion", "Bug", "Other"], id: \.self) { Text($0) }
            }
            .pickerStyle(.segmented).labelsHidden()
            TextEditor(text: $text)
                .font(.body)
                .frame(minHeight: 120)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
            if saved {
                Label("Saved to feedback.jsonl in RamClean's data folder.", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.callout)
            }
            HStack {
                Button("Show file") { NSWorkspace.shared.activateFileViewerSelecting([model.dataDirectory.appendingPathComponent("feedback.jsonl")]) }
                    .buttonStyle(.link)
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save() }.keyboardShortcut(.defaultAction).disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private func save() {
        let entry: [String: String] = [
            "date": ISO8601DateFormatter().string(from: Date()), "kind": kind, "text": text,
            "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
        ]
        guard var line = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]) else { return }
        line.append(0x0A)
        let url = model.dataDirectory.appendingPathComponent("feedback.jsonl")
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(line); try? h.close() } else { try? line.write(to: url) }
        text = ""
        saved = true
    }
}
