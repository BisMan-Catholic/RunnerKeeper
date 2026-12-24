import Foundation

/// Which build of the runner to download.
public enum RunnerPlatform: String, Sendable, CaseIterable {
    case osxArm64 = "osx-arm64"
    case osxX64 = "osx-x64"
    case linuxArm64 = "linux-arm64"
    case linuxX64 = "linux-x64"

    /// The Mac build for the chip this code was compiled for. The app is universal, so
    /// this is the Mac's own chip unless the app is forced to run under Rosetta.
    public static var thisMac: RunnerPlatform {
        #if arch(arm64)
        return .osxArm64
        #else
        return .osxX64
        #endif
    }

    public func assetName(version: String) -> String {
        "actions-runner-\(rawValue)-\(version).tar.gz"
    }
}

/// A runner release from `GET /repos/actions/runner/releases/latest`.
public struct RunnerRelease: Sendable, Decodable {
    public struct Asset: Sendable, Decodable {
        public let name: String
        public let browserDownloadURL: URL

        enum CodingKeys: String, CodingKey {
            case name
            case browserDownloadURL = "browser_download_url"
        }
    }

    public let tagName: String
    public let body: String
    public let assets: [Asset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case body
        case assets
    }

    public static func decode(_ data: Data) throws -> RunnerRelease {
        try JSONDecoder().decode(RunnerRelease.self, from: data)
    }

    /// The version, such as `2.339.0`.
    public var version: String { tagName.hasPrefix("v") ? String(tagName.dropFirst()) : tagName }

    /// The download for a platform and its SHA-256 from the release notes. Nil when the
    /// release has no such asset, the notes give no checksum for it, or the asset isn't
    /// served from the runner's own GitHub releases.
    public func download(for platform: RunnerPlatform) -> (url: URL, sha256: String)? {
        let name = platform.assetName(version: version)
        guard
            let asset = assets.first(where: { $0.name == name }),
            asset.browserDownloadURL.scheme == "https",
            asset.browserDownloadURL.host == "github.com",
            asset.browserDownloadURL.path.hasPrefix("/actions/runner/releases/download/"),
            let sha = Self.sha256(in: body, for: platform)
        else { return nil }
        return (asset.browserDownloadURL, sha)
    }

    /// Reads a checksum the release notes give as
    /// `<!-- BEGIN SHA osx-arm64 -->…<!-- END SHA osx-arm64 -->`.
    public static func sha256(in body: String, for platform: RunnerPlatform) -> String? {
        let begin = "<!-- BEGIN SHA \(platform.rawValue) -->"
        let end = "<!-- END SHA \(platform.rawValue) -->"
        guard let start = body.range(of: begin),
              let stop = body.range(of: end, range: start.upperBound ..< body.endIndex)
        else { return nil }
        let sha = body[start.upperBound ..< stop.lowerBound]
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hex = Set("0123456789abcdef")
        guard sha.count == 64, sha.allSatisfy(hex.contains) else { return nil }
        return sha
    }
}

/// A token from `POST …/actions/runners/registration-token` or `…/remove-token`.
public struct RunnerToken: Sendable, Decodable {
    public let token: String
}

extension GitHubScope {
    /// Where to ask for a token to register a new runner.
    public var registrationTokenPath: String { runnersPath + "/registration-token" }
    /// Where to ask for a token to remove a runner's registration.
    public var removeTokenPath: String { runnersPath + "/remove-token" }

    /// The URL `config.sh --url` takes.
    public func configURL(gitHubHost: String = "github.com") -> String {
        switch self {
        case .organization(let org): "https://\(gitHubHost)/\(org)"
        case .repository(let owner, let name): "https://\(gitHubHost)/\(owner)/\(name)"
        case .enterprise(let slug): "https://\(gitHubHost)/enterprises/\(slug)"
        }
    }
}

