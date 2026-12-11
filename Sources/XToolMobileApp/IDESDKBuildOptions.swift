import SwiftUI
import XToolMobileCore

struct IDEProjectSDKPicker: View {
    let sdkName: String?
    let previousSDKName: String?
    let canRollback: Bool
    let choices: [PreparedToolchain.InstalledSDK]
    let message: String?
    let onSelect: (String?) -> Void
    let onRollback: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Target SDK").font(.headline)
            Text("Pin a compatible SDK for this build target without changing the default.")
                .font(.caption).foregroundStyle(IDETheme.muted)
            Menu {
                Button { onSelect(nil) } label: {
                    Label("Use Default", systemImage: sdkName == nil ? "checkmark" : "shippingbox")
                }
                ForEach(choices) { sdk in
                    Button { onSelect(sdk.name) } label: {
                        if let blocker = sdk.blocker {
                            Label(sdk.name, systemImage: "exclamationmark.circle")
                                .help(blocker)
                        } else {
                            Label(sdk.name, systemImage: sdk.name == sdkName ? "checkmark" : "shippingbox")
                        }
                    }
                    .disabled(sdk.blocker != nil)
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "shippingbox").foregroundStyle(IDETheme.accent)
                    Text(sdkName ?? "Use Default")
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 2)
                    Image(systemName: "chevron.up.chevron.down")
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(IDETheme.ink)
                .padding(.horizontal, 11)
                .frame(minHeight: 44)
                .background(IDETheme.raised, in: RoundedRectangle(cornerRadius: 7))
            }
            .accessibilityLabel("Choose Target SDK")
            if canRollback {
                Button(action: onRollback) {
                    Label("Restore \(previousSDKName ?? "Default")", systemImage: "arrow.uturn.backward")
                        .lineLimit(1)
                }
                .buttonStyle(IDEChromeButton(emphasis: .outlined))
            }
            if let message {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(IDETheme.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
    }
}

struct IDELibraryCompatibilitySheet: View {
    let root: URL
    @Environment(\.dismiss) private var dismiss
    @XToolState private var libraries: [MobileLibraryCompatibility.Entry]?
    @XToolState private var failure: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if let libraries {
                        if libraries.isEmpty {
                            Label("No prebuilt libraries declared", systemImage: "checkmark.circle")
                        }
                        ForEach(libraries) { entry in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(entry.name).font(.headline)
                                Text("\(entry.target) · \(entry.status.rawValue)")
                                    .font(.subheadline)
                                    .foregroundStyle(statusColor(entry.status))
                                Text(entry.detail).font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.vertical, 3)
                        }
                    } else if let failure {
                        Label(failure, systemImage: "exclamationmark.circle")
                            .foregroundStyle(IDETheme.warning).textSelection(.enabled)
                    } else {
                        ProgressView("Inspecting the selected target…")
                    }
                } footer: {
                    Text("Checks declared libraries without loading or executing them. Downloaded binary dependencies still need checksum and device-architecture checks during the build.")
                }
            }
            .navigationTitle("Library Compatibility")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .task(id: root) {
            do {
                let result = try await Task.detached(priority: .utility) {
                    try MobileLibraryCompatibility.report(in: root)
                }.value
                guard !Task.isCancelled else { return }
                libraries = result
            } catch {
                guard !Task.isCancelled else { return }
                failure = String(describing: error)
            }
        }
    }

    private func statusColor(_ status: MobileLibraryCompatibility.Entry.Status) -> Color {
        switch status {
        case .compatible: IDETheme.success
        case .incompatible: IDETheme.warning
        case .needsVerification: IDETheme.muted
        }
    }
}

struct IDEHostResultSheet: View {
    let bundle: MobileHostArtifactBundle
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Build Record") {
                    LabeledContent("Workflow", value: bundle.manifest.workflow)
                    LabeledContent("Source revision", value: String(bundle.manifest.sourceRevision.prefix(12)))
                    if let signing = bundle.manifest.signing { LabeledContent("Signing", value: signing) }
                    if bundle.manifest.sourceDirty == true {
                        Label("Includes uncommitted source changes", systemImage: "exclamationmark.circle")
                            .foregroundStyle(IDETheme.warning)
                    }
                    if let profile = bundle.manifest.compilerProfile {
                        LabeledContent("Compiler", value: "Swift \(profile.swiftVersion)")
                        LabeledContent("SDK", value: profile.sdkVersion)
                    }
                }
                Section {
                    ForEach(bundle.manifest.files) { item in
                        HStack(alignment: .center, spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.name).font(.subheadline.weight(.semibold))
                                Text(ByteCountFormatter.string(fromByteCount: item.byteCount, countStyle: .file))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 3)
                            if let file = try? bundle.fileURL(for: item) {
                                ShareLink(item: file) { Image(systemName: "square.and.arrow.up") }
                                    .accessibilityLabel("Share \(item.name)")
                            }
                        }
                    }
                } header: {
                    Label("Checksum-Verified Files", systemImage: "checkmark.shield")
                } footer: {
                    Text("These files match their manifest. That does not identify the publisher or establish signing trust. XTool does not install or execute imported artifacts.")
                }
            }
            .navigationTitle("Host Build Result")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
