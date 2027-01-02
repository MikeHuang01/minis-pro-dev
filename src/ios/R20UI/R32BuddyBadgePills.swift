import SwiftUI

/// WorkBuddy directory benefits are presentation-only and expire without a catalog refresh.
@MainActor struct R32BuddyBadgePills: View {
    let badges: [R32BuddyBadge]?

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
