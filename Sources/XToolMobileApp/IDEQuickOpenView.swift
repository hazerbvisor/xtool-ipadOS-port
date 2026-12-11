import SwiftUI
import XToolMobileCore

struct IDEQuickOpenView: View {
    let entries: [MobileQuickOpen.Entry]
    let recent: [URL]
    let heading: String
    let onOpen: (URL) -> Void
    let onDismiss: () -> Void

    @XToolState private var query = ""
    @XToolState private var results: [MobileQuickOpen.Entry] = []
    @XToolState private var resultQuery: String?
    @XToolState private var selection: URL?
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(heading).font(.title3.bold()).foregroundStyle(IDETheme.ink)
                    Text("Find a file by name or path.").font(.subheadline).foregroundStyle(IDETheme.muted)
                }
                Spacer()
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                }
                .buttonStyle(IDEChromeButton())
                .accessibilityLabel("Close Quick Open")
                .keyboardShortcut(.cancelAction)
            }
            .padding(.leading, 20)
            .padding(.trailing, 12)
            .padding(.top, 15)

            HStack(spacing: 11) {
                Image(systemName: "magnifyingglass").foregroundStyle(IDETheme.accent)
                TextField("Search files", text: $query)
                    .font(.body)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($searchFocused)
                    .submitLabel(.go)
                    .onSubmit(openSelection)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(IDEChromeButton())
                        .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 13)
            .frame(minHeight: 48)
            .background(IDETheme.raised, in: RoundedRectangle(cornerRadius: 10))
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Rectangle().fill(IDETheme.border).frame(height: 1)
            if results.isEmpty, resultQuery == query {
                VStack(alignment: .leading, spacing: 6) {
                    Text(entries.isEmpty ? "No editable files" : "No matching files")
                        .font(.headline).foregroundStyle(IDETheme.ink)
                    Text(entries.isEmpty ? "Open an app project with source files first." : "Try a shorter file name or a folder name.")
                        .font(.subheadline).foregroundStyle(IDETheme.muted)
                    Spacer(minLength: 0)
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            ForEach(results) { entry in
                                Button {
                                    guard resultQuery == query else { return }
                                    onOpen(entry.id)
                                } label: {
                                    row(entry)
                                }
                                .buttonStyle(.plain)
                                .id(entry.id)
                                .accessibilityAddTraits(selection == entry.id ? .isSelected : [])
                            }
                        }
                        .padding(10)
                    }
                    .onChange(of: selection) { target in
                        if let target { proxy.scrollTo(target) }
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if resultQuery != query {
                        ProgressView().padding(12).accessibilityLabel("Searching files")
                    }
                }
            }
            Rectangle().fill(IDETheme.border).frame(height: 1)
            HStack(spacing: 4) {
                Button { step(-1) } label: { Image(systemName: "arrow.up") }
                    .buttonStyle(IDEChromeButton())
                    .keyboardShortcut(.upArrow, modifiers: [])
                    .accessibilityLabel("Previous file")
                    .disabled(results.isEmpty || resultQuery != query)
                Button { step(1) } label: { Image(systemName: "arrow.down") }
                    .buttonStyle(IDEChromeButton())
                    .keyboardShortcut(.downArrow, modifiers: [])
                    .accessibilityLabel("Next file")
                    .disabled(results.isEmpty || resultQuery != query)
                Spacer()
                Button("Open file", action: openSelection)
                    .buttonStyle(IDEChromeButton(emphasis: .primary))
                    .disabled(selection == nil || resultQuery != query)
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 8)
        }
        .background(IDETheme.panel.ignoresSafeArea())
        .foregroundStyle(IDETheme.ink)
        .task { searchFocused = true }
        .task(id: query) {
            let currentQuery = query
            if !currentQuery.isEmpty {
                do { try await Task.sleep(for: .milliseconds(80)) }
                catch { return }
            }
            let fetched = await Task.detached(priority: .userInitiated) {
                MobileQuickOpen.results(for: currentQuery, entries: entries, recent: recent)
            }.value
            guard !Task.isCancelled, query == currentQuery else { return }
            results = fetched
            resultQuery = currentQuery
            selection = fetched.first?.id
        }
    }

    private func row(_ entry: MobileQuickOpen.Entry) -> some View {
        HStack(spacing: 10) {
            Image(systemName: entry.id.pathExtension == "swift" ? "swift" : "doc.text")
                .foregroundStyle(IDETheme.accent)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.name)
                    .font(.subheadline.weight(.semibold)).foregroundStyle(IDETheme.ink)
                    .lineLimit(1)
                Text(entry.path)
                    .font(.caption).foregroundStyle(IDETheme.muted)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 4)
            if selection == entry.id {
                Image(systemName: "return")
                    .font(.caption.weight(.semibold)).foregroundStyle(IDETheme.accent)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .frame(minHeight: 46)
        .contentShape(Rectangle())
        .background(selection == entry.id ? IDETheme.accent.opacity(0.13) : .clear,
                    in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }

    private func step(_ delta: Int) {
        guard resultQuery == query, !results.isEmpty else { return }
        let current = results.firstIndex { $0.id == selection } ?? (delta > 0 ? -1 : results.count)
        selection = results[max(0, min(results.count - 1, current + delta))].id
    }

    private func openSelection() {
        guard resultQuery == query, let selection else { return }
        onOpen(selection)
    }
}
