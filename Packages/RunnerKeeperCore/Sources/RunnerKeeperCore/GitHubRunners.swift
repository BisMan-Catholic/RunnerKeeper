import Foundation

/// What GitHub says about a self-hosted runner.
public enum GitHubRunnerStatus: Sendable, Equatable {
    case online(busy: Bool)
    case offline
    /// No runner with this name is registered in the scope (it was removed on GitHub).
    case notRegistered
}

/// One runner from `GET /orgs/{org}/actions/runners` (or the repo or enterprise path).
public struct GitHubRunner: Sendable, Equatable, Decodable {
    public let id: Int
    public let name: String
    public let status: String
    public let busy: Bool

    public init(id: Int, name: String, status: String, busy: Bool) {
        self.id = id
        self.name = name
        self.status = status
        self.busy = busy
    }

    public var runnerStatus: GitHubRunnerStatus {
        status.lowercased() == "online" ? .online(busy: busy) : .offline
    }
}

public struct GitHubRunnerList: Sendable, Decodable {
    public let totalCount: Int
    public let runners: [GitHubRunner]

    enum CodingKeys: String, CodingKey {
        case totalCount = "total_count"
        case runners
    }

    public static func decode(_ data: Data) throws -> GitHubRunnerList {
        try JSONDecoder().decode(GitHubRunnerList.self, from: data)
    }

    /// The status of the runner with this name. Runner names are unique within a scope,
    /// and GitHub compares them without regard to case.
    public func status(ofRunnerNamed name: String) -> GitHubRunnerStatus {
        runners.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.runnerStatus ?? .notRegistered
    }
}

extension GitHubRunnerList {
    public init(totalCount: Int, runners: [GitHubRunner]) {
        self.totalCount = totalCount
        self.runners = runners
    }
}

/// Why GitHub's runner list couldn't be read.
public enum GitHubFailure: Error, Equatable, Sendable {
    case unauthorized
    case forbidden
    case notFound
    case http(Int)
    case invalidResponse

    /// The failure for an HTTP status code, or nil for 200.
    public init?(statusCode: Int) {
        switch statusCode {
        case 200: return nil
        case 401: self = .unauthorized
        case 403: self = .forbidden
        case 404: self = .notFound
        default: self = .http(statusCode)
        }
    }
}

extension GitHubFailure {
    /// What to tell the person, in plain words.
    public var message: String {
        switch self {
        case .unauthorized: "GitHub didn't accept the token. It may have expired."
        case .forbidden: "The token can't read this account's runners."
        case .notFound: "GitHub couldn't find this organization or repository with the token's access."
        case .http(let code): "GitHub answered with an error (\(code))."
        case .invalidResponse: "GitHub's answer couldn't be read."
        }
    }
}
