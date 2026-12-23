import AppKit
import Network
import Observation
import RunnerKeeperCore

/// One runner as the menu shows it.
struct RunnerItem: Identifiable, Equatable {
    /// The service's label, or the folder's path for a runner with no service.
    let id: String
    let root: String
    let service: RunnerService?
    let registration: RunnerRegistration?
    var health: RunnerHealth
    var lastRestart: Date?
    var lastError: String?

    var name: String {
        registration?.name ?? service?.label ?? URL(fileURLWithPath: root).lastPathComponent
    }

    /// Where it's registered, such as `MyOrg`.
    var scopeName: String? { registration?.scope?.displayName }
}

/// Finds the runners on this Mac, checks them on a timer and after wake or a network
/// change, and restarts the ones that stopped.
@MainActor
@Observable
final class RunnerMonitor {
    static let shared = RunnerMonitor()

    private(set) var runners: [RunnerItem] = []
    private(set) var macSetup = MacSetup()
    /// Why GitHub's runner status couldn't be read, when a token is set.
    private(set) var githubError: String?
    private(set) var lastCheck: Date?
    private(set) var isChecking = false

    @ObservationIgnored private var watchdogs: [String: RunnerWatchdog] = [:]
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    @ObservationIgnored private var networkWasDown = false
    @ObservationIgnored private var wakeObserver: (any NSObjectProtocol)?

    private init() {}

    var hasProblem: Bool { runners.contains { $0.health.isProblem } }
    var isSettling: Bool {
        runners.contains { runner in
            guard case .starting = runner.health else { return false }
            return true
        }
    }

