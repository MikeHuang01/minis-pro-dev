//
//  Compat14UI.swift
//  iOS 14 back-compat layer — part 2: SwiftUI view modifiers.
//
//  Every symbol here is a `compat14...` twin of an iOS 15+ modifier so the
//  migration is a rename plus, in a few cases, a documented visual downgrade.
//

import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - .buttonStyle(.bordered) / .borderedProminent — iOS 15
//
// Call sites are rewritten to `.buttonStyle(Compat14BorderedButtonStyle())` and
// `.buttonStyle(Compat14BorderedProminentButtonStyle())` (explicit types, so
// there is no static-member ambiguity with the SDK's iOS 15 spellings).

struct Compat14BorderedButtonStyle: PrimitiveButtonStyle {
    var tint: Color? = nil

    // [R19.2 C2] The deployment floor is iOS 16.0 (AgentWidget 16.2), so the
    // old `#available(iOS 15.0, *)` else-branch and its hand-drawn
    // Compat14BorderedButtonBody could only run on iOS 14/15. Removed as a
    // proven iOS-14/15-only fallback; the native iOS 15+ style is unchanged.
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.trigger() } label: { configuration.label }
            .buttonStyle(.bordered)
            .tint(tint)
    }
}

struct Compat14BorderedProminentButtonStyle: PrimitiveButtonStyle {
    var tint: Color? = nil

    // [R19.2 C2] Same proof as above: this branch is always taken on the
    // shipping iOS 16+ targets.
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.trigger() } label: { configuration.label }
            .buttonStyle(.borderedProminent)
            .tint(tint)
    }
}

// MARK: - .background(_:in:) — iOS 15
//
// Native `.background(_:in:)` on iOS 15+. Below it only the background is
// clipped, never the content — which is what the iOS 15 modifier guarantees.

extension View {
    /// `Color` overload — every call site passes a leading-dot colour
    /// (`.orange`, `.white.opacity(0.15)`, ...), which needs a concrete base type
    /// to resolve, so the parameter cannot be a bare `View` generic.
    @ViewBuilder
    func compatBackground<S: Shape>(_ bar: Color, in shape: S) -> some View {
        // [T-ios26-settings-hang] `background(_:in:)` (iOS 15+) routes through
        // the shape-background renderer, which on iOS 26/27 re-resolves a glass
        // material for every row icon on every layout pass. The settings sheet
        // has ~20 of them and the watchdog killed the app after 10 s of
        // main-thread work in exactly that path. `background(_:)` + `clipShape`
        // paints the same pixels without the material pass.
        self.background(bar).clipShape(shape)
    }

    /// Material overload (`CompatMaterial` is blur-backed on iOS 14).
    func compatBackground<S: Shape>(_ bar: CompatMaterial, in shape: S) -> some View {
        self.background(bar.clipShape(shape))
    }
}

// MARK: - .safeAreaInset(edge:...) — iOS 15
//
// Layout-accurate for the vertical case (the only one used in this app): the
// inset view is stacked before/after the content in a VStack, which is what
// safeAreaInset does for non-scrolling content. It is NOT identical for
// ScrollViews (iOS 14 has no scroll-view safe-area insets); those call sites
// already add manual bottom padding, so the result matches.

/// `VerticalEdge` itself is iOS 15. The only edges used by the app are
/// top/bottom, so the compat layer carries its own two-case enum.
enum Compat14VerticalEdge {
    case top, bottom

    @available(iOS 15.0, *)
    var native: VerticalEdge {
        switch self {
        case .top: return .top
        case .bottom: return .bottom
        }
    }
}

struct Compat14SafeAreaInset<Main: View, Inset: View>: View {
    let edge: Compat14VerticalEdge
    let spacing: CGFloat
    let main: Main
    let inset: Inset

    var body: some View {
        VStack(spacing: spacing) {
            if edge == .top { inset }
            main
            if edge == .bottom { inset }
        }
    }
}

// MARK: - Visibility (maps to SwiftUI.Visibility on iOS 15+)

enum Compat14Visibility: Equatable {
    case automatic, visible, hidden
}

extension View {
    @ViewBuilder
    func compatSafeAreaInset<S: View>(edge: Compat14VerticalEdge = .bottom,
                                      spacing: CGFloat = 0,
                                      @ViewBuilder content: () -> S) -> some View {
        if #available(iOS 15.0, *) {
            self.safeAreaInset(edge: edge.native, spacing: spacing, content: content)
        } else {
            Compat14SafeAreaInset(edge: edge, spacing: spacing, main: self, inset: content())
        }
    }
}

// MARK: - .refreshable — iOS 15
//
// Implemented the only way iOS 14 allows: attach a UIRefreshControl to the
// enclosing UIScrollView (SwiftUI List is a UICollectionView, which is one).
// The probe walks up from itself to find that scroll view, so the modifier can
// sit anywhere inside the scrollable content.

extension View {
    @ViewBuilder
    func compatRefreshable(action: @escaping () async -> Void) -> some View {
        if #available(iOS 15.0, *) {
            self.refreshable { await action() }
        } else {
            self.background(
                Compat14RefreshHost(action: action)
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
            )
        }
    }
}

final class Compat14RefreshAnchorView: UIView {
    var onAttached: (() -> Void)?
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { onAttached?() }
    }
}

struct Compat14RefreshHost: UIViewRepresentable {
    let action: () async -> Void

    func makeCoordinator() -> Coordinator { Coordinator(action: action) }

    func makeUIView(context: Context) -> UIView {
        let v = Compat14RefreshAnchorView()
        v.isUserInteractionEnabled = false
        v.onAttached = { [weak v] in
            guard let v = v else { return }
            context.coordinator.install(from: v)
        }
        return v
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.install(from: uiView)
    }

    final class Coordinator: NSObject {
        let action: () async -> Void
        private weak var refreshControl: UIRefreshControl?

        init(action: @escaping () async -> Void) { self.action = action }

        func install(from anchor: UIView) {
            guard refreshControl == nil, let scroll = Self.scrollView(containing: anchor) else { return }
            let control = UIRefreshControl()
            control.addTarget(self, action: #selector(triggered), for: .valueChanged)
            scroll.refreshControl = control
            refreshControl = control
        }

        @objc private func triggered() {
            let action = self.action
            Task { @MainActor in
                await action()
                self.refreshControl?.endRefreshing()
            }
        }

        static func scrollView(containing view: UIView) -> UIScrollView? {
            var node: UIView? = view
            var depth = 0
            while let cur = node, depth < 12 {
                if let sv = cur as? UIScrollView { return sv }
                node = cur.superview
                depth += 1
            }
            return nil
        }
    }
}

// MARK: - .task {} / .task(id:) — iOS 15
//
// Behaviour-preserving: runs on appear, cancels on disappear, and for the `id:`
// variant cancels + restarts when the id changes (using iOS 14's
// `onChange(of:perform:)`). A cancelled Task is never resumed again, which
// matches SwiftUI.task semantics.

@MainActor
final class Compat14TaskHolder: ObservableObject {
    var task: Task<Void, Never>?
    func cancel() {
        task?.cancel()
        task = nil
    }
}

struct Compat14TaskModifier: ViewModifier {
    let priority: TaskPriority
    let action: @Sendable () async -> Void

    @StateObject private var holder = Compat14TaskHolder()

    /// Explicit init: the memberwise one is private because `holder` is, and the
    /// `compatTask` helper that calls this lives in this same file only by
    /// coincidence of layout — keep it callable.
    init(priority: TaskPriority, action: @escaping @Sendable () async -> Void) {
        self.priority = priority
        self.action = action
    }

    func body(content: Content) -> some View {
        content
            .onAppear { start() }
            .onDisappear { holder.cancel() }
    }

    private func start() {
        holder.cancel()
        let action = self.action
        holder.task = Task(priority: priority) { await action() }
    }
}

struct Compat14TaskIDModifier<ID: Equatable>: ViewModifier {
    let id: ID
    let priority: TaskPriority
    let action: @Sendable () async -> Void

    @StateObject private var holder = Compat14TaskHolder()

    init(id: ID, priority: TaskPriority, action: @escaping @Sendable () async -> Void) {
        self.id = id
        self.priority = priority
        self.action = action
    }

    func body(content: Content) -> some View {
        content
            .onAppear { start() }
            .onDisappear { holder.cancel() }
            .onChange(of: id) { _ in start() }
    }

    private func start() {
        holder.cancel()
        let action = self.action
        holder.task = Task(priority: priority) { await action() }
    }
}

extension View {
    @ViewBuilder
    func compatTask(priority: TaskPriority = .userInitiated,
                    _ action: @escaping @Sendable () async -> Void) -> some View {
        if #available(iOS 15.0, *) {
            self.task(priority: priority) { await action() }
        } else {
            modifier(Compat14TaskModifier(priority: priority, action: action))
        }
    }

    @ViewBuilder
    func compatTask<ID: Equatable>(id: ID,
                                   priority: TaskPriority = .userInitiated,
                                   _ action: @escaping @Sendable () async -> Void) -> some View {
        if #available(iOS 15.0, *) {
            self.task(id: id, priority: priority) { await action() }
        } else {
            modifier(Compat14TaskIDModifier(id: id, priority: priority, action: action))
        }
    }
}

// MARK: - TimelineView — iOS 15
//
// `.animation` is approximated with a 30 Hz timer (enough for the spinning-arc
// use it has here); `.periodic(from:by:)` uses the requested interval. The
// context type exposes only `.date`, which is all the app reads.

struct Compat14TimelineContext {
    let date: Date
}

struct Compat14TimelineSchedule {
    enum Kind {
        case animation
        case periodic(interval: TimeInterval)
    }
    let kind: Kind

    static var animation: Compat14TimelineSchedule { .init(kind: .animation) }
    static func periodic(from date: Date, by interval: TimeInterval) -> Compat14TimelineSchedule {
        .init(kind: .periodic(interval: max(0.01, interval)))
    }

