import Foundation
import SwiftUI
import UniformTypeIdentifiers
import XToolMobileCore

@MainActor
enum IDEWorkspacePersistence {
    static var projects: URL {
        URL.documentsDirectory.appendingPathComponent("Projects", isDirectory: true)
    }
    static var preferences: MobileWorkspacePreferences { .init(projectsDirectory: projects) }
    static func recordOpen(_ root: URL) { preferences.recordOpen(root) }
    static func preferredTarget(in root: URL) -> URL? { preferences.preferredTarget(in: root) }
    static func recordTarget(_ target: URL, in root: URL) { preferences.recordTarget(target, in: root) }
    static func preferredSDK(in root: URL) -> String? { preferences.entry(for: root)?.sdk }
    static func recordSDK(_ sdkName: String, in root: URL) { preferences.recordSDK(sdkName, in: root) }
}

struct IDEWorkspaceLauncherView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case open = "Files & Recents"
        case github = "GitHub"
        var id: Self { self }
    }

    let currentRoot: URL?
    let prepareMutation: () throws -> Void
    let onOpen: (URL) -> Void
    let onNewExample: () -> Void
    let onClose: () -> Void
    @ObservedObject private var client: IDEGitHubClient
    @XToolState private var tab: Tab
    @XToolState private var showingPicker = false
    @XToolState private var pickZIP = false
    @XToolState private var importTask: Task<Void, Never>?
    @XToolState private var importError: String?

    init(currentRoot: URL?, prepareMutation: @escaping () throws -> Void, onOpen: @escaping (URL) -> Void,
         onNewExample: @escaping () -> Void, onClose: @escaping () -> Void,
         client: IDEGitHubClient, startTab: Tab = .open) {
        self.currentRoot = currentRoot
        self.prepareMutation = prepareMutation
        self.onOpen = onOpen
        self.onNewExample = onNewExample
        self.onClose = onClose
        _client = ObservedObject(wrappedValue: client)
        _tab = XToolState(wrappedValue: startTab)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Open from", selection: $tab) {
                    ForEach(Tab.allCases) { tab in Text(tab.rawValue).tag(tab) }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 400)
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .disabled(importTask != nil || client.isPublishingRef)

                switch tab {
                case .open: filesAndRecents
                case .github:
                    IDEGitHubView(projectRoot: currentRoot, prepareMutation: prepareMutation, onOpen: onOpen, client: client)
                }
            }
            .navigationTitle("Open Workspace")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done", action: onClose)
                        .disabled(importTask != nil || client.isPublishingRef)
                }
            }
        }
        .interactiveDismissDisabled(importTask != nil || client.isPublishingRef)
        .fileImporter(isPresented: $showingPicker, allowedContentTypes: pickZIP ? [.zip] : [.folder],
                      allowsMultipleSelection: false, onCompletion: finishPicker)
    }

    private var filesAndRecents: some View {
        Form {
            Section {
                Button { presentPicker(zip: false) } label: {
                    importRow("Copy project folder", "Choose the folder with your project and sources.", systemImage: "folder.badge.plus")
                }
                Button { presentPicker(zip: true) } label: {
                    importRow("Import project ZIP", "Unpack a ZIP into a new workspace.", systemImage: "archivebox")
                }
                Button(action: onNewExample) {
                    importRow("Create SwiftUI example", "Start with an app you can edit and build.", systemImage: "swift")
                }
            } header: { Text("On this device") } footer: {
                Text("Choose the parent folder, not the .xcodeproj bundle. XTool makes an editable copy and leaves your original untouched.")
            }
            .disabled(importTask != nil || client.busy)

            if let importTask {
                Section {
                    ProgressView("Copying into XTool…")
                    Button("Cancel import") { importTask.cancel() }
                }
            }
            if let importError {
                Section {
                    Label(importError, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                }
            }

            IDEProjectManagerView(currentRoot: currentRoot, onOpen: onOpen)
                .disabled(importTask != nil || client.busy)
        }
    }

    private func importRow(_ title: String, _ subtitle: String, systemImage: String) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        } icon: {
            Image(systemName: systemImage).frame(width: 27)
        }
    }

    private func presentPicker(zip: Bool) {
        importError = nil
        do {
            try prepareMutation()
            pickZIP = zip
            showingPicker = true
        } catch {
            importError = String(describing: error)
        }
    }

    private func finishPicker(_ result: Result<[URL], Error>) {
        do {
            guard let picked = try result.get().first else { return }
            let projects = IDEWorkspacePersistence.projects, zip = pickZIP
            let worker = Task.detached(priority: .userInitiated) {
                let scoped = picked.startAccessingSecurityScopedResource()
                defer { if scoped { picked.stopAccessingSecurityScopedResource() } }
                // Files providers may hydrate the selected URL before the
                // coordinated accessor starts. Copy while its scope is alive.
                var coordinationError: NSError?
                var result: Result<URL, Error>?
                NSFileCoordinator().coordinate(readingItemAt: picked, options: [], error: &coordinationError) { source in
                    result = Result {
                        try Task.checkCancellation()
                        return try zip ? MobileWorkspaceImport.expandZIP(source, to: projects)
                            : MobileWorkspaceImport.copyFolder(source, to: projects)
                    }
                }
                if let coordinationError { throw coordinationError }
                guard let result else { throw MobileProjectBuildError.invalid("Files could not open this item. Download it locally and try again.") }
                return try result.get()
            }
            importTask = Task {
                defer { importTask = nil }
                do {
                    let url = try await withTaskCancellationHandler {
                        try await worker.value
                    } onCancel: { worker.cancel() }
                    onOpen(url)
                } catch is CancellationError {
                    importError = "Import cancelled. The original was left unchanged."
                } catch {
                    importError = String(describing: error)
                }
            }
        } catch {
            importError = String(describing: error)
        }
    }
}
