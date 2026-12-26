import RunnerKeeperCore
import ServiceManagement
import SwiftUI

@main
struct RunnerKeeperApp: App {
    init() {
        Notifier.shared.start()
        AwakeKeeper.shared.setKeepAwake(AppSettings.shared.keepAwake)
        RunnerMonitor.shared.start()
        _ = AppUpdater.shared
    }

    var body: some Scene {
        MenuBarExtra {
            RunnerMenu(monitor: .shared, settings: .shared)
        } label: {
            MenuIcon(monitor: .shared)
        }
        .menuBarExtraStyle(.menu)

        Settings {
            SettingsView(monitor: .shared, settings: .shared)
        }

        Window("Install Runner", id: "install-runner") {
            InstallRunnerView(installer: .shared, monitor: .shared)
        }
        .windowResizability(.contentSize)
    }
}

private struct MenuIcon: View {
    let monitor: RunnerMonitor

    var body: some View {
        if monitor.hasProblem {
            Image(systemName: "exclamationmark.triangle.fill")
                .accessibilityLabel("A runner needs attention")
        } else if monitor.isSettling {
            Image(systemName: "arrow.triangle.2.circlepath")
                .accessibilityLabel("A runner is starting")
        } else {
            Image(systemName: "server.rack")
                .accessibilityLabel(monitor.runners.isEmpty ? "No runners found" : "Runners online")
        }
    }
}

private struct RunnerMenu: View {
    let monitor: RunnerMonitor
    @Bindable var settings: AppSettings
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(summary)

        if monitor.runners.isEmpty {
            Text("Install a runner below, or add the folder of one you set up with svc.sh.")
        }

        ForEach(monitor.runners) { runner in
            RunnerSubmenu(runner: runner, monitor: monitor, settings: settings)
        }

        if let error = monitor.githubError {
            Text("GitHub: \(error)")
        }

        let problems = monitor.macSetup.problems + monitor.storageProblems
        if !problems.isEmpty {
            Divider()
            ForEach(problems, id: \.self) { problem in
                Button {
                    openSettingsPane(for: problem)
                } label: {
                    Label(problem, systemImage: "exclamationmark.circle")
                }
            }
        }

        Divider()

        Toggle("Restart Runners That Stop", isOn: $settings.autoRestart)
        Toggle("Keep Mac Awake", isOn: $settings.keepAwake)
        Toggle("Notify About Runners", isOn: $settings.notify)
        if settings.notify, !Notifier.shared.isAllowed {
            Button("Allow Notifications in System Settings…") {
                openLink("x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(Bundle.main.bundleIdentifier ?? "")")
            }
        }
        Toggle("Launch at Login", isOn: $launchAtLogin)
            .onChange(of: launchAtLogin) { _, enabled in
                do {
                    if enabled {
                        try SMAppService.mainApp.register()
                    } else {
                        try SMAppService.mainApp.unregister()
                    }
                } catch {
                    launchAtLogin = SMAppService.mainApp.status == .enabled
                }
            }

        Divider()

        Button("Check Now") { Task { await monitor.check() } }
            .keyboardShortcut("r")
        Button("Install Runner…") {
            NSApp.activate()
            openWindow(id: "install-runner")
        }
        Button("Add Runner Folder…") { monitor.addFolder() }
        SettingsLink { Text("Settings…") }
            .keyboardShortcut(",")

        Divider()

        Button("Check for Updates…") { AppUpdater.shared.checkForUpdates() }
            .disabled(!AppUpdater.shared.canCheckForUpdates)

        Button("Quit Runner Keeper") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
    }

    private var summary: String {
        let runners = monitor.runners
        guard !runners.isEmpty else { return "No runners found" }
        let up = runners.filter(\.health.isUp).count
        if up == runners.count {
            return runners.count == 1 ? "1 runner online" : "All \(runners.count) runners online"
        }
        return "\(up) of \(runners.count) runners online"
    }

    private func openSettingsPane(for problem: String) {
        if problem.contains(" free") {
            openLink("x-apple.systempreferences:com.apple.settings.Storage")
        } else if problem.hasPrefix("FileVault") {
            openLink("x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension")
        } else if problem.hasPrefix("Automatic login") {
            openLink("x-apple.systempreferences:com.apple.Users-Groups-Settings.extension")
        } else {
            openLink("x-apple.systempreferences:com.apple.Energy-Settings.extension")
        }
    }
}

private struct RunnerSubmenu: View {
    let runner: RunnerItem
    let monitor: RunnerMonitor
    let settings: AppSettings

