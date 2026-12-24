import Foundation
import Observation

/// Options shown in the menu and Settings, stored in the app's own defaults.
/// The GitHub token is in the keychain (`TokenStore`), not here.
@MainActor
@Observable
final class AppSettings {
    static let shared = AppSettings()

    /// Restart runners that stop. Each runner can also be left alone on its own.
    var autoRestart: Bool {
        didSet { defaults.set(autoRestart, forKey: Key.autoRestart) }
    }

    /// Stop the Mac from sleeping when idle, so runners stay connected. The display can still sleep.
    var keepAwake: Bool {
        didSet {
            defaults.set(keepAwake, forKey: Key.keepAwake)
            AwakeKeeper.shared.setKeepAwake(keepAwake)
        }
    }

    var notify: Bool {
        didSet {
            defaults.set(notify, forKey: Key.notify)
            if notify { Notifier.shared.requestAuthorization() }
        }
    }

    /// Seconds between checks.
    var checkInterval: Int {
        didSet { defaults.set(checkInterval, forKey: Key.checkInterval) }
    }

    /// Runner folders added by hand, for runners not installed as a service yet.
    var extraFolders: [String] {
        didSet { defaults.set(extraFolders, forKey: Key.extraFolders) }
    }

    /// Where Install Runner puts new runners on this Mac, such as a folder on an external
    /// drive, so their builds don't fill the startup disk.
    var runnersFolder: String {
        didSet { defaults.set(runnersFolder, forKey: Key.runnersFolder) }
    }

    /// The folders of runners Runner Keeper installed on this Mac, wherever they are.
    var installedRoots: [String] {
        didSet { defaults.set(installedRoots, forKey: Key.installedRoots) }
    }

    static var defaultRunnersFolder: String {
        FileManager.default.homeDirectoryForCurrentUser.path + "/Library/RunnerKeeper/Runners"
    }

    /// OrbStack machines that Runner Keeper installed a Linux runner in.
    var orbMachines: [String] {
        didSet { defaults.set(orbMachines, forKey: Key.orbMachines) }
    }

    /// macOS VMs that Runner Keeper made with Tart for a runner.
    var tartVMs: [TartRunnerVM] {
        didSet { defaults.set(try? JSONEncoder().encode(tartVMs), forKey: Key.tartVMs) }
    }

    /// Runners (by service label or folder) the person stopped or chose not to keep running.
    var leftAlone: Set<String> {
        didSet { defaults.set(Array(leftAlone).sorted(), forKey: Key.leftAlone) }
    }

    @ObservationIgnored private let defaults = UserDefaults.standard

    static let intervals = [30, 60, 120, 300]

    private enum Key {
        static let autoRestart = "autoRestart"
        static let keepAwake = "keepAwake"
        static let notify = "notify"
        static let checkInterval = "checkInterval"
        static let extraFolders = "extraFolders"
        static let leftAlone = "leftAlone"
        static let orbMachines = "orbMachines"
        static let runnersFolder = "runnersFolder"
        static let installedRoots = "installedRoots"
        static let tartVMs = "tartVMs"
    }

    private init() {
        defaults.register(defaults: [
            Key.autoRestart: true,
            Key.keepAwake: true,
            Key.notify: true,
            Key.checkInterval: 30,
        ])
        autoRestart = defaults.bool(forKey: Key.autoRestart)
        keepAwake = defaults.bool(forKey: Key.keepAwake)
        notify = defaults.bool(forKey: Key.notify)
        checkInterval = max(15, defaults.integer(forKey: Key.checkInterval))
        extraFolders = defaults.stringArray(forKey: Key.extraFolders) ?? []
        leftAlone = Set(defaults.stringArray(forKey: Key.leftAlone) ?? [])
        orbMachines = defaults.stringArray(forKey: Key.orbMachines) ?? []
        runnersFolder = defaults.string(forKey: Key.runnersFolder) ?? Self.defaultRunnersFolder
        installedRoots = defaults.stringArray(forKey: Key.installedRoots) ?? []
        tartVMs = defaults.data(forKey: Key.tartVMs)
            .flatMap { try? JSONDecoder().decode([TartRunnerVM].self, from: $0) } ?? []
    }
}

/// Keeps the Mac from idle sleep while asked to, and keeps App Nap from slowing the checks.
@MainActor
final class AwakeKeeper {
    static let shared = AwakeKeeper()

    private let napActivity = ProcessInfo.processInfo.beginActivity(
        options: .userInitiatedAllowingIdleSystemSleep,
        reason: "Watching GitHub Actions runners"
    )
    private var sleepActivity: (any NSObjectProtocol)?

    private init() {}

    var isKeepingAwake: Bool { sleepActivity != nil }

    func setKeepAwake(_ on: Bool) {
        if on, sleepActivity == nil {
            sleepActivity = ProcessInfo.processInfo.beginActivity(
                options: .idleSystemSleepDisabled,
                reason: "Keeping GitHub Actions runners online"
            )
        } else if !on, let activity = sleepActivity {
            ProcessInfo.processInfo.endActivity(activity)
            sleepActivity = nil
        }
    }
}
