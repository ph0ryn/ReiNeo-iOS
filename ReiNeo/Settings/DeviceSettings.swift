import ReiNeoKit
import SwiftUI

struct DisplayView: View {
    @Environment(GlassesModel.self) private var model
    @State private var draft: Double?
    private var info: GlassesInfo { model.info }

    var body: some View {
        VerifiedSettings("Display & Brightness") {
            Section {
                if let auto = info.automatic, let level = info.brightness {
                    SettingToggle("Auto-Brightness", value: auto) { .brightness(level, automatic: $0) }
                    VStack(alignment: .leading, spacing: 12) {
                        LabeledContent("Brightness", value: "\(Int(draft ?? Double(level))) / 34")
                            .monospacedDigit()
                        Slider(
                            value: Binding(get: { draft ?? Double(level) }, set: { draft = $0 }),
                            in: 0...34, step: 1
                        ) {
                            Text("Brightness")
                        } minimumValueLabel: {
                            Image(systemName: "sun.min.fill")
                        } maximumValueLabel: {
                            Image(systemName: "sun.max.fill")
                        } onEditingChanged: { editing in
                            if !editing, let target = draft {
                                draft = nil
                                if Int(target) != level { model.apply(.brightness(Int(target), automatic: false)) }
                            }
                        }
                        .accessibilityAdjustableAction { direction in
                            let value = direction == .increment ? min(level + 1, 34) : max(0, level - 1)
                            model.apply(.brightness(value, automatic: false))
                        }
                        .disabled(auto)
                    }
                    .padding(.vertical, 6)
                } else {
                    Text("No brightness level reported.").foregroundStyle(.secondary)
                }
            } footer: {
                if info.automatic == true { Text("Turn off Auto-Brightness to set a fixed level.") }
            }
            if let height = info.height, let distance = info.distance {
                Section("Display Position") {
                    Stepper(value: Binding(get: { height }, set: { model.apply(.displayHeight($0)) })) {
                        LabeledContent("Height", value: "\(height)")
                    }
                    Stepper(value: Binding(get: { distance }, set: { model.apply(.displayDistance($0)) })) {
                        LabeledContent("Distance", value: "\(distance)")
                    }
                }
            }
            if let seconds = info.autoLock {
                Section {
                    Picker("Auto-Lock", selection: Binding(get: { seconds }, set: { model.apply(.autoLock($0)) })) {
                        ForEach(Set([10, 15, 30, 60, 120, seconds]).sorted(), id: \.self) { value in
                            Text("\(value) seconds").tag(value)
                        }
                    }
                    .pickerStyle(.navigationLink)
                } footer: {
                    Text("The display turns off after this much time without input.")
                }
            }
        }
    }
}

struct MotionView: View {
    @Environment(GlassesModel.self) private var model
    private var info: GlassesInfo { model.info }

    private static let actions = [
        0: "Ask AI", 1: "Dashboard", 2: "Focus", 3: "Recording", 5: "Teleprompter", 6: "Life Log", 7: "None",
        8: "To-Dos", 9: "Conversation Assist", 11: "Office Buddy", 12: "Live Captions", 13: "Live Translation",
        14: "Muse",
    ]

    private static let wake = [
        0: "Off", 2: "Poker Cards", 3: "Marbles", 4: "Digital Pet", 5: "Gold Miner", 6: "Live Rewind",
    ]

    var body: some View {
        VerifiedSettings("Crown & Gestures") {
            Section("Crown") {
                if let natural = info.naturalScroll, let tap = info.doubleTap, let hold = info.longPress {
                    SettingToggle("Natural Scrolling", value: natural, change: DeviceChange.naturalScroll)
                    actionPicker(
                        "Double Tap", current: tap, options: DeviceChange.doubleTapActions,
                        change: DeviceChange.doubleTap)
                    actionPicker(
                        "Long Press", current: hold, options: DeviceChange.longPressActions,
                        change: DeviceChange.longPress)
                } else {
                    Text("Crown controls aren’t available.").foregroundStyle(.secondary)
                }
            }
            if let enabled = info.raiseToWake, let angle = info.wakeAngle, let wake = info.crownWake {
                Section {
                    SettingToggle("Raise to Wake", value: enabled, change: DeviceChange.raiseToWake)
                    if enabled {
                        Stepper(
                            value: Binding(get: { angle }, set: { model.apply(.wakeAngle($0)) }), in: 0...90,
                            step: 5
                        ) {
                            LabeledContent("Head Angle", value: "\(angle)°")
                        }
                    }
                    Picker("Crown Wake", selection: Binding(get: { wake }, set: { model.apply(.crownWake($0)) })) {
                        ForEach(DeviceChange.crownWakeActions(for: info), id: \.self) { key in
                            if let name = Self.wake[key] { Text(name).tag(key) }
                        }
                    }
                    .pickerStyle(.navigationLink)
                    if let warning = model.state.rewindCrownWarning {
                        Label {
                            Text(warning).font(.callout)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        }
                    }
                } header: {
                    Text("Wake Display")
                } footer: {
                    if wake == 6, info.supportsRewind {
                        Text(
                            "With the display off, turn the crown to read up to 15 seconds of speech captured by Life Log. Audio goes to RayNeo even when iPhone is locked. The text isn’t saved in History."
                        )
                    }
                }
            }
            if let gestures = info.headGestures {
                Section {
                    SettingToggle("Head Gestures", value: gestures, change: DeviceChange.headGestures)
                }
            }
        }
    }

    private func actionPicker(
        _ title: String, current: Int, options: [Int],
        change: @escaping (Int) -> DeviceChange
    ) -> some View {
        Picker(title, selection: Binding(get: { current }, set: { model.apply(change($0)) })) {
            if !options.contains(current) { Text("Current (\(current))").tag(current) }
            ForEach(options, id: \.self) { key in Text(Self.actions[key] ?? "Action \(key)").tag(key) }
        }
        .pickerStyle(.navigationLink)
    }
}
