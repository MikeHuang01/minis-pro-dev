import Foundation
import UIKit

private let logger = AppLogger(category: "AIChatViewModel")

// P3 (R18): scheduled, budgeted tail rich-text warmup.
//
// Replaces the old synchronous "parse and render every text block in the last
// 80 assistant messages" Phase 2b loop. Work is handed out by the pure
// `RichTextWarmupPolicy` (visible -> adjacent -> idle, bounded blocks / bytes /
// wall time per slice, oversized blocks split into normalize/parse/render
// stages). The coordinator only fills the existing `cachedMarkdown` /
// `cachedAttributedString` data caches; it never lays out or pre-sizes cells.

/// Per-VM owner of the tail warmup task. All access is on the MainActor.
@MainActor
final class RichTextWarmupCoordinator {
    private weak var viewModel: AIChatViewModel?
    private let configuration: RichTextWarmupConfiguration
    private var policy: RichTextWarmupPolicy
    private var task: Task<Void, Never>?
    private var epoch: UInt64 = 0
    private var blocks: [UUID: AssistantBlock] = [:]
    private var normalizedText: [UUID: String] = [:]
    private var parsedContentVersion: [UUID: UInt64] = [:]
    private var completedKeys: [UUID: RichTextRenderKey] = [:]
    private var memoryWarningObserver: NSObjectProtocol?
    private var keyboardObservers: [NSObjectProtocol] = []

    init(viewModel: AIChatViewModel, configuration: RichTextWarmupConfiguration = .default) {
        self.viewModel = viewModel
        self.configuration = configuration
        self.policy = RichTextWarmupPolicy(configuration: configuration)
    }

