import SwiftUI
import UIKit

/// R19: the skill-file screen is owned end-to-end by UIKit.
///
/// R18.2 only replaced `TextEditor` with a `UIViewRepresentable` while the
/// destination still carried SwiftUI `@State`/`@Binding` text, an observed
/// `SkillStore`, a conditional toolbar and an overlay. The R18.3 device
/// diagnostic still showed an AttributeGraph loop on opening SKILL.md:
/// footprint grew by ~20 MB/s until SpringBoard killed the app. Keeping any
/// editable SwiftUI state around a file-sized string leaves that feedback
/// surface in place, so this controller is the single owner of the text,
/// dirty state, Save button and error alert. The SwiftUI wrapper is stateless.
struct SkillFileEditorView: UIViewControllerRepresentable {
    let skillId: String
    let relativePath: String
    let onSaved: () -> Void

    init(skillId: String, relativePath: String, onSaved: @escaping () -> Void = {}) {
        self.skillId = skillId
        self.relativePath = relativePath
        self.onSaved = onSaved
    }

    func makeUIViewController(context: Context) -> SkillFileEditorViewController {
        SkillFileEditorViewController(skillId: skillId,
                                      relativePath: relativePath,
                                      onSaved: onSaved)
    }

    func updateUIViewController(_ controller: SkillFileEditorViewController, context: Context) {
        // No text is written from SwiftUI. Only the completion closure is
        // refreshed; the controller keeps its own editing state.
        controller.onSaved = onSaved
    }
}

final class SkillFileEditorViewController: UIViewController, UITextViewDelegate {
    private let skillId: String
    private let relativePath: String
    var onSaved: () -> Void

    private let textView = UITextView()
    private let saveButton = UIButton(type: .system)
    private var baselineText: String = ""
    private var applyingProgrammaticText = false
    private var didLoadContent = false
    private var didRecordEdit = false
    private var didRecordAppear = false
    private var isSaving = false

    init(skillId: String, relativePath: String, onSaved: @escaping () -> Void) {
        self.skillId = skillId
        self.relativePath = relativePath
        self.onSaved = onSaved
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func pathHash(_ value: String) -> String {
        CrashBreadcrumbs.hash8(value)
    }

    override func loadView() {
        let root = UIView()
        root.backgroundColor = .systemBackground

        textView.translatesAutoresizingMaskIntoConstraints = false
        textView.delegate = self
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.autocorrectionType = .no
        textView.autocapitalizationType = .none
        textView.smartDashesType = .no
        textView.smartQuotesType = .no
        textView.smartInsertDeleteType = .no
        textView.isEditable = true
        textView.isSelectable = true
        textView.alwaysBounceVertical = true
        textView.backgroundColor = .clear
        textView.textContainerInset = UIEdgeInsets(top: 12, left: 8, bottom: 80, right: 8)
        root.addSubview(textView)

        saveButton.translatesAutoresizingMaskIntoConstraints = false
        var config = UIButton.Configuration.filled()
        config.title = AppLocalized("Save")
        config.contentInsets = NSDirectionalEdgeInsets(top: 9, leading: 18, bottom: 9, trailing: 18)
        saveButton.configuration = config
        saveButton.accessibilityLabel = AppLocalized("Save")
        saveButton.addTarget(self, action: #selector(saveTapped), for: .touchUpInside)
        saveButton.isHidden = true
        root.addSubview(saveButton)

        NSLayoutConstraint.activate([
            textView.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            textView.leadingAnchor.constraint(equalTo: root.safeAreaLayoutGuide.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: root.safeAreaLayoutGuide.trailingAnchor),
            textView.bottomAnchor.constraint(equalTo: root.safeAreaLayoutGuide.bottomAnchor),
            saveButton.trailingAnchor.constraint(equalTo: root.safeAreaLayoutGuide.trailingAnchor, constant: -20),
            saveButton.bottomAnchor.constraint(equalTo: root.safeAreaLayoutGuide.bottomAnchor, constant: -20),
        ])
        view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        loadContentIfNeeded()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !didRecordAppear {
            didRecordAppear = true
            CrashBreadcrumbs.record("skills.file.didAppear",
                                    detail: "skill=\(pathHash(skillId)) path=\(pathHash(relativePath)) chars=\((textView.text ?? "").utf16.count)")
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        CrashBreadcrumbs.record("skills.file.disappear",
                                detail: "skill=\(pathHash(skillId)) path=\(pathHash(relativePath))")
    }

    private func loadContentIfNeeded() {
        guard !didLoadContent else { return }
        didLoadContent = true
        CrashBreadcrumbs.record("skills.file.load.start",
                                detail: "skill=\(pathHash(skillId)) path=\(pathHash(relativePath))")
        let loaded = SkillStore.shared.readSkillFile(skillId, relativePath: relativePath) ?? ""
        baselineText = loaded
        applyingProgrammaticText = true
        textView.text = loaded
        applyingProgrammaticText = false
        updateDirtyState()
        CrashBreadcrumbs.record("skills.file.load.end",
                                detail: "skill=\(pathHash(skillId)) path=\(pathHash(relativePath)) chars=\(loaded.utf16.count)")
    }

    private func updateDirtyState() {
        let dirty = (textView.text ?? "") != baselineText
        saveButton.isHidden = !dirty
        saveButton.isEnabled = dirty && !isSaving
    }

    func textViewDidChange(_ textView: UITextView) {
        guard !applyingProgrammaticText else { return }
        updateDirtyState()
        if !didRecordEdit {
            didRecordEdit = true
            CrashBreadcrumbs.record("skills.file.edit.first",
                                    detail: "chars=\((textView.text ?? "").utf16.count)")
        }
    }

    @objc private func saveTapped() {
        guard !isSaving else { return }
        let content = textView.text ?? ""
        isSaving = true
        updateDirtyState()
        defer { isSaving = false; updateDirtyState() }
        do {
            try SkillStore.shared.writeSkillFile(skillId, relativePath: relativePath, content: content)
            baselineText = content
            CrashBreadcrumbs.record("skills.file.saved",
                                    detail: "skill=\(pathHash(skillId)) path=\(pathHash(relativePath)) chars=\(content.utf16.count)")
            onSaved()
        } catch {
            CrashBreadcrumbs.record("skills.file.save.failed",
                                    detail: "skill=\(pathHash(skillId)) path=\(pathHash(relativePath)) error=\(type(of: error))")
            let alert = UIAlertController(title: AppLocalized("Error"),
                                          message: error.localizedDescription,
                                          preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: AppLocalized("OK"), style: .default))
            present(alert, animated: true)
        }
    }
}
