import Foundation

@main struct EditorPreviewChecks {
    enum Failure: Error { case failed(String) }
    static func check(_ value: @autoclosure () -> Bool, _ what: String) throws { if !value() { throw Failure.failed(what) } }

    static func main() throws {
        let ids = CommandLine.arguments
        guard ids.count == 2 else { throw Failure.failed("expected fixture directory") }
        let root = URL(fileURLWithPath: ids[1])
        let indexed = MobileSourceIndex.scan(root: root, drafts: [:])
        try check(indexed.compilerBacked, "actual IndexStore snapshot is accepted")
        let rotate = indexed.definitions(named: "rotate")
        try check(rotate.count == 2 && Set(rotate.compactMap(\.usr)).count == 2, "compiler distinguishes same-name methods")
        let left = try require(rotate.first { $0.line == 1 }, "left method")
        let right = try require(rotate.first { $0.line == 2 }, "right method")
        let call = try require(indexed.references(to: left).first, "cross-file reference")
        try check(indexed.references(to: right).isEmpty, "unrelated method not included")
        let utf16column = (("func turn() -> Int { let a = \"🚲\"; _ = a; return LeftWheel().") as NSString).length + 1
        try check(call.path == "Action.swift" && call.column == utf16column, "IndexStore byte column converted to UTF-16")
        try check(indexed.definitions(atPath: call.path, name: "rotate", line: call.line, column: call.column+2) == [left], "cursor opens exact declaration")
        let modified = MobileSourceIndex.scan(root: root, drafts: ["Action.swift": "func stop() { /* rotate() /* rotate */ */ let x = #\"rotate\"#; let y = \"rotate\"; _ = x; _ = y }\n"])
        try check(!modified.compilerBacked && modified.indexStatus.contains("out of date"), "edited buffer invalidates all compiler identities")
        try check(modified.definitions(named:"stop").count == 1 && modified.definitions(named:"turn").isEmpty, "draft replaces stored source")
        let fallback = try require(modified.definitions(named:"rotate").first, "fallback declaration exists")
        try check(modified.references(to: fallback).isEmpty, "nested comments and raw strings are not references")
        try check(modified.definitions(named:"OutsideFile").isEmpty, "symlinks not followed")
        try check(indexed.completionNames.contains("rotate") && !indexed.completionNames.contains("return"), "completion uses declarations")
        let mid = MobileEditorCompletion.match(in: "🚲 Ro|tate" as NSString, at: 5)
        try check(mid?.prefix == "Ro", "UTF-16 word prefix")
        let whole = MobileEditorCompletion.match(in: "🚲 rotate" as NSString, at: 5)
        try check(whole?.word == "rotate" && whole?.range == NSRange(location: 3, length: 6), "replace suffix on mid-word completion")
        try check(MobileEditorCompletion.ranked(prefix:"ro", language:"swift", project:["rotation","rotate","rotate"]) == ["rotate","rotation"], "stable project-first ranking")
        try check(MobileEditorCompletion.ranked(prefix:"cl", language:"c", project:[]).isEmpty, "no Swift suggestions in C")
        try check(!MobileSourceIndex.isSimpleNewName("foo-bar") && !MobileSourceIndex.isSimpleNewName("return") && MobileSourceIndex.isSimpleNewName("turnLeft2"), "rename validation")
        let preview = MobileSourcePreview.parse("""
        // Text("not on screen")
        struct Panel: View {
          var body: some View {
            VStack(spacing: 16) {
               Image(systemName: "hammer.circle.fill").font(.system(size: 64))
               Text("Preview title").font(.headline).foregroundStyle(.blue)
               Text(model.title)
               Button("Continue") { mutateSomething(); Text("hidden in action") }
               if hasAccount { Text("hidden in conditional") }
            }.padding()
          }
        }
        """, filename:"Panel.swift")
        let outer = try require(preview.nodes.first, "static layout root")
        try check(outer.element == .vertical && outer.spacing == 16 && outer.padding, "layout attributes")
        try check(outer.children.map(\.element) == [.symbol,.text,.unsupported,.button,.unsupported], "dynamic code clearly marked, closures not interpreted")
        try check(outer.children[0].symbol == "hammer.circle.fill" && outer.children[0].iconSize == 64, "static SF symbol")
        try check(outer.children[1].value == "Preview title" && outer.children[1].fontStyle == "headline" && outer.children[1].foreground == "blue", "source text and supported styling")
        try check(preview.unsupportedCount == 2, "all unsupported elements reported")
        try check(MobileSourcePreview.parse("struct Model {}",filename:"Model.swift").nodes.isEmpty, "non-view has no made-up layout")
        try check(MobileSourcePreview.parse(String(repeating:" ",count:250_000),filename:"Huge.swift").nodes.isEmpty,"source size cap")
        let hashRun = XToolLex.tokens(String(repeating: "#", count: 100_000)+" struct Tail {}")
        try check(hashRun.contains { $0.value == "Tail" }, "long hash run must not exhaust the scanner")
        try check(Set(outer.children.map(\.id)).count == outer.children.count, "preview nodes have stable distinct source identities")
        let added = root.appendingPathComponent("NewOverload.swift")
        try "extension LeftWheel {}".write(to: added, atomically: true, encoding: .utf8)
        try check(!MobileSourceIndex.scan(root: root, drafts: [:]).compilerBacked, "new file can change resolution; snapshot must be disabled")
        let shell = root.appendingPathComponent("xtool-simulator.sh")
        try MobileSimulatorHandoff.script.write(to: shell, atomically:true, encoding:.utf8)
        print("PASS: actual compiler-linked overloads, Unicode columns, cursor targets, stale drafts, content filtering, completion and safe SwiftUI preview")
    }
    static func require<T>(_ val:T?, _ msg:String) throws -> T { guard let val else { throw Failure.failed(msg) }; return val }
}