    deinit {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
        for observer in keyboardObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    var pendingCount: Int { policy.pendingBlockCount }
    var isPaused: Bool { policy.isPaused }
    var currentEpoch: UInt64 { epoch }

    /// Starts (or restarts) warmup for the tail targets of a cold load.
    /// `targets` are the newest assistant messages (already limited to the
    /// 80-message tail by the caller); the newest message is treated as the
    /// visible region, the next few as adjacent, and the rest as idle.
    func schedule(targets: [ChatMessage], totalAssistantMessages: Int, tailLimit: Int) {
        cancel(reason: "reschedule")
        let visibleMessageCount = 1
        let adjacentMessageCount = 8
        var entries: [RichTextWarmupPolicy.Entry] = []
        var refs: [UUID: AssistantBlock] = [:]
        let reversedTargets = Array(targets.reversed())
        for (offset, msg) in reversedTargets.enumerated() {
            let phase: RichTextWarmupPhase
            if offset < visibleMessageCount {
                phase = .visible
            } else if offset < visibleMessageCount + adjacentMessageCount {
                phase = .adjacent
            } else {
                phase = .idle
            }
            for block in msg.blocks.reversed() where block.kind == .text && !block.content.isEmpty {
                entries.append(RichTextWarmupPolicy.Entry(
                    id: block.id.uuidString,
                    phase: phase,
                    utf8Bytes: block.content.utf8.count,
                    configuration: configuration
                ))
                refs[block.id] = block
            }
        }
        guard !entries.isEmpty else { return }
        blocks = refs
        policy.enqueue(entries)
        installObservers()

        // Prepare one bounded slice synchronously so the bottom-most blocks can
        // present a measured first frame. The remainder runs cooperatively.
        refreshHotGate()
        _ = runSlice(now: ProcessInfo.processInfo.systemUptime)
        guard !policy.isEmpty, !policy.isPaused else { return }

        epoch &+= 1
        let myEpoch = epoch
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.epoch == myEpoch, !self.policy.isEmpty else { return }
                self.refreshHotGate()
                if self.policy.isPaused {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    continue
                }
                let didWork = self.runSlice(now: ProcessInfo.processInfo.systemUptime)
                if self.epoch != myEpoch { return }
                if self.policy.isPaused || !didWork {
                    try? await Task.sleep(nanoseconds: 16_000_000)
                } else {
                    await Task.yield()
                }
            }
        }
        if totalAssistantMessages > tailLimit {
            logger.info("[SessionLoad] RichTextWarmup scheduled visible=\(policy.pendingCount(in: .visible)) adjacent=\(policy.pendingCount(in: .adjacent)) idle=\(policy.pendingCount(in: .idle)) budgetMs=\(configuration.maxWorkMilliseconds)")
        }
    }

    func pause(_ reason: RichTextWarmupPolicy.SuspendReason) {
        policy.pause(reason)
    }

    func resume(_ reason: RichTextWarmupPolicy.SuspendReason) {
        policy.resume(reason)
    }

    func cancel(reason: String) {
        epoch &+= 1
        task?.cancel()
        task = nil
        if !policy.isEmpty || !policy.isCancelled {
            logger.info("[SessionLoad] RichTextWarmup cancel reason=\(reason) pending=\(policy.pendingBlockCount)")
        }
        policy.cancel()
        blocks.removeAll(keepingCapacity: false)
        normalizedText.removeAll(keepingCapacity: false)
        parsedContentVersion.removeAll(keepingCapacity: false)
        completedKeys.removeAll(keepingCapacity: false)
        removeObservers()
    }

    // MARK: Slice execution

    @discardableResult
    private func runSlice(now: TimeInterval) -> Bool {
        policy.beginSlice(at: now)
        var didWork = false
        while let step = policy.nextStep(at: ProcessInfo.processInfo.systemUptime) {
            didWork = true
            execute(step)
            if Task.isCancelled || policy.isPaused { break }
        }
        return didWork
    }

    private func execute(_ step: RichTextWarmupPolicy.Step) {
        guard let vm = viewModel,
              let uuid = UUID(uuidString: step.entryID),
              let block = blocks[uuid],
              block.kind == .text,
              !block.content.isEmpty else { return }
        let key = renderKey(for: block)
        if step.stageIndex == 0, completedKeys[uuid] == key, step.stageCount == 1 { return }

        if step.stageCount <= 1 {
            vm.cacheAttributedString(for: block)
            completedKeys[uuid] = key
            return
        }

        // Oversized block: three separable preparation stages spread over
        // separate policy steps (and usually separate slices).
        let text: String
        if let existing = normalizedText[uuid] {
            text = existing
        } else {
            text = prepareMarkdownForRender(block.content)
            normalizedText[uuid] = text
        }
        if step.isFinalStage {
            vm.cacheAttributedString(for: block)
            normalizedText.removeValue(forKey: uuid)
            parsedContentVersion.removeValue(forKey: uuid)
            completedKeys[uuid] = key
        } else if step.stageIndex > 0 {
            // Middle stage: parse cache only, no attributed-string render.
            if parsedContentVersion[uuid] != key.contentVersion || block.cachedMarkdown == nil {
                block.cachedMarkdown = MarkdownContent(text)
                parsedContentVersion[uuid] = key.contentVersion
            }
        }
    }

    private func renderKey(for block: AssistantBlock) -> RichTextRenderKey {
        let width = Double(UIScreen.main.bounds.width)
        let fontSize = Double(FontSettings.shared.scaledMessage(16.5))
        let theme: String
        switch UITraitCollection.current.userInterfaceStyle {
        case .dark: theme = "dark"
        case .light: theme = "light"
        case .unspecified: theme = "unspecified"
        @unknown default: theme = "other"
        }
        return RichTextRenderKey.make(for: block.content, width: width, fontSize: fontSize, theme: theme)
    }

    /// Hot states pause *additional* warmup; they never cancel the queue.
    private func refreshHotGate() {
        guard let vm = viewModel else { return }
        let hot = vm.streamingUIUpdatesSuspended || vm.transitionSuspended || vm.isProcessing
        if hot {
            policy.pause(.scroll)
        } else {
            policy.resume(.scroll)
        }
        // Large message font mode: extra warmup would enlarge already tall
        // cells and compete with the first visible frame.
        if FontSettings.shared.scaledMessage(16.5) >= 24.0 {
            policy.pause(.largeTextMode)
        } else {
            policy.resume(.largeTextMode)
        }
    }

    // MARK: Notifications

    private func installObservers() {
        removeObservers()
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.cancel(reason: "memoryWarning")
            }
        }
        let keyboardWillShow = NotificationCenter.default.addObserver(
            forName: UIResponder.keyboardWillShowNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.pause(.keyboard) }
        }
        let keyboardWillHide = NotificationCenter.default.addObserver(
            forName: UIResponder.keyboardWillHideNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.resume(.keyboard) }
        }
        keyboardObservers = [keyboardWillShow, keyboardWillHide]
    }

    private func removeObservers() {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
            self.memoryWarningObserver = nil
        }
        for observer in keyboardObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        keyboardObservers.removeAll(keepingCapacity: false)
    }
}