    var interval: TimeInterval {
        switch kind {
        case .animation: return 1.0 / 30.0
        case .periodic(let i): return i
        }
    }
}

@MainActor
final class Compat14Ticker: ObservableObject {
    private var timer: Timer?
    func start(interval: TimeInterval, tick: @escaping () -> Void) {
        stop()
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { _ in tick() }
        if let t = timer { RunLoop.main.add(t, forMode: .common) }
    }
    func stop() {
        timer?.invalidate()
        timer = nil
    }
    deinit { timer?.invalidate() }
}

struct Compat14TimelineView<Content: View>: View {
    let schedule: Compat14TimelineSchedule
    let content: (Compat14TimelineContext) -> Content

    @State private var date = Date()
    @StateObject private var ticker = Compat14Ticker()

    init(_ schedule: Compat14TimelineSchedule,
         @ViewBuilder content: @escaping (Compat14TimelineContext) -> Content) {
        self.schedule = schedule
        self.content = content
    }

    var body: some View {
        content(Compat14TimelineContext(date: date))
            .onAppear {
                ticker.start(interval: schedule.interval) { date = Date() }
            }
            .onDisappear { ticker.stop() }
    }
}

// MARK: - AsyncImage — iOS 15
//
// Same `phase` shape as the SDK (.empty / .success(Image) / .failure), backed by
// URLSession. No caching here: the app's own MinisMediaTile path has its own
// cache, and this shim only serves the "any other http(s) image" fallback.

enum Compat14AsyncImagePhase {
    case empty
    case success(Image)
    case failure(Error)
}

struct Compat14AsyncImage<Content: View>: View {
    let url: URL?
    let content: (Compat14AsyncImagePhase) -> Content

    @State private var phase: Compat14AsyncImagePhase = .empty

    init(url: URL?, @ViewBuilder content: @escaping (Compat14AsyncImagePhase) -> Content) {
        self.url = url
        self.content = content
    }

    var body: some View {
        content(phase)
            .onAppear { load() }
            .onChange(of: url) { _ in load() }
    }

    private func load() {
        guard let url = url else {
            phase = .failure(URLError(.badURL))
            return
        }
        phase = .empty
        URLSession.shared.dataTask(with: url) { data, _, error in
            DispatchQueue.main.async {
                if let error = error {
                    phase = .failure(error)
                    return
                }
                guard let data = data, let image = UIImage(data: data) else {
                    phase = .failure(URLError(.cannotDecodeContentData))
                    return
                }
                phase = .success(Image(uiImage: image))
            }
        }.resume()
    }
}

// MARK: - .listRowSeparator — iOS 15
//
// No per-row separator control on iOS 14; the List-level appearance is set by
// the call sites' own `.listStyle`. Accepted and ignored.

enum Compat14VerticalEdgeSet { case all, top, bottom }

extension Compat14VerticalEdgeSet {
    @available(iOS 15.0, *)
    var native: VerticalEdge.Set {
        switch self {
        case .all: return .all
        case .top: return .top
        case .bottom: return .bottom
        }
    }
}

extension View {
    @ViewBuilder
    func compatListRowSeparator(_ visibility: Compat14Visibility,
                                edges: Compat14VerticalEdgeSet = .all) -> some View {
        if #available(iOS 15.0, *) {
            self.listRowSeparator(visibility.nativeVisibility, edges: edges.native)
        } else {
            self
        }
    }

    @ViewBuilder
    func compatListRowSeparatorTint(_ color: Color?,
                                    edges: Compat14VerticalEdgeSet = .all) -> some View {
        if #available(iOS 15.0, *) {
            self.listRowSeparatorTint(color, edges: edges.native)
        } else {
            self
        }
    }
}

// MARK: - .textSelection(.enabled) — iOS 15 (source-compatible spelling)
//
// `TextSelectability` is iOS 15, so the argument is accepted as a local enum:
// `.compatTextSelection(.enabled)` reads exactly like the SDK call.

enum Compat14TextSelectability { case enabled, disabled }

extension View {
    @ViewBuilder
    func compatTextSelection(_ selectability: Compat14TextSelectability) -> some View {
        if #available(iOS 15.0, *) {
            switch selectability {
            case .enabled: self.textSelection(.enabled)
            case .disabled: self.textSelection(.disabled)
            }
        } else {
            self
        }
    }
}

// MARK: - .scrollContentBackground — iOS 16
//
// iOS 14 lists always paint their own background, and the call sites use the
// modifier to suppress it. There is no per-list control before 16, so this is
// accepted and ignored; the rows still draw on the system list background.

enum Compat14ScrollContentBackground { case automatic, hidden, visible }

extension View {
    @ViewBuilder
    func compat14ScrollContentBackground(_ visibility: Compat14ScrollContentBackground) -> some View {
        if #available(iOS 16.0, *) {
            switch visibility {
            case .automatic: self.scrollContentBackground(.automatic)
            case .hidden: self.scrollContentBackground(.hidden)
            case .visible: self.scrollContentBackground(.visible)
            }
        } else {
            self
        }
    }
}

// MARK: - Keyboard / presentation modifiers introduced in iOS 15
//
// `.onSubmit`, `.submitLabel`, `.textInputAutocapitalization`,
// `.interactiveDismissDisabled`, `.contentTransition` and `.dynamicTypeSize`
// are all iOS 15+. None of them can be forwarded on 14 — the return-key action
// and the keyboard's capitalisation behaviour are UIKit properties that SwiftUI
// only exposed through these modifiers — so the shims are documented no-ops.
// The parameter types keep the SDK's case spellings so call sites only change
// the modifier name and keep writing `.done` / `.never`.

enum Compat14SubmitLabel {
    case done, go, send, join, route, search, next
    case `return`, `continue`

    @available(iOS 15.0, *)
    var native: SubmitLabel {
        switch self {
        case .done: return .done
        case .go: return .go
        case .send: return .send
        case .join: return .join
        case .route: return .route
        case .search: return .search
        case .next: return .next
        case .return: return .return
        case .continue: return .continue
        }
    }
}

enum Compat14TextInputAutocapitalization {
    case never, words, sentences, characters

    @available(iOS 15.0, *)
    var native: TextInputAutocapitalization {
        switch self {
        case .never: return .never
        case .words: return .words
        case .sentences: return .sentences
        case .characters: return .characters
        }
    }
}

enum Compat14DynamicTypeSize: Comparable {
    case xSmall, small, medium, large, xLarge, xxLarge, xxxLarge
    case accessibility1, accessibility2, accessibility3, accessibility4, accessibility5

    @available(iOS 15.0, *)
    var native: DynamicTypeSize {
        switch self {
        case .xSmall: return .xSmall
        case .small: return .small
        case .medium: return .medium
        case .large: return .large
        case .xLarge: return .xLarge
        case .xxLarge: return .xxLarge
        case .xxxLarge: return .xxxLarge
        case .accessibility1: return .accessibility1
        case .accessibility2: return .accessibility2
        case .accessibility3: return .accessibility3
        case .accessibility4: return .accessibility4
        case .accessibility5: return .accessibility5
        }
    }

    private var rank: Int {
        switch self {
        case .xSmall: return 0
        case .small: return 1
        case .medium: return 2
        case .large: return 3
        case .xLarge: return 4
        case .xxLarge: return 5
        case .xxxLarge: return 6
        case .accessibility1: return 7
        case .accessibility2: return 8
        case .accessibility3: return 9
        case .accessibility4: return 10
        case .accessibility5: return 11
        }
    }

    static func < (lhs: Compat14DynamicTypeSize, rhs: Compat14DynamicTypeSize) -> Bool {
        lhs.rank < rhs.rank
    }

    /// Closest `ContentSizeCategory`; used to keep `.dynamicTypeSize(...)` a
    /// real clamp instead of a no-op where the call site clamps DOWN (a huge
    /// accessibility size on a dense control is the case worth preserving).
    var sizeCategory: ContentSizeCategory {
        switch self {
        case .xSmall: return .extraSmall
        case .small: return .small
        case .medium: return .medium
        case .large: return .large
        case .xLarge: return .extraLarge
        case .xxLarge: return .extraExtraLarge
        case .xxxLarge: return .extraExtraExtraLarge
        case .accessibility1: return .accessibilityMedium
        case .accessibility2: return .accessibilityLarge
        case .accessibility3: return .accessibilityExtraLarge
        case .accessibility4: return .accessibilityExtraExtraLarge
        case .accessibility5: return .accessibilityExtraExtraExtraLarge
        }
    }
}

enum Compat14ContentTransition {
    case identity, opacity, interpolate
    case numeric(countsDown: Bool)

    static func numericText(countsDown: Bool = false) -> Compat14ContentTransition {
        .numeric(countsDown: countsDown)
    }

    static func numericText(value: Double) -> Compat14ContentTransition {
        .numeric(countsDown: false)
    }

    @available(iOS 16.0, *)
    var native: ContentTransition {
        switch self {
        case .identity: return .identity
        case .opacity: return .opacity
        case .interpolate: return .interpolate
        case .numeric(let countsDown): return .numericText(countsDown: countsDown)
        }
    }
}

