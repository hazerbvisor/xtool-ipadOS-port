import Foundation

/// An offline, read-only index. Compiler identities are accepted only from a matching
/// portable IndexStore export. Name matches are deliberately never promoted to semantic ones.
public struct MobileSourceIndex: Sendable {
    public struct Hit: Hashable, Identifiable, Sendable {
        public let path: String
        public let name: String
        public let line: Int
        public let column: Int // 1-based UTF-16, matching UITextView
        public let kind: String? // non-nil for declarations
        public let usr: String?
        public let detail: String
        public var id: String { "\(path):\(line):\(column):\(usr ?? ""):\(kind ?? "")" }
    }
    public private(set) var declarations: [Hit] = []
    public private(set) var fileCount = 0
    public private(set) var truncated = false
    public private(set) var indexStatus = "Offline source index"
    public private(set) var compilerBacked = false
    private var occurrences: [String: [Hit]] = [:]
    public var completionNames: [String] { Array(Set(declarations.map(\.name))).sorted() }
    public init() {}

    public func references(to declaration: Hit) -> [Hit] {
        (occurrences[declaration.name] ?? []).filter { match in
            match.kind == nil && (declaration.usr == nil || match.usr == declaration.usr)
        }
    }
    public func definitions(atPath path: String, name: String, line: Int, column: Int) -> [Hit] {
        let candidates = definitions(named: name)
        let here = (candidates + (occurrences[name] ?? [])).first {
            $0.path == path && $0.line == line && column >= $0.column && column < $0.column + name.utf16.count && $0.usr != nil
        }
        if let identity = here?.usr { return candidates.filter { $0.usr == identity } }
        return candidates
    }
    public static func isSimpleNewName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 80, !XToolLex.keywords.contains(name),
              let first = name.utf8.first, (65...90).contains(first) || (97...122).contains(first) || first == 95 else { return false }
        return name.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 95 }
    }
    public func definitions(named name: String) -> [Hit] { declarations.filter { $0.name == name } }

    /// Restrict all work to ordinary source files inside this project. Skip dependency/build
    /// forests; limit enumerated entries, memory and token count independently of disk size.
    public static func scan(root: URL, drafts: [String: String]) -> Self {
        let base = root.resolvingSymlinksInPath().standardizedFileURL
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        var result = Self(), files: [String: String] = [:], remaining = 3_000_000, visited = 0
        let exts: Set<String> = ["swift", "m", "mm", "c", "cc", "cpp", "cxx", "h", "hxx", "hpp", "hh"]
        let ignored: Set<String> = ["node_modules", "DerivedData", "Carthage", "Pods", "vendor", "build", "target"]
        if let items = fm.enumerator(at: base, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
            for case let item as URL in items {
                if Task.isCancelled { break }
                visited += 1
                if visited > 14_000 || files.count >= 240 { result.truncated = true; break }
                guard let v = try? item.resourceValues(forKeys: keys) else { continue }
                if v.isSymbolicLink == true || (v.isDirectory == true && (ignored.contains(item.lastPathComponent) || items.level > 20)) {
                    items.skipDescendants(); continue
                }
                guard v.isRegularFile == true, exts.contains(item.pathExtension.lowercased()),
                      item.standardizedFileURL.path.hasPrefix(base.path + "/") else { continue }
                let path = String(item.standardizedFileURL.path.dropFirst(base.path.count + 1))
                let text: String
                if let draft = drafts[path] {
                    guard draft.utf8.count <= min(384_000, remaining) else { result.truncated = true; continue }
                    text = draft
                } else {
                    guard let size = v.fileSize, size <= min(384_000, remaining) else { result.truncated = true; continue }
                    guard let data = try? Data(contentsOf: item), data.count <= min(384_000, remaining),
                          let source = String(data: data, encoding: .utf8), !data.contains(0) else { continue }
                    text = source
                }
                remaining -= text.utf8.count
                files[path] = text
            }
        }
        result.index(files: files, portable: readPortable(in: base))
        return result
    }

    private struct Portable: Decodable {
        let schema: Int
        let provider: String
        let files: [String: File]
        let sourceRoster: [String: String]?
        struct File: Decodable { let fingerprint: String; let symbols: [Symbol] }
        struct Symbol: Decodable { let name: String; let usr: String; let line: Int; let column: Int; let kind: String? }
    }
    private static func readPortable(in base: URL) -> Portable? {
        let url = base.appendingPathComponent("xtool-symbols.json")
        guard let v = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              v.isRegularFile == true, v.isSymbolicLink != true, let size = v.fileSize, size <= 8_000_000,
              let data = try? Data(contentsOf: url), data.count <= 8_000_000,
              let value = try? JSONDecoder().decode(Portable.self, from: data),
              value.schema == 1, value.provider == "swift-clang-indexstore", value.files.count <= 240 else { return nil }
        return value
    }
    /// Freshness fingerprint, not a trust/signature mechanism. No index can modify files.
    static func fingerprint(_ text: String) -> String {
        let h = text.utf8.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        return String(h, radix: 16)
    }

    private mutating func index(files: [String: String], portable: Portable?) {
        fileCount = files.count
        // Reject the entire semantic snapshot if one indexed source changed (including open buffers).
        let fresh: Bool
        if let p = portable, !p.files.isEmpty {
            let fingerprints = files.mapValues(Self.fingerprint)
            let unchanged = p.files.allSatisfy { key, value in fingerprints[key] == value.fingerprint }
            // New/deleted files can change name binding even if the old call sites still
            // look identical. Check the roster recorded when the host exported the index.
            fresh = unchanged && (p.sourceRoster.map { $0 == fingerprints } ?? true)
            indexStatus = fresh ? "Compiler index + offline source" : "Compiler index out of date · using offline source"
        } else { fresh = false }
        compilerBacked = fresh
        var remaining = 95_000
        let declarationsAfter: Set<String> = ["class", "struct", "enum", "actor", "protocol", "extension", "func", "var", "let", "typealias", "associatedtype", "namespace", "concept", "union", "interface"]
        for path in files.keys.sorted() {
            if Task.isCancelled { break }
            guard let text = files[path] else { continue }
            let lines = text.components(separatedBy: "\n")
            // Each token on a long/minified line must reuse its excerpt, not repeatedly
            // trim/copy the whole line (which turns indexing into quadratic work).
            let excerpts = lines.map { String($0.drop(while: { $0 == " " || $0 == "\t" }).prefix(150)) }
            var claimed: Set<Int64> = []
            func key(_ line: Int, _ column: Int) -> Int64 { (Int64(line) << 32) | Int64(column) }
            func excerpt(_ line: Int) -> String {
                guard line > 0 && line <= lines.count else { return "" }
                return excerpts[line-1]
            }
            if fresh, let rows = portable?.files[path]?.symbols {
                let utf16Lines = lines.map { $0 as NSString }
                for row in rows {
                    guard remaining > 0 else { truncated = true; break }
                    guard !row.usr.isEmpty, row.usr.utf8.count <= 2048, !row.name.isEmpty, row.name.utf8.count <= 300,
                          row.line > 0, row.line <= lines.count, row.column > 0, row.column <= utf16Lines[row.line - 1].length + 1 else { continue }
                    let line = utf16Lines[row.line - 1]
                    let nameLength = (row.name as NSString).length
                    // Do not trust JSON positions as editable ranges. Only actual source spellings are actionable.
                    guard row.column - 1 <= line.length - nameLength, line.substring(with: NSRange(location: row.column - 1, length: nameLength)) == row.name else { continue }
                    let hit = Hit(path: path, name: row.name, line: row.line, column: row.column, kind: row.kind, usr: row.usr, detail: excerpt(row.line))
                    if row.kind != nil { declarations.append(hit) } else { occurrences[row.name, default: []].append(hit) }
                    claimed.insert(key(row.line, row.column)); remaining -= 1
                }
            }
            let tokenLimit = min(100_000, remaining * 4 + 16)
            let tokens = XToolLex.tokens(text, limit: tokenLimit)
            if tokens.count == tokenLimit { truncated = true }
            var previous = ""
            for token in tokens {
                defer { previous = token.value }
                guard remaining > 0 else { truncated = true; break }
                guard token.kind == .word, !claimed.contains(key(token.line, token.column)), !XToolLex.keywords.contains(token.value) else { continue }
                let role = declarationsAfter.contains(previous) ? previous : nil
                let hit = Hit(path: path, name: token.value, line: token.line, column: token.column, kind: role, usr: nil, detail: excerpt(token.line))
                if role != nil { declarations.append(hit) } else { occurrences[token.value, default: []].append(hit) }
                remaining -= 1
            }
            if remaining <= 0 { truncated = true; break }
        }
        declarations.sort { ($0.name.lowercased(), $0.path, $0.line, $0.column) < ($1.name.lowercased(), $1.path, $1.line, $1.column) }
    }
}

