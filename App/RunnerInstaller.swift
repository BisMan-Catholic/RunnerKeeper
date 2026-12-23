import AppKit
import CryptoKit
import Foundation
import Observation
import RunnerKeeperCore

/// Installs and removes runners in a folder Runner Keeper manages:
/// download the official runner, check its SHA-256 against the release notes, register
/// it with GitHub and install its launchd service with the runner's own `svc.sh`.
@MainActor
@Observable
final class RunnerInstaller {
    static let shared = RunnerInstaller()

    /// What the current or last install or removal did, step by step.
    private(set) var steps: [String] = []
    private(set) var isWorking = false
    private(set) var failure: String?
    private(set) var finished = false

    private init() {}

    /// Where installed runners live. No spaces in the path, since some build scripts
    /// break on a work folder with spaces.
    nonisolated static var runnersFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/RunnerKeeper/Runners", isDirectory: true)
    }

    /// Whether Runner Keeper installed the runner in this folder (and so may remove it).
    nonisolated static func manages(_ root: String) -> Bool {
        let base = runnersFolder.resolvingSymlinksInPath().path
        let folder = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
        return folder.hasPrefix(base + "/")
    }

    func reset() {
        steps = []
        failure = nil
        finished = false
    }

    // MARK: - Install

    func install(_ request: RunnerInstallRequest) async {
        guard !isWorking else { return }
        reset()
        isWorking = true
        defer { isWorking = false }

        guard let token = TokenStore.read() else {
            fail("Add a GitHub token in Settings first. Installing needs the permission Self-hosted runners: Read and write.")
            return
        }
        let folder = Self.runnersFolder.appendingPathComponent(request.name, isDirectory: true)
        guard !FileManager.default.fileExists(atPath: folder.path) else {
            fail("A runner named \(request.name) is already installed by Runner Keeper. Pick another name.")
            return
        }
        guard let apiBase = RunnerRegistration(name: request.name, poolName: nil, gitHubURL: request.gitHubURL).apiBaseURL else {
            fail(RunnerInstallRequest.Problem.badURL.message)
            return
        }
        let client = GitHubClient(token: token)

        // 1. Find the latest runner and its checksum.
        step("Finding the latest runner")
        let platform = RunnerPlatform.thisMac
        let release: RunnerRelease
        do {
            release = try await client.latestRunnerRelease()
        } catch {
            fail("Couldn't read the latest runner release from GitHub: \(describe(error))")
            return
        }
        guard let download = release.download(for: platform) else {
            fail("Runner \(release.version) has no \(platform.rawValue) download with a checksum, so it wasn't installed.")
            return
        }

        // 2. Download it and check the SHA-256.
        step("Downloading runner \(release.version) for \(platform == .osxArm64 ? "Apple silicon" : "Intel")")
        let archive: URL
        do {
            archive = try await Self.downloadArchive(from: download.url)
        } catch {
            fail("The download failed: \(describe(error))")
            return
        }
        defer { try? FileManager.default.removeItem(at: archive) }
        guard let sha = Self.sha256(of: archive), sha == download.sha256 else {
            fail("The download's checksum doesn't match the one in GitHub's release notes, so it wasn't installed.")
            return
        }
        step("Checksum matches")

        // 3. Unpack it into its own folder.
        step("Unpacking into \(Self.displayPath(folder))")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            fail("Couldn't create the runner's folder: \(error.localizedDescription)")
            return
        }
        let untar = await Shell.run("/usr/bin/tar", ["-xzf", archive.path, "-C", folder.path])
        guard untar.succeeded else {
            cleanUp(folder)
            fail("Couldn't unpack the runner: \(untar.trimmedOutput)")
            return
        }

        // 4. Register it with GitHub.
        step("Registering \(request.name) with \(request.scope.displayName)")
        let registration: String
        do {
            registration = try await client.runnerToken(path: request.scope.registrationTokenPath, apiBase: apiBase)
        } catch let githubFailure as GitHubFailure {
            cleanUp(folder)
            fail(githubFailure == .forbidden || githubFailure == .notFound
                 ? "The token can't register runners there. It needs Self-hosted runners: Read and write."
                 : githubFailure.message)
            return
        } catch {
            cleanUp(folder)
            fail("Couldn't reach GitHub: \(describe(error))")
            return
        }
        let config = await Shell.run(folder.path + "/config.sh", request.configArguments(token: registration), in: folder.path)
        guard config.succeeded else {
            cleanUp(folder)
            fail("config.sh didn't finish: \(Self.lastLines(config.output))")
            return
        }

        // 5. Install and start its service.
        step("Installing its service")
        let install = await Shell.run(folder.path + "/svc.sh", ["install"], in: folder.path)
        guard install.succeeded else {
            fail("The runner is registered, but svc.sh install failed: \(Self.lastLines(install.output))")
            return
        }
        let start = await Shell.run(folder.path + "/svc.sh", ["start"], in: folder.path)
        guard start.succeeded else {
            fail("The service is installed, but svc.sh start failed: \(Self.lastLines(start.output))")
            return
        }

        step("Installed. Runner Keeper is watching \(request.name).")
        finished = true
        Notifier.shared.post(about: "install-\(request.name)", title: "Installed \(request.name)")
        await RunnerMonitor.shared.check()
    }

    // MARK: - Remove

    /// Stops and removes the service, removes the registration from GitHub, and moves the
    /// folder to the Trash. Only for runners Runner Keeper installed.
    func remove(_ runner: RunnerItem) async {
        guard !isWorking, Self.manages(runner.root) else { return }
        reset()
        isWorking = true
        defer { isWorking = false }

        let root = runner.root
        // What svc.sh uninstall does, without failing when the job is already unloaded.
        if let service = runner.service {
            step("Stopping and removing the service")
            _ = await Shell.run("/bin/launchctl", ["bootout", Launchd.serviceTarget(service)])
            try? FileManager.default.removeItem(atPath: service.plistPath)
            try? FileManager.default.removeItem(atPath: root + "/.service")
            AppSettings.shared.leftAlone.remove(service.label)
        }

        if let registration = runner.registration, let scope = registration.scope,
           let apiBase = registration.apiBaseURL, RunnerFiles.hasCredentials(in: root) {
            step("Removing its registration from \(scope.displayName)")
            guard let token = TokenStore.read() else {
                fail("Add a GitHub token in Settings to remove the registration. Its service is already removed.")
                return
            }
            do {
                let removal = try await GitHubClient(token: token).runnerToken(path: scope.removeTokenPath, apiBase: apiBase)
                let remove = await Shell.run(root + "/config.sh", ["remove", "--token", removal], in: root)
                if !remove.succeeded {
                    fail("config.sh remove failed: \(Self.lastLines(remove.output))")
                    return
                }
            } catch let githubFailure as GitHubFailure {
                fail(githubFailure == .forbidden || githubFailure == .notFound
                     ? "The token can't remove runners there. It needs Self-hosted runners: Read and write."
                     : githubFailure.message)
                return
            } catch {
                fail("Couldn't reach GitHub: \(describe(error))")
                return
            }
        }

        step("Moving its folder to the Trash")
        cleanUp(URL(fileURLWithPath: root))
        step("Removed \(runner.name).")
        finished = true
        await RunnerMonitor.shared.check()
    }

    // MARK: - Helpers

    private func step(_ text: String) {
        steps.append(text)
    }

    private func fail(_ message: String) {
        failure = message
        Notifier.shared.post(about: "installer", title: "Runner Keeper couldn't finish", body: message, urgent: true)
    }

    private func cleanUp(_ folder: URL) {
        try? FileManager.default.trashItem(at: folder, resultingItemURL: nil)
    }

    private func describe(_ error: any Error) -> String {
        (error as? GitHubFailure)?.message ?? error.localizedDescription
    }

    private nonisolated static func displayPath(_ url: URL) -> String {
        url.path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~")
    }

    private nonisolated static func lastLines(_ output: String) -> String {
        output.split(separator: "\n").suffix(3).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }

    /// Downloads to a temporary file Runner Keeper owns.
    private nonisolated static func downloadArchive(from url: URL) async throws -> URL {
        let (temporary, response) = try await URLSession.shared.download(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            try? FileManager.default.removeItem(at: temporary)
            throw GitHubFailure.http((response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("runner-\(UUID().uuidString).tar.gz")
        try FileManager.default.moveItem(at: temporary, to: destination)
        return destination
    }

    private nonisolated static func sha256(of file: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
