import SwiftUI

/// Onboarding step 2: pick one or more models from all configured providers and create a "Default Models" group.
struct OnboardingModelSelectionView: View {
    @ObservedObject private var store = ProviderConfigStore.shared
    @Environment(\.presentationMode) private var presentationMode

    @State private var selectedModelEntryIds: [String] = []
    @State private var searchText: String = ""

    // [T-onboarding-model-fetch-fallback] Page-owned fetch state. The store's
    // own fetch (addInstance → refreshModels) is fire-and-forget and swallows
    // errors, so this page could not tell "still loading" from "failed" and
    // showed the same spinner for both, with Next disabled, indefinitely. The
    // page now runs its own bounded fetch for any enabled instance that has no
    // visible models yet; the spinner is only shown while THAT is in flight.
    @State private var isFetching = false
    @State private var fetchError: String?
    /// Which instance the manual-add sheet targets. Presented with
    /// `.sheet(item:)` so the choice and the presentation are one value.
    @State private var manualAddTarget: ManualAddTarget?

    private struct ManualAddTarget: Identifiable {
        let instanceId: String
        var id: String { instanceId }
    }

    /// All visible model entries across all enabled instances.
    private var allEntries: [ModelEntry] {
        store.instances
            .filter(\.isEnabled)
            .flatMap { store.visibleEntries(for: $0.id) }
    }

