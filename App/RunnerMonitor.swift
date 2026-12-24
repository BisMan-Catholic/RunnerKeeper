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
    /// The OrbStack machine, for a Linux runner Runner Keeper installed there.
    var orbMachine: String? = nil

    var name: String {
        registration?.name ?? orbMachine ?? service?.label ?? URL(fileURLWithPath: root).lastPathComponent
    }

    /// The id of an OrbStack machine's runner.
    static func orbID(_ machine: String) -> String { "orbstack:" + machine }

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
    /// Free space on the startup disk and on each drive that holds runners.
    private(set) var disks: [DiskSpace] = []
    /// Why GitHub's runner status couldn't be read, when a token is set.
    private(set) var githubError: String?
    private(set) var lastCheck: Date?
    private(set) var isChecking = false

    @ObservationIgnored private var watchdogs: [String: RunnerWatchdog] = [:]
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    @ObservationIgnored private var networkWasDown = false
    @ObservationIgnored private var wakeObserver: (any NSObjectProtocol)?
    /// The last registration read from each OrbStack machine, for when it's stopped.
    @ObservationIgnored private var orbRegistrations: [String: RunnerRegistration] = [:]

    private init() {}

    var hasProblem: Bool { runners.contains { $0.health.isProblem } }
    var storageProblems: [String] { disks.compactMap(\.problem) }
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
        disks = Self.diskSpaces(for: ["/"] + services.map(\.runnerRoot) + loneFolders)

        // OrbStack machines Runner Keeper installed runners in.
        let machines = AppSettings.shared.orbMachines
        var orbStackUp = true
        var machineStates: [String: OrbStack.MachineState] = [:]
        var probes: [String: OrbProbe] = [:]
        if !machines.isEmpty {
            orbStackUp = await OrbCtl.isOrbStackRunning()
            var list = ""
            if orbStackUp { list = await OrbCtl.machineList() }
            for machine in machines {
                let state = orbStackUp ? OrbStack.state(ofMachine: machine, inList: list) : .stopped
                machineStates[machine] = state
                if state == .running {
                    let output = await OrbCtl.script(OrbStack.probeScript, in: machine).output
                    let probe = OrbProbe.parse(output)
                    probes[machine] = probe
                    if let registration = probe.registration { orbRegistrations[machine] = registration }
                }
            }
        }

        var lookups = (services.map(\.runnerRoot) + loneFolders).compactMap { root in
            RunnerFiles.registration(in: root).map { (Self.normalized(root), $0) }
        }
        for machine in machines {
            if let registration = orbRegistrations[machine] { lookups.append((RunnerItem.orbID(machine), registration)) }
        }
        let github = await githubStatuses(for: lookups)
        let now = Date()

        var items: [RunnerItem] = []
        for service in services {
            items.append(await checkService(service, processes: processes, github: github, at: now))
        }
        for folder in loneFolders {
            items.append(checkFolder(folder, processes: processes, github: github))
        }
        for machine in machines {
            items.append(await checkOrbMachine(machine, orbStackUp: orbStackUp, state: machineStates[machine] ?? .missing,
                                               probe: probes[machine], github: github, at: now))
        }

        let previous = Dictionary(uniqueKeysWithValues: runners.map { ($0.id, $0) })
        for item in items { announceChange(from: previous[item.id], to: item) }
        runners = items
        watchdogs = watchdogs.filter { key, _ in items.contains { $0.id == key } }
    }

    private func checkService(_ service: RunnerService, processes: [String],
                              github: [String: GitHubRunnerStatus], at now: Date) async -> RunnerItem {
        let root = service.runnerRoot
        guard FileManager.default.fileExists(atPath: root) else {
            // Most often a runner on an external drive that isn't connected yet.
            return RunnerItem(id: service.label, root: root, service: service, registration: nil,
                              health: .needsAttention("Its folder isn't there. If it's on an external drive, connect the drive."),
                              lastRestart: watchdogs[service.label]?.lastRestart)
        }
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
    /// A Linux runner in an OrbStack machine. Starts OrbStack or the machine when they're
    /// stopped, and starts or restarts the runner's systemd unit inside it.
    private func checkOrbMachine(_ machine: String, orbStackUp: Bool, state: OrbStack.MachineState,
                                 probe: OrbProbe?, github: [String: GitHubRunnerStatus], at now: Date) async -> RunnerItem {
        let id = RunnerItem.orbID(machine)
        let registration = probe?.registration ?? orbRegistrations[machine]
        var item = RunnerItem(id: id, root: id, service: nil, registration: registration, health: .starting("Checking"),
                              lastRestart: watchdogs[id]?.lastRestart,
                              lastError: runners.first(where: { $0.id == id })?.lastError, orbMachine: machine)

        if orbStackUp, state == .missing {
            item.health = .needsAttention("Its OrbStack machine is gone. Remove it here and install it again.")
            return item
        }
        if let probe, !probe.folderExists || probe.unit == nil {
            item.health = .needsAttention("There's no runner service in this machine. Remove it here and install it again.")
            return item
        }

        let observation: RunnerObservation
        if let probe {
            observation = RunnerObservation(
                registration: probe.registration, hasCredentials: probe.hasCredentials, service: probe.service,
                listenerRunning: probe.listenerRunning, workerRunning: probe.workerRunning, log: probe.log,
                github: github[id])
        } else {
            // OrbStack or the machine is stopped: nothing inside can be read.
            observation = RunnerObservation(
                registration: registration ?? RunnerRegistration(name: machine, poolName: nil, gitHubURL: ""),
                hasCredentials: true, service: .stopped(lastExitCode: nil),
                listenerRunning: false, workerRunning: false)
        }

        let leftAlone = AppSettings.shared.leftAlone.contains(id)
        var watchdog = watchdogs[id] ?? RunnerWatchdog()
        var decision = watchdog.evaluate(observation, at: now,
                                         autoRestart: AppSettings.shared.autoRestart && !leftAlone)
        if leftAlone, case .offline = decision.health { decision = WatchdogDecision(health: .leftStopped) }
        if !orbStackUp, case .offline = decision.health {
            decision.health = .offline("OrbStack isn't running")
        } else if state == .stopped, case .offline = decision.health {
            decision.health = .offline("Its OrbStack machine is stopped")
        }
        item.health = decision.health

        if let action = decision.action {
            let result = await performOrb(action, machine: machine, orbStackUp: orbStackUp, state: state)
            watchdog.recordRestart(at: now)
            item.lastRestart = now
            if result.succeeded {
                item.lastError = nil
                item.health = .starting("Started, connecting")
                Notifier.shared.post(about: id, title: "Restarted \(item.name)", body: decision.health.detail)
            } else {
                item.lastError = result.trimmedOutput.isEmpty ? "orbctl failed (\(result.status))" : result.trimmedOutput
                Notifier.shared.post(about: id, title: "Couldn't restart \(item.name)", body: item.lastError, urgent: true)
            }
        }
        watchdogs[id] = watchdog
        return item
    }

    /// Starts OrbStack, then the machine, then the runner's unit, whichever is down first.
    private func performOrb(_ action: RestartAction, machine: String, orbStackUp: Bool,
                            state: OrbStack.MachineState) async -> ShellResult {
        if !orbStackUp { return await OrbCtl.startOrbStack() }
        if state == .stopped { return await OrbCtl.run(["start", machine]) }
        return await OrbCtl.script(OrbStack.serviceScript, in: machine,
                                   arguments: [action == .restart ? "restart" : "start"])
    }

    /// GitHub's status for each runner, keyed as given. One request per organization or
    /// repository. Empty without a token.
    private func githubStatuses(for lookups: [(String, RunnerRegistration)]) async -> [String: GitHubRunnerStatus] {
        guard let token = TokenStore.read() else {
            githubError = nil
            return [:]
        }
        let client = GitHubClient(token: token)
        var lists: [String: GitHubRunnerList] = [:]
        var statuses: [String: GitHubRunnerStatus] = [:]
        var failureMessage: String?

        for (runnerKey, registration) in lookups {
            guard let scope = registration.scope, let base = registration.apiBaseURL else { continue }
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
                statuses[runnerKey] = list.status(ofRunnerNamed: registration.name)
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
        guard let item = runners.first(where: { $0.id == id }) else { return }
        if let machine = item.orbMachine {
            AppSettings.shared.leftAlone.remove(id)
            let result: ShellResult
            let orbStackUp = await OrbCtl.isOrbStackRunning()
            var machineList = ""
            if orbStackUp { machineList = await OrbCtl.machineList() }
            if !orbStackUp {
                result = await OrbCtl.startOrbStack()
            } else if OrbStack.state(ofMachine: machine, inList: machineList) != .running {
                result = await OrbCtl.run(["start", machine])
            } else {
                result = await OrbCtl.script(OrbStack.serviceScript, in: machine, arguments: ["restart"])
            }
            watchdogs[id, default: RunnerWatchdog()].recordRestart(at: Date())
            setError(result.succeeded ? nil : result.trimmedOutput, for: id)
            await check()
            return
        }
        guard let service = item.service else { return }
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
        if let machine = runners.first(where: { $0.id == id })?.orbMachine {
            AppSettings.shared.leftAlone.insert(id)
            let result = await OrbCtl.run(["stop", machine])
            setError(result.succeeded ? nil : result.trimmedOutput, for: id)
            await check()
            return
        }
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

    /// Sends a runner's temporary files to a folder inside it, then restarts it so that
    /// takes effect, unless it's running a job.
    func keepTemporaryFiles(_ id: String) async {
        guard let item = runners.first(where: { $0.id == id }), item.service != nil else { return }
        guard RunnerInstaller.keepTemporaryFiles(inRunnerAt: item.root) else {
            setError("Couldn't write the runner's .env file.", for: id)
            return
        }
        if item.health == .busy {
            setError("Its temporary files move after its next restart.", for: id)
        } else {
            await restartNow(id)
        }
    }

    /// Free space on each distinct drive among these paths.
    private static func diskSpaces(for paths: [String]) -> [DiskSpace] {
        var seen = Set<String>()
        var disks: [DiskSpace] = []
        let keys: Set<URLResourceKey> = [.volumeURLKey, .volumeNameKey, .volumeIsRootFileSystemKey,
                                         .volumeAvailableCapacityForImportantUsageKey]
        for path in paths {
            guard let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: keys),
                  let volume = values.volume?.path, !seen.contains(volume),
                  let free = values.volumeAvailableCapacityForImportantUsage
            else { continue }
            seen.insert(volume)
            disks.append(DiskSpace(volumeName: values.volumeName ?? volume,
                                   isStartupDisk: values.volumeIsRootFileSystem ?? (volume == "/"),
                                   freeBytes: free))
        }
        return disks
    }

    private func setError(_ message: String?, for id: String) {
        guard let index = runners.firstIndex(where: { $0.id == id }) else { return }
        runners[index].lastError = message
    }

    private static func normalized(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }
}
