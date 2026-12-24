import Foundation

/// Runners in macOS virtual machines made with Tart (https://tart.run): one runner per VM,
/// in the VM user's `~/actions-runner`, installed as a launchd service with the runner's own
/// `svc.sh`. The VM's disk lives in a Tart folder (`TART_HOME`) inside the runners folder, so
/// it goes on the same drive as the other runners. Runner Keeper keeps each VM running with
/// a LaunchAgent of its own, and reaches inside with `tart exec`, which needs the Tart Guest
/// Agent that Cirrus Labs' images already have. Values go to the scripts as arguments, never
/// pasted into them.
public enum Tart {
    /// Where `tart` may be installed.
    public static let commandPaths = ["/opt/homebrew/bin/tart", "/usr/local/bin/tart"]
    /// The image new VMs are cloned from: macOS with Xcode, from Cirrus Labs.
    public static let defaultImage = "ghcr.io/cirruslabs/macos-tahoe-xcode:latest"
    /// macOS runs at most two macOS VMs at a time.
    public static let maximumRunningVMs = 2
    /// The Tart folder's name inside the runners folder. It starts with a dot, so it can't
    /// be mistaken for a runner's folder.
    public static let homeFolderName = ".tart"
    public static let defaultCPUCount = 4
    public static let defaultMemoryMB = 8192

    /// The Tart folder for VMs made while runners go in `runnersFolder`.
    public static func home(inRunnersFolder runnersFolder: String) -> String {
        (runnersFolder.hasSuffix("/") ? String(runnersFolder.dropLast()) : runnersFolder) + "/" + homeFolderName
    }

    /// The LaunchAgent that keeps a VM running.
    public static func launchAgentLabel(forVM name: String) -> String {
        "com.bismanautomations.runnerkeeper.vm." + name
    }

    /// A VM name: lower case letters, numbers and dashes.
    public static func vmName(forRunner runner: String) -> String {
        OrbStack.machineName(forRunner: runner)
    }

    /// One line of `tart list --format json`.
    public struct VM: Sendable, Equatable, Decodable {
        public let name: String
        public let running: Bool
        public let state: String
        public let source: String

        enum CodingKeys: String, CodingKey {
            case name = "Name", running = "Running", state = "State", source = "Source"
        }

        public init(name: String, running: Bool, state: String = "", source: String = "local") {
            self.name = name
            self.running = running
            self.state = state
            self.source = source
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = try container.decode(String.self, forKey: .name)
            state = try container.decodeIfPresent(String.self, forKey: .state) ?? ""
            running = try container.decodeIfPresent(Bool.self, forKey: .running) ?? (state.lowercased() == "running")
            source = try container.decodeIfPresent(String.self, forKey: .source) ?? "local"
        }
    }

    /// Reads `tart list --format json`. Only local VMs count; pulled images are listed too.
    public static func parseList(_ output: String) -> [VM] {
        guard let start = output.firstIndex(of: "["),
              let vms = try? JSONDecoder().decode([VM].self, from: Data(output[start...].utf8))
        else { return [] }
        return vms.filter { $0.source.lowercased() == "local" }
    }

    public static func state(ofVM name: String, in vms: [VM]) -> GuestState {
        guard let vm = vms.first(where: { $0.name == name }) else { return .missing }
        return vm.running ? .running : .stopped
    }

    /// The LaunchAgent's plist. It runs `tart run` with no window and starts it again if it
    /// stops. When the drive with the Tart folder isn't connected it waits instead of letting
    /// Tart make a new folder. When the agent is stopped it shuts the VM down with `tart stop`
    /// rather than killing it.
    public static func launchAgentPlist(label: String, tartPath: String, vmName: String,
                                        tartHome: String, logPath: String) throws -> Data {
        let script = #"""
        [ -d "$TART_HOME" ] || { echo "The Tart folder $TART_HOME isn't there. Is its drive connected?"; exit 1; }
        "$0" run "$1" --no-graphics &
        pid=$!
        trap '"$0" stop "$1"; wait "$pid"; exit 0' TERM
        wait "$pid"
        """#
        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": ["/bin/sh", "-c", script, tartPath, vmName],
            "EnvironmentVariables": ["TART_HOME": tartHome],
            "RunAtLoad": true,
            "KeepAlive": true,
            "ThrottleInterval": 60,
            "ExitTimeOut": 90,
            "ProcessType": "Interactive",
            "StandardOutPath": logPath,
            "StandardErrorPath": logPath,
        ]
        return try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    }

    /// Sets `HOME` if the guest agent didn't pass it, then the scripts below.
    private static let preamble = #"""
    [ -n "${HOME:-}" ] || HOME="$(dscl . -read "/Users/$(id -un)" NFSHomeDirectory | awk '{print $2}')"
    export HOME
    export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

    """#

    /// Installs the runner. Arguments: download URL, SHA-256, then `config.sh`'s arguments.
    public static let installScript = preamble + #"""
    set -eu
    url="$1"; sha="$2"; shift 2
    dir="$HOME/actions-runner"
    mkdir -p "$dir"
    cd "$dir"
    curl -fsSL -o runner.tar.gz "$url"
    echo "$sha  runner.tar.gz" | shasum -a 256 -c -
    tar xzf runner.tar.gz
    rm runner.tar.gz
    ./config.sh "$@"
    ./svc.sh install
    ./svc.sh start
    """#

    /// Reports on the runner as `key=value` lines, read by `GuestProbe.parse`.
    public static let probeScript = preamble + #"""
    dir="$HOME/actions-runner"
    if ! cd "$dir" 2>/dev/null; then echo "folder=missing"; exit 0; fi
    echo "folder=ok"
    plist="$(cat .service 2>/dev/null || true)"
    label=""
    [ -n "$plist" ] && label="$(basename "$plist" .plist)"
    echo "unit=$label"
    [ -f .credentials ] && echo "credentials=yes"
    [ -f .runner ] && echo "runner=$(base64 < .runner | tr -d '\n')"
    if [ -n "$label" ]; then
      out="$(launchctl print "gui/$(id -u)/$label" 2>&1)"
      echo "launchctl_status=$?"
      echo "launchctl=$(printf '%s' "$out" | base64 | tr -d '\n')"
      log="$(/usr/libexec/PlistBuddy -c 'Print :StandardOutPath' "$plist" 2>/dev/null || true)"
      [ -n "$log" ] && [ -f "$log" ] && echo "log=$(tail -n 300 "$log" | base64 | tr -d '\n')"
    fi
    pgrep -f "$dir/bin[^ ]*/Runner\.Listener" >/dev/null && echo "listener=yes"
    pgrep -f "$dir/bin[^ ]*/Runner\.Worker" >/dev/null && echo "worker=yes"
    exit 0
    """#

    /// Starts or restarts the runner's service. Argument: `start` or `restart`.
    public static let serviceScript = preamble + #"""
    set -eu
    cd "$HOME/actions-runner"
    plist="$(cat .service)"
    label="$(basename "$plist" .plist)"
    domain="gui/$(id -u)"
    if ! launchctl print "$domain/$label" >/dev/null 2>&1; then
      launchctl bootstrap "$domain" "$plist"
    elif [ "$1" = restart ]; then
      launchctl kickstart -k "$domain/$label"
    else
      launchctl kickstart "$domain/$label"
    fi
    """#

    /// Removes the service and the registration. Argument: a removal token.
    public static let removeScript = preamble + #"""
    set -eu
    cd "$HOME/actions-runner"
    if [ -f .service ]; then ./svc.sh uninstall; fi
    if [ -f .credentials ]; then ./config.sh remove --token "$1"; fi
    """#
}
