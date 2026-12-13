import SwiftUI
import XToolMobileCore

struct IDERunPreview: View {
    let source: String
    let filename: String
    let buildExport: IDELocalBuildExport?
    @Environment(\.dismiss) private var dismiss
    @XToolState private var tab = 0
    @XToolState private var preview: MobileSourcePreview?
    @XToolState private var helper: URL?
    @XToolState private var helperError = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Destination", selection: $tab) {
                        Text("This iPad").tag(0)
                        Text("Run app").tag(1)
                    }.pickerStyle(.segmented)
                }
                if tab == 0 { layout } else { handoff }
            }
            .navigationTitle("Run & Preview")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task {
                let text = source, file = filename
                let p = await Task.detached(priority: .userInitiated) { MobileSourcePreview.parse(text, filename: file) }.value
                if !Task.isCancelled { preview = p }
            }

        }
    }
    @ViewBuilder private var layout: some View {
        Section("Static SwiftUI layout") {
            if let preview {
                if !preview.nodes.isEmpty {
                    VStack(alignment: .center, spacing: 8) {
                        ForEach(preview.nodes) { IDEPreviewNode(node: $0) }
                    }
                    .frame(maxWidth: .infinity, minHeight: 180)
                    .padding().background(Color(uiColor: .systemBackground))
                }
                if !filename.isEmpty { Text(verbatim: filename).font(.system(.caption, design: .monospaced)) }
                Text(preview.message).font(.footnote).foregroundStyle(.secondary)
                if preview.unsupportedCount > 0 { Text("\(preview.unsupportedCount) dynamic or unsupported element(s) are marked in the layout.").font(.footnote) }
            } else { ProgressView("Reading view layout…") }
        }
        Section { Text("Edit a view, then reopen Preview to inspect unsaved changes. For gestures, navigation, networking or actual layout fidelity, run the signed app or use a simulator on a Mac.").font(.footnote) }
    }
    @ViewBuilder private var handoff: some View {
        Section("On your iPad") {
            Text("XTool builds an unsigned device IPA. Export it to your existing signing workflow, install the provisioned app, then launch it from the Home Screen. This button does not install or execute the IPA.")
            if let buildExport, FileManager.default.fileExists(atPath: buildExport.artifact.ipaURL.path) {
                if buildExport.isPrevious {
                    Text("This IPA is from an earlier successful build, not the latest attempt.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                ShareLink(item: buildExport.artifact.ipaURL) {
                    Label(buildExport.isPrevious ? "Export previous unsigned IPA" : "Export unsigned IPA",
                        systemImage: "square.and.arrow.up")
                }
            } else { Text("Build the project first to export a device IPA.").font(.footnote).foregroundStyle(.secondary) }
        }
        Section("On a Mac with Xcode") {
            Text("Copy the project source to your Mac. For an Xcode project or workspace, export this runner, choose a scheme and simulator, then run it in Terminal. It builds a simulator app, installs it and launches it. It does not use your device IPA.")
            Text("bash xtool-simulator.sh MyApp.xcodeproj MyScheme SIMULATOR_UDID").font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            if let helper { ShareLink(item: helper) { Label("Export simulator runner", systemImage: "square.and.arrow.up") } }
            else { Button("Prepare simulator runner") { prepareHelper() } }
            if !helperError.isEmpty { Text(helperError).foregroundStyle(.red) }
        }
    }
    private func prepareHelper() {
        do {
            let cache = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            // Retain a single reproducible file across the document picker's full-screen
            // transition; onDisappear may run before the picker has copied it.
            let dir = cache.appendingPathComponent("XToolSimulatorHandoff", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent("xtool-simulator.sh")
            try (MobileSimulatorHandoff.script+"\n").write(to: file, atomically: true, encoding: .utf8)
            helper = file; helperError = ""
        } catch { helperError = error.localizedDescription }
    }
}

private struct IDEPreviewNode: View {
    let node: MobileSourcePreview.Node
    private var font: Font {
        if let size = node.iconSize { return .system(size: CGFloat(min(80, max(8, size)))) }
        switch node.fontStyle {
        case "largeTitle": return .largeTitle
        case "title": return .title
        case "title2": return .title2
        case "headline": return .headline
        case "caption", "caption2": return .caption
        case "footnote": return .footnote
        default: return .body
        }
    }
    private var color: Color {
        switch node.foreground {
        case "secondary": return .secondary
        case "red": return .red
        case "orange": return .orange
        case "blue": return .blue
        case "green": return .green
        case "white": return .white
        case "black": return .black
        default: return .primary
        }
    }
    var body: some View { contents.padding(node.padding ? 12 : 0).font(font).foregroundStyle(color) }
    // A recursive View needs explicit indirection to avoid an infinitely-sized generic type.
    private var children: some View {
        ForEach(node.children) { AnyView(IDEPreviewNode(node: $0)) }
    }
    @ViewBuilder private var contents: some View {
        switch node.element {
        case .vertical, .group: VStack(spacing: node.spacing.map(CGFloat.init)) { children }
        case .horizontal: HStack(spacing: node.spacing.map(CGFloat.init)) { children }
        case .overlay: ZStack { children }
        case .scroll: ScrollView { VStack { children } }.frame(maxHeight: 320)
        case .text: Text(verbatim: node.value)
        case .symbol: Image(systemName: node.symbol)
        case .label: Label { Text(verbatim: node.value) } icon: { Image(systemName: node.symbol) }
        case .button: Button(action: {}) { Text(verbatim: node.value) }.buttonStyle(.bordered).disabled(true)
        case .spacer: Spacer(minLength: 8)
        case .divider: Divider()
        case .unsupported:
            Label(node.value, systemImage: "curlybraces").font(.caption).foregroundStyle(.secondary)
                .accessibilityLabel("Not rendered: \(node.value)")
        }
    }
}
