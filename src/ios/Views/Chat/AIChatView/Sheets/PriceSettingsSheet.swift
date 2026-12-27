//
//  PriceSettingsSheet.swift
//  Minis - chat page (AIChatView)
//
//  Price catalog settings: live models.dev public prices (read-only, last-good
//  cached) plus user custom prices per provider + model ID. Opened from the
//  session Token Usage sheet; resolution itself lives in PriceCatalogStore.
//
//  Estimated cost only — nothing here changes billing, the context window or
//  compaction. Every user-facing string goes through AppLocalized / LKey.
//

import Foundation
import SwiftUI
import UIKit

/// Display formatting shared by TokenUsageSheet and PriceSettingsSheet.
enum PriceCatalogFormat {
    static func timestamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f.string(from: date)
    }

    /// Rate text in the editor: whole numbers without ".0", otherwise the
    /// shortest exact decimal Swift can print for the stored Double.
    static func editText(_ value: Double?) -> String {
        guard let value else { return "" }
        if value == value.rounded(.towardZero), value < 9_000_000_000_000_000 {
            return String(Int64(value))
        }
        return String(value)
    }

    /// Rate text in read-only rows; nil stays "—" (unknown).
    static func rateText(_ value: Double?) -> String {
        value.map { editText($0) } ?? "—"
    }

    /// "Input 0.3 · Cache read 0.006 · Cache write — · Output 1.2 · USD per 1M tokens"
    static func quoteLine(_ q: PriceQuote) -> String {
        let input = rateText(q.inputPerMillion)
        let cacheRead = rateText(q.cacheReadPerMillion)
        let cacheWrite = rateText(q.cacheWritePerMillion)
        let output = rateText(q.outputPerMillion)
        let line = AppLocalized("Input \(input) · Cache read \(cacheRead) · Cache write \(cacheWrite) · Output \(output) · \(q.currency) per 1M tokens")
        // Keep the unit word glued to the number on a narrow row, so a Chinese
        // line ending "… 100 万 Token" never strands "Token" on its own line.
        // A non-breaking space is invisible and does not change the title size.
        return line
            .replacingOccurrences(of: "\u{0020}Token", with: "\u{00A0}Token")
            .replacingOccurrences(of: "\u{0020}tokens", with: "\u{00A0}tokens")
    }

    /// Estimated cost amount: 4 decimals, or 6 for tiny non-zero amounts so a
    /// real but small cost does not read as 0.0000. Unknown (nil) is "—".
    static func amount(_ value: Double?) -> String {
        guard let value, value.isFinite, value >= 0 else { return "—" }
        if value == 0 { return "0.0000" }
        if value < 0.0001 { return String(format: "%.6f", value) }
        return String(format: "%.4f", value)
    }

    /// Localized name of the price source.
    static func sourceLabel(_ r: ResolvedPriceQuote) -> String {
        switch r.source {
        case .custom: return AppLocalized("Custom price")
        case .live: return AppLocalized("Live price (models.dev)")
        case .builtInSeed: return AppLocalized("Built-in verified price")
        }
    }
}

/// Price catalog settings screen. Push it from inside a navigation stack.
struct PriceSettingsSheet: View {
    @ObservedObject private var store: PriceCatalogStore
    private let previewInstance: ProviderInstance?
    private let previewModelId: String?

    @State private var provider: String
    @State private var modelId: String
    @State private var currency: String
    @State private var input: String = ""
    @State private var cacheRead: String = ""
    @State private var cacheWrite: String = ""
    @State private var output: String = ""
    @State private var editingId: String?
    @State private var error: PriceInputError?
    @State private var savedNoticeModel: String?

    init(prefillProvider: String = "", prefillModelId: String = "",
         previewInstance: ProviderInstance? = nil, previewModelId: String? = nil,
         store: PriceCatalogStore? = nil) {
        _store = ObservedObject(wrappedValue: store ?? PriceCatalogStore.shared)
        self.previewInstance = previewInstance
        self.previewModelId = previewModelId
        _provider = State(initialValue: prefillProvider)
        _modelId = State(initialValue: prefillModelId)
        _currency = State(initialValue: "USD")
    }

