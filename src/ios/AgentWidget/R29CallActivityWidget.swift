import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

/// Content-free lock screen and Dynamic Island presentation for voice calls.
@available(iOSApplicationExtension 16.1, *)
struct R29CallActivityWidget: Widget {
    private func t(_ zh: String, _ en: String) -> String {
        Locale.preferredLanguages.first?.hasPrefix("zh") == true ? zh : en
    }

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: R29CallActivityAttributes.self) { context in
            VStack(spacing: 8) {
                HStack(spacing: 12) {
                    Image(systemName: "waveform").font(.title2).foregroundStyle(.blue)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(t("实时通话", "Voice call")).font(.headline)
                        statusLabel(context.state.status)
                    }
                    Spacer(minLength: 8)
                    Text(context.attributes.startedAt, style: .timer)
                        .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                }
                .padding()
                .accessibilityElement(children: .combine)
                if #available(iOSApplicationExtension 17.0, *) {
                    controls(callID: context.attributes.callID, status: context.state.status)
                        .padding(.horizontal).padding(.bottom, 10)
                }
            }
            .activityBackgroundTint(Color(.secondarySystemBackground))
            .activitySystemActionForegroundColor(.primary)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { Label(t("实时通话", "Voice call"), systemImage: "waveform").font(.caption.bold()) }
                DynamicIslandExpandedRegion(.trailing) { statusLabel(context.state.status) }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 8) {
                        Text(context.attributes.startedAt, style: .timer).font(.title3.monospacedDigit()).foregroundStyle(.secondary)
                        if #available(iOSApplicationExtension 17.0, *) { controls(callID: context.attributes.callID, status: context.state.status) }
                    }
                }
            } compactLeading: {
                Image(systemName: "waveform")
            } compactTrailing: {
                Image(systemName: context.state.status == .paused ? "pause.fill" : "phone.fill").font(.caption2)
            } minimal: {
                Image(systemName: "waveform")
            }
            .keylineTint(.blue)
        }
    }

    @ViewBuilder
    @available(iOSApplicationExtension 17.0, *)
    private func controls(callID: UUID, status: R29CallActivityAttributes.ContentState.Status) -> some View {
        HStack(spacing: 18) {
            if status == .paused {
                Button(intent: R29CallControlIntent(callID: callID, action: .resume)) { Label(t("继续", "Resume"), systemImage: "play.fill") }
            } else if status == .active {
                Button(intent: R29CallControlIntent(callID: callID, action: .pause)) { Label(t("暂停", "Pause"), systemImage: "pause.fill") }
            }
            Button(intent: R29CallControlIntent(callID: callID, action: .end)) {
                Label(t("结束", "End"), systemImage: "phone.down.fill").foregroundStyle(.red)
            }
        }
        .buttonStyle(.plain).font(.caption.bold())
    }

    private func statusLabel(_ status: R29CallActivityAttributes.ContentState.Status) -> some View {
        let label: String
        switch status {
        case .connecting: label = t("连接中", "Connecting")
        case .active: label = t("通话中", "In call")
        case .paused: label = t("已暂停", "Paused")
        case .ended: label = t("已结束", "Call ended")
        case .failed: label = t("通话不可用", "Call unavailable")
        }
        return Text(label).font(.caption).foregroundStyle(.secondary)
    }
}