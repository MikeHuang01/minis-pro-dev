//
//  SessionTelemetryBar.swift
//  Minis - chat page (AIChatView)
//
//  SessionTelemetryBar: the status strip under the composer showing this
//  session's cumulative tokens, its provider-reported cache hit, how much of
//  the context window is in use, how fast output has been streaming and the
//  measured time to first token for the latest user turn.
//
//  Map of the AIChatView files: AIChatView/AIChatView.swift.
//

import SwiftUI

/// Unified metrics for the five-segment dashboard. The four decorative SF
/// Symbols and the context ring share one square box (`iconSize`) so their
/// optical heights match on device; every value/unit/percentage label shares
/// one text size so figures read as a single instrument panel rather than a
/// mixture of scales. [T-ios-composer-telemetry] ring was 20 pt with a 7 pt
/// centre digit; R12 shrinks the ring and enlarges the four symbols and the
/// centre count so all five finally sit at the same visual size.
private enum TelemetryMetrics {
    /// Square box every primary glyph is laid out in — the four SF Symbols and
    /// the context ring. This is the one dimension that keeps them equal.
    static let iconSize: CGFloat = 18
    /// Point size of the four SF Symbols. Slightly under `iconSize` so the
    /// glyph's natural ascender/descender sits centred inside the box without
    /// clipping; the ring's stroke reaches the box edge, so the two read equal.
    static let symbolPointSize: CGFloat = 15
    static let ringDiameter: CGFloat = 16
    /// One size and weight for every value/unit/percentage label (was 10 pt).
    static let textSize: CGFloat = 11
    /// Context ring stroke width.
    static let ringLineWidth: CGFloat = 1.75
    /// Compaction count inside the ring centre (was 7 pt). Clearly larger now
    /// while still fitting the ~14 pt inner diameter of an 18 pt / 2 pt ring.
    static let compactionTextSize: CGFloat = 10
}

/// [T-ios-composer-telemetry] A compact, single-row dashboard strip in the DSH
/// idiom: monospaced values with small, decorative symbols, separated by faint
/// dots and centred under the composer where a status line belongs. The strip
/// stays one row at every width; its figures scale down slightly on narrow
/// phones rather than moving to a second line or disappearing.
///
/// Deliberately dumb: it renders exactly the reading it is handed, so the
/// "which session / is this number real" decisions live in
/// `SessionTelemetry.make` (pure, tested) and not in a view body. The caller
/// only renders it when a reading exists, so an empty session shows nothing
/// instead of a row of zeroes.
///
/// Nothing here is persisted or cached: every render recomputes from the view
/// model's current session, which is what makes switching sessions replace the
/// figures instead of carrying them over.
struct SessionTelemetryBar: View {
    let telemetry: SessionTelemetry

    /// Opens the Session Token Usage sheet. Optional so the strip also works
    /// as a plain readout (previews, tests).
    var onOpenDetails: (() -> Void)?
    var credits: String? = nil

    var body: some View {
        labelled(content)
    }

