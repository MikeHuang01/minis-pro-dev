#!/usr/bin/env swift
// [R19.2-skill-file-paging] Executable policy harness for the bounded skill-file
// preview that replaced the SwiftUI-embedded text editor.
//
// Run: swift R192SkillFilePagingTests.swift
//
// Two layers, same pattern the R16 gate uses for SkillStore:
//  1. A faithful in-file model of `SkillFilePaginator.paginate` (the shipping
//     algorithm in Views/Skills/SkillFileEditorView.swift) exercised over real
//     inputs: empty, short, multi-line, exact-budget boundaries and a single
//     pathological line far longer than the page budget.
//  2. Source contracts that the SHIPPING file keeps the same shape, so the
//     model cannot silently drift from production:
//       - read-only paginated preview with a plain UILabel, no editable
//         UITextView on first load
//       - `pageCharBudget` is a small bounded constant
//       - a hard `maxEditableChars` cap and the Edit gate
//       - no text binding, editable view or second navigation stack in the viewport
//       - privacy-safe diagnostics (hashes/counts only)
//
// Evidence boundary: this proves the paging algorithm and the source contracts.
// It does NOT run UIKit/TextKit or claim the on-device crash is fixed.
import Foundation

var failures = 0
func check(_ label: String, _ ok: Bool) {
    print(ok ? "PASS \(label)" : "FAIL \(label)")
    if !ok { failures += 1 }
}

let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func readIOS(_ rel: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}

// MARK: - 1. Model of the shipping paginator

enum ModelPaginator {
    // Kept in sync with SkillFilePaginator.pageCharBudget via the source
    // contract in section 2.
    static let pageCharBudget = 2000
    struct Page { let text: String; let charCount: Int }

    static func paginate(_ text: String) -> [Page] {
        guard !text.isEmpty else { return [Page(text: "", charCount: 0)] }
        var pages: [Page] = []
        var buffer = ""
        var bufferCount = 0
        func flush() {
            guard !buffer.isEmpty else { return }
            pages.append(Page(text: buffer, charCount: bufferCount))
            buffer = ""
            bufferCount = 0
        }
        func utf16Width(_ ch: Character) -> Int {
            var width = 0
            for scalar in ch.unicodeScalars { width += scalar.value > 0xFFFF ? 2 : 1 }
            return width
        }
        for ch in text {
            let width = utf16Width(ch)
            if bufferCount + width > pageCharBudget, !buffer.isEmpty { flush() }
            buffer.append(ch)
            bufferCount += width
            if ch.isNewline && bufferCount >= pageCharBudget / 2 { flush() }
        }
        flush()
        if pages.isEmpty { pages.append(Page(text: "", charCount: 0)) }
        return pages
    }
}

print("[1] Paging model")
do {
    let empty = ModelPaginator.paginate("")
    check("empty input yields one empty page", empty.count == 1 && empty[0].charCount == 0 && empty[0].text.isEmpty)

    let short = "hello\nworld\n"
    let shortPages = ModelPaginator.paginate(short)
    check("a short file is a single page equal to the whole text",
          shortPages.count == 1 && shortPages[0].text == short)

    // No page may exceed the character budget.
    let big = String(repeating: "line of text\n", count: 5000)
    let bigPages = ModelPaginator.paginate(big)
    check("every page respects the character budget",
          bigPages.allSatisfy { $0.charCount <= ModelPaginator.pageCharBudget })
    check("concatenated pages reconstruct the original exactly",
          bigPages.map(\.text).joined() == big)
    check("a long file is split into many bounded pages", bigPages.count > 10)

    // A single pathological line with no newline must still be bounded.
    let oneLine = String(repeating: "A", count: 100_000)
    let oneLinePages = ModelPaginator.paginate(oneLine)
    check("a single 100k-char line is hard-split, never one huge page",
          oneLinePages.count >= 50 && oneLinePages.allSatisfy { $0.charCount <= ModelPaginator.pageCharBudget })
    check("hard-split of one long line is lossless",
          oneLinePages.map(\.text).joined() == oneLine && oneLinePages.map(\.charCount).reduce(0, +) == 100_000)

    // Boundary: exactly at the budget stays one page.
    let exact = String(repeating: "x", count: ModelPaginator.pageCharBudget)
    check("text exactly at the budget is a single page", ModelPaginator.paginate(exact).count == 1)

    // Emoji are two UTF-16 units; a page must stay bounded in UIKit's unit.
    let emoji = String(repeating: "🙂", count: 3000)
    let emojiPages = ModelPaginator.paginate(emoji)
    check("emoji pages respect the UTF-16 budget and stay lossless",
          emojiPages.allSatisfy { $0.charCount <= ModelPaginator.pageCharBudget }
          && emojiPages.map(\.text).joined() == emoji)
    let mixed = String(repeating: "汉字 👩🏽‍💻 e\u{301}\r\n\r\n\n", count: 500)
    let chunks = ModelPaginator.paginate(mixed)
    check("adjacent cells preserve exact UTF-8, blank lines, composed emoji and CRLF",
          chunks.count > 1 && chunks.map(\.text).joined().utf8.elementsEqual(mixed.utf8)
          && chunks.allSatisfy { $0.text.utf16.count == $0.charCount && $0.charCount <= ModelPaginator.pageCharBudget }
          && chunks.dropLast().allSatisfy { $0.text.last?.isNewline == true })
}

