import SwiftUI
import UniformTypeIdentifiers
import XToolMobileCore

/// Present as a sheet. Pass the selected build-route root, not the parent
/// repository when its manifest lives in a subfolder.
struct IDEProjectSettingsView: View {
    let root: URL
    let onSave: () -> Void
    @Environment(\.dismiss) private var dismiss
    @XToolState private var document: MobileProjectSettingsDocument?
    @XToolState private var problem: String?

    var body: some View {
        NavigationStack {
            if let document {
                IDETargetEditor(document: document, onSave: onSave)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    if let problem {
                        Label("Target settings unavailable", systemImage: "folder.badge.questionmark").font(.headline)
                        Text(problem).foregroundStyle(.secondary).textSelection(.enabled)
                    } else {
                        ProgressView("Reading project settings…")
                    }
                }
                .padding(24).frame(maxWidth: 500, alignment: .leading)
                .navigationTitle("Target settings")
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
            }
        }
        .task(id: root) {
            document = nil; problem = nil
            do {
                let location = root
                let received = try await Task.detached { try MobileProjectSettingsDocument.open(root: location) }.value
                try Task.checkCancellation(); document = received
            } catch { if !Task.isCancelled { problem = String(describing: error) } }
        }
    }
}

private struct IDETargetEditor: View {
    private enum Tab: String, CaseIterable { case general = "General", devices = "Devices", linking = "Linking" }
    let document: MobileProjectSettingsDocument
    let onSave: () -> Void
    @Environment(\.dismiss) private var dismiss
    @XToolState private var draft: MobileProjectSettingsDraft
    @XToolState private var tab: Tab = .general
    @XToolState private var choosingIcon = false
    @XToolState private var importedIcon: Data?
    @XToolState private var iconName = ""
    @XToolState private var working = false
    @XToolState private var askDiscard = false
    @XToolState private var errorMessage: String?

    init(document: MobileProjectSettingsDocument, onSave: @escaping () -> Void) {
        self.document = document
        self.onSave = onSave
        _draft = XToolState(initialValue: document.initial)
    }

