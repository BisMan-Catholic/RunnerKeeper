import Foundation

/// A launchd job's state, read from `launchctl print <domain>/<label>`.
public enum ServiceState: Sendable, Equatable {
    /// launchctl doesn't know the job: its plist exists but isn't loaded.
    case notLoaded
    /// Loaded but not running. `lastExitCode` is nil when it never ran or launchd didn't say.
    case stopped(lastExitCode: Int?)
    case running(pid: Int32)

    /// launchctl's exit status when it can't find the job ("Could not find service").
    public static let notFoundStatus: Int32 = 113

    /// Reads the output of `launchctl print`. Only the job's own properties count (one
    /// tab in), not those of nested blocks such as its endpoints or environment.
    public static func parse(launchctlStatus status: Int32, output: String) -> ServiceState {
        guard status == 0 else { return .notLoaded }
        var properties: [String: String] = [:]
        for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
            guard line.hasPrefix("\t"), !line.hasPrefix("\t\t") else { continue }
            let body = line.dropFirst()
            guard let range = body.range(of: " = ") else { continue }
            let key = String(body[..<range.lowerBound])
            let value = String(body[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            if properties[key] == nil { properties[key] = value }
        }
        if properties["state"] == "running", let pid = properties["pid"].flatMap({ Int32($0) }) {
            return .running(pid: pid)
        }
        // "last exit code = 1", or "(never exited)" for a job that never ran.
        let code = properties["last exit code"].flatMap { Int($0.split(separator: " ").first ?? "") }
        return .stopped(lastExitCode: code)
    }
}

/// What the runner service's stdout log says about the listener's last run.
///
/// The service (`runsvc.sh`, which runs `bin/RunnerService.js`) restarts the listener
/// itself after updates and most errors, but stops for good after exit code 0, 1 or 5, or
/// after 10 retryable failures in a row (for example a long network outage). Then the
/// launchd job exits and nothing starts it again until the next login.
public struct ServiceLogSummary: Sendable, Equatable {
    /// The listener's last exit code, if it has exited since it last said it was listening.
    public var lastListenerExitCode: Int?
    /// The service gave up restarting the listener.
    public var serviceGaveUp = false
    /// GitHub deleted the registration (the runner was removed, or offline too long).
    /// Only configuring it again with a new token fixes this.
    public var registrationDeleted = false
    /// The last thing the listener said was that it's listening for jobs.
    public var listening = false
    /// The job the runner said it started and hasn't said it finished.
    public var currentJob: RunningJob?

    public init(lastListenerExitCode: Int? = nil, serviceGaveUp: Bool = false,
                registrationDeleted: Bool = false, listening: Bool = false, currentJob: RunningJob? = nil) {
        self.lastListenerExitCode = lastListenerExitCode
        self.serviceGaveUp = serviceGaveUp
        self.registrationDeleted = registrationDeleted
        self.listening = listening
        self.currentJob = currentJob
    }

    /// Reads the end of the log. Later lines override earlier ones, so a runner that
    /// started listening again after an error reads as listening.
    public static func parse(_ text: String) -> ServiceLogSummary {
        var summary = ServiceLogSummary()
        for raw in text.split(separator: "\n") {
            let line = raw.lowercased()
            if line.contains("listening for jobs") {
                summary = ServiceLogSummary(listening: true)
            } else if let job = RunningJob.parse(startLine: raw) {
                summary.currentJob = job
            } else if line.contains("completed with result:") {
                summary.currentJob = nil
            } else if let code = exitCode(in: line) {
                summary.listening = false
                summary.currentJob = nil
                summary.lastListenerExitCode = code
            } else if line.contains("stopping the runner after")
                        || line.contains("stop the service, no retry needed")
                        || line.contains("exiting service after") {
                summary.listening = false
                summary.currentJob = nil
                summary.serviceGaveUp = true
            } else if line.contains("registration has been deleted")
                        || line.contains("runner registration was deleted")
                        || line.contains("registration was not found") {
                summary.listening = false
                summary.currentJob = nil
                summary.registrationDeleted = true
            } else if line.contains("starting runner listener") {
                // A new run: what happened before it no longer applies.
                summary = ServiceLogSummary()
            }
        }
        return summary
    }

    private static func exitCode(in line: String) -> Int? {
        let marker = "runner listener exited with error code "
        guard let range = line.range(of: marker) else { return nil }
        let digits = line[range.upperBound...].prefix { $0.isNumber || $0 == "-" }
        return Int(digits)
    }