extension View {
    /// `.onSubmit { }` (iOS 15) — native from 15. On 14 the return key cannot
    /// be observed from SwiftUI, so the action is dropped there.
    @ViewBuilder
    func compat14OnSubmit(_ action: @escaping () -> Void) -> some View {
        if #available(iOS 15.0, *) {
            self.onSubmit(action)
        } else {
            // [T-ios14-onsubmit] iOS 14 has no onSubmit: the Return key did
            // nothing (browser address bar, search fields). Hook the nearest
            // UITextField's Return directly.
            self.background(
                Compat14SubmitProbe(action: action)
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
            )
        }
    }

    /// `.submitLabel(_:)` (iOS 15) — native from 15.
    @ViewBuilder
    func compat14SubmitLabel(_ label: Compat14SubmitLabel) -> some View {
        if #available(iOS 15.0, *) {
            self.submitLabel(label.native)
        } else {
            self
        }
    }

    /// `.textInputAutocapitalization(_:)` (iOS 15) — native from 15. On 14 the
    /// keyboard keeps its default sentence capitalisation.
    @ViewBuilder
    func compat14TextInputAutocapitalization(_ style: Compat14TextInputAutocapitalization) -> some View {
        if #available(iOS 15.0, *) {
            self.textInputAutocapitalization(style.native)
        } else {
            self
        }
    }

    /// `.textInputAutocapitalization(nil)` spelling.
    @ViewBuilder
    func compat14TextInputAutocapitalization(_ style: Compat14TextInputAutocapitalization?) -> some View {
        if #available(iOS 15.0, *) {
            self.textInputAutocapitalization(style?.native)
        } else {
            self
        }
    }

    /// `.interactiveDismissDisabled(_:)` (iOS 15) — native from 15. On 14 the
    /// sheet can still be swiped away; callers that must not lose input run
    /// their own confirmation on dismiss.
    @ViewBuilder
    func compat14InteractiveDismissDisabled(_ disabled: Bool = true) -> some View {
        if #available(iOS 15.0, *) {
            self.interactiveDismissDisabled(disabled)
        } else {
            self
        }
    }

    /// `.dynamicTypeSize(_:)` (iOS 15) — native from 15; on 14 it maps onto the
    /// `sizeCategory` environment key so an explicit size still takes effect.
    @ViewBuilder
    func compat14DynamicTypeSize(_ size: Compat14DynamicTypeSize) -> some View {
        if #available(iOS 15.0, *) {
            self.dynamicTypeSize(size.native)
        } else {
            self.environment(\.sizeCategory, size.sizeCategory)
        }
    }

    /// `.contentTransition(_:)` (iOS 16) — native from 16; below that the
    /// content swaps without a transition.
    @ViewBuilder
    func compat14ContentTransition(_ transition: Compat14ContentTransition) -> some View {
        if #available(iOS 16.0, *) {
            self.contentTransition(transition.native)
        } else {
            self
        }
    }
}

// MARK: - Programmatic (path-driven) navigation — iOS 16
//
// `NavigationStack(path:)` + `NavigationPath` are iOS 16. The app drives its
// compact layout entirely through the path (row taps call
// `commitNavigationPath`), so a plain `NavigationView` fallback would lose
// every push. The shim therefore keeps the *path* as the source of truth and
// maps it onto the two eras:
//
//   iOS 16+  NavigationStack(path:) — byte-for-byte the original behaviour,
//            including the typed `navigationDestination` registration.
//   14 / 15  NavigationView(.stack) + one hidden `NavigationLink(isActive:)`
//            that is active exactly while the path is non-empty and pushes
//            `destination(path.last)`. System back / swipe sets the link
//            inactive, which pops the path — the same state machine, driven by
//            UIKit instead of the stack.
//
// The path element type is generic, so the call sites keep their concrete
// element (`String` session ids in ContentView, `SettingsDestination` in the
// settings sheet) and no `AnyHashable` erasure is needed.
struct Compat14PathStack<Element: Hashable, Content: View, Destination: View>: View {
    @Binding private var path: [Element]
    private let content: () -> Content
    private let destination: (Element) -> Destination

    init(path: Binding<[Element]>,
         @ViewBuilder content: @escaping () -> Content,
         @ViewBuilder destination: @escaping (Element) -> Destination) {
        self._path = path
        self.content = content
        self.destination = destination
    }

    var body: some View {
        if #available(iOS 16.0, *) {
            NavigationStack(path: $path) {
                content()
                    .navigationDestination(for: Element.self) { destination($0) }
            }
        } else {
            NavigationView {
                ZStack {
                    content()
                    // Pushes the top of the path. Hidden (zero-size) so it
                    // never affects the list layout.
                    NavigationLink(
                        isActive: Binding(
                            get: { !path.isEmpty },
                            set: { active in
                                if !active, !path.isEmpty { path.removeLast() }
                            }
                        ),
                        destination: {
                            if let top = path.last {
                                destination(top)
                            } else {
                                EmptyView()
                            }
                        },
                        label: { EmptyView() }
                    )
                    .frame(width: 0, height: 0)
                    .hidden()
                }
            }
            .navigationViewStyle(.stack)
        }
    }
}


// ============================================================================
// MARK: - Native-first wrappers (version branches, not downgrades)
//
// Everything below is a *branch*: iOS 15+ calls the SDK API verbatim (what the
// app shipped before the iOS 14 port), iOS 14 uses the UIKit equivalent.
//
//     .swipeActions         -> native SwiftUI     / interactive swipe row
//     .alert                -> native SwiftUI     / UIAlertController(.alert)
//     .confirmationDialog   -> native SwiftUI     / UIAlertController(.actionSheet)
//     .searchable           -> native SwiftUI     / UISearchBar (UIKit)
//     .ultraThinMaterial    -> native Material    / UIVisualEffectView blur
//     .foregroundStyle      -> native ShapeStyle  / alpha-mask gradient
//     .tint                 -> native .tint       / .accentColor
//     .animation(_, value:) -> native everywhere (no wrapper; iOS 13 API)
// ============================================================================

// MARK: - Runtime probe

enum Compat14Runtime {
    /// True on every OS this app is likely to run on except iOS 14 itself.
    static var isIOS15OrLater: Bool {
        if #available(iOS 15.0, *) { return true }
        return false
    }
}

// MARK: - Button roles (ButtonRole itself is iOS 15+, so the 14 path cannot
// reference it at all — this mirror keeps call sites availability-free)

enum CompatButtonRole {
    case `default`
    case cancel
    case destructive
}

// MARK: - Horizontal edge (HorizontalEdge itself is iOS 15+, so the 14 path
// cannot name it — this mirror keeps call sites writing `.leading`/`.trailing`)

enum CompatHorizontalEdge {
    case leading, trailing

    @available(iOS 15.0, *)
    var native: HorizontalEdge {
        switch self {
        case .leading: return .leading
        case .trailing: return .trailing
        }
    }
}

// MARK: - Swipe actions
//
// Call sites describe their actions as data instead of Views. That is what
// makes a faithful iOS 14 rendering possible: the system swipe button is
// (title, symbol, colour, enabled) and nothing else, so the same struct can
// drive `.swipeActions` on 15+ and the interactive reveal on 14.

struct CompatSwipeAction: Identifiable {
    let id = UUID()
    var title: String
    var systemImage: String?
    var role: CompatButtonRole
    var tint: Color?
    var isEnabled: Bool = true
    let handler: () -> Void

    init(_ title: String,
         systemImage: String? = nil,
         role: CompatButtonRole = .default,
         tint: Color? = nil,
         action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.role = role
        self.tint = tint
        self.handler = action
    }

    /// Source-compatible stand-in for `.disabled(_:)` on the generated button.
    func disabled(_ flag: Bool) -> CompatSwipeAction {
        var copy = self
        copy.isEnabled = !flag
        return copy
    }

    /// The colour the system would paint this action with: destructive red,
    /// the explicit tint, or the default grey.
    var resolvedTint: Color {
        if let tint { return tint }
        switch role {
        case .destructive: return Color.red
        case .cancel: return Color(UIColor.systemGray)
        case .default: return Color(UIColor.systemGray)
        }
    }

    @ViewBuilder
    var label: some View {
        if let systemImage {
            Label(title, systemImage: systemImage)
        } else {
            Text(title)
        }
    }

    @available(iOS 15.0, *)
    var buttonRole: ButtonRole? {
        switch role {
        case .destructive: return .destructive
        case .cancel: return .cancel
        case .default: return nil
        }
    }

    /// The exact `Button` SwiftUI's `.swipeActions` expects on iOS 15+.
    @available(iOS 15.0, *)
    @ViewBuilder
    var nativeButton: some View {
        if let role = buttonRole {
            Button(role: role) {
                handler()
            } label: {
                label
            }
            .tint(resolvedTint)
            .disabled(!isEnabled)
        } else {
            Button {
                handler()
            } label: {
                label
            }
            .tint(resolvedTint)
            .disabled(!isEnabled)
        }
    }
}

@resultBuilder
struct CompatSwipeActionsBuilder {
    static func buildBlock(_ components: [CompatSwipeAction]...) -> [CompatSwipeAction] {
        components.flatMap { $0 }
    }
    static func buildExpression(_ element: CompatSwipeAction) -> [CompatSwipeAction] {
        [element]
    }
    static func buildOptional(_ component: [CompatSwipeAction]?) -> [CompatSwipeAction] {
        component ?? []
    }
    static func buildEither(first component: [CompatSwipeAction]) -> [CompatSwipeAction] {
        component
    }
    static func buildEither(second component: [CompatSwipeAction]) -> [CompatSwipeAction] {
        component
    }
    static func buildArray(_ components: [[CompatSwipeAction]]) -> [CompatSwipeAction] {
        components.flatMap { $0 }
    }
    static func buildLimitedAvailability(_ component: [CompatSwipeAction]) -> [CompatSwipeAction] {
        component
    }
}

extension View {
    /// `.swipeActions` — native on iOS 15+, interactive swipe row on iOS 14.
    @ViewBuilder
    func compatSwipeActions(edge: CompatHorizontalEdge = .trailing,
                            allowsFullSwipe: Bool = true,
                            @CompatSwipeActionsBuilder actions: @escaping () -> [CompatSwipeAction]) -> some View {
        if #available(iOS 15.0, *) {
            self.swipeActions(edge: edge.native, allowsFullSwipe: allowsFullSwipe) {
                ForEach(actions()) { action in
                    action.nativeButton
                }
            }
        } else {
            self.modifier(Compat14SwipeRow(edge: edge,
                                           allowsFullSwipe: allowsFullSwipe,
                                           actions: actions()))
        }
    }
}

