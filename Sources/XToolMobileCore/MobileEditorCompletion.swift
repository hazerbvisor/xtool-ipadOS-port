import Foundation

/// Offline completions from project declarations plus language vocabulary. Not a type checker.
public enum MobileEditorCompletion {
    private static let swift = ["actor", "associatedtype", "async", "await", "case", "catch", "class", "defer", "enum", "extension", "fileprivate", "func", "guard", "import", "init", "isolated", "let", "nonisolated", "override", "private", "protocol", "public", "return", "self", "some", "static", "struct", "switch", "throw", "throws", "typealias", "var", "where", "Array", "Bool", "Button", "Data", "Double", "ForEach", "HStack", "Image", "Int", "Label", "List", "NavigationStack", "String", "Task", "Text", "URL", "View", "VStack", "ZStack"]
    private static let c = ["break", "case", "char", "const", "continue", "default", "double", "enum", "extern", "float", "for", "include", "inline", "int", "return", "signed", "sizeof", "static", "struct", "switch", "typedef", "union", "unsigned", "void", "volatile", "while"]
    private static let cpp = ["alignas", "class", "constexpr", "decltype", "namespace", "noexcept", "nullptr", "private", "protected", "public", "string", "template", "typename", "vector", "virtual"]
    public static func ranked(prefix: String, language: String, project: [String], limit: Int = 4) -> [String] {
        guard prefix.count >= 2, !prefix.isEmpty, limit > 0, language != "plainText" else { return [] }
        let vocabulary = language == "swift" ? swift : c + (["cpp", "objectiveCpp"].contains(language) ? cpp : [])
        let lower = prefix.lowercased()
        func candidates(_ words: [String]) -> [String] {
            words.filter { $0 != prefix && $0.lowercased().hasPrefix(lower) }.sorted {
                let l = ($0.hasPrefix(prefix) ? 0 : 1, $0.count, $0)
                let r = ($1.hasPrefix(prefix) ? 0 : 1, $1.count, $1)
                return l < r
            }
        }
        var seen = Set<String>()
        return Array((candidates(project) + candidates(vocabulary)).filter { seen.insert($0).inserted }.prefix(limit))
    }

    /// Returns the full token for replacement, including the suffix after a mid-word cursor.
    /// UITextView positions, even after emoji, are UTF-16 offsets.
    public struct Match: Equatable, Sendable { public let word: String; public let prefix: String; public let range: NSRange }
    public static func match(in text: NSString, at caret: Int) -> Match? {
        guard caret >= 0, caret <= text.length else { return nil }
        func wordUnit(_ c: unichar) -> Bool {
            c == 95 || (48...57).contains(c) || (65...90).contains(c) || (97...122).contains(c)
            || (c > 127 && Unicode.Scalar(Int(c)).map(CharacterSet.alphanumerics.contains) == true)
        }
        var start = caret, end = caret
        while start > 0 && caret-start < 256 && wordUnit(text.character(at: start-1)) { start -= 1 }
        while end < text.length && end-start < 512 && wordUnit(text.character(at: end)) { end += 1 }
        guard end > start, (65...90).contains(text.character(at: start)) || (97...122).contains(text.character(at: start))
            || text.character(at: start) == 95 || text.character(at: start) > 127 else { return nil }
        let range = NSRange(location: start, length: end-start)
        return Match(word: text.substring(with: range), prefix: text.substring(with: NSRange(location: start, length: caret-start)), range: range)
    }
}
