import Foundation
import Testing
@testable import RunnerKeeperCore

struct StorageTests {
    @Test func setsAndReplacesEnvValues() {
        let env = "LANG=en_US.UTF-8\nTMPDIR=/old\n"
        let updated = RunnerEnvironment.setting([(key: "TMPDIR", value: "/Volumes/Runners/r1/_tmp")], in: env)
        #expect(updated == "LANG=en_US.UTF-8\nTMPDIR=/Volumes/Runners/r1/_tmp\n")
        #expect(RunnerEnvironment.value(of: "TMPDIR", in: updated) == "/Volumes/Runners/r1/_tmp")

        let added = RunnerEnvironment.setting([(key: "TMPDIR", value: "/t")], in: "LANG=C")
        #expect(added == "LANG=C\nTMPDIR=/t\n")
        #expect(RunnerEnvironment.setting([(key: "A", value: "1")], in: "") == "A=1\n")
        #expect(RunnerEnvironment.value(of: "TMPDIR", in: "LANG=C\n") == nil)
    }

    @Test func diskWarnings() {
        let roomy = DiskSpace(volumeName: "Macintosh HD", isStartupDisk: true, freeBytes: 80_000_000_000)
        #expect(roomy.problem == nil)
        let full = DiskSpace(volumeName: "Macintosh HD", isStartupDisk: true, freeBytes: 4_200_000_000)
        #expect(full.problem == "The startup disk has 4.2 GB free, and builds put temporary files there")
        let external = DiskSpace(volumeName: "Runners", isStartupDisk: false, freeBytes: 300_000_000)
        #expect(external.problem == "The drive Runners has 300 MB free for its runners")
        #expect(DiskSpace.text(12_400_000_000) == "12 GB")
    }

    @Test func locations() {
        #expect(RunnersLocation.problem(with: "/Volumes/Runners/RunnerKeeper") == nil)
        #expect(RunnersLocation.problem(with: "/Volumes/My Drive/Runners") != nil)
        #expect(RunnersLocation.problem(with: "relative") != nil)
    }
}
