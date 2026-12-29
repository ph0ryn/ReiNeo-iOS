import ReiNeoKit
import SwiftUI

struct ChargingCaseView: View {
    @Environment(GlassesModel.self) private var model
    private var box: ChargingCase { model.info.chargingCase }

    var body: some View {
        List {
            if model.connected {
                Section {
                    if let level = box.battery {
                        VStack(spacing: 10) {
                            LabeledContent("Battery", value: "\(level)%")
                            ProgressView(value: Double(level), total: 100)
                                .tint(level <= 10 ? .red : level <= 20 ? .orange : .green)
                                .accessibilityHidden(true)
                        }
                        .padding(.vertical, 6)
                    }
                    if let charging = box.charging {
                        LabeledContent("Power", value: charging ? "Charging" : "Not charging")
                    }
                    if let inside = box.containsGlasses {
                        LabeledContent("Glasses", value: inside ? "In case" : "Out of case")
                    }
                    if let open = box.open { LabeledContent("Lid", value: open ? "Open" : "Closed") }
                    if let version = box.firmware { LabeledContent("Firmware", value: version) }
                } footer: {
                    if let received = box.received {
                        Text("Last report \(received.formatted(date: .abbreviated, time: .standard))")
                    } else {
                        Text(
                            "Your glasses haven’t reported the case battery or charging status during this connection."
                        )
                    }
                }
                if box.temperature != nil || box.millivolts != nil || box.history?.cycles != nil {
                    Section("Measurements") {
                        if let value = box.temperature {
                            LabeledContent("Temperature", value: temperature(value))
                        }
                        if let voltage = box.millivolts {
                            LabeledContent("Voltage", value: "\(voltage) mV")
                        }
                        if let cycles = box.history?.cycles {
                            LabeledContent("Charge Cycles", value: cycles.formatted())
                        }
                    }
                }
                if let history = box.history {
                    let events = history.events
                    Section {
                        ForEach(events) { event in
                            eventRow(event)
                        }
                        if events.isEmpty { Text("No readable events").foregroundStyle(.secondary) }
                    } header: {
                        Text("Reported Events")
                    } footer: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("These are past events reported by this case during the current connection.")
                            if history.excluded > 0 {
                                Text("Unreadable entries excluded · \(history.excluded)")
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Charging Case")
        .navigationBarTitleDisplayMode(.inline)
        .overlay {
            if !model.connected { ContentUnavailableView("Glasses Disconnected", systemImage: "eyeglasses") }
        }
    }

    private func temperature(_ value: Int) -> String {
        Measurement(value: Double(value) / 10, unit: UnitTemperature.celsius).formatted(
            .measurement(
                width: .abbreviated, usage: .weather, hidesScaleName: false,
                numberFormatStyle: .number.precision(.fractionLength(1))))
    }

    private func eventRow(_ event: ChargingCase.Event) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            switch event.measurement {
            case .temperature(let value):
                LabeledContent("High Temperature", value: temperature(value))
            case .voltage(let value):
                LabeledContent("Overvoltage", value: "\(value) mV")
            }
            if let date = event.date { Text(date.formatted(date: .abbreviated, time: .standard)) }
            if event.state != nil || event.cell != nil {
                Text(
                    [event.state?.label, event.cell.map { "Cell \($0)" }].compactMap { $0 }.joined(separator: " · ")
                )
            }
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
    }
}

extension ChargingCase.Event.State {
    fileprivate var label: String {
        switch self {
        case .charging: "Charging"
        case .discharging: "Discharging"
        case .resting: "At rest"
        case .chargingAndDischarging: "Charging and discharging"
        }
    }
}
