import MapKit
import ReiNeoKit
import SwiftUI

struct WalkEditor: View {
    @Environment(GlassesModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var points: [GeoPoint]
    @State private var undone: [GeoPoint] = []
    @State private var camera: MapCameraPosition = .automatic
    @State private var enteringPoint = false
    @State private var searching = false
    @State private var issue: String?
    @State private var discard = false
    @State private var saving = false
    @FocusState private var typing: Bool
    private let original: WalkingRoute?
    private let importing: Bool
    private let saved: (WalkingRoute) -> Void

    init(original: WalkingRoute?, importing: Bool = false, saved: @escaping (WalkingRoute) -> Void) {
        self.original = original
        self.importing = importing
        self.saved = saved
        _name = State(initialValue: original?.name ?? "")
        _points = State(initialValue: original?.points ?? [])
    }

    private var unsaved: Bool { name != (original?.name ?? "") || points != (original?.points ?? []) }

    var body: some View {
        WalkMap(points: points, camera: $camera) { point in
            if typing { typing = false } else { append(point) }
        }
        .safeAreaBar(edge: .bottom) {
            VStack(spacing: 12) {
                if !typing { tools }
                TextField("Route name", text: $name)
                    .accessibilityIdentifier("walk-name")
                    .font(.headline)
                    .focused($typing)
                    .submitLabel(.done)
                    .padding(.horizontal, 18)
                    .frame(minHeight: 50)
                    .glassEffect(.regular, in: .rect(cornerRadius: 20))
                if !typing {
                    Text(hint).font(.subheadline)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(name.utf8.count > 96 ? Color.orange : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
        }
        .navigationTitle(original == nil ? "Draw a Route" : importing ? "Import Route" : "Edit Route")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(unsaved)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel", role: .cancel) {
                    if unsaved { discard = true } else { dismiss() }
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { Task { await save() } }
                    .accessibilityIdentifier("save-walk")
                    .disabled(
                        saving || points.count < 2 || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || name.utf8.count > 96)
            }
        }
        .interactiveDismissDisabled(unsaved || saving)
        .sheet(isPresented: $searching) {
            WalkMapSearch { location in
                camera = .region(
                    MKCoordinateRegion(center: location, latitudinalMeters: 800, longitudinalMeters: 800))
            }.presentationDetents([.medium, .large])
        }
        .alert("Discard your changes?", isPresented: $discard) {
            Button("Cancel", role: .cancel) {}
            Button("Discard Changes", role: .destructive) { dismiss() }
        }
        .sheet(isPresented: $enteringPoint) {
            CoordinateEntry { point in
                append(point)
                camera = .region(
                    MKCoordinateRegion(center: point.coordinate, latitudinalMeters: 600, longitudinalMeters: 600))
            }.presentationDetents([.medium, .large])
        }
        .alert(
            "Couldn’t Update Route",
            isPresented: .init(
                get: { issue != nil }, set: { if !$0 { issue = nil } })
        ) {
            Button("OK") {}
        } message: {
            Text(issue ?? "")
        }
    }

    private var hint: String {
        if name.utf8.count > 96 { return "Shorten the route name to 96 UTF-8 bytes." }
        if points.isEmpty { return "Zoom in, then tap the map to mark your starting point." }
        if points.count == 1 { return "Tap the next turn or your destination." }
        return "\(points.count) points · Tap to add the next turn."
    }

    private var tools: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                Button("Undo", systemImage: "arrow.uturn.backward") {
                    if let point = points.popLast() { undone.append(point) }
                }
                .disabled(points.isEmpty)
                .accessibilityIdentifier("walk-undo")
                Button("Redo", systemImage: "arrow.uturn.forward") {
                    if let point = undone.popLast() { points.append(point) }
                }
                .disabled(undone.isEmpty)
                .accessibilityIdentifier("walk-redo")
                Spacer(minLength: 0)
                Button("Reverse Route", systemImage: "arrow.left.arrow.right") {
                    points.reverse()
                    undone.removeAll()
                }.disabled(points.count < 2)
                Button("Fit Route", systemImage: "arrow.up.left.and.arrow.down.right") {
                    camera = .automatic
                }.disabled(points.isEmpty)
                Button("Add Coordinates", systemImage: "mappin.and.ellipse") {
                    enteringPoint = true
                }.accessibilityIdentifier("add-coordinate")
                Button("Search Map", systemImage: "magnifyingglass") {
                    searching = true
                }.accessibilityIdentifier("search-walk-map")
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .labelStyle(.iconOnly)
            .controlSize(.large)
        }
    }

    private func append(_ point: GeoPoint) {
        guard point != points.last else { return }
        guard points.count < 4096 else {
            issue = WalkingRouteError.tooLong.localizedDescription
            return
        }
        points.append(point)
        undone.removeAll()
    }

    private func save() async {
        guard !saving else { return }
        saving = true
        defer { saving = false }
        do {
            let route = try WalkingRoute(id: original?.id ?? UUID(), name: name, points: points)
            try await model.runtime.walks.save(route)
            saved(route)
        } catch { issue = error.localizedDescription }
    }
}

private struct CoordinateEntry: View {
    @Environment(\.dismiss) private var dismiss
    @State private var latitude = ""
    @State private var longitude = ""
    let add: (GeoPoint) -> Void

    private var point: GeoPoint? {
        guard let lat = Double(latitude), let lon = Double(longitude) else { return nil }
        return try? GeoPoint(latitude: lat, longitude: lon)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Latitude", text: $latitude)
                    TextField("Longitude", text: $longitude)
                } footer: {
                    Text("Enter decimal degrees. Use a minus sign for south or west.")
                }
            }
            .keyboardType(.numbersAndPunctuation)
            .navigationTitle("Add Coordinates")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        if let point {
                            add(point)
                            dismiss()
                        }
                    }.disabled(point == nil)
                }
            }
        }
    }
}
