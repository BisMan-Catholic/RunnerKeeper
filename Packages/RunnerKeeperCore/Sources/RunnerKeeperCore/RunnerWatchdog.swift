import Foundation

/// Everything Runner Keeper saw about one runner in one check.
public struct RunnerObservation: Sendable, Equatable {
    /// The runner folder's `.runner` file, or nil when the folder isn't configured.
    public var registration: RunnerRegistration?
    /// Whether `.credentials` exists. `config.sh remove` deletes it.
    public var hasCredentials: Bool
    public var service: ServiceState
    /// Whether the runner's `Runner.Listener` process is running.
    public var listenerRunning: Bool
    /// Whether a `Runner.Worker` process is running, meaning a job is in progress.
    public var workerRunning: Bool
    public var log: ServiceLogSummary
    /// What GitHub says, or nil when there's no token or GitHub couldn't be reached.
    public var github: GitHubRunnerStatus?
    /// False for a LaunchDaemon, which only an administrator can restart.
    public var canControlService: Bool

    public init(registration: RunnerRegistration?, hasCredentials: Bool, service: ServiceState,
                listenerRunning: Bool, workerRunning: Bool, log: ServiceLogSummary = ServiceLogSummary(),
                github: GitHubRunnerStatus? = nil, canControlService: Bool = true) {
        self.registration = registration
        self.hasCredentials = hasCredentials
        self.service = service
        self.listenerRunning = listenerRunning
        self.workerRunning = workerRunning
        self.log = log
        self.github = github
        self.canControlService = canControlService
    }
}

/// How a runner is doing.
public enum RunnerHealth: Sendable, Equatable {
    case online
    case busy
    /// Coming up, reconnecting, or updating: not judged yet.
    case starting(String)
    /// Down, and Runner Keeper is bringing it back (or would, with automatic restarts on).
    case offline(String)
    /// Down in a way only the person can fix, such as a deleted registration.
    case needsAttention(String)
    /// Restarted too often recently, so Runner Keeper is waiting before trying again.
    case paused(String)
    /// Not running because the person stopped it, or chose not to keep it running.
    case leftStopped

    public var title: String {
        switch self {
        case .online: "Online"
        case .busy: "Running a job"
        case .starting: "Starting"
        case .offline: "Offline"
        case .needsAttention: "Needs attention"
        case .paused: "Paused"
        case .leftStopped: "Stopped"
        }
    }

    public var detail: String? {
        switch self {
        case .online, .busy: nil
        case .leftStopped: "Runner Keeper won't restart it until you start it again."
        case .starting(let s), .offline(let s), .needsAttention(let s), .paused(let s): s
        }
    }

    public var isUp: Bool { self == .online || self == .busy }

    /// Offline, needing attention or paused: worth a red icon and a notification.
    public var isProblem: Bool {
        switch self {
        case .offline, .needsAttention, .paused: true
        case .online, .busy, .starting, .leftStopped: false
        }
    }
}

/// What to do with the runner's launchd job.
public enum RestartAction: Sendable, Equatable {
    /// Load the plist (`launchctl bootstrap`).
    case load
    /// Start the loaded job (`launchctl kickstart`).
    case start
    /// Kill and start the job (`launchctl kickstart -k`).
    case restart
}

public struct WatchdogDecision: Sendable, Equatable {
    public var health: RunnerHealth
    /// What to do now, or nil to leave it alone.
    public var action: RestartAction?

    public init(health: RunnerHealth, action: RestartAction? = nil) {
        self.health = health
        self.action = action
    }
}

public struct WatchdogSettings: Sendable, Equatable {
    /// How long the service may run without a listener (it restarts the listener 5
    /// seconds after most exits, and an update takes a minute or two) before restarting it.
    public var listenerGrace: TimeInterval = 180
    /// How long GitHub may show a running runner as offline before restarting it.
    public var githubOfflineGrace: TimeInterval = 180
    /// How long after the Mac wakes, or after a restart, to wait before judging
    /// GitHub's status, while the network and the runner's session come back.
    public var settleTime: TimeInterval = 120
    /// The wait before each restart, by how many restarts happened in the last hour.
    public var backoff: [TimeInterval] = [0, 30, 60, 120, 300, 600]
    /// After this many restarts in an hour, pause instead of trying again.
    public var maxRestartsPerHour = 6
    public var pauseLength: TimeInterval = 1800
    /// Forget earlier restarts once the runner has been up this long.
    public var resetAfterHealthy: TimeInterval = 600

    public init() {}
}

/// Decides, one check at a time, whether a runner is healthy and whether to restart it.
/// Holds what it needs to remember between checks: when a problem started, and recent
/// restarts for backing off.
public struct RunnerWatchdog: Sendable, Equatable {
    public var settings: WatchdogSettings
    public private(set) var restarts: [Date] = []
    private var listenerMissingSince: Date?
    private var githubOfflineSince: Date?
    private var healthySince: Date?
    private var settleUntil: Date?