    private var hasChanges: Bool { draft != document.initial || importedIcon != nil }
    private func close() { if hasChanges { askDiscard = true } else { dismiss() } }
    private func commit() {
        let snapshot = draft, png = importedIcon, doc = document
        working = true
        Task {
            defer { working = false }
            do {
                try await Task.detached { try doc.save(snapshot, newIconPNG: png) }.value
                onSave(); dismiss()
            } catch { errorMessage = String(describing: error) }
        }
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    Image(systemName: "app.dashed").font(.title).foregroundStyle(.tint).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(draft.productName).font(.headline)
                        Text(document.isEditable ? "Application · " + draft.executableTarget : "Xcode target · Read-only")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                }.padding(.vertical, 4)
                Picker("Settings group", selection: $tab) {
                    ForEach(Tab.allCases, id: \.self) { value in Text(value.rawValue).tag(value) }
                }
                .pickerStyle(.segmented)
            } footer: {
                if !document.isEditable {
                    Text("This target comes from an Xcode project. These values are read-only; its source project is never rewritten.")
                }
            }

            Group {
                switch tab {
                case .general: general
                case .devices: devices
                case .linking: linking
                }
            }.disabled(!document.isEditable || working)
        }
        .navigationTitle("Target settings").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(document.isEditable ? "Cancel" : "Close", action: close).disabled(working)
            }
            if document.isEditable {
                ToolbarItem(placement: .confirmationAction) {
                    Button(working ? "Saving…" : "Save", action: commit).disabled(!hasChanges || working)
                }
            }
        }
        .interactiveDismissDisabled(hasChanges || working)
        .confirmationDialog("Discard unsaved target settings?", isPresented: $askDiscard, titleVisibility: .visible) {
            Button("Discard changes", role: .destructive) { dismiss() }
            Button("Keep editing", role: .cancel) {}
        }
        .alert("Target settings", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
        .fileImporter(isPresented: $choosingIcon, allowedContentTypes: [.png]) { result in
            switch result {
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError { errorMessage = error.localizedDescription }
            case .success(let url):
                working = true
                Task {
                    defer { working = false }
                    do {
                        let bytes = try await Task.detached { try Self.readIcon(url) }.value
                        importedIcon = bytes; iconName = url.lastPathComponent
                    } catch { errorMessage = String(describing: error) }
                }
            }
        }
    }

    @ViewBuilder private var general: some View {
        Section("Identity") {
            field("Display name", text: $draft.displayName, example: "Name under the icon")
            field("Bundle identifier", text: $draft.bundleIdentifier, example: "com.example.myapp")
        }
        Section("Release") {
            field("Version", text: $draft.shortVersion, example: "2.1.0")
            field("Build", text: $draft.buildVersion, example: "12")
            field("Minimum iOS", text: $draft.deploymentTarget, example: "16.0")
        }
        if !draft.extensions.isEmpty {
            Section {
                ForEach($draft.extensions) { $target in
                    field(target.name, text: $target.bundleIdentifier, example: "com.example.myapp.extension")
                }
            } header: { Text("Extension bundle IDs") } footer: {
                Text("An extension's bundle ID must start with its app's bundle ID.")
            }
        }
        Section {
            LabeledContent("Icon source", value: importedIcon == nil
                ? (draft.iconDirectory == nil ? "Project default" : "Prepared PNG set") : iconName)
            Button { choosingIcon = true } label: { Label("Choose square PNG…", systemImage: "photo") }
            if importedIcon != nil {
                Button("Undo PNG selection") { importedIcon = nil; iconName = "" }
            } else if draft.iconDirectory != nil {
                Button("Restore project default") { draft.iconDirectory = nil }
            }
        } header: { Text("Home Screen icon") } footer: {
            Text("A square PNG (180–4096 px, up to 16 MiB) becomes iPhone and iPad icon sizes when you save. Transparency is filled white. This does not compile an asset catalog or create an App Store icon.")
        }
    }

    @ViewBuilder private var devices: some View {
        Section {
            member("iPhone", value: 1, in: $draft.deviceFamilies)
            member("iPad", value: 2, in: $draft.deviceFamilies)
        } header: { Text("Supported devices") } footer: { Text("Keep at least one device family selected.") }
        if draft.deviceFamilies.contains(1) { orientationGroup("iPhone orientations", choices: $draft.phoneOrientations) }
        if draft.deviceFamilies.contains(2) { orientationGroup("iPad orientations", choices: $draft.padOrientations) }
    }

    @ViewBuilder private var linking: some View {
        Section {
            IDELinkedFrameworks(values: $draft.frameworks)
        } header: { Text("Application frameworks") } footer: {
            Text("Enter a framework available in the selected SDK, e.g. CoreMotion. This changes link settings; it does not install SDKs or convert third-party binaries.")
        }
        ForEach($draft.extensions) { $target in
            Section { IDELinkedFrameworks(values: $target.frameworks) } header: { Text(target.name + " · Extension") }
        }
        Section("Compiled modules") {
            ForEach(draft.moduleNames, id: \.self) { value in
                HStack {
                    Text(value).font(.system(.body, design: .monospaced))
                    Spacer()
                    if value == draft.executableTarget { Text("App").font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
    }

    private func field(_ label: String, text: Binding<String>, example: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            TextField(example, text: text).accessibilityLabel(label)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
        }.padding(.vertical, 2)
    }
    private func member<T: Equatable>(_ label: String, value: T, in items: Binding<[T]>) -> some View {
        Toggle(label, isOn: Binding(get: { items.wrappedValue.contains(value) }, set: { enabled in
            if enabled { if !items.wrappedValue.contains(value) { items.wrappedValue.append(value) } }
            else if items.wrappedValue.count > 1 { items.wrappedValue.removeAll { $0 == value } }
        }))
        .disabled(items.wrappedValue.count == 1 && items.wrappedValue.contains(value))
    }
    private func orientationGroup(_ label: String, choices: Binding<[String]>) -> some View {
        Section(label) {
            ForEach(MobileInterfaceOrientation.allCases, id: \.rawValue) { value in
                member(value.title, value: value.rawValue, in: choices)
            }
        }
    }

    private nonisolated static func readIcon(_ url: URL) throws -> Data {
        let hasScope = url.startAccessingSecurityScopedResource()
        defer { if hasScope { url.stopAccessingSecurityScopedResource() } }
        let limit = 16 * 1024 * 1024
        let props = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard props.isRegularFile == true, let size = props.fileSize, size <= limit else {
            throw MobileProjectBuildError.invalid("Choose a PNG file no larger than 16 MiB.")
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: limit + 1), !data.isEmpty, data.count <= limit else {
            throw MobileProjectBuildError.invalid("The PNG is empty or exceeds 16 MiB.")
        }
        return data
    }
}

private struct IDELinkedFrameworks: View {
    @Binding var values: [String]
    @XToolState private var name = ""
    private var cleanName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canAdd: Bool { !cleanName.isEmpty && !values.contains(cleanName) }
    private func add() { if canAdd { values.append(cleanName); name = "" } }
    var body: some View {
        ForEach(Array(values.enumerated()), id: \.offset) { i, value in
            HStack {
                Text(value).font(.system(.body, design: .monospaced))
                Spacer()
                Button { values.remove(at: i) } label: { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless).accessibilityLabel("Remove " + value)
            }
        }
        HStack {
            TextField("Framework name", text: $name).accessibilityLabel("Framework name")
                .textInputAutocapitalization(.never).autocorrectionDisabled().onSubmit(add)
            Button("Add", action: add).buttonStyle(.borderless).disabled(!canAdd)
        }
    }
}
