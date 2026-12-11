import SwiftUI
import XToolMobileCore

typealias IDELocalBuildExport = IDEBuildAttempt<MobileProjectBuildOutput>.Export

/// A narrow, data-only boundary around the build dock. The IDE shell still owns
/// navigation and build jobs; this view never starts a process or changes a file.
struct IDEBuildCockpit: View {
    let phase: String
    let attemptStatus: IDEBuildAttemptStatus
    let completedSteps: Int
    let totalSteps: Int
    let events: [MobileBuildEvent]
    let diagnostics: [MobileSourceDiagnostic]
    let output: String
    let buildExport: IDELocalBuildExport?
    let savedLog: MobileRecoveredBuildLog?
    let onOpenDiagnostic: (MobileSourceDiagnostic) -> Void
    let onOpenSavedLog: () -> Void
    let onCancel: () -> Void
    let onClear: () -> Void

    private enum Pane: String, CaseIterable, Identifiable {
        case timeline = "Timeline", issues = "Issues", output = "Output"
        var id: String { rawValue }
    }
    @XToolState private var pane: Pane = .timeline

    private var isBuilding: Bool { attemptStatus == .running }
    private var visibleEvents: [MobileBuildEvent] {
        events.isEmpty && attemptStatus == .idle ? savedLog?.events ?? [] : events
    }
    private var visibleIssues: [MobileSourceDiagnostic] {
        if !diagnostics.isEmpty || attemptStatus != .idle || !events.isEmpty { return diagnostics }
        return savedLog?.diagnostics ?? []
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if isBuilding, completedSteps > 0, totalSteps > 1 {
                ProgressView(value: Double(min(completedSteps, totalSteps)), total: Double(totalSteps))
                    .tint(IDETheme.accent)
                    .accessibilityLabel("Build units complete")
                    .padding(.horizontal, 14)
                    .padding(.bottom, 6)
            }
            tabs
            Rectangle().fill(IDETheme.border).frame(height: 1)
            content
        }
        .background(IDETheme.chrome)
        .onChange(of: isBuilding) { running in if running { pane = .timeline } }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: isBuilding ? "hammer" : "terminal")
                .foregroundStyle(IDETheme.accent)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Build session").font(.subheadline.weight(.semibold)).foregroundStyle(IDETheme.ink)
                if isBuilding {
                    Text(phase.isEmpty ? "Preparing…" : phase)
                        .font(.caption)
                        .foregroundStyle(IDETheme.muted)
                        .lineLimit(1)
                } else if let unsuccessful = attemptStatus.unsuccessfulSummary {
                    Text(unsuccessful).font(.caption).foregroundStyle(attemptStatus == .failed ? IDETheme.failure : IDETheme.warning)
                } else if let latest = visibleEvents.last {
                    Text(latest.title).font(.caption).foregroundStyle(IDETheme.muted).lineLimit(1)
                } else if attemptStatus == .idle, let savedLog {
                    Text(savedLog.summary).font(.caption).foregroundStyle(IDETheme.muted).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if isBuilding {
                if let start = events.first?.timestamp { IDEBuildElapsed(started: start) }
                Button(action: onCancel) { Image(systemName: "stop.fill") }
                    .buttonStyle(IDEChromeButton())
                    .accessibilityLabel("Cancel build after the current job")
            } else if savedLog != nil {
                Button(action: onOpenSavedLog) { Image(systemName: "clock.arrow.circlepath") }
                    .buttonStyle(IDEChromeButton())
                    .accessibilityLabel("Open saved build log")
            }
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
    }

    private var tabs: some View {
        HStack(spacing: 12) {
            ForEach(Pane.allCases) { item in
                Button { pane = item } label: {
                    Text(item == .issues && !visibleIssues.isEmpty ? "Issues \(visibleIssues.count)" : item.rawValue)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(item == pane ? IDETheme.accent : IDETheme.muted)
                        .padding(.horizontal, 4)
                        .frame(minHeight: 36)
                        .overlay(alignment: .bottom) {
                            Rectangle().fill(item == pane ? IDETheme.accent : .clear).frame(height: 2)
                        }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(item == pane ? .isSelected : [])
            }
            Spacer()
            if pane == .output {
                Button(action: onClear) { Image(systemName: "eraser") }
                    .buttonStyle(.plain)
                    .foregroundStyle(IDETheme.muted)
                    .frame(minWidth: 44, minHeight: 40)
                    .accessibilityLabel("Clear displayed output; saved logs are kept")
            }
        }
        .padding(.horizontal, 14)
    }

    @ViewBuilder
    private var content: some View {
        switch pane {
        case .timeline:
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if visibleEvents.isEmpty { empty("Build stages appear here when you start a build.") }
                    ForEach(visibleEvents.reversed()) { item in IDEBuildEventRow(event: item) }
                    if !isBuilding, let buildExport { IDEBuildArtifactCard(buildExport: buildExport).padding(.vertical, 10) }
                }
                .padding(.horizontal, 14)
            }
        case .issues:
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if visibleIssues.isEmpty { empty("No source diagnostics for this build.") }
                    ForEach(visibleIssues) { issue in
                        Button { onOpenDiagnostic(issue) } label: { IDEBuildIssueRow(issue: issue) }
                            .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
            }
        case .output:
            ScrollView {
                Text(output.isEmpty ? "No output." : String(output.suffix(64_000)))
                    .font(.caption.monospaced())
                    .foregroundStyle(IDETheme.ink)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            }
        }
    }

    private func empty(_ message: String) -> some View {
        Text(message)
            .font(.caption)
            .foregroundStyle(IDETheme.muted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 14)
    }
}

