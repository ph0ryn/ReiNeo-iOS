import ReiNeoKit
import SwiftUI
import UniformTypeIdentifiers

struct AccountView: View {
    @Environment(GlassesModel.self) private var model
    @State private var email = ""
    @State private var password = ""
    @State private var errorText: String?
    @State private var submitting = false
    @State private var importing = false
    @State private var confirmLogout = false
    @FocusState private var field: Field?
    private enum Field { case email, password }

    var body: some View {
        Form {
            if let address = model.state.account.email {
                Section {
                    LabeledContent("Email", value: address)
                    NavigationLink("Voice Language") { VoiceLanguageView() }
                }
                Section {
                    Button("Sign Out", role: .destructive) { confirmLogout = true }
                } footer: {
                    Text("Signing out keeps your glasses paired. You can still change their settings offline.")
                }
            } else {
                Section {
                    TextField("Email", text: $email)
                        .focused($field, equals: .email)
                        .keyboardType(.emailAddress)
                        .textContentType(.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.next)
                        .onSubmit { field = .password }
                    SecureField("Password", text: $password)
                        .focused($field, equals: .password)
                        .textContentType(.password)
                        .submitLabel(.go)
                        .onSubmit { if canSignIn { signIn() } }
                } header: {
                    Text("Sign In")
                } footer: {
                    Text(
                        "Use the email and password for your international RayNeo account. ReiNeo saves your session in Keychain and never stores your password."
                    )
                }
                .disabled(submitting)
                Section {
                    Button(action: signIn) {
                        HStack(spacing: 8) {
                            if submitting { ProgressView() }
                            Text(submitting ? "Signing In…" : "Sign In").bold()
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .accessibilityIdentifier("sign-in")
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
                    .disabled(!canSignIn)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
                if !model.state.account.configured {
                    Section {
                        Button("Import Client Configuration", systemImage: "doc.badge.plus") { importing = true }
                    } footer: {
                        Text("Choose your RayNeo client JSON file to enable sign-in on this iPhone.")
                    }
                }
            }
            if let errorText {
                Section { Text(errorText).font(.callout).foregroundStyle(.red) }
            }
        }
        .navigationTitle("RayNeo Account")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            Task {
                do {
                    let url = try result.get()
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    let bytes = try Data(contentsOf: url)
                    try await model.runtime.importClient(bytes)
                    errorText = nil
                } catch {
                    errorText = "Couldn’t import the configuration. Check the JSON file and try again."
                }
            }
        }
        .confirmationDialog("Sign Out of RayNeo?", isPresented: $confirmLogout, titleVisibility: .visible) {
            Button("Sign Out", role: .destructive) {
                Task {
                    do {
                        try await model.runtime.logout()
                        email = ""
                        errorText = nil
                    } catch { errorText = error.localizedDescription }
                }
            }
        } message: {
            Text("Voice services will stop. Your glasses will stay paired.")
        }
    }

    private var canSignIn: Bool {
        !submitting && model.state.account.configured && email.contains("@") && !password.isEmpty
    }

    private func signIn() {
        guard canSignIn else { return }
        submitting = true
        field = nil
        errorText = nil
        Task {
            defer {
                password = ""
                submitting = false
            }
            do { try await model.runtime.login(email: email, password: password) } catch {
                errorText = error.localizedDescription
            }
        }
    }
}

struct VoiceLanguageView: View {
    @Environment(GlassesModel.self) private var model
    private var account: AccountState { model.state.account }

    var body: some View {
        List {
            Section {
                LanguageChoice("Use Account Language", selected: account.voiceOverride == nil) {
                    Task { await model.runtime.selectVoice(nil) }
                }
                if let selected = account.languages.first(where: \.selected) {
                    LabeledContent("Account", value: languageName(selected.languageCode))
                }
            } footer: {
                Text(
                    "This controls speech recognition in ReiNeo. The display language on your glasses is separate.")
            }
            Section("Use on This iPhone") {
                ForEach(account.voiceOptions, id: \.self) { code in
                    LanguageChoice(languageName(code), selected: account.voiceOverride == code) {
                        Task { await model.runtime.selectVoice(code) }
                    }
                    .accessibilityIdentifier("voice-\(code)")
                }
            }
            if model.connected, let current = model.info.voiceLanguage {
                Section {
                    Picker(
                        "Voice Language",
                        selection: Binding(
                            get: { current },
                            set: { model.apply(.voiceLanguage($0)) })
                    ) {
                        if !account.voiceOptions.contains(current) {
                            Text(languageName(current)).tag(current)
                        }
                        ForEach(account.voiceOptions, id: \.self) { code in
                            Text(languageName(code)).tag(code)
                        }
                    }
                    .pickerStyle(.navigationLink)
                    .disabled(!model.canEdit)
                    if case .voiceLanguage = model.state.pendingChange {
                        ProgressView("Checking the language on your glasses…")
                    }
                } header: {
                    Text("On Your Glasses")
                } footer: {
                    Text(
                        "This changes the glasses’ own voice setting. The current value stays visible until the glasses confirm the change."
                    )
                }
            } else if model.connected {
                Section {
                    NavigationLink("Glasses Display Language") { GlassesLanguageView() }
                } footer: {
                    Text(
                        "Your glasses don’t report a separate voice language. Choose a language above for speech recognition."
                    )
                }
            }
            if let error = account.languageIssue {
                Section {
                    Text(error).font(.callout)
                    Button("Try Again") { Task { await model.runtime.refreshVoiceLanguages() } }
                }
            } else if account.email == nil {
                Section {
                    NavigationLink("Sign In to RayNeo") { AccountView() }
                } footer: {
                    Text("Sign in to load the full list of languages available to your account.")
                }
            }
        }
        .refreshable {
            await model.runtime.refresh()
            await model.runtime.refreshVoiceLanguages()
        }
        .navigationTitle("Voice Language")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct GlassesLanguageView: View {
    @Environment(GlassesModel.self) private var model
    @State private var requested: String?

    var body: some View {
        VerifiedSettings("Glasses Language") {
            Section {
                if model.info.languages.isEmpty {
                    Text("No display languages reported.").foregroundStyle(.secondary)
                }
                ForEach(model.info.languages, id: \.self) { code in
                    LanguageChoice(languageName(code), selected: model.info.language == code) {
                        if code != model.info.language { requested = code }
                    }
                }
            } footer: {
                Text("Changes menus on your glasses. ReiNeo stays in English.")
            }
        }
        .confirmationDialog(
            "Change Glasses Language?",
            isPresented: Binding(
                get: { requested != nil },
                set: { if !$0 { requested = nil } }), titleVisibility: .visible, presenting: requested
        ) { code in
            Button("Use \(languageName(code))") { model.apply(.language(code)) }
        }
    }
}

struct LanguageChoice: View {
    let title: String
    let selected: Bool
    let action: () -> Void
    init(_ title: String, selected: Bool, action: @escaping () -> Void) {
        self.title = title
        self.selected = selected
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack {
                Text(title).foregroundStyle(.primary)
                Spacer()
                if selected { Image(systemName: "checkmark").bold().foregroundStyle(.tint) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}