    var body: some View {
        Menu {
            if let job = runner.job {
                if let started = job.started {
                    Text("Running \(job.name) since \(started.formatted(date: .omitted, time: .shortened))")
                } else {
                    Text("Running \(job.name)")
                }
            }
            if let detail = runner.health.detail {
                Text(detail)
            }
            if let scope = runner.scopeName {
                Text("Registered to \(scope)")
            }
            if let restart = runner.lastRestart {
                Text("Last restarted \(restart.formatted(date: .abbreviated, time: .shortened))")
            }
            if let error = runner.lastError {
                Text("Error: \(error)")
            }

            Divider()

            if let guest = runner.guest {
                if runner.health == .leftStopped {
                    Button("Start") { Task { await monitor.restartNow(runner.id) } }
                } else {
                    Button("Restart Now") { Task { await monitor.restartNow(runner.id) } }
                    Button("Stop Its \(guest.kind.capitalizedFirstWords) and Leave It Stopped") {
                        Task { await monitor.stop(runner.id) }
                    }
                }
                Toggle("Keep Running", isOn: Binding(
                    get: { !settings.leftAlone.contains(runner.id) },
                    set: { monitor.setKeepRunning($0, for: runner.id) }
                ))
                .disabled(!settings.autoRestart)
                Divider()
                if case .tartVM(let vm) = guest {
                    Button("Open VM Log") { NSWorkspace.shared.open(URL(fileURLWithPath: TartCLI.logPath(vm))) }
                }
                Button("Remove Runner and Its \(guest.kind.capitalizedFirstWords)…") { confirmRemoval() }
                    .disabled(RunnerInstaller.shared.isWorking)
            } else if let service = runner.service {
                if runner.health == .leftStopped {
                    Button("Start") { Task { await monitor.restartNow(runner.id) } }
                } else {
                    Button(service.domain == .user ? "Restart Now" : "Restart Now (Needs Password)") {
                        Task { await monitor.restartNow(runner.id) }
                    }
                    if service.domain == .user {
                        Button("Stop and Leave Stopped") { Task { await monitor.stop(runner.id) } }
                    }
                }
                Toggle("Keep Running", isOn: Binding(
                    get: { !settings.leftAlone.contains(runner.id) },
                    set: { monitor.setKeepRunning($0, for: runner.id) }
                ))
                .disabled(!settings.autoRestart || service.domain != .user)
                if service.domain == .user, !RunnerInstaller.keepsTemporaryFiles(inRunnerAt: runner.root) {
                    Button("Keep Its Temporary Files in Its Own Folder") {
                        Task { await monitor.keepTemporaryFiles(runner.id) }
                    }
                }
                if let log = service.stdoutLog {
                    Button("Open Service Log") { NSWorkspace.shared.open(URL(fileURLWithPath: log)) }
                }
            } else {
                Button("Install as Service") { Task { await monitor.installService(for: runner.root) } }
                if !RunnerInstaller.manages(runner.root) {
                    Button("Stop Watching This Folder") { monitor.removeFolder(runner.root) }
                }
            }
            if runner.guest == nil {
                Button("Open Runner Diagnostics") {
                    NSWorkspace.shared.open(URL(fileURLWithPath: runner.root + "/_diag"))
                }
                Button("Show Runner Folder in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: runner.root)])
                }
            }
            if runner.guest == nil, RunnerInstaller.manages(runner.root) {
                Divider()
                Button("Remove Runner…") { confirmRemoval() }
                    .disabled(RunnerInstaller.shared.isWorking)
            }
        } label: {
            Label("\(runner.name) · \(runner.health.title)", systemImage: symbol)
        }
    }

    /// Removing unregisters the runner on GitHub and moves its folder to the Trash, so ask first.
    private func confirmRemoval() {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Remove \(runner.name)?"
        alert.informativeText = runner.guest == nil
            ? "Runner Keeper stops its service, removes its registration from GitHub "
                + "and moves its folder to the Trash. A job it's running is cancelled."
            : "Runner Keeper removes its registration from GitHub and deletes its "
                + "\(runner.guest?.kind ?? "machine") with everything in it. A job it's running is cancelled."
        alert.addButton(withTitle: "Remove Runner")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let runner = runner
        Task { await RunnerInstaller.shared.remove(runner) }
    }

    private var symbol: String {
        switch runner.health {
        case .online: "checkmark.circle.fill"
        case .busy: "hammer.circle.fill"
        case .starting: "arrow.triangle.2.circlepath.circle"
        case .offline, .paused: "xmark.circle.fill"
        case .needsAttention: "exclamationmark.triangle.fill"
        case .leftStopped: "stop.circle"
        }
    }
}

private extension String {
    /// "OrbStack machine" → "OrbStack Machine", for menu titles.
    var capitalizedFirstWords: String {
        split(separator: " ").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }
}

@MainActor
func openLink(_ url: String) {
    if let url = URL(string: url) { NSWorkspace.shared.open(url) }
}
