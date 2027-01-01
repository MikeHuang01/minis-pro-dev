import Foundation

/// A display-only snapshot. Assignments and prompt invalidation stay in the existing session selector.
struct R31SoulMenu: Equatable {
    struct Option: Equatable, Identifiable {
        let id: String
        let name: String
    }

    struct Catalog: Equatable {
        let library: SoulPersonalityLibrary?
        let primaryName: String
        let fallback: String

        @MainActor static func load() -> Self {
            Self(library: try? SoulPersonalityLibrary.load(),
                 primaryName: SoulStore.displayName(for: SoulStore.cachedMetadata.name),
                 fallback: R29soul41SessionSelection.defaultID)
        }
    }

    let owner: SessionHandle
    let generation: UInt64
    let scope: String
    let selected: Option
    let options: [Option]
    let canChange: Bool

    var title: String { R29soul41Text("人格 · \(selected.name)", "Personality · \(selected.name)") }

    @MainActor
    init(vm: AIChatViewModel, catalog: Catalog?) {
        self.init(owner: vm.r20SessionHandle, generation: vm.sessionGeneration, scope: vm.memoryScopeID,
                  requested: vm.r29soul41RequestedSoul, fallback: catalog?.fallback ?? SoulPersonalityLibrary.primary,
                  primaryName: catalog?.primaryName ?? SoulStore.displayName(for: SoulStore.cachedMetadata.name),
                  library: catalog?.library, canChange: vm.r29soul41CanChangeSessionSoul)
    }

    init(owner: SessionHandle, generation: UInt64, scope: String, requested: String?, fallback: String,
         primaryName: String, library: SoulPersonalityLibrary?, canChange: Bool) {
        self.owner = owner
        self.generation = generation
        self.scope = scope
        let primary = Option(id: SoulPersonalityLibrary.primary,
                             name: primaryName)
        let legacy = Option(id: SoulPersonalityLibrary.legacySelectionID,
                            name: R29soul41Text("所有已启用人格", "All enabled personalities"))
        let additional = library?.additional.filter { $0.enabled }
            .map { Option(id: $0.selectionID, name: $0.displayName) } ?? []
        options = [primary] + additional + [legacy]
        let resolved = library?.resolvedSelection(requested, fallback: fallback)
        selected = requested == nil || requested == legacy.id ? legacy
            : (additional.first { $0.id == resolved } ?? primary)
        self.canChange = library != nil && canChange
    }
}

enum R31CallMenuState: Equatable {
    case hidden, disabled, enabled(SessionHandle)

    init(owner: SessionHandle?, hasDraft: Bool, editing: Bool, recording: Bool) {
        guard let owner else { self = .hidden; return }
        self = hasDraft || editing || recording ? .disabled : .enabled(owner)
    }

    var enabledOwner: SessionHandle? {
        guard case let .enabled(owner) = self else { return nil }
        return owner
    }
}

struct R31CallPresentation: Identifiable {
    let owner: SessionHandle
    var id: SessionHandle { owner }
}
