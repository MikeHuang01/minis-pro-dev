//
//  Compat14UI.swift
//  Source-compatible aliases for iOS 15/16 SwiftUI view modifiers and UIKit
//  bridges.
//
//  The app deploys to iOS 16.0 (AgentWidget 16.2). Every iOS 14-only fallback
//  behind `#available(iOS 15/16.0, *)` has been removed; call sites keep the
//  `compat...` spelling and reach the native API directly.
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

    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.trigger() } label: { configuration.label }
            .buttonStyle(.bordered)
            .tint(tint)
    }
}

struct Compat14BorderedProminentButtonStyle: PrimitiveButtonStyle {
    var tint: Color? = nil

    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.trigger() } label: { configuration.label }
            .buttonStyle(.borderedProminent)
            .tint(tint)
    }
}

// MARK: - .background(_:in:) — iOS 15
//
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

    /// Material overload (`CompatMaterial` renders the native material).
    func compatBackground<S: Shape>(_ bar: CompatMaterial, in shape: S) -> some View {
        self.background(bar.clipShape(shape))
    }
}

// MARK: - .safeAreaInset(edge:...) — iOS 15

/// `VerticalEdge` mirror used by the compat call shape.
enum Compat14VerticalEdge {
    case top, bottom

    var native: VerticalEdge {
        switch self {
        case .top: return .top
        case .bottom: return .bottom
        }
    }
}

// MARK: - Visibility (maps to SwiftUI.Visibility on iOS 15+)

enum Compat14Visibility: Equatable {
    case automatic, visible, hidden
}

extension View {
    func compatSafeAreaInset<S: View>(edge: Compat14VerticalEdge = .bottom,
                                      spacing: CGFloat = 0,
                                      @ViewBuilder content: () -> S) -> some View {
        self.safeAreaInset(edge: edge.native, spacing: spacing, content: content)
    }
}

// MARK: - .refreshable — iOS 15

extension View {
    func compatRefreshable(action: @escaping () async -> Void) -> some View {
        self.refreshable { await action() }
    }
}

// MARK: - .task {} / .task(id:) — iOS 15

extension View {
    func compatTask(priority: TaskPriority = .userInitiated,
                    _ action: @escaping @Sendable () async -> Void) -> some View {
        self.task(priority: priority) { await action() }
    }

    func compatTask<ID: Equatable>(id: ID,
                                   priority: TaskPriority = .userInitiated,
                                   _ action: @escaping @Sendable () async -> Void) -> some View {
        self.task(id: id, priority: priority) { await action() }
    }
}

// MARK: - TimelineView — iOS 15
//
// Call sites keep the compat schedule spelling; the body now forwards directly
// to SwiftUI's TimelineView (the 30 Hz Timer fallback is gone).

struct Compat14TimelineContext {
    let date: Date
}

struct Compat14TimelineSchedule {
    enum Kind {
        case animation
        case periodic(from: Date, by: TimeInterval)
    }
    let kind: Kind

    static var animation: Compat14TimelineSchedule { .init(kind: .animation) }
    static func periodic(from date: Date, by interval: TimeInterval) -> Compat14TimelineSchedule {
        .init(kind: .periodic(from: date, by: max(0.01, interval)))
    }
}

struct Compat14TimelineView<Content: View>: View {
    let schedule: Compat14TimelineSchedule
    let content: (Compat14TimelineContext) -> Content

    init(_ schedule: Compat14TimelineSchedule,
         @ViewBuilder content: @escaping (Compat14TimelineContext) -> Content) {
        self.schedule = schedule
        self.content = content
    }

