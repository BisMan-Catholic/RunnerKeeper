import Foundation
import RunnerKeeperCore
import Security

/// Fetches a scope's self-hosted runners with the person's token.
///
/// A token needs read access to self-hosted runners: for an organization, a
/// fine-grained token with the organization permission "Self-hosted runners: Read" (or a
/// classic token with `admin:org`); for a repository, "Administration: Read" (or `repo`).
struct GitHubClient: Sendable {
    let token: String

    func runners(in scope: GitHubScope, apiBase: URL) async throws -> GitHubRunnerList {
        var all: [GitHubRunner] = []
        var page = 1
        while true {
            var components = URLComponents(url: apiBase.appendingPathComponent(scope.runnersPath),
                                           resolvingAgainstBaseURL: false)
            components?.queryItems = [
                URLQueryItem(name: "per_page", value: "100"),
                URLQueryItem(name: "page", value: String(page)),
            ]
            guard let url = components?.url else { throw GitHubFailure.invalidResponse }
            var request = URLRequest(url: url)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
            request.timeoutInterval = 20

            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw GitHubFailure.invalidResponse }
            if let failure = GitHubFailure(statusCode: http.statusCode) { throw failure }
            let list = try GitHubRunnerList.decode(data)
            all += list.runners
            if list.runners.count < 100 || all.count >= list.totalCount { break }
            page += 1
        }
        return GitHubRunnerList(totalCount: all.count, runners: all)
    }

    /// The latest release of the runner itself, from github.com.
    func latestRunnerRelease() async throws -> RunnerRelease {
        guard let url = URL(string: "https://api.github.com/repos/actions/runner/releases/latest") else {
            throw GitHubFailure.invalidResponse
        }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.timeoutInterval = 20
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw GitHubFailure.invalidResponse }
        if let failure = GitHubFailure(statusCode: http.statusCode) { throw failure }
        return try RunnerRelease.decode(data)
    }

    /// A registration or removal token: `POST` to a scope's `registrationTokenPath` or
    /// `removeTokenPath`. Needs the token permission "Self-hosted runners: Read and write".
    func runnerToken(path: String, apiBase: URL) async throws -> String {
        var request = URLRequest(url: apiBase.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.timeoutInterval = 20
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw GitHubFailure.invalidResponse }
        let status = http.statusCode == 201 ? 200 : http.statusCode
        if let failure = GitHubFailure(statusCode: status) { throw failure }
        return try JSONDecoder().decode(RunnerToken.self, from: data).token
    }
}

/// Keeps the GitHub token in the login keychain, never in the app's settings.
enum TokenStore {
    private static let service = "com.bismanautomations.runnerkeeper.github"
    private static let account = "token"

    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    static func read() -> String? {
        var query = Self.query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func save(_ token: String) -> Bool {
        delete()
        var item = Self.query
        item[kSecValueData as String] = Data(token.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        item[kSecAttrLabel as String] = "Runner Keeper GitHub token"
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func delete() {
        SecItemDelete(Self.query as CFDictionary)
    }

    static var hasToken: Bool { read() != nil }
}
