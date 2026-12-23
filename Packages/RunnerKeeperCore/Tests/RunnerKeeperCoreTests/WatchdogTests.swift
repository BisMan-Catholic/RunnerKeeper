import Foundation
import Testing
@testable import RunnerKeeperCore

struct WatchdogTests {
    let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
    let registration = RunnerRegistration(name: "mac-mini", poolName: "Default", gitHubURL: "https://github.com/ExampleOrg")

    func observe(service: ServiceState = .running(pid: 1), listener: Bool = true, worker: Bool = false,
                 log: ServiceLogSummary = ServiceLogSummary(), github: GitHubRunnerStatus? = nil,
                 canControl: Bool = true) -> RunnerObservation {
        RunnerObservation(registration: registration, hasCredentials: true, service: service,
                          listenerRunning: listener, workerRunning: worker, log: log,
                          github: github, canControlService: canControl)
    }

    @Test func healthy() {
        var dog = RunnerWatchdog()
        #expect(dog.evaluate(observe(github: .online(busy: false)), at: start, autoRestart: true)
                == WatchdogDecision(health: .online))
        #expect(dog.evaluate(observe(), at: start, autoRestart: true) == WatchdogDecision(health: .online))
    }

    @Test func busyFromWorkerOrGitHub() {
        var dog = RunnerWatchdog()
        #expect(dog.evaluate(observe(worker: true), at: start, autoRestart: true).health == .busy)
        #expect(dog.evaluate(observe(github: .online(busy: true)), at: start, autoRestart: true).health == .busy)
    }

    @Test func loadsUnloadedService() {
        var dog = RunnerWatchdog()
        let decision = dog.evaluate(observe(service: .notLoaded, listener: false), at: start, autoRestart: true)
        #expect(decision.action == .load)
        #expect(decision.health.isProblem)
    }

    @Test func startsStoppedServiceAndSaysWhy() {
        var dog = RunnerWatchdog()
        let log = ServiceLogSummary(lastListenerExitCode: 2, serviceGaveUp: true)
        let decision = dog.evaluate(observe(service: .stopped(lastExitCode: 0), listener: false, log: log),
                                    at: start, autoRestart: true)
        #expect(decision.action == .start)
        #expect(decision.health.detail?.contains("retryable") == true)
    }

    @Test func waitsForListenerBeforeRestarting() {
        var dog = RunnerWatchdog()
        let o = observe(listener: false)
        #expect(dog.evaluate(o, at: start, autoRestart: true) == WatchdogDecision(health: .starting("Starting the runner")))
        #expect(dog.evaluate(o, at: start + 120, autoRestart: true).action == nil)
        #expect(dog.evaluate(o, at: start + 180, autoRestart: true).action == .restart)
    }

    @Test func restartsWhenGitHubShowsOfflineTooLong() {
        var dog = RunnerWatchdog()
        let o = observe(github: .offline)
        #expect(dog.evaluate(o, at: start, autoRestart: true).action == nil)
        #expect(dog.evaluate(o, at: start + 179, autoRestart: true).action == nil)
        #expect(dog.evaluate(o, at: start + 180, autoRestart: true).action == .restart)
    }

    @Test func givesTimeAfterWake() {
        var dog = RunnerWatchdog()
        let o = observe(github: .offline)
        _ = dog.evaluate(o, at: start, autoRestart: true)
        dog.noteWake(at: start + 100)
        // Offline since before the wake doesn't count; the clock starts after settling.
        #expect(dog.evaluate(o, at: start + 200, autoRestart: true).action == nil)
        #expect(dog.evaluate(o, at: start + 220, autoRestart: true).action == nil)
        #expect(dog.evaluate(o, at: start + 400, autoRestart: true).action == .restart)
    }

    @Test func backsOffAndPauses() {
        var dog = RunnerWatchdog()
        let down = observe(service: .stopped(lastExitCode: 1), listener: false)
        var now = start
        var restarts = 0
        // Check every 30 seconds for 45 minutes while the runner keeps failing:
        // restarts at 0, 30 s, 1.5, 3.5, 8.5 and 18.5 minutes, then a pause.
        for _ in 0 ..< 90 {
            if dog.evaluate(down, at: now, autoRestart: true).action != nil {
                dog.recordRestart(at: now)
                restarts += 1
            }
            now += 30
        }
        #expect(restarts == 6)
        if case .paused = dog.evaluate(down, at: now, autoRestart: true).health {} else {
            Issue.record("expected paused")
        }
    }

    @Test func forgetsRestartsOnceHealthy() {
        var dog = RunnerWatchdog()
        dog.recordRestart(at: start)
        dog.recordRestart(at: start + 30)
        _ = dog.evaluate(observe(), at: start + 300, autoRestart: true)
        _ = dog.evaluate(observe(), at: start + 900, autoRestart: true)
        #expect(dog.restarts.isEmpty)
    }

    @Test func noRestartWhenTurnedOff() {
        var dog = RunnerWatchdog()
        let decision = dog.evaluate(observe(service: .notLoaded, listener: false), at: start, autoRestart: false)
        #expect(decision.action == nil)
        #expect(decision.health.detail?.contains("Automatic restarts are off") == true)
    }

    @Test func systemServiceNeedsAdmin() {
        var dog = RunnerWatchdog()
        let decision = dog.evaluate(observe(service: .notLoaded, listener: false, canControl: false),
                                    at: start, autoRestart: true)
        #expect(decision.action == nil)
        if case .needsAttention = decision.health {} else { Issue.record("expected needsAttention") }
    }

    @Test func deletedRegistrationNeedsAttention() {
        var dog = RunnerWatchdog()
        let log = ServiceLogSummary(lastListenerExitCode: 1, registrationDeleted: true)
        let decision = dog.evaluate(observe(service: .stopped(lastExitCode: 0), listener: false, log: log),
                                    at: start, autoRestart: true)
        #expect(decision.action == nil)
        if case .needsAttention = decision.health {} else { Issue.record("expected needsAttention") }

        var other = RunnerWatchdog()
        let gone = other.evaluate(observe(github: .notRegistered), at: start, autoRestart: true)
        if case .needsAttention = gone.health {} else { Issue.record("expected needsAttention") }
    }

    @Test func unconfiguredFolder() {
        var dog = RunnerWatchdog()
        let o = RunnerObservation(registration: nil, hasCredentials: false, service: .notLoaded,
                                  listenerRunning: false, workerRunning: false)
        if case .needsAttention = dog.evaluate(o, at: start, autoRestart: true).health {} else {
            Issue.record("expected needsAttention")
        }
    }
}