    /// The strip either is a button (details reachable from the dashboard) or a
    /// readout; VoiceOver gets ONE element with a sentence either way, because
    /// four loose number fragments read as noise.
    @ViewBuilder
    private func labelled<Content: View>(_ content: Content) -> some View {
        let element = content
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: AppLocalized("Session Token Usage")))
            .accessibilityValue(Text(verbatim: spokenValue))
        if onOpenDetails == nil {
            element
        } else {
            element
                .accessibilityAddTraits(.isButton)
                .accessibilityHint(Text(verbatim: AppLocalized(
                    "Shows how this session's tokens and context were used",
                    comment: "VoiceOver hint for the composer telemetry strip")))
        }
    }

    @ViewBuilder
    private var content: some View {
        if let onOpenDetails {
            Button(action: onOpenDetails) { strip }
                .buttonStyle(.plain)
        } else {
            strip
        }
    }

    private var strip: some View {
        HStack(spacing: 0) {
            // [T-ios-composer-telemetry-speed] Centre the dashboard under the
            // composer. It used to hug the leading edge behind a trailing
            // Spacer; as a status line it belongs on the composer's own axis,
            // and the balanced Spacers keep it centred at every width.
            Spacer(minLength: 0)
            dashboard
            Spacer(minLength: 0)
        }
        .font(.system(size: TelemetryMetrics.textSize, weight: .medium, design: .monospaced))
        .lineLimit(1)
        // [T-ios-composer-telemetry-ttft] The fifth compact segment remains on
        // the same row. Give its values room to scale rather than introducing a
        // second line; even at 320 pt the abbreviated symbol/value pairs remain
        // readable at this floor.
        .minimumScaleFactor(0.7)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, credits == nil ? 20 : 6)
        .padding(.top, 1)
        .padding(.bottom, 5)
    }

    /// A single horizontal strip on iOS 14 and later. Small symbols keep the
    /// five values legible without repeating long labels; VoiceOver receives
    /// the full localized sentence from `spokenValue` instead.
    private var dashboard: some View {
        HStack(spacing: 3) {
            ForEach(segments) { segment in
                HStack(spacing: 2) {
                    if segment.separatorBefore {
                        Text(verbatim: "·")
                            .foregroundColor(ChatColors.tertiaryText.opacity(0.6))
                            .padding(.horizontal, credits == nil ? 2 : 0)
                            .accessibilityHidden(true)
                    }
                    if segment.id == "context", let context = telemetry.context {
                        ContextUsageRing(fraction: context.fraction,
                                         percent: context.percent,
                                         compactionCount: telemetry.compactionCount,
                                         tint: tint(for: context))
                    } else {
                        Image(systemName: CompatSymbol.resolve(segment.symbol))
                            .font(.system(size: TelemetryMetrics.symbolPointSize, weight: .medium))
                            .frame(width: TelemetryMetrics.iconSize,
                                   height: TelemetryMetrics.iconSize)
                            .foregroundColor(ChatColors.tertiaryText)
                            .accessibilityHidden(true)
                        Text(verbatim: segment.value)
                            .foregroundColor(segment.tint)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// Identifiable visual segment; its icon is decorative, while the separate
    /// `spokenValue` below retains the full localized labels for VoiceOver.
    private struct Segment: Identifiable {
        let id: String
        let symbol: String
        let value: String
        let tint: Color
        let separatorBefore: Bool
    }

    /// Tokens · cache · context · output · first token, in stable order. The
    /// token total is always shown when the reading exists; each other figure
    /// appears only when its measured/provider-reported value is present.
    private var segments: [Segment] {
        var parts: [Segment] = [
            Segment(id: "tokens", symbol: "cylinder.split.1x2",
                    value: SessionTelemetry.compact(telemetry.totalTokens),
                    tint: ChatColors.secondaryText, separatorBefore: false)
        ]
        if let hit = telemetry.cacheHitPercent {
            parts.append(Segment(id: "cache", symbol: "arrow.triangle.2.circlepath",
                                 value: String(format: "%.0f%%", hit),
                                 tint: ChatColors.secondaryText, separatorBefore: true))
        }
        if let context = telemetry.context {
            parts.append(Segment(id: "context", symbol: "",
                                 value: "\(context.percent)%", tint: tint(for: context),
                                 separatorBefore: true))
        }
        if let speed = telemetry.outputTokensPerSecond {
            parts.append(Segment(id: "output", symbol: "speedometer",
                                 value: Self.speed(speed), tint: ChatColors.secondaryText,
                                 separatorBefore: true))
        }
        // [T-ios-composer-telemetry-ttft] Measured value only. nil (new turn in
        // flight, failed/cancelled before output, reloaded history) omits the
        // whole segment instead of printing a fake "0ms"/"0.0s".
        if let firstToken = telemetry.firstTokenLatency {
            parts.append(Segment(id: "firstToken", symbol: "timer",
                                 value: SessionTelemetry.latency(firstToken),
                                 tint: ChatColors.secondaryText, separatorBefore: true))
        }
        if let credits {
            parts.append(Segment(id: "credits", symbol: "creditcard", value: credits,
                                 tint: ChatColors.secondaryText, separatorBefore: true))
        }
        return parts
    }

    /// "32.5 tok/s" — one decimal, the same figure and unit the usage sheet's
    /// "Output Speed" row prints, so the strip and the sheet never disagree.
    static func speed(_ value: Double) -> String {
        String(format: "%.1f tok/s", value)
    }

    /// Same pressure thresholds as the composer glow (`ContextUsage`), so the
    /// number and the light around the box agree.
    private func tint(for context: SessionTelemetry.Context) -> Color {
        if context.fraction >= ContextUsage.criticalFraction { return .red }
        if context.fraction >= ContextUsage.warningFraction { return .orange }
        return ChatColors.secondaryText
    }

    /// Full-sentence value for VoiceOver: the same figures, but readable.
    private var spokenValue: String {
        var parts: [String] = [
            String(format: AppLocalized("%@ tokens", comment: "VoiceOver: session token total"),
                   "\(telemetry.totalTokens)")
        ]
        if let hit = telemetry.cacheHitPercent {
            parts.append(String(format: AppLocalized("cache hit %@", comment: "VoiceOver: provider cache hit share"),
                                String(format: "%.0f%%", hit)))
        }
        if let context = telemetry.context {
            parts.append(String(format: AppLocalized("context %@ used", comment: "VoiceOver: context window occupancy"),
                                String(format: "%d%%", context.percent)))
        }
        parts.append(String(format: AppLocalized("compacted %d times",
                                                 comment: "VoiceOver: number of successful compactions in this session"),
                            telemetry.compactionCount))
        if let speed = telemetry.outputTokensPerSecond {
            parts.append(String(format: AppLocalized("Output %@ tok/s", comment: "VoiceOver: output streaming speed"),
                                String(format: "%.1f", speed)))
        }
        if let firstToken = telemetry.firstTokenLatency {
            parts.append(String(format: AppLocalized("First token %@", comment: "VoiceOver: time to first token for the latest turn"),
                                SessionTelemetry.latency(firstToken)))
        }
        if let credits { parts.append(R20UIStrings.text("WorkBuddy 剩余积分 ", "WorkBuddy credits remaining ") + credits) }
        return parts.joined(separator: ", ")
    }
}

/// An 18pt ring matches the four SF Symbols' `TelemetryMetrics.iconSize` box,
/// leaving a ~14pt inner diameter for up to three monospaced digits at 9pt (with
/// `minimumScaleFactor` for the overflow case).
///
/// 2026-12-21 device finding: this ring used to carry an implicit 0.25 s
/// ease-out animation on its outer HStack. That implicit animation also covered
/// *layout* changes, so when the keyboard opened the ring + percent visibly
/// lagged/ghosted for ~0.25 s while the four neighbouring icons (which have no
/// animation) moved instantly with the layout. The gauge must move and appear in
/// lock-step with the neighbours, so the implicit animation is intentionally
/// gone — no animation on the ring or its percent.
private struct ContextUsageRing: View {
    let fraction: Double
    let percent: Int
    let compactionCount: Int
    let tint: Color

    var body: some View {
        HStack(spacing: 3) {
            ZStack {
                Circle().stroke(ChatColors.tertiaryText.opacity(0.22),
                                lineWidth: TelemetryMetrics.ringLineWidth)
                Circle()
                    .trim(from: 0, to: min(1, max(0, fraction)))
                    .stroke(tint, style: StrokeStyle(lineWidth: TelemetryMetrics.ringLineWidth,
                                                     lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text("\(max(0, compactionCount))")
                    .font(.system(size: TelemetryMetrics.compactionTextSize,
                                  weight: .semibold, design: .monospaced))
                    .foregroundColor(tint)
                    .lineLimit(1)
                    .minimumScaleFactor(0.45)
            }
            .frame(width: TelemetryMetrics.ringDiameter, height: TelemetryMetrics.ringDiameter)
            .frame(width: TelemetryMetrics.iconSize, height: TelemetryMetrics.iconSize)
            .accessibilityHidden(true)
            Text("\(percent)%")
                .foregroundColor(tint)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .fixedSize(horizontal: false, vertical: true)
        // No implicit animation here on purpose: it would also animate the
        // frame/layout move and make the ring drift against the neighbouring
        // icons during the keyboard transition (2026-12-21 device finding).
    }
}
