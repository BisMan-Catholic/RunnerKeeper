import Combine
import Foundation
import Observation
import Sparkle

/// Checks GitHub's latest release for a new version in the background and offers to
/// install it, with Sparkle. The release's `appcast.xml` says what the new version is.
@MainActor
@Observable
final class AppUpdater {
    static let shared = AppUpdater()

    private(set) var canCheckForUpdates = false

    @ObservationIgnored private let userDriverDelegate = UserDriverDelegate()
    @ObservationIgnored private let controller: SPUStandardUpdaterController
    @ObservationIgnored private var observation: AnyCancellable?

    private init() {
        // Debug builds don't check, so running from Xcode can't replace your work with a release.
        #if DEBUG
        let startsUpdater = false
        #else
        let startsUpdater = true
        #endif

        controller = SPUStandardUpdaterController(
            startingUpdater: startsUpdater,
            updaterDelegate: nil,
            userDriverDelegate: userDriverDelegate
        )
        automaticallyChecks = controller.updater.automaticallyChecksForUpdates
        observation = controller.updater.publisher(for: \.canCheckForUpdates)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] canCheck in
                self?.canCheckForUpdates = canCheck
            }
    }

    /// Check for a new version once a day, and offer to install it.
    var automaticallyChecks: Bool {
        didSet { controller.updater.automaticallyChecksForUpdates = automaticallyChecks }
    }

    func checkForUpdates() {
        controller.checkForUpdates(nil)
    }

    /// The running version, such as "0.2.0 (12)".
    static var versionText: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }
}

/// Sparkle asks menu bar apps to opt in to its reminders for updates found in the
/// background, because they have no Dock icon to draw attention with.
private final class UserDriverDelegate: NSObject, SPUStandardUserDriverDelegate {
    var supportsGentleScheduledUpdateReminders: Bool { true }
}