/// iOS 14 replacement for `.swipeActions`: the row translates under a
/// horizontal drag and the action buttons are revealed from the edge — the
/// exact interaction the system performs. Buttons use the system metrics
/// (icon over caption, coloured rounded rectangle, 8pt gap) and full swipe
/// runs the first action, like UIKit's `UISwipeActionsConfiguration`.
struct Compat14SwipeRow: ViewModifier {
    let edge: CompatHorizontalEdge
    let allowsFullSwipe: Bool
    let actions: [CompatSwipeAction]

    @State private var offset: CGFloat = 0
    @State private var dragStart: CGFloat = 0
    @State private var isDragging = false

    private var ordered: [CompatSwipeAction] {
        // `swipeActions(edge: .trailing)` paints the first declared action
        // nearest the edge, so the reveal order is reversed for the HStack.
        edge == .trailing ? actions.reversed() : actions
    }

    private var firstDeclared: CompatSwipeAction? {
        actions.first
    }

    private func width(for action: CompatSwipeAction) -> CGFloat {
        let estimated = CGFloat(action.title.count) * 8 + 30
        return min(132, max(72, estimated))
    }

    private var actionsWidth: CGFloat {
        guard !actions.isEmpty else { return 0 }
        let buttons = actions.reduce(CGFloat(0)) { $0 + width(for: $1) }
        return buttons + CGFloat(actions.count - 1) * 8 + 8
    }

    private var revealed: CGFloat {
        min(max(offset, 0), actionsWidth)
    }

    func body(content: Content) -> some View {
        ZStack(alignment: edge == .trailing ? .trailing : .leading) {
            content
                .offset(x: edge == .trailing ? -revealed : revealed)
                .simultaneousGesture(dragGesture)

            if revealed > 0 {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { close() }
            }

            buttonsRow
        }
    }

    private var buttonsRow: some View {
        HStack(spacing: 8) {
            ForEach(ordered) { action in
                button(for: action)
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 4)
        .frame(width: revealed, alignment: edge == .trailing ? .trailing : .leading)
        .clipped()
        .allowsHitTesting(revealed > 0)
    }

    private func button(for action: CompatSwipeAction) -> some View {
        Button {
            guard action.isEnabled else { return }
            action.handler()
            close()
        } label: {
            VStack(spacing: 3) {
                if let systemImage = action.systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 15, weight: .semibold))
                }
                Text(action.title)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .minimumScaleFactor(0.8)
            }
            .foregroundColor(.white)
            .frame(width: width(for: action))
            .frame(maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(action.resolvedTint)
            )
            .opacity(action.isEnabled ? 1 : 0.45)
        }
        .buttonStyle(Compat14SwipeButtonStyle())
    }

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { value in
                let dx = value.translation.width
                if !isDragging {
                    guard abs(dx) > 12, abs(dx) > abs(value.translation.height) else { return }
                    isDragging = true
                    dragStart = offset
                }
                var next = dragStart + (edge == .trailing ? -dx : dx)
                if !allowsFullSwipe {
                    next = min(next, actionsWidth)
                }
                offset = max(0, next)
            }
            .onEnded { value in
                let wasDragging = isDragging
                isDragging = false
                guard wasDragging else { return }
                let dx = value.translation.width
                let next = dragStart + (edge == .trailing ? -dx : dx)

                if allowsFullSwipe, next > actionsWidth * 1.45, let first = firstDeclared, first.isEnabled {
                    first.handler()
                    settle(to: 0)
                    return
                }
                if next > actionsWidth * 0.45 {
                    settle(to: actionsWidth)
                } else {
                    settle(to: 0)
                }
            }
    }

    private func settle(to value: CGFloat) {
        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
            offset = value
            dragStart = value
        }
    }

    private func close() {
        settle(to: 0)
    }
}

struct Compat14SwipeButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.72 : 1)
    }
}

// MARK: - Alert / confirmation dialog
//
// Same idea as swipe actions: the call site describes buttons as data so both
// branches can render them the way their platform does. On iOS 15+ the wrapper
// calls SwiftUI's `.alert` / `.confirmationDialog` with a `Button` per action
// (identical to the pre-port code). On iOS 14 it presents a real
// `UIAlertController` — alert style for `.alert`, action-sheet style for
// `.confirmationDialog` — so the system draws the chrome, the blur, the
// button ordering and the dismissal animation.

struct CompatAlertAction: Identifiable {
    let id = UUID()
    var title: String
    var role: CompatButtonRole
    var isEnabled: Bool = true
    let handler: () -> Void

    init(_ title: String, role: CompatButtonRole = .default, action: @escaping () -> Void) {
        self.title = title
        self.role = role
        self.handler = action
    }

    func disabled(_ flag: Bool) -> CompatAlertAction {
        var copy = self
        copy.isEnabled = !flag
        return copy
    }

    @available(iOS 15.0, *)
    @ViewBuilder
    var nativeButton: some View {
        switch role {
        case .destructive:
            Button(role: .destructive) { handler() } label: { Text(title) }
                .disabled(!isEnabled)
        case .cancel:
            Button(role: .cancel) { handler() } label: { Text(title) }
                .disabled(!isEnabled)
        case .default:
            Button { handler() } label: { Text(title) }
                .disabled(!isEnabled)
        }
    }

    var nativeActionStyle: UIAlertAction.Style {
        switch role {
        case .destructive: return .destructive
        case .cancel: return .cancel
        case .default: return .default
        }
    }
}

/// A `TextField` inside an alert (the app uses these for rename/duplicate
/// prompts). Native SwiftUI supports `TextField` in alert actions on 15+;
/// `UIAlertController.addTextField` is the iOS 14 equivalent.
struct CompatAlertInput: Identifiable {
    let id = UUID()
    var placeholder: String
    var text: Binding<String>

    init(_ placeholder: String, text: Binding<String>) {
        self.placeholder = placeholder
        self.text = text
    }
}

enum CompatAlertElement: Identifiable {
    case action(CompatAlertAction)
    case input(CompatAlertInput)

    var id: UUID {
        switch self {
        case .action(let action): return action.id
        case .input(let input): return input.id
        }
    }

    var action: CompatAlertAction? {
        if case .action(let action) = self { return action }
        return nil
    }

    var input: CompatAlertInput? {
        if case .input(let input) = self { return input }
        return nil
    }
}

@resultBuilder
struct CompatAlertBuilder {
    static func buildBlock(_ components: [CompatAlertElement]...) -> [CompatAlertElement] {
        components.flatMap { $0 }
    }
    static func buildExpression(_ element: CompatAlertAction) -> [CompatAlertElement] {
        [.action(element)]
    }
    static func buildExpression(_ element: CompatAlertInput) -> [CompatAlertElement] {
        [.input(element)]
    }
    static func buildOptional(_ component: [CompatAlertElement]?) -> [CompatAlertElement] {
        component ?? []
    }
    static func buildEither(first component: [CompatAlertElement]) -> [CompatAlertElement] {
        component
    }
    static func buildEither(second component: [CompatAlertElement]) -> [CompatAlertElement] {
        component
    }
    static func buildArray(_ components: [[CompatAlertElement]]) -> [CompatAlertElement] {
        components.flatMap { $0 }
    }
    static func buildLimitedAvailability(_ component: [CompatAlertElement]) -> [CompatAlertElement] {
        component
    }
}

extension View {
    /// `.alert(_:isPresented:actions:message:)` — native on iOS 15+,
    /// `UIAlertController` (`.alert`) on iOS 14.
    @ViewBuilder
    func compatAlert(_ title: String,
                     isPresented: Binding<Bool>,
                     message: String? = nil,
                     @CompatAlertBuilder actions: @escaping () -> [CompatAlertElement]) -> some View {
        if #available(iOS 15.0, *) {
            self.alert(title, isPresented: isPresented) {
                ForEach(actions()) { element in
                    element.nativeElement
                }
            } message: {
                if let message {
                    Text(message)
                }
            }
        } else {
            self.background(
                Compat14AlertPresenter(isPresented: isPresented,
                                       title: title,
                                       message: message,
                                       style: .alert,
                                       elements: actions())
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
            )
        }
    }

    /// `.alert(_:isPresented:presenting:actions:message:)`.
    @ViewBuilder
    func compatAlert<T>(_ title: String,
                        isPresented: Binding<Bool>,
                        presenting data: T?,
                        message: ((T) -> String)? = nil,
                        @CompatAlertBuilder actions: @escaping (T) -> [CompatAlertElement]) -> some View {
        if #available(iOS 15.0, *) {
            self.alert(title, isPresented: isPresented, presenting: data) { value in
                ForEach(actions(value)) { element in
                    element.nativeElement
                }
            } message: { value in
                if let message {
                    Text(message(value))
                }
            }
        } else {
            self.background(
                Compat14AlertPresenter(isPresented: isPresented,
                                       title: title,
                                       message: data.flatMap { message?($0) },
                                       style: .alert,
                                       elements: data.map { actions($0) } ?? [])
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
            )
        }
    }

    /// `.confirmationDialog(_:isPresented:titleVisibility:actions:message:)` —
    /// native on iOS 15+, `UIAlertController(actionSheet)` on iOS 14.
    @ViewBuilder
    func compatConfirmationDialog(_ title: String,
                                  isPresented: Binding<Bool>,
                                  titleVisibility: Compat14Visibility = .automatic,
                                  message: String? = nil,
                                  @CompatAlertBuilder actions: @escaping () -> [CompatAlertElement]) -> some View {
        if #available(iOS 15.0, *) {
            self.confirmationDialog(title,
                                    isPresented: isPresented,
                                    titleVisibility: titleVisibility.nativeVisibility) {
                ForEach(actions()) { element in
                    element.nativeElement
                }
            } message: {
                if let message {
                    Text(message)
                }
            }
        } else {
            self.background(
                Compat14AlertPresenter(isPresented: isPresented,
                                       title: titleVisibility == .hidden ? nil : title,
                                       message: message,
                                       style: .actionSheet,
                                       elements: actions())
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
            )
        }
    }

    /// `.confirmationDialog(_:isPresented:titleVisibility:presenting:actions:message:)`.
    @ViewBuilder
    func compatConfirmationDialog<T>(_ title: String,
                                     isPresented: Binding<Bool>,
                                     titleVisibility: Compat14Visibility = .automatic,
                                     presenting data: T?,
                                     message: ((T) -> String)? = nil,
                                     @CompatAlertBuilder actions: @escaping (T) -> [CompatAlertElement]) -> some View {
        if #available(iOS 15.0, *) {
            self.confirmationDialog(title,
                                    isPresented: isPresented,
                                    titleVisibility: titleVisibility.nativeVisibility,
                                    presenting: data) { value in
                ForEach(actions(value)) { element in
                    element.nativeElement
                }
            } message: { value in
                if let message {
                    Text(message(value))
                }
            }
        } else {
            self.background(
                Compat14AlertPresenter(isPresented: isPresented,
                                       title: titleVisibility == .hidden ? nil : title,
                                       message: data.flatMap { message?($0) },
                                       style: .actionSheet,
                                       elements: data.map { actions($0) } ?? [])
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
            )
        }
    }
}