    @ViewBuilder
    var body: some View {
        switch schedule.kind {
        case .animation:
            TimelineView(.animation) { context in
                content(Compat14TimelineContext(date: context.date))
            }
        case .periodic(let from, let by):
            TimelineView(.periodic(from: from, by: by)) { context in
                content(Compat14TimelineContext(date: context.date))
            }
        }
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

enum Compat14VerticalEdgeSet { case all, top, bottom }

extension Compat14VerticalEdgeSet {
    var native: VerticalEdge.Set {
        switch self {
        case .all: return .all
        case .top: return .top
        case .bottom: return .bottom
        }
    }
}

extension View {
    func compatListRowSeparator(_ visibility: Compat14Visibility,
                                edges: Compat14VerticalEdgeSet = .all) -> some View {
        self.listRowSeparator(visibility.nativeVisibility, edges: edges.native)
    }

    func compatListRowSeparatorTint(_ color: Color?,
                                    edges: Compat14VerticalEdgeSet = .all) -> some View {
        self.listRowSeparatorTint(color, edges: edges.native)
    }
}

// MARK: - .textSelection(.enabled) — iOS 15 (source-compatible spelling)
//
enum Compat14TextSelectability { case enabled, disabled }

extension View {
    @ViewBuilder
    func compatTextSelection(_ selectability: Compat14TextSelectability) -> some View {
        switch selectability {
        case .enabled: self.textSelection(.enabled)
        case .disabled: self.textSelection(.disabled)
        }
    }
}

// MARK: - .scrollContentBackground — iOS 16

enum Compat14ScrollContentBackground { case automatic, hidden, visible }

extension View {
    @ViewBuilder
    func compat14ScrollContentBackground(_ visibility: Compat14ScrollContentBackground) -> some View {
        switch visibility {
        case .automatic: self.scrollContentBackground(.automatic)
        case .hidden: self.scrollContentBackground(.hidden)
        case .visible: self.scrollContentBackground(.visible)
        }
    }
}

// MARK: - Keyboard / presentation modifiers introduced in iOS 15/16
//
// The parameter types keep the SDK's case spellings; the modifiers forward
// directly to the native APIs.

enum Compat14SubmitLabel {
    case done, go, send, join, route, search, next
    case `return`, `continue`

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
    /// `.onSubmit { }` (iOS 15).
    func compat14OnSubmit(_ action: @escaping () -> Void) -> some View {
        self.onSubmit(action)
    }

    /// `.submitLabel(_:)` (iOS 15).
    func compat14SubmitLabel(_ label: Compat14SubmitLabel) -> some View {
        self.submitLabel(label.native)
    }

    /// `.textInputAutocapitalization(_:)` (iOS 15).
    func compat14TextInputAutocapitalization(_ style: Compat14TextInputAutocapitalization) -> some View {
        self.textInputAutocapitalization(style.native)
    }

    /// `.textInputAutocapitalization(nil)` spelling.
    func compat14TextInputAutocapitalization(_ style: Compat14TextInputAutocapitalization?) -> some View {
        self.textInputAutocapitalization(style?.native)
    }

    /// `.interactiveDismissDisabled(_:)` (iOS 15).
    func compat14InteractiveDismissDisabled(_ disabled: Bool = true) -> some View {
        self.interactiveDismissDisabled(disabled)
    }

    /// `.dynamicTypeSize(_:)` (iOS 15).
    func compat14DynamicTypeSize(_ size: Compat14DynamicTypeSize) -> some View {
        self.dynamicTypeSize(size.native)
    }

    /// `.contentTransition(_:)` (iOS 16).
    func compat14ContentTransition(_ transition: Compat14ContentTransition) -> some View {
        self.contentTransition(transition.native)
    }
}

// MARK: - Programmatic (path-driven) navigation — iOS 16
//
// The path element type is generic, so call sites keep their concrete element
// (`String` session ids in ContentView, `SettingsDestination` in the settings
// sheet) and no `AnyHashable` erasure is needed.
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
        NavigationStack(path: $path) {
            content()
                .navigationDestination(for: Element.self) { destination($0) }
        }
    }
}


// MARK: - Button roles (call sites spell the compat mirror)

enum CompatButtonRole {
    case `default`
    case cancel
    case destructive
}

// MARK: - Horizontal edge (call sites write `.leading`/`.trailing`)

enum CompatHorizontalEdge {
    case leading, trailing

    var native: HorizontalEdge {
        switch self {
        case .leading: return .leading
        case .trailing: return .trailing
        }
    }
}

