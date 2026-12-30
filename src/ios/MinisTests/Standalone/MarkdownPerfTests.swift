#!/usr/bin/env swift
// Run: swift src/ios/MinisTests/Standalone/MarkdownPerfTests.swift
// Compile the shipping Foundation code and these fixtures as a single script.
// No copied diff/cache implementation, UIKit, linked app or simulator required.
import Foundation

let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let module = ios.appendingPathComponent("Views/Chat/Markdown")
func source(_ path: String) throws -> String {
    try String(contentsOf: module.appendingPathComponent(path), encoding: .utf8)
}
let shipping = try source("Support/MarkdownRenderState.swift")
let privacyContract = try source("../../../R20Core/SessionPrivacyContract.swift")
let displayContract = try source("../../../R20Display/StreamingDisplayContract.swift")
let fixtures = #"""
func check(_ ok: Bool, _ description: String) {
    guard ok else { fatalError(description) }
    print("PASS: \(description)")
}
let message = UUID(), block = UUID()
func key(_ text: String, m: UUID = message, b: UUID = block, size: CGFloat = 16.5,
         parsed: Bool = false, pre: NSAttributedString? = nil) -> MarkdownRenderKey {
    MarkdownRenderKey(source: text, messageId: m, blockId: b, fontSize: size,
                      displayMetrics: StreamingDisplayMetricsIdentity(
                        fontSize: size, layoutWidth: 320, displayScale: 2,
                        dynamicTypeIdentity: "large"),
                      hasParsedContent: parsed, prebuilt: pre)
}
let paragraph = String(repeating: "# 章节 **bold** [链接](https://example.org/) `x` 👩‍💻\n\n", count: 1500)
let code = String(repeating: "let greeting = \"你好 👨‍👩‍👧‍👦\" // 123\n", count: 3000)
let markdown = paragraph + "```swift\n" + code
let streaming = key(markdown)
check(streaming == key(markdown), "unchanged long markdown")
let sharedMarkdown = markdown
check((0..<100).allSatisfy { _ in streaming == key(sharedMarkdown) }, "repeated sizing compares shared long source")
let rebuilt = String(decoding: Array(markdown.utf8), as: UTF8.self)
check(streaming == key(rebuilt), "independently built equal bytes")
check(key("") == key("") && key("a") != key("b"), "empty and inline storage")
check(key("a\u{301}\u{323}") != key("a\u{323}\u{301}"), "same-length canonical equivalents have distinct byte order")
check(streaming != key(markdown + "x"), "code grows even though it still renders as one U+FFFC")
check(streaming != key(String(markdown.dropLast()) + "!"), "same-length rewrite")
check(key("é") != key("e\u{301}"), "literal spelling, not canonical equivalence")
check(streaming != key(markdown, m: UUID()) && streaming != key(markdown, b: UUID()), "cell reuse")
check(streaming != key(markdown, size: 18), "font invalidation")
let tableText = "|A|B|\n|-|-|\n|x|y|"
check(key(tableText) != key(tableText, parsed: true), "finalize previously incomplete table without newline")
let first = NSAttributedString(string: "cache A"), next = NSAttributedString(string: "cache B")
check(key("a", pre: first) == key("a", pre: first) && key("a", pre: first) != key("a", pre: next), "prebuilt replacement")
func delta(_ old: String, _ new: String) -> NSRange? {
    MarkdownStreamDiff.appendedRange(from: NSAttributedString(string: old), to: NSAttributedString(string: new))
}
let suffix = "😀中文\r\n"
check(delta(markdown, markdown + suffix) == NSRange(location: markdown.utf16.count, length: suffix.utf16.count), "long Unicode UTF-16 tail")
for (a,b) in [("👩", "👩‍💻"), ("e", "e\u{301}"), ("x\r", "x\r\n"), ("🇨", "🇨🇳"), ("aaa", "aaba"), ("aa", "aa")] {
    check(delta(a,b) == nil, "cluster extension or non-append: \(a.debugDescription)")
}
let att = NSAttributedString.Key("TestAttachment"), font = NSAttributedString.Key("TestFont")
let original = NSAttributedString.Key("NSOriginalFont"), link = NSAttributedString.Key("TestLink")
final class Stub: NSObject { var generation = 0 }
let t = Stub(), c = Stub()
let live = NSMutableAttributedString(string: "中文😀", attributes: [font: "original"])
let emoji = NSRange(location: 2, length: 2)
live.addAttributes([font: "fallback", original: "original"], range: emoji)
let fresh = NSMutableAttributedString(string: "中文😀+", attributes: [font: "original"])
func same() -> Bool { MarkdownStreamDiff.matchingAttributes(old: live, new: fresh, font: font, attachment: att) }
check(same(), "font substitution across unequal run boundaries")
live.addAttribute(link, value: "https://example.org", range: emoji)
check(!same(), "different link late in an old run must reject append")
live.removeAttribute(link, range: emoji)
fresh.addAttribute(font, value: "larger", range: emoji)
check(!same(), "real font change must reject append")
fresh.addAttribute(font, value: "original", range: emoji)
live.addAttribute(att, value: t, range: emoji)
fresh.addAttribute(att, value: c, range: emoji)
check(!same(), "changed attachment identity")
fresh.addAttribute(att, value: t, range: emoji)
check(same(), "stable attachment identity")
var idx = MarkdownAttachmentIndex<Stub>(NSAttributedString(string: paragraph), key: att)
check(idx.entries.isEmpty && idx.length == paragraph.utf16.count, "long prose has no attachment work")
let placeholder = NSAttributedString(string: "\u{fffc}", attributes: [att:t])
idx.append(placeholder, key: att)
idx.append(placeholder, key: att)
check(idx.entries.count == 1 && idx.entries[0].range == NSRange(location: paragraph.utf16.count, length: 2), "coalesced identical run across append")
let piece = NSAttributedString(string: suffix)
for _ in 0..<1000 { idx.append(piece, key: att) }
idx.append(NSAttributedString(string: "\u{fffc}", attributes: [att:c]), key: att)
check(idx.entries.count == 2 && idx.entries[1].range.location == paragraph.utf16.count + 2 + suffix.utf16.count * 1000, "UTF-16 attachment offset after 1000 appends")
t.generation = 2
check(idx.entries.first?.attachment.generation == 2, "in-place table changes remain live")
idx = MarkdownAttachmentIndex<Stub>(NSAttributedString(string: String(repeating: "a", count: idx.length)), key: att)
check(idx.entries.isEmpty, "same-length replacement discards stale attachments")
"""#
let runner = Process()
runner.executableURL = URL(fileURLWithPath: "/usr/bin/env")
runner.arguments = ["swift", "-"]
let input = Pipe()
runner.standardInput = input
try runner.run()
input.fileHandleForWriting.write(Data((privacyContract + "\n" + displayContract + "\n" + shipping + "\n" + fixtures + "\n").utf8))
input.fileHandleForWriting.closeFile()
runner.waitUntilExit()
guard runner.terminationStatus == 0 else { exit(1) }

// UIKit integration contracts complement the executable Foundation tests.
let bridge = try source("Bridge/SelectableMarkdownView.swift")
let sizing = try source("Bridge/SelectableMarkdownView+Sizing.swift")
let overlays = try source("TextKit/SelectableMarkdownTextView+AttachmentViews.swift")
let codeView = try source("Attachments/CodeBlockAttachment.swift")
precondition(shipping.contains("withContiguousStorageIfAvailable") && shipping.contains("left.baseAddress == right.baseAddress"))
precondition(bridge.contains("textView.committedRenderKey = key") && bridge.contains("MarkdownStreamDiff.matchingAttributes"))
precondition(sizing.contains("let useMeasureTextView = !committed") && sizing.contains("coord.cachedSizeKey != key"))
precondition(overlays.range(of: "guard !entries.isEmpty else")!.lowerBound < overlays.range(of: "layoutManager.invalidateGlyphs(forCharacterRange: fullRange")!.lowerBound)
precondition(codeView.contains("let code: String") && !codeView.contains("code.hashValue"))
precondition(codeView.contains("UIPasteboard.general.string = codeTextView?.text") && codeView.contains("tv.isSelectable = true"))
precondition(codeView.components(separatedBy: ".sizeThatFits(").count == 2 && codeView.contains("if let cachedFitting"))
print("PASS: Markdown bridge, sizing, overlay and code-selection wiring")