@available(iOS 15.0, *)
extension CompatAlertElement {
    @ViewBuilder
    var nativeElement: some View {
        switch self {
        case .action(let action):
            action.nativeButton
        case .input(let input):
            TextField(input.placeholder, text: input.text)
        }
    }
}

/// iOS 14 presenter: builds a real `UIAlertController` from the same action
/// data. `.actionSheet` is what `.confirmationDialog` maps to on UIKit, so the
/// 14 build matches the system look (blur, hairline separators, safe-area
/// spacing, iPad popover anchoring) rather than drawing a card.
struct Compat14AlertPresenter: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    let title: String?
    let message: String?
    let style: UIAlertController.Style
    let elements: [CompatAlertElement]

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIViewController {
        let vc = UIViewController()
        vc.view.backgroundColor = .clear
        vc.view.isUserInteractionEnabled = false
        return vc
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {
        context.coordinator.parent = self
        context.coordinator.sync(from: uiViewController)
    }

    final class Compat14AlertHost: UIAlertController {
        var onDisappear: (() -> Void)?
        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            onDisappear?()
        }
    }

    final class Coordinator {
        var parent: Compat14AlertPresenter
        weak var presented: Compat14AlertHost?
        private var isPresenting = false

        init(_ parent: Compat14AlertPresenter) {
            self.parent = parent
        }

        func sync(from vc: UIViewController) {
            if parent.isPresented {
                guard presented == nil, !isPresenting else { return }
                isPresenting = true
                DispatchQueue.main.async { [weak self, weak vc] in
                    guard let self else { return }
                    self.isPresenting = false
                    guard let vc, self.parent.isPresented, self.presented == nil else { return }
                    self.present(from: vc)
                }
            } else if let alert = presented {
                alert.dismiss(animated: true)
                presented = nil
            }
        }

        private func present(from vc: UIViewController) {
            let anchor = vc.view.window?.rootViewController ?? vc
            guard let host = Self.topMost(from: anchor) else { return }

            let alert = Compat14AlertHost(title: parent.title,
                                          message: parent.message,
                                          preferredStyle: parent.style)

            for (index, element) in parent.elements.enumerated() {
                guard let input = element.input else { continue }
                alert.addTextField { [weak self] field in
                    field.placeholder = input.placeholder
                    field.text = input.text.wrappedValue
                    field.tag = index
                    if let self {
                        field.addTarget(self, action: #selector(self.editingChanged(_:)),
                                        for: .editingChanged)
                    }
                }
            }

            var hasCancel = false
            for element in parent.elements {
                guard let action = element.action else { continue }
                if action.role == .cancel { hasCancel = true }
                let uiAction = UIAlertAction(title: action.title,
                                             style: action.nativeActionStyle) { [weak self] _ in
                    guard let self else { action.handler(); return }
                    self.parent.isPresented = false
                    action.handler()
                }
                uiAction.isEnabled = action.isEnabled
                alert.addAction(uiAction)
            }

            // SwiftUI's confirmationDialog always offers a cancel button; a
            // UIKit action sheet needs one explicitly (also enables the
            // tap-outside dismissal).
            if parent.style == .actionSheet, !hasCancel {
                alert.addAction(UIAlertAction(title: AppLocalized("Cancel"), style: .cancel) { [weak self] _ in
                    self?.parent.isPresented = false
                })
            }

            if let popover = alert.popoverPresentationController {
                popover.sourceView = host.view
                popover.sourceRect = CGRect(x: host.view.bounds.midX,
                                            y: host.view.bounds.maxY - 12,
                                            width: 0, height: 0)
                popover.permittedArrowDirections = []
            }

            alert.onDisappear = { [weak self] in
                guard let self else { return }
                self.presented = nil
                if self.parent.isPresented { self.parent.isPresented = false }
            }

            presented = alert
            host.present(alert, animated: true)
        }

        @objc private func editingChanged(_ field: UITextField) {
            guard field.tag >= 0, field.tag < parent.elements.count,
                  let input = parent.elements[field.tag].input else { return }
            input.text.wrappedValue = field.text ?? ""
        }

        static func topMost(from base: UIViewController?) -> UIViewController? {
            guard var current = base else { return nil }
            var hops = 0
            while let presented = current.presentedViewController, hops < 12 {
                current = presented
                hops += 1
            }
            if let nav = current as? UINavigationController,
               let top = nav.visibleViewController, top !== current {
                return topMost(from: top)
            }
            if let tab = current as? UITabBarController,
               let selected = tab.selectedViewController, selected !== current {
                return topMost(from: selected)
            }
            return current
        }
    }
}

// MARK: - .searchable
//
// iOS 15+ gets the real `.searchable` (the field lives in the navigation bar
// and hides on scroll, exactly as designed). iOS 14 has no such modifier, so
// the equivalent UIKit control is used: a real `UISearchBar` (system
// appearance, system clear button, cancel button on focus) pinned at the top
// of the screen — the same place the navigation-bar drawer draws it.

enum CompatSearchDisplayMode {
    case automatic, always, never
}

enum CompatSearchPlacement {
    case automatic
    case navigationBarDrawer(displayMode: CompatSearchDisplayMode)
    case toolbar
    case sidebar
}

@available(iOS 15.0, *)
extension CompatSearchPlacement {
    var nativePlacement: SearchFieldPlacement {
        switch self {
        case .automatic:
            return .automatic
        case .navigationBarDrawer(let mode):
            switch mode {
            case .automatic: return .navigationBarDrawer(displayMode: .automatic)
            case .always: return .navigationBarDrawer(displayMode: .always)
            // `NavigationBarDrawerDisplayMode.never` does not exist on 14/15
            // SDKs; `.automatic` is the closest behaviour (drawer may collapse).
            case .never: return .navigationBarDrawer(displayMode: .automatic)
            }
        case .toolbar:
            return .toolbar
        case .sidebar:
            return .sidebar
        }
    }
}

extension View {
    /// `.searchable(text:placement:prompt:)` — native on iOS 15+.
    @ViewBuilder
    func compatSearchable(text: Binding<String>,
                          placement: CompatSearchPlacement = .automatic,
                          prompt: String = "") -> some View {
        if #available(iOS 15.0, *) {
            self.searchable(text: text, placement: placement.nativePlacement, prompt: prompt)
        } else {
            VStack(spacing: 0) {
                Compat14SearchBar(text: text, prompt: prompt)
                    .frame(height: 44)
                self
            }
        }
    }
}

/// `UISearchBar` bridge — the iOS 14 stand-in for `.searchable`.
struct Compat14SearchBar: UIViewRepresentable {
    @Binding var text: String
    let prompt: String

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UISearchBar {
        let bar = UISearchBar()
        bar.delegate = context.coordinator
        bar.searchBarStyle = .minimal
        bar.backgroundImage = UIImage()
        bar.autocapitalizationType = .none
        bar.autocorrectionType = .no
        bar.spellCheckingType = .no
        bar.returnKeyType = .search
        bar.placeholder = resolvedPrompt
        bar.text = text
        return bar
    }

    func updateUIView(_ bar: UISearchBar, context: Context) {
        context.coordinator.parent = self
        let prompt = resolvedPrompt
        if bar.placeholder != prompt { bar.placeholder = prompt }
        if bar.text != text { bar.text = text }
    }

    private var resolvedPrompt: String {
        prompt.isEmpty ? AppLocalized("Search") : prompt
    }

    final class Coordinator: NSObject, UISearchBarDelegate {
        var parent: Compat14SearchBar

        init(_ parent: Compat14SearchBar) {
            self.parent = parent
        }

        func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
            if parent.text != searchText {
                parent.text = searchText
            }
        }

        func searchBarTextDidBeginEditing(_ searchBar: UISearchBar) {
            searchBar.setShowsCancelButton(true, animated: true)
        }

        func searchBarTextDidEndEditing(_ searchBar: UISearchBar) {
            searchBar.setShowsCancelButton(false, animated: true)
        }

        func searchBarCancelButtonClicked(_ searchBar: UISearchBar) {
            searchBar.text = ""
            parent.text = ""
            searchBar.resignFirstResponder()
        }

        func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
            searchBar.resignFirstResponder()
        }
    }
}

// MARK: - Material

/// `.ultraThinMaterial` and friends — `Material` on iOS 15+, a real
/// `UIVisualEffectView` blur on iOS 14 (not a flat colour: the blur is the
/// same `UIBlurEffect` the system materials are built from).
struct CompatMaterial: View {
    enum Kind {
        case ultraThin, thin, regular, thick, ultraThick, bar
    }