// MARK: - Swipe actions
//
// Call sites describe their actions as data instead of Views; the wrapper
// turns each one into the native `.swipeActions` button.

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

    var buttonRole: ButtonRole? {
        switch role {
        case .destructive: return .destructive
        case .cancel: return .cancel
        case .default: return nil
        }
    }

    /// The exact `Button` SwiftUI's `.swipeActions` expects on iOS 15+.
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
    /// `.swipeActions` — native SwiftUI.
    func compatSwipeActions(edge: CompatHorizontalEdge = .trailing,
                            allowsFullSwipe: Bool = true,
                            @CompatSwipeActionsBuilder actions: @escaping () -> [CompatSwipeAction]) -> some View {
        self.swipeActions(edge: edge.native, allowsFullSwipe: allowsFullSwipe) {
            ForEach(actions()) { action in
                action.nativeButton
            }
        }
    }
}

// MARK: - Alert / confirmation dialog
//
// The call site describes buttons as data; the wrapper turns each one into the
// native SwiftUI `.alert` / `.confirmationDialog` button.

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

}

/// A `TextField` inside an alert (the app uses these for rename/duplicate
/// prompts). Native SwiftUI supports `TextField` in alert actions.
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
    /// `.alert(_:isPresented:actions:message:)`.
    func compatAlert(_ title: String,
                     isPresented: Binding<Bool>,
                     message: String? = nil,
                     @CompatAlertBuilder actions: @escaping () -> [CompatAlertElement]) -> some View {
        self.alert(title, isPresented: isPresented) {
            ForEach(actions()) { element in
                element.nativeElement
            }
        } message: {
            if let message {
                Text(message)
            }
        }
    }

    /// `.alert(_:isPresented:presenting:actions:message:)`.
    func compatAlert<T>(_ title: String,
                        isPresented: Binding<Bool>,
                        presenting data: T?,
                        message: ((T) -> String)? = nil,
                        @CompatAlertBuilder actions: @escaping (T) -> [CompatAlertElement]) -> some View {
        self.alert(title, isPresented: isPresented, presenting: data) { value in
            ForEach(actions(value)) { element in
                element.nativeElement
            }
        } message: { value in
            if let message {
                Text(message(value))
            }
        }
    }

    /// `.confirmationDialog(_:isPresented:titleVisibility:actions:message:)`.
    func compatConfirmationDialog(_ title: String,
                                  isPresented: Binding<Bool>,
                                  titleVisibility: Compat14Visibility = .automatic,
                                  message: String? = nil,
                                  @CompatAlertBuilder actions: @escaping () -> [CompatAlertElement]) -> some View {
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
    }

    /// `.confirmationDialog(_:isPresented:titleVisibility:presenting:actions:message:)`.
    func compatConfirmationDialog<T>(_ title: String,
                                     isPresented: Binding<Bool>,
                                     titleVisibility: Compat14Visibility = .automatic,
                                     presenting data: T?,
                                     message: ((T) -> String)? = nil,
                                     @CompatAlertBuilder actions: @escaping (T) -> [CompatAlertElement]) -> some View {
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
    }
}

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

// MARK: - .searchable
//
// `compatSearchable` forwards to the native modifier. `Compat14SearchBar` is
// retained as the direct UISearchBar bridge used by EnvironmentVariablesView's
// fixed in-page search row.

enum CompatSearchDisplayMode {
    case automatic, always, never
}

enum CompatSearchPlacement {
    case automatic
    case navigationBarDrawer(displayMode: CompatSearchDisplayMode)
    case toolbar
    case sidebar
}

