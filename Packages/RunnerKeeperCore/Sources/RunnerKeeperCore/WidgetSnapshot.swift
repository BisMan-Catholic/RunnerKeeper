import Foundation

/// What the desktop widget shows: each runner's state and current job, as of the app's
/// last check. The app writes it to the App Group container after every check, and the
/// widget, which is sandboxed and can't look at the runners itself, reads it.
public struct WidgetSnapshot: Codable, Sendable, Equatable {
    public var runners: [Runner]
    /// When the app last checked the runners.
    public var checked: Date

    public init(runners: [Runner], checked: Date) {
        self.runners = runners
        self.checked = checked
    }

    public struct Runner: Codable, Sendable, Equatable, Identifiable {
        public var id: String
        public var name: String
        /// Where it's registered, such as `MyOrg`.
        public var scope: String?
        public var state: State
        /// The job it's running, when it's running one and its log named it.
        public var job: RunningJob?

        public init(id: String, name: String, scope: String? = nil, state: State, job: RunningJob? = nil) {
            self.id = id
            self.name = name
            self.scope = scope
            self.state = state
            self.job = job
        }
    }

    public enum State: String, Codable, Sendable {
        case running
        case idle
        case starting
        case offline
        case attention
        case stopped

        public init(_ health: RunnerHealth) {
            self = switch health {
            case .busy: .running
            case .online: .idle
            case .starting: .starting
            case .offline: .offline
            case .needsAttention, .paused: .attention
            case .leftStopped: .stopped
            }
        }

        public var title: String {
            switch self {
            case .running: "Running a job"
            case .idle: "Idle"
            case .starting: "Starting"
            case .offline: "Offline"
            case .attention: "Needs attention"
            case .stopped: "Stopped"
            }
        }
    }

    /// The file's name in the App Group container.
    public static let fileName = "WidgetSnapshot.json"
    /// The Info.plist key holding the App Group's identifier, which starts with the Team ID.
    public static let appGroupInfoKey = "RunnerKeeperAppGroup"

    public var runningCount: Int { runners.filter { $0.state == .running }.count }

    /// Whether the widget would show anything different, ignoring when the check ran.
    public func showsSameRunners(as other: WidgetSnapshot?) -> Bool {
        runners == other?.runners
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) -> WidgetSnapshot? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(WidgetSnapshot.self, from: data)
    }

    #if os(macOS)
    /// The snapshot's file in the App Group container, or nil when the bundle names no group.
    public static func fileURL(bundle: Bundle = .main) -> URL? {
        guard let group = bundle.object(forInfoDictionaryKey: appGroupInfoKey) as? String, !group.isEmpty,
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
        else { return nil }
        return container.appendingPathComponent(fileName)
    }
    #endif
}
