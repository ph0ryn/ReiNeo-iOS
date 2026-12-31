import ReiNeoKit
import SwiftUI

struct ScriptsView: View {
    @Environment(GlassesModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var selection: PromptScript.ID?
    @State private var scripts: [PromptScript]?
    @State private var creating = false
    @State private var error: String?
    var choosing = false

    var body: some View {
        Group {
            if let error {
                ContentUnavailableView {
                    Label("Scripts Unavailable", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { Task { await load() } }.buttonStyle(.glass)
                }
            } else if let scripts {
                if scripts.isEmpty {
                    ContentUnavailableView {
                        Label("No Scripts", systemImage: "text.alignleft")
                    } description: {
                        Text("Write a script on this iPhone and read it on your glasses.")
                    } actions: {
                        Button("New Script", systemImage: "plus") { creating = true }.buttonStyle(.glassProminent)
                    }
                } else if choosing {
                    List {
                        Section {
                            Picker("Script", selection: $selection) {
                                ForEach(scripts) { script in
                                    Text(script.title).tag(Optional(script.id))
                                }
                            }
                            .pickerStyle(.navigationLink)
                        }
                        if let script = scripts.first(where: { $0.id == selection }) {
                            SendScript(script: script)
                        }
                        if let issue = model.state.prompt.issue {
                            Label(issue, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                        }
                    }
                } else {
                    List {
                        ForEach(scripts) { script in
                            NavigationLink {
                                ScriptView(script: script)
                            } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(script.title).font(.headline)
                                    if model.state.prompt.script?.id == script.id {
                                        Label("On Glasses", systemImage: "eyeglasses").font(.subheadline)
                                            .foregroundStyle(.tint)
                                    } else {
                                        Text(script.text.prefix(120)).lineLimit(2).font(.subheadline)
                                            .foregroundStyle(.secondary)
                                    }
                                }.padding(.vertical, 5)
                            }
                        }
                    }
                    .refreshable { await load() }
                }
            } else {
                ProgressView("Opening scripts…")
            }
        }
        .navigationTitle(choosing ? "Teleprompter" : "Scripts")
        .onChange(of: model.state.prompt.script?.id) { _, id in
            if choosing && id != nil { dismiss() }
        }
        .task { await load() }
        .toolbar {
            if choosing {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Add Script", systemImage: "plus") { creating = true }
                    .accessibilityIdentifier("add-script")
            }
        }
        .sheet(isPresented: $creating) {
            ScriptEditor(script: PromptScript()) {
                selection = $0.id
                Task { await load() }
            }
        }
    }

    private func load() async {
        do {
            let saved = try await model.runtime.scripts.list()
            if choosing, !saved.contains(where: { $0.id == selection }) { selection = saved.first?.id }
            scripts = saved
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}

private struct ScriptEditor: View {
    @Environment(GlassesModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let script: PromptScript
    let saved: (PromptScript) -> Void
    @State private var draft: PromptScript
    @State private var error: String?
    @State private var saving = false
    @State private var discard = false

    init(script: PromptScript, saved: @escaping (PromptScript) -> Void) {
        self.script = script
        self.saved = saved
        _draft = State(initialValue: script)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                TextField("Title", text: $draft.title)
                    .font(.title2.bold())
                    .padding()
                    .accessibilityIdentifier("script-title")
                Divider()
                TextEditor(text: $draft.text)
                    .font(.body).lineSpacing(5)
                    .padding(.horizontal, 12)
                    .accessibilityLabel("Script")
                    .accessibilityIdentifier("script-body")
                if let error {
                    Text(error).font(.footnote).foregroundStyle(.red).padding()
                } else if draft.title.count > 120 || draft.text.utf8.count > 512 * 1024 {
                    Text("Use up to 120 characters for the title and 512 KB for the script.")
                        .font(.footnote).foregroundStyle(.orange).padding()
                }
            }
            .disabled(saving)
            .navigationTitle(script.title.isEmpty ? "New Script" : "Edit Script")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") {
                        if draft != script { discard = true } else { dismiss() }
                    }
                    .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", systemImage: "checkmark", action: save)
                        .accessibilityIdentifier("save-script")
                        .disabled(!draft.valid || draft == script || saving)
                }
            }
            .interactiveDismissDisabled(saving || draft != script)
            .alert("Discard Changes?", isPresented: $discard) {
                Button("Cancel", role: .cancel) {}
                Button("Discard Changes", role: .destructive) { dismiss() }
            }
        }
    }

    private func save() {
        saving = true
        let value = draft
        Task {
            defer { saving = false }
            do {
                try await model.runtime.scripts.save(value)
                saved(value)
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}

struct ScriptView: View {
    @Environment(GlassesModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var script: PromptScript
    @State private var editing = false
    @State private var deleting = false
    @State private var error: String?

    init(script: PromptScript) { _script = State(initialValue: script) }
    private var prompt: PromptState { model.state.prompt }
    private var active: Bool { prompt.script?.id == script.id }
    var body: some View {
        List {
            if active {
                Section("Teleprompter") { ScriptControls(script: script) }
            } else {
                SendScript(script: script)
            }
            if let problem = error ?? prompt.issue {
                Text(problem).font(.callout).foregroundStyle(.secondary)
            }
            Section {
                Text(script.text).font(.body).lineSpacing(6).textSelection(.enabled).padding(.vertical, 6)
            } header: {
                Text("Script")
            }
        }
        .navigationTitle(script.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Menu {
                Button("Edit", systemImage: "pencil") { editing = true }.disabled(active)
                ShareLink(item: script.text, subject: Text(script.title))
                Button("Delete Script", systemImage: "trash", role: .destructive) { deleting = true }.disabled(
                    active)
            } label: {
                Label("Script Actions", systemImage: "ellipsis")
            }
            .accessibilityIdentifier("script-actions")
        }
        .sheet(isPresented: $editing) {
            ScriptEditor(script: script) { script = $0 }
        }
        .alert("Delete “\(script.title)” from this iPhone?", isPresented: $deleting) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                Task {
                    do {
                        try await model.runtime.scripts.delete(script.id)
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }
            }
        }
    }
}

private struct SendScript: View {
    @Environment(GlassesModel.self) private var model
    let script: PromptScript
    @State private var mode = PromptMode.manual
    @State private var authorize = false

    var body: some View {
        let controls = model.state.scriptControls(for: mode)
        Section {
            Picker("Scrolling", selection: $mode) {
                Text("Manual").tag(PromptMode.manual)
                Text("Automatic").tag(PromptMode.automatic)
                Text("Follow Speech").tag(PromptMode.followSpeech)
            }
            if mode == .followSpeech {
                NavigationLink("Voice Language") { VoiceLanguageView() }
            }
            Button {
                if mode == .followSpeech { authorize = true } else { send() }
            } label: {
                Label("Send to Glasses", systemImage: "eyeglasses").font(.headline).frame(
                    maxWidth: .infinity)
            }.buttonStyle(.glassProminent).controlSize(.large)
                .accessibilityIdentifier("send-script")
                .disabled(controls != .start)
        } footer: {
            if let reason = controls.blocker {
                Text(reason)
            } else if model.state.prompt.script != nil {
                Text("End the current script first.")
            }
        }
        .alert("Follow Your Speech?", isPresented: $authorize) {
            Button("Cancel", role: .cancel) {}
            Button("Start with RayNeo") { send() }
        } message: {
            Text(
                "While this script is playing, ReiNeo sends audio from your glasses to RayNeo to match your reading position."
            )
        }
    }

    private func send() {
        Task { await model.runtime.presentScript(script, mode: mode) }
    }
}

struct ScriptControls: View {
    @Environment(GlassesModel.self) private var model
    let script: PromptScript

    var body: some View {
        let prompt = model.state.prompt
        let controls = model.state.scriptControls()
        if controls == .pauseAndEnd || controls == .resumeAndEnd {
            let paused = controls == .resumeAndEnd
            LabeledContent(
                "Status", value: paused ? "Paused" : prompt.listening ? "Following Speech" : "Playing")
            ProgressView(value: Double(prompt.position.highlight), total: Double(script.text.utf8.count))
                .accessibilityLabel("Reading position")
            HStack {
                Button("Previous Line", systemImage: "backward.end.fill") {
                    Task { await model.runtime.moveScript(forward: false) }
                }
                Spacer()
                Button(paused ? "Resume" : "Pause", systemImage: paused ? "play.fill" : "pause.fill") {
                    Task {
                        if paused {
                            await model.runtime.resumeScript()
                        } else {
                            await model.runtime.pauseScript()
                        }
                    }
                }
                Spacer()
                Button("Next Line", systemImage: "forward.end.fill") {
                    Task { await model.runtime.moveScript(forward: true) }
                }
            }
            .buttonStyle(.glass)
            .labelStyle(.iconOnly)
            .controlSize(.large)
        } else if prompt.phase == .transferring {
            ProgressView("Sending script…", value: prompt.progress)
        } else {
            switch prompt.phase {
            case .opening: ProgressView("Opening script…")
            case .starting: ProgressView("Starting teleprompter…")
            case .pausing: ProgressView("Pausing…")
            case .resuming: ProgressView("Resuming…")
            case .stopping: ProgressView("Ending script…")
            default: ProgressView("Checking glasses…")
            }
        }
        Button("End Script", systemImage: "stop.fill", role: .destructive) {
            Task { await model.runtime.stopScript() }
        }
        .disabled(controls == .ending)
    }
}
