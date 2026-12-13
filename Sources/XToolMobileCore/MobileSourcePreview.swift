import Foundation

/// Renders a deliberately small declarative subset, never compiling or running workspace
/// code. Unknown calls and dynamic content stay visible as placeholders instead of a
/// fabricated screenshot. Parsing/view depth and source size are bounded on mobile.
public struct MobileSourcePreview: Sendable {
    public enum Element: String, Sendable { case vertical, horizontal, overlay, group, scroll, text, symbol, label, button, spacer, divider, unsupported }
    public struct Node: Sendable, Identifiable {
        public fileprivate(set) var id = 0 // UTF-16 offset of the element in this immutable source snapshot
        public let element: Element
        public var value = ""
        public var symbol = ""
        public var children: [Node] = []
        public var padding = false
        public var fontStyle = ""
        public var foreground = ""
        public var spacing: Int?
        public var iconSize: Int?
        init(_ element: Element, _ value: String = "") { self.element = element; self.value = value }
    }
    public let nodes: [Node]
    public let unsupportedCount: Int
    public let message: String
    public static func parse(_ source: String, filename: String) -> Self {
        func unavailable(_ why: String) -> Self { .init(nodes: [], unsupportedCount: 0, message: why) }
        guard filename.lowercased().hasSuffix(".swift") else { return unavailable("Open a SwiftUI view file to see a layout preview.") }
        guard source.utf8.count <= 240_000 else { return unavailable("This file exceeds the 240 KB preview limit.") }
        let t = XToolLex.tokens(source, limit: 38_001)
        guard t.count <= 38_000 else { return unavailable("This file exceeds the preview token limit.") }
        // Prefer the first SwiftUI View.body; a #Preview may instead refer to a custom view by name.
        var begin: Int?
        for i in t.indices where t[i].value == "var" && i + 4 < t.count {
            guard t[i+1].value == "body", t[i+2].value == ":" else { continue }
            if let brace = t[(i+3)..<min(t.endIndex,i+15)].firstIndex(where: { $0.value == "{" }),
               t[(i+3)..<brace].contains(where: { $0.value == "View" }) { begin = brace; break }
        }
        if begin == nil {
            for i in t.indices where t[i].value == "#" && i+2 < t.count && t[i+1].value == "Preview" {
                if let brace = t[(i+2)..<min(t.endIndex,i+24)].firstIndex(where: { $0.value == "{" }) { begin = brace; break }
            }
        }
        guard let begin else { return unavailable("No SwiftUI View.body or #Preview block was found.") }
        var parser = Parser(tokens: t, index: begin+1)
        let nodes = parser.children(depth: 0)
        return .init(nodes: nodes, unsupportedCount: parser.unsupported,
            message: parser.limited ? "Preview limit reached; the remaining layout was omitted." : "Source layout only. Dynamic code, actions and unlisted modifiers do not run.")
    }

    private struct Parser {
        let tokens: [XToolLex.Token]
        var index: Int
        var count = 0
        var unsupported = 0
        var limited = false
        var value: String { index < tokens.count ? tokens[index].value : "" }
        mutating func group(_ opening: String, _ closing: String) -> ArraySlice<XToolLex.Token> {
            let start = index
            guard value == opening else { return tokens[start..<start] }
            index += 1; let content = index
            var level = 1
            while index < tokens.count {
                if value == opening { level += 1 }
                if value == closing { level -= 1; if level == 0 { let end = index; index += 1; return tokens[content..<end] } }
                index += 1
            }
            return tokens[start..<start]
        }
        func literal(_ token: XToolLex.Token) -> String? {
            guard token.kind == .literal, token.value.first == "\"", token.value.last == "\"", !token.value.hasPrefix("\"\"\""),
                  token.value.utf8.count <= 1024,
                  let json = token.value.data(using: .utf8),
                  let v = try? JSONDecoder().decode(String.self, from: json) else { return nil }
            return v
        }
        func firstNumber(_ args: [String], after key: String) -> Int? {
            guard let p = args.firstIndex(of: key), p+2 < args.count, args[p+1] == ":" else { return nil }
            let digits = args[(p+2)...].prefix { $0.count == 1 && "0123456789".contains($0) }.joined()
            return Int(digits).map { min(96, max(0, $0)) }
        }
        mutating func children(depth: Int) -> [Node] {
            var result: [Node] = []
            while index < tokens.count && value != "}" {
                if count >= 120 || depth > 12 { limited = true; break }
                let name = value, identity = tokens[index].offset
                if name == ";" || name == "return" { index += 1; continue }
                guard tokens[index].kind == .word else {
                    if name == "{" { _ = group("{", "}") } else { index += 1 }
                    continue
                }
                index += 1; count += 1
                let args = group("(", ")")
                let vals = args.map(\.value)
                var node: Node
                switch name {
                case "VStack", "HStack", "ZStack", "Group", "ScrollView":
                    let kind: Element = name == "VStack" ? .vertical : name == "HStack" ? .horizontal : name == "ZStack" ? .overlay : name == "ScrollView" ? .scroll : .group
                    node = Node(kind)
                    node.spacing = firstNumber(vals, after: "spacing")
                    if value == "{" { index += 1; node.children = children(depth: depth+1); if value == "}" { index += 1 } }
                case "Text" where args.count == 1 && args.first.flatMap(literal) != nil:
                    node = Node(.text, literal(args.first!)!)
                case "Image" where args.count == 3 && vals.prefix(2).elementsEqual(["systemName",":"]) && args.last.flatMap(literal) != nil:
                    node = Node(.symbol); node.symbol = literal(args.last!)!
                case "Label" where args.count == 5 && Array(vals[1..<4]) == [",","systemImage",":"] && args.first.flatMap(literal) != nil && args.last.flatMap(literal) != nil:
                    node = Node(.label, literal(args.first!)!); node.symbol = literal(args.last!)!
                case "Button" where args.count == 1 && args.first.flatMap(literal) != nil:
                    node = Node(.button, literal(args.first!)!); if value == "{" { _ = group("{", "}") }
                case "Spacer": node = Node(.spacer)
                case "Divider": node = Node(.divider)
                default:
                    unsupported += 1
                    node = Node(.unsupported, name == "Text" ? "Dynamic text" : name)
                    // Unknown control flow is never traversed; skip its whole branch. Likewise do not
                    // paint labels or literals embedded in action closures or conditions.
                    if ["if","else","switch","for","guard","let","var","while"].contains(name) {
                        let row = tokens[index-1].line
                        while index < tokens.count && value != "{" && value != "}" && tokens[index].line == row { index += 1 }
                    }
                    if value == "{" { _ = group("{", "}") }
                }
                while value == "." {
                    index += 1; guard index < tokens.count else { break }
                    let mod = value; index += 1
                    let values = group("(", ")").map(\.value)
                    if mod == "padding" { node.padding = true }
                    if mod == "font" && values.count == 2 && values[0] == "." { node.fontStyle = values[1] }
                    if mod == "font" { node.iconSize = firstNumber(values, after: "size") }
                    if ["foregroundStyle","foregroundColor"].contains(mod) && values.count == 2 && values[0] == "." { node.foreground = values[1] }
                    if value == "{" { _ = group("{", "}") }
                }
                node.id = identity
                result.append(node)
            }
            return result
        }
    }
}
