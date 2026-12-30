//
//  SelectableMarkdownView.swift
//  Minis - markdown renderer module (Views/Chat/Markdown)
//
//  Layer: Bridge - the module's entry point.
//
//  SelectableMarkdownView is the SwiftUI view chat cells use to show a
//  markdown text block: it owns a SelectableMarkdownTextView, feeds it the
//  attributed string, and reports its height to SwiftUI.
//
//  Module map
//  ==========
//
//  Data flow for one text block:
//
//    markdown String
//      -> MinisMarkdownParser (Agent/Markdown)      [BlockNode] / [InlineNode]
//      -> MarkdownNSRenderer (Rendering/)           NSAttributedString with
//                                                   NSTextAttachments
//      -> SelectableMarkdownTextView (TextKit/)     UITextView; puts a UIView
//                                                   over every attachment
//      -> SelectableMarkdownView (Bridge/)          UIViewRepresentable
//
//  Layers - dependencies point down this list:
//
//    Bridge/       SelectableMarkdownView, +Sizing, +Coordinator,
//                  +WatchdogProbe (DEBUG)
//    TextKit/      SelectableMarkdownTextView (core + 6 extension files),
//                  MinisLayoutManager, SelectionTextExpander
//    Attachments/  CodeBlock, Math, Image, Video, Audio, ThematicBreak,
//                  Table/ (TableAttachment, TableLayoutPlanning,
//                  TableScrollView, TableCellViews)
//    Rendering/    MarkdownNSRenderer
//    Media/        NativeMediaImageCache (+ downsampling helpers),
//                  MediaPreviewPresentation (tap -> full-screen preview)
//    Support/      MarkdownTheme, MarkdownLoggers, MinisLinkResolution,
//                  MarkdownUIKitHelpers, MinisToast (app-wide)
//
//  Edges that go against that order - do not add more:
//    - TextKit -> Bridge: the text view casts its delegate to
//      SelectableMarkdownView.Coordinator to reach the renderer and message id.
//    - No shared attachment protocol yet: the text view (+AttachmentViews,
//      +CellSizing), SelectionTextExpander and the bridge check for concrete
//      attachment classes.
//    - App state: table-cell read aloud uses the voice player and chat view
//      model; minis:// resolution reads the active session id.
//
//  Adding an attachment kind touches:
//    1. Attachments/<Kind>Attachment.swift - NSTextAttachment subclass with
//       attachmentBounds(...) and makeView(width:).
//    2. MarkdownNSRenderer - create it; cache it per renderer if it is costly,
//       like the existing attachment caches.
//    3. SelectableMarkdownTextView+AttachmentViews - create and place its view.
//    4. SelectableMarkdownTextView+CellSizing - if it can change size in
//       place, fold a generation counter into the cell-size fingerprint and the
//       async-render signal.
//    5. SelectionTextExpander - give it a text form, or copy drops it.
//
//  History and conventions
//  =======================
//
//  Until the split this module was a single ~10k-line file,
//  Views/Chat/SelectableMarkdownView.swift. The code was moved verbatim. Apart
//  from location, the only differences are:
//    - every file repeats the original file's import list, so name lookup is
//      unchanged (trim per file when convenient);
//    - declarations used from another file lost `private` / `fileprivate`.
//      They are module-internal now; treat them as private to this module;
//    - SelectableMarkdownTextView keeps all stored properties in its class
//      body (extensions cannot store), in their original order;
//    - extension files wrap their members in `extension <Type> { ... }`.
//  Large types are split into `Type+Concern.swift` extensions. New code goes
//  into the file whose concern it belongs to, not back into a catch-all.
//  Source-scanning tests (MinisTests/Standalone) read every file under
//  Views/Chat/Markdown/, so code can move between these files freely.
//

import AVFoundation
import Combine
import CoreText
import Photos
import SwiftUI
import UIKit

// MARK: - SelectableMarkdownView (UIViewRepresentable)

