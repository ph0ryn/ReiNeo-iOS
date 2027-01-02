import ReiNeoKit
import SwiftUI

struct ScheduleView: View {
    @Environment(GlassesModel.self) private var model
    @State private var editing = false
    private var schedule: GlassesSchedule { model.state.schedule }

    var body: some View {
        List {
            Section {
                Toggle(
                    "Sync Calendars",
                    isOn: Binding(
                        get: { schedule.settings != nil },
                        set: { enabled in
                            if enabled {
                                editing = true
                            } else {
                                Task { await model.runtime.setCalendarSync(nil) }
                            }
                        })
                )
                .accessibilityIdentifier("sync-calendars")
                .disabled(!model.connected && schedule.settings == nil)

                if let settings = schedule.settings {
                    Button { editing = true } label: {
                        LabeledContent("Calendars", value: "\(settings.calendarIDs.count) selected")
                    }
                    .accessibilityIdentifier("edit-calendars")
                    .disabled(!model.connected)
                }
            } footer: {
                if schedule.settings == nil {
                    Text("Choose iPhone calendars to automatically sync ongoing and upcoming events through tomorrow. iOS requires full calendar access.")
                } else {
                    Text("Events through tomorrow sync automatically. Turning off sync leaves the last schedule on your glasses.")
                }
            }

            if let issue = schedule.calendarIssue {
                Section {
                    Label(issue.localizedDescription, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                    if issue == .access { CalendarSettingsButton() }
                }
            } else if let issue = schedule.issue {
                Label(issue, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
            } else if schedule.readingCalendar {
                ProgressView("Reading calendars…")
            } else if let count = schedule.confirmed, !schedule.busy {
                Label(count == 1 ? "1 event synced" : "\(count) events synced", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }

            if model.connected {
                Section("On Your Glasses") {
                    if schedule.busy {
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
                            .privacySensitive()
                        }
                    }
                }
            }
        }
        .navigationTitle("Schedule")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if model.connected {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Refresh", systemImage: "arrow.clockwise", action: refresh)
                        .disabled(schedule.busy || schedule.readingCalendar)
                }
            }
        }
        .onChange(of: model.connected, initial: true) { _, ready in
            if !ready { editing = false }
            Task { await model.runtime.showSchedule(ready) }
        }
        .onDisappear { Task { await model.runtime.showSchedule(false) } }
        .sheet(isPresented: $editing) { CalendarSelectionView(settings: schedule.settings) }
    }

    private func refresh() { Task { await model.runtime.refreshSchedule() } }
}

private struct CalendarSelectionView: View {
    @Environment(GlassesModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var settings: CalendarSyncSettings
    @State private var calendars: [EventCalendar]?
    @State private var issue: CalendarIssue?
    @State private var missing = false

    init(settings: CalendarSyncSettings?) {
        _settings = State(initialValue: settings ?? CalendarSyncSettings())
    }

    var body: some View {
        NavigationStack {
            Group {
                if let issue {
                    ContentUnavailableView {
                        Label("Calendar Access", systemImage: "calendar.badge.exclamationmark")
                    } description: {
                        Text(issue.localizedDescription)
                    } actions: {
                        if issue == .access {
                            CalendarSettingsButton()
                        } else {
                            Button("Try Again") { Task { await load() } }
                        }
                    }
                } else if let calendars, calendars.isEmpty {
                    ContentUnavailableView(
                        "No Calendars", systemImage: "calendar",
                        description: Text("Add a calendar to your iPhone, then open Calendars again."))
                } else if let calendars {
                    choices(calendars)
                } else {
                    ProgressView("Loading calendars…")
                }
            }
            .navigationTitle("Calendars")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(model.state.schedule.settings == nil ? "Start Sync" : "Save") {
                        Task {
                            await model.runtime.setCalendarSync(settings)
                            dismiss()
                        }
                    }
                    .disabled(calendars == nil || settings.calendarIDs.isEmpty || !model.connected)
                }
            }
            .task { await load() }
            .onChange(of: scene) { _, phase in
                if phase == .active && issue == .access { Task { await load() } }
            }
        }
    }

    private func choices(_ calendars: [EventCalendar]) -> some View {
        Form {
            Section {
                Text(
                    "Sync replaces the schedule on your glasses, even when there are no events. ReiNeo won’t edit your iPhone calendars."
                )
                .font(.footnote).foregroundStyle(.secondary)
                Toggle("Include Titles", isOn: $settings.includeTitles)
                Toggle("Include Locations", isOn: $settings.includeLocations)
            } footer: {
                Text("Turn off titles to show “Busy” on your glasses.")
            }
            Section {
                ForEach(calendars) { calendar in
                    Toggle(
                        isOn: Binding(
                            get: { settings.calendarIDs.contains(calendar.id) },
                            set: { selected in
                                if selected {
                                    settings.calendarIDs.insert(calendar.id)
                                } else {
                                    settings.calendarIDs.remove(calendar.id)
                                }
                            })
                    ) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(calendar.title)
                            Text(calendar.account).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                }
            } header: {
                Text("iPhone Calendars")
            } footer: {
                if missing { Text("Some calendars are unavailable. Saving will sync only the calendars selected here.") }
            }
        }
        .privacySensitive()
    }

    private func load() async {
        issue = nil
        do {
            let available = try await model.runtime.calendarsForSync()
            let ids = Set(available.map(\.id))
            missing = !settings.calendarIDs.isSubset(of: ids)
            settings.calendarIDs.formIntersection(ids)
            calendars = available
        } catch is CancellationError {
            return
        } catch {
            issue = error as? CalendarIssue ?? .unavailable
        }
    }
}

private struct CalendarSettingsButton: View {
    @Environment(\.openURL) private var openURL
    var body: some View {
        Button("Open Settings") {
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        }
    }
}
