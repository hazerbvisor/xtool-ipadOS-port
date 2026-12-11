import SwiftUI
import UniformTypeIdentifiers
import XToolMobileCore

@main
struct XToolMobileApp: App {
    var body: some Scene {
        WindowGroup {
            MobileIDEView()
                .preferredColorScheme(.dark)
                .tint(IDETheme.accent)
        }
    }
}

private struct MobileIDEView: View {
    private let capabilities = MobilePlatformCapabilities.current()
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private enum EditorPane: String, Identifiable {
        case primary, secondary
        var id: String { rawValue }
        var title: String { self == .primary ? "Quick Open" : "Open in Second Editor" }
    }

    private enum OverlayPane: String, Identifiable {
        case files, inspector
        var id: String { rawValue }
        var title: String { self == .files ? "Project Files" : "Inspector" }
    }

    private enum OverlayFollowUp {
        case quickOpen(EditorPane)
        case tools(tab: String, path: String)
        case settings
        case folder(FolderImportDestination)
        case inspector
        case previousBuildLog
    }

    @XToolState private var project: MobileProject?
    @XToolState private var buildCheck = ""
    @XToolState private var buildRoutes: [MobileBuildCheck.Entry] = []
    @XToolState private var selectedBuildRoot: URL?
    @XToolState private var buildScan = UUID()
    @XToolState private var scanningBuildRoutes = false
    @XToolState private var isRunningFrameworkProbe = false
    @XToolState private var toolchain: PreparedToolchain?
    @XToolState private var helloPlan: MobileCompilerPlan?
    @XToolState private var compilerEngine: MobileCompilerEngine?
    @XToolState private var compilerEngineStatus = "Not bundled"
    @XToolState private var projectScopeURL: URL?
    @XToolState private var toolchainScopeURL: URL?
    @XToolState private var toolchainSource = "None"
    private enum FolderImportDestination {
        case project
        case toolchain
        case hostResult
    }

    @XToolState private var folderImportDestination: FolderImportDestination = .project
    @XToolState private var showingFolderImporter = false
    @XToolState private var folderImportError: String?
    @XToolState private var logLines: [String] = ["xtool mobile ready"]
    @XToolState private var attemptedBundledRuntimeDiscovery = false
    @XToolState private var attemptedCompilerEngineDiscovery = false
    @XToolState private var isPreparingBundledRuntime = false
    @XToolState private var isCompilingHello = false
    @XToolState private var isRunningNativeProbe = false
    @XToolState private var projectBuildProgress: MobileBuildProgress?
    @XToolState private var buildAttempt = IDEBuildAttempt<MobileProjectBuildOutput>()
    @XToolState private var buildEvents: [MobileBuildEvent] = []
    @XToolState private var diagnosticsRoot: URL?
    @XToolState private var doctorReport: MobileBuildDoctor.Report?
    @XToolState private var doctorRequest = UUID()
    @XToolState private var checkingDoctor = false
    @XToolState private var projectSDK: MobileProjectSDKSelection.Selection?
    @XToolState private var installedSDKChoices: [PreparedToolchain.InstalledSDK] = []
    @XToolState private var sdkSelectionError: String?
    @XToolState private var hostArtifact: MobileHostArtifactBundle?
    @XToolState private var hostArtifactScopeURL: URL?
    @XToolState private var isVerifyingHostArtifact = false
    @XToolState private var showingHostArtifact = false
    @XToolState private var previousBuildLog: MobileRecoveredBuildLog?
    @XToolState private var showingPreviousBuildLog = false
    @XToolState private var attemptedBuildLogRecovery = false
    @XToolState private var showingTools = false
    @XToolState private var showingWorkspaceLauncher = false
    @XToolState private var launcherTab: IDEWorkspaceLauncherView.Tab = .open
    @XToolState private var showingGitReview = false
    @XToolState private var showingProjectSettings = false
    @XToolState private var showingLibraryCompatibility = false
    @XToolState private var showingSymbols = false
    @XToolState private var initialSymbol = ""
    @XToolState private var symbolOrigin: URL?
    @XToolState private var symbolLine: Int?
    @XToolState private var symbolColumn: Int?
    @XToolState private var showingRunPreview = false
    @AppStorage("xtool.workspace.lastOwned") private var lastOwnedWorkspace = ""
    @XToolState private var attemptedWorkspaceRestore = false
    @XToolState private var showingAssistant = false
    @StateObject private var assistantClient = IDECodexChat()
    @StateObject private var githubClient = IDEGitHubClient()
    @XToolState private var toolsPath = ""
    @XToolState private var toolsTab = "Files"
    @XToolState private var findVisible = false
    @XToolState private var findText = ""
    @XToolState private var replacement = ""
    @XToolState private var editorCommand: IDEEditorCommand?
    @AppStorage("xtool.workspace.split") private var splitEditor = false
    @XToolState private var focusedEditorPane: EditorPane = .primary
    @XToolState private var quickOpenPane: EditorPane?
    @XToolState private var overlayPane: OverlayPane?
    @XToolState private var overlayFollowUp: OverlayFollowUp?
    @XToolState private var recentFileIDs: [URL] = []
    @XToolState private var quickOpenIndex: [MobileQuickOpen.Entry] = []
    @XToolState private var collapsedFolders: Set<URL> = []
    @XToolState private var secondDocumentID: URL?
    @XToolState private var navigatorWidth: CGFloat = 226
    @XToolState private var inspectorWidth: CGFloat = 252
    @XToolState private var consoleHeight: CGFloat = 215
    @XToolState private var diagnostics: [MobileSourceDiagnostic] = []
    @XToolState private var completionSymbols: [String] = []
    @XToolState private var buildPhase = ""
    @XToolState private var completedSteps = 0
    @XToolState private var totalSteps = 1
    @XToolState private var lastAIEdit: MobileWorkspaceTools.AppliedEdits?

    @AppStorage("xtool.workspace.filesVisible") private var navigatorVisible = true
    @AppStorage("xtool.workspace.inspectorVisible") private var inspectorVisible = false
    @AppStorage("xtool.workspace.buildDockVisible") private var consoleVisible = false
    @XToolState private var navigatorSearch = ""
    @XToolState private var navigatorEntries: [IDEFileEntry] = []
    @XToolState private var documents: [IDEDocument] = []
    @XToolState private var activeDocumentID: URL?
    @XToolState private var selectedInspectorTab: InspectorTab = .file