private struct IDEBuildElapsed: View {
    let started: Date
    var body: some View {
        TimelineView(.periodic(from: started, by: 1)) { context in
            let elapsed = max(0, Int(context.date.timeIntervalSince(started)))
            Text(String(format: "%d:%02d", elapsed / 60, elapsed % 60))
                .font(.caption.monospacedDigit())
                .foregroundStyle(IDETheme.muted)
                .accessibilityLabel("Elapsed \(elapsed) seconds")
        }
    }
}

private struct IDEBuildEventRow: View {
    let event: MobileBuildEvent
    private var symbol: String {
        switch event.kind {
        case .dependency: return "arrow.down.circle"
        case .compile: return "hammer"
        case .link: return "link"
        case .package: return "archivebox"
        case .verification: return "checkmark.shield"
        case .cache: return "square.stack"
        case .success: return "checkmark.circle.fill"
        case .failure: return "exclamationmark.circle.fill"
        case .cancelled: return "stop.circle"
        case .preparation: return "checklist"
        }
    }
    private var color: Color {
        switch event.kind {
        case .success: return IDETheme.success
        case .failure: return IDETheme.failure
        case .cancelled: return IDETheme.warning
        default: return IDETheme.accent
        }
    }
    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: symbol)
                .font(.caption)
                .foregroundStyle(color)
                .frame(width: 18)
                .accessibilityHidden(true)
            Text(event.title)
                .font(.caption.weight(.medium))
                .foregroundStyle(IDETheme.ink)
                .lineLimit(2)
            Spacer(minLength: 4)
            Text(event.timestamp, style: .time)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(IDETheme.muted)
        }
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }
}

private struct IDEBuildIssueRow: View {
    let issue: MobileSourceDiagnostic
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: issue.severity == "error" ? "xmark.circle.fill" : "exclamationmark.triangle")
                .foregroundStyle(issue.severity == "error" ? IDETheme.failure : IDETheme.warning)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(issue.message).foregroundStyle(IDETheme.ink).font(.caption.weight(.medium))
                Text("\(URL(fileURLWithPath: issue.path).lastPathComponent):\(issue.line):\(issue.column)")
                    .font(.caption2.monospaced()).foregroundStyle(IDETheme.muted)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.forward").font(.caption2).foregroundStyle(IDETheme.muted)
        }
        .padding(.vertical, 7)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityHint("Jump to the source line if it belongs to this project")
    }
}

