import Foundation
import Testing
@testable import RunnerKeeperCore

struct RunnerServiceTests {
    // The plist the runner's svc.sh writes (actions.runner.plist.template), filled in.
    static let plist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
      <dict>
        <key>Label</key>
        <string>actions.runner.ExampleOrg.mac-mini</string>
        <key>ProgramArguments</key>
        <array>
          <string>/Users/example/actions-runner/runsvc.sh</string>
        </array>
        <key>UserName</key>
        <string>example</string>
        <key>WorkingDirectory</key>
        <string>/Users/example/actions-runner</string>
        <key>RunAtLoad</key>
        <true/>
        <key>StandardOutPath</key>
        <string>/Users/example/Library/Logs/actions.runner.ExampleOrg.mac-mini/stdout.log</string>
        <key>ProcessType</key>
        <string>Interactive</string>
        <key>SessionCreate</key>
        <true/>
      </dict>
    </plist>
    """

    @Test func readsSvcShPlist() throws {
        let service = try #require(RunnerService.parse(
            plist: Data(Self.plist.utf8), path: "/p.plist", domain: .user))
        #expect(service.label == "actions.runner.ExampleOrg.mac-mini")
        #expect(service.runnerRoot == "/Users/example/actions-runner")
        #expect(service.stdoutLog == "/Users/example/Library/Logs/actions.runner.ExampleOrg.mac-mini/stdout.log")
        #expect(service.keepAlive == false)
        #expect(service.domain == .user)
    }

    @Test func fallsBackToProgramFolder() throws {
        let text = Self.plist.replacingOccurrences(
            of: "<key>WorkingDirectory</key>\n    <string>/Users/example/actions-runner</string>", with: "")
        let service = try #require(RunnerService.parse(plist: Data(text.utf8), path: "/p.plist", domain: .user))
        #expect(service.runnerRoot == "/Users/example/actions-runner")
    }

    @Test func rejectsNonPlist() {
        #expect(RunnerService.parse(plist: Data("nope".utf8), path: "/p", domain: .user) == nil)
    }

    @Test func readsRunnerFileWithBOM() throws {
        let json = #"{"agentId": 12, "agentName": "mac-mini", "poolId": 1, "poolName": "Default", "gitHubUrl": "https://github.com/ExampleOrg", "workFolder": "_work"}"#
        let data = Data([0xEF, 0xBB, 0xBF]) + Data(json.utf8)
        let registration = try #require(RunnerRegistration.parse(data))
        #expect(registration.name == "mac-mini")
        #expect(registration.poolName == "Default")
        #expect(registration.scope == .organization("ExampleOrg"))
        #expect(registration.apiBaseURL?.absoluteString == "https://api.github.com")
        #expect(registration.isEphemeral == false)
    }

    @Test func scopes() {
        #expect(GitHubScope(gitHubURL: "https://github.com/owner/repo") == .repository(owner: "owner", name: "repo"))
        #expect(GitHubScope(gitHubURL: "https://github.com/enterprises/acme") == .enterprise("acme"))
        #expect(GitHubScope(gitHubURL: "https://github.com/ExampleOrg")?.runnersPath == "/orgs/ExampleOrg/actions/runners")
        #expect(GitHubScope(gitHubURL: "https://github.com/") == nil)
    }

    @Test func enterpriseServerAPIBase() {
        let registration = RunnerRegistration(name: "r", poolName: nil, gitHubURL: "https://git.example.com/org")
        #expect(registration.apiBaseURL?.absoluteString == "https://git.example.com/api/v3")
    }
}

struct LaunchctlTests {
    static let running = """
    gui/501/actions.runner.ExampleOrg.mac-mini = {
    \tactive count = 1
    \tpath = /Users/example/Library/LaunchAgents/actions.runner.ExampleOrg.mac-mini.plist
    \ttype = LaunchAgent
    \tstate = running

    \tprogram = /Users/example/actions-runner/runsvc.sh
    \tenvironment = {
    \t\tstate = nested-value-ignored
    \t}
    \tpid = 4321
    \tlast exit code = (never exited)
    }
    """

    @Test func running() {
        #expect(ServiceState.parse(launchctlStatus: 0, output: Self.running) == .running(pid: 4321))
    }

    @Test func stopped() {
        let text = Self.running
            .replacingOccurrences(of: "\tstate = running", with: "\tstate = not running")
            .replacingOccurrences(of: "\tpid = 4321\n", with: "")
            .replacingOccurrences(of: "(never exited)", with: "1")
        #expect(ServiceState.parse(launchctlStatus: 0, output: text) == .stopped(lastExitCode: 1))
    }

    @Test func neverRan() {
        let text = Self.running
            .replacingOccurrences(of: "\tstate = running", with: "\tstate = not running")
            .replacingOccurrences(of: "\tpid = 4321\n", with: "")
        #expect(ServiceState.parse(launchctlStatus: 0, output: text) == .stopped(lastExitCode: nil))
    }

    @Test func notLoaded() {
        #expect(ServiceState.parse(launchctlStatus: 113, output: "Could not find service") == .notLoaded)
    }
}

struct ServiceLogTests {
    @Test func listening() {
        let log = """
        Starting Runner listener with startup type: service
        Started listener process, pid: 100
        √ Connected to GitHub
        2026-12-23 14:00:00Z: Listening for Jobs
        """
        #expect(ServiceLogSummary.parse(log) == ServiceLogSummary(listening: true))
    }

    @Test func gaveUpAfterRetries() {
        let log = """
        2026-12-23 14:00:00Z: Listening for Jobs
        Runner listener exited with error code 2
        Runner listener exit with retryable error, re-launch runner in 5 seconds.
        Starting Runner listener with startup type: service
        Runner listener exited with error code 2
        Stopping the runner after 10 consecutive re-tryable failures
        """
        let summary = ServiceLogSummary.parse(log)
        #expect(summary.lastListenerExitCode == 2)
        #expect(summary.serviceGaveUp)
        #expect(!summary.listening)
    }

    @Test func sessionConflict() {
        let log = """
        Runner listener exited with error code 5
        Runner listener exit with Session Conflict error, stop the service, no retry needed.
        """
        let summary = ServiceLogSummary.parse(log)
        #expect(summary.lastListenerExitCode == 5)
        #expect(summary.serviceGaveUp)
    }

    @Test func registrationDeleted() {
        let log = "Failed to create a session. The runner registration has been deleted from the server, please re-configure."
        #expect(ServiceLogSummary.parse(log).registrationDeleted)
    }

    @Test func recoveredAfterError() {
        let log = """
        Runner listener exited with error code 2
        Starting Runner listener with startup type: service
        2026-12-23 14:05:00Z: Listening for Jobs
        """
        #expect(ServiceLogSummary.parse(log) == ServiceLogSummary(listening: true))
    }

    @Test func runningJob() throws {
        let log = """
        2026-12-23 14:00:00Z: Listening for Jobs
        2026-12-25 13:00:12Z: Running job: Build (macOS)
        """
        let summary = ServiceLogSummary.parse(log)
        #expect(summary.listening)
        let job = try #require(summary.currentJob)
        #expect(job.name == "Build (macOS)")
        #expect(job.started == Date(timeIntervalSince1970: 1_798_203_612))
    }

    @Test func finishedJob() {
        let log = """
        2026-12-23 14:00:00Z: Listening for Jobs
        2026-12-25 13:00:12Z: Running job: Build (macOS)
        2026-12-25 13:04:40Z: Job Build (macOS) completed with result: Succeeded
        """
        #expect(ServiceLogSummary.parse(log) == ServiceLogSummary(listening: true))
    }

    @Test func nextJobAfterAFinishedOne() {
        let log = """
        2026-12-25 13:00:12Z: Running job: Build
        2026-12-25 13:04:40Z: Job Build completed with result: Failed
        Running job: Test
        """
        #expect(ServiceLogSummary.parse(log).currentJob == RunningJob(name: "Test"))
    }

    @Test func jobEndsWhenTheListenerExits() {
        let log = """
        2026-12-25 13:00:12Z: Running job: Build
        Runner listener exited with error code 2
        """
        #expect(ServiceLogSummary.parse(log).currentJob == nil)
    }
}

struct MacSetupTests {
    @Test func readsPmset() {
        var setup = MacSetup()
        setup.apply(pmset: """
        System-wide power settings:
        Currently in use:
         standby              0
         Sleep On Power Button 1
         autorestart          1
         womp                 1
         sleep                0 (sleep prevented by RunnerKeeper)
         displaysleep         10
        """)
        #expect(setup.restartsAfterPowerFailure == true)
        #expect(setup.systemSleepMinutes == 0)
    }

    @Test func problems() {
        var setup = MacSetup(autoLoginUser: nil, restartsAfterPowerFailure: false)
        setup.apply(fdesetup: "FileVault is Off.")
        #expect(setup.problems.count == 2)
        setup.autoLoginUser = "example"
        setup.restartsAfterPowerFailure = true
        #expect(setup.problems.isEmpty)
        setup.apply(fdesetup: "FileVault is On.")
        #expect(setup.problems.first?.hasPrefix("FileVault") == true)
    }
}

struct GitHubRunnerTests {
    @Test func decodesAndMatchesByName() throws {
        let json = """
        {"total_count": 2, "runners": [
          {"id": 1, "name": "mac-mini", "os": "macOS", "status": "online", "busy": true, "labels": []},
          {"id": 2, "name": "intel-1", "os": "macOS", "status": "offline", "busy": false, "labels": []}
        ]}
        """
        let list = try GitHubRunnerList.decode(Data(json.utf8))
        #expect(list.status(ofRunnerNamed: "MAC-MINI") == .online(busy: true))
        #expect(list.status(ofRunnerNamed: "intel-1") == .offline)
        #expect(list.status(ofRunnerNamed: "gone") == .notRegistered)
    }

    @Test func failures() {
        #expect(GitHubFailure(statusCode: 200) == nil)
        #expect(GitHubFailure(statusCode: 401) == .unauthorized)
        #expect(GitHubFailure(statusCode: 502) == .http(502))
    }
}
