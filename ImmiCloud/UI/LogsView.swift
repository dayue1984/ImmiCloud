import SwiftUI

struct LogsView: View {
    @Environment(AppState.self) private var appState

    @State private var filterLevel: LogEvent.LogLevel? = nil
    @State private var searchText: String = ""

    /// The filtered array is materialised only when the query, the level filter or the log
    /// buffer actually changes. It used to be recomputed inside `body`, which during a sync
    /// means once per log line — 5,000 strings lowercased per frame.
    @State private var visibleEvents: [LogEvent] = []
    @State private var recomputeTask: Task<Void, Never>?

    private func filteredEvents() -> [LogEvent] {
        let query = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        return AppLogger.shared.events.filter { event in
            if let level = filterLevel, event.level != level {
                return false
            }
            guard !query.isEmpty else { return true }
            return event.message.lowercased().contains(query) ||
                   event.category.lowercased().contains(query)
        }
    }

    private func scheduleRecompute(debounce: Bool) {
        recomputeTask?.cancel()
        recomputeTask = Task { @MainActor in
            if debounce {
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
            guard !Task.isCancelled else { return }
            visibleEvents = filteredEvents()
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Toolbar
            HStack {
                Text(T("Logs"))
                    .font(.largeTitle.bold())
                Spacer()

                // Filter by level
                Picker(T("Level"), selection: $filterLevel) {
                    Text(T("All")).tag(LogEvent.LogLevel?.none)
                    ForEach([LogEvent.LogLevel.debug, .info, .warning, .error], id: \.rawValue) { level in
                        HStack(spacing: 4) {
                            Circle()
                                .fill(colorForLevel(level))
                                .frame(width: 6, height: 6)
                            Text(T(level.rawValue.capitalized))
                        }
                        .tag(LogEvent.LogLevel?.some(level))
                    }
                }
                .frame(width: 120)
                .help(T("Filter log events by severity level"))

                TextField(T("Search..."), text: $searchText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 180)
                    .help(T("Search log messages and categories"))

                Button {
                    AppLogger.shared.exportToFile()
                } label: {
                    Label(T("Export"), systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.bordered)
                .disabled(AppLogger.shared.events.isEmpty)
                .help(T("Save all log events to a text file for sharing or debugging"))

                Button {
                    AppLogger.shared.clear()
                    AppLogger.shared.clear()
                    scheduleRecompute(debounce: false)
                } label: {
                    Label(T("Clear"), systemImage: "trash")
                }
                .buttonStyle(.bordered)
                .disabled(AppLogger.shared.events.isEmpty)
                .help(T("Remove all log events from the current session"))
            }
            .padding(24)
            .onChange(of: searchText) { _, _ in scheduleRecompute(debounce: true) }
            .onChange(of: filterLevel) { _, _ in scheduleRecompute(debounce: false) }
            // Deliberately not `onChange(of: appState.logEvents.count)`: during a sync that fires
            // for every line, creating and cancelling a debounce task thousands of times. The
            // polling loop below notices changes at most twice a second.


            Divider()

            if visibleEvents.isEmpty {
                Spacer()
                if AppLogger.shared.events.isEmpty {
                    EmptyStateView(
                        icon: "doc.text",
                        title: "No Log Events",
                        message: "Log events from sync operations will appear here."
                    )
                } else {
                    EmptyStateView(
                        icon: "magnifyingglass",
                        title: "No Matching Logs",
                        message: "Try adjusting your filter or search query."
                    )
                }
                Spacer()
            } else {
                List(visibleEvents) { event in
                    HStack(spacing: 8) {
                        Image(systemName: iconForLevel(event.level))
                            .font(.caption)
                            .foregroundStyle(colorForLevel(event.level))
                            .frame(width: 14)

                        Text(event.level.rawValue.prefix(4).uppercased())
                            .font(.caption2.monospaced().bold())
                            .foregroundStyle(colorForLevel(event.level))
                            .frame(width: 36, alignment: .leading)

                        Text(event.category)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .frame(width: 70, alignment: .leading)
                            .lineLimit(1)

                        Text(event.message)
                            .font(.caption.monospaced())
                            .lineLimit(2)
                            .textSelection(.enabled)

                        Spacer()

                        Text(event.timestamp, style: .time)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 2)
                }
                .listStyle(.plain)

                // Footer with count
                HStack {
                    Text(String(format: T("%d of %d events"), visibleEvents.count, AppLogger.shared.events.count))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Spacer()
                    if let lastEvent = visibleEvents.last {
                        Text(T("Latest:") + " " + lastEvent.timestamp.formatted(date: .omitted, time: .standard))
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 6)
            }
        }
        .task {
            scheduleRecompute(debounce: false)
            var lastCount = AppLogger.shared.events.count
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled else { return }
                if AppLogger.shared.events.count != lastCount {
                    lastCount = AppLogger.shared.events.count
                    scheduleRecompute(debounce: false)
                }
            }
        }
        .onDisappear { recomputeTask?.cancel() }
    }

    private func colorForLevel(_ level: LogEvent.LogLevel) -> Color {
        switch level {
        case .debug: return .gray
        case .info: return .blue
        case .warning: return .orange
        case .error: return .red
        }
    }

    private func iconForLevel(_ level: LogEvent.LogLevel) -> String {
        switch level {
        case .debug: return "ant"
        case .info: return "info.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.circle.fill"
        }
    }
}
