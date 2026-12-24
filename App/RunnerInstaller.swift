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

    /// Where new runners go: the folder chosen in Settings, which can be on an external
    /// drive. No spaces in the path, since some build scripts break on them.
    static var runnersFolder: URL {
        URL(fileURLWithPath: AppSettings.shared.runnersFolder, isDirectory: true)
    }

    /// Whether Runner Keeper installed the runner in this folder (and so may remove it).
    static func manages(_ root: String) -> Bool {
        let folder = URL(fileURLWithPath: root).standardizedFileURL.path
        return AppSettings.shared.installedRoots.contains {
            URL(fileURLWithPath: $0).standardizedFileURL.path == folder
        }
    }

    /// Points the runner's temporary files at a folder inside it, through its `.env`, so
    /// they go on the runner's own drive rather than the startup disk. Takes effect the
    /// next time the runner starts.
    @discardableResult
    static func keepTemporaryFiles(inRunnerAt root: String) -> Bool {
        let temp = RunnerEnvironment.temporaryFolder(forRunnerAt: root)
        let envPath = root + "/.env"
        let current = (try? String(contentsOfFile: envPath, encoding: .utf8)) ?? ""
        let updated = RunnerEnvironment.setting([(key: "TMPDIR", value: temp + "/")], in: current)
        do {
            try FileManager.default.createDirectory(atPath: temp, withIntermediateDirectories: true)
            try updated.write(toFile: envPath, atomically: true, encoding: .utf8)
            return true
        } catch {
            return false
        }
    }

    /// Whether the runner's `.env` already sends its temporary files somewhere.
    nonisolated static func keepsTemporaryFiles(inRunnerAt root: String) -> Bool {
        let env = (try? String(contentsOfFile: root + "/.env", encoding: .utf8)) ?? ""
        return RunnerEnvironment.value(of: "TMPDIR", in: env) != nil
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
        if let problem = runnersFolderProblem() {
            fail(problem)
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

        AppSettings.shared.installedRoots.append(folder.path)
        if !Self.keepTemporaryFiles(inRunnerAt: folder.path) {
            step("Couldn't set its temporary folder, so its temporary files go to the startup disk")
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

    // MARK: - OrbStack

    /// Makes a new Ubuntu machine in OrbStack, named after the runner, and installs the
    /// Linux runner in it as a systemd service. The machine is only for this runner, so
    /// its jobs stay out of the Mac and out of other runners' way.
    func installInOrbStack(_ request: RunnerInstallRequest) async {
        guard !isWorking else { return }
        reset()
        isWorking = true
        defer { isWorking = false }

        guard OrbCtl.isInstalled else {
            fail("OrbStack isn't installed on this Mac.")
            return
        }
        guard let token = TokenStore.read() else {
            fail("Add a GitHub token in Settings first. Installing needs the permission Self-hosted runners: Read and write.")
            return
        }
        guard let apiBase = RunnerRegistration(name: request.name, poolName: nil, gitHubURL: request.gitHubURL).apiBaseURL else {
            fail(RunnerInstallRequest.Problem.badURL.message)
            return
        }
        let machine = OrbStack.machineName(forRunner: request.name)
        let client = GitHubClient(token: token)

        let orbStackUp = await OrbCtl.isOrbStackRunning()
        if !orbStackUp {
            step("Starting OrbStack")
            let started = await OrbCtl.startOrbStack()
            guard started.succeeded else {
                fail("OrbStack didn't start: \(Self.lastLines(started.output))")
                return
            }
        }
        let existing = await OrbCtl.machineList()
        guard OrbStack.state(ofMachine: machine, inList: existing) == .missing else {
            fail("OrbStack already has a machine named \(machine). Pick another runner name.")
            return
        }

        step("Finding the latest Linux runner")
        #if arch(arm64)
        let platform = RunnerPlatform.linuxArm64
        #else
        let platform = RunnerPlatform.linuxX64
        #endif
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

        step("Creating the Ubuntu machine \(machine)")
        let create = await OrbCtl.run(["create", "ubuntu", machine])
        guard create.succeeded else {
            fail("OrbStack couldn't create the machine: \(Self.lastLines(create.output))")
            return
        }

        step("Registering \(request.name) with \(request.scope.displayName)")
        let registration: String
        do {
            registration = try await client.runnerToken(path: request.scope.registrationTokenPath, apiBase: apiBase)
        } catch {
            await deleteMachine(machine)
            fail((error as? GitHubFailure).map { $0 == .forbidden || $0 == .notFound
                ? "The token can't register runners there. It needs Self-hosted runners: Read and write."
                : $0.message } ?? "Couldn't reach GitHub: \(error.localizedDescription)")
            return
        }

        step("Installing runner \(release.version) and its service in the machine")
        let install = await OrbCtl.script(
            OrbStack.installScript, in: machine,
            arguments: [download.url.absoluteString, download.sha256] + request.configArguments(token: registration))
        guard install.succeeded else {
            await deleteMachine(machine)
            fail("Installing in the machine failed, so the machine was deleted: \(Self.lastLines(install.output))")
            return
        }

        if !AppSettings.shared.orbMachines.contains(machine) {
            AppSettings.shared.orbMachines.append(machine)
        }
        step("Installed. Runner Keeper is watching \(request.name) in OrbStack.")
        finished = true
        Notifier.shared.post(about: "install-\(request.name)", title: "Installed \(request.name) in OrbStack")
        await RunnerMonitor.shared.check()
    }

    /// Removes an OrbStack runner's service and registration, then deletes its machine.
    private func removeFromOrbStack(_ runner: RunnerItem, machine: String) async {
        let orbStackUp = await OrbCtl.isOrbStackRunning()
        if !orbStackUp {
            step("Starting OrbStack")
            _ = await OrbCtl.startOrbStack()
        }
        let list = await OrbCtl.machineList()
        if OrbStack.state(ofMachine: machine, inList: list) != .missing,
           let registration = runner.registration, let scope = registration.scope, let apiBase = registration.apiBaseURL {
            step("Removing its registration from \(scope.displayName)")
            guard let token = TokenStore.read() else {
                fail("Add a GitHub token in Settings to remove the registration.")
                return
            }
            do {
                let removal = try await GitHubClient(token: token).runnerToken(path: scope.removeTokenPath, apiBase: apiBase)
                let remove = await OrbCtl.script(OrbStack.removeScript, in: machine, arguments: [removal])
                if !remove.succeeded {
                    fail("Removing the runner in the machine failed: \(Self.lastLines(remove.output))")
                    return
                }
            } catch {
                fail((error as? GitHubFailure).map { $0 == .forbidden || $0 == .notFound
                    ? "The token can't remove runners there. It needs Self-hosted runners: Read and write."
                    : $0.message } ?? "Couldn't reach GitHub: \(error.localizedDescription)")
                return
            }
        }
        step("Deleting the machine \(machine)")
        await deleteMachine(machine)
        AppSettings.shared.leftAlone.remove(runner.id)
        step("Removed \(runner.name).")
        finished = true
        await RunnerMonitor.shared.check()
    }

    private func deleteMachine(_ machine: String) async {
        _ = await OrbCtl.run(["delete", "-f", machine])
        AppSettings.shared.orbMachines.removeAll { $0 == machine }
    }

    // MARK: - macOS VMs

    /// Makes a new macOS VM with Tart, named after the runner, from a Cirrus Labs image with
    /// Xcode, and installs the macOS runner in it as a launchd service. The VM's disk goes in
    /// a Tart folder inside the runners folder, so it's on the same drive as the runners. A
    /// LaunchAgent keeps the VM running.
    func installInVM(_ request: RunnerInstallRequest, image: String) async {
        guard !isWorking else { return }
        reset()
        isWorking = true
        defer { isWorking = false }

        #if !arch(arm64)
        fail("macOS VMs need a Mac with Apple silicon.")
        return
        #else
        guard TartCLI.isInstalled else {
            fail("Tart isn't installed on this Mac. You can install it with Homebrew: brew install cirruslabs/cli/tart")
            return
        }
        guard let token = TokenStore.read() else {
            fail("Add a GitHub token in Settings first. Installing needs the permission Self-hosted runners: Read and write.")
            return
        }
        if let problem = runnersFolderProblem() {
            fail(problem)
            return
        }
        guard let apiBase = RunnerRegistration(name: request.name, poolName: nil, gitHubURL: request.gitHubURL).apiBaseURL else {
            fail(RunnerInstallRequest.Problem.badURL.message)
            return
        }
        let image = image.trimmingCharacters(in: .whitespaces).isEmpty ? Tart.defaultImage
            : image.trimmingCharacters(in: .whitespaces)
        let home = Tart.home(inRunnersFolder: Self.runnersFolder.path)
        let vm = TartRunnerVM(name: Tart.vmName(forRunner: request.name), home: home)
        let client = GitHubClient(token: token)

        do {
            try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        } catch {
            fail("Couldn't create the folder for VMs: \(error.localizedDescription)")
            return
        }
        guard let existing = await TartCLI.list(home: home) else {
            fail("Tart couldn't list its VMs. Check that it runs in Terminal.")
            return
        }
        guard Tart.state(ofVM: vm.name, in: existing) == .missing,
              !AppSettings.shared.tartVMs.contains(where: { $0.name == vm.name }) else {
            fail("There's already a VM named \(vm.name). Pick another runner name.")
            return
        }
        let running = await TartCLI.runningVMCount(homes: AppSettings.shared.tartVMs.map(\.home) + [home])
        guard running < Tart.maximumRunningVMs else {
            fail("macOS runs at most \(Tart.maximumRunningVMs) VMs at a time, and \(running) are running. Stop one first.")
            return
        }

        step("Finding the latest runner")
        let release: RunnerRelease
        do {
            release = try await client.latestRunnerRelease()
        } catch {
            fail("Couldn't read the latest runner release from GitHub: \(describe(error))")
            return
        }
        guard let download = release.download(for: .osxArm64) else {
            fail("Runner \(release.version) has no osx-arm64 download with a checksum, so it wasn't installed.")
            return
        }

        step("Making the VM \(vm.name) from \(image). The first time downloads the image, which can take a long while.")
        let clone = await TartCLI.run(["clone", image, vm.name], home: home)
        guard clone.succeeded else {
            fail("Tart couldn't make the VM: \(Self.lastLines(clone.output))")
            return
        }
        _ = await TartCLI.run(["set", vm.name, "--cpu", String(Tart.defaultCPUCount),
                               "--memory", String(Tart.defaultMemoryMB)], home: home)
        AppSettings.shared.tartVMs.append(vm)

        step("Starting the VM")
        let started = await TartCLI.installAgent(for: vm)
        guard started.succeeded else {
            await deleteVM(vm)
            fail("The VM didn't start, so it was deleted: \(Self.lastLines(started.output))")
            return
        }
        guard await TartCLI.waitUntilReachable(vm, seconds: 600) else {
            await deleteVM(vm)
            fail("Runner Keeper couldn't reach inside the VM, so it was deleted. The image needs the Tart Guest Agent, which Cirrus Labs' images have.")
            return
        }

        step("Registering \(request.name) with \(request.scope.displayName)")
        let registration: String
        do {
            registration = try await client.runnerToken(path: request.scope.registrationTokenPath, apiBase: apiBase)
        } catch {
            await deleteVM(vm)
            fail((error as? GitHubFailure).map { $0 == .forbidden || $0 == .notFound
                ? "The token can't register runners there. It needs Self-hosted runners: Read and write."
                : $0.message } ?? "Couldn't reach GitHub: \(error.localizedDescription)")
            return
        }

        step("Installing runner \(release.version) and its service in the VM")
        let install = await TartCLI.script(
            Tart.installScript, in: vm,
            arguments: [download.url.absoluteString, download.sha256] + request.configArguments(token: registration))
        guard install.succeeded else {
            await deleteVM(vm)
            fail("Installing in the VM failed, so the VM was deleted: \(Self.lastLines(install.output))")
            return
        }

        step("Installed. Runner Keeper is watching \(request.name) in its VM.")
        finished = true
        Notifier.shared.post(about: "install-\(request.name)", title: "Installed \(request.name) in a VM")
        await RunnerMonitor.shared.check()
        #endif
    }

    /// Removes a VM runner's service and registration, then stops and deletes its VM.
    private func removeFromVM(_ runner: RunnerItem, vm: TartRunnerVM) async {
        guard FileManager.default.fileExists(atPath: vm.home) else {
            fail("Its VM is on a drive that isn't connected. Connect the drive, then remove it again.")
            return
        }
        let list = await TartCLI.list(home: vm.home) ?? []
        if Tart.state(ofVM: vm.name, in: list) != .missing,
           let registration = runner.registration, let scope = registration.scope, let apiBase = registration.apiBaseURL {
            guard let token = TokenStore.read() else {
                fail("Add a GitHub token in Settings to remove the registration.")
                return
            }
            if Tart.state(ofVM: vm.name, in: list) != .running {
                step("Starting the VM")
                _ = await TartCLI.startAgent(for: vm)
            }
            guard await TartCLI.waitUntilReachable(vm, seconds: 300) else {
                fail("Runner Keeper couldn't reach inside the VM to remove the runner. Try again once it's running.")
                return
            }
            step("Removing its registration from \(scope.displayName)")
            do {
                let removal = try await GitHubClient(token: token).runnerToken(path: scope.removeTokenPath, apiBase: apiBase)
                let remove = await TartCLI.script(Tart.removeScript, in: vm, arguments: [removal])
                if !remove.succeeded {
                    fail("Removing the runner in the VM failed: \(Self.lastLines(remove.output))")
                    return
                }
            } catch {
                fail((error as? GitHubFailure).map { $0 == .forbidden || $0 == .notFound
                    ? "The token can't remove runners there. It needs Self-hosted runners: Read and write."
                    : $0.message } ?? "Couldn't reach GitHub: \(error.localizedDescription)")
                return
            }
        }
        step("Stopping and deleting the VM \(vm.name)")
        await deleteVM(vm)
        AppSettings.shared.leftAlone.remove(runner.id)
        step("Removed \(runner.name).")
        finished = true
        await RunnerMonitor.shared.check()
    }

    /// Stops the VM, removes its LaunchAgent and deletes it.
    private func deleteVM(_ vm: TartRunnerVM) async {
        await TartCLI.removeAgent(for: vm)
        _ = await TartCLI.run(["stop", vm.name], home: vm.home)
        _ = await TartCLI.run(["delete", vm.name], home: vm.home)
        AppSettings.shared.tartVMs.removeAll { $0 == vm }
    }

    /// Why new runners can't go in the runners folder right now, if they can't.
    private func runnersFolderProblem() -> String? {
        if let problem = RunnersLocation.problem(with: Self.runnersFolder.path) {
            return problem + " You can change the folder in Settings."
        }
        let parts = Self.runnersFolder.pathComponents
        if parts.count >= 3, parts[1] == "Volumes",
           !FileManager.default.fileExists(atPath: "/Volumes/" + parts[2]) {
            return "The drive \(parts[2]) isn't connected, so the runner can't go in \(Self.runnersFolder.path)."
        }
        return nil
    }

    // MARK: - Remove

    /// Stops and removes the service, removes the registration from GitHub, and moves the
    /// folder to the Trash (or deletes its OrbStack machine or VM). Only for runners
    /// Runner Keeper installed.
    func remove(_ runner: RunnerItem) async {
        guard !isWorking else { return }
        if let guest = runner.guest {
            switch guest {
            case .orbStack(let machine):
                guard AppSettings.shared.orbMachines.contains(machine) else { return }
                reset()
                isWorking = true
                defer { isWorking = false }
                await removeFromOrbStack(runner, machine: machine)
            case .tartVM(let vm):
                guard AppSettings.shared.tartVMs.contains(vm) else { return }
                reset()
                isWorking = true
                defer { isWorking = false }
                await removeFromVM(runner, vm: vm)
            }
            return
        }
        guard Self.manages(runner.root) else { return }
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
        AppSettings.shared.installedRoots.removeAll { $0 == root }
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