    public init(settings: WatchdogSettings = WatchdogSettings()) {
        self.settings = settings
    }

    public var lastRestart: Date? { restarts.last }

    /// The Mac just woke or its network came back: give the runner time to reconnect.
    public mutating func noteWake(at now: Date) {
        settleUntil = now.addingTimeInterval(settings.settleTime)
        githubOfflineSince = nil
        listenerMissingSince = nil
    }

    /// Call after performing a decision's action (or a restart the person asked for).
    public mutating func recordRestart(at now: Date) {
        restarts.append(now)
        listenerMissingSince = nil
        githubOfflineSince = nil
        healthySince = nil
        settleUntil = now.addingTimeInterval(settings.settleTime)
    }

    public mutating func evaluate(_ o: RunnerObservation, at now: Date, autoRestart: Bool) -> WatchdogDecision {
        let (health, wanted) = judge(o, at: now)

        if health.isUp {
            if healthySince == nil { healthySince = now }
            if let since = healthySince, now.timeIntervalSince(since) >= settings.resetAfterHealthy {
                restarts.removeAll()
            }
        } else {
            healthySince = nil
        }

        guard let wanted, case .offline(let reason) = health else {
            return WatchdogDecision(health: health)
        }
        guard o.canControlService else {
            return WatchdogDecision(health: .needsAttention(
                "\(reason). It's a system service, so restarting it needs an administrator."))
        }
        guard autoRestart else {
            return WatchdogDecision(health: .offline("\(reason). Automatic restarts are off."))
        }

        let recent = restarts.filter { now.timeIntervalSince($0) < 3600 }
        if recent.count >= settings.maxRestartsPerHour, let last = restarts.last,
           now.timeIntervalSince(last) < settings.pauseLength {
            let resume = last.addingTimeInterval(settings.pauseLength)
            return WatchdogDecision(health: .paused(
                "\(reason). Restarted \(recent.count) times in the last hour, so waiting until \(Self.timeText(resume))."))
        }
        let delay = settings.backoff[min(recent.count, settings.backoff.count - 1)]
        if let last = restarts.last, now.timeIntervalSince(last) < delay {
            return WatchdogDecision(health: .offline("\(reason). Restarting at \(Self.timeText(last.addingTimeInterval(delay)))."))
        }
        return WatchdogDecision(health: health, action: wanted)
    }

    private mutating func judge(_ o: RunnerObservation, at now: Date) -> (RunnerHealth, RestartAction?) {
        guard let registration = o.registration else {
            return (.needsAttention("This folder isn't configured as a runner. Run config.sh in it."), nil)
        }
        guard o.hasCredentials else {
            return (.needsAttention("Its registration was removed. Run config.sh again with a new token."), nil)
        }
        if o.github == .notRegistered, !registration.isEphemeral {
            return (.needsAttention("GitHub no longer lists this runner. Run config.sh again with a new token."), nil)
        }
        if o.log.registrationDeleted, !o.listenerRunning {
            return (.needsAttention("GitHub deleted this runner's registration. Run config.sh again with a new token."), nil)
        }

        switch o.service {
        case .notLoaded:
            listenerMissingSince = nil
            return (.offline("Its service isn't loaded"), .load)

        case .stopped(let exitCode):
            listenerMissingSince = nil
            var reason = "Its service stopped"
            if let code = o.log.lastListenerExitCode {
                reason += " after \(ServiceLogSummary.meaning(ofExitCode: code))"
            } else if let exitCode, exitCode != 0 {
                reason += " (exit code \(exitCode))"
            }
            return (.offline(reason), .start)

        case .running:
            guard o.listenerRunning else {
                let since = listenerMissingSince ?? now
                listenerMissingSince = since
                if now.timeIntervalSince(since) >= settings.listenerGrace {
                    return (.offline("Its service is running, but the runner isn't"), .restart)
                }
                return (.starting("Starting the runner"), nil)
            }
            listenerMissingSince = nil

            if o.workerRunning || o.github == .online(busy: true) {
                githubOfflineSince = nil
                return (.busy, nil)
            }
            if o.github == .offline {
                if let settle = settleUntil, now < settle {
                    return (.starting("Reconnecting to GitHub"), nil)
                }
                let since = githubOfflineSince ?? now
                githubOfflineSince = since
                if now.timeIntervalSince(since) >= settings.githubOfflineGrace {
                    return (.offline("GitHub shows it offline, though it's running"), .restart)
                }
                return (.starting("Reconnecting to GitHub"), nil)
            }
            githubOfflineSince = nil
            return (.online, nil)
        }
    }

    private static func timeText(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }
}
