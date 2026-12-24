import RunnerKeeperCore
import SwiftUI

/// The Install Runner window: where to register, the runner's name and labels, then
/// progress as Runner Keeper downloads, registers and installs it.
struct InstallRunnerView: View {
    let installer: RunnerInstaller
    let monitor: RunnerMonitor

    @State private var place = ""
    @State private var name = ""
    @State private var labels = ""
    @State private var group = "Default"
    @State private var problem: String?
    @State private var hasToken = TokenStore.hasToken
    @State private var target = Target.thisMac

    enum Target: Hashable {
        case thisMac
        case orbStack
    }

    var body: some View {
        Form {
            Section {
                Picker("Install on", selection: $target) {
                    Text("This Mac").tag(Target.thisMac)
                    Text("A new OrbStack Linux machine").tag(Target.orbStack)
                }
                .disabled(installer.isWorking)
                TextField("Register to", text: $place, prompt: Text("https://github.com/your-org"))
                TextField("Name", text: $name)
                TextField("Extra labels", text: $labels, prompt: Text("Comma separated, such as xcode"))
                TextField("Runner group", text: $group)
            } footer: {
                Text(target == .thisMac ? """
                The runner gets the labels self-hosted, macOS and its chip on its own. It's \
                installed in \(AppSettings.shared.runnersFolder) (you can change this in \
                Settings) as a service that starts at login, and Runner Keeper keeps it running. Your GitHub token needs the permission \
                Self-hosted runners: Read and write.
                """ : """
                Runner Keeper makes an Ubuntu machine in OrbStack named after the runner, and \
                installs the Linux runner in it as a service. It gets the labels self-hosted, \
                Linux and its chip on its own. OrbStack has to be running for it to work, and \
                Runner Keeper starts it when it isn't. Your GitHub token needs the permission \
                Self-hosted runners: Read and write.
                """)
            }

            if target == .orbStack, !OrbCtl.isInstalled {
                Text("OrbStack isn't installed on this Mac.")
                    .foregroundStyle(.secondary)
            }
            if !hasToken {
                Text("Add a GitHub token in Settings first.")
                    .foregroundStyle(.secondary)
            }
            if let problem {
                Text(problem).foregroundStyle(.red)
            }

            if !installer.steps.isEmpty {
                Section("Progress") {
                    ForEach(Array(installer.steps.enumerated()), id: \.offset) { index, step in
                        Label(step, systemImage: isDone(index) ? "checkmark.circle.fill" : "circle.dotted")
                    }
                    if let failure = installer.failure {
                        Label(failure, systemImage: "xmark.octagon.fill").foregroundStyle(.red)
                    }
                }
            }

            HStack {
                Spacer()
                if installer.isWorking { ProgressView().controlSize(.small) }
                Button("Install Runner") { install() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(installer.isWorking || !hasToken || name.isEmpty || place.isEmpty
                              || (target == .orbStack && !OrbCtl.isInstalled))
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            NSApp.activate()
            hasToken = TokenStore.hasToken
            if !installer.isWorking { installer.reset() }
            if place.isEmpty, let url = monitor.runners.compactMap(\.registration?.gitHubURL).first {
                place = url
            }
            if name.isEmpty {
                name = RunnerInstallRequest.suggestedName(fromComputerName: Host.current().localizedName ?? "")
            }
        }
    }

    private func isDone(_ index: Int) -> Bool {
        index < installer.steps.count - 1 || installer.finished
    }

    private func install() {
        do {
            let request = try RunnerInstallRequest(place: place, name: name, labels: labels, group: group)
            problem = nil
            switch target {
            case .thisMac: Task { await installer.install(request) }
            case .orbStack: Task { await installer.installInOrbStack(request) }
            }
        } catch let issue as RunnerInstallRequest.Problem {
            problem = issue.message
        } catch {
            problem = error.localizedDescription
        }
    }
}
