import ReiNeoKit
import SwiftUI

struct HardwareView: View {
    @Environment(GlassesModel.self) private var model

    var body: some View {
        Group {
            if case .reported(let profile) = model.state.maintenance.hardware {
                List {
                    Section {
                        LabeledContent("Model", value: profile.model)
                        LabeledContent("Firmware", value: profile.firmware)
                    }
                    if profile.width != nil || profile.height != nil || profile.density != nil
                        || profile.colorMode != nil
                    {
                        Section("Display") {
                            if let width = profile.width, let height = profile.height {
                                LabeledContent("Resolution", value: "\(width) × \(height) px")
                            } else if let width = profile.width {
                                LabeledContent("Width", value: "\(width) px")
                            } else if let height = profile.height {
                                LabeledContent("Height", value: "\(height) px")
                            }
                            if let density = profile.density {
                                LabeledContent("Density", value: "\(density) dpi")
                            }
                            if let mode = profile.colorMode {
                                LabeledContent("Color Mode ID", value: String(mode))
                            }
                        }
                    }
                    if !profile.features.isEmpty {
                        Section {
                            ForEach(HardwareProfile.Feature.allCases, id: \.self) { feature in
                                if let supported = profile.features[feature] {
                                    LabeledContent(feature.label, value: supported ? "Yes" : "No")
                                }
                            }
                        } header: {
                            Text("Hardware Support")
                        } footer: {
                            Text(
                                "Only features reported by your glasses are listed. This screen doesn’t change permissions."
                            )
                        }
                    }
                }
            } else {
                ContentUnavailableView(
                    "Hardware Unavailable", systemImage: "cpu",
                    description: Text("Connect your glasses and read the system status again."))
            }
        }
        .navigationTitle("Hardware Details")
        .navigationBarTitleDisplayMode(.inline)
    }
}

extension HardwareProfile.Feature {
    fileprivate var label: String {
        switch self {
        case .display: "Display"
        case .camera: "Camera"
        case .audioTX: "Send Audio"
        case .audioRX: "Receive Audio"
        case .imu: "Motion Sensor"
        case .vad: "Voice Activity Detection"
        case .microphoneSwitching: "Microphone Switching"
        }
    }
}