    func start() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in RunnerMonitor.shared.handleWake() }
        }

        pathMonitor.pathUpdateHandler = { path in
            let up = path.status == .satisfied
            Task { @MainActor in RunnerMonitor.shared.handleNetwork(up: up) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "RunnerKeeper.network"))

        restartLoop()
    }

    /// Starts the timer again, for example after the interval changes.
    func restartLoop() {
        loop?.cancel()
        loop = Task {
            while !Task.isCancelled {
                await self.check()
                let seconds = AppSettings.shared.checkInterval
                try? await Task.sleep(for: .seconds(seconds))
            }
        }
    }

    private func handleWake() {
        let now = Date()
        for key in watchdogs.keys { watchdogs[key]?.noteWake(at: now) }
        // Look again soon after waking, once the network is likely back.
        Task {
            try? await Task.sleep(for: .seconds(20))
            await check()
        }
    }

    private func handleNetwork(up: Bool) {
        defer { networkWasDown = !up }
        guard up, networkWasDown else { return }
        let now = Date()
        for key in watchdogs.keys { watchdogs[key]?.noteWake(at: now) }
        Task {
            try? await Task.sleep(for: .seconds(10))
            await check()
        }
    }

    // MARK: - Checking

    func check() async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false; lastCheck = Date() }

        macSetup = await MacSetupReader.read()

        let services = RunnerFiles.installedServices()
        let coveredRoots = Set(services.map { Self.normalized($0.runnerRoot) })
        let loneFolders = AppSettings.shared.extraFolders.filter { !coveredRoots.contains(Self.normalized($0)) }
        let processes = ProcessScanner.executablePaths()
        let github = await githubStatuses(for: services.map(\.runnerRoot) + loneFolders)
        let now = Date()

        var items: [RunnerItem] = []
        for service in services {
            items.append(await checkService(service, processes: processes, github: github, at: now))
        }
        for folder in loneFolders {
            items.append(checkFolder(folder, processes: processes, github: github))
        }

        let previous = Dictionary(uniqueKeysWithValues: runners.map { ($0.id, $0) })
        for item in items { announceChange(from: previous[item.id], to: item) }
        runners = items
        watchdogs = watchdogs.filter { key, _ in items.contains { $0.id == key } }
    }

    private func checkService(_ service: RunnerService, processes: [String],
                              github: [String: GitHubRunnerStatus], at now: Date) async -> RunnerItem {
        let root = service.runnerRoot
        let registration = RunnerFiles.registration(in: root)
        let state = await Launchd.state(of: service)

        var log = ServiceLogSummary()
        if let path = service.stdoutLog, let text = RunnerFiles.tail(of: path) {
            // A log older than the runner's configuration is from before it was configured again.
            let logDate = RunnerFiles.modificationDate(of: path) ?? .distantPast
            let configDate = RunnerFiles.modificationDate(of: root + "/.runner") ?? .distantPast
            if logDate >= configDate { log = ServiceLogSummary.parse(text) }
        }

        let observation = RunnerObservation(
            registration: registration,
            hasCredentials: RunnerFiles.hasCredentials(in: root),
            service: state,
            listenerRunning: ProcessScanner.contains("Runner.Listener", under: root, in: processes),
            workerRunning: ProcessScanner.contains("Runner.Worker", under: root, in: processes),
            log: log,
            github: github[Self.normalized(root)],
            canControlService: service.domain == .user
        )

        let leftAlone = AppSettings.shared.leftAlone.contains(service.label)
        let keepRunning = AppSettings.shared.autoRestart && !leftAlone
        var watchdog = watchdogs[service.label] ?? RunnerWatchdog()
        var decision = watchdog.evaluate(observation, at: now, autoRestart: keepRunning)
        if leftAlone, case .offline = decision.health {
            // Stopped on purpose from the menu: not a problem.
            decision = WatchdogDecision(health: .leftStopped)
        }

        var item = RunnerItem(id: service.label, root: root, service: service, registration: registration,
                              health: decision.health, lastRestart: watchdog.lastRestart,
                              lastError: runners.first(where: { $0.id == service.label })?.lastError)

        if let action = decision.action {
            let result = await Launchd.perform(action, on: service)
            watchdog.recordRestart(at: now)
            item.lastRestart = now
            if result.succeeded {
                item.lastError = nil
                item.health = .starting(action == .restart ? "Restarted, reconnecting" : "Started, connecting")
                Notifier.shared.post(about: service.label, title: "Restarted \(item.name)",
                                     body: decision.health.detail)
            } else {
                item.lastError = result.trimmedOutput.isEmpty ? "launchctl failed (\(result.status))" : result.trimmedOutput
                Notifier.shared.post(about: service.label, title: "Couldn't restart \(item.name)",
                                     body: item.lastError, urgent: true)
            }
        }
        watchdogs[service.label] = watchdog
        return item
    }

    /// A folder added by hand that has no service. Runner Keeper can't restart what it
    /// didn't start, so it only says how the runner is doing and offers to install the service.
    private func checkFolder(_ folder: String, processes: [String], github: [String: GitHubRunnerStatus]) -> RunnerItem {
        let registration = RunnerFiles.registration(in: folder)
        let health: RunnerHealth
        if registration == nil {
            health = .needsAttention("This folder isn't configured as a runner. Run config.sh in it.")
        } else if ProcessScanner.contains("Runner.Listener", under: folder, in: processes) {
            health = github[Self.normalized(folder)] == .offline
                ? .offline("Running by hand and offline on GitHub. Install it as a service so it can be restarted.")
                : .online
        } else {
            health = .needsAttention("Not installed as a service. Install it from this menu so it starts at login and can be restarted.")
        }
        return RunnerItem(id: folder, root: folder, service: nil, registration: registration, health: health)
    }

    /// GitHub's status for each runner folder, keyed by folder. One request per
    /// organization or repository. Empty without a token.
    private func githubStatuses(for roots: [String]) async -> [String: GitHubRunnerStatus] {
        guard let token = TokenStore.read() else {
            githubError = nil
            return [:]
        }
        let client = GitHubClient(token: token)
        var lists: [String: GitHubRunnerList] = [:]
        var statuses: [String: GitHubRunnerStatus] = [:]
        var failureMessage: String?

        for root in roots {
            guard let registration = RunnerFiles.registration(in: root),
                  let scope = registration.scope, let base = registration.apiBaseURL
            else { continue }
            let key = base.absoluteString + scope.runnersPath
            if lists[key] == nil {
                do {
                    lists[key] = try await client.runners(in: scope, apiBase: base)
                } catch let failure as GitHubFailure {
                    failureMessage = "\(scope.displayName): \(failure.message)"
                    continue
                } catch {
                    // Offline or GitHub unreachable: judge by the Mac alone this time.
                    continue
                }
            }
            if let list = lists[key] {
                statuses[Self.normalized(root)] = list.status(ofRunnerNamed: registration.name)
            }
        }
        githubError = failureMessage
        return statuses
    }

    private func announceChange(from old: RunnerItem?, to new: RunnerItem) {
        guard let old, old.health != new.health else { return }
        switch new.health {
        case .needsAttention(let detail), .paused(let detail):
            if old.health.title != new.health.title {
                Notifier.shared.post(about: new.id, title: "\(new.name) needs attention", body: detail, urgent: true)
            }
        case .offline(let detail) where old.health.isUp:
            Notifier.shared.post(about: new.id, title: "\(new.name) went offline", body: detail)
        case .online where old.health.isProblem:
            Notifier.shared.post(about: new.id, title: "\(new.name) is back online")
        default:
            break
        }
    }

    // MARK: - Actions from the menu

    /// Restarts a runner now, whatever the watchdog thinks.
    func restartNow(_ id: String) async {
        guard let item = runners.first(where: { $0.id == id }), let service = item.service else { return }
        let state = await Launchd.state(of: service)
        let action: RestartAction = switch state {
        case .notLoaded: .load
        case .stopped: .start
        case .running: .restart
        }
        let result: ShellResult
        if service.domain == .user {
            result = await Launchd.perform(action, on: service)
        } else {
            result = Launchd.performAsAdministrator(action, on: service)
        }
        watchdogs[id, default: RunnerWatchdog()].recordRestart(at: Date())
        AppSettings.shared.leftAlone.remove(id)
        setError(result.succeeded ? nil : result.trimmedOutput, for: id)
        await check()
    }

    /// Stops a runner and leaves it stopped until the person starts it again.
    func stop(_ id: String) async {
        guard let item = runners.first(where: { $0.id == id }), let service = item.service,
              service.domain == .user
        else { return }
        AppSettings.shared.leftAlone.insert(id)
        let result = await Shell.run("/bin/launchctl", ["bootout", Launchd.serviceTarget(service)])
        setError(result.succeeded ? nil : result.trimmedOutput, for: id)
        await check()
    }

    func setKeepRunning(_ keep: Bool, for id: String) {
        if keep {
            AppSettings.shared.leftAlone.remove(id)
        } else {
            AppSettings.shared.leftAlone.insert(id)
        }
        Task { await check() }
    }

    /// Runs the runner's own `svc.sh install` and `svc.sh start` in its folder.
    func installService(for folder: String) async {
        let script = folder + "/svc.sh"
        guard FileManager.default.isExecutableFile(atPath: script) else {
            setError("There's no svc.sh in this folder.", for: folder)
            return
        }
        let install = await Shell.run(script, ["install"], in: folder)
        guard install.succeeded else {
            setError(install.trimmedOutput, for: folder)
            return
        }
        let start = await Shell.run(script, ["start"], in: folder)
        setError(start.succeeded ? nil : start.trimmedOutput, for: folder)
        await check()
    }

    /// Asks for a runner folder to watch, for a runner that isn't installed as a service.
    func addFolder() {
        NSApp.activate()
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose a runner folder (the one with config.sh and run.sh)."
        panel.prompt = "Watch"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let path = url.path
        if !AppSettings.shared.extraFolders.contains(path) {
            AppSettings.shared.extraFolders.append(path)
        }
        Task { await check() }
    }

    func removeFolder(_ folder: String) {
        AppSettings.shared.extraFolders.removeAll { $0 == folder }
        runners.removeAll { $0.id == folder }
    }

    private func setError(_ message: String?, for id: String) {
        guard let index = runners.firstIndex(where: { $0.id == id }) else { return }
        runners[index].lastError = message
    }

    private static func normalized(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }
}
