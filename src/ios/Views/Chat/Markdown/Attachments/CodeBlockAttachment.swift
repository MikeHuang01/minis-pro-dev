//
//  CodeBlockAttachment.swift
//  Minis - markdown renderer module (Views/Chat/Markdown)
//
//  Layer: Attachments.
//
//  Fenced code block: a horizontally scrolling code view with a language
//  header and copy button, sized by attachmentBounds. While a reply streams,
//  each chunk swaps in a fresh attachment at the same character; its content
//  fingerprint is folded into the text view's cell-size fingerprint
//  (SelectableMarkdownTextView+CellSizing) so that growth is not deduplicated
//  away.
//
//  Module map and conventions: Bridge/SelectableMarkdownView.swift.
//

import AVFoundation
import Combine
import CoreText
import MapKit
import Photos
import SwiftUI
import UIKit

// MARK: - Code Block Attachment

final class CodeBlockAttachment: NSTextAttachment {
    let code: String
    let language: String?
    let theme: SelectableMarkdownTheme
    let quoteDepth: Int
    /// Sequential index for view reuse across re-renders (set by MarkdownNSRenderer).
    var blockIndex: Int = 0
    /// [CodeGenDedup] Hash of (code, language), computed once by the renderer
    /// at creation. Folded into the invalidateCellSizeIfNeeded dedupe
    /// fingerprint so in-place code growth during streaming — which changes
    /// neither textStorage.length nor width — still defeats [SKIP-DEDUPE]
    /// and re-invalidates the host cell's height (the TableGenDedup
    /// counterpart for code blocks).
    let contentFingerprint: Int
    let replyCard: MinisReplyCard?
    // UI-local only. Never store interactive state in a view cache by block
    // index: the same index can belong to a different message after reuse.
    @MainActor fileprivate var cardState: ReplyInteractionState?

    /// Left inset for blockquote nesting (matches text indent).
    var leftInset: CGFloat { CGFloat(quoteDepth) * 13 }