/// SwiftUI wrapper for the UITextView-based selectable Markdown renderer.
struct SelectableMarkdownView: UIViewRepresentable {
    let markdown: String
    var cachedContent: MarkdownContent?
    var cachedAttributedString: NSAttributedString?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.displayScale) private var displayScale

    func renderKey(layoutWidth: CGFloat) -> MarkdownRenderKey {
        MarkdownRenderKey(source: markdown, messageId: messageId, blockId: blockId,
                          fontSize: FontSettings.shared.scaledMessage(16.5),
                          displayMetrics: StreamingDisplayMetricsIdentity(
                            fontSize: FontSettings.shared.scaledMessage(16.5),
                            layoutWidth: layoutWidth, displayScale: displayScale,
                            dynamicTypeIdentity: String(describing: dynamicTypeSize)
                          ),
                          hasParsedContent: cachedContent != nil, prebuilt: cachedAttributedString)
    }
    /// Optional owning assistant message id. When set, inline image tap
    /// gestures route to a paged gallery of all markdown-embedded images in
    /// that message. Leave nil for standalone markdown rendering.
    var messageId: UUID?
    /// Optional block identity for table slot-cache keying. In V3
    /// cell-per-block, each AssistantBlock has its own UUID — using it as
    /// the slot key guarantees uniqueness even when two tables in the same
    /// message have identical content.
    var blockId: UUID?
    /// Called when the user taps a blank (non-link, non-code) area of the text view.
    /// The CGPoint is the tap location in **window coordinates**.
    var onTapBlank: ((CGPoint) -> Void)?
    /// [#414] Gate for `onTapBlank` - see SelectableMarkdownTextView.blankTapEligible.
    var blankTapEligible: (() -> Bool)? = nil
    /// Called when the user picks "Share…" from the text selection menu.
    var onShareMessages: (() -> Void)?
    /// [T-selection-menu-minis-tts] "Read from Start" (whole reply) via Minis TTS.
    var onReadAloud: (() -> Void)?
    /// [T-selection-menu-minis-tts] "Read Selection" (selected text) via Minis TTS.
    var onSpeakText: ((String) -> Void)?
    @Environment(\.openURL) private var openURL
    /// [T-in-chat-search] Search highlights of the chat this block belongs to
    /// (nil outside the message list) and whether the row is dimmed.
    @Environment(\.chatSearchHighlights) private var searchHighlights
    @Environment(\.chatSearchDimmed) private var searchDimmed
    /// [T-multi-select-share] True while this block is drawn for the share
    /// picker / an export. The quote copy control is an interaction affordance,
    /// so it must not be baked into a exported image or PDF.
    @Environment(\.chatSnapshotRendering) private var snapshotRendering

    func makeCoordinator() -> Coordinator {
        let coord = Coordinator()
        // [TableIdentityFix] When the same messageId remounts a fresh
        // Coordinator (cell reuse / SwiftUI body re-evaluation), hand the
        // new Coordinator the previously-cached renderer for that message.
        // Without this every cell reuse produces a fresh renderer →
        // fresh TableAttachment objects → layoutManager sees attachments
        // with no identity continuity and keeps the early-stream glyph
        // rects cached.
        if let mid = messageId, let existing = SelectableMarkdownView.rendererCache[mid] {
            coord.renderer = existing
            SelectableMarkdownView.touchRenderer(mid)
        } else if let mid = messageId {
            SelectableMarkdownView.rendererCache[mid] = coord.renderer
            SelectableMarkdownView.touchRenderer(mid)
        }
        return coord
    }

    /// [TableIdentityFix] Per-message renderer cache: keyed by `messageId`,
    /// kept across Coordinator recreations so TableAttachment identity (and
    /// the streaming `update(...)` path) survives SwiftUI body re-evaluations
    /// / cell reuses that throw away the previous Coordinator. Without this
    /// we observed up to 6 distinct Coordinators (each with its own renderer
    /// + fresh attachments) inside a single streaming response — every
    /// throwaway one writing new attachments into textStorage and leaving
    /// the layout manager with stale glyph rects for the early small-table
    /// state. The cache uses a regular dictionary because the keys are
    /// stable across the chat session and entries are cheap; in practice
    /// it grows at the rate of unique assistant messages in the live chat.
    /// [T-renderer-cache-bounded] It used to be exactly that — an unbounded
    /// dictionary with no removal path anywhere in the app. "Entries are cheap"
    /// held per entry, but the map is keyed by MESSAGE id and lives on the
    /// type, so it was reclaimed by nothing: not by leaving a chat, not by
    /// ViewModelCache eviction (which is keyed by session), not by a memory
    /// warning. Every assistant message rendered since launch kept its
    /// renderer, and with it the attachments and layout it had built.
    ///
    /// Now bounded by an LRU cap, and drained explicitly on the three
    /// occasions the owner disappears: a message goes away, a session's VM is
    /// released, or the system asks for memory back.
    @MainActor private static var rendererCache: [UUID: MarkdownNSRenderer] = [:]

    /// LRU order for `rendererCache`, oldest first.
    @MainActor private static var rendererLRU: [UUID] = []

    /// Renderers kept resident. Sized for "a long conversation the user is
    /// actively scrolling" — well past a screenful so scrolling back never
    /// re-parses, but far below the unbounded growth this replaces.
    @MainActor private static let rendererCacheCap = 80

    /// [T-scroll-first-build-once] The renderer a coordinator for `messageId`
    /// adopts in `makeCoordinator`, created and cached here if there is none
    /// yet, so a height computed before the row is displayed renders through
    /// the same renderer (and its table cache) the display will use.
    @MainActor
    static func sharedRenderer(for messageId: UUID) -> MarkdownNSRenderer {
        if let existing = rendererCache[messageId] {
            touchRenderer(messageId)
            return existing
        }
        let renderer = Coordinator().renderer
        rendererCache[messageId] = renderer
        touchRenderer(messageId)
        return renderer
    }

    /// Record a renderer as most-recently-used and trim the tail.
    @MainActor
    private static func touchRenderer(_ id: UUID) {
        if let i = rendererLRU.firstIndex(of: id) { rendererLRU.remove(at: i) }
        rendererLRU.append(id)
        while rendererLRU.count > rendererCacheCap, let oldest = rendererLRU.first {
            rendererLRU.removeFirst()
            rendererCache.removeValue(forKey: oldest)
        }
    }

    /// Drop one message's renderer. Safe to call for an id that was never
    /// cached. Called from `AIChatViewModel.releaseRenderState`.
    ///
    /// Dropping is always safe: the renderer is a CACHE. The next render for
    /// this message simply builds a fresh one — which is the same thing that
    /// happens today for any message that was never rendered. What the cache
    /// buys is attachment identity ACROSS coordinator recreations within one
    /// live message; a message whose VM has been released is not live.
    @MainActor
    static func dropRenderer(for messageId: UUID) {
        guard rendererCache.removeValue(forKey: messageId) != nil else { return }
        if let i = rendererLRU.firstIndex(of: messageId) { rendererLRU.remove(at: i) }
    }

    /// Drop every cached renderer. Wired to the same memory-warning hook
    /// ViewModelCache / BrowserTabPool / ThumbnailCache already use.
    @MainActor
    static func dropAllRenderers() -> Int {
        let n = rendererCache.count
        rendererCache.removeAll()
        rendererLRU.removeAll()
        return n
    }

    func makeUIView(context: Context) -> SelectableMarkdownTextView {
        let textView = SelectableMarkdownTextView()
        textView.delegate = context.coordinator
        textView.setContentHuggingPriority(.required, for: .vertical)
        textView.setContentCompressionResistancePriority(.required, for: .vertical)
        // [T-legacy-markdown-width] Never let the unwrapped text width push
        // the column wider than the screen (iOS 14/15 layout path).
        textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        context.coordinator.cachedSizeKey = nil
        context.coordinator.cachedSizes.removeAll(keepingCapacity: true)
        context.coordinator.discardDeferredRender()
        context.coordinator.openURL = openURL
        textView.onTapBlank = onTapBlank
        textView.blankTapEligible = blankTapEligible
        textView.onShareMessages = onShareMessages
        textView.onReadAloud = onReadAloud
        textView.onSpeakText = onSpeakText
        // [T-in-chat-search] "Search in Chat" in the selection menu, offered
        // only where the chat page has a search bar to open.
        textView.onSearchInChat = searchHighlights?.openSearch
        // [T-blockquote-copy-accessory] Never place a copy control on a block
        // that is being rendered into a share image / PDF.
        textView.blockquoteAccessorySuppressed = snapshotRendering
        #if DEBUG
        // The new text view has no committed key. Log renderer id to count
        // makeUIView churn against the [RND] burst — same rnd across many
        // [MK-VIEW] => SwiftUI is re-creating the view for a reused coordinator.
        let rId = String(ObjectIdentifier(context.coordinator.renderer).hashValue & 0xFFFFFF, radix: 16)
        AppLogger(category: "MarkdownRenderer").info("[MK-VIEW] new textView rnd=\(rId)")
        // [T-scroll-cell-build-diag] Which coordinator / text view is built for
        // which block: two per block on scroll-in means the row is built twice.
        if ScrollMetricsRecorder.shared.isEnabled {
            ScrollMetricsRecorder.shared.record(kind: "mkv", key: Self.diagId(textView),
                note: "coord=\(Self.diagId(context.coordinator)) mid=\(messageId.map { String($0.uuidString.prefix(8)) } ?? "-") blk=\(blockId.map { String($0.uuidString.prefix(8)) } ?? "-") len=\(markdown.count)")
        }
        #endif
        return textView
    }

    #if DEBUG
    static func diagId(_ object: AnyObject) -> String {
        String(UInt(bitPattern: ObjectIdentifier(object).hashValue) & 0xFFFFFF, radix: 16)
    }

    static func dismantleUIView(_ uiView: SelectableMarkdownTextView, coordinator: Coordinator) {
        if ScrollMetricsRecorder.shared.isEnabled {
            ScrollMetricsRecorder.shared.record(kind: "dsm", a: uiView.window == nil ? 0 : 1, key: diagId(uiView),
                note: "coord=\(diagId(coordinator))")
        }
    }

    #endif

    func updateUIView(_ textView: SelectableMarkdownTextView, context: Context) {
        let updateStart = CFAbsoluteTimeGetCurrent()
        context.coordinator.openURL = openURL
        textView.onTapBlank = onTapBlank
        textView.blankTapEligible = blankTapEligible
        textView.onShareMessages = onShareMessages
        textView.onReadAloud = onReadAloud
        textView.onSpeakText = onSpeakText
        // [T-in-chat-search] "Search in Chat" in the selection menu, offered
        // only where the chat page has a search bar to open.
        textView.onSearchInChat = searchHighlights?.openSearch
        // [T-blockquote-copy-accessory] Kept in step here too: a row can be
        // re-used by the share picker without a fresh makeUIView.
        textView.blockquoteAccessorySuppressed = snapshotRendering
        // [T-in-chat-search] Bound before any early return below: the block's
        // highlight must follow the view even when its text is unchanged.
        textView.bindSearchHighlight(
            center: searchHighlights,
            key: messageId.flatMap { mid in blockId.map { ChatSearchUnitKey(messageId: mid, blockId: $0, field: .body) } },
            dimmed: searchDimmed)

        let key = renderKey(layoutWidth: textView.textContainer.size.width)
        let previous = textView.committedRenderKey
        let alreadyCommitted = previous == key
        let currentFontSize = key.fontSize
        let fontChanged = context.coordinator.lastFontSize != currentFontSize
        // Only the most recent input can be replayed. In particular A → B
        // (deferred) → A must not resurrect B on the next foreground event.
        context.coordinator.discardDeferredRender()

        // [RotationTableFix] Detect (markdown unchanged + width changed) — the
        // rotation path. SwiftUI calls updateUIView with the textView already
        // at the new textContainer width, but `markdown` is unchanged so the
        // guard below early-returns. Without this branch the TableAttachment
        // cachedLayout never invalidates and the rendered table sticks at the
        // old portrait column widths. We invalidate just the attachment caches
        // (not a full re-render) so the next layout pass asks for fresh
        // `attachmentBounds` at the new width and makeView rebuilds the
        // SelectableTableView with the new columns.
        let _curW = textView.textContainer.size.width
        let _prevW = context.coordinator.lastRenderedWidth
        let _widthChanged = _curW > 1 && _prevW > 1 && abs(_curW - _prevW) > 0.5
        let widthOnlyIdentityChange = previous?.hasSameContentAndStyle(exceptLayoutWidth: key) == true
            && previous?.displayMetrics.layoutWidthBucket != key.displayMetrics.layoutWidthBucket
        if _widthChanged && widthOnlyIdentityChange && !fontChanged {
            // [WordFade] Width change (rotation) re-lays-out everything; snap
            // any mid-fade words to full opacity so none stick translucent.
            context.coordinator.fadeAnimator.cancelAll()
            textView.invalidateTablesForWidthChange()
            context.coordinator.cachedSizes.removeAll(keepingCapacity: true)
            textView.updateAttachmentViews()
            textView.invalidateIntrinsicContentSize()
            textView.setNeedsLayout()
            textView.invalidateCellSizeIfNeeded()
            textView.committedRenderKey = key
            return
        }
        if _curW > 1 {
            context.coordinator.lastRenderedWidth = _curW
        }
        guard !alreadyCommitted || fontChanged else {
            let shouldRecover = textView.window != nil
                && textView.needsAttachmentRecovery
                && !textView.hasScheduledRecoveryForCurrentContent

            if shouldRecover {
                textView.hasScheduledRecoveryForCurrentContent = true
                DispatchQueue.main.async { [weak textView] in
                    guard let textView, textView.window != nil else { return }
                    textView.updateAttachmentViews()
                    textView.invalidateIntrinsicContentSize()
                    textView.setNeedsDisplay()
                    textView.setNeedsLayout()
                }
            }
            return
        }

        // [DIAG-RENDER-2] Three paths based on application state:
        //   .background                   → defer (always; final streaming
        //                                   frame would otherwise be blank
        //                                   until SwiftUI re-evaluates)
        //   .inactive ≥ 30s               → defer (long-running .inactive is
        //                                   indistinguishable from background
        //                                   for watchdog purposes — commit
        //                                   e6efac23 fixed crashes here)
        //   .inactive < 30s               → render normally (control center
        //                                   swipe, incoming call banner,
        //                                   app-switcher peek — short enough
        //                                   that the scene-transition
        //                                   watchdog window has settled)
        //   .active                       → render normally (falls through)
        //
        // Deferred frames are stashed on the coordinator and replayed by the
        // didBecomeActive observer once applicationState is genuinely
        // `.active` again, so the expensive setAttributedText + ensureLayout
        // pass never runs while the watchdog is timing.
        let appState = UIApplication.shared.applicationState
        let inactiveDuration: TimeInterval = appState == .inactive
            ? (context.coordinator.inactiveEnteredAt.map { Date().timeIntervalSince($0) } ?? 0)
            : 0
        let shouldDefer: Bool = {
            switch appState {
            case .background: return true
            case .inactive: return inactiveDuration >= 30.0
            default: return false
            }
        }()
        if shouldDefer {
            context.coordinator.deferRender(markdown) { [weak textView] in
                guard let textView else { return }
                self.updateUIView(textView, context: context)
            }
            return
        }
        let oldMarkdown = previous?.source ?? ""

        if fontChanged {
            context.coordinator.renderer.updateFontSize(currentFontSize)
            context.coordinator.lastFontSize = currentFontSize
            // Math images are rendered at a specific font size — clear stale caches.
            context.coordinator.renderer.mathAttachmentCache.removeAll()
            textView.clearAllAttachmentViews()
        }

        // [T-ios-reuse-cachewipe] Identity of what we are about to render.
        // Prefer `blockId` — under V3 cell-per-block a single message spans
        // many text views, so `messageId` alone would report "same content"
        // for two different blocks of one message.
        let contentId = blockId ?? messageId
        let isDifferentContent = previous != nil
            && (previous?.blockId != blockId || previous?.messageId != messageId)

        // [T-ios-reuse-cachewipe] `isNewMessage` is a misnomer: it only asks
        // whether the new text is a prefix-extension of the old. That is a
        // sound "content was rewritten" test DURING STREAMING, but it is also
        // trivially true whenever a cell is recycled onto an unrelated message
        // — and recycling is exactly what a large jump (the "previous turn"
        // button) produces en masse.
        //
        // Field evidence (2026-08-13, three separate reports): 9 rapid
        // prevUserTurn taps traversed ~58,000pt; each one recycled cells and
        // tripped this branch, so `oldLen/newLen` jumped between the lengths
        // of entirely different messages (3998→1702, 3866→4014). Every hit
        // dropped the math cache and tore down every attachment view, so all
        // the LaTeX in the newly-shown message had to re-render
        // asynchronously; each completion called back into
        // `updateAttachmentViews + invalidateCellSize`, producing 57
        // FIRST-MEASURE CORRECTIONs oscillating 7733↔8066 without converging.
        // Screenshots caught the midpoint: text laid out for not-yet-rendered
        // formulas while tool-card / table / code-block attachment views still
        // sat at their pre-teardown coordinates — the "collapse".
        //
        // So only take the destructive path for a genuine same-content
        // rewrite. A recycled view gets the rebuild path below instead, which
        // reuses the prebuilt attributed string and lays out synchronously.
        let isContentRewrite = !isDifferentContent && !oldMarkdown.isEmpty
            && !markdown.utf8.starts(with: oldMarkdown.utf8)
        if isDifferentContent {
            // Recycled onto different content. The caches are keyed per
            // message/block and the incoming content brings its own, so the
            // previous occupant's attachment VIEWS must go — but we must not
            // strand the text in a laid-out-without-attachments state the way
            // the wipe branch did. `clearAllAttachmentViews` is paired with a
            // synchronous re-layout below (the `cachedAttributedString` fast
            // path), so the very first frame this view presents already has
            // its attachments positioned.
            //
            // Deliberately NOT cleared: the renderer's per-content caches
            // (image/video/audio/code/math). They are keyed by content hash,
            // so the incoming block simply misses them and renders its own;
            // wiping them would throw away entries the PREVIOUS occupant will
            // want the moment it scrolls back into view — that repeated
            // discard-and-re-render is what drove the burst.
            context.coordinator.fadeAnimator.cancelAll()
            textView.clearAllAttachmentViews()
        }
        if isContentRewrite {
            // [WordFade] The storage is about to be rebuilt from scratch; any
            // in-flight fade ranges are stale. Drop them before the rewrite.
            context.coordinator.fadeAnimator.cancelAll()
            // [AttachHotPath] If this fires DURING streaming (i.e. between
            // tokens of the same message), it means markdown.hasPrefix(oldMarkdown)
            // returned false despite being the same message — every
            // ImageAttachment is destroyed and recreated on the next render,
            // ObjectIdentifier changes, and updateAttachmentViews rebuilds
            // every UIImageView. This is the smoking gun if it appears in
            // the streaming log stream.
            let imgN = context.coordinator.renderer.imageAttachmentCache.count
            let vidN = context.coordinator.renderer.videoAttachmentCache.count
            let audN = context.coordinator.renderer.audioAttachmentCache.count
            let codeN = context.coordinator.renderer.codeBlockAttachmentCache.count
            let tailOld = String(oldMarkdown.suffix(40)).replacingOccurrences(of: "\n", with: "⏎")
            let headNew = String(markdown.prefix(40)).replacingOccurrences(of: "\n", with: "⏎")
            // [T-ios-reuse-cachewipe] `sameId=true` is the invariant this
            // branch now guarantees: a wipe may only happen for content that
            // kept its identity. A cross-message oldLen/newLen jump here
            // means the identity check regressed.
            let idStr = contentId?.uuidString.prefix(8) ?? "nil"
            AppLogger(category: "AttachHotPath").info("[CACHE-WIPE] contentRewrite id=\(idStr) sameId=true — clearing img=\(imgN) vid=\(vidN) aud=\(audN) code=\(codeN) oldLen=\(oldMarkdown.count) newLen=\(markdown.count) oldTail=\"\(tailOld)\" newHead=\"\(headNew)\"")
            let renderer = context.coordinator.renderer
            renderer.imageAttachmentCache.removeAll()
            renderer.videoAttachmentCache.removeAll()
            renderer.audioAttachmentCache.removeAll()
            renderer.codeBlockAttachmentCache.removeAll()
            renderer.codeBlockContentHashes.removeAll()
            // HangFix(2026-05-14) — DO NOT wipe tableAttachmentCache /
            // tableAttachmentLRU. They are keyed by contentHash with a
            // 64-entry LRU bound; identical tables across messages
            // legitimately share the same TableAttachment instance (and
            // its precomputed `cachedLayout`), which is the only thing
            // that prevents a 6-table cell from costing seconds inside
            // `attachmentBounds` on every typesetter pass.
            renderer.mathAttachmentCache.removeAll()
            textView.clearAllAttachmentViews()
        }

        // REPRO-FIX(2026-05-16): split off in-flight table tail before
        // markdown parsing. The plain suffix is appended below after
        // markdown rendering completes; it bypasses cmark entirely so no
        // inline syntax (`*`, `**`, `` ` ``, `_`) inside the partial
        // table cells is parsed during streaming.
        //
        // Don't split once the message has finished streaming — the
        // presence of either a prebuilt `cachedAttributedString` or a
        // prebuilt `cachedContent` is the finalised-message signal sent
        // by `AIChatViewModel.cacheAttributedString(for:)`. After that
        // point cmark must see the full markdown so a trailing
        // un-terminated `|...|` final row (no trailing `\n`) is still
        // rendered as a real table row.
        let _isFinalised = cachedAttributedString != nil || cachedContent != nil
        let _splitForUpdate = _isFinalised ? (prefix: markdown, plainSuffix: "") : splitStreamingTableTail(markdown)
        let _hasPlainSuffix = !_splitForUpdate.plainSuffix.isEmpty
        let renderer = context.coordinator.renderer
        if renderer.theme.baseFontSize != currentFontSize {
            renderer.updateFontSize(currentFontSize)
            renderer.mathAttachmentCache.removeAll()
        }
        let attributed: NSAttributedString
        // [TablePathFix] When the prebuilt attributed string contains a
        // TableAttachment we must NOT use it — the cached path comes from
        // `AIChatViewModel.cacheAttributedString(for:)` which uses a fresh
        // `MarkdownNSRenderer` each call and therefore creates a *new*
        // TableAttachment object every flush. During streaming this
        // detaches the live attachments from the coordinator's
        // `tableAttachmentCache` (which is what `update()` mutates with
        // proper `contentGeneration` bumps and `cachedLayout = nil` resets).
        // The visible symptom is the "table rendered as a single column"
        // / "stale layout cached for old probe width" case logged via
        // [TableDiag]. Falling through to `coord.renderer.render` preserves
        // TableAttachment object identity across renders, so `update()`
        // works as intended and the layout manager sees the correct bounds.
        let prebuiltHasTable: Bool = {
            guard let prebuilt = cachedAttributedString, prebuilt.length > 0 else { return false }
            var found = false
            prebuilt.enumerateAttribute(.attachment, in: NSRange(location: 0, length: prebuilt.length), options: []) { value, _, stop in
                if value is TableAttachment {
                    found = true
                    stop.pointee = true
                }
            }
            return found
        }()
        // REPRO-FIX(2026-05-16): when we split off an in-flight plain
        // suffix above, the prebuilt cache covers the wrong content —
        // bypass it and re-render so the appended suffix lives in the
        // current view's storage (the prebuilt was for the full markdown).
        if let prebuilt = cachedAttributedString, !fontChanged, !prebuiltHasTable, !_hasPlainSuffix {
            attributed = prebuilt
        } else {
            // Delay preparation and parsing until both caches have missed.
            let content = cachedContent ?? MarkdownContent(prepareMarkdownForRender(_splitForUpdate.prefix))
            renderer.messageId = messageId
            renderer.blockId = blockId
            let renderedBody = autoreleasepool {
                renderer.render(blocks: content.blocks)
            }
            if _hasPlainSuffix {
                let mut = NSMutableAttributedString(attributedString: renderedBody)
                let suffixAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: FontSettings.shared.scaledMessage(16.5)),
                    .foregroundColor: UIColor.label,
                ]
                mut.append(NSAttributedString(string: _splitForUpdate.plainSuffix, attributes: suffixAttrs))
                attributed = mut
            } else {
                attributed = renderedBody
            }
        }
        // [AttachHotPath] Append-only fast path: when the new attributed string
        // is a strict extension of what's already in textStorage, only replace
        // the tail. The prefix's glyphs / line fragments / attachment bounds
        // stay laid out — TextKit doesn't re-call attachmentBounds for the
        // image attachments in the prefix, which was the per-token hot path
        // (see `[IMG][BOUNDS]` log series climbing into the hundreds during
        // streaming).
        // [WordFade] Compute the freshly-revealed character range BEFORE we
        // mutate storage, using a pure STRING-prefix diff — exactly how
        // Microsoft's SwiftStreamingMarkdown keys its per-word fade
        // (`newContentLength = attr.length - oldLength`). This is deliberately
        // decoupled from the append fast path below: the fade must fire whether
        // or not the attributed-string fast path is taken, and the renderer's
        // attribute churn (CJK NSFont fallback, NSOriginalFont, fresh paragraph
        // styles) must NOT gate it. We only require the OLD text to be a literal
        // prefix of the NEW text — true for every streamed token. [T-ios-word-fade-animation]
        let allowAppend = !isDifferentContent && !isContentRewrite && !fontChanged
        let fadeRevealRange = allowAppend
            ? MarkdownStreamDiff.appendedRange(from: textView.textStorage, to: attributed) : nil
        var fastPathTaken = false
        let priorLength = textView.textStorage.length
        if let tailRange = fadeRevealRange,
           MarkdownStreamDiff.matchingAttributes(old: textView.textStorage, new: attributed,
                                                  font: .font, attachment: .attachment) {
            textView.appendRenderedTail(attributed.attributedSubstring(from: tailRange))
            fastPathTaken = true
        } else {
            if previous != nil { context.coordinator.fadeAnimator.cancelAll() }
            textView.attributedText = attributed
        }
        textView.rawMarkdown = markdown
        textView.committedRenderKey = key

        // [WordFade] Now that storage holds the final text (via either path),
        // fade the revealed range in word-by-word. Decoupled from fastPathTaken
        // so a full-replace token still animates. A scene-deferred / background
        // frame never reaches here; isNewMessage / rotation already cancelAll'd.
        if let revealRange = fadeRevealRange,
           let liveStorage = textView.textStorage as? NSTextStorage {
            context.coordinator.fadeTextView = textView
            context.coordinator.fadeAnimator.scheduleAnimation(for: revealRange, in: liveStorage)
        }
        textView.resetAttachmentRecoveryState()
        // Count commits without retaining the model response for diagnostics.
        StreamingHangLogger.shared.recordAssignedText(attrLen: attributed.length)

        // Share the storage index across image freshness checks, table
        // invalidation, cell sizing, recovery, overlay creation and positioning.
        var attachmentChanged = false
        for (value, range) in textView.attachmentEntries {
            if NSMaxRange(range) > priorLength { attachmentChanged = true }
            if let table = value as? TableAttachment, table.needsLayoutInvalidation {
                textView.layoutManager.invalidateLayout(forCharacterRange: range, actualCharacterRange: nil)
                table.needsLayoutInvalidation = false
                attachmentChanged = true
            } else if let image = value as? ImageAttachment {
                if let messageId { image.messageId = messageId }
                if let loaded = image.loadedFingerprint, loaded != minisMediaCacheKey(for: image.source) {
                    image.invalidateLoadedImage()
                    attachmentChanged = true
                }
            } else if let video = value as? VideoAttachment {
                // [R19.5] Same freshness check as images: a same-path video
                // overwrite (fingerprint / write generation moved) drops the
                // stale poster and forces the tile view to rebuild.
                if let loaded = video.loadedFingerprint, loaded != minisMediaCacheKey(for: video.source) {
                    video.invalidateThumbnail()
                    attachmentChanged = true
                }
            }
        }

        let layoutStart = CFAbsoluteTimeGetCurrent()
        var ensureLayoutMs: Double = 0
        if fastPathTaken {
            // Prefix is already laid out. Don't ensureLayout the whole range —
            // TextKit will lay out the appended tail on demand. setNeedsLayout
            // is enough so the text view re-draws and re-measures intrinsic size.
            textView.setNeedsLayout()
        } else if (cachedContent != nil || cachedAttributedString != nil) && textView.textContainer.size.width > 1 {
            // Bounded slow-path layout: only ensure the visible glyph range
            // plus a small overscan. Replacing the full-range ensureLayout
            // here was the second prong of the NSTypesetter watchdog fix —
            // even when the fast path is missed (e.g. a new attachment
            // appeared in the prefix), we no longer pay O(N) layout cost
            // synchronously on the main thread for the entire message.
            let tEnsure = CFAbsoluteTimeGetCurrent()
            let containerSize = textView.textContainer.size
            let visibleRect: CGRect
            if textView.bounds.width > 1, textView.bounds.height > 1 {
                visibleRect = CGRect(x: 0, y: 0, width: containerSize.width, height: textView.bounds.height + 800)
            } else {
                visibleRect = CGRect(x: 0, y: 0, width: containerSize.width, height: 1200)
            }
            let visibleGlyphRange = textView.layoutManager.glyphRange(forBoundingRect: visibleRect,
                                                                     in: textView.textContainer)
            if visibleGlyphRange.length > 0 {
                textView.layoutManager.ensureLayout(forGlyphRange: visibleGlyphRange)
            } else {
                textView.setNeedsLayout()
            }
            ensureLayoutMs = (CFAbsoluteTimeGetCurrent() - tEnsure) * 1000
        } else {
            textView.setNeedsLayout()
        }
        textView.invalidateIntrinsicContentSize()
        textView.setNeedsDisplay()
        textView.invalidateCellSizeIfNeeded()
        let layoutElapsed = (CFAbsoluteTimeGetCurrent() - layoutStart) * 1000
        // [WATCHDOG-DIAG] Log when updateUIView's ensureLayout runs long — this
        // is the other hot site that can burn main-thread wall-clock time.
        if ensureLayoutMs >= 50 || attributed.length >= 10_000 {
        }

        let attachStart = CFAbsoluteTimeGetCurrent()
        // When fast path was taken AND no new attachment was introduced in the
        // appended tail, existing attachment views' character indices are
        // unchanged, their boundingRects are stable, and we can skip the full
        // updateAttachmentViews enumeration. If a new attachment did appear
        // (rare during text streaming after an image), fall through to refresh.
        let skipAttachUpdate = fastPathTaken && !attachmentChanged && !textView.needsAttachmentRecovery
        if skipAttachUpdate {
            // No-op. Existing attachment views remain correctly placed.
        } else if textView.textContainer.size.width > 1 {
            textView.updateAttachmentViews()
        } else {
            DispatchQueue.main.async { [weak textView] in
                guard let textView, textView.window != nil else { return }
                textView.updateAttachmentViews()
                textView.invalidateIntrinsicContentSize()
                textView.setNeedsDisplay()
                textView.setNeedsLayout()
                textView.invalidateCellSizeIfNeeded()
            }
        }
        _ = (CFAbsoluteTimeGetCurrent() - attachStart) * 1000
        let updateElapsed = (CFAbsoluteTimeGetCurrent() - updateStart) * 1000
        #if DEBUG
        // [T-scroll-jitter-fold-diag] Slow markdown updates (attributed text
        // swap, TextKit layout) — a candidate for scroll-time stalls.
        if updateElapsed >= 2, ScrollMetricsRecorder.shared.isEnabled {
            ScrollMetricsRecorder.shared.record(kind: "mdv", a: updateElapsed,
                b: Double(textView.bounds.height), src: "update",
                note: "chars=\(textView.textStorage.length)")
        }
        #endif

        // [WatchdogProbe] watchdog crash repro lead — the iOS 26 hang stack
        // shows _performTextKit1LayoutCalculation re-running per cell on
        // collection-view bounds change. Emit when a single updateUIView
        // takes >300ms; chain of these in one main-runloop iteration is the
        // direct cause of a 0x8BADF00D termination.
        #if DEBUG
        let msgIdShort = messageId?.uuidString.prefix(8) ?? "—"
        if updateElapsed >= 300 {
            Self.watchdogProbe.warning("[WatchdogProbe][upd] slow updateUIView elapsed=\(String(format: "%.1f", updateElapsed))ms attrLen=\(textView.attributedText?.length ?? 0) markdownLen=\(markdown.count) msgId=\(msgIdShort)")
        }
        Self.recordUpdateUIView(elapsedMs: updateElapsed, attrLen: textView.attributedText?.length ?? 0, msgId: messageId)
        #endif

        // Keep textContainer height unconstrained so subsequent boundingRect
        // queries return correct positions for attachments near the end.
        // Only assign when it's actually clamped — see layoutSubviews.
        if textView.textContainer.size.height < CGFloat.greatestFiniteMagnitude {
            textView.textContainer.size.height = CGFloat.greatestFiniteMagnitude
        }
        #if DEBUG
        // [T-attachment-zero-origin] Snapshot at end of updateUIView (live uiView).
        MarkdownSnapshotCollector.captureIfEnabled(
            textView: textView,
            phase: "afterUpdateUIView",
            messageId: context.coordinator.renderer.messageId?.uuidString,
            isMeasureView: false
        )
        #endif
    }
}
