import RunnerKeeperCore
import SwiftUI

struct SettingsView: View {
    let monitor: RunnerMonitor
    @Bindable var settings: AppSettings
    @Bindable private var updater = AppUpdater.shared

    @State private var token = ""
    @State private var hasToken = TokenStore.hasToken
    @State private var tokenMessage: String?

    var body: some View {
        Form {
            Section {
                if hasToken {
                    LabeledContent("Token", value: "Saved in your keychain")
                    HStack {
                        Button("Check Token") { Task { await checkToken() } }
                        Button("Remove Token", role: .destructive) {
                            TokenStore.delete()
                            hasToken = false
                            tokenMessage = nil
                            Task { await monitor.check() }
                        }
                    }
                } else {
                    SecureField("Token", text: $token)
                    Button("Save Token") {
                        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        hasToken = TokenStore.save(trimmed)
                        token = ""
                        tokenMessage = hasToken ? nil : "Couldn't save the token in your keychain."
                        if hasToken { Task { await checkToken() } }
                    }
                    .disabled(token.isEmpty)
                }
                if let tokenMessage {
                    Text(tokenMessage).foregroundStyle(.secondary)
                }
            } header: {
                Text("GitHub (optional)")
            } footer: {
                Text("""
                With a token, Runner Keeper also asks GitHub whether each runner is online, and \
                restarts one that's running on this Mac but offline on GitHub. Use a fine-grained \
                token with the organization permission Self-hosted runners: Read, or Read and \
                write to install and remove runners from Runner Keeper (for a repository's \
                runners, Administration). The token stays in your keychain and is only sent to GitHub.
                """)
            }

            Section {
                LabeledContent("Install new runners in") {
                    Text(settings.runnersFolder).lineLimit(1).truncationMode(.middle)
                }
                if let problem = RunnersLocation.problem(with: settings.runnersFolder) {
                    Text(problem).foregroundStyle(.red)
                }
                HStack {
                    Button("Choose Folder…") { chooseRunnersFolder() }
                    if settings.runnersFolder != AppSettings.defaultRunnersFolder {
                        Button("Use the Default") { settings.runnersFolder = AppSettings.defaultRunnersFolder }
                    }
                }
            } header: {
                Text("Where runners go")
            } footer: {
                Text("""
                Pick a folder on an external drive to keep runners off the startup disk. Each \
                runner's work, Xcode's build files and its temporary files go in its own folder. \
                Simulators and Xcode itself stay on the startup disk. Runners already installed \
                stay where they are.
                """)
            }

            Section("Checking") {
                Picker("Check runners every", selection: $settings.checkInterval) {
                    ForEach(AppSettings.intervals, id: \.self) { seconds in
                        Text(seconds < 60 ? "\(seconds) seconds" : "\(seconds / 60) min").tag(seconds)
                    }
                }
                .onChange(of: settings.checkInterval) { monitor.restartLoop() }
            }

            Section {
                if settings.extraFolders.isEmpty {
                    Text("None. Runners installed as a service are found by themselves.")
                        .foregroundStyle(.secondary)
                }
                ForEach(settings.extraFolders, id: \.self) { folder in
                    HStack {
                        Text(folder).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Remove") { monitor.removeFolder(folder) }
                    }
                }
                Button("Add Runner Folder…") { monitor.addFolder() }
            } header: {
                Text("Runner folders added by hand")
            }

            Section("Updates") {
                LabeledContent("Version", value: AppUpdater.versionText)
                Toggle("Check for updates automatically", isOn: $updater.automaticallyChecks)
                Button("Check for Updates…") { updater.checkForUpdates() }
                    .disabled(!updater.canCheckForUpdates)
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { NSApp.activate() }
    }

    private func chooseRunnersFolder() {
        NSApp.activate()
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Choose where Install Runner puts new runners, such as a folder on an external drive."
        panel.prompt = "Use This Folder"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        settings.runnersFolder = url.path
    }

    private func checkToken() async {
        tokenMessage = "Checking…"
        await monitor.check()
        if let error = monitor.githubError {
            tokenMessage = error
        } else if monitor.runners.isEmpty {
            tokenMessage = "Saved. There are no runners on this Mac to check it with yet."
        } else {
            tokenMessage = "GitHub accepted the token."
        }
    }
}