// MARK: - 2. Source contracts on the shipping file

print("\n[2] Shipping source contracts")
let editor = readIOS("Views/Skills/SkillFileEditorView.swift")
check("the shipping editor source was found", !editor.isEmpty)
check("the read-only preview owns a plain UILabel, not an editable text view",
      editor.contains("final class SkillFilePreviewViewController: UIViewController")
      && editor.contains("class SkillTextCell: UITableViewCell")
      && editor.contains("let contentLabel = UILabel()")
      && editor.contains("tableView.dequeueReusableCell(withIdentifier: \"chunk\", for: indexPath)")
      && editor.contains("let page = pages[paged ? pageIndex : indexPath.row]"))
check("the whole file is never assigned to a text view on load",
      !editor.contains("textView.text = loaded")
      && editor.contains("pages = SkillFilePaginator.paginate(loaded)"))
check("page budget is the same small bounded constant the model uses",
      editor.contains("static let pageCharBudget = \(ModelPaginator.pageCharBudget)")
      && editor.contains("if ch.isNewline && bufferCount >= pageCharBudget / 2"))
check("editing is gated by a hard size cap",
      editor.contains("static let maxEditableChars =")
      && editor.contains("guard isEditableSize else {"))
check("the editor text view is only built after Edit presents the editor controller",
      editor.contains("final class SkillFileEditorViewController: UIViewController, UITextViewDelegate")
      && editor.contains("UINavigationController(rootViewController: editor)")
      && editor.contains("nav.modalPresentationStyle = .fullScreen"))
check("the read-only viewport has no binding, observable store, or nested navigation wrapper",
      editor.contains("struct SkillPreviewViewport: UIViewControllerRepresentable")
      && editor.contains("return CGSize(width: width, height: height)")
      && !editor.contains("@Binding") && !editor.contains("@ObservedObject")
      && !editor.contains("struct SkillFileEditorView")
      && !editor.contains("NavigationStack")
      && !editor.contains("NavigationView"))
check("normal preview scrolls continuously; very large files retain paged read-only navigation",
      !editor.contains("UINavigationController(rootViewController: preview)")
      && editor.contains("private var paged: Bool { !isEditableSize && pages.count > 1 }")
      && editor.contains("paged ? 1 : pages.count") && editor.contains("control.isHidden = !paged")
      && editor.contains("prevButton.isEnabled = pageIndex > 0")
      && editor.contains("nextButton.isEnabled = pageIndex < pages.count - 1")
      && editor.contains("Task.detached(priority: .userInitiated)"))
check("write-back still goes through SkillStore.writeSkillFile",
      editor.contains("try SkillStore.shared.writeSkillFile(skillId, relativePath: relativePath, content: content)"))
check("diagnostics are hashed/count only (no file content echoed)",
      editor.contains("chars=\\(stats.utf16Count) lines=\\(stats.lineCount) maxLine=\\(stats.maxLineLength)")
      && !editor.contains("detail: page.text")
      && !editor.contains("detail: loaded"))
check("the required breadcrumb phases are present",
      ["skills.file.load.start", "skills.file.load.end", "skills.file.didAppear",
       "skills.file.page", "skills.file.layout", "skills.file.memory",
       "skills.file.edit.first", "skills.file.saved", "skills.file.disappear"]
        .allSatisfy { editor.contains("CrashBreadcrumbs.record(\"\($0)\"") })

print("")
if failures > 0 {
    print("R192SkillFilePagingTests FAILED (\(failures))")
    exit(1)
}
print("R192SkillFilePagingTests passed")
