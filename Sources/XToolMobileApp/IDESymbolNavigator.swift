import SwiftUI
import XToolMobileCore

struct IDESymbolNavigator: View {
    let root: URL
    let drafts: [String: String]
    var initialQuery = ""
    var origin: URL? = nil
    var line = 0
    var column = 0
    let onOpen: (URL, Int, Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @XToolState private var index: MobileSourceIndex?
    @XToolState private var query = ""
    @XToolState private var selected: MobileSourceIndex.Hit?
    @XToolState private var replacement = ""
    @XToolState private var loaded = false

    var body: some View {
        NavigationStack {
            Group {
                if let index, let selected { details(selected, in: index) }
                else if let index { overview(index) }
                else { ProgressView("Indexing source files…") }
            }
            .navigationTitle(selected == nil ? "Symbols" : "Symbol detail")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if selected != nil { ToolbarItem(placement: .cancellationAction) {
                    Button { selected = nil; replacement = "" } label: { Label("All symbols", systemImage: "chevron.backward") }
                } }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .task(id: root) {
                if !loaded { query = initialQuery; loaded = true }
                let r = root, d = drafts
                let task = Task.detached(priority: .userInitiated) { MobileSourceIndex.scan(root: r, drafts: d) }
                let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
                guard !Task.isCancelled else { return }
                index = result
                let base = root.resolvingSymlinksInPath().standardizedFileURL.path + "/"
                if let path = origin?.resolvingSymlinksInPath().standardizedFileURL.path, path.hasPrefix(base), !initialQuery.isEmpty {
                    let matches = result.definitions(atPath: String(path.dropFirst(base.count)), name: initialQuery, line: line, column: column)
                    if matches.count == 1 { selected = matches[0] }
                }
            }
        }
    }

    private func overview(_ data: MobileSourceIndex) -> some View {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let hits = search.isEmpty ? data.declarations : data.declarations.filter { $0.name.localizedCaseInsensitiveContains(search) }
        return List {
            Section {
                TextField("Filter declarations", text: $query).textInputAutocapitalization(.never).autocorrectionDisabled()
                Label(data.indexStatus, systemImage: data.compilerBacked ? "checkmark.seal" : "text.magnifyingglass")
                    .font(.subheadline)
                Text("\(data.fileCount) source files · \(data.declarations.count) declarations" + (data.truncated ? " · Partial index: budget reached." : ""))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Declarations · \(hits.count)") {
                if hits.isEmpty {
                    Text(search.isEmpty ? "No declarations in the scanned sources." : "No declaration matches “\(search)”.")
                        .foregroundStyle(.secondary)
                }
                ForEach(Array(hits.prefix(150))) { hit in
                    Button { selected = hit; replacement = "" } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(hit.name).font(.system(.body, design: .monospaced))
                            Text("\(hit.kind ?? "symbol")  ·  \(hit.path):\(hit.line)").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if hits.count > 150 { Text("Showing the first 150. Type to narrow the list.").font(.caption) }
            }
            Section("What is indexed?") {
                Text("Offline results match source names, not types or overloads. For compiler-linked Swift/Clang references, include xtool-symbols.json from the host IndexStore exporter with your project. Unsaved or changed indexed files invalidate that snapshot.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func details(_ symbol: MobileSourceIndex.Hit, in data: MobileSourceIndex) -> some View {
        let refs = data.references(to: symbol)
        return List {
            Section("Declaration") {
                Text(symbol.name).font(.system(.title2, design: .monospaced).weight(.medium))
                location(symbol, title: "Go to definition")
                Text(symbol.usr == nil ? "Offline name match. Same-name symbols can be unrelated." : "Resolved by compiler identity, so same-name overloads are kept separate.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section(symbol.usr == nil ? "Possible references · \(refs.count)" : "Indexed references · \(refs.count)") {
                if refs.isEmpty { Text("None in the indexed source files.").foregroundStyle(.secondary) }
                ForEach(Array(refs.prefix(120))) { hit in location(hit) }
                if refs.count > 120 { Text("Showing the first 120 locations.").font(.footnote) }
            }
            if symbol.usr != nil {
                Section("Rename impact · read only") {
                    TextField("New base name", text: $replacement).textInputAutocapitalization(.never).autocorrectionDisabled()
                    if !replacement.isEmpty {
                        if !MobileSourceIndex.isSimpleNewName(replacement) || replacement == symbol.name {
                            Text("Use a different, non-keyword identifier made of letters, numbers and underscores.")
                        } else {
                            Text("\(symbol.name) → \(replacement) at \(1 + refs.count) indexed location(s).")
                                .font(.system(.body, design: .monospaced))
                            if !data.definitions(named: replacement).isEmpty { Text("That name already has a declaration. Review for collisions.").foregroundStyle(.orange) }
                            Text("Locations are listed above. No files are changed. Argument labels, external clients and unindexed targets require separate review.")
                        }
                    }
                }
            }
        }
    }

    private func location(_ hit: MobileSourceIndex.Hit, title: String? = nil) -> some View {
        Button { onOpen(root.appendingPathComponent(hit.path), hit.line, hit.column) } label: {
            VStack(alignment: .leading, spacing: 3) {
                if let title { Text(title).font(.headline) }
                Text("\(hit.path):\(hit.line):\(hit.column)").font(.system(.caption, design: .monospaced))
                Text(hit.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
    }
}
