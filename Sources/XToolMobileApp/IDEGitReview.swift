import Foundation
import SwiftUI
import XToolMobileCore

struct IDEGitChange: Identifiable, Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable { case added = "Added", modified = "Modified", deleted = "Deleted" }
    let path: String
    let kind: Kind
    let old: IDEGitHubClient.Baseline?
    let hash: String?
    let mode: String
    let bytes: Int
    var id: String { path }
}

struct IDEGitDiff: Identifiable {
    let file: String
    let lines: [MobileGitReview.Line]?
    let detail: String
    var id: String { file }
}

struct IDEGitDraft: Codable, Identifiable {
    struct File: Codable {
        let change: IDEGitChange
        let contents: Data?
    }
    let id: UUID
    let repository: String
    let branch: String
    let base: String
    let message: String
    let files: [File]
}

struct IDEGitReviewView: View {
    let root: URL
    let prepareMutation: () throws -> Void
    @ObservedObject var client: IDEGitHubClient
    @Environment(\.dismiss) private var dismiss
    @XToolState private var chosen: Set<String> = []
    @XToolState private var message = ""
    @XToolState private var newBranch = ""
    @XToolState private var showingPublish = false
    @XToolState private var presentedDiff = false
    @XToolState private var errorMessage = ""

    private var destination: String {
        let name = newBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? (client.draftCommit?.branch ?? "") : name
    }

    private var unselectedAppIcons: Set<String> {
        let referenced = Set(chosen.flatMap { client.reviewedIconsByManifest[$0] ?? [] })
        let reviewable = Set(client.reviewedChanges.filter { $0.kind != .deleted }.map(\.path))
        return referenced.intersection(reviewable).subtracting(chosen)
    }

    var body: some View {
        NavigationStack {
            Form {
                if client.busy {
                    Section {
                        ProgressView(client.status)
                        if !client.isPublishingRef { Button("Cancel") { client.cancel() } }
                    }
                }
                if let draft = client.draftCommit {
                    draftSection(draft)
                } else {
                    changesSection
                }
                if !client.lastError.isEmpty || !errorMessage.isEmpty {
                    Label(errorMessage.isEmpty ? client.lastError : errorMessage, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                } else if !client.busy {
                    Text(client.status).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            .navigationTitle("Source Control")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }.disabled(client.isPublishingRef)
                }
            }
        }
        .interactiveDismissDisabled(client.isPublishingRef)
        .onAppear { refresh() }
        .onChange(of: client.reviewedChanges) { changed in
            chosen = Set(changed.filter { $0.kind == .modified }.map(\.path))
        }
        .onChange(of: client.displayedDiff?.id) { id in presentedDiff = id != nil }
        .sheet(isPresented: $presentedDiff, onDismiss: { client.clearDiff() }) {
            if let diff = client.displayedDiff { diffSheet(diff) }
        }
        .confirmationDialog("Push this reviewed commit?", isPresented: $showingPublish, titleVisibility: .visible) {
            Button("Push to \(destination)") {
                client.pushDraft(in: root, newBranch: newBranch.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Publish only the listed files to \(client.draftCommit?.repository ?? "GitHub") · \(destination). XTool never force-pushes.")
        }
    }

    private var changesSection: some View {
        Group {
            Section {
                Button(action: refresh) { Label("Refresh local changes", systemImage: "arrow.clockwise") }
                    .disabled(client.busy)
                if client.reviewedChanges.isEmpty {
                    Text("No reviewable changes in this snapshot.").foregroundStyle(.secondary)
                }
                let icons = unselectedAppIcons
                if !icons.isEmpty {
                    Button("Select \(icons.count) app icon files") { chosen.formUnion(icons) }
                        .disabled(client.busy)
                }
                ForEach(client.reviewedChanges) { change in
                    HStack(spacing: 10) {
                        Button {
                            if !chosen.insert(change.path).inserted { chosen.remove(change.path) }
                        } label: {
                            Image(systemName: chosen.contains(change.path) ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(chosen.contains(change.path) ? Color.accentColor : Color.secondary)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("\(chosen.contains(change.path) ? "Exclude" : "Include") \(change.path)")
                        VStack(alignment: .leading) {
                            Text(change.path).font(.subheadline).lineLimit(2)
                            Text(change.kind.rawValue).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Diff") { client.reviewDiff(change, in: root) }
                            .buttonStyle(.borderless)
                    }
                    .disabled(client.busy)
                }
            } header: { Text("Review files") } footer: {
                Text("New files and deletions start unchecked. Sparse checkouts review downloaded files and app icons referenced by mobile manifests. Secret-like and bulky generated files are not suggested.")
            }

            Section("Prepare commit locally") {
                TextField("Commit message", text: $message)
                Button {
                    do {
                        errorMessage = ""
                        try prepareMutation()
                        try client.prepareDraft(in: root, paths: chosen, message: message)
                    } catch {
                        errorMessage = String(describing: error)
                    }
                }
                label: { Label("Stage \(chosen.count) files", systemImage: "checkmark.seal") }
                .disabled(chosen.isEmpty || message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || client.busy)
                Text("Preparing records the exact selected bytes on this iPad. It doesn’t send anything to GitHub.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func draftSection(_ draft: IDEGitDraft) -> some View {
        Group {
            Section("Prepared commit") {
                Text(draft.message).font(.headline)
                Text("\(draft.repository) · \(draft.branch) · \(draft.base.prefix(8))")
                    .font(.caption.monospaced()).foregroundStyle(.secondary)
                ForEach(draft.files.map(\.change)) { file in
                    HStack {
                        Text(file.path).font(.subheadline)
                        Spacer()
                        Text(file.kind.rawValue).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Button("Discard prepared commit", role: .destructive) {
                    do { try client.discardDraft(in: root); refresh() }
                    catch { errorMessage = String(describing: error) }
                }
                .disabled(client.busy)
            }
            Section {
                TextField("New feature branch (optional)", text: $newBranch)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button { showingPublish = true } label: {
                    Label("Review push to \(destination)", systemImage: "arrow.up.circle")
                }.disabled(client.busy || !client.canWriteGit)
            } header: { Text("Publish") } footer: {
                Text(client.canWriteGit
                     ? "Default or protected branches require a new feature branch. A moved remote base stops the push."
                     : "Connect a GitHub token with Contents read/write from the Account tab to publish.")
            }
        }
    }

    private func refresh() {
        errorMessage = ""
        do { try prepareMutation(); try client.reviewChanges(in: root) }
        catch { errorMessage = String(describing: error) }
    }

    private func diffSheet(_ diff: IDEGitDiff) -> some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    Text(diff.detail).font(.caption).foregroundStyle(.secondary).padding(.bottom, 6)
                    if let lines = diff.lines {
                        ForEach(lines) { line in
                            Text(verbatim: String(line.prefix) + " " + line.text)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(line.prefix == "+" ? Color.green : line.prefix == "-" ? Color.red : Color.primary)
                        }
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            }
            .navigationTitle(diff.file)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { presentedDiff = false } }
            }
        }
    }
}
