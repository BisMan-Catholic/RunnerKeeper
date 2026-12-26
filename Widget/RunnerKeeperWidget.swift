import RunnerKeeperCore
import SwiftUI
import WidgetKit

@main
struct RunnerKeeperWidgets: WidgetBundle {
    var body: some Widget {
        RunnersWidget()
    }
}

/// Each runner's state and, for a runner that's running a job, the job's name and how long
/// it has been running. Reads the status Runner Keeper writes after every check.
struct RunnersWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "Runners", provider: RunnersProvider()) { entry in
            RunnersView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Runners")
        .description("What each self-hosted runner is doing right now.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

struct RunnersEntry: TimelineEntry {
    let date: Date
    /// Nil when Runner Keeper hasn't written its status yet.
    let snapshot: WidgetSnapshot?

    static let preview = RunnersEntry(date: .now, snapshot: WidgetSnapshot(runners: [
        .init(id: "1", name: "mac-arm64", scope: "Example", state: .running,
              job: RunningJob(name: "Build (macOS)", started: .now.addingTimeInterval(-260))),
        .init(id: "2", name: "mac-x64", scope: "Example", state: .idle),
        .init(id: "3", name: "linux-x64", scope: "Example", state: .offline),
    ], checked: .now))
}

struct RunnersProvider: TimelineProvider {
    func placeholder(in context: Context) -> RunnersEntry { .preview }

    func getSnapshot(in context: Context, completion: @escaping (RunnersEntry) -> Void) {
        completion(context.isPreview ? .preview : Self.current())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<RunnersEntry>) -> Void) {
        // Runner Keeper asks for a redraw whenever a runner changes. Reading again every
        // 15 minutes as well keeps "Checked … ago" honest if the app has quit.
        completion(Timeline(entries: [Self.current()], policy: .after(.now.addingTimeInterval(15 * 60))))
    }

    static func current() -> RunnersEntry {
        let snapshot = WidgetSnapshot.fileURL()
            .flatMap { try? Data(contentsOf: $0) }
            .flatMap(WidgetSnapshot.decode)
        return RunnersEntry(date: .now, snapshot: snapshot)
    }
}

struct RunnersView: View {
    let entry: RunnersEntry
    @Environment(\.widgetFamily) private var family

    private var rowLimit: Int {
        switch family {
        case .systemSmall: 2
        case .systemMedium: 3
        default: 7
        }
    }

    var body: some View {
        if let snapshot = entry.snapshot {
            VStack(alignment: .leading, spacing: family == .systemSmall ? 6 : 8) {
                header(snapshot)
                if snapshot.runners.isEmpty {
                    Spacer()
                    Text("No runners yet")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(ordered(snapshot.runners).prefix(rowLimit)) { runner in
                        RunnerRow(runner: runner, compact: family == .systemSmall)
                    }
                    if snapshot.runners.count > rowLimit {
                        Text("\(snapshot.runners.count - rowLimit) more")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                Text("Checked \(snapshot.checked, style: .relative) ago")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Label("Runners", systemImage: "server.rack")
                    .font(.headline)
                Spacer()
                Text("Open Runner Keeper to see your runners here.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func header(_ snapshot: WidgetSnapshot) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "server.rack")
            Text(family == .systemSmall ? "Runners" : "Runners · \(snapshot.runningCount) running a job")
                .lineLimit(1)
        }
        .font(.subheadline.weight(.semibold))
    }

    /// Runners running a job first, then problems, so the small sizes show what matters.
    private func ordered(_ runners: [WidgetSnapshot.Runner]) -> [WidgetSnapshot.Runner] {
        func rank(_ state: WidgetSnapshot.State) -> Int {
            switch state {
            case .running: 0
            case .offline, .attention: 1
            case .starting: 2
            case .idle: 3
            case .stopped: 4
            }
        }
        return runners.enumerated()
            .sorted { (rank($0.element.state), $0.offset) < (rank($1.element.state), $1.offset) }
            .map(\.element)
    }
}

struct RunnerRow: View {
    let runner: WidgetSnapshot.Runner
    let compact: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(runner.name)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Text(runner.job?.name ?? runner.state.title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if !compact, let started = runner.job?.started {
                Text(started, style: .timer)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 60, alignment: .trailing)
            }
        }
    }

    private var color: Color {
        switch runner.state {
        case .running: .blue
        case .idle: .green
        case .starting: .yellow
        case .offline, .attention: .red
        case .stopped: .gray
        }
    }
}

#Preview(as: .systemMedium) {
    RunnersWidget()
} timeline: {
    RunnersEntry.preview
}
