//
//  FileGuardPromptPresenter.swift
//  MinisApp
//
//  [FEAT-minis-fileguard] The on-screen confirmation for File Deletion
//  Protection: a UIAlertController put up when a command tries to delete a
//  file, delete a directory, rename another file over an existing one, or
//  [R19.4] overwrite / truncate an existing file in a protected folder.
//
//  One question is shown at a time; FileDeletionGuard answers it and then asks
//  for the next. Everything here runs on the main thread. The buttons and the
//  bodies are English keys routed through AppLocalized / Text so they follow
//  the in-app language; the string-catalog keys are reported to the lead for
//  the localisation pass (Localizable.xcstrings is owned elsewhere).
//
//  The dialog and the deleted-waiting thread are decoupled: the presenter only
//  knows that a prompt arrived and calls the guard back with the user's
//  verdict. The guard's guest thread keeps waiting until then.
//

import UIKit

@MainActor
final class FileGuardPromptPresenter {
    static let shared = FileGuardPromptPresenter()

    /// The alert currently up (nil when none).
    private weak var currentAlert: UIAlertController?
    /// The prompt the current alert is answering.
    private var currentPromptId: String?

    private init() {}

    /// Put the confirmation on screen. Safe to call repeatedly: an alert that
    /// already answers the same prompt is left alone; a stale one for a
    /// different prompt is replaced.
    func present(_ prompt: FileGuardPrompt, completion: ((FileGuardVerdict) -> Void)? = nil) {
        guard let host = Self.topViewController() else {
            fileGuardLog.warning("no view controller to present the delete-guard dialog; refusing")
            FileDeletionGuard.shared.answer(promptId: prompt.id, verdict: .deny(.failed))
            return
        }
        // Same question already up: nothing to do (the guard re-publishes the
        // current prompt on every change).
        if currentPromptId == prompt.id, let alert = currentAlert, alert.presentingViewController != nil {
            return
        }

        let title = Self.title(for: prompt)
        let alert = UIAlertController(title: title, message: Self.body(for: prompt),
                                      preferredStyle: .alert)

        // "Don't Allow" is the cancel-style default: the safe answer is the one
        // that touches nothing.
        let deny = UIAlertAction(title: AppLocalized("Don't Allow"), style: .cancel) { [weak self] _ in
            self?.finish(promptId: prompt.id, verdict: .deny(.denied), completion: completion)
        }
        alert.addAction(deny)

        // "Allow Once" deletes just this item; later deletes of the same command
        // ask again.
        alert.addAction(UIAlertAction(title: AppLocalized("Allow Once"), style: .default) { [weak self] _ in
            self?.finish(promptId: prompt.id, verdict: .allowOnce, completion: completion)
        })

        // "Always Allow" lets the rest of this command's deletes in this folder
        // through without another question (an `rm -rf` over thousands of files
        // is one dialog, not thousands).
        if prompt.waitingCount > 0 || prompt.othersWaiting > 0 {
            alert.addAction(UIAlertAction(title: AppLocalized("Always Allow This Command"), style: .default) { [weak self] _ in
                self?.finish(promptId: prompt.id, verdict: .allowForCommand, completion: completion)
            })
        }

        currentAlert = alert
        currentPromptId = prompt.id
        // A modal may already be up (a settings sheet, the tool-detail sheet):
        // present on top of it so the question is never hidden behind it.
        let target = Self.topViewController() ?? host
        target.present(alert, animated: true)
    }

    /// Remove the alert (its question was answered or withdrawn elsewhere).
    func dismissCurrent() {
        guard let alert = currentAlert else { return }
        currentAlert = nil
        currentPromptId = nil
        if alert.presentingViewController != nil {
            alert.dismiss(animated: true)
        }
    }

    private func finish(promptId: String, verdict: FileGuardVerdict,
                        completion: ((FileGuardVerdict) -> Void)?) {
        currentAlert = nil
        currentPromptId = nil
        completion?(verdict)
        FileDeletionGuard.shared.answer(promptId: promptId, verdict: verdict)
    }

    // MARK: - Wording

    private static func title(for prompt: FileGuardPrompt) -> String {
        if prompt.uncertain {
            return AppLocalized("Allow this command to change protected files?")
        }
        switch prompt.operation {
        case .rmdir:
            return AppLocalized("Delete this folder?")
        case .replace:
            return AppLocalized("Replace this file?")
        case .unlink:
            return AppLocalized("Delete this file?")
        case .overwrite:
            return AppLocalized("Overwrite this file?")
        case .truncate:
            return AppLocalized("Truncate this file?")
        case .append:
            return AppLocalized("Add to this file?")
        }
    }

    private static func body(for prompt: FileGuardPrompt) -> String {
        let verb: String
        switch prompt.operation {
        case .rmdir: verb = AppLocalized("delete a folder")
        case .replace: verb = AppLocalized("replace a file by renaming another over it")
        case .unlink: verb = AppLocalized("delete a file")
        case .overwrite: verb = AppLocalized("overwrite an existing file")
        case .truncate: verb = AppLocalized("truncate an existing file")
        case .append: verb = AppLocalized("add new content to an existing file, keeping its current contents")
        }
        var text: String
        if prompt.uncertain {
            text = AppLocalized("A shell command may \(verb) in “\(prompt.folderName)”: it uses a variable, wildcard or other shell feature that Minis cannot check beforehand.")
        } else if prompt.operation == .append {
            // [R19.6] memory_write adds a new entry and keeps the old ones; it
            // is not an overwrite, so the wording must not say "Overwrite".
            text = AppLocalized("Minis wants to \(verb) in “\(prompt.folderName)”.")
        } else {
            text = AppLocalized("A shell command wants to \(verb) in “\(prompt.folderName)”.")
        }
        if let first = prompt.samplePaths.first {
            text += "\n\n" + first
        }
        if prompt.waitingCount > 1 {
            text += "\n\n" + AppLocalized("\(prompt.waitingCount) items are waiting for this answer.")
        }
        if prompt.othersWaiting > 0 {
            text += "\n" + AppLocalized("\(prompt.othersWaiting) more request(s) are queued behind this one.")
        }
        text += "\n\n" + AppLocalized("A recovery copy of what is replaced or removed is saved to Recovery Trash (Settings) before the change; if it cannot be saved, the change is cancelled.")
        return text
    }

    // MARK: - Host

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        var vc = scene?.windows.first(where: \.isKeyWindow)?.rootViewController
        while let presented = vc?.presentedViewController { vc = presented }
        return vc
    }
}
