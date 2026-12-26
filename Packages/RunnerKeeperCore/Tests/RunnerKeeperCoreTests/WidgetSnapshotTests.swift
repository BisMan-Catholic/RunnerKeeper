import Foundation
import Testing
@testable import RunnerKeeperCore

struct WidgetSnapshotTests {
    static let snapshot = WidgetSnapshot(runners: [
        .init(id: "a", name: "mac-arm64", scope: "ExampleOrg", state: .running,
              job: RunningJob(name: "Build", started: Date(timeIntervalSince1970: 1_798_203_612))),
        .init(id: "b", name: "linux-x64", state: .idle),
    ], checked: Date(timeIntervalSince1970: 1_798_203_700))

    @Test func roundTrip() throws {
        let data = try Self.snapshot.encoded()
        #expect(WidgetSnapshot.decode(data) == Self.snapshot)
    }

    @Test func states() {
        #expect(WidgetSnapshot.State(.busy) == .running)
        #expect(WidgetSnapshot.State(.online) == .idle)
        #expect(WidgetSnapshot.State(.paused("x")) == .attention)
        #expect(WidgetSnapshot.State(.leftStopped) == .stopped)
        #expect(Self.snapshot.runningCount == 1)
    }

    @Test func ignoresCheckTime() {
        var later = Self.snapshot
        later.checked = later.checked.addingTimeInterval(30)
        #expect(later.showsSameRunners(as: Self.snapshot))
        later.runners[1].state = .offline
        #expect(!later.showsSameRunners(as: Self.snapshot))
        #expect(!later.showsSameRunners(as: nil))
    }
}
