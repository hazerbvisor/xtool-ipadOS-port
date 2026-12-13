import SwiftUI
import UniformTypeIdentifiers
import UIKit
import XToolMobileCore

struct IDEResizeHandle: View {
    @Binding var size: CGFloat
    var vertical = true
    var reversed = false
    var minimum: CGFloat = 160
    var maximum: CGFloat = 400
    @XToolState private var origin: CGFloat?
    var body: some View {
        Rectangle().fill(Color.secondary.opacity(0.25))
            .frame(width: vertical ? 7 : nil, height: vertical ? nil : 7)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                if origin == nil { origin = size }
                let delta = vertical ? value.translation.width : value.translation.height
                size = min(maximum, max(minimum, (origin ?? size) + delta * (reversed ? -1 : 1)))
            }.onEnded { _ in origin = nil })
            .accessibilityLabel("Resize panel")
            .accessibilityAdjustableAction { direction in
                size = min(maximum, max(minimum, size + (direction == .increment ? 20 : -20)))
            }
    }
}

private struct IDEWorkspaceHit: Identifiable, Sendable {
    let url: URL
    let path: String
    let line: Int
    let text: String
    var id: String { "\(path):\(line)" }
}

private struct XIPDocumentPicker: UIViewControllerRepresentable {
    let onResult: (Result<[URL], Error>) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onResult: onResult)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        // Some iPadOS Files providers expose XIP archives but refuse an
        // open-in-place handoff. In that case the file looks enabled yet tapping
        // it does nothing. Force import/copy mode so the provider must hand XTool
        // a local readable copy. XTool deletes that temporary copy after SDK
        // extraction completes or is cancelled.
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onResult: (Result<[URL], Error>) -> Void

        init(onResult: @escaping (Result<[URL], Error>) -> Void) {
            self.onResult = onResult
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onResult(.success(urls))
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onResult(.success([]))
        }
    }
}

struct IDEProjectToolsView: View {
    let root: URL?
    let initialPath: String
    let initialTab: String
    let prepareMutation: () throws -> Void
    let onChanged: () -> Void
    let onOpen: (URL, Int) -> Void
    let canChangeSDK: () -> Bool
    let onSDKChanged: (PreparedToolchain) -> Void
    var frameworkProbeEngine: (any MobileProjectCompiler)? = nil
    var onFrameworkProbeRunningChanged: ((Bool) -> Void)? = nil
    @XToolState private var tab = "Files"
    @XToolState private var path = ""
    @XToolState private var newPath = ""
    @XToolState private var query = ""
    @XToolState private var hits: [IDEWorkspaceHit] = []
    @XToolState private var busy = false
    @XToolState private var message = ""
    @XToolState private var trashedPath: String?
    @XToolState private var trashURL: URL?
    @XToolState private var history: [URL] = []
    @XToolState private var recovered: MobileRecoveredBuildLog?
    @XToolState private var showLog = false
    @XToolState private var pendingBuildDeletion: URL?
    @XToolState private var showDeleteBuildConfirmation = false

    @XToolState private var showingXIPImporter = false
    @XToolState private var sdkImportTask: Task<Void, Never>?
    @XToolState private var sdkImportProgress = 0.0
    @XToolState private var sdkImportStatus = "Choose an Xcode .xip to install its complete iPhoneOS SDK."
    @XToolState private var installedSDKs: [PreparedToolchain.InstalledSDK] = []
    @XToolState private var frameworkInventory: [String] = []
    @XToolState private var frameworkQuery = ""
    @XToolState private var frameworkInventoryError = ""
    @XToolState private var frameworkProbeTask: Task<MobileSDKFrameworkProbeReport, any Error>?
    @XToolState private var frameworkProbeSelected: String?
    @XToolState private var frameworkProbeReport: MobileSDKFrameworkProbeReport?
    @XToolState private var frameworkProbeError = ""

