import AppKit
import Darwin
import Foundation
import RunnerKeeperCore

/// The result of running a command-line tool.
struct ShellResult: Sendable {
    let status: Int32
    let output: String

    var succeeded: Bool { status == 0 }
    var trimmedOutput: String { output.trimmingCharacters(in: .whitespacesAndNewlines) }
}

enum Shell {
    /// Runs a tool off the main thread and returns its exit status and combined output.
    /// `environment` adds to the app's own environment.
    static func run(_ executable: String, _ arguments: [String], in directory: String? = nil,
                    environment: [String: String] = [:]) async -> ShellResult {
        await Task.detached(priority: .utility) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            if let directory { process.currentDirectoryURL = URL(fileURLWithPath: directory) }
            if !environment.isEmpty {
                process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
            }
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            do {
                try process.run()
            } catch {
                return ShellResult(status: -1, output: error.localizedDescription)
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return ShellResult(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
        }.value
    }
}

/// Reads and controls runners' launchd jobs with `launchctl`.
enum Launchd {
    private static let launchctl = "/bin/launchctl"

    static func domainTarget(_ domain: ServiceDomain) -> String {
        domain == .user ? "gui/\(getuid())" : "system"
    }

    static func serviceTarget(_ service: RunnerService) -> String {
        "\(domainTarget(service.domain))/\(service.label)"
    }

    static func state(of service: RunnerService) async -> ServiceState {
        let result = await Shell.run(launchctl, ["print", serviceTarget(service)])
        return ServiceState.parse(launchctlStatus: result.status, output: result.output)
    }

    private static func arguments(for action: RestartAction, on service: RunnerService) -> [String] {
        switch action {
        case .load: ["bootstrap", domainTarget(service.domain), service.plistPath]
        case .start: ["kickstart", serviceTarget(service)]
        case .restart: ["kickstart", "-k", serviceTarget(service)]
        }
    }

    /// Loads, starts or restarts a LaunchAgent in the person's own session.
    static func perform(_ action: RestartAction, on service: RunnerService) async -> ShellResult {
        await Shell.run(launchctl, arguments(for: action, on: service))
    }

    /// Restarts a LaunchDaemon, which needs an administrator: macOS asks for a password.
    /// Only runs for a label and path made of safe characters, since they go into a shell command.
    @MainActor
    static func performAsAdministrator(_ action: RestartAction, on service: RunnerService) -> ShellResult {
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-/ "))
        let args = arguments(for: action, on: service)
        guard args.allSatisfy({ $0.unicodeScalars.allSatisfy(safe.contains) }) else {
            return ShellResult(status: -1, output: "The service's name has characters Runner Keeper won't pass to a shell.")
        }
        let command = ([launchctl] + args).map { "'\($0)'" }.joined(separator: " ")
        var error: NSDictionary?
        let script = NSAppleScript(source: "do shell script \"\(command)\" with administrator privileges")
        let output = script?.executeAndReturnError(&error).stringValue ?? ""
        if let error {
            return ShellResult(status: 1, output: error[NSAppleScript.errorMessage] as? String ?? "Couldn't restart it.")
        }
        return ShellResult(status: 0, output: output)
    }
}

/// Finds the runners' processes by their executable paths.
enum ProcessScanner {
    /// The executable path of every process whose path this user can read.
    static func executablePaths() -> [String] {
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(estimate) + 64)
        let count = pids.withUnsafeMutableBytes { buffer in
            proc_listallpids(buffer.baseAddress, Int32(buffer.count))
        }
        guard count > 0 else { return [] }

        var paths: [String] = []
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        for pid in pids.prefix(Int(count)) where pid > 0 {
            let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
            if length > 0 {
                paths.append(buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) })
            }
        }
        return paths
    }

    /// Whether `paths` has the runner's `Runner.Listener` or `Runner.Worker` from this folder.
    /// After a self-update the binaries can live in a versioned folder next to `bin`.
    static func contains(_ executable: String, under runnerRoot: String, in paths: [String]) -> Bool {
        let root = URL(fileURLWithPath: runnerRoot).resolvingSymlinksInPath().path
        return paths.contains { $0.hasPrefix(root + "/") && $0.hasSuffix("/" + executable) }
    }
}

/// Reads the Mac settings that decide whether runners come back after a restart or power cut.
enum MacSetupReader {
    static func read() async -> MacSetup {
        var setup = MacSetup()
        if let prefs = NSDictionary(contentsOfFile: "/Library/Preferences/com.apple.loginwindow.plist") {
            setup.autoLoginUser = prefs["autoLoginUser"] as? String
        } else {
            setup.autoLoginKnown = false
        }
        setup.apply(pmset: await Shell.run("/usr/bin/pmset", ["-g"]).output)
        setup.apply(fdesetup: await Shell.run("/usr/bin/fdesetup", ["status"]).output)
        return setup
    }
}

/// Reads files in a runner folder.
enum RunnerFiles {
    static func registration(in root: String) -> RunnerRegistration? {
        FileManager.default.contents(atPath: root + "/.runner").flatMap(RunnerRegistration.parse)
    }

    static func hasCredentials(in root: String) -> Bool {
        FileManager.default.fileExists(atPath: root + "/.credentials")
    }

    static func modificationDate(of path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    /// The last part of a log, enough to see the listener's recent exits.
    static func tail(of path: String, bytes: UInt64 = 64 * 1024) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > bytes ? size - bytes : 0)
        let data = (try? handle.readToEnd()) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// The runner services installed on this Mac: `svc.sh` makes LaunchAgents named
    /// `actions.runner.*`; some people make LaunchDaemons by hand.
    static func installedServices() -> [RunnerService] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let folders: [(String, ServiceDomain)] = [
            (home + "/Library/LaunchAgents", .user),
            ("/Library/LaunchAgents", .user),
            ("/Library/LaunchDaemons", .system),
        ]
        var services: [RunnerService] = []
        for (folder, domain) in folders {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
            for name in names.sorted()
            where name.hasPrefix(RunnerService.labelPrefix) && name.hasSuffix(".plist") {
                let path = folder + "/" + name
                guard let data = FileManager.default.contents(atPath: path),
                      let service = RunnerService.parse(plist: data, path: path, domain: domain),
                      !services.contains(where: { $0.label == service.label })
                else { continue }
                services.append(service)
            }
        }
        return services
    }
}
