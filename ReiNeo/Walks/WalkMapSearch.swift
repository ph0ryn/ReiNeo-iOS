import MapKit
import SwiftUI

/// A selection moves the map camera. It never adds a coordinate to the user's walk.
struct WalkMapSearch: View {
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var results: [MKMapItem] = []
    @State private var search: Task<Void, Never>?
    @State private var issue: String?
    @FocusState private var typing: Bool
    let show: (CLLocationCoordinate2D) -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("City, street, or landmark", text: $query)
                        .focused($typing)
                        .submitLabel(.search)
                        .onSubmit { find() }
                } footer: {
                    Text("Search Apple Maps to move the map. Tap the map yourself to add points.")
                }
                if search != nil {
                    ProgressView("Searching…")
                } else if let issue {
                    Text(issue).foregroundStyle(.secondary)
                } else {
                    ForEach(results.indices, id: \.self) { index in
                        let item = results[index]
                        Button {
                            show(item.location.coordinate)
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.name ?? "Map Location").font(.headline)
                                if let address = item.address?.fullAddress {
                                    Text(address).font(.subheadline).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Search Map")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { typing = true }
            .onDisappear { search?.cancel() }
            .onChange(of: query) {
                search?.cancel()
                search = nil
                results = []
                issue = nil
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Search") { find() }
                        .disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func find() {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        typing = false
        search?.cancel()
        search = Task {
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = text
            do {
                let response = try await MKLocalSearch(request: request).start()
                guard !Task.isCancelled else { return }
                results = response.mapItems
                issue = results.isEmpty ? "No places found. Try another name." : nil
            } catch {
                guard !Task.isCancelled else { return }
                issue = "No results from Apple Maps. Check the name and your connection."
            }
            search = nil
        }
    }
}
