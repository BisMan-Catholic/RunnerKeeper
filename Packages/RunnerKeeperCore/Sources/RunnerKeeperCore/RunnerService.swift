import Foundation

/// Where a launchd job lives: a LaunchAgent in the logged-in user's session
/// (what the runner's `svc.sh install` makes) or a LaunchDaemon in the system domain.
public enum ServiceDomain: String, Sendable, Codable, Hashable {
    case user
    case system
}

/// A runner's launchd job, read from its plist.
public struct RunnerService: Sendable, Hashable, Codable, Identifiable {
    public var id: String { label }

    /// The job's label, such as `actions.runner.MyOrg.mac-mini`.
    public let label: String
    public let plistPath: String
    public let domain: ServiceDomain
    /// The runner's folder (where `config.sh`, `run.sh` and `.runner` are).
    public let runnerRoot: String
    /// The service's stdout log, where the runner service writes why the listener exited.
    public let stdoutLog: String?
    /// Whether launchd itself restarts the job when it exits.
    public let keepAlive: Bool

    public init(label: String, plistPath: String, domain: ServiceDomain, runnerRoot: String,
                stdoutLog: String?, keepAlive: Bool) {
        self.label = label
        self.plistPath = plistPath
        self.domain = domain
        self.runnerRoot = runnerRoot
        self.stdoutLog = stdoutLog
        self.keepAlive = keepAlive
    }

    /// The prefix of every label the runner's `svc.sh` makes.
    public static let labelPrefix = "actions.runner."

    /// Reads a launchd plist. Returns nil when it isn't a runner's job: no label, or no
    /// runner folder to be found from its working directory or program.
    public static func parse(plist data: Data, path: String, domain: ServiceDomain) -> RunnerService? {
        guard
            let object = try? PropertyListSerialization.propertyList(from: data, format: nil),
            let dict = object as? [String: Any],
            let label = dict["Label"] as? String
        else { return nil }

        var root = dict["WorkingDirectory"] as? String
        if root == nil, let program = (dict["ProgramArguments"] as? [String])?.first ?? dict["Program"] as? String {
            // svc.sh's job runs <root>/runsvc.sh.
            root = URL(fileURLWithPath: program).deletingLastPathComponent().path
        }
        guard let runnerRoot = root, !runnerRoot.isEmpty else { return nil }

        let keepAlive: Bool
        switch dict["KeepAlive"] {
        case let value as Bool: keepAlive = value
        case is [String: Any]: keepAlive = true
        default: keepAlive = false
        }

        return RunnerService(
            label: label,
            plistPath: path,
            domain: domain,
            runnerRoot: runnerRoot,
            stdoutLog: dict["StandardOutPath"] as? String,
            keepAlive: keepAlive
        )
    }
}

/// Where a runner is registered on GitHub.
public enum GitHubScope: Sendable, Hashable, Codable {
    case organization(String)
    case repository(owner: String, name: String)
    case enterprise(String)

    /// Reads the `gitHubUrl` a runner was configured with, such as
    /// `https://github.com/MyOrg` or `https://github.com/owner/repo`.
    public init?(gitHubURL: String) {
        guard let url = URL(string: gitHubURL) else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        switch parts.count {
        case 1: self = .organization(parts[0])
        case 2 where parts[0].lowercased() == "enterprises": self = .enterprise(parts[1])
        case 2: self = .repository(owner: parts[0], name: parts[1])
        default: return nil
        }
    }

    /// The REST path that lists this scope's self-hosted runners.
    public var runnersPath: String {
        switch self {
        case .organization(let org): "/orgs/\(org)/actions/runners"
        case .repository(let owner, let name): "/repos/\(owner)/\(name)/actions/runners"
        case .enterprise(let slug): "/enterprises/\(slug)/actions/runners"
        }
    }

    /// A short name for the menu, such as `MyOrg` or `owner/repo`.
    public var displayName: String {
        switch self {
        case .organization(let org): org
        case .repository(let owner, let name): "\(owner)/\(name)"
        case .enterprise(let slug): slug
        }
    }
}

/// What `config.sh` wrote to the runner folder's `.runner` file.
public struct RunnerRegistration: Sendable, Hashable, Codable {
    public let name: String
    public let poolName: String?
    public let gitHubURL: String
    public let isEphemeral: Bool

    public init(name: String, poolName: String?, gitHubURL: String, isEphemeral: Bool = false) {
        self.name = name
        self.poolName = poolName
        self.gitHubURL = gitHubURL
        self.isEphemeral = isEphemeral
    }

    public var scope: GitHubScope? { GitHubScope(gitHubURL: gitHubURL) }

    /// The REST API's base URL: api.github.com, or `/api/v3` on a GitHub Enterprise Server.
    public var apiBaseURL: URL? {
        guard let url = URL(string: gitHubURL), let host = url.host else { return nil }
        if host == "github.com" || host == "www.github.com" {
            return URL(string: "https://api.github.com")
        }
        if host.hasSuffix(".ghe.com") {
            return URL(string: "https://api.\(host)")
        }
        return URL(string: "https://\(host)/api/v3")
    }

    /// Reads `.runner`. The runner writes it as JSON with a byte order mark.
    public static func parse(_ data: Data) -> RunnerRegistration? {
        var data = data
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { data = data.dropFirst(3) }
        guard
            let object = try? JSONSerialization.jsonObject(with: data),
            let dict = object as? [String: Any],
            let name = dict["agentName"] as? String,
            let url = dict["gitHubUrl"] as? String
        else { return nil }
        return RunnerRegistration(
            name: name,
            poolName: dict["poolName"] as? String,
            gitHubURL: url,
            isEphemeral: dict["ephemeral"] as? Bool ?? false
        )
    }
}
