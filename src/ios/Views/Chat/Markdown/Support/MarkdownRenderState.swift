// Foundation only: also compiled by Standalone/MarkdownPerfTests.swift.
import Foundation

/// Rendered length is NOT the source revision. A growing code fence can stay
/// one U+FFFC for hundreds of frames; finishing a table can change its render
/// without changing a single byte of Markdown. Keep just one binding per view
/// and one for the coordinator's current set of width probes.
struct MarkdownRenderKey: Equatable {
    let source: String
    let messageId: UUID?
    let blockId: UUID?
    let fontSize: CGFloat
    let displayMetrics: StreamingDisplayMetricsIdentity
    let hasParsedContent: Bool
    let prebuilt: NSAttributedString?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.messageId == rhs.messageId && lhs.blockId == rhs.blockId
            && lhs.fontSize == rhs.fontSize && lhs.displayMetrics == rhs.displayMetrics
            && lhs.hasParsedContent == rhs.hasParsedContent
            && lhs.prebuilt === rhs.prebuilt
            && sourceBytesEqual(lhs.source, rhs.source)
    }

    /// Width-only changes can preserve the AST/attributed text while forcing
    /// table and height-layout invalidation. Every other metric requires the
    /// regular render path.
    func hasSameContentAndStyle(exceptLayoutWidth other: Self) -> Bool {
        messageId == other.messageId && blockId == other.blockId
            && fontSize == other.fontSize
            && displayMetrics.fontSizeBucket == other.displayMetrics.fontSizeBucket
            && displayMetrics.displayScaleBucket == other.displayMetrics.displayScaleBucket
            && displayMetrics.dynamicTypeIdentity == other.displayMetrics.dynamicTypeIdentity
            && hasParsedContent == other.hasParsedContent && prebuilt === other.prebuilt
            && Self.sourceBytesEqual(source, other.source)
    }

    fileprivate static func sourceBytesEqual(_ lhs: String, _ rhs: String) -> Bool {
        // Repeated sizing probes normally compare the same immutable Markdown
        // value. When both views expose the identical non-empty contiguous
        // buffer, equal address + length proves byte-exact equality in O(1).
        // Never force contiguity: bridged / sliced strings can fall back to the
        // streaming byte comparison below. Canonically equivalent but distinct
        // Unicode spellings remain unequal.
        guard lhs.utf8.count == rhs.utf8.count else { return false }
        let sameNonEmptyStorage = lhs.utf8.withContiguousStorageIfAvailable { left in
            guard !left.isEmpty else { return false }
            return rhs.utf8.withContiguousStorageIfAvailable { right in
                !right.isEmpty && left.count == right.count && left.baseAddress == right.baseAddress
            } ?? false
        } ?? false
        if sameNonEmptyStorage { return true }
        return lhs.utf8.elementsEqual(rhs.utf8)
    }
}

/// Snapshot only attachment identities and UTF-16 ranges. Sizes, load state and
/// table generations MUST be read live: all can change without a storage edit.
struct MarkdownAttachmentIndex<Attachment: AnyObject> {
    typealias Entry = (attachment: Attachment, range: NSRange)
    private(set) var entries: [Entry] = []
    private(set) var length = 0

    init(_ text: NSAttributedString, key: NSAttributedString.Key) {
        append(text, key: key)
    }

    /// Used only for a verified append. Full replacements, including same-size
    /// ones, always discard the old index. Adjacent identical runs may coalesce.
    mutating func append(_ tail: NSAttributedString, key: NSAttributedString.Key) {
        let offset = length
        var added: [Entry] = []
        tail.enumerateAttribute(key, in: NSRange(location: 0, length: tail.length), options: []) { value, range, _ in
            guard let attachment = value as? Attachment else { return }
            added.append((attachment, NSRange(location: offset + range.location, length: range.length)))
        }
        if let last = entries.last, let first = added.first,
           last.attachment === first.attachment, NSMaxRange(last.range) == first.range.location {
            entries[entries.count - 1].range.length += first.range.length
            entries.append(contentsOf: added.dropFirst())
        } else {
            entries.append(contentsOf: added)
        }
        length += tail.length
    }
}

enum MarkdownStreamDiff {
    /// A byte prefix alone is unsafe when a new token extends the previous
    /// character (ZWJ sequence, combining mark, CRLF, regional indicators).
    /// In that case let TextKit replace and shape the whole string normally.
    static func appendedRange(from old: NSAttributedString, to new: NSAttributedString) -> NSRange? {
        let length = old.length
        guard length > 0, new.length > length else { return nil }
        let text = new.string
        let oldText = old.string
        guard text.utf8.starts(with: oldText.utf8) else { return nil }
        let boundary = text.utf16.index(text.utf16.startIndex, offsetBy: length)
        // Converting a UTF-16 index to String.Index succeeds only at an
        // extended-grapheme boundary. Combining marks, joined emoji, CRLF and
        // flag pairs therefore conservatively use the full shaped assignment.
        guard boundary.samePosition(in: text) != nil else { return nil }
        return NSRange(location: length, length: new.length - length)
    }

    /// No attributedSubstring copies of the entire old/new prefix. Advance to
    /// the earlier run boundary: TextKit's old fallback runs need not line up
    /// with the renderer's, and a later old run may have a different link,
    /// inline-code payload, font, or attachment even inside one new run.
    static func matchingAttributes(old: NSAttributedString, new: NSAttributedString,
                                   font: NSAttributedString.Key, attachment: NSAttributedString.Key) -> Bool {
        guard old.length <= new.length else { return false }
        let original = NSAttributedString.Key("NSOriginalFont")
        var position = 0
        while position < old.length {
            var oldRun = NSRange(), newRun = NSRange()
            var lhs = old.attributes(at: position, effectiveRange: &oldRun)
            var rhs = new.attributes(at: position, effectiveRange: &newRun)
            let lhsValue = lhs[attachment]
            let rhsValue = rhs[attachment]
            if (lhsValue == nil) != (rhsValue == nil) { return false }
            if let lhsValue, let rhsValue, (lhsValue as AnyObject) !== (rhsValue as AnyObject) { return false }
            let oldFont = lhs.removeValue(forKey: font) as? NSObject
            let newFont = rhs.removeValue(forKey: font) as? NSObject
            let originalFont = lhs.removeValue(forKey: original) as? NSObject
            rhs.removeValue(forKey: original)
            guard oldFont == newFont || (newFont != nil && newFont == originalFont),
                  (lhs as NSDictionary).isEqual(to: rhs) else { return false }
            let end = min(NSMaxRange(oldRun), NSMaxRange(newRun))
            guard end > position else { return false }
            position = end
        }
        return true
    }
}
