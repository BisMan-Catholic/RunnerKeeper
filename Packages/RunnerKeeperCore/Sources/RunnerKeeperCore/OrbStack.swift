import Foundation

/// Whether a Linux machine or a macOS VM is running, stopped or gone.
public enum GuestState: Sendable, Equatable {
    case running
    case stopped
    case missing
}

/// Runners in OrbStack Linux machines: one runner per machine, in `~/actions-runner`,
/// installed as a systemd service with the runner's own `svc.sh`. Runner Keeper runs
/// everything through OrbStack's `orbctl` command, passing values to the scripts as
/// arguments, never pasted into them.
public enum OrbStack {
    /// Where `orbctl` may be installed, after `~/.orbstack/bin/orbctl`.
    public static let commandPaths = ["/usr/local/bin/orbctl", "/opt/homebrew/bin/orbctl"]
    /// The runner's folder inside each machine.
    public static let runnerFolder = "$HOME/actions-runner"

    public typealias MachineState = GuestState

    /// Reads `orbctl list`: a header, then one line per machine whose first two columns are
    /// its name and state.
    public static func state(ofMachine name: String, inList output: String) -> MachineState {
        for line in output.split(separator: "\n") {
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count >= 2, fields[0] == name else { continue }
            return fields[1].lowercased() == "running" ? .running : .stopped
        }
        return .missing
    }

    /// Whether `orbctl status` says OrbStack itself is running.
    public static func isRunning(status output: String) -> Bool {
        output.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "running"
    }

    /// A machine name: lower case letters, numbers and dashes, as OrbStack wants.
    public static func machineName(forRunner runner: String) -> String {
        var name = ""
        for character in runner.lowercased() {
            if character.isLetter && character.isASCII || character.isNumber && character.isASCII {
                name.append(character)
            } else if !name.hasSuffix("-") {
                name.append("-")
            }
        }
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return name.isEmpty ? "runner" : String(name.prefix(60))
    }

    /// Installs the runner. Arguments: download URL, SHA-256, then `config.sh`'s arguments.
    public static let installScript = #"""
    set -eu
    url="$1"; sha="$2"; shift 2
    if ! command -v curl >/dev/null; then
      sudo apt-get update -q && sudo apt-get install -y -q curl
    fi
    dir="$HOME/actions-runner"
    mkdir -p "$dir"
    cd "$dir"
    curl -fsSL -o runner.tar.gz "$url"
    echo "$sha  runner.tar.gz" | sha256sum -c -
    tar xzf runner.tar.gz
    rm runner.tar.gz
    sudo ./bin/installdependencies.sh
    ./config.sh "$@"
    sudo ./svc.sh install "$USER"
    sudo ./svc.sh start
    """#

    /// Reports on the runner as `key=value` lines, read by `GuestProbe.parse`.
    public static let probeScript = #"""
    dir="$HOME/actions-runner"
    if ! cd "$dir" 2>/dev/null; then echo "folder=missing"; exit 0; fi
    echo "folder=ok"
    unit="$(cat .service 2>/dev/null || true)"
    echo "unit=$unit"
    [ -f .credentials ] && echo "credentials=yes"
    [ -f .runner ] && echo "runner=$(base64 -w0 .runner)"
    if [ -n "$unit" ]; then
      systemctl show "$unit" -p LoadState -p ActiveState -p MainPID -p ExecMainStatus
      echo "log=$(sudo -n journalctl -u "$unit" -n 300 --no-pager -o cat 2>/dev/null | base64 -w0)"
    fi
    pgrep -f "$dir/bin[^ ]*/Runner\.Listener" >/dev/null && echo "listener=yes"
    pgrep -f "$dir/bin[^ ]*/Runner\.Worker" >/dev/null && echo "worker=yes"
    exit 0
    """#

    /// Starts or restarts the runner's unit. Argument: `start` or `restart`.
    public static let serviceScript = #"""
    set -eu
    cd "$HOME/actions-runner"
    unit="$(cat .service)"
    sudo systemctl "$1" "$unit"
    """#

    /// Removes the service and the registration. Argument: a removal token.
    public static let removeScript = #"""
    set -eu
    cd "$HOME/actions-runner"
    if [ -f .service ]; then sudo ./svc.sh uninstall; fi
    if [ -f .credentials ]; then ./config.sh remove --token "$1"; fi
    """#
}

/// What a probe script found in a Linux machine (`OrbStack.probeScript`) or a macOS VM
/// (`Tart.probeScript`): systemd's `LoadState`/`ActiveState`/… lines, or `launchctl print`'s
/// output and status, plus the runner's files, processes and log.
public struct GuestProbe: Sendable, Equatable {
    public var folderExists = false
    public var unit: String?
    public var registration: RunnerRegistration?
    public var hasCredentials = false
    public var service: ServiceState = .notLoaded
    public var listenerRunning = false
    public var workerRunning = false
    public var log = ServiceLogSummary()

    public init() {}

    public static func parse(_ output: String) -> GuestProbe {
        var probe = GuestProbe()
        var properties: [String: String] = [:]
        for line in output.split(separator: "\n") {
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<equals])
            if properties[key] == nil { properties[key] = String(line[line.index(after: equals)...]) }
        }
        probe.folderExists = properties["folder"] == "ok"
        if let unit = properties["unit"], !unit.isEmpty { probe.unit = unit }
        probe.hasCredentials = properties["credentials"] == "yes"
        if let encoded = properties["runner"], let data = Data(base64Encoded: encoded) {
            probe.registration = RunnerRegistration.parse(data)
        }
        if let encoded = properties["log"], let data = Data(base64Encoded: encoded) {
            probe.log = ServiceLogSummary.parse(String(decoding: data, as: UTF8.self))
        }
        probe.listenerRunning = properties["listener"] == "yes"
        probe.workerRunning = properties["worker"] == "yes"

        if probe.unit != nil, let status = properties["launchctl_status"].flatMap({ Int32($0) }) {
            let output = properties["launchctl"].flatMap { Data(base64Encoded: $0) }
                .map { String(decoding: $0, as: UTF8.self) } ?? ""
            probe.service = ServiceState.parse(launchctlStatus: status, output: output)
        } else if probe.unit == nil || properties["LoadState"] == "not-found" || properties["LoadState"] == nil {
            probe.service = .notLoaded
        } else if properties["ActiveState"] == "active",
                  let pid = properties["MainPID"].flatMap({ Int32($0) }), pid > 0 {
            probe.service = .running(pid: pid)
        } else {
            probe.service = .stopped(lastExitCode: properties["ExecMainStatus"].flatMap { Int($0) })
        }
        return probe
    }
}