    var body: some View {
        GeometryReader { geometry in
            workspaceLayout(in: geometry.size)
        }
        .foregroundStyle(IDETheme.ink)
        .background(IDETheme.canvas.ignoresSafeArea())
        .onAppear {
            restoreWorkspaceIfNeeded()
            if !attemptedBuildLogRecovery {
                attemptedBuildLogRecovery = true
                recoverPreviousBuildLog(automaticallyPresent: true)
            }
            discoverCompilerEngineIfNeeded()
            discoverBundledRuntimeIfNeeded()
        }
        // Use a single presenter so the two folder routes cannot compete.
        .fileImporter(
            isPresented: $showingFolderImporter,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            switch folderImportDestination {
            case .project:
                importProject(result)
            case .toolchain:
                importToolchain(result)
            case .hostResult:
                importHostResult(result)
            }
        }
        .alert("Couldn’t Complete the Action", isPresented: Binding(
            get: { folderImportError != nil },
            set: { isPresented in if !isPresented { folderImportError = nil } }
        )) {
            Button("OK", role: .cancel) { folderImportError = nil }
        } message: {
            Text(folderImportError ?? "")
        }
        .sheet(isPresented: $showingTools) { workspaceToolsSheet }
        .sheet(isPresented: $showingWorkspaceLauncher) { workspaceLauncher }
        .sheet(isPresented: $showingGitReview) {
            if let root = project?.root {
                IDEGitReviewView(root: root, prepareMutation: saveAllDocuments, client: githubClient)
            }
        }
        .sheet(isPresented: $showingProjectSettings) {
            if let root = activeBuildRoot {
                IDEProjectSettingsView(root: root, onSave: refreshFilesAfterMutation)
            }
        }
        .sheet(isPresented: $showingLibraryCompatibility) {
            if let root = activeBuildRoot { IDELibraryCompatibilitySheet(root: root) }
        }
        .sheet(isPresented: $showingSymbols) {
            if let root = project?.root {
                IDESymbolNavigator(root: root, drafts: projectChatFiles, initialQuery: initialSymbol,
                    origin: symbolOrigin, line: symbolLine ?? 0, column: symbolColumn ?? 0,
                    onOpen: { url, line, column in
                        showingSymbols = false
                        openLocation(url, line: line, column: column)
                    })
            }
        }
        .sheet(isPresented: $showingRunPreview) {
            IDERunPreview(source: activeDocument?.text ?? "", filename: activeDocument?.title ?? "", buildExport: buildAttempt.export)
        }
        .sheet(isPresented: $showingHostArtifact, onDismiss: releaseHostArtifact) {
            if let hostArtifact { IDEHostResultSheet(bundle: hostArtifact) }
        }
        .sheet(isPresented: $showingAssistant) { assistantSheet }
        .sheet(item: $quickOpenPane) { pane in
            IDEQuickOpenView(
                entries: quickOpenIndex, recent: recentFileIDs, heading: pane.title,
                onOpen: { id in
                    quickOpenPane = nil
                    if let entry = navigatorEntries.first(where: { $0.id == id }) {
                        openFile(entry, in: pane)
                    }
                },
                onDismiss: { quickOpenPane = nil }
            )
            .presentationDetents([.medium, .large])
        }
        .sheet(item: $overlayPane, onDismiss: presentOverlayFollowUp) { pane in
            NavigationStack {
                Group {
                    if pane == .files { navigatorPanel }
                    else { inspectorPanel }
                }
                .navigationTitle(pane.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { overlayPane = nil }
                    }
                }
            }
        }
        .sheet(isPresented: $showingPreviousBuildLog) {
            NavigationStack {
                VStack(alignment: .leading, spacing: 12) {
                    if let previousBuildLog {
                        Text(previousBuildLog.summary)
                            .font(.headline)
                        ShareLink(item: previousBuildLog.reportURL) {
                            Label("Share Build Log", systemImage: "square.and.arrow.up")
                        }
                        ScrollView {
                            Text(previousBuildLog.preview)
                                .font(.system(size: 12, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding()
                .navigationTitle("Previous Build Log")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showingPreviousBuildLog = false }
                    }
                }
            }
        }
    }

    // MARK: - IDE chrome

    private func workspaceLayout(in size: CGSize) -> some View {
        let canDockNavigator = size.width >= 730 && !dynamicTypeSize.isAccessibilitySize
        let canDockInspector = size.width >= 1050 && !dynamicTypeSize.isAccessibilitySize
        let hasNavigator = project != nil && navigatorVisible && canDockNavigator
        let hasInspector = inspectorVisible && canDockInspector
        let navigatorSize = min(navigatorWidth, size.width * 0.34)
        let inspectorSize = min(inspectorWidth, size.width * 0.28)
        let editorWidth = size.width - (hasNavigator ? navigatorSize + 8 : 0) - (hasInspector ? inspectorSize + 8 : 0)
        let showDock = consoleVisible && (project != nil || isBuilding || logLines.count > 1)
        let dockSize = min(consoleHeight, max(118, size.height * 0.38))

        return VStack(spacing: 0) {
            topToolbar(
                regular: size.width >= 920 && !dynamicTypeSize.isAccessibilitySize,
                textualActions: size.width >= 500 && !dynamicTypeSize.isAccessibilitySize,
                canDockNavigator: canDockNavigator,
                canDockInspector: canDockInspector
            )
            dividerLine

            HStack(spacing: 0) {
                if hasNavigator {
                    navigatorPanel.frame(width: navigatorSize)
                    IDEResizeHandle(size: $navigatorWidth, minimum: 175, maximum: 320)
                }

                VStack(spacing: 0) {
                    if !documents.isEmpty { editorTabs }
                    editorWorkspace(width: editorWidth, height: size.height - (showDock ? dockSize : 0))
                    if showDock {
                        IDEResizeHandle(size: $consoleHeight, vertical: false, reversed: true, minimum: 120, maximum: 460)
                        consolePanel.frame(height: dockSize)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()

                if hasInspector {
                    IDEResizeHandle(size: $inspectorWidth, reversed: true, minimum: 215, maximum: 320)
                    inspectorPanel.frame(width: inspectorSize)
                }
            }

            dividerLine
            statusBar
        }
    }

    private var dividerLine: some View {
        Rectangle().fill(IDETheme.border).frame(height: 1).accessibilityHidden(true)
    }

    private func topToolbar(
        regular: Bool, textualActions: Bool, canDockNavigator: Bool, canDockInspector: Bool
    ) -> some View {
        HStack(spacing: regular ? 8 : 2) {
            IDEBrandMark(size: regular ? 34 : 28)
                .padding(.trailing, regular ? 2 : 0)
            if regular {
                VStack(alignment: .leading, spacing: 1) {
                    Text(project?.name ?? "XTool")
                        .font(.headline.weight(.semibold)).lineLimit(1)
                        .truncationMode(.middle)
                    Text(project == nil ? "MOBILE WORKSPACE" : "PROJECT WORKSPACE")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .tracking(0.65).foregroundStyle(IDETheme.muted).lineLimit(1)
                }
                .frame(maxWidth: 178, alignment: .leading)
                .accessibilityElement(children: .combine)
            }

            if project != nil {
                Button { toggleNavigator(docked: canDockNavigator) } label: {
                    Image(systemName: "sidebar.left")
                }
                .buttonStyle(IDEChromeButton(selected: canDockNavigator ? navigatorVisible : overlayPane == .files))
                .accessibilityLabel("Project Files")
                .help("Show or hide project files")

                Button { showQuickOpen(in: focusedEditorPane) } label: {
                    if regular {
                        Label("Quick Open", systemImage: "magnifyingglass")
                    } else {
                        Image(systemName: "magnifyingglass")
                    }
                }
                .buttonStyle(IDEChromeButton())
                .accessibilityLabel("Quick Open")
                .help("Quick Open (⌘P)")
                .keyboardShortcut("p", modifiers: .command)
            }

            if regular, !buildRoutes.isEmpty {
                routeMenu
            }

            Spacer(minLength: 0)
            Button { openWorkspaceLauncher() } label: {
                if textualActions { Label("Open", systemImage: "folder") }
                else { Image(systemName: "folder") }
            }
            .buttonStyle(IDEChromeButton(emphasis: .outlined))
            .accessibilityLabel("Open Workspace")
            .keyboardShortcut("o", modifiers: .command)
            .disabled(isBuilding || assistantClient.busy || githubClient.busy)

            Button { runCurrentBuild() } label: {
                HStack(spacing: 6) {
                    if isBuildingProject { ProgressView().controlSize(.small).tint(IDETheme.accentInk) }
                    else { Image(systemName: "play.fill") }
                    if textualActions { Text(isBuildingProject ? "Building" : "Build") }
                }
            }
            .buttonStyle(IDEChromeButton(emphasis: .primary))
            .accessibilityLabel(isBuildingProject ? "Building project" : "Build Project")
            .keyboardShortcut("b", modifiers: .command)
            .help("Build an unsigned IPA (⌘B)")
            .disabled(project == nil || !nativePipelineReady || isBuilding || scanningBuildRoutes || githubClient.busy)

            if regular {
                Button { consoleVisible.toggle() } label: { Image(systemName: "rectangle.bottomthird.inset.filled") }
                    .buttonStyle(IDEChromeButton(selected: consoleVisible))
                    .accessibilityLabel(consoleVisible ? "Hide Build Dock" : "Show Build Dock")
                Button { toggleInspector(docked: canDockInspector) } label: { Image(systemName: "sidebar.right") }
                    .buttonStyle(IDEChromeButton(selected: canDockInspector ? inspectorVisible : overlayPane == .inspector))
                    .accessibilityLabel("Inspector")
            }

            workspaceMenu(givesPanelActions: !regular, canDockInspector: canDockInspector)
        }
        .padding(.horizontal, regular ? 14 : 8)
        .padding(.vertical, 5)
        .frame(minHeight: 55)
        .background(IDETheme.chrome)
    }

    private func workspaceMenu(givesPanelActions: Bool, canDockInspector: Bool) -> some View {
        Menu {
            Section("Workspace") {
                Button("Open Folder Directly…", systemImage: "folder") { presentFolderImporter(.project) }
                    .disabled(isBuilding || assistantClient.busy)
                Button("Open from GitHub…", systemImage: "arrow.triangle.branch") { showWorkspaceLauncher(.github) }
                    .disabled(isBuilding)
                Button("Source Control", systemImage: "arrow.triangle.branch") { showingGitReview = true }
                    .disabled(project == nil || isBuilding || githubClient.busy)
                Button("Project Settings", systemImage: "gearshape") { openProjectSettings() }
                    .disabled(project == nil || isBuilding)
                Button("Host Build Result…", systemImage: "archivebox") { presentFolderImporter(.hostResult) }
                    .disabled(isBuilding || isVerifyingHostArtifact)
                Button("New Example App", systemImage: "plus.app") { createAppProject() }
                    .disabled(isBuilding)
                Button("Workspace Tools", systemImage: "slider.horizontal.3") { toolsTab = "Files"; showingTools = true }
                    .disabled(isBuilding)
                Button("SDK Manager", systemImage: "shippingbox") { toolsTab = "SDK"; showingTools = true }
                    .disabled(isBuilding)
                Button("Assistant", systemImage: "bubble.left.and.bubble.right") { showingAssistant = true }
                    .keyboardShortcut("j", modifiers: [.command, .shift])
                    .disabled(isBuilding)
            }

            Section("Editor") {
                Button("Save File", systemImage: "square.and.arrow.down") { saveActiveDocument() }
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(activeDocument?.isDirty != true || isBuilding)
                Button("Save All", systemImage: "square.and.arrow.down.on.square") {
                    do { try saveAllDocuments() } catch { appendLog("Save failed: \(error)") }
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(isBuilding)
                Button("Find in File", systemImage: "text.magnifyingglass") { findVisible.toggle() }
                    .keyboardShortcut("f", modifiers: .command)
                    .disabled(activeDocument == nil)
                Button("Go to Symbol", systemImage: "function") { showSymbols() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                    .disabled(project == nil)
                Button("Run & Preview", systemImage: "macwindow") { showingRunPreview = true }
                    .disabled(project == nil)
                Button("Search Workspace", systemImage: "magnifyingglass") { toolsTab = "Search"; showingTools = true }
                    .keyboardShortcut("f", modifiers: [.command, .shift])
                    .disabled(project == nil || isBuilding)
                Button(splitEditor ? "Close Second Editor" : "Split Editor", systemImage: "rectangle.split.2x1") {
                    toggleSplitEditor()
                }
                .keyboardShortcut("\\", modifiers: .command)
                .disabled(project == nil)
                Button("Close File", systemImage: "xmark") { if let id = focusedDocumentID { closeDocument(id) } }
                    .keyboardShortcut("w", modifiers: .command)
                    .disabled(activeDocument == nil)
            }
            Section("Build") {
                Button("Open Build Doctor", systemImage: "stethoscope") { showBuildDetails() }
                    .disabled(project == nil)
                Button("Fresh Build", systemImage: "arrow.clockwise") { buildProjectIPA(cacheMode: .fresh) }
                    .disabled(project == nil || !nativePipelineReady || isBuilding || scanningBuildRoutes || githubClient.busy)
                Button("Check Prebuilt Libraries", systemImage: "shippingbox") { showingLibraryCompatibility = true }
                    .disabled(project == nil || isBuilding)
            }

            if givesPanelActions {
                Section("Panels") {
                    Button(consoleVisible ? "Hide Build Dock" : "Show Build Dock", systemImage: "rectangle.bottomthird.inset.filled") {
                        consoleVisible.toggle()
                    }
                    Button("Inspector", systemImage: "sidebar.right") { toggleInspector(docked: canDockInspector) }
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(IDETheme.muted)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Workspace Actions")
    }

    private var selectedRoute: MobileBuildCheck.Entry? {
        buildRoutes.first { $0.root == selectedBuildRoot }
    }

    private var routeMenu: some View {
        Menu {
            ForEach(buildRoutes) { entry in
                Button {
                    selectBuildRoute(entry)
                } label: {
                    Label(entry.relativePath == "." ? entry.root.lastPathComponent : entry.relativePath,
                          systemImage: entry.root == selectedBuildRoot ? "checkmark" : "folder")
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "scope").foregroundStyle(IDETheme.accent)
                Text(selectedRoute.map { $0.relativePath == "." ? $0.root.lastPathComponent : $0.relativePath } ?? "Target")
                    .lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.up.chevron.down").font(.caption2)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(IDETheme.ink)
            .padding(.horizontal, 9).frame(minHeight: 44).frame(maxWidth: 172)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Choose Build Target")
        .disabled(isBuilding || scanningBuildRoutes)
    }

    private func toggleNavigator(docked: Bool) {
        if docked { navigatorVisible.toggle() }
        else { overlayPane = .files }
    }

    private func toggleInspector(docked: Bool) {
        if docked { inspectorVisible.toggle() }
        else { overlayPane = .inspector }
    }

    private var navigatorPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("FILES")
                    .font(.caption.weight(.bold)).tracking(1.05)
                    .foregroundStyle(IDETheme.muted)
                Spacer()
                Button { afterOverlay(.tools(tab: "Files", path: "")) } label: {
                    Image(systemName: "ellipsis")
                }
                .buttonStyle(IDEChromeButton())
                .accessibilityLabel("File Actions")
                .disabled(project == nil || isBuilding)
            }
            .padding(.leading, 15)
            .padding(.trailing, 5)

            HStack(spacing: 8) {
                Image(systemName: "line.3.horizontal.decrease")
                    .font(.caption.weight(.semibold)).foregroundStyle(IDETheme.muted)
                TextField("Filter files", text: $navigatorSearch)
                    .font(.subheadline)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 38)
            .background(IDETheme.raised, in: RoundedRectangle(cornerRadius: 7))
            .padding(.horizontal, 11)
            .padding(.bottom, 8)
            dividerLine

            if let project {
                HStack(spacing: 7) {
                    Image(systemName: "folder.fill").foregroundStyle(IDETheme.accent)
                    Text(project.name).lineLimit(1).foregroundStyle(IDETheme.ink)
                    Spacer(minLength: 2)
                    if buildRoutes.count > 1 { routeMenu }
                }
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 13)
                .padding(.vertical, 7)
                .accessibilityElement(children: .contain)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(filteredNavigatorEntries) { entry in
                            navigatorRow(entry)
                        }
                    }
                    .padding(.horizontal, 7)
                    .padding(.bottom, 8)
                }
                dividerLine
                Button { showBuildDetails() } label: {
                    Label(buildStatusTitle, systemImage: buildStatusSymbol)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .foregroundStyle(buildStatusColor)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(IDEChromeButton())
                .padding(.horizontal, 5)
                .help(buildCheck)
                .accessibilityHint("Shows Build Check and compiler settings")
                .contextMenu {
                    Button("Refresh Build Check") { checkBuildRoutes(for: project.root) }
                        .disabled(isBuilding || scanningBuildRoutes)
                }
            } else {
                Text("Open a workspace to browse its files.")
                    .font(.subheadline).foregroundStyle(IDETheme.muted).padding(15)
                Spacer()
            }
        }
        .frame(maxHeight: .infinity)
        .background(IDETheme.panel)
    }

    private func navigatorRow(_ entry: IDEFileEntry) -> some View {
        let selected = focusedDocumentID == entry.id
        return Button {
            if entry.isDirectory {
                if collapsedFolders.contains(entry.id) { collapsedFolders.remove(entry.id) }
                else { collapsedFolders.insert(entry.id) }
            } else {
                if overlayPane == .files { overlayPane = nil }
                openFile(entry, in: focusedEditorPane)
            }
        } label: {
            HStack(spacing: 6) {
                Color.clear.frame(width: CGFloat(min(entry.depth, 9)) * 8, height: 1)
                Image(systemName: entry.isDirectory ? (collapsedFolders.contains(entry.id) ? "chevron.right" : "chevron.down") : entry.systemImage)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(entry.isDirectory ? IDETheme.muted : IDETheme.accent)
                    .frame(width: 17)
                Text(entry.name)
                    .font(.caption.weight(selected ? .semibold : .regular))
                    .foregroundStyle(IDETheme.ink)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 7)
            .frame(minHeight: 36)
            .contentShape(Rectangle())
            .background(selected ? IDETheme.accent.opacity(0.13) : .clear, in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(entry.isDirectory
            ? (collapsedFolders.contains(entry.id) ? "Expand folder" : "Collapse folder")
            : "Opens in the focused editor")
        .contextMenu {
            Button("File Actions…") { afterOverlay(.tools(tab: "Files", path: entry.relativePath)) }
                .disabled(isBuilding)
            if !entry.isDirectory {
                Button("Open in Second Editor") {
                    overlayPane = nil
                    splitEditor = true
                    openFile(entry, in: .secondary)
                }
            }
        }
    }

    private var buildStatusTitle: String {
        if isBuildingProject { return buildPhase.isEmpty ? "Building" : buildPhase }
        if isPreparingBundledRuntime { return "Preparing SDK" }
        if isVerifyingHostArtifact { return "Verifying host result" }
        if scanningBuildRoutes { return "Checking targets" }
        if project == nil { return engineReady ? "Compiler ready" : "Compiler setup" }
        if !engineReady { return "Compiler setup" }
        if let unsuccessful = buildAttempt.status.unsuccessfulSummary { return unsuccessful }
        if buildAttempt.export?.isPrevious == false { return "IPA ready" }
        return selectedRoute?.route.rawValue ?? "Build Check"
    }

    private var buildStatusSymbol: String {
        if isBuilding || scanningBuildRoutes { return "gearshape.2" }
        if !engineReady { return "exclamationmark.circle" }
        if buildAttempt.status == .failed { return "exclamationmark.circle" }
        if buildAttempt.status == .cancelled { return "stop.circle" }
        if buildAttempt.export?.isPrevious == false || selectedRoute?.permitsLocalBuild == true || project == nil { return "checkmark.circle" }
        return "info.circle"
    }

    private var buildStatusColor: Color {
        if isBuilding || scanningBuildRoutes { return IDETheme.accent }
        if !engineReady { return IDETheme.warning }
        if buildAttempt.status == .failed { return IDETheme.failure }
        if buildAttempt.status == .cancelled { return IDETheme.warning }
        if buildAttempt.export?.isPrevious == false || selectedRoute?.permitsLocalBuild == true || project == nil { return IDETheme.success }
        return IDETheme.muted
    }

    private var activeBuildRoot: URL? { selectedBuildRoot ?? project?.root }

    private func showBuildDetails() {
        selectedInspectorTab = .build
        checkDoctor()
        // Use the sheet for this explicit detail action; the normal inspector
        // toggle still keeps the docked pane persistent on wide iPad windows.
        if overlayPane != .inspector { afterOverlay(.inspector) }
    }

    private func afterOverlay(_ action: OverlayFollowUp) {
        if overlayPane != nil {
            overlayFollowUp = action
            overlayPane = nil
        } else {
            runOverlayFollowUp(action)
        }
    }

    private func presentOverlayFollowUp() {
        guard let queued = overlayFollowUp else { return }
        overlayFollowUp = nil
        runOverlayFollowUp(queued)
    }

    private func runOverlayFollowUp(_ action: OverlayFollowUp) {
        switch action {
        case .quickOpen(let pane):
            quickOpenPane = pane
        case .tools(let tab, let path):
            toolsTab = tab
            toolsPath = path
            showingTools = true
        case .settings:
            showingProjectSettings = true
        case .folder(let destination):
            presentFolderImporter(destination)
        case .inspector:
            overlayPane = .inspector
        case .previousBuildLog:
            showingPreviousBuildLog = true
        }
    }

    private var editorTabs: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 1) {
                ForEach(documents) { document in
                    let selected = focusedDocumentID == document.id
                    HStack(spacing: 0) {
                        Button {
                            assignDocument(document.id, to: focusedEditorPane)
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: document.language == .swift ? "swift" : "doc.text")
                                    .foregroundStyle(IDETheme.accent)
                                Text(document.title).lineLimit(1)
                                if document.isDirty {
                                    Circle().fill(IDETheme.warning).frame(width: 6, height: 6)
                                        .accessibilityLabel("Unsaved")
                                }
                            }
                            .font(.caption.weight(selected ? .semibold : .regular))
                            .foregroundStyle(selected ? IDETheme.ink : IDETheme.muted)
                            .padding(.horizontal, 10)
                            .frame(minHeight: 43)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .contextMenu {
                            Button("Open in Second Editor") {
                                splitEditor = true
                                assignDocument(document.id, to: .secondary)
                            }
                            Button("Close \(document.title)") { closeDocument(document.id) }
                        }

                        if selected {
                            Button { closeDocument(document.id) } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(IDETheme.muted)
                                    .frame(width: 39, height: 43)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Close \(document.title)")
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if selected {
                            Rectangle().fill(IDETheme.accent).frame(height: 2).accessibilityHidden(true)
                        }
                    }
                    .background(selected ? IDETheme.editor : .clear)
                }
            }
            .padding(.horizontal, 8)
        }
        .background(IDETheme.chrome)
        .overlay(alignment: .bottom) { dividerLine }
    }

    @ViewBuilder
    private func editorWorkspace(width: CGFloat, height: CGFloat) -> some View {
        if project == nil && documents.isEmpty {
            welcomeWorkspace
        } else if splitEditor, project != nil, height >= 380 {
            let horizontal = width >= 640
            let axes = horizontal ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            axes {
                editorPane(.primary, document: document(for: activeDocumentID))
                if horizontal { Rectangle().fill(IDETheme.border).frame(width: 1) }
                else { dividerLine }
                editorPane(.secondary, document: document(for: secondDocumentID))
            }
        } else if splitEditor && project != nil {
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    Button("First Editor") { focusEditor(.primary) }
                        .buttonStyle(IDEChromeButton(selected: focusedEditorPane == .primary))
                    Button("Second Editor") { focusEditor(.secondary) }
                        .buttonStyle(IDEChromeButton(selected: focusedEditorPane == .secondary))
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .background(IDETheme.chrome)
                editorPane(focusedEditorPane, document: activeDocument)
            }
        } else {
            editorPane(.primary, document: document(for: activeDocumentID))
        }
    }

    @ViewBuilder
    private func editorPane(_ pane: EditorPane, document: IDEDocument?) -> some View {
        VStack(spacing: 0) {
            if document != nil || splitEditor {
                HStack(spacing: 6) {
                    Button {
                        focusEditor(pane)
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: "doc.text")
                                .foregroundStyle(focusedEditorPane == pane ? IDETheme.accent : IDETheme.muted)
                            Text(document.map(documentPath) ?? (pane == .primary ? "First Editor" : "Second Editor"))
                                .lineLimit(1).truncationMode(.middle)
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(IDETheme.muted)
                        .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(document?.title ?? (pane == .primary ? "First Editor" : "Second Editor"))
                    .accessibilityHint("Focuses this editor pane")
                    if let document {
                        Button {
                            focusEditor(pane)
                            saveActiveDocument()
                        } label: { Image(systemName: "square.and.arrow.down") }
                        .buttonStyle(IDEChromeButton())
                        .accessibilityLabel("Save \(document.title)")
                        .disabled(!document.isDirty || isBuilding)
                    }
                    if splitEditor {
                        Button { showQuickOpen(in: pane) } label: { Image(systemName: "magnifyingglass") }
                            .buttonStyle(IDEChromeButton())
                            .accessibilityLabel(pane == .primary ? "Open in First Editor" : "Open in Second Editor")
                    }
                }
                .padding(.horizontal, 12)
                .background(IDETheme.panel)
                dividerLine
            }

            if let document {
                IDECodeEditor(
                    text: textBinding(for: document.id),
                    language: document.language,
                    command: focusedDocumentID == document.id ? editorCommand : nil,
                    symbols: completionSymbols,
                    diagnostics: diagnosticsFor(document.url),
                    editable: !githubClient.busy,
                    onLookupAt: { word, line, column in
                        showSymbols(word, origin: document.url, line: line, column: column)
                    },
                    onBeginEditing: { focusEditor(pane) }
                )
                .id(document.id)
                if focusedEditorPane == pane, findVisible { findBar }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Image(systemName: pane == .primary ? "doc.text.magnifyingglass" : "rectangle.split.2x1")
                        .font(.title2).foregroundStyle(IDETheme.accent)
                    Text(pane == .primary ? "Open a source file" : "Choose a file for this pane")
                        .font(.title3.weight(.semibold))
                    Text(pane == .primary
                         ? "Browse the project files or use Quick Open to jump straight to a name."
                         : "Compare or edit two different files without leaving the workspace.")
                        .font(.subheadline)
                        .foregroundStyle(IDETheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    Button { showQuickOpen(in: pane) } label: {
                        Label("Quick Open", systemImage: "magnifyingglass")
                    }
                    .buttonStyle(IDEChromeButton(emphasis: .outlined))
                }
                .padding(22)
                .frame(maxWidth: 380, alignment: .leading)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(IDETheme.editor)
    }

    private var welcomeWorkspace: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 17) {
                IDEBrandMark(size: 60)
                VStack(alignment: .leading, spacing: 8) {
                    Text("XTOOL MOBILE")
                        .font(.system(.caption, design: .monospaced).weight(.bold))
                        .tracking(2.1)
                        .foregroundStyle(IDETheme.accent)
                    Text("Open a workspace")
                        .font(.system(.largeTitle, design: .default, weight: .bold))
                        .foregroundStyle(IDETheme.ink)
                    Text("Edit your project on iPad. Build an unsigned IPA with a compatible SDK and compiler.")
                        .font(.body)
                        .foregroundStyle(IDETheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { welcomeButtons }
                    VStack(alignment: .leading, spacing: 8) { welcomeButtons }
                }
                .padding(.top, 4)

                dividerLine.padding(.top, 9)

                Button {
                    toolsTab = "SDK"
                    showingTools = true
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Image(systemName: buildStatusSymbol)
                            .foregroundStyle(buildStatusColor)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(engineReady ? "Compiler ready" : "Compiler & SDK")
                                .font(.subheadline.weight(.semibold)).foregroundStyle(IDETheme.ink)
                            Text(toolchain.map(sdkDisplayName) ?? "Manage the SDK used for local builds")
                                .font(.caption).foregroundStyle(IDETheme.muted)
                        }
                        Spacer(minLength: 5)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold)).foregroundStyle(IDETheme.muted)
                    }
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isBuilding)
                .accessibilityElement(children: .combine)
            }
            .frame(maxWidth: 510, alignment: .leading)
            .padding(.horizontal, 26)
            .padding(.vertical, 38)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(IDETheme.canvas)
    }