    init(code: String, language: String?, theme: SelectableMarkdownTheme, quoteDepth: Int = 0, contentFingerprint: Int = 0, allowReplyCard: Bool = false) {
        self.replyCard = allowReplyCard && language == "minis-ui" ? MinisReplyCard.parse(code) : nil
        self.code = code
        self.language = language
        self.theme = theme
        self.quoteDepth = quoteDepth
        self.contentFingerprint = contentFingerprint
        super.init(data: nil, ofType: nil)
        // Provide a transparent image so UIKit doesn't draw a default placeholder
        self.image = Self.transparentImage
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private static let transparentImage: UIImage = {
        UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { _ in }
    }()

    static let topMargin: CGFloat = 6
    static let bottomMargin: CGFloat = 4

    /// Associated-object key retaining the copy-tap gesture target
    /// for the button's lifetime (see makeView).
    static var copyTapHandlerKey: UInt8 = 0

    /// Target object for the fallback tap gesture on the copy button —
    /// UITapGestureRecognizer needs an @objc target/action pair.
    final class CodeCopyTapHandler: NSObject {
        private let perform: () -> Void
        init(perform: @escaping () -> Void) { self.perform = perform }
        @objc func handleTap() { perform() }
    }

    /// [T-ios17-codeblock-copy-dead] Reference box for the double-fire guard:
    /// with both the control event AND the fallback gesture bound (see
    /// makeView), a version where the control path still works would invoke
    /// the copy twice per tap without it.
    final class CopyDebounce { var last = Date.distantPast }

    // Code and theme are immutable for this attachment. Horizontal scrolling
    // means text is always measured unconstrained, even after rotation. Share
    // one exact UIKit measurement between bounds, first display and reuse.
    private var cachedFitting: CGSize?

    private func formattedCode() -> NSAttributedString {
        let codeStyle = NSMutableParagraphStyle()
        codeStyle.lineSpacing = 4
        codeStyle.lineBreakMode = .byClipping
        return NSAttributedString(string: code, attributes: [
            .font: theme.codeBlockFont,
            .foregroundColor: theme.codeBlockTextColor,
            .paragraphStyle: codeStyle,
        ])
    }

    private func makeCodeTextView() -> UITextView {
        let tv = UITextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.backgroundColor = .clear
        tv.isScrollEnabled = false
        tv.textContainerInset = UIEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        tv.textContainer.lineFragmentPadding = 0
        tv.textContainer.lineBreakMode = .byClipping
        tv.attributedText = formattedCode()
        return tv
    }

    private func fittingSize(using view: UITextView? = nil) -> CGSize {
        if let cachedFitting { return cachedFitting }
        let tv = view ?? makeCodeTextView()
        let size = tv.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        cachedFitting = size
        return size
    }

    override func attachmentBounds(for textContainer: NSTextContainer?, proposedLineFragment lineFrag: CGRect, glyphPosition position: CGPoint, characterIndex charIndex: Int) -> CGRect {
        let width = lineFrag.width
        if let card = replyCard {
            return CGRect(x: 0, y: 0, width: width, height: card.height + Self.topMargin + Self.bottomMargin)
        }
        let topOffset: CGFloat = (language != nil && !language!.isEmpty) ? 28 : 12
        let contentHeight = fittingSize().height
        let bottomPadding: CGFloat = 12
        let maxCodeHeight: CGFloat = 400 - topOffset - bottomPadding
        let scrollHeight = min(contentHeight, maxCodeHeight)
        let totalHeight = topOffset + scrollHeight + bottomPadding
        let height = totalHeight + Self.topMargin + Self.bottomMargin
        return CGRect(x: 0, y: 0, width: width, height: height)
    }

    /// [T-codeblock-hide-idle-scrollbars] Turn each scroll axis' indicator —
    /// and its bounce — off when that axis has nothing to scroll.
    ///
    /// The scroll view is created with both indicators and both bounces on
    /// unconditionally, so a 3-line snippet that fits entirely inside the box
    /// still showed a vertical scrollbar and rubber-banded when dragged. Most
    /// code blocks fit, so the common case was the wrong one.
    ///
    /// Compared against `scrollHeight`, NOT `bounds.height`: the frame is
    /// `scrollHeight + bottomPadding` tall with a matching `contentInset.bottom`,
    /// so the genuinely usable height is `scrollHeight`. Using the frame height
    /// would count that padding as usable space and call a block scroll-free
    /// when its last line is actually clipped.
    ///
    /// The 0.5pt tolerance absorbs sub-pixel noise from `sizeThatFits`, which
    /// otherwise leaves a scrollbar on a block that fits exactly.
    private static func syncScrollability(_ scrollView: UIScrollView,
                                          contentSize: CGSize,
                                          visibleWidth: CGFloat,
                                          scrollHeight: CGFloat) {
        let canScrollV = contentSize.height > scrollHeight + 0.5
        let canScrollH = contentSize.width > visibleWidth + 0.5
        scrollView.showsVerticalScrollIndicator = canScrollV
        scrollView.showsHorizontalScrollIndicator = canScrollH
        // Bouncing on an axis that cannot scroll reads as a glitch, and the
        // rubber-band also competes with the enclosing message list's pan.
        scrollView.alwaysBounceVertical = canScrollV
        scrollView.alwaysBounceHorizontal = canScrollH
        // When NEITHER axis can move, stop scrolling entirely rather than
        // leaving an inert scroll view in the way. Its pan recognizer would
        // still claim the touch and then do nothing with it, which is what
        // makes dragging the message list over a code block feel like it
        // catches — the list only starts moving after the finger leaves the
        // block. `isScrollEnabled = false` removes the recognizer from
        // arbitration, so the pan reaches the list immediately.
        //
        // Text selection inside the block is unaffected: that is the
        // UITextView's own long-press/selection gestures, not this pan.
        scrollView.isScrollEnabled = canScrollV || canScrollH
        // [T-codeblock-offset-reset] A reused block (codeBlockViewCache /
        // updateExistingView) can shrink to content that fits. Its old
        // scroll position would then stay applied with scrolling switched
        // off: the content shows clipped and cannot be scrolled back.
        var offset = scrollView.contentOffset
        if !canScrollH { offset.x = 0 }
        if !canScrollV { offset.y = 0 }
        if offset != scrollView.contentOffset { scrollView.contentOffset = offset }
    }

    func makeView(width: CGFloat) -> UIView {
        let wrapper = UIView()
        wrapper.backgroundColor = .clear

        let inset = leftInset
        let contentWidth = width - inset

        let container = UIView()
        container.backgroundColor = theme.codeBlockBackground
        container.layer.cornerRadius = theme.codeBlockCornerRadius
        container.clipsToBounds = true

        var topOffset: CGFloat = 12

        // Language label
        if let language, !language.isEmpty {
            let langLabel = UILabel()
            langLabel.text = language.lowercased()
            langLabel.font = .systemFont(ofSize: 11, weight: .medium)
            langLabel.textColor = .white.withAlphaComponent(0.65)
            langLabel.frame = CGRect(x: 12, y: 8, width: contentWidth - 60, height: 16)
            container.addSubview(langLabel)
            topOffset = 28
        }

        // Scrollable code area (own the pan gesture here for reliable horizontal scroll)
        let scrollView = UIScrollView()
        scrollView.showsHorizontalScrollIndicator = true
        scrollView.showsVerticalScrollIndicator = true
        scrollView.alwaysBounceHorizontal = true
        scrollView.alwaysBounceVertical = true
        scrollView.clipsToBounds = true
        // [T-chat-statusbar-scrolltotop-mistap] Opt OUT of the status-bar tap
        // here, so that the message list can reliably opt IN.
        //
        // This looks like the setting that was reverted on the collection view,
        // but it does the opposite job. UIKit scrolls NOTHING when more than
        // one eligible (`scrollsToTop == true`) scroll view is visible — it
        // cannot tell which one the user meant. Every rendered code block is
        // its own scroll view, so leaving this at the default would make the
        // gesture work only while no code block happened to be on screen, and
        // silently do nothing otherwise.
        //
        // Keeping it off leaves the message list as the sole candidate, which
        // is what makes "tap the status bar -> jump to the top of the chat"
        // behave the same way every time. It costs nothing: a status-bar tap is
        // never a request to scroll a code snippet.
        scrollView.scrollsToTop = false

        let codeTextView = makeCodeTextView()
        let fitting = fittingSize(using: codeTextView)
        let contentHeight = fitting.height
        let fittingWidth = fitting.width
        codeTextView.frame = CGRect(x: 0, y: 0, width: fittingWidth, height: contentHeight)

        let maxCodeHeight: CGFloat = 400 - topOffset - 12
        let scrollHeight = min(contentHeight, maxCodeHeight)
        let bottomPadding: CGFloat = 12
        scrollView.frame = CGRect(x: 0, y: topOffset, width: contentWidth, height: scrollHeight + bottomPadding)
        scrollView.contentInset = UIEdgeInsets(top: 0, left: 0, bottom: bottomPadding, right: 0)
        scrollView.scrollIndicatorInsets = .zero
        scrollView.addSubview(codeTextView)
        scrollView.contentSize = CGSize(width: fittingWidth, height: contentHeight)
        Self.syncScrollability(scrollView,
                               contentSize: scrollView.contentSize,
                               visibleWidth: contentWidth,
                               scrollHeight: scrollHeight)

        // Auto-scroll to bottom during streaming
        let bottomY = scrollView.contentSize.height - scrollView.bounds.height
        if bottomY > 0 {
            scrollView.contentOffset = CGPoint(x: 0, y: bottomY)
        }

        container.addSubview(scrollView)

        let totalHeight = topOffset + scrollHeight + bottomPadding
        container.frame = CGRect(x: inset, y: 0, width: contentWidth, height: totalHeight)

        // Copy button — 44x44 hit area per Apple HIG, icon stays small visually
        let iconConfig = UIImage.SymbolConfiguration(pointSize: 9, weight: .medium)
        let copyButton = UIButton(type: .system)
        copyButton.setImage(UIImage(systemName: CompatSymbol.resolve("doc.on.doc"), withConfiguration: iconConfig), for: .normal)
        copyButton.tintColor = .white.withAlphaComponent(0.5)
        copyButton.frame = CGRect(x: contentWidth - 44, y: 0, width: 44, height: 44)
        let debounce = CopyDebounce()
        let performCopy: () -> Void = { [weak codeTextView, weak copyButton] in
            // [T-ios17-codeblock-copy-dead] Double-fire guard: on versions
            // where the control event still works, a single tap now arrives
            // through BOTH the control path and the fallback gesture below.
            // The copy itself is idempotent, but guard anyway so the action
            // runs exactly once per physical tap.
            guard Date().timeIntervalSince(debounce.last) > 0.3 else { return }
            debounce.last = Date()
            // Read directly from the UITextView so we always copy the latest
            // content, even after updateExistingView replaced the attributed text.
            UIPasteboard.general.string = codeTextView?.text
            copyButton?.setImage(UIImage(systemName: CompatSymbol.resolve("checkmark"), withConfiguration: iconConfig), for: .normal)
            copyButton?.tintColor = .systemGreen
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                copyButton?.setImage(UIImage(systemName: CompatSymbol.resolve("doc.on.doc"), withConfiguration: iconConfig), for: .normal)
                copyButton?.tintColor = .white.withAlphaComponent(0.5)
            }
        }
        copyButton.addAction(UIAction { _ in performCopy() }, for: .touchUpInside)
        // [T-ios16-codeblock-copy-regression] [T-ios17-codeblock-copy-dead]
        // ALWAYS also bind an independent tap gesture on the button, on every
        // OS version. History of this line:
        //   • iOS 16: .touchUpInside stopped firing (regressed between TF26
        //     and TF28) — the host text view's gesture/interaction graph
        //     cancels the control's touches. Fallback added, gated <17 on the
        //     assumption "iOS 17+ button works".
        //   • iOS 17: field report proved that assumption wrong — same dead
        //     button. The likely toucher is visible one screen up:
        //     addInteraction(_:) DROPS UIContextMenuInteraction on iOS 16 but
        //     KEEPS it on 17+, so 17 is exactly the version where the
        //     interaction's gesture graph exists AND no fallback was bound
        //     (18+ reworked the text-interaction stack and doesn't cancel).
        // A UITapGestureRecognizer attached to the button recognizes through
        // the gesture system rather than the control-event path, so it
        // survives the cancellation on every affected version. The version
        // gate is gone for good: it encoded a per-version guess that has now
        // been wrong twice, and the debounce in performCopy makes the
        // double-bind harmless where the control path does work.
        let tapHandler = CodeCopyTapHandler(perform: performCopy)
        let tap = UITapGestureRecognizer(target: tapHandler, action: #selector(CodeCopyTapHandler.handleTap))
        tap.cancelsTouchesInView = false
        copyButton.addGestureRecognizer(tap)
        objc_setAssociatedObject(copyButton, &Self.copyTapHandlerKey, tapHandler, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        container.addSubview(copyButton)

        container.frame.origin.y = Self.topMargin
        wrapper.addSubview(container)
        wrapper.frame = CGRect(x: 0, y: 0, width: width, height: totalHeight + Self.topMargin + Self.bottomMargin)

        return wrapper
    }

    /// Update the code text in an existing view created by `makeView(width:)` without recreating.
    func updateExistingView(_ wrapper: UIView) {
        guard let container = wrapper.subviews.first else { return }
        guard let scrollView = container.subviews.first(where: { $0 is UIScrollView }) as? UIScrollView else { return }
        guard let codeTextView = scrollView.subviews.first(where: { $0 is UITextView }) as? UITextView else { return }

        codeTextView.attributedText = formattedCode()
        let fitting = fittingSize(using: codeTextView)
        codeTextView.frame.size = fitting
        scrollView.contentSize = fitting

        // Recalculate heights to match attachmentBounds logic
        let topOffset: CGFloat = (language != nil && !language!.isEmpty) ? 28 : 12
        let maxCodeHeight: CGFloat = 400 - topOffset - 12
        let scrollHeight = min(fitting.height, maxCodeHeight)
        let bottomPadding: CGFloat = 12
        let newScrollFrame = CGRect(x: 0, y: topOffset, width: container.frame.width, height: scrollHeight + bottomPadding)
        let totalHeight = topOffset + scrollHeight + bottomPadding

        // [CodeBlockGrow] Animate the visible code-frame growing taller as more
        // lines stream in, instead of snapping. The wrapper's LOGICAL height is
        // set immediately (synchronously) because the caller reads
        // `view.frame.size.height` right after this returns to lay out the
        // TextKit attachment slot + the enclosing cell — animating that would
        // desync the code frame from the text flow. Only the wrapper's visible
        // children (the rounded background container + its scroll view) animate
        // their height, so the box smoothly extends while layout stays exact.
        // [T-codeblock-hide-idle-scrollbars] Re-evaluate on every update: a block
        // that fitted a moment ago starts scrolling once streaming pushes it past
        // maxCodeHeight, and a re-render with less content goes back to fitting.
        Self.syncScrollability(scrollView,
                               contentSize: fitting,
                               visibleWidth: container.frame.width,
                               scrollHeight: scrollHeight)

        let heightGrew = totalHeight > container.frame.size.height + 0.5
        wrapper.frame.size.height = totalHeight + Self.topMargin + Self.bottomMargin
        let applyChildFrames = {
            scrollView.frame = newScrollFrame
            container.frame.size.height = totalHeight
        }
        if heightGrew {
            UIView.animate(withDuration: 0.20,
                           delay: 0,
                           options: [.curveEaseOut, .allowUserInteraction, .beginFromCurrentState],
                           animations: applyChildFrames)
        } else {
            applyChildFrames()
        }

        // Auto-scroll to bottom during streaming
        let bottomY = scrollView.contentSize.height - scrollView.bounds.height
        if bottomY > 0 {
            scrollView.contentOffset = CGPoint(x: scrollView.contentOffset.x, y: bottomY)
        }
    }
}

// R21: data-only reply fence. Unknown or invalid data stays selectable code.
struct MinisReplyCard: Decodable {
    enum Kind: String, Decodable {
        case chart, table, steps, compare, columns, tabs, fold, calculator, map
    }
    let type: Kind
    let title: String
    let rows: [[String]]
    static func parse(_ source: String) -> Self? {
        guard source.utf8.count <= 8192,
              let card = try? JSONDecoder().decode(Self.self, from: Data(source.utf8)),
              (1...96).contains(card.title.utf8.count), (1...20).contains(card.rows.count),
              let first = card.rows.first, (1...5).contains(first.count),
              card.rows.allSatisfy({ $0.count == first.count && $0.allSatisfy { $0.utf8.count <= 512 } }) else { return nil }
        switch card.type {
        case .chart:
            guard first.count == 2, card.rows.allSatisfy({ Double($0[1])?.isFinite == true }) else { return nil }
        case .steps: guard first.count == 1 else { return nil }
        case .columns, .fold, .tabs: guard first.count == 2 else { return nil }
        case .table, .compare: guard first.count >= 2 else { return nil }
        case .calculator:
            guard card.rows.count == 1, first.count == 3, Double(first[0])?.isFinite == true,
                  ["+", "-", "*", "/"].contains(first[1]), Double(first[2])?.isFinite == true else { return nil }
        case .map:
            guard card.rows.count == 1, first.count == 2, let lat = Double(first[0]), let lon = Double(first[1]),
                  (-85.0...85.0).contains(lat), (-180.0...180.0).contains(lon) else { return nil }
        }
        return card
    }

    var height: CGFloat {
        switch type {
        case .map: return 310
        case .calculator, .tabs: return 216
        default: return min(356, 92 + CGFloat(rows.count) * 54)
        }
    }
}

@MainActor fileprivate final class ReplyInteractionState: ObservableObject {
    @Published var selection = 0
    @Published var expanded: Set<Int> = []
    @Published var lhs = ""
    @Published var rhs = ""
    @Published var op = "+"
    @Published var mapVisible = false
    // Map pans need not re-render the enclosing text view or publish a new
    // SwiftUI tree. Keep only numeric coordinates, not the MKMapView itself.
    var mapRegion: MKCoordinateRegion?

    init(card: MinisReplyCard) {
        if card.type == .calculator {
            let row = card.rows[0]
            lhs = row[0]; op = row[1]; rhs = row[2]
        }
    }
}

private struct ReplyCardContent: View {
    let card: MinisReplyCard
    let pointSize: CGFloat
    @ObservedObject var state: ReplyInteractionState
    var body: some View {
        // A short reply must never install a second vertical pan recognizer.
        ViewThatFits(in: .vertical) {
            contents.fixedSize(horizontal: false, vertical: true)
            ScrollView(.vertical) { contents }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    private var contents: some View {
            VStack(alignment: .leading, spacing: 12) {
                Text(verbatim: card.title).font(.headline).textSelection(.enabled)
                switch card.type {
                case .map: ReplyCardMap(row: card.rows[0], title: card.title, state: state)
                case .calculator: ReplyCardCalculator(state: state)
                case .chart: chart
                case .tabs:
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack {
                            ForEach(card.rows.indices, id: \.self) { i in
                                Button { state.selection = i } label: {
                                    Text(verbatim: card.rows[i][0]).padding(8)
                                        .background(Color.accentColor.opacity(state.selection == i ? 0.16 : 0), in: Capsule())
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                    Text(verbatim: card.rows[state.selection][1]).textSelection(.enabled)
                case .steps, .fold:
                    ForEach(card.rows.indices, id: \.self) { i in
                        if card.type == .fold {
                            DisclosureGroup(isExpanded: expansion(i)) {
                                Text(verbatim: card.rows[i][1]).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                            } label: { Text(verbatim: card.rows[i][0]) }
                        } else {
                            HStack(alignment: .top) {
                                Text(verbatim: String(i + 1)).bold().foregroundColor(.accentColor)
                                Text(verbatim: card.rows[i][0]).textSelection(.enabled)
                            }
                        }
                    }
                case .columns, .table, .compare: table
                }
            }.font(.system(size: pointSize))
                .frame(maxWidth: .infinity, alignment: .leading).padding(12)
    }

    private func expansion(_ index: Int) -> Binding<Bool> {
        Binding(get: { state.expanded.contains(index) }, set: { open in
            if open { state.expanded.insert(index) } else { state.expanded.remove(index) }
        })
    }

    private var table: some View {
        ScrollView(.horizontal) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(card.rows.indices, id: \.self) { i in
                    if i > 0 { Divider() }
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(card.rows[i].indices, id: \.self) { j in
                            Text(verbatim: card.rows[i][j]).fontWeight(i == 0 && card.type != .columns ? .semibold : .regular)
                                .textSelection(.enabled).frame(width: 136, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
    }

    private var chart: some View {
        let values = card.rows.map { Double($0[1]) ?? 0 }
        let largest = values.map { abs($0) }.max() ?? 0
        let signed = values.contains { $0 < 0 }
        return ForEach(card.rows.indices, id: \.self) { i in
            VStack(spacing: 4) {
                HStack {
                    Text(verbatim: card.rows[i][0]); Spacer()
                    Text(verbatim: card.rows[i][1]).monospacedDigit()
                }.textSelection(.enabled)
                GeometryReader { proxy in
                    let zero = signed ? proxy.size.width / 2 : 0
                    let span = largest > 0 ? CGFloat(values[i] / largest) * (proxy.size.width - zero) : 0
                    Capsule().fill(Color.accentColor.opacity(0.10))
                    Capsule().fill(span < 0 ? Color.orange : Color.accentColor)
                        .frame(width: abs(span)).offset(x: zero + min(span, 0))
                }.frame(height: 9)
            }
        }
    }
}

private struct ReplyCardCalculator: View {
    @ObservedObject var state: ReplyInteractionState
    private var result: String {
        guard let a = Double(state.lhs), let b = Double(state.rhs), a.isFinite, b.isFinite else { return "—" }
        let value: Double
        switch state.op {
        case "+": value = a + b
        case "-": value = a - b
        case "*": value = a * b
        default: guard b != 0 else { return "—" }; value = a / b
        }
        return value.isFinite ? String(format: "%.12g", value) : "—"
    }
    var body: some View {
        VStack(spacing: 10) {
            HStack {
                TextField("A", text: $state.lhs).onChange(of: state.lhs) { v in if v.count > 32 { state.lhs = String(v.prefix(32)) } }
                TextField("B", text: $state.rhs).onChange(of: state.rhs) { v in if v.count > 32 { state.rhs = String(v.prefix(32)) } }
            }.keyboardType(.numbersAndPunctuation).textFieldStyle(.roundedBorder)
            Picker("±", selection: $state.op) {
                Text("+").tag("+"); Text("−").tag("-"); Text("×").tag("*"); Text("÷").tag("/")
            }.pickerStyle(.segmented)
            Text(verbatim: "= " + result).font(.title3.monospacedDigit()).textSelection(.enabled)
        }
    }
}

private struct ReplyCardMap: View {
    let row: [String]
    let title: String
    @ObservedObject var state: ReplyInteractionState
    private var shareURL: URL? {
        var link = URLComponents()
        link.scheme = "https"
        link.host = "maps.apple.com"
        link.path = "/"
        link.queryItems = [URLQueryItem(name: "ll", value: "\(coordinate.latitude),\(coordinate.longitude)")]
        return link.url
    }
    private var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: Double(row[0]) ?? 0, longitude: Double(row[1]) ?? 0)
    }
    var body: some View {
        VStack(spacing: 8) {
            Text(verbatim: row.joined(separator: ", ")).textSelection(.enabled)
            if state.mapVisible { ReplyPinMap(coordinate: coordinate, state: state).frame(height: 154).cornerRadius(10) }
            HStack {
                Button { state.mapVisible.toggle() } label: {
                    Image(systemName: state.mapVisible ? "eye.slash" : "map").frame(minWidth: 44, minHeight: 44)
                }.accessibilityLabel(Text(state.mapVisible ? AppLocalized("Hide Map") : AppLocalized("Show Map")))
                Button {
                    let item = MKMapItem(placemark: MKPlacemark(coordinate: coordinate))
                    item.name = title
                    item.openInMaps(launchOptions: nil)
                } label: {
                    Label(AppLocalized("Open in Maps"), systemImage: "arrow.up.right.square").frame(minHeight: 44)
                }
                if let shareURL {
                    ShareLink(item: shareURL) {
                        Image(systemName: "square.and.arrow.up").frame(minWidth: 44, minHeight: 44)
                    }.accessibilityLabel(Text(AppLocalized("Share")))
                }
            }.buttonStyle(.borderless)
        }
    }
}

private struct ReplyPinMap: UIViewRepresentable {
    let coordinate: CLLocationCoordinate2D
    let state: ReplyInteractionState
    @MainActor final class Coordinator: NSObject, MKMapViewDelegate {
        weak var state: ReplyInteractionState?
        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            state?.mapRegion = mapView.region
        }
    }
    func makeCoordinator() -> Coordinator {
        let delegate = Coordinator()
        delegate.state = state
        return delegate
    }
    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        let pin = MKPointAnnotation(); pin.coordinate = coordinate
        map.addAnnotation(pin)
        map.setRegion(state.mapRegion ?? MKCoordinateRegion(center: coordinate, latitudinalMeters: 3000, longitudinalMeters: 3000), animated: false)
        map.delegate = context.coordinator
        return map
    }
    func updateUIView(_ map: MKMapView, context: Context) {}
    static func dismantleUIView(_ map: MKMapView, coordinator: Coordinator) { map.delegate = nil }
}

@MainActor final class ReplyCardHost: UIView {
    init(_ card: MinisReplyCard, width: CGFloat, attachment: CodeBlockAttachment) {
        let top = CodeBlockAttachment.topMargin
        let inset = attachment.leftInset
        super.init(frame: CGRect(x: 0, y: 0, width: width, height: top + card.height + CodeBlockAttachment.bottomMargin))
        let size = CGFloat(attachment.theme.baseFontSize)
        let state = attachment.cardState ?? ReplyInteractionState(card: card)
        attachment.cardState = state
        let hosted = UIHostingConfiguration {
            ReplyCardContent(card: card, pointSize: size, state: state)
        }.margins(.all, 0).makeContentView()
        hosted.frame = CGRect(x: inset, y: top, width: max(0, width - inset), height: card.height)
        hosted.autoresizingMask = [.flexibleWidth]
        addSubview(hosted)
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        // Keep the enclosing conversation the only status-bar tap target.
        // Only visit this card's subtree; never change parent pan gestures.
        suppressScrollToTop(in: self)
    }
    private func suppressScrollToTop(in view: UIView) {
        for child in view.subviews {
            if let scroll = child as? UIScrollView, scroll.scrollsToTop { scroll.scrollsToTop = false }
            suppressScrollToTop(in: child)
        }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
}
