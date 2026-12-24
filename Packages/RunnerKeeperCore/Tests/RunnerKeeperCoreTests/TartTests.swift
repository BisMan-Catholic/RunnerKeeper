import Foundation
import Testing
@testable import RunnerKeeperCore

struct TartTests {
    @Test func listOnlyCountsLocalVMs() {
        let output = """
        [
          {"Source": "OCI", "Name": "ghcr.io/cirruslabs/macos-tahoe-xcode:latest", "Disk": 50, "Size": 60,
           "Accessed": "2026-12-23T10:00:00Z", "Running": false, "State": "stopped"},
          {"Source": "local", "Name": "mac-build-1", "Disk": 50, "Size": 70,
           "Accessed": "2026-12-23T10:00:00Z", "Running": true, "State": "running"},
          {"Source": "local", "Name": "mac-build-2", "Disk": 50, "Size": 70,
           "Accessed": "2026-12-23T10:00:00Z", "Running": false, "State": "stopped"}
        ]
        """
        let vms = Tart.parseList(output)
        #expect(vms.map(\.name) == ["mac-build-1", "mac-build-2"])
        #expect(Tart.state(ofVM: "mac-build-1", in: vms) == .running)
        #expect(Tart.state(ofVM: "mac-build-2", in: vms) == .stopped)
        #expect(Tart.state(ofVM: "gone", in: vms) == .missing)
        #expect(Tart.parseList("tart: command failed").isEmpty)
    }

    @Test func homeAndNames() {
        #expect(Tart.home(inRunnersFolder: "/Volumes/Runners/RunnerKeeper") == "/Volumes/Runners/RunnerKeeper/.tart")
        #expect(Tart.home(inRunnersFolder: "/Volumes/Runners/") == "/Volumes/Runners/.tart")
        #expect(Tart.vmName(forRunner: "Mac Build 1") == "mac-build-1")
        #expect(Tart.launchAgentLabel(forVM: "mac-build-1") == "com.bismanautomations.runnerkeeper.vm.mac-build-1")
    }

    @Test func launchAgentKeepsTheVMRunning() throws {
        let data = try Tart.launchAgentPlist(label: "com.example.vm", tartPath: "/opt/homebrew/bin/tart",
                                             vmName: "mac-build-1", tartHome: "/Volumes/Runners/.tart",
                                             logPath: "/tmp/vm.log")
        let plist = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(plist["KeepAlive"] as? Bool == true)
        #expect(plist["RunAtLoad"] as? Bool == true)
        let arguments = try #require(plist["ProgramArguments"] as? [String])
        #expect(arguments.first == "/bin/sh")
        #expect(arguments.suffix(2) == ["/opt/homebrew/bin/tart", "mac-build-1"])
        #expect((plist["EnvironmentVariables"] as? [String: String])?["TART_HOME"] == "/Volumes/Runners/.tart")
    }

    @Test func probeReadsLaunchctl() {
        let runnerJSON = #"{"agentName": "mac-vm-1", "gitHubUrl": "https://github.com/ExampleOrg"}"#
        let launchctl = """
        gui/501/actions.runner.ExampleOrg.mac-vm-1 = {
        \tactive count = 1
        \tstate = running
        \tpid = 4242
        }
        """
        let output = """
        folder=ok
        unit=actions.runner.ExampleOrg.mac-vm-1
        credentials=yes
        runner=\(Data(runnerJSON.utf8).base64EncodedString())
        launchctl_status=0
        launchctl=\(Data(launchctl.utf8).base64EncodedString())
        listener=yes
        """
        let probe = GuestProbe.parse(output)
        #expect(probe.registration?.name == "mac-vm-1")
        #expect(probe.service == .running(pid: 4242))
        #expect(probe.listenerRunning)

        let notLoaded = GuestProbe.parse("""
        folder=ok
        unit=actions.runner.ExampleOrg.mac-vm-1
        launchctl_status=113
        launchctl=
        """)
        #expect(notLoaded.service == .notLoaded)
    }

    @Test func scriptsTakeValuesAsArguments() {
        #expect(Tart.installScript.contains(#"url="$1"; sha="$2"; shift 2"#))
        #expect(Tart.installScript.contains("shasum -a 256 -c -"))
        #expect(Tart.removeScript.contains(#"--token "$1""#))
        #expect(Tart.serviceScript.contains(#"[ "$1" = restart ]"#))
    }
}
