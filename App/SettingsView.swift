import RunnerKeeperCore
import SwiftUI

struct SettingsView: View {
    let monitor: RunnerMonitor
    @Bindable var settings: AppSettings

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
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { NSApp.activate() }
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
