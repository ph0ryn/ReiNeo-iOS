import ReiNeoKit
import SwiftUI

struct ScheduleLink: View {
    var body: some View {
        NavigationLink {
            ScheduleView()
        } label: {
            RowLabel("Schedule", "calendar", .red)
        }
        .accessibilityIdentifier("schedule")
    }
}

extension GlassesModel {
    var canChooseEvents: Bool {
        connected && state.schedule.loaded && !state.schedule.busy && !state.toDos.busy
    }
}

struct ScheduleView: View {
    @Environment(GlassesModel.self) private var model
    @State private var choosing = false
    private var schedule: GlassesSchedule { model.state.schedule }

    var body: some View {
        List {
            Section {
                Button("Choose Events", systemImage: "calendar.badge.plus") { choosing = true }
                    .accessibilityIdentifier("choose-events")
                    .disabled(!model.canChooseEvents)
            } footer: {
                Text(
                    "Share selected events for today and tomorrow. iOS requires full calendar access to read events. ReiNeo won’t edit your calendar or sync it automatically."
                )
            }
            if let issue = schedule.issue {
                Label(issue, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
            } else if let count = schedule.confirmed {
                Label(count == 1 ? "1 event saved" : "\(count) events saved", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }
            Section("On Your Glasses") {
                if !model.connected {
                    Label("Connect your glasses to read the schedule.", systemImage: "eyeglasses")
                        .foregroundStyle(.secondary)
                } else if schedule.busy {
                    ProgressView("Checking your glasses…")
                } else if !schedule.loaded {
                    Button("Refresh Schedule") { refresh() }
                } else if schedule.items.isEmpty {
                    Text("No Events").foregroundStyle(.secondary)
                } else {
                    ForEach(schedule.items) { item in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(item.title ?? "Event \(item.id)")
                            if let start = item.start {
                                Text(
                                    start,
                                    format: item.allDay == true
                                        ? .dateTime.month().day() : .dateTime.month().day().hour().minute()
                                )
                                .font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            if model.connected {
                Section {
                    DashboardLink()
                } footer: {
                    Text("Add the Schedule widget to show events on the dashboard.")
                }
            }
        }
        .navigationTitle("Schedule")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if model.connected {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Refresh", systemImage: "arrow.clockwise", action: refresh).disabled(schedule.busy)
                }
            }
        }
        .onChange(of: model.connected, initial: true) { _, ready in
            if ready { refresh() } else { choosing = false }
        }
        .sheet(isPresented: $choosing) { SelectEvents(current: schedule.items) }
    }

    private func refresh() { Task { await model.runtime.loadSchedule() } }
}

struct SelectEvents: View {
    @Environment(GlassesModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @Environment(\.openURL) private var openURL
    @State private var current: [ScheduledItem]
    @State private var events: [Appointment]?
    @State private var selected: Set<UUID> = []
    @State private var includeTitles = true
    @State private var includeLocations = false
    @State private var denied = false
    @State private var error: String?
    @State private var confirm = false
    init(current: [ScheduledItem]) {
        _current = State(initialValue: current)
    }

    private var unchanged: Bool {
        model.canChooseEvents && model.state.schedule.items == current
    }

    var body: some View {
        NavigationStack {
            Group {
                if !unchanged {
                    ContentUnavailableView(
                        "Schedule Changed", systemImage: "arrow.clockwise",
                        description: Text("Close this sheet and check the current schedule before sharing."))
                } else if denied {
                    ContentUnavailableView {
                        Label("Calendar Access", systemImage: "calendar.badge.exclamationmark")
                    } description: {
                        Text("Allow full access to calendars in Settings to choose events.")
                    } actions: {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            Button("Open Settings") { openURL(url) }.buttonStyle(.glass)
                        }
                    }
                } else if let error {
                    ContentUnavailableView(
                        "Calendar Unavailable", systemImage: "calendar", description: Text(error))
                } else if let events, events.isEmpty {
                    ContentUnavailableView(
                        "No Upcoming Events", systemImage: "calendar",
                        description: Text("No events remain for today or tomorrow."))
                } else if let events {
                    choices(events)
                } else {
                    ProgressView("Reading events…")
                }
            }
            .navigationTitle("Choose Events")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Review") { confirm = true }
                        .accessibilityIdentifier("review-events")
                        .disabled(selected.isEmpty || !unchanged)
                }
            }
            .task {
                do { events = try await CalendarEvents.upcoming() } catch CalendarEvents.Failure.access {
                    denied = true
                } catch is CancellationError { return } catch {
                    self.error = "Couldn’t read events. Check Calendar access and try again."
                }
            }
            .onChange(of: scene) { _, phase in
                if phase == .background { dismiss() }
            }
            .alert(
                current.isEmpty ? "Share events with your glasses?" : "Replace the schedule on your glasses?",
                isPresented: $confirm
            ) {
                Button("Cancel", role: .cancel) {}
                Button(current.isEmpty ? "Share" : "Replace", role: current.isEmpty ? nil : .destructive) {
                    share()
                }.accessibilityIdentifier("replace-schedule")
            } message: {
                Text(confirmation)
            }
        }
    }

    private var confirmation: String {
        let old = current.count == 1 ? "1 saved event" : "\(current.count) saved events"
        let new = selected.count == 1 ? "1 selected event" : "\(selected.count) selected events"
        let action = current.isEmpty ? "Send \(new)." : "Replace \(old) with \(new)."
        let content = includeTitles ? "Titles are included." : "Titles will appear as “Busy”."
        let location = includeLocations ? "Locations are included." : "Locations are hidden."
        return "\(action) \(content) \(location) Your iPhone calendar won’t change."
    }

    private func choices(_ events: [Appointment]) -> some View {
        List {
            Section {
                Toggle("Include Titles", isOn: $includeTitles)
                Toggle("Include Locations", isOn: $includeLocations)
            } footer: {
                Text("Only selected events are sent. Hide titles to show “Busy” instead.")
            }
            Section("Today & Tomorrow") {
                ForEach(events) { event in
                    let checked = selected.contains(event.id)
                    Button {
                        if checked { selected.remove(event.id) } else { selected.insert(event.id) }
                    } label: {
                        HStack(spacing: 14) {
                            Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                                .font(.title2).foregroundStyle(checked ? Color.accentColor : .secondary)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(event.title).font(.headline).foregroundStyle(.primary)
                                if event.allDay {
                                    Text("\(event.start.formatted(date:.abbreviated,time:.omitted)) · All day")
                                } else {
                                    Text(event.start..<event.end, format: .interval.month().day().hour().minute())
                                }
                                if includeLocations && !event.location.isEmpty {
                                    Text(event.location)
                                }
                            }.font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(checked ? .isSelected : [])
                }
            }
        }
        .privacySensitive()
    }

    private func share() {
        guard unchanged, let events, !selected.isEmpty else { return }
        guard CalendarEvents.authorized else {
            self.events = nil
            denied = true
            return
        }
        let selection = events.filter { selected.contains($0.id) }
            .map { $0.forGlasses(titles: includeTitles, locations: includeLocations) }
        dismiss()
        Task { await model.runtime.replaceSchedule(selection, replacing: current) }
    }
}
