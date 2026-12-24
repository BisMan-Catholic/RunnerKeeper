import Foundation
import Testing
@testable import RunnerKeeperCore

struct RunnerReleaseTests {
    static let sha = String(repeating: "ab", count: 32)

    static func json(body: String, url: String = "https://github.com/actions/runner/releases/download/v2.339.0/actions-runner-osx-arm64-2.339.0.tar.gz") -> Data {
        let object: [String: Any] = [
            "tag_name": "v2.339.0",
            "body": body,
            "assets": [
                ["name": "actions-runner-osx-arm64-2.339.0.tar.gz", "browser_download_url": url],
                ["name": "actions-runner-osx-x64-2.339.0.tar.gz",
                 "browser_download_url": "https://github.com/actions/runner/releases/download/v2.339.0/actions-runner-osx-x64-2.339.0.tar.gz"],
            ],
        ]
        return try! JSONSerialization.data(withJSONObject: object)
    }

    static let body = """
    ## SHA-256 Checksums
    - actions-runner-osx-x64-2.339.0.tar.gz <!-- BEGIN SHA osx-x64 -->\(String(repeating: "cd", count: 32))<!-- END SHA osx-x64 -->
    - actions-runner-osx-arm64-2.339.0.tar.gz <!-- BEGIN SHA osx-arm64 -->\(sha.uppercased())<!-- END SHA osx-arm64 -->
    """

    @Test func findsDownloadAndChecksum() throws {
        let release = try RunnerRelease.decode(Self.json(body: Self.body))
        #expect(release.version == "2.339.0")
        let download = try #require(release.download(for: .osxArm64))
        #expect(download.sha256 == Self.sha)
        #expect(download.url.lastPathComponent == "actions-runner-osx-arm64-2.339.0.tar.gz")
        #expect(release.download(for: .osxX64)?.sha256 == String(repeating: "cd", count: 32))
    }

    @Test func refusesWithoutChecksum() throws {
        let release = try RunnerRelease.decode(Self.json(body: "no checksums here"))
        #expect(release.download(for: .osxArm64) == nil)
    }

    @Test func refusesOtherHosts() throws {
        let release = try RunnerRelease.decode(Self.json(body: Self.body, url: "https://example.com/actions/runner/releases/download/x.tar.gz"))
        #expect(release.download(for: .osxArm64) == nil)
    }

    @Test func refusesMalformedChecksum() {
        let body = "<!-- BEGIN SHA osx-arm64 -->not-a-sha<!-- END SHA osx-arm64 -->"
        #expect(RunnerRelease.sha256(in: body, for: .osxArm64) == nil)
    }
}

struct InstallRequestTests {
    @Test func acceptsOrgShorthand() throws {
        let request = try RunnerInstallRequest(place: "ExampleOrg", name: "build-1", labels: "xcode, fast ,", group: "Default")
        #expect(request.gitHubURL == "https://github.com/ExampleOrg")
        #expect(request.scope == .organization("ExampleOrg"))
        #expect(request.labels == ["xcode", "fast"])
        #expect(request.configArguments(token: "T") == [
            "--unattended", "--url", "https://github.com/ExampleOrg", "--token", "T", "--name", "build-1",
            "--work", "_work", "--labels", "xcode,fast", "--runnergroup", "Default",
        ])
    }

    @Test func acceptsRepoURL() throws {
        let request = try RunnerInstallRequest(place: "https://github.com/owner/repo/", name: "r", labels: "", group: "")
        #expect(request.scope == .repository(owner: "owner", name: "repo"))
        #expect(request.group == nil)
        #expect(!request.configArguments(token: "T").contains("--labels"))
    }

    @Test func rejectsBadInput() {
        #expect(throws: RunnerInstallRequest.Problem.badURL) {
            try RunnerInstallRequest(place: "http://github.com/org", name: "r", labels: "", group: "")
        }
        #expect(throws: RunnerInstallRequest.Problem.badName) {
            try RunnerInstallRequest(place: "org", name: "has space", labels: "", group: "")
        }
        #expect(throws: RunnerInstallRequest.Problem.badName) {
            try RunnerInstallRequest(place: "org", name: "..", labels: "", group: "")
        }
        #expect(throws: RunnerInstallRequest.Problem.badLabel("a b")) {
            try RunnerInstallRequest(place: "org", name: "r", labels: "ok,a b", group: "")
        }
    }

    @Test func tokenPaths() {
        #expect(GitHubScope.organization("ExampleOrg").registrationTokenPath == "/orgs/ExampleOrg/actions/runners/registration-token")
        #expect(GitHubScope.repository(owner: "o", name: "r").removeTokenPath == "/repos/o/r/actions/runners/remove-token")
    }

    @Test func suggestsNames() {
        #expect(RunnerInstallRequest.suggestedName(fromComputerName: "Office Mac (2)") == "Office-Mac-2")
        #expect(RunnerInstallRequest.suggestedName(fromComputerName: "  ") == "mac-runner")
    }

    @Test func sameNameAndServiceLabel() throws {
        let request = try RunnerInstallRequest(place: "ExampleOrg", name: "mac-1", labels: "", group: "")
        #expect(request.serviceLabel == "actions.runner.ExampleOrg.mac-1")
        #expect(request.configArguments(token: "T", replace: true).last == "--replace")
        #expect(!request.configArguments(token: "T").contains("--replace"))
        #expect(request.hasSameName(as: RunnerRegistration(name: "MAC-1", poolName: nil,
                                                           gitHubURL: "https://github.com/ExampleOrg")))
        #expect(!request.hasSameName(as: RunnerRegistration(name: "mac-1", poolName: nil,
                                                            gitHubURL: "https://github.com/OtherOrg")))

        let repo = try RunnerInstallRequest(place: "owner/repo", name: "mac-1", labels: "", group: "")
        #expect(repo.serviceLabel == "actions.runner.owner-repo.mac-1")
    }
}