    var body: some View {
        List {
            if allEntries.isEmpty {
                if let fetchError, !isFetching {
                    // Failed / timed out with nothing to show: say so, and give
                    // the two ways forward. Manual add reuses the same sheet the
                    // provider detail page uses, so a model added here lands in
                    // the store exactly as one added later would.
                    Section {
                        VStack(alignment: .leading, spacing: 10) {
                            Label(LKey("Could not fetch the model list automatically."), systemImage: CompatSymbol.resolve("exclamationmark.triangle"))
                                .font(.subheadline)
                            // The detail line is the provider's own error; skip it
                            // when all we have is the generic headline again.
                            if fetchError != AppLocalized("Could not fetch the model list automatically.") {
                                Text(fetchError)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            HStack(spacing: 12) {
                                Button {
                                    fetchMissingModels(explicit: true)
                                } label: {
                                    Label(LKey("Retry"), systemImage: CompatSymbol.resolve("arrow.clockwise"))
                                }
                                .buttonStyle(Compat14BorderedButtonStyle())
                                manualAddButton
                            }
                        }
                        .padding(.vertical, 4)
                    } header: {
                        Text(AppLocalized("Models"))
                    }
                } else {
                    Section {
                        HStack {
                            Spacer()
                            VStack(spacing: 8) {
                                ProgressView()
                                Text(AppLocalized("Loading models..."))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 8)
                    } header: {
                        Text(AppLocalized("Models"))
                    } footer: {
                        Text(AppLocalized("Fetching model list from your provider…"))
                    }
                }
            } else {
                // Group entries by provider instance
                let instanceIds = store.instances.filter(\.isEnabled).map(\.id)
                ForEach(instanceIds, id: \.self) { instanceId in
                    let entries = store.visibleEntries(for: instanceId).filter { entry in
                        searchText.isEmpty || entry.model.displayName.localizedCaseInsensitiveContains(searchText)
                    }
                    if !entries.isEmpty, let instance = store.instance(for: instanceId) {
                        Section {
                            ForEach(entries) { entry in
                                modelRow(entry: entry)
                            }
                        } header: {
                            Text(instance.label)
                        }
                    }
                }

            }
        }
        .compatSearchable(text: $searchText, prompt: "Filter models")
        .navigationTitle(LKey("Select Models"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .compatTopBarLeading) {
                Button(AppLocalized("Skip")) { presentationMode.wrappedValue.dismiss() }
            }
            ToolbarItem(placement: .compatTopBarTrailing) {
                Button(AppLocalized("Next")) { createGroupAndDismiss() }
                    .disabled(selectedModelEntryIds.isEmpty)
            }
        }
        .sheet(item: $manualAddTarget) { target in
            AddCustomModelSheet(instanceId: target.instanceId)
        }
        .onAppear { fetchMissingModels() }
    }

    /// One button when a single provider is enabled; a menu of providers when
    /// several are, since a custom model must belong to exactly one instance.
    @ViewBuilder
    private var manualAddButton: some View {
        let targets = store.instances.filter(\.isEnabled)
        if targets.count == 1, let only = targets.first {
            Button {
                manualAddTarget = ManualAddTarget(instanceId: only.id)
            } label: {
                Label(LKey("Add Model Manually"), systemImage: CompatSymbol.resolve("plus"))
            }
            .buttonStyle(Compat14BorderedButtonStyle())
        } else if !targets.isEmpty {
            Menu {
                ForEach(targets) { inst in
                    Button(inst.label) { manualAddTarget = ManualAddTarget(instanceId: inst.id) }
                }
            } label: {
                Label(LKey("Add Model Manually"), systemImage: CompatSymbol.resolve("plus"))
            }
            .buttonStyle(Compat14BorderedButtonStyle())
        }
    }

    // MARK: - Fetch

    /// Fetch models for every enabled instance that has none yet, bounded by a
    /// page-level timeout so an upstream that never answers cannot pin the
    /// spinner. No-op while a fetch is already running or once anything is
    /// listed — the normal path (store fetch succeeded before this page
    /// appeared) is untouched.
    private func fetchMissingModels(explicit: Bool = false) {
        guard allEntries.isEmpty, !isFetching else { return }
        let empty = store.instances.filter { $0.isEnabled && store.visibleEntries(for: $0.id).isEmpty }
        let targets = empty.filter { explicit || !ProviderConfigStore.discoveryDeferred($0.id) }
        if !explicit && targets.isEmpty && !empty.isEmpty {
            fetchError = R20UIStrings.text("已保存服务商。点重试获取模型目录，或手动添加模型。", "Providers saved. Tap Retry to fetch their catalogs or add a model manually.")
            return
        }
        if explicit {
            for target in targets { ProviderConfigStore.setDiscoveryDeferred(false, for: target.id) }
        }
        guard !targets.isEmpty else {
            // Nothing to fetch and nothing listed (every provider disabled):
            // a spinner would never end, so show the failure state straight
            // away. The manual-add button hides itself when no instance is
            // enabled, leaving Skip as the way out.
            fetchError = AppLocalized("Could not fetch the model list automatically.")
            return
        }
        isFetching = true
        fetchError = nil
        Task { @MainActor in
            defer { isFetching = false }
            var errors: [String] = []
            do {
                errors = try await OnboardingModelFetch.withTimeout(seconds: OnboardingModelFetch.timeoutSeconds) {
                    await withTaskGroup(of: String?.self, returning: [String].self) { group in
                        for inst in targets {
                            group.addTask {
                                do {
                                    let result = try await ProviderConfigStore.fetchModelsWithFallback(inst, forceRefresh: true)
                                    await ProviderConfigStore.shared.replaceEntries(for: inst.id, models: result.models)
                                    return nil
                                } catch {
                                    return error.localizedDescription
                                }
                            }
                        }
                        var collected: [String] = []
                        for await e in group { if let e { collected.append(e) } }
                        return collected
                    }
                }
            } catch {
                errors = [error.localizedDescription]
            }
            // Only an EMPTY page is a failure the user has to act on; a partial
            // result (one of two providers answered) simply shows what arrived.
            if allEntries.isEmpty {
                fetchError = errors.first ?? AppLocalized("Could not fetch the model list automatically.")
            }
        }
    }

    @ViewBuilder
    private func modelRow(entry: ModelEntry) -> some View {
        let selectionIndex = selectedModelEntryIds.firstIndex(of: entry.id)
        let isSelected = selectionIndex != nil

        Button {
            if let idx = selectionIndex {
                selectedModelEntryIds.remove(at: idx)
            } else {
                selectedModelEntryIds.append(entry.id)
            }
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(isSelected ? Color.accentColor : Color(UIColor.tertiarySystemFill))
                        .frame(width: 26, height: 26)
                    if isSelected, let idx = selectionIndex {
                        Text("\(idx + 1)")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.white)
                    }
                }
                Text(entry.model.displayName)
                    .font(.body)
                    .foregroundColor(Color(UIColor.label))
                Spacer()
            }
        }
    }

    private func createGroupAndDismiss() {
        let group = ModelGroup(
            name: "Default Models",
            memberEntryIds: selectedModelEntryIds,
            strategy: .fallback
        )
        store.addGroup(group)
        if store.defaultPrimaryGroupId == nil {
            store.defaultPrimaryGroupId = group.id
        }
        presentationMode.wrappedValue.dismiss()
    }
}

// MARK: - Bounded fetch  [T-onboarding-model-fetch-fallback]

/// The timeout race behind the onboarding fetch, kept as a free-standing pure
/// helper so it is testable without the view or the store.
enum OnboardingModelFetch {
    /// Long enough for a slow /v1/models plus the models.dev fallback, short
    /// enough that a hung upstream stops looking like a frozen screen.
    static let timeoutSeconds: TimeInterval = 20

    struct TimeoutError: LocalizedError, Equatable {
        let seconds: TimeInterval
        var errorDescription: String? {
            AppLocalized("Timed out after \(Int(seconds)) seconds.")
        }
    }

    /// Runs `operation`, throwing `TimeoutError` if it has not finished within
    /// `seconds`. The loser is cancelled, cooperatively: a fetch that does not
    /// check for cancellation may still complete later, in which case its
    /// models simply appear and the error state clears itself (the failed
    /// section is only rendered while `allEntries` is empty).
    static func withTimeout<T: Sendable>(
        seconds: TimeInterval,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw TimeoutError(seconds: seconds)
            }
            // First to finish decides; the other is cancelled on scope exit.
            let first = try await group.next()!
            group.cancelAll()
            return first
        }
    }
}
