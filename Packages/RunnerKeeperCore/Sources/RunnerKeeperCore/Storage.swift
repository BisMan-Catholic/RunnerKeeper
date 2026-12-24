import Foundation

/// The runner reads `KEY=value` lines from `.env` in its folder when it starts, and
/// passes them to every job. Runner Keeper uses it to keep a runner's temporary files on
/// the runner's own drive.
public enum RunnerEnvironment {
    /// The temporary folder Runner Keeper gives a runner, inside the runner's folder.
    public static func temporaryFolder(forRunnerAt root: String) -> String {
        root + "/_tmp"
    }

    /// The value of a key in a `.env` file, if it's set.
    public static func value(of key: String, in env: String) -> String? {
        for line in env.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix(key + "=") else { continue }
            return String(trimmed.dropFirst(key.count + 1))
        }
        return nil
    }

    /// The `.env` text with each key set to its value: replacing a line that sets it,
    /// or adding one at the end. Other lines stay as they are.
    public static func setting(_ values: [(key: String, value: String)], in env: String) -> String {
        var lines = env.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last == "" { lines.removeLast() }
        for (key, value) in values {
            let line = "\(key)=\(value)"
            if let index = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix(key + "=") }) {
                lines[index] = line
            } else {
                lines.append(line)
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

/// Free space on a drive, and when it's worth a warning.
public struct DiskSpace: Sendable, Equatable {
    public let volumeName: String
    public let isStartupDisk: Bool
    public let freeBytes: Int64

    /// Below this, Xcode builds start failing with "No space left on device".
    public static let warningBytes: Int64 = 15_000_000_000

    public init(volumeName: String, isStartupDisk: Bool, freeBytes: Int64) {
        self.volumeName = volumeName
        self.isStartupDisk = isStartupDisk
        self.freeBytes = freeBytes
    }

    public var isLow: Bool { freeBytes < Self.warningBytes }

    /// A warning for the menu, or nil when there's room.
    public var problem: String? {
        guard isLow else { return nil }
        let free = Self.text(freeBytes)
        return isStartupDisk
            ? "The startup disk has \(free) free, and builds put temporary files there"
            : "The drive \(volumeName) has \(free) free for its runners"
    }

    /// Bytes as text the way Finder counts them, such as "4.2 GB".
    public static func text(_ bytes: Int64) -> String {
        let gigabytes = Double(bytes) / 1_000_000_000
        if gigabytes >= 10 { return "\(Int(gigabytes.rounded())) GB" }
        if gigabytes >= 1 { return "\((gigabytes * 10).rounded() / 10) GB" }
        return "\(Int((Double(bytes) / 1_000_000).rounded())) MB"
    }
}

/// Whether a folder is a good place for runners.
public enum RunnersLocation {
    /// A reason not to use the folder, or nil when it's fine. A space in the path
    /// breaks some build scripts.
    public static func problem(with path: String) -> String? {
        if path.contains(" ") {
            return "The folder's path has a space in it, which breaks some build scripts. Pick or make a folder without spaces."
        }
        if !path.hasPrefix("/") {
            return "Pick a folder."
        }
        return nil
    }
}
