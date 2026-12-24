import Foundation
import RunnerKeeperCore

/// Runs OrbStack's `orbctl` for Runner Keeper's Linux runners.
enum OrbCtl {
    /// The `orbctl` OrbStack installed, or nil when OrbStack isn't installed.
    static var path: String? {
        let own = FileManager.default.homeDirectoryForCurrentUser.path + "/.orbstack/bin/orbctl"
        return ([own] + OrbStack.commandPaths).first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static var isInstalled: Bool { path != nil }

    static func run(_ arguments: [String]) async -> ShellResult {
        guard let path else {
            return ShellResult(status: -1, output: "OrbStack isn't installed.")
        }
        return await Shell.run(path, arguments)
    }

    /// Runs a script in a machine with bash, as the machine's default user. The values
    /// go in as the script's arguments ($1, $2, …), so nothing is pasted into the script.
    static func script(_ script: String, in machine: String, arguments: [String] = []) async -> ShellResult {
        await run(["-m", machine, "run", "--", "bash", "-c", script, "bash"] + arguments)
    }

    static func isOrbStackRunning() async -> Bool {
        OrbStack.isRunning(status: await run(["status"]).output)
    }

    /// Starts OrbStack itself if it isn't running.
    static func startOrbStack() async -> ShellResult {
        await run(["start"])
    }

    static func machineList() async -> String {
        await run(["list"]).output
    }
}
