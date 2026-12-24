import Foundation
import RunnerKeeperCore

/// A macOS VM that Runner Keeper made with Tart for a runner, and the Tart folder it's in.
struct TartRunnerVM: Codable, Hashable, Sendable {
    let name: String
    let home: String
}

/// Runs Tart's `tart` command, and the LaunchAgents that keep Runner Keeper's VMs running.
enum TartCLI {
    /// The `tart` Homebrew installed, or nil when Tart isn't installed.
    static var path: String? {
        Tart.commandPaths.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static var isInstalled: Bool { path != nil }

    /// Runs `tart` with its folder set to `home`, or Tart's own default folder when nil.
    static func run(_ arguments: [String], home: String?) async -> ShellResult {
        guard let path else {
            return ShellResult(status: -1, output: "Tart isn't installed.")
        }
        return await Shell.run(path, arguments, environment: home.map { ["TART_HOME": $0] } ?? [:])
    }

    /// The VMs in a Tart folder, or nil when they couldn't be listed.
    static func list(home: String?) async -> [Tart.VM]? {
        let result = await run(["list", "--format", "json"], home: home)
        guard result.succeeded else { return nil }
        return Tart.parseList(result.output)
    }

    /// Runs a script in a running VM with bash, as the VM's user, through the Tart Guest
    /// Agent. The values go in as the script's arguments ($1, $2, …).
    static func script(_ script: String, in vm: TartRunnerVM, arguments: [String] = []) async -> ShellResult {
        await run(["exec", vm.name, "/bin/bash", "-c", script, "bash"] + arguments, home: vm.home)
    }

    /// Whether `tart exec` can reach inside the VM yet.
    static func canReach(_ vm: TartRunnerVM) async -> Bool {
        await run(["exec", vm.name, "/usr/bin/true"], home: vm.home).succeeded
    }

    /// Waits for the VM's guest agent to answer, up to `seconds`.
    static func waitUntilReachable(_ vm: TartRunnerVM, seconds: Int) async -> Bool {
        let deadline = Date().addingTimeInterval(TimeInterval(seconds))
        while Date() < deadline {
            if await canReach(vm) { return true }
            try? await Task.sleep(for: .seconds(5))
        }
        return false
    }

    /// How many macOS VMs are running, in these Tart folders and Tart's own default one.
    static func runningVMCount(homes: [String]) async -> Int {
        var count = 0
        let homesToCheck: [String?] = [nil] + Set(homes).sorted().map { $0 }
        for home in homesToCheck {
            if let home, !FileManager.default.fileExists(atPath: home) { continue }
            let vms = await list(home: home) ?? []
            count += vms.filter(\.running).count
        }
        return count
    }

    // MARK: - The LaunchAgent that keeps a VM running

    static func agentTarget(_ vm: TartRunnerVM) -> String {
        "gui/\(getuid())/" + Tart.launchAgentLabel(forVM: vm.name)
    }

    static func agentPlistPath(_ vm: TartRunnerVM) -> String {
        FileManager.default.homeDirectoryForCurrentUser.path
            + "/Library/LaunchAgents/" + Tart.launchAgentLabel(forVM: vm.name) + ".plist"
    }

    static func logPath(_ vm: TartRunnerVM) -> String {
        FileManager.default.homeDirectoryForCurrentUser.path + "/Library/Logs/RunnerKeeper/" + vm.name + ".log"
    }

    /// Writes the VM's LaunchAgent and loads it, which starts the VM.
    static func installAgent(for vm: TartRunnerVM) async -> ShellResult {
        guard let path else { return ShellResult(status: -1, output: "Tart isn't installed.") }
        let plistPath = agentPlistPath(vm)
        do {
            let data = try Tart.launchAgentPlist(label: Tart.launchAgentLabel(forVM: vm.name), tartPath: path,
                                                 vmName: vm.name, tartHome: vm.home, logPath: logPath(vm))
            try FileManager.default.createDirectory(atPath: (plistPath as NSString).deletingLastPathComponent,
                                                    withIntermediateDirectories: true)
            try FileManager.default.createDirectory(atPath: (logPath(vm) as NSString).deletingLastPathComponent,
                                                    withIntermediateDirectories: true)
            try data.write(to: URL(fileURLWithPath: plistPath), options: .atomic)
        } catch {
            return ShellResult(status: -1, output: error.localizedDescription)
        }
        return await startAgent(for: vm)
    }

    static func agentState(for vm: TartRunnerVM) async -> ServiceState {
        let result = await Shell.run("/bin/launchctl", ["print", agentTarget(vm)])
        return ServiceState.parse(launchctlStatus: result.status, output: result.output)
    }

    /// Loads the agent if it isn't loaded, otherwise starts it again (`restart` stops the
    /// VM first).
    static func startAgent(for vm: TartRunnerVM, restart: Bool = false) async -> ShellResult {
        switch await agentState(for: vm) {
        case .notLoaded:
            return await Shell.run("/bin/launchctl", ["bootstrap", "gui/\(getuid())", agentPlistPath(vm)])
        case .stopped:
            return await Shell.run("/bin/launchctl", ["kickstart", agentTarget(vm)])
        case .running:
            guard restart else { return ShellResult(status: 0, output: "") }
            return await Shell.run("/bin/launchctl", ["kickstart", "-k", agentTarget(vm)])
        }
    }

    /// Unloads the agent, which shuts the VM down, and leaves it unloaded.
    static func stopAgent(for vm: TartRunnerVM) async -> ShellResult {
        guard await agentState(for: vm) != .notLoaded else { return ShellResult(status: 0, output: "") }
        return await Shell.run("/bin/launchctl", ["bootout", agentTarget(vm)])
    }

    /// Unloads the agent and deletes its plist.
    static func removeAgent(for vm: TartRunnerVM) async {
        _ = await stopAgent(for: vm)
        try? FileManager.default.removeItem(atPath: agentPlistPath(vm))
    }
}