    let kind: Kind

    static let ultraThin = CompatMaterial(kind: .ultraThin)
    static let thin = CompatMaterial(kind: .thin)
    static let regular = CompatMaterial(kind: .regular)
    static let thick = CompatMaterial(kind: .thick)
    static let ultraThick = CompatMaterial(kind: .ultraThick)
    static let bar = CompatMaterial(kind: .bar)

    var body: some View {
        if #available(iOS 15.0, *) {
            Rectangle()
                .fill(kind.nativeMaterial)
        } else {
            Compat14BlurView(style: kind.blurStyle)
        }
    }
}

@available(iOS 15.0, *)
extension CompatMaterial.Kind {
    var nativeMaterial: Material {
        switch self {
        case .ultraThin: return .ultraThinMaterial
        case .thin: return .thinMaterial
        case .regular: return .regularMaterial
        case .thick: return .thickMaterial
        case .ultraThick: return .ultraThickMaterial
        case .bar: return .bar
        }
    }
}

extension CompatMaterial.Kind {
    var blurStyle: UIBlurEffect.Style {
        switch self {
        case .ultraThin: return .systemUltraThinMaterial
        case .thin: return .systemThinMaterial
        case .regular: return .systemMaterial
        case .thick: return .systemThickMaterial
        case .ultraThick: return .systemChromeMaterial
        case .bar: return .systemChromeMaterial
        }
    }
}

struct Compat14BlurView: UIViewRepresentable {
    let style: UIBlurEffect.Style

    func makeUIView(context: Context) -> UIVisualEffectView {
        let view = UIVisualEffectView(effect: UIBlurEffect(style: style))
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ view: UIVisualEffectView, context: Context) {
        // `UIBlurEffect` exposes no `style` getter, so the effect is simply
        // reassigned; UIVisualEffectView diffs it internally.
        view.effect = UIBlurEffect(style: style)
    }
}

// MARK: - .foregroundStyle / .tint

extension View {
    /// Plain colour: `.foregroundStyle` from iOS 15, `.foregroundColor` below
    /// (same rendering — `.foregroundColor` is still applied by 26 for it).
    @ViewBuilder
    func compatForegroundStyle(_ color: Color) -> some View {
        if #available(iOS 15.0, *) {
            self.foregroundStyle(color)
        } else {
            self.foregroundColor(color)
        }
    }

    /// Gradient / material foreground: native `foregroundStyle` on iOS 15+,
    /// alpha-mask overlay on iOS 14 so the gradient itself survives.
    @ViewBuilder
    func compatForegroundStyle<S: ShapeStyle & View>(_ style: S) -> some View {
        if #available(iOS 15.0, *) {
            self.foregroundStyle(style)
        } else {
            self.foregroundColor(Color.clear)
                .overlay(style.mask(self))
        }
    }

    /// Two-tone SF Symbol (`.symbolRenderingMode(.palette)`) — iOS 15+.
    /// iOS 14 has no palette rendering (neither SwiftUI nor
    /// `UIImage.SymbolConfiguration(paletteColors:)`, both iOS 15), so it
    /// falls back to the primary tone; see the report for this known gap.
    @ViewBuilder
    func compatForegroundPalette(_ primary: Color, _ secondary: Color) -> some View {
        if #available(iOS 15.0, *) {
            self.symbolRenderingMode(.palette)
                .foregroundStyle(primary, secondary)
        } else {
            self.foregroundColor(primary)
        }
    }

    /// `.tint` — native from iOS 15, `.accentColor` (iOS 13 API, same effect
    /// on the controls used here) below.
    @ViewBuilder
    func compatTint(_ color: Color) -> some View {
        if #available(iOS 15.0, *) {
            self.tint(color)
        } else {
            self.accentColor(color)
        }
    }
}

// MARK: - shape.fill(material)

extension Shape {
    /// `shape.fill(material)` — `CompatMaterial` is a View (blur on iOS 14),
    /// not a `ShapeStyle`, so the fill is expressed as a clip.
    func compatFill(_ material: CompatMaterial) -> some View {
        material.clipShape(self)
    }
}

// MARK: - toolbarBackground(material:for:)

extension View {
    /// `toolbarBackground(_:for:)` with a `CompatMaterial` (iOS 16+). Below 16
    /// the navigation bar keeps the system chrome, exactly like the original
    /// `.toolbarBackground(.ultraThinMaterial, ...)` call did on those systems.
    @ViewBuilder
    func compatToolbarMaterialBackground(_ material: CompatMaterial,
                                        for placement: CompatToolbarPlacement) -> some View {
        if #available(iOS 16.0, *) {
            self.toolbarBackground(material.kind.nativeMaterial, for: placement.native)
        } else {
            self
        }
    }
}

// MARK: - UIHostingConfiguration — iOS 16
//
// `UIHostingConfiguration` (iOS 16) is how the message list hands SwiftUI
// content to a `UICollectionViewCell`. On 14 the same job is done by a
// `UIContentConfiguration` of our own that embeds a `UIHostingController` view
// in the cell; `minSize`/`margins` mirror the fluent API so call sites keep
// their shape. `contentConfiguration` itself is iOS 14, which is why this is
// possible at all.

/// Edge set for `Compat14HostingConfiguration.margins(_:_:)`.
struct Compat14EdgeSet: OptionSet {
    let rawValue: Int
    init(rawValue: Int) { self.rawValue = rawValue }

    static let top = Compat14EdgeSet(rawValue: 1 << 0)
    static let leading = Compat14EdgeSet(rawValue: 1 << 1)
    static let bottom = Compat14EdgeSet(rawValue: 1 << 2)
    static let trailing = Compat14EdgeSet(rawValue: 1 << 3)
    static let horizontal: Compat14EdgeSet = [.leading, .trailing]
    static let vertical: Compat14EdgeSet = [.top, .bottom]
    static let all: Compat14EdgeSet = [.top, .leading, .bottom, .trailing]
}

struct Compat14HostingConfiguration<Content: View>: UIContentConfiguration {
    fileprivate var content: Content
    fileprivate var insets: UIEdgeInsets = .zero

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    func makeContentView() -> UIView & UIContentView {
        Compat14HostingContentView(configuration: self)
    }

    func updated(for state: UIConfigurationState) -> Compat14HostingConfiguration {
        self
    }

    /// No-op minimum size — the SwiftUI content already reports its intrinsic
    /// size; the call sites all pass 0.
    func minSize(width: CGFloat, height: CGFloat) -> Compat14HostingConfiguration {
        self
    }

    func margins(_ edges: Compat14EdgeSet, _ length: CGFloat) -> Compat14HostingConfiguration {
        var copy = self
        copy.insets = UIEdgeInsets(
            top: edges.contains(.top) ? length : 0,
            left: edges.contains(.leading) ? length : 0,
            bottom: edges.contains(.bottom) ? length : 0,
            right: edges.contains(.trailing) ? length : 0
        )
        return copy
    }
}

/// Root view of the 14/15 cell host: the cell's SwiftUI content plus a
/// zero-cost size reporter.
///
/// [T-legacy-cell-ideal-height] The content always takes its own (ideal)
/// height, whatever height the cell currently has. Pinned to the cell, a row
/// whose text had just grown was squeezed into the old height instead, so the
/// reporter saw no change, the row was never re-measured, and the text drew
/// over the next row until a scroll re-laid it out (iPad iOS 14.7 report).
/// What a row needs is now exactly what is reported, and the cell clips any
/// overflow for the moment until the re-measure lands.
struct Compat14MeasuredContent<Content: View>: View {
    let content: Content
    let onSize: (CGSize) -> Void

    var body: some View {
        content
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { onSize(proxy.size) }
                        .onChange(of: proxy.size) { onSize($0) }
                }
            )
            .frame(maxHeight: .infinity, alignment: .top)
    }
}

final class Compat14HostingContentView<Content: View>: UIView, UIContentView {
    private var stored: Compat14HostingConfiguration<Content>
    private var host: UIHostingController<Compat14MeasuredContent<Content>>!
    private var leadingConstraint: NSLayoutConstraint!
    private var trailingConstraint: NSLayoutConstraint!
    private var topConstraint: NSLayoutConstraint!
    private var bottomConstraint: NSLayoutConstraint!
    private var resizeScheduled = false
    /// [T-legacy-cell-ideal-height] Last size the content reported, i.e. what
    /// the row needs at that width.
    private var reportedSize: CGSize = .zero

    var configuration: UIContentConfiguration {
        get { stored }
        set {
            guard let config = newValue as? Compat14HostingConfiguration<Content> else { return }
            stored = config
            // A reused cell gets new content: the old row's size is not its size.
            reportedSize = .zero
            host.rootView = measured(config.content)
            applyInsets()
        }
    }

