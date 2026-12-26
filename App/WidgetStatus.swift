import Foundation
import RunnerKeeperCore
import WidgetKit

/// Shares each check's results with the desktop widget through the App Group container,
/// and asks the widget to redraw when what it shows has changed.
@MainActor
enum WidgetStatus {
    private static var lastPublished: WidgetSnapshot?

    static func publish(_ runners: [RunnerItem], checked: Date) {
        let snapshot = WidgetSnapshot(
            runners: runners.map { runner in
                WidgetSnapshot.Runner(id: runner.id, name: runner.name, scope: runner.scopeName,
                                      state: WidgetSnapshot.State(runner.health), job: runner.job)
            },
            checked: checked)
        guard let url = WidgetSnapshot.fileURL(), let data = try? snapshot.encoded() else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        } catch {
            return
        }
        // The widget shows when the last check ran by itself, so only a change in the
        // runners needs a redraw. That keeps within WidgetKit's reload budget.
        if !snapshot.showsSameRunners(as: lastPublished) {
            WidgetCenter.shared.reloadAllTimelines()
        }
        lastPublished = snapshot
    }
}
