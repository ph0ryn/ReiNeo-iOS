import MapKit
import ReiNeoKit
import SwiftUI

extension NavigationState {
    var summary: String {
        switch phase {
        case .idle: "Ready to walk"
        case .authorizing: "Checking location access…"
        case .checking: "Checking navigation support…"
        case .starting, .preparing: "Preparing your glasses…"
        case .confirming: "Waiting for confirmation"
        case .reconnecting: "Waiting for your glasses…"
        case .checkingRecovery, .verifying, .recovering: "Checking the active route…"
        case .guiding: instruction?.instruction ?? "Waiting for GPS"
        }
    }

    var conflict: String? {
        guard case .confirming(let code) = phase else { return nil }
        return switch code {
        case 6: "Recording"
        case 7: "Teleprompter"
        case 8: "Conversation Assist"
        case 9: "Live Captions or Live Translation"
        case 53: "Office Buddy"
        case 54: "Muse"
        default: "the current activity"
        }
    }
}

struct WalkDetail: View {
    @Environment(GlassesModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State var route: WalkingRoute
    @State private var camera: MapCameraPosition = .automatic
    @State private var editing = false
    @State private var deleting = false
    @State private var issue: String?
    @ScaledMetric private var panelHeight = 218
    private var walk: NavigationState { model.state.navigation }
    private var running: Bool { walk.route?.id == route.id }
    private var available: Bool { model.connected && model.info.supportsNavigation && walk.id == nil }

    var body: some View {
        WalkMap(points: route.points, user: running ? walk.instruction?.point : nil, camera: $camera)
            .safeAreaBar(edge: .bottom) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if running { guidance } else { overview }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(320, panelHeight))
            }
            .navigationTitle(route.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .tabBar)
            .toolbar {
                Button("Fit Route", systemImage: "arrow.up.left.and.arrow.down.right") { camera = .automatic }
                Menu {
                    Button("Edit Route", systemImage: "pencil") { editing = true }.disabled(running)
                    Button("Delete Route", systemImage: "trash", role: .destructive) { deleting = true }.disabled(
                        running)
                } label: {
                    Label("Route Actions", systemImage: "ellipsis")
                }
                .accessibilityIdentifier("walk-actions")
            }
            .sheet(isPresented: $editing) {
                NavigationStack {
                    WalkEditor(original: route) { updated in
                        route = updated
                        camera = .automatic
                        editing = false
                    }
                }
            }
            .alert("Delete “\(route.name)”?", isPresented: $deleting) {
                Button("Cancel", role: .cancel) {}
                Button("Delete", role: .destructive) { Task { await remove() } }
            }
            .alert(
                "Couldn’t Delete Route",
                isPresented: .init(
                    get: { issue != nil }, set: { if !$0 { issue = nil } })
            ) {
                Button("OK") {}
            } message: {
                Text(issue ?? "")
            }
    }

    @ViewBuilder private var overview: some View {
        HStack {
            Label(walkDistance(route.distance), systemImage: "figure.walk")
                .font(.title2.bold())
            Spacer()
            if walk.arrived == route.id {
                Label("Arrived", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                Text("\(route.points.count) points").foregroundStyle(.secondary)
            }
        }
        if let issue = walk.issue {
            Label(issue, systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(.orange)
        }
        Text(overviewText).font(.subheadline).foregroundStyle(.secondary).fixedSize(
            horizontal: false, vertical: true)
        Button {
            Task { await model.runtime.startWalk(route) }
        } label: {
            Label("Start Walk", systemImage: "location.fill").frame(maxWidth: .infinity)
        }
        .controlSize(.large)
        .buttonStyle(.glassProminent)
        .disabled(!available)
        .accessibilityIdentifier("start-walk")
    }

    private var overviewText: String {
        if walk.id != nil { return "End your current walk before starting another." }
        if !model.connected { return "Connect your glasses to start. Check that the path is safe to walk." }
        if !model.info.supportsNavigation { return "Your glasses haven’t reported navigation support." }
        return
            "Your glasses receive this path and your location during the walk. Turns follow the points you chose. Check the path before setting out."
    }

    @ViewBuilder private var guidance: some View {
        Label(walk.summary, systemImage: symbol)
            .font(.title2.bold()).accessibilityAddTraits(.updatesFrequently)
        if let cue = walk.instruction, cue.state == .following {
            HStack {
                if cue.toTurn >= 0 {
                    Text("In \(walkDistance(Double(cue.toTurn)))").font(.headline)
                }
                Spacer()
                if cue.remaining >= 0 {
                    Text("\(walkDistance(Double(cue.remaining))) left").foregroundStyle(.secondary)
                }
            }.monospacedDigit()
        } else if walk.instruction?.state == .offRoute {
            Text("Return to the highlighted path. Check your surroundings before walking.")
                .font(.subheadline).foregroundStyle(.secondary)
        } else {
            Text("Keep your iPhone with you. You can lock it during the walk.")
                .font(.subheadline).foregroundStyle(.secondary)
        }
        Button(role: .destructive) {
            Task { await model.runtime.stopWalk() }
        } label: {
            Label("End Walk", systemImage: "stop.fill").frame(maxWidth: .infinity)
        }
        .buttonStyle(.glassProminent)
        .controlSize(.large)
        .tint(.red)
        .accessibilityIdentifier("stop-walk")
    }

    private var symbol: String {
        switch walk.instruction?.turn {
        case .slightLeft, .left, .sharpLeft: "arrow.turn.up.left"
        case .slightRight, .right, .sharpRight: "arrow.turn.up.right"
        case .turnBackRight, .turnBackLeft: "arrow.uturn.backward"
        case .destination: "flag.checkered"
        case .straight, .depart: "arrow.up"
        default: "location.fill"
        }
    }

    private func remove() async {
        guard !running else { return }
        do {
            try await model.runtime.walks.delete(route.id)
            dismiss()
        } catch { issue = error.localizedDescription }
    }
}