    /// What a listener exit code means, from the runner's own return codes.
    public static func meaning(ofExitCode code: Int) -> String {
        switch code {
        case 0: "stopped normally"
        case 1: "stopped after an error it won't retry"
        case 2: "a retryable error, such as a lost connection"
        case 3, 4: "updating itself"
        case 5: "another copy of this runner was already connected"
        default: "an unexpected error (code \(code))"
        }
    }
}

/// A job a runner is running, from its log's `2026-12-25 13:00:12Z: Running job: build` line.
/// The log doesn't name the repository or workflow, only the job.
public struct RunningJob: Sendable, Equatable, Codable {
    public var name: String
    /// When the runner said it started the job, or nil when the line had no time.
    public var started: Date?

    public init(name: String, started: Date? = nil) {
        self.name = name
        self.started = started
    }

    static func parse(startLine line: Substring) -> RunningJob? {
        let marker = "running job: "
        guard let range = line.range(of: marker, options: .caseInsensitive) else { return nil }
        let name = line[range.upperBound...].trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }
        return RunningJob(name: name, started: timestamp(in: line[..<range.lowerBound]))
    }

    /// The runner's own UTC time, such as `2026-12-25 13:00:12Z`, anywhere in the text.
    static func timestamp(in text: Substring) -> Date? {
        let characters = Array(text)
        let pattern = Array("0000-00-00 00:00:00Z")
        guard characters.count >= pattern.count else { return nil }
        for start in 0...(characters.count - pattern.count) {
            var matches = true
            for (offset, expected) in pattern.enumerated() {
                let character = characters[start + offset]
                if expected == "0" ? !(character.isASCII && character.isNumber) : character != expected {
                    matches = false
                    break
                }
            }
            guard matches else { continue }
            let digits = String(characters[start..<(start + pattern.count)])
            func number(_ from: Int, _ length: Int) -> Int {
                let begin = digits.index(digits.startIndex, offsetBy: from)
                return Int(digits[begin..<digits.index(begin, offsetBy: length)]) ?? 0
            }
            var components = DateComponents()
            components.year = number(0, 4)
            components.month = number(5, 2)
            components.day = number(8, 2)
            components.hour = number(11, 2)
            components.minute = number(14, 2)
            components.second = number(17, 2)
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "UTC")!
            return calendar.date(from: components)
        }
        return nil
    }
}

/// The Mac settings that let a runner come back by itself after a power cut or restart.
public struct MacSetup: Sendable, Equatable {
    /// The account that logs in automatically, or nil when automatic login is off.
    /// Runner services are LaunchAgents, so they only run while someone is logged in.
    public var autoLoginUser: String?
    /// False when the login window's settings couldn't be read, so automatic login is unknown.
    public var autoLoginKnown = true
    /// FileVault stops automatic login, since the disk has to be unlocked with a password.
    public var fileVaultOn: Bool?
    /// "Start up automatically after a power failure".
    public var restartsAfterPowerFailure: Bool?
    /// Minutes of inactivity before the Mac sleeps, 0 for never.
    public var systemSleepMinutes: Int?

    public init(autoLoginUser: String? = nil, fileVaultOn: Bool? = nil,
                restartsAfterPowerFailure: Bool? = nil, systemSleepMinutes: Int? = nil) {
        self.autoLoginUser = autoLoginUser
        self.fileVaultOn = fileVaultOn
        self.restartsAfterPowerFailure = restartsAfterPowerFailure
        self.systemSleepMinutes = systemSleepMinutes
    }

    /// Reads `pmset -g`: lines such as ` autorestart          1` and ` sleep   0 (sleep prevented by ...)`.
    public mutating func apply(pmset output: String) {
        for line in output.split(separator: "\n") {
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count >= 2, let value = Int(fields[1]) else { continue }
            switch fields[0] {
            case "autorestart": restartsAfterPowerFailure = value != 0
            case "sleep": systemSleepMinutes = value
            default: break
            }
        }
    }

    /// Reads `fdesetup status`: "FileVault is On." or "FileVault is Off."
    public mutating func apply(fdesetup output: String) {
        if output.contains("FileVault is On") {
            fileVaultOn = true
        } else if output.contains("FileVault is Off") {
            fileVaultOn = false
        }
    }

    /// Plain-language problems, worst first. Empty when the Mac is ready to run unattended.
    public var problems: [String] {
        var problems: [String] = []
        if fileVaultOn == true {
            problems.append("FileVault is on, so the Mac can't log in by itself after a restart")
        } else if autoLoginKnown, autoLoginUser == nil {
            problems.append("Automatic login is off, so runners stop after a restart until someone logs in")
        }
        if restartsAfterPowerFailure == false {
            problems.append("The Mac won't start up by itself after a power failure")
        }
        return problems
    }
}
