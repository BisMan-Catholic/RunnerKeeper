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

    var body: some View {
        Form {
            Section {
                TextField("Register to", text: $place, prompt: Text("https://github.com/your-org"))
                TextField("Name", text: $name)
                TextField("Extra labels", text: $labels, prompt: Text("Comma separated, such as xcode"))
                TextField("Runner group", text: $group)
            } footer: {
                Text("""
                The runner gets the labels self-hosted, macOS and its chip on its own. It's \
                installed in ~/Library/RunnerKeeper/Runners as a service that starts at login, \
                and Runner Keeper keeps it running. Your GitHub token needs the permission \
                Self-hosted runners: Read and write.
                """)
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
                    .disabled(installer.isWorking || !hasToken || name.isEmpty || place.isEmpty)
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
            Task { await installer.install(request) }
        } catch let issue as RunnerInstallRequest.Problem {
            problem = issue.message
        } catch {
            problem = error.localizedDescription
        }
    }
}