struct IDEBuildDoctorCard: View {
    let report: MobileBuildDoctor.Report?
    let canCheck: Bool
    let onCheck: () -> Void
    let onReviewProject: () -> Void
    let onImportSDK: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Build Doctor").font(.subheadline.weight(.semibold)).foregroundStyle(IDETheme.ink)
                Spacer(minLength: 4)
                Button("Check", action: onCheck).buttonStyle(.plain)
                    .font(.caption.weight(.semibold)).foregroundStyle(IDETheme.accent)
                    .disabled(!canCheck)
                    .accessibilityLabel("Run Build Doctor")
            }
            if let report {
                Text(report.status.rawValue).font(.caption.weight(.semibold))
                    .foregroundStyle(report.permitsBuild ? IDETheme.success : IDETheme.warning)
                if let target = report.target { Text(target).font(.caption).foregroundStyle(IDETheme.ink) }
                if let sdk = report.sdk { Text(sdk).font(.caption2.monospaced()).foregroundStyle(IDETheme.muted) }
                if report.findings.isEmpty {
                    Text("Static checks passed. Compile and link to verify the project.")
                        .font(.caption).foregroundStyle(IDETheme.muted)
                }
                ForEach(report.findings) { finding in findingRow(finding) }
            } else {
                Text("Check this target’s sources, SDK, and host requirements without running a build.")
                    .font(.caption).foregroundStyle(IDETheme.muted)
            }
        }
        .padding(.vertical, 6)
    }

    private func findingRow(_ finding: MobileBuildDoctor.Finding) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(finding.title).font(.caption.weight(.semibold)).foregroundStyle(IDETheme.ink)
            Text(finding.detail).font(.caption).foregroundStyle(IDETheme.muted).textSelection(.enabled)
            switch finding.action {
            case .some(.importSDK):
                Button("Import SDK…", action: onImportSDK)
                    .buttonStyle(.plain)
                    .foregroundStyle(IDETheme.accent)
                    .font(.caption.weight(.semibold))
                    .frame(minHeight: 36)
            case .some(.reviewProject):
                Button("Review Project…", action: onReviewProject)
                    .buttonStyle(.plain)
                    .foregroundStyle(IDETheme.accent)
                    .font(.caption.weight(.semibold))
                    .frame(minHeight: 36)
            case .some(.prepareOnHost):
                DisclosureGroup {
                    Text("For SwiftPM, export a frozen graph on a trusted host with prepare-mobile-project.py. For Xcode-only inputs, produce the files listed above on a Mac or build the full IPA there.")
                        .foregroundStyle(IDETheme.muted)
                        .textSelection(.enabled)
                } label: {
                    Text("Prepare on Host").fontWeight(.semibold)
                }
                .font(.caption)
            default:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct IDEBuildArtifactCard: View {
    let buildExport: IDELocalBuildExport
    private var artifact: MobileProjectBuildOutput { buildExport.artifact }
    private var fileSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: artifact.receipt.size), countStyle: .file)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(artifact.receipt.productName).font(.subheadline.weight(.semibold)).foregroundStyle(IDETheme.ink)
                Spacer(minLength: 4)
                Text("UNSIGNED").font(.caption2.weight(.bold)).foregroundStyle(IDETheme.warning)
            }
            Text(artifact.receipt.bundleIdentifier)
                .font(.caption2.monospaced()).foregroundStyle(IDETheme.muted).textSelection(.enabled)
            Text("arm64 iOS \(artifact.receipt.minimumOSVersion)+ · \(fileSize)")
                .font(.caption).foregroundStyle(IDETheme.ink)
            Text(buildExport.isPrevious ? "Previous successful build. This IPA is not from the latest attempt."
                : "IPA layout checked. Sign separately before installing.")
                .font(.caption).foregroundStyle(IDETheme.muted)
            ShareLink(item: artifact.ipaURL) {
                Label(buildExport.isPrevious ? "Save Previous IPA to Files…" : "Save IPA to Files…",
                    systemImage: "square.and.arrow.up")
            }
            .buttonStyle(IDEChromeButton(emphasis: .outlined))
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(IDETheme.panel, in: RoundedRectangle(cornerRadius: 8))
    }
}