extension CompatSearchPlacement {
    var nativePlacement: SearchFieldPlacement {
        switch self {
        case .automatic:
            return .automatic
        case .navigationBarDrawer(let mode):
            switch mode {
            case .automatic: return .navigationBarDrawer(displayMode: .automatic)
            case .always: return .navigationBarDrawer(displayMode: .always)
            // No public `.never` display mode: `.automatic` lets the drawer collapse.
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
    /// `.searchable(text:placement:prompt:)` — native iOS 15.
    func compatSearchable(text: Binding<String>,
                          placement: CompatSearchPlacement = .automatic,
                          prompt: String = "") -> some View {
        self.searchable(text: text, placement: placement.nativePlacement, prompt: prompt)
    }
}

/// `UISearchBar` bridge for a fixed in-page search row.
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

/// `.ultraThinMaterial` and friends, forwarded to native `Material`.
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
        Rectangle()
            .fill(kind.nativeMaterial)
    }
}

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

// MARK: - .foregroundStyle / .tint

extension View {
    /// Plain colour: `.foregroundStyle` (iOS 15).
    func compatForegroundStyle(_ color: Color) -> some View {
        self.foregroundStyle(color)
    }

    /// Gradient / material foreground (iOS 15).
    func compatForegroundStyle<S: ShapeStyle & View>(_ style: S) -> some View {
        self.foregroundStyle(style)
    }

    /// Two-tone SF Symbol (`.symbolRenderingMode(.palette)`) — iOS 15.
    func compatForegroundPalette(_ primary: Color, _ secondary: Color) -> some View {
        self.symbolRenderingMode(.palette)
            .foregroundStyle(primary, secondary)
    }

    /// `.tint` — native from iOS 15.
    func compatTint(_ color: Color) -> some View {
        self.tint(color)
    }
}

// MARK: - shape.fill(material)

extension Shape {
    /// `shape.fill(material)` — `CompatMaterial` is a View, so it clips the shape.
    func compatFill(_ material: CompatMaterial) -> some View {
        material.clipShape(self)
    }
}

// MARK: - toolbarBackground(material:for:)

extension View {
    /// `toolbarBackground(_:for:)` with a `CompatMaterial` (iOS 16).
    func compatToolbarMaterialBackground(_ material: CompatMaterial,
                                        for placement: CompatToolbarPlacement) -> some View {
        self.toolbarBackground(material.kind.nativeMaterial, for: placement.native)
    }
}

// MARK: - UIHostingConfiguration — iOS 16

/// Native `UIHostingConfiguration` with the app's zero-min-size / zero-margin
/// call shape. Returned as `any UIContentConfiguration` for the cell API.
func compatHostingConfiguration<Content: View>(
    @ViewBuilder content: @escaping () -> Content
) -> any UIContentConfiguration {
    UIHostingConfiguration { content() }
        .minSize(width: 0, height: 0)
        .margins(.all, 0)
}

// MARK: - UICollectionView.reconfigureItems(at:) — iOS 15

extension UICollectionView {
    /// `reconfigureItems(at:)` — update in place, no insert/delete animation.
    func compatReconfigureItems(at indexPaths: [IndexPath]) {
        guard !indexPaths.isEmpty else { return }
        reconfigureItems(at: indexPaths)
    }
}

// MARK: - NSDiffableDataSourceSnapshot.reconfigureItems(_:) — iOS 15

extension NSDiffableDataSourceSnapshot {
    /// `reconfigureItems(_:)` — re-run the cell provider without a structural diff.
    mutating func compatReconfigureItems(_ identifiers: [ItemIdentifierType]) {
        guard !identifiers.isEmpty else { return }
        reconfigureItems(identifiers)
    }
}

// MARK: - SF Symbols across OS versions [T-compat-sf-symbols]
//
// The UI was written against the iOS 26 symbol set. A name the running OS does
// not have renders as NOTHING — no error, just an empty circle or a missing
// glyph (Settings: Model Groups, Token Usage, Skills, Memory, …).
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
        // Keep the database-style telemetry glyph legible on older symbol sets.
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
        guard let host = Self.topMost(from: root) else {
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

    /// Top-most presented controller for UIKit presentation on iOS 16+.
    private static func topMost(from base: UIViewController?) -> UIViewController? {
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

// MARK: - [T-legacy-list-style] Inset-grouped List call shape

extension View {
    /// A sectioned `List` already defaults to the inset-grouped look on iOS 16+;
    /// call sites keep this spelling as a no-op.
    func compatInsetGroupedList() -> some View {
        self
    }
}