    init(configuration: Compat14HostingConfiguration<Content>) {
        self.stored = configuration
        super.init(frame: .zero)
        self.host = UIHostingController(rootView: measured(configuration.content))
        backgroundColor = .clear
        // This view replaces the cell's contentView, so SelfSizingCell's
        // clipping (set on the original contentView) has to be repeated here.
        clipsToBounds = true
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        host.view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        host.view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        // [T-legacy-cell-safe-area] UIHostingConfiguration (16+) ignores the
        // safe area; a bare UIHostingController inside a cell does not, so on
        // 14/15 every row was inset (and shifted) by the window's safe area —
        // the iPad sidebar's overlay inset pushed messages off the left edge.
        Compat14HostingSafeArea.disable(on: host.view)
        addSubview(host.view)
        leadingConstraint = host.view.leadingAnchor.constraint(equalTo: leadingAnchor)
        trailingConstraint = host.view.trailingAnchor.constraint(equalTo: trailingAnchor)
        topConstraint = host.view.topAnchor.constraint(equalTo: topAnchor)
        bottomConstraint = host.view.bottomAnchor.constraint(equalTo: bottomAnchor)
        NSLayoutConstraint.activate([leadingConstraint, trailingConstraint, topConstraint, bottomConstraint])
        // [T-legacy-foreground-pin] A hosting controller outside the view
        // controller hierarchy is not told about the app returning to the
        // foreground, and on iOS 14/15 its content could stay blank until
        // the row was scrolled. Re-render it explicitly.
        foregroundToken = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.host.rootView = self.measured(self.stored.content)
            self.host.view.setNeedsLayout()
            self.host.view.setNeedsDisplay()
        }
    }

    private var foregroundToken: NSObjectProtocol?

    deinit {
        if let foregroundToken { NotificationCenter.default.removeObserver(foregroundToken) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("Compat14HostingContentView is never decoded from a nib")
    }

    private func measured(_ content: Content) -> Compat14MeasuredContent<Content> {
        Compat14MeasuredContent(content: content) { [weak self] size in
            guard let self else { return }
            self.reportedSize = size
            self.contentHeightChanged(size.height)
        }
    }

    /// [T-legacy-cell-ideal-height] The row's height at a width, measured the
    /// way UIHostingConfiguration does on 16+ (the content's own height at
    /// that width). Auto Layout on the hosting view went through its
    /// intrinsic size, which on 14/15 lags a streaming row's growth, so the
    /// cell came back short and its text overlapped the row below.
    override func systemLayoutSizeFitting(
        _ targetSize: CGSize,
        withHorizontalFittingPriority horizontalFittingPriority: UILayoutPriority,
        verticalFittingPriority: UILayoutPriority
    ) -> CGSize {
        let insets = stored.insets
        let width = targetSize.width - insets.left - insets.right
        guard width > 1 else {
            return super.systemLayoutSizeFitting(targetSize,
                                                 withHorizontalFittingPriority: horizontalFittingPriority,
                                                 verticalFittingPriority: verticalFittingPriority)
        }
        var height: CGFloat
        if reportedSize.height > 0, abs(reportedSize.width - width) < 0.5 {
            // The content already laid itself out at this width: free and exact.
            height = reportedSize.height
        } else {
            height = host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
            if !height.isFinite || height <= 0 || height > 100_000 {
                return super.systemLayoutSizeFitting(targetSize,
                                                     withHorizontalFittingPriority: horizontalFittingPriority,
                                                     verticalFittingPriority: verticalFittingPriority)
            }
        }
        height = (height * UIScreen.main.scale).rounded(.up) / UIScreen.main.scale
        return CGSize(width: targetSize.width, height: height + insets.top + insets.bottom)
    }

    private func applyInsets() {
        leadingConstraint.constant = stored.insets.left
        trailingConstraint.constant = -stored.insets.right
        topConstraint.constant = stored.insets.top
        bottomConstraint.constant = -stored.insets.bottom
    }

    /// [T-legacy-cell-resize] UIHostingConfiguration cells re-size themselves
    /// when their SwiftUI content changes height (16+ self-sizing
    /// invalidation). A hosting controller in a 14/15 cell never told the
    /// collection view, so streamed text, wrapped lines and loaded images kept
    /// the cell at its first height: rows overlapped or left blank gaps and
    /// the last message could not be scrolled into view. Report the change
    /// and let the list re-measure that row, once per run loop.
    private func contentHeightChanged(_ height: CGFloat) {
        guard height > 0 else { return }
        let expected = bounds.height - stored.insets.top - stored.insets.bottom
        guard abs(height - expected) > 0.5, !resizeScheduled else { return }
        resizeScheduled = true
        // Coalesced: a streaming reply changes height on every token, and one
        // re-measure per ~0.12 s is all the eye can follow.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self else { return }
            self.resizeScheduled = false
            // Re-read: the content may have kept changing during the wait, or
            // the row may already have been re-measured by another pass.
            let height = self.reportedSize.height
            let expectedNow = self.bounds.height - self.stored.insets.top - self.stored.insets.bottom
            guard height > 0, abs(height - expectedNow) > 0.5 else { return }
            var view: UIView? = self.superview
            var cell: UICollectionViewCell?
            while let current = view {
                if let found = current as? UICollectionViewCell { cell = found }
                if let collectionView = current as? UICollectionView {
                    guard let cell, let indexPath = collectionView.indexPath(for: cell) else { return }
                    // Never re-measure under the finger: a row resizing while
                    // the list is dragged or gliding moved the content under
                    // the touch. Try again once the scroll has settled.
                    if collectionView.isTracking || collectionView.isDecelerating {
                        self.contentHeightChanged(height)
                        return
                    }
                    // [T-legacy-cell-double-offset] No offset compensation
                    // here: MessageListLayout's invalidation context already
                    // moves the offset by the delta for a row above the
                    // viewport (and glues a streaming row to the bottom). Doing
                    // it here as well moved the transcript twice, the "pulled
                    // down a little while reading back" report.
                    // Only the cell's own measurement is dropped. The layout keeps
                    // the row's last real height until the re-measure replaces
                    // it through the normal self-sizing path. Dropping the
                    // layout's height too made the row fall back to its
                    // estimate for a frame and the transcript jumped.
                    (cell as? SelfSizingCell)?.clearCachedHeight()
                    let context = UICollectionViewLayoutInvalidationContext()
                    context.invalidateItems(at: [indexPath])
                    collectionView.collectionViewLayout.invalidateLayout(with: context)
                    return
                }
                view = current.superview
            }
        }
    }
}

/// Makes a hosting view report zero safe-area insets, via a per-class runtime
/// subclass that overrides `safeAreaInsets` (the pre-16.4 way; there is no
/// public switch below `safeAreaRegions`).
enum Compat14HostingSafeArea {
    static func disable(on view: UIView) {
        guard let viewClass = object_getClass(view) else { return }
        let baseName = String(cString: class_getName(viewClass))
        if baseName.hasSuffix("_MinisNoSafeArea") { return }
        let subclassName = baseName + "_MinisNoSafeArea"
        if let existing = NSClassFromString(subclassName) {
            object_setClass(view, existing)
            return
        }
        guard let subclass = objc_allocateClassPair(viewClass, subclassName, 0),
              let method = class_getInstanceMethod(UIView.self, #selector(getter: UIView.safeAreaInsets))
        else { return }
        let block: @convention(block) (AnyObject) -> UIEdgeInsets = { _ in .zero }
        class_addMethod(subclass, #selector(getter: UIView.safeAreaInsets),
                        imp_implementationWithBlock(block), method_getTypeEncoding(method))
        objc_registerClassPair(subclass)
        object_setClass(view, subclass)
    }
}

/// `UIHostingConfiguration` on 16+, the `UIHostingController`-backed stand-in
/// on 14/15. Both branches return a `UIContentConfiguration`, which is exactly
/// what `cell.applyContentConfiguration(_:)` takes.
func compatHostingConfiguration<Content: View>(
    @ViewBuilder content: @escaping () -> Content
) -> any UIContentConfiguration {
    if #available(iOS 16.0, *) {
        return UIHostingConfiguration { content() }
            .minSize(width: 0, height: 0)
            .margins(.all, 0)
    }
    return Compat14HostingConfiguration(content: content)
}

// MARK: - UICollectionView.reconfigureItems(at:) — iOS 15

extension UICollectionView {
    /// `reconfigureItems(at:)` on 15+, `reloadItems(at:)` inside a
    /// no-animation block below — the same "update in place, no insert/delete
    /// animation" semantics the reconfigure API documents.
    func compatReconfigureItems(at indexPaths: [IndexPath]) {
        guard !indexPaths.isEmpty else { return }
        if #available(iOS 15.0, *) {
            reconfigureItems(at: indexPaths)
        } else {
            UIView.performWithoutAnimation {
                reloadItems(at: indexPaths)
            }
        }
    }
}

// MARK: - NSDiffableDataSourceSnapshot.reconfigureItems(_:) — iOS 15

extension NSDiffableDataSourceSnapshot {
    /// `reconfigureItems(_:)` on 15+, `reloadItems(_:)` on 14: both re-run the
    /// cell provider for the given existing items without a structural diff.
    mutating func compatReconfigureItems(_ identifiers: [ItemIdentifierType]) {
        guard !identifiers.isEmpty else { return }
        if #available(iOS 15.0, *) {
            reconfigureItems(identifiers)
        } else {
            reloadItems(identifiers)
        }
    }
}

