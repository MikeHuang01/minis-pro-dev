//
//  IntentResponseText.swift
//  Minis
//
//  App Intents response-text helper shared by intents and background
//  notifications.
//
//  `SendPromptIntent` owns `extractResponseText(from:)`, but the same
//  text is needed by the background `delegate_task` progress notifier, which
//  runs at every deployment target. Rather than duplicating the "skip internal
//  bridge turns / fall back to a placeholder" rule, it lives here once, in a
//  type with no App Intents dependency, and the intent forwards to it.
//

import Foundation

enum IntentResponseText {
    /// Last assistant text of a run, or a placeholder when there is nothing to
    /// report.
    ///
    /// [T-bgnotif-internal-text-leak] Skips internal bridge turns — they are
    /// instructions addressed to the model, not a response, and returning one
    /// to a caller leaks prompt text verbatim.
    @MainActor
    static func extract(from vm: AIChatViewModel) -> String {
        guard let lastAssistant = vm.messages.last(where: { $0.role == .assistant && !$0.isInternalBridge }) else {
            return "No response."
        }
        let textBlocks = lastAssistant.blocks
            .filter { $0.kind == .text }
            .map { $0.content }
        let text = textBlocks.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "Task completed." : text
    }
}
