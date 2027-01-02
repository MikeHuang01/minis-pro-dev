import SwiftUI

/// WorkBuddy directory benefits are presentation-only and expire without a catalog refresh.
@MainActor struct R32BuddyBadgePills: View {
    let badges: [R32BuddyBadge]?

    init(model: LLMModel) {
        badges = model.workBuddyBadges
    }

    init(badges: [R32BuddyBadge]?) {
        self.badges = badges
    }

    var body: some View {
        Group {
            if let badges, !badges.isEmpty {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    let labels = R32BuddyBadge.activeLabels(badges, now: context.date)
                    HStack(spacing: 4) {
                        ForEach(labels, id: \.self) { label in
                            Text(label)
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(tint(for: label))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(tint(for: label).opacity(0.12))
                                .clipShape(Capsule())
                                .accessibilityLabel(label)
                        }
                    }
                }
            }
        }
    }

    private func tint(for label: String) -> Color {
        switch label {
        case "免费", "限时免费": return .green
        case "限时折扣": return .orange
        case "Pro Only": return .purple
        default: return .secondary
        }
    }
}

@MainActor struct R30HiddenModelsToggle: View {
    let count: Int
    @Binding var expanded: Bool

    var body: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.18)) {
                expanded.toggle()
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: CompatSymbol.resolve("eye.slash"))
                    .font(.subheadline)
                    .frame(minWidth: 30)
                    .foregroundColor(.secondary)
                Text(String(format: AppLocalized("Hidden models (%d)"), count))
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                Spacer(minLength: 0)
                Image(systemName: CompatSymbol.resolve(expanded ? "chevron.up" : "chevron.down"))
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 20)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets())
        .accessibilityIdentifier("provider-hidden-models-toggle")
        .accessibilityValue("\(count)")
    }
}

/// Both provider screens use the same controls. A catalog-only model has no saved entry to delete.
@MainActor struct R30ModelRow: View {
    let model: LLMModel
    let entry: ModelEntry?
    var catalogRegion: R25Region? = nil
    @ScaledMetric(relativeTo: .caption2) private var benefitWidth: CGFloat = 62
    @ScaledMetric(relativeTo: .caption2) private var rateWidth: CGFloat = 39
    @ObservedObject private var buddyDirectory = R28RegionRefresh.shared
    let edit: () -> Void
    let toggleVisibility: () -> Void
    let delete: (ModelEntry) -> Void

    init(model: LLMModel, entry: ModelEntry?, catalogRegion: R25Region? = nil,
         edit: @escaping () -> Void, toggleVisibility: @escaping () -> Void,
         delete: @escaping (ModelEntry) -> Void) {
        self.model = model
        self.entry = entry
        self.catalogRegion = catalogRegion
        self.edit = edit
        self.toggleVisibility = toggleVisibility
        self.delete = delete
    }