// MARK: - SF Symbols across OS versions [T-compat-sf-symbols]
//
// The UI was written against the iOS 26 symbol set. A name the running OS does
// not have renders as NOTHING — no error, just an empty circle or a missing
// glyph (Settings on iOS 14/15: Model Groups, Token Usage, Skills, Memory, …).
// Every `Image(systemName:)`, `UIImage(systemName:)` and `systemImage:` in the
// app target goes through `CompatSymbol.resolve`, which keeps the name when the
// OS has it and otherwise picks the closest older symbol: a curated fallback
// first, then the same name with modifiers stripped (`.fill`, `.circle`, a
// trailing component at a time), finally a neutral circle. Results are cached,
// so on an OS that has every symbol this is one dictionary hit per name.
enum CompatSymbol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: String] = [:]

    /// Hand-picked replacements for symbols whose generic fallback would be
    /// wrong or empty. Each list is tried in order; the first one the OS has wins.
    private static let curated: [String: [String]] = [
        "gearshape.circle.fill": ["gearshape.fill", "gear"],
        "gearshape.fill": ["gear"],
        "gearshape": ["gear"],
        "gearshape.2": ["gear"],
        "gearshape.2.fill": ["gear"],
        "key.circle.fill": ["key.fill", "lock.fill"],
        "chart.line.uptrend.xyaxis.circle.fill": ["chart.bar.fill"],
        "chart.line.uptrend.xyaxis": ["chart.bar"],
        "chart.bar.xaxis": ["chart.bar"],
        "chart.pie": ["chart.bar"],
        "chart.pie.fill": ["chart.bar.fill"],
        "puzzlepiece.extension": ["puzzlepiece", "square.grid.2x2"],
        "puzzlepiece.extension.fill": ["puzzlepiece.fill", "square.grid.2x2.fill"],
        "puzzlepiece": ["square.grid.2x2"],
        "puzzlepiece.fill": ["square.grid.2x2.fill"],
        "brain.head.profile": ["brain", "lightbulb"],
        "brain": ["lightbulb"],
        "brain.fill": ["lightbulb.fill"],
        "wrench.and.screwdriver.fill": ["wrench.fill"],
        "wrench.and.screwdriver": ["wrench"],
        "terminal": ["chevron.left.slash.chevron.right", "keyboard"],
        "terminal.fill": ["chevron.left.slash.chevron.right", "keyboard"],
        "apple.terminal": ["terminal", "chevron.left.slash.chevron.right", "keyboard"],
        "apple.terminal.fill": ["terminal.fill", "chevron.left.slash.chevron.right", "keyboard"],
        "chevron.left.forwardslash.chevron.right": ["chevron.left.slash.chevron.right", "doc.text"],
        "sparkles": ["star.fill"],
        "sparkle": ["star.fill"],
        "lock.shield": ["lock.fill"],
        "lock.shield.fill": ["lock.fill"],
        "touchid": ["lock.fill"],
        "externaldrive": ["internaldrive", "folder"],
        // Keep the database-style telemetry glyph legible on the iOS 14 floor.
        "cylinder.split.1x2": ["cylinder", "externaldrive", "internaldrive"],
        "externaldrive.badge.plus": ["externaldrive", "folder.badge.plus"],
        "folder.fill.badge.person.crop": ["folder.fill"],
        "arrow.triangle.2.circlepath": ["arrow.2.circlepath"],
        "arrow.triangle.2.circlepath.circle": ["arrow.2.circlepath.circle"],
        "arrow.triangle.2.circlepath.circle.fill": ["arrow.2.circlepath.circle.fill"],
        "person.2.wave.2": ["person.2.fill", "person.2"],
        "person.2.wave.2.fill": ["person.2.fill"],
        "cpu": ["memorychip", "desktopcomputer"],
        "memorychip": ["desktopcomputer"],
        "network": ["globe"],
        "server.rack": ["tray.2.fill"],
        "waveform": ["mic.fill"],
        "waveform.circle": ["mic.circle"],
        "waveform.circle.fill": ["mic.circle.fill"],
        "photo.on.rectangle.angled": ["photo.on.rectangle", "photo"],
        "bolt.badge.automatic.fill": ["bolt.fill"],
        "bolt.badge.automatic": ["bolt"],
        "square.stack.3d.up": ["square.stack"],
        "icloud.and.arrow.up": ["icloud"],
        "rectangle.and.pencil.and.ellipsis": ["square.and.pencil"],
        "text.bubble": ["bubble.left"],
        "text.bubble.fill": ["bubble.left.fill"],
        "list.bullet.rectangle": ["list.bullet"],
        "list.bullet.rectangle.portrait": ["list.bullet"],
        "doc.text.magnifyingglass": ["doc.text"],
        "magnifyingglass.circle": ["magnifyingglass"],
        "checklist": ["list.bullet"],
        "hammer": ["wrench"],
        "hammer.fill": ["wrench.fill"],
        "shield": ["lock"],
        "shield.fill": ["lock.fill"],
        "exclamationmark.triangle": ["exclamationmark.circle"],
        "exclamationmark.triangle.fill": ["exclamationmark.circle.fill"],
    ]

    /// Last resort: always present since iOS 13 and visually neutral.
    private static let neutral = "circle"

    static func resolve(_ name: String) -> String {
        lock.lock()
        if let hit = cache[name] { lock.unlock(); return hit }
        lock.unlock()
        let resolved = computeResolution(name)
        lock.lock()
        cache[name] = resolved
        lock.unlock()
        return resolved
    }

    private static func exists(_ name: String) -> Bool {
        !name.isEmpty && UIImage(systemName: name) != nil
    }

    private static func computeResolution(_ name: String) -> String {
        // Empty or non-symbol names are left alone: the call site decides.
        if name.isEmpty || exists(name) { return name }
        var tried: Set<String> = [name]
        func firstExisting(_ candidates: [String]) -> String? {
            for candidate in candidates where !tried.contains(candidate) {
                tried.insert(candidate)
                if exists(candidate) { return candidate }
                if let more = curated[candidate], let hit = firstExisting(more) { return hit }
            }
            return nil
        }
        if let list = curated[name], let hit = firstExisting(list) { return hit }

        // Generic: drop `.fill`, then trailing components one at a time.
        var generic: [String] = []
        let parts = name.split(separator: ".").map(String.init)
        let hadFill = parts.contains("fill")
        var components = parts.filter { $0 != "fill" }
        while !components.isEmpty {
            let candidate = components.joined(separator: ".")
            if hadFill { generic.append(candidate + ".fill") }
            generic.append(candidate)
            components.removeLast()
        }
        if let hit = firstExisting(generic) { return hit }
        return exists(neutral) ? neutral : name
    }
}

// MARK: - Document picker (UIKit)

/// Presents the system document picker directly from UIKit. SwiftUI's
/// `.fileImporter` stacked with the chat view's other presentation modifiers
/// loses its completion on some systems: the picker opens, but tapping Open
/// does nothing and it never dismisses. Copy mode (`asCopy`) also hands back
/// files inside the app sandbox, so no security-scoped access is needed.
@MainActor
final class DocumentPickerPresenter: NSObject, UIDocumentPickerDelegate {
    static let shared = DocumentPickerPresenter()

    private var onPick: (([URL]) -> Void)?
    private var onFinish: (() -> Void)?

    @discardableResult
    func present(types: [UTType],
                 allowsMultipleSelection: Bool = true,
                 onFinish: (() -> Void)? = nil,
                 onPick: @escaping ([URL]) -> Void) -> Bool {
        let root = Compat14AppWindow.key?.rootViewController
        guard let host = Compat14AlertPresenter.Coordinator.topMost(from: root) else {
            onFinish?()
            return false
        }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.allowsMultipleSelection = allowsMultipleSelection
        picker.delegate = self
        self.onPick = onPick
        self.onFinish = onFinish
        host.present(picker, animated: true)
        return true
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let pick = onPick
        finish()
        pick?(urls)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        finish()
    }

    private func finish() {
        let done = onFinish
        onPick = nil
        onFinish = nil
        done?()
    }
}

// MARK: - [T-legacy-split-tile] iPad sidebar below iOS 16

/// Below iOS 16 the iPad split layout is a double-column `NavigationView`,
/// whose UISplitViewController defaults to the OVERLAY behaviour: the sidebar
/// slid over the chat and covered its left edge, and it reopened on every
/// launch. Placed in the detail column, this finds that split view controller
/// once and switches it to tiling (the chat shrinks beside the sidebar), and
/// starts with the sidebar hidden when a chat is already open.
struct Compat14SplitViewConfigurator: UIViewControllerRepresentable {
    let startCollapsed: Bool

    func makeUIViewController(context: Context) -> Controller {
        Controller(startCollapsed: startCollapsed)
    }

    func updateUIViewController(_ controller: Controller, context: Context) {}

    final class Controller: UIViewController {
        private let startCollapsed: Bool
        private var configured = false

        init(startCollapsed: Bool) {
            self.startCollapsed = startCollapsed
            super.init(nibName: nil, bundle: nil)
            view.isUserInteractionEnabled = false
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard !configured, let split = findSplit() else { return }
            configured = true
            split.preferredSplitBehavior = .tile
            split.preferredPrimaryColumnWidthFraction = 0.32
            split.maximumPrimaryColumnWidth = 400
            // Kept explicit (not .automatic): automatic re-shows the sidebar
            // in landscape whenever the scene comes back to the foreground.
            // The sidebar button still toggles it.
            split.preferredDisplayMode = startCollapsed ? .secondaryOnly : .oneBesideSecondary
        }

        private func findSplit() -> UISplitViewController? {
            if let split = splitViewController { return split }
            var responder: UIResponder? = view
            while let current = responder {
                if let split = current as? UISplitViewController { return split }
                responder = current.next
            }
            return nil
        }
    }
}


// MARK: - [T-ios14-onsubmit] Return-key bridge for iOS 14

struct Compat14SubmitProbe: UIViewRepresentable {
    let action: () -> Void

    @MainActor
    final class Coordinator: NSObject {
        var action: () -> Void = {}
        weak var field: UITextField?

        @objc func submitted() { action() }

        func attach(near probe: UIView) {
            guard field == nil,
                  let found = Compat14FocusProbe.findTextInput(near: probe) as? UITextField else { return }
            field = found
            found.addTarget(self, action: #selector(submitted), for: .editingDidEndOnExit)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let view = Compat14ProbeView()
        view.isUserInteractionEnabled = false
        context.coordinator.action = action
        view.onAttached = { [weak view, weak coordinator = context.coordinator] in
            guard let view, let coordinator else { return }
            DispatchQueue.main.async { coordinator.attach(near: view) }
        }
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.action = action
        let coordinator = context.coordinator
        DispatchQueue.main.async { coordinator.attach(near: uiView) }
    }
}

// MARK: - [T-legacy-list-style] Inset-grouped lists below iOS 16

extension View {
    /// From iOS 16 a sectioned `List` defaults to the inset-grouped look
    /// (rounded cards). On 14/15 the default was the edge-to-edge plain
    /// style, so every settings page built on `List` looked unfinished there.
    /// Native default on 16+, `.insetGrouped` below.
    @ViewBuilder
    func compatInsetGroupedList() -> some View {
        if #available(iOS 16.0, *) {
            self
        } else {
            self.listStyle(.insetGrouped)
        }
    }
}
