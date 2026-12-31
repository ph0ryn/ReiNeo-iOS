import ReiNeoKit
import SwiftUI
import UniformTypeIdentifiers

struct WalksView: View {
    @Environment(GlassesModel.self) private var model
    @State private var routes: [WalkingRoute]?
    @State private var importing = false
    @State private var loadingFile = false
    @State private var editor: EditRequest?
    @State private var libraryIssue: String?
    @State private var importIssue: String?

    private struct EditRequest: Identifiable {
        let id = UUID()
        var choices: [WalkingRoute] = []
    }

    var body: some View {
        Group {
            if let libraryIssue {
                ContentUnavailableView {
                    Label("Routes Unavailable", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(libraryIssue)
                } actions: {
                    Button("Try Again") { Task { await load() } }.buttonStyle(.glass)
                }
            } else if let routes {
                if routes.isEmpty {
                    ContentUnavailableView {
                        Label(
                            "Your Walking Routes",
                            systemImage: "point.bottomleft.forward.to.point.topright.scurvepath")
                    } description: {
                        Text(
                            "Draw a path or import a GPX file. Follow the turns on your glasses when you’re ready to walk."
                        )
                    } actions: {
                        Button("Draw a Route", systemImage: "pencil") { editor = EditRequest() }
                            .buttonStyle(.glassProminent)
                        Button("Import GPX File", systemImage: "square.and.arrow.down") { importing = true }
                            .buttonStyle(.glass)
                    }
                } else {
                    List {
                        ForEach(routes) { route in
                            NavigationLink {
                                WalkDetail(route: route)
                            } label: {
                                WalkLabel(route: route)
                            }
                        }
                    }
                    .refreshable { await load() }
                }
            } else {
                ProgressView("Opening routes…")
            }
        }
        .navigationTitle("Walking Routes")
        .task { await load() }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button("Import GPX", systemImage: "square.and.arrow.down") { importing = true }
                    .accessibilityIdentifier("import-walk")
                Button("New Walk", systemImage: "plus") { editor = EditRequest() }
                    .accessibilityIdentifier("add-walk")
            }
        }
        .disabled(loadingFile)
        .overlay {
            if loadingFile { ProgressView("Reading GPX…").padding().glassEffect() }
        }
        .sheet(item: $editor) { request in
            NavigationStack {
                if request.choices.count > 1 {
                    List(request.choices) { choice in
                        NavigationLink {
                            WalkEditor(original: choice, importing: true, saved: saved)
                        } label: {
                            WalkLabel(route: choice)
                        }
                    }
                    .navigationTitle("Choose a Section")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { editor = nil }
                        }
                    }
                } else {
                    WalkEditor(original: request.choices.first, importing: true, saved: saved)
                }
            }
        }
        .fileImporter(
            isPresented: $importing,
            allowedContentTypes: [UTType(filenameExtension: "gpx"), .xml].compactMap { $0 }
        ) { result in
            Task {
                loadingFile = true
                defer { loadingFile = false }
                do {
                    let choices = try await model.runtime.walks.importGPX(result.get())
                    editor = EditRequest(choices: choices)
                } catch { importIssue = error.localizedDescription }
            }
        }
        .routeError("Couldn’t Import Route", message: $importIssue)
    }

    private func saved(_ route: WalkingRoute) {
        editor = nil
        Task { await load() }
    }

    private func load() async {
        do {
            routes = try await model.runtime.walks.list()
            libraryIssue = nil
        } catch { libraryIssue = error.localizedDescription }
    }
}

extension View {
    func routeError(_ title: LocalizedStringKey, message: Binding<String?>) -> some View {
        alert(
            title,
            isPresented: Binding(
                get: { message.wrappedValue != nil },
                set: { if !$0 { message.wrappedValue = nil } })
        ) {
            Button("OK") {}
        } message: {
            if let text = message.wrappedValue { Text(text) }
        }
    }
}

struct WalkLabel: View {
    @Environment(GlassesModel.self) private var model
    let route: WalkingRoute

    var body: some View {
        let walk = model.state.navigation
        HStack(spacing: 14) {
            Image(systemName: "figure.walk")
                .font(.title2.weight(.medium))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(.green.gradient, in: .rect(cornerRadius: 13))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(route.name).font(.headline)
                if walk.route?.id == route.id {
                    Text(walk.summary).foregroundStyle(.tint).font(.subheadline)
                } else {
                    Text(walkDistance(route.distance)).font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 5)
    }
}

func walkDistance(_ meters: Double) -> String {
    let distance = Measurement(value: meters, unit: UnitLength.meters)
    return distance.formatted(
        .measurement(width: .abbreviated, usage: .road).locale(
            Locale(
                identifier: "en-" + (Locale.current.region?.identifier ?? "US"))))
}
