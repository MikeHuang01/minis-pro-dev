import SwiftUI

/// Stored independently of the chat session’s binding and default model.
enum R31CompactionSource: Equatable, RawRepresentable {
    static let key = "agent.compaction.modelSource"
    case follow, entry(String), group(String)

    init?(rawValue: String) {
        if rawValue == "follow" { self = .follow; return }
        let parts = rawValue.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[1].isEmpty else { return nil }
        switch parts[0] {
        case "entry": self = .entry(String(parts[1]))
        case "group": self = .group(String(parts[1]))
        default: return nil
        }
    }

    var rawValue: String {
        switch self {
        case .follow: return "follow"
        case .entry(let id): return "entry:" + id
        case .group(let id): return "group:" + id
        }
    }

    private var entryId: String? { if case .entry(let id) = self { return id }; return nil }
    private var groupId: String? { if case .group(let id) = self { return id }; return nil }

    @MainActor
    static func pickerConfig(current: Self?, candidate: @escaping (ModelEntry) -> Bool,
                             select: @escaping @MainActor (Self) -> Void) -> ModelPickerConfig {
        ModelPickerConfig(
            title: LocalizedStringKey(R20UIStrings.text("压缩模型", "Compaction Model")),
            purpose: .compaction,
            conversationGroupsOnly: true,
            candidateFilter: candidate,
            isDisabled: { !candidate($0) },
            dismissOnSelect: false,
            showsCurrentModelLocator: true,
            currentEntryId: { current?.entryId },
            currentGroupId: { current?.groupId },
            onSelect: { select(.entry($0.id)) },
            onSelectGroup: { select(.group($0.id)) },
            onSelectInGroup: { _, group in select(.group(group.id)) }
        )
    }

    /// Same configured-provider eligibility as the previous compaction menu.
    @MainActor
    static func isCandidate(_ entry: ModelEntry, store: ProviderConfigStore) -> Bool {
        guard !entry.isHidden, !entry.isUnavailableFromProvider,
              let instance = store.instance(for: entry.providerInstanceId), instance.isEnabled else { return false }
        return R26Pool.region(instance.id) != nil || instance.hasAnyCredential
    }
}

struct R31CompactionPicker: View {
    @Binding var source: String
    @ObservedObject private var store = ProviderConfigStore.shared

    var body: some View {
        UnifiedModelPicker(config: R31CompactionSource.pickerConfig(
            current: R31CompactionSource(rawValue: source),
            candidate: { R31CompactionSource.isCandidate($0, store: store) },
            select: { source = $0.rawValue }))
    }
}

/// Deliberately no quota watch, detail refresh or network action on this page.
struct R31CompactionBalanceBadge: View {
    let instanceId: String
    @ObservedObject private var quota = QuotaStore.shared

    var body: some View {
        if let head = quota.headline(instanceId: instanceId),
           let text = QuotaPickerHintRules.headerText(pool: head.pool, status: head.status) {
            let level = quota.subjectLevel(instanceId: instanceId)
            let tone = QuotaToneRules.pillTone(head.status)
            Text(verbatim: text)
                .font(.caption2.weight(.medium).monospacedDigit())
                .foregroundColor(QuotaTagStyle.foreground(level, normal: tone.color))
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(QuotaTagStyle.background(level), in: Capsule())
                .lineLimit(1)
                .textCase(nil)
                .accessibilityLabel(Text(String(format: AppLocalized("Account quota: %@"), text)))
        }
    }
}

enum R31CompactionRangePercent {
    static let custom = -1

    static func normalized(_ percent: Int) -> Int {
        (1...99).contains(percent) ? percent : 0
    }

    static func edited(_ text: String) -> Int? {
        guard let value = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              normalized(value) != 0 else { return nil }
        return value
    }

    static func choices(current: Int) -> [Int] {
        let presets = Array(stride(from: 10, through: 90, by: 10))
        let current = normalized(current)
        return current > 0 && !presets.contains(current) ? (presets + [current]).sorted() : presets
    }
}
