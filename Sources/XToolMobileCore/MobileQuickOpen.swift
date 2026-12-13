import Foundation

/// Deterministic file ranking for the command palette. UI-specific file
/// metadata stays in the workspace navigator; only paths need to be indexed.
public enum MobileQuickOpen {
    public struct Entry: Identifiable, Hashable, Sendable {
        public let id: URL
        public let name: String
        public let path: String
        private let searchName: String
        private let searchPath: String

        public init(id: URL, name: String, path: String) {
            self.id = id
            self.name = name
            self.path = path
            searchName = MobileQuickOpen.fold(name)
            searchPath = MobileQuickOpen.fold(path)
        }

        fileprivate func score(_ terms: [String]) -> Int? {
            var result = 0
            for term in terms {
                if searchName == term {
                    result += 140
                } else if searchName.hasPrefix(term) {
                    result += 95
                } else if searchName.contains(term) {
                    result += 66
                } else if searchPath.contains(term) {
                    result += 47
                } else if term.count >= 2, let value = MobileQuickOpen.subsequence(term, in: searchName) {
                    result += value
                } else {
                    return nil
                }
            }
            return result
        }
    }

    public static func results(
        for query: String, entries: [Entry], recent: [URL], limit: Int = 60
    ) -> [Entry] {
        guard limit > 0 else { return [] }
        let terms = fold(query).split(whereSeparator: \.isWhitespace).prefix(12).map(String.init)
        var recency: [URL: Int] = [:]
        for (index, url) in recent.prefix(30).enumerated() where recency[url] == nil {
            recency[url] = 30 - index
        }
        return entries.compactMap { entry -> (entry: Entry, score: Int)? in
            guard let score = entry.score(terms) else { return nil }
            let bonus = recency[entry.id] ?? 0
            return (entry, score * 100 + bonus)
        }
        .sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            let order = $0.entry.path.localizedStandardCompare($1.entry.path)
            if order != .orderedSame { return order == .orderedAscending }
            return $0.entry.id.absoluteString < $1.entry.id.absoluteString
        }
        .prefix(limit)
        .map(\.entry)
    }

    private static func fold(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: "\\", with: "/")
    }

    private static func subsequence(_ term: String, in name: String) -> Int? {
        var next = term.startIndex
        var first: Int?
        for (index, character) in name.enumerated() where character == term[next] {
            if first == nil { first = index }
            next = term.index(after: next)
            if next == term.endIndex { return max(4, 37 - (index - (first ?? 0) - term.count + 1)) }
        }
        return nil
    }
}
