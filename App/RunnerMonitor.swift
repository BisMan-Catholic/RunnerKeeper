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
    /// The OrbStack machine or macOS VM, for a runner Runner Keeper installed in one.
    var guest: Guest? = nil
    /// The job it's running, when it's running one and its log named it.
    var job: RunningJob? = nil

    var name: String {
        registration?.name ?? guest?.machine ?? service?.label ?? URL(fileURLWithPath: root).lastPathComponent
    }

    /// Where it's registered, such as `MyOrg`.
    var scopeName: String? { registration?.scope?.displayName }
}

/// Where a runner Runner Keeper installed outside the Mac itself runs.
enum Guest: Hashable, Sendable {
    /// A Linux machine in OrbStack.
    case orbStack(String)
    /// A macOS VM made with Tart.
    case tartVM(TartRunnerVM)

    var machine: String {
        switch self {
        case .orbStack(let machine): machine
        case .tartVM(let vm): vm.name
        }
    }

    /// The runner's id in the menu.
    var id: String {
        switch self {
        case .orbStack(let machine): "orbstack:" + machine
        case .tartVM(let vm): "tart:" + vm.name
        }
    }

    /// What to call it in the menu, such as "OrbStack machine".
    var kind: String {
        switch self {
        case .orbStack: "OrbStack machine"
        case .tartVM: "VM"
        }
    }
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
    /// The last registration read from each guest, by runner id, for when it's stopped.
    @ObservationIgnored private var guestRegistrations: [String: RunnerRegistration] = [:]
    /// When each running guest stopped answering, by runner id.
    @ObservationIgnored private var unreachableSince: [String: Date] = [:]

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
        // Folders added by hand, and runners Runner Keeper installed whose service is missing
        // (for example when svc.sh install failed), so they don't go unnoticed.
        let watched = AppSettings.shared.extraFolders
            + AppSettings.shared.installedRoots.filter { !AppSettings.shared.extraFolders.contains($0) }
        let loneFolders = watched.filter { !coveredRoots.contains(Self.normalized($0)) }
        let processes = ProcessScanner.executablePaths()

        // Guests (OrbStack machines and macOS VMs) Runner Keeper installed runners in.
        var guestChecks: [GuestCheck] = []
        let machines = AppSettings.shared.orbMachines
        if !machines.isEmpty {
            let orbStackUp = await OrbCtl.isOrbStackRunning()
            var list = ""
            if orbStackUp { list = await OrbCtl.machineList() }
            for machine in machines {
                var check = GuestCheck(guest: .orbStack(machine),
                                       state: orbStackUp ? OrbStack.state(ofMachine: machine, inList: list) : .stopped,
                                       hostDown: orbStackUp ? nil : "OrbStack isn't running")
                if check.state == .running {
                    let result = await OrbCtl.script(OrbStack.probeScript, in: machine)
                    check.probe = result.output.contains("folder=") ? GuestProbe.parse(result.output) : nil
                }
                guestChecks.append(check)
            }
        }
        let vms = AppSettings.shared.tartVMs
        var vmLists: [String: [Tart.VM]] = [:]
        for home in Set(vms.map(\.home)) where FileManager.default.fileExists(atPath: home) {
            vmLists[home] = await TartCLI.list(home: home)
        }
        for vm in vms {
            var check: GuestCheck
            if !FileManager.default.fileExists(atPath: vm.home) {
                check = GuestCheck(guest: .tartVM(vm), state: .stopped,
                                   hostDown: "Its VM's drive isn't connected")
            } else if let list = vmLists[vm.home] {
                check = GuestCheck(guest: .tartVM(vm), state: Tart.state(ofVM: vm.name, in: list))
            } else {
                check = GuestCheck(guest: .tartVM(vm), state: .stopped,
                                   hostDown: TartCLI.isInstalled ? "Tart didn't answer" : "Tart isn't installed")
            }
            if check.state == .running {
                let result = await TartCLI.script(Tart.probeScript, in: vm)
                check.probe = result.output.contains("folder=") ? GuestProbe.parse(result.output) : nil
            }
            guestChecks.append(check)
        }
        for check in guestChecks {
            if let registration = check.probe?.registration { guestRegistrations[check.guest.id] = registration }
        }
        disks = Self.diskSpaces(for: ["/"] + services.map(\.runnerRoot) + loneFolders
                                + Set(vms.map(\.home)).sorted())