/// Small, conservative scanner shared with the explicitly static preview. Never runs source.
/// Columns and ranges use UTF-16. Interpolated strings are opaque to the lexical index.
enum XToolLex {
    enum Kind { case word, literal, punctuation }
    struct Token { let value: String; let line: Int; let column: Int; let offset: Int; let kind: Kind }
    static let keywords = Set("actor associatedtype async await break case catch class continue default deinit defer do else enum extension fallthrough false fileprivate for func guard if import in init inout internal is let nil nonisolated open operator private protocol public repeat rethrows return self some static struct subscript super switch throw throws true try typealias var where while public namespace union interface const char int void".split(separator: " ").map(String.init))
    static func tokens(_ source: String, limit: Int = 100_000) -> [Token] {
        let u = Array(source.utf16); var result: [Token] = [], i = 0, line = 1, col = 1
        func at(_ j: Int, _ c: UInt16) -> Bool { j < u.count && u[j] == c }
        func step() { if u[i] == 10 { line += 1; col = 1 } else { col += 1 }; i += 1 }
        func letter(_ c: UInt16) -> Bool {
            c == 95 || (65...90).contains(c) || (97...122).contains(c) || (c > 127 && Unicode.Scalar(Int(c)).map(CharacterSet.letters.contains) == true)
        }
        while i < u.count && result.count < limit {
            let first = u[i]
            if first <= 32 { step(); continue }
            if at(i,47), at(i+1,47) { while i < u.count && u[i] != 10 { step() }; continue }
            if at(i,47), at(i+1,42) {
                step(); step(); var depth = 1
                while i < u.count && depth > 0 {
                    if at(i,47), at(i+1,42) { step(); step(); depth += 1 }
                    else if at(i,42), at(i+1,47) { step(); step(); depth -= 1 }
                    else { step() }
                }
                continue
            }
            let start = i, row = line, column = col
            var hashes = 0
            if first == 35 { while at(i+hashes,35) { hashes += 1 } }
            let quote = i+hashes
            if hashes > 0 && !at(quote,34) {
                // Consume a hash run once; peeking to its end from every position
                // would otherwise be quadratic on generated/comment-like content.
                for _ in 0..<hashes { step() }
                result.append(Token(value: "#", line: row, column: column, offset: start, kind: .punctuation))
                continue
            }
            let kind: Kind
            if at(quote,34) || (hashes == 0 && at(quote,39)) {
                kind = .literal
                let q = u[quote], triple = q == 34 && at(quote+1,q) && at(quote+2,q), count = triple ? 3 : 1
                for _ in 0..<(hashes+count) { step() }
                while i < u.count {
                    if at(i,92) && (0..<hashes).allSatisfy({ at(i+1+$0,35) }) {
                        for _ in 0..<(1+hashes) { step() }; if i < u.count { step() }; continue
                    }
                    if at(i,q) && (0..<count).allSatisfy({ at(i+$0,q) }) && (0..<hashes).allSatisfy({ at(i+count+$0,35) }) {
                        for _ in 0..<(count+hashes) { step() }; break
                    }
                    step()
                }
            } else if letter(first) {
                kind = .word; step()
                while i < u.count && (letter(u[i]) || (48...57).contains(u[i])) { step() }
            } else { kind = .punctuation; step() }
            result.append(Token(value: String(decoding: u[start..<i], as: UTF16.self), line: row, column: column, offset: start, kind: kind))
        }
        return result
    }
}