extension GitHubScope {
    /// The launchd label `svc.sh install` gives a runner with this name here.
    public func serviceLabel(forRunner name: String) -> String {
        let scopePart: String = switch self {
        case .organization(let org): org
        case .repository(let owner, let repo): owner + "-" + repo
        case .enterprise(let slug): "enterprises-" + slug
        }
        return RunnerService.labelPrefix + scopePart + "." + name
    }
}

/// What the person asked for in the install form, checked.
public struct RunnerInstallRequest: Sendable, Equatable {
    public let gitHubURL: String
    public let scope: GitHubScope
    public let name: String
    public let labels: [String]
    public let group: String?

    public enum Problem: Error, Equatable, Sendable {
        case badURL
        case badName
        case badLabel(String)
        case badGroup

        public var message: String {
            switch self {
            case .badURL: "Enter an organization or repository, such as https://github.com/your-org."
            case .badName: "A name can have letters, numbers, dots, dashes and underscores, up to 64 characters."
            case .badLabel(let label): "The label \"\(label)\" can only have letters, numbers, dots, dashes and underscores."
            case .badGroup: "The runner group name is too long or has a comma."
            }
        }
    }

    /// Checks the form. `place` can be a URL or a bare `org` or `owner/repo` on github.com;
    /// `labels` is comma separated.
    public init(place: String, name: String, labels: String, group: String) throws(Problem) {
        var place = place.trimmingCharacters(in: .whitespacesAndNewlines)
        while place.hasSuffix("/") { place.removeLast() }
        if !place.contains("://") { place = "https://github.com/" + place }
        guard let url = URL(string: place), url.scheme == "https", url.host != nil,
              let scope = GitHubScope(gitHubURL: place)
        else { throw .badURL }

        let name = name.trimmingCharacters(in: .whitespaces)
        guard Self.isValidName(name) else { throw .badName }

        let labels = labels.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if let bad = labels.first(where: { !Self.isValidName($0) }) { throw .badLabel(bad) }

        let group = group.trimmingCharacters(in: .whitespaces)
        guard group.count <= 64, !group.contains(",") else { throw .badGroup }

        self.gitHubURL = place
        self.scope = scope
        self.name = name
        self.labels = labels
        self.group = group.isEmpty ? nil : group
    }

    static func isValidName(_ text: String) -> Bool {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        return (1 ... 64).contains(text.count) && text.allSatisfy(allowed.contains) && text != "." && text != ".."
    }

    /// The arguments for `./config.sh`, given a registration token.
    /// `replace` takes over a runner with the same name on GitHub.
    public func configArguments(token: String, replace: Bool = false) -> [String] {
        var args = ["--unattended", "--url", gitHubURL, "--token", token, "--name", name, "--work", "_work"]
        if !labels.isEmpty { args += ["--labels", labels.joined(separator: ",")] }
        if let group { args += ["--runnergroup", group] }
        if replace { args.append("--replace") }
        return args
    }

    /// The launchd label `svc.sh install` gives this runner on a Mac, such as
    /// `actions.runner.MyOrg.mac-mini` or `actions.runner.owner-repo.mac-mini`. Only one
    /// runner on a Mac can have it, since it names the LaunchAgent's plist.
    public var serviceLabel: String { scope.serviceLabel(forRunner: name) }

    /// Whether a runner registered as `registration` has this request's name and place,
    /// so both can't be installed on one Mac.
    public func hasSameName(as registration: RunnerRegistration) -> Bool {
        registration.scope == scope && registration.name.caseInsensitiveCompare(name) == .orderedSame
    }

    /// A name for the runner from the Mac's name, such as `Office-Mac`.
    public static func suggestedName(fromComputerName computerName: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        var name = ""
        for character in computerName {
            if allowed.contains(character) {
                name.append(character)
            } else if !name.hasSuffix("-") {
                name.append("-")
            }
        }
        name = String(name.trimmingCharacters(in: CharacterSet(charactersIn: "-")).prefix(64))
        return name.isEmpty ? "mac-runner" : name
    }
}
