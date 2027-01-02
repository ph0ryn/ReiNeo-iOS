import ReiNeoKit
import SwiftUI

private struct SettingStepper: View {
    let title: String
    @Binding var value: Int
    let range: ClosedRange<Int>
    var suffix = ""

    var body: some View {
        // Keep the reported value visible. The first step back enters at the nearest limit.
        Stepper(
            onIncrement: value < range.upperBound ? { value = max(range.lowerBound, value + 1) } : nil,
            onDecrement: value > range.lowerBound ? { value = min(range.upperBound, value - 1) } : nil
        ) {
            LabeledContent(title, value: "\(value)\(suffix)")
        }
    }
}

struct DisplayView: View {
    @Environment(GlassesModel.self) private var model
    @State private var draft: Double?
    private var info: GlassesInfo { model.info }

    var body: some View {
        VerifiedSettings("Display & Brightness") {
            Section {
                if let auto = info.automatic, let reported = info.brightness {
                    let range = DeviceChange.brightnessRange
                    let level = min(max(reported, range.lowerBound), range.upperBound)
                    Toggle("Auto-Brightness", isOn: model.deviceSetting(auto) { .brightness(level, automatic: $0) })
                    VStack(alignment: .leading, spacing: 12) {
                        LabeledContent("Brightness", value: "\(Int(draft ?? Double(level))) / \(range.upperBound)")
                            .monospacedDigit()
                        if level != reported {
                            Text("Glasses report a level of \(reported).").font(.footnote).foregroundStyle(.secondary)
                        }
                        Slider(
                            value: Binding(get: { draft ?? Double(level) }, set: { draft = $0 }),
                            in: Double(range.lowerBound)...Double(range.upperBound), step: 1
                        ) {
                            Text("Brightness")
                        } minimumValueLabel: {
                            Image(systemName: "sun.min.fill")
                        } maximumValueLabel: {
                            Image(systemName: "sun.max.fill")
                        } onEditingChanged: { editing in
                            if !editing, let target = draft {
                                draft = nil
                                if Int(target) != reported { model.apply(.brightness(Int(target), automatic: false)) }
                            }
                        }
                        .accessibilityAdjustableAction { direction in
                            let next = reported + (direction == .increment ? 1 : -1)
                            let value = min(max(next, range.lowerBound), range.upperBound)
                            if value != reported { model.apply(.brightness(value, automatic: false)) }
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
                    SettingStepper(
                        title: "Height", value: model.deviceSetting(height, DeviceChange.displayHeight),
                        range: DeviceChange.displayHeightRange)
                    SettingStepper(
                        title: "Distance", value: model.deviceSetting(distance, DeviceChange.displayDistance),
                        range: DeviceChange.displayDistanceRange)
                }
            }
            if let seconds = info.autoLock {
                Section {
                    Picker("Auto-Lock", selection: model.deviceSetting(seconds, DeviceChange.autoLock)) {
                        if !DeviceChange.autoLockSeconds.contains(seconds) {
                            Text("Current (\(seconds) seconds)").tag(seconds).disabled(true)
                        }
                        ForEach(DeviceChange.autoLockSeconds, id: \.self) { value in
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
        0: "Ask AI", 1: "Dashboard", 2: "Focus", 3: "Voice Memo", 5: "Teleprompter", 6: "Life Log", 7: "None",
        8: "To-Dos", 9: "Conversation Assist", 11: "Office Buddy", 12: "Translation", 13: "Live Captions",
        14: "Muse",
    ]

    private static let wake = [
        0: "Off", 2: "Poker Cards", 3: "Marbles", 4: "Digital Pet", 5: "Gold Miner", 6: "Live Rewind",
    ]

    var body: some View {
        VerifiedSettings("Crown & Gestures") {
            Section("Crown") {
                if let natural = info.naturalScroll, let tap = info.doubleTap, let hold = info.longPress {
                    Toggle("Natural Scrolling", isOn: model.deviceSetting(natural, DeviceChange.naturalScroll))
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
                    Toggle("Raise to Wake", isOn: model.deviceSetting(enabled, DeviceChange.raiseToWake))
                    if enabled {
                        SettingStepper(
                            title: "Head Angle", value: model.deviceSetting(angle, DeviceChange.wakeAngle),
                            range: DeviceChange.wakeAngleRange, suffix: "°")
                    }
                    actionPicker(
                        "Crown Wake", current: wake, options: DeviceChange.crownWakeActions(for: info),
                        names: Self.wake, change: DeviceChange.crownWake)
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
                    Toggle("Head Gestures", isOn: model.deviceSetting(gestures, DeviceChange.headGestures))
                }
            }
        }
    }

    private func actionPicker(
        _ title: String, current: Int, options: [Int],
        names: [Int: String] = Self.actions, change: @escaping (Int) -> DeviceChange
    ) -> some View {
        Picker(title, selection: model.deviceSetting(current, change)) {
            if !options.contains(current) { Text("Current (\(current))").tag(current).disabled(true) }
            ForEach(options, id: \.self) { key in Text(names[key] ?? "Action \(key)").tag(key) }
        }
        .pickerStyle(.navigationLink)
    }
}