    var body: some View {
        List {
            catalogSection
            if previewModelId?.isEmpty == false {
                previewSection
            }
            editorSection
            customSection
        }
        .navigationTitle(LKey("Price settings"))
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await store.refreshOnAppear()
        }
    }

    // MARK: Public catalog status

    @ViewBuilder
    private var catalogSection: some View {
        Section {
            PriceInfoRow(title: LKey("Source"), value: "models.dev")
            if let snap = store.liveSnapshot {
                PriceInfoRow(title: LKey("Last updated"), value: PriceCatalogFormat.timestamp(snap.fetchedAt))
                PriceInfoRow(title: LKey("Priced models"), value: "\(snap.entries.count)")
            } else {
                Text(LKey("No public prices downloaded yet. Built-in verified prices and custom prices still apply."))
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
            Button {
                Task { await store.refresh() }
            } label: {
                HStack {
                    Label {
                        Text(LKey("Refresh now"))
                    } icon: {
                        Image(systemName: "arrow.clockwise")
                    }
                    if store.isRefreshing {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .disabled(store.isRefreshing)
            if let error = store.lastError {
                Text(AppLocalized("Refresh failed; using the last saved prices. \(error)"))
                    .font(.caption)
                    .foregroundColor(.orange)
            }
        } header: {
            Text(LKey("Public price catalog"))
        } footer: {
            Text(LKey("Public prices come from models.dev in USD per 1M tokens. A rate the source does not publish stays unknown and is shown as “—”, never as zero. A failed refresh keeps the last saved prices."))
                .font(.footnote)
                .foregroundColor(.secondary)
        }
    }

    // MARK: This session's resolved price

    @ViewBuilder
    private var previewSection: some View {
        Section {
            if let model = previewModelId,
               let resolved = store.resolvePrice(modelId: model, instance: previewInstance) {
                PriceInfoRow(title: LKey("Model ID"), value: model)
                PriceInfoRow(title: LKey("Price source"), value: PriceCatalogFormat.sourceLabel(resolved))
                PriceRatesView(quote: resolved.quote)
                if let at = resolved.updatedAt {
                    PriceInfoRow(title: LKey("Updated"), value: PriceCatalogFormat.timestamp(at))
                }
                if let detail = resolved.detail, resolved.source == .builtInSeed {
                    PriceInfoRow(title: LKey("Price table"), value: detail)
                }
            } else if let model = previewModelId {
                PriceInfoRow(title: LKey("Model ID"), value: model)
                Text(LKey("No price is known for this model yet. Add a custom price below or refresh the public catalog."))
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        } header: {
            Text(LKey("This session"))
        } footer: {
            Text(LKey("Resolution order: your custom price, then the live models.dev price, then the built-in verified price. Anything still unknown shows “—”."))
                .font(.footnote)
                .foregroundColor(.secondary)
        }
    }

    // MARK: Custom editor

    @ViewBuilder
    private var editorSection: some View {
        Section {
            PriceFieldRow(title: LKey("Provider"), text: $provider, placeholder: AppLocalized("e.g. deepseek or *"))
            PriceFieldRow(title: LKey("Model ID"), text: $modelId, placeholder: AppLocalized("e.g. deepseek-v4-flash"))
            PriceFieldRow(title: LKey("Currency"), text: $currency, placeholder: AppLocalized("Currency code"),
                          autocapitalization: .characters)
            PriceFieldRow(title: LKey("Input"), text: $input, placeholder: AppLocalized("Price per 1M tokens"),
                          keyboard: .decimalPad)
            PriceFieldRow(title: LKey("Cache Read"), text: $cacheRead, placeholder: AppLocalized("Price per 1M tokens"),
                          keyboard: .decimalPad)
            PriceFieldRow(title: LKey("Cache Write"), text: $cacheWrite, placeholder: AppLocalized("Price per 1M tokens"),
                          keyboard: .decimalPad)
            PriceFieldRow(title: LKey("Output"), text: $output, placeholder: AppLocalized("Price per 1M tokens"),
                          keyboard: .decimalPad)
            Button {
                save()
            } label: {
                Text(editingId == nil ? LKey("Save custom price") : LKey("Update custom price"))
            }
            if editingId != nil {
                Button {
                    resetEditor()
                } label: {
                    Text(LKey("Cancel editing"))
                        .foregroundColor(.secondary)
                }
            }
            if let error {
                Text(errorMessage(error))
                    .font(.caption)
                    .foregroundColor(.red)
            }
            if let savedNoticeModel {
                Text(AppLocalized("Saved custom price for \(savedNoticeModel)"))
                    .font(.caption)
                    .foregroundColor(.green)
            }
        } header: {
            Text(editingId == nil ? LKey("Add custom price") : LKey("Edit custom price"))
        } footer: {
            Text(LKey("Enter prices per 1M tokens in your chosen currency. Leave a field empty when that price is unknown; at least one rate is required. Provider matches the instance's label, base-URL host or type (case-insensitive); use * to match any provider."))
                .font(.footnote)
                .foregroundColor(.secondary)
        }
    }

    // MARK: Custom list

    @ViewBuilder
    private var customSection: some View {
        Section {
            if store.customPrices.isEmpty {
                Text(LKey("No custom prices yet."))
                    .foregroundColor(.secondary)
            } else {
                ForEach(store.customPrices) { p in
                    customRow(p)
                        .contentShape(Rectangle())
                        .onTapGesture { beginEditing(p) }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                store.deleteCustomPrice(id: p.id)
                                if editingId == p.id { resetEditor() }
                            } label: {
                                Text(LKey("Delete"))
                            }
                            Button {
                                beginEditing(p)
                            } label: {
                                Text(LKey("Edit"))
                            }
                        }
                }
            }
        } header: {
            Text(LKey("Custom prices"))
        } footer: {
            Text(LKey("Custom prices override public and built-in prices for the same model ID. Tap a row to edit or swipe to delete."))
                .font(.footnote)
                .foregroundColor(.secondary)
        }
    }

    @ViewBuilder
    private func customRow(_ p: CustomModelPrice) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: "\(p.provider) / \(p.modelId)")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                Spacer(minLength: 8)
                Text(LKey("Custom"))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Text(verbatim: PriceCatalogFormat.quoteLine(p.quote))
                .font(.caption)
                .foregroundColor(.secondary)
            Text(AppLocalized("Updated \(PriceCatalogFormat.timestamp(p.updatedAt))"))
                .font(.caption2)
                .foregroundColor(.secondary)
        }
        .padding(.vertical, 2)
    }

    // MARK: Actions

    private func save() {
        savedNoticeModel = nil
        let result = store.saveCustomPrice(
            id: editingId, provider: provider, modelId: modelId, currency: currency,
            input: input, cacheRead: cacheRead, cacheWrite: cacheWrite, output: output)
        switch result {
        case .success(let saved):
            error = nil
            savedNoticeModel = saved.modelId
            resetEditor()
        case .failure(let e):
            error = e
        }
    }

    private func beginEditing(_ p: CustomModelPrice) {
        editingId = p.id
        provider = p.provider
        modelId = p.modelId
        currency = p.quote.currency
        input = PriceCatalogFormat.editText(p.quote.inputPerMillion)
        cacheRead = PriceCatalogFormat.editText(p.quote.cacheReadPerMillion)
        cacheWrite = PriceCatalogFormat.editText(p.quote.cacheWritePerMillion)
        output = PriceCatalogFormat.editText(p.quote.outputPerMillion)
        error = nil
        savedNoticeModel = nil
    }

    private func resetEditor() {
        editingId = nil
        input = ""
        cacheRead = ""
        cacheWrite = ""
        output = ""
        error = nil
    }

    private func errorMessage(_ error: PriceInputError) -> String {
        switch error {
        case .providerRequired:
            return AppLocalized("Enter a provider name, type or *.")
        case .modelRequired:
            return AppLocalized("Enter a model ID.")
        case .currencyInvalid:
            return AppLocalized("Currency must be a 1–8 letter code, such as USD or CNY.")
        case .noRates:
            return AppLocalized("Enter at least one price (input, cache read, cache write or output).")
        case .invalidRate(let field):
            let name: String
            switch field {
            case .input: name = AppLocalized("Input")
            case .cacheRead: name = AppLocalized("Cache Read")
            case .cacheWrite: name = AppLocalized("Cache Write")
            case .output: name = AppLocalized("Output")
            }
            return AppLocalized("Invalid \(name) price. Enter a non-negative number or leave it empty.")
        }
    }
}