    @ViewBuilder
    private var welcomeButtons: some View {
        Button(action: openWorkspaceLauncher) {
            Label("Open Workspace", systemImage: "folder")
        }
        .buttonStyle(IDEChromeButton(emphasis: .primary))
        .disabled(isBuilding || assistantClient.busy || githubClient.busy)
        Button("New Example", systemImage: "plus.app", action: createAppProject)
            .buttonStyle(IDEChromeButton(emphasis: .outlined))
            .disabled(isBuilding)
    }

    private func document(for id: URL?) -> IDEDocument? {
        guard let id else { return nil }
        return documents.first { $0.id == id }
    }

    private func documentPath(_ document: IDEDocument) -> String {
        navigatorEntries.first { $0.id == document.id }?.relativePath ?? document.title
    }

    private var inspectorPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("INSPECTOR")
                .font(.caption.weight(.bold)).tracking(1.0)
                .foregroundStyle(IDETheme.muted)
                .padding(.horizontal, 15)
                .padding(.top, 14)
                .padding(.bottom, 5)

            Picker("Inspector Section", selection: $selectedInspectorTab) {
                ForEach(InspectorTab.allCases) { tab in
                    Label(tab.rawValue, systemImage: tab.systemImage).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 11)
            .padding(.bottom, 11)

            dividerLine
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch selectedInspectorTab {
                    case .file: fileInspector
                    case .target: targetInspector
                    case .build: buildInspector
                    }
                }
                .padding(15)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(IDETheme.panel)
    }

    @ViewBuilder
    private var fileInspector: some View {
        inspectorHeading("File Inspector")
        if let document = activeDocument {
            inspectorRow("Name", document.title)
            inspectorRow("Type", document.language.rawValue)
            inspectorRow("State", document.isDirty ? "Modified" : "Saved")
            inspectorRow("Path", document.url.path)
            Button {
                saveActiveDocument()
            } label: {
                Label("Save File", systemImage: "square.and.arrow.down")
            }
            .buttonStyle(.bordered)
            .disabled(!document.isDirty)
        } else {
            Text("Select a file to inspect its properties.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var targetInspector: some View {
        inspectorHeading("Target")
        inspectorRow("Architecture", capabilities.architecture)
        inspectorRow("Platform", capabilities.isRunningOnIOSFamily ? "iOS / iPadOS" : "Unknown")
        inspectorRow("SDK", toolchain.map(sdkDisplayName) ?? "Preparing…")
        inspectorRow("SDK Source", toolchainSource)
        if let root = activeBuildRoot {
            IDEProjectSDKPicker(
                sdkName: projectSDK?.sdkName,
                previousSDKName: projectSDK?.previousSDKName,
                canRollback: projectSDK?.canRollback == true,
                choices: installedSDKChoices,
                message: sdkSelectionError,
                onSelect: { setProjectSDK($0, in: root) },
                onRollback: { rollBackProjectSDK(in: root) }
            )
            .disabled(isBuilding || toolchain == nil)
        }

        Divider()
        inspectorHeading("Compiler Engine")
        inspectorRow("Swift", compilerEngine == nil ? "Missing" : "Ready")
        inspectorRow("Clang", compilerEngine?.supportsClangFrontend == true ? "Ready" : "Missing")
        inspectorRow("Mach-O LLD", compilerEngine?.supportsMachOLLD == true ? "Ready" : "Missing")
        inspectorRow("Version", compilerEngine?.version ?? compilerEngineStatus)
    }

    @ViewBuilder
    private var buildInspector: some View {
        inspectorHeading("Build & Export")
        if project != nil {
            IDEBuildDoctorCard(report: doctorReport, onReview: openProjectSettings,
                onImportSDK: { afterOverlay(.tools(tab: "SDK", path: "")) })
            if checkingDoctor { ProgressView("Checking build inputs…").font(.caption) }
            else {
                Button("Refresh Build Check", systemImage: "arrow.clockwise") { checkDoctor() }
                    .buttonStyle(IDEChromeButton())
                    .disabled(isBuilding || selectedRoute == nil)
            }
        }

        Button {
            buildProjectIPA()
        } label: {
            Label("Build Unsigned IPA", systemImage: "shippingbox")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.borderedProminent)
        .disabled(project == nil || !nativePipelineReady || isBuilding || scanningBuildRoutes)

        if let export = buildAttempt.export {
            IDEBuildArtifactCard(buildExport: export)
        }
        if previousBuildLog != nil {
            Button {
                afterOverlay(.previousBuildLog)
            } label: {
                Label("Previous Build Log", systemImage: "doc.text.magnifyingglass")
            }
            .disabled(isBuilding)
        }
        if isBuildingProject {
            Button("Cancel After Current Step") {
                projectBuildProgress?.cancel()
                appendLog("Cancellation requested; the current step will finish before stopping.")
            }
        }
        Divider()
        Button {
            runCompilerProbe()
        } label: {
            Label("Validate SDK + VM", systemImage: "checkmark.seal")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.bordered)
        .disabled(toolchain == nil)

        Button {
            prepareHelloCompilerJob(openInEditor: true)
        } label: {
            Label("Prepare Swift Probe", systemImage: "swift")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.bordered)
        .disabled(toolchain == nil || isBuilding)

        Button {
            compileHello()
        } label: {
            Label("Compile Swift → .o", systemImage: "hammer")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.bordered)
        .disabled(helloPlan == nil || compilerEngine == nil || isBuilding)

        Button {
            runClangLLDProbe()
        } label: {
            Label("C → .o → Mach-O", systemImage: "link")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.borderedProminent)
        .disabled(!nativePipelineReady || isBuilding)

        Button {
            afterOverlay(.folder(.toolchain))
        } label: {
            Label("Import Darwin SDK…", systemImage: "shippingbox")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.bordered)
        .disabled(isBuilding)
    }

    private func inspectorHeading(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(IDETheme.muted)
            .tracking(0.75)
            .accessibilityAddTraits(.isHeader)
    }

    private func inspectorRow(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var consolePanel: some View {
        IDEBuildCockpit(
            phase: buildPhase, attemptStatus: buildAttempt.status, completedSteps: completedSteps,
            totalSteps: totalSteps, events: buildEvents, diagnostics: diagnostics,
            output: logLines.joined(separator: "\n"), buildExport: buildAttempt.export,
            savedLog: previousBuildLog,
            onOpenDiagnostic: openDiagnostic,
            onOpenSavedLog: { if previousBuildLog != nil { showingPreviousBuildLog = true } },
            onCancel: {
                projectBuildProgress?.cancel()
                appendLog("Cancellation requested; the current step will finish before stopping.")
            },
            onClear: {
                logLines.removeAll(keepingCapacity: true)
                buildEvents.removeAll(keepingCapacity: true)
            }
        )
    }

    private var statusBar: some View {
        HStack(spacing: 12) {
            Button { showBuildDetails() } label: {
                IDEStatusText(title: buildStatusTitle, symbol: buildStatusSymbol, color: buildStatusColor)
                    .frame(minHeight: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens compiler and build details")

            if let toolchain {
                Text(sdkDisplayName(toolchain))
                    .lineLimit(1).truncationMode(.middle)
                    .accessibilityLabel("SDK \(sdkDisplayName(toolchain))")
            }
            Spacer(minLength: 3)
            if let activeDocument {
                Text(activeDocument.isDirty ? "Unsaved" : "Saved")
                    .foregroundStyle(activeDocument.isDirty ? IDETheme.warning : IDETheme.muted)
                    .lineLimit(1)
            }
            if !isBuildingProject, let export = buildAttempt.export {
                Button {
                    consoleVisible = true
                } label: {
                    IDEStatusText(title: export.isPrevious ? "Previous IPA" : "IPA Ready",
                        symbol: "square.and.arrow.up", color: export.isPrevious ? IDETheme.warning : IDETheme.success)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(export.isPrevious ? "Open Previous Build Export" : "Open Build Export")
            }
        }
        .font(.caption)
        .foregroundStyle(IDETheme.muted)
        .padding(.horizontal, 14)
        .frame(minHeight: 36)
        .background(IDETheme.chrome)
    }

    // MARK: - Editor state

    private var workspaceToolsSheet: some View {
        NavigationStack {
            IDEProjectToolsView(root: project?.root, initialPath: toolsPath, initialTab: toolsTab,
                prepareMutation: saveAllDocuments, onChanged: refreshFilesAfterMutation,
                onOpen: { url, line in
                    guard !isRunningFrameworkProbe else { return }
                    showingTools = false
                    openLocation(url, line: line)
                },
                canChangeSDK: { !isBuilding },
                onSDKChanged: { runtime in
                    if toolchain == nil || toolchain?.root == runtime.root {
                        toolchain = runtime
                        toolchainSource = "Managed runtime"
                        helloPlan = nil
                        invalidateLatestBuild()
                        if let project {
                            IDEWorkspacePersistence.recordSDK(sdkDisplayName(runtime), in: project.root)
                        }
                        refreshProjectSDK()
                        appendLog("Managed SDK active: \(sdkDisplayName(runtime))")
                    } else {
                        appendLog("Managed SDK saved. Builds still use the external SDK selected from Files.")
                    }
                },
                frameworkProbeEngine: compilerEngine,
                onFrameworkProbeRunningChanged: { isRunningFrameworkProbe = $0 })
                .interactiveDismissDisabled(isRunningFrameworkProbe)
                .toolbar { ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showingTools = false }.disabled(isRunningFrameworkProbe)
                } }
        }
    }
    private var workspaceLauncher: some View {
        IDEWorkspaceLauncherView(currentRoot: project?.root, prepareMutation: saveAllDocuments,
            onOpen: { url in
                showingWorkspaceLauncher = false
                importProject(.success([url]))
            },
            onNewExample: {
                showingWorkspaceLauncher = false
                createAppProject()
            },
            onClose: { showingWorkspaceLauncher = false },
            client: githubClient, startTab: launcherTab)
    }

    private var assistantSheet: some View {
        NavigationStack {
            IDEAssistantView(root: project?.root, files: projectChatFiles,
                onApply: applyAssistantEdits, onUndo: undoAssistantEdits, chat: assistantClient)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showingAssistant = false } } }
        }
    }
    private var projectChatFiles: [String: String] {
        guard let root = project?.root.resolvingSymlinksInPath() else { return [:] }
        return Dictionary(documents.compactMap { document -> (String, String)? in
            let path = document.url.resolvingSymlinksInPath().path
            guard path.hasPrefix(root.path + "/") else { return nil }
            return (String(path.dropFirst(root.path.count + 1)), document.text)
        }, uniquingKeysWith: { _, latest in latest })
    }
    private var findBar: some View {
        HStack {
            TextField("Find", text: $findText).textInputAutocapitalization(.never).autocorrectionDisabled()
            TextField("Replace", text: $replacement).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Next") { editorCommand = IDEEditorCommand(action: .find(findText)) }
            Button("Replace") { editorCommand = IDEEditorCommand(action: .replace(findText, replacement, false)) }
            Button("All") { editorCommand = IDEEditorCommand(action: .replace(findText, replacement, true)) }
            Button { findVisible = false } label: { Image(systemName: "xmark") }
        }.font(.caption).padding(8)
    }
    private func textBinding(for id: URL) -> Binding<String> {
        Binding(get: { documents.first(where: { $0.id == id })?.text ?? "" }, set: { text in
            guard let index = documents.firstIndex(where: { $0.id == id }) else { return }
            documents[index].text = text; documents[index].isDirty = true
        })
    }
    private func diagnosticsFor(_ url: URL) -> [MobileSourceDiagnostic] {
        diagnostics.filter { diagnostic in
            guard let root = diagnosticsRoot ?? activeBuildRoot else { return false }
            return diagnostic.sourceURL(in: root)?.resolvingSymlinksInPath() == url.resolvingSymlinksInPath()
        }
    }
    private func openDiagnostic(_ diagnostic: MobileSourceDiagnostic) {
        guard let root = diagnosticsRoot ?? activeBuildRoot, let url = diagnostic.sourceURL(in: root) else {
            appendLog("This diagnostic does not point to an available file in the build target.")
            return
        }
        openLocation(url, line: diagnostic.line, column: diagnostic.column)
    }
    private func openLocation(_ url: URL, line: Int, column: Int = 1) {
        let path = IDEDocument.canonicalPath(of: url)
        guard let root = project?.root, path.hasPrefix(IDEDocument.canonicalPath(of: root) + "/") else {
            appendLog("This location refers to a file outside the editable project."); return
        }
        let entry = navigatorEntries.first { $0.url == url }
            ?? navigatorEntries.first { IDEDocument.canonicalPath(of: $0.url) == path }
        guard let id = openEditorFile(entry?.url ?? url, displayName: entry?.relativePath ?? url.lastPathComponent) else { return }
        let pane: EditorPane = splitEditor && id == secondDocumentID ? .secondary
            : (id == activeDocumentID ? .primary : focusedEditorPane)
        assignDocument(id, to: pane)
        editorCommand = IDEEditorCommand(action: .jump(line, column))
    }
    private func saveAllDocuments() throws {
        try saveAllDocuments(refreshingBuildCheck: true)
    }

    private func saveAllDocuments(refreshingBuildCheck: Bool) throws {
        guard !isBuilding else { throw MobileProjectBuildError.invalid("Wait for the current build before modifying project files") }
        var wroteBuildInput = false
        defer {
            if refreshingBuildCheck && wroteBuildInput, let project { checkBuildRoutes(for: project.root) }
        }
        for index in documents.indices where documents[index].isDirty {
            try saveDocument(at: index)
            wroteBuildInput = wroteBuildInput || affectsBuildCheck(documents[index].url)
        }
    }

    private func saveDocument(at index: Int) throws {
        guard !isBuilding else { throw MobileProjectBuildError.invalid("Wait for the current build before modifying project files") }
        try documents[index].text.write(to: documents[index].url, atomically: true, encoding: .utf8)
        documents[index].isDirty = false
    }

    private func affectsBuildCheck(_ url: URL) -> Bool {
        url.lastPathComponent == MobileAppManifest.filename
            || url.pathComponents.contains { $0.lowercased().hasSuffix(".xcodeproj") }
    }

    private func refreshFilesAfterMutation() {
        guard let project else { return }
        updateNavigator(in: project.root)
        documents = documents.compactMap { document in
            guard let values = try? document.url.resourceValues(forKeys: [.fileSizeKey]), (values.fileSize ?? 0) <= 2_000_000,
                  let text = try? String(contentsOf: document.url, encoding: .utf8) else { return nil }
            return IDEDocument(url: document.url, text: text)
        }
        if document(for: secondDocumentID) == nil { secondDocumentID = nil }
        if document(for: activeDocumentID) == nil {
            activeDocumentID = documents.first(where: { $0.id != secondDocumentID })?.id
        }
        if focusedDocumentID == nil, activeDocumentID != nil { focusEditor(.primary) }

        diagnostics = []
        refreshCompletionSymbols()
        checkBuildRoutes(for: project.root)
    }
    private func refreshCompletionSymbols() {
        guard let root = project?.root else { completionSymbols = []; return }
        Task {
            let symbols = await Task.detached(priority: .utility) {
                MobileSourceIndex.scan(root: root, drafts: [:]).completionNames
            }.value
            if project?.root == root { completionSymbols = symbols }
        }
    }
    private func applyAssistantEdits(_ edits: [MobileWorkspaceTools.Edit], expected: [String: String]) throws {
        guard let root = project?.root else { throw MobileProjectBuildError.invalid("Open a project before applying edits") }
        for (path, before) in expected {
            if let current = projectChatFiles[path], current != before { throw MobileProjectBuildError.invalid("\(path) changed since the message was sent. Send fresh context first.") }
        }
        try saveAllDocuments()
        lastAIEdit = try MobileWorkspaceTools.apply(edits, expected: expected, in: root)
        refreshFilesAfterMutation()
        appendLog("Assistant: applied \(edits.count) reviewed file changes.")
    }
    private func undoAssistantEdits() throws {
        guard let root = project?.root, let lastAIEdit else { throw MobileProjectBuildError.invalid("No AI edit to undo") }
        try saveAllDocuments()
        try MobileWorkspaceTools.undo(lastAIEdit, in: root)
        self.lastAIEdit = nil
        refreshFilesAfterMutation()
        appendLog("Assistant edit undone.")
    }

    private var focusedDocumentID: URL? {
        splitEditor && focusedEditorPane == .secondary ? secondDocumentID : activeDocumentID
    }

    private var activeDocument: IDEDocument? { document(for: focusedDocumentID) }

    private func focusEditor(_ pane: EditorPane) {
        if focusedEditorPane != pane { editorCommand = nil }
        focusedEditorPane = pane
    }

    private func assignDocument(_ id: URL, to pane: EditorPane) {
        editorCommand = nil
        if pane == .secondary {
            if activeDocumentID == id { activeDocumentID = secondDocumentID }
            secondDocumentID = id
        } else {
            if secondDocumentID == id { secondDocumentID = activeDocumentID }
            activeDocumentID = id
        }
        focusEditor(pane)
        recentFileIDs.removeAll { $0 == id }
        recentFileIDs.insert(id, at: 0)
        if recentFileIDs.count > 24 { recentFileIDs.removeLast(recentFileIDs.count - 24) }
    }

    private func showQuickOpen(in pane: EditorPane) {
        guard project != nil else { return }
        afterOverlay(.quickOpen(pane))
    }

    private func toggleSplitEditor() {
        if splitEditor {
            activeDocumentID = focusedDocumentID ?? activeDocumentID ?? secondDocumentID
            secondDocumentID = nil
            focusEditor(.primary)
            splitEditor = false
        } else {
            splitEditor = true
            if let other = documents.first(where: { $0.id != activeDocumentID })?.id {
                assignDocument(other, to: .secondary)
            } else {
                showQuickOpen(in: .secondary)
            }
        }
    }

    private func updateNavigator(in root: URL) {
        navigatorEntries = IDEWorkspaceScanner.scan(root: root, maxDepth: 15)
        quickOpenIndex = navigatorEntries.compactMap { entry in
            entry.isDirectory ? nil : MobileQuickOpen.Entry(id: entry.id, name: entry.name, path: entry.relativePath)
        }
    }

    private var filteredNavigatorEntries: [IDEFileEntry] {
        if !navigatorSearch.isEmpty {
            return navigatorEntries.filter {
                $0.name.localizedCaseInsensitiveContains(navigatorSearch) ||
                $0.relativePath.localizedCaseInsensitiveContains(navigatorSearch)
            }
        }
        var hiddenBranchDepth: Int?
        return navigatorEntries.filter { entry in
            if let depth = hiddenBranchDepth, entry.depth > depth { return false }
            hiddenBranchDepth = entry.isDirectory && collapsedFolders.contains(entry.id) ? entry.depth : nil
            return true
        }
    }

    private var isBuilding: Bool {
        isCompilingHello || isRunningNativeProbe || isBuildingProject || isPreparingBundledRuntime || isRunningFrameworkProbe
    }

    private var isBuildingProject: Bool { buildAttempt.status == .running }

    private var engineReady: Bool {
        compilerEngine != nil && toolchain != nil
    }

    private var nativePipelineReady: Bool {
        toolchain != nil &&
        compilerEngine?.supportsClangFrontend == true &&
        compilerEngine?.supportsMachOLLD == true
    }

    private func openFile(_ entry: IDEFileEntry, in pane: EditorPane = .primary) {
        if let id = openEditorFile(entry.url, displayName: entry.relativePath) {
            assignDocument(id, to: pane)
        }
    }

    private func openEditorFile(_ url: URL, displayName: String, refreshClean: Bool = false) -> URL? {
        let countBeforeOpen = documents.count
        do {
            let id = try IDEDocument.open(url, in: &documents, refreshClean: refreshClean)
            if documents.count > countBeforeOpen { appendLog("editor: opened \(displayName)") }
            return id
        } catch {
            appendLog("editor: could not open \(displayName): \(error.localizedDescription)")
            return nil
        }
    }

    private func openGeneratedFile(_ url: URL) {
        if let id = openEditorFile(url, displayName: url.lastPathComponent, refreshClean: true) {
            assignDocument(id, to: .primary)
        }
    }

    private func saveActiveDocument() {
        guard let id = focusedDocumentID,
              let index = documents.firstIndex(where: { $0.id == id }) else { return }
        do {
            try saveDocument(at: index)
            appendLog("editor: saved \(documents[index].title)")
            refreshCompletionSymbols()
            if affectsBuildCheck(documents[index].url), let project { checkBuildRoutes(for: project.root) }
        } catch {
            appendLog("editor: save failed: \(error)")
        }
    }

    private func closeDocument(_ id: URL) {
        guard let index = documents.firstIndex(where: { $0.id == id }) else { return }
        if documents[index].isDirty {
            do {
                try saveDocument(at: index)
                if affectsBuildCheck(id), let project { checkBuildRoutes(for: project.root) }
            } catch { appendLog("Could not save before closing: \(error)"); return }
        }
        documents.remove(at: index)
        if secondDocumentID == id {
            secondDocumentID = nil
            if focusedEditorPane == .secondary { focusEditor(.primary) }
        }
        if activeDocumentID == id {
            activeDocumentID = documents.first(where: { $0.id != secondDocumentID })?.id
            if activeDocumentID == nil, secondDocumentID != nil { focusEditor(.secondary) }
        }
    }

    private func runCurrentBuild() {
        guard !githubClient.busy else { appendLog("Wait for the GitHub action to finish before building."); return }
        consoleVisible = true
        if project != nil {
            buildProjectIPA()
        } else if nativePipelineReady {
            runClangLLDProbe()
        } else if helloPlan != nil {
            compileHello()
        } else {
            prepareHelloCompilerJob(openInEditor: true)
            compileHello()
        }
    }

    private func createAppProject() {
        guard !isBuilding else { return }
        do {
            let documents = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                appropriateFor: nil, create: true)
            let created = try MobileAppStarter.create(in: documents.appendingPathComponent("Projects"))
            importProject(.success([created.root]))
            openGeneratedFile(created.root.appendingPathComponent("Sources/App/ContentView.swift"))
            appendLog("Example app created. Edit it, then choose Build Unsigned IPA.")
        } catch { appendLog("Could not create example: \(error)") }
    }

    private func selectBuildRoute(_ entry: MobileBuildCheck.Entry) {
        if selectedBuildRoot != entry.root {
            invalidateLatestBuild()
            diagnostics = []
            diagnosticsRoot = nil
            buildEvents = []
        }
        selectedBuildRoot = entry.root
        if let project { IDEWorkspacePersistence.recordTarget(entry.root, in: project.root) }
        refreshProjectSDK()
        let notices = entry.hostConfigs.joined(separator: " ")
        let suffix = notices.isEmpty ? "" : " " + notices
        buildCheck = entry.summary + suffix
        appendLog("Build Check · \(entry.relativePath): \(buildCheck)")
    }

    private func checkBuildRoutes(for root: URL) {
        Task { await scanBuildRoutes(for: root) }
    }

    @discardableResult
    private func scanBuildRoutes(for root: URL) async -> MobileBuildCheck.Entry? {
        guard project?.root == root else { return nil }
        let scan = UUID()
        buildScan = scan
        let priorSelection = selectedBuildRoot
        scanningBuildRoutes = true
        buildCheck = "Checking this workspace without running build scripts…"
        let routes = await Task.detached(priority: .utility) {
            MobileBuildCheck.discover(in: root)
        }.value
        guard buildScan == scan, project?.root == root else { return nil }
        scanningBuildRoutes = false
        buildRoutes = routes
        let local = routes.filter(\.permitsLocalBuild)
        let initial = routes.first(where: { $0.root == priorSelection }) ??
            routes.first(where: { $0.relativePath == "." && $0.permitsLocalBuild }) ??
            (local.count == 1 ? local.first : nil) ?? routes.first
        if let initial {
            selectBuildRoute(initial)
        } else {
            selectedBuildRoot = nil
            invalidateLatestBuild()
            refreshProjectSDK()
            buildCheck = "No build target found."
        }
        return initial
    }

    private func buildProjectIPA(cacheMode: MobileBuildCacheMode = .reuse) {
        guard !isBuilding, !scanningBuildRoutes, !githubClient.busy, let root = project?.root,
              let toolchain, let engine = compilerEngine else { return }
        buildEvents = []
        diagnosticsRoot = nil
        diagnostics = []
        consoleVisible = true
        do {
            // Save first so discovery never blocks a build based on an older
            // manifest or asks the builder to use a route that no longer exists.
            try saveAllDocuments(refreshingBuildCheck: false)
            let output = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                appropriateFor: nil, create: true).appendingPathComponent("Builds")
            let progress = MobileBuildProgress()
            projectBuildProgress = progress
            buildPhase = "Checking build target"; completedSteps = 0; totalSteps = 1
            buildAttempt.start()
            overlayPane = nil
            Task {
                defer { projectBuildProgress = nil }
                let route = await scanBuildRoutes(for: root)
                guard !progress.isCancelled else {
                    buildAttempt.cancel()
                    appendLog("Build cancelled.")
                    return
                }
                guard let route, route.permitsLocalBuild else {
                    buildAttempt.fail()
                    appendLog("No local build target. Check the Build Check details or choose another target.")
                    return
                }
                let project = MobileProject(root: route.root)
                diagnosticsRoot = route.root
                buildPhase = cacheMode == .fresh ? "Fresh build" : "Preparing build"
                appendLog("Building \(project.name)…")
                // The detached builder validates the manifest and build inputs.
                let worker = Task.detached(priority: .userInitiated) {
                    defer { progress.finish() }
                    return try MobileProjectBuilder.build(project: project, toolchain: toolchain,
                        engine: engine, outputDirectory: output, cacheMode: cacheMode,
                        event: { progress.record($0) },
                        log: { progress.append($0) }, isCancelled: { progress.isCancelled })
                }
                while !progress.isFinished {
                    for line in progress.drain() { appendLog(line) }
                    let events = progress.events
                    if events.count != buildEvents.count { buildEvents = events }
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
                for line in progress.drain() { appendLog(line) }
                buildEvents = progress.events
                do {
                    let result = try await worker.value
                    buildAttempt.succeed(with: result)
                    appendLog("Ready to export: \(result.ipaURL.lastPathComponent)")
                } catch is CancellationError {
                    buildAttempt.cancel()
                    appendLog("Build cancelled.")
                } catch {
                    buildAttempt.fail()
                    appendLog("Project build failed: \(error)")
                }
                recoverPreviousBuildLog(automaticallyPresent: false)
            }
        } catch {
            // The save can fail after some tabs have already been written.
            buildAttempt.fail()
            checkBuildRoutes(for: root)
            appendLog("Cannot build project: \(error)")
        }
    }

    // MARK: - Compiler/runtime discovery

    private func recoverPreviousBuildLog(automaticallyPresent: Bool) {
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let builds = documents.appendingPathComponent("Builds")
        Task {
            do {
                let recovered = try await Task.detached(priority: .utility) {
                    try MobileBuildLogRecovery.latest(in: builds)
                }.value
                guard !isBuildingProject else { return }
                previousBuildLog = recovered
                if automaticallyPresent, let recovered, recovered.wasInterrupted {
                    appendLog(recovered.summary + " Open Previous Build Log to view or share the saved output.")
                    consoleVisible = true
                    showingPreviousBuildLog = true
                }
            } catch {
                appendLog("Could not recover previous build log: \(error)")
            }
        }
    }

    private func discoverCompilerEngineIfNeeded() {
        guard !attemptedCompilerEngineDiscovery else { return }
        attemptedCompilerEngineDiscovery = true

        do {
            let engine = try MobileCompilerEngine.loadFromApplicationBundle()
            compilerEngine = engine
            compilerEngineStatus = "Loaded: \(engine.version)"
            appendLog("compiler engine: loaded")
            appendLog("compiler engine version: \(engine.version)")
            appendLog("compiler engine path: \(engine.location.path)")
            appendLog("compiler engine clang: \(engine.supportsClangFrontend ? "ready" : "missing")")
            appendLog("compiler engine lld-macho: \(engine.supportsMachOLLD ? "ready" : "missing")")
        } catch {
            compilerEngine = nil
            compilerEngineStatus = "Not bundled"
            appendLog("compiler engine: not bundled yet")
        }
    }

    private func discoverBundledRuntimeIfNeeded() {
        guard !attemptedBundledRuntimeDiscovery else { return }
        attemptedBundledRuntimeDiscovery = true

        let fileManager = FileManager.default
        guard let applicationSupport = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            appendLog("bundled runtime: Application Support unavailable")
            return
        }

        let extractedRoot = applicationSupport.appendingPathComponent(
            PreparedToolchain.bundledRuntimeDirectoryName,
            isDirectory: true
        )

        let existing = PreparedToolchain(root: extractedRoot)
        do {
            try MobileManagedRuntime.recoverInterruptedUpdate(at: extractedRoot)
        } catch {
            appendLog("could not recover the previous runtime: \(error)")
            return
        }
        if (try? existing.validate()) != nil {
            toolchain = existing
            toolchainScopeURL = nil
            toolchainSource = "Bundled archive"
            refreshProjectSDK()
            appendLog("bundled runtime cache: valid")
            appendLog("SDK: \(sdkDisplayName(existing))")
            return
        }

        guard let archiveURL = Bundle.main.url(
            forResource: "MobileRuntime",
            withExtension: "tar"
        ) else {
            appendLog("bundled runtime archive: not present")
            return
        }

        isPreparingBundledRuntime = true
        appendLog("bundled runtime archive: found")
        appendLog("bundled runtime: extracting to Application Support...")

        Task {
            do {
                let selected = try await Task.detached(priority: .userInitiated) {
                    try MobileManagedRuntime.installBundledArchive(at: archiveURL, to: extractedRoot)
                }.value

                toolchain = selected
                toolchainScopeURL = nil
                toolchainSource = "Bundled archive"
                refreshProjectSDK()
                isPreparingBundledRuntime = false
                appendLog("bundled runtime: extracted + valid")
                appendLog("SDK: \(sdkDisplayName(selected))")
            } catch {
                isPreparingBundledRuntime = false
                appendLog("bundled runtime extraction failed: \(String(describing: error))")
            }
        }
    }

    private func openWorkspaceLauncher() {
        showWorkspaceLauncher(.open)
    }

    private func showWorkspaceLauncher(_ tab: IDEWorkspaceLauncherView.Tab) {
        guard !isBuilding, !assistantClient.busy, !githubClient.busy else { return }
        launcherTab = tab
        showingWorkspaceLauncher = true
    }

    private func restoreWorkspaceIfNeeded() {
        guard !attemptedWorkspaceRestore else { return }
        attemptedWorkspaceRestore = true
        guard project == nil, !lastOwnedWorkspace.isEmpty,
              !lastOwnedWorkspace.contains("/"), !lastOwnedWorkspace.contains("\\"),
              lastOwnedWorkspace != ".", lastOwnedWorkspace != ".." else { return }
        let projects = IDEWorkspacePersistence.projects.resolvingSymlinksInPath().standardizedFileURL
        let restored = projects.appendingPathComponent(lastOwnedWorkspace, isDirectory: true)
        guard restored.resolvingSymlinksInPath().deletingLastPathComponent().path == projects.path,
              (try? MobileProject(root: restored).validate()) != nil else {
            lastOwnedWorkspace = ""
            return
        }
        importProject(.success([restored]))
    }

    private func rememberWorkspace(_ root: URL) {
        IDEWorkspacePersistence.recordOpen(root)
        let projects = IDEWorkspacePersistence.projects.resolvingSymlinksInPath().standardizedFileURL
        let folder = root.resolvingSymlinksInPath().standardizedFileURL
        // Opening an external Files folder directly does not acquire permanent
        // access. Only XTool-owned copies are reopened automatically.
        lastOwnedWorkspace = folder.deletingLastPathComponent().path == projects.path ? folder.lastPathComponent : ""
    }

    private func showSymbols(_ query: String = "", origin: URL? = nil, line: Int? = nil, column: Int? = nil) {
        guard project != nil else { return }
        initialSymbol = query
        symbolOrigin = origin
        symbolLine = line
        symbolColumn = column
        showingSymbols = true
    }

    private func openProjectSettings() {
        guard activeBuildRoot != nil, !isBuilding else { return }
        do {
            try saveAllDocuments()
            afterOverlay(.settings)
        } catch {
            folderImportError = "Save your open files before changing project settings: \(error)"
        }
    }

    private func invalidateLatestBuild() {
        buildAttempt.invalidateExport()
    }

    private func refreshProjectSDK() {
        projectSDK = activeBuildRoot.flatMap { try? MobileProjectSDKSelection.current(in: $0) }
        installedSDKChoices = (try? toolchain?.installedSDKs()) ?? []
        sdkSelectionError = nil
        if let name = projectSDK?.sdkName, !installedSDKChoices.contains(where: { $0.name == name && $0.blocker == nil }) {
            sdkSelectionError = "The SDK pinned to this target is not currently compatible. Choose another SDK or use the default."
        }
        doctorRequest = UUID()
        checkingDoctor = false
        doctorReport = nil
    }

    private func setProjectSDK(_ name: String?, in root: URL) {
        guard !isBuilding, let toolchain else { return }
        do {
            try MobileProjectSDKSelection.pin(name, in: root, using: toolchain)
            invalidateLatestBuild()
            refreshProjectSDK()
            if let project, let name { IDEWorkspacePersistence.recordSDK(name, in: project.root) }
            appendLog(name.map { "Target SDK set to \($0)." } ?? "Target now uses the default SDK.")
        } catch { sdkSelectionError = String(describing: error) }
    }

    private func rollBackProjectSDK(in root: URL) {
        guard !isBuilding, let toolchain else { return }
        do {
            try MobileProjectSDKSelection.rollback(in: root, using: toolchain)
            invalidateLatestBuild()
            refreshProjectSDK()
            appendLog("Restored the previous SDK for this target.")
        } catch { sdkSelectionError = String(describing: error) }
    }

    private func checkDoctor() {
        guard let route = selectedRoute else { return }
        let request = UUID()
        doctorRequest = request
        checkingDoctor = true
        let currentToolchain = toolchain
        let engine = compilerEngine
        Task {
            let report = await Task.detached(priority: .utility) {
                MobileBuildDoctor.check(entry: route, toolchain: currentToolchain, engine: engine)
            }.value
            guard doctorRequest == request else { return }
            doctorReport = report
            checkingDoctor = false
        }
    }

    private func importHostResult(_ result: Result<[URL], Error>) {
        guard !isVerifyingHostArtifact else { return }
        do {
            guard let url = try result.get().first else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            isVerifyingHostArtifact = true
            Task {
                defer { isVerifyingHostArtifact = false }
                do {
                    let verified = try await Task.detached(priority: .utility) {
                        let bundle = try MobileHostArtifactBundle.load(from: url)
                        try bundle.verifyFiles()
                        return bundle
                    }.value
                    releaseHostArtifact()
                    hostArtifactScopeURL = scoped ? url : nil
                    hostArtifact = verified
                    showingHostArtifact = true
                    appendLog("Host build result verified against its manifest. No files were executed or installed.")
                } catch {
                    if scoped { url.stopAccessingSecurityScopedResource() }
                    folderImportError = "Couldn’t verify this host build result: \(error)"
                }
            }
        } catch { folderImportError = String(describing: error) }
    }

    private func releaseHostArtifact() {
        releaseSecurityScope(for: hostArtifactScopeURL)
        hostArtifactScopeURL = nil
        hostArtifact = nil
    }

    private func presentFolderImporter(_ destination: FolderImportDestination) {
        guard !isBuilding, !showingFolderImporter else { return }
        if case .project = destination, assistantClient.busy {
            appendLog("Wait for the assistant response before changing projects.")
            return
        }
        folderImportError = nil
        folderImportDestination = destination
        showingFolderImporter = true
    }

    private func importProject(_ result: Result<[URL], Error>) {
        guard !isBuilding, !assistantClient.busy else { appendLog("Wait for the build or assistant response before changing projects."); return }
        do {
            guard let url = try result.get().first else { return }
            let scoped = url.startAccessingSecurityScopedResource()

            let selected = MobileProject(root: url)
            do { try selected.validate(); try saveAllDocuments() } catch {
                if scoped { url.stopAccessingSecurityScopedResource() }
                throw error
            }
            releaseSecurityScope(for: projectScopeURL)
            project = selected
            assistantClient.load(root: url)
            projectScopeURL = scoped ? url : nil
            invalidateLatestBuild()
            buildEvents = []
            diagnosticsRoot = nil
            rememberWorkspace(url)
            updateNavigator(in: url)
            collapsedFolders.removeAll()
            recentFileIDs.removeAll()
            focusEditor(.primary)
            navigatorSearch = ""
            documents.removeAll()
            activeDocumentID = nil
            secondDocumentID = nil
            lastAIEdit = nil
            diagnostics = []
            refreshCompletionSymbols()
            appendLog("project: \(selected.name)")
            buildRoutes = []
            selectedBuildRoot = IDEWorkspacePersistence.preferredTarget(in: url)
            refreshProjectSDK()
            checkBuildRoutes(for: url)
            appendLog("navigator: \(navigatorEntries.filter { !$0.isDirectory }.count) editable files")
        } catch {
            appendLog("project import failed: \(String(describing: error))")
            folderImportError = "The project could not be opened: \(String(describing: error))"
        }
    }

    private func importToolchain(_ result: Result<[URL], Error>) {
        guard !isBuilding else { appendLog("Wait for the current build before changing SDKs."); return }
        do {
            guard let url = try result.get().first else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            let selected = PreparedToolchain(root: url)
            let sdk: URL
            do {
                try selected.validate()
                sdk = try selected.iPhoneOSSDK()
            } catch {
                if scoped { url.stopAccessingSecurityScopedResource() }
                throw error
            }
            releaseSecurityScope(for: toolchainScopeURL)
            toolchain = selected
            toolchainScopeURL = scoped ? url : nil
            toolchainSource = "Files"
            helloPlan = nil
            invalidateLatestBuild()
            refreshProjectSDK()
            appendLog("external Darwin SDK tree: valid")
            appendLog("SDK: \(sdk.lastPathComponent)")
        } catch {
            appendLog("Darwin SDK import failed: \(String(describing: error))")
            folderImportError = "The SDK could not be opened: \(String(describing: error))"
        }
    }

    // MARK: - Existing proven compiler bridge

    private func runCompilerProbe() {
        guard let toolchain else {
            appendLog("probe failed: no Darwin SDK selected")
            return
        }

        do {
            appendLog("probe: validating Darwin SDK...")
            try toolchain.validate()
            let sdk = try toolchain.iPhoneOSSDK()
            appendLog("probe: \(sdk.lastPathComponent) found")
            appendLog("probe: Linux compiler executable not required")

            let reservationBytes = 2 * 1024 * 1024 * 1024
            let reserved = MobilePlatformCapabilities.canReserveAddressSpace(bytes: reservationBytes)
            appendLog("probe: 2 GiB VM reservation \(reserved ? "OK" : "FAILED")")
            if let compilerEngine {
                appendLog("probe: compiler engine loaded: \(compilerEngine.version)")
                appendLog("probe: Clang frontend \(compilerEngine.supportsClangFrontend ? "READY" : "missing")")
                appendLog("probe: Mach-O LLD \(compilerEngine.supportsMachOLLD ? "READY" : "missing")")
            } else {
                appendLog("probe: compiler engine not bundled")
            }
            appendLog(reserved ? "probe: READY for embedded compiler bridge" : "probe: memory capability needs investigation")
        } catch {
            appendLog("probe failed: \(String(describing: error))")
        }
    }

    private func prepareHelloCompilerJob(openInEditor: Bool = false) {
        guard let toolchain else {
            appendLog("hello: no Darwin SDK selected")
            return
        }

        do {
            guard let applicationSupport = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first else {
                appendLog("hello: Application Support unavailable")
                return
            }

            let workspace = applicationSupport.appendingPathComponent(
                "CompilerProbe",
                isDirectory: true
            )
            let plan = try MobileCompilerPlan.helloWorld(
                toolchain: toolchain,
                workspace: workspace
            )
            helloPlan = plan

            appendLog("hello: source written: \(plan.sourceURL.path)")
            appendLog("hello: target: \(plan.targetTriple)")
            appendLog("hello: output: \(plan.objectURL.path)")
            appendLog("hello: frontend job prepared")
            appendLog("hello argv:")
            for argument in plan.arguments {
                appendLog("  \(argument)")
            }
            appendLog(
                compilerEngine == nil
                    ? "hello: awaiting bundled compiler engine"
                    : "hello: ready to execute performFrontend in-process"
            )
            if openInEditor {
                openGeneratedFile(plan.sourceURL)
            }
        } catch {
            appendLog("hello preparation failed: \(String(describing: error))")
        }
    }

    private func compileHello() {
        guard let plan = helloPlan else {
            appendLog("compile: prepare Hello.swift first")
            return
        }
        guard let engine = compilerEngine else {
            appendLog("compile: compiler engine is not bundled")
            return
        }

        isCompilingHello = true
        consoleVisible = true
        appendLog("compile: entering in-process Swift frontend...")

        Task {
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try engine.run(plan)
                }.value

                appendCompilerDiagnostics(result.standardError)

                guard result.succeeded else {
                    appendLog("compile: frontend exited with code \(result.exitCode)")
                    isCompilingHello = false
                    return
                }

                guard FileManager.default.fileExists(atPath: plan.objectURL.path) else {
                    appendLog("compile: frontend returned success but Hello.o is missing")
                    isCompilingHello = false
                    return
                }

                let attributes = try FileManager.default.attributesOfItem(
                    atPath: plan.objectURL.path
                )
                let byteCount = (attributes[.size] as? NSNumber)?.int64Value ?? 0
                appendLog("compile: SUCCESS")
                appendLog("compile: Hello.o produced (\(byteCount) bytes)")
                appendLog("compile: \(plan.objectURL.path)")
                isCompilingHello = false
            } catch {
                appendLog("compile failed: \(String(describing: error))")
                isCompilingHello = false
            }
        }
    }

    private func runClangLLDProbe() {
        guard let toolchain else {
            appendLog("native probe: no Darwin SDK selected")
            return
        }
        guard let engine = compilerEngine else {
            appendLog("native probe: compiler engine is not bundled")
            return
        }
        guard engine.supportsClangFrontend else {
            appendLog("native probe: embedded Clang frontend is missing")
            return
        }
        guard engine.supportsMachOLLD else {
            appendLog("native probe: embedded Mach-O LLD is missing")
            return
        }

        do {
            guard let applicationSupport = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first else {
                appendLog("native probe: Application Support unavailable")
                return
            }

            let workspace = applicationSupport.appendingPathComponent(
                "NativeCompilerProbe",
                isDirectory: true
            )
            let plan = try MobileClangLLDProbePlan.helloC(
                toolchain: toolchain,
                workspace: workspace
            )

            isRunningNativeProbe = true
            consoleVisible = true
            appendLog("native probe: source: \(plan.sourceURL.path)")
            appendLog("native probe: target: \(plan.targetTriple)")
            appendLog("native probe: entering in-process Clang frontend...")
            appendLog("clang argv:")
            for argument in plan.clangArguments {
                appendLog("  \(argument)")
            }

            Task {
                do {
                    let clangResult = try await Task.detached(priority: .userInitiated) {
                        try engine.runClangFrontend(arguments: plan.clangArguments)
                    }.value

                    appendNativeDiagnostics(label: "clang", data: clangResult.standardError)
                    guard clangResult.succeeded else {
                        appendLog("native probe: Clang exited with code \(clangResult.exitCode)")
                        isRunningNativeProbe = false
                        return
                    }

                    guard FileManager.default.fileExists(atPath: plan.objectURL.path) else {
                        appendLog("native probe: Clang returned success but HelloC.o is missing")
                        isRunningNativeProbe = false
                        return
                    }

                    let objectAttributes = try FileManager.default.attributesOfItem(
                        atPath: plan.objectURL.path
                    )
                    let objectBytes = (objectAttributes[.size] as? NSNumber)?.int64Value ?? 0
                    appendLog("native probe: Clang SUCCESS — HelloC.o (\(objectBytes) bytes)")
                    appendLog("native probe: entering in-process Mach-O LLD...")
                    appendLog("lld argv:")
                    for argument in plan.lldArguments {
                        appendLog("  \(argument)")
                    }

                    let lldResult = try await Task.detached(priority: .userInitiated) {
                        try engine.runMachOLLD(arguments: plan.lldArguments)
                    }.value

                    appendNativeDiagnostics(label: "lld", data: lldResult.standardError)
                    guard lldResult.succeeded else {
                        appendLog("native probe: LLD exited with code \(lldResult.exitCode)")
                        isRunningNativeProbe = false
                        return
                    }

                    guard FileManager.default.fileExists(atPath: plan.executableURL.path) else {
                        appendLog("native probe: LLD returned success but Mach-O output is missing")
                        isRunningNativeProbe = false
                        return
                    }

                    let executableAttributes = try FileManager.default.attributesOfItem(
                        atPath: plan.executableURL.path
                    )
                    let executableBytes = (executableAttributes[.size] as? NSNumber)?.int64Value ?? 0
                    appendLog("native probe: LLD SUCCESS — arm64 iOS Mach-O (\(executableBytes) bytes)")
                    appendLog("native probe: \(plan.executableURL.path)")
                    appendLog("native probe: C + LLD IN-PROCESS BOOTSTRAP COMPLETE")
                    isRunningNativeProbe = false
                } catch {
                    appendLog("native probe failed: \(String(describing: error))")
                    isRunningNativeProbe = false
                }
            }
        } catch {
            appendLog("native probe preparation failed: \(String(describing: error))")
            isRunningNativeProbe = false
        }
    }

    // MARK: - Logging/utilities

    private func appendCompilerDiagnostics(_ data: Data) {
        guard !data.isEmpty else {
            appendLog("compile diagnostics: <none captured>")
            return
        }

        appendLog("compile diagnostics:")
        let text = String(decoding: data, as: UTF8.self)
        for line in text.split(whereSeparator: \.isNewline) {
            appendLog("  \(line)")
        }
    }

    private func appendNativeDiagnostics(label: String, data: Data) {
        guard !data.isEmpty else {
            appendLog("\(label) diagnostics: <none captured>")
            return
        }

        appendLog("\(label) diagnostics:")
        let text = String(decoding: data, as: UTF8.self)
        for line in text.split(whereSeparator: \.isNewline) {
            appendLog("  \(line)")
        }
    }

    private func sdkDisplayName(_ toolchain: PreparedToolchain) -> String {
        (try? toolchain.iPhoneOSSDK().lastPathComponent) ?? "Missing"
    }

    private func appendLog(_ line: String) {
        logLines.append(line)
        while logLines.count > 500 || (logLines.count > 1 && logLines.reduce(0, { $0 + $1.utf8.count }) > 2_000_000) { logLines.removeFirst() }
        for diagnostic in MobileSourceDiagnostic.parse(line) where diagnostic.severity != "note" {
            if diagnostics.count < 200, !diagnostics.contains(diagnostic) { diagnostics.append(diagnostic) }
        }
        if line.hasPrefix("Compiling ") || line.hasPrefix("Linking ") || line == "Packaging unsigned IPA" { buildPhase = line }
        if line.hasPrefix("Build progress:"), let value = line.split(separator: " ").last {
            let parts = value.split(separator: "/")
            if parts.count == 2, let done = Int(parts[0]), let total = Int(parts[1]) { completedSteps = done; totalSteps = total }
        }
    }

    private func releaseSecurityScope(for url: URL?) {
        url?.stopAccessingSecurityScopedResource()
    }
}

private enum InspectorTab: String, CaseIterable, Identifiable {
    case file
    case target
    case build

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .file: return "doc.text.magnifyingglass"
        case .target: return "scope"
        case .build: return "hammer"
        }
    }
}
