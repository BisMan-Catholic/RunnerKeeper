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
    @State private var image = Tart.defaultImage

    enum Target: Hashable {
        case thisMac
        case orbStack
        case macVM
    }

    /// macOS VMs need Apple silicon.
    private static var canMakeVMs: Bool {
        #if arch(arm64)
        return true
        #else
        return false
        #endif
    }

    var body: some View {
        Form {
            Section {
                Picker("Install on", selection: $target) {
                    Text("This Mac").tag(Target.thisMac)
                    Text("A new OrbStack Linux machine").tag(Target.orbStack)
                    if Self.canMakeVMs {
                        Text("A new macOS VM").tag(Target.macVM)
                    }
                }
                .disabled(installer.isWorking)
                if target == .macVM {
                    TextField("VM image", text: $image)
                }
                TextField("Register to", text: $place, prompt: Text("https://github.com/your-org"))
                TextField("Name", text: $name)
                TextField("Extra labels", text: $labels, prompt: Text("Comma separated, such as xcode"))
                TextField("Runner group", text: $group)
            } footer: {
                Text(footer)
            }

            if target == .macVM, !TartCLI.isInstalled {
                Text("Tart isn't installed on this Mac. You can install it with Homebrew: brew install cirruslabs/cli/tart")
                    .foregroundStyle(.secondary)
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

            if let conflict = installer.conflict {
                Section("This name is taken") {
                    Text(conflict.message)
                    HStack {
                        Button("Pick Another Name") { installer.cancelConflict() }
                        Spacer()
                        Button(conflict.actionTitle) {
                            let request = conflict.request
                            Task { await installer.install(request, replacing: true) }
                        }
                        .keyboardShortcut(.defaultAction)
                    }
                    .disabled(installer.isWorking)
                }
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
                    .keyboardShortcut(installer.conflict == nil ? .defaultAction : nil)
                    .disabled(installer.isWorking || installer.conflict != nil || !hasToken || name.isEmpty || place.isEmpty
                              || (target == .orbStack && !OrbCtl.isInstalled)
                              || (target == .macVM && !TartCLI.isInstalled))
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

    private var footer: String {
        let token = "Your GitHub token needs the permission Self-hosted runners: Read and write."
        switch target {
        case .thisMac:
            return """
            The runner gets the labels self-hosted, macOS and its chip on its own. It's \
            installed in \(AppSettings.shared.runnersFolder) (you can change this in \
            Settings) as a service that starts at login, and Runner Keeper keeps it running. \(token)
            """
        case .orbStack:
            return """
            Runner Keeper makes an Ubuntu machine in OrbStack named after the runner, and \
            installs the Linux runner in it as a service. It gets the labels self-hosted, \
            Linux and its chip on its own. OrbStack has to be running for it to work, and \
            Runner Keeper starts it when it isn't. \(token)
            """
        case .macVM:
            return """
            Runner Keeper makes a macOS VM with Tart from the image above (macOS with Xcode, \
            about 60 GB or more), with \(Tart.defaultCPUCount) CPU cores and \
            \(Tart.defaultMemoryMB / 1024) GB of memory, and installs the runner in it as a \
            service. The VM goes in \(Tart.home(inRunnersFolder: AppSettings.shared.runnersFolder)), \
            on the same drive as your runners, and Runner Keeper keeps it running. macOS runs \
            at most two VMs at a time. Jobs in a VM keep nothing on the Mac itself. \(token)
            """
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
            case .macVM:
                let image = image
                Task { await installer.installInVM(request, image: image) }
            }
        } catch {
            // RunnerInstallRequest's init throws only RunnerInstallRequest.Problem.
            problem = error.message
        }
    }
}