/// Compact read-only rates: keep the unit beside the heading and let the
/// values reflow into two balanced columns (or one column at accessibility sizes).
private struct PriceRatesView: View {
    let quote: PriceQuote

    @ScaledMetric(relativeTo: .caption) private var columnWidth: CGFloat = 130

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(LKey("Rates"))
                    .font(.body)
                Spacer(minLength: 4)
                Text(verbatim: String(format: AppLocalized("%@ per 1M tokens"), quote.currency))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ViewThatFits(in: .horizontal) {
                rateGrid(2).frame(minWidth: columnWidth * 2 + 24)
                rateGrid(1)
            }
        }
        // The unit, all labels and both rows of numbers share one text style.
        .font(.caption)
    }

    private func rateGrid(_ count: Int) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 24, alignment: .leading), count: count), spacing: 6) {
            rateCell(title: LKey("Input"), value: quote.inputPerMillion)
            rateCell(title: LKey("Cache Read"), value: quote.cacheReadPerMillion)
            rateCell(title: LKey("Cache Write"), value: quote.cacheWritePerMillion)
            rateCell(title: LKey("Output"), value: quote.outputPerMillion)
        }
    }

    private func rateCell(title: LocalizedStringKey, value: Double?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(title)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 2)
            Text(verbatim: PriceCatalogFormat.rateText(value))
                .foregroundColor(.secondary)
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Small rows

private struct PriceInfoRow: View {
    let title: LocalizedStringKey
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
            Spacer(minLength: 8)
            Text(verbatim: value)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }
}

private struct PriceFieldRow: View {
    let title: LocalizedStringKey
    @Binding var text: String
    let placeholder: String
    var keyboard: UIKeyboardType = .default
    var autocapitalization: TextInputAutocapitalization = .never

    var body: some View {
        HStack(spacing: 8) {
            Text(title).foregroundColor(.secondary)
            Spacer(minLength: 8)
            TextField(placeholder, text: $text)
                .multilineTextAlignment(.trailing)
                .keyboardType(keyboard)
                .textInputAutocapitalization(autocapitalization)
                .autocorrectionDisabled(true)
        }
    }
}