        var lookups = (services.map(\.runnerRoot) + loneFolders).compactMap { root in
            RunnerFiles.registration(in: root).map { (Self.normalized(root), $0) }
        }
        for check in guestChecks {
            if let registration = guestRegistrations[check.guest.id] { lookups.append((check.guest.id, registration)) }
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
        for check in guestChecks {
            items.append(await checkGuest(check, github: github, at: now))
        }

        let previous = Dictionary(uniqueKeysWithValues: runners.map { ($0.id, $0) })
        for item in items { announceChange(from: previous[item.id], to: item) }
        runners = items
        watchdogs = watchdogs.filter { key, _ in items.contains { $0.id == key } }
        WidgetStatus.publish(items, checked: now)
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
                              lastError: runners.first(where: { $0.id == service.label })?.lastError,
                              job: decision.health == .busy ? log.currentJob : nil)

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
        if !FileManager.default.fileExists(atPath: folder) {
            health = .needsAttention("Its folder isn't there. If it's on an external drive, connect the drive.")
        } else if registration == nil {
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

    /// What `check()` found about one guest before judging it.
    struct GuestCheck {
        let guest: Guest
        var state: GuestState
        /// Why OrbStack or a VM's Tart folder can't be reached, when it can't.
        var hostDown: String? = nil
        /// What the probe script found, or nil when the guest isn't running or didn't answer.
        var probe: GuestProbe? = nil
    }

    /// A runner in an OrbStack machine or a macOS VM. Starts OrbStack, the machine or the VM
    /// when they're stopped, and starts or restarts the runner's service inside.
    private func checkGuest(_ check: GuestCheck, github: [String: GitHubRunnerStatus], at now: Date) async -> RunnerItem {
        let guest = check.guest
        let id = guest.id
        let probe = check.probe
        let registration = probe?.registration ?? guestRegistrations[id]
        var item = RunnerItem(id: id, root: id, service: nil, registration: registration, health: .starting("Checking"),
                              lastRestart: watchdogs[id]?.lastRestart,
                              lastError: runners.first(where: { $0.id == id })?.lastError, guest: guest)

        if check.hostDown == nil, check.state == .missing {
            item.health = .needsAttention("Its \(guest.kind) is gone. Remove it here and install it again.")
            return item
        }
        if let probe, !probe.folderExists || probe.unit == nil {
            item.health = .needsAttention("There's no runner service in its \(guest.kind). Remove it here and install it again.")
            return item
        }
        let leftAlone = AppSettings.shared.leftAlone.contains(id)
        if check.state == .running, probe == nil {
            // Running, but nothing inside answered: still starting up, or stuck.
            let since = unreachableSince[id] ?? now
            unreachableSince[id] = since
            if leftAlone || now.timeIntervalSince(since) < 300 {
                item.health = .starting("Waiting for its \(guest.kind) to answer")
            } else {
                item.health = .needsAttention("Its \(guest.kind) is running, but Runner Keeper can't reach inside it. Try Restart Now.")
            }
            return item
        }
        unreachableSince[id] = nil

        let observation: RunnerObservation
        if let probe {
            observation = RunnerObservation(
                registration: probe.registration, hasCredentials: probe.hasCredentials, service: probe.service,
                listenerRunning: probe.listenerRunning, workerRunning: probe.workerRunning, log: probe.log,
                github: github[id])
        } else {
            // OrbStack, the machine or the VM is stopped: nothing inside can be read.
            observation = RunnerObservation(
                registration: registration ?? RunnerRegistration(name: guest.machine, poolName: nil, gitHubURL: ""),
                hasCredentials: true, service: .stopped(lastExitCode: nil),
                listenerRunning: false, workerRunning: false)
        }

        // A VM whose drive isn't connected can't be started, so don't try.
        var canStart = true
        if case .tartVM = guest, check.hostDown != nil { canStart = false }
        var watchdog = watchdogs[id] ?? RunnerWatchdog()
        var decision = watchdog.evaluate(observation, at: now,
                                         autoRestart: AppSettings.shared.autoRestart && !leftAlone && canStart)
        if leftAlone, case .offline = decision.health { decision = WatchdogDecision(health: .leftStopped) }
        if let hostDown = check.hostDown, case .offline = decision.health {
            decision.health = .offline(hostDown)
        } else if check.state == .stopped, case .offline = decision.health {
            decision.health = .offline("Its \(guest.kind) is stopped")
        }
        item.health = decision.health
        if decision.health == .busy { item.job = probe?.log.currentJob }

        if let action = decision.action {
            let result = await performGuest(action, on: check)
            watchdog.recordRestart(at: now)
            item.lastRestart = now
            if result.succeeded {
                item.lastError = nil
                item.health = .starting("Started, connecting")
                Notifier.shared.post(about: id, title: "Restarted \(item.name)", body: decision.health.detail)
            } else {
                item.lastError = result.trimmedOutput.isEmpty ? "Couldn't start it (\(result.status))" : result.trimmedOutput
                Notifier.shared.post(about: id, title: "Couldn't restart \(item.name)", body: item.lastError, urgent: true)
            }
        }
        watchdogs[id] = watchdog
        return item
    }

    /// Starts whatever is down first: OrbStack, the machine or VM, then the runner's service.
    private func performGuest(_ action: RestartAction, on check: GuestCheck) async -> ShellResult {
        let argument = action == .restart ? "restart" : "start"
        switch check.guest {
        case .orbStack(let machine):
            if check.hostDown != nil { return await OrbCtl.startOrbStack() }
            if check.state == .stopped { return await OrbCtl.run(["start", machine]) }
            return await OrbCtl.script(OrbStack.serviceScript, in: machine, arguments: [argument])
        case .tartVM(let vm):
            if let hostDown = check.hostDown { return ShellResult(status: -1, output: hostDown) }
            if check.state == .stopped { return await TartCLI.startAgent(for: vm) }
            return await TartCLI.script(Tart.serviceScript, in: vm, arguments: [argument])
        }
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
        if let guest = item.guest {
            AppSettings.shared.leftAlone.remove(id)
            let result: ShellResult
            switch guest {
            case .orbStack(let machine):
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
            case .tartVM(let vm):
                if !FileManager.default.fileExists(atPath: vm.home) {
                    result = ShellResult(status: -1, output: "Its VM's drive isn't connected.")
                } else if await TartCLI.canReach(vm) {
                    result = await TartCLI.script(Tart.serviceScript, in: vm, arguments: ["restart"])
                } else {
                    // Stopped, or running but not answering: start the VM again.
                    result = await TartCLI.startAgent(for: vm, restart: true)
                }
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
        if let guest = runners.first(where: { $0.id == id })?.guest {
            AppSettings.shared.leftAlone.insert(id)
            let result: ShellResult
            switch guest {
            case .orbStack(let machine): result = await OrbCtl.run(["stop", machine])
            case .tartVM(let vm): result = await TartCLI.stopAgent(for: vm)
            }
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
        // svc.sh names the service after the runner, so a second runner with the same name
        // and place can't be installed beside the first.
        if let registration = RunnerFiles.registration(in: folder), let scope = registration.scope {
            let label = scope.serviceLabel(forRunner: registration.name)
            let plist = FileManager.default.homeDirectoryForCurrentUser.path + "/Library/LaunchAgents/" + label + ".plist"
            if FileManager.default.fileExists(atPath: plist) {
                setError("Another runner on this Mac already has the name \(registration.name). "
                         + "Use Install Runner… with that name and choose Replace It.", for: folder)
                return
            }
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
