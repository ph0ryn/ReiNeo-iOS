import ReiNeoKit
import SwiftUI

struct FocusControl: View {
    @Environment(GlassesModel.self) private var model
    var compact = false

    var body: some View {
        if let enabled = model.info.focus {
            Toggle(isOn: Binding(get: { enabled }, set: { model.apply(.focus($0)) })) {
                if compact {
                    Text(enabled ? "On" : "Off")
                } else {
                    RowLabel("Focus", "moon.fill", .indigo)
                }
            }
            .accessibilityLabel("Focus")
            .disabled(!model.canEdit || !model.info.canSetFocus)
            .accessibilityIdentifier("focus-now")
        }
    }
}

struct FocusView: View {
    @Environment(GlassesModel.self) private var model

    var body: some View {
        VerifiedSettings("Focus") {
            Section {
                if model.info.focus == nil {
                    LabeledContent("Focus", value: "Not reported")
                } else {
                    FocusControl()
                }
            } footer: {
                Text("Limit interruptions on your glasses. Focus on your iPhone stays the same.")
            }
            if let schedule = model.info.focusSchedule, model.info.canSetFocus {
                FocusEditor(schedule)
            } else {
                Section {
                    Button("Refresh Settings", systemImage: "arrow.clockwise") {
                        Task { await model.runtime.refreshFocus() }
                    }
                } footer: {
                    Text("Your glasses haven’t reported a complete Focus schedule.")
                }
            }
        }
    }
}

private struct FocusEditor: View {
    @Environment(GlassesModel.self) private var model
    let schedule: FocusSchedule
    @State private var original: FocusSchedule
    @State private var draft: FocusSchedule

    init(_ schedule: FocusSchedule) {
        self.schedule = schedule
        _original = State(initialValue: schedule)
        _draft = State(initialValue: schedule)
    }

    var body: some View {
        Section {
            Toggle("Use Schedule", isOn: $draft.automatic)
                .accessibilityIdentifier("focus-automatic")
            DatePicker("From", selection: clock($draft.startMinute), displayedComponents: .hourAndMinute)
                .accessibilityIdentifier("focus-start")
            DatePicker("To", selection: clock($draft.endMinute), displayedComponents: .hourAndMinute)
                .accessibilityIdentifier("focus-end")
            LabeledContent("Repeat", value: recurrence)
        } header: {
            Text("Schedule")
        } footer: {
            if original != schedule {
                Text("The schedule changed on your glasses. Load the updated times before editing.")
            } else if !draft.isValid {
                Text("Choose different start and end times.")
            } else if draft.daysPerWeek != 7 {
                Text("Your glasses will use the same days of the week as before.")
            }
        }
        .environment(\.timeZone, .gmt)
        .disabled(original != schedule)
        .onChange(of: schedule) { _, value in
            if draft == original || draft == value { loadSchedule() }
        }
        if original != schedule {
            Button("Load Updated Schedule", action: loadSchedule)
        } else if draft != original {
            Section {
                Button("Save Schedule") { model.apply(.focusSchedule(draft, replacing: original)) }
                    .accessibilityIdentifier("save-focus")
                    .disabled(!draft.isValid)
                Button("Discard Changes", role: .cancel, action: loadSchedule)
                    .accessibilityIdentifier("discard-focus")
            }
        }
    }

    private var recurrence: String {
        switch draft.daysPerWeek {
        case 7: "Every Day"
        case 1: "Once a Week"
        default: "\(draft.daysPerWeek) Days a Week"
        }
    }

    private func loadSchedule() {
        original = schedule
        draft = schedule
    }

    // Store wall time as minutes. A fixed reference day avoids daylight saving adjustments.
    private func clock(_ minutes: Binding<Int>) -> Binding<Date> {
        Binding(
            get: { Date(timeIntervalSinceReferenceDate: Double(minutes.wrappedValue * 60)) },
            set: { value in
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = .gmt
                minutes.wrappedValue =
                    calendar.component(.hour, from: value) * 60
                    + calendar.component(.minute, from: value)
            })
    }
}
