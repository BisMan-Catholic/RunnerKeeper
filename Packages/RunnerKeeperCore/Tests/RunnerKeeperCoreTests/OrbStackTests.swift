import Foundation
import Testing
@testable import RunnerKeeperCore

struct OrbStackTests {
    @Test func machineStates() {
        let list = """
        NAME          STATE    DISTRO  VERSION  ARCH
        build-linux   running  ubuntu  noble    arm64
        old-box       stopped  ubuntu  jammy    arm64
        """
        #expect(OrbStack.state(ofMachine: "build-linux", inList: list) == .running)
        #expect(OrbStack.state(ofMachine: "old-box", inList: list) == .stopped)
        #expect(OrbStack.state(ofMachine: "gone", inList: list) == .missing)
        #expect(OrbStack.isRunning(status: "Running\n"))
        #expect(!OrbStack.isRunning(status: "Stopped"))
    }

    @Test func machineNames() {
        #expect(OrbStack.machineName(forRunner: "Linux_Build.1") == "linux-build-1")
        #expect(OrbStack.machineName(forRunner: "__") == "runner")
    }

    @Test func probeRunning() {
        let runnerJSON = #"{"agentName": "linux-1", "gitHubUrl": "https://github.com/ExampleOrg"}"#
        let log = "Starting Runner listener with startup type: service\n2026-12-23 16:00:00Z: Listening for Jobs\n"
        let output = """
        folder=ok
        unit=actions.runner.ExampleOrg.linux-1.service
        credentials=yes
        runner=\(Data(runnerJSON.utf8).base64EncodedString())
        LoadState=loaded
        ActiveState=active
        MainPID=812
        ExecMainStatus=0
        log=\(Data(log.utf8).base64EncodedString())
        listener=yes
        """
        let probe = GuestProbe.parse(output)
        #expect(probe.folderExists)
        #expect(probe.unit == "actions.runner.ExampleOrg.linux-1.service")
        #expect(probe.registration?.name == "linux-1")
        #expect(probe.hasCredentials)
        #expect(probe.service == .running(pid: 812))
        #expect(probe.listenerRunning)
        #expect(!probe.workerRunning)
        #expect(probe.log.listening)
    }

    @Test func probeStoppedAndMissing() {
        let stopped = GuestProbe.parse("""
        folder=ok
        unit=actions.runner.ExampleOrg.linux-1.service
        LoadState=loaded
        ActiveState=failed
        MainPID=0
        ExecMainStatus=1
        """)
        #expect(stopped.service == .stopped(lastExitCode: 1))

        let missing = GuestProbe.parse("folder=missing")
        #expect(!missing.folderExists)
        #expect(missing.service == .notLoaded)
    }

    @Test func scriptsTakeValuesAsArguments() {
        #expect(OrbStack.installScript.contains(#"url="$1"; sha="$2"; shift 2"#))
        #expect(OrbStack.installScript.contains(#"sha256sum -c -"#))
        #expect(OrbStack.removeScript.contains(#"--token "$1""#))
    }
}