    // Presentation only: keep the original model and structured zero-rate flag intact.
    private var title: (name: String, rate: String?) {
        let name = entry?.baseModel.displayName ?? model.displayName
        let regional = entry.map { R26Pool.region($0.providerInstanceId) != nil } ?? (model.subscriptionZeroRate != nil)
        guard regional,
              let divider = name.range(of: " · ", options: .backwards), divider.lowerBound != name.startIndex else { return (model.displayName, nil) }
        let rate = String(name[divider.upperBound...])
        guard rate.range(of: #"^[xX×]?[0-9]+(?:[.][0-9]+)?$"#, options: .regularExpression) != nil else { return (model.displayName, nil) }
        return (model.displayName == name ? String(name[..<divider.lowerBound]) : model.displayName, rate)
    }

    var body: some View {
        let isHidden = entry?.isHidden ?? true
        let title = self.title
        HStack(spacing: 8) {
            Button {
                edit()
            } label: {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 5) {
                            Text(verbatim: title.name)
                                .font(.subheadline)
                                .foregroundColor(isHidden || entry?.isUnavailableFromProvider == true ? .secondary : .primary)
                            modalityIcons(for: model)
                            if catalogRegion != nil {
                                Spacer(minLength: 0)
                                R32BuddyBadgePills(badges: effectiveWorkBuddyBadges)
                                    .lineLimit(1).minimumScaleFactor(0.8)
                                    .frame(width: min(benefitWidth, 96), alignment: .center)
                            }
                        }
                        HStack(spacing: 4) {
                            Text(verbatim: model.id)
                                .font(.caption2)
                                .foregroundColor(Color(UIColor.tertiaryLabel))
                            if entry?.isCustom == true {
                                Text(AppLocalized("Custom"))
                                    .font(.caption2.weight(.medium))
                                    .foregroundColor(.orange)
                            }
                            // [T-model-absence-grace] The provider stopped listing this
                            // model. The entry (and its overrides) is kept for the grace
                            // window; explain its secondary styling without removing it.
                            if entry?.isUnavailableFromProvider == true {
                                Text(AppLocalized("Not listed by provider"))
                                    .font(.caption2.weight(.medium))
                                    .foregroundColor(.orange)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    VStack(alignment: .trailing, spacing: 2) {
                        if let rate = title.rate {
                            Text(verbatim: rate).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        Image(systemName: CompatSymbol.resolve("chevron.right"))
                            .font(.caption.weight(.semibold))
                            .foregroundColor(Color(UIColor.tertiaryLabel))
                    }
                    .frame(width: catalogRegion == nil ? nil : min(rateWidth, 72), alignment: .trailing)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .accessibilityLabel(String(format: AppLocalized("Edit Model: %@"), model.displayName))

            Button {
                toggleVisibility()
            } label: {
                Image(systemName: CompatSymbol.resolve(isHidden ? "eye.slash" : "eye"))
                    .font(.caption)
                    .foregroundColor(isHidden ? Color(UIColor.tertiaryLabel) : .accentColor)
                    .frame(minWidth: 32, minHeight: 32)
                    .contentShape(Rectangle())
            }.buttonStyle(.plain)
            .accessibilityLabel(AppLocalized(isHidden ? "Show model" : "Hide model"))
            .accessibilityIdentifier("provider-model-visibility-\(entry?.id ?? model.id)")

            if let entry {
                Button {
                    delete(entry)
                } label: {
                    Image(systemName: CompatSymbol.resolve("trash"))
                        .font(.caption)
                        .foregroundColor(.red)
                        .frame(minWidth: 32, minHeight: 32)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
                .accessibilityLabel(String(format: AppLocalized("Delete Model: %@"), entry.model.displayName))
            } else if catalogRegion != nil {
                // Keep the same trailing action slot for unsaved hidden catalog rows.
                Color.clear.frame(width: 32, height: 1).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .padding(.leading, 20)
        .padding(.trailing, 12)
        .listRowInsets(EdgeInsets())
    }

    private var effectiveWorkBuddyBadges: [R32BuddyBadge]? {
        guard let region = catalogRegion else { return nil }
        return buddyDirectory.cachedBuddyBadges(modelID: model.id, region: region)
    }

    private func modalityIcons(for model: LLMModel) -> some View {
        let modality = model.modalityOverride ?? model.capabilities.supportedModalities
        // [T-ios-model-capability-output-tags] The list only
        // rendered INPUT modalities (image/pdf/audio/video _input) — output
        // modalities were never iterated, so a generator like gpt-image-2
        // (image_output) or an audio_output model showed no capability badge.
        // Render both directions. Output badges use a "generate"-style glyph
        // (arrow.up.* / *.badge.plus) + tint so they read distinctly from the
        // muted input badges. Accessibility labels are localized.
        return HStack(spacing: 3) {
            // Input modalities (muted/secondary).
            if modality.contains(.imageInput) {
                Image(systemName: CompatSymbol.resolve("photo"))
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .accessibilityLabel(LKey("Image input"))
            }
            if modality.contains(.pdfInput) {
                Image(systemName: CompatSymbol.resolve("doc"))
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .accessibilityLabel(LKey("PDF input"))
            }
            if modality.contains(.audioInput) {
                Image(systemName: CompatSymbol.resolve("waveform"))
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .accessibilityLabel(LKey("Audio input"))
            }
            if modality.contains(.videoInput) {
                Image(systemName: CompatSymbol.resolve("video"))
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .accessibilityLabel(LKey("Video input"))
            }
            // Output modalities (tinted, generate-style glyphs).
            if modality.contains(.imageOutput) {
                Image(systemName: CompatSymbol.resolve("photo.badge.plus"))
                    .font(.caption2)
                    .foregroundColor(.accentColor)
                    .accessibilityLabel(LKey("Image output"))
            }
            if modality.contains(.audioOutput) {
                Image(systemName: CompatSymbol.resolve("speaker.wave.2"))
                    .font(.caption2)
                    .foregroundColor(.accentColor)
                    .accessibilityLabel(LKey("Audio output"))
            }
            if modality.contains(.videoOutput) {
                Image(systemName: CompatSymbol.resolve("video.badge.plus"))
                    .font(.caption2)
                    .foregroundColor(.accentColor)
                    .accessibilityLabel(LKey("Video output"))
            }
        }
    }
}