    private var builds: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Builds")
    }

    var body: some View {
        VStack {
            Picker("Tools", selection: $tab) {
                ForEach(["Files", "Search", "Builds", "Windows", "SDK"], id: \.self) {
                    Text($0).tag($0)
                }
            }
            .pickerStyle(.segmented)

            if tab == "Files" {
                Form {
                    Section("Project files") {
                        TextField("Path, e.g. Sources/NewFile.swift", text: $path)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        HStack {
                            Button("Create file") {
                                mutate { root in
                                    let file = try MobileWorkspaceTools.create(path, directory: false, in: root)
                                    onOpen(file, 1)
                                }
                            }
                            Button("Create folder") {
                                mutate { root in
                                    _ = try MobileWorkspaceTools.create(path, directory: true, in: root)
                                }
                            }
                        }
                        TextField("New path for rename", text: $newPath)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button("Rename / move") {
                            mutate { root in
                                _ = try MobileWorkspaceTools.rename(path, to: newPath, in: root)
                                path = newPath
                            }
                        }
                        Button("Move to Trash", role: .destructive) {
                            mutate { root in
                                trashURL = try MobileWorkspaceTools.trash(path, in: root)
                                trashedPath = path
                            }
                        }
                        if let trashURL, let trashedPath {
                            Button("Undo delete: \(trashedPath)") {
                                mutate { root in
                                    let target = try MobileWorkspaceTools.destination(trashedPath, in: root)
                                    guard !FileManager.default.fileExists(atPath: target.path) else {
                                        throw MobileProjectBuildError.invalid("A file already exists at the original path")
                                    }
                                    try FileManager.default.moveItem(at: trashURL, to: target)
                                    self.trashURL = nil
                                    self.trashedPath = nil
                                }
                            }
                        }
                        Text("Paths are relative to the project. Renaming files does not rename Swift symbols or update explicit manifest paths.")
                            .font(.caption)
                    }
                    .disabled(root == nil)
                }
            } else if tab == "Search" {
                HStack {
                    TextField("Search file contents", text: $query)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit { search() }
                    Button("Search") { search() }
                        .disabled(busy || root == nil || query.isEmpty)
                }
                .padding()
                List(hits) { hit in
                    Button { onOpen(hit.url, hit.line) } label: {
                        VStack(alignment: .leading) {
                            Text("\(hit.path):\(hit.line)").font(.caption.bold())
                            Text(hit.text)
                                .font(.system(size: 12, design: .monospaced))
                                .lineLimit(2)
                        }
                    }
                }
            } else if tab == "Builds" {
                HStack {
                    Button("Refresh history") { loadHistory() }
                    Button("Clear module cache") {
                        do {
                            try MobileModuleCache.clear(in: builds)
                            message = "Module cache cleared. The next build will rebuild SDK modules."
                        } catch {
                            message = String(describing: error)
                        }
                    }
                }
                List(history, id: \.self) { folder in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(folder.lastPathComponent).font(.caption)
                            Spacer()
                            Button(role: .destructive) {
                                pendingBuildDeletion = folder
                                showDeleteBuildConfirmation = true
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                        Button("View / share log") {
                            Task {
                                do {
                                    recovered = try await Task.detached {
                                        try MobileBuildLogRecovery.recover(in: folder)
                                    }.value
                                    showLog = true
                                } catch {
                                    message = String(describing: error)
                                }
                            }
                        }
                        if let ipa = (try? FileManager.default.contentsOfDirectory(
                            at: folder,
                            includingPropertiesForKeys: nil
                        ))?.first(where: { $0.pathExtension == "ipa" }) {
                            ShareLink("Export unsigned IPA", item: ipa)
                        }
                    }
                }
            } else if tab == "Windows" {
                IDEWindowsToolsView()
            } else {
                sdkTools
            }

            if busy { ProgressView() }
            Text(message)
                .font(.caption)
                .textSelection(.enabled)
                .padding(.horizontal)
        }
        .padding()
        .navigationTitle("Workspace Tools")
        .onAppear {
            path = initialPath
            tab = initialTab
            loadHistory()
            loadSDKStatus()
        }
        .sheet(isPresented: $showingXIPImporter) {
            XIPDocumentPicker { result in
                showingXIPImporter = false
                beginSDKImport(result)
            }
            .ignoresSafeArea()
        }
        .confirmationDialog(
            "Delete build?",
            isPresented: $showDeleteBuildConfirmation,
            presenting: pendingBuildDeletion
        ) { folder in
            Button("Delete \(folder.lastPathComponent)", role: .destructive) {
                deleteBuild(folder)
            }
            Button("Cancel", role: .cancel) {
                pendingBuildDeletion = nil
            }
        } message: { _ in
            Text("This permanently removes the build folder, build log, and any generated IPA inside it. This cannot be undone.")
        }
        .sheet(isPresented: $showLog) {
            NavigationStack {
                if let recovered {
                    VStack(alignment: .leading) {
                        Text(recovered.summary)
                        ShareLink("Share Build Log", item: recovered.reportURL)
                        ScrollView {
                            Text(recovered.preview)
                                .font(.system(size: 12, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                    .padding()
                    .navigationTitle("Build Log")
                }
            }
        }
    }

    @ViewBuilder
    private var sdkTools: some View {
        Form {
            Section("Xcode SDK Extractor") {
                Label("Extract iPhoneOS SDK from Xcode", systemImage: "shippingbox.and.arrow.backward")
                    .font(.headline)
                Text("XTool asks iPadOS to make a temporary local copy of the Xcode .xip, extracts only iPhoneOS*.sdk into its mobile runtime, then removes the temporary XIP copy. The rest of Xcode is decoded as needed but never stored on disk.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Button {
                    showingXIPImporter = true
                } label: {
                    Label("Choose Xcode .xip…", systemImage: "doc.badge.plus")
                }
                .disabled(sdkImportTask != nil || frameworkProbeTask != nil)

                if sdkImportTask != nil {
                    ProgressView(value: sdkImportProgress)
                    Text(sdkImportStatus)
                        .font(.caption)
                        .textSelection(.enabled)
                    Button("Cancel extraction", role: .destructive) {
                        sdkImportTask?.cancel()
                        sdkImportStatus = "Cancelling…"
                    }
                } else {
                    Text(sdkImportStatus)
                        .font(.caption)
                        .textSelection(.enabled)
                }
            }

            Section("Managed SDKs") {
                if installedSDKs.isEmpty {
                    Text("No SDK found in the managed runtime.")
                        .foregroundStyle(.secondary)
                }
                ForEach(installedSDKs) { sdk in
                    HStack {
                        Image(systemName: sdk.isActive ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(sdk.isActive ? .green : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(sdk.name)
                            Text(sdk.blocker ?? (sdk.isActive ? "Selected in managed runtime" : "Ready to select"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if !sdk.isActive && sdk.blocker == nil {
                            Button("Use SDK") { activateSDK(sdk.name) }
                                .buttonStyle(.bordered)
                                .disabled(sdkImportTask != nil || !canChangeSDK())
                        }
                    }
                    .accessibilityElement(children: .contain)
                }
                Button("Refresh SDK list") { loadSDKStatus() }
                    .disabled(sdkImportTask != nil)
                Text("New versions are installed beside the existing SDK. Choose a compatible SDK to switch or roll back. An SDK import does not update the signed compiler.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Public frameworks") {
                if !frameworkInventoryError.isEmpty {
                    Text(frameworkInventoryError).foregroundStyle(.secondary)
                } else if frameworkInventory.isEmpty {
                    Text("Select a compatible SDK to see its framework inventory.")
                        .foregroundStyle(.secondary)
                } else {
                    DisclosureGroup("\(frameworkInventory.count) frameworks in the selected SDK") {
                        TextField("Search frameworks", text: $frameworkQuery)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        ForEach(frameworkInventory.filter {
                            frameworkQuery.isEmpty || $0.localizedCaseInsensitiveContains(frameworkQuery)
                        }, id: \.self) { name in
                            Button {
                                runFrameworkProbe(name)
                            } label: {
                                HStack {
                                    Text(name).font(.system(.body, design: .monospaced))
                                    Spacer()
                                    if frameworkProbeTask != nil, frameworkProbeSelected == name {
                                        ProgressView().controlSize(.small)
                                    } else {
                                        Image(systemName: "checkmark.shield").foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .disabled(frameworkProbeEngine == nil || frameworkProbeTask != nil
                                      || sdkImportTask != nil || !canChangeSDK())
                            .accessibilityHint("Tests Swift import and Mach-O SDK linking")
                        }
                    }
                    if frameworkProbeTask != nil {
                        Text("Checking \(frameworkProbeSelected ?? "framework")…")
                        Button("Cancel verification", role: .destructive) { frameworkProbeTask?.cancel() }
                    }
                    if let report = frameworkProbeReport,
                       report.sdkName == installedSDKs.first(where: { $0.isActive })?.name {
                        Text("\(report.framework) · arm64 iOS \(report.deploymentTarget)").font(.headline)
                        frameworkProbeStatus("Swift import", report.swiftImport)
                        frameworkProbeStatus("Mach-O link", report.machOLink)
                    }
                    if !frameworkProbeError.isEmpty {
                        Text(frameworkProbeError).textSelection(.enabled)
                    }
                    Text(frameworkProbeEngine == nil
                        ? "Install a compiler engine to verify SDK frameworks."
                        : "Tap a framework to test it. These checks don’t prove every API works or that an app can run.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private func frameworkProbeStatus(_ label: String, _ status: MobileSDKFrameworkProbeReport.Status) -> some View {
        switch status {
        case .passed:
            Label("\(label): passed", systemImage: "checkmark.circle")
        case .failed(let details), .unavailable(let details):
            let result = if case .failed = status { "failed" } else { "unavailable" }
            DisclosureGroup("\(label): \(result)") {
                Text(details).font(.caption).textSelection(.enabled)
            }
        }
    }

    private func runFrameworkProbe(_ framework: String) {
        guard let engine = frameworkProbeEngine, frameworkProbeTask == nil,
              sdkImportTask == nil, canChangeSDK() else { return }
        frameworkProbeSelected = framework
        frameworkProbeReport = nil
        frameworkProbeError = ""
        onFrameworkProbeRunningChanged?(true)
        let probe = Task.detached(priority: .userInitiated) {
            let toolchain = PreparedToolchain(root: try MobileXcodeSDKInstaller.canonicalRuntimeRoot())
            return try MobileSDKFrameworkProbe.run(framework: framework, toolchain: toolchain, engine: engine,
                                                    isCancelled: { Task.isCancelled })
        }
        frameworkProbeTask = probe
        Task { @MainActor in
            defer {
                frameworkProbeTask = nil
                onFrameworkProbeRunningChanged?(false)
            }
            do { frameworkProbeReport = try await probe.value }
            catch is CancellationError { frameworkProbeError = "Verification cancelled." }
            catch { frameworkProbeError = String(describing: error) }
        }
    }

    private func activateSDK(_ name: String) {
        guard sdkImportTask == nil, frameworkProbeTask == nil, canChangeSDK() else {
            sdkImportStatus = "Wait for the current build or import before switching SDKs."
            return
        }
        do {
            let runtime = PreparedToolchain(root: try MobileXcodeSDKInstaller.canonicalRuntimeRoot())
            try runtime.activateInstalledSDK(named: name)
            sdkImportStatus = "Selected \(name). Earlier SDKs remain available for rollback."
            onSDKChanged(runtime)
        } catch {
            sdkImportStatus = "SDK selection unchanged: \(error)"
        }
        loadSDKStatus()
    }

    private func beginSDKImport(_ result: Result<[URL], Error>) {
        guard frameworkProbeTask == nil else { return }
        switch result {
        case .failure(let error):
            sdkImportStatus = "Could not open XIP: \(error.localizedDescription)"
        case .success(let urls):
            guard let url = urls.first else {
                sdkImportStatus = "XIP selection cancelled."
                return
            }
            guard url.pathExtension.lowercased() == "xip" else {
                sdkImportStatus = "That is not an Xcode .xip file. Choose the original .xip downloaded from Apple."
                return
            }
            let hasScope = url.startAccessingSecurityScopedResource()
            let localPickerCopy = url.standardizedFileURL.path.hasPrefix(NSHomeDirectory() + "/")
            sdkImportProgress = 0
            sdkImportStatus = "Opening \(url.lastPathComponent)…"

            sdkImportTask = Task {
                defer {
                    if hasScope { url.stopAccessingSecurityScopedResource() }
                    if localPickerCopy { try? FileManager.default.removeItem(at: url) }
                    Task { @MainActor in
                        sdkImportTask = nil
                        loadSDKStatus()
                    }
                }
                do {
                    let importResult = try await MobileXcodeSDKInstaller.importFromXcodeXIP(url) { update in
                        await MainActor.run {
                            sdkImportProgress = update.progress
                            sdkImportStatus = update.message
                        }
                    }
                    await MainActor.run {
                        sdkImportProgress = 1
                        sdkImportStatus = "\(importResult.activationMessage) \(importResult.filesWritten) SDK files extracted from the archive."
                    }
                } catch is CancellationError {
                    await MainActor.run {
                        sdkImportStatus = "SDK extraction cancelled. The active runtime was left unchanged."
                    }
                } catch {
                    await MainActor.run {
                        sdkImportStatus = "SDK extraction failed: \(error.localizedDescription)"
                    }
                }
            }
        }
    }

    private func loadSDKStatus() {
        installedSDKs = []
        frameworkInventory = []
        frameworkInventoryError = ""
        do {
            let toolchain = PreparedToolchain(root: try MobileXcodeSDKInstaller.canonicalRuntimeRoot())
            installedSDKs = try toolchain.installedSDKs()
            if let active = installedSDKs.first(where: { $0.isActive && $0.blocker == nil }) {
                frameworkInventory = try toolchain.publicFrameworks(in: active.name)
            }
        } catch {
            frameworkInventoryError = String(describing: error)
        }
    }

    private func mutate(_ action: (URL) throws -> Void) {
        guard let root else { return }
        do {
            try prepareMutation()
            try action(root)
            onChanged()
            message = "Project updated."
        } catch {
            message = String(describing: error)
        }
    }

    private func search() {
        guard let root, !query.isEmpty, !busy else { return }
        do {
            try prepareMutation()
        } catch {
            message = String(describing: error)
            return
        }
        busy = true
        let needle = query
        Task {
            let result = await Task.detached { () -> [IDEWorkspaceHit] in
                var result: [IDEWorkspaceHit] = []
                for entry in IDEWorkspaceScanner.scan(root: root, maxDepth: 15) where !entry.isDirectory {
                    guard let values = try? entry.url.resourceValues(forKeys: [.fileSizeKey]),
                          (values.fileSize ?? 0) <= 2_000_000,
                          let text = try? String(contentsOf: entry.url, encoding: .utf8) else {
                        continue
                    }
                    for (index, line) in text.components(separatedBy: "\n").enumerated()
                    where line.localizedCaseInsensitiveContains(needle) {
                        result.append(
                            IDEWorkspaceHit(
                                url: entry.url,
                                path: entry.relativePath,
                                line: index + 1,
                                text: String(line.prefix(500))
                            )
                        )
                        if result.count >= 500 { return result }
                    }
                }
                return result
            }.value
            hits = result
            busy = false
            message = "\(result.count) matching lines (maximum 500)."
        }
    }

    private func loadHistory() {
        let root = builds
        Task {
            history = await Task.detached {
                ((try? FileManager.default.contentsOfDirectory(
                    at: root,
                    includingPropertiesForKeys: nil
                )) ?? [])
                    .filter {
                        FileManager.default.fileExists(
                            atPath: $0.appendingPathComponent("build.log").path
                        )
                    }
                    .sorted { lhs, rhs in
                        let l = (try? lhs.appendingPathComponent("build.log")
                            .resourceValues(forKeys: [.contentModificationDateKey])
                            .contentModificationDate) ?? .distantPast
                        let r = (try? rhs.appendingPathComponent("build.log")
                            .resourceValues(forKeys: [.contentModificationDateKey])
                            .contentModificationDate) ?? .distantPast
                        return l > r
                    }
                    .prefix(50)
                    .map { $0 }
            }.value
        }
    }

    private func deleteBuild(_ folder: URL) {
        let target = folder.standardizedFileURL
        let buildsRoot = builds.standardizedFileURL
        guard target.deletingLastPathComponent() == buildsRoot else {
            message = "Refusing to delete a folder outside the Builds directory."
            pendingBuildDeletion = nil
            return
        }
        do {
            try FileManager.default.removeItem(at: target)
            history.removeAll { $0.standardizedFileURL == target }
            message = "Deleted build \(target.lastPathComponent)."
        } catch {
            message = "Could not delete build: \(error)"
        }
        pendingBuildDeletion = nil
    }
}
